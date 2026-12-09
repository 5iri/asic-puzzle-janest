## How it works

PE-256 v2.0.4 is a tiny programmable protocol engine on IHP SG13CMOS5L in an
8x4 Tiny Tapeout tile (1724.16 x 710.64 um, Metal1-4 signals).

The current two-core silicon has two programmable cores, each with a private
512x32 SRAM, plus one shared logic-analyzer SRAM (512x16, 5 KiB total). Eight
bidir pads use scoped per-pad ownership (`OWN[p] = {MODE, CORE}`): a change
applies only to the involved cores (or all cores for shared wired-AND
transitions), needs every involved core quiescent, and clears stale intent
with break-before-make. The encoding excludes two internal push-pull drivers
on one pad, so two drivers can never short. Drive additionally
needs `ARMED` and run authority, and `ena == 0` forces all `uio_oe` low at
once. A 4-bit nibble host port (`HD`/`HSTB`/`HCMD` -> `HQ`/`HACK`) loads
programs, moves mailboxes, and starts/stops cores. Firmware queues a field
and the bit engine holds wire timing while the core does other work; CRC and
stuffing live downstream. When the other end interrupts a transfer,
firmware-selected pin events can stop a shift (for example I2C repeated start
drops an unfinished receive, USB low-speed EOP discards the stretched extra
sample and restores CRC after the last complete byte).

Architecture notes: the ISA (`spec/isa_v2.json`), pinout (`spec/pinout_v2.md`)
and related arch docs describe the legacy four-core reference design. The
frozen silicon in this submission implements the current two-core subset
(cores 0-1 plus LA); host targets for cores 2-3 are absent and the pinout in
`info.yaml` is the two-core 8x4 map used for tapeout.

The design is signed off at 60 MHz (16.6667 ns propagated clock, 0.25 ns
uncertainty, 20% IO delays). Extracted STA from the frozen route passes setup
and hold at all three corners (slow +1.620 ns / +0.459 ns, typical +3.220 ns /
+0.197 ns, fast +4.151 ns / +0.043 ns; zero slew/capacitance/fanout
violations). See `rtl/signoff/README.md` and `scorecard.json` in
`rtl/signoff/routed-60mhz.zip`.

Evidence split: the versioned archived evidence lives in
`rtl/signoff/routed-60mhz.zip` (GDS/LEF/powered Verilog/DEF/SPEF/SDC, STA and
physical reports, gate simulations, SAT equivalence, and the stock
`reports/tt-precheck/results.md` with 10/10 precheck, zero foundry KLayout DRC,
unique Netgen LVS match, and the full-GDS Magic check of 311,251 rectangles
whose per-rule marker geometry all matches the independently placed vendor
SRAM reference). New workflow evidence is produced fresh by CI
(`tt_submission` artifact, `precheck_reports`, docs PDF) and is separate from
that archive.

## How to test

Bring-up (silicon/board): hold `rst_n` low, set `ena` high, keep the reserved
`XIN` bits tied low, then release `rst_n` (drive high) before starting the
host handshake. Drive the host port one nibble at a time: change
`HD`/`HCMD`, toggle `HSTB`, wait for `HACK == HSTB`. Assign pads with `EXT
OWN` while the involved cores are quiescent, load each core SRAM, then `ARM`
with the CRC-16 over `CODE` words 0..`CODE_TOP`-1 plus `CFG0`..`CFG5`; the
core becomes `ARMED` only when the walked CRC matches the host value. Set the
start address with `SETENTRY`, then `RUN`: `RUN` is accepted only on a
quiescent `ARMED` core with a valid `ENTRY`
(queued `RUN_AT` switches at `SYS YIELD` after drain and pad release).
`uo_out` shows `HACK`, `RUN_ANY`, `LA_TRIG` and `ATTN`. `ena == 0` forces all
`uio_oe` low at once.

Local checks (frozen layout, check only, no rebuild):

```sh
python3 scripts/prepare_tt_submission.py \
  --zip rtl/signoff/routed-60mhz.zip \
  --out submission
./build.sh --signoff --out build
```

`prepare_tt_submission.py` validates `sha256sums.txt` and the pinned GDS
SHA-256 `cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1`
in memory and writes `submission/tt_um_pe256.{gds,lef,v}` only after both
check out, before the `custom_gds` action runs. `./build.sh --signoff`
extracts the same zip, hash-checks GDS/netlist, renders the layout and runs
the RTL/gate cosims (the `--out DIR` flag is preserved for the portable
replay; see `rtl/signoff/README.md` for the archived 120/38-case results).

CI (`gds` -> `precheck`, plus `docs`) stages the same frozen files, publishes
them with `TinyTapeout/tt-gds-action/custom_gds@ttihp27a`
(`pdk: ihp-sg13cmos5l`), then runs
`TinyTapeout/tt-gds-action/precheck@ttihp27a` gated on the `tt_submission`
artifact. The archived 10/10 result is in the zip; a fresh CI precheck result
is only claimed after that workflow runs green.

## External hardware

Board tests use the pads as plain digital pins plus the parts the standard
already needs: external pull-ups for open-drain modes (I2C SDA/SCL, CAN wired-AND
cases, USB idle levels where applicable), and an external CAN transceiver
between the push-pull CAN TXD / RXD pads and the bus. No PMOD is required;
bring the appropriate pull-ups/transceiver for the protocol under test.
