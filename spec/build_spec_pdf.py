#!/usr/bin/env python3
"""Generate a detailed, publication-quality PDF datasheet for the PE-256 v2.0.4 specification.

Reads canonical data from:
  - pe256/spec/isa_v2.json
  - pe256/spec/pinout_v2.md
  - pe256/rtl/config.json
  - pe256/progs/uart_tx.asm
and renders pe256/spec/PE256_v2_Spec.pdf via headless Chromium (Helium) or fallback.
"""
from __future__ import annotations

import html
import json
import os
import re
import subprocess
import sys
from pathlib import Path

SPEC_DIR = Path(__file__).resolve().parent
PE256_DIR = SPEC_DIR.parent
JSON_PATH = SPEC_DIR / "isa_v2.json"
CFG_PATH = PE256_DIR / "rtl" / "config.json"
UART_ASM_PATH = PE256_DIR / "progs" / "uart_tx.asm"
OUT_HTML = SPEC_DIR / "PE256_v2_Spec.html"
OUT_PDF = SPEC_DIR / "PE256_v2_Spec.pdf"


def esc(s: object) -> str:
    return html.escape(str(s), quote=True)


def parse_bit_range(bits: str) -> tuple[int, int]:
    """Return (msb, lsb) inclusive."""
    if ":" in bits:
        a, b = bits.split(":", 1)
        return int(a.strip()), int(b.strip())
    v = int(bits.strip())
    return v, v


def bitfield_svg(total_bits: int, fields: list[tuple[int, int, str, str]]) -> str:
    """Render a crisp inline SVG register/instruction bitfield diagram.

    fields: list of (msb, lsb, label, kind) where kind in
      {'op','ctrl','rsv','hook','addr','data','cfg','flag'}
    """
    # Sort MSB down to LSB
    fields = sorted(fields, key=lambda f: f[0], reverse=True)
    # Fill any gaps automatically as unused
    W = 680
    pad_x = 6
    usable = W - 2 * pad_x
    bw = usable / total_bits
    has_long_1bit = total_bits == 32 and any((msb == lsb and len(label) > 3) for msb, lsb, label, _ in fields)
    top_y = 16
    box_h = 44 if has_long_1bit else 28
    H = top_y + box_h + 15

    palette = {
        "op":   ("#1e3a5f", "#ffffff", "#1e3a5f"),
        "ctrl": ("#e0f2fe", "#0c4a6e", "#38bdf8"),
        "data": ("#ecfdf5", "#065f46", "#34d399"),
        "addr": ("#fef3c7", "#78350f", "#f59e0b"),
        "cfg":  ("#eef2ff", "#312e81", "#818cf8"),
        "flag": ("#fce7f3", "#831843", "#f472b6"),
        "hook": ("#f3e8ff", "#581c87", "#c084fc"),
        "rsv":  ("#f1f5f9", "#64748b", "#cbd5e1"),
    }

    parts = [
        f'<svg viewBox="0 0 {W} {H}" width="100%" class="bf-svg" xmlns="http://www.w3.org/2000/svg">',
    ]

    # Bit indices across the top
    for b in range(total_bits - 1, -1, -1):
        col = (total_bits - 1) - b
        cx = pad_x + (col + 0.5) * bw
        if total_bits <= 16 or b in (31, 24, 23, 16, 15, 8, 7, 0) or b % 4 == 0:
            parts.append(
                f'<text x="{cx:.1f}" y="12" text-anchor="middle" font-size="8" '
                f'font-family="ui-monospace,SFMono-Regular,Menlo,monospace" fill="#64748b">{b}</text>'
            )

    # Field boxes
    for msb, lsb, label, kind in fields:
        col_left = (total_bits - 1) - msb
        span = msb - lsb + 1
        x = pad_x + col_left * bw
        w = span * bw
        fill, fg, stroke = palette.get(kind, palette["ctrl"])
        parts.append(
            f'<rect x="{x:.2f}" y="{top_y}" width="{w:.2f}" height="{box_h}" '
            f'fill="{fill}" stroke="{stroke}" stroke-width="1" rx="2"/>'
        )
        # Choose font size to fit
        font_sz = 9.5 if total_bits == 16 else 8.5
        if len(label) * (font_sz * 0.62) > w - 3:
            font_sz = max(6.5, (w - 3) / max(len(label) * 0.62, 1))
        cx = x + w / 2.0
        cy = top_y + box_h / 2.0 + font_sz * 0.35
        # If super narrow (1-bit on 32-bit reg) and long label, rotate -90 sized to fit box_h
        if total_bits == 32 and span == 1 and len(label) > 3:
            rot_sz = min(6.2, (box_h - 4) / max(len(label) * 0.62, 1))
            parts.append(
                f'<text x="{cx:.1f}" y="{top_y + box_h/2:.1f}" text-anchor="middle" '
                f'dominant-baseline="central" font-size="{rot_sz:.1f}" font-weight="600" '
                f'font-family="ui-monospace,SFMono-Regular,Menlo,monospace" fill="{fg}" '
                f'transform="rotate(-90 {cx:.1f} {top_y + box_h/2:.1f})">{esc(label)}</text>'
            )
        else:
            parts.append(
                f'<text x="{cx:.1f}" y="{cy:.1f}" text-anchor="middle" font-size="{font_sz:.1f}" '
                f'font-weight="600" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" '
                f'fill="{fg}">{esc(label)}</text>'
            )
        # Bit range caption below
        br = f"{msb}:{lsb}" if msb != lsb else f"{msb}"
        if w >= 18:
            parts.append(
                f'<text x="{cx:.1f}" y="{top_y + box_h + 11}" text-anchor="middle" font-size="7.2" '
                f'font-family="ui-monospace,SFMono-Regular,Menlo,monospace" fill="#94a3b8">{br}</text>'
            )

    parts.append("</svg>")
    return "".join(parts)


def classify_field(name: str, is_op: bool = False) -> str:
    u = name.upper()
    if is_op or u == "OP":
        return "op"
    if "RSV" in u:
        return "rsv"
    if "HOOK" in u:
        return "hook"
    if u in ("TARGET", "OFF", "IMM", "MASK", "ARG", "DIV", "LADIV", "TMASK", "TVAL", "POST", "CODE_TOP"):
        return "addr"
    if u in ("DST", "SRC", "O", "I", "N", "P", "R", "W", "ST", "INC"):
        return "data"
    if u in ("COND", "INV", "FN", "MODE", "ACT", "CODEC", "TRIG"):
        return "cfg"
    if u in ("S", "C", "K", "POL", "EDGE", "REL", "PGATE", "BIDIR", "ANY_OLD", "DIFF", "CPOL", "CPHA", "CKEXT", "ARB", "BCHK", "CRC_IN"):
        return "flag"
    return "ctrl"


def arch_diagram_svg() -> str:
    return """
<svg viewBox="0 0 760 288" width="100%" class="arch-svg" xmlns="http://www.w3.org/2000/svg">
  <defs>
    <marker id="arr" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1 L 10 5 L 0 9 z" fill="#475569"/>
    </marker>
    <marker id="arr-b" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1 L 10 5 L 0 9 z" fill="#2563eb"/>
    </marker>
  </defs>

  <!-- Outer chip boundary -->
  <rect x="108" y="8" width="540" height="272" rx="8" fill="#f8fafc" stroke="#334155" stroke-width="1.5"/>
  <text x="120" y="25" font-size="10.5" font-weight="700" fill="#0f172a" font-family="system-ui,sans-serif">tt_um_pe256 (PE-256 v2.0.4)</text>
  <text x="636" y="25" text-anchor="end" font-size="8.5" fill="#64748b" font-family="ui-monospace,monospace">clk · rst_n · ena</text>

  <!-- Host Interface (Left) -->
  <rect x="6" y="86" width="84" height="118" rx="5" fill="#eff6ff" stroke="#2563eb" stroke-width="1.2"/>
  <text x="48" y="104" text-anchor="middle" font-size="9.5" font-weight="700" fill="#1e40af" font-family="system-ui,sans-serif">Host Port</text>
  <text x="48" y="120" text-anchor="middle" font-size="7.8" fill="#1e3a8a" font-family="ui-monospace,monospace">ui_in[3:0] HD</text>
  <text x="48" y="132" text-anchor="middle" font-size="7.8" fill="#1e3a8a" font-family="ui-monospace,monospace">ui_in[4] HSTB</text>
  <text x="48" y="144" text-anchor="middle" font-size="7.8" fill="#1e3a8a" font-family="ui-monospace,monospace">ui_in[5] HCMD</text>
  <line x1="14" y1="152" x2="82" y2="152" stroke="#bfdbfe"/>
  <text x="48" y="165" text-anchor="middle" font-size="7.8" fill="#1e3a8a" font-family="ui-monospace,monospace">uo_out[3:0] HQ</text>
  <text x="48" y="177" text-anchor="middle" font-size="7.8" fill="#1e3a8a" font-family="ui-monospace,monospace">uo_out[4] HACK</text>
  <text x="48" y="191" text-anchor="middle" font-size="7.3" fill="#475569" font-family="ui-monospace,monospace">RUN/TRIG/ATTN</text>

  <!-- Host Parser + Shared ARM Walker -->
  <rect x="120" y="86" width="88" height="118" rx="5" fill="#dbeafe" stroke="#2563eb" stroke-width="1.2"/>
  <text x="164" y="105" text-anchor="middle" font-size="9" font-weight="700" fill="#1e3a8a" font-family="system-ui,sans-serif">Nibble Parser</text>
  <text x="164" y="119" text-anchor="middle" font-size="7.5" fill="#1e40af" font-family="system-ui,sans-serif">2-FF Sync HSTB</text>
  <text x="164" y="131" text-anchor="middle" font-size="7.5" fill="#1e40af" font-family="system-ui,sans-serif">CORE / EXT / HA</text>
  <rect x="127" y="143" width="74" height="50" rx="4" fill="#ffffff" stroke="#60a5fa"/>
  <text x="164" y="158" text-anchor="middle" font-size="8" font-weight="700" fill="#1e40af" font-family="system-ui,sans-serif">ARM Walker</text>
  <text x="164" y="171" text-anchor="middle" font-size="7.2" fill="#475569" font-family="ui-monospace,monospace">CRC-16/CCITT</text>
  <text x="164" y="183" text-anchor="middle" font-size="7.2" fill="#475569" font-family="ui-monospace,monospace">CODE + CFG0..5</text>

  <line x1="90" y1="145" x2="118" y2="145" stroke="#2563eb" stroke-width="1.4" marker-end="url(#arr-b)" marker-start="url(#arr-b)"/>

  <!-- Core 0 -->
  <rect x="230" y="38" width="276" height="84" rx="5" fill="#ffffff" stroke="#0f766e" stroke-width="1.3"/>
  <rect x="230" y="38" width="276" height="17" rx="4" fill="#0f766e"/>
  <text x="238" y="49.5" font-size="8.5" font-weight="700" fill="#ffffff" font-family="system-ui,sans-serif">Core 0 (pe256_core_v2)</text>
  <text x="498" y="49.5" text-anchor="end" font-size="7.5" fill="#ccfbf1" font-family="ui-monospace,monospace">2 KiB 1P SRAM</text>
  <rect x="237" y="61" width="82" height="54" rx="3" fill="#f0fdfa" stroke="#5eead4"/>
  <text x="278" y="75" text-anchor="middle" font-size="8" font-weight="700" fill="#115e59" font-family="system-ui,sans-serif">512×32 SRAM</text>
  <text x="278" y="87" text-anchor="middle" font-size="7.2" fill="#0f766e" font-family="ui-monospace,monospace">CODE + DATA</text>
  <text x="278" y="98" text-anchor="middle" font-size="7" fill="#475569" font-family="system-ui,sans-serif">Landing FF +</text>
  <text x="278" y="108" text-anchor="middle" font-size="7" fill="#475569" font-family="system-ui,sans-serif">3-clk RMW lock</text>
  <rect x="326" y="61" width="84" height="54" rx="3" fill="#f8fafc" stroke="#94a3b8"/>
  <text x="368" y="75" text-anchor="middle" font-size="8" font-weight="700" fill="#0f172a" font-family="system-ui,sans-serif">Control CPU</text>
  <text x="368" y="87" text-anchor="middle" font-size="7.1" fill="#334155" font-family="ui-monospace,monospace">1-clk Fetch/Dec</text>
  <text x="368" y="98" text-anchor="middle" font-size="7.1" fill="#334155" font-family="ui-monospace,monospace">X,Y,SR,BP0/1</text>
  <text x="368" y="108" text-anchor="middle" font-size="7.1" fill="#334155" font-family="ui-monospace,monospace">STREAM / WDT</text>
  <rect x="417" y="61" width="82" height="54" rx="3" fill="#fef3c7" stroke="#f59e0b"/>
  <text x="458" y="75" text-anchor="middle" font-size="8" font-weight="700" fill="#92400e" font-family="system-ui,sans-serif">Bit Engine</text>
  <text x="458" y="87" text-anchor="middle" font-size="7.1" fill="#78350f" font-family="ui-monospace,monospace">1-deep Pending</text>
  <text x="458" y="98" text-anchor="middle" font-size="7.1" fill="#78350f" font-family="ui-monospace,monospace">NRZ/NRZI/MAN</text>
  <text x="458" y="108" text-anchor="middle" font-size="7.1" fill="#78350f" font-family="ui-monospace,monospace">CRC32+MON0/1</text>

  <!-- Core 1 -->
  <rect x="230" y="131" width="276" height="68" rx="5" fill="#ffffff" stroke="#0f766e" stroke-width="1.3"/>
  <rect x="230" y="131" width="276" height="17" rx="4" fill="#0f766e"/>
  <text x="238" y="142.5" font-size="8.5" font-weight="700" fill="#ffffff" font-family="system-ui,sans-serif">Core 1 (pe256_core_v2)</text>
  <text x="498" y="142.5" text-anchor="end" font-size="7.5" fill="#ccfbf1" font-family="ui-monospace,monospace">2 KiB 1P SRAM</text>
  <text x="368" y="162" text-anchor="middle" font-size="7.5" fill="#334155" font-family="system-ui,sans-serif">Identical 512×32 SRAM + Control CPU + Bit Engine + CRC + MON0/1</text>
  <text x="368" y="176" text-anchor="middle" font-size="7.1" fill="#64748b" font-family="system-ui,sans-serif">(ISA supports Cores 0..3; released dual5 silicon implements Cores 0 &amp; 1)</text>
  <text x="368" y="190" text-anchor="middle" font-size="7.1" fill="#0f766e" font-family="ui-monospace,monospace">Inter-Core 2-Entry Mailboxes · TICKEXT Prescaler Sharing</text>

  <!-- Shared Logic Analyzer -->
  <rect x="230" y="209" width="276" height="60" rx="5" fill="#fdf4ff" stroke="#a21caf" stroke-width="1.2"/>
  <rect x="230" y="209" width="276" height="17" rx="4" fill="#a21caf"/>
  <text x="238" y="220.5" font-size="8.3" font-weight="700" fill="#ffffff" font-family="system-ui,sans-serif">Shared Logic Analyzer (CORE 4)</text>
  <text x="498" y="220.5" text-anchor="end" font-size="7.4" fill="#fae8ff" font-family="ui-monospace,monospace">512×16 1P SRAM (1 KiB)</text>
  <text x="368" y="241" text-anchor="middle" font-size="7.4" fill="#581c87" font-family="system-ui,sans-serif">Periodic or Change-Delta Capture · 4-Entry FIFO + Trigger Slot</text>
  <text x="368" y="256" text-anchor="middle" font-size="7.1" fill="#6b21a8" font-family="ui-monospace,monospace">Captures: P[7:0], LIVE[3:0], MARK[1:0], TRIG · 512w Ring</text>

  <!-- OWN Matrix + Sync -->
  <rect x="530" y="55" width="106" height="188" rx="5" fill="#fff7ed" stroke="#ea580c" stroke-width="1.3"/>
  <text x="583" y="73" text-anchor="middle" font-size="9" font-weight="700" fill="#9a3412" font-family="system-ui,sans-serif">OWN Matrix</text>
  <text x="583" y="86" text-anchor="middle" font-size="7.5" fill="#c2410c" font-family="ui-monospace,monospace">OWN[31:0]</text>
  <text x="583" y="99" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="system-ui,sans-serif">Exclusive PP / OD</text>
  <text x="583" y="111" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="system-ui,sans-serif">Shared Wired-AND</text>
  <text x="583" y="123" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="system-ui,sans-serif">Short-Free Hardware</text>
  <line x1="540" y1="134" x2="626" y2="134" stroke="#fed7aa"/>
  <text x="583" y="149" text-anchor="middle" font-size="8.6" font-weight="700" fill="#9a3412" font-family="system-ui,sans-serif">Shared Input</text>
  <text x="583" y="162" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="system-ui,sans-serif">2-FF Sync +</text>
  <text x="583" y="174" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="system-ui,sans-serif">Agree-of-2 Filter</text>
  <text x="583" y="186" text-anchor="middle" font-size="7.2" fill="#7c2d12" font-family="ui-monospace,monospace">PINS_F[7:0]</text>
  <text x="583" y="201" text-anchor="middle" font-size="7.2" fill="#9a3412" font-family="system-ui,sans-serif">+ Timed CAPFF</text>
  <text x="583" y="213" text-anchor="middle" font-size="7" fill="#7c2d12" font-family="ui-monospace,monospace">(FASTIN K/CKEXT)</text>
  <text x="583" y="230" text-anchor="middle" font-size="7.2" fill="#c2410c" font-family="ui-monospace,monospace">ena=0 → OE=0</text>

  <!-- Protocol Pads (Right) -->
  <rect x="668" y="98" width="84" height="100" rx="5" fill="#fef2f2" stroke="#dc2626" stroke-width="1.2"/>
  <text x="710" y="118" text-anchor="middle" font-size="9" font-weight="700" fill="#991b1b" font-family="system-ui,sans-serif">8 Protocol</text>
  <text x="710" y="130" text-anchor="middle" font-size="9" font-weight="700" fill="#991b1b" font-family="system-ui,sans-serif">Pads</text>
  <text x="710" y="148" text-anchor="middle" font-size="8.2" fill="#7f1d1d" font-family="ui-monospace,monospace">uio[7:0]</text>
  <text x="710" y="163" text-anchor="middle" font-size="7.2" fill="#7f1d1d" font-family="system-ui,sans-serif">UART · SPI · I²C</text>
  <text x="710" y="175" text-anchor="middle" font-size="7.2" fill="#7f1d1d" font-family="system-ui,sans-serif">JTAG · USB · CAN</text>
  <text x="710" y="187" text-anchor="middle" font-size="7.2" fill="#7f1d1d" font-family="system-ui,sans-serif">10BASE-T ETH</text>

  <!-- Connecting lines -->
  <line x1="208" y1="112" x2="228" y2="82" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)"/>
  <line x1="208" y1="145" x2="228" y2="165" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)"/>
  <line x1="208" y1="178" x2="228" y2="238" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)"/>

  <line x1="506" y1="86" x2="528" y2="106" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)" marker-start="url(#arr)"/>
  <line x1="506" y1="165" x2="528" y2="160" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)" marker-start="url(#arr)"/>
  <line x1="530" y1="204" x2="508" y2="238" stroke="#475569" stroke-width="1.2" marker-end="url(#arr)"/>
  <line x1="636" y1="148" x2="666" y2="148" stroke="#dc2626" stroke-width="1.4" marker-end="url(#arr)" marker-start="url(#arr)"/>
</svg>
"""


def render_cfg_reg(reg_key: str, reg: dict) -> str:
    fields_spec = []
    rows = []
    for fname, fdata in reg["fields"].items():
        msb, lsb = parse_bit_range(fdata["bits"])
        fields_spec.append((msb, lsb, fname, classify_field(fname)))
        desc = esc(fdata.get("desc", ""))
        if "enum" in fdata:
            enum_items = "; ".join(f"<code>{esc(k)}</code> = {esc(v)}" for k, v in fdata["enum"].items())
            desc = (desc + "<br>" if desc else "") + f"<span class='enum-list'>{enum_items}</span>"
        rows.append(
            f"<tr><td><code>{esc(fdata['bits'])}</code></td>"
            f"<td><strong><code>{esc(fname)}</code></strong></td>"
            f"<td>{desc or '—'}</td></tr>"
        )
    svg = bitfield_svg(32, fields_spec)
    loadcfg_badge = (
        '<span class="badge badge-ok">LOADCFG allowed</span>'
        if reg.get("loadcfg")
        else '<span class="badge badge-warn">Host-only (no LOADCFG)</span>'
    )
    return f"""
<div class="reg-block avoid-break">
  <div class="reg-hdr">
    <div><span class="reg-name">{esc(reg_key)}</span> — <span class="reg-title">{esc(reg['name'])}</span></div>
    <div class="reg-meta">Index <code>{reg['index']}</code> · Reset <code>{esc(reg['reset'])}</code> · {loadcfg_badge}</div>
  </div>
  {svg}
  <table class="compact">
    <thead><tr><th style="width:11%">Bits</th><th style="width:19%">Field</th><th>Description / Encoding</th></tr></thead>
    <tbody>{''.join(rows)}</tbody>
  </table>
</div>
"""


def render_opcode(op: dict) -> str:
    fields_spec = []
    rows = []
    for fname, fdata in op["fields"].items():
        msb, lsb = parse_bit_range(fdata["bits"])
        lbl = f"{fname}={fdata['const']}" if "const" in fdata and fname == "OP" else fname
        fields_spec.append((msb, lsb, lbl, classify_field(fname, is_op=(fname == "OP"))))
        desc = esc(fdata.get("desc", ""))
        if "const" in fdata and fname != "OP":
            desc = (desc + " " if desc else "") + f"<em>(const <code>{fdata['const']}</code>)</em>"
        if "enum" in fdata:
            if len(fdata["enum"]) > 6:
                enum_rows = "".join(
                    f"<tr><td style='width:9%'><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
                    for k, v in fdata["enum"].items()
                )
                desc = (desc + "<br>" if desc else "") + f"<table class='subtable'>{enum_rows}</table>"
            else:
                enum_items = "<br>".join(
                    f"<code>{esc(k)}</code>: {esc(v)}" for k, v in fdata["enum"].items()
                )
                desc = (desc + "<br>" if desc else "") + f"<div class='enum-block'>{enum_items}</div>"
        rows.append(
            f"<tr><td><code>{esc(fdata['bits'])}</code></td>"
            f"<td><strong><code>{esc(fname)}</code></strong></td>"
            f"<td>{desc or '—'}</td></tr>"
        )
    svg = bitfield_svg(16, fields_spec)
    cls_str = op.get("class", "")
    cls_badge = "badge-paced" if cls_str.startswith("paced") else "badge-ctrl"
    avoid = "avoid-break" if op["mnemonic"] not in ("JMP", "SYS") else ""
    return f"""
<div class="op-block {avoid}">
  <div class="op-hdr">
    <div><span class="op-code">OP {op['opcode']} (3'b{op['opcode']:03b})</span> <span class="op-mnem">{esc(op['mnemonic'])}</span></div>
    <div><span class="badge {cls_badge}">{esc(cls_str)}</span></div>
  </div>
  {svg}
  <table class="compact">
    <thead><tr><th style="width:11%">Bits</th><th style="width:15%">Field</th><th>Encoding &amp; Semantics</th></tr></thead>
    <tbody>{''.join(rows)}</tbody>
  </table>
</div>
"""


def build_html() -> str:
    spec = json.loads(JSON_PATH.read_text())
    cfg_json = json.loads(CFG_PATH.read_text()) if CFG_PATH.exists() else {}
    uart_asm = UART_ASM_PATH.read_text() if UART_ASM_PATH.exists() else ""

    # Section 1: Conventions
    conv_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in spec["conventions"].items()
    )

    # Topology / Floorplan
    topo = spec["topology"]
    released_macros = []
    for mname, mdata in cfg_json.get("MACROS", {}).items():
        for inst, info in mdata.get("instances", {}).items():
            loc = info.get("location", [0, 0])
            released_macros.append((mname, inst, loc[0], loc[1], info.get("orientation", "N")))

    rel_macro_rows = "".join(
        f"<tr><td><code>{esc(m)}</code></td><td><code>{esc(inst)}</code></td>"
        f"<td class='num'>{x:.2f}</td><td class='num'>{y:.2f}</td><td><code>{esc(o)}</code></td></tr>"
        for m, inst, x, y, o in released_macros
    )

    # Section 2: Pinout & Ownership
    pinout_rows = [
        ("ui_in[3:0]", "in", "HD[3:0]", "Host nibble in; must stay stable until HACK matches HSTB"),
        ("ui_in[4]", "in", "HSTB", "Host strobe (toggle protocol: each edge = one nibble), 2-FF synchronized"),
        ("ui_in[5]", "in", "HCMD", "1 = command nibble (resets parser), 0 = argument / data / shift-out nibble"),
        ("ui_in[7:6]", "in", "XIN[1:0]", "Reserved in v2.0, tie 0 (future: LA probes)"),
        ("uo_out[3:0]", "out", "HQ[3:0]", "Host nibble out = HBUF[31:28] (MS nibble first)"),
        ("uo_out[4]", "out", "HACK", "Equals HSTB once the nibble/command has completed"),
        ("uo_out[5]", "out", "RUN_ANY", "Logical OR of RUN across all cores"),
        ("uo_out[6]", "out", "LA_TRIG", "Logic analyzer has triggered (cleared by LA RUN)"),
        ("uo_out[7]", "out", "ATTN", "Logical OR of IRQ, FAULT, ERR, HALTED, global/LA error"),
        ("uio[7:0]", "bidir", "P[7:0]", "8 protocol pads, driven exclusively through OWN; globally snooped via PINS_F"),
        ("clk", "in", "clk", "Single system clock (60 MHz signed-off across all extracted corners; 63.67 MHz max slow; 120 MHz not closed post-route)"),
        ("rst_n", "in", "rst_n", "Active-low reset: cores DISARMED/stopped, OWN=0 (all Hi-Z), LA off"),
        ("ena", "in", "ena", "0 forces all uio_oe=0 combinationally and stops all cores/LA (DESEL=1; ARMED kept)"),
    ]
    pinout_html = "".join(
        f"<tr><td><code>{esc(p)}</code></td><td><code>{esc(d)}</code></td>"
        f"<td><strong><code>{esc(n)}</code></strong></td><td>{esc(f)}</td></tr>"
        for p, d, n, f in pinout_rows
    )

    own = spec["pin_ownership"]
    own_modes_html = "".join(
        f"<tr><td><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in own["modes"].items()
    )

    # Section 3: Memory
    mem = spec["memory"]
    mem_map_rows = "".join(
        f"<tr><td><strong><code>{esc(m['name'])}</code></strong></td>"
        f"<td><code>{esc(m['word_lo'])} .. {esc(m['word_hi'])}</code></td>"
        f"<td>{esc(m['desc'])}</td></tr>"
        for m in mem["map"]
    )
    rmw_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in mem["whole_word_rule"].items()
    )
    prio_list = "".join(f"<li>{esc(x)}</li>" for x in mem["port_priority_per_core"])

    # Section 4: Registers per core
    reg_rows = []
    flags_dict = {}
    runorhold_desc = ""
    for rname, rval in spec["registers_per_core"].items():
        if rname == "flags":
            flags_dict = rval
            continue
        if rname == "RUNORHOLD":
            runorhold_desc = rval
            continue
        w = rval.get("width", "")
        cnt = f" × {rval['count']}" if "count" in rval else ""
        rst = f"<code>{esc(rval['reset'])}</code>" if "reset" in rval else "<code>0</code>"
        desc = esc(rval.get("desc", "—"))
        reg_rows.append(
            f"<tr><td><strong><code>{esc(rname)}</code></strong></td>"
            f"<td class='num'><code>{w}b{cnt}</code></td><td>{rst}</td><td>{desc}</td></tr>"
        )
    flag_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v) if v else 'Per-core status flag'}</td></tr>"
        for k, v in flags_dict.items()
    )
    dst_rows = "".join(
        f"<tr><td class='num'><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in spec["regmap_dst"].items()
    )
    src_rows = "".join(
        f"<tr><td class='num'><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in spec["regmap_src"].items()
    )

    # Section 5: CFG0..CFG5
    cfg_blocks = "".join(
        render_cfg_reg(k, spec["config_regs"][k])
        for k in ("CFG0", "CFG1", "CFG2", "CFG3", "CFG4", "CFG5")
    )

    # Section 6: Opcodes + Prefix
    opcode_blocks = "".join(render_opcode(op) for op in spec["opcodes"])
    pref_fields = []
    pref_rows = []
    for bits, pdata in spec["prefix_bits"].items():
        msb, lsb = parse_bit_range(bits)
        pref_fields.append((msb, lsb, pdata["name"], classify_field(pdata["name"])))
        desc = esc(pdata.get("desc", ""))
        if "enum" in pdata:
            enum_items = "; ".join(f"<code>{esc(k)}</code> = {esc(v)}" for k, v in pdata["enum"].items())
            desc = (desc + "<br>" if desc else "") + f"<span class='enum-list'>{enum_items}</span>"
        pref_rows.append(
            f"<tr><td><code>{esc(bits)}</code></td><td><strong><code>{esc(pdata['name'])}</code></strong></td><td>{desc}</td></tr>"
        )
    prefix_svg = bitfield_svg(9, pref_fields)

    # Section 7: Bit Engine
    be = spec["bit_engine"]
    be_order = [
        ("tick", "Tick Generator & Prescaler"),
        ("slot", "Slot Structure"),
        ("acceptance", "Pending Slot Acceptance"),
        ("activation", "Activation Boundary"),
        ("LATE", "LATE Underrun Detection"),
        ("END", "Clean End Sentinel (SYS END)"),
        ("minslack", "MINSLACK Telemetry"),
        ("shift_tx", "SHIFT Transmit Path"),
        ("shift_rx", "SHIFT Receive Path"),
        ("commit", "1-Bit Speculative Commit & Rollback"),
        ("crc_checkpoint", "CRC Checkpointing (CRCCK)"),
        ("k_capture", "Timed Pad Capture (CAPFF / FASTIN)"),
        ("k_clock", "Clocked I/O (K: CPOL / CPHA)"),
        ("k_i2c", "Open-Drain Clocked I/O (K-I²C & KQUAL)"),
        ("ckext", "External Clock Slave Mode (CKEXT)"),
        ("crc", "Left-Shift Galois CRC / LFSR"),
        ("stuffing", "Bit Stuffing & Destuffing"),
        ("codec", "Line Codecs & Differential Drive"),
        ("diff_rx", "Differential Pair RX Classification"),
        ("man_rx", "Manchester RX & End-of-Carrier (EOC)"),
        ("edge_latch", "Edge Latch (EDGE_L) & Backdating"),
        ("set_z", "Zero-Length Atomic Group Write (SET.Z)"),
        ("prefix", "One-Shot Prefix Modifiers"),
        ("compare_priority", "Sample Compare Priority (Stuff / ARB / BCHK)"),
        ("arb_lost", "Arbitration Loss & TX Inhibit"),
        ("phase_correction", "Bounded Phase Correction (SJW / PGATE)"),
        ("monitors", "Dual Pair-Edge Monitors (MON0 / MON1)"),
        ("stream", "DMA-Style SRAM Streaming (SYS STREAM)"),
        ("release", "Safe Pad Release Policy"),
    ]
    be_rows = "".join(
        f"<tr><td><strong>{esc(title)}</strong><br><code class='muted'>{esc(key)}</code></td>"
        f"<td>{esc(be[key])}</td></tr>"
        for key, title in be_order if key in be
    )
    cause_rows = "".join(
        f"<tr><td class='num'><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in be["abort_causes"].items()
    )

    # Section 8: Mailbox, Watchdog, Quiescence
    mb_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in spec["mailbox"].items()
    )
    wd_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in spec["watchdog"].items()
    )
    q_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in spec["quiescence"].items()
    )

    # Section 9: Logic Analyzer
    la = spec["logic_analyser"]
    la_word_fields = [
        (15, 15, "TYPE", "op"),
        (14, 14, "TRIG", "flag"),
        (13, 12, "MARK", "cfg"),
        (11, 8, "LIVE[3:0]", "data"),
        (7, 0, "P[7:0]", "addr"),
    ]
    la_word_svg = bitfield_svg(16, la_word_fields)
    la_word_rows = "".join(
        f"<tr><td><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in la["sample_word"].items()
    )
    la_cfg_blocks = ""
    for reg_name in ("LACFG0", "LACFG1", "LACFG2"):
        fields_spec = []
        rows = []
        for fname, fdata in la[reg_name].items():
            msb, lsb = parse_bit_range(fdata["bits"])
            fields_spec.append((msb, lsb, fname, classify_field(fname)))
            desc = esc(fdata.get("desc", ""))
            if "enum" in fdata:
                enum_items = "; ".join(f"<code>{esc(k)}</code> = {esc(v)}" for k, v in fdata["enum"].items())
                desc = (desc + "<br>" if desc else "") + f"<span class='enum-list'>{enum_items}</span>"
            rows.append(
                f"<tr><td><code>{esc(fdata['bits'])}</code></td>"
                f"<td><strong><code>{esc(fname)}</code></strong></td><td>{desc or '—'}</td></tr>"
            )
        la_cfg_blocks += f"""
<div class="reg-block avoid-break">
  <div class="reg-hdr"><div><span class="reg-name">{reg_name}</span></div></div>
  {bitfield_svg(32, fields_spec)}
  <table class="compact">
    <thead><tr><th style="width:11%">Bits</th><th style="width:19%">Field</th><th>Description</th></tr></thead>
    <tbody>{''.join(rows)}</tbody>
  </table>
</div>
"""

    # Section 10: Host Protocol
    hp = spec["host_protocol"]
    cmd_rows = []
    ext_rows = []
    for code, cdata in hp["commands"].items():
        cmd_rows.append(
            f"<tr><td><code>{esc(code)}</code></td>"
            f"<td><strong><code>{esc(cdata['name'])}</code></strong></td>"
            f"<td class='num'><code>{esc(cdata.get('args', 0))}</code></td>"
            f"<td>{esc(cdata.get('desc', 'Extended command prefix (see EXT subops below)' if cdata['name'] == 'EXT' else 'No operation'))}</td></tr>"
        )
        if "subops" in cdata:
            for scode, sdata in cdata["subops"].items():
                ext_rows.append(
                    f"<tr><td><code>0xE, {esc(scode)}</code></td>"
                    f"<td><strong><code>{esc(sdata['name'])}</code></strong></td>"
                    f"<td class='num'><code>{esc(sdata.get('args', 0))}</code></td>"
                    f"<td>{esc(sdata.get('desc', '—'))}</td></tr>"
                )
    rb_rows = "".join(
        f"<tr><td><code>{esc(k)}</code></td><td>{esc(v)}</td></tr>"
        for k, v in hp["readback"].items()
    )
    load_steps = "".join(f"<li><code>{esc(step)}</code></li>" for step in hp["load_flow"])

    # Section 11: Timing examples & protocol paths
    te_rows = []
    for r in spec["timing_examples"]["rows"]:
        ntq = f" (NTQ={r['NTQ']})" if "NTQ" in r else ""
        note = esc(r.get("note", ""))
        te_rows.append(
            f"<tr><td><strong>{esc(r['protocol'])}</strong></td>"
            f"<td class='num'>{r['clk_MHz']}</td>"
            f"<td class='num'><code>{r['DIV']}</code></td>"
            f"<td class='num'><code>{r['DELAY']}{ntq}</code></td>"
            f"<td class='num'><code>{r['SP']}</code></td>"
            f"<td class='num'>{r['halves']}</td>"
            f"<td class='num'><strong>{r['clks_per_bit']}</strong></td>"
            f"<td class='num'>{r['rate_error_pct']:+.3g}%</td>"
            f"<td class='note-col'>{note or '—'}</td></tr>"
        )
    pp_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{esc(v)}</td></tr>"
        for k, v in spec["protocol_paths"].items()
    )

    # Section 12: Safety invariants, hooks, vectors
    inv_rows = "".join(
        f"<tr><td><strong><code>{esc(x['id'])}</code></strong></td><td>{esc(x['desc'])}</td></tr>"
        for x in spec["safety_invariants"]
    )
    hook_rows = "".join(
        f"<tr><td><strong><code>{esc(k)}</code></strong></td><td>{', '.join('<code>'+esc(i)+'</code>' for i in v)}</td></tr>"
        for k, v in spec["reserved_hooks"].items()
    )
    vec_items = "".join(f"<li>{esc(v)}</li>" for v in spec["required_vectors"])

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>PE-256 v{esc(spec['version'])} Architecture &amp; ISA Specification</title>
<style>
  @page {{
    size: A4;
    margin: 16mm 14mm 17mm 14mm;
    @top-left {{
      content: "PE-256 v{esc(spec['version'])} — Architecture & ISA Specification";
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      font-size: 7.5pt;
      color: #64748b;
    }}
    @top-right {{
      content: "IHP sg13cmos5l · Tiny Tapeout";
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      font-size: 7.5pt;
      color: #64748b;
    }}
    @bottom-left {{
      content: "Canonical Spec: pe256/spec/isa_v2.json";
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 7pt;
      color: #94a3b8;
    }}
    @bottom-right {{
      content: "Page " counter(page) " of " counter(pages);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
      font-size: 7.5pt;
      color: #475569;
    }}
  }}
  @page :first {{
    margin-top: 12mm;
    @top-left {{ content: none; }}
    @top-right {{ content: none; }}
  }}

  * {{ box-sizing: border-box; }}
  body {{
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
    font-size: 8.6pt;
    line-height: 1.42;
    color: #1e293b;
    margin: 0;
    padding: 0;
  }}

  /* Cover Header */
  .cover {{
    background: linear-gradient(135deg, #0f172a 0%, #1e3a5f 65%, #0f766e 100%);
    color: #ffffff;
    padding: 22px 26px 20px 26px;
    border-radius: 8px;
    margin-bottom: 14px;
  }}
  .cover-tag {{
    font-size: 8pt;
    letter-spacing: 0.12em;
    text-transform: uppercase;
    color: #93c5fd;
    font-weight: 700;
    margin-bottom: 4px;
  }}
  .cover h1 {{
    margin: 0 0 6px 0;
    font-size: 22pt;
    font-weight: 800;
    letter-spacing: -0.02em;
    color: #ffffff;
    border: none;
    padding: 0;
  }}
  .cover-sub {{
    font-size: 9.8pt;
    color: #e2e8f0;
    margin: 0 0 14px 0;
    line-height: 1.4;
  }}
  .meta-grid {{
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 8px;
  }}
  .meta-card {{
    background: rgba(255,255,255,0.10);
    border: 1px solid rgba(255,255,255,0.18);
    border-radius: 5px;
    padding: 7px 9px;
  }}
  .meta-lbl {{
    font-size: 6.8pt;
    text-transform: uppercase;
    letter-spacing: 0.08em;
    color: #bae6fd;
    font-weight: 600;
  }}
  .meta-val {{
    font-size: 9pt;
    font-weight: 700;
    color: #ffffff;
    margin-top: 2px;
  }}

  /* Callouts */
  .callout {{
    border-left: 3.5px solid #2563eb;
    background: #eff6ff;
    padding: 8px 12px;
    border-radius: 0 5px 5px 0;
    margin: 10px 0 12px 0;
    font-size: 8.3pt;
  }}
  .callout-amber {{
    border-left-color: #d97706;
    background: #fffbeb;
  }}
  .callout strong {{ color: #0f172a; }}

  /* TOC */
  .toc {{
    background: #f8fafc;
    border: 1px solid #cbd5e1;
    border-radius: 6px;
    padding: 10px 14px;
    margin: 10px 0 14px 0;
  }}
  .toc-title {{
    font-size: 9.5pt;
    font-weight: 700;
    color: #0f172a;
    margin: 0 0 6px 0;
    text-transform: uppercase;
    letter-spacing: 0.05em;
  }}
  .toc-grid {{
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 3px 18px;
    font-size: 8.3pt;
  }}
  .toc a {{
    color: #1e40af;
    text-decoration: none;
  }}
  .toc a:hover {{ text-decoration: underline; }}

  /* Headings */
  h2 {{
    font-size: 12.5pt;
    font-weight: 800;
    color: #0f172a;
    border-bottom: 2px solid #1e3a5f;
    padding-bottom: 3px;
    margin: 18px 0 8px 0;
    page-break-after: avoid;
    break-after: avoid;
  }}
  h3 {{
    font-size: 10pt;
    font-weight: 700;
    color: #1e3a5f;
    margin: 12px 0 5px 0;
    page-break-after: avoid;
    break-after: avoid;
  }}
  p {{ margin: 0 0 7px 0; }}
  ul, ol {{ margin: 4px 0 8px 0; padding-left: 18px; }}
  li {{ margin-bottom: 2.5px; }}

  code {{
    font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    font-size: 7.9pt;
    background: #f1f5f9;
    padding: 0.5px 3px;
    border-radius: 3px;
    color: #0f172a;
  }}
  .muted {{ color: #64748b; background: none; padding: 0; font-size: 7.4pt; }}
  pre {{
    font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    font-size: 7.6pt;
    line-height: 1.38;
    background: #0f172a;
    color: #e2e8f0;
    padding: 10px 12px;
    border-radius: 5px;
    overflow-x: auto;
    white-space: pre-wrap;
    margin: 6px 0 10px 0;
  }}

  /* Tables */
  table {{
    width: 100%;
    border-collapse: collapse;
    margin: 5px 0 10px 0;
    font-size: 8pt;
  }}
  th {{
    background: #f1f5f9;
    color: #0f172a;
    font-weight: 700;
    text-align: left;
    padding: 4.5px 6px;
    border: 1px solid #cbd5e1;
  }}
  td {{
    padding: 4px 6px;
    border: 1px solid #e2e8f0;
    vertical-align: top;
    word-wrap: break-word;
  }}
  tr:nth-child(even) td {{ background: #fafcff; }}
  table.compact td, table.compact th {{ padding: 3.2px 5px; font-size: 7.8pt; }}
  td.num, th.num {{ text-align: right; white-space: nowrap; }}
  td.note-col {{ font-size: 7.4pt; }}
  table.subtable {{ margin: 3px 0 1px 0; font-size: 7.5pt; }}
  table.subtable td {{ padding: 2px 4px; border: 1px solid #e2e8f0; background: #ffffff !important; }}

  /* Register & Opcode Cards */
  .reg-block, .op-block {{
    border: 1px solid #cbd5e1;
    border-radius: 6px;
    padding: 7px 9px 5px 9px;
    margin: 8px 0 11px 0;
    background: #ffffff;
  }}
  .reg-hdr, .op-hdr {{
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 4px;
    padding-bottom: 4px;
    border-bottom: 1px solid #e2e8f0;
  }}
  .reg-name, .op-mnem {{
    font-size: 10.5pt;
    font-weight: 800;
    color: #0f172a;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  }}
  .reg-title {{ font-size: 9pt; font-weight: 600; color: #475569; }}
  .reg-meta {{ font-size: 7.8pt; color: #475569; }}
  .op-code {{
    background: #1e3a5f;
    color: #ffffff;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 8pt;
    font-weight: 700;
    padding: 2px 6px;
    border-radius: 4px;
    margin-right: 6px;
  }}
  .badge {{
    font-size: 7.3pt;
    font-weight: 700;
    padding: 1.5px 6px;
    border-radius: 99px;
    display: inline-block;
  }}
  .badge-ok {{ background: #dcfce7; color: #166534; }}
  .badge-warn {{ background: #fef3c7; color: #92400e; }}
  .badge-ctrl {{ background: #e0f2fe; color: #075985; }}
  .badge-paced {{ background: #fce7f3; color: #9d174d; }}

  .bf-svg {{ display: block; margin: 4px 0 4px 0; }}
  .arch-svg {{ display: block; margin: 6px 0 10px 0; }}
  .enum-list {{ color: #334155; font-size: 7.6pt; }}
  .enum-block {{ color: #334155; font-size: 7.6pt; margin-top: 2px; }}

  .two-col {{ display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }}
  .avoid-break {{ break-inside: avoid; page-break-inside: avoid; }}
  .page-break {{ page-break-before: always; break-before: page; }}
  .vec-list {{ columns: 2; column-gap: 16px; font-size: 7.7pt; }}
  .vec-list li {{ break-inside: avoid; margin-bottom: 3px; }}
</style>
</head>
<body>

<!-- ==================== COVER ==================== -->
<div class="cover">
  <div class="cover-tag">Technical Reference Manual &amp; ISA Specification</div>
  <h1>PE-256 v{esc(spec['version'])}</h1>
  <div class="cover-sub">
    Programmable Multi-Core Protocol Engine with Deterministic Slot-Paced Bit Engine, Hardware CRC/LFSR,
    Pair-Edge Monitors, Pad Ownership Isolation, and Shared Logic Analyzer
  </div>
  <div class="meta-grid">
    <div class="meta-card">
      <div class="meta-lbl">ISA Format</div>
      <div class="meta-val">16-bit · 8 Opcodes (16 SYS)</div>
    </div>
    <div class="meta-card">
      <div class="meta-lbl">Program Capacity</div>
      <div class="meta-val">256 Instrs / Core (2 KiB)</div>
    </div>
    <div class="meta-card">
      <div class="meta-lbl">Target Silicon</div>
      <div class="meta-val">IHP sg13cmos5l (TT 8×4)</div>
    </div>
    <div class="meta-card">
      <div class="meta-lbl">Signed-Off Timing</div>
      <div class="meta-val">60 MHz All Corners (63.7 MHz max)</div>
    </div>
  </div>
</div>

<div class="callout callout-amber">
  <strong>Architecture Spec vs. Released Silicon Note:</strong>
  The canonical ISA specification (<code>pe256/spec/isa_v2.json</code> v{esc(spec['version'])}) defines up to <strong>4 protocol cores</strong> (<code>CORE 0..3</code>, 9 KiB total SRAM) targeting 60–120 MHz.
  The signed-off Tiny Tapeout 8×4 silicon implementation (<code>tt_um_pe256</code>, release <code>dual5</code>) instantiates <strong>2 protocol cores</strong> (<code>CORE 0..1</code>, cleanly rejecting <code>CORE 2..3</code>) plus the shared 512×16 Logic Analyzer (<strong>5 KiB total SRAM</strong>), closing extracted timing at <strong>60 MHz</strong> across slow, typical, and fast corners (63.67 MHz max slow). Both are documented clearly below.
</div>

<div class="toc">
  <div class="toc-title">Table of Contents</div>
  <div class="toc-grid">
    <div><a href="#s1">1. Architecture Overview, Conventions &amp; Floorplan</a></div>
    <div><a href="#s8">8. Mailboxes, Stall Watchdog &amp; Quiescence</a></div>
    <div><a href="#s2">2. Top-Level Pinout &amp; Pad Ownership (OWN)</a></div>
    <div><a href="#s9">9. Shared Logic Analyzer (CORE 4)</a></div>
    <div><a href="#s3">3. Memory Architecture &amp; Whole-Word SRAM Rules</a></div>
    <div><a href="#s10">10. Host Nibble Protocol &amp; Programming Flow</a></div>
    <div><a href="#s4">4. Per-Core Registers &amp; Register Maps</a></div>
    <div><a href="#s11">11. Protocol Timing Tables &amp; Recipes</a></div>
    <div><a href="#s5">5. Configuration Registers (CFG0–CFG5)</a></div>
    <div><a href="#s12">12. Safety Invariants, Hooks &amp; Verification Vectors</a></div>
    <div><a href="#s6">6. Instruction Set Architecture (ISA) Reference</a></div>
    <div><a href="#s13">13. Silicon Implementation &amp; Signoff Summary</a></div>
    <div><a href="#s7">7. Slot-Paced Bit Engine (BE) Deep Dive</a></div>
    <div><a href="#s14">14. Appendix: Annotated Assembly Example</a></div>
  </div>
</div>

<!-- ==================== SECTION 1 ==================== -->
<h2 id="s1">1. Architecture Overview, Conventions &amp; Floorplan</h2>
<p>{esc(spec['summary'])}</p>
<p><strong>Spec Status:</strong> {esc(spec['status'])}</p>

{arch_diagram_svg()}

<h3>1.1 Design Conventions</h3>
<table class="compact">
  <thead><tr><th style="width:18%">Convention</th><th>Specification</th></tr></thead>
  <tbody>{conv_rows}</tbody>
</table>

<div class="avoid-break">
<h3>1.2 SRAM Macros &amp; Floorplan (8×4 Tile: 1724.16 × 710.64 µm)</h3>
<p><strong>Landing Register Rule:</strong> {esc(topo['rule'])}.</p>
<div class="two-col">
  <div>
    <table class="compact">
      <thead><tr><th>Macro Type</th><th>Size (µm)</th><th class="num">t_acc (ns)</th><th class="num">120M Slack</th></tr></thead>
      <tbody>
        <tr><td><code>{esc(topo['core_sram']['macro'])}</code></td><td>416.64 × 191.34</td><td class="num">{topo['core_sram']['t_access_ns']}</td><td class="num">+{topo['core_sram']['slack_at_120MHz_ns']} ns</td></tr>
        <tr><td><code>{esc(topo['la_sram']['macro'])}</code></td><td>236.80 × 191.34</td><td class="num">{topo['la_sram']['t_access_ns']}</td><td class="num">+{topo['la_sram']['slack_at_120MHz_ns']} ns</td></tr>
      </tbody>
    </table>
  </div>
  <div>
    <table class="compact">
      <thead><tr><th>Released Macro (config.json)</th><th>Instance</th><th class="num">X (µm)</th><th class="num">Y (µm)</th><th>Orient</th></tr></thead>
      <tbody>{rel_macro_rows}</tbody>
    </table>
  </div>
</div>
</div>

<!-- ==================== SECTION 2 ==================== -->
<h2 id="s2">2. Top-Level Pinout &amp; Pad Ownership (OWN)</h2>
<h3>2.1 Tiny Tapeout Interface Pins</h3>
<table class="compact">
  <thead><tr><th style="width:14%">Pin</th><th style="width:7%">Dir</th><th style="width:14%">Name</th><th>Function</th></tr></thead>
  <tbody>{pinout_html}</tbody>
</table>

<h3>2.2 Pad Ownership Matrix (<code>OWN[31:0]</code>)</h3>
<p><strong>Encoding:</strong> {esc(own['OWN'])}. Written exclusively by the host via <code>EXT OWN</code>.</p>
<div class="two-col">
  <table class="compact">
    <thead><tr><th style="width:16%">MODE</th><th>Pad Drive Behavior</th></tr></thead>
    <tbody>{own_modes_html}</tbody>
  </table>
  <table class="compact">
    <thead><tr><th style="width:24%">Signal</th><th>Exact Hardware Equation</th></tr></thead>
    <tbody>
      <tr><td><code>uio_out[p]</code></td><td><code>{esc(own['pad_out'].split('=', 1)[1].strip())}</code></td></tr>
      <tr><td><code>uio_oe[p]</code></td><td><code>{esc(own['pad_oe'].split('=', 1)[1].strip())}</code></td></tr>
    </tbody>
  </table>
</div>
<ul>
  <li><strong>Write Rule:</strong> {esc(own['write_rule'])}</li>
  <li><strong>Handoff (Break-Before-Make):</strong> {esc(own['handoff'])}</li>
  <li><strong>Non-Owner Protection:</strong> {esc(own['non_owner'])}</li>
  <li><strong>Global Snoop &amp; Short-Free Invariant:</strong> {esc(own['snoop'])}. {esc(own['invariant'])}.</li>
</ul>

<h3>2.3 Input Synchronization &amp; Glitch Filtering</h3>
<table class="compact">
  <thead><tr><th style="width:18%">Property</th><th>Specification</th></tr></thead>
  <tbody>
    <tr><td><strong>Synchronizer</strong></td><td>{esc(spec['inputs']['sync'])}</td></tr>
    <tr><td><strong>Latency</strong></td><td>{esc(spec['inputs']['latency'])}</td></tr>
    <tr><td><strong>Shared Path</strong></td><td>{esc(spec['inputs']['shared'])}</td></tr>
    <tr><td><strong>I²C Spike Filter</strong></td><td>{esc(spec['inputs']['i2c_spikes'])}</td></tr>
  </tbody>
</table>

<h3>2.4 Example Multi-Protocol Pad Allocations</h3>
<table class="compact">
  <thead><tr><th style="width:8%">Pad</th><th>Profile A: UART + SPI + I²C</th><th>Profile B: USB-LS + CAN + UART</th><th>Profile C: JTAG + SPI-Slave</th></tr></thead>
  <tbody>
    <tr><td><code>P0</code></td><td>C0 UART TX (PP)</td><td>C0 USB D+ (PP, DIFF mate)</td><td>C0 TCK (PP, K)</td></tr>
    <tr><td><code>P1</code></td><td>C0 UART RX (in)</td><td>C0 USB D− (PP, OUT_PIN)</td><td>C0 TMS (PP, SIDE_PIN)</td></tr>
    <tr><td><code>P2</code></td><td>C1 SCK (PP, K)</td><td>C1 CAN TXD (PP, REL_HI)</td><td>C0 TDI (PP)</td></tr>
    <tr><td><code>P3</code></td><td>C1 MOSI (PP)</td><td>C1 CAN RXD (in)</td><td>C0 TDO (in, FASTIN)</td></tr>
    <tr><td><code>P4</code></td><td>C1 MISO (in, FASTIN)</td><td>C2 UART TX (PP)</td><td>C1 SCK (in, CKEXT, FASTIN)</td></tr>
    <tr><td><code>P5</code></td><td>C1 CS_n (PP)</td><td>C2 UART RX (in)</td><td>C1 MOSI (in)</td></tr>
    <tr><td><code>P6</code></td><td>C2 SCL (OD, K stretch)</td><td>C3 spare / snoop</td><td>C1 MISO (PP)</td></tr>
    <tr><td><code>P7</code></td><td>C2 SDA (OD)</td><td>C3 spare / snoop</td><td>C1 CS_n (in, monitor)</td></tr>
  </tbody>
</table>

<!-- ==================== SECTION 3 ==================== -->
<h2 id="s3">3. Memory Architecture &amp; Whole-Word SRAM Rules</h2>
<p>Each core owns a private <strong>{mem['words']} × {mem['width']}-bit (2,048-byte)</strong> single-port SRAM partitioned by host-only <code>CFG5.CODE_TOP</code> (legal <code>1..128</code>, default <code>128</code>).</p>
<table class="compact">
  <thead><tr><th style="width:12%">Region</th><th style="width:20%">Word Range</th><th>Layout &amp; Protection</th></tr></thead>
  <tbody>{mem_map_rows}</tbody>
</table>

<p><strong>Byte Addressing &amp; Bounds Check:</strong> {esc(mem['byte_pointer'])}.</p>
<p><strong>Host Access:</strong> {esc(mem['host_access'])}.</p>

<h3>3.1 Whole-Word Access &amp; RMW Port Lock Rules</h3>
<table class="compact">
  <thead><tr><th style="width:18%">Operation</th><th>Exact Cycle &amp; SRAM Behavior</th></tr></thead>
  <tbody>{rmw_rows}</tbody>
</table>

<h3>3.2 Per-Core SRAM Port Priority (Highest to Lowest)</h3>
<ol>{prio_list}</ol>

<!-- ==================== SECTION 4 ==================== -->
<h2 id="s4" class="page-break">4. Per-Core Registers &amp; Register Maps</h2>
<h3>4.1 Architectural &amp; Engine State Registers</h3>
<table class="compact">
  <thead><tr><th style="width:15%">Register</th><th class="num" style="width:10%">Width</th><th style="width:10%">Reset</th><th>Description</th></tr></thead>
  <tbody>{''.join(reg_rows)}</tbody>
</table>

<div class="two-col">
  <div class="avoid-break">
    <h3>4.2 Destination Register Map (<code>DST[2:0]</code>)</h3>
    <table class="compact">
      <thead><tr><th class="num" style="width:12%">Enc</th><th>Destination (<code>LDI</code> / <code>MOV</code>)</th></tr></thead>
      <tbody>{dst_rows}</tbody>
    </table>
  </div>
  <div class="avoid-break">
    <h3>4.3 Source Register Map (<code>SRC[2:0]</code>)</h3>
    <table class="compact">
      <thead><tr><th class="num" style="width:12%">Enc</th><th>Source (<code>MOV</code>)</th></tr></thead>
      <tbody>{src_rows}</tbody>
    </table>
  </div>
</div>

<h3>4.4 Per-Core Status &amp; Control Flags</h3>
<p><strong>Composite State:</strong> <code>RUNORHOLD</code> = {esc(runorhold_desc)}.</p>
<table class="compact">
  <thead><tr><th style="width:18%">Flag</th><th>Meaning</th></tr></thead>
  <tbody>{flag_rows}</tbody>
</table>

<!-- ==================== SECTION 5 ==================== -->
<h2 id="s5" class="page-break">5. Configuration Registers (CFG0–CFG5)</h2>
<p>{esc(spec['config_regs']['access'])}</p>
{cfg_blocks}

<!-- ==================== SECTION 6 ==================== -->
<h2 id="s6" class="page-break">6. Instruction Set Architecture (ISA) Reference</h2>
<p>All instructions are <strong>16 bits wide</strong> with a 3-bit primary opcode in <code>ir[15:13]</code>, packed two per 32-bit SRAM word (<code>word = instr[2n] | (instr[2n+1] &lt;&lt; 16)</code>).</p>
<table class="compact">
  <thead><tr><th style="width:14%">Class</th><th>Execution &amp; Timing Semantics</th></tr></thead>
  <tbody>
    <tr><td><strong><code>control</code></strong></td><td>{esc(spec['instruction_format']['classes']['control'])}</td></tr>
    <tr><td><strong><code>paced</code></strong></td><td>{esc(spec['instruction_format']['classes']['paced'])}</td></tr>
  </tbody>
</table>

{opcode_blocks}

<div class="op-block avoid-break">
  <div class="op-hdr">
    <div><span class="op-code">SYS FN=11</span> <span class="op-mnem">PREFIX ARG[8:0]</span></div>
    <div><span class="badge badge-ctrl">One-shot modifier for next paced op</span></div>
  </div>
  {prefix_svg}
  <table class="compact">
    <thead><tr><th style="width:11%">Bits</th><th style="width:15%">Field</th><th>Semantics</th></tr></thead>
    <tbody>{''.join(pref_rows)}</tbody>
  </table>
</div>

<!-- ==================== SECTION 7 ==================== -->
<h2 id="s7" class="page-break">7. Slot-Paced Bit Engine (BE) Deep Dive</h2>
<table class="compact">
  <thead><tr><th style="width:24%">Subsystem</th><th>Exact Specification</th></tr></thead>
  <tbody>{be_rows}</tbody>
</table>

<h3>7.1 Standard Protocol CRC Constants (Left-Shift Galois LFSR)</h3>
<table class="compact">
  <thead><tr><th>Standard</th><th>Width</th><th>POLY</th><th>SEED</th><th>CRCINV</th><th>RES (Check)</th></tr></thead>
  <tbody>
    <tr><td>IEEE 802.3 Ethernet CRC-32</td><td>32-bit</td><td><code>0x04C11DB7</code></td><td><code>0xFFFFFFFF</code></td><td><code>1</code></td><td><code>0xC704DD7B</code></td></tr>
    <tr><td>USB CRC-16</td><td>16-bit</td><td><code>0x80050000</code></td><td><code>0xFFFF0000</code></td><td><code>1</code></td><td><code>0x800D0000</code></td></tr>
    <tr><td>USB CRC-5</td><td>5-bit</td><td><code>0x28000000</code></td><td><code>0xF8000000</code></td><td><code>1</code></td><td><code>0x60000000</code></td></tr>
    <tr><td>CAN CRC-15</td><td>15-bit</td><td><code>0x8B320000</code></td><td><code>0x00000000</code></td><td><code>0</code></td><td><code>0x00000000</code></td></tr>
  </tbody>
</table>

<h3>7.2 Bit Engine Abort Causes (<code>BESTAT[7:4]</code>)</h3>
<div class="avoid-break">
<table class="compact">
  <thead><tr><th class="num" style="width:10%">Cause</th><th>Meaning &amp; Trigger</th></tr></thead>
  <tbody>{cause_rows}</tbody>
</table>
</div>

<!-- ==================== SECTION 8 ==================== -->
<h2 id="s8" class="page-break">8. Inter-Core Mailboxes, Stall Watchdog &amp; Quiescence</h2>
<h3>8.1 Inter-Core &amp; Host Mailboxes</h3>
<table class="compact">
  <thead><tr><th style="width:16%">Aspect</th><th>Specification</th></tr></thead>
  <tbody>{mb_rows}</tbody>
</table>

<h3>8.2 Raw-Clock Stall Watchdog</h3>
<table class="compact">
  <thead><tr><th style="width:16%">Aspect</th><th>Specification</th></tr></thead>
  <tbody>{wd_rows}</tbody>
</table>

<h3>8.3 Quiescence, Commit Frontier &amp; Event Priority</h3>
<table class="compact">
  <thead><tr><th style="width:16%">Aspect</th><th>Specification</th></tr></thead>
  <tbody>{q_rows}</tbody>
</table>

<!-- ==================== SECTION 9 ==================== -->
<h2 id="s9" class="page-break">9. Shared Logic Analyzer (CORE 4)</h2>
<p>Selected via host command <code>CORE 4</code>. Uses a dedicated <code>RM_IHPSG13_1P_512x16_c2_bm_bist</code> (512 × 16-bit circular buffer). {esc(la['writes'])}.</p>

<div class="reg-block avoid-break">
  <div class="reg-hdr"><div><span class="reg-name">LA 16-bit Sample / Delta Word</span></div></div>
  {la_word_svg}
  <table class="compact">
    <thead><tr><th style="width:12%">Bits</th><th>Meaning</th></tr></thead>
    <tbody>{la_word_rows}</tbody>
  </table>
</div>

{la_cfg_blocks}

<h3>9.1 Capture Modes, Ring Buffer &amp; Readout</h3>
<ul>
  <li><strong>Change Mode:</strong> {esc(la['change_mode'])}</li>
  <li><strong>Ring Buffer:</strong> {esc(la['ring'])}</li>
  <li><strong>Control:</strong> {esc(la['control'])}</li>
  <li><strong>Readout:</strong> {esc(la['readout'])}</li>
</ul>

<!-- ==================== SECTION 10 ==================== -->
<h2 id="s10" class="page-break">10. Host Nibble Protocol &amp; Programming Flow</h2>
<ul>
  <li><strong>Handshake:</strong> {esc(hp['handshake'])}</li>
  <li><strong>Nibble Order:</strong> {esc(hp['nibble_order'])} (command nibble sent with <code>HCMD=1</code>; argument &amp; readout shift nibbles with <code>HCMD=0</code>).</li>
  <li><strong>Target Addressing:</strong> {esc(hp['target'])}</li>
  <li><strong>ARM Walker:</strong> {esc(hp['arm_walker'])}</li>
</ul>

<h3>10.1 Primary Host Commands (<code>HCMD=1</code>)</h3>
<table class="compact">
  <thead><tr><th style="width:9%">Code</th><th style="width:18%">Command</th><th class="num" style="width:12%">Arg Nibbles</th><th>Behavior</th></tr></thead>
  <tbody>{''.join(cmd_rows)}</tbody>
</table>

<h3>10.2 Extended Host Commands (<code>0xE</code> + subop nibble)</h3>
<table class="compact">
  <thead><tr><th style="width:13%">Sequence</th><th style="width:18%">Sub-Command</th><th class="num" style="width:12%">Arg Nibbles</th><th>Behavior</th></tr></thead>
  <tbody>{''.join(ext_rows)}</tbody>
</table>

<h3>10.3 Readback Register Map (<code>RCFG</code> / <code>STAT</code>)</h3>
<table class="compact">
  <thead><tr><th style="width:14%">HA[3:0] / Key</th><th>32-bit Readback Value (shifted out MS nibble first on <code>HQ[3:0]</code>)</th></tr></thead>
  <tbody>{rb_rows}</tbody>
</table>

<h3>10.4 Standard Program Load &amp; Launch Sequence</h3>
<ol>{load_steps}</ol>

<!-- ==================== SECTION 11 ==================== -->
<h2 id="s11">11. Protocol Timing Tables &amp; Recipes</h2>
<p><strong>Timing Formula:</strong> {esc(spec['timing_examples']['rule'])}.</p>
<table class="compact">
  <thead>
    <tr>
      <th>Protocol</th><th class="num">MHz</th><th class="num">DIV</th><th class="num">DELAY</th>
      <th class="num">SP</th><th class="num">Halves</th><th class="num">Clks/Bit</th><th class="num">Err</th><th>Notes</th>
    </tr>
  </thead>
  <tbody>{''.join(te_rows)}</tbody>
</table>

<h3>11.1 Protocol Implementation Paths</h3>
<table class="compact">
  <thead><tr><th style="width:14%">Protocol</th><th>Configuration &amp; Firmware Recipe</th></tr></thead>
  <tbody>{pp_rows}</tbody>
</table>

<!-- ==================== SECTION 12 ==================== -->
<h2 id="s12" class="page-break">12. Safety Invariants, Reserved Hooks &amp; Verification Vectors</h2>
<h3>12.1 Architectural Safety Invariants (S1–S8)</h3>
<table class="compact">
  <thead><tr><th style="width:18%">Invariant</th><th>Guarantee</th></tr></thead>
  <tbody>{inv_rows}</tbody>
</table>

<div class="two-col">
  <div class="avoid-break">
    <h3>12.2 Reserved Hooks (v2.x Forward Compat)</h3>
    <table class="compact">
      <thead><tr><th style="width:28%">Hook</th><th>Reserved Encodings (0 / ERR in v2.0)</th></tr></thead>
      <tbody>{hook_rows}</tbody>
    </table>
  </div>
  <div class="avoid-break">
    <h3>12.3 Assembler &amp; Static Budget Checker</h3>
    <table class="compact">
      <tbody>
        <tr><td><strong>Packing</strong></td><td><code>{esc(spec['assembler_hints']['word_packing'])}</code></td></tr>
        <tr><td><strong>Budget</strong></td><td>{esc(spec['assembler_hints']['budget_check'])}</td></tr>
      </tbody>
    </table>
  </div>
</div>

<h3>12.4 Required Verification Vectors ({len(spec['required_vectors'])} Corner &amp; Protocol Cases)</h3>
<ol class="vec-list">{vec_items}</ol>

<!-- ==================== SECTION 13 ==================== -->
<h2 id="s13" class="page-break">13. Silicon Implementation &amp; Signoff Summary (<code>dual5</code>)</h2>
<p>The signed-off Tiny Tapeout 8×4 IHP <code>sg13cmos5l</code> layout (<code>tt_um_pe256</code>) implements 2 protocol cores (2 × <code>512×32</code> SRAM) + 1 shared Logic Analyzer (1 × <code>512×16</code> SRAM) = <strong>5 KiB SRAM</strong>, 3,301 flip-flops, 0 latches, 373,318 µm² standard cells + 204,749 µm² SRAM inside the 1,724.16 × 710.64 µm tile.</p>

<div class="two-col">
  <div class="avoid-break">
    <h3>13.1 Post-Route Extracted Timing (OpenSTA + OpenRCX)</h3>
    <table class="compact">
      <thead><tr><th>Corner</th><th class="num">60 MHz Setup</th><th class="num">120 MHz Setup</th><th class="num">Hold</th></tr></thead>
      <tbody>
        <tr><td>Slow (1.08 V, 125 °C)</td><td class="num"><strong>+0.773 ns</strong></td><td class="num">−7.067 ns</td><td class="num">+0.588 ns</td></tr>
        <tr><td>Typical (1.20 V, 25 °C)</td><td class="num"><strong>+5.492 ns</strong></td><td class="num">−1.354 ns</td><td class="num">+0.268 ns</td></tr>
        <tr><td>Fast (1.32 V, −40 °C)</td><td class="num"><strong>+7.401 ns</strong></td><td class="num">+1.528 ns</td><td class="num">+0.084 ns</td></tr>
      </tbody>
    </table>
    <p style="font-size:7.6pt;color:#475569;">Slow-corner Fmax (20% I/O delay): <strong>63.67 MHz</strong>. Pre-route FastASIC <code>lsta</code> slow Fmax: 124.78 MHz.</p>
  </div>
  <div class="avoid-break">
    <h3>13.2 Formal &amp; Physical Signoff</h3>
    <table class="compact">
      <tbody>
        <tr><td><strong>TT Precheck &amp; KLayout DRC</strong></td><td>10/10 passed; 0 DRC violations (SG13CMOS5L foundry deck)</td></tr>
        <tr><td><strong>LVS &amp; PDN</strong></td><td>Netgen LVS clean; 264 SRAM supply fingers connected; worst IR drop 5.93 mV</td></tr>
        <tr><td><strong>Routing</strong></td><td>33,854 nets, 2.048 m wire, 0 TritonRoute / antenna violations</td></tr>
        <tr><td><strong>Equivalence (Yosys SAT)</strong></td><td>Direct RTL-to-routed proof over 3,288 RTL state bits + 3,301 FFs + 24 outputs + 404 SRAM pins</td></tr>
        <tr><td><strong>Gate-Level Cosim</strong></td><td>98/98 black-box protocol &amp; safety checks + 68/68 integration fixtures passed</td></tr>
      </tbody>
    </table>
  </div>
</div>

<!-- ==================== SECTION 14 ==================== -->
<h2 id="s14">14. Appendix: Annotated Assembly Example (<code>uart_tx.asm</code>)</h2>
<p>Assemble with <code>python3 pe256/sw/asm_v2.py pe256/progs/uart_tx.asm</code> to produce 32-bit packed SRAM words and the 16-bit <code>arm=</code> CRC for host loading.</p>
<pre>{esc(uart_asm.strip())}</pre>

</body>
</html>
"""


def render_pdf(html_path: Path, pdf_path: Path) -> None:
    helium = Path("/Applications/Helium.app/Contents/MacOS/Helium")
    if helium.exists():
        cmd = [
            str(helium),
            "--headless",
            "--disable-gpu",
            "--no-pdf-header-footer",
            f"--print-to-pdf={pdf_path}",
            html_path.as_uri(),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 or not pdf_path.exists():
            raise RuntimeError(f"Helium PDF render failed:\n{res.stderr}")
        return
    raise RuntimeError("No supported headless browser found to render PDF")


def main() -> None:
    html_str = build_html()
    OUT_HTML.write_text(html_str, encoding="utf-8")
    render_pdf(OUT_HTML, OUT_PDF)
    print(f"Wrote {OUT_HTML} ({OUT_HTML.stat().st_size:,} bytes)")
    print(f"Wrote {OUT_PDF} ({OUT_PDF.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
