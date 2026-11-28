# pe256

made a tiny programmable protocol chip and somehow got it through to routed gds lmao

this is pe256 v2.0.4. its a small asic that speaks real wires. you load tiny programs into it and it bit-bangs uart, spi, i2c, usb-ls, can, ethernet and jtag with actual timing, not just gpio toggling and hoping. 2 cores, each with its own sram, plus one shared logic analyzer sram watching everything. 8 pads out to the world.

![routed gds - full die](docs/gds-full.png)
*the actual routed chip. ihp sg13cmos5l, 8x4 tiny tapeout tile, 1724 x 710 um. the three big green blocks are the srams.*

![routed gds - core + logic zoom](docs/gds-zoom.png)
*zoomed in on one core sram + the standard cell logic around it.*

## why did i build this

i wanted one piece of silicon that could pretend to be a bunch of different peripherals without changing hardware. same chip, different firmware, and you get a uart one minute, a can node the next, an i2c eeprom after that.

the annoying part with the old version was timing. branches and loads and stuff decisions all stole clocks right in the middle of a bit, so the wire saw bubbles. this version gives wire transitions their own sequencer. firmware queues a field and goes off to do other work while the bit engine holds the timing. crc and stuffing live downstream where they belong.

## what lives here

- `rtl/` - the verilog. `tt_um_pe256_v2.v` is the tiny tapeout top, `pe256_core_v2.v` is one core, `pe256_be_v2.v` is the bit engine, plus fetch, walker, mailboxes, monitor, stream, la, sram wrappers. 13 files, thats the whole chip.
- `sw/` - assembler + functional simulator in plain python. `asm_v2.py` turns asm into hex, `sim_v2.py` pretends to be the wire.
- `progs/` - 12 real programs: uart tx/rx, spi master/slave, i2c master/eeprom slave, usb-ls tx/rx, can, eth tx, jtag master, plus a bridge demo. these are the proof it actually speaks protocols.
- `tb/` - icarus testbench. drives the pads and checks the wires.
- `spec/` - the isa is `isa_v2.json`, 16-bit encoding, 2 instructions per word. the pdf/html is built from it so spec and rtl cant drift.
- `scripts/` - audit script that checks the netlist has the right srams, no latches, sane utilization, plus flow helpers.
- `rtl/signoff/` - the receipts. routed gds/lef/def/spef, gate sims, sta reports, drc/lvs, equivalence proofs. `README.md` in there has the full nerdy version.
- `build.sh` - one script to redo everything.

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

- 60 mhz passes everywhere. slow / typical / fast corners, setup + hold clean. slow corner tops out around 63.6 mhz.
- 120 mhz does not close. fast corner passes, slow and typical fail setup (~2800 endpoints, worst path is host arg bit -> pad oe). i tried upsizing + buffer repair, got it from -8ns to -5.4ns but thats still not closed. so its a 60 mhz chip, and thats what `info.yaml` says.
- drc/lvs: tiny tapeout precheck 10/10, official klayout drc clean, netgen lvs matches clean. full-gds magic drc only flags stuff inside the vendor sram footprints, which is expected.
- equivalence: yosys sat proved all 10k+ state bits + outputs between synth and routed, and rtl vs routed from reset + induction. negative control fails like it should.
- gate sims: 68/68 + 98/98 pass on both the yosys netlist and the routed netlist.

so yeah, functionally correct, physically clean, just not as fast as i originally wanted lmao.

## try it

you need python3, icarus verilog, and the ihp pdk (`PDK_ROOT` pointing at `ihp-sg13cmos5l`). klayout python for the pretty pictures.

```sh
# full thing: sim suite + synth/pnr + gate cosims + gds pngs
./build.sh --fastasic

# just re-verify the signed-off layout in rtl/signoff/routed-layout.zip
./build.sh --signoff

# skip the slow parts
./build.sh --fastasic --skip-sim --skip-gl
```

that spits out `build/tt_um_pe256.gds`, `build/tt_um_pe256.png`, plus `rtl.log` / `gl.log` with lines like `RESULT pass=98 fail=0`.

## the chip in numbers

- tech: ihp sg13cmos5l, 8x4 tile, metal1-4 signals, ~2M um routed wire
- srams: 2x 512x32 for cores + 1x 512x16 for la = 5 kib
- flops: ~3300, no latches
- pins: 4-bit nibble host port (hd/hstb/hcmd -> hq/hack), 8 bidir pads with ownership so you cant short two drivers together
- clock: 60 mhz signed off, reset is async, ena kills all drives at once

if you want the deep dive go read `rtl/signoff/README.md` and `spec/isa_v2.json`. this readme is just the vibe, those are the facts.
