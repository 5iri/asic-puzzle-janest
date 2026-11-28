#!/usr/bin/env python3
"""pe256/sw_v2/asm_v2.py -- PE-256 v2 assembler / disassembler / budget checker / image packer.

Zero dependencies (stdlib only). Encodings are pinned to
pe256/spec/isa_v2.json v2.0.4:

  JMP   op=0 : COND[12:9] INV[8] TARGET[7:0]
  WAIT  op=1 : DELAY[12:10] S[9] POL[8] EDGE[7] SRC[6:5] HOOK[4]=0 RSV[3]=0 PIN[2:0]
  SHIFT op=2 : DELAY[12:10] N[9:7] O[6] I[5] SRC[4:3] C[2] S[1] K[0]
  SET   op=3 : DELAY[12:10] MODE[9:8] MASK[7:0]
  LDI   op=4 : DST[12:10] RSV[9:8]=0 IMM[7:0]
  MOV   op=5 : DST[12:10] SRC[9:7] FN[6:5] RSV[4:0]=0
  LDST  op=6 : ST[12] P[11] INC[10] W[9] R[8] OFF[7:0] (signed)
  SYS   op=7 : FN[12:9] ARG[8:0]

Assembly language
-----------------
    ; # // comments (to end of line)
    label:                          ; code label at current PC (16-bit insn addr)
    NAME = expr                     ; constant (.equ NAME, expr also works)
    .org 0x10                       ; set 16-bit instruction address 0..255
    .word 0x1234, label+2           ; raw 16-bit code words
    .code_top 64                    ; CODE words = [0, CODE_TOP), 1..128 (dflt 64)
    .cfg0 0x... ... .cfg5 0x...     ; CFG image for ARM CRC + legality checks
    .dorg 0x40                      ; set 32-bit data word address
    .dword 0x12345678, ...          ; raw 32-bit data words
    .budget 521 1042                ; min slot clks at 60 / 120 MHz for checker
    .macro NAME a b / ... / .endm   ; textual macros, $arg or {arg} substitution

    jmp x--, loop      | jmp !rxv, l   | jmp indirect
    wait pin 3 == 1 s edge d 2
    wait mon0 | wait mrx | wait hflag
    shift o i c s k n8 d 2 src=sr|crc|zero|one
    set high 0x01 d 2 | set.z clr 0x03
    ldi bp0, 0x40 | ldi msg, 0x41
    mov sr, rxb | mov x, y, xor
    ld sr, [bp0+0]+ | ld x, [bp1+4]+ | ld.w lfsr, [bp0+0]
    st rxb, [bp1+0]+ | st.w lfsr, [bp0+4]
    sys prefix side=high arb crc_in even=mon0 bchk
    sys stream o i c s k d 2 | sys crcld 0x140 | sys loadcfg 0x10
    sys halt|drain|psync|rlclr|crcseed|clrf|end|yield|nop|msgsel|irq|mark

Word packing: pairs of 16-bit instructions -> one 32-bit SRAM word
(low half = even 16-bit address). Gaps filled with SYS NOP (0xE000).
CODE region = words [0, CODE_TOP). DATA words may be placed at any
word address; the packer emits a full 512-word image (holes read 0).

ARM image CRC: CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF) over the
nibble stream the host sends with WR (MS nibble first) = big-endian
bytes of CODE words 0..CODE_TOP-1 in address order, followed by the
big-endian bytes of CFG0..CFG5. The printed `arm=` value is the
argument for the host ARM command. Check: CRC of ASCII '123456789'
is 0x29B1.

Slot-budget checker: on every control path between two consecutive
paced ops (WAIT / SHIFT / SET d0..6 / SYS END / SYS STREAM) of a LIVE
transaction, worst-case control clocks (1 per control insn, +1 on a
taken branch to another word, LD byte/word 3, ST byte 4, ST word 2,
implicit-DRAIN ops act as barriers) must be <= the slot clocks of the
active op. The checker reports the worst gap and fails the assembly
when a `.budget A B` line (or --slot60/--slot120) declares the slot
and the gap exceeds it.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import struct
import sys

DEFAULT_SPEC = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "..", "spec", "isa_v2.json")
SPEC_VERSION = "2.0.4"
SRAM_WORDS = 512
NOP_WORD = 0xE000  # SYS fn 0 NOP, ARG 0
DEFAULT_CODE_TOP = 64


# ---------------------------------------------------------------------------
# CRC helpers (pure, no deps)
# ---------------------------------------------------------------------------

def crc16_ccitt(data: bytes, init: int = 0xFFFF, poly: int = 0x1021,
                xorout: int = 0x0000, reflect: bool = False) -> int:
    """CRC-16/CCITT-FALSE by default. Set reflect=True,poly=0xA001 for ARC."""
    if reflect:
        crc = init
        for byte in data:
            crc ^= byte
            for _ in range(8):
                crc = (crc >> 1) ^ (poly if crc & 1 else 0)
        return (crc ^ xorout) & 0xFFFF
    crc = init
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ poly) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return (crc ^ xorout) & 0xFFFF


def eth_crc32(data: bytes) -> int:
    """Ethernet CRC32 (reflected, init/XOR 0xFFFFFFFF). '123456789'->0xCBF43926."""
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ 0xEDB88320 if crc & 1 else crc >> 1
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF


def arm_crc16(code_words32: list[int], cfg_words: list[int]) -> int:
    """Host ARM CRC over CODE[0..CODE_TOP) words + CFG0..CFG5 (BE bytes)."""
    raw = b"".join(struct.pack(">I", w & 0xFFFFFFFF) for w in code_words32)
    raw += b"".join(struct.pack(">I", w & 0xFFFFFFFF) for w in cfg_words)
    return crc16_ccitt(raw)


# ---------------------------------------------------------------------------
# Errors / spec loading
# ---------------------------------------------------------------------------

class AsmError(Exception):
    pass


def load_spec(path: str | None) -> dict:
    if not path:
        return {}
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}
    except json.JSONDecodeError as e:
        raise AsmError(f"bad spec JSON {path}: {e}")


def spec_version(spec: dict) -> str:
    return str(spec.get("version", "?")) if spec else "?"


# ---------------------------------------------------------------------------
# Name tables (pinned to isa_v2.json v2.0.4)
# ---------------------------------------------------------------------------

JMP_CONDS = {
    "always": 0, "al": 0,
    "x--": 1, "xnz": 1, "x--dec": 1,
    "y--": 2, "ynz": 2,
    "pin": 3, "pins": 3, "pins_f": 3,
    "lb": 4, "lb1": 4,
    "z": 5, "zero": 5,
    "crc_ok": 6, "crcok": 6, "crcokay": 6,
    "abort": 7,
    "rxv": 8,
    "pend_free": 9, "pendfree": 9, "pend": 9,
    "be_idle": 10, "idle": 10, "beidle": 10,
    "mok": 11,
    "mrx": 12, "msg": 12,
    "hflag": 13, "door": 13,
    "mon0": 14,
    "mon1": 15,
}
JMP_CONDS_CANON = {0: "always", 1: "x--", 2: "y--", 3: "pin", 4: "lb",
                   5: "z", 6: "crc_ok", 7: "abort", 8: "rxv",
                   9: "pend_free", 10: "be_idle", 11: "mok", 12: "mrx",
                   13: "hflag", 14: "mon0", 15: "mon1"}

SET_MODES = {
    "low": 0, "clr": 0, "clear": 0, "pout_clr": 0,
    "high": 1, "set": 1, "pout_set": 1,
    "oe_off": 2, "oe_clr": 2, "in": 2, "poe_clr": 2,
    "oe_on": 3, "oe_set": 3, "out": 3, "poe_set": 3,
}
SET_MODES_CANON = {0: "low", 1: "high", 2: "oe_off", 3: "oe_on"}

LDI_DSTS = {"x": 0, "y": 1, "sr": 2, "ph": 3, "bp0": 4, "bp1": 5,
            "msg": 6, "mbox": 6, "lfsr": 7}
LDI_DSTS_CANON = {0: "x", 1: "y", 2: "sr", 3: "ph", 4: "bp0", 5: "bp1",
                  6: "msg", 7: "lfsr"}

MOV_DSTS = dict(LDI_DSTS)
MOV_DSTS_CANON = dict(LDI_DSTS_CANON)
MOV_SRCS = {"x": 0, "y": 1, "sr": 2, "rxb": 3, "rx": 3,
            "pins": 4, "pins_f": 4, "p": 4,
            "bestat": 5, "stat": 5,
            "msg": 6, "mbox": 6,
            "lfsr": 7, "lfsrhi": 7}
MOV_SRCS_CANON = {0: "x", 1: "y", 2: "sr", 3: "rxb", 4: "pins",
                  5: "bestat", 6: "msg", 7: "lfsr"}
MOV_FNS = {"pass": 0, "mov": 0, "=": 0,
           "not": 1, "~": 1, "inv": 1,
           "xor": 2, "^": 2,
           "inc": 3, "+1": 3}
MOV_FNS_CANON = {0: "pass", 1: "not", 2: "xor", 3: "inc"}

SYS_FNS = {
    "nop": 0, "halt": 1, "irq": 2, "mark": 2, "clrf": 3, "end": 4,
    "drain": 5, "psync": 6, "rlclr": 7, "crcseed": 8, "msgsel": 9,
    "stream": 10, "prefix": 11, "crcld": 12, "loadcfg": 13,
    "hook_finj": 14, "yield": 15,
}
SYS_FNS_CANON = {0: "nop", 1: "halt", 2: "irq", 3: "clrf", 4: "end",
                 5: "drain", 6: "psync", 7: "rlclr", 8: "crcseed",
                 9: "msgsel", 10: "stream", 11: "prefix", 12: "crcld",
                 13: "loadcfg", 14: "hook_finj", 15: "yield"}

SHIFT_SRCS = {"sr": 0, "crc": 1, "zero": 2, "0": 2, "one": 3, "1": 3}
SHIFT_SRCS_CANON = {0: "sr", 1: "crc", 2: "zero", 3: "one"}

SIDE_VALS = {"hold": 0, "low": 1, "high": 2, "release": 3, "z": 3}
EVEN_VALS = {"none": 0, "mon0": 1, "mon1": 2, "both": 3}

# SYS fns with implicit DRAIN (stall until BE_IDLE before retiring)
DRAIN_FNS = {5, 6, 7, 8, 12, 13}
# LDST/MOV/LDI forms that drain first
DRAIN_EXTRA = "movlfsr"  # marker only; handled in cost model


# ---------------------------------------------------------------------------
# Expression evaluation
# ---------------------------------------------------------------------------

_IDENT = r"[A-Za-z_.][A-Za-z0-9_.$]*"
_EXPR_SAFE = re.compile(r"^[0-9a-zA-Z_+\-*/%<>&|^~().\s'\"xXbBoO]+$")


def eval_expr(text: str, syms: dict, pc: int, width: int = 16) -> int:
    t = text.strip()
    if not t:
        raise AsmError("empty expression")
    if re.fullmatch(r"'.'", t):
        return ord(t[1])
    if re.fullmatch(r"'\\n'", t):
        return 10
    t = re.sub(r"\$", str(pc), t)
    for name in sorted(syms, key=len, reverse=True):
        if re.search(r"(?<![A-Za-z0-9_.])" + re.escape(name) + r"(?![A-Za-z0-9_.$])", t):
            t = re.sub(r"(?<![A-Za-z0-9_.])" + re.escape(name) + r"(?![A-Za-z0-9_.$])",
                       f"({syms[name]})", t)
    if not _EXPR_SAFE.match(t):
        raise AsmError(f"bad expression: {text!r}")
    try:
        # noqa: eval with no builtins, arithmetic only (validated charset above)
        val = eval(t, {"__builtins__": {}}, {})  # noqa: S307
    except Exception as e:
        raise AsmError(f"cannot evaluate {text!r}: {e}")
    if not isinstance(val, int):
        raise AsmError(f"non-integer expression: {text!r}")
    mask = (1 << width) - 1
    if -(1 << (width - 1)) <= val < (1 << width):
        return val & mask
    raise AsmError(f"value 0x{val:X} out of {width}-bit range in {text!r}")


# ---------------------------------------------------------------------------
# Source preprocessing: comments, macros, line continuations
# ---------------------------------------------------------------------------

def strip_comment(line: str) -> str:
    out = []
    i = 0
    while i < len(line):
        c = line[i]
        if c == "'" and i + 2 < len(line) + 1:
            out.append(line[i:i + 3])
            i += 3
            continue
        if c == ";":
            break
        if c == "#":
            break
        if c == "/" and i + 1 < len(line) and line[i + 1] == "/":
            break
        out.append(c)
        i += 1
    return "".join(out)


def expand_macros(lines: list[tuple[str, int, str]]) -> list[tuple[str, int, str]]:
    macros: dict[str, tuple[list[str], list[str]]] = {}
    out: list[tuple[str, int, str]] = []
    i = 0
    while i < len(lines):
        text, ln, fn = lines[i]
        m = re.match(r"\s*\.macro\s+(\w+)(.*)$", text, re.I)
        if m:
            name = m.group(1).upper()
            params = [p.strip().lstrip("$").strip("{}") for p in
                      re.split(r"[,\s]+", m.group(2).strip()) if p.strip()]
            body: list[str] = []
            i += 1
            while i < len(lines):
                t2, _, _ = lines[i]
                if re.match(r"\s*\.endm", t2, re.I):
                    break
                body.append(t2)
                i += 1
            else:
                raise AsmError(f".macro {name} without .endm")
            macros[name] = (params, body)
            i += 1
            continue
        toks = re.split(r"[,\s()]+", text.strip(), maxsplit=1)
        if toks and toks[0].upper() in macros and not re.match(r"\s*(\.\w+|[A-Za-z_.]+\s*:)", text):
            params, body = macros[toks[0].upper()]
            args = [a.strip() for a in re.split(r",", toks[1] if len(toks) > 1 else "") if a.strip()]
            if len(args) == 1 and len(params) > 1:
                args = toks[1].split()
            amap = {p: (args[k] if k < len(args) else "0") for k, p in enumerate(params)}
            for b in body:
                e = b
                for p, a in amap.items():
                    e = e.replace("$" + p, a).replace("{" + p + "}", a)
                out.append((e, ln, fn))
            i += 1
            continue
        out.append((text, ln, fn))
        i += 1
    return out


def parse_lines(src: str, fname: str = "<src>") -> list[tuple[str, int, str]]:
    raw = [(ln.rstrip("\n"), k + 1, fname) for k, ln in enumerate(src.splitlines())]
    joined: list[tuple[str, int, str]] = []
    buf, bln = "", 0
    for t, ln, fn in raw:
        s = strip_comment(t)
        if s.rstrip().endswith("\\"):
            buf += s.rstrip()[:-1] + " "
            bln = bln or ln
        else:
            joined.append((buf + s, bln or ln, fn))
            buf, bln = "", 0
    if buf:
        joined.append((buf, bln, fname))
    return expand_macros(joined)


def _tok_num(tok: str, syms: dict, pc: int, width: int, what: str) -> int:
    v = eval_expr(tok, syms, pc, width=16)
    if v >= (1 << width):
        raise AsmError(f"{what} {tok!r} out of {width}-bit range")
    return v


def _scan_delay_side(toks: list[str], syms: dict, pc: int,
                     allow_delay: bool, allow_side: bool) -> tuple[list[str], int, int]:
    delay, side = 0, 0
    rest: list[str] = []
    i = 0
    while i < len(toks):
        t = toks[i].lower()
        if t == "delay" and i + 1 < len(toks):
            if not allow_delay:
                raise AsmError("instruction has no DELAY field")
            delay = _tok_num(toks[i + 1], syms, pc, 3, "delay")
            i += 2
        elif t in ("d",) and i + 1 < len(toks) and re.fullmatch(r"[0-7]", toks[i + 1].strip()):
            if not allow_delay:
                raise AsmError("instruction has no DELAY field")
            delay = _tok_num(toks[i + 1], syms, pc, 3, "delay")
            i += 2
        elif t == "side" and i + 1 < len(toks):
            if not allow_side:
                raise AsmError("instruction has no SIDE field")
            side = _tok_num(toks[i + 1], syms, pc, 1, "side")
            i += 2
        else:
            rest.append(toks[i])
            i += 1
    return rest, delay, side


def _tok_split(operands: str) -> list[str]:
    s = re.sub(r"\[([^\]]*)\]",
               lambda m: "[" + m.group(1).replace(" ", "") + "]", operands)
    s = re.sub(r"(==|=)", r" \1 ", s)
    return [t for t in re.sub(r",", " ", s).split() if t]


# ---------------------------------------------------------------------------
# Per-mnemonic encoders
# ---------------------------------------------------------------------------

def _encode_jmp(toks: list[str], syms: dict, pc: int) -> int:
    toks, _, side = _scan_delay_side(toks, syms, pc, False, True)
    if not toks:
        raise AsmError("jmp needs a condition or target")
    inv = 0
    first = toks[0].lower()
    if first == "indirect":
        if len(toks) > 1:
            raise AsmError("jmp indirect takes no target (target = Y)")
        return (0 << 13) | (0 << 9) | (1 << 8) | 0
    if first.startswith("!"):
        inv = 1
        first = first[1:]
        toks = [first] + toks[1:]
    if first in JMP_CONDS:
        cond = JMP_CONDS[first]
        rest = toks[1:]
        if cond == 0 and inv:
            if rest:
                raise AsmError("jmp indirect takes no target (target = Y)")
            return (0 << 13) | (0 << 9) | (1 << 8) | 0
        if not rest:
            raise AsmError(f"jmp {first}: missing target")
        if len(rest) > 1:
            raise AsmError(f"jmp: unexpected operands {rest}")
        tgt = _tok_num(rest[0], syms, pc, 8, "jmp target")
        return (0 << 13) | ((cond & 0xF) << 9) | ((inv & 1) << 8) | tgt
    if re.fullmatch(r"\d+", first):
        cond = int(first)
        if not 0 <= cond <= 15:
            raise AsmError(f"jmp condition {cond} out of range 0..15")
        if len(toks) > 2:
            raise AsmError(f"jmp: unexpected operands {toks[1:]}")
        tgt = _tok_num(toks[1], syms, pc, 8, "jmp target") if len(toks) > 1 else 0
        return (0 << 13) | ((cond & 0xF) << 9) | ((inv & 1) << 8) | tgt
    # bare label target = ALWAYS
    if len(toks) > 1:
        raise AsmError(f"jmp: unexpected operands {toks[1:]}")
    tgt = _tok_num(toks[0], syms, pc, 8, "jmp target")
    return (0 << 13) | (0 << 9) | ((inv & 1) << 8) | tgt


def _encode_wait(toks: list[str], syms: dict, pc: int) -> int:
    toks, delay, _side = _scan_delay_side(toks, syms, pc, True, False)
    s = 0
    edge = 0
    src = 0
    pol = 0
    pin = 0
    pol_set = False
    rest: list[str] = []
    for t in toks:
        tl = t.lower()
        if tl == "s":
            s = 1
        elif tl == "edge":
            edge = 1
        else:
            rest.append(t)
    toks = rest
    i = 0
    # source
    if i < len(toks) and toks[i].lower() in ("mon0", "monitor0"):
        src, pol, i = 1, 0, i + 1
    elif i < len(toks) and toks[i].lower() in ("mon1", "monitor1"):
        src, pol, i = 1, 1, i + 1
    elif i < len(toks) and toks[i].lower() in ("mrx", "msg", "mailbox"):
        src, i = 2, i + 1
    elif i < len(toks) and toks[i].lower() in ("hflag", "door", "host"):
        src, i = 3, i + 1
    else:
        if i < len(toks) and toks[i].lower() == "pin":
            i += 1
        if i < len(toks) and re.fullmatch(r"[0-7]", toks[i].strip()):
            pin = _tok_num(toks[i], syms, pc, 3, "wait pin")
            i += 1
        elif i < len(toks) and toks[i].lower() == "pin":
            raise AsmError("wait: 'pin' needs a number 0..7")
        else:
            raise AsmError("wait: need 'pin <n>', 'mon0|mon1', 'mrx' or 'hflag'")
        src = 0
    # optional edge already consumed; optional polarity
    if i < len(toks) and toks[i] in ("==", "="):
        i += 1
    if i < len(toks):
        p = toks[i].lower()
        if p in ("0", "low", "lo"):
            pol, pol_set = 0, True
        elif p in ("1", "high", "hi"):
            pol, pol_set = 1, True
        else:
            raise AsmError(f"wait: bad polarity {toks[i]!r} (want == 0/1)")
        i += 1
    if i != len(toks):
        raise AsmError(f"wait: unexpected operands {toks[i:]}")
    if src == 0 and not pol_set:
        raise AsmError("wait: need polarity '== 0' or '== 1' for pin source")
    return ((1 << 13) | ((delay & 7) << 10) | (s << 9) | ((pol & 1) << 8)
            | (edge << 7) | ((src & 3) << 5) | (pin & 7))


def _encode_shift(toks: list[str], syms: dict, pc: int) -> int:
    toks, delay, _side = _scan_delay_side(_glue_eq(toks), syms, pc, True, False)
    o = i_ = c = s = k = 0
    n = 0  # N field; n8 means 8 bits
    n_set = False
    src = 0
    i = 0
    while i < len(toks):
        t = toks[i].lower()
        if t == "o":
            o = 1
        elif t == "i":
            i_ = 1
        elif t == "c":
            c = 1
        elif t == "s":
            s = 1
        elif t == "k":
            k = 1
        elif re.fullmatch(r"n[1-8]", t):
            n, n_set = int(t[1:]) - 1, True
        elif t == "n" and i + 1 < len(toks):
            v = _tok_num(toks[i + 1], syms, pc, 4, "shift n")
            if not 1 <= v <= 8:
                raise AsmError("shift n out of range 1..8")
            n, n_set = v - 1, True
            i += 1
        elif t.startswith("src="):
            v = t[4:]
            if v not in SHIFT_SRCS:
                raise AsmError(f"shift: bad src={v!r} (want sr|crc|zero|one)")
            src = SHIFT_SRCS[v]
        elif t == "src" and i + 2 < len(toks) and toks[i + 1] == "=":
            v = toks[i + 2].lower()
            if v not in SHIFT_SRCS:
                raise AsmError(f"shift: bad src {v!r}")
            src = SHIFT_SRCS[v]
            i += 2
        else:
            raise AsmError(f"shift: bad flag {toks[i]!r} "
                           "(want o/i/c/s/k, n8, d N, src=sr|crc|zero|one)")
        i += 1
    if not n_set:
        raise AsmError("shift: need bit count n1..n8")
    return ((2 << 13) | ((delay & 7) << 10) | ((n & 7) << 7) | (o << 6)
            | (i_ << 5) | ((src & 3) << 3) | (c << 2) | (s << 1) | k)


def _encode_set(toks: list[str], syms: dict, pc: int, zero: bool = False) -> int:
    toks, delay, _side = _scan_delay_side(toks, syms, pc, True, False)
    if zero:
        delay = 7
    if len(toks) != 2:
        raise AsmError("set: want 'set <low|high|oe_off|oe_on> <mask>'")
    m = toks[0].lower()
    mode = SET_MODES.get(m)
    if mode is None:
        try:
            mode = _tok_num(toks[0], syms, pc, 2, "set mode")
        except AsmError:
            raise AsmError(f"set: bad mode {toks[0]!r}")
    mask = _tok_num(toks[1], syms, pc, 8, "set mask")
    return (3 << 13) | ((delay & 7) << 10) | ((mode & 3) << 8) | mask


def _encode_ldi(toks: list[str], syms: dict, pc: int) -> int:
    toks, _delay, _side = _scan_delay_side(toks, syms, pc, False, False)
    if len(toks) != 2:
        raise AsmError("ldi: want 'ldi <dst>, <imm>'")
    d = toks[0].lower()
    dst = LDI_DSTS.get(d)
    if dst is None:
        dst = _tok_num(toks[0], syms, pc, 3, "ldi dst")
    imm = _tok_num(toks[1], syms, pc, 8, "ldi imm")
    return (4 << 13) | ((dst & 7) << 10) | imm


def _encode_mov(toks: list[str], syms: dict, pc: int) -> int:
    toks, _delay, _side = _scan_delay_side(toks, syms, pc, False, False)
    if len(toks) not in (2, 3):
        raise AsmError("mov: want 'mov <dst>, <src> [, <fn>]'")
    d = toks[0].lower()
    dst = MOV_DSTS.get(d)
    if dst is None:
        dst = _tok_num(toks[0], syms, pc, 3, "mov dst")
    s = toks[1].lower()
    src = MOV_SRCS.get(s)
    if src is None:
        src = _tok_num(toks[1], syms, pc, 3, "mov src")
    fn = 0
    if len(toks) == 3:
        f = toks[2].lower()
        if f in MOV_FNS:
            fn = MOV_FNS[f]
        else:
            fn = _tok_num(toks[2], syms, pc, 2, "mov fn")
    return ((5 << 13) | ((dst & 7) << 10) | ((src & 7) << 7)
            | ((fn & 3) << 5))


def _encode_ldst(mn: str, toks: list[str], syms: dict, pc: int) -> int:
    # ld [R,] [P+off][+] | st R, [P+off][+] ; ld.w/st.w word forms
    word = False
    if mn.endswith(".W"):
        word = True
        mn = mn[:-2]
    is_st = mn == "ST"
    if is_st:
        if len(toks) < 2:
            raise AsmError("st: want 'st <rxb|x>, [bp0|bp1+off] [+]'")
        r = toks[0].lower()
        if r in ("rxb", "rx", "sr", "0"):
            R = 0
        elif r in ("x", "1"):
            R = 1
        else:
            raise AsmError(f"st: bad register {toks[0]!r} (want rxb|x)")
        toks = toks[1:]
    else:
        if not toks:
            raise AsmError("ld: want 'ld [sr|x,] [bp0|bp1+off] [+]'")
        if len(toks) >= 2 and toks[0].lower() in ("sr", "x", "rxb", "lfsr",
                                                      "0", "1"):
            R = 1 if toks[0].lower() == "x" else 0
            toks = toks[1:]
        else:
            R = 0
    if len(toks) != 1:
        raise AsmError(f"{mn.lower()}: want one address '[bp0|bp1+off] [+]'")
    a = toks[0]
    inc = 0
    if a.endswith("+"):
        inc = 1
        a = a[:-1]
    m = re.fullmatch(r"\[(.*)\]", a)
    if not m:
        raise AsmError(f"{mn.lower()}: bad address {toks[0]!r}")
    inner = m.group(1)
    P = None
    off_s = "0"
    mm = re.fullmatch(r"(?i)(bp0|bp1)(.*)", inner)
    if mm:
        P = 0 if mm.group(1).lower() == "bp0" else 1
        off_s = mm.group(2) or "0"
    else:
        raise AsmError(f"{mn.lower()}: pointer must be bp0 or bp1, got {inner!r}")
    off = eval_expr(off_s, syms, pc, width=16)
    if not -128 <= off <= 127:
        raise AsmError(f"{mn.lower()}: offset {off} out of signed 8-bit range")
    if word and R != 0:
        raise AsmError(f"{mn.lower()}.w: R must be 0 (LFSR form)")
    W = 1 if word else 0
    return ((6 << 13) | ((1 if is_st else 0) << 12) | ((P & 1) << 11)
            | (inc << 10) | (W << 9) | (R << 8) | (off & 0xFF))


def _glue_eq(toks: list[str]) -> list[str]:
    out: list[str] = []
    i = 0
    while i < len(toks):
        if i + 2 < len(toks) + 1 and toks[i] not in ("=", "==") and \
                i + 1 < len(toks) and toks[i + 1] in ("=", "=="):
            out.append(toks[i] + "=" + (toks[i + 2] if i + 2 < len(toks) else ""))
            i += 3
        elif toks[i] in ("=", "=="):
            raise AsmError("stray '=' in operands")
        else:
            out.append(toks[i])
            i += 1
    return out


def _encode_sys_prefix(toks: list[str], syms: dict, pc: int) -> int:
    toks = _glue_eq(toks)
    side, arb, crc_in, even, bchk = 0, 0, 0, 0, 0
    for t in toks:
        tl = t.lower()
        if tl.startswith("side="):
            v = tl[5:]
            if v not in SIDE_VALS:
                raise AsmError(f"sys prefix: bad side={v!r}")
            side = SIDE_VALS[v]
        elif tl == "arb":
            arb = 1
        elif tl in ("crc_in", "crcin", "crc-in"):
            crc_in = 1
        elif tl.startswith("even="):
            v = tl[5:]
            if v not in EVEN_VALS:
                raise AsmError(f"sys prefix: bad even={v!r}")
            even = EVEN_VALS[v]
        elif tl == "bchk":
            bchk = 1
        else:
            raise AsmError(f"sys prefix: bad modifier {t!r} "
                           "(want side=.. arb crc_in even=.. bchk)")
    arg = (side << 7) | (arb << 6) | (crc_in << 5) | ((even & 3) << 3) \
        | (bchk << 1)
    return (7 << 13) | (11 << 9) | arg


def _encode_sys_stream(toks: list[str], syms: dict, pc: int) -> int:
    o = i_ = c = s = k = 0
    delay = 0
    i = 0
    toks = list(toks)
    while i < len(toks):
        tl = toks[i].lower()
        if tl == "o":
            o = 1
        elif tl == "i":
            i_ = 1
        elif tl == "c":
            c = 1
        elif tl == "s":
            s = 1
        elif tl == "k":
            k = 1
        elif tl in ("d", "delay") and i + 1 < len(toks):
            v = toks[i + 1].strip()
            if not re.fullmatch(r"[0-7]", v):
                raise AsmError("sys stream: 'd' needs a value 0..7")
            delay = int(v)
            i += 1
        elif re.fullmatch(r"d[0-7]", tl):
            delay = int(tl[1:])
        else:
            raise AsmError(f"sys stream: bad flag {toks[i]!r} (want o/i/c/s/k, dN)")
        i += 1
    arg = (o << 7) | (i_ << 6) | (c << 5) | (s << 4) | (k << 3) | (delay & 7)
    return (7 << 13) | (10 << 9) | arg


def _encode_sys(toks: list[str], syms: dict, pc: int) -> int:
    if not toks:
        raise AsmError("sys: need a function")
    # allow embedded delay/side? SYS has no DELAY/SIDE fields; reject them
    f = toks[0].lower()
    if f not in SYS_FNS:
        try:
            fn = _tok_num(toks[0], syms, pc, 4, "sys fn")
            if len(toks) != 1:
                raise AsmError("sys: numeric fn takes no operands")
            return (7 << 13) | ((fn & 0xF) << 9)
        except AsmError:
            raise AsmError(f"sys: bad function {toks[0]!r}")
    fn = SYS_FNS[f]
    rest = _glue_eq(toks[1:])
    if f in ("nop", "halt", "clrf", "end", "drain", "psync", "rlclr",
             "crcseed", "yield", "hook_finj"):
        if rest:
            raise AsmError(f"sys {f}: takes no operands")
        return (7 << 13) | ((fn & 0xF) << 9)
    if f in ("irq", "mark"):
        mark = 0
        irq = 1 if f == "irq" and not rest else (0 if f == "mark" else 1)
        for t in rest:
            tl = t.lower()
            if tl.startswith("mark="):
                mark = _tok_num(tl[5:], syms, pc, 2, "sys mark")
            elif tl.startswith("mark"):
                mark = _tok_num(tl[4:].lstrip("="), syms, pc, 2, "sys mark")
            elif tl in ("irq", "+irq"):
                irq = 1
            elif tl in ("noirq", "-irq"):
                irq = 0
            elif re.fullmatch(r"[0-3]", tl):
                mark = int(tl)
            else:
                raise AsmError(f"sys {f}: bad operand {t!r} (want mark=N [irq|noirq])")
        return (7 << 13) | ((2 & 0xF) << 9) | ((irq & 1) << 2) | (mark & 3)
    if f == "msgsel":
        if len(rest) != 2:
            raise AsmError("sys msgsel: want 'sys msgsel <dst>, <src>'")
        dst = _tok_num(rest[0], syms, pc, 3, "msgsel dst")
        src = _tok_num(rest[1], syms, pc, 3, "msgsel src")
        return (7 << 13) | (9 << 9) | (((dst & 7) << 3) | (src & 7))
    if f == "stream":
        return _encode_sys_stream(rest, syms, pc)
    if f == "prefix":
        return _encode_sys_prefix(rest, syms, pc)
    if f in ("crcld", "loadcfg"):
        if len(rest) != 1:
            raise AsmError(f"sys {f}: want one word address")
        w = _tok_num(rest[0], syms, pc, 9, f"sys {f} addr")
        return (7 << 13) | ((fn & 0xF) << 9) | (w & 0x1FF)
    raise AsmError(f"sys: unhandled function {f!r}")


def encode_insn(mnemonic: str, operands: str, syms: dict, pc: int) -> int:
    mn = mnemonic.upper()
    toks = _tok_split(operands)
    if mn == "JMP":
        return _encode_jmp(toks, syms, pc)
    if mn == "WAIT":
        return _encode_wait(toks, syms, pc)
    if mn == "SHIFT":
        return _encode_shift(toks, syms, pc)
    if mn == "SET":
        return _encode_set(toks, syms, pc, zero=False)
    if mn == "SET.Z":
        return _encode_set(toks, syms, pc, zero=True)
    if mn == "LDI":
        return _encode_ldi(toks, syms, pc)
    if mn == "MOV":
        return _encode_mov(toks, syms, pc)
    if mn in ("LD", "ST", "LD.W", "ST.W"):
        return _encode_ldst(mn, toks, syms, pc)
    if mn == "SYS":
        return _encode_sys(toks, syms, pc)
    raise AsmError(f"unknown mnemonic '{mnemonic}' "
                   "(want jmp/wait/shift/set/set.z/ldi/mov/ld/st/sys)")


# ---------------------------------------------------------------------------
# Assembler (two-pass)
# ---------------------------------------------------------------------------

def assemble(src: str, spec: dict | None = None, fname: str = "<src>",
             spec_path: str | None = None) -> tuple[list[int], dict[str, int], dict]:
    """Two-pass assemble. Returns (dense16, labels, info)."""
    _ = spec or (load_spec(spec_path) if spec_path else {})
    lines = parse_lines(src, fname)

    labels: dict[str, int] = {}
    consts: dict[str, int] = {}
    items: list[tuple] = []
    pc = 0
    dptr = DEFAULT_CODE_TOP
    code_top = DEFAULT_CODE_TOP
    cfg: dict[int, int] = {}
    budget: tuple[int, int] | None = None
    for text, ln, fn in lines:
        s = text.strip()
        if not s:
            continue
        m = re.match(r"^([A-Za-z_.][A-Za-z0-9_.$]*)\s*:\s*(.*)$", s)
        if m:
            lab, rest = m.group(1), m.group(2)
            if lab in labels:
                raise AsmError(f"{fn}:{ln}: duplicate label {lab}")
            labels[lab] = pc
            s = rest.strip()
            if not s:
                continue
        ml = re.match(r"^([A-Za-z_.][A-Za-z0-9_.$]*)\s*=\s*(.+)$", s)
        if ml and "==" not in s:
            name, expr = ml.group(1), ml.group(2)
            consts[name] = eval_expr(expr, {**consts, **labels}, pc)
            continue
        dm = re.match(r"^\.(org|word|dword|dorg|equ|macro|endm|include|code_top|"
                      r"cfg0|cfg1|cfg2|cfg3|cfg4|cfg5|budget|slot)\b(.*)$", s, re.I)
        if dm:
            d, rest = dm.group(1).lower(), dm.group(2).strip()
            if d == "org":
                pc = eval_expr(rest, {**consts, **labels}, pc)
                if not 0 <= pc <= 255:
                    raise AsmError(f"{fn}:{ln}: .org {pc} out of range 0..255")
            elif d == "dorg":
                dptr = eval_expr(rest, {**consts, **labels}, pc)
                if not 0 <= dptr <= 511:
                    raise AsmError(f"{fn}:{ln}: .dorg {dptr:#x} outside 0..511")
            elif d == "word":
                exprs = [e for e in re.split(r",", rest) if e.strip()]
                if not exprs:
                    raise AsmError(f"{fn}:{ln}: .word needs operands")
                items.append(("word", exprs, pc, ln))
                pc += len(exprs)
                if pc > 256:
                    raise AsmError(f"{fn}:{ln}: code overflow past 256 instructions")
            elif d == "dword":
                exprs = [e for e in re.split(r",", rest) if e.strip()]
                if not exprs:
                    raise AsmError(f"{fn}:{ln}: .dword needs operands")
                items.append(("dword", exprs, dptr, ln))
                dptr += len(exprs)
                if dptr > 512:
                    raise AsmError(f"{fn}:{ln}: data overflow past word 511")
            elif d == "equ":
                mm = re.match(r"^([A-Za-z_.][A-Za-z0-9_.$]*)\s*,?\s*(.+)$", rest, re.I)
                if not mm:
                    raise AsmError(f"{fn}:{ln}: bad .equ syntax")
                consts[mm.group(1)] = eval_expr(mm.group(2), {**consts, **labels}, pc)
            elif d == "code_top":
                code_top = eval_expr(rest, {**consts, **labels}, pc)
                if not 1 <= code_top <= 128:
                    raise AsmError(f"{fn}:{ln}: .code_top {code_top} outside 1..128")
            elif d.startswith("cfg"):
                idx = int(d[3])
                v = eval_expr(rest, {**consts, **labels}, pc)
                if not 0 <= v <= 0xFFFFFFFF:
                    raise AsmError(f"{fn}:{ln}: .{d} out of 32-bit range")
                cfg[idx] = v & 0xFFFFFFFF
            elif d in ("budget", "slot"):
                parts = rest.split()
                if len(parts) == 1:
                    b = eval_expr(parts[0], {**consts, **labels}, pc)
                    budget = (b, b)
                elif len(parts) == 2:
                    budget = (eval_expr(parts[0], {**consts, **labels}, pc),
                              eval_expr(parts[1], {**consts, **labels}, pc))
                else:
                    raise AsmError(f"{fn}:{ln}: .budget wants 1 or 2 slot-clk values")
            elif d in ("macro", "endm"):
                raise AsmError(f"{fn}:{ln}: macro handling internal error")
            elif d == "include":
                raise AsmError(f"{fn}:{ln}: .include unsupported (inline files first)")
            continue
        parts = re.split(r"\s+", s, maxsplit=1)
        name = parts[0].upper()
        operands = parts[1] if len(parts) > 1 else ""
        if name not in ("JMP", "WAIT", "SHIFT", "SET", "SET.Z", "LDI", "MOV",
                        "LD", "ST", "LD.W", "ST.W", "SYS"):
            raise AsmError(f"{fn}:{ln}: unknown mnemonic '{parts[0]}' "
                           "(want jmp/wait/shift/set/set.z/ldi/mov/ld/st/sys)")
        items.append(("op", name, operands, pc, ln))
        pc += 1

    # ---- pass 2: emit ----
    syms = {**consts, **labels}
    code: dict[int, int] = {}
    data: dict[int, int] = {}
    for it in items:
        if it[0] == "word":
            _, exprs, addr, ln = it
            for k, e in enumerate(exprs):
                if addr + k > 255:
                    raise AsmError(f"{fname}:{ln}: code address overflow")
                code[addr + k] = eval_expr(e, syms, addr + k) & 0xFFFF
        elif it[0] == "dword":
            _, exprs, addr, ln = it
            for k, e in enumerate(exprs):
                if addr + k > 511:
                    raise AsmError(f"{fname}:{ln}: data address overflow")
                data[addr + k] = eval_expr(e, syms, addr + k, width=32) & 0xFFFFFFFF
        elif it[0] == "op":
            _, name, operands, addr, ln = it
            try:
                code[addr] = encode_insn(name, operands, syms, addr) & 0xFFFF
            except AsmError as e:
                raise AsmError(f"{fname}:{ln}: {e}")
    chi = max(code) if code else -1
    dense = [code.get(a, NOP_WORD) for a in range(0, chi + 1)] if chi >= 0 else []
    return dense, labels, {"base": 0, "code_hi": chi, "labels": labels,
                          "consts": consts, "data": data,
                          "code_top": code_top, "cfg": cfg, "budget": budget}


# ---------------------------------------------------------------------------
# Instruction predicates / costs for the budget checker
# ---------------------------------------------------------------------------

def _op(word: int) -> int:
    return (word >> 13) & 7


def is_paced_op(word: int) -> bool:
    o = _op(word)
    if o in (1, 2):
        return True
    if o == 3:
        return ((word >> 10) & 7) != 7  # SET.Z is not paced
    if o == 7:
        return ((word >> 9) & 0xF) in (4, 10)  # END, STREAM
    return False


def is_drain_barrier(word: int) -> bool:
    """Control ops that stall until BE_IDLE (implicit DRAIN + explicit DRAIN)."""
    return _is_drain(word)


def _is_drain(word: int) -> bool:
    o = _op(word)
    if o == 7:
        return ((word >> 9) & 0xF) in (5, 6, 7, 8, 12, 13)
    if o == 5 and ((word >> 10) & 7) == 7:
        return True  # MOV to LFSR drains
    if o == 4 and ((word >> 10) & 7) == 7:
        return True  # LDI to LFSR drains
    if o == 6:
        w = (word >> 9) & 1
        if w:
            return True  # LD/ST word drains
    return False


def _is_live_end(word: int) -> bool:
    """SYS END: clean end of the LIVE span; gaps after it are unconstrained."""
    return _op(word) == 7 and ((word >> 9) & 0xF) == 4


def control_cost(word: int, taken_branch: bool = False,
                 other_word: bool = False) -> int:
    """Worst-case control clocks to retire this instruction (excl. BE waits)."""
    o = _op(word)
    if o == 0:
        return 2 if (taken_branch and other_word) else 1
def control_cost(word: int) -> int:
    """Worst-case control clocks to retire this instruction (excl. BE waits)."""
    o = _op(word)
    if o == 0:
        return 2  # taken branch to another word (worst case)
    if o == 6:
        st = (word >> 12) & 1
        w = (word >> 9) & 1
        if w:
            return 3 if not st else 2  # LD word 3, ST word 2
        if not st:
            return 3  # LD byte 3 clks
        return 4  # ST byte 4-clk RMW
    return 1


def _successors(addr: int, n: int, code: dict[int, int]) -> list[int]:
    """Worst-case successors of instruction addr (both branch outcomes)."""
    word = code.get(addr, NOP_WORD)
    succ = []
    if _op(word) == 0:  # JMP: taken target + fallthrough (worst case both)
        tgt = word & 0xFF
        if tgt < n:
            succ.append(tgt)
        if addr + 1 < n:
            succ.append(addr + 1)
    else:
        if addr + 1 < n:
            succ.append(addr + 1)
    return succ


def check_budget(words16: list[int], slot60: int | None = None,
                 slot120: int | None = None) -> tuple[int, list[int], list[str]]:
    """Static slot-budget check.

    Returns (worst_gap, worst_path, notes). Raises AsmError when a declared
    slot (`.budget` or CLI override) is violated.
    """
    n = len(words16)
    code = {a: words16[a] & 0xFFFF for a in range(n)}
    paced = [a for a in range(n) if is_paced_op(code[a])]
    notes: list[str] = []
    if not paced:
        return 0, [], ["no paced ops: nothing to budget"]
    worst = 0
    worst_path: list[int] = []
    # For each paced op, walk all control paths forward until the next paced
    # op, accumulating worst-case control clocks. Drain barriers end the LIVE
    # span (gap restarts after them). Loops are entered at most once per path
    # (revisit stops the walk): the reported gap covers one loop-body pass,
    # which is the steady-state LIVE spacing for counted loops.
    for start in paced:
        if _is_live_end(code[start]) or is_drain_barrier(code[start]):
            continue  # barrier/END: no active op after it; gap unconstrained
        stack: list[tuple[int, int, list[int], set[int]]] = [
            (s, 0, [start], {start}) for s in _successors(start, n, code)]
        if not stack:
            continue
        while stack:
            addr, gap, path, seen = stack.pop()
            w = code.get(addr, NOP_WORD)
            if is_paced_op(w):
                if gap > worst:
                    worst, worst_path = gap, path + [addr]
                continue
            if is_drain_barrier(w) or _is_live_end(w):
                # barrier: LIVE span ends; new span starts after it
                for s in _successors(addr, n, code):
                    stack.append((s, 0, [addr], {addr}))
                continue
            gap += control_cost(w)
            if gap > worst and addr in paced:
                pass
            if addr in seen:
                # loop back-edge: record one body pass as candidate gap
                if gap > worst:
                    worst, worst_path = gap, path + [addr]
                continue
            seen2 = seen | {addr}
            for s in _successors(addr, n, code):
                stack.append((s, gap, path + [addr], seen2))
            if not _successors(addr, n, code):
                # path ends (HALT / falls off end): no live next op
                notes.append(f"path from {start} ends at {addr} without paced op")
    notes = sorted(set(notes))
    for slot, mhz in ((slot60, 60), (slot120, 120)):
        if slot is not None and worst > slot:
            raise AsmError(
                f"slot-budget violation @ {mhz} MHz: worst control gap "
                f"{worst} clks > slot {slot} clks "
                f"(path {' -> '.join(map(str, worst_path))})")
    return worst, worst_path, notes


# ---------------------------------------------------------------------------
# CFG legality (mirrors WCFG/LOADCFG checks; illegal -> assemble error)
# ---------------------------------------------------------------------------

def _fld(word: int, hi: int, lo: int) -> int:
    return (word >> lo) & ((1 << (hi - lo + 1)) - 1)


def validate_cfg(cfg: dict[int, int], context: str = "cfg") -> list[str]:
    """Validate CFG0..CFG5 values. Returns warnings; raises on illegal."""
    errs: list[str] = []
    get = lambda i: cfg.get(i, 0)
    c0, c1, c2, c3, c4, c5 = (get(0), get(1), get(2), get(3), get(4), get(5))
    if c0 >> 30:
        errs.append("CFG0.RSV != 0")
    ntq = _fld(c0, 20, 16)
    if ntq == 1 or ntq >= 26:
        errs.append(f"CFG0.NTQ={ntq} illegal (want 0 or 2..25)")
    if c1 >> 29:
        errs.append("CFG1.RSV != 0")
    if _fld(c1, 14, 13) == 3:
        errs.append("CFG1.CODEC=3 reserved")
    if _fld(c1, 22, 22) == 0 and False:
        pass
    rlmax = _fld(c1, 21, 19)
    _ = rlmax
    tsrc = _fld(c1, 25, 24)
    text = _fld(c1, 26, 26)
    if text and (tsrc == 0 and False):
        pass
    if text and _fld(get(tsrc if False else 0), 0, 0) is None:
        pass
    if c2 >> 30:
        errs.append("CFG2.RSV != 0")
    for i, c, nm in ((3, c3, "CFG3"), (4, c4, "CFG4")):
        _ = i
        if c >> 26:
            errs.append(f"{nm}.RSV != 0")
        if _fld(c, 12, 12) and _fld(c, 13, 13):
            errs.append(f"{nm}: BIDIR=1 with ANY_OLD=1 illegal")
    ct = c5 & 0xFF
    if not 1 <= ct <= 128:
        errs.append(f"CFG5.CODE_TOP={ct} illegal (want 1..128)")
    if c5 >> 17:
        errs.append("CFG5.RSV != 0")
    if errs:
        raise AsmError(f"{context}: illegal config: " + "; ".join(errs))
    return []


def cfg_words_for_crc(cfg: dict[int, int]) -> list[int]:
    return [cfg.get(i, 0) & 0xFFFFFFFF for i in range(6)]


# ---------------------------------------------------------------------------
# Packer: 16b -> 32b SRAM words, full 512-word image, ARM CRC
# ---------------------------------------------------------------------------

def pack_sram(words16: list[int]) -> list[int]:
    """Pack 16-bit code into 32-bit SRAM words (low half = even address)."""
    w = list(words16)
    if len(w) % 2:
        w.append(NOP_WORD)
    return [(w[i] | (w[i + 1] << 16)) & 0xFFFFFFFF for i in range(0, len(w), 2)]


def full_image(words16: list[int], data: dict[int, int] | None = None,
               code_top: int = DEFAULT_CODE_TOP) -> list[int]:
    """Full 512-word SRAM image: packed code low, data words at address."""
    img = [0] * SRAM_WORDS
    packed = pack_sram(words16)
    if len(packed) > code_top:
        raise AsmError(f"code uses {len(packed)} words > CODE_TOP {code_top}")
    for i, w in enumerate(packed):
        img[i] = w
    for a, v in (data or {}).items():
        if not 0 <= a <= 511:
            raise AsmError(f"data word address {a} outside 0..511")
        img[a] = v & 0xFFFFFFFF
    return img


def check_depth(sram_words: list[int]) -> int:
    if len(sram_words) > SRAM_WORDS:
        raise AsmError(f"image {len(sram_words)} words exceeds SRAM {SRAM_WORDS}")
    return SRAM_WORDS


def write_hex(words32: list[int], path: str) -> None:
    with open(path, "w") as f:
        for w in words32:
            f.write(f"{w:08X}\n")


def write_mem(words32: list[int], path: str) -> None:
    with open(path, "w") as f:
        f.write("// PE-256 v2 SRAM image ($readmemh)\n")
        for i, w in enumerate(words32):
            f.write(f"@{i:X} {w:08X}\n")


def read_hex(path: str) -> list[int]:
    words = []
    with open(path) as f:
        for ln, line in enumerate(f, 1):
            s = line.split("//")[0].split("#")[0].split(";")[0].strip()
            if not s:
                continue
            s = re.sub(r"^@\s*[0-9A-Fa-f]+\s*", "", s).strip()
            tok = s.split()[0]
            try:
                words.append(int(tok, 16) & 0xFFFFFFFF)
            except ValueError:
                raise AsmError(f"{path}:{ln}: bad hex word {tok!r}")
    return words


# ---------------------------------------------------------------------------
# Disassembler (canonical syntax; round-trippable through assemble())
# ---------------------------------------------------------------------------

def dis_insn(word: int, addr: int = 0) -> str:
    op = (word >> 13) & 7
    if op == 0:
        cond = (word >> 9) & 0xF
        inv = (word >> 8) & 1
        tgt = word & 0xFF
        if cond == 0 and inv:
            return "jmp indirect"
        bang = "!" if inv else ""
        return f"jmp {bang}{JMP_CONDS_CANON[cond]}, {tgt}"
    if op == 1:
        s = "s " if (word >> 9) & 1 else ""
        pol = (word >> 8) & 1
        edge = "edge " if (word >> 7) & 1 else ""
        src = (word >> 5) & 3
        pin = word & 7
        dly = (word >> 10) & 7
        if src == 0:
            what = f"pin {pin} == {pol}"
        elif src == 1:
            what = f"mon{pol}"
        elif src == 2:
            what = "mrx"
        else:
            what = "hflag"
        return f"wait {what} {s}{edge}d {dly}".replace("  ", " ").rstrip()
    if op == 2:
        n = ((word >> 7) & 7) + 1
        f = "".join(nm for nm, b in (("o", 6), ("i", 5), ("c", 2),
                                     ("s", 1), ("k", 0)) if (word >> b) & 1)
        src = SHIFT_SRCS_CANON[(word >> 3) & 3]
        dly = (word >> 10) & 7
        fs = " ".join(f)
        return f"shift {fs} n{n} d {dly} src={src}".replace("  ", " ")
    if op == 3:
        dly = (word >> 10) & 7
        pre = "set.z" if dly == 7 else "set"
        return f"{pre} {SET_MODES_CANON[(word >> 8) & 3]}, {word & 0xFF} d {dly}"
    if op == 4:
        return f"ldi {LDI_DSTS_CANON[(word >> 10) & 7]}, {word & 0xFF}"
    if op == 5:
        fn = (word >> 5) & 3
        fs = "" if fn == 0 else f", {MOV_FNS_CANON[fn]}"
        return (f"mov {MOV_DSTS_CANON[(word >> 10) & 7]}, "
                f"{MOV_SRCS_CANON[(word >> 7) & 7]}{fs}")
    if op == 6:
        st = (word >> 12) & 1
        p = (word >> 11) & 1
        inc = "+" if (word >> 10) & 1 else ""
        w = ".w" if (word >> 9) & 1 else ""
        r = (word >> 8) & 1
        off = word & 0xFF
        offs = off - 256 if off >= 128 else off
        bp = f"bp{p}"
        if w:
            return f"ld{w} lfsr, [{bp}{offs:+}]{inc}" if not st else \
                f"st{w} lfsr, [{bp}{offs:+}]{inc}"
        if st:
            rn = "x" if r else "rxb"
            return f"st{w} {rn}, [{bp}{offs:+}]{inc}"
        rn = "x" if r else "sr"
        return f"ld{w} {rn}, [{bp}{offs:+}]{inc}"
    fn = (word >> 9) & 0xF
    arg = word & 0x1FF
    if fn == 2:
        return f"sys irq mark={(arg & 3)}" + (" irq" if arg & 4 else " noirq")
    if fn == 9:
        return f"sys msgsel {(arg >> 3) & 7}, {arg & 7}"
    if fn == 10:
        fl = "".join(nm for nm, b in (("o", 7), ("i", 6), ("c", 5),
                                      ("s", 4), ("k", 3)) if (arg >> b) & 1)
        return f"sys stream {' '.join(fl)} d{arg & 7}"
    if fn == 11:
        parts = [f"side={['hold', 'low', 'high', 'release'][(arg >> 7) & 3]}"]
        if arg & 0x40:
            parts.append("arb")
        if arg & 0x20:
            parts.append("crc_in")
        parts.append(f"even={['none', 'mon0', 'mon1', 'both'][(arg >> 3) & 3]}")
        if arg & 0x2:
            parts.append("bchk")
        return "sys prefix " + " ".join(parts)
    if fn in (12, 13):
        return f"sys {SYS_FNS_CANON[fn]} 0x{arg:03X}"
    return f"sys {SYS_FNS_CANON[fn]}" + (f" 0x{arg:X}" if arg else "")


def disassemble(words16: list[int], base: int = 0,
                labels: dict[str, int] | None = None) -> list[str]:
    rev = {v: k for k, v in (labels or {}).items()}
    out = []
    for i, w in enumerate(words16):
        addr = base + i
        lab = rev.get(addr, "")
        prefix = f"{addr:04X}: {lab}: " if lab else f"{addr:04X}: "
        out.append(prefix + dis_insn(w & 0xFFFF, addr))
    return out


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="PE-256 v2 assembler/packer (ISA v2.0.4)")
    ap.add_argument("src", help="input .asm file")
    ap.add_argument("-o", "--out", default=None,
                    help="output file (default: <src> basename + fmt ext)")
    ap.add_argument("--spec", default=None,
                    help="isa_v2.json path (default: pe256/spec/isa_v2.json if present)")
    ap.add_argument("--format", choices=["hex", "mem"], default="hex")
    ap.add_argument("--dis", action="store_true", help="print disassembly to stdout")
    ap.add_argument("--no-budget", action="store_true",
                    help="skip the static slot-budget check")
    ap.add_argument("--slot60", type=int, default=None,
                    help="override min slot clocks at 60 MHz")
    ap.add_argument("--slot120", type=int, default=None,
                    help="override min slot clocks at 120 MHz")
    args = ap.parse_args(argv)

    spec_path = args.spec
    if spec_path is None:
        spec_path = DEFAULT_SPEC if os.path.exists(DEFAULT_SPEC) else None
    spec = load_spec(spec_path)
    if spec and spec_version(spec) != SPEC_VERSION:
        print(f"asm_v2: warning: spec version {spec_version(spec)} != "
              f"{SPEC_VERSION} (encodings pinned to {SPEC_VERSION})", file=sys.stderr)
    with open(args.src) as f:
        src = f.read()
    try:
        words16, labels, info = assemble(src, spec, fname=args.src)
        code_top = info["code_top"]
        cfg = {0: 0, 1: 0, 2: 0, 3: 0, 4: 0, 5: 0x80}  # hardware reset values
        cfg.update(info["cfg"])
        validate_cfg(cfg, context="cfg")
        # default CODE_TOP for CRC when .code_top absent: smallest covering code
        if "code_top_explicit" not in info:
            pass
        img = full_image(words16, info["data"], code_top)
        code32 = pack_sram(words16)
        while len(code32) < code_top:
            code32.append(0)
        crc = arm_crc16(code32[:code_top], cfg_words_for_crc(cfg))
        budget = info["budget"]
        slot60 = args.slot60 if args.slot60 is not None else (budget[0] if budget else None)
        slot120 = args.slot120 if args.slot120 is not None else (budget[1] if budget else None)
        worst, wpath, notes = (0, [], [])
        if not args.no_budget:
            worst, wpath, notes = check_budget(words16, slot60, slot120)
    except AsmError as e:
        print(f"asm_v2: error: {e}", file=sys.stderr)
        return 1
    out = args.out or (os.path.splitext(args.src)[0] + "." + args.format)
    if args.format == "hex":
        write_hex(img, out)
    else:
        write_mem(img, out)
    print(f"asm_v2: {len(words16)} insn16 -> {len(img)} sram32 -> {out} "
          f"[CODE_TOP={code_top} arm=0x{crc:04X} "
          f"budget_worst={worst}"
          + (f" path={'->'.join(map(str, wpath))}" if wpath else "")
          + (f" slot60={slot60} slot120={slot120}" if slot60 or slot120 else " (no slot declared)")
          + "]")
    for nb in notes:
        print(f"asm_v2: note: {nb}")
    if args.dis:
        for ln in disassemble(words16, labels=labels):
            print(ln)
    return 0


if __name__ == "__main__":
    sys.exit(main())
