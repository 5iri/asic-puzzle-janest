#!/usr/bin/env python3
"""Stage the frozen 60 MHz PE-256 submission package for ttihp27a custom_gds.

Extracts GDS, LEF and powered Verilog from rtl/signoff/routed-60mhz.zip,
verifies the archive manifest (sha256sums.txt) against the exact staged
bytes, and fails closed unless the staged GDS matches the frozen hash.

The staged paths are handed to TinyTapeout/tt-gds-action/custom_gds@ttihp27a
with pdk=ihp-sg13cmos5l (see .github/workflows/gds.yaml).

Usage:
  python3 scripts/prepare_tt_submission.py \
    --zip rtl/signoff/routed-60mhz.zip \
    --gds gds/tt_um_pe256.gds \
    --lef lef/tt_um_pe256.lef \
    --verilog verilog/tt_um_pe256.v

  Optional overrides:
    --expected-gds-hash <sha256>  (default: frozen 60 MHz GDS)
    --manifest <name-in-zip>      (default: sha256sums.txt)
    --info-out <path>             (also stage submission/info.yaml for inspection)

Exits non-zero on any mismatch (fail closed). Prints hashes on success.
"""
import argparse
import hashlib
import sys
import zipfile
from pathlib import Path

# Frozen 60 MHz release GDS (scorecard.json + sha256sums.txt in routed-60mhz.zip).
EXPECTED_GDS_SHA256 = "cca6f264fda908a7c44e63c316c6c56726b4101e4822098cb237f2732087fed1"

# Archive members that become the custom_gds inputs.
ARCH_GDS = "submission/tt_um_pe256.gds"
ARCH_LEF = "submission/tt_um_pe256.lef"
ARCH_VERILOG = "submission/tt_um_pe256.v"


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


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
    ap.add_argument("--gds", default="gds/tt_um_pe256.gds")
    ap.add_argument("--lef", default="lef/tt_um_pe256.lef")
    ap.add_argument("--verilog", default="verilog/tt_um_pe256.v")
    ap.add_argument("--expected-gds-hash", default=EXPECTED_GDS_SHA256)
    ap.add_argument("--manifest", default="sha256sums.txt")
    ap.add_argument("--info-out", default="")
    args = ap.parse_args()

    zip_path = Path(args.zip)
    gds_path = Path(args.gds)
    lef_path = Path(args.lef)
    verilog_path = Path(args.verilog)

    if not zip_path.is_file():
        print(f"ERROR: zip not found: {zip_path}", file=sys.stderr)
        return 2

    with zipfile.ZipFile(zip_path) as z:
        names = set(z.namelist())
        for needed in (ARCH_GDS, ARCH_LEF, ARCH_VERILOG, args.manifest):
            if needed not in names:
                print(f"ERROR: {needed} missing from {zip_path}", file=sys.stderr)
                return 2
        manifest = parse_manifest(z.read(args.manifest).decode())
        blobs = {
            ARCH_GDS: z.read(ARCH_GDS),
            ARCH_LEF: z.read(ARCH_LEF),
            ARCH_VERILOG: z.read(ARCH_VERILOG),
        }

    # 1. Verify archive manifest against exact archive bytes (before staging).
    for arch_name, data in blobs.items():
        want = manifest.get(arch_name)
        if want is None:
            print(f"ERROR: {arch_name} has no manifest entry", file=sys.stderr)
            return 2
        got = hashlib.sha256(data).hexdigest()
        if got != want.lower():
            print(
                f"ERROR: manifest mismatch for {arch_name}: "
                f"manifest={want} archive={got}",
                file=sys.stderr,
            )
            return 1

    # 2. Stage exact bytes.
    for dest, arch_name in (
        (gds_path, ARCH_GDS),
        (lef_path, ARCH_LEF),
        (verilog_path, ARCH_VERILOG),
    ):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(blobs[arch_name])

    if args.info_out:
        with zipfile.ZipFile(zip_path) as z:
            info_blob = z.read("submission/info.yaml")
        info_out = Path(args.info_out)
        info_out.parent.mkdir(parents=True, exist_ok=True)
        info_out.write_bytes(info_blob)

    # 3. Verify staged bytes match the manifest (exact staged bytes).
    staged = {
        str(gds_path): (gds_path, ARCH_GDS),
        str(lef_path): (lef_path, ARCH_LEF),
        str(verilog_path): (verilog_path, ARCH_VERILOG),
    }
    for label, (path, arch_name) in staged.items():
        got = sha256_file(path)
        want = manifest[arch_name]
        if got != want.lower():
            print(
                f"ERROR: staged file mismatch: {label} "
                f"staged={got} manifest={want}",
                file=sys.stderr,
            )
            return 1

    # 4. Freeze the expected GDS hash before handing to custom_gds.
    gds_hash = sha256_file(gds_path)
    lef_hash = sha256_file(lef_path)
    verilog_hash = sha256_file(verilog_path)
    print(f"GDS     {gds_hash}  {gds_path}")
    print(f"LEF     {lef_hash}  {lef_path}")
    print(f"VERILOG {verilog_hash}  {verilog_path}")
    print(f"expected GDS {args.expected_gds_hash}")
    if gds_hash != args.expected_gds_hash.lower():
        print(
            f"ERROR: GDS hash mismatch: staged={gds_hash} "
            f"expected={args.expected_gds_hash} (fail closed)",
            file=sys.stderr,
        )
        return 1

    print("OK: manifest verified, staged bytes match, frozen GDS hash matches")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
