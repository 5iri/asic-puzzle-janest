#!/usr/bin/env bash
# Single-command PE-256 v2 build, verification & KLayout GDS render script.
#
# Modes:
#   --fastasic (default) : Run FastASIC end-to-end (RTL -> synth + Lean rule resizer
#                          -> fastpnr 8x4 TT tile + 3 SRAMs -> lsta SPEF -> GDS + KLayout PNGs)
#   --signoff            : Check the frozen signed-off TT layout zip
#                          (pe256/rtl/signoff/routed-60mhz.zip) -> GDS + KLayout PNGs.
#                          Extracts, hash-checks, renders and simulates; does not rebuild.
#
# Usage: ./pe256/build.sh [options]
#   --fastasic | --signoff   build backend (default: --fastasic)
#   --map delay|area         FastASIC mapping goal (default: delay)
#   --threads N              fastpnr detailed-routing threads (default: 8)
#   --skip-sim               skip 12-program protocol simulator suite
#   --skip-gl                skip post-route/post-synth gate-level cosim
#   --drc                    run IHP KLayout maximal DRC (FastASIC mode)
#   --lvs                    run IHP KLayout LVS (FastASIC mode)
#   --open                   open KLayout GUI (if installed) or rendered PNGs
#   --out DIR                output directory (default: pe256/build)
set -euo pipefail

SELF=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SELF/.." && pwd)
OUT="$SELF/build"
MODE=fastasic
MAP=delay
THREADS=8
OPEN=0
SKIP_SIM=0
SKIP_GL=0
DO_DRC=0
DO_LVS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --fastasic) MODE=fastasic; shift ;;
    --signoff)  MODE=signoff; shift ;;
    --map)      MAP=$2; shift 2 ;;
    --threads|-j) THREADS=$2; shift 2 ;;
    --skip-sim) SKIP_SIM=1; shift ;;
    --skip-gl)  SKIP_GL=1; shift ;;
    --drc)      DO_DRC=1; shift ;;
    --lvs)      DO_LVS=1; shift ;;
    --open)     OPEN=1; shift ;;
    --out)      OUT=$2; shift 2 ;;
    -h|--help)  sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

PDK=${PDK_ROOT:-$HOME/ttsetup/pdk}
KLAYOUT_PY=${KLAYOUT_PY:-$HOME/ttsetup/venv/bin/python3}
STD="$PDK/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog"
SRAMV="$PDK/ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/verilog"
mkdir -p "$OUT"

if [ "$SKIP_SIM" -eq 0 ]; then
  echo "==> [1/4] Protocol assembler & wire-clock simulator suite (12 programs, 38 checks @ 60 & 120 MHz)"
  (cd "$ROOT" && python3 "$SELF/progs/run_tests_v2.py") | tail -n 15
fi

if [ "$MODE" = fastasic ]; then
  echo "==> [2/4] FastASIC full flow (RTL -> synth -> 8x4 TT PnR -> SPEF STA -> KLayout GDS/PNG)"
  FLOW_ARGS=(--map "$MAP" --threads "$THREADS" --out "$OUT")
  [ "$DO_DRC" -eq 1 ] && FLOW_ARGS+=(--drc)
  [ "$DO_LVS" -eq 1 ] && FLOW_ARGS+=(--lvs)
  "$ROOT/FastASIC/tools/fastflow.sh" "$SELF/rtl/config.json" "${FLOW_ARGS[@]}"
  NETLIST="$OUT/tt_um_pe256.cells.v"
  GDS="$OUT/tt_um_pe256.gds"
  PNG="$OUT/tt_um_pe256.png"
  ZOOM="$OUT/tt_um_pe256.zoom.png"
  python3 "$SELF/scripts/audit_isa_v2.py" --netlist "$NETLIST"
else
  echo "==> [2/4] Extract signed-off TT LibreLane GDS/LEF/netlist & run ISA/netlist audit"
  ZIP="$SELF/rtl/signoff/routed-60mhz.zip"
  unzip -q -o -j "$ZIP" \
    submission/tt_um_pe256.gds \
    submission/tt_um_pe256.lef \
    netlist/tt_um_pe256.nl.v \
    submission/info.yaml \
    scorecard.json \
    reports/tt-precheck/results.md \
    -d "$OUT/"
  (
    cd "$OUT"
    python3 - <<'PY' | shasum -a 256 -c
import json
from pathlib import Path

score = json.loads(Path("scorecard.json").read_text())
print(score["GDS_SHA256"], " tt_um_pe256.gds")
print(score["functional_netlist_SHA256"], " tt_um_pe256.nl.v")
PY
  )
  python3 "$SELF/scripts/audit_isa_v2.py" --netlist "$OUT/tt_um_pe256.nl.v"
  NETLIST="$OUT/tt_um_pe256.nl.v"
  GDS="$OUT/tt_um_pe256.gds"
  PNG="$OUT/tt_um_pe256.png"
  ZOOM="$OUT/tt_um_pe256.zoom.png"

  echo "==> [4/4] Render high-res KLayout full-die & zoom PNGs"
  "$KLAYOUT_PY" - "$PDK" "$GDS" "$PNG" "$ZOOM" <<'PY'
import os, sys
import klayout.db as db
import klayout.lay as lay

pdk_root, gds_path, out_png, out_zoom = sys.argv[1:5]
tech = os.path.join(pdk_root, "ihp-sg13cmos5l/libs.tech/klayout/tech")

layout = db.Layout()
layout.read(gds_path)
top = layout.top_cell()
b = top.dbbox()
print(f"GDS {top.name}: {b.width():.2f} x {b.height():.2f} um, {sum(1 for _ in top.each_inst())} top instances")

lv = lay.LayoutView()
lv.load_layout(gds_path, True)
lv.load_layer_props(os.path.join(tech, "sg13cmos5l.lyp"))
lv.max_hier()
lv.set_config("background-color", "#0d1117")
lv.set_config("grid-visible", "false")
lv.set_config("text-visible", "false")
lv.zoom_fit()
lv.save_image_with_options(out_png, 2600, 1200, 0, 2, 0, db.DBox(), False)
lv.save_image_with_options(out_zoom, 2400, 1800, 0, 2, 0, db.DBox(680.0, 320.0, 1020.0, 575.0), False)
print(f"PNGs -> {out_png}, {out_zoom}")
PY
fi

echo "==> [3/4] Black-box RTL & IHP gate-level cosim"
iverilog -g2012 -I "$SELF/tb" -o "$OUT/tb_rtl.vvp" \
  "$SELF/rtl/tt_um_pe256_v2.v" "$SELF/rtl/"pe256_*_v2.v "$SELF/rtl/"pe256_sram_*.v \
  "$SELF/tb/tb_pe256_v2.v"
vvp "$OUT/tb_rtl.vvp" > "$OUT/rtl.log"
grep -q "RESULT PASS" "$OUT/rtl.log" || { tail -n 20 "$OUT/rtl.log" >&2; exit 1; }
echo "  RTL:  $(grep -oE 'RESULT pass=[0-9]+ fail=[0-9]+' "$OUT/rtl.log" | tail -1)"

if [ "$SKIP_GL" -eq 0 ]; then
  iverilog -g2012 -gno-specify -DFUNCTIONAL -I "$SELF/tb" -o "$OUT/tb_gl.vvp" \
    "$STD/sg13cmos5l_udp.v" "$STD/sg13cmos5l_stdcell.v" \
    "$SRAMV/RM_IHPSG13_1P_core_behavioral_bm_bist.v" \
    "$SRAMV/RM_IHPSG13_1P_512x32_c2_bm_bist.v" \
    "$SRAMV/RM_IHPSG13_1P_512x16_c2_bm_bist.v" \
    "$NETLIST" "$SELF/tb/tb_pe256_v2.v"
  vvp "$OUT/tb_gl.vvp" > "$OUT/gl.log"
  grep -q "RESULT PASS" "$OUT/gl.log" || { tail -n 20 "$OUT/gl.log" >&2; exit 1; }
  echo "  GATE: $(grep -oE 'RESULT pass=[0-9]+ fail=[0-9]+' "$OUT/gl.log" | tail -1)"
fi

if [ "$OPEN" -eq 1 ]; then
  if [ -x /Applications/klayout.app/Contents/MacOS/klayout ]; then
    /Applications/klayout.app/Contents/MacOS/klayout \
      -l "$PDK/ihp-sg13cmos5l/libs.tech/klayout/tech/sg13cmos5l.lyp" \
      "$GDS" &
  elif command -v open >/dev/null 2>&1; then
    open "$PNG" "$ZOOM"
  fi
fi

echo "==> DONE ($MODE): $GDS"
