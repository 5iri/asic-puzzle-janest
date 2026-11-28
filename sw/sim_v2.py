#!/usr/bin/env python3
"""pe256/sw/sim_v2.py -- cycle-exact 4-core + LA reference simulator for PE-256 v2.

Pinned to pe256/spec/isa_v2.json v2.0.4. Models, per clk, for each of the 2
active cores (core0, core1, user decision swarm #88): the scalar CPU (issue/retire, LDST latencies, RMW port lock, blocking
RXB takes, DRAIN stalls), the slot-paced bit engine (1-deep pending slot,
tick grid, MAN/K/CKEXT halves, NRZI/DIFF, stuffing, Galois CRC with
checkpoint rollback, 1-bit speculative commit, ARB/BCHK compare, phase
correction, START/STOP terminate monitors, STREAM, LATE/END), the mailbox,
and the shared pad/filter/OWN fabric plus the logic analyser.

Reference-model abstractions (documented, not hidden):
  * Host access is via Python method calls (wcfg/addr/wr/rd/arm/run/...),
    not the nibble handshake; handshake timing lives in pinout_v2.md.
  * SRAM reads land after 1 clk (landing register); RMW holds a 3-clk port
    lock during which a host WR waits and then commits (same final value as
    RTL, which never loses a host write inside an RMW).
  * FASTIN/CAPFF sampling uses the ideal timed-interface value (board/peer
    meets the STA round trip); filtered pads go through a shared 2-FF sync
    + agree-of-2 filter (3-clk latency, 1-clk glitch rejection).
  * KQUAL-qualified I2C levels, TICKEXT ticks and monitor QUAL timing are
    all counted in raw clks exactly as specified.

Harness API (used by pe256/progs/run_tests_v2.py):
    sim = Sim(trace=False)
    sim.load_image(core, img512)   # full 512-word image
    sim.wcfg(core, idx, val)       # legality-checked (ERR on violation)
    sim.set_own(pad, mode, core)   # quiescence-checked (ERR on violation)
    sim.arm(core, crc) -> bool
    sim.run(core, entry=0) / sim.runm(mask) / sim.stop(core) / sim.disarm(core)
    sim.set_ext(pin, 0/1/None)     # peer driver (None = float/pullup)
    sim.wire(p) / sim.pads_byte()  # current wire levels
    sim.step() / sim.run_clks(n, hook=None)
    sim.mbox_to_host(core) -> int/None
"""
from __future__ import annotations

import argparse
import os
import sys
from collections import deque

try:
    from .asm_v2 import (  # type: ignore[import-not-found]
        load_spec, read_hex, NOP_WORD, arm_crc16, validate_cfg,
    )
except ImportError:  # script mode: python3 pe256/sw/sim_v2.py
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from asm_v2 import load_spec, read_hex, NOP_WORD, arm_crc16, validate_cfg  # type: ignore[no-redef]

CAUSE_NAMES = {
    0: "none", 1: "ARB", 2: "BITERR", 3: "STFERR", 4: "MON0", 5: "MON1",
    6: "LATE", 7: "WDT", 8: "OVR", 9: "XFAULT", 10: "PTRFAULT",
    11: "HOOK_FINJ", 12: "EOC", 15: "FAULT",
}


def _rev8(v: int) -> int:
    r = 0
    for i in range(8):
        r = (r << 1) | ((v >> i) & 1)
    return r & 0xFF


def _bitrev32(v: int) -> int:
    r = 0
    for i in range(32):
        r = (r << 1) | ((v >> i) & 1)
    return r & 0xFFFFFFFF


def _fld(word: int, hi: int, lo: int) -> int:
    return (word >> lo) & ((1 << (hi - lo + 1)) - 1)


class SimError(Exception):
    pass


# User decision (swarm #88): 2 full v2.0.4 cores (core0, core1) + shared LA.
NCORES = 2


# ---------------------------------------------------------------------------
# Mailbox fabric (shared by the 4 cores)
# ---------------------------------------------------------------------------

class Mailbox:
    def __init__(self) -> None:
        self.ch: dict[tuple[int, int], deque] = {}
        for s in range(NCORES):
            for d in range(NCORES):
                if s != d:
                    self.ch[(s, d)] = deque()
        self.hin: list[deque] = [deque() for _ in range(NCORES)]
        self.mbox = [0] * NCORES
        self.mbv = [0] * NCORES
        # snapshot of fullness at clk start for same-clk pop-before-push
        self._full: dict[tuple[int, int], bool] = {}

    def snap(self) -> None:
        for k, q in self.ch.items():
            self._full[k] = len(q) >= 2

    def flush_core(self, c: int) -> None:
        for (s, d), q in self.ch.items():
            if s == c or d == c:
                q.clear()
        self.hin[c].clear()
        self.mbv[c] = 0

    def send(self, src: int, dst: int, v: int) -> int:
        if dst == 4:  # to host
            if self.mbv[src]:
                return 0
            self.mbox[src] = v & 0xFF
            self.mbv[src] = 1
            return 1
        if not 0 <= dst < NCORES or dst == src:
            return 0
        if self._full.get((src, dst), len(self.ch[(src, dst)]) >= 2):
            return 0
        self.ch[(src, dst)].append(v & 0xFF)
        return 1

    def recv(self, core: int, src: int):
        if src == 4:  # from host
            if self.hin[core]:
                return self.hin[core].popleft(), 1
            return 0, 0
        if not 0 <= src < NCORES or src == core:
            return 0, 0
        q = self.ch[(src, core)]
        if q:
            return q.popleft(), 1
        return 0, 0

    def incoming(self, core: int) -> bool:
        if self.hin[core]:
            return True
        return any(q for (s, d), q in self.ch.items() if d == core and q)


# ---------------------------------------------------------------------------
# One protocol core
# ---------------------------------------------------------------------------

class Core:
    def __init__(self, idx: int, mb: Mailbox) -> None:
        self.idx = idx
        self.mb = mb
        self.sram = [0] * 512
        self.cfg = [0] * 6
        self.cfg[5] = 0x80
        self.reset_all()
        # synchronizer/filter state lives in Sim (shared); per-core CAPFF:
        self.capff = [0] * 8

    # -- derived config ----------------------------------------------------
    @property
    def div(self): return self.cfg[0] & 0xFFFF
    @property
    def ntq(self): return _fld(self.cfg[0], 20, 16)
    @property
    def sp(self): return _fld(self.cfg[0], 25, 21)
    @property
    def sjw(self): return _fld(self.cfg[0], 27, 26)
    @property
    def iskew(self): return _fld(self.cfg[0], 29, 28)
    @property
    def out_pin(self): return self.cfg[1] & 7
    @property
    def in_pin(self): return (self.cfg[1] >> 3) & 7
    @property
    def ck_pin(self): return (self.cfg[1] >> 6) & 7
    @property
    def side_pin(self): return (self.cfg[1] >> 9) & 7
    @property
    def msb(self): return (self.cfg[1] >> 12) & 1
    @property
    def codec(self): return (self.cfg[1] >> 13) & 3
    @property
    def diff(self): return (self.cfg[1] >> 15) & 1
    @property
    def cpol(self): return (self.cfg[1] >> 16) & 1
    @property
    def cpha(self): return (self.cfg[1] >> 17) & 1
    @property
    def ckext(self): return (self.cfg[1] >> 18) & 1
    @property
    def rlmax(self): return _fld(self.cfg[1], 21, 19)
    @property
    def rlones(self): return (self.cfg[1] >> 22) & 1
    @property
    def crcinv(self): return (self.cfg[1] >> 23) & 1
    @property
    def ticksrc(self): return _fld(self.cfg[1], 25, 24)
    @property
    def tickext(self): return (self.cfg[1] >> 26) & 1
    @property
    def hold_on_halt(self): return (self.cfg[1] >> 27) & 1
    @property
    def late_halt(self): return (self.cfg[1] >> 28) & 1
    @property
    def rel_hi(self): return self.cfg[2] & 0xFF
    @property
    def rel_z(self): return (self.cfg[2] >> 8) & 0xFF
    @property
    def fastin(self): return (self.cfg[2] >> 16) & 0xFF
    @property
    def nrzi_init(self): return (self.cfg[2] >> 24) & 1
    @property
    def kqual(self): return _fld(self.cfg[2], 29, 25)
    def mon_cfg(self, m: int): return self.cfg[3 + m]
    @property
    def code_top(self): return self.cfg[5] & 0xFF
    @property
    def wdt(self): return (self.cfg[5] >> 8) & 0xFF
    @property
    def wdt_halt(self): return (self.cfg[5] >> 16) & 1

    def mon_pa(self, m): return self.mon_cfg(m) & 7
    def mon_pb(self, m): return (self.mon_cfg(m) >> 3) & 7
    def mon_old(self, m): return (self.mon_cfg(m) >> 6) & 3
    def mon_new(self, m): return (self.mon_cfg(m) >> 8) & 3
    def mon_msk(self, m): return (self.mon_cfg(m) >> 10) & 3
    def mon_bidir(self, m): return (self.mon_cfg(m) >> 12) & 1
    def mon_anyold(self, m): return (self.mon_cfg(m) >> 13) & 1
    def mon_qual(self, m): return _fld(self.mon_cfg(m), 21, 14)
    def mon_act(self, m): return _fld(self.mon_cfg(m), 23, 22)
    def mon_rel(self, m): return (self.mon_cfg(m) >> 24) & 1
    def mon_pgate(self, m): return (self.mon_cfg(m) >> 25) & 1

    # -- reset --------------------------------------------------------------
    def reset_all(self) -> None:
        self.pc = 0
        self.entry = 0
        self.gen = 0
        self.x = self.y = 0
        self.z = 0
        self.sr = 0
        self.psr = 0
        self.osr = 0
        self.isr = 0
        self.isr_n = 0
        self.rxb = 0
        self.rxv = 0
        self.lb = 0
        self.ph = 0
        self.bp0 = 0
        self.bp1 = 0
        self.txw = 0
        self.rxw = 0
        self.rxlane = 0
        self.scnt = 0
        self.lfsr = 0
        self.poly = 0
        self.seed = 0
        self.res = 0
        self.pout = 0xFF
        self.poe = 0
        self.bndbuf = (0, 0, 0, 0)
        self.prefix = 0
        self.prefix_valid = False
        self.pre = self.cfg[0] & 0xFFFF if hasattr(self, "cfg") else 0
        self.active = None
        self.pending = None
        self.minclock_slack = 0xFF
        self._accept_clk = None
        self.cycle = 0
        self.cause = 0
        self.bits_done = 0
        self.msgsel = 0
        self.mok = 0
        self.mark = 0
        self.armed = False
        self.run = False
        self.held = False
        self.halted = False
        self.fault = False
        self.err = False
        self.irq = False
        self.late = False
        self.xfault = False
        self.wdt_to = False
        self.arb_lost = False
        self.txinh = False
        self.ovr = False
        self.desel = False
        self.hflag = False
        self.live = False
        self.walking = False
        self.busy = 0
        self.rmw_lock = 0
        self.rmw_word = 0
        self.rmw_val = 0
        self.wd = 0
        self.crcck = 0
        self.nrzi = 0
        self.rl = 0
        self.rl_last = 0
        self.spec = None  # (bit, sample_clk)
        self.spec_rollback = False
        self.edge_armed = False
        self.edge_hit = False
        self.edge_clk = 0
        self.edge_pin = 0
        self.edge_pol = 0
        self.mon_sticky = [False, False]
        self.mon_state = [0, 0]  # last masked {B,A}
        self.mon_cnt = [0, 0]
        self._mon_cand = [False, False]
        self._mon_fired = [False, False]
        self._mon_fire_clk = [0, 0]
        self._phase_request = None
        self.mon_phase_done = False
        self._late_defer = 0  # deferred LATE check (async machines)
        self.ck_prev = 1
        self._last_committed = 1
        self.spec_se0 = False
        self.qual_lvl = [1, 1]  # [SCL, SDA] KQUAL-qualified levels
        self.qual_cnt = [0, 0]
        self.commit_q: list[tuple[int, object]] = []
        self.k_drive = None  # None | 0 | 1 (master CK override on ck_pin)
        self.k_od_release = False
        self.qual_cnt = [0, 0]  # I2C SCL/SDA stability counters
        self.qual_lvl = [1, 1]
        self.ck_prev = 1  # last observed CK level (CKEXT / K-I2C)
        self.run_at = None
        self.halt_req = False
        self.ir_pair = 0
        self.landing = 0
        self.rd_pending = False
        self._step_once = False
        self.host_pending: list = []
        self._rd_kind = None
        self._rd_w = False
        self._rd_r = 0
        self._rd_lane = 0
        self._st_val = 0
        self.stream_frozen = False

    @property
    def runorhold(self): return bool(self.run or self.held or self.halted)

    @property
    def be_idle(self):
        return self.active is None and self.pending is None and not self.commit_q

    def bestat(self): return ((self.cause & 0xF) << 4) | (self.bits_done & 0xF)

    def quiescent(self):
        return (self.active is None and self.pending is None
                and self.rmw_lock == 0 and not self.rd_pending
                and not self.commit_q and self.poe == 0)

    # -- faults / release ---------------------------------------------------
    def _set_cause(self, cause: int) -> None:
        if self.cause == 0:
            self.cause = cause & 0xF

    def do_release(self) -> None:
        odmask = 0
        for p in range(8):
            own = self._own[p] if hasattr(self, "_own") else (0, 0)
            if own[0] in (2, 3) and own[1] in (self.idx, -1):
                odmask |= (1 << p)
        self.pout = (self.pout | self.rel_hi | odmask) & 0xFF
        self.poe = (self.poe & (~self.rel_z & 0xFF)) & 0xFF
        self.k_drive = None
        self.k_od_release = False

    def abort_active(self, cause: int, with_release: bool) -> None:
        self._set_cause(cause)
        # roll back the uncommitted speculative bit (snapshot at sample time);
        # LFSR is restored from the RX-byte checkpoint below
        if self.spec is not None and self.active is not None:
            snap = self.active.get("snap")
            if snap is not None:
                (self.isr, self.isr_n, self.rxb, self.rxv,
                 self.rl, self.rl_last, self.lb) = snap
        self.lfsr = self.crcck
        self.spec = None
        self.spec_rollback = False
        self.active = None
        self.pending = None
        self.bits_done = self.isr_n & 0xF  # report committed bits of partial byte
        self.isr_n = 0
        if with_release:
            self.do_release()
        self.live = False
        self.k_drive = None

    def do_fault(self, cause: int = 15) -> None:
        self._set_cause(cause)
        self.do_release()
        self.active = None
        self.pending = None
        self.spec = None
        self.live = False
        self.fault = True
        self.run = False
        self.k_drive = None

    def do_stop(self) -> None:
        # quiescence.stop: cancel BE, finish an in-flight RMW write, drop
        # intent, GEN++. (RMW: read edge n -> write at n+2; model the write
        # if a read was already issued.)
        if self.rmw_lock > 0:
            self.sram[self.rmw_word & 0x1FF] = self.rmw_val & 0xFFFFFFFF
        self.rmw_lock = 0
        self.rd_pending = False
        self.active = None
        self.pending = None
        self.spec = None
        self.live = False
        self.poe = 0
        self.pout = 0xFF
        self.k_drive = None
        self.k_od_release = False
        self.run = False
        self.held = False
        self.halted = False
        self.halt_req = False
        self._late_defer = 0
        self.busy = 0
        self.run_at = None
        self.gen = (self.gen + 1) & 3

    # -- CRC -----------------------------------------------------------------
    def crc_fold(self, b: int) -> None:
        fb = ((self.lfsr >> 31) & 1) ^ (b & 1)
        self.lfsr = ((self.lfsr << 1) & 0xFFFFFFFF) ^ (self.poly if fb else 0)
        self.lfsr &= 0xFFFFFFFF

    def crc_start(self, v: int) -> None:
        self.lfsr = v & 0xFFFFFFFF
        self.crcck = v & 0xFFFFFFFF

    # -- pins ------------------------------------------------------------------
    def _apply_pin_mask(self, pout_set, pout_clr, poe_set, poe_clr) -> None:
        for p in range(8):
            bit = 1 << p
            owned = self._owned(p)
            if (pout_set | pout_clr | poe_set | poe_clr) & bit and not owned:
                self.xfault = True
                self._set_cause(9)
                self.do_release()
                return
        self.pout = ((self.pout | pout_set) & (~pout_clr & 0xFF)) & 0xFF
        self.poe = ((self.poe | poe_set) & (~poe_clr & 0xFF)) & 0xFF

    def _owned(self, p: int) -> bool:
        mode, core = self._own[p]
        if mode == 0:
            return False
        if mode in (1, 2):
            return core == self.idx
        return True  # mode 3 shared: every core may pull low

    # -- SRAM byte helpers -------------------------------------------------------
    def _check_ptr(self, addr: int) -> bool:
        if addr < self.code_top * 4 or addr > 2047:
            self._set_cause(10)
            self.do_release()
            self.active = None
            self.pending = None
            self.live = False
            return False
        return True

    def _read_byte(self, addr: int) -> int:
        return (self.sram[(addr >> 2) & 0x1FF] >> (8 * (addr & 3))) & 0xFF

    def _write_byte_rmw(self, addr: int, v: int) -> None:
        w = addr >> 2
        sh = 8 * (addr & 3)
        self.sram[w & 0x1FF] = (self.sram[w & 0x1FF] & ~(0xFF << sh)) | ((v & 0xFF) << sh)

    # -- monitors ------------------------------------------------------------------
    def _mon_pair(self, m: int, pins_f: int) -> int:
        a = (pins_f >> self.mon_pa(m)) & 1
        b = (pins_f >> self.mon_pb(m)) & 1
        return (b << 1) | a

    def mon_step(self, pins_f: int, cyc: int) -> None:
        for m in (0, 1):
            new = self._mon_pair(m, pins_f) & self.mon_msk(m)
            old = self.mon_state[m]
            want_new = self.mon_new(m) & self.mon_msk(m)
            want_old = self.mon_old(m) & self.mon_msk(m)
            if new != old:
                self.mon_state[m] = new
                self.mon_cnt[m] = 1
                if self.mon_anyold(m):
                    cand = (new == want_new and old != want_new)
                else:
                    cand = (old == want_old and new == want_new)
                    if self.mon_bidir(m):
                        cand = cand or (old == want_new and new == want_old)
                self._mon_cand[m] = cand
                self._mon_fired[m] = False
            else:
                self.mon_cnt[m] += 1
            if (self._mon_cand[m] and not self._mon_fired[m]
                    and self.mon_cnt[m] > self.mon_qual(m)):
                self._mon_fired[m] = True
                self.mon_sticky[m] = True
                self._mon_fire_clk[m] = cyc
                act = self.mon_act(m)
                if act == 2:
                    self._phase_request = m
                elif act == 3:
                    ev = self.active.get("even", 0) if self.active else 0
                    if self.active is not None and (ev >> m) & 1:
                        self.abort_active(4 + m, bool(self.mon_rel(m)))

    # -- paced ops: acceptance -----------------------------------------------
    def _issue_paced(self, sim, word: int, cyc: int) -> None:
        op = (word >> 13) & 7
        if self.pending is not None:
            self.wd += 1  # pending slot full: scalar stalls
            self._wdt_check(sim)
            return
        if op == 1:  # WAIT
            delay = (word >> 10) & 7
            if word & 0x18:
                self.do_fault(15)
                return
            # do not re-issue while our WAIT is already in the BE unsatisfied
            if self.active is not None and self.active.get("kind") == "wait" \
                    and not self.active.get("satisfied"):
                self.wd += 1
                self._wdt_check(sim)
                return
            if self.prefix & 0x05:  # HOOK_FINJ bit 2 + RSV bit 0
                self.do_fault(15)
                return
            s = (word >> 9) & 1
            pol = (word >> 8) & 1
            edge = (word >> 7) & 1
            src = (word >> 5) & 3
            pin = word & 7
            pend = {"kind": "wait", "delay": delay, "s": s, "pol": pol,
                    "edge": edge, "src": src, "pin": pin,
                    "satisfied": False, "ticks_left": 0,
                    "side": self.prefix & 0x180, "bnd": self.bndbuf,
                    "even": (self.prefix >> 3) & 3, "accept_clk": cyc,
                    "wlast": (sim.pins_f >> pin) & 1 if src == 0 else 0}
            self.pending = pend
            self._wait_pc = self.pc
            self.prefix_valid = False
            self.bndbuf = (0, 0, 0, 0)
            if self.live:
                self._accept_clk = cyc
            return  # CPU stays on WAIT until satisfaction
        if op == 7 and ((word >> 9) & 0xF) == 4:  # END
            self._accept_common(word, cyc, {"kind": "end"})
            self.pc = (self.pc + 1) & 0xFF
            self.wd = 0
            return
        if op == 7 and ((word >> 9) & 0xF) == 10:  # STREAM
            arg = word & 0x1FF
            if arg & 0x100:
                self.do_fault(15)
                return
            opd = {"kind": "stream", "delay": arg & 7,
                   "o": (arg >> 7) & 1, "i": (arg >> 6) & 1,
                   "c": (arg >> 5) & 1, "s": (arg >> 4) & 1,
                   "k": (arg >> 3) & 1, "n": 7, "src": 0}
            # snapshot L, BP0/BP1 now (acceptance checks, before any access)
            # L = {X,Y}+1: X high byte, Y low byte (matches RTL dual3)
            L = (((self.x & 0xFF) << 8) | (self.y & 0xFF)) + 1
            tx0, rx0 = self.bp0 & 0x7FF, self.bp1 & 0x7FF
            ok = True
            for base in (tx0, rx0):
                if base < self.code_top * 4 or base + L > 2048:
                    ok = False
            if not (tx0 == rx0 or (tx0 + L <= rx0 or rx0 + L <= tx0)):
                ok = False
            if not ok or L > 2048:
                self._set_cause(10)
                self.do_release()
                self.pc = (self.pc + 1) & 0xFF
                self.wd = 0
                return
            opd.update({"L": L, "tx_ptr": tx0, "rx_ptr": rx0,
                        "tx_done": 0, "rx_done": 0})
            self._accept_common(word, cyc, opd)
            self.stream_frozen = True
            self.pc = (self.pc + 1) & 0xFF
            self.wd = 0
            return
        if op == 3:  # SET d0..6
            delay = (word >> 10) & 7
            mode = (word >> 8) & 3
            mask = word & 0xFF
            self._accept_common(word, cyc, {"kind": "set", "delay": delay,
                                            "mode": mode, "mask": mask})
            self.pc = (self.pc + 1) & 0xFF
            self.wd = 0
            return
        if op == 2:  # SHIFT
            delay = (word >> 10) & 7
            n = (word >> 7) & 7
            o = (word >> 6) & 1
            i_ = (word >> 5) & 1
            src = (word >> 3) & 3
            cf = (word >> 2) & 1
            s = (word >> 1) & 1
            k = word & 1
            self._accept_common(word, cyc, {"kind": "shift", "delay": delay,
                                            "n": n, "o": o, "i": i_,
                                            "src": src, "c": cf, "s": s,
                                            "k": k})
            self.pc = (self.pc + 1) & 0xFF
            self.wd = 0
            return
        self.do_fault(15)

    def _accept_common(self, word: int, cyc: int, opd: dict) -> None:
        opd["psr"] = self.sr
        opd["side"] = (self.prefix >> 7) & 3
        opd["arb"] = (self.prefix >> 6) & 1
        opd["crc_in"] = (self.prefix >> 5) & 1
        opd["even"] = (self.prefix >> 3) & 3
        opd["bchk"] = (self.prefix >> 1) & 1
        if self.prefix & 0x05:  # HOOK_FINJ bit 2 + RSV bit 0
            self.do_fault(15)
            return
        opd["bnd"] = self.bndbuf
        self.bndbuf = (0, 0, 0, 0)
        self.prefix = 0
        self.prefix_valid = False
        opd["accept_clk"] = cyc
        self.pending = opd
        if self.live and self.minclock_slack is not None:
            self._accept_clk = cyc

    # -- activation ------------------------------------------------------------
    def _eff_div(self, sim) -> int:
        if self.tickext:
            if self.ticksrc >= NCORES:
                return self.div
            return sim.cores[self.ticksrc].div
        return self.div

    def _slot_ticks(self, delay: int, k: int) -> tuple[int, int]:
        """(slot_ticks, halves)."""
        halves = 2 if (self.codec == 2 or k) else 1
        if halves == 1 and self.ntq != 0:
            return self.ntq, 1
        if halves == 2 and self.ntq != 0:
            return self.ntq, 2
        return 1 + delay, halves

    def _cur_k(self) -> int:
        op = self.pending if self._activating else self.active
        return op["k"] if op and op["kind"] in ("shift", "stream") else 0

    _activating = False

    def _activate(self, sim, cyc: int) -> None:
        op = self.pending
        self.pending = None
        if op is None:
            return
        self._late_defer = 0
        self._activating = True
        if self._accept_clk is not None:
            slack = cyc - self._accept_clk
            if slack < self.minclock_slack:
                self.minclock_slack = slack & 0xFF
            self._accept_clk = None
        # legality that WCFG cannot see (activation-time FAULTs)
        if self.codec == 3:
            self._activating = False
            self.do_fault(15)
            return
        if self.tickext:
            if self.ticksrc >= NCORES:
                self._activating = False
                self.do_fault(15)
                return
            src = sim.cores[self.ticksrc]
            if self.ticksrc == self.idx or src.tickext:
                self._activating = False
                self.do_fault(15)
                return
        if op["kind"] == "end":
            a, b, c_, d = op["bnd"]
            self._apply_pin_mask(a, b, c_, d)
            self._apply_side(op["side"])
            self.live = False
            self.stream_frozen = False
            self._activating = False
            return
        if op["kind"] == "set":
            a, b, c_, d = op["bnd"]
            self._apply_pin_mask(a, b, c_, d)
            mode, mask = op["mode"], op["mask"]
            if mode == 0:
                self._apply_pin_mask(0, mask, 0, 0)
            elif mode == 1:
                self._apply_pin_mask(mask, 0, 0, 0)
            elif mode == 2:
                self._apply_pin_mask(0, 0, 0, mask)
            else:
                self._apply_pin_mask(0, 0, mask, 0)
            self._apply_side(op["side"])
            op.update({"ticks_left": op["delay"] + 1, "slot_ticks": op["delay"] + 1,
                       "halves": 1, "div": self._eff_div(sim)})
            op["slot_start"] = cyc
            self.active = op
            self.live = True
            self._activating = False
            return
        if op["kind"] == "wait":
            a, b, c_, d = op["bnd"]
            self._apply_pin_mask(a, b, c_, d)
            self._apply_side(op["side"])
            op.update({"ticks_left": 0, "phase": 0, "slot_ticks": op["delay"] + 1,
                       "halves": 1, "div": self._eff_div(sim)})
            # arm edge latch from previous sample point (or idle acceptance)
            op["latch_pins"] = sim.pins_f
            op["latch_clk"] = cyc
            self.edge_armed = True
            self.active = op
            self.live = True
            self._activating = False
            # immediate satisfaction check (edge may already have arrived)
            self._wait_eval(sim, cyc, at_activation=True)
            return
        # shift / stream
        delay = op["delay"]
        slot_ticks, halves = self._slot_ticks(delay, op.get("k", 0) if op["kind"] in ("shift", "stream") else 0)
        div = self._eff_div(sim)
        sp = self.sp
        if halves == 1:
            if sp >= slot_ticks:
                self._activating = False
                self.do_fault(15)
                return
            bit_clks = (div + 1) * slot_ticks
            half_clks = bit_clks
            sample_off = sp * (div + 1)
        else:
            if sp > delay and self.ntq == 0:
                self._activating = False
                self.do_fault(15)
                return
            half_clks = (div + 1) * slot_ticks
            bit_clks = 2 * half_clks
            sample_off = sp * (div + 1)
        if (op["k"] or self.ckext) and op["kind"] == "shift":
            pass
        if op["k"] and self.iskew + 1 > half_clks:
            self._activating = False
            self.do_fault(15)
            return
        if op["s"] and self.rlmax == 0:
            self._activating = False
            self.do_fault(15)
            return
        # T_min QUAL bound for terminate-enabled monitors
        for m in (0, 1):
            if self.mon_act(m) == 3 and (op["even"] >> m) & 1:
                other = 1 - m
                pen = (self.sjw + 1) if self.mon_act(other) == 2 else 0
                tmin = halves * (slot_ticks - pen) * (div + 1)
                if self.ckext:
                    if self.mon_qual(m) != 0:
                        self._activating = False
                        self.do_fault(15)
                        return
                elif self.mon_qual(m) >= tmin:
                    self._activating = False
                    self.do_fault(15)
                    return
        a, b, c_, d = op["bnd"]
        self._apply_pin_mask(a, b, c_, d)
        self._apply_side(op["side"])
        if self.diff and not self._owned(self.out_pin ^ 1):
            self._activating = False
            self.do_fault(15)
            return
        op.update({"slot_ticks": slot_ticks, "halves": halves, "div": div,
                   "sp": sp, "bit_clks": bit_clks, "half_clks": half_clks,
                   "sample_off": sample_off, "phase": 0, "half": 0,
                   "idx": 0, "bits_done": 0, "stuff_owed": False,
                   "expect_stuff": False, "in_stuff": False,
                   "osr": op["psr"] & 0xFF, "tx_bit": 0,
                   "drove": False, "listen": False, "sampled": False,
                   "sampled_h0": False, "phase_done": False,
                   "se0_pending": False, "h0": 0,
                   "bit_count": 0, "bit_start_clk": cyc})
        op["txv"] = op["osr"]
        # MSB-first short shifts transmit OSR[7] first on RTL (dual3
        # black-box): firmware left-pads short values (e.g. CAN B3 0x40
        # for a 2-bit field), so no simulator-side shifting here.
        if op["kind"] == "stream":
            op["byte_idx"] = 0
            op["tx_done"] = 0
            op["rx_done"] = 0
            op["cur_tx"] = 0
            self._stream_next_byte(sim, op)
        self.isr = 0
        self.isr_n = 0
        self.bits_done = 0
        self.spec = None
        self.spec_rollback = False
        self.spec_se0 = False
        self.mon_phase_done = False
        self._phase_request = None
        if op["k"] and not self.ckext and self._is_i2c():
            op["i2c_state"] = "h0"
            op["i2c_ticks"] = 0
            op["i2c_rise"] = 0
            self.ck_prev = self._qual_scl(sim)
        elif self.ckext and op["k"]:
            op["ck_state"] = "wait_samp"
            op["cap_at"] = -1
            self.ck_prev = (sim.pins_f >> self.ck_pin) & 1
        self.active = op
        self.live = True
        self._activating = False
        if op["k"] and not self.ckext and self._is_i2c():
            self._i2c_bit_start(sim, cyc)  # drives SDA, pulls SCL (h0 entry)
        else:
            self._drive_bit_start(sim, cyc)
        return

    def _is_i2c(self) -> bool:
        mode, _c = self._own[self.ck_pin]
        return mode in (2, 3)

    def _apply_side(self, side: int) -> None:
        p = self.side_pin
        if side == 1:
            self._apply_pin_mask(0, 1 << p, 0, 0)
        elif side == 2:
            self._apply_pin_mask(1 << p, 0, 0, 0)
        elif side == 3:
            self._apply_pin_mask(0, 0, 0, 1 << p)

    # -- SYS ---------------------------------------------------------------------
    def _exec_sys(self, sim, word: int, npc: int, cyc: int) -> None:
        fn = (word >> 9) & 0xF
        arg = word & 0x1FF
        if fn in (4, 10):
            self._issue_paced(sim, word, cyc)
            return
        if fn == 11:  # PREFIX
            if arg & 0x05:  # HOOK_FINJ bit 2 + RSV bit 0
                self.do_fault(15)
                return
            self.prefix = arg & 0x1FF
            self.prefix_valid = True
            self.pc = npc
            self.wd = 0
            return
        if fn in (5, 6, 7, 8, 12, 13):  # implicit DRAIN first
            if not self.be_idle:
                self.wd += 1
                self._wdt_check(sim)
                return
        if fn == 0:
            if arg:
                self.do_fault(15)
                return
        elif fn == 1:  # HALT
            if arg:
                self.do_fault(15)
                return
            self.halt_req = True
            self.pc = npc
            self.wd = 0
            return
        elif fn == 2:  # IRQ/MARK
            self.irq = bool(arg & 4)
            self.mark = arg & 3
        elif fn == 3:  # CLRF
            if arg:
                self.do_fault(15)
                return
            self.cause = 0
            self.bits_done = 0
            self.fault = False
            self.late = False
            self.xfault = False
            self.wdt_to = False
            self.arb_lost = False
            self.txinh = False
            self.ovr = False
            self.desel = False
            self.mon_sticky = [False, False]
        elif fn == 5:  # DRAIN
            if arg:
                self.do_fault(15)
                return
        elif fn == 6:  # PSYNC
            if arg:
                self.do_fault(15)
                return
            self.pre = self.div
        elif fn == 7:  # RLCLR
            if arg:
                self.do_fault(15)
                return
            self.rl = 0
            self.rl_last = 0
            self.nrzi = self.nrzi_init
            self.isr_n = 0
        elif fn == 8:  # CRCSEED
            if arg:
                self.do_fault(15)
                return
            self.crc_start(self.seed)
        elif fn == 9:  # MSGSEL
            self.msgsel = arg & 0x3F
        elif fn == 12:  # CRCLD
            w = arg
            if not (self.code_top <= w and w + 2 <= 511):
                self._set_cause(10)
                self.do_release()
                self.pc = npc
                self.wd = 0
                return
            self.poly = self.sram[w & 0x1FF]
            self.seed = self.sram[(w + 1) & 0x1FF]
            self.res = self.sram[(w + 2) & 0x1FF]
            self.crc_start(self.seed)
        elif fn == 13:  # LOADCFG
            w = arg
            if not (w + 4 < self.code_top):
                self.do_fault(15)
                self.pc = npc
                return
            rec = [self.sram[(w + k) & 0x1FF] for k in range(5)]
            cand = dict(enumerate(self.cfg))
            for k in range(5):
                cand[k] = rec[k]
            try:
                validate_cfg({**{i: 0 for i in range(6)}, **cand}, context="loadcfg")
            except Exception:
                self.do_fault(15)
                self.pc = npc
                return
            # TICKEXT legality + source-DIV protection
            tsrc = (rec[1] >> 26) & 1 and ((rec[1] >> 24) & 3)
            ntsrc = (rec[1] >> 24) & 3
            ntext = (rec[1] >> 26) & 1
            if ntext and (ntsrc >= NCORES or ntsrc == self.idx or sim.cores[ntsrc].tickext):
                self.do_fault(15)
                self.pc = npc
                return
            for k in range(NCORES):
                if k == self.idx:
                    continue
                oc = sim.cores[k]
                if oc.tickext and oc.ticksrc == self.idx and oc.run and \
                        ((rec[0] & 0xFFFF) != self.div):
                    self.do_fault(15)
                    self.pc = npc
                    return
            for k in range(5):
                self.cfg[k] = rec[k]
        elif fn == 14:  # HOOK_FINJ
            if arg:
                self.do_fault(11)
                return
        elif fn == 15:  # YIELD
            if arg:
                self.do_fault(15)
                return
            if self.run_at is not None:
                if not self.be_idle:
                    self.wd += 1
                    self._wdt_check(sim)
                    return
                self.poe = 0
                self.pout = 0xFF
                entry = self.run_at
                self.run_at = None
                sim._do_run(self.idx, entry)
                return
        else:
            self.do_fault(15)
            return
        self.pc = npc
        self.wd = 0

    # -- CPU: fetch / decode / execute ---------------------------------------
    def _fetch(self) -> int:
        w = self.sram[(self.pc >> 1) & 0x1FF]
        return ((w >> 16) if (self.pc & 1) else w) & 0xFFFF

    def cpu_step(self, sim, cyc: int) -> None:
        if not self.run or self.halted or self.fault:
            return
        if self.halt_req:
            # SYS HALT draining: stop issue; BE finishes on its own
            if self.be_idle:
                self.halt_req = False
                self.run = False
                self.irq = True
                if not self.hold_on_halt:
                    self.poe = 0
                    self.pout = 0xFF
                    self.k_drive = None
                else:
                    self.held = True
            return
        # RMW port lock countdown; write lands at n+2 (lock 3,2,1 -> write at 1->0)
        if self.rmw_lock > 0:
            self.rmw_lock -= 1
            if self.rmw_lock == 0:
                self.sram[self.rmw_word & 0x1FF] = self.rmw_val & 0xFFFFFFFF
                # a host write waiting behind the RMW commits after n+2 (wins)
                for wa, wv in self.host_pending:
                    self.sram[wa & 0x1FF] = wv & 0xFFFFFFFF
                self.host_pending = []
        # landing register retires a pending SRAM read
        if self.rd_pending:
            self.rd_pending = False
            if self._rd_kind == "ir":
                self.ir_pair = self.landing
            elif self._rd_kind == "ld":
                v = self.landing
                if self._rd_w:
                    self.crc_start(v)
                else:
                    lane = (v >> (8 * self._rd_lane)) & 0xFF
                    if self._rd_r == 0:
                        self.sr = lane
                    else:
                        self.x = lane
        if self.busy > 0:
            self.busy -= 1
            self.wd += 1
            self._wdt_check(sim)
            return
        word = self._fetch()
        if word & 0x1FFF == word and False:
            pass
        op = (word >> 13) & 7
        if op in (1, 2) or (op == 3 and ((word >> 10) & 7) != 7) \
                or (op == 7 and ((word >> 9) & 0xF) in (4, 10)):
            self._issue_paced(sim, word, cyc)
        else:
            self._exec_control(sim, word, cyc)

    def _wdt_check(self, sim) -> None:
        if self.wdt and self.wd >= self.wdt * 65536:
            self.wdt_to = True
            self._set_cause(7)
            self.do_release()
            self.active = None
            self.pending = None
            self.live = False
            self.busy = 0
            if self.wdt_halt:
                self.do_fault(7)

    def _take_rxb(self) -> int | None:
        """Blocking RXB take: None => keep stalling; else (value,)."""
        if self.rxv:
            self.rxv = 0
            return self.rxb
        if self.active is not None or self.pending is not None:
            return None
        return 0

    def _mov_src(self, s: int, sim, cyc):
        if s == 0:
            return self.x
        if s == 1:
            return self.y
        if s == 2:
            return self.sr
        if s == 3:
            return self._take_rxb()
        if s == 4:
            return sim.pins_f
        if s == 5:
            return self.bestat()
        if s == 6:
            v, ok = self.mb.recv(self.idx, self.msgsel & 7)
            self.mok = ok
            return v
        return (self.lfsr >> 24) & 0xFF

    def _exec_control(self, sim, word: int, cyc: int) -> None:
        op = (word >> 13) & 7
        npc = (self.pc + 1) & 0xFF
        adv = True
        if op == 0:  # JMP
            cond = (word >> 9) & 0xF
            inv = (word >> 8) & 1
            tgt = word & 0xFF
            if cond == 0 and inv:
                self.pc = self.y & 0xFF
                self._after_issue(npc, word)
                return
            take = self._eval_cond(cond, sim)
            if inv:
                take = not take
            if take:
                if tgt >= 2 * self.code_top:
                    self.do_fault(15)
                    return
                if cond == 1:
                    self.x = (self.x - 1) & 0xFF
                if cond == 2:
                    self.y = (self.y - 1) & 0xFF
                self.pc = tgt & 0xFF
                self.busy = 1  # +1 clk on a taken branch
                self._after_issue(npc, word)
                return
            else:
                if cond == 1:
                    self.x = (self.x - 1) & 0xFF
                if cond == 2:
                    self.y = (self.y - 1) & 0xFF
                self.pc = npc
                self._after_issue(npc, word)
                return
        if op == 4:  # LDI
            dst = (word >> 10) & 7
            imm = word & 0xFF
            if dst == 7 and not self.be_idle:
                self.wd += 1  # implicit DRAIN: stall, re-execute when idle
                self._wdt_check(sim)
                return
            self._write_dst(dst, imm, sim, cyc)
            self.z = 1 if imm == 0 else 0
            self.pc = npc
            self._after_issue(npc, word)
            return
        if op == 5:  # MOV
            dst = (word >> 10) & 7
            src = (word >> 7) & 7
            fn = (word >> 5) & 3
            if word & 0x1F:
                self.do_fault(15)
                return
            v = self._mov_src(src, sim, cyc)
            if v is None:
                self.wd += 1  # stalled on RXB take
                self._wdt_check(sim)
                return
            dstrd = 0
            if dst == 0:
                dstrd = self.x
            elif dst == 1:
                dstrd = self.y
            elif dst == 2:
                dstrd = self.sr
            if fn == 0:
                r = v
            elif fn == 1:
                r = (~v) & 0xFF
            elif fn == 2:
                r = (dstrd ^ v) & 0xFF
            else:
                r = (v + 1) & 0xFF
            if dst in (3, 4, 5) and self.stream_frozen:
                self.do_fault(15)
                return
            if dst == 7 and not self.be_idle:
                return  # implicit DRAIN: stall, re-execute when idle
            if dst == 6:
                self.mok = self.mb.send(self.idx, (self.msgsel >> 3) & 7, r)
            elif dst == 7:
                self.crc_start(((self.lfsr & 0xFFFFFF) << 8) | r)
            elif dst == 0:
                self.x = r
            elif dst == 1:
                self.y = r
            elif dst == 2:
                self.sr = r
            elif dst == 3:
                self.ph = r & 7
            elif dst == 4:
                self.bp0 = ((self.ph & 7) << 8) | r
            elif dst == 5:
                self.bp1 = ((self.ph & 7) << 8) | r
            self.z = 1 if r == 0 else 0
            self.pc = npc
            self._after_issue(npc, word)
            return
        if op == 3:  # SET.Z (DELAY=7): merge into BNDBUF, no slot
            delay = (word >> 10) & 7
            if delay != 7:
                self.do_fault(15)  # paced SET must come via _issue_paced
                return
            mode = (word >> 8) & 3
            mask = word & 0xFF
            owned = 0
            for p in range(8):
                if (mask >> p) & 1:
                    if self._owned(p):
                        owned |= 1 << p
            if owned != mask:
                self.xfault = True
                self._set_cause(9)
            ps, pc_, es, ec = self.bndbuf
            if mode == 0:
                pc_ |= owned
                ps &= ~owned & 0xFF
            elif mode == 1:
                ps |= owned
                pc_ &= ~owned & 0xFF
            elif mode == 2:
                ec |= owned
                es &= ~owned & 0xFF
            else:
                es |= owned
                ec &= ~owned & 0xFF
            self.bndbuf = (ps & 0xFF, pc_ & 0xFF, es & 0xFF, ec & 0xFF)
            self.pc = npc
            self.wd = 0
            return
        if op == 6:  # LDST
            self._exec_ldst(sim, word, npc, cyc)
            return
        if op == 7:  # SYS control fns
            self._exec_sys(sim, word, npc, cyc)
            return
        self.do_fault(15)

    def _after_issue(self, npc: int, word: int) -> None:
        self.wd = 0

    def _eval_cond(self, cond: int, sim) -> bool:
        if cond == 0:
            return True
        if cond == 1:
            return self.x != 0
        if cond == 2:
            return self.y != 0
        if cond == 3:
            return bool((sim.pins_f >> self.in_pin) & 1)
        if cond == 4:
            return bool(self.lb)
        if cond == 5:
            return self.z == 1
        if cond == 6:
            return self.lfsr == self.res
        if cond == 7:
            return self.cause != 0
        if cond == 8:
            return bool(self.rxv)
        if cond == 9:
            return self.pending is None
        if cond == 10:
            return self.be_idle
        if cond == 11:
            return bool(self.mok)
        if cond == 12:
            return bool(self.mb.incoming(self.idx) or self.hflag)
        if cond == 13:
            return bool(self.hflag)
        if cond == 14:
            return bool(self.mon_sticky[0])
        return bool(self.mon_sticky[1])

    def _write_dst(self, dst: int, v: int, sim, cyc) -> None:
        if dst in (3, 4, 5) and self.stream_frozen:
            self.do_fault(15)
            return
        if dst == 0:
            self.x = v & 0xFF
        elif dst == 1:
            self.y = v & 0xFF
        elif dst == 2:
            self.sr = v & 0xFF
        elif dst == 3:
            self.ph = v & 7
        elif dst == 4:
            self.bp0 = ((self.ph & 7) << 8) | (v & 0xFF)
        elif dst == 5:
            self.bp1 = ((self.ph & 7) << 8) | (v & 0xFF)
        elif dst == 6:
            self.mok = self.mb.send(self.idx, (self.msgsel >> 3) & 7, v)
        elif dst == 7:
            self.crc_start(((self.lfsr & 0xFFFFFF) << 8) | (v & 0xFF))

    def _exec_ldst(self, sim, word: int, npc: int, cyc: int) -> None:
        st = (word >> 12) & 1
        p = (word >> 11) & 1
        inc = (word >> 10) & 1
        w = (word >> 9) & 1
        r = (word >> 8) & 1
        off = word & 0xFF
        off = off - 256 if off >= 128 else off
        base = self.bp0 if p == 0 else self.bp1
        addr = (base + off) & 0xFFF
        if addr > 2047:
            addr -= 4096
        if addr < 0 or not self._check_ptr(addr):
            self.pc = npc
            self._after_issue(npc, word)
            return
        if w:
            if r != 0:
                self.do_fault(15)
                return
            if not self.be_idle:
                self.wd += 1  # implicit DRAIN stall
                self._wdt_check(sim)
                return
            wa = addr & ~3
            if st:
                self.sram[(wa >> 2) & 0x1FF] = self.lfsr
                self.busy = 1
            else:
                self._rd_kind = "ld"
                self._rd_w = True
                self.landing = self.sram[(wa >> 2) & 0x1FF]
                self.rd_pending = True
                self.busy = 2
            self.wd = 0
            self.pc = npc
            return
        if st and r == 0:
            v = self._take_rxb()
            if v is None:
                self.wd += 1
                self._wdt_check(sim)
                return
            self._st_val = v
        else:
            self._st_val = self.x if r else 0
        if st:
            # RMW: read edge n, write at n+2; CPU occupied 4 clks
            if self.rmw_lock:
                self.wd += 1  # port busy; wait (should not happen: single core)
                self._wdt_check(sim)
                return
            self.rmw_word = (addr >> 2) & 0x1FF
            cur = self.sram[self.rmw_word]
            sh = 8 * (addr & 3)
            srcv = self._st_val if r == 0 else self.x
            self.rmw_val = (cur & ~(0xFF << sh)) | ((srcv & 0xFF) << sh)
            self.rmw_lock = 3
            if inc:
                if p == 0:
                    self.bp0 = (self.bp0 + 1) & 0x7FF
                else:
                    self.bp1 = (self.bp1 + 1) & 0x7FF
            self.busy = 3
            self.wd = 0
            self.pc = npc
        else:
            self._rd_kind = "ld"
            self._rd_w = False
            self._rd_r = r
            self._rd_lane = addr & 3
            self.landing = self.sram[(addr >> 2) & 0x1FF]
            self.rd_pending = True
            if inc:
                if p == 0:
                    self.bp0 = (self.bp0 + 1) & 0x7FF
                else:
                    self.bp1 = (self.bp1 + 1) & 0x7FF
            self.busy = 2
            self.wd = 0
            self.pc = npc

    _own: list = [(0, 0)] * 8
    _wait_pc: int = 0

    # -- BE: per-clk tick / step ---------------------------------------------------
    def be_tick_now(self, sim) -> bool:
        if self.tickext:
            if self.ticksrc >= NCORES:
                return False
            src = sim.cores[self.ticksrc]
            if not src.armed:
                return False
            return src.pre == 0
        return self.pre == 0

    def be_step(self, sim, cyc: int, tick: bool) -> None:
        # deferred LATE (async K/CKEXT retire): give the just-unblocked CPU a
        # chance to queue the next op before faulting an idle BE
        if self._late_defer and cyc >= self._late_defer:
            self._late_defer = 0
            if self.live and self.active is None and self.pending is None:
                self.late = True
                self._set_cause(6)
                self.do_release()
                self.live = False
                if self.late_halt:
                    self.do_fault(6)
                return
        # PRE update (own timeline; TICKEXT consumers use the source ticks)
        if not self.tickext:
            if tick:
                self.pre = self.div
            else:
                self.pre = (self.pre - 1) & 0xFFFF
        # due commit-queue entries (K capture retirement)
        due = [e for e in self.commit_q if e[0] <= cyc]
        self.commit_q = [e for e in self.commit_q if e[0] > cyc]
        for _, fn in due:
            fn(sim, cyc)
        # activation
        if self.active is None and self.pending is not None and tick:
            self._activate(sim, cyc)
            return  # newly activated op starts its phase next clk
        op = self.active
        if op is None:
            return
        k = op["kind"]
        if k == "wait":
            if op["s"] or tick:
                self._wait_eval(sim, cyc, False)
            op2 = self.active
            if op2 is None or op2.get("kind") != "wait":
                return
            if op2.get("satisfied"):
                if op2.get("retire_pending"):
                    op2["retire_pending"] = False
                    self._retire(sim, cyc, tick)
                elif tick and cyc != op2.get("slot_start", -1) and op2["ticks_left"] > 0:
                    op2["ticks_left"] -= 1
                    if op2["ticks_left"] == 0:
                        self._retire(sim, cyc, tick)
            return
        if k == "set":
            if tick and cyc != op.get("slot_start", -1):
                op["ticks_left"] -= 1
                if op["ticks_left"] == 0:
                    self._retire(sim, cyc, tick)
            return
        if k in ("shift", "stream"):
            self._shift_advance(sim, cyc, tick)
            return

    def _maybe_activate(self, sim, cyc: int, tick: bool) -> None:
        # start-of-clk tick (a slot ending now activates pending now, gapless)
        if self.pending is not None and tick:
            self._activate(sim, cyc)

    def _retire(self, sim, cyc: int, tick: bool) -> None:
        self.active = None
        self.stream_frozen = False
        if self.pending is not None:
            self._maybe_activate(sim, cyc, tick)
            return
        if self.live:
            # clean end with nothing queued -> LATE
            self.late = True
            self._set_cause(6)
            self.do_release()
            self.live = False
            if self.late_halt:
                self.do_fault(6)

    # -- WAIT evaluation ---------------------------------------------------------
    def _wait_eval(self, sim, cyc: int, at_activation: bool) -> None:
        op = self.active
        if op is None or op["kind"] != "wait" or op.get("satisfied"):
            return
        s, pol, edge, src, pin = op["s"], op["pol"], op["edge"], op["src"], op["pin"]
        sat = False
        if src == 0:
            cur = (sim.pins_f >> pin) & 1
            if edge:
                if cur == pol and op.get("wlast", cur) != pol:
                    sat = True
                    op["edge_clk"] = sim.pins_trans[pin]
                op["wlast"] = cur
            else:
                if cur == pol:
                    sat = True
                    op["edge_clk"] = sim.pins_trans[pin]
        elif src == 1:
            if self.mon_sticky[pol]:
                self.mon_sticky[pol] = False  # WAIT consumes the sticky
                sat = True
        elif src == 2:
            if self.mb.incoming(self.idx) or self.hflag:
                sat = True
        else:
            if self.hflag:
                sat = True
        if sat and not op.get("satisfied"):
            op["satisfied"] = True
            div = op.get("div", self._eff_div(sim))
            eclk = op.get("edge_clk", cyc)
            ticks_left = op["delay"] + 1
            if s and src == 0:
                self.pre = (eclk + div - cyc) % (div + 1)
                # slot measured from the edge: discount ticks already elapsed
                # (stale edge at activation -> may retire immediately)
                ticks_left -= (cyc - eclk) // (div + 1)
            op["ticks_left"] = ticks_left
            op["slot_start"] = cyc
            # WAIT unblocks the CPU at satisfaction (slot still runs)
            if self.pc == self._wait_pc:
                self.pc = (self.pc + 1) & 0xFF
                self.wd = 0
            if ticks_left <= 0:
                # slot already ended (stale edge at activation): retire on the
                # next clk so the CPU's just-unblocked issue lands in pending
                # first (same-clk accept+retire => no spurious LATE)
                op["retire_pending"] = True

    # -- TX bit source --------------------------------------------------------------
    def _tx_bit(self, op: dict) -> int:
        src = op["src"]
        if src == 0:
            if self.msb:
                b = (op["txv"] >> 7) & 1
                op["txv"] = ((op["txv"] << 1) & 0xFF)
            else:
                b = op["txv"] & 1
                op["txv"] = (op["txv"] >> 1) & 0xFF
            return b
        if src == 1:
            b = ((self.lfsr >> 31) & 1) ^ self.crcinv
            self.lfsr = ((self.lfsr << 1) & 0xFFFFFFFF)
            return b
        if src == 2:
            return 0
        return 1

    def _encode_level(self, op: dict, b: int) -> int:
        if self.codec == 1:  # NRZI: 0 toggles
            if b == 0:
                self.nrzi ^= 1
            return self.nrzi
        return b & 1

    def _drive_data_pad(self, sim, cyc: int, level: int) -> None:
        p = self.out_pin
        if level:
            self._apply_pin_mask(1 << p, 0, 0, 0)
        else:
            self._apply_pin_mask(0, 1 << p, 0, 0)
        if self.diff:
            q = p ^ 1
            if level:
                self._apply_pin_mask(0, 1 << q, 0, 0)
            else:
                self._apply_pin_mask(1 << q, 0, 0, 0)

    def _drive_bit_start(self, sim, cyc: int) -> None:
        op = self.active
        if op is None or op["kind"] not in ("shift", "stream"):
            return
        if op.get("listen"):
            return
        if op["o"] and not self.txinh:
            if op.get("in_stuff"):
                b = op["tx_bit"] ^ 1
                op["tx_bit"] = b  # compare folds use the driven stuff bit
            else:
                b = self._tx_bit(op)
                op["tx_bit"] = b
            op["drove"] = True
            if op["c"] and not op["crc_in"] and op["src"] != 1:
                self.crc_fold(b)
            if op.get("s"):
                self._update_rl_tx(b)
                if self._rl_hit():
                    op["stuff_owed"] = True
            if self.codec == 2:  # MAN: h0 = ~b
                self._drive_data_pad(sim, cyc, (~b) & 1)
            elif op["k"] and not self.ckext and not self._is_i2c():
                self._drive_k_h0(sim, op, b)
                self._drive_data_pad(sim, cyc, self._encode_level(op, b))
            else:
                self._drive_data_pad(sim, cyc, self._encode_level(op, b))
            if not op["i"]:
                self.lb = b & 1
        elif op["k"] and not self.ckext and not self._is_i2c():
            # listen-only K: clock still driven
            self._drive_k_h0(sim, op, 0)

    def _drive_k_h0(self, sim, op: dict, b: int) -> None:
        if self.ckext or self._is_i2c():
            return  # handled by the slave / I2C machines
        ck = self.cpol if self.cpha == 0 else (self.cpol ^ 1)
        self._set_ck(sim, ck)

    def _drive_k_h1(self, sim, op: dict) -> None:
        if self.ckext or self._is_i2c():
            return
        self._set_ck(sim, (self.cpol ^ 1) if self.cpha == 0 else self.cpol)

    def _set_ck(self, sim, level: int) -> None:
        mode, _c = self._own[self.ck_pin]
        if mode in (2, 3):  # OD clock: 0 pulls, 1 releases
            self.k_drive = 0 if level == 0 else None
        else:
            self.k_drive = level & 1
        self.k_od_release = False

    def _rl_hit(self) -> bool:
        return self.rl == self.rlmax and self.rlmax > 0

    def _update_rl_tx(self, b: int) -> None:
        if self.rlones:
            self.rl = min((self.rl + 1) if b else 0, 7)
            self.rl_last = b
        else:
            self.rl = min((self.rl + 1) if (b == self.rl_last) else 1, 7)
            self.rl_last = b

    def _update_rl_rx(self, b: int) -> None:
        if self.rlones:
            self.rl = min((self.rl + 1) if b else 0, 7)
            self.rl_last = b
        else:
            self.rl = min((self.rl + 1) if (b == self.rl_last) else 1, 7)
            self.rl_last = b

    # -- sampling / commit ------------------------------------------------------------
    # A sampled bit is speculative until it commits 1 clk after the sample
    # (blocking RXB takes unblock then, mid-bit for UART). Terminate monitors
    # resolve before the next sample (QUAL < T_min), so an abort in between
    # rolls back via the snapshot taken here; LFSR via CRCCK in abort_active.
    def _sampled_bit(self, sim, cyc: int, bit: int, hold: bool = False) -> None:
        op = self.active
        if op is None:
            return
        op["snap"] = (self.isr, self.isr_n, self.rxb, self.rxv,
                      self.rl, self.rl_last, self.lb)
        self.spec = (bit & 1, cyc)
        self.spec_rollback = False
        if hold:
            self.spec_se0 = True
            return
        self.spec_se0 = False
        tok_op = op
        tok_bit = bit & 1
        self.commit_q.append((cyc + 1, lambda simi, cc, _op=tok_op, _b=tok_bit:
                              self._commit_scheduled(simi, cc, _op, _b)))

    def _commit_scheduled(self, sim, cyc: int, op: dict, bit: int) -> None:
        if self.active is not op or self.spec is None:
            return
        self.spec = None
        if not self.spec_rollback:
            self._commit_resolved(sim, cyc, bit)
        self.spec_rollback = False

    def _commit_bit(self, sim, cyc: int, bit: int) -> None:
        # eager alias: sample now, commit 1 clk later (rollback-safe)
        self._sampled_bit(sim, cyc, bit)

    def _sample_raw(self, sim, kind: str) -> int:
        if self.fastin & (1 << self.in_pin):
            return (sim.wire >> self.in_pin) & 1  # timed capture flop
        if kind == "i2c":
            return self.qual_lvl[1]
        return (sim.pins_f >> self.in_pin) & 1

    def _decode_bit(self, sim, raw: int, half0: int | None = None) -> int | None:
        """Decode a sampled level to a logical bit. None => EOC (MAN)."""
        if self.codec == 1:  # NRZI
            b = 0 if raw != self.nrzi else 1
            self.nrzi = raw
            return b
        if self.codec == 2:  # MAN
            assert half0 is not None
            if half0 == raw:
                return None
            return raw
        return raw & 1

    def _commit_resolved(self, sim, cyc: int, bit: int) -> None:
        op = self.active
        if op is None:
            return
        op["stuff_skipped"] = False  # reset; set True only if stuff dropped below
        # stuff check first (RX with S)
        if op["s"] and op.get("expect_stuff"):
            op["expect_stuff"] = False
            op["stuff_skipped"] = True  # extra slot: not a data bit, don't count
            if bit == self._last_committed:
                # seen == previous committed DATA bit (stuff overwritten)
                self.abort_active(3, True)  # STFERR + release
                return
            if not op["o"]:
                self._update_rl_rx(bit)
            return  # stuff bit dropped
        if op["i"]:
            # compare priority (duplex / BCHK)
            sent = op.get("tx_bit", 0)
            drove = op.get("drove", False) and not op.get("listen", False)
            if drove:
                if op.get("arb") and not self.txinh:
                    if sent == 1 and bit == 0:
                        self._arb_lost(sim, cyc)
                        # fold OBSERVED bit, continue listen-only
                        if op["c"]:
                            self.crc_fold(bit)
                        self._rx_collect(sim, bit)
                        return
                    elif sent == 0 and bit == 1:
                        self.abort_active(2, True)  # BITERR + release
                        return
                elif op.get("bchk"):
                    if sent != bit:
                        self.abort_active(2, True)  # BITERR + release
                        return
            # CRC fold of sampled bit
            if op["c"] and ((not op["o"]) or op["crc_in"] or op.get("listen", False)):
                self.crc_fold(bit)
            if op["s"] and not op["o"]:
                # RX-only run-length (duplex already counted it at drive;
                # counting twice inserts spurious stuff bits)
                self._update_rl_rx(bit)
            op["stuff_skipped"] = False
            self._rx_collect(sim, bit)
        # TX-owed stuff check happens at drive; RX sets expect_stuff:
        if op["s"] and op["i"] and self._rl_hit():
            op["expect_stuff"] = True

    def _rx_collect(self, sim, bit: int) -> None:
        op = self.active
        n = op["n"]
        if self.msb:
            self.isr = ((self.isr << 1) | (bit & 1)) & 0xFF
        else:
            self.isr = ((self.isr >> 1) | ((bit & 1) << 7)) & 0xFF
        self.isr_n += 1
        self.lb = bit & 1
        self._last_committed = bit & 1
        self.bits_done = self.isr_n & 0xF
        if self.isr_n >= n + 1:
            # byte completes the moment its last bit commits: publish now so
            # blocking RXB takes unblock mid-op, before the op ends
            self._publish_byte(sim)

    def _publish_byte(self, sim) -> None:
        op = self.active
        isr = self.isr & 0xFF
        if op is not None and not self.msb:
            # LSB-first short ops collect into the high lanes; right-align
            # to wire order (n8 is unaffected)
            isr = (isr >> (7 - op.get("n", 7))) & 0xFF
        if op is not None and op["kind"] == "stream" and op["i"]:
            addr = op["rx_ptr"] + op.get("rx_done", 0)
            if not self._check_ptr(addr):
                return  # PTRFAULT raised; byte dropped
            self._write_byte_rmw(addr, isr)
            op["rx_done"] = op.get("rx_done", 0) + 1
            self.crcck = self.lfsr
            self.isr = 0
            self.isr_n = 0
            self.bits_done = 0
            return
        if self.rxv:
            self.ovr = True
            self._set_cause(8)
            self.isr = 0
            self.isr_n = 0
            return
        self.rxb = isr
        self.rxv = 1
        self.crcck = self.lfsr
        self.isr = 0
        self.isr_n = 0
        self.bits_done = 0

    def _arb_lost(self, sim, cyc: int) -> None:
        self._set_cause(1)
        self.arb_lost = True
        self.do_release()
        op = self.active
        if op is not None:
            op["listen"] = True
            op["drove"] = False
        if self.pending is not None and self.pending.get("o"):
            self.pending = None
        self.txinh = True

    # -- per-clk SHIFT/STREAM advance -------------------------------------------
    def _shift_advance(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        # CKEXT slave machine
        if self.ckext and op["k"]:
            self._ckext_advance(sim, cyc, tick)
            return
        # K-I2C master machine
        if op["k"] and self._is_i2c():
            self._i2c_advance(sim, cyc, tick)
            return
        # timer-driven (NRZ/NRZI/MAN/K-master)
        op["phase"] += 1
        ph = op["phase"]
        halves = op["halves"]
        if halves == 2 and ph == op["half_clks"]:
            self._half_actions(sim, cyc)
        # sampling
        if op["i"] and not op.get("sampled"):
            if op["k"]:
                # K-master: timed capture flop, ISKEW+1 after h1 start
                if ph == op["half_clks"] + self.iskew + 1:
                    raw = (sim.wire >> self.in_pin) & 1
                    bit = self._decode_bit(sim, raw)
                    self._phase_correct(sim, cyc)
                    self._commit_bit(sim, cyc, bit)
                    if self.active is None:
                        return
                    op["sampled"] = True
            elif halves == 1:
                if ph == op["sample_off"]:
                    self._do_sample(sim, cyc, None)
                    if self.active is None:
                        return
                    op["sampled"] = True
            else:
                if ph == op["sample_off"]:
                    op["h0"] = self._sample_raw(sim, "man")
                    op["sampled_h0"] = True
                elif ph == op["half_clks"] + op["sample_off"]:
                    h0 = op.get("h0", 0)
                    raw = self._sample_raw(sim, "man")
                    bit = self._decode_bit(sim, raw, h0)
                    if bit is None:
                        self._flush_spec(sim, cyc)
                        self.abort_active(12, False)  # EOC: no release
                        return
                    self._phase_correct(sim, cyc)
                    self._commit_bit(sim, cyc, bit)
                    if self.active is None:
                        return
                    op["sampled"] = True
        # end of bit?
        if ph >= op["bit_clks"]:
            # TX stuff is inserted by _end_bit AFTER counting the data bit
            # that triggered it (off-by-one fix: inserting here would skip
            # counting that bit and drive one extra data bit).
            # Do NOT clear in_stuff here: _end_bit needs it to distinguish
            # a TX stuff slot end (retire if last) from a normal bit end.
            self._end_bit(sim, cyc, tick)

    def _half_actions(self, sim, cyc: int) -> None:
        op = self.active
        if self.codec == 2:  # MAN: h1 = b
            if op.get("listen"):
                return
            if op["o"] and not self.txinh:
                self._drive_data_pad(sim, cyc, op.get("tx_bit", 0) & 1)
        elif op["k"]:
            self._drive_k_h1(sim, op)

    def _do_sample(self, sim, cyc: int, half0) -> None:
        op = self.active
        raw = self._sample_raw(sim, "std")
        hold = False
        if self.diff:
            # classify the pair {OUT_PIN, OUT_PIN^1}
            a = (sim.pins_f >> self.out_pin) & 1
            b = (sim.pins_f >> (self.out_pin ^ 1)) & 1
            if a == 1 and b == 1:
                self.abort_active(2, True)  # SE1 -> BITERR + release
                return
            if a == 0 and b == 0:
                # SE0: hold speculative; rolled back by the SE0 terminate
                # monitor, else BITERR if no monitor resolves it in-slot
                hold = True
                raw = a
            else:
                raw = a
        if self.codec == 2:
            bit = self._decode_bit(sim, raw, half0)
        else:
            bit = self._decode_bit(sim, raw)
        if bit is None:
            self._flush_spec(sim, cyc)
            self.abort_active(12, False)
            return
        self._phase_correct(sim, cyc)
        self._sampled_bit(sim, cyc, bit, hold=hold)

    def _phase_correct(self, sim, cyc: int) -> None:
        op = self.active
        if op is None or self._phase_request is None or op.get("phase_done"):
            return
        m = self._phase_request
        self._phase_request = None
        op["phase_done"] = True
        div = op.get("div", self._eff_div(sim))
        tck = (div + 1) if div is not None else 1
        e = (self._mon_fire_clk[m] - op.get("bit_start_clk", cyc)) // tck
        L = op["slot_ticks"]
        sp = op["sp"]
        if e < 0 or e > L:
            return  # stale/next-bit edge (e.g. boundary before bit start)
        if self.codec == 2:
            # mid-bit window only: edge within +/- half/2 of expected mid-bit
            mid = op["half_clks"]
            fphase = self._mon_fire_clk[m] - op.get("bit_start_clk", cyc)
            if abs(fphase - mid) > mid // 2:
                return
        if self.mon_pgate(m):
            if getattr(self, "_last_committed", 1) != 1:
                return
            if op.get("drove") and op.get("tx_bit", 1) == 0 and e <= sp:
                return
        if e <= sp:
            d = min(max(e, 0), self.sjw + 1)
            op["bit_clks"] = op["bit_clks"] + d * tck
        else:
            d = min(max(L - e, 0), self.sjw + 1)
            if d > 0:
                op["bit_clks"] = max(op["phase"] + 1, op["bit_clks"] - d * tck)

    def _flush_spec(self, sim, cyc: int) -> None:
        if self.spec is not None:
            sb, _sc = self.spec
            self.spec = None
            if not self.spec_rollback and not getattr(self, "spec_se0", False):
                self._commit_resolved(sim, cyc, sb)
            self.spec_rollback = False
            self.spec_se0 = False

    def _end_bit(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        # SE0 speculative with no resolving monitor -> BITERR
        if getattr(self, "spec_se0", False) and self.spec is not None:
            self.spec = None
            self.spec_se0 = False
            self.abort_active(2, True)
            return
        self._flush_spec(sim, cyc)
        if self.active is None:
            return
        op = self.active
        if op.get("in_stuff"):
            # TX stuff slot just ended: extra time, not a data bit. Retire
            # if it followed the last data bit, else keep going.
            # (For STREAM, stuff is not a byte: no byte_done/next_byte here.)
            op["in_stuff"] = False
            op["phase"] = 0
            op["sampled"] = False
            op["sampled_h0"] = False
            op["phase_done"] = False
            op["drove"] = False
            op["bit_start_clk"] = cyc + 1
            n = op["n"]
            if op["kind"] == "stream":
                # stuff does not complete a byte; just drive the next data bit
                # (which continues the current byte).
                if self.active is not None:
                    self._drive_bit_start(sim, cyc)
                return
            else:
                if op.get("bit_count", 0) >= n + 1:
                    self._retire_shift(sim, cyc, tick)
                    return
            if self.active is not None:
                self._drive_bit_start(sim, cyc)
            return
        if op.get("stuff_skipped"):
            # RX stuff slot: extra time, not a data bit -- advance phase only
            op["stuff_skipped"] = False
            op["phase"] = 0
            op["sampled"] = False
            op["sampled_h0"] = False
            op["phase_done"] = False
            op["drove"] = False
            op["bit_start_clk"] = cyc + 1
            if self.active is not None:
                self._drive_bit_start(sim, cyc)
            return
        n = op["n"]
        op["bit_count"] = op.get("bit_count", 0) + 1
        # TX stuff insertion (shift + stream): the data bit just counted may
        # have hit RL==5 (stuff_owed set at drive). Insert the stuff slot NOW,
        # after counting, before retiring/driving next. (Inserting before
        # counting skips the count and drives one extra data bit.)
        if op.get("s") and op.get("o") and op.get("stuff_owed"):
            op["stuff_owed"] = False
            op["in_stuff"] = True
            op["phase"] = 0
            op["sampled"] = False
            op["sampled_h0"] = False
            op["phase_done"] = False
            op["drove"] = False
            op["bit_start_clk"] = cyc + 1
            if not op.get("listen") and not self.txinh:
                b = op.get("tx_bit", 0) ^ 1
                op["tx_bit"] = b  # compare uses the driven stuff bit
                if self.codec == 2:
                    self._drive_data_pad(sim, cyc, (~b) & 1)
                else:
                    self._drive_data_pad(sim, cyc, self._encode_level(op, b))
                self._update_rl_tx(b)
            return
        # bytes publish eagerly at commit; here only count bits and retire
        # stream byte bookkeeping (one byte per 8 data bits; stuff bits above
        # are extra time and never complete a byte)
        if op["kind"] == "stream":
            if op.get("bit_count", 0) % 8 != 0:
                # mid-byte: continue the current byte (no reload, TXV already
                # shifted; RX ISR already accumulating)
                op["phase"] = 0
                op["sampled"] = False
                op["sampled_h0"] = False
                op["phase_done"] = False
                op["drove"] = False
                op["bit_start_clk"] = cyc + 1
                if self.active is not None:
                    self._drive_bit_start(sim, cyc)
                return
            if self._stream_byte_done(sim, op, cyc, tick):
                return  # finished or aborted
        else:
            if op.get("bit_count", 0) >= n + 1:
                self._retire_shift(sim, cyc, tick)
                return
        # next bit (or TX stuff slot handled at next drive)
        op["phase"] = 0
        op["sampled"] = False
        op["sampled_h0"] = False
        op["phase_done"] = False
        op["drove"] = False
        op["bit_start_clk"] = cyc + 1
        if op["kind"] == "stream":
            self._stream_next_byte(sim, op)
        if self.active is not None:
            self._drive_bit_start(sim, cyc)

    def _retire_shift(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is not None and op.get("k") and not self.ckext and not self._is_i2c():
            self.k_drive = self.cpol  # CK returns to CPOL at last-h1 end
        self.active = None
        if self.pending is not None:
            self._maybe_activate(sim, cyc, tick)
            return
        if self.live:
            self.late = True
            self._set_cause(6)
            self.do_release()
            self.live = False
            if self.late_halt:
                self.do_fault(6)

    # -- STREAM -------------------------------------------------------------------
    def _stream_next_byte(self, sim, op: dict) -> None:
        if op["o"]:
            op["cur_tx"] = self._read_byte(op["tx_ptr"] + op.get("tx_done", 0))
            op["txv"] = op["cur_tx"]
            op["osr"] = op["cur_tx"]
            op["tx_done"] = op.get("tx_done", 0) + 1

    def _stream_byte_done(self, sim, op: dict, cyc: int, tick: bool) -> bool:
        """Returns True if the stream finished (retired) or aborted."""
        bi = op.get("byte_idx", 0) + 1
        op["byte_idx"] = bi
        # RX bytes were written to SRAM eagerly at publish; just count the
        # byte here (rx_done was already bumped by _publish_byte)
        if bi >= op["L"]:
            self._stream_finish(sim, op, cyc, aborted=False, tick=tick)
            return True
        return False

    def _stream_finish(self, sim, op: dict, cyc: int, aborted: bool, tick: bool = False) -> None:
        if op.get("aborted_done"):
            return
        op["aborted_done"] = True
        if op["o"]:
            self.bp0 = (op["tx_ptr"] + op.get("tx_done", 0)) & 0x7FF
        if op["i"]:
            self.bp1 = (op["rx_ptr"] + op.get("rx_done", 0)) & 0x7FF
        self.scnt = (op["L"] - op.get("byte_idx", 0)) & 0xFFF
        self.bits_done = self.isr_n & 0xF
        self.stream_frozen = False
        self.active = None
        self.isr_n = 0
        if self.pending is not None:
            self._maybe_activate(sim, cyc, tick)
            return
        if self.live and not aborted:
            # normal end with nothing queued -> LATE (same as SHIFT)
            self.late = True
            self._set_cause(6)
            self.do_release()
            self.live = False

    # -- KQUAL qualified levels (I2C) --------------------------------------------------
    def qual_step(self, sim) -> None:
        kq = self.kqual
        raw_scl = (sim.pins_f >> self.ck_pin) & 1
        raw_sda = (sim.pins_f >> self.in_pin) & 1
        if kq == 0:
            self.qual_lvl = [raw_scl, raw_sda]
            self.qual_cnt = [0, 0]
            return
        for i, raw in ((0, raw_scl), (1, raw_sda)):
            if raw == self.qual_lvl[i]:
                self.qual_cnt[i] = 0
            else:
                self.qual_cnt[i] += 1
                if self.qual_cnt[i] >= kq:
                    self.qual_lvl[i] = raw
                    self.qual_cnt[i] = 0

    def _qual_scl(self, sim) -> int:
        return self.qual_lvl[0]

    def _qual_sda(self, sim) -> int:
        return self.qual_lvl[1]

    # -- K-I2C master machine -------------------------------------------------------------
    def _i2c_bit_start(self, sim, cyc: int) -> None:
        op = self.active
        op["sampled"] = False
        if op.get("listen"):
            pass
        elif op["o"] and not self.txinh:
            b = self._tx_bit(op)
            op["tx_bit"] = b
            op["drove"] = True
            if op["c"] and not op["crc_in"] and op["src"] != 1:
                self.crc_fold(b)
            if op.get("s"):
                self._update_rl_tx(b)
                if self._rl_hit():
                    op["stuff_owed"] = True
            self._drive_data_pad(sim, cyc, b & 1)  # OD: 0 pulls, 1 releases
            if not op["i"]:
                self.lb = b & 1
        else:
            # O=0 listen: POUT is left untouched (firmware must explicitly
            # release SDA with SET.Z before a listen op if TX ended in 0)
            op["drove"] = False
        op["i2c_state"] = "h0"
        op["i2c_ticks"] = 0
        op["i2c_seen_low"] = False
        self.k_drive = 0  # pull SCL low
        self.ck_prev = self._qual_scl(sim)

    def _i2c_advance(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        if op.get("bit_start_clk") is None:
            op["bit_start_clk"] = cyc
        qs = self._qual_scl(sim)
        prev = self.ck_prev
        rose = qs == 1 and prev == 0
        fell = qs == 0 and prev == 1
        self.ck_prev = qs  # single exit point for edge memory (no re-trigger)
        if op["i2c_state"] == "h0":
            # h0: SCL pulled low; timer starts when qualified SCL==0 witnessed
            if qs == 0:
                if not op.get("i2c_seen_low"):
                    op["i2c_seen_low"] = True
                    op["i2c_ticks"] = op["delay"] + 1
                elif tick:
                    op["i2c_ticks"] -= 1
                    if op["i2c_ticks"] <= 0:
                        op["i2c_state"] = "h1"
                        self.k_drive = None  # release SCL
            self.wd += 1
            self._wdt_check(sim)
            return
        # h1: SCL released; high timer starts at the qualified rise
        # (clock stretching extends the low phase; witness the rise)
        if op.get("sampled"):
            # post-sample hold: conclude on expiry (lets CPU queue next op)
            if cyc >= op.get("hold_until", cyc):
                self._i2c_conclude(sim, cyc, tick)
            else:
                self.wd += 1
                self._wdt_check(sim)
            return
        if fell:
            # early external fall ends h1 now (clock synchronization);
            # the sample is the last stable high-phase value
            self._i2c_sample(sim, cyc, self._qual_sda(sim), early=True, tick=tick)
            return
        if rose and not op.get("i2c_rise_seen"):
            op["i2c_rise_seen"] = True
            op["i2c_ticks"] = op["sp"]
        if op.get("i2c_rise_seen"):
            if tick:
                op["i2c_ticks"] -= 1
                if op["i2c_ticks"] <= 0:
                    self._i2c_sample(sim, cyc, self._qual_sda(sim), early=False, tick=tick)
                    return
        self.wd += 1
        self._wdt_check(sim)

    def _i2c_sample(self, sim, cyc: int, smp: int, early: bool, tick: bool) -> None:
        op = self.active
        # NOTE: k_drive is left as-is here (released during h1). The next
        # h0 pulls via _i2c_bit_start; a retiring op leaves the bus high
        # for Sr/STOP/END. The h0 fall is what the peer counts on.
        bit = smp & 1
        self._phase_correct(sim, cyc)
        self._commit_bit(sim, cyc, bit)
        if self.active is None:
            return
        if early:
            self.lb = bit & 1
        if op.get("bit_count", 0) >= op["n"]:
            # last bit: hold h1 high so the just-unblocked CPU can queue the
            # next op before conclude/retire (conclude on expiry, not sample)
            op["sampled"] = True
            op["hold_until"] = cyc + 4 * (self._eff_div(sim) + 1)
        else:
            self._i2c_conclude(sim, cyc, tick)

    def _i2c_conclude(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        if getattr(self, "spec_se0", False) and self.spec is not None:
            self.spec = None
            self.spec_se0 = False
            self.abort_active(2, True)
            return
        self._flush_spec(sim, cyc)
        if self.active is None:
            return
        op = self.active
        if op.get("stuff_skipped"):
            op["stuff_skipped"] = False
            op["phase_done"] = False
            op["drove"] = False
            op["sampled"] = False
            op["bit_start_clk"] = cyc + 1
            op["i2c_rise_seen"] = False
            if op["kind"] == "stream":
                self._stream_next_byte(sim, op)
            if self.active is not None:
                self._i2c_bit_start(sim, cyc)
            return
        op["bit_count"] = op.get("bit_count", 0) + 1
        # bytes publish eagerly at commit; here only count/retire
        if op["kind"] == "stream":
            if self._stream_byte_done(sim, op, cyc, tick):
                return
        else:
            if op.get("bit_count", 0) >= op["n"] + 1:
                self.active = None
                self._maybe_activate(sim, cyc, tick)
                if self.active is None and self.pending is None and self.live:
                    # async end coincides with publish; CPU unblocks next clk
                    self._late_defer = cyc + 8
                return
        if op["kind"] == "stream":
            self._stream_next_byte(sim, op)
        if self.active is not None:
            self._i2c_bit_start(sim, cyc)

    # -- CKEXT slave machine ----------------------------------------------------------------
    def _ckext_edges(self) -> tuple[int, int]:
        # (sampling edge kind, end edge kind) as levels: 1=rise 0=fall
        leading_is_rise = (self.cpol == 0)
        if self.cpha == 0:
            samp = 1 if leading_is_rise else 0
        else:
            samp = 0 if leading_is_rise else 1
        return samp, 1 - samp

    def _ckext_advance(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        cur = (sim.wire >> self.ck_pin) & 1  # timed synchronous interface
        samp_e, end_e = self._ckext_edges()
        prev = self.ck_prev
        rose = cur == 1 and prev == 0
        fell = cur == 0 and prev == 1
        self.ck_prev = cur
        state = op.get("ck_state", "wait_samp")
        if state == "wait_samp":
            hit = (rose and samp_e == 1) or (fell and samp_e == 0)
            if hit:
                op["cap_at"] = cyc + self.iskew + 1
                op["ck_state"] = "wait_cap"
            else:
                self.wd += 1
                self._wdt_check(sim)
        elif state == "wait_cap":
            if cyc >= op["cap_at"]:
                raw = (sim.wire >> self.in_pin) & 1
                bit = self._decode_bit(sim, raw)
                self._commit_bit(sim, cyc, bit)
                if self.active is None:
                    return
                if op.get("bit_count", 0) >= op["n"]:
                    op["hold_until"] = cyc + 8  # last bit: CPU grace
                op["ck_state"] = "wait_end"
            self.wd += 1
            self._wdt_check(sim)
        elif state == "wait_end":
            hit = (rose and end_e == 1) or (fell and end_e == 0)
            if hit:
                if op.get("bit_count", 0) >= op["n"] and cyc < op.get("hold_until", cyc):
                    self.wd += 1
                    self._wdt_check(sim)
                    return
                self._ckext_conclude(sim, cyc, tick)
                return
            self.wd += 1
            self._wdt_check(sim)

    def _ckext_conclude(self, sim, cyc: int, tick: bool) -> None:
        op = self.active
        if op is None:
            return
        self._flush_spec(sim, cyc)
        if self.active is None:
            return
        op = self.active
        if op.get("stuff_skipped"):
            op["stuff_skipped"] = False
            op["phase_done"] = False
            op["drove"] = False
            op["bit_start_clk"] = cyc + 1
            op["ck_state"] = "wait_samp"
            if op["kind"] == "stream":
                self._stream_next_byte(sim, op)
            if self.active is not None:
                self._drive_bit_start(sim, cyc)
            return
        op["bit_count"] = op.get("bit_count", 0) + 1
        # bytes publish eagerly at commit; here only count/retire
        if op["kind"] == "stream":
            if self._stream_byte_done(sim, op, cyc, tick):
                return
        else:
            if op.get("bit_count", 0) >= op["n"] + 1:
                self.active = None
                self._maybe_activate(sim, cyc, tick)
                if self.active is None and self.pending is None and self.live:
                    # async end coincides with publish; CPU unblocks next clk
                    self._late_defer = cyc + 8
                return
        op["phase_done"] = False
        op["drove"] = False
        op["bit_start_clk"] = cyc + 1
        op["ck_state"] = "wait_samp"
        if op["kind"] == "stream":
            self._stream_next_byte(sim, op)
        if self.active is not None:
            self._drive_bit_start(sim, cyc)


# ---------------------------------------------------------------------------
# Top-level simulator: 4 cores + shared pads + mailbox + LA + host
# ---------------------------------------------------------------------------

class Sim:
    def __init__(self, trace: bool = False) -> None:
        self.mb = Mailbox()
        self.cores = [Core(i, self.mb) for i in range(NCORES)]
        self.own: list = [(0, 0)] * 8  # (mode, core); shared mode core=-1
        for c in self.cores:
            c._own = self.own
        self.ext: list = [None] * 8  # None=float/pullup, else 0/1
        self.wire = 0xFF
        self._prev_wire = 0xFF
        self.pins_f = 0xFF
        self._sync0 = 0xFF
        self._sync1 = 0xFF
        self._syncp = 0xFF
        self.pins_trans = [0] * 8
        self.ena = 1
        self.cycle = 0
        self.trace = trace
        self.log: list[str] = []
        self.history: list[int] = []
        # LA
        self.la_cfg = [0, 0, 0]
        self.la_mem = [0] * 512
        self.la_wr = 0
        self.la_trig_ptr = 0
        self.la_running = False
        self.la_triggered = False
        self.la_trig_seen = False
        self.la_post = 0
        self.la_wrapped = False
        self.la_ovf = False
        self.la_lost = 0
        self.la_q: list[int] = []
        self.la_last = None
        self.la_last_change_clk = 0
        self.la_mark_prev = 0

    # -- pads ------------------------------------------------------------------
    def _compute_wire(self) -> int:
        pull = 0
        pp: dict[int, int] = {}
        if self.ena:
            for c in self.cores:
                if not (c.armed and c.runorhold):
                    continue
                for p in range(8):
                    mode, owner = self.own[p]
                    poe = (c.poe >> p) & 1
                    pout = (c.pout >> p) & 1
                    if mode == 1 and owner == c.idx and poe:
                        pp[p] = pout
                    elif mode == 2 and owner == c.idx and poe and not pout:
                        pull |= 1 << p
                    elif mode == 3 and poe and not pout:
                        pull |= 1 << p
                if c.k_drive is not None:
                    p = c.ck_pin
                    mode, owner = self.own[p]
                    owned = (mode == 1 and owner == c.idx) or \
                        (mode == 2 and owner == c.idx) or mode == 3
                    if owned:
                        if mode in (2, 3):
                            if c.k_drive == 0:
                                pull |= 1 << p
                        else:
                            pp[p] = c.k_drive & 1
        wire = 0
        for p in range(8):
            if (pull >> p) & 1:
                bit = 0
            elif p in pp:
                bit = pp[p]
            elif self.ext[p] is not None:
                bit = self.ext[p] & 1
            else:
                bit = 1
            wire |= bit << p
        return wire & 0xFF

    def _filter_step(self) -> None:
        # shared 2-FF synchronizer + agree-of-2 filter (rejects 1-clk glitches)
        s0 = self.wire
        s1 = self._sync0
        self._sync0 = s0
        self._sync1 = s1
        new_f = self.pins_f
        for p in range(8):
            a = (s1 >> p) & 1
            b = (self._syncp >> p) & 1
            if a == b:
                if ((new_f >> p) & 1) != a:
                    new_f = (new_f & ~(1 << p)) | (a << p)
                    self.pins_trans[p] = self.cycle
        self._syncp = s1
        self.pins_f = new_f & 0xFF

    def set_ext(self, pin: int, val) -> None:
        self.ext[pin & 7] = None if val is None else (1 if val else 0)

    def wire_bit(self, p: int) -> int:
        return (self.wire >> (p & 7)) & 1

    def pads_byte(self) -> int:
        return self.wire & 0xFF

    # -- host --------------------------------------------------------------------
    def load_image(self, core: int, img512) -> None:
        if len(img512) != 512:
            raise SimError(f"image {len(img512)} words != 512")
        self.cores[core].sram = [(w & 0xFFFFFFFF) for w in img512]

    def wcfg(self, core: int, idx: int, val: int) -> bool:
        c = self.cores[core]
        if c.armed or c.walking:
            c.err = True
            return False
        if not 0 <= idx <= 5:
            c.err = True
            return False
        cand = dict(enumerate(c.cfg))
        cand[idx] = val & 0xFFFFFFFF
        full = {**{i: 0 for i in range(6)}, **cand}
        try:
            validate_cfg(full, context="wcfg")
        except Exception:
            c.err = True
            return False
        if idx == 1:  # TICKEXT legality at config time
            tsrc = (val >> 24) & 3
            text = (val >> 26) & 1
            if text and (tsrc >= NCORES or tsrc == core or self.cores[tsrc].tickext):
                c.err = True
                return False
        if idx == 5 and not 1 <= (val & 0xFF) <= 128:
            c.err = True
            return False
        c.cfg[idx] = val & 0xFFFFFFFF
        return True

    def host_wr(self, core: int, waddr: int, val: int) -> bool:
        c = self.cores[core]
        waddr &= 0x1FF
        if waddr < c.code_top and (c.armed or c.walking):
            c.err = True
            return False
        if c.rmw_lock:
            c.host_pending.append((waddr, val & 0xFFFFFFFF))
        else:
            c.sram[waddr] = val & 0xFFFFFFFF
        return True

    def host_rd(self, core: int, waddr: int) -> int:
        return self.cores[core].sram[waddr & 0x1FF] & 0xFFFFFFFF

    def arm(self, core: int, crc: int) -> bool:
        c = self.cores[core]
        if c.armed or c.walking:
            c.err = True
            return False
        c.walking = True
        code32 = c.sram[:c.code_top if c.code_top else 1]
        got = arm_crc16(code32, [c.cfg[i] for i in range(6)])
        c.walking = False
        if got != (crc & 0xFFFF):
            c.err = True
            return False
        c.armed = True
        return True

    def _do_run(self, core: int, entry: int) -> None:
        c = self.cores[core]
        c.gen = (c.gen + 1) & 3
        c.pc = entry & 0xFF
        c.entry = entry & 0xFF
        c.pre = c.div
        c.live = False
        c.active = None
        c.pending = None
        c.spec = None
        c.spec_rollback = False
        c.spec_se0 = False
        c.rxv = 0
        c.isr_n = 0
        c.isr = 0
        c.rl = 0
        c.rl_last = 0
        c.nrzi = c.nrzi_init
        c.lfsr = 0
        c.crcck = 0
        c.cause = 0
        c.bits_done = 0
        c.fault = False
        c.late = False
        c.xfault = False
        c.wdt_to = False
        c.arb_lost = False
        c.txinh = False
        c.ovr = False
        c.desel = False
        c.irq = False
        c.err = False
        c.mon_sticky = [False, False]
        c.mon_state = [0, 0]
        c.mon_cnt = [0, 0]
        c._mon_cand = [False, False]
        c._mon_fired = [False, False]
        c._phase_request = None
        c.minclock_slack = 0xFF
        c._accept_clk = None
        c.cycle = 0
        c.wd = 0
        c.busy = 0
        c.rmw_lock = 0
        c.rd_pending = False
        c.host_pending = []
        c.edge_armed = False
        c.edge_hit = False
        c.halt_req = False
        c.run_at = None
        c.held = False
        c.halted = False
        c.run = True
        self.mb.flush_core(core)

    def run(self, core: int, entry: int = 0) -> bool:
        c = self.cores[core]
        if not c.armed or c.runorhold or not c.quiescent():
            c.err = True
            return False
        if not entry < 2 * c.code_top:
            c.err = True
            return False
        self._do_run(core, entry)
        return True

    def runm(self, mask: int) -> bool:
        ids = [i for i in range(NCORES) if (mask >> i) & 1]
        for i in ids:
            c = self.cores[i]
            if not c.armed or c.runorhold or not c.quiescent():
                c.err = True
                return False
            if not c.entry < 2 * c.code_top:
                c.err = True
                return False
        for i in ids:
            self._do_run(i, self.cores[i].entry)
        return True

    def run_at(self, core: int, pc: int) -> bool:
        c = self.cores[core]
        if not pc < 2 * c.code_top:
            c.err = True
            return False
        c.entry = pc & 0xFF
        if not c.run:
            return self.run(core, pc)
        c.run_at = pc & 0xFF
        return True

    def setentry(self, core: int, pc: int) -> bool:
        c = self.cores[core]
        if not pc < 2 * c.code_top:
            c.err = True
            return False
        c.entry = pc & 0xFF
        return True

    def stop(self, core: int) -> None:
        if core == 4:
            self.la_running = False
            return
        c = self.cores[core]
        c.do_stop()
        self.mb.flush_core(core)

    def disarm(self, core: int) -> None:
        c = self.cores[core]
        c.do_stop()
        self.mb.flush_core(core)
        c.armed = False
        c.walking = False

    def halt(self, core: int) -> None:
        self.cores[core].halted = True

    def resume(self, core: int) -> None:
        c = self.cores[core]
        c.halted = False
        c._step_once = False

    def step_once(self, core: int) -> None:
        c = self.cores[core]
        c._step_once = True

    def door(self, core: int) -> None:
        self.cores[core].hflag = True

    def hsend(self, core: int, v: int) -> bool:
        c = self.cores[core]
        if c.mb.hin[core]:
            c.err = True
            return False
        c.mb.hin[core].append(v & 0xFF)
        return True

    def do_clr(self, core: int) -> None:
        c = self.cores[core]
        c.err = False
        c.fault = False
        c.irq = False
        c.late = False
        c.xfault = False
        c.wdt_to = False
        c.arb_lost = False
        c.txinh = False
        c.ovr = False
        c.desel = False
        c.cause = 0

    def stat(self, core: int) -> int:
        c = self.cores[core]
        v = ((c.mb.mbox[core] & 0xFF) << 24) | ((c.pc & 0xFF) << 16) | \
            ((c.mb.mbv[core] & 1) << 15) | ((c.desel & 1) << 14) | \
            ((c.gen & 3) << 12) | ((c.walking & 1) << 11) | \
            ((c.live & 1) << 10) | ((c.ovr & 1) << 9) | \
            ((c.arb_lost & 1) << 8) | ((c.wdt_to & 1) << 7) | \
            ((c.xfault & 1) << 6) | ((c.late & 1) << 5) | \
            ((c.irq & 1) << 4) | ((c.err & 1) << 3) | \
            ((c.fault & 1) << 2) | ((c.run & 1) << 1) | (c.armed & 1)
        c.mb.mbv[core] = 0  # consume
        return v & 0xFFFFFFFF

    def rcfg(self, core: int, idx: int) -> int:
        c = self.cores[core]
        if idx <= 5:
            return c.cfg[idx] & 0xFFFFFFFF
        if idx == 7:
            return ((c.minclock_slack & 0xFF) << 24) | ((c.bestat() & 0xFF) << 16) | \
                ((c.x & 0xFF) << 8) | (c.y & 0xFF)
        if idx == 8:
            return c.lfsr
        if idx == 9:
            return c.poly
        if idx == 10:
            return c.seed
        if idx == 11:
            return c.res
        if idx == 12:
            return (((c.bp1 & 0x7FF) << 21) | ((c.bp0 & 0x7FF) << 10) |
                    ((c.ph & 7) << 7) | ((c.rxv & 1) << 6) | ((c.z & 1) << 5) |
                    ((c.mok & 1) << 4) | ((c.lb & 1) << 3) |
                    ((c.txinh & 1) << 2) | ((c.hflag & 1) << 1)) & 0xFFFFFFFF
        if idx == 13:
            return c.cycle & 0xFFFFFFFF
        if idx == 14:
            return ((c.sr & 0xFF) << 24) | ((c.rxb & 0xFF) << 16) | \
                ((c.poe & 0xFF) << 8) | (c.pout & 0xFF)
        if idx == 15:
            return (((c.scnt & 0xFFF) << 20) | ((c.msgsel & 0x3F) << 14) |
                    ((c.mark & 3) << 12) | ((1 if c.prefix_valid else 0) << 11)) & 0xFFFFFFFF
        return 0

    def set_own(self, pad: int, mode: int, core: int) -> bool:
        pad &= 7
        old_mode, old_core = self.own[pad]
        if mode == 3:
            involved = list(range(NCORES))
        elif old_mode == 3:
            involved = list(range(NCORES))
        else:
            involved = [old_core, core]
        for i in set(involved):
            if 0 <= i < NCORES and self.cores[i].runorhold:
                return False
        for i in range(NCORES):
            c = self.cores[i]
            c.poe &= ~(1 << pad)
            c.pout |= (1 << pad)
        self.own[pad] = (mode & 3, core & 3 if mode != 3 else -1)
        return True

    def set_ena(self, v: int) -> None:
        v = 1 if v else 0
        if self.ena == 1 and v == 0:
            for c in self.cores:
                c.do_stop()
                c.desel = True
                self.mb.flush_core(c.idx)
            self.la_running = False
        self.ena = v

    # -- stepping ------------------------------------------------------------------
    def step(self) -> None:
        self.mb.snap()
        self.wire = self._compute_wire()
        self._filter_step()
        for c in self.cores:
            c.qual_step(self)
        ticks = [c.be_tick_now(self) for c in self.cores]
        for i, c in enumerate(self.cores):
            if c.halted and not getattr(c, "_step_once", False):
                continue
            c.cpu_step(self, self.cycle)
            c._step_once = False
        for i, c in enumerate(self.cores):
            c.mon_step(self.pins_f, self.cycle)
        for i, c in enumerate(self.cores):
            if c.halted:
                # BE finishes active+pending (may LATE); pins keep intent
                pass
            c.be_step(self, self.cycle, ticks[i])
            if c.run:
                c.cycle += 1
        self._la_step()
        self.history.append(self.wire)
        if self.trace:
            self.log.append(
                f"cyc={self.cycle} wire={self.wire:02X} pins_f={self.pins_f:02X} "
                + " ".join(f"c{i}:pc={c.pc:02X}run={int(c.run)}"
                            for i, c in enumerate(self.cores)))
        self.cycle += 1

    def run_clks(self, n: int, hook=None) -> list[int]:
        for _ in range(n):
            if hook is not None:
                hook(self.cycle)
            if all(not c.run for c in self.cores):
                # still step for LA / wire settle
                pass
            self.step()
            if all(not c.run for c in self.cores) and not self.la_running:
                # run a few more clks for wire settle then stop early
                extra = 0
                while extra < 5:
                    self.step()
                    extra += 1
                break
        return self.history

    # -- logic analyser ---------------------------------------------------------------
    def la_wcfg(self, idx: int, val: int) -> bool:
        if idx == 0:
            if (val >> 2) & 0x3FFFFFFF or (val & 3) == 3 or ((val >> 31) & 1):
                return False
            if (val & 3) == 1 and ((val >> 2) & 0x3FFF) < 1:
                return False
        elif idx == 2:
            if (val >> 9):
                return False
        self.la_cfg[idx] = val & 0xFFFFFFFF
        return True

    def la_run(self) -> None:
        self.la_wr = 0
        self.la_trig_ptr = 0
        self.la_triggered = False
        self.la_trig_seen = False
        self.la_post = 0
        self.la_wrapped = False
        self.la_ovf = False
        self.la_lost = 0
        self.la_q = []
        self.la_last = None
        self.la_running = True
        self.la_mark_prev = 0

    def la_stop(self) -> None:
        self.la_running = False

    def _la_sample(self) -> int:
        live = 0
        for i, c in enumerate(self.cores):
            live |= (1 if c.live else 0) << (8 + i)
        mksrc = (self.la_cfg[0] >> 20) & 3
        mark = self.cores[mksrc].mark & 3 if mksrc < NCORES else 0
        return ((self._sync1 & 0xFF) | live | (mark << 12)) & 0x3FFF

    def _la_fire_trigger(self, sample: int) -> bool:
        trig = (self.la_cfg[0] >> 18) & 3
        if trig == 0:
            return True
        if trig == 1:
            tm = self.la_cfg[1] & 0xFFFF
            tv = (self.la_cfg[1] >> 16) & 0xFFFF
            return (sample & tm) == (tv & tm)
        if trig == 2:
            return any(c.fault or c.irq for c in self.cores)
        mksrc = (self.la_cfg[0] >> 20) & 3
        cur = self.cores[mksrc].mark & 3 if mksrc < NCORES else 0
        return cur != self.la_mark_prev

    def _la_push(self, word: int, is_trigger: bool) -> None:
        if len(self.la_q) >= 5 and not is_trigger:
            self.la_lost = min(self.la_lost + 1, 255)
            self.la_ovf = True
            return
        self.la_q.append(word)

    def _la_step(self) -> None:
        if not self.la_running:
            return
        mode = self.la_cfg[0] & 3
        ladiv = (self.la_cfg[0] >> 2) & 0x3FFF
        if self.la_q:
            w = self.la_q.pop(0)
            self.la_mem[self.la_wr] = w & 0xFFFF
            if self.la_triggered and (w & 0x8000) == 0:
                self.la_trig_ptr = self.la_wr
            self.la_wr = (self.la_wr + 1) & 0x1FF
            if self.la_wr == 0:
                self.la_wrapped = True
            if self.la_triggered:
                post = self.la_cfg[2] & 0x1FF
                if self.la_post >= post:
                    self.la_running = False
                    return
                if (w & 0x8000) == 0:
                    self.la_post += 1
            return
        sample = self._la_sample()
        if mode == 1:  # periodic
            if self.cycle % (ladiv + 1) == 0:
                if not self.la_triggered and self._la_fire_trigger(sample):
                    self.la_triggered = True
                self._la_push(sample, self.la_triggered and not self.la_trig_seen)
                if self.la_triggered:
                    self.la_trig_seen = True
        elif mode == 2:  # change
            if self.la_last is None or sample != self.la_last:
                delta = self.cycle - self.la_last_change_clk
                self.la_last_change_clk = self.cycle
                self.la_last = sample
                if delta >= 32767:
                    self._la_push(0xFFFF, False)
                    delta = 0
                trig = (not self.la_triggered) and self._la_fire_trigger(sample)
                if trig:
                    self.la_triggered = True
                self._la_push((delta & 0x7FFF) | 0x8000, trig)
                self._la_push(sample, trig)
                if trig:
                    self.la_trig_seen = True
        _mksrc = (self.la_cfg[0] >> 20) & 3
        self.la_mark_prev = self.cores[_mksrc].mark & 3 if _mksrc < NCORES else 0

    def la_status(self) -> int:
        return (((1 if self.la_ovf else 0) << 21) | ((1 if self.la_wrapped else 0) << 20) |
                ((1 if self.la_triggered else 0) << 19) | ((1 if self.la_running else 0) << 18) |
                ((self.la_trig_ptr & 0x1FF) << 9) | (self.la_wr & 0x1FF)) & 0xFFFFFFFF

    def la_read(self, addr: int) -> int:
        return self.la_mem[addr & 0x1FF] & 0xFFFF


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="PE-256 v2 reference simulator")
    ap.add_argument("image", help=".hex 512-word SRAM image (from asm_v2.py)")
    ap.add_argument("--core", type=int, default=0)
    ap.add_argument("--cycles", type=int, default=100000)
    ap.add_argument("--trace", action="store_true")
    args = ap.parse_args(argv)
    try:
        from asm_v2 import read_hex as _rh  # type: ignore
    except ImportError:
        from pe256.sw.asm_v2 import read_hex as _rh  # type: ignore
    try:
        img = _rh(args.image)
        sim = Sim(trace=args.trace)
        sim.load_image(args.core, img)
        sim.run_clks(args.cycles)
    except SimError as e:
        print(f"sim_v2: error: {e}", file=sys.stderr)
        return 1
    c = sim.cores[args.core]
    print(f"sim_v2: ran {sim.cycle} clks, core{args.core} pc=0x{c.pc:02X} "
          f"run={int(c.run)} halted={int(c.halted)} cause={c.cause}")
    if args.trace:
        for ln in sim.log[:50]:
            print("  " + ln)
    return 0


if __name__ == "__main__":
    sys.exit(main())
