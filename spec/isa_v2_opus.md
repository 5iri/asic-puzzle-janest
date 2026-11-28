# PE-256 v2 ISA proposal (opus-isa, round 1)

Baseline v1.0.1 (measured): `build/synth_area.log` 94,126 um2 = SRAM 49,488 + logic 44,638, 401 FFs;
`build/lsta_slow.log` 5,542 ps -> 180.43 MHz (zero margin). All v2 numbers below are estimates.

## 0. Audit: what is actually wrong in v1.0.1

| # | Flaw | Root cause in spec | Consequence |
|---|------|--------------------|-------------|
| 1 | TICK-gated control | `issue` needs `TICK` for every op, so JMP/LDI/MOV/LDST each eat a whole bit tick | bit period = tick count of the *instruction path*. eth10: 2 ticks per bit in a loop body vs 3 ticks across `jmp`; CAN 3 vs 6 ticks (drive/sample split + jmps); USB fully unrolled to 176 instrs and a stuff bit is wider; SPI >=3 ticks/bit, Mode 0 has 0 setup before the first SCK edge |
| 2 | MSB-only LFSR | `lfsr_step` only shifts left | IEEE 802.3 FCS (reflected, LSB-first, ~CRC sent bit0-first) cannot be made; eth10 ships a non-IEEE CRC |
| 3 | Global SIDE_EN | side-set applies to *every* op that has a SIDE bit | every op must repeat `side 1`; SPI CPHA=1 needs an LFSR copy of TX so the setup edge does not advance SR |
| 4 | CPU bloat | 8-fn MOV ALU, 16 JMP conds, 5 POUT writers, 32-bit POLY FFs, `ena` ignored | 44.6k logic, 401 FFs, Fmax at the edge |

Additional wire bugs found during the audit (fixed by v2, flagged for tb owners):
- **eth10 Manchester polarity:** the v1 codec `~b, b` *is* IEEE 802.3; the tb checks G.E. Thomas, so `eth10_tx.asm` pre-inverts and puts the wrong polarity on the wire. The tb is wrong, not the codec.
- **USB-LS J state:** LS J is D+ low / D- high. `usb_ls.asm` idles and ends the EOP with D+=1, which is the full-speed J.
- **CAN TXD:** TXD goes to a transceiver input, which is a push-pull logic pin. v1 kills only OD pins on ARB_LOST, so a push-pull TXD keeps driving dominant.
- **10BASE-T:** no TP_IDL (TD+ high >=250 ns after the last bit) and no NLP; both needed for a real link. `ena` is ignored.

## 1. Core idea: control runs at clk speed; only pin ops are paced

- **Paced** (SHIFT, WAIT, SET) go to the **bit engine (BE)**. They are the only ops that touch pins.
- **Control** (JMP, LDI, MOV, LDST, SYS) execute every clk while the CPU is not stalled. They never wait for TICK.
- `TICK = (PRE==0)`, as in v1. A paced op owns a **slot** of `1+DELAY` ticks. MAN and K bits have two halves of `1+DELAY` ticks each.
- A paced op issues on the first TICK at which the previous slot has ended. If the BE is idle, it issues on the next TICK.
- So **every bit period is exactly `(DIV+1)*(1+DELAY)*halves` clks**, whatever control code runs in between.
- The CPU stalls on a paced op until it **retires**. Retire happens at the op's last *action*: last drive, last sample (+ISKEW), last stuff bit.
  So SR/ISR/LFSR/LB never race the BE. There are no interlocks beyond "stall until retire".
- **Budget:** `B = slot_end - retire` clks are free for control ops before the next paced op must issue.
  If none has issued when the slot ends, the pins hold, sticky **LATE**<=1, and with `LATE_HALT` the engine faults. Late timing is visible, never silent.
- Fetch: word change +1 clk; LDST 2 clks (3 with word change). `SYS HALT` waits for the slot end, so the last bit is never cut short.
- `JMP PIN` samples at a clk inside the budget, so its timing is not deterministic. Protocol sampling must use `SHIFT I`, which samples at a fixed point.

## 2. Encodings (16-bit, opcode [15:13]; RSV bits must be 0)

```
JMP   000 | COND[12:10] | INV[9] | 0[8] | TARGET[7:0]           control
WAIT  001 | DELAY[12:10]| S[9] | POL[8] | EDGE[7] | HOST[6] | 000 | PIN[2:0]   paced
SHIFT 010 | DELAY[12:10]| N[9:7] | O[6] | I[5] | SRC[4:3] | C[2] | S[1] | K[0] paced
SET   011 | DELAY[12:10]| MODE[9:8] | MASK[7:0]                  paced
LDI   100 | 000 | DST[9:8] | IMM[7:0]                            control
MOV   101 | DST[12:10]| SRC[9:7] | FN[6:5] | 00000               control
LDST  110 | ST[12] | IDX[11] | INC[10] | L[9] | 00 | OFF[6:0]     control (as v1)
SYS   111 | FN[12:9] | 0[8:0]                                    control
```
- **JMP COND** (taken = cond ^ INV): 0 ALWAYS (INV=1: `jmp y` indirect, target = Y), 1 X!=0 with X--, 2 Y!=0 with Y--,
  3 PINS_F[IN_PIN], 4 LB, 5 LFSR==0 (CRC_Z), 6 ARB_LOST, 7 HFLAG.
  X/Y decrement always, tested before. Dropped: X_NE_Y, RL_HIT (stuffing is in hardware), WDTO (WDT_HALT or MBOX covers it).
- **WAIT:** same as v1 (S: checked every clk and PRE<=DIV when met; EDGE, HOST, POL). Once met, it owns a slot of `1+DELAY` ticks.
  Example: UART RX is `wait 0 pin rx s` plus DELAY = half bit, which lands on the bit centre.
- **SHIFT** runs `N+1` bits (1..8) back to back, one slot each (two halves for MAN/K). `O` drive, `I` sample (at tq SP, or h1 under K).
  `SRC`: 0 SR, 1 CRC (out = LFSR feedback bit ^ CRCINV, LFSR shifts), 2 const 0, 3 const 1. `C` feeds the CRC (out bit if O, else in bit).
  `S` = auto-stuff (O) / auto-destuff (I). `K` = bit-clock on CK_PIN. The CFG CODEC always applies (NRZ = identity).
  Out bits shift from SR; in bits go into a separate **ISR** (8b), so drive and sample are decoupled (fixes CPHA and ISKEW without hacks).
- **SET MODE:** 0 POUT&=~M, 1 POUT|=M, 2 POE&=~M, 3 POE|=M. It is paced, so CS/SE0/TP_IDL edges fall on bit boundaries, held for `1+DELAY` ticks.
- **LDI DST:** X, Y, SR, MBOX.
- **MOV** DST: 0 X, 1 Y, 2 SR, 3 MBOX, 4 DR<={v,DR[31:8]}, 5-6 RSV, 7 none. SRC: 0 X, 1 Y, 2 SR, 3 ISR, 4 PINS_F, 5 DR[7:0],
  6 LFSR byte (REFL ? [7:0] : [31:24]), 7 0x00. FN: 0 v=src, 1 ~src, 2 dst^src, 3 src+1. Removed: &, |, -1, bitrev (MSB_FIRST covers it), POUT/LFSR destinations (pins are BE-only; LFSR init is a SYS op).
- **SYS FN:** 0 NOP, 1 HALT (drains the slot first), 2 IRQ, 3 CLRF (ARB, WDTO, LATE, STFERR), 4 LFSR<=0,
  5 LFSR<=ONES(n) (n = POLY_SEL width, left-aligned, mirrored if REFL), 6 LFSR<=DR, 7 HFLAG<=0, 8 PSYNC,
  9 RLCLR (RL, RL_LAST<=0), 10 DRAIN (stall until the slot ends), 11-15 NOP.

## 3. Bit-engine semantics (deltas from v1)

- **Stuffing (S=1):** RL updates per bit as in v1 (RL_ONES/RL_MAX).
  - O: when RL==RL_MAX after a bit, the BE inserts a stuff bit `~b` in the next slot (inside the same SHIFT, even after its last bit). It is not fed to the CRC. RL updates with it: USB ones-count goes to 0; CAN run goes to 1 of `~b`.
  - I: the next sampled bit is dropped. If it equals b, STFERR<=1 (CAN stuff error, USB 7 ones).
- **REFL (CRC mirror):** `step_refl(L) = rev32(step(rev32(L)))`. This is 32 mux2 on the LFSR D-input.
  A reflected n-bit CRC lives in LFSR[n-1:0], fed LSB-first. SRC=CRC sends LFSR[0]^CRCINV and shifts right.
  With POLY_SEL=CRC-32, REFL=1, CRCINV=1, ONES init you get exactly the IEEE 802.3 FCS. CRC-16/USB is the same with POLY_SEL=1.
- **POLY_SEL ROM** replaces the 32-FF POLY register (left-aligned values):
  0 CRC-32 0x04C11DB7, 1 CRC-16 0x8005, 2 CCITT 0x1021, 3 CRC-15/CAN 0x4599, 4 CRC-5/USB 0x05, 5 CRC-8 0x07, 6 CRC-7 0x09, 7 PRBS31.
- **Codec:** NRZ, NRZI (0 = toggle), MAN = 802.3 (half0 = ~b, half1 = b). DMAN is dropped (no target needs it). DIFF works as in v1, but only on codec writes; SET writes pins directly.
- **K bit-clock** (CK_PIN, CPOL/CPHA in CFG; half = `1+DELAY` ticks):
  - CPHA=0: h0 OUT<=b, CK<=CPOL; h1 CK<=~CPOL, sample. CPHA=1: h0 CK<=~CPOL, OUT<=b; h1 CK<=CPOL, sample.
  - The BE returns CK to CPOL at the end of h1 or when idle. Duty is 50%, and Mode 0 gets a 1-half setup before the first edge.
  - If OD_MASK[CK_PIN]=1 (I2C SCL), h1 stretches until PINS_F[CK_PIN]==1 (clock stretching). SPI/JTAG/I2C use K; side-set is **deleted**.
- **Input path:** FASTIN[p] skips the 3-tap majority for p (2-FF sync only, 2-clk latency). Use it only for clocked inputs under K.
  `I` latches the synced pin 2+ISKEW clks after the sample point, i.e. the pin value ISKEW (0..3) clks after it; ISKEW>0 absorbs slave tCO at Fclk/2.
- **CAN bit timing:** a slot = `1+DELAY` tq (1 tq = DIV+1 clks).
  - `SHIFT O I` drives at tq 0 and samples at tq **SP** (CFG). ARB_LOST is checked at SP.
  - On ARB_LOST: the BE forces out=recessive(1) on *any* pin type, aborts the SHIFT's remaining bits, and retires.
  - RSYNC_EN: rec->dom edge seen while out=1 at tq e (1..DELAY): if e<=SP, the bit is lengthened by min(e,SJW). Otherwise it is shortened by min(DELAY+1-e,SJW). Hard sync comes from `wait ... s edge` at SOF.
- **ena:** run/issue is gated with `ena`; `uio_oe` is 0 when `ena`=0.

## 4. CFG (host-only, write-protected while ARMED; same S1-S5 invariants)

- **CFG0** is unchanged: DIV[15:0], OD_MASK[23:16], WDT[31:24].
- **CFG1** (was POLY) is POLY_SEL[2:0] REFL[3] CRCINV[4] SP[7:5] SJW[9:8] ISKEW[11:10] FASTIN[19:12] (20 bits, saves 12 FF).
- **CFG2:** OUT_PIN[2:0] IN_PIN[5:3] CK_PIN[8:6] RSYNC_PIN[11:9] RL_MAX[14:12] CPOL[15] MSB_FIRST[16] CODEC[18:17]
  DIFF[19] RL_ONES[20] ARB_EN[21] WDT_HALT[22] RSYNC_EN[23] CPHA[24] LATE_HALT[25]
- **Readback:** 3 = STATUS (+LATE, STFERR), 4 = {X,Y,SR,ISR}, 5 = LFSR, 7 = DR. Index 6 is dropped (MBOX is in STATUS).

## 5. Area / Fmax impact (IHP sg13cmos5l; dfrbpq_1 49.0, latch dlhrq_1 27.2, mux2 18.1 um2)
| Change | dFF | d um2 (est.) |
|---|---|---|
| MOV ALU 8->4 fn, src/dst cleanup | 0 | -2.0k |
| Delete side-set, POUT writers 5->2 (BE, SET) | -4 | -1.2k |
| JMP 16->8xINV, drop X==Y and RL_HIT | 0 | -0.5k |
| POLY 32 FF -> POLY_SEL ROM, CFG1 shrink | -12 | -1.9k |
| Drop DMAN, WD 16->12, readback idx 6 | -4 | -1.1k |
| + REFL mirror mux (32 mux2) | 0 | +0.6k |
| + ISR, ISKEW taps, FASTIN | +12 | +0.9k |
| + BE sequencer (N cnt, half, stuff pend, retire, LATE, STFERR) | +7 | +0.9k |
| + K clock gen / stretch, CAN SP/SJW resync | +3 | +0.7k |
| **Net (committed)** | **+2** | **-3.6k -> ~90.5k total** |
| Lever A: CFG0-2 as latches (dlhrq_1) written only while DISARMED (needs STA latch rules) | (76 latches) | -2.4k |
| Lever B: no IR_PAIR; decode straight from sram_q (refetch after LD/host read) | -32 | -2.0k, **Fmax risk** |
| Lever C: per-pin majority only on RSYNC/host pins (FASTIN-by-default elsewhere) | -14 | -0.9k |

**Honest status:** committed ~90.5k, with levers A+C ~87k. **<80k needs ~14.6k cut from 44.6k logic; I cannot account for that yet.**
Request: synth with `hierarchy -keep` (core/host/BE/sync) to target the measured 24.8k comb; my guess for the next ~4-5k is host readback/HBUF + SRAM addr/data muxes.

**Fmax:** v1 = 180.4 MHz, zero margin. Removed: 8-fn ALU, 16-way cond mux, 5-way POUT mux (likely critical IR->decode->X/Y/SR/POUT cones).
Added terms are off that cone (issue = `paced ? TICK&slot_end : 1`; REFL mux 2 gates deep in the LFSR D-path). Estimate **195-210 MHz slow**
(unverified). Keep IR_PAIR (reject lever B) unless the breakdown shows >1 ns slack on sram_q->decode.

## 6. Proof-of-concept snippets (v2 syntax: `[d]` = DELAY, `nK` = K bits)

**SPI Mode 0 / Mode 1 at Fclk/2.** DIV=0, CK_PIN=0 (SCK), OUT_PIN=1, IN_PIN=2, FASTIN=0x04, ISKEW=1, MSB_FIRST=1. Mode = CFG2.CPHA, and the code is the same for both modes.
```
        set  clr 0x01            ; SCK=CPOL(0)
        set  oe_set 0x0B         ; SCK MOSI CS_n out (CS_n=P3 high from reset)
        ld   [txw]               ; DR = tx3 tx2 tx1 tx0
        ldi  y, 3
        set  clr 0x08            ; CS_n low on a slot edge (tCSS = 1 clk + 1 half)
byte:   mov  sr, dr.lo           ; next TX byte
        shift o i k n8           ; 8 bits, SCK period = 2 clk, 50% duty, no LFSR hack
        mov  dr, isr             ; DR <= {rx, DR[31:8]}  (after 4: rx3..rx0)
        jmp  y--, byte           ; inter-byte gap ~3 clk, SCK parked at CPOL (legal)
        st   dr, [rxw]
        set  high 0x08           ; CS_n high after the trailing edge (HALT drains)
        sys  halt
```
Mode 0: MOSI set up one half before the rising edge. Mode 1: MOSI on rising, MISO sampled falling. In-byte bits exactly 2 clk.

**10BASE-T, IEEE 802.3** @180 MHz. DIV=8 (1 tick = 50 ns = half bit), CODEC=MAN, DIFF, OUT_PIN=0 (TD+), MSB_FIRST=0, POLY_SEL=0, REFL=1, CRCINV=1.
```
        set  clr 0x03
        set  oe_set 0x03
        sys  lfsr_ones           ; 0xFFFFFFFF
        ldi  y, 6
pre:    ldi  sr, 0x55            ; budget 17 clk/byte-end, uses ~3
        shift o n8               ; 7x 0x55 (no pre-inversion: codec is 802.3)
        jmp  y--, pre
        ldi  sr, 0xD5
        shift o n8               ; SFD
        ldi  x, 0
        ldi  y, NB-1
dat:    ld   [x+buf]+            ; ~7 clk incl. fetch bubbles < 17
        mov  sr, dr.lo
        shift o c n8             ; LSB-first, CRC-fed (reflected)
        jmp  y--, dat
        shift o n8 crc           ; FCS = ~CRC, bit0 first: 4x8 = 32 bits
        shift o n8 crc
        shift o n8 crc
        shift o n8 crc
        set  high 0x01 [5]       ; TP_IDL: TD+ high 300 ns (P1 low from codec)
        set  clr 0x03            ; idle (0 V differential)
        sys  halt                ; NLP loop: set high 0x01 [1] (100 ns) + 16 ms clk loop
```
Every bit is 18 clks, which is exact at 180 MHz (clk must be a multiple of 20 MHz).

**USB LS DATA0.** DIV=119 (1.5 Mb/s @180 MHz), OUT_PIN=1 (D-) with DIFF (D+ = ~D-), CODEC=NRZI, RL_ONES=1, RL_MAX=6, MSB_FIRST=0, POLY_SEL=1, REFL=1, CRCINV=1.
```
        set  clr 0x01            ; J (LS): D+=0, D-=1
        set  oe_set 0x03
        sys  lfsr_ones           ; 0x0000FFFF (ONES(16), mirrored)
        sys  rlclr
        ldi  sr, 0x80
        shift o s n8             ; SYNC, stuff counter starts here
        ldi  sr, 0xC3
        shift o s n8             ; PID DATA0
        ldi  x, 0
        ldi  y, NBYTES-1
dby:    ld   [x+payload]+
        mov  sr, dr.lo
        shift o c s n8           ; hardware stuff: a stuff bit is one bit wide, like any other bit
        jmp  y--, dby
        shift o s n8 crc         ; CRC16 ~LSB-first, stuffed
        shift o s n8 crc
        set  clr 0x03 [1]        ; SE0 exactly 2 bit times, on a bit boundary
        set  high 0x02           ; J 1 bit (D-=1)
        set  oe_clr 0x03         ; release to pull-up idle
        sys  halt
```
That is 19 instructions instead of 176. The whole packet is on a single bit grid.

**CAN 500 kb/s, uniform 8-tq bit.** DIV=44 (tq = 250 ns), every SHIFT has [7]. SP=5 (75%), SJW=1, TXD=P0 push-pull, IN_PIN=1 (RXD), CODEC=NRZ, MSB_FIRST=1, RL_MAX=5, RL_ONES=0, ARB_EN, RSYNC_EN, RSYNC_PIN=1, POLY_SEL=3, REFL=0, CRCINV=0.
```
        sys  clrf
        sys  lfsr0
        sys  rlclr
        shift o i c s n1 [7] zero ; SOF (SRC=const0), dominant
        ldi  sr, 0x20
        shift o i c s n8 [7]     ; ID[10:3], ARB checked at SP each bit
        jmp  arb, lost           ; 90-clk budget after SP covers ldi/jmp/ld
        ldi  sr, 0x00            ; ID[2:0]=000 RTR IDE r0 DLC[3:2]=00
        shift o i c s n8 [7]
        jmp  arb, lost
        ldi  sr, 0x40
        shift o i c s n2 [7]     ; DLC[1:0] = 01
        ld   [data]
        mov  sr, dr.lo
        shift o i c s n8 [7]     ; data byte
        shift o i s n8 [7] crc   ; CRC15 bits 14..7  (stuffed, not CRC-fed)
        shift o i s n7 [7] crc   ; CRC15 bits 6..0 (+ trailing stuff bit if due)
        shift o n1 [7] one       ; CRC delimiter (recessive, no stuff)
        shift i n1 [7]           ; ACK slot: TXD holds 1, no ARB check (O=0)
        jmp  lb1, noack
        shift o n8 [7] one       ; ACK delim + 7 EOF
        sys  halt                ; lost/noack: mov mbox (as v1) + halt
```
Every bit, stuff bits included, is 8 tq = 360 clks, with the sample at 75%. Control code runs only inside the 2-tq tail (~90 clks).

## 7. Open questions for cross-review
(1) POLY_SEL ROM OK, or keep custom POLY (+29 FF)? (2) N max 8 enough, or 16/32 with DR autopull (+0.4k)?
(3) LATE_HALT=1 at reset? (4) Who fixes the tb Manchester and USB-J conventions?

## 8. Round 2: answers to codex-isa (supersedes §2-§5 where they conflict)

**(1) CRC: conceded and adopted.** I re-ran Codex's identity myself. Left-shift Galois, LSB-first octets, init FFFFFFFF, sending ~R[31] first
gives zlib's 9812E8C6 on the 60-byte frame and CBF43926 on "123456789". CRC-16/USB (init FFFF0000) gives B4C8. So my flaw-2 premise was wrong.
v1's Ethernet bug is the Manchester pre-inversion feeding inverted bits to the CRC (plus V=0), not the LFSR.
- **REFL is deleted** (-0.6k). SRC=CRC sends R[31]^CRCINV.
- **POLY_SEL ROM is withdrawn.** A tap table is a protocol profile, which breaks rule (5).
- POLY[31:0] stays **writable**, built as latches (lever A).
- LFSR init: SYS 4/5 (0, ~0) plus the v1 MOV dst LFSR byte-push (DST 5), e.g. `mov lfsr,ff ×2, 0 ×2` = FFFF0000. ONES(n) is dropped.

**(2) JTAG TMS=1 on the final bit: no new opcode needed.** SET is already paced.
- I add **SET.Z (DELAY=7)**: a zero-length SET whose pin write is merged into h0 of the next paced op's first bit. That is Codex's one-shot SETSIDE with no opcode.
- Shift-DR exit: `shift o i k n7` / `set.z high TMS` / `shift o i k n1`. TMS and the last TDI change on the same falling half, one half before the TCK rise.
  TCK runs uninterrupted at Fclk/2 if issue meets the budget; on a miss TCK parks low (1149.1 allows). Codex's hold-by-default SETSIDE equals SET.Z.

**(3) Aborts: one orthogonal mechanism instead of per-protocol vectors.**
- The BE aborts the current SHIFT or WAIT on any enabled **line event**. The event sets cause and bit count in new **MOV SRC 7 = BESTAT**
  {cause[3:0], bits_done[3:0]} (the 0x00 constant moves to LDI). JMP COND 6 becomes **ABORT** (any cause); ARB_LOST is cause 1.
- Causes: 1 ARB, 2 BITERR, 3 STFERR, 4 SE0, 5 START, 6 STOP, 7 LATE, 8 WDT. A partial ISR is kept, so dribble bits are discardable by count.
- **USB-LS RX EOP:** with CODEC=NRZI and DIFF, both pair pins low at a bit sample point means cause SE0. A legal 670 ns LS EOP covers at least one centre (bit = 667 ns).
  The firmware gets the whole-byte count from bits_done and the bytes it stored.
- **I²C slave START/Sr/STOP:** CFG2 **SSD_EN[26]**. An SDA (IN_PIN) edge seen while SCL (CK_PIN) is filtered high gives START (fall) or STOP (rise).
  It aborts any SHIFT or WAIT, releases SDA (POUT[OUT_PIN]<=1), and is latched even when idle.
  A slave clocks from SCL with CFG2 **CKEXT[27]** (K samples on the external CK edge instead of generating it). This also gives an SPI slave.
- **Per-field ARB:** SYS 11 **ARBON** / 12 **ARBOFF**, scoped by instructions with zero encoding cost. O&I mismatch with ARBON gives ARB (release and abort).
  Outside ARBON it gives BITERR. The ACK slot is `arboff` + `shift i` (O=0), so a dominant ACK can never set ARB_LOST.
  `jmp abort,lost` + `mov x,bestat` then splits loss from error. An RX of the winner continues from the preserved ISR and LFSR.

**(4) Safety: all three accepted.**
- **ARM after DISARM:** CRC_ACC no longer hashes WR nibbles. ARM starts a **readback walker**: HA 00..7F, then CFG0-2, CRC-16/CCITT bit-serial over sram_q,
  4,192 clks = 23 µs. ARMED is set only if the CRC equals the argument. It binds the actual image and config, not the write history. CODE/CFG writes during the walk set ERR.
  Cost: 1-bit-serial CRC (16 FF, 3 XOR, already present) + 5-bit bit counter; HA is reused. Smaller than v1's nibble-parallel CRC.
- **RUN race:** RUN is legal only when RUN=0 and no SRAM op is in flight. Otherwise ERR.
  A 1-bit **fetch epoch** toggles on RUN/STOP, and IR loads only if the tag matches, so a stale `rd_ir` cannot restore IR_OK.
  RUN clears RL, RL_LAST, NRZI level, ISR, BE state and sticky flags.
- **CLEAR restoring drive:** drive intent is never masked by flags. ARB/BITERR/FAULT **write** POUT[OUT_PIN]<=1 (recessive; this also covers push-pull CAN TXD),
  and FAULT also clears POE. CLR/CLRF clear flags only, so drive comes back only through a new paced op.
  OE = ena & ARMED & RUN-or-hold & POE/OD rule.

**(5) Single netlist, <80k with >=180 MHz.** Codex is right that the number is 30.5k for *everything* except the macro, including hold buffers, on one routed netlist.
I also reject Codex's design on the same rule. SEED(profile), ARM_RX(profile), LINE USB-J/K/SE0 symbols and the CFG "profile" selector are hardcoded protocol profiles.
Leanest orthogonal ISA = §2 encodings with these changes:

| Change vs v1 | FF | est. µm² |
|---|---:|---:|
| DR 32 -> 8 (byte datapath; data in word[7:0], engine ST zero-fills) | -24 | -1.6k |
| CFG0-2 (88 bits incl. writable POLY) as latches, write only when DISARMED | 88 latches | -2.9k |
| Bit-serial ARM walker replaces nibble-parallel CRC_ACC path | 0 | -0.4k |
| Readback = STATUS, LFSR, MBOX only; other state via firmware ST | 0 | -0.8k |
| 3-tap majority -> 2-FF + agree-of-2 (still rejects 1-clk glitches) | -9 | -0.6k |
| PRE 16 -> 12 + 2-bit power-of-two prescale (UART 9600 still exact enough) | -2 | -0.2k |
| MOV ALU 4 fn, JMP 8xINV, no side-set, no DMAN, no REFL (§5 rows) | -8 | -5.4k |
| + BE (ISR, slot/N/half/stuff, BESTAT, SSD, CKEXT, epoch) | +26 | +2.6k |

- **Sum: -9.3k -> ~35k logic, ~85k total. That still misses 80k by ~5k.** Budget view: ~300 FF (14.7k) + 88 latches (2.4k) = 17.1k seq leaves comb <= 11.9k + hold <= 1.5k,
  half of v1's 24.8k comb. Not likely without measurement. Gate: synth BE + core alone next round and drop features until comb <= 12k.
- Fmax on the *same* netlist: keep IR_PAIR (sram_q never feeds decode); one-hot op decode registered with IR; the BE pin path (slot_end -> POUT) stays off the CPU cone.
  Hold: short paths are the sync chains and latch->FF CFG; CFG is static while ARMED, so constrain those false/multicycle instead of buffering.

## 9. Round 3: 60/120 MHz, 8x4 tiles, multi-core, FF-only (supersedes §5 and §8(5))

**Re-baseline.** 60 MHz typ / 120 MHz max (8.33 ns): close STA at 120 MHz slow. Latches banned, so the CFG-latch lever is withdrawn. Area is no longer binding; spend it on parallelism and debug.

| Protocol | @60 MHz | @120 MHz |
|---|---|---|
| 10BASE-T half-bit | 3 clk | 6 clk |
| USB-LS bit | 40 clk | 80 clk |
| CAN 1M / 500k bit | 60 / 120 clk | 120 / 240 clk |
| SPI Fclk/2 | 30 MHz | 60 MHz |
| UART 115200 | DIV=520, -0.03% | DIV=1041, -0.03% |

At 60 MHz an Ethernet byte-end budget is only 5 clk. Per-byte software refill (ld+mov+jmp+bubbles ≈ 6-7 clk) goes LATE, so the **BE must stream** (see STREAM below).

**(1) Topology: 4 cores × 1P_512x16, one private macro each.**

| Option | SRAM µm² | Code per core | Cores | q slack @120 (8.33 - t_acc) | Verdict |
|---|---:|---|---:|---:|---|
| **4× 512x16** | 181.2k | 512 instr | 4 | 1.77 ns | **pick** |
| 4× 256x32 | 198.0k | 256 instr + 128 w | 4 | 2.89 ns | 417 µm-wide macros ×4 are a hard floorplan, same KB |
| 2× 512x32 | 159.4k | 1024 instr | 2 | 1.64 ns | only 2 simultaneous protocols |
| 2× 1024x32 | 280.4k | 2048 instr | 2 | 0.78 ns | rejected: <0.5 ns after setup and skew at 120 |
| 8× 512x16 | 362.4k | 512 instr | 8 | 1.77 ns | rejected: logic + SRAM ≈ 0.75 mm² cells, and only 8 shared pins |

- Why 4: TT gives only **8 bidir pins**, so 4 cores × 2-4 pins (UART+SPI+I²C+JTAG at once) saturates them. Private macros mean zero cross-core port contention, and each core keeps its timing guarantees on its own.
- 16-bit words are 1 instruction per word: no IR_PAIR mux. Fetch is every clk, with the branch target computed in-cycle (fits 8.33 ns), so control code costs 1 clk/instr and LD/ST 2.
  CODE_TOP (host CFG, 9 bits) splits code from data; JMP TARGET grows to 9 bits (old RSV bit 8).
- **Area est.:** core ≈ 42k (lean v2 35k + STREAM 1.5k + debug 2.5k + cycle counter 2k + mailbox/event 1k) × 4 = 168k, SRAM 181k,
  shared host/ownership/LA ≈ 15k + LA macro 45.3k. **≈ 410k cell µm², about 41% of 1 mm².**
- **Fit (open):** 512x16 is 237×191 µm. Placing 4 (+1 LA) along the long edge needs the real TT-IHP 8x4 outline and macro halos. I have not verified it.

**(2) Per-core hot reprogram and resident switching.**
- Host command **0xD CORE c** (1 nibble; c=F means broadcast) targets ADDR/WR/RD/ARM/RUN/STOP/DISARM at core c. Each core has its own ARMED, WP and ARM readback walker
  (512×16 bits + CFG ≈ 8.3k clk = 138 µs @60 MHz). Reprogramming core c never stalls cores ≠ c, because the SRAMs and host-port arbitration are per core.
- **0xE 0 RUN_AT pc[8:0]**: start core c at any PC inside its armed code without re-ARM. Several resident programs can share one image (UART @0x000, SPI @0x100, ...).
- **SYS 15 EXT/LOADCFG k**: the engine loads CFG0-2 from config record k (6 words at CFGBASE+6k) *inside the CRC-covered code region*. Config travels with the image, cannot change while ARMED, and needs a BE-idle drain first.
  Pin ownership and OD_MASK are **not** in the record; they stay host-only (see 3).
- Host **DATA** writes to a running core are still allowed (the engine has port priority). That makes live parameter and buffer updates possible.

**(3) Multi-core pin safety, snooping, and sync.**
- **OWN[p] = {mode[1:0], core[1:0]}**, host-only, written only while the old and new owner are both stopped.
  Modes: 0 unowned (Hi-Z), 1 push-pull exclusive (only `core` reaches pad p), 2 shared-OD (any core may pull low: OE = OR of pull intents, data 0).
- Shorts are impossible by construction: a push-pull pad has exactly one driver mux select, and shared-OD can only sink.
- A non-owner write to POUT/POE[p] is dropped and sets sticky **XFAULT** (core and pin in debug status). STOP/fault of core c releases only c's pins.
- **Snoop is read-only and global.** One shared sync+filter per pad feeds every core's PINS_F, so all cores see the same filtered pad value on the same clock. There is no path from a core to another core's POUT/POE/CFG.
- **Mailbox:**
  - Each core has XOUT[c] (8b, MOV DST 6). Any core reads `xin[Y[1:0]]` (MOV SRC 6; LFSR-byte read dropped, CRC_Z covers RX checks).
  - SYS 14 SIGNAL arg[3:0] sets EV[target][self]. `wait ev n` (WAIT HOST bit becomes EV, PIN = source 0-3, 4 = host doorbell) consumes it. JMP COND 7 = EV-pending.
- **Lockstep:** host **0xE 1 RUNM mask** starts several cores on one clk with PRE phases equal. CFG **TICKSRC** lets a core use core k's TICK, so e.g. a 2-core SPI slave+master or MII-style pair stays phase-locked.

**STREAM (BE DMA, needed at 60 MHz).** SYS 13 arg[8:0] = {RX, C, S, K, O, I, DELAY[2:0]}.
- Shifts Y+1 bytes from or to DATA words at X (2 bytes/word, LSB byte first). The BE reads or writes SRAM itself with port priority (one access per 16 bits; CPU stalls 1 clk).
- X/Y belong to the stream until it ends (a CPU write faults). At the end X = next address and Y = remaining (0, or more on ABORT).
- The CPU keeps running; the next paced op or `sys drain` waits for it. Ethernet @60 MHz: `stream o c` (60 B) then `shift o n8 crc`×4, issued back-to-back on the slot grid.

**(4) User-facing reprogrammability.**
- **Debug per core** (host 0xE subops):
  - HALT/RESUME/STEP (a paced-op step completes its slot; pins stay owned). 2 PC breakpoints + 1 ST watchpoint; break on ABORT or LATE.
  - Full register read (debug mux over PC/X/Y/SR/ISR/DR/LFSR/BESTAT/flags) and a 32-bit cycle counter.
  - **MINSLACK**: the smallest budget remainder seen (clk) since RUN, which shows how close each program runs to LATE.
- **Logic analyser:** a shared 5th macro (512x16) samples {P[7:0], ui_in[7:6], RUN[3:0], MARK[1:0]}.
  Modes: every N clk, or on-change with a 16-bit delta-time word. Trigger on pin mask/value, any core's SYS EXT MARK, or a fault. The host reads it over the nibble port.
  Users see their own wire waveforms and core activity without a scope. That is the single biggest debug win, at ~50k µm².
- **Toolchain:**
  - The v2 assembler statically proves the slot budget on every path (clk count between paced ops ≤ `(DIV+1)(1+DELAY)×halves - 1`) and rejects otherwise.
  - Image format: version, CODE_TOP, CFG records, named entry points, CRC.
  - A cycle-exact Python model is shared by the assembler, the tb and an RP2350 MicroPython host lib (load/arm/run_at/peek/LA dump).
  - Standard library: UART, SPI-M/S, I²C-M/S, JTAG, USB-LS TX, CAN, 10BASE-T TX, each with a golden wire checker independent of the instruction timeline (per Codex's evidence-gap point).
- **Open:** (a) TT-IHP 8x4 outline for the macro floorplan; (b) whether the LA macro beats a 5th core; (c) does 120 MHz slow STA hold with the in-cycle branch→SRAM-address path (est. ~5 ns + 0.4 ns setup)?
