# pe256

made a tiny programmable protocol chip and somehow got it through to routed gds lmao

this is pe256 v2.0.4. its a small asic that speaks real wires. you load tiny programs into it and it bit-bangs uart, spi, i2c, usb-ls, can, ethernet and jtag with actual timing, not just gpio toggling and hoping. 2 cores, each with its own sram, plus one shared logic analyzer sram watching everything. 8 pads out to the world.

![routed gds - full die](docs/gds-full.png)
*the actual routed chip. ihp sg13cmos5l, 8x4 tiny tapeout tile, 1724 x 710 um. the three big green blocks are the srams.*

![routed gds - core + logic zoom](docs/gds-zoom.png)
*zoomed in on one core sram + the standard cell logic around it.*

## why did i build this

i wanted one chip that could act like a real peripheral even when the other end interrupts a transfer. firmware picks which pin events can stop a shift, and the bit engine handles them while the program is still waiting for a byte. when an i2c controller sends a repeated start, the eeprom drops the unfinished receive and listens for a new address. on usb low-speed, the last bit can stretch long enough to look like an extra bit. when the packet ends, the receiver discards that extra sample and restores the crc to its value after the last complete byte. same pin monitors, different firmware.

the annoying part with the old version was timing. branches and loads and stuff decisions all stole clocks right in the middle of a bit, so the wire saw bubbles. this version gives wire transitions their own sequencer. firmware queues a field and goes off to do other work while the bit engine holds the timing. crc and stuffing live downstream where they belong.

## what lives here

- `rtl/` - the verilog. `tt_um_pe256_v2.v` is the tiny tapeout top, `pe256_core_v2.v` is one core, `pe256_be_v2.v` is the bit engine, plus fetch, walker, mailboxes, monitor, stream, la, sram wrappers. 13 files, thats the whole chip.
- `sw/` - assembler + functional simulator in plain python. `asm_v2.py` turns asm into hex, `sim_v2.py` pretends to be the wire.
- `progs/` - 12 real programs: uart tx/rx, spi master/slave, i2c master/eeprom slave, usb-ls tx/rx, can, eth tx, jtag master, plus a bridge demo. these are the proof it actually speaks protocols.
- `tb/` - icarus testbench. drives the pads and checks the wires.
- `spec/` - the four-core ISA reference in `isa_v2.json`, 16-bit encoding, 2 instructions per word. the pdf/html is generated from it as reference docs; silicon here is the two-core subset (see `docs/info.md`).
- `scripts/` - audit script that checks the netlist has the right srams, no latches, sane utilization, plus flow helpers.
- `rtl/signoff/` - the receipts. routed gds/lef/def/spef, gate sims, sta reports, drc/lvs, equivalence proofs. `README.md` in there has the full nerdy version.
- `build.sh` - one script to verify everything. `--fastasic` rebuilds RTL
  to GDS through the FastASIC flow; `--signoff` only checks the frozen
  layout in `rtl/signoff/routed-60mhz.zip` and does not rebuild it.

## how i did it

did all of this inside antigravity, ran the loop with my rex swarm skill managing the workers. pretty standard loop, just a lot of it:

1. wrote the isa first in `spec/isa_v2.json`, generated the docs from it.
2. wrote the assembler and a wire-accurate python sim. ran the progs in sim first to make sure the timing held up before touching rtl too hard.
3. wrote the rtl, ran the icarus testbench. host + wire checks plus a bigger expanded suite for stuff like usb crc, ethernet fcs, can ack and arbitration.
4. synthesized it and checked the netlist looked sane. right srams, no latches, that kind of stuff.
5. place + route on the 8x4 tile with the 3 macros fixed. closed timing at 60 mhz, rendered gds, ran drc/lvs.
6. proved it 3 ways: sat equivalence synth vs routed, rtl vs routed, and gate sims on both netlists with the ihp functional models. if any of those failed i went back to 3.

no magic, just sim -> rtl -> gates -> layout -> prove it, over and over till the logs went green. fastasic did the synth/pnr/sta heavy lifting so the whole thing went way faster.

## how it turned out

honest results:

- 60 mhz passes setup and hold at the slow, typical and fast corners. the smallest margins are +1.620 ns for setup and +0.043 ns for hold. slew, capacitance and fanout all pass.
- the earlier dual5 layout missed 120 mhz at the slow and typical corners. the current release is signed off at 60 mhz. [timing reports and release history](rtl/signoff/README.md)
- tiny tapeout precheck passed 10/10, foundry klayout drc reported zero, and netgen lvs matched uniquely. every area flagged by magic matches the original vendor srams.
- yosys proved rtl through synthesis and compared 10,355 state-input and output functions from synthesis to the final route.
- archived: all 120 testbench cases passed on both rtl and the routed netlist in `routed-60mhz.zip`. the archived protocol suite passes 38/38.

so yeah, functionally correct, physically clean, just not as fast as i originally wanted lmao.

## try it

you need python3, icarus verilog, and the ihp pdk (`PDK_ROOT` pointing at `ihp-sg13cmos5l`). klayout python for the pretty pictures.

```sh
# full thing: sim suite + synth/pnr + gate cosims + gds pngs
./build.sh --fastasic

# re-verify the frozen signed-off layout in rtl/signoff/routed-60mhz.zip
# (check only, does not rebuild the layout)
./build.sh --signoff

# skip the slow parts
./build.sh --fastasic --skip-sim --skip-gl
```

that spits out `build/tt_um_pe256.gds`, `build/tt_um_pe256.png`, plus `rtl.log` / `gl.log` with lines like `RESULT pass=120 fail=0`.

## tiny tapeout submission (ttihp27a, frozen 60 mhz gds)

the standard package for the already-signed-off layout lives at the repo root.
it has `info.yaml` (8x4, 60 mhz, two-core pinout), `src/` (relative symlinks to the
13 canonical rtl files, no copies), `docs/info.md`, plus
`.github/workflows/gds.yaml` (`gds` -> `precheck`) and `docs.yaml`.

```sh
python3 scripts/prepare_tt_submission.py \
  --zip rtl/signoff/routed-60mhz.zip \
  --out submission
```

that validates `sha256sums.txt` and the pinned gds sha-256
`cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1`
in memory and only then writes `submission/tt_um_pe256.{gds,lef,v}`
before `custom_gds` (`pdk: ihp-sg13cmos5l`) publishes `tt_submission` for
precheck. `./build.sh --signoff --out DIR` still re-verifies the same zip
(check only, no rebuild). arch docs (`spec/`, `pinout_v2.md`) describe the
legacy four-core reference. silicon here is the current two-core + la. the
versioned archive (`routed-60mhz.zip` with 10/10 precheck, magic 311251 vendor
macro markers all geometry matched to reference) is separate from fresh CI
evidence. CI precheck/docs are only claimed once those workflows run green.

### cmos5l rtl build

Run **CMOS5L RTL to GDS** from GitHub Actions to harden the RTL with Tiny
Tapeout's `ttihp27a` LibreLane flow. It uses the existing 8×4, 60 MHz
configuration in `rtl/`, publishes `tt_submission`, and runs Tiny Tapeout
precheck. Magic still reports its SRAM markers. The precheck runs the foundry
KLayout DRC deck. Use the `gds` workflow above for the frozen submission.

## the chip in numbers

- tech: ihp sg13cmos5l, 8x4 tile, metal1-4 signals, 2.485M um routed wire
- srams: 2x 512x32 for cores + 1x 512x16 for la = 5 kib
- flops: ~3300, no latches
- pins: 4-bit nibble host port (hd/hstb/hcmd -> hq/hack), 8 bidir pads with ownership so you cant short two drivers together
- clock: 60 mhz signed off, reset is async, ena kills all drives at once

if you want the deep dive go read `rtl/signoff/README.md` and `spec/isa_v2.json`. this readme is just the vibe, those are the facts.
