# PE-256 v2 counter-proposal

**Decision for the roundtable.** Give wire transitions their own clocked sequencer. Let firmware queue a field, branch, access SRAM and prepare the next field while the current one is on the wire. Keep electrical polarity downstream of CRC and stuffing. Require area, hold and setup to pass on the same physical implementation.

## What v1 actually sends

I ran all nine v1 images with the checked-in assembler and simulator. All nine existing tests pass. Re-running at the header dividers below gives these integer system-clock intervals. SPI counts actual SCK edges within asserted CS. The other rows use successive output SHIFT launches to expose the duration of each programmed cell, including identical consecutive symbols.

| Program and v1 setup at 180 MHz | Required | Observed distinct intervals |
|---|---:|---|
| SPI, DIV=0, CPHA=0 / CPHA=1, either CPOL | 1 clock per half-cycle | 2,3 / 1,4 |
| Ethernet, DIV=8 | 18 clocks per bit | 18,27,36,45,54 |
| USB LS, DIV=119 | 120 clocks per bit | 120,240,360,480,720,840 |
| CAN, DIV=179, 1 Mbit/s | 180 clocks per bit | 180,360,540,720,900,1080,1260 |

- **Issue and side-set.** Every JMP, LD, MOV and stuff decision spends wire time. At DIV=0 a cross-word fetch adds a bubble, indexed LD/ST can take three clocks across a pair. Alignment changes timing. Omitted SIDE encodes an active zero on JMP/WAIT/SHIFT/MOV/SYS. A stalled WAIT changes the side pin before retirement. SIDE wins a collision with data or its differential mate. MID shares that write path and can be overwritten on the very tick it should toggle. See RTL lines 128–136, 187–190, 247–264.
- **Receive timing.** The common synchronizer/majority path has several clocks of age, input-phase uncertainty and bandwidth loss. A filtered pin read at a launch edge observes an older symbol. WAIT EDGE must first see the opposite level *during that WAIT*. It can miss a transition across a fetch or branch. RSYNC reloads PRE on either edge regardless of phase or role, including one's own edges. It can starve ticks, the WAIT watchdog and Manchester MID. PPREV is only updated by encoded input and lacks an SOP seed. Manchester RX accepts a static second-half level even if the mandatory mid-bit transition never occurred. DMAN additionally needs a known previous first-half level for its first decoded bit.
- **SPI and JTAG.** SPI CPHA=0 changes MOSI on its sampling edge, including the first bit. CPHA=1 uses four LFSR loads as a second TX register. Tied-high MISO and an edge-count lower bound hide both the return-path error and unequal widths. In JTAG, TDI changes on the rising capture edge, and TDO passes through the stale filter. Test the TAP state, shifted data, final TMS=1 bit and falling-edge TDO peer.
- **Ethernet.** The RTL's normal Manchester pair [~b,b] already has IEEE polarity for a positive TD+ convention. The program pre-inverts bytes to suit a reversed checker and feeds the inverted values to CRC. Changing polynomial alone cannot fix that. It emits a two-byte runt without DA/SA/Length-or-Type/pad, omits valid end-of-transmission/idle, link integrity and IFG handling, and specifies no integrated RX/CDR or collision path. The Python and RTL tests reconstruct v1's inverted CRC.
- **USB LS.** With P0=D+, P1=D−, v1 calls (1,0) J, enables both reset-high outputs (SE1), and HALTs driving its final J indefinitely. Stuff branches execute ordinary SHIFT O, consuming the next SR bit instead of inserting literal zero while preserving the logical source. Stuff at a field/EOP boundary matters. The example has one fixed DATA0 packet. It gives no RX packet acquisition, differential state qualification, PID check, token/data CRC selection during a run, destuff/error/dribble handling or bus turnaround.
- **CAN.** SHIFT I checks previous POUT and a delayed input irrespective of field. A real dominant ACK to our recessive ACK slot sets ARB_LOST. idB extends arbitration checks into control/DLC. Stuff cells lack a sample decision of their own. Loss halts instead of receiving the winner, data-bit monitoring and error signaling are missing, and the NACK path transmits an ordinary ending. LFSR and run history assume a fresh reset, intermission/retry, error confinement, remote and extended frames are absent. Tying TX to an ideal pulled-up bus bypasses transceiver RXD and loop delay.
- **I²C master.** DIV=0 gives nanosecond-scale START/STOP/setup/high times at target clk. START ignores bus-free qualification. Most transmitted ones are never arbitrated, global checking would confuse ACK with loss, and a non-halting stretch timeout falls through as if SCL rose. Releasing SCL requires measuring high time from the *observed* rise. A low-high excursion can also be missed if the previous filtered high is still visible. Unspecified SIDE_EN must be zero for these images to avoid unintended SCL pulls.
- **I²C EEPROM.** SCL-high/SDA-low level polling is not a START detector. After address mismatch it can treat another device's data as an address. ACK can pull SDA during the eighth high phase. STOP is inferred from silence, repeated START is lost, the tests insert 800 idle clocks, and no stretch protects slow servicing. Pointer indexing wraps through 128 words, can overwrite pointer word 0x9F, and sequential reads do not persist the advanced pointer. Four nominal initialization words follow 0x9F instead of the first twelve EEPROM locations.
- **UART.** TX's extended stop is legal, but DIV=0 fetch bubbles affect data bits. RX samples the start center without rejecting a false start. Delayed stop checking, memory and loop instructions miss a legal immediately following start. The Python peer adds 96 idle clocks at 16 clocks/bit. HALT/error paths and reruns can expose stale MBOX and flags.
- **Release and restart.** OD data is indeed clamped low. Its OE ignores POE, and clearing ARB_LOST can re-enable old dominant intent. HALT holds outputs, ena is ignored, and the global kill misses push-pull CAN TXD. RUN while active can race an outstanding fetch (rd_ir restores ir_ok after RUN clears it) and retains protocol history. STOP does not cancel same-edge stores. Host CLR wins over newly detected faults. The WAIT-only watchdog can be disabled and never bounds a drive loop.
- **ARM.** CRC_ACC covers the WR nibble history. After DISARM, ARM FFFF accepts untouched SRAM. An interrupted WR contributes nibbles that never committed, and neither actual addresses nor configuration are bound. Checksumming code is useful for detecting accidental corruption only. Test partial/reordered loads, STOP/RUN races and output state when clearing flags.
- **Evidence gap.** E6–E8 in tb_pe256.v sample external pins at tables of instruction-derived timestamps. E6 drops the designated stuff bit without checking its value. An independent peer has only physical transitions and a clock. The tables above explain how the existing 9/9 result can coexist with wire failures.

## Proposed 16-bit encoding

Each row concatenates the displayed fields from bit 15 to bit 0. Suffixes give widths. Unassigned values and nonzero reserved fields fault and release pins. Two instructions per word, low half first, PC wraps modulo 256. Data offsets index words 0x80–0xFF. Host/program v2 images carry a distinct version.

| Opcode [15:12] | Payload [11:0] | Operation |
|---|---|---|
| 0 | fn4 arg8 | SYS as below |
| 1 | dst2 00 imm8 | LDI |
| 2 | fn3 dst2 src2 00000 | ALU copy, XOR, AND, OR, ADD, SUB, bit-reverse, compare (fn=0..7). Z reflects result, compare suppresses write |
| 3 | cond4 target8 | Absolute branch |
| 4 | store1 post1 idx1 00 off7 | Load/store A at off+(idx?X:0) modulo 128, post increments X after commit |
| 5 | act2 pin3 0000000 | GPIO low, high, release, read-into-A. Low/high set value and OE atomically |
| 6 | event4 arg8 | WAIT event in CPU clocks, independent of the bit clock |
| 7 | src3 cap1 crc1 stuff1 arb1 count5 | FIELD, count+1 logical bits. Sequence can span SRAM code words |
| 8 | sym4 count8 | LINE, hold one physical symbol for count+1 complete cells |
| 9 | dir2 crc1 stuff1 count8 | BYTES, count+1 contiguous bytes at X[6:0], snapshot X, modulo 128. Counts above 128 require a valid streaming handoff. dir=0 TX, 1 RX, 2 in-place duplex, 3 reserved |
| A | 0000 target8 | SETV, enable events and set handler PC (RUN starts with vector disabled) |
| B–F | — | Reserved |

Scalar registers 0..3 are A, X, Y, E (read-only event detail as ALU source). Branch conditions 0..15 are always, Z, !Z, --X!=0, --Y!=0, last=0, last=1, ARB_LOST, error, RXready, EOP, CRC residue valid, START, STOP, wire idle, host doorbell. Decrement conditions test the post-decremented 8-bit value.

SYS fn 0..12 are NOP, HALT-release, IRQ, CLEAR-status, SEED(profile), TAKE(A←received field), FINISH(queue a clean end), ARM_RX(profile edge), FEED(A, arg+1 wire-order bits), GETCOUNT(A←whole RX bytes), REJOIN, SETSIDE, and FENCE_LOW. SEED indices 0..4 select Ethernet, USB16, USB5, CAN and boot CCITT. TAKE waits for a result. FENCE_LOW is an I²C-only queued boundary that holds SCL low, preserves SDA and returns GPIO ownership to the CPU. FEED allows arg=0..7 only. SEED atomically selects CRC tap mask and init while no field uses CRC. SETSIDE sets a one-shot hold/low/high/release action (arg 0..3), snapshotted by the following FIELD/BYTES and applied on its first setup edge. A descriptor without SETSIDE holds the side pin. Unused args zero. ARM_RX arg 0..3 selects UART falling start, USB SOP, CAN SOF or Ethernet carrier/preamble and primes the next field/byte command before any sample. FINISH drains the preceding field including owed stuff and applies the profile idle/release. Idle CPU HALT cancels output authorization.

WAIT events 0..9 are clocks (arg+1), qualified low, high, falling, rising (arg=pin), START, STOP, RXready, sequencer idle and doorbell. Event edges latch continuously while armed and clear on consume. I²C START/STOP vectors preempt any slave field or WAIT, release SDA, discard partial byte and acknowledge state, and preserve the EEPROM pointer. For simultaneous START/STOP changes, an ordered qualified transition determines the bus event. A timeout on a selected transaction WAIT reports error and releases, with no success retirement.

FIELD sources 0..4 are A snapshot, constant 0, constant 1, CRC output, listen (recessive/Hi-Z for that profile). 5..7 reserved. FIELD with source A or CAP=1 supports up to eight bits. CRC drain implies crc=0. MSB-first short fields are left-aligned in A, LSB-first start at bit 0. CAP collects in wire order, publishes the low n-bit value with conventional byte orientation, and leaves last sampled bit for branches. TAKE consumes one result. Unread overwrite raises overrun. CRC selects one fold per accepted logical bit, using sampled data for RX/CAN, otherwise TX payload. CRC source drains only on a non-stuff cell. ARB applies only to the marked arbitration bits. ACK uses listen+capture with ARB=0.

LINE symbols 0..7 are low, high, Z, USB J, USB K, USB SE0, Ethernet idle request, and I²C low-clock hold. The profile selects pin ownership. Illegal profile/symbol combinations fault. LINE bypasses CRC and stuffing after any owed final stuff cell. Descriptor acceptance captures data and flags, with one active and one pending command. With an empty sequencer the first TX descriptor starts after prefill. ARM_RX holds RX start for SOP. An already decoded command stalled on a full slot can enter on the clock the old pending slot is consumed. A full pending slot stalls only the scalar issuer. GPIO to an owned wire pin faults. Underflow inside a live transaction or RX overflow records a sticky error, cancels pending drive, and releases safely. It never repeats the old bit as padding. FINISH is an explicit queued sentinel and needs no extra cell.

Host config set before ARM fixes profile (GPIO/NRZ, SPI, JTAG, Manchester, USB-LS, CAN, I²C master, I²C slave), pin mapping, OD policy, bit order, CPOL/CPHA, and timing. The timing word uses [31:22] Q−1, [21:17] N−1, [16:12] S−1, [11:9] J−1, [8:0] reserved. Q=1..1024 system clocks per quantum, N=2..32 quanta per nominal bit, sample after S quanta (1≤S<N), J=1..8 quanta subject to protocol limits. UART can cover lower rates using a host-configured power-of-two prescale on Q. SPI Fclk/2 uses prescale=1. Timing examples below use 180.000 MHz and prescale=1. Source clock tolerance is part of each configuration.

## Clocks, state and memory

- The CPU runs in raw system clocks. At boundary B(k) the sequencer owns the pads until B(k+1)=B(k)+NQ. Sampling and Manchester midpoints use separate phase strobes. Stuff consumes exactly one physical period and zero payload bits. Branches, memory and host traffic contribute zero periods. Only explicit receive phase correction or an external I²C clock changes the nominal schedule. CRC/receive state becomes available at its sample, before the next decision deadline.
- Async RX uses two clocked synchronizer stages on selected inputs, matched differential classification, profile-specific qualification and deterministic pipeline delay. Measure edge and sample in the same delayed domain. Budget residual ±1 clock quantization plus pad, slew, skew and clock offsets. Synchronous SPI/JTAG at Fclk/2 captures the return pin directly in a designated input flop on the sample strobe. Constrain this as a timed I/O interface. The half-cycle budget includes outgoing clock delay, slave tCO, both board paths, skew and receiver setup. 90 MHz requires a peer/board meeting 5.56 ns. Slower peers use larger Q.
- BYTES has an 8-bit next-TX latch and holds a completed RX byte until written. Memory arbitration reserves sequencer transfers, then scalar fetch/data and host slots. At fastest SPI byte k occupies clocks 16k..16k+15. Read k+1 at +2, land macro Q at +3, write completed k−1 at +4. Prefill first byte before CS launch, drain the final RX write before completion. CPU/host cannot delay those slots. In-place reads precede overwrite, later DATA accesses use disjoint buffers or an explicit ownership handoff. An SRAM read landing register precedes any decode or lane selection. The first RX capture occurs on the programmed edge. Pipelined packing must tag the bit index through the final byte.
- For other fields give a firmware schedule a design target of at most four clocks/instruction including fetch/branch and six for a scalar memory operation, with bounded arbitration. In a 1-bit Ethernet field 18 clocks buys at least one queued successor. Byte fields buy 144 clocks. SPI uses autonomous BYTES for sustained duplex rather than software refills every bit. For dynamic inputs the schedule includes the longest handler path and all competing port reservations. The assembler must reject an unfillable timed path or require a longer Q. Empirical average issue rate is insufficient.
- CPU and sequencer share one 32-bit left-shifting CRC datapath. For time-ordered logical bit b, feedback=R[31] XOR b, R=(R<<1) XOR (feedback?P:0), truncated to 32 bits. Width w lives at [31:32−w]. Choose fixed (w,P,init,output-XOR-bit) profiles Ethernet=(32,04C11DB7,FFFFFFFF,1), USB16=(16,80050000,FFFF0000,1), USB5=(5,28000000,F8000000,1), CAN=(15,8B320000,0,0), boot CCITT=(16,10210000,FFFF0000,0). Output R[31] XOR output-XOR-bit then shift left. Ethernet and USB feed LSB-first octets. Bit reversal of this internal state equals the conventional reflected register. No second reflected shifter is required. CAN feeds MSB-first. RX raw good residues are C704DD7B, 800D0000, 60000000 and 00000000 respectively.
- Clear run count, seed NRZI from J, clear partial byte, phase and pending stuff at packet start. Across fields preserve all of them. CAN counts physical equal bits, including a complementary stuff bit as the first member of a new run. USB counts ones, including the final SYNC one. Both validate a predicted stuff bit on RX before discarding it. Stuff never advances source, CRC drain/fold, receive packing, or logical count.
- Safety priority is reset/deselect/DISARM/STOP, fatal error, arbitration inhibition, then ordinary commits. Flush outstanding tags on stop. RUN is legal only from a quiescent armed state with new wire history. OE requires ena, armed, running, per-pin permission and drive intent. OD outputs always present 0 on the data pad. Only a requested low asserts OE. A CAN transceiver's push-pull TXD requires forced **recessive high** or a guaranteed external recessive bias when released. Sticky flags are separate from drive authority. CLEAR cannot restore drive. REJOIN requires observed bus-idle/role conditions and fresh intent. Retain input monitoring after loss.
- Verify the actual disarmed SRAM image in address order with the shared CRC before granting ARM, including version/config or a separate validated config checksum. Exclude host writes during verification and protect code/config until DISARM. Keep host control available during DATA service. Use whole committed host words or byte-enabled complete byte writes and publish buffer ownership last. Physical bus timing, analog pulls, compliant line drivers/receivers, and external termination remain board obligations.

## Wire schedules and falsifiable vectors

The snippets use symbolic operands. FIELD A=xx expands to LDI A,xx then FIELD A. Numbers after '=' are hexadecimal. Counts are decimal. SETV dispatches loss/protocol error/qualified slave START or STOP before the next instruction, exposes E as the event cause, and invalidates stale work. E values 1..5 denote loss, protocol error, START, STOP and deadline/overflow fault (0 = none). A handler can read the interrupted remaining-bit count and captured prefix with GETCOUNT/TAKE in arbitration context. REJOIN arg=0 grants transmitter eligibility only at bus idle. Arg=1 grants receiver ACK only in the validated ACK slot. Adjacent descriptors concatenate, including across byte/CRC boundaries.

**SPI / JTAG.** Configure N=2,Q=1. Assert CS only after CPOL is established, allow specified tCSS/tCSH and CS-high between transactions. Queue BYTES duplex,2 at X (two bytes), then FINISH. The first CPHA=0 datum is on MOSI before the first leading edge. Let L(k)=1+2k, T(k)=2+2k from the predrive clock.

| CPOL,CPHA | Leading edge L(k) | Trailing edge T(k) |
|---|---|---|
| 0,0 | rise, capture k | fall, launch k+1 if present |
| 1,0 | fall, capture k | rise, launch k+1 if present |
| 0,1 | rise, launch k | fall, capture k |
| 1,1 | fall, launch k | rise, capture k |

The last trailing edge restores CPOL. CS stays asserted through the required hold. For TX 0x96,0x3C use a changing MISO peer (e.g. 0x69,0xC3), independently verify MOSI setup/hold and all 32 edges including the byte boundary. JTAG uses CPOL=CPHA=0, TMS on the setup edge via SETSIDE, TDI predrive, TDO on each rising edge. Queue a seven-bit field then a one-bit field with TMS=1 to exit Shift-DR exactly on bit 8.

**10BASE-T.** N=2,Q=9. For bit k drive [~b,b] at 18k and 18k+9 clocks. The last bit's second half lasts nine clocks. Host supplies seven 55 bytes, D5, then 60 or more MAC bytes from DA through pad. CRC seed precedes first covered bit. Preamble and SFD have crc=0.

```
SEED ETH32
BYTES tx,8                  # X points at preamble+SFD
LDI X,8
BYTES tx+crc,60             # DA, SA, Length/Type, payload and pad
FIELD crc-out,32
LINE ethernet-idle,96       # signal end to the line front end, enforce IFG
FINISH
```

The minimum-frame vector uses DA 02:00:00:00:00:01, SA 02:00:00:00:00:02, Type 88B5, data 00..2D. Its zlib CRC32 is 9812E8C6. FCS octets C6 E8 12 98, low bit first in each. “123456789” independently gives 26 39 F4 CB. RX acquires preamble midpoint phase from transitions one full bit apart, tracks mandatory midpoints only, checks opposing half samples and feeds decoded second halves from DA through FCS. SFD establishes octet alignment. Carrier end, alignment, length and residue decide acceptance. Longer frames require host-backed streaming through the 128-word window with measured service deadlines, or packet generation in firmware. Define line-front-end TX-enable/TP_IDL, squelch/carrier, link pulses and polarity at the interface. Half-duplex also needs collision, jam and backoff. A static complementary GPIO pair cannot establish a 10BASE-T link. [IEEE frame format](https://www.ieee802.org/3/as/public/0503/3d0_1_CMP.pdf) · [Manchester convention](https://onlinedocs.microchip.com/oxy/GUID-3A005322-7241-4A38-9889-70DEE3EF1259-en-US-3/GUID-717B7771-EAB8-42FF-B9B3-9F88A9897C7C.html)

**USB LS.** N=12,Q=10,S=6. Each TX symbol, including stuff, covers clocks [120k,120k+120). Set the released idle sense to J=(D+,D−)=(0,1), K=(1,0). NRZI changes J↔K on zero. Drive the first K directly from idle, with pair/OE updated together. Example DATA0 with payload FF FF exercises a stuff event inside a live source.

```
SEED USB16
FIELD A=80,8,stuff          # SYNC KJKJKJKK, includes final logical one
FIELD A=C3,8,stuff          # DATA0 PID
BYTES tx+crc+stuff,2        # X points at FF FF
FIELD crc-out,16,stuff      # FCS FF FF; drain pending zero even after last bit
LINE SE0,2
LINE J,1
FINISH                     # release both lines for turnaround
```

RX arms on qualified idle J→K, seeds previous=J and samples at t0+60+120k on the nominal grid. Each subsequent qualified J↔K boundary selects the nearest expected boundary (one correction per cell, |error|<half a cell), shifts the next center by the measured phase error, and cannot repeat or skip a delivered bit. Classify both pins. Deglitch skew-induced SE0/SE1, distinguish EOP, reset, keep-alive and illegal line state by duration/context. A receiver must accept LS EOP with SE0 as short as 670 ns. Qualifying it by two full sampled bit cells would reject legal peers.

```
ARM_RX USB_SOP
FIELD listen,8,cap+stuff    # verify SYNC
FIELD listen,8,cap+stuff    # verify PID nibble complement and dispatch type
BYTES rx+stuff,10           # DATA maximum 8 payload bytes + 2 CRC octets
FINISH                     # in USB RX this waits for validated EOP
```

TAKE each captured field before overwrite. BYTES RX may finish early on EOP and returns committed whole-byte count. At capacity continue observing the line for EOP and flag excess full bytes. Evaluate partial trailing ones under §7.1.9.1 dribble rules, discard only permissible tail, then FEED complete SRAM bytes through the chosen residue check. For DATA, reject fewer than two bytes. CRC covers payload+CRC, excluding SYNC/PID. Tokens use 11 address/endpoint bits + CRC5. Handshakes carry PID alone. Start any allowed response within the device turnaround window measured from EOP, and test with independent ±clock error, jitter, malformed stuff, SE1, missing CRC and zero-length DATA. [USB 2.0 §§7.1, 8.3](https://www.usb.org/document-library/usb-20-specification)

**Classical CAN.** Q=9 clocks (50 ns), N=20 TQ (1 μs), sample S=16 (800 ns), SJW J=2. One legal segmentation is Sync=1, Prop=7, Phase1=8, Phase2=4. An undisturbed field launches at 180k and samples RXD at 180k+144. Hard-sync on idle recessive→dominant SOF. Thereafter allow one eligible recessive→dominant edge per bit, previous sample recessive. A late edge lengthens Phase1 and moves sample/end together by min(error,J) TQ. An early edge shortens Phase2 by min(|error|,J) TQ. An edge in Sync gives zero correction. Suppress positive correction from one's own transmitted dominant level. Quanta remain nine clocks. Only the specified phase segment changes length.

```
SEED CAN15
FIELD 0,1,crc+stuff                  # SOF
FIELD A=20,8,crc+stuff+arb           # ID[10:3] of standard ID 0x100
FIELD 0,4,crc+stuff+arb              # remaining ID and data-frame RTR
FIELD A=04,6,crc+stuff               # IDE=0, r0=0, DLC=0001, left aligned
FIELD A=A5,8,crc+stuff
FIELD crc-out,15,stuff               # 2F31 transmitted MSB first
FIELD 1,1                            # CRC delimiter
FIELD listen,1,cap                   # ACK: dominant good, recessive ACK error
FIELD 1,1                            # ACK delimiter
FIELD 1,7                            # EOF, then intermission of three bits
FIELD 1,3
FINISH
```

Sample *every* bit, including inserted cells. Compare transmitted intent with observed RXD. In a qualifying arbitration-field recessive/dominant conflict, latch ARB_LOST at the sample, inhibit future dominant TX before the next launch and discard queued TX. Preserve observed prefix, sampled winning bit, CRC, stuff state, logical field position and phase. Vector to RX firmware within remaining 36 clocks. Receive/validate the winner and ACK a valid frame in its own ACK slot via scoped receiver permission. A corrupted expected complementary stuff bit gives six equal observed bits and a STUFF_ERROR, including the recessive stuff-bit arbitration fault-confinement exception. A recessive/dominant ACK mismatch is expected for a successful transmitter. Mismatch elsewhere follows bit-error rules. Vector errors early enough to schedule the prescribed error flag, delimiter and recovery. Test standard and extended arbitration including RTR/SRR/IDE, active/passive flags, TEC/REC, bus-off/recovery, overload and retry independently before claiming CAN 2.0 conformance. [Bosch CAN 2.0 Parts A/B](https://esd.cs.ucr.edu/webres/can20.pdf)

**I²C.** Use OD SCL/SDA and external pull-ups. Fast-mode example Q=45 (250 ns), N=10. In each master bit cell, pull SCL low at t0, set/release SDA at +2Q with confirmed SCL low, release SCL at +6Q. After a qualified SCL rise R, sample SDA in high phase at R+2Q and pull SCL low at R+4Q. A qualified early external fall synchronizes the next low phase and uses the last stable high-phase sample. With constant rise/filter lag d, the period is exactly 10Q+d per bit. Stretch extends only the low phase. Qualify both SCL and SDA for the Fast-mode 50 ns spike limit. At 180 MHz require eleven consecutive equal samples. Budget the real bus RC and tVD;DAT/ACK.

```
bus-free high >= 1.3 us; START: pull SDA low while SCL high; hold >= 0.6 us
FIELD A=A0,8,arb            # address+W, arbitrate released data ones
FIELD listen,1,cap          # ACK, SDA stays released; branch on observed bit
FIELD A=3C,8,arb
FIELD listen,1,cap
Sr: release SDA with SCL low, release/observe SCL high, wait >= 0.6 us, START
FIELD A=A1,8,arb
FIELD listen,1,cap
FIELD listen,8,cap          # receive data
FIELD 1,1,arb              # controller-receiver NACK participates in arbitration
STOP: establish SDA low with SCL low, observe SCL high >= 0.6 us, release SDA
```

START/Sr/STOP are GPIO+WAIT macros. For Sr or STOP enqueue FENCE_LOW after the last field, WAIT idle, and take over with SCL already held low. Use edge-latched samples for receiver arbitration. SDA changes while SCL high only for START/Sr/STOP. On arbitration loss release SDA and SCL, consume winner's transfer and wait for bus free. In slave mode, recognize qualified SDA edges while SCL remains high in every state. Sample on SCL rise, change SDA/ACK only after fall, and stretch low before releasing for a new clock if memory service is late. Include repeated START after a pointer write, address mismatch with other traffic, mid-byte STOP, long stretch and back-to-back transactions. [NXP UM10204 §§3.1, 6](https://www.nxp.com/docs/en/user-guide/UM10204.pdf)

**UART.** ARM_RX falling from idle. Validate low at 0.5T, sample data at 1.5T through 8.5T and stop high at 9.5T. Re-arm the hardware edge detector at the stop sample while firmware drains the byte. Inject a short start and consecutive 8N1 frames with no extra stop time. TX queues start, byte and stop as 1+8+1 complete cells.

## Silicon and release criteria

The one SRAM is 49,488 µm², leaving **strictly less than 30,512 µm²** for all other cells including hold fixes. The checked-in hold-fixed area netlist is 94,778.83 µm² at 121.11 MHz. The delay netlist is 104,925.03 µm² at 180.43 MHz. The latter needs a reduction exceeding 24,925 µm² at the same frequency. Both STA reports use ideal clocks. The flow routes the area netlist and reports pre-fix map area in its headline. Its boolean success does not enforce either requested target. The detailed route log also reports 630 min-area fixes remaining.

Drop arbitrary writable POLY, the general MOV crossbar, DR, wide CRC push/load/readback, dedicated CRC_ACC and duplicated free-running PRE/WD arithmetic. Keep the normal-form CRC with fixed taps, serialize loader verification, use a byte datapath, align code fetch, and share phase counters across exclusive profiles. Store scalar/BYTES data in bits [7:0] of each word, zero-filling [31:8] on an engine write. This permits full-word writes with static A_BM. If implementing packed host byte writes, check A_BM polarity, setup and hold. Separate host ownership from internal stream transfers. Budget the new pending command, capture flops, timestamp/edge logic and arbitration. Old block-ablation areas overlap. A useful first allocation is ≤14k sequential, ≤15k combinational and ≤1.5k hold/buffers, total 30.5k. These are design limits, with no v2 synthesis evidence yet.

Gate acceptance on one exact hold-fixed and routed netlist with one macro, cell area <80,000 µm², slow period ≤5.5556 ns, min/hold closure across required corners, extracted routing, pad input/output delays and zero unresolved layout violations. Exercise the independent wire receivers above with different instruction alignment, host SRAM traffic, a one-cell deadline miss, reset/STOP during a drive, and consecutive packets. Frame-level firmware, physical front ends, PVT closure and interoperability measurements are outstanding deliverables before a silicon compliance claim.

### Reproduce the numbers

From the repository root, run the following Python block. It checks the v1 gaps, bit-field widths and independent CRC vectors. The v2 schedules above are design contracts awaiting implementation.

```python
import re, sys, zlib
from pathlib import Path
sys.path.insert(0, "pe256/progs")
import run_tests as v1

spec = Path("pe256/spec/isa_v2_codex.md").read_text()
rows = re.findall(r"^\| ([0-9A]) \| (.*?) \|", spec, re.M)
assert len(rows) == 11
for op, payload in rows:
    assert sum(len(f) if set(f) == {"0"} else int(re.search(r"\d+$", f)[0])
               for f in payload.split()) == 12, op

cases = [
    ("eth10_tx", 8, 0, 0x04C11DB7, dict(diff=1, codec=2), {18,27,36,45,54}),
    ("usb_ls", 119, 0, 0x80050000, dict(diff=1, codec=1, rl_ones=1, rl_max=6), {120,240,360,480,720,840}),
    ("can_bus", 179, 1, 0x8B320000, dict(arb_en=1, msb_first=1, rl_max=5), {180,360,540,720,900,1080,1260}),
]
for mode in range(4):
    cases.append(("spi_master", 0, 0, 0, dict(in_pin=2, out_pin=1, side_en=1, msb_first=1), (mode, {2,3} if mode < 2 else {1,4})))
for name, div, od, poly, cfg, expected in cases:
    sim = v1.mk_sim(v1.asm_one(name)[2])
    sim.set_cfg0(div=div, od_mask=od, wdt=0)
    sim.set_cfg1(poly)
    sim.set_cfg2(**cfg)
    if name == "spi_master":
        mode, expected = expected
        sim.load_data(0x80, mode)
    sim.start()
    pads = v1.run_pads(sim, 150000)
    launches = [c for c, event, d in sim.events if event == "shift" and d["o"]]
    if name == "spi_master":
        launches = [i for i in range(1,len(pads)) if not (pads[i-1] | pads[i]) & 8 and (pads[i-1] ^ pads[i]) & 1]
    assert sim.halted and {b-a for a,b in zip(launches, launches[1:])} == expected, name

def step(r, p, b):
    return ((r << 1) & 0xFFFFFFFF) ^ (p if ((r >> 31) ^ b) else 0)

frame = bytes.fromhex("02000000000102000000000288b5") + bytes(range(46))
assert zlib.crc32(frame).to_bytes(4,"little") == bytes.fromhex("c6e81298")
assert zlib.crc32(b"123456789") == 0xCBF43926
for data,w,p,r,fcs,residue in [(frame,32,0x04C11DB7,0xFFFFFFFF,0x9812E8C6,0xC704DD7B),
                               (b"\xff\xff",16,0x80050000,0xFFFF0000,0xFFFF,0x800D0000),
                               (b"123456789",5,0x28000000,0xF8000000,0x19,0x60000000)]:
    for byte in data:
        for i in range(8):
            r = step(r,p,(byte >> i) & 1)
    wire = [1 ^ ((r >> (31-i)) & 1) for i in range(w)]
    assert sum(b << i for i,b in enumerate(wire)) == fcs
    for b in wire:
        r = step(r,p,b)
    assert r == residue
r = 0
for b in "0" + format(0x100,"011b") + "0000001" + format(0xA5,"08b"):
    r = step(r,0x8B320000,int(b))
assert r >> 17 == 0x2F31
print("11 encodings, 7 v1 timing cases and CRC vectors passed")
```

## Round 2 decision after cross-examining Opus

- **Adopt one programmable bit engine.** Withdraw the eight protocol profiles, BYTES DMA, SETV and eight-function ALU from my implementation recommendation. Retain Opus's eight-opcode format, counted SHIFT, a single registered pending slot and separate TX/RX bytes. Queue acceptance retires the scalar instruction. The active engine owns its snapshots until completion. Stalling the CPU until the final sample, as Opus §1 specifies, leaves too little time to feed consecutive fast SPI bytes. A clean end must be queued explicitly. Missing a live deadline reports LATE and suppresses further drive.
- **Small encoding changes.** Use Opus SYS fn=11 as a one-shot prefix: [8:7] side action (hold/low/high/Z), [6] compare for arbitration, [5] CRC uses sampled input, [4:3] event-enable mask, [2:0] zero. Consume it only on acceptance of the following paced op. SYS fn=12/13 with [8:7]=0 and [6:0]=word address loads 32-bit taps/seed from SRAM DATA into the idle CRC unit. Reserve LDST.L for direct byte transfer (LD to SR, ST from completed ISR). Keep copy/XOR, immediate load and counted branch. A registered pin-data/OE group write at a slot boundary permits both USB lines or a clock/data pair to change atomically.
- **Gapless SPI and JTAG.** During byte k, starting at clock 16k, X=k+1. ST completed ISR to [X−2] for byte k−1, LD SR from [X]+ for byte k+1, enqueue SHIFT O I K n8, then counted branch. Signed offsets wrap in the 128-word DATA ring. Prologue preloads byte zero and skips the first store. Epilogue drains the final capture/store. Budget 2 clocks for the result tag, 3 each for ST and LD, 2 each for enqueue and branch = 12 of 16, including pair misses under Opus's fetch contract and engine-first port grants. Use distinct active TX, staged next TX and completed RX storage. Keep the four launch/capture edge schedules above. Capture MISO/TDO on the designated input-flop edge and pipeline its tag. ISKEW=1 at Fclk/2 can sample the next bit. JTAG's last TMS action rides the next field's first setup edge.
- **Generic edge events.** Two concurrently enabled monitors watch selected, synchronized input pairs. Each matches a masked old/new pair or a qualified change between the two differential states, with stable-duration qualification and a sticky cause. Actions are latch, bounded phase correction or terminate/cancel pending at the event. A terminal event outranks shift/CRC commit and wakes a blocked issuer. Firmware reads the partial count, last pair and cause. This provides preemption without a vector table or a protocol decoder.
- **USB and I²C.** For USB use valid J↔K changes for receive phase recovery, and sustained SE0→J for EOP. Freeze speculative RX bits at SE0 onset, retain duration through J, and distinguish transient SE0, legal short EOP and prolonged reset. This requires a candidate-onset latch in the duration monitor. At 180 MHz, nominal centers are 60+120k and TX EOP is 240 clocks SE0 then 120 J. For I²C slave, the two transitions (SCL,SDA) 11→10 and 10→11 cancel stale ACK/data in any state. For master, freeze the high-phase timer until an actual SCL rise after witnessed low, then start the high duration. Paired level writes and the prefix arbitration bit distinguish address/data ones from the ninth ACK.
- **CAN and Ethernet.** At 500 kbit/s with eight 45-clock quanta, define sample at the boundary after six completed quanta (270 clocks, 75%). Mark identifier/RTR arbitration fields only, including SRR/IDE where the extended format requires it. Fold observed RXD even on the losing bit, retain field position, immediately inhibit dominant TX and flush pending TX. Apply SJW only once per bit under the Bosch edge rules. Opus's global ARB_EN across the ID/control mix and CRC-from-TX on O+I fail these cases. Ethernet retains [~b,b] at offsets 0/9 on the 18-clock grid. A paired literal end action must establish both wire values for TP_IDL independent of the final FCS bit. Full wire acceptance still needs the independent peers and physical interfaces listed above.
- **Keep writable POLY.** Load it once per CRC region into 32 static working bits. SRAM Q changes on every competing read. A per-bit SRAM tap fetch breaks the single-port service bound. For any polynomial, bit-reversing the entire left-aligned state conjugates the left update to the reflected right update. The same hardware accepts arbitrary widths, seeds and wire ordering. Drain the high bit with programmable XOR, and let firmware count the width. Budget 32 resettable tap FFs, 32 load muxes and 32 feedback-mask ANDs = 2,438.55 µm² using the slow library. The CRC XORs are already in the base datapath. Boot verification reuses the shifter with fixed CCITT taps.
- **One-netlist area bid (µm²).** State caps are 67 scalar/fetch, 64 CRC+taps, 72 shifting/pending, 58 phase/watchdog, 80 pin/event/config and 39 host/status = 380 FFs. Eliminate DR/HBUF/CRC_ACC as independent 32/32/16-bit banks. Use byte transfers for live DATA, nibble-masked writes while loading and a shared registered SRAM landing word for reads, with refetch charged to the owning client. Protect configuration and verify the finished image before ARM.
- **Priced cut line.** 380 FF equivalents × 48.9888 + 130 mux2 × 18.144 + 130 XOR × 14.5152 + 1,050 other logic cells averaging ≤9.072 + 2,250 for clock/hold/ties/upsizing = **34,637.04 logic, 84,125.04 including SRAM**. The tap costs above are included once. These counts are synthesis ceilings, not measured v2 cell counts. They leave 362.96 µm² against the Round 2 logic cap and exceed the original 80k total target by 4,125.04 µm².
- **Evidence gate.** On the only checked-in 180.43 MHz map, logic is 55,437.03 µm² and the ideal-clock period margin at 180 MHz is 13.23 ps. Reaching 35k requires removing at least 20,437.03 µm² on that timing basis. Preserve the registered SRAM-Q boundary, pipeline decode and keep I/O capture off the CRC/issue path. Accept the bid only when the same routed, hold-fixed netlist satisfies both area and extracted slow timing with pad delays. No existing netlist demonstrates that result.

## Round 3 decision for the 60 MHz board and 120 MHz maximum

**Build four identical programmable cores, each with two private 1P_512x32 banks.** Each core has its own instruction issuer, PC, bit engine, CRC/taps and watchdog on the common clock. Four issuers can retire independent instructions on the same edge while four bit engines maintain separate wire phases. Eight banks provide 16 KiB in total. All added logic uses edge-triggered FFs with enables. The 180 MHz and single-SRAM area budgets above belong to earlier rounds.

### Why these banks fit

| Per-core option | Private bytes | Consequence at 120 MHz (8.333 ns period) |
|---|---:|---|
| 1 × 256x32 or 1 × 512x16 | 1,024 | Useful for a small program or scratch. A 1,518-byte frame exceeds capacity. |
| 1 × 512x32 | 2,048 | One full frame plus up to 530 bytes for everything else. |
| 1 × 1024x32 | 4,096 | One port. With the supplied 7.55 ns clock-to-Q, only 0.78 ns remains for routing, landing-FF setup and skew/uncertainty. |
| **2 × 512x32** | **4,096** | Two independent ports with the same capacity. At 6.69 ns clock-to-Q the remaining budget is 1.64 ns at 120 MHz and 9.98 ns at 60 MHz. |

The bank pair costs 19,257.10 µm²/core over one 1024x32. It allows fetching or uploading in one bank while transferring data in the other. Register each SRAM output locally before any bank/lane/decode mux. Give the slow STA both a read-return path and a registered address/data/write-mask path, including macro hold, CTS, routing and load. Macro clock-to-Q alone establishes neither system Fmax nor minimum safe clock pulse width.

The exact CMOS5L 8×4 DIEAREA is **1,724.16 × 710.64 µm = 1,225,257.0624 µm²**. Its DEF has 186 rows of 3,580 sites at 0.48 × 3.78 µm. The installed 512x32 LEF measures 416.64 × 191.34 µm. All eight macros occupy 637,759.18 µm². [TT tile dimensions](https://raw.githubusercontent.com/TinyTapeout/tt-support-tools/main/tech/ihp-sg13cmos5l/tile_sizes.yaml) · [Repository 8×4 placement template](../../proto_emu/tt/tech/ihp-sg13cmos5l/def/tt_block_8x4_pgvdd.def)

Constructive placement uses R0 lower-left origins, in µm. Columns are x = 48.00, 619.20, 1,190.40. From bottom to top, rows are y = 22.68, 257.04, 491.40. Populate the three rows as follows. Each paired label names one private core and bank.

| y | left | middle | right |
|---:|---|---|---|
| 491.40 | C0.A | C0.B | C1.A |
| 257.04 | C3.B | logic | C1.B |
| 22.68 | C3.A | C2.B | C2.A |

Each halo is 10 µm per side. Clear inter-halo channels are 134.56 µm horizontally and 23.02 µm vertically. Rounding halo blockages outward to entire sites and rows leaves **455,269.25 µm²** of row sites. At 45% utilization that permits 204,871.16 µm² of standard cells. An FF-only planning allowance of 42k/core plus 20k shared = 188k leaves 16.9k for growth at that utilization. A fifth identical pair would leave at most 128.42k of standard cells at 45% even before rounding, below five cores' allowance. Four is my choice for two full buffers/core, timing margin and concurrent I/O. PG strap/via access, pin escape, detailed routing and extracted timing still need a real fixed-outline run.

### Frame storage and wire deadlines

Each bank dedicates words 0..127 to 256 16-bit instructions, 128..508 to 381 packed data words (1,524 bytes), and 509..511 to descriptors. Each core therefore holds two executable pages and two complete frames. A 1,500-byte Ethernet payload plus 14-byte header and 4-byte FCS takes 380 words after rounding. A single 802.1Q tag fits too. Generate preamble/SFD and IFG on the wire. A 12-bit private byte pointer selects bank/word/lane. Use masked byte stores with hardware code-region protection, and transfer frame ownership only after writing length/status. Round 2's one-byte-per-word storage would waste three quarters of the SRAM.

| Wire operation | At 60 MHz | At 120 MHz |
|---|---:|---:|
| 10BASE-T, 10 Mbit/s | 6 clocks/bit, halves 3+3, 48/byte | 12 clocks/bit, halves 6+6, 96/byte |
| USB LS, 1.5 Mbit/s | 40 clocks/bit, center +20, TX SE0 80 then J 40 | 80 clocks/bit, center +40, TX SE0 160 then J 80 |
| Classical CAN, 1 Mbit/s, 20 TQ, 80% sample | 3 clocks/TQ, 60/bit, sample +48 | 6 clocks/TQ, 120/bit, sample +96 |
| SPI Fclk/2 | 30 MHz SCK, 1 clock/half | 60 MHz SCK, 1 clock/half |

At 60 MHz the final Manchester half gives only three clocks to a retire-on-last-action issuer. Queue the next byte during the current 48-clock byte and preserve the CRC through the data/FCS boundary. Measure RX phase capture with only three samples per half and an independent jittered source. In CAN the 12-clock post-sample tail at 60 MHz requires hardware to inhibit losing TX immediately and keep listening into the next bit. For sustained SPI give bit-engine/scalar fetch-and-data reservations priority. Budget host/verification slots in the same-bank worst case. Two extra one-clock conflicts per 16 clocks would bring the Round 2 SPI loop to 14/16. A host must receive backpressure before the wire misses its deadline. An ordinary maximum-length untagged Ethernet packet occupies 1.2304 ms including eight preamble/SFD bytes and 96-bit IFG. Continuous back-to-back frames require measured host/bridge service of about 1.234 MB/s of stored frame bytes in each active direction. Two buffers cover one turnaround, not an unbounded stall.

### Reload, pin ownership and user access

- Address every host transaction by core, bank and operation. A supervisor may stage an inactive code page, inhibit fetches into it, read back and CRC-verify the committed page plus its format/config, then publish its generation. Reject a switch on an incorrect generation, unverified entry or conflicting requested pin group before disturbing the running program. A small shared host-side CCITT verifier permits ongoing packet CRC on every core. The loader writes only staged CODE and host-owned DATA. A failed or interrupted upload leaves the old active generation runnable. Verify/host traffic uses reserved or idle port cycles.
- RUN_AT(core, pc9, generation) chooses bank=pc[8] and a halfword within that page. The assembler exports named resident entry points and local branches stay within their 256-instruction page. Add a checked far jump for larger libraries. An active core accepts a queued switch at a firmware YIELD after the final wire slot and pending memory write drain. Forced STOP cancels future drive and outstanding tagged requests on that core, then acknowledges quiescence. Restart clears partial bit/CRC/stuff/events and stale drive intent, preserves committed RAM, and starts fetching at the requested entry. Invalidate any stale return before acknowledging the new RUN. Other cores continue throughout.
- Give each of eight P pins a registered owner (none or C0..C3) and board-defined electrical mode. Only the owner can affect output value/OE, including side/clock actions. All cores may read the physical pad. An atomic CLAIM(mask) succeeds for the whole group or reports conflict. Handoff releases the group, observes a disabled clock interval, changes the owner, then requires fresh drive intent. STOP/fault revokes only that core's outputs, global reset/deselect revokes all. OD clamps data to zero and gates only OE. A high-Z CAN TXD needs an external recessive bias. Put ownership before registered pad launch and constrain the complete SPI return path at each clock rate.
- Independent protocol count depends on pins. For example, two-wire UART, I²C, USB and transceiver-side CAN can occupy all eight simultaneously. A passive fifth function can be firmware on a core with spare cycles. For unrelated simultaneous Ethernet TX/RX clocks allocate separate bit engines and the required external AFE signals. Read-only snoops use synchronized pad samples. Exporting another core's drive intent is a separate debug read, since the physical bus may differ.
- Provide SEND(dst, byte, end) and RECV(src, byte, end) with nonblocking success/empty/full status, a two-entry FIFO per destination, and one registered fair round-robin bus. Skip full destinations, advance arbitration on accepted transfers, and retain the unsent byte for retry. Messages carry source identity. No SRAM pointer grants cross-core access. A bridge forwards bytes or ownership notifications explicitly and handles backpressure in firmware. Replacing a program fences its channel, drains or explicitly drops its own stale messages and advances a session generation. Unrelated queues stay live.
- Ship one assembler/linker and pin-level simulator for all cores. Emit entry addresses, page checksums, pin claims, buffer ownership and worst-case instruction-to-wire budgets at both clocks. Expose coherent snapshots of PC/page, queue state, pin ownership, CRC, late/overflow and last-event time. Break-at-YIELD and output-disabled single-step support bring-up. A snooper can store timestamped pad changes in its own DATA buffer. This avoids a dedicated trace SRAM and permits observing a live protocol without stopping its owner.

The floorplan arithmetic can be reproduced in integer nanometers with the DEF site grid and installed LEF dimensions. The calculation counts every partially blocked site as unavailable.

```python
from itertools import combinations
from math import ceil
boxes = [(x-10000, y-10000, x+426640, y+201340) for x in (48000,619200,1190400)
         for y in (22680,257040,491400) if (x,y) != (619200,257040)]
assert len(boxes) == 8 and all(0 <= l < r <= 1724160 and 0 <= b < t <= 710640 for l,b,r,t in boxes)
assert all(r<=x or z<=l or t<=y or w<=b for (l,b,r,t),(x,y,z,w) in combinations(boxes,2))
blocked = sum((ceil((r-2880)/480) - (l-2880)//480) * (ceil((t-3780)/3780) - (b-3780)//3780)
              for l,b,r,t in boxes)
assert (3580*186-blocked)*480*3780 == 455269248000
assert 128*4 + 381*4 + 3*4 == 2048 and 381*4 >= 1518+4
assert [(mhz//10, 2*mhz//3, mhz) for mhz in (60,120)] == [(6,40,60),(12,80,120)]
```
