# PE-256 v2.0.4 implementation results

## Current 60 MHz release

The layout in `routed-60mhz.zip` is frozen: it cannot be rebuilt from the
repo. It was finished by hand-applied fixes on saved OpenROAD databases
(`physical/checkpoints/`, `physical/eco/`), placed with the archived
`physical/early-pdn.tcl` power-grid script, which is earlier than the
committed `rtl/pdn.tcl`. `./build.sh --signoff` checks this frozen layout
(extract, hash-check, render, simulate); it does not rebuild it.

The 29 November 2026 release uses the 13 canonical RTL files and the three IHP SRAMs on the 8×4 Tiny Tapeout template. The archive contains the final GDS, LEF, powered and functional netlists, DEF, extracted SPEF, SDC, verification reports, physical repair checkpoints and SHA-256 manifest. [Download the 60 MHz release](routed-60mhz.zip).

For ttihp27a submission packaging, `scripts/prepare_tt_submission.py --zip
rtl/signoff/routed-60mhz.zip --out submission` validates `sha256sums.txt` and
the pinned GDS `cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1`
in memory and only then writes `tt_um_pe256.{gds,lef,v}` into the single
output directory before `custom_gds` (`pdk: ihp-sg13cmos5l`, workflow `gds`)
publishes `tt_submission` for precheck. Root `info.yaml`/`src/` expose the same 13 RTL
files for docs. The shipped GDS stays frozen.

| Extracted corner | Worst setup slack | Worst hold slack |
| --- | ---: | ---: |
| Slow, 1.08 V, 125 °C | +1.62012 ns | +0.45885 ns |
| Typical, 1.20 V, 25 °C | +3.22017 ns | +0.19676 ns |
| Fast, 1.32 V, −40 °C standard cells | +4.15104 ns | +0.04253 ns |

OpenSTA used a 16.6667 ns propagated clock, 0.25 ns uncertainty and input and output delays of 20% of the period. All three corners have zero setup, hold, slew, capacitance and fanout violations. To replay timing from the extracted archive, run `bash replay-timing.sh` with OpenSTA on PATH and `PDK_ROOT` set to the parent of `ihp-sg13cmos5l`.

The router, antenna checks and foundry KLayout deck reported zero violations. Netgen LVS matched uniquely, Magic reported zero illegal extraction overlaps, and the Magic and KLayout streamouts passed XOR. The full-GDS Magic checker reported 311,251 rectangles. Their combined area for each rule exactly matches the independently placed vendor SRAM reference. LibreLane ended with one deferred error for that raw count. The stock report and the rule-by-rule reference comparison are both in the archive. Mask-by-mask comparison also confirmed the original SRAM geometry at all three placements.

Tiny Tapeout passed 10/10 prechecks. The RTL and routed gate netlist passed all 120 testbench cases, and the protocol suite passed 38/38. A reset and transition proof covers RTL through synthesis. A second proof compares 10,355 state-input and output functions between synthesis and the final route.

The final route starts from a saved detailed-routing checkpoint. The repair locks 59 diffusion taps, resizes seven cells, inserts buffers on two routing passes and verifies the resulting GDS. The grid connects all 356 SRAM power fingers. With the block-level supply-source model, worst static drops were 2.04 mV on VPWR and 1.93 mV on VGND. The archive includes both starting databases and the recorded operations in `physical/`.

Run `./build.sh --signoff` from the project root to extract the release, check the GDS and netlist hashes, render the layout and run the simulations. The GDS SHA-256 is `cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1`.

## Archived dual5 implementation

The lead accepted dual5 for 60 MHz operation at all three extracted timing corners. The 120 MHz target remains unmet at the slow and typical corners.

The canonical Tiny Tapeout top is `tt_um_pe256`. Core 0 and core 1 each have a private 512 × 32 single-port SRAM. The shared logic analyzer has a 512 × 16 single-port SRAM. Together they provide 5 KiB.

| Check | FastASIC technology netlist | Official LibreLane Yosys synthesis netlist |
| --- | --- | --- |
| SRAM inventory | 2 × 512 × 32 and 1 × 512 × 16 | 2 × 512 × 32 and 1 × 512 × 16 |
| Flip-flops and latches | 3,370 flip-flops, zero latches | 3,301 flip-flops, zero latches |
| Full-chip equivalence | 3,798 output functions proved by structural comparison or SAT | Gate simulation |
| Integration and four core/clock protocol fixtures | 68/68 passed | 68/68 passed |
| Expanded black-box suite | 98/98 passed | 98/98 passed |
| Mapped area | 696,779.65 µm² including SRAM | 373,317.75 µm² of standard cells and 204,749.11 µm² of SRAM |

At 1.08 V and 125 °C, FastASIC `lsta` reports **124.78 MHz before routing** on the same technology netlist used for the proof and gate simulations. An 8.333 ns clock gives +0.31872 ns setup slack and +0.14139 ns hold slack, with zero violating endpoints. No additional hold repair was required. The netlist SHA-256 is `c5caff3d5f5492ba4e922d8b04370035dc4884de9af302e7ccbcdc96f7c58864`.

After reset, 3,221 Yosys flip-flop outputs were known. The remaining 80 are the two 32-bit SRAM output registers and the 16-bit analyzer SRAM output register before their first read. The Yosys netlist SHA-256 is `a6fa5577a3f8518878253068ac1af648e8c916701f7115148ecc9284ad1593e7`.

The repository audit passes for both netlists. Using the three fixed macro locations, the 8×4 template and 10 µm halos, it calculates 531,588 available placement sites, or 964,513.2672 µm². [Product and architecture audit](../../scripts/audit_isa_v2.py)

The simulations used the IHP standard-cell and SRAM functional models. The protocol fixtures exercise each core at 60 and 120 MHz. The expanded suite checks USB DATA0 payload and CRC through EOP, Ethernet FCS, CAN ACK, NACK and arbitration, and returns from reserved core addresses. The two suites have overlapping coverage.

[Download both netlists, timing and proof logs, test fixtures, per-case results and replay script](gate-verification.zip). Extract the archive and run `bash replay.sh` with Icarus Verilog and the IHP PDK installed. Set `PDK_ROOT` to the directory containing `ihp-sg13cmos5l`.

### Archived physical signoff

The official 8×4 LibreLane run used Metal1 through Metal4 for signals and a 15% global routing reserve. OpenROAD connected all 264 SRAM supply fingers through the sparse power grid and verified both supplies. Global routing reported zero overflow. After two antenna repairs the final detailed route contained 2,048,187 µm of wire, with zero TritonRoute violations and zero antenna violations. In 54 filler-only row segments beside the two outer SRAMs, a seven-site decap and a one-site filler complete the diffusion taps. All other empty sites use standard fillers. The 33,854 routed signal nets and their extracted resistance and capacitance records are identical to the prior route. A separate replay of the canonical floorplan placed all 54 pairs at the released coordinates. Its first VPWR trunk is 2.30 µm wide and clears the fixed uio_oe[7] pad by 0.27 µm. Worst static supply drops at nominal voltage were 5.93 mV on VPWR and 5.39 mV on VGND.

The routed netlist SHA-256 is `fc054a19df12480507001e69daa30dc2433fc8abc164df20554e066905f319a6`. This netlist passed the 68 host and wire checks, the 98 expanded checks and the SRAM and latch inventory audit. The KLayout GDS SHA-256 is `0f8abf025dc7a394826bc8ce2a8be983445dafa6ea5c89c90b8a644c4b5e9187`. Magic and KLayout stream outputs passed XOR.

A Yosys SAT miter proved all 10,331 paired state-element inputs and top-level output bits equivalent between synthesis and the final routed netlist. The 3,400 symbolic inputs cover all primary inputs, all 3,301 prior flip-flop values and all 80 SRAM output bits. A separate proof checked the Liberty models for the two flip-flop drive strengths. Both netlists contain the same three SRAM instances, whose clock, address, data, mask and control pins are included in the comparison.

A second proof compares the 13 canonical RTL source files directly with the released physical netlist. It covers 3,288 RTL state bits, 3,301 physical flip-flops, all 24 output pins and all 404 SRAM input bits. The three SRAMs can return any matching 80-bit read data. Starting from independently arbitrary flip-flop values, Yosys SAT proves the state correspondence after three clocks with reset asserted. A separate inductive proof covers every following rising edge and asynchronous reset, including preservation of the CPU and host state encodings and the analyzer FIFO read-pointer range. A negative control that tied the host argument bit 4 flip-flop input low failed the proof.

#### Extracted timing

OpenSTA used the final routed netlist and OpenRCX SPEF. At 60 MHz all three corners passed both setup and hold. At 120 MHz the slow and typical corners failed setup. The 60 MHz checks used a 16.6667 ns period and 3.3333 ns input and output delays. The same checks at 8.333 ns with 1.6666 ns input and output delays reproduced the official setup and hold values to within 0.000002 ns.

| Corner | 60 MHz setup slack | 120 MHz setup slack | Hold slack at both clocks |
| --- | ---: | ---: | ---: |
| Slow, 1.08 V, 125 °C | +0.772729 ns | −7.066700 ns | +0.587630 ns |
| Typical, 1.20 V, 25 °C | +5.491918 ns | −1.353618 ns | +0.267935 ns |
| Fast, 1.32 V, −40 °C standard cells | +7.401432 ns | +1.528440 ns | +0.083538 ns |

OpenSTA also reported six maximum-capacitance violations and 260 maximum-fanout violations in each corner. The maximum-slew violation counts were 162 slow, eight typical and four fast. These counts are from the official 120 MHz run.

With I/O delays at 20% of the period, the final slow-corner netlist and SPEF passed at 63.6719 MHz and failed at 63.7109 MHz.

#### Physical verification

The complete Tiny Tapeout precheck passed 10 of 10 checks, including the SG13CMOS5L foundry KLayout DRC deck. The separate official LibreLane KLayout DRC also reported zero violations. Netgen LVS matched uniquely with zero unmatched devices, nets, pins or properties. The stock flow used Magic extraction from the physical DEF/LEF with the vendor SRAM netlists. Magic extraction reported zero illegal overlaps.

Full-GDS Magic DRC reported **311,252 rectangles, all inside the three vendor SRAM footprints**. The two corrected filler strips have zero markers. For each remaining rule, the union of marked polygons exactly matches an independently placed original-PDK-cell control that contains no top-level wires, signal vias or power grid. One SRAM N-well rule partitions the same area into 685 rectangles in the release and 683 in the control. The supplemental Magic check using SRAM LEF obstructions reported 25 wide-metal spacing markers at the abstract macro boundaries. The official flow finished its checks and reported deferred errors for full-GDS Magic DRC and 120 MHz setup.

At release acceptance, the independent FastASIC detailed route was still running. Its collector records the final result as a supplemental diagnostic.

[Download the release GDS, abstract LEF, gate netlists, DEF, SPEF, SDC, timing reports, precheck reports and SHA-256 manifest](routed-layout.zip). After extraction, run `bash replay-timing.sh` with OpenSTA, `bash replay-gates.sh` with Icarus Verilog or `bash replay-equivalence.sh` with Yosys and Python 3. Run `bash replay-rtl-equivalence.sh` for the direct source-to-routed proof. Set `PDK_ROOT` to the directory containing `ihp-sg13cmos5l`. The timing replay prints the measured setup and hold slacks for all six corner and clock combinations.

#### 120 MHz timing investigation

At 120 MHz the released slow-corner design has 2,843 distinct failing timing endpoints. The worst path goes from host argument bit 4 to core 0 pad output-enable bit 7. Across the 2,843 endpoints, the worst path for 763 starts at core 1 CFG5 bit 2 and the worst path for 729 starts at core 0 instruction destination bit 1. The archive includes each endpoint, its worst launch pin, both signals and the measured slack.

A post-global-route repair used per-layer capacitance calibrated against the release SPEF. On the same slow-corner model, setup slack improved from −8.018 ns to −5.481 ns and the violating endpoint count fell from 2,888 to 2,735. The repair upsized 631 cells and inserted 232 setup buffers. Its worst remaining path ran from core 1 instruction decoding through the shared SRAM address selection and debug watchpoint comparison to the IRQ register. The released layout and timing figures above use the original routed netlist.

OpenROAD also placed the proven FastASIC technology netlist on the same three-macro floorplan. With the official 120 MHz I/O constraints, slow-corner OpenSTA measured −0.353 ns setup and −0.192 ns hold on ideal wires. Adding placement-estimated wire RC calibrated from the release gave −14.415 ns setup. After clock-tree synthesis, cell sizing, buffering, hold repair and legalization, the estimate was −4.455 ns setup and +0.230 ns hold across 2,527 failing setup endpoints and zero failing hold endpoints. The worst path ran from core 0's prescaler bit 3 to its falling-edge history bit 1. A separate SAT miter proved 10,538 state and output functions between the input FastASIC netlist and this repaired placement. This trial finished before global or detailed routing.

The project uses `LVS_INCLUDE_MARCO_NETLISTS` because that is the configuration key LibreLane 3.1.0.dev4 reads in its Netgen step. It enables inclusion of the SRAM netlists during LVS.
