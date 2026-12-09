#!/usr/bin/env python3
"""pe256 sw/test_sim_v2.py -- pointer-fault regression for the frozen 60 MHz core.

Covers the gate-proven model (frozen GDS SHA-256
cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1):
an invalid scalar LD/ST byte address, an invalid CRCLD record address, or a
rejected STREAM range takes a hard pointer fault before the instruction
retires: BESTAT cause 10, STATUS FAULT=1 / RUN=0, PC held on the faulting
half-word, no transfer, GEN advances twice (RUN + STOP).  STREAM bounds apply
only to the enabled direction; overlap is checked only when O=I=1.

Stdlib only.  Run as ``python3 sw/test_sim_v2.py`` from the repo root or
``python3 -m pytest sw/test_sim_v2.py -v``.  No cocotb/pyuvm, no special
basename.
"""
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

try:
    from sw.sim_v2 import Sim  # pytest / repo-root layout
    from sw.asm_v2 import arm_crc16
except ImportError:  # direct script: python3 sw/test_sim_v2.py
    from sim_v2 import Sim  # type: ignore[no-redef]
    from asm_v2 import arm_crc16  # type: ignore[no-redef]


# -- bit-exact encoders (match tb/tb_pe256_v2.v mk_* helpers) -----------------
def mk_sys(fn, arg):
    return ((0b111 << 13) | ((fn & 0xF) << 9) | (arg & 0x1FF)) & 0xFFFF


def mk_set(delay, mode, mask):
    return ((0b011 << 13) | ((delay & 0x7) << 10) | ((mode & 0x3) << 8) | (mask & 0xFF)) & 0xFFFF


def mk_ldi(dst, imm):
    return ((0b100 << 13) | ((dst & 0x7) << 10) | (imm & 0xFF)) & 0xFFFF


def mk_ldst(st, p, inc, w, r, off):
    return (((0b110 << 13) | ((st & 1) << 12) | ((p & 1) << 11) | ((inc & 1) << 10)
             | ((w & 1) << 9) | ((r & 1) << 8) | (off & 0xFF))) & 0xFFFF


def word(first, second):
    """One CODE word; the LOW half-word issues first."""
    return (((second & 0xFFFF) << 16) | (first & 0xFFFF)) & 0xFFFFFFFF


HALT = mk_sys(1, 0)
NOP = mk_sys(0, 0)
END = mk_sys(4, 0)
SET_POE = mk_set(6, 3, 0x01)
SET_POUT = mk_set(6, 1, 0x01)
CFG1_HOLD = (1 << 27) | (1 << 6) | (1 << 3)  # HOLD_ON_HALT, ck=2, in=1


def CFG(code_top):
    return [0, CFG1_HOLD, 0, 0x10, 0x10, code_top]


def pack(insns):
    words = []
    for i in range(0, len(insns), 2):
        lo = insns[i]
        hi = insns[i + 1] if i + 1 < len(insns) else NOP
        words.append(word(lo, hi))
    return words


def run_program(insns, code_top, data=None, entry=0, limit=8000):
    """Build image, ARM, RUN, step to stop. Returns (info, sim)."""
    base = pack(insns)
    assert len(base) <= code_top, f"code {len(base)} words > code_top {code_top}"
    words = base + [0] * (code_top - len(base))
    img = list(words) + [0] * (512 - len(words))
    for a, v in (data or {}).items():
        img[a & 0x1FF] = v & 0xFFFFFFFF
    cfg = CFG(code_top)
    sim = Sim()
    sim.load_image(0, img)
    for i, v in enumerate(cfg):
        assert sim.wcfg(0, i, v), f"wcfg {i} rejected"
    assert sim.set_own(0, 1, 0), "set_own rejected"
    crc = arm_crc16(img[:code_top], cfg)
    assert sim.arm(0, crc), "ARM rejected"
    gen_before = (sim.stat(0) >> 12) & 3
    assert sim.run(0, entry), "RUN rejected"
    c = sim.cores[0]
    marker = False
    for _ in range(limit):
        sim.step()
        if (c.poe & 1) and (c.pout & 1):
            marker = True
        if not c.run:
            break
    stat = sim.stat(0)
    info = {
        "cause": c.cause & 0xF,
        "fault": bool(c.fault),
        "run": bool(c.run),
        "irq": bool(c.irq),
        "err": bool((stat >> 3) & 1),
        "pc": c.pc & 0xFF,
        "stat": stat,
        "marker": marker,
        "gen_before": gen_before,
        "gen_after": (stat >> 12) & 3,
    }
    return info, sim


def check_hard_fault(info, fault_pc, name):
    assert info["cause"] == 10, f"{name}: cause {info['cause']} != 10"
    assert info["fault"] and not info["run"], f"{name}: want FAULT=1 RUN=0, got {info}"
    assert info["pc"] == fault_pc, f"{name}: PC {info['pc']} != held {fault_pc}"
    assert not info["marker"], f"{name}: marker ran past fault"
    assert not info["irq"] and not info["err"], f"{name}: want no HALT IRQ/ERR, got {info}"
    assert info["gen_after"] == ((info["gen_before"] + 2) & 3), \
        f"{name}: GEN {info['gen_before']}->{info['gen_after']} != +2 (RUN+STOP)"


def test_ld_oob_hard_fault():
    # Engine LD below the first data byte (BP0=0 < CODE_TOP*4=16).
    info, _ = run_program([mk_ldst(0, 0, 0, 0, 0, 0), SET_POE, SET_POUT, END, HALT], 4)
    check_hard_fault(info, 0, "LD OOB")


def test_ld_negative_offset_hard_fault():
    # BP0=0, OFF=-1 wraps below zero: still below DATA, no transfer.
    ins = [mk_ldi(4, 0), mk_ldst(0, 0, 0, 0, 0, 0xFF), SET_POE, SET_POUT, END, HALT]
    sentinel = 0x93A5C76D
    info, sim = run_program(ins, 8, {32: sentinel, 511: sentinel})
    check_hard_fault(info, 1, "LD negative offset")
    assert sim.cores[0].sram[32] == sentinel and sim.cores[0].sram[511] == sentinel, \
        "LD fault wrote SRAM"


def test_st_oob_hard_fault():
    # ST with BP0=2047 + OFF=1 -> byte 2048 past SRAM; INC must not apply.
    ins = [mk_ldi(3, 7), mk_ldi(4, 255), mk_ldst(1, 0, 1, 0, 1, 1),
           SET_POE, SET_POUT, END, HALT]
    sentinel = 0x93A5C76D
    info, sim = run_program(ins, 8, {32: sentinel, 511: sentinel})
    check_hard_fault(info, 2, "ST OOB")
    assert sim.cores[0].bp0 == 2047, f"ST fault incremented BP0 to {sim.cores[0].bp0}"
    assert sim.cores[0].sram[32] == sentinel and sim.cores[0].sram[511] == sentinel, \
        "ST fault wrote SRAM"


def test_crcld_invalid_hard_fault():
    # w=510 needs words 510..512; 512 is outside 0..511.
    poly, seed, res = 0x04C11DB7, 0x12345678, 0xDEADBEEF
    info, sim = run_program([mk_sys(12, 510), SET_POE, SET_POUT, END, HALT], 4,
                            {509: poly, 510: seed, 511: res})
    check_hard_fault(info, 0, "CRCLD w=510")
    assert (sim.rcfg(0, 9), sim.rcfg(0, 10), sim.rcfg(0, 11)) == (0, 0, 0), \
        "CRCLD fault loaded CRC regs"


def test_crcld_valid_loads():
    poly, seed, res = 0x04C11DB7, 0x12345678, 0xDEADBEEF
    info, sim = run_program([mk_sys(12, 509), SET_POE, SET_POUT, END, HALT], 4,
                            {509: poly, 510: seed, 511: res})
    assert info["cause"] == 0 and not info["fault"], f"valid CRCLD faulted: {info}"
    assert info["marker"] and info["irq"] and not info["run"], f"valid CRCLD no clean HALT: {info}"
    assert (sim.rcfg(0, 9), sim.rcfg(0, 10), sim.rcfg(0, 11)) == (poly, seed, res), \
        "valid CRCLD did not load record"


def test_stream_rx_oob_hard_fault():
    # Duplex STREAM: TX [0x400,0x402) legal, RX [2047,2049) past 2048.
    ins = [mk_ldi(3, 7), mk_ldi(5, 0xFF), mk_ldi(3, 4), mk_ldi(4, 0x00),
           mk_ldi(0, 0), mk_ldi(1, 1), mk_sys(10, 0xC0),
           SET_POE, SET_POUT, END, HALT]
    sentinel = 0xA5A5A5A5
    info, sim = run_program(ins, 8, {511: sentinel})
    check_hard_fault(info, 6, "STREAM RX OOB")
    assert sim.cores[0].sram[511] == sentinel, "STREAM fault transferred"


def _stream_prog(tx, rx, flags):
    return [mk_ldi(3, tx >> 8), mk_ldi(4, tx & 255),
            mk_ldi(3, rx >> 8), mk_ldi(5, rx & 255),
            mk_ldi(0, 0), mk_ldi(1, 1), mk_sys(10, flags)]


def test_stream_single_direction_ignored():
    # Only the enabled direction is bounds-checked.
    sentinel = 0x93A5C76D
    tx_only, sim_tx = run_program(_stream_prog(128, 0, 0x80) + [END, HALT], 8,
                                  {32: sentinel, 511: sentinel})
    assert tx_only["cause"] == 0 and not tx_only["fault"], f"TX-only faulted: {tx_only}"
    assert tx_only["irq"] and not tx_only["run"], f"TX-only no clean HALT: {tx_only}"
    rx_only, sim_rx = run_program(_stream_prog(0, 128, 0x40) + [END, HALT], 8,
                                  {32: sentinel, 511: sentinel})
    assert rx_only["cause"] == 0 and not rx_only["fault"], f"RX-only faulted: {rx_only}"
    assert rx_only["irq"] and not rx_only["run"], f"RX-only no clean HALT: {rx_only}"
    for sim in (sim_tx, sim_rx):
        assert sim.cores[0].sram[32] == sentinel and sim.cores[0].sram[511] == sentinel


def test_stream_overlap_duplex_fault():
    # Both ranges legal alone but overlapping: TX [128,130), RX [129,131).
    info, sim = run_program(_stream_prog(128, 129, 0xC0) + [SET_POE, SET_POUT, END, HALT],
                            8, {32: 0x93A5C76D, 511: 0x93A5C76D})
    check_hard_fault(info, 6, "STREAM overlap")
    assert sim.cores[0].sram[32] == 0x93A5C76D


def test_valid_ld_st_controls():
    # In-bounds LD loads SR; in-bounds ST from X stores the byte; both reach HALT.
    info_ld, sim_ld = run_program(
        [mk_ldi(3, 0), mk_ldi(4, 16), mk_ldst(0, 0, 0, 0, 0, 0),
         SET_POE, SET_POUT, END, HALT], 4, {4: 0x12345678})
    assert info_ld["cause"] == 0 and info_ld["marker"] and info_ld["irq"], f"valid LD: {info_ld}"
    assert sim_ld.cores[0].sr == 0x78, f"valid LD SR=0x{sim_ld.cores[0].sr:02X} != 0x78"
    info_st, sim_st = run_program(
        [mk_ldi(0, 0x5A), mk_ldi(3, 0), mk_ldi(4, 16), mk_ldst(1, 0, 0, 0, 1, 0),
         SET_POE, SET_POUT, END, HALT], 4)
    assert info_st["cause"] == 0 and info_st["marker"] and info_st["irq"], f"valid ST: {info_st}"
    assert sim_st.cores[0].sram[4] & 0xFF == 0x5A, \
        f"valid ST SRAM[4]={sim_st.cores[0].sram[4]:#010x}"


def test_host_clr_entry_run_recovery():
    # After a fault, CLR leaves the core stopped+armed; SETENTRY+RUN at a
    # valid entry in the armed image reaches clean HALT with the marker.
    poly, seed, res = 0x04C11DB7, 0x12345678, 0xDEADBEEF
    info, sim = run_program([mk_sys(12, 510), SET_POE, SET_POUT, END, HALT], 4,
                            {509: poly, 510: seed, 511: res})
    check_hard_fault(info, 0, "CRCLD w=510")
    sim.do_clr(0)
    cleared = sim.stat(0)
    assert (cleared & 7) == 1, f"CLR stat {cleared:#010x} != stopped+armed"
    assert sim.cores[0].cause == 0 and not sim.cores[0].fault, "CLR did not clear cause"
    assert sim.cores[0].pc == 0, "CLR moved PC"
    assert sim.run(0, entry=1), "recovery RUN rejected"
    c = sim.cores[0]
    marker = False
    for _ in range(8000):
        sim.step()
        if (c.poe & 1) and (c.pout & 1):
            marker = True
        if not c.run:
            break
    assert marker and c.cause == 0 and not c.run and c.irq, \
        f"recovery did not reach clean HALT: cause={c.cause} pc={c.pc} marker={marker}"


_TESTS = [v for k, v in sorted(globals().items())
         if k.startswith("test_") and callable(v)]


def main():
    passed, failed = [], []
    for fn in _TESTS:
        try:
            fn()
            passed.append(fn.__name__)
            print(f"PASS {fn.__name__}")
        except Exception as e:  # noqa: BLE001 - report, do not stop
            failed.append(fn.__name__)
            print(f"FAIL {fn.__name__}: {e}")
    print(f"\n{len(passed)} passed, {len(failed)} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
