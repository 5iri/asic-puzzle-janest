# PE-256 v2 pinout and floorplan (Tiny Tapeout `tt_um_pe256`, IHP sg13cmos5l, 8x4 tiles)

The canonical ISA is in `isa_v2.json` (v2.0.4, generated and self-checked by `gen_isa_v2.py`). This file covers pads, ownership, host timing and floorplan only.

## Top-level pins

| Pin | Dir | Name | Function |
|---|---|---|---|
| `ui_in[3:0]` | in | `HD[3:0]` | host nibble in; must be stable until HACK matches |
| `ui_in[4]` | in | `HSTB` | host strobe, toggle protocol (each edge is one nibble), 2-FF synchronized |
| `ui_in[5]` | in | `HCMD` | 1 = command nibble (resets the parser), 0 = argument/data |
| `ui_in[7:6]` | in | `XIN[1:0]` | reserved in v2.0, tie 0 (future: LA probes) |
| `uo_out[3:0]` | out | `HQ[3:0]` | host nibble out = HBUF[31:28] |
| `uo_out[4]` | out | `HACK` | equals HSTB once the nibble has been processed |
| `uo_out[5]` | out | `RUN_ANY` | OR of RUN over cores 0..3 |
| `uo_out[6]` | out | `LA_TRIG` | LA has triggered (cleared by LA RUN) |
| `uo_out[7]` | out | `ATTN` | OR over cores of IRQ, FAULT, ERR, HALTED (breakpoint) |
| `uio[7:0]` | bidir | `P[7:0]` | protocol pads, driven only through `OWN` |
| `clk` | in | | 60 MHz signed-off across all extracted corners (63.67 MHz max slow); original 120 MHz target is not closed post-route |
| `rst_n` | in | | active-low reset: all cores DISARMED, OWN = 0 (all Hi-Z), LA off |
| `ena` | in | | 0: every `uio_oe` = 0 at once; on the first clk with ena=0 every core is STOPped whatever its state: running, HELD and debug-HALTED cores all lose drive authority (DESEL=1), and the LA stops. Nothing resumes when ena returns; the host must RUN again (ARMED is kept) |


## Pad ownership (`OWN`, host-only, global)

`OWN[p] = {MODE[1:0], CORE[1:0]}` for each pad p = 0..7. It is written with `EXT OWN`. The change is accepted only if every involved core is non-driving (RUNORHOLD = 0: not running, not HELD after SYS HALT with HOLD_ON_HALT, not debug-HALTED). Involved means the old and new owner, or all four cores when changing from or to MODE 3. Otherwise the change is refused with ERR.

On an accepted change:
- The pad is Hi-Z for at least 1 clk (break before make).
- `POE[p]=0` and `POUT[p]=1` in the old and new owner (in all cores for MODE 3). No stale intent can drive the pad; the new owner must issue a fresh SET.

| MODE | Meaning | `uio_out[p]` | `uio_oe[p]` |
|---|---|---|---|
| 0 | unowned | 0 | 0 |
| 1 | push-pull, exclusive to CORE | POUT_c[p] | ena & ARMED_c & RUNORHOLD_c & POE_c[p] |
| 2 | open-drain, exclusive to CORE | 0 | ena & ARMED_c & RUNORHOLD_c & POE_c[p] & ~POUT_c[p] |
| 3 | shared open-drain (wired-AND) | 0 | ena & OR_k(ARMED_k & RUNORHOLD_k & POE_k[p] & ~POUT_k[p]) |

- Exactly one core can drive a push-pull pad, and open-drain pads can only sink, so **no dual-driver short is representable**.
- A write by a core to a pad it does not own is masked and raises XFAULT.
- Every core reads all 8 pads through the shared synchronizer (`PINS_F`, read-only snoop).
- STOP or a fault of core c releases only the pads that c drives.
- **Release values** (applied for the abort causes listed in `isa_v2.json` bit_engine.release):
  - Open-drain pads (MODE 2/3) always release to Hi-Z, whatever REL_HI/REL_Z say.
  - A push-pull CAN TXD in REL_HI releases to recessive 1 (it stays driven high).
  - Push-pull pads in REL_Z go Hi-Z and need an external bias if their idle level matters. A pad in both masks gets both: Hi-Z with recessive intent.
  - Clearing flags (CLR/CLRF) never restores drive.
- Inputs:
  - For I²C, CFG2.KQUAL makes the K clock use SCL/SDA only once they have stayed stable that many clks: at least 4 at 60 MHz and 7 at 120 MHz to reject 50 ns spikes.
  - All pads pass a 2-FF synchronizer, then an agree-of-2 filter: 3 clks of latency, rejecting 1-clk glitches.
  - CFG2.FASTIN pads are additionally captured by a timed pad flop (`CAPFF`) for K/CKEXT (SPI MISO, JTAG TDO, slave clocks). The capture is ISKEW+1 clks after the sampling edge, is tagged with its bit index, and is constrained as synchronous I/O in STA. At Fclk/2 the board and peer must meet the round trip: 16.7 ns at 60 MHz, 8.33 ns at 120 MHz.

## Example simultaneous allocations (4 cores, 8 pads)

| Pad | A: UART + SPI + I²C | B: USB-LS + CAN + UART | C: JTAG + SPI-slave |
|---|---|---|---|
| P0 | C0 UART TX (PP) | C0 USB D+ (PP, DIFF mate) | C0 TCK (PP, K) |
| P1 | C0 UART RX (in) | C0 USB D− (PP, OUT_PIN) | C0 TMS (PP, SIDE_PIN) |
| P2 | C1 SCK (PP, K) | C1 CAN TXD (PP, REL_HI) | C0 TDI (PP) |
| P3 | C1 MOSI (PP) | C1 CAN RXD (in) | C0 TDO (in, FASTIN) |
| P4 | C1 MISO (in, FASTIN) | C2 UART TX (PP) | C1 SCK (in, CKEXT, FASTIN) |
| P5 | C1 CS_n (PP) | C2 UART RX (in) | C1 MOSI (in) |
| P6 | C2 SCL (OD, K stretch) | C3 spare / snoop | C1 MISO (PP) |
| P7 | C2 SDA (OD) | C3 spare / snoop | C1 CS_n (in, monitor) |

The CAN transceiver supplies RXD. Wire timing for each protocol is listed in `isa_v2.json` under `timing_examples` (60 and 120 MHz rows).
The DIFF mate of OUT_PIN is `OUT_PIN ^ 1` and must be owned by the same core.

## Host timing

- Per nibble: the host changes HD/HCMD, toggles HSTB, then waits for HACK == HSTB.
- Latency from the HSTB edge to HACK is about 4 clks, plus SRAM port wait. The host has the lowest port priority within the selected core and waits out any RMW lock (its write is never lost). Other cores never contend.
- STOP and DISARM return HACK only once the core is quiescent: BE ops cancelled, any started RMW completed, pads released. That takes at most 4 clks: an RMW whose read is already issued still finishes its write 2 clks later. A host write waiting behind it is never cancelled.
- `ARM` returns HACK only after the walker finishes. That takes about (CODE_TOP+6)×32 clks: 4,288 clks = 71 µs at 60 MHz for CODE_TOP = 128.
- Every command acts on the core chosen by `CORE` (0..3, 4 = LA, F = global).

## Floorplan (codex-isa verified; positions re-checked against the installed LEFs)

DIEAREA is 1724.16 × 710.64 µm = 1,225,257 µm² (`proto_emu/tt/tech/ihp-sg13cmos5l/def/tt_block_8x4_pgvdd.def`).
Macro origins are R0 lower-left, in µm:

| Macro | Instance | x | y | Size (LEF) |
|---|---|---:|---:|---|
| RM_IHPSG13_1P_512x32_c2_bm_bist | core0 | 48.00 | 60.48 | 416.64 × 191.34 |
| RM_IHPSG13_1P_512x32_c2_bm_bist | core1 | 1190.40 | 60.48 | 416.64 × 191.34 |
| RM_IHPSG13_1P_512x32_c2_bm_bist | core2 | 48.00 | 446.04 | 416.64 × 191.34 |
| RM_IHPSG13_1P_512x32_c2_bm_bist | core3 | 1190.40 | 446.04 | 416.64 × 191.34 |
| RM_IHPSG13_1P_512x16_c2_bm_bist | LA | 743.52 | 257.04 | 236.80 × 191.34 |

- **Checked here:** with 10 µm halos, no macro overlaps another and all stay inside the die. Macros cover 364,189 µm².
- `pe256/scripts/audit_isa_v2.py` confirms 427,848 free sites = 776,287.4 µm² after site-rounded halos. About 190k µm² of standard cells means 24.48% utilization.
- Each core's logic should sit beside its macro, and the shared host, OWN, LA and mailbox logic in the centre column around the LA macro.
- SRAM Q goes to a landing register before any mux. A 512x32 read is 6.69 ns, leaving 1.64 ns of slack at 120 MHz. The LA 512x16 read is 6.56 ns, leaving 1.77 ns.
- **FastASIC rule:** core SRAM writes are whole 32-bit words and LA writes are whole 16-bit words (BM tied to all-ones). A macro never sees a read and a write in the same clk. Byte stores and partial STREAM words use a 3-clk read-modify-write under a port lock (read edge n, landing FF n+1, write n+2), so `inferSrams` keeps SAT-proven 1P inference. The audit's `--probe-fastasic` fixture with both macro types passes.
- **Still open:** PG strap and via access, pin escape, detailed route, and extracted 120 MHz slow STA on the single hold-fixed netlist.
