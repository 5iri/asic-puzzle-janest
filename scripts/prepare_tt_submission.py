#!/usr/bin/env python3
"""Stage the frozen 60 MHz PE-256 submission package for ttihp27a custom_gds.

Reads fixed members from rtl/signoff/routed-60mhz.zip, validates
sha256sums.txt and the pinned GDS digest in memory, then writes fixed file
names into one output directory. Nothing is written when validation fails.

Fixed archive members:
  submission/tt_um_pe256.gds
  submission/tt_um_pe256.lef
  submission/tt_um_pe256.v
  sha256sums.txt

Fixed outputs in OUT:
  tt_um_pe256.gds
  tt_um_pe256.lef
  tt_um_pe256.v

Handed to TinyTapeout/tt-gds-action/custom_gds@ttihp27a with
pdk=ihp-sg13cmos5l (see .github/workflows/gds.yaml).

Usage:
  python3 scripts/prepare_tt_submission.py --zip rtl/signoff/routed-60mhz.zip --out submission

Exits non-zero on any mismatch without writing files (fail closed).
"""
import argparse
import hashlib
import sys
import zipfile
from pathlib import Path

# Frozen 60 MHz release GDS (scorecard.json + sha256sums.txt in routed-60mhz.zip).
PINNED_GDS_SHA256 = "cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1"

MANIFEST_NAME = "sha256sums.txt"
ARCH_GDS = "submission/tt_um_pe256.gds"
ARCH_LEF = "submission/tt_um_pe256.lef"
ARCH_VERILOG = "submission/tt_um_pe256.v"

OUT_GDS = "tt_um_pe256.gds"
OUT_LEF = "tt_um_pe256.lef"
OUT_VERILOG = "tt_um_pe256.v"


def parse_manifest(text: str) -> dict:
    entries = {}
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 2:
            raise ValueError(f"malformed manifest line: {line!r}")
        digest, name = parts
        entries[name] = digest
    return entries


def main() -> int:
    ap = argparse.ArgumentParser(description="Stage frozen PE-256 GDS/LEF/Verilog")
    ap.add_argument("--zip", default="rtl/signoff/routed-60mhz.zip")
    ap.add_argument("--out", default="submission")
    args = ap.parse_args()

    zip_path = Path(args.zip)
    out_dir = Path(args.out)

    if not zip_path.is_file():
        print(f"ERROR: zip not found: {zip_path}", file=sys.stderr)
        return 2

    with zipfile.ZipFile(zip_path) as z:
        names = set(z.namelist())
        for needed in (ARCH_GDS, ARCH_LEF, ARCH_VERILOG, MANIFEST_NAME):
            if needed not in names:
                print(f"ERROR: {needed} missing from {zip_path}", file=sys.stderr)
                return 2
        manifest = parse_manifest(z.read(MANIFEST_NAME).decode())
        blobs = {
            ARCH_GDS: z.read(ARCH_GDS),
            ARCH_LEF: z.read(ARCH_LEF),
            ARCH_VERILOG: z.read(ARCH_VERILOG),
        }

    # Validate everything before writing anything (fail before stage).
    for arch_name, data in blobs.items():
        want = manifest.get(arch_name)
        if want is None:
            print(f"ERROR: {arch_name} has no manifest entry", file=sys.stderr)
            return 1
        got = hashlib.sha256(data).hexdigest()
        if got != want.lower():
            print(
                f"ERROR: manifest mismatch for {arch_name}: "
                f"manifest={want} archive={got}",
                file=sys.stderr,
            )
            return 1

    gds_hash = hashlib.sha256(blobs[ARCH_GDS]).hexdigest()
    if gds_hash != PINNED_GDS_SHA256:
        print(
            f"ERROR: GDS digest mismatch: archive={gds_hash} "
            f"pinned={PINNED_GDS_SHA256} (fail closed)",
            file=sys.stderr,
        )
        return 1

    # Only now write the fixed outputs into the single output directory.
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / OUT_GDS).write_bytes(blobs[ARCH_GDS])
    (out_dir / OUT_LEF).write_bytes(blobs[ARCH_LEF])
    (out_dir / OUT_VERILOG).write_bytes(blobs[ARCH_VERILOG])

    lef_hash = hashlib.sha256(blobs[ARCH_LEF]).hexdigest()
    verilog_hash = hashlib.sha256(blobs[ARCH_VERILOG]).hexdigest()
    print(f"GDS     {gds_hash}  {out_dir / OUT_GDS}")
    print(f"LEF     {lef_hash}  {out_dir / OUT_LEF}")
    print(f"VERILOG {verilog_hash}  {out_dir / OUT_VERILOG}")
    print("OK: manifest and pinned GDS digest verified before stage")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
