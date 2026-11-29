#!/usr/bin/env python3
"""build the pe256 v2 isa reference pdf straight from isa_v2.json.

  python3 spec/build_isa_pdf.py   ->  spec/PE256_v2_ISA.html + spec/PE256_v2_ISA.pdf

every table in the pdf comes from the json, so the doc cant drift from the spec.
only the little intros and one-liners are hand written.
"""
from __future__ import annotations

import html
import json
import re
import subprocess
from pathlib import Path

SPEC = Path(__file__).resolve().parent
ROOT = SPEC.parent
ISA = json.loads((SPEC / "isa_v2.json").read_text())
UART = (ROOT / "progs" / "uart_tx.asm").read_text().strip()
GDS = ROOT / "docs" / "gds-full.png"
OUT_HTML = SPEC / "PE256_v2_ISA.html"
OUT_PDF = SPEC / "PE256_v2_ISA.pdf"
HELIUM = Path("/Applications/Helium.app/Contents/MacOS/Helium")

SECTION_REFS = "|".join(k for k in ISA if isinstance(ISA[k], dict))


def esc(s) -> str:
    return html.escape(str(s), quote=False)


def fmt(s) -> str:
    """escape + light mono styling for hex, CFGn.FIELD and json section refs."""
    t = esc(s)
    t = re.sub(r"\b(0x[0-9A-Fa-f]+)\b", r"<code>\1</code>", t)
    t = re.sub(r"\b((?:CFG[0-5]|LACFG[0-2]|MON[01]|BESTAT)\.[A-Z_]+)\b", r"<code>\1</code>", t)
    t = re.sub(rf"\b((?:{SECTION_REFS})\.[a-z_]+)\b", r"<code>\1</code>", t)
    t = t.replace("-&gt;", "→").replace("&lt;=", "←").replace("&gt;=", "≥").replace("!=", "≠")
    return t


def bits(b: str) -> tuple[int, int]:
    if ":" in b:
        hi, lo = b.split(":")
        return int(hi), int(lo)
    return int(b), int(b)


def kind_of(name: str) -> str:
    n = name.upper()
    if n == "OP":
        return "op"
    if n.startswith("RSV"):
        return "rsv"
    if "HOOK" in n:
        return "hook"
    return "f"


# ---------------------------------------------------------------- bitfield svg
def bitfield(width: int, fields: list[tuple[int, int, str]], op_value: int | None = None) -> str:
    W = 700
    pad = 2
    cw = (W - 2 * pad) / width
    tall = width == 32 and any(hi == lo and len(n) > 2 for hi, lo, n in fields)
    top, bh = 14, (54 if tall else 30)
    H = top + bh + 2
    out = [f'<svg class="bf" viewBox="0 0 {W} {H}" xmlns="http://www.w3.org/2000/svg">']
    for b in range(width):
        col = width - 1 - b
        x = pad + (col + 0.5) * cw
        if width <= 16 or b % 4 == 0 or b in (31, 15, 7):
            out.append(f'<text x="{x:.1f}" y="10" class="bn">{b}</text>')
    for hi, lo, name in sorted(fields, key=lambda f: -f[0]):
        col = width - 1 - hi
        x = pad + col * cw
        w = (hi - lo + 1) * cw
        k = kind_of(name)
        label = name
        if k == "op" and op_value is not None:
            label = format(op_value, f"0{hi - lo + 1}b")
        out.append(f'<rect x="{x:.1f}" y="{top}" width="{w:.1f}" height="{bh}" class="r-{k}"/>')
        fs = 11 if width <= 16 else 9.5
        cx, cy = x + w / 2, top + bh / 2
        if len(label) * fs * 0.62 < w - 4:
            out.append(f'<text x="{cx:.1f}" y="{cy + fs * 0.36:.1f}" class="t-{k}" font-size="{fs}">{esc(label)}</text>')
        else:
            fs2 = min(8.5, max(6, (bh - 6) / max(1, len(label)) * 1.6))
            out.append(
                f'<text transform="translate({cx + fs2 * 0.35:.1f},{cy:.1f}) rotate(-90)" '
                f'class="t-{k}" font-size="{fs2:.1f}">{esc(label)}</text>'
            )
    out.append("</svg>")
    return "".join(out)


def field_list(fields: dict) -> list[tuple[int, int, str]]:
    return [(*bits(v["bits"]), k) for k, v in fields.items()]


# json leaves these blank because the name says it all. short glosses so the table isnt empty.
FALLBACK = {
    "OUT_PIN": "pad the codec drives", "IN_PIN": "pad sampled for rx", "CK_PIN": "bit clock pad for K",
    "SIDE_PIN": "pad moved by PREFIX SIDE", "MSB_FIRST": "1 = msb first on the wire, 0 = lsb first",
    "CPOL": "idle level of CK", "CPHA": "which CK half samples (see bit_engine.k_clock)",
    "RL_ONES": "1 = count consecutive ones (usb), 0 = count equal bits (can)",
    "LADIV": "period for MODE 1, sample every LADIV+1 clks", "TRIG": "trigger source",
    "MKSRC": "core whose MARK[1:0] lands in the sample word", "MODE": "capture mode",
    "TMASK": "trigger compare mask on the sample word", "TVAL": "trigger compare value",
}


def enum_html(e: dict) -> str:
    rows = "".join(f"<tr><td class='ev'>{esc(k)}</td><td>{fmt(v)}</td></tr>" for k, v in e.items())
    return f"<table class='enum'>{rows}</table>"


def field_table(fields: dict) -> str:
    rows = []
    for name, f in sorted(fields.items(), key=lambda kv: -bits(kv[1]["bits"])[0]):
        desc = fmt(f.get("desc") or FALLBACK.get(name, ""))
        if "const" in f and name == "OP":
            desc += f" = <code>{f['const']}</code>"
        if "enum" in f:
            desc += enum_html(f["enum"])
        if not desc:
            desc = "<span class='muted'>see section notes</span>"
        cls = kind_of(name)
        rows.append(f"<tr class='k-{cls}'><td class='fb'>{esc(f['bits'])}</td><td class='fn'>{esc(name)}</td><td>{desc}</td></tr>")
    return f"<table class='fields'><thead><tr><th>bits</th><th>field</th><th>meaning</th></tr></thead><tbody>{''.join(rows)}</tbody></table>"


def dl(d: dict, keys=None) -> str:
    keys = keys or d.keys()
    items = []
    for k in keys:
        v = d[k]
        if isinstance(v, list):
            v = "<ol>" + "".join(f"<li>{fmt(x)}</li>" for x in v) + "</ol>"
        elif isinstance(v, dict):
            v = enum_html(v)
        else:
            v = fmt(v)
        items.append(f"<div class='di'><dt>{esc(k.replace('_', ' '))}</dt><dd>{v}</dd></div>")
    return f"<dl>{''.join(items)}</dl>"


def kv_table(d: dict, h1="index", h2="meaning") -> str:
    rows = "".join(f"<tr><td class='ev'>{esc(k)}</td><td>{fmt(v)}</td></tr>" for k, v in d.items())
    return f"<table class='enum wide'><thead><tr><th>{h1}</th><th>{h2}</th></tr></thead><tbody>{rows}</tbody></table>"


# ---------------------------------------------------------------- hand written bits (my voice)
OP_ONELINERS = {
    "JMP": "branch on one of 16 conditions, or jump through Y. also the loop counter (x--, y--).",
    "WAIT": "park until a pad, monitor, message or doorbell says go. can re-phase the bit clock on the edge.",
    "SHIFT": "the workhorse. 1 to 8 bits out and/or in, with codec, crc, stuffing and bit clock.",
    "SET": "set or clear POUT / POE bits on a timed slot, or a zero length group write (SET.Z).",
    "LDI": "load an 8 bit immediate into a destination register.",
    "MOV": "move between registers with a tiny alu: copy, not, xor, +1.",
    "LDST": "byte or word load/store through BP0/BP1 with signed offset and post increment.",
    "SYS": "everything else. end, drain, crc setup, stream, prefix, loadcfg, yield.",
}

INTRO = {
    "conv": "the ground rules. bit 0 is the lsb, ranges are msb:lsb, and anything marked reserved has to be zero or the chip yells at you (FAULT from the engine, ERR from the host).",
    "machine": "each core is a tiny cpu glued to a bit engine. the cpu does control flow in single clocks and never waits on the wire. the bit engine owns the wire timing and has a 1-deep pending slot, so firmware queues the next field and goes off to do other stuff while the current one is still on the line.",
    "mem": "every core has its own 512x32 sram. code sits at the bottom, data on top, the split is CODE_TOP. the sram is single port and only ever gets whole word writes, byte stores are read-modify-write under a port lock. thats what lets fastasic infer the real 1p macro.",
    "regs": "all the state one core carries. most of this is internal, the cpu only touches a handful of it directly through the dst/src maps. the rest shows up in host readback.",
    "fmt": "16 bit instructions, 2 per sram word. top 3 bits are the opcode, so 8 opcodes total. two classes: control ops run at clock rate, paced ops go into the bit engine slot and run on the tick grid.",
    "ops": "every opcode with its encoding. the green box is the opcode, grey is reserved (must be 0), amber is a reserved hook for later.",
    "prefix": "SYS PREFIX arms a one-shot set of modifiers that the next accepted paced op swallows. its how you get arbitration, bit checking and side pin wiggles without spending opcode space.",
    "cfg": "six 32 bit config registers per core, written by the host with WCFG while the core is disarmed. CFG0..4 can also be loaded from a crc covered code record with SYS LOADCFG. CFG5 is host only, on purpose.",
    "be": "the bit engine is the whole reason v2 exists. in v1 branches and loads stole clocks in the middle of a bit and the wire saw bubbles. now timing lives here and the cpu just feeds it.",
    "pins": "8 bidir pads, every one of them owned by exactly one thing at a time. you cant represent two push-pull drivers on one pad, so you cant short them. every core can still snoop every pad.",
    "mbox": "cores talk to each other and to the host through tiny byte fifos. nothing ever blocks, you just check MOK.",
    "wd": "safety nets. the watchdog bounds stalls, and quiescence is the rule that says when a core is actually stopped and safe to restart.",
    "la": "one shared 512x16 logic analyser watching all pads plus some internal state. periodic or on-change capture, triggers, post-trigger count. its basically a tiny saleae baked into the die.",
    "host": "the host talks to the chip over a 4 bit nibble port with a toggle handshake. set HD/HCMD, flip HSTB, wait for HACK to match. msb nibble first.",
    "timing": "real numbers for real protocols. clks_per_bit = (DIV+1) * (DELAY+1) * halves. sample point SP is in ticks from the start of the slot.",
    "proto": "how each protocol actually maps onto the engine. the programs in progs/ follow these.",
    "safety": "the things that must always be true, the hooks reserved for later, and the vectors the testbench has to hit.",
    "asm": "assembler syntax in one breath, plus the real uart tx program from progs/ so you can see it all used together.",
}

CLOCK_NOTE = (
    "single clk. 60 MHz signed off post-route at slow, typical and fast extracted corners "
    "(worst setup +1.620 ns, worst hold +0.043 ns, from rtl/signoff/README.md). the original 120 MHz goal "
    "is not closed post-route, so 120 MHz rows in this doc are architectural, not silicon promises."
)


# ---------------------------------------------------------------- sections
def sec(id_, num, title, intro_key, body, cls="") -> str:
    intro = f"<p class='lede'>{INTRO[intro_key]}</p>" if intro_key else ""
    return f"<section id='{id_}' class='{cls}'><div class='sh'><span class='sn'>{num}</span><h2>{title}</h2></div>{intro}{body}</section>"


def s_conventions() -> str:
    c = dict(ISA["conventions"])
    c["clock"] = CLOCK_NOTE
    note = (
        "<div class='callout'><b>heads up: 4 cores on paper, 2 on the die.</b> the isa is written for up to 4 cores "
        "(CORE 0..3, 12 mailbox channels, 4-bit masks). the tiny tapeout 8x4 tile builds cores 0 and 1, "
        "each with its own 512x32, plus the shared 512x16 la. everything below still describes the full architecture.</div>"
    )
    return sec("conv", "00", "conventions", "conv", note + dl(c))


def s_machine() -> str:
    t = ISA["topology"]
    stats = [
        ("cores (isa)", t["cores"]),
        ("cores (tile)", 2),
        ("core sram", "512 × 32"),
        ("la sram", "512 × 16"),
        ("pads", 8),
        ("instr width", "16 bit"),
        ("opcodes", 8),
        ("clock", "60 MHz"),
    ]
    tiles = "".join(f"<div class='stat'><div class='sv'>{esc(v)}</div><div class='sl'>{esc(k)}</div></div>" for k, v in stats)
    diag = """
<svg class="blk" viewBox="0 0 700 250" xmlns="http://www.w3.org/2000/svg">
  <defs><marker id="ar" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto"><path d="M0,0 L10,5 L0,10 z" class="ah"/></marker></defs>
  <rect x="10" y="20" width="110" height="200" rx="6" class="b2"/><text x="65" y="42" class="bt">host port</text>
  <text x="65" y="70" class="bs">HD[3:0] HSTB</text><text x="65" y="86" class="bs">HCMD → HQ</text><text x="65" y="102" class="bs">HACK</text>
  <text x="65" y="150" class="bs">nibble, msb first</text><text x="65" y="166" class="bs">toggle handshake</text>
  <rect x="160" y="20" width="380" height="200" rx="6" class="b1"/><text x="350" y="40" class="bt">core c (×4 isa / ×2 tile)</text>
  <rect x="178" y="56" width="110" height="64" rx="4" class="b3"/><text x="233" y="80" class="bt">cpu</text><text x="233" y="98" class="bs">PC X Y Z SR</text><text x="233" y="112" class="bs">BP0 BP1 LFSR</text>
  <rect x="306" y="56" width="110" height="64" rx="4" class="b4"/><text x="361" y="80" class="bt">bit engine</text><text x="361" y="98" class="bs">pending → active</text><text x="361" y="112" class="bs">codec crc stuff</text>
  <rect x="434" y="56" width="90" height="64" rx="4" class="b3"/><text x="479" y="80" class="bt">monitors</text><text x="479" y="98" class="bs">MON0 MON1</text><text x="479" y="112" class="bs">phase / term</text>
  <rect x="178" y="138" width="238" height="64" rx="4" class="b5"/><text x="297" y="162" class="bt">sram 512 × 32</text><text x="297" y="180" class="bs">code [0, CODE_TOP) · data [CODE_TOP, 512)</text><text x="297" y="194" class="bs">whole-word writes only</text>
  <rect x="434" y="138" width="90" height="64" rx="4" class="b3"/><text x="479" y="162" class="bt">mailbox</text><text x="479" y="180" class="bs">2-deep fifos</text><text x="479" y="194" class="bs">HIN MBOX</text>
  <line x1="288" y1="88" x2="304" y2="88" class="ln" marker-end="url(#ar)"/>
  <line x1="233" y1="120" x2="233" y2="136" class="ln" marker-end="url(#ar)"/>
  <rect x="580" y="20" width="110" height="120" rx="6" class="b2"/><text x="635" y="42" class="bt">OWN + pads</text>
  <text x="635" y="70" class="bs">P[7:0] bidir</text><text x="635" y="86" class="bs">pp / od / shared od</text><text x="635" y="102" class="bs">2-ff sync + filter</text><text x="635" y="118" class="bs">snooped by all</text>
  <rect x="580" y="156" width="110" height="64" rx="6" class="b5"/><text x="635" y="180" class="bt">logic analyser</text><text x="635" y="198" class="bs">512 × 16 shared</text>
  <line x1="122" y1="120" x2="158" y2="120" class="ln" marker-end="url(#ar)"/>
  <line x1="542" y1="88" x2="578" y2="88" class="ln" marker-end="url(#ar)"/>
  <line x1="635" y1="140" x2="635" y2="154" class="ln" marker-end="url(#ar)"/>
</svg>"""
    body = f"<div class='stats'>{tiles}</div>{diag}<p>{fmt(ISA['summary'])}</p>" + dl(
        {"core sram": f"{t['core_sram']['macro']}, {t['core_sram']['size_um'][0]} × {t['core_sram']['size_um'][1]} µm, t_access {t['core_sram']['t_access_ns']} ns",
         "la sram": f"{t['la_sram']['macro']}, {t['la_sram']['size_um'][0]} × {t['la_sram']['size_um'][1]} µm, t_access {t['la_sram']['t_access_ns']} ns",
         "landing rule": t["rule"],
         "die": "ihp sg13cmos5l, tiny tapeout 8x4 tile, 1724.16 × 710.64 µm"}
    )
    return sec("machine", "01", "the machine", "machine", body)


def s_memory() -> str:
    m = ISA["memory"]
    rows = "".join(
        f"<tr><td class='fn'>{esc(r['name'])}</td><td class='fb'>{esc(r['word_lo'])} .. {esc(r['word_hi'])}</td><td>{fmt(r['desc'])}</td></tr>"
        for r in m["map"]
    )
    mapsvg = """
<svg class="mm" viewBox="0 0 700 70" xmlns="http://www.w3.org/2000/svg">
  <rect x="2" y="16" width="170" height="36" class="r-op"/><text x="87" y="39" class="t-op" font-size="12">CODE · 2 instr / word</text>
  <rect x="172" y="16" width="526" height="36" class="r-f"/><text x="435" y="39" class="t-f" font-size="12">DATA · byte packed, little endian lanes</text>
  <text x="2" y="10" class="bn" text-anchor="start">word 0</text><text x="172" y="10" class="bn" text-anchor="start">CODE_TOP (≤ 128)</text><text x="698" y="10" class="bn" text-anchor="end">511</text>
  <text x="2" y="66" class="bn" text-anchor="start">write-protected + crc-covered while ARMED</text><text x="698" y="66" class="bn" text-anchor="end">host writable while running · STREAM / LDST / CRCLD live here</text>
</svg>"""
    pri = "<ol class='pri'>" + "".join(f"<li>{fmt(p)}</li>" for p in m["port_priority_per_core"]) + "</ol>"
    body = (
        f"{mapsvg}<table class='fields'><thead><tr><th>region</th><th>words</th><th>notes</th></tr></thead><tbody>{rows}</tbody></table>"
        f"<h3>byte pointers</h3><p>{fmt(m['byte_pointer'])}</p>"
        f"<h3>whole word rule</h3>{dl(m['whole_word_rule'])}"
        f"<div class='two'><div><h3>port priority (high → low)</h3>{pri}</div><div><h3>host access</h3><p>{fmt(m['host_access'])}</p></div></div>"
    )
    return sec("mem", "02", "memory", "mem", body)


def s_regs() -> str:
    r = ISA["registers_per_core"]
    rows = []
    for k, v in r.items():
        if k in ("flags", "RUNORHOLD"):
            continue
        w = v.get("width", "")
        if "count" in v:
            w = f"{v['count']} × {w}"
        reset = f"<code>{esc(v['reset'])}</code>" if "reset" in v else ""
        rows.append(f"<tr><td class='fn'>{esc(k)}</td><td class='fb'>{esc(w)}</td><td>{reset}</td><td>{fmt(v.get('desc', ''))}</td></tr>")
    flags = "".join(f"<tr><td class='fn'>{esc(k)}</td><td>{fmt(v) or '<span class=muted>—</span>'}</td></tr>" for k, v in r["flags"].items())
    body = (
        f"<table class='fields regs'><thead><tr><th>reg</th><th>bits</th><th>reset</th><th>what</th></tr></thead><tbody>{''.join(rows)}</tbody></table>"
        f"<h3>flags</h3><table class='fields'><tbody>{flags}</tbody></table>"
        f"<div class='callout'><b>RUNORHOLD</b> = {fmt(r['RUNORHOLD'])}</div>"
    )
    return sec("regs", "03", "per-core registers", "regs", body)


def s_format() -> str:
    f = ISA["instruction_format"]
    ops = ISA["opcodes"]
    word = bitfield(32, [(31, 16, "instr 2n+1"), (15, 0, "instr 2n")])
    instr = bitfield(16, [(15, 13, "OP"), (12, 0, "operands")])
    rows = "".join(
        f"<tr><td class='fb'>{o['opcode']}</td><td class='fb'>{o['opcode']:03b}</td><td class='fn'><a href='#op-{o['mnemonic']}'>{o['mnemonic']}</a></td>"
        f"<td>{esc(o['class'])}</td><td>{OP_ONELINERS[o['mnemonic']]}</td></tr>"
        for o in ops
    )
    dst = kv_table(ISA["regmap_dst"], "dst", "writes to")
    src = kv_table(ISA["regmap_src"], "src", "reads from")
    body = (
        f"<h3>sram word</h3>{word}<h3>instruction</h3>{instr}"
        f"<table class='fields'><thead><tr><th>op</th><th>bin</th><th>mnem</th><th>class</th><th>tl;dr</th></tr></thead><tbody>{rows}</tbody></table>"
        f"{dl(f['classes'])}"
        f"<div class='two'><div><h3>destination map</h3>{dst}</div><div><h3>source map</h3>{src}</div></div>"
    )
    return sec("fmt", "04", "instruction format", "fmt", body)


def s_opcodes() -> str:
    parts = []
    for o in ISA["opcodes"]:
        m = o["mnemonic"]
        sv = bitfield(16, field_list(o["fields"]), o["opcode"])
        parts.append(
            f"<article class='op' id='op-{m}'><div class='oh'><span class='om'>{m}</span>"
            f"<span class='oc'>op {o['opcode']} · {o['opcode']:03b}</span><span class='ok'>{esc(o['class'])}</span></div>"
            f"<p class='ol'>{OP_ONELINERS[m]}</p>{sv}{field_table(o['fields'])}</article>"
        )
    return sec("ops", "05", "instructions", "ops", "".join(parts))


def s_prefix() -> str:
    p = ISA["prefix_bits"]
    fl = [(*bits(k), v["name"]) for k, v in p.items()]
    rows = []
    for k, v in p.items():
        d = fmt(v.get("desc", ""))
        if "enum" in v:
            d += enum_html(v["enum"])
        rows.append(f"<tr class='k-{kind_of(v['name'])}'><td class='fb'>{esc(k)}</td><td class='fn'>{esc(v['name'])}</td><td>{d}</td></tr>")
    body = (
        "<p class='muted small'>carried in SYS FN 11 ARG[8:0]</p>" + bitfield(9, fl) +
        f"<table class='fields'><thead><tr><th>bits</th><th>name</th><th>meaning</th></tr></thead><tbody>{''.join(rows)}</tbody></table>"
    )
    return sec("prefix", "06", "prefix bits", "prefix", body)


def s_cfg() -> str:
    c = ISA["config_regs"]
    parts = [f"<p>{fmt(c['access'])}</p>"]
    for k in ("CFG0", "CFG1", "CFG2", "CFG3", "CFG4", "CFG5"):
        r = c[k]
        tags = f"reset <code>{esc(r['reset'])}</code> · " + ("loadcfg ok" if r["loadcfg"] else "host only")
        parts.append(
            f"<article class='op cfg' id='cfg-{k}'><div class='oh'><span class='om'>{k}</span><span class='oc'>{esc(r['name'])}</span>"
            f"<span class='ok'>{tags}</span></div>{bitfield(32, field_list(r['fields']))}{field_table(r['fields'])}</article>"
        )
    return sec("cfg", "07", "config registers", "cfg", "".join(parts))


def s_be() -> str:
    b = dict(ISA["bit_engine"])
    causes = b.pop("abort_causes")
    order = ["tick", "slot", "acceptance", "activation", "LATE", "END", "minslack"]
    tx_rx = ["shift_tx", "shift_rx", "commit", "crc_checkpoint", "codec", "diff_rx", "man_rx", "stuffing", "crc"]
    k_ = ["k_capture", "k_clock", "k_i2c", "ckext", "edge_latch"]
    rest = [k for k in b if k not in order + tx_rx + k_]
    pipe = """
<svg class="pipe" viewBox="0 0 700 92" xmlns="http://www.w3.org/2000/svg">
  <defs><marker id="ar2" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto"><path d="M0,0 L10,5 L0,10 z" class="ah"/></marker></defs>
  <rect x="4" y="22" width="130" height="46" rx="4" class="b3"/><text x="69" y="42" class="bt">cpu issues</text><text x="69" y="58" class="bs">SR, PREFIX, BNDBUF</text>
  <rect x="190" y="22" width="150" height="46" rx="4" class="b4"/><text x="265" y="42" class="bt">pending slot</text><text x="265" y="58" class="bs">SR → PSR (1 deep)</text>
  <rect x="396" y="22" width="150" height="46" rx="4" class="b4"/><text x="471" y="42" class="bt">active op</text><text x="471" y="58" class="bs">PSR → OSR on TICK</text>
  <rect x="602" y="22" width="94" height="46" rx="4" class="b2"/><text x="649" y="42" class="bt">wire</text><text x="649" y="58" class="bs">pads via OWN</text>
  <line x1="136" y1="45" x2="188" y2="45" class="ln" marker-end="url(#ar2)"/><text x="162" y="16" class="bs">accept</text>
  <line x1="342" y1="45" x2="394" y2="45" class="ln" marker-end="url(#ar2)"/><text x="368" y="16" class="bs">activate</text>
  <line x1="548" y1="45" x2="600" y2="45" class="ln" marker-end="url(#ar2)"/>
  <text x="350" y="88" class="bs">empty pending slot when the active op ends while LIVE → LATE (cause 6)</text>
</svg>"""
    body = (
        pipe +
        f"<h3>slots, ticks and the pipeline</h3>{dl(b, order)}"
        f"<h3>tx, rx, crc and codecs</h3>{dl(b, tx_rx)}"
        f"<h3>bit clock (K) and edges</h3>{dl(b, k_)}"
        f"<h3>everything else</h3>{dl(b, rest)}"
        f"<h3>abort causes (BESTAT.cause)</h3>{kv_table(causes, 'cause', 'meaning')}"
    )
    return sec("be", "08", "bit engine", "be", body)


def s_pins() -> str:
    o = dict(ISA["pin_ownership"])
    modes = o.pop("modes")
    pinrows = [
        ("ui_in[3:0]", "in", "HD[3:0]", "host nibble in, stable until HACK matches"),
        ("ui_in[4]", "in", "HSTB", "host strobe, each edge is one nibble, 2-ff synced"),
        ("ui_in[5]", "in", "HCMD", "1 = command nibble (resets parser), 0 = arg/data"),
        ("ui_in[7:6]", "in", "XIN[1:0]", "reserved, tie 0"),
        ("uo_out[3:0]", "out", "HQ[3:0]", "host nibble out = HBUF[31:28]"),
        ("uo_out[4]", "out", "HACK", "equals HSTB once the nibble is processed"),
        ("uo_out[5]", "out", "RUN_ANY", "OR of RUN over cores"),
        ("uo_out[6]", "out", "LA_TRIG", "la has triggered (cleared by la RUN)"),
        ("uo_out[7]", "out", "ATTN", "OR of IRQ, FAULT, ERR, HALTED"),
        ("uio[7:0]", "bidir", "P[7:0]", "protocol pads, driven only through OWN"),
        ("rst_n", "in", "", "async active low: all DISARMED, OWN = 0, la off"),
        ("ena", "in", "", "0 kills every uio_oe at once and STOPs every core"),
    ]
    pt = "".join(f"<tr><td class='fb'>{a}</td><td>{b}</td><td class='fn'>{c}</td><td>{fmt(d)}</td></tr>" for a, b, c, d in pinrows)
    body = (
        f"<h3>top level pins</h3><table class='fields'><thead><tr><th>pin</th><th>dir</th><th>name</th><th>function</th></tr></thead><tbody>{pt}</tbody></table>"
        f"<h3>inputs</h3>{dl(ISA['inputs'])}"
        f"<h3>ownership modes</h3>{kv_table(modes, 'MODE', 'meaning')}"
        f"<h3>ownership rules</h3>{dl(o)}"
    )
    return sec("pins", "09", "pins &amp; ownership", "pins", body)


def s_mbox() -> str:
    return sec("mbox", "10", "mailbox", "mbox", dl(ISA["mailbox"]))


def s_wd() -> str:
    body = f"<h3>watchdog</h3>{dl(ISA['watchdog'])}<h3>quiescence</h3>{dl(ISA['quiescence'])}"
    return sec("wd", "11", "watchdog &amp; quiescence", "wd", body)


def s_la() -> str:
    la = ISA["logic_analyser"]
    sw = [(*bits(k), {"7:0": "P[7:0]", "11:8": "LIVE[3:0]", "13:12": "MARK", "14": "T", "15": "D"}[k]) for k in la["sample_word"]]
    parts = [
        f"<p class='muted small'>selected with host {esc(la['select'])}</p>",
        "<h3>sample word</h3>", bitfield(16, sw), kv_table(la["sample_word"], "bits", "meaning"),
    ]
    for k in ("LACFG0", "LACFG1", "LACFG2"):
        parts.append(f"<article class='op cfg'><div class='oh'><span class='om'>{k}</span></div>{bitfield(32, field_list(la[k]))}{field_table(la[k])}</article>")
    parts.append(dl(la, ["writes", "change_mode", "ring", "control", "readout"]))
    return sec("la", "12", "logic analyser", "la", "".join(parts))


def s_host() -> str:
    h = ISA["host_protocol"]
    rows = []
    for code, c in h["commands"].items():
        rows.append(f"<tr><td class='fb'>{esc(code)}</td><td class='fn'>{esc(c['name'])}</td><td class='fb'>{esc(c.get('args', ''))}</td><td>{fmt(c.get('desc', ''))}</td></tr>")
    ext = h["commands"]["0xE"]["subops"]
    erows = "".join(
        f"<tr><td class='fb'>{esc(k)}</td><td class='fn'>{esc(v['name'])}</td><td class='fb'>{esc(v.get('args', ''))}</td><td>{fmt(v.get('desc', ''))}</td></tr>"
        for k, v in ext.items()
    )
    flow = "<ol class='flow'>" + "".join(f"<li><code>{esc(s)}</code></li>" for s in h["load_flow"]) + "</ol>"
    body = (
        dl(h, ["handshake", "nibble_order", "target"]) +
        f"<h3>commands</h3><table class='fields'><thead><tr><th>code</th><th>name</th><th>arg nibbles</th><th>what</th></tr></thead><tbody>{''.join(rows)}</tbody></table>"
        f"<h3>EXT subops</h3><table class='fields'><thead><tr><th>sub</th><th>name</th><th>args</th><th>what</th></tr></thead><tbody>{erows}</tbody></table>"
        f"<h3>RCFG readback map</h3>{kv_table(h['readback'], 'HA', 'contents')}"
        f"<h3>arm walker</h3><p>{fmt(h['arm_walker'])}</p>"
        f"<h3>load flow</h3>{flow}"
    )
    return sec("host", "13", "host protocol", "host", body)


def s_timing() -> str:
    t = ISA["timing_examples"]
    rows = "".join(
        f"<tr><td class='fn'>{esc(r['protocol'])}</td><td>{r['clk_MHz']}</td><td>{r['DIV']}</td><td>{r['DELAY']}</td>"
        f"<td>{r['SP']}</td><td>{r['halves']}</td><td><b>{r['clks_per_bit']}</b></td><td>{r['rate_error_pct']:+.3f}</td></tr>"
        for r in t["rows"]
    )
    notes = "".join(
        f"<div class='di'><dt>{esc(r['protocol'])} @ {r['clk_MHz']}</dt><dd>{fmt(r['note'])}</dd></div>"
        for r in t["rows"] if r.get("note")
    )
    body = (
        f"<p>{fmt(t['rule'])}</p>"
        f"<table class='fields num'><thead><tr><th>protocol</th><th>MHz</th><th>DIV</th><th>DELAY</th><th>SP</th><th>halves</th><th>clk/bit</th><th>err %</th></tr></thead><tbody>{rows}</tbody></table>"
        f"<h3>notes</h3><dl>{notes}</dl>"
    )
    return sec("timing", "14", "timing examples", "timing", body)


def s_proto() -> str:
    return sec("proto", "15", "protocol recipes", "proto", dl(ISA["protocol_paths"]))


def s_safety() -> str:
    inv = "".join(f"<tr><td class='fn'>{esc(i['id'])}</td><td>{fmt(i['desc'])}</td></tr>" for i in ISA["safety_invariants"])
    hooks = "".join(
        f"<div class='di'><dt>{esc(k.replace('_', ' '))}</dt><dd>" + " · ".join(f"<code>{esc(x)}</code>" for x in v) + "</dd></div>"
        for k, v in ISA["reserved_hooks"].items()
    )
    vec = "<ol class='vec'>" + "".join(f"<li>{fmt(v)}</li>" for v in ISA["required_vectors"]) + "</ol>"
    body = (
        f"<h3>invariants</h3><table class='fields'><tbody>{inv}</tbody></table>"
        f"<h3>reserved hooks</h3><p class='muted small'>all must be 0 / ERR in v2.0</p><dl>{hooks}</dl>"
        f"<h3>required test vectors</h3>{vec}"
    )
    return sec("safety", "16", "safety, hooks &amp; vectors", "safety", body)


def s_asm() -> str:
    a = ISA["assembler_hints"]
    syn = "".join(f"<li><code>{esc(x.strip())}</code></li>" for x in a["syntax"].split(" | "))
    asm = esc(UART)
    asm = re.sub(r"(;[^\n]*)", r"<span class='cm'>\1</span>", asm)
    body = (
        f"<h3>syntax</h3><ul class='syn'>{syn}</ul>"
        f"{dl(a, ['budget_check', 'word_packing'])}"
        f"<h3>example: progs/uart_tx.asm</h3><pre>{asm}</pre>"
        "<p class='muted small'>assemble with <code>python3 sw/asm_v2.py progs/uart_tx.asm</code>, which gives packed words plus the <code>arm=</code> crc for the host.</p>"
    )
    return sec("asm", "17", "assembler", "asm", body)


def s_quickref() -> str:
    cards = []
    for o in ISA["opcodes"]:
        cards.append(
            f"<div class='qc'><div class='qh'><span class='om'>{o['mnemonic']}</span><span class='oc'>{o['opcode']:03b}</span></div>"
            f"{bitfield(16, field_list(o['fields']), o['opcode'])}</div>"
        )
    conds = ISA["opcodes"][0]["fields"]["COND"]["enum"]
    ctab = "".join(f"<tr><td class='ev'>{k}</td><td>{fmt(v.split(' (')[0].split(';')[0])}</td></tr>" for k, v in conds.items())
    sysfn = ISA["opcodes"][7]["fields"]["FN"]["enum"]
    stab = "".join(f"<tr><td class='ev'>{k}</td><td>{esc(v.split(':')[0].split(' (')[0])}</td></tr>" for k, v in sysfn.items())
    body = (
        f"<div class='qgrid'>{''.join(cards)}</div>"
        f"<div class='three'><div><h3>JMP COND</h3><table class='enum tight'>{ctab}</table></div>"
        f"<div><h3>SYS FN</h3><table class='enum tight'>{stab}</table></div>"
        f"<div><h3>dst / src</h3><table class='enum tight'>"
        + "".join(f"<tr><td class='ev'>{k}</td><td>{esc(ISA['regmap_dst'][k].split(' ')[0])} / {esc(ISA['regmap_src'][k].split(' ')[0])}</td></tr>" for k in ISA["regmap_dst"])
        + "</table></div></div>"
    )
    return f"<section id='qref' class='qref'><div class='sh'><span class='sn'>★</span><h2>quick reference</h2></div><p class='lede'>the one page you actually print and tape next to the bench.</p>{body}</section>"


TOC = [
    ("qref", "★", "quick reference"), ("conv", "00", "conventions"), ("machine", "01", "the machine"),
    ("mem", "02", "memory"), ("regs", "03", "per-core registers"), ("fmt", "04", "instruction format"),
    ("ops", "05", "instructions"), ("prefix", "06", "prefix bits"), ("cfg", "07", "config registers"),
    ("be", "08", "bit engine"), ("pins", "09", "pins & ownership"), ("mbox", "10", "mailbox"),
    ("wd", "11", "watchdog & quiescence"), ("la", "12", "logic analyser"), ("host", "13", "host protocol"),
    ("timing", "14", "timing examples"), ("proto", "15", "protocol recipes"),
    ("safety", "16", "safety, hooks & vectors"), ("asm", "17", "assembler"),
]


def cover() -> str:
    toc = "".join(f"<a href='#{i}'><span class='tn'>{n}</span><span class='tt'>{esc(t)}</span></a>" for i, n, t in TOC)
    return f"""
<section class="cover">
  <div class="ctop"><span>pe256 / isa reference</span><span>v{esc(ISA['version'])}</span></div>
  <h1>pe<span>256</span></h1>
  <p class="tag">a tiny programmable protocol chip that speaks real wires.</p>
  <p class="cint">this is the instruction set reference for pe256 v{esc(ISA['version'])}. you load tiny programs into it and it bit-bangs uart, spi, i2c, usb-ls, can, ethernet and jtag with actual timing. everything in here is generated from <code>spec/isa_v2.json</code>, so if this pdf and the rtl ever disagree, the json wins and i messed up the generator lmao.</p>
  <figure><img src="{GDS.as_uri()}" alt="routed gds"/><figcaption>the actual routed die. ihp sg13cmos5l, tiny tapeout 8x4, 1724 × 710 µm.</figcaption></figure>
  <div class="cstats"><div><b>16b</b>instr</div><div><b>8</b>opcodes</div><div><b>8</b>pads</div><div><b>60</b>MHz signoff</div><div><b>5</b>KiB sram</div></div>
</section>
<section class="toc"><div class="sh"><span class="sn">→</span><h2>whats in here</h2></div><nav>{toc}</nav>
<p class="lede">quick reference first because thats the page youll actually use. after that its the full spec, top down: how the machine is shaped, what each instruction encodes, how the bit engine keeps time, then pins, host, la and the boring-but-important safety stuff.</p></section>
"""


CSS = r"""
@page { size: A4; margin: 16mm 15mm 18mm 15mm;
  @bottom-left { content: "pe256 isa · v__VER__"; font: 500 7.5pt 'IBM Plex Mono', Menlo, monospace; color: #8a8576; }
  @bottom-right { content: counter(page); font: 600 7.5pt 'IBM Plex Mono', Menlo, monospace; color: #16181d; }
}
@page :first { margin: 0; @bottom-left { content: none } @bottom-right { content: none } }
:root { --paper:#faf8f3; --ink:#16181d; --muted:#6b6759; --rule:#e2dccd; --soft:#f1ede2;
  --acc:#1a7f4b; --acc-soft:#e3f1e8; --amb:#b45309; --amb-soft:#fbefdc; --mono:'IBM Plex Mono', Menlo, monospace; }
* { box-sizing: border-box; -webkit-print-color-adjust: exact; print-color-adjust: exact; }
html, body { background: var(--paper); color: var(--ink); margin: 0; }
body { font: 9pt/1.5 'IBM Plex Sans', -apple-system, Helvetica, sans-serif; }
code, .fb, .ev, pre { font-family: var(--mono); }
code { font-size: .92em; background: var(--soft); padding: 0 .25em; border-radius: 2px; }
a { color: inherit; text-decoration: none; }
section { break-before: page; }
section.toc + section { break-before: page; }
.sh { display: flex; align-items: baseline; gap: 10px; border-bottom: 2px solid var(--ink); padding-bottom: 4px; margin-bottom: 10px; }
.sn { font: 600 10pt var(--mono); color: var(--acc); }
h2 { font: 700 22pt/1.1 'Space Grotesk', Helvetica, sans-serif; margin: 0; letter-spacing: -.02em; }
h3 { font: 700 10.5pt 'Space Grotesk', Helvetica, sans-serif; margin: 16px 0 6px; break-after: avoid; }
h3::before { content: "// "; color: var(--acc); font-family: var(--mono); font-weight: 500; }
p { margin: 0 0 8px; }
.lede { font-size: 10.5pt; line-height: 1.55; color: #33352f; max-width: 165mm; margin-bottom: 12px; }
.muted { color: var(--muted); } .small { font-size: 8pt; }
table { border-collapse: collapse; width: 100%; margin: 4px 0 10px; }
th { text-align: left; font: 600 7.5pt var(--mono); text-transform: uppercase; letter-spacing: .06em; color: var(--muted); border-bottom: 1.5px solid var(--ink); padding: 3px 6px; }
td { vertical-align: top; padding: 3.5px 6px; border-bottom: 1px solid var(--rule); }
tr { break-inside: avoid; }
.fields td.fb { white-space: nowrap; width: 1%; color: var(--muted); }
.fields td.fn { white-space: nowrap; width: 1%; font: 600 8.5pt var(--mono); }
tr.k-rsv td { color: var(--muted); } tr.k-hook td.fn { color: var(--amb); }
table.enum { width: auto; margin: 4px 0 2px; font-size: 8.3pt; }
table.enum.wide { width: 100%; }
table.enum td { padding: 1.5px 8px 1.5px 0; border-bottom: 1px dotted var(--rule); }
table.enum td.ev { color: var(--acc); font-weight: 600; white-space: nowrap; width: 1%; }
table.tight { font-size: 7.6pt; width: 100%; }
.num td { font-family: var(--mono); font-size: 8pt; } .num td.fn { font-family: 'IBM Plex Sans', sans-serif; font-size: 8.5pt; }
dl { margin: 0; } .di { display: grid; grid-template-columns: 34mm 1fr; gap: 10px; padding: 5px 0; border-bottom: 1px solid var(--rule); break-inside: avoid; }
dt { font: 600 8pt var(--mono); color: var(--acc); padding-top: 1px; } dd { margin: 0; }
dd ol { margin: 0; padding-left: 16px; }
.callout { border-left: 3px solid var(--amb); background: var(--amb-soft); padding: 8px 12px; margin: 0 0 12px; font-size: 9pt; break-inside: avoid; }
.callout b { color: var(--amb); }
.two { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; } .three { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 12px; }
svg.bf { width: 100%; height: auto; display: block; margin: 4px 0 6px; overflow: visible; }
svg text { font-family: var(--mono); text-anchor: middle; }
.bn { font-size: 8px; fill: var(--muted); }
.r-op { fill: var(--acc); stroke: var(--ink); stroke-width: 1; } .t-op { fill: #fff; font-weight: 600; }
.r-f { fill: #fff; stroke: var(--ink); stroke-width: 1; } .t-f { fill: var(--ink); font-weight: 600; }
.r-rsv { fill: url(#none); fill: #ebe7dc; stroke: var(--ink); stroke-width: 1; } .t-rsv { fill: #8a8576; }
.r-hook { fill: var(--amb-soft); stroke: var(--ink); stroke-width: 1; } .t-hook { fill: var(--amb); font-weight: 600; }
svg.blk, svg.pipe, svg.mm { width: 100%; height: auto; display: block; margin: 6px 0 12px; }
.b1 { fill: var(--soft); stroke: var(--ink); stroke-width: 1.2; } .b2 { fill: #fff; stroke: var(--ink); stroke-width: 1.2; }
.b3 { fill: #fff; stroke: var(--ink); } .b4 { fill: var(--acc-soft); stroke: var(--acc); stroke-width: 1.4; } .b5 { fill: #e9f0ea; stroke: var(--ink); }
.bt { font: 600 10px 'Space Grotesk', Helvetica, sans-serif; fill: var(--ink); } .bs { font-size: 8px; fill: var(--muted); }
.ln { stroke: var(--ink); stroke-width: 1.2; } .ah { fill: var(--ink); }
.stats { display: grid; grid-template-columns: repeat(4, 1fr); gap: 8px; margin: 4px 0 8px; }
.stat { background: #fff; border: 1px solid var(--rule); border-top: 3px solid var(--acc); padding: 6px 10px; }
.sv { font: 700 15pt 'Space Grotesk', sans-serif; } .sl { font: 500 7.5pt var(--mono); color: var(--muted); }
article.op { margin: 0 0 16px; padding-top: 4px; }
.oh, .ol { break-after: avoid; } article.op svg.bf { break-after: avoid; break-inside: avoid; }
article.op + article.op { border-top: 1px dashed var(--rule); padding-top: 14px; }
.oh { display: flex; align-items: baseline; gap: 12px; }
.om { font: 700 17pt 'Space Grotesk', sans-serif; letter-spacing: -.01em; }
.oc { font: 600 8.5pt var(--mono); color: var(--acc); }
.ok { font: 500 7.5pt var(--mono); color: var(--muted); margin-left: auto; text-align: right; max-width: 60%; }
.ol { font-size: 9.5pt; color: #33352f; margin: 2px 0 4px; }
ol.pri, ol.flow, ol.vec { margin: 0; padding-left: 20px; } ol.pri li, ol.flow li { padding: 2px 0; } ol.vec li { padding: 2px 0; font-size: 8.5pt; break-inside: avoid; }
ol.vec { columns: 2; column-gap: 18px; font-size: 8pt; }
ul.syn { margin: 0; padding: 0; list-style: none; columns: 2; column-gap: 16px; } ul.syn li { padding: 2px 0; }
pre { background: #16181d; color: #e6e3d8; padding: 10px 14px; font-size: 7.4pt; line-height: 1.45; border-radius: 4px; white-space: pre-wrap; break-inside: avoid; }
pre .cm { color: #7fbf95; }
/* cover */
section.cover { break-before: auto; height: 297mm; padding: 18mm 18mm 14mm; background: #0f1311; color: #e9e6dc; display: flex; flex-direction: column; }
.ctop { display: flex; justify-content: space-between; font: 500 8.5pt var(--mono); color: #7fbf95; border-bottom: 1px solid #2b3530; padding-bottom: 6px; }
.cover h1 { font: 700 104pt/0.9 'Space Grotesk', sans-serif; letter-spacing: -.05em; margin: 22mm 0 4mm; }
.cover h1 span { color: #4ade80; }
.tag { font: 500 15pt 'Space Grotesk', sans-serif; color: #e9e6dc; margin: 0 0 6mm; }
.cint { font-size: 10pt; line-height: 1.6; color: #b9b5a9; max-width: 150mm; }
.cint code { background: #1f2622; color: #9fe0b4; }
.cover figure { margin: auto 0 6mm; } .cover img { width: 100%; border: 1px solid #2b3530; display: block; }
.cover figcaption { font: 500 7.5pt var(--mono); color: #7a8a80; margin-top: 4px; }
.cstats { display: grid; grid-template-columns: repeat(5, 1fr); border-top: 1px solid #2b3530; padding-top: 6mm; font: 500 8pt var(--mono); color: #7a8a80; }
.cstats b { display: block; font: 700 22pt 'Space Grotesk', sans-serif; color: #e9e6dc; }
/* toc */
section.toc { break-before: page; }
.toc nav { display: grid; grid-template-columns: 1fr 1fr; column-gap: 18px; margin: 6px 0 16px; }
.toc nav a { display: flex; gap: 12px; padding: 7px 0; border-bottom: 1px solid var(--rule); font-size: 11pt; }
.tn { font: 600 9pt var(--mono); color: var(--acc); width: 22px; padding-top: 2px; }
/* quickref */
.qgrid { display: grid; grid-template-columns: 1fr 1fr; gap: 4px 16px; }
.qc { break-inside: avoid; } .qh { display: flex; gap: 8px; align-items: baseline; margin-top: 2px; }
.qh .om { font-size: 11pt; } .qh .oc { font-size: 7.5pt; }
.qc svg.bf { margin: 0 0 2px; }
.qref .three h3 { margin-top: 8px; }
"""


def build() -> str:
    body = "".join([
        cover(), s_quickref(), s_conventions(), s_machine(), s_memory(), s_regs(), s_format(), s_opcodes(),
        s_prefix(), s_cfg(), s_be(), s_pins(), s_mbox(), s_wd(), s_la(), s_host(), s_timing(), s_proto(),
        s_safety(), s_asm(),
    ])
    fonts = ("https://fonts.googleapis.com/css2?family=IBM+Plex+Mono:wght@400;500;600&"
             "family=IBM+Plex+Sans:ital,wght@0,400;0,600;0,700;1,400&family=Space+Grotesk:wght@500;700&display=block")
    return (f"<!doctype html><html lang='en'><head><meta charset='utf-8'><title>pe256 isa v{ISA['version']}</title>"
            f"<link rel='stylesheet' href='{fonts}'><style>{CSS.replace('__VER__', ISA['version'])}</style></head>"
            f"<body>{body}</body></html>")


def main() -> None:
    OUT_HTML.write_text(build(), encoding="utf-8")
    if not HELIUM.exists():
        raise SystemExit(f"wrote {OUT_HTML}; no Helium at {HELIUM}, print it from any chromium")
    subprocess.run([str(HELIUM), "--headless", "--disable-gpu", "--no-pdf-header-footer",
                    "--virtual-time-budget=8000", "--run-all-compositor-stages-before-draw",
                    f"--print-to-pdf={OUT_PDF}", OUT_HTML.as_uri()], check=True, capture_output=True)
    print(f"wrote {OUT_PDF} ({OUT_PDF.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
