#!/usr/bin/env python3
"""pe256 sw/test_sim_v2.py -- pointer-fault regression for the frozen 60 MHz core.

Covers the gate-proven model (frozen GDS SHA-256
cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1):
an invalid scalar LD/ST byte address, an invalid CRCLD record address, or a
rejected STREAM range takes a hard pointer fault before the instruction
retires: BESTAT cause 10, STATUS FAULT=1 / RUN=0, PC held on the faulting
half-word, no transfer, GEN advances twice (RUN + STOP).  STREAM bounds apply
only to the enabled direction; overlap is checked only when O=I=1.

Firmware fixtures are built with the existing assembler (sw/asm_v2.py);
no hand-encoded words.  Standard library + unittest only.

Run as ``python3 sw/test_sim_v2.py`` from the worktree root or
``python3 -m unittest sw.test_sim_v2 -v``.  No cocotb/pyuvm.
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

try:
    from sw.sim_v2 import Sim
    from sw.asm_v2 import assemble, arm_crc16, full_image
except ImportError:  # direct script: python3 sw/test_sim_v2.py
    from sim_v2 import Sim  # type: ignore[no-redef]
    from asm_v2 import assemble, arm_crc16, full_image  # type: ignore[no-redef]

CFG1_HOLD = (1 << 27) | (1 << 6) | (1 << 3)  # HOLD_ON_HALT, ck=2, in=1


def host_cfg(code_top):
    return [0, CFG1_HOLD, 0, 0x10, 0x10, code_top]


def run_asm(src, entry=0, limit=8000):
    """Assemble src, ARM, RUN, step to stop. Returns (info, sim)."""
    words16, _labels, info = assemble(src)
    code_top = info["code_top"]
    img = full_image(words16, info["data"], code_top=code_top)
    cfg = host_cfg(code_top)
    sim = Sim()
    sim.load_image(0, img)
    for i, v in enumerate(cfg):
        if not sim.wcfg(0, i, v):
            raise AssertionError(f"wcfg {i} rejected")
    if not sim.set_own(0, 1, 0):
        raise AssertionError("set_own rejected")
    crc = arm_crc16(img[:code_top], cfg)
    if not sim.arm(0, crc):
        raise AssertionError("ARM rejected")
    gen_before = (sim.stat(0) >> 12) & 3
    if not sim.run(0, entry):
        raise AssertionError("RUN rejected")
    core = sim.cores[0]
    marker = False
    for _ in range(limit):
        sim.step()
        if (core.poe & 1) and (core.pout & 1):
            marker = True
        if not core.run:
            break
    stat = sim.stat(0)
    info = {
        "cause": core.cause & 0xF,
        "fault": bool(core.fault),
        "run": bool(core.run),
        "irq": bool(core.irq),
        "err": bool((stat >> 3) & 1),
        "pc": core.pc & 0xFF,
        "stat": stat,
        "marker": marker,
        "gen_before": gen_before,
        "gen_after": (stat >> 12) & 3,
    }
    return info, sim


MARKER_TAIL = """\
set oe_on, 0x01 d 6
set high, 0x01 d 6
sys end
sys halt
"""


def stream_src(tx, rx, stream_op, tail=MARKER_TAIL, code_top=8, data=True):
    lines = [f".code_top {code_top}", ".org 0x00",
             f"ldi ph, {(tx >> 8) & 7}", f"ldi bp0, {tx & 255}",
             f"ldi ph, {(rx >> 8) & 7}", f"ldi bp1, {rx & 255}",
             "ldi x, 0", "ldi y, 1", f"sys stream {stream_op}"]
    lines += [l for l in tail.splitlines() if l.strip()]
    if data:
        lines += [".dorg 0x20", ".dword 0x93A5C76D",
                  ".dorg 0x1FF", ".dword 0x93A5C76D"]
    return "\n".join(lines) + "\n"


class TestPointerFault(unittest.TestCase):
    def assertHardFault(self, info, fault_pc, name):
        self.assertEqual(info["cause"], 10, f"{name}: cause {info}")
        self.assertTrue(info["fault"] and not info["run"], f"{name}: want FAULT=1 RUN=0: {info}")
        self.assertEqual(info["pc"], fault_pc, f"{name}: PC not held: {info}")
        self.assertFalse(info["marker"], f"{name}: marker ran past fault: {info}")
        self.assertFalse(info["irq"] or info["err"], f"{name}: want no HALT IRQ/ERR: {info}")
        self.assertEqual(info["gen_after"], (info["gen_before"] + 2) & 3,
                         f"{name}: GEN must advance twice: {info}")

    def test_ld_below_data_hard_fault(self):
        src = ".code_top 4\n.org 0x00\nld sr, [bp0+0]\n" + MARKER_TAIL
        info, _ = run_asm(src)
        self.assertHardFault(info, 0, "LD below DATA")

    def test_ld_above_sram_hard_fault(self):
        src = (".code_top 8\n.org 0x00\nldi ph, 7\nldi bp0, 255\n"
               "ld sr, [bp0+1]\n" + MARKER_TAIL +
               ".dorg 0x20\n.dword 0x93A5C76D\n.dorg 0x1FF\n.dword 0x93A5C76D\n")
        info, sim = run_asm(src)
        self.assertHardFault(info, 2, "LD above SRAM")
        self.assertEqual(sim.cores[0].sram[32], 0x93A5C76D)
        self.assertEqual(sim.cores[0].sram[511], 0x93A5C76D)

    def test_st_above_sram_hard_fault_no_inc(self):
        src = (".code_top 8\n.org 0x00\nldi ph, 7\nldi bp0, 255\n"
               "st x, [bp0+1]+\n" + MARKER_TAIL +
               ".dorg 0x20\n.dword 0x93A5C76D\n.dorg 0x1FF\n.dword 0x93A5C76D\n")
        info, sim = run_asm(src)
        self.assertHardFault(info, 2, "ST above SRAM")
        self.assertEqual(sim.cores[0].bp0, 2047, "fault must not auto-increment BP0")
        self.assertEqual(sim.cores[0].sram[32], 0x93A5C76D)
        self.assertEqual(sim.cores[0].sram[511], 0x93A5C76D)

    def test_crcld_high_hard_fault(self):
        src = (".code_top 4\n.org 0x00\nsys crcld 510\n" + MARKER_TAIL +
               ".dorg 0x1FD\n.dword 0x04C11DB7\n"
               ".dword 0x12345678\n.dword 0xDEADBEEF\n")
        info, sim = run_asm(src)
        self.assertHardFault(info, 0, "CRCLD w=510")
        self.assertEqual((sim.rcfg(0, 9), sim.rcfg(0, 10), sim.rcfg(0, 11)), (0, 0, 0))

    def test_crcld_low_hard_fault(self):
        src = ".code_top 4\n.org 0x00\nsys crcld 0\n" + MARKER_TAIL
        info, _ = run_asm(src)
        self.assertHardFault(info, 0, "CRCLD w=0 below code_top")

    def test_crcld_valid_loads(self):
        src = (".code_top 4\n.org 0x00\nsys crcld 509\n" + MARKER_TAIL +
               ".dorg 0x1FD\n.dword 0x04C11DB7\n"
               ".dword 0x12345678\n.dword 0xDEADBEEF\n")
        info, sim = run_asm(src)
        self.assertEqual(info["cause"], 0, info)
        self.assertFalse(info["fault"], info)
        self.assertTrue(info["marker"] and info["irq"] and not info["run"], info)
        self.assertEqual((sim.rcfg(0, 9), sim.rcfg(0, 10), sim.rcfg(0, 11)),
                         (0x04C11DB7, 0x12345678, 0xDEADBEEF))

    def test_stream_rx_oob_hard_fault(self):
        src = stream_src(0x400, 2047, "o i d0", data=False)
        src += ".dorg 0x1FF\n.dword 0xA5A5A5A5\n"
        info, sim = run_asm(src)
        self.assertHardFault(info, 6, "STREAM RX OOB")
        self.assertEqual(sim.cores[0].sram[511], 0xA5A5A5A5)

    def test_stream_single_direction_ignored(self):
        tx_only, sim_tx = run_asm(stream_src(128, 0, "o d0", tail="sys end\nsys halt\n"))
        self.assertEqual(tx_only["cause"], 0, tx_only)
        self.assertTrue(tx_only["irq"] and not tx_only["run"], tx_only)
        rx_only, sim_rx = run_asm(stream_src(0, 128, "i d0", tail="sys end\nsys halt\n"))
        self.assertEqual(rx_only["cause"], 0, rx_only)
        self.assertTrue(rx_only["irq"] and not rx_only["run"], rx_only)
        for sim in (sim_tx, sim_rx):
            self.assertEqual(sim.cores[0].sram[32], 0x93A5C76D)
            self.assertEqual(sim.cores[0].sram[511], 0x93A5C76D)

    def test_stream_overlap_duplex_fault(self):
        info, sim = run_asm(stream_src(128, 129, "o i d0"))
        self.assertHardFault(info, 6, "STREAM overlap")
        self.assertEqual(sim.cores[0].sram[32], 0x93A5C76D)

    def test_valid_ld_st_controls(self):
        src_ld = (".code_top 4\n.org 0x00\nldi ph, 0\nldi bp0, 16\n"
                  "ld sr, [bp0+0]\n" + MARKER_TAIL +
                  ".dorg 0x04\n.dword 0x12345678\n")
        info_ld, sim_ld = run_asm(src_ld)
        self.assertEqual(info_ld["cause"], 0, info_ld)
        self.assertTrue(info_ld["marker"] and info_ld["irq"], info_ld)
        self.assertEqual(sim_ld.cores[0].sr, 0x78)
        src_st = (".code_top 4\n.org 0x00\nldi x, 0x5A\nldi ph, 0\nldi bp0, 16\n"
                  "st x, [bp0+0]\n" + MARKER_TAIL)
        info_st, sim_st = run_asm(src_st)
        self.assertEqual(info_st["cause"], 0, info_st)
        self.assertTrue(info_st["marker"] and info_st["irq"], info_st)
        self.assertEqual(sim_st.cores[0].sram[4] & 0xFF, 0x5A)

    def test_host_clr_entry_run_recovery(self):
        src = (".code_top 4\n.org 0x00\nsys crcld 510\n" + MARKER_TAIL +
               ".dorg 0x1FD\n.dword 0x04C11DB7\n"
               ".dword 0x12345678\n.dword 0xDEADBEEF\n")
        info, sim = run_asm(src)
        self.assertHardFault(info, 0, "CRCLD w=510")
        sim.do_clr(0)
        cleared = sim.stat(0)
        self.assertEqual(cleared & 7, 1, "CLR must leave stopped+armed")
        self.assertEqual(sim.cores[0].cause, 0)
        self.assertFalse(sim.cores[0].fault)
        self.assertEqual(sim.cores[0].pc, 0, "CLR must not move PC")
        self.assertTrue(sim.run(0, entry=1), "recovery RUN rejected")
        core = sim.cores[0]
        marker = False
        for _ in range(8000):
            sim.step()
            if (core.poe & 1) and (core.pout & 1):
                marker = True
            if not core.run:
                break
        self.assertTrue(marker and core.cause == 0 and not core.run and core.irq, info)


if __name__ == "__main__":
    unittest.main()
