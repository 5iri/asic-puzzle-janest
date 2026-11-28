#!/usr/bin/env python3
"""Generate and self-check pe256/spec/isa_v2.json (PE-256 v2.0.0)."""
import json, sys, re

OUT = sys.argv[1]

def F(bits, desc, enum=None, const=None):
    d = {"bits": bits, "desc": desc}
    if enum is not None: d["enum"] = enum
    if const is not None: d["const"] = const
    return d

REGMAP_DST = {
    "0": "X", "1": "Y", "2": "SR (TX staging byte; snapshotted by the paced op that consumes it)",
    "3": "PH <= v[2:0] (pointer high bits latch)", "4": "BP0 <= {PH, v}", "5": "BP1 <= {PH, v}",
    "6": "MSG SEND v to MSGSEL.dst (non-blocking; MOK <= accepted)",
    "7": "LFSR <= {LFSR[23:0], v} (byte push; implicit DRAIN first: stalls until BE_IDLE)"}
REGMAP_SRC = {
    "0": "X", "1": "Y", "2": "SR", "3": "RXB (take: stalls while a capturing paced op is active/pending and RXV=0; clears RXV)",
    "4": "PINS_F[7:0] (global read-only snoop of all 8 pads)", "5": "BESTAT = {cause[3:0], bits_done[3:0]}",
    "6": "MSG RECV from MSGSEL.src (non-blocking; empty -> 0x00, MOK <= 0)", "7": "LFSR[31:24]"}

opcodes = [
 {"mnemonic": "JMP", "opcode": 0, "class": "control", "fields": {
    "OP": F("15:13", "opcode", const=0),
    "COND": F("12:9", "condition; taken = cond XOR INV", enum={
        "0": "ALWAYS (INV=1: indirect, target = Y)",
        "1": "X != 0; X <= X-1 always (tested before decrement)",
        "2": "Y != 0; Y <= Y-1 always (tested before decrement)",
        "3": "PINS_F[IN_PIN]", "4": "LB (last bit driven, or last COMMITTED sampled bit; may lag the issuing CPU - synchronize with a blocking RXB take or DRAIN before relying on it for RX)",
        "5": "Z (last MOV/LDI result == 0)", "6": "CRC_OK (LFSR == RES)",
        "7": "ABORT (BESTAT.cause != 0)", "8": "RXV (RX byte valid)",
        "9": "PEND_FREE (BE pending slot empty)", "10": "BE_IDLE (no active, no pending op)",
        "11": "MOK (last SEND/RECV succeeded)", "12": "MRX (any incoming message channel non-empty)",
        "13": "HFLAG (host doorbell)", "14": "MON0 (monitor 0 sticky hit)", "15": "MON1 (monitor 1 sticky hit)"}),
    "INV": F("8", "invert condition"),
    "TARGET": F("7:0", "absolute instruction index 0..255; must be < 2*CODE_TOP else FAULT")}},
 {"mnemonic": "WAIT", "opcode": 1, "class": "paced", "fields": {
    "OP": F("15:13", "opcode", const=1),
    "DELAY": F("12:10", "slot of 1+DELAY ticks starting at satisfaction"),
    "S": F("9", "1: evaluate every clk and on satisfaction restart the bit phase (PRE reloaded, backdated to the latched edge per bit_engine.edge_latch); 0: evaluate on ticks"),
    "POL": F("8", "level/edge polarity (SRC=0) or monitor/channel select (SRC=1: POL selects MON0/MON1)"),
    "EDGE": F("7", "SRC=0: satisfied by a transition to POL captured by the edge latch (bit_engine.edge_latch), which arms at the previous op's sample point, so an edge arriving before this WAIT activates is not lost; else level PIN == POL"),
    "SRC": F("6:5", "condition source", enum={"0": "pad PINS_F[PIN]", "1": "monitor sticky hit (POL selects)",
              "2": "any incoming message channel non-empty", "3": "host doorbell HFLAG"}),
    "HOOK": F("4", "reserved hook (future LA-replay trigger wait); must be 0 in v2.0, else FAULT"),
    "RSV": F("3", "reserved, must be 0", const=0),
    "PIN": F("2:0", "pad index for SRC=0")}},
 {"mnemonic": "SHIFT", "opcode": 2, "class": "paced", "fields": {
    "OP": F("15:13", "opcode", const=2),
    "DELAY": F("12:10", "slot (or half-slot for MAN/K) = 1+DELAY ticks; for single-half codecs CFG0.NTQ != 0 overrides with NTQ ticks"),
    "N": F("9:7", "bits = N+1 (1..8); stuff bits are extra slots, not counted"),
    "O": F("6", "drive OUT_PIN through CODEC"),
    "I": F("5", "sample IN_PIN at sample point (SP / h1 / external edge); bits collect in ISR -> RXB"),
    "SRC": F("4:3", "TX data source", enum={"0": "SR snapshot taken at acceptance", "1": "CRC: out = LFSR[31] ^ CRCINV, LFSR <<= 1",
              "2": "constant 0", "3": "constant 1"}),
    "C": F("2", "fold each logical bit into CRC (out bit if O and not prefix CRC_IN, else sampled bit); ignored for SRC=1"),
    "S": F("1", "auto-stuff on O / auto-destuff+check on I (RL_MAX, RL_ONES)"),
    "K": F("0", "bit clock on CK_PIN per CPOL/CPHA (generated, or followed when CKEXT=1)")}},
 {"mnemonic": "SET", "opcode": 3, "class": "paced", "fields": {
    "OP": F("15:13", "opcode", const=3),
    "DELAY": F("12:10", "0..6: owns a slot of 1+DELAY ticks; 7: SET.Z zero-length group write merged into the first boundary of the next paced op"),
    "MODE": F("9:8", "", enum={"0": "POUT &= ~MASK", "1": "POUT |= MASK", "2": "POE &= ~MASK", "3": "POE |= MASK"}),
    "MASK": F("7:0", "pad mask; bits on pads not owned by this core are dropped and set XFAULT")}},
 {"mnemonic": "LDI", "opcode": 4, "class": "control", "fields": {
    "OP": F("15:13", "opcode", const=4),
    "DST": F("12:10", "destination (regmap_dst); updates Z"),
    "RSV": F("9:8", "reserved, must be 0", const=0),
    "IMM": F("7:0", "immediate")}},
 {"mnemonic": "MOV", "opcode": 5, "class": "control", "fields": {
    "OP": F("15:13", "opcode", const=5),
    "DST": F("12:10", "destination (regmap_dst)"),
    "SRC": F("9:7", "source (regmap_src)"),
    "FN": F("6:5", "v = f(src, dst_read); dst_read is 0 for DST 3..7", enum={"0": "v = src", "1": "v = ~src", "2": "v = dst ^ src", "3": "v = src + 1"}),
    "RSV": F("4:0", "reserved, must be 0", const=0)}},
 {"mnemonic": "LDST", "opcode": 6, "class": "control", "fields": {
    "OP": F("15:13", "opcode", const=6),
    "ST": F("12", "0 load (3 clks), 1 store (byte: 4-clk RMW, word: 2 clks)"),
    "P": F("11", "pointer: 0 BP0, 1 BP1"),
    "INC": F("10", "post-increment pointer by 1 (byte) or 4 (W)"),
    "W": F("9", "1: 32-bit word, aligned ((BP+OFF) & ~3): LD -> LFSR (implicit DRAIN first), ST <- LFSR (R must be 0)"),
    "R": F("8", "byte register: 0 = SR on LD / RXB on ST (take), 1 = X"),
    "OFF": F("7:0", "signed byte offset, two's complement")}},
 {"mnemonic": "SYS", "opcode": 7, "class": "control (fn 4 END and fn 10 STREAM are paced)", "fields": {
    "OP": F("15:13", "opcode", const=7),
    "FN": F("12:9", "function", enum={
        "0": "NOP (ARG must be 0)",
        "1": "HALT: drain BE (active+pending), RUN<=0, IRQ<=1; owned pins released unless CFG1.HOLD_ON_HALT",
        "2": "IRQ/MARK: ARG[2] IRQ<=1; ARG[1:0] -> MARK[1:0] (LA marker)",
        "3": "CLRF: clear BESTAT.cause and sticky BE flags; never changes POUT/POE",
        "4": "END (paced): queued clean-end sentinel; BE leaves LIVE when it activates",
        "5": "DRAIN: stall until BE_IDLE",
        "6": "PSYNC: implicit DRAIN, then PRE <= DIV",
        "7": "RLCLR: implicit DRAIN, then RL<=0, RL_LAST<=0, NRZI level <= CFG2.NRZI_INIT, ISR/bit count cleared, pending stuff cleared",
        "8": "CRCSEED: implicit DRAIN, then LFSR <= SEED",
        "9": "MSGSEL: ARG[5:3] = dst, ARG[2:0] = src (0..3 core, 4 host, 5..7 invalid -> MOK=0)",
        "10": "STREAM (paced): ARG[7:0] = {O,I,C,S,K,DELAY[2:0]}, ARG[8]=0; L = {X,Y}+1 bytes computed as a 17-bit value; TX range [BP0, BP0+L) and RX range [BP1, BP1+L) must each lie in [CODE_TOP*4, 2048) and must be identical or disjoint, all checked at acceptance before any access, else PTRFAULT (nothing transferred)",
        "11": "PREFIX: one-shot modifiers consumed by acceptance of the next paced op (see prefix_bits)",
        "12": "CRCLD: implicit DRAIN; ARG[8:0] = word address w; requires CODE_TOP <= w and w+2 <= 511 (10-bit arithmetic, checked before the first read) else PTRFAULT; POLY<=mem[w], SEED<=mem[w+1], RES<=mem[w+2], then LFSR <= the newly fetched SEED",
        "13": "LOADCFG: implicit DRAIN; ARG[8:0] = word address w; requires w+4 < CODE_TOP (10-bit arithmetic, record entirely in CRC-covered CODE) else FAULT; reads all 5 words, checks legality, then commits CFG0..CFG4 atomically (illegal -> FAULT, nothing changed)",
        "14": "HOOK_FINJ: reserved hook for inline fault injector; ARG must be 0; NOP in v2.0",
        "15": "YIELD: safe switch point; a queued RUN_AT takes effect here per quiescence.run (DRAIN, POE<=0/POUT<=0xFF, then new ENTRY next clk); otherwise NOP"}),
    "ARG": F("8:0", "function argument; unused bits must be 0")}},
]

prefix_bits = {
    "8:7": {"name": "SIDE", "enum": {"0": "hold", "1": "low", "2": "high", "3": "release (POE<=0)"},
            "desc": "applied to SIDE_PIN at the first setup edge of the next paced op"},
    "6": {"name": "ARB", "desc": "arbitration compare at sample: sent 1 & seen 0 -> ARB_LOST (cause 1): release, active op becomes listen-only (keeps sampling, CRC folds sampled bit), pending TX discarded; sent 0 & seen 1 -> BITERR"},
    "5": {"name": "CRC_IN", "desc": "C folds the sampled bit even when O=1 (CAN: fold observed RXD)"},
    "4:3": {"name": "EVEN", "desc": "terminate-enable mask {MON1, MON0}: a monitor with ACT=terminate aborts this op only if its bit is set"},
    "2": {"name": "HOOK_FINJ", "desc": "reserved hook: inject a fault on this op (future); must be 0 in v2.0, else FAULT"},
    "1": {"name": "BCHK", "desc": "bit check: any out != in at sample -> BITERR (cause 2), release, abort active, discard pending"},
    "0": {"name": "RSV", "desc": "reserved, must be 0"}}

cfg_monitor = lambda n: {
    "PA": F("2:0", "pad A"), "PB": F("5:3", "pad B"),
    "OLD": F("7:6", "{A,B} before (ignored when ANY_OLD=1)"), "NEW": F("9:8", "{A,B} after"),
    "MSK": F("11:10", "compare mask on {A,B} (1 = compare that bit)"),
    "BIDIR": F("12", "also match NEW->OLD (illegal with ANY_OLD=1 -> WCFG ERR / LOADCFG FAULT)"),
    "ANY_OLD": F("13", "match any masked change INTO NEW from a different masked state (e.g. NEW=SE0 matches both J->SE0 and K->SE0)"),
    "QUAL": F("21:14", "NEW must stay stable for QUAL raw system clks (0 = immediate; counted independently of slot timing and corrections) before the event fires; onset time is recorded at the first clk of NEW. ACT=terminate requires QUAL < T_min, the shortest possible interval between two consecutive bit samples of the active op = (slot ticks - (SJW+1 if the other monitor has ACT=phase else 0)) * (DIV_src+1) clks (whole bit, both halves, for MAN), where DIV_src is the DIV of the active tick source: this core's CFG0.DIV, or with TICKEXT=1 the CFG0.DIV of core TICKSRC read at activation (a source core's LOADCFG that would change its DIV while any running core uses it via TICKEXT -> FAULT on the source, nothing loaded, so DIV_src is static while the op is active). With CKEXT=1 the bit period is set by the external clock and has no static bound: a terminate monitor (ACT=3, EVEN enabled for the op) must have QUAL=0, else FAULT at activation. Checked at every activation, violation -> FAULT"),
    "ACT": F("23:22", "", enum={"0": "off", "1": "latch only (sticky MON%d)" % n, "2": "phase: bounded resync of the BE slot (see bit_engine.phase_correction)", "3": "terminate: latch + abort the active op if its EVEN bit is set (cause %d), discard pending, rollback uncommitted bits" % (4 + n)}),
    "REL": F("24", "on a terminate by this monitor also apply release (S6) - e.g. I2C START/STOP must drop stale SDA/ACK drive"),
    "PGATE": F("25", "ACT=phase gating per Bosch CAN: correct only if the previous committed sample was recessive (1), and no positive correction in a bit where this core drove dominant. 0 = ungated (USB J/K, generic)"),
    "RSV": F("31:26", "reserved, must be 0")}

cfg = {
 "access": "per core, host WCFG/RCFG index = HA[3:0] after CORE c. WCFG is accepted only while that core is DISARMED and not WALKING; nonzero RSV bits or illegal values listed per field -> write ignored + ERR. CFG0..CFG4 may also be loaded by SYS LOADCFG from a CRC-covered CODE record (same legality checks; violation -> FAULT cause 15, nothing loaded). CFG5 is host-only and never loaded by LOADCFG. All registers are FFs; reset values are whole-word and listed per register.",
 "CFG0": {"index": 0, "name": "TIMING", "reset": "0x00000000", "loadcfg": True, "fields": {
    "DIV": F("15:0", "local tick every DIV+1 clks"),
    "NTQ": F("20:16", "extended slot: 0 = slot is 1+DELAY ticks from the instruction; 2..25 = every single-half SHIFT/STREAM slot is NTQ ticks (DELAY ignored; CAN 8..25 TQ); 1 or 26..31 illegal"),
    "SP": F("25:21", "sample point: tick index within a single-half slot (0..slot-1) or within each MAN half (0..DELAY); SP outside the active slot -> FAULT at activation"),
    "SJW": F("27:26", "phase correction limit = SJW+1 ticks (1..4) per bit"),
    "ISKEW": F("29:28", "K/CKEXT capture: pad flop captures ISKEW+1 clks after the sampling clock edge is launched/observed; must be < half length in clks else FAULT at activation"),
    "RSV": F("31:30", "reserved, must be 0")}},
 "CFG1": {"index": 1, "name": "LINE", "reset": "0x00000000", "loadcfg": True, "fields": {
    "OUT_PIN": F("2:0", ""), "IN_PIN": F("5:3", ""), "CK_PIN": F("8:6", ""), "SIDE_PIN": F("11:9", ""),
    "MSB_FIRST": F("12", ""),
    "CODEC": F("14:13", "", enum={"0": "NRZ", "1": "NRZI (0 = toggle)", "2": "MAN IEEE 802.3: half0 = ~b, half1 = b", "3": "reserved (illegal)"}),
    "DIFF": F("15", "codec also drives pad OUT_PIN^1 with the complement (must be owned by this core); RX classifies the pair (see bit_engine.diff_rx)"),
    "CPOL": F("16", ""), "CPHA": F("17", ""),
    "CKEXT": F("18", "K follows external clock on CK_PIN (slave) instead of generating it"),
    "RL_MAX": F("21:19", "stuff after RL_MAX equal bits (RL_ONES=0) or ones (RL_ONES=1); 0 illegal when S is used (FAULT at activation)"),
    "RL_ONES": F("22", ""),
    "CRCINV": F("23", "XOR applied to CRC output bits (SRC=1)"),
    "TICKSRC": F("25:24", "source core when TICKEXT=1"),
    "TICKEXT": F("26", "use the LOCAL PRE tick of core TICKSRC; the source must have TICKEXT=0 and TICKSRC != self (checked at WCFG/LOADCFG and at RUN/RUNM: violation -> ERR / FAULT), so chains and cycles cannot exist. A source's PRE runs whenever it is ARMED, independent of its RUN state; if the source is DISARMED the consumer gets no ticks and the raw-clock watchdog bounds the stall"),
    "HOLD_ON_HALT": F("27", "keep POUT/POE after SYS HALT (state HELD; RUNORHOLD stays 1). Default: release"),
    "LATE_HALT": F("28", "LATE -> FAULT + release + RUN<=0"),
    "RSV": F("31:29", "reserved, must be 0")}},
 "CFG2": {"index": 2, "name": "IO", "reset": "0x00000000", "loadcfg": True, "fields": {
    "REL_HI": F("7:0", "pads forced POUT<=1 (recessive) on release"),
    "REL_Z": F("15:8", "pads forced POE<=0 on release; a pad in both REL_HI and REL_Z gets both (Hi-Z with recessive intent). OD-mode pads always get POUT<=1 on release regardless of these masks"),
    "FASTIN": F("23:16", "pads using the timed capture flop (K/CKEXT) instead of the agree-of-2 filter"),
    "NRZI_INIT": F("24", "NRZI line level seeded by RLCLR (USB-LS J on OUT_PIN)"),
    "KQUAL": F("29:25", "K with OD CK_PIN (I2C): SCL and SDA are used only after staying stable KQUAL clks (qualified levels drive both K transitions and the SDA sample); 0 = PINS_F directly. Fast-mode 50 ns spikes: >= 4 @60 MHz, >= 7 @120 MHz"),
    "RSV": F("31:30", "reserved, must be 0")}},
 "CFG3": {"index": 3, "name": "MON0", "reset": "0x00000000", "loadcfg": True, "fields": cfg_monitor(0)},
 "CFG4": {"index": 4, "name": "MON1", "reset": "0x00000000", "loadcfg": True, "fields": cfg_monitor(1)},
 "CFG5": {"index": 5, "name": "MEM_SAFETY (host-only)", "reset": "0x00000080", "loadcfg": False, "fields": {
    "CODE_TOP": F("7:0", "code = words [0, CODE_TOP); legal 1..128, else WCFG ERR; data = words [CODE_TOP, 512)"),
    "WDT": F("15:8", "raw-clock stall watchdog: timeout after WDT*65536 consecutive stalled clks; 0 = disabled"),
    "WDT_HALT": F("16", "watchdog timeout -> FAULT + release + RUN<=0 (else WDT_TO, cause 7, release, stalled instruction falls through)"),
    "RSV": F("31:17", "reserved, must be 0")}},
}

def bits_of(rng):
    hi, lo = (rng.split(":") + [rng])[:2] if ":" in rng else (rng, rng)
    return set(range(int(lo), int(hi) + 1))

def check_tiling(fields, width, name):
    seen = set()
    for fn, f in fields.items():
        b = bits_of(f["bits"])
        assert not (b & seen), f"{name}.{fn} overlaps"
        seen |= b
    assert seen == set(range(width)), f"{name} does not tile {width} bits: missing {set(range(width)) - seen}"

for op in opcodes:
    check_tiling(op["fields"], 16, op["mnemonic"])
    assert op["fields"]["OP"]["const"] == op["opcode"]
assert sorted(o["opcode"] for o in opcodes) == list(range(8))
check_tiling({k: {"bits": k} for k in prefix_bits}, 9, "PREFIX")
for k in ("CFG0", "CFG1", "CFG2", "CFG3", "CFG4", "CFG5"):
    check_tiling(cfg[k]["fields"], 32, k)
    for fn, f in cfg[k]["fields"].items():
        if "enum" in f:
            assert sorted(int(x) for x in f["enum"]) == list(range(1 << len(bits_of(f["bits"])))), (k, fn)
for op in opcodes:
    for fn, f in op["fields"].items():
        if "enum" in f:
            b = bits_of(f["bits"]); n = 1 << len(b)
            assert sorted(int(x) for x in f["enum"]) == list(range(n)), f"{op['mnemonic']}.{fn} enum incomplete"

TIMING = {"rule": "clks_per_bit = (DIV+1)*(DELAY+1)*halves where DELAY+1 is the effective slot in ticks (instruction DELAY, or CFG0.NTQ when NTQ != 0, listed here as DELAY = NTQ-1); sample at tick SP of the slot/half, i.e. SP*(DIV+1) clks after its start", "rows": []}
for proto, mhz, rate, div, delay, sp, halves, ntq, tol, note in [
    ("10BASE-T (MAN)", 60, 10e6, 0, 2, 1, 2, 0, 0.001, "half 3 clks; RX samples each half at +1"),
    ("10BASE-T (MAN)", 120, 10e6, 0, 5, 3, 2, 0, 0.001, "half 6 clks"),
    ("USB-LS (8 TQ/bit)", 60, 1.5e6, 4, 7, 4, 1, 0, 0.001, "40 clks/bit = 8 ticks x 5, sample at tick 4 = +20 (centre); edges at ticks 1..4 are late, 5..7 early, so both corrections are reachable (SJW+1 ticks = 5 clks steps); TX EOP = SE0 80 clks + J 40"),
    ("USB-LS (8 TQ/bit)", 120, 1.5e6, 9, 7, 4, 1, 0, 0.001, "80 clks/bit = 8 ticks x 10, sample at +40; TX EOP = SE0 160 + J 80"),
    ("CAN 1M (12 TQ x 5 clks, SP 10 = 83%)", 60, 1e6, 4, 11, 10, 1, 12, 0.001, "sample at +50 clks, 2 TQ (10 clks) after sample"),
    ("CAN 1M (12 TQ x 10 clks, SP 10 = 83%)", 120, 1e6, 9, 11, 10, 1, 12, 0.001, "sample at +100 clks"),
    ("CAN 500k (12 TQ x 10 clks, SP 10)", 60, 500e3, 9, 11, 10, 1, 12, 0.001, ""),
    ("CAN 500k (12 TQ x 20 clks, SP 10)", 120, 500e3, 19, 11, 10, 1, 12, 0.001, ""),
    ("SPI Fclk/2 (K)", 60, 30e6, 0, 0, 0, 2, 0, 0.001, "capture via pad flop, ISKEW=0"),
    ("SPI Fclk/2 (K)", 120, 60e6, 0, 0, 0, 2, 0, 0.001, "capture via pad flop, ISKEW=0; board/peer must meet the 8.33 ns round trip"),
    ("UART 115200 TX", 60, 115200, 520, 0, 0, 1, 0, 0.1, ""),
    ("UART 115200 TX", 120, 115200, 1041, 0, 0, 1, 0, 0.1, ""),
    ("UART 115200 RX (8 ticks/bit, centre)", 60, 115200, 64, 7, 4, 1, 0, 0.2, "per frame: wait 0 edge s (backdated, bit_engine.edge_latch); shift i n1 (START); mov x, rxb (blocking take: returns only after the START sample commits at mid-bit) ; jmp !z, false_start; shift i n8; mov y, rxb (data); shift i n1 (stop); mov x, rxb (blocks until the stop sample commits); jmp z, framing_error; then the next wait. Every decision reads a committed RX result through the blocking RXB take, never LB. The next WAIT is accepted at least half a bit before the stop slot ends (no LATE), and its edge latch armed at the stop sample, so a back-to-back START is not lost"),
    ("UART 115200 RX (8 ticks/bit, centre)", 120, 115200, 129, 7, 4, 1, 0, 0.2, "")]:
    cpb = (div + 1) * (1 + delay) * halves
    err = (mhz * 1e6 / cpb / rate - 1) * 100
    assert sp <= delay and abs(err) < tol, (proto, mhz, err)
    assert ntq == 0 or (2 <= ntq <= 25 and ntq == delay + 1)
    if proto.startswith("CAN"): assert delay + 1 >= 8
    if proto.startswith("USB"): assert 2 * sp * (div + 1) == cpb
    row = {"protocol": proto, "clk_MHz": mhz, "DIV": div, "DELAY": delay, "SP": sp, "halves": halves,
           "clks_per_bit": cpb, "rate_error_pct": round(err, 3)}
    if ntq: row["NTQ"] = ntq
    if note: row["note"] = note
    TIMING["rows"].append(row)

spec = {
 "name": "PE-256", "version": "2.0.4", "status": "canonical (Option C, lead msg #33/#38); audit blockers 1-9 (msg #44) v2.0.1 edge-timing items (msg #48) v2.0.2 receive boundaries (msg #51) and external-clock QUAL bound (msg #55) closed; FINAL FREEZE candidate",
 "summary": "4 independent programmable protocol cores, each with a private RM_IHPSG13_1P_512x32 (2 KB: code + byte-packed data), a slot-paced bit engine (BE) with a 1-deep pending slot, CRC unit, 2 pair-edge monitors and a mailbox; one shared RM_IHPSG13_1P_512x16 logic analyser; 8 owned/snooped pads; nibble host port.",
 "conventions": {
    "bit_numbering": "bit 0 = LSB; 'a:b' inclusive, a = MSB",
    "clock": "single clk; 60 MHz signed-off across slow, typical, and fast extracted corners (63.67 MHz max slow, +0.773 ns setup / +0.588 ns hold at 60 MHz). The original 120 MHz (8.333 ns) goal is NOT closed post-route (slow -7.067 ns, typ -1.354 ns; only fast corner +1.528 ns and pre-route ideal-wire lsta 124.78 MHz pass)",
    "storage": "edge-triggered FFs only (no latches, no latch-based clock gates)",
    "sram_writes": "core SRAM writes are always whole 32-bit words; LA SRAM writes are always whole 16-bit words; BM is tied all-ones and never driven by logic; a read and a write never target the same macro in the same clk (FastASIC inferSrams 1P pattern)",
    "reset": "rst_n active low: all cores DISARMED/stopped, CFG at listed resets, OWN = 0, LA off",
    "ena": "ena=0 forces every uio_oe to 0 combinationally and, on the first clk with ena=0, performs STOP on EVERY core regardless of state: RUN <= 0, HELD <= 0, HALTED <= 0 (debug drive authority revoked), POE <= 0, POUT <= 0xFF, DESEL <= 1 (quiescence per quiescence.stop), and stops the LA. Thus RUNORHOLD = 0 everywhere and reselect drives nothing until a new RUN and a fresh paced write; ARMED is kept. The host port keeps working while ena=0 only for STAT/RCFG; other commands -> ERR",
    "reserved": "every RSV/HOOK field must be 0; nonzero -> FAULT (engine) or ERR (host)"},
 "topology": {
    "cores": 4, "core_ids": [0, 1, 2, 3],
    "core_sram": {"macro": "RM_IHPSG13_1P_512x32_c2_bm_bist", "count": 4, "size_um": [416.64, 191.34], "area_um2": 79719.8976, "t_access_ns": 6.69, "slack_at_120MHz_ns": 1.64},
    "la_sram": {"macro": "RM_IHPSG13_1P_512x16_c2_bm_bist", "count": 1, "size_um": [236.8, 191.34], "area_um2": 45309.312, "t_access_ns": 6.56, "slack_at_120MHz_ns": 1.77},
    "total_sram_bytes": 9216,
    "rule": "every SRAM Q is registered in a landing register before any lane/decode mux",
    "floorplan": "see pinout_v2.md (codex-verified 8x4 DIEAREA 1724.16 x 710.64 um)"},
 "config_regs": cfg,
 "memory": {
    "words": 512, "width": 32,
    "map": [
      {"name": "CODE", "word_lo": "0", "word_hi": "CODE_TOP-1", "desc": "2 instructions per word: instr 2n in bits 15:0, 2n+1 in bits 31:16. Max 128 words = 256 instructions. Write-protected while ARMED; CRC-covered by ARM; also holds LOADCFG records (5 words each, never executed)."},
      {"name": "DATA", "word_lo": "CODE_TOP", "word_hi": "511", "desc": "byte-packed, little-endian lanes: byte address b -> word b>>2, bits 8*(b&3)+7 : 8*(b&3). With CODE_TOP=128: 1536 bytes (one 1518-byte Ethernet frame + 18 bytes). CRCLD records live here."}],
    "byte_pointer": "BP0/BP1 are 11-bit byte addresses 0..2047; every engine access computes its address in 12+ bits before narrowing; an access below CODE_TOP*4 or past 2047 -> PTRFAULT (cause 10, release), no access issued",
    "whole_word_rule": {
      "LD_byte": "read edge n, landing FF samples Q at edge n+1, lane -> SR/X at edge n+2 (CPU 3 clks)",
      "ST_byte": "read-modify-write: read edge n, landing FF edge n+1, merged whole word written at edge n+2; the port lock is held for edges n..n+2 (3 clks); the CPU is occupied 4 clks (issue + 3)",
      "ST_word": "1 write cycle (LFSR)",
      "RMW_lock": "an RMW reserves the core's SRAM port for edges n..n+2 (3 clks: read, land, write); no other client (stream, scalar, fetch, walker, host) can access ANY word of that macro in between, so a host write can never be lost inside an RMW; a waiting host write commits after edge n+2, also when a STOP arrives meanwhile (host writes are not core activity and are never cancelled by STOP)",
      "STREAM_TX": "reads one whole word into TXW whenever the next byte is in a new word; lanes are served from TXW; the first word may start at lane BP0&3",
      "STREAM_RX": "packs completed bytes into RXW with a lane-valid mask. A word is written when its last lane in range completes: mask 1111 -> plain whole-word write; any other mask (first word starting at lane BP1&3, last word ending before lane 3) -> RMW merge preserving the other lanes. Example BP1=DATA+1, L=4: word0 lanes 1..3 (RMW), word1 lane 0 (RMW)",
      "in_place_duplex": "if the TX and RX ranges are identical, TX word k is read before RX word k is written (TX byte i leaves before RX byte i completes)"},
    "port_priority_per_core": ["RMW in progress (locked edges n..n+2)", "STREAM transfer", "LDST", "instruction fetch/prefetch", "ARM walker", "host"],
    "host_access": "whole 32-bit words via ADDR/WR/RD on the selected core; DATA writable while running (engine has priority, host waits, never lost); CODE writes blocked while ARMED or WALKING"},
 "registers_per_core": {
    "PC": {"width": 8}, "IR": {"width": 32, "desc": "IR_PAIR from landing register; tagged with GEN"},
    "GEN": {"width": 2, "desc": "generation tag, increments on every RUN/RUNM/RUN_AT switch/STOP/DISARM; defence in depth only - correctness relies on quiescence (no tagged op is outstanding when GEN changes)"},
    "ENTRY": {"width": 8, "reset": "0x00", "desc": "start PC for RUN/RUNM; checked < 2*CODE_TOP at SETENTRY and again at every RUN/RUNM/RUN_AT"},
    "X": {"width": 8}, "Y": {"width": 8}, "Z": {"width": 1, "desc": "set by LDI/MOV result == 0"},
    "SR": {"width": 8, "desc": "TX staging byte (CPU-visible)"},
    "PSR": {"width": 8, "desc": "pending-slot snapshot: SR -> PSR at acceptance"},
    "OSR": {"width": 8, "desc": "active shifter: PSR -> OSR at activation"},
    "ISR": {"width": 8, "desc": "BE-internal RX collector"}, "RXB": {"width": 8}, "RXV": {"width": 1},
    "CAPFF": {"width": 8, "desc": "per-pad timed capture flops for FASTIN pads (K/CKEXT)"},
    "PH": {"width": 3}, "BP0": {"width": 11}, "BP1": {"width": 11},
    "TXW": {"width": 32}, "RXW": {"width": 32}, "RXLANE": {"width": 4},
    "SCNT": {"width": 12, "desc": "STREAM remaining bytes (0..2048)"},
    "LFSR": {"width": 32}, "POLY": {"width": 32}, "SEED": {"width": 32}, "RES": {"width": 32},
    "POUT": {"width": 8, "reset": "0xFF", "desc": "drive intent; reaches pads only through OWN"},
    "POE": {"width": 8, "reset": "0x00"},
    "BNDBUF": {"width": 32, "desc": "SET.Z group write buffer {pout_set, pout_clr, poe_set, poe_clr}; snapshotted (and cleared) by the next accepted paced op"},
    "PREFIX": {"width": 10, "desc": "armed one-shot prefix (9) + valid; snapshotted (and cleared) by the next accepted paced op"},
    "PRE": {"width": 16}, "SLOT": {"width": 5}, "HALF": {"width": 1}, "BITN": {"width": 3},
    "RL": {"width": 3}, "RL_LAST": {"width": 1}, "NRZI_LVL": {"width": 1}, "STUFF_PEND": {"width": 1}, "LB": {"width": 1},
    "SPEC": {"width": 2, "desc": "1 speculative (uncommitted) sampled bit + valid (see bit_engine.commit)"},
    "CRCCK": {"width": 32, "desc": "CRC checkpoint at the last committed RX byte boundary"},
    "EDGE_L": {"width": 17, "desc": "edge latch: armed, hit, clks-since-edge[14:0]"},
    "WD": {"width": 24, "desc": "raw-clock stall counter"},
    "MINSLACK": {"width": 8, "reset": "0xFF", "desc": "min clks between pending acceptance and activation since RUN, saturating"},
    "CYCLE": {"width": 32, "desc": "clks since RUN"},
    "BESTAT": {"width": 8, "desc": "{cause[3:0], bits_done[3:0]}; cause sticky until CLRF/CLR/RUN"},
    "MSGSEL": {"width": 6}, "MOK": {"width": 1}, "MARK": {"width": 2},
    "BRK": {"count": 2, "width": 9, "desc": "{en, pc}"}, "WATCH": {"width": 12, "desc": "{en, byte addr}"},
    "flags": {"ARMED": "", "RUN": "", "HELD": "SYS HALT with HOLD_ON_HALT", "HALTED": "debug halt", "FAULT": "sticky", "ERR": "sticky host protocol error", "IRQ": "sticky", "LATE": "sticky", "XFAULT": "sticky", "WDT_TO": "sticky", "ARB_LOST": "sticky", "TXINH": "TX inhibit after ARB_LOST (cleared by CLRF/RUN)", "OVR": "sticky", "DESEL": "sticky: stopped by ena=0", "HFLAG": "host doorbell", "MBV": "core->host MBOX valid", "LIVE": "BE inside a transaction", "WALKING": "ARM walker active"},
    "RUNORHOLD": "RUN | HELD | HALTED (any state in which intent can still reach a pad)"},
 "instruction_format": {"width": 16, "opcode_bits": "15:13", "classes": {
    "control": "executes in 1 clk at clk rate, never waits for TICK (+1 clk on a taken branch to another word or when prefetch was displaced; LD byte/word 3 clks via the landing FF, ST byte 4 clks (RMW), ST word 2 clks); ops marked 'implicit DRAIN' first stall until BE_IDLE",
    "paced": "SHIFT, WAIT, SET (DELAY 0..6), SYS END, SYS STREAM: accepted into the 1-deep pending slot when it is free (1 clk) and the scalar retires (WAIT, and MOV/LDST taking RXB, still block the CPU until satisfied). SET.Z and SYS PREFIX do not use the slot: they arm BNDBUF/PREFIX, which the next accepted paced op snapshots, so they can never modify an already queued op"}},
 "regmap_dst": REGMAP_DST, "regmap_src": REGMAP_SRC,
 "opcodes": opcodes,
 "prefix_bits": prefix_bits,
 "bit_engine": {
    "tick": "local TICK = (PRE==0); PRE <= DIV on TICK or PSYNC, else PRE-1; WAIT S satisfaction reloads PRE with the backdated phase (edge_latch). PRE runs whenever the core is ARMED. TICKEXT: use the source core's local TICK (cfg CFG1.TICKEXT)",
    "slot": "an active paced op owns slots of (1+DELAY) ticks per bit, or CFG0.NTQ ticks for single-half codecs when NTQ != 0; MAN and K bits are two halves of (1+DELAY) ticks each",
    "acceptance": "a paced op is accepted when the pending slot is empty: SR -> PSR, PREFIX and BNDBUF are snapshotted into the slot and cleared, the scalar retires",
    "activation": "the pending op becomes active at the first TICK at which the active op's last slot (including owed stuff) has ended, or the next TICK if the BE is idle: PSR -> OSR, the snapshotted BNDBUF/SIDE are applied at this boundary. Bit period is exactly (DIV+1)*(slot ticks)*halves clks independent of control code",
    "LATE": "if the active op ends while LIVE and the pending slot is empty: LATE <= 1, cause 6, release, LIVE <= 0; LATE_HALT -> FAULT",
    "END": "SYS END is a zero-length paced op: at its activation boundary its snapshotted BNDBUF/SIDE are applied (this is the final pin edge; for K the CK return to CPOL happens on this same boundary); LIVE <= 0 once every tagged capture of earlier ops has retired",
    "minslack": "MINSLACK <= min(MINSLACK, clks from acceptance to activation) for every op accepted while LIVE",
    "shift_tx": "SRC=SR shifts OSR; MSB_FIRST selects order. Each logical bit drives at slot start (h0 for MAN; per CPHA for K)",
    "shift_rx": "sampled at tick SP of the slot (each half at SP for MAN: bit = h1 sample, h0 == h1 -> missing mid-bit, see man_rx); K/CKEXT: from the pad capture flop (k_capture). Sampled bits pass the 1-bit commit stage, then ISR; after N+1 committed bits RXB <= bits right-aligned in wire order (MSB_FIRST: first bit is RXB[N]); RXV <= 1; if RXV was already 1 -> OVR (cause 8), new byte dropped. LB <= last committed (or driven, if O only) bit",
    "commit": "a sampled bit is speculative and fully private (no CRC fold, stuff/RL update, ISR, bits_done, RXB/RXV, SRAM write or counter change) until every terminate-enabled monitor candidate that started at or before its sample time is resolved; if none is pending it commits one clk after the sample. A candidate that fires discards the bit (rollback); one rejected by QUAL lets it commit. Because ACT=terminate requires QUAL < T_min (the shortest sample-to-sample interval including phase shortening), resolution always precedes the next sample and at most 1 speculative bit exists. A byte is published only when its last bit commits",
    "crc_checkpoint": "every write that starts a CRC calculation (CRCSEED, CRCLD, MOV/LDI to LFSR, LD W to LFSR, RUN) sets CRCCK <= the new LFSR in the same clk, so a terminate before the first complete byte restores the new seed, never a previous packet's residue. CRCCK <= LFSR (post-fold, including that byte's last bit) whenever an RX byte commits. On a terminate (causes 4, 5, 12) LFSR <= CRCCK, so the CRC (CRC_OK vs RES) covers exactly the committed whole bytes; a legal dribble bit before SE0 onset therefore cannot corrupt the residue (e.g. CRC-16/USB stays 800D0000 instead of 001A0000)",
    "k_capture": "for FASTIN pads CAPFF[p] registers uio_in[p] (no synchronizer: K/CKEXT is a timed synchronous interface constrained in STA). The capture happens ISKEW+1 clks after the clk edge that launches (K) or first observes (CKEXT) the sampling CK edge; each capture carries a tag {op id, bit index, valid}. Wire handoff and RX retirement are independent: the active op's wire sequence ends with its last h1 launch (edge 1 at Fclk/2), so the next queued op launches its h0 on edge 2 with no gap, while CAPFF captures the last bit on edge 2 and the tagged bit is committed/published (RXB/stream) on edge 3, attributed by its op id, never to the new op. DRAIN, END activation's LIVE<=0, BE_IDLE and implicit drains wait until the last tagged capture has retired. At DIV=0 only ISKEW=0 is legal (half = 1 clk)",
    "k_clock": "CPHA=0: h0 OUT<=b, CK<=CPOL; h1 CK<=~CPOL (sampling edge). CPHA=1: h0 CK<=~CPOL, OUT<=b; h1 CK<=CPOL (sampling edge). CK returns to CPOL at the end of the last h1 (= next activation boundary) and stays there while idle",
    "k_i2c": "CK_PIN in OD mode (I2C SCL). All SCL/SDA observations below use the qualified levels (CFG2.KQUAL clks of stability; PINS_F when KQUAL=0), so a sub-KQUAL spike can neither advance K nor change the sampled SDA. h0 = SCL pulled low; its (1+DELAY)-tick timer starts only when qualified SCL==0 is witnessed. h1 = SCL released; the high timer starts only at the qualified rise (clock stretching extends only the low phase); the sample is taken SP ticks after the observed rise. An early external fall during h1 ends h1 at that fall (clock synchronization); if SP was not yet reached the sample is the last stable high-phase value and LB marks it; the stall watchdog bounds the wait for the rise",
    "ckext": "CK_PIN is an input; halves are delimited by observed CK edges per CPOL/CPHA (slave); DELAY ignored; the stall watchdog bounds it",
    "crc": "single left-shift Galois LFSR: fb = LFSR[31] ^ b; LFSR <= (LFSR<<1) ^ (fb ? POLY : 0). Width w lives in LFSR[31:32-w] (left-aligned POLY/SEED/RES; lower bits 0). Feeding bits in wire time order gives IEEE 802.3 CRC-32 (POLY 04C11DB7, SEED FFFFFFFF, CRCINV 1, RES C704DD7B), CRC-16/USB (80050000, FFFF0000, 1, 800D0000), CRC-5/USB (28000000, F8000000, 1, 60000000), CRC-15/CAN (8B320000, 0, 0, 0). SRC=CRC sends LFSR[31]^CRCINV. MOV-to-LFSR, LD W, CRCSEED and CRCLD drain the BE first",
    "stuffing": "S=1, O: after a bit with RL == RL_MAX the BE inserts ~b in an extra slot (also after the op's last bit, before it completes); not folded into CRC; RL updates with it. S=1, I: the next sampled bit is the stuff bit: dropped; if it equals the previous bit -> STFERR (cause 3). RL_ONES=1 counts consecutive ones (0 resets), else equal bits",
    "codec": "NRZ identity; NRZI: 0 toggles NRZI_LVL; MAN: [~b, b]; DIFF drives OUT_PIN^1 = complement on codec writes only",
    "diff_rx": "with DIFF and I, each sample classifies the pair {OUT_PIN, OUT_PIN^1}: complementary -> data; both 1 (SE1) -> BITERR (cause 2); both 0 (SE0) -> the bit stays speculative and is resolved by the SE0 terminate monitor (rollback) or, if none fires within the slot, BITERR",
    "man_rx": "CODEC=MAN with I: both halves sampled at SP; h0 != h1 -> bit = h1; h0 == h1 (no mid-bit transition) -> end of carrier: the op terminates with cause 12 EOC (no release), the bit is discarded, bits_done reports the committed count. Phase correction (monitor ACT=phase on the pair) uses only edges within +/- half/2 of the expected mid-bit; edges near the bit boundary are ignored",
    "edge_latch": "EDGE_L arms at the sample point of the previous active op (or at WAIT acceptance when the BE is idle) and records the first transition to the awaited level plus clks elapsed since it. A WAIT EDGE whose edge already happened is satisfied at activation; with S=1, PRE is reloaded so that the next tick falls DIV+1 clks after the edge itself (backdated). This keeps UART RX centred on back-to-back frames with no idle gap",
    "set_z": "SET with DELAY=7 merges into BNDBUF (later SET.Z wins per bit); BNDBUF is snapshotted by the next accepted paced op and applied atomically at that op's activation boundary",
    "prefix": "SYS PREFIX arms PREFIX; the next accepted paced op snapshots it; a second PREFIX before acceptance replaces it",
    "compare_priority": "at each sample of an op with O and I, in this order: (1) stuff slot (S): first the stuff check - seen == previous committed bit (6th identical sample) -> STFERR (Bosch 7.1: this covers a recessive stuff bit overwritten dominant during arbitration, which is a stuff error and not a bit error); only if the stuff check passes, sent != seen -> BITERR. (2) data slot with prefix ARB: sent 1 & seen 0 -> ARB_LOST; sent 0 & seen 1 -> BITERR. (3) data slot with prefix BCHK: sent != seen -> BITERR. (4) otherwise no compare",
    "arb_lost": "ARB_LOST (cause 1): fold the OBSERVED bit into the CRC, release (S6), the active op continues listen-only (O suppressed, sampling and CRC on observed bits) for its remaining bits, the pending op is discarded if it has O, TXINH <= 1: every later op with O is converted to listen-only until SYS CLRF (fresh transmitter start or firmware-issued receiver ACK)",
    "phase_correction": "monitor ACT=phase: at most one adjustment per bit, none for an edge in tick 0. Edge at tick e of slot length L: if e <= SP (late, positive error) the sample point and the slot end both move by min(e, SJW+1) ticks; if e > SP (early, negative error) the slot is shortened by min(L-e, SJW+1) ticks. With MONn.PGATE=1 (CAN only, OLD=1 NEW=0 on RXD) the edge is eligible only if the previous committed sample was recessive, and positive corrections are suppressed in bits where this core drove dominant. PGATE=0 (USB J<->K, generic) has no such gating. CODEC=MAN additionally uses only mid-bit-window edges (man_rx). Hard sync is WAIT EDGE S at bus idle",
    "monitors": "2 per core (CFG3/CFG4); inputs are synchronized pads (filtered). Match: {PA,PB} masked by MSK changes OLD->NEW (or NEW->OLD with BIDIR), or with ANY_OLD from any different masked state into NEW; NEW must then persist QUAL clks; onset time = first clk of NEW. Every event sets sticky MONn; JMP 14/15 tests without clearing; WAIT SRC=1 consumes (clears) it; CLRF clears both. ACT=terminate aborts the active op only if its EVEN bit is set: cause 4/5, uncommitted bits rolled back, pending op discarded, release only if MONn.REL",
    "stream": "SYS STREAM is a paced op. At acceptance it snapshots L, BP0, BP1 and the ARG flags; the CPU-visible BP0/BP1 are frozen and CPU writes to them while the stream is pending/active -> FAULT. Bytes use per-byte flags {C,S,K} and slot DELAY (or NTQ). At normal end or abort: all completed RX bytes are flushed (RMW for a partial word), uncompleted bits are discarded, BP0/BP1 <= start + bytes done, SCNT <= L - bytes done, bits_done = committed bits of the incomplete byte; then the stream retires",
    "abort_causes": {"0": "none", "1": "ARB (arbitration lost)", "2": "BITERR (incl. SE1, Manchester half error, I2C/ARB-field mismatch)", "3": "STFERR", "4": "MON0 terminate", "5": "MON1 terminate", "6": "LATE", "7": "WDT", "8": "OVR", "9": "XFAULT (write to unowned pad)", "10": "PTRFAULT", "11": "HOOK_FINJ (reserved)", "12": "EOC (Manchester end of carrier)", "13": "reserved", "14": "reserved", "15": "FAULT (illegal/reserved encoding or config, PC >= 2*CODE_TOP)"},
    "release": "release = POUT |= REL_HI | ODMASK_c, POE &= ~REL_Z, where ODMASK_c are the pads this core owns in MODE 2/3 (OD release is unconditional and independent of the programmable masks). Applied for causes 1,2,3,6,7,9,10,15 and for 4/5 only when MONn.REL=1; never for 8, 12 or a normal END. It writes intent only; CLRF/CLR never restore drive; drive returns only via a new paced write after the cause is cleared"},
 "inputs": {"sync": "every pad and the host strobe: 2-FF synchronizer; PINS_F = agree-of-2 filter (changes only when two consecutive synced samples agree); FASTIN pads are additionally captured by CAPFF for K/CKEXT", "latency": "3 clks (filtered PINS_F); CAPFF per k_capture", "shared": "one synchronizer per pad feeds all cores and the LA (identical value on the same clk)", "i2c_spikes": "Fast-mode 50 ns spikes: set monitor QUAL >= 4 clks at 60 MHz, >= 7 clks at 120 MHz; the K I2C rise/fall witness uses PINS_F plus CFG-chosen tick timing"},
 "pin_ownership": {
    "OWN": "global 32-bit: OWN[p] = bits 4p+3:4p = {MODE[1:0], CORE[1:0]}",
    "modes": {"0": "unowned (Hi-Z)", "1": "push-pull exclusive to CORE", "2": "open-drain exclusive to CORE (only pulls low)", "3": "shared open-drain: any core may pull low (CORE ignored)"},
    "pad_out": "uio_out[p] = (MODE==1) ? POUT_core[p] : 0",
    "pad_oe": "uio_oe[p] = ena & ( MODE==1: ARMED_c & RUNORHOLD_c & POE_c[p] | MODE==2: ARMED_c & RUNORHOLD_c & POE_c[p] & ~POUT_c[p] | MODE==3: OR over cores k (ARMED_k & RUNORHOLD_k & POE_k[p] & ~POUT_k[p]) )",
    "write_rule": "host EXT OWN only. Accepted only if every involved core has RUNORHOLD=0 (not running, not HELD, not HALTED): the old owner, the new owner, and for a change from or to MODE 3 all four cores; else ERR, OWN unchanged",
    "handoff": "on an accepted change: pad p is Hi-Z for >= 1 clk (break before make); POE[p] <= 0 and POUT[p] <= 1 in the old owner and in the new owner (for MODE 3: in all cores), so no stale intent survives; the new owner must issue a fresh SET/paced write to drive",
    "non_owner": "a core's POUT/POE change on a pad it does not own is masked and raises XFAULT (cause 9, release)",
    "snoop": "every core reads all 8 pads via PINS_F; no path from a core to another core's POUT/POE/CFG",
    "invariant": "push-pull pads have exactly one driver select; OD pads can only sink; therefore no dual-driver short is representable"},
 "mailbox": {
    "channels": "for each ordered pair (src core, dst core), src != dst: 2-entry FIFO of bytes (12 channels); per core one 1-entry host->core channel (HIN) and one 1-entry core->host channel (MBOX + MBV)",
    "send": "MOV/LDI DST 6: if the MSGSEL.dst channel is not full after this clk's pop -> enqueue, MOK=1 (means enqueued, not consumed); else MOK=0, byte not sent; dst=self or invalid -> MOK=0. To host: accepted only if MBV=0 (MBOX <= v, MBV <= 1)",
    "recv": "MOV SRC 6: pop MSGSEL.src channel -> v, MOK=1; empty -> v=0, MOK=0. From host: pop HIN",
    "same_clk": "pop is evaluated before push: a full FIFO with a pop and a push in the same clk stays full and accepts the push; an empty FIFO with both returns empty (MOK=0, no bypass) and enqueues the push",
    "flush": "RUN, RUN_AT switch, STOP and DISARM of core c empty every channel into and out of c (incl. HIN, MBV); flush wins over a same-clk SEND/RECV by any core (that SEND reports MOK=0)",
    "host": "STAT returns STATUS with MBOX/MBV and then clears MBV (consume); EXT HSEND writes HIN if empty else ERR",
    "status": "JMP MRX / WAIT SRC=2: any incoming channel (incl. HIN) non-empty",
    "fairness": "each channel is independent; no shared bus arbitration; never blocks"},
 "watchdog": {
    "counter": "WD counts raw clks (not ticks) while the CPU is stalled on: WAIT, a full pending slot, RXB take, DRAIN/implicit DRAIN, K-I2C or CKEXT edge waits. It holds (does not count) while debug-HALTED and resets when any instruction retires",
    "timeout": "WD == WDT*65536 with WDT != 0 (CFG5, host-only): WDT_TO, cause 7, release; WDT_HALT -> FAULT + RUN<=0; else the stalled instruction falls through (WAIT abandoned, RXB take returns 0, a blocked paced op is dropped)"},
 "quiescence": {
    "definition": "a core is quiescent when: no BE op is active or pending, no RMW is in progress, no SRAM request is outstanding, no stream word is unflushed, and its pads carry no intent (POE=0)",
    "stop": "STOP (and DISARM, ena=0, WDT_HALT, LATE_HALT, FAULT): (1) issue stops at once; (2) the BE active/pending ops are cancelled, uncompleted bits and unflushed partial RX words are discarded; (3) an RMW whose read edge n precedes the STOP clk completes its write at n+2 (commit frontier = SRAM writes whose read or write edge was issued before the STOP clk); (4) outstanding reads are discarded; (5) POE <= 0, POUT <= 0xFF; (6) GEN++; then HACK. At most 4 clks. No later write can reach the SRAM, so a reloaded image is never touched by the old program",
    "run": "RUN/RUNM/RUN_AT are accepted only on a quiescent ARMED core with RUNORHOLD=0; else ERR. A queued RUN_AT is taken at SYS YIELD: (a) implicit DRAIN (BE idle, last tagged RX retired, RX flushed); (b) POE <= 0, POUT <= 0xFF on the next clk (the core is now quiescent; pads Hi-Z/recessive); (c) on the following clk the RUN actions below run and fetch starts at the new ENTRY. Without a queued switch YIELD is a NOP. They clear BE/CRC/stuff/NRZI/RXV/edge latch/flags/MINSLACK/CYCLE, flush mailboxes, GEN++, PC <= ENTRY",
    "priority": "same-clk events resolve as: rst_n > DISARM > STOP/ena=0 > FAULT (incl. WDT_HALT, LATE_HALT) > BRK/WATCH/HALT > ordinary commits; a BRK on the clk of a STOP is dropped; a write already past its commit frontier completes"},
 "logic_analyser": {
    "select": "host CORE 4",
    "sample_word": {"7:0": "pads P[7:0] (synced)", "11:8": "BE LIVE of cores 3..0", "13:12": "MARK[1:0] of core LACFG0.MKSRC", "14": "trigger seen", "15": "0 = sample word, 1 = delta word (bits 14:0 = clks since previous stored sample)"},
    "LACFG0": {"MODE": F("1:0", "", enum={"0": "off", "1": "periodic every LADIV+1 clks (one sample word per period, LADIV >= 1)", "2": "on change (delta word then sample word)", "3": "reserved"}), "LADIV": F("17:2", ""), "TRIG": F("19:18", "", enum={"0": "immediate", "1": "pattern (LACFG1)", "2": "any core FAULT/ATTN", "3": "MARK change"}), "MKSRC": F("21:20", ""), "RSV": F("30:22", "reserved, must be 0"), "HOOK_REPLAY": F("31", "reserved hook for LA replay into a core's input path; must be 0 in v2.0")},
    "LACFG1": {"TMASK": F("15:0", ""), "TVAL": F("31:16", "")},
    "LACFG2": {"POST": F("8:0", "records (sample words) stored after the trigger record; 0 = stop right after the trigger record"), "RSV": F("31:9", "reserved, must be 0")},
    "writes": "one whole 16-bit word per clk, never a read of the LA macro in the same clk",
    "change_mode": "each change produces a record {delta word, sample word} written in that order. Records enter a 4-record FIFO plus one reserved trigger entry; the writer drains one word per clk. If the FIFO is full a non-trigger change is not stored, LOST (8-bit saturating) increments and OVF <= 1. The record that satisfies the trigger is always admitted (into the reserved entry if the FIFO is full), so TRIG_PTR always addresses a stored sample word; with POST=0 the LA stops on the clk after that sample word is written, and the frozen record is read back like any other. The first record after arming has delta = clks since arming. If no change occurs for 32767 clks a delta-only record (0xFFFF) is written to chain long gaps",
    "ring": "512-word circular buffer; WRAPPED <= 1 when WR_PTR passes 511; TRIG_PTR = address of the trigger record's SAMPLE word",
    "control": "CORE 4 + RUN arms (clears pointers, flags, LOST), STOP stops; it also stops by itself POST records after the trigger. RCFG readback is a coherent single-clk snapshot; status freezes when the LA stops",
    "readout": "CORE 4 + ADDR + RD returns {16'h0, word}; RD while running -> ERR"},
 "host_protocol": {
    "pins": "see pinout_v2.md", "handshake": "as v1: host sets HD/HCMD, toggles HSTB; device sets HACK = HSTB when done (STOP/DISARM/ARM: after completion)",
    "nibble_order": "most-significant nibble first",
    "target": "every command applies to the core selected by CORE (reset 0); CORE 4 = LA; CORE F = global (OWN readback, STOP all)",
    "commands": {
      "0x0": {"name": "NOP", "args": 0},
      "0x1": {"name": "ADDR", "args": 3, "desc": "HA <= a[8:0] (word address); RCFG/WCFG use HA[3:0]"},
      "0x2": {"name": "WR", "args": 8, "desc": "mem[HA] <= word (whole word); HA++. CODE word while ARMED or WALKING -> ERR; waits for the port (never lost inside an RMW)"},
      "0x3": {"name": "RD", "args": 0, "desc": "HBUF <= mem[HA]; HA++"},
      "0x4": {"name": "WCFG", "args": 8, "desc": "CFG[HA[3:0]] <= word (0..5 core, 0..2 LA); ARMED, WALKING, RSV != 0 or illegal field -> ERR, unchanged"},
      "0x5": {"name": "RCFG", "args": 0, "desc": "HBUF <= readback[HA[3:0]]"},
      "0x6": {"name": "ARM", "args": 4, "desc": "only when DISARMED and not WALKING (else ERR): start ARM walker; ARMED <= 1 iff crc16 == walked CRC, else ERR and stays DISARMED"},
      "0x7": {"name": "RUN", "args": 0, "desc": "see quiescence.run; CORE 4: arm LA"},
      "0x8": {"name": "STOP", "args": 0, "desc": "see quiescence.stop; CORE F: all cores; CORE 4: stop LA"},
      "0x9": {"name": "DISARM", "args": 0, "desc": "STOP + ARMED <= 0; during WALKING: abort the walk, ARMED stays 0"},
      "0xA": {"name": "DOOR", "args": 0, "desc": "HFLAG <= 1"},
      "0xB": {"name": "STAT", "args": 0, "desc": "HBUF <= STATUS (readback 6), then MBV <= 0"},
      "0xC": {"name": "CLR", "args": 0, "desc": "clear ERR, FAULT, IRQ, LATE, XFAULT, WDT_TO, ARB_LOST, TXINH, OVR, DESEL, BESTAT.cause; never changes POUT/POE"},
      "0xD": {"name": "CORE", "args": 1, "desc": "select target: 0..3 core, 4 LA, F global; others -> ERR"},
      "0xE": {"name": "EXT", "args": "1 + per subop", "subops": {
          "0x0": {"name": "RUN_AT", "args": 2, "desc": "pc >= 2*CODE_TOP -> ERR. ENTRY <= pc; if RUN=0: RUN. If RUN=1: switch queued, taken at the next SYS YIELD per quiescence.run (drain, clear pad intent, then jump)"},
          "0x1": {"name": "RUNM", "args": 1, "desc": "RUN every core in mask[3:0] on the same clk with PRE <= DIV in all (phase-aligned); every masked core must pass quiescence.run and ENTRY < 2*CODE_TOP, else none started, ERR"},
          "0x2": {"name": "SETENTRY", "args": 2, "desc": "pc >= 2*CODE_TOP -> ERR; else ENTRY <= pc"},
          "0x3": {"name": "HALT", "args": 0, "desc": "debug halt: stop issue after the current instruction; BE finishes active+pending (may LATE); pins keep intent; HALTED counts as RUNORHOLD"},
          "0x4": {"name": "RESUME", "args": 0},
          "0x5": {"name": "STEP", "args": 0, "desc": "issue exactly one instruction while HALTED (a paced op is accepted; it runs on the slot grid)"},
          "0x6": {"name": "BRK", "args": 3, "desc": "nibble0 = {EN, 0, 0, N}; nibbles1-2 = pc; hit -> HALTED + IRQ before execution"},
          "0x7": {"name": "WATCH", "args": 3, "desc": "nibble0 = {EN, a10, a9, a8}; nibbles1-2 = a7..0 byte address; any engine ST/STREAM write covering it -> HALTED + IRQ after the write"},
          "0x8": {"name": "OWN", "args": 2, "desc": "nibble0 = pad p (0..7); nibble1 = {MODE[1:0], CORE[1:0]}; see pin_ownership.write_rule/handoff"},
          "0x9": {"name": "HSEND", "args": 2, "desc": "byte into HIN of the selected core if empty, else ERR"},
          "0xA-0xE": {"name": "reserved", "desc": "ERR"},
          "0xF": {"name": "HOOK_FINJ_CTL", "desc": "reserved hook: future fault-injector control; ERR in v2.0"}}},
      "0xF": {"name": "HOOK_LA_REPLAY", "args": 0, "desc": "reserved hook: future LA replay; ERR in v2.0"}},
    "readback": {
      "0-5": "CFG0..CFG5 (core) / LACFG0..2 (LA)",
      "6": "core STATUS = {MBOX @31:24, PC @23:16, MBV @15, DESEL @14, GEN[1:0] @13:12, WALKING @11, LIVE @10, OVR @9, ARB_LOST @8, WDT_TO @7, XFAULT @6, LATE @5, IRQ @4, ERR @3, FAULT @2, RUN @1, ARMED @0}; HALTED/HELD in global_F_1. LA STATUS = {rsv @31:22, OVF @21, WRAPPED @20, TRIGGERED @19, RUNNING @18, TRIG_PTR[8:0] @17:9, WR_PTR[8:0] @8:0}",
      "7": "{MINSLACK[7:0], BESTAT[7:0], X[7:0], Y[7:0]}",
      "LA_7": "{rsv[23:0], LOST[7:0]}",
      "8": "LFSR", "9": "POLY", "10": "SEED", "11": "RES",
      "12": "{BP1[10:0] @31:21, BP0[10:0] @20:10, PH[2:0] @9:7, RXV @6, Z @5, MOK @4, LB @3, TXINH @2, HFLAG @1, rsv @0}",
      "13": "CYCLE",
      "14": "{SR[7:0], RXB[7:0], POE[7:0], POUT[7:0]}",
      "15": "{SCNT[11:0] @31:20, MSGSEL[5:0] @19:14, MARK[1:0] @13:12, PREFIX_VALID @11, rsv @10:0}",
      "global_F_0": "OWN[31:0]", "global_F_1": "{rsv[11:0], HELD[3:0], FAULT[3:0], HALTED[3:0], ARMED[3:0], RUN[3:0]}"},
    "arm_walker": "CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, refin/refout false, xorout 0) over the nibble stream of CODE words 0..CODE_TOP-1 read from the SRAM in address order (MS nibble first) followed by CFG0..CFG5; about (CODE_TOP+6)*32 clks. Snapshot: CODE and CFG are immutable while WALKING because WR-to-CODE, WCFG and ARM are rejected (ERR, not applied); DATA host writes may continue (not covered). DISARM aborts the walk. ARM on an ARMED core -> ERR (DISARM first). Check: CRC of ASCII '123456789' = 0x29B1",
    "load_flow": ["CORE c", "DISARM", "WCFG CFG0..CFG5", "ADDR 000; WR code words and LOADCFG records (CODE region, CRC-covered)", "ADDR CODE_TOP; WR data words and CRCLD records (DATA region)", "EXT OWN for each pad (involved cores not RUNORHOLD)", "ARM crc16", "RUN, EXT RUN_AT pc or EXT RUNM mask"]},
 "timing_examples": TIMING,
 "protocol_paths": {
    "spi_jtag": "K with FASTIN + CAPFF on MISO/TDO; duplex 0x96/0x3C with alternating MISO in all four CPOL/CPHA modes; JTAG 7+1: shift o i k n7 then sys prefix side=high + shift o i k n1 (TMS high only for the 8th capture), then prefix side=low on the next op",
    "usb_ls_rx": "MON0: ACT=phase, PGATE=0 on the D+/D- pair, ANY_OLD=0, BIDIR=1, OLD=10 NEW=01 (J<->K), 8 TQ/bit rows. MON1: ACT=terminate, ANY_OLD=1, NEW=00 (SE0), MSK=11, QUAL 20 clks @60 / 40 @120 (legal 670 ns EOP still qualifies; below T_min = 35 / 70 clks with SJW=0), REL=0. SE0 onset rolls back the speculative bit; dribble: the incomplete byte (bits_done <= 7) is never published and the CRC is restored from crc_checkpoint, so CRC_OK checks exactly the committed whole bytes. SE1 -> BITERR. Bus reset (SE0 > 2.5 us): WAIT on MON1 then a timed check of PINS_F",
    "usb_ls_tx": "SET.Z group writes change D+/D- atomically (K->J); EOP = set clr 0x03 for 2 bit cells, set high J for 1, then END",
    "ethernet": "TX: STREAM o c from the frame, SHIFT o n8 crc x4, then a both-pad end action: set.z on both TD pads + END (TP_IDL: TD+ high >= 250 ns, then idle). RX: MAN man_rx with mid-bit-only phase correction; carrier end = EOC (cause 12)",
    "can": "NTQ 12, SP 10, SJW per network; hard sync WAIT EDGE S at idle; MON0 ACT=phase, PGATE=1 on RXD OLD=1 NEW=0; prefix ARB only on identifier/RTR (and SRR/IDE for extended) bits; prefix BCHK elsewhere except the ACK slot (listen); TXINH after loss",
    "i2c": "SCL in OD mode with k_i2c; SDA OD; prefix ARB on transmitted address/data bits, ACK bit without ARB; MON0/MON1 terminate on (SCL,SDA) 11->10 (START/Sr) and 10->11 (STOP) with REL=1 so stale SDA/ACK drive is dropped",
    "uart_rx": "see the UART RX timing row note: blocking RXB take after each 1-bit START/stop SHIFT I before branching (never LB), edge latch armed at the stop sample for back-to-back frames"},
 "required_vectors": ["TICKEXT consumer with a terminate monitor: QUAL = T_min(source DIV) - 1 ok, = T_min FAULT; source LOADCFG changing DIV while consumer runs -> FAULT", "CKEXT op with terminate QUAL=1 -> FAULT at activation, QUAL=0 ok", "UART stop = 0 after a data bit 1 and stop = 1 after a data bit 0 (blocking RXB take)", "terminate QUAL = T_min - 1 (ok) and T_min (FAULT) with a phase monitor shortening the slot, both clocks", "CRCSEED after a good USB packet then EOP before byte 1 -> CRC restored to the new seed, CRC_OK = 0", "two rapid RUN/STOP restarts with a same-clk BRK, STOP and SRAM write return", "LOADCFG at w = CODE_TOP-4 (FAULT) and CODE_TOP-5 (ok)", "CRCLD at w = 510 (PTRFAULT)", "STREAM BP1 = DATA+1, L = 4 (two partial RMW words) and BP1 = 2047, L = 2 (PTRFAULT)", "host WR to the word under an in-progress RMW", "SPI 0x96/0x3C duplex, alternating MISO, 4 modes, both clocks", "JTAG 7+1 TMS", "CAN arbitration loss with receive of the winner, ACK slot, corrupted stuff bit", "USB LS EOP with 670 ns SE0, SE1, dribble", "Ethernet min frame TX FCS C6 E8 12 98 and RX EOC", "UART back-to-back 0x00 then 0x55", "I2C repeated START while a target waits for a byte, STOP, released-SDA arbitration", "OWN handoff from a HELD core (ERR)", "ena drop mid-frame (DESEL, no resume)", "mailbox full+pop+push same clk, flush during SEND", "LA change mode at one change per clk (LOST/OVF)", "queued RUN_AT at YIELD with POE=1 (pads released before the new entry)", "STOP during an RMW with a waiting host write (host write commits after n+2)", "SPI Fclk/2 back-to-back ops: last RX bit retires on edge 3 while the next op launches on edge 2", "CAN recessive stuff bit overwritten dominant in arbitration -> STFERR, not BITERR", "USB RX early and late J/K edges at 8 TQ/bit", "USB dribble bit before SE0 -> CRC_OK from the checkpoint", "I2C 40 ns SCL low spike with KQUAL", "ena 1->0->1 with a HELD OD core (no re-drive)", "LA trigger on a full change FIFO, POST=0 readback"],
 "safety_invariants": [
    {"id": "S1_ARM_WALK", "desc": "a core can RUN only when ARMED; ARMED only when the walked CRC over the actual SRAM code image + CFG0..5 matches the host value; CODE/CFG cannot change during the walk"},
    {"id": "S2_WP", "desc": "CODE and CFG of an ARMED core are not writable by host; engine accesses below CODE_TOP*4 or past 2047 fault before access"},
    {"id": "S3_OWN", "desc": "pad drive only via OWN; one push-pull driver per pad; OD can only sink; ena=0 or not ARMED -> no drive; ownership changes only between non-driving cores with stale intent cleared"},
    {"id": "S4_SYNC", "desc": "all pads and HSTB pass a 2-FF synchronizer; only FASTIN K/CKEXT capture flops are timed synchronous inputs"},
    {"id": "S5_WDT", "desc": "the raw-clock stall watchdog (host-only CFG5) bounds every CPU stall when WDT != 0"},
    {"id": "S6_RELEASE", "desc": "release (bit_engine.release) writes recessive intent for the listed causes; OD pads always release; flags never restore drive"},
    {"id": "S7_EPOCH", "desc": "RUN/RUN_AT/RUNM only from quiescence; STOP reaches quiescence with a defined commit frontier before HACK; GEN tags stale returns as defence in depth"},
    {"id": "S8_WHOLE_WORD", "desc": "all core SRAM writes are whole 32-bit words and all LA SRAM writes are whole 16-bit words (RMW for bytes, under a 2-clk port lock), so FastASIC infers the 1P macros"}],
 "reserved_hooks": {
    "fault_injector": ["SYS FN 14 HOOK_FINJ", "PREFIX bit 2 HOOK_FINJ", "host EXT 0xF HOOK_FINJ_CTL", "abort cause 11"],
    "la_replay": ["LACFG0 bit 31 HOOK_REPLAY", "host command 0xF HOOK_LA_REPLAY", "WAIT bit 4 HOOK"]},
 "assembler_hints": {
    "syntax": "jmp x--, loop | jmp !rxv, l | wait 0 pin 3 s edge [d] | shift o i c s k n8 [d] src=sr|crc|zero|one | set high 0x01 [d] | set.z clr 0x03 | ldi bp0, 0x40 | mov sr, rxb | ld sr, [bp0+0]+ | st rxb, [bp1+0]+ | sys prefix side=high arb crc_in even=mon0 | sys stream o c | sys crcld 0x1F0 | sys loadcfg 0x7A | sys yield",
    "budget_check": "the assembler must prove, on every path between two paced ops of a LIVE transaction, control clks (incl. implicit DRAIN, RMW and worst-case port waits) <= slot clks of the active op; it reports worst case at 60 and 120 MHz and rejects otherwise",
    "word_packing": "word = instr[2n] | (instr[2n+1] << 16)"}
}

for k, f in spec["logic_analyser"].items():
    if k.startswith("LACFG"):
        check_tiling(f, 32, k)
for k in ("CFG0", "CFG1", "CFG2", "CFG3", "CFG4", "CFG5"):
    assert spec["config_regs"][k]["fields"], k
assert abs(416.64 * 191.34 - spec["topology"]["core_sram"]["area_um2"]) < 1e-6
assert abs(236.8 * 191.34 - spec["topology"]["la_sram"]["area_um2"]) < 1e-6

json.dump(spec, open(OUT, "w"), indent=1)
print("ok: 8 opcodes tile 16 bits, prefix tiles 9, CFG0..5 and LACFG0..2 tile 32, enums complete, timing rows checked")
