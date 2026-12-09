#!/usr/bin/env python3
"""Check the dual-core silicon configuration and the frozen four-core architectural reference."""
import argparse
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
import zlib
from collections import Counter
from decimal import Decimal
from pathlib import Path

# Repo root (this file lives at <repo>/scripts/audit_isa_v2.py), resolved
# from __file__ so the audit works from any caller cwd and in a clone with
# an arbitrary directory name.
ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / "spec/isa_v2.json"
PINOUT_DEFAULT = ROOT / "spec/pinout_v2.md"
# Frozen 8x4 TT template lives inside the signed-off release archive; it is
# the default so a clean clone needs no sibling proto_emu checkout.
# Use --template to override with an explicit DEF file.
SIGNOFF_ZIP = ROOT / "rtl/signoff/routed-60mhz.zip"
ZIP_TEMPLATE_INNER = "physical/tt_block_8x4_pgvdd.def"
# Legacy sibling checkout (pre-freeze location); kept only as a fallback
# when --template is not given and the signoff zip is unavailable.
LEGACY_TEMPLATE = ROOT.parent / "proto_emu/tt/tech/ihp-sg13cmos5l/def/tt_block_8x4_pgvdd.def"
CORE_RAM = "RM_IHPSG13_1P_512x32_c2_bm_bist"
TRACE_RAM = "RM_IHPSG13_1P_512x16_c2_bm_bist"
PRODUCT_RAMS = Counter({CORE_RAM: 2, TRACE_RAM: 1})

# The frozen architecture and pinout describe the full four-core reference design.
REFERENCE_PLACEMENT = (
    ("C0", CORE_RAM, "48.00", "60.48"), ("C1", CORE_RAM, "1190.40", "60.48"),
    ("C2", CORE_RAM, "48.00", "446.04"), ("C3", CORE_RAM, "1190.40", "446.04"),
    ("LA", TRACE_RAM, "743.52", "257.04"),
)
PRODUCT_CONFIG = ROOT / "rtl/config.json"


def load_template_text(explicit=None):
    """Return (DEF text, source label) for the 8x4 TT template.

    Explicit --template paths win. Otherwise the frozen DEF embedded in
    rtl/signoff/routed-60mhz.zip is used, so verification needs no sibling
    checkout. A legacy sibling proto_emu path is a last-resort fallback.
    """
    if explicit is not None:
        return Path(explicit).read_text(), str(explicit)
    if SIGNOFF_ZIP.is_file():
        try:
            with zipfile.ZipFile(SIGNOFF_ZIP) as zf:
                return zf.read(ZIP_TEMPLATE_INNER).decode(), f"{SIGNOFF_ZIP}!/{ZIP_TEMPLATE_INNER}"
        except KeyError as e:
            raise ValueError(f"{SIGNOFF_ZIP} missing {ZIP_TEMPLATE_INNER}: {e}")
    if LEGACY_TEMPLATE.is_file():
        return LEGACY_TEMPLATE.read_text(), str(LEGACY_TEMPLATE)
    raise ValueError(
        f"no template: {SIGNOFF_ZIP}!/{ZIP_TEMPLATE_INNER} not found "
        f"(and no --template given, no legacy {LEGACY_TEMPLATE})")


def find_fastasic():
    """Locate the FastASIC binary for --probe-fastasic.

    Checks the repo checkout, the historic sibling checkout, then PATH.
    """
    candidates = [
        ROOT / "FastASIC" / "FastASIC",
        ROOT.parent / "FastASIC" / "FastASIC",
    ]
    for cand in candidates:
        if cand.is_file():
            return str(cand)
    found = shutil.which("FastASIC")
    if found:
        return found
    raise ValueError(
        "FastASIC not found (checked repo/FastASIC/FastASIC, "
        "sibling ../FastASIC/FastASIC and PATH). --probe-fastasic needs a "
        "FastASIC install; the frozen signoff audit (--netlist) does not.")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def ceil_div(value, divisor):
    return -(-value // divisor)


def floorplan_text(text, pdk, source="template"):
    unit = int(re.search(r"UNITS DISTANCE MICRONS (\d+) ;", text)[1])
    die = tuple(map(int, re.search(r"DIEAREA \( (\d+) (\d+) \) \( (\d+) (\d+) \)", text).groups()))
    rows = [tuple(map(int, match)) for match in re.findall(
        r"^ROW \S+ CoreSite (\d+) (\d+) (?:N|FS) DO (\d+) BY 1 STEP (\d+) 0 ;", text, re.M)]
    require(len(rows) > 1, "no placement rows found in template")
    row_height = rows[1][1] - rows[0][1]
    x0, y0, count, site_width = rows[0]
    require(all(row == (x0, y0 + i * row_height, count, site_width) for i, row in enumerate(rows)),
            "expected a regular array of CMOS5L placement rows")
    require(die == (0, 0, Decimal("1724.16") * unit, Decimal("710.64") * unit),
            f"unexpected 8x4 DIEAREA {die}")
    lef_dir = pdk / "ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/lef"
    dimensions = {}
    for macro in PRODUCT_RAMS:
        lef = (lef_dir / f"{macro}.lef").read_text()
        dims = re.search(r"\bSIZE\s+([.\d]+)\s+BY\s+([.\d]+)\s*;", lef).groups()
        dimensions[macro] = [int(Decimal(d) * unit) for d in dims]
    macros = json.loads(PRODUCT_CONFIG.read_text(), parse_float=Decimal)["MACROS"]
    placement = []
    for macro, views in macros.items():
        for name, instance in views["instances"].items():
            require(instance["orientation"] == "N", f"unexpected {name} orientation")
            placement.append((name, macro, *instance["location"]))
    require(Counter(m for _, m, _, _ in placement) == PRODUCT_RAMS, "wrong product floorplan inventory")
    bounds = []
    blocked_sites = 0
    macro_area = 0
    halo = 10 * unit
    for name, macro, xpos, ypos in placement:
        w, h = dimensions[macro]
        x, y = int(Decimal(xpos) * unit), int(Decimal(ypos) * unit)
        macro_area += w * h
        left, bottom, right, top = x - halo, y - halo, x + w + halo, y + h + halo
        require(x0 <= left < right <= x0 + count * site_width and
                y0 <= bottom < top <= y0 + len(rows) * row_height, f"{name} halo outside rows")
        # Snap outward, so a partly blocked row or site is unavailable to the placer.
        c0, c1 = (left-x0)//site_width, ceil_div(right-x0, site_width)
        r0, r1 = (bottom-y0)//row_height, ceil_div(top-y0, row_height)
        bounds.append((c0, r0, c1, r1))
        blocked_sites += (c1-c0) * (r1-r0)
    for a, b in itertools.combinations(bounds, 2):
        require(a[2] <= b[0] or b[2] <= a[0] or a[3] <= b[1] or b[3] <= a[1],
                f"site-rounded halos overlap: {a} and {b}")
    sites_left = len(rows) * count - blocked_sites
    free_area = sites_left * site_width * row_height / unit ** 2
    print(f"PASS floorplan: {len(bounds)} SRAMs, {macro_area/unit**2:.4f} um2 macro area, "
          f"{sites_left} remaining sites ({free_area:.4f} um2).")


def floorplan(template, pdk):
    # Back-compat wrapper: explicit Path still works (CLI --template).
    return floorplan_text(Path(template).read_text(), pdk, source=str(template))


def mapped_inventory(path):
    # A flat structural netlist emitted by FastASIC has one cell declaration per instance.
    verilog = re.sub(r"//[^\n]*|/\*.*?\*/", "", path.read_text(), flags=re.S)
    instances = re.findall(r"(?m)^\s*(RM_IHPSG13_\w+|sg13cmos5l_\w+)\s+\S+\s*\(", verilog)
    macros = Counter(cell for cell in instances if cell.startswith("RM_"))
    require(macros == PRODUCT_RAMS, f"{path}: expected {dict(PRODUCT_RAMS)}, saw {dict(macros)}")
    latches = [cell for cell in instances if re.match(r"sg13cmos5l_(?:dl[lh]|s?lgcp)", cell)]
    require(not latches, f"{path}: found latch or latch-based clock gate {latches[0] if latches else ''}")


def infer_probe(pdk):
    # Independent read/write enables and observable full-width outputs keep every memory live.
    ports = ["input clk", "input [2:0] we", "input [2:0] re", "input [8:0] addr", "input [31:0] d"]
    bodies = []
    for index, width in enumerate((32, 32, 16)):
        ports.append(f"output reg [{width-1}:0] q{index}")
        bodies.append(f"reg [{width-1}:0] mem{index} [0:511];\n"
                      f"always @(posedge clk)\n"
                      f"    if (we[{index}]) mem{index}[addr] <= d[{width-1}:0];\n"
                      f"    else if (re[{index}]) q{index} <= mem{index}[addr];")
    with tempfile.TemporaryDirectory(prefix="pe256-option-c-") as directory:
        source = Path(directory) / "probe.v"
        netlist = source.with_name("mapped.v")
        source.write_text("module probe(\n" + ",\n".join(ports) + "\n);\n" + "\n".join(bodies) + "\nendmodule\n")
        cmd = [find_fastasic(), "-q", "--map", "area", "--top", "probe",
               "-o", str(netlist), str(source)]
        proc = subprocess.run(cmd, text=True, capture_output=True, env={**os.environ, "PDK_ROOT": str(pdk)})
        require(proc.returncode == 0, f"FastASIC fixture failed:\n{proc.stderr}\n{proc.stdout[-2000:]}")
        require(proc.stdout.count("(1-port)") == 3, "FastASIC did not infer three single-port arrays")
        mapped_inventory(netlist)
    print("PASS FastASIC whole-word fixture: 2 x 512x32 + 1 x 512x16 single-port. Product RTL is a separate check.")


def reject_duplicate_keys(pairs):
    record = {}
    for key, value in pairs:
        require(key not in record, f"duplicate JSON key {key!r}")
        record[key] = value
    return record


def bit_range(value, width):
    match = re.fullmatch(r"\[?(\d+)(?::(\d+))?\]?", str(value))
    require(match is not None, f"invalid bit range {value!r}")
    high, low = int(match[1]), int(match[2] or match[1])
    require(0 <= low <= high < width, f"bit range {value} outside {width}-bit word")
    return high, low


def field_map(fields, width, label):
    used = 0
    for name, value in fields.items():
        high, low = bit_range(value, width)
        mask = ((1 << (high - low + 1)) - 1) << low
        require(not used & mask, f"{label}.{name} overlaps bits 0x{used & mask:X}")
        used |= mask
    require(used == (1 << width) - 1, f"{label} leaves bits 0x{((1 << width)-1) ^ used:X} undefined")


def check_reference_crc():
    # Feed logical wire-order bits to the left-shifting CRC unit and verify the actual FCS octets.
    for payload in (b"123456789", bytes(range(256)), bytes((i*29) % 256 for i in range(1514))):
        state = 0xFFFFFFFF
        for byte in payload:
            for bit in range(8):
                feedback = (state >> 31) ^ ((byte >> bit) & 1)
                state = ((state << 1) & 0xFFFFFFFF) ^ (0x04C11DB7 if feedback else 0)
        fcs = sum((((state >> (31-i)) & 1) ^ 1) << i for i in range(32))
        require(fcs == zlib.crc32(payload), "Ethernet wire FCS disagrees with zlib")


def check_layout(fields, width, name):
    field_map({key: value["bits"] for key, value in fields.items()}, width, name)
    for key, value in fields.items():
        high, low = bit_range(value["bits"], width)
        limit = 1 << (high-low+1)
        values = [int(k, 0) for k in value.get("enum", {})]
        if "const" in value:
            values.append(value["const"])
        require(all(0 <= n < limit for n in values), f"{name}.{key} enum/constant exceeds {limit-1}")


def check_readback(text, label):
    groups = re.findall(r"\{([^{}]+)\}", text)
    require(groups, f"{label}: no encoded readback layout")
    for group in groups:
        items = group.split(",")
        if "@" in group:
            fields = {}
            for item in items:
                field, location = item.split("@")
                fields[field.strip()] = location.strip()
                match = re.search(r"\[(\d+):(\d+)\]", field)
                if match:
                    hi, lo = bit_range(location.strip(), 32)
                    require(int(match[1])-int(match[2]) == hi-lo, f"{label}.{field}: width mismatch")
            field_map(fields, 32, label)
        else:
            slices = re.findall(r"\[(\d+):(\d+)\]", group)
            require(len(slices) == len(items) and sum(int(hi)-int(lo)+1 for hi,lo in slices) == 32,
                    f"{label}: compact readback width mismatch")


def check_pad_equations(ownership):
    # Parse the three conjunctions from the published OE equation. Evaluate all four owners as
    # bits in a mask, so each input tuple exercises every single-owner selection and OD reduction.
    equation = re.sub(r"\s+", "", ownership["pad_oe"])
    prefix = "uio_oe[p]=ena&("
    require(equation.startswith(prefix) and equation.endswith(")"), "unrecognized/deselection-unsafe OE equation")
    clauses = {}
    fields = {"ARMED":0, "RUNORHOLD":1, "POE":2, "POUT":3}
    for clause in equation[len(prefix):-1].split("|"):
        match = re.fullmatch(r"MODE==([123]):(.+)", clause)
        require(match is not None, f"unrecognized OWN clause {clause}")
        mode, body = int(match[1]), match[2]
        if mode == 3:
            wrapper = "ORovercoresk("
            require(body.startswith(wrapper) and body.endswith(")"), "shared OD must reduce over all cores")
            body = body[len(wrapper):-1]
        terms = []
        for atom in body.split("&"):
            atom_match = re.fullmatch(r"(~?)(ARMED|RUNORHOLD|POE|POUT)_([ck])(?:\[p\])?", atom)
            require(atom_match is not None and atom_match[3] == ("k" if mode == 3 else "c"), f"invalid OWN term {atom}")
            terms.append((fields[atom_match[2]], atom_match[1] == "~"))
        require(mode not in clauses, "duplicate OWN mode equation")
        clauses[mode] = terms
    require(set(clauses) == {1,2,3}, "missing OWN equation")
    require(re.sub(r"\s+", "", ownership["pad_out"]) == "uio_out[p]=(MODE==1)?POUT_core[p]:0",
            "unrecognized pad_out equation (OD data must be constant zero)")
    for inputs in itertools.product(range(16), repeat=4):
        armed,running,poe,pout = inputs
        drive = armed & running & poe
        for mode, terms in clauses.items():
            computed = 15
            for bit, invert in terms:
                computed &= inputs[bit] ^ (15 if invert else 0)
            expected = drive if mode == 1 else drive & ~pout
            require(computed == expected, f"unsafe OWN[{mode}] for inputs {inputs}")
    print("PASS published pad equations: 65536 four-core input combinations; global ena gates OE; OD data is zero.")


def audit_spec(spec, pdk, pinout):
    issues = []

    def record(check, detail):
        if not check:
            issues.append(detail)

    require(str(spec["version"]).startswith("2."), "expected the v2 canonical ISA")
    topology = spec["topology"]
    require(topology["cores"] == 4 and topology["core_ids"] == list(range(4)), "invalid core IDs")
    require(topology["total_sram_bytes"] == 4*512*4+512*2, "capacity must be 9216 bytes")
    actual = Counter({topology[k]["macro"]: topology[k]["count"] for k in ("core_sram", "la_sram")})
    require(actual == Counter(macro for _, macro, _, _ in REFERENCE_PLACEMENT),
            "wrong reference ISA macro inventory")
    for role in ("core_sram", "la_sram"):
        ram = topology[role]
        lef = (pdk / "ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/lef" / (ram["macro"]+".lef")).read_text()
        width, height = map(float, re.search(r"\bSIZE\s+([.\d]+)\s+BY\s+([.\d]+)\s*;", lef).groups())
        record(ram["size_um"] == [width,height] and abs(width*height-ram["area_um2"]) <= 0.11,
               f"{role} size/area differs from LEF ({width} x {height} = {width*height:.4f})")
    for key, macro, x, y in REFERENCE_PLACEMENT:
        inst = key.replace("C","core")
        match = re.search(r"(?m)^\| "+macro+r" \| "+inst+r" \| ([\d.]+) \| ([\d.]+) \|", pinout)
        record(match and [Decimal(n) for n in match.groups()] == [Decimal(x),Decimal(y)], f"{inst} pinout origin")

    fmt = spec["instruction_format"]
    require(fmt["width"] == 16 and fmt["opcode_bits"] == "15:13", "invalid instruction format")
    ops = spec["opcodes"]
    require({op["opcode"] for op in ops} == set(range(8)) and len(ops) == 8, "missing/duplicate opcode")
    require(len({op["mnemonic"] for op in ops}) == len(ops), "duplicate mnemonic")
    for op in ops:
        check_layout(op["fields"], 16, op["mnemonic"])
        require(op["fields"]["OP"].get("const") == op["opcode"] and op["fields"]["OP"]["bits"] == fmt["opcode_bits"],
                f"{op['mnemonic']}: OP and opcode disagree")
    la = spec["logic_analyser"]
    for key in ("LACFG0","LACFG1","LACFG2"):
        check_layout(la[key], 32, key)
    field_map({v["name"]: k for k,v in spec["prefix_bits"].items()}, 9, "PREFIX")
    for bits, data in spec["prefix_bits"].items():
        hi,lo = bit_range(bits,9)
        require(all(0 <= int(k,0) < 1 << (hi-lo+1) for k in data.get("enum",{})), "invalid prefix enum")
    field_map({key: key for key in la["sample_word"]}, 16, "LA sample word")
    for key, desc in spec["host_protocol"]["readback"].items():
        if "{" in desc:
            check_readback(desc, f"readback[{key}]")
    # Look up core words by their canonical register names regardless of their enclosing section.
    def entries(node):
        if isinstance(node,dict):
            for key,value in node.items():
                yield key,value
                yield from entries(value)
        elif isinstance(node,list):
            for value in node:
                yield from entries(value)

    core_cfg = {k:v for k,v in entries(spec) if re.fullmatch(r"CFG[0-5]", k) and isinstance(v,dict)}
    record(set(core_cfg) == {f"CFG{i}" for i in range(6)}, f"missing machine-readable CFG0..5 ({list(core_cfg)})")
    for key, reg in core_cfg.items():
        fields = reg.get("fields",reg)
        check_layout({k:v for k,v in fields.items() if isinstance(v,dict) and "bits" in v},32,key)
    commands = spec["host_protocol"]["commands"]
    require({int(k,0) for k in commands} == set(range(16)), "host command space mismatch")
    for key in ("regmap_dst","regmap_src"):
        require({int(k) for k in spec[key]} == set(range(8)), f"incomplete {key}")
    require({int(k) for k in spec["bit_engine"]["abort_causes"]} == set(range(16)), "abort cause space mismatch")
    print("PASS opcode/enum, prefix, LA samples/CFG, host command and readback field layouts.")

    rates = {"10BASE-T":10_000_000, "USB-LS":1_500_000, "CAN 1M":1_000_000, "CAN 500k":500_000,
             "UART 115200":115_200}
    seen = set()
    for row in spec["timing_examples"]["rows"]:
        name = row["protocol"]
        rate_name = next((key for key in rates if name.startswith(key)), None)
        clk = row["clk_MHz"]
        require(clk in (60,120), f"unknown board clock {clk}")
        if rate_name is None and not name.startswith("SPI"):
            continue
        expected = rates[rate_name] if rate_name else clk*1_000_000 / 2
        seen.add((rate_name or "SPI",clk))
        clocks = (row["DIV"]+1)*(row["DELAY"]+1)*row["halves"]
        record(clocks == row["clks_per_bit"], f"{name}@{clk}: rate formula")
        record(abs(100*(clk*1_000_000/clocks/expected-1)-row["rate_error_pct"]) < 0.001, f"{name}@{clk}: rate error")
        record(0 <= row["SP"] <= row["DELAY"], f"{name}@{clk}: sample outside cell")
        if name.startswith("USB"):
            record(row["SP"]*(row["DIV"]+1)*2 == clocks, f"{name}@{clk}: sample off center")
        if name.startswith("CAN"):
            record(row["DELAY"]+1 >= 8, f"{name}@{clk}: only {row['DELAY']+1} TQ in cited operating example")
    for name in ("10BASE-T","USB-LS","CAN 1M","SPI","UART 115200"):
        for clk in (60,120):
            record((name,clk) in seen, f"missing {name}@{clk} timing row")
    print(f"Checked {len(seen)} declared protocol/clock combinations against independent baud rates.")
    check_reference_crc()
    ids = {item["id"] for item in spec["safety_invariants"]}
    expected_ids = {"S1_ARM_WALK","S2_WP","S3_OWN","S4_SYNC","S5_WDT","S6_RELEASE","S7_EPOCH","S8_WHOLE_WORD"}
    require(expected_ids <= ids, f"missing safety declarations {expected_ids-ids}")
    check_pad_equations(spec["pin_ownership"])
    require({int(k) for k in spec["pin_ownership"]["modes"]} == set(range(4)), "ownership mode space mismatch")
    require(spec["memory"]["words"] == 512 and spec["memory"]["width"] == 32, "core word geometry")
    require(spec["registers_per_core"]["BP0"]["width"] == spec["registers_per_core"]["BP1"]["width"] == 11,
            "byte pointers must reach all 2048 private bytes")
    require((512-128)*4 >= 1518 and 2*128 == 2**spec["registers_per_core"]["PC"]["width"], "frame/code map")
    print("PASS memory capacity, safety declaration inventory and reference CRC vectors. Behavioral review is separate.")
    if issues:
        raise ValueError("\n  - " + "\n  - ".join(issues))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--spec", type=Path, default=SPEC,
                        help="ISA JSON (default: spec/isa_v2.json next to repo root)")
    parser.add_argument("--pinout", type=Path, default=PINOUT_DEFAULT,
                        help="pinout markdown (default: spec/pinout_v2.md)")
    parser.add_argument("--template", type=Path, default=None,
                        help=f"explicit 8x4 DEF template (default: {ZIP_TEMPLATE_INNER} "
                             f"inside {SIGNOFF_ZIP.name})")
    parser.add_argument("--pdk-root", type=Path,
                        default=Path(os.environ.get("PDK_ROOT", Path.home() / "ttsetup/pdk")),
                        help="PDK root containing ihp-sg13cmos5l (default: $PDK_ROOT or ~/ttsetup/pdk; "
                             "required for SRAM LEF checks)")
    parser.add_argument("--physical-only", action="store_true", help="check placement without reading the ISA")
    parser.add_argument("--probe-fastasic", action="store_true", help="map a temporary memory inference fixture")
    parser.add_argument("--netlist", type=Path, help="check actual FastASIC flat mapped design inventory")
    args = parser.parse_args()
    template_text, template_source = load_template_text(args.template)
    floorplan_text(template_text, args.pdk_root, source=template_source)
    if args.probe_fastasic:
        infer_probe(args.pdk_root)
    if args.netlist:
        mapped_inventory(args.netlist)
        print(f"PASS product mapped SRAM/latch inventory: {args.netlist}")
    if not args.physical_only:
        audit_spec(json.loads(args.spec.read_text(), object_pairs_hook=reject_duplicate_keys), args.pdk_root, args.pinout.read_text())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError) as error:
        sys.exit(f"FAIL {error}")
