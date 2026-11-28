#!/usr/bin/env bash
# PE-256 v2 gate-level cosim wrapper (pin-only TB, no dut.* peeks).
# Runs RTL sim (tb_pe256_v2 on pe256/rtl) + post-synth gate-level sim
# (same TB on the SINGLE hold-fixed netlist cells_v2_hf.v from run_flow.sh)
# with the real IHP stdcell + RM_IHPSG13 512x32/512x16 SRAM behavioral models
# (functional, zero-delay) and reports PASS/FAIL with pass counts.
# Usage: run_gl_cosim.sh [--top NAME] [--rtl DIR] [--out DIR]
# PDK at ${PDK_ROOT:-~/ttsetup/pdk}.
set -u
SELF=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SELF/../.." && pwd)
PDK=${PDK_ROOT:-$HOME/ttsetup/pdk}
REF=$PDK/ihp-sg13cmos5l/libs.ref
STD=$REF/sg13cmos5l_stdcell/verilog
SRAMV=$REF/sg13cmos5l_sram/verilog

TOP=tt_um_pe256
RTL=$ROOT/pe256/rtl
OUT=""
while [ $# -gt 0 ]; do
  case $1 in
    --top) TOP=$2; shift 2;;
    --rtl) RTL=$2; shift 2;;
    --out) OUT=$2; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done
if [ -z "$OUT" ]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/pe256v2gl.XXXXXX"); fi
mkdir -p "$OUT"

shopt -s nullglob
SRCS=("$RTL"/*.v)
[ ${#SRCS[@]} -gt 0 ] || { echo '{"ok":false,"error":"no RTL sources (rtl-codex owns pe256/rtl)"}'; exit 1; }

# 1. RTL sim (pin-only TB, must be 0 failures)
if ! iverilog -g2012 -I pe256/tb -o "$OUT/tb_rtl.vvp" pe256/tb/tb_pe256_v2.v "${SRCS[@]}" >"$OUT/rtl_compile.log" 2>&1; then
  echo '{"ok":false,"error":"rtl compile failed"}'
  exit 1
fi
if ! vvp "$OUT/tb_rtl.vvp" >"$OUT/rtl.log" 2>&1; then
  echo '{"ok":false,"error":"rtl vvp crashed"}'
  exit 1
fi
RTL_PASS=$(grep -oE 'RESULT pass=[0-9]+ fail=[0-9]+' "$OUT/rtl.log" | tail -1)
RTL_P=$(echo "$RTL_PASS" | sed -E 's/.*pass=([0-9]+).*/\1/'); RTL_P=${RTL_P:-0}
RTL_F=$(echo "$RTL_PASS" | sed -E 's/.*fail=([0-9]+).*/\1/'); RTL_F=${RTL_F:-1}
grep -q "RESULT PASS" "$OUT/rtl.log" || { echo "{\"ok\":false,\"error\":\"rtl FAIL\",\"rtl_pass\":$RTL_P,\"rtl_fail\":$RTL_F}"; exit 1; }

# 2. Fresh SINGLE-netlist via run_flow.sh (delay-mapped, hold-fixed)
FLOW_JSON=$("$SELF/run_flow.sh" --top "$TOP" --rtl "$RTL" 2>"$OUT/flow.stderr" | tail -1)
echo "$FLOW_JSON" > "$OUT/flow.json"
FLOW_OUT=$(printf '%s' "$FLOW_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin).get('out',''))")
if [ -z "$FLOW_OUT" ] || [ ! -f "$FLOW_OUT/cells_v2_hf.v" ]; then
  echo "{\"ok\":false,\"error\":\"run_flow_v2 failed\",\"rtl_pass\":$RTL_P,\"rtl_fail\":$RTL_F}"
  cat "$OUT/flow.stderr" >&2
  exit 1
fi

# 3. Gate-level compile (functional, zero-delay) + sim with real PDK models:
#    stdcell + 512x32 (x2) + 512x16 (x1) behavioral models.
for f in "$STD/sg13cmos5l_udp.v" "$STD/sg13cmos5l_stdcell.v" \
         "$SRAMV/RM_IHPSG13_1P_core_behavioral_bm_bist.v" \
         "$SRAMV/RM_IHPSG13_1P_512x32_c2_bm_bist.v" \
         "$SRAMV/RM_IHPSG13_1P_512x16_c2_bm_bist.v"; do
  [ -f "$f" ] || { echo "{\"ok\":false,\"error\":\"missing PDK model $f\",\"rtl_pass\":$RTL_P,\"rtl_fail\":$RTL_F}"; exit 1; }
done
if ! iverilog -g2012 -gno-specify -DFUNCTIONAL -I pe256/tb -o "$OUT/tb_gl.vvp" \
  "$STD/sg13cmos5l_udp.v" "$STD/sg13cmos5l_stdcell.v" \
  "$SRAMV/RM_IHPSG13_1P_core_behavioral_bm_bist.v" "$SRAMV/RM_IHPSG13_1P_512x32_c2_bm_bist.v" \
  "$SRAMV/RM_IHPSG13_1P_512x16_c2_bm_bist.v" \
  "$FLOW_OUT/cells_v2_hf.v" pe256/tb/tb_pe256_v2.v >"$OUT/gl_compile.log" 2>&1; then
  echo "{\"ok\":false,\"error\":\"gl compile failed\",\"rtl_pass\":$RTL_P,\"rtl_fail\":$RTL_F}"
  exit 1
fi
if ! vvp "$OUT/tb_gl.vvp" >"$OUT/gl.log" 2>&1; then
  echo "{\"ok\":false,\"error\":\"gl vvp crashed\",\"rtl_pass\":$RTL_P,\"rtl_fail\":$RTL_F}"
  exit 1
fi
GL_PASS=$(grep -oE 'RESULT pass=[0-9]+ fail=[0-9]+' "$OUT/gl.log" | tail -1)
GL_P=$(echo "$GL_PASS" | sed -E 's/.*pass=([0-9]+).*/\1/'); GL_P=${GL_P:-0}
GL_F=$(echo "$GL_PASS" | sed -E 's/.*fail=([0-9]+).*/\1/'); GL_F=${GL_F:-1}
OK=false; [ "$RTL_F" = "0" ] && [ "$GL_F" = "0" ] && OK=true
if $OK; then
  printf '{"ok":true,"single_netlist":true,"rtl_pass":%s,"rtl_fail":%s,"gl_pass":%s,"gl_fail":%s,"out":"%s"}\n' "$RTL_P" "$RTL_F" "$GL_P" "$GL_F" "$OUT"
  exit 0
else
  printf '{"ok":false,"single_netlist":true,"rtl_pass":%s,"rtl_fail":%s,"gl_pass":%s,"gl_fail":%s,"out":"%s"}\n' "$RTL_P" "$RTL_F" "$GL_P" "$GL_F" "$OUT"
  exit 1
fi
