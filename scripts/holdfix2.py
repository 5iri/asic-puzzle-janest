#!/usr/bin/env python3
"""Path-based hold fix for a FastASIC cell netlist.

usage: holdfix2.py in.v out.v [--cell sg13cmos5l_dlygate4sd3_1] [--lsta PATH] [--lib LIB ...]

The SRAM macro needs ~855 ps hold at the slow corner. Instead of delaying the SRAM pin
itself (which also delays the long setup paths into it), this inserts the delay cell on
the first gate input of each violating hold path, right after the launching flop. That
branch is the short one, so setup paths through the rest of the cone are untouched.
It repeats lsta until there are no hold violations (or no progress).
Runs lsta at the corner whose libraries are given (default: slow stdcell + 1P_256x32 SRAM).
"""
import os, re, subprocess, sys

HOME = os.path.expanduser("~")
PDK = os.environ.get("PDK_ROOT", HOME + "/ttsetup/pdk")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
DEF_LIBS = [PDK + "/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_slow_1p08V_125C.lib",
            PDK + "/ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/lib/RM_IHPSG13_1P_512x32_c2_bm_bist_slow_1p08V_125C.lib",
            PDK + "/ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/lib/RM_IHPSG13_1P_512x16_c2_bm_bist_slow_1p08V_125C.lib"]


def main():
    a = sys.argv[1:]
    if len(a) < 2:
        print(__doc__); sys.exit(2)
    src, dst = a[0], a[1]
    cell, lsta, libs = "sg13cmos5l_dlygate4sd3_1", ROOT + "/FastASIC/lsta", []
    i = 2
    while i < len(a):
        if a[i] == "--cell": cell = a[i + 1]; i += 2
        elif a[i] == "--lsta": lsta = a[i + 1]; i += 2
        elif a[i] == "--lib": libs.append(a[i + 1]); i += 2
        else: print("unknown arg", a[i]); sys.exit(2)
    libs = libs or DEF_LIBS
    libargs = sum((["-lib", l] for l in libs), [])
    net = open(src).read()
    n_ins, k = 0, 0
    for rnd in range(8):
        open(dst, "w").write(net)
        rep = subprocess.run([lsta] + libargs + ["-paths", "400", dst], capture_output=True, text=True).stdout
        viol = re.search(r"^\s*hold\s+(\S+)\s+(\S+)\s+\d+\s+(\d+)", rep, re.M)
        nviol = int(viol.group(3)) if viol else -1
        print("round %d: hold violations %d (WNS %s ps)" % (rnd, nviol, viol.group(1) if viol else "?"))
        if nviol == 0:
            break
        targets = []
        for blk in rep.split("Startpoint:")[1:]:
            if "Path type:  min (hold)" not in blk or "(VIOLATED)" not in blk:
                continue
            pins = re.findall(r"^\s+[0-9.]+\s+[0-9.]+\s+[0-9.]+\s+[v^]\s+(\S+)/(\S+) \((\S+)\)$", blk, re.M)
            # pins[0] = launch CLK, pins[1] = launch Q, pins[2] = first gate input
            if len(pins) >= 3 and not pins[2][2].startswith("RM_IHPSG13"):
                targets.append((pins[2][0], pins[2][1]))
            elif len(pins) >= 3:   # flop drives the macro pin directly: delay at the macro pin
                targets.append((pins[2][0], pins[2][1]))
        targets = list(dict.fromkeys(targets))
        if not targets:
            break
        cells = []
        for inst, pin in targets:
            m = re.search(r"\n(\s*\S+\s+%s\s*\()(.*?)(\n\s*\);)" % re.escape(inst), net, re.S)
            if not m:
                continue
            body = m.group(2)
            base = re.sub(r"\[\d+\]$", "", pin)
            idx = re.search(r"\[(\d+)\]$", pin)
            pm = re.search(r"\.%s\((\{[^}]*\}|[^()]*)\)" % re.escape(base), body)
            if not pm:
                continue
            val = pm.group(1).strip()
            k += 1
            w = "_hfx%d_" % k
            if idx is not None and val.startswith("{"):
                parts = [p.strip() for p in val[1:-1].split(",")]
                # Verilog concatenation lists MSB first; find the pin width from the list length
                pos = len(parts) - 1 - int(idx.group(1))
                drv = parts[pos]; parts[pos] = w
                newv = "{" + ", ".join(parts) + "}"
            else:
                drv, newv = val, w
            if drv.startswith("1'b"):
                continue
            body2 = body[:pm.start(1)] + newv + body[pm.end(1):]
            net = net[:m.start(2)] + body2 + net[m.end(2):]
            cells.append("  wire %s;\n  %s hfx_%d (.A(%s), .X(%s));\n" % (w, cell, k, drv, w))
            n_ins += 1
        endm = net.rindex("endmodule")
        net = net[:endm] + "".join(cells) + net[endm:]
    open(dst, "w").write(net)
    print("inserted %d %s" % (n_ins, cell))


if __name__ == "__main__":
    main()
