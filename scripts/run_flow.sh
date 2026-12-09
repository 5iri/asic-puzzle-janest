#!/usr/bin/env bash
# PE-256 v2 single-netlist signoff flow.
#
# Synthesizes the RTL ONCE (delay map), SAT-proves it, hold-fixes it,
# times it at the slow corner, routes it with fastpnr -droute, and audits
# the ONE hold-fixed netlist (3x 1P SRAM: 2x512x32 + 1x512x16, 0 latches). No dual-netlist:
# the same cells_v2_hf.v file reports cell area, slow Fmax, hold, routing,
# SAT equiv and the audit inventory.
#
# Usage: run_flow.sh [--top NAME] [--rtl DIR] [--out DIR] [--map area|delay] [--fmax MHZ]
#   --top  top module (default: tt_um_pe256 in pe256/rtl/tt_um_pe256_v2.v)
#   --rtl  directory of RTL sources (default: pe256/rtl)
#   --out  build directory (default: mktemp -d)
#   --map  FastASIC mapping: delay (default, closes 120 MHz) or area
#   --fmax signoff Fmax gate in MHz (default: 120). The accepted v2.0.4
#          release signs off at 60 MHz (120 MHz miss recorded), so
#          run_flow_v2.sh passes --fmax 60; fmax_ok_120 is always reported.
#
# Tools: ./FastASIC/{FastASIC,lsta,fastpnr}, PDK at ${PDK_ROOT:-~/ttsetup/pdk}.
# Audit: pe256/scripts/audit_isa_v2.py --netlist (3x 1P SRAM, 0 latches; NOTE: audit script still encodes 4+1 floorplan - lead to update).
set -u
START=$SECONDS

SELF=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SELF/../.." && pwd)
FA=$ROOT/FastASIC/FastASIC
LSTA=$ROOT/FastASIC/lsta
PNR=$ROOT/FastASIC/fastpnr
AUDIT=$SELF/audit_isa_v2.py
PDK=${PDK_ROOT:-$HOME/ttsetup/pdk}
REF=$PDK/ihp-sg13cmos5l/libs.ref
STDCELL_SLOW=$REF/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_slow_1p08V_125C.lib

TOP=tt_um_pe256
RTL=$ROOT/pe256/rtl
OUT=""
FAMAP=delay
FMAX_TGT=120
while [ $# -gt 0 ]; do
  case $1 in
    --top) TOP=$2; shift 2;;
    --rtl) RTL=$2; shift 2;;
    --out) OUT=$2; shift 2;;
    --map) FAMAP=$2; shift 2;;
    --fmax) FMAX_TGT=$2; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done
if [ -z "$OUT" ]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/pe256v2flow.XXXXXX"); fi
mkdir -p "$OUT"

json_str() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }
fail() { # fail <error>: emit JSON and exit 1
  printf '{"ok":%s,"single_netlist":%s,"error":%s,"elapsed_s":%d}\n' \
    "false" "true" "$(json_str "$1")" $((SECONDS - START))
  exit 1
}

shopt -s nullglob
SRCS=("$RTL"/*.v)
[ ${#SRCS[@]} -gt 0 ] || fail "no RTL sources in $RTL (rtl-codex owns pe256/rtl)"
[ -x "$FA" ]   || fail "missing $FA (run make in FastASIC/)"
[ -x "$LSTA" ] || fail "missing $LSTA"
[ -x "$PNR" ]  || fail "missing $PNR"
[ -f "$STDCELL_SLOW" ] || fail "missing slow stdcell lib (PDK_ROOT=$PDK)"
[ -f "$AUDIT" ] || fail "missing audit script $AUDIT"

# 1. iverilog smoke compile of the RTL (elaboration only).
if iverilog -g2012 -tnull -o /dev/null "${SRCS[@]}" >"$OUT/iverilog.log" 2>&1; then
  IVERILOG=true
else
  IVERILOG=false
fi

# 2. Synthesize ONCE. The installed FastASIC CLI accepts ONE source file,
#    so concatenate the RTL into $OUT/rtl.v first (multi-file argv exits
#    with usage). FastASIC's default --equiv-method sat prints
#    "original vs cells: PASS (SAT proof...)" on success.
TOPARG=false
if grep -lE "module[[:space:]]+$TOP[(#; ]" "${SRCS[@]}" >/dev/null 2>&1; then
  TOPARG=true
fi
cat "${SRCS[@]}" >"$OUT/rtl.v"
if $TOPARG; then
  "$FA" -q --map "$FAMAP" --top "$TOP" -o "$OUT/cells_v2.v" "$OUT/rtl.v" >"$OUT/synth.log" 2>&1
else
  "$FA" -q --map "$FAMAP" -o "$OUT/cells_v2.v" "$OUT/rtl.v" >"$OUT/synth.log" 2>&1
fi
[ $? -eq 0 ] || fail "synth failed (see $OUT/synth.log)"
CELL_AREA=$(grep -oE '^Area: [0-9.]+' "$OUT/synth.log" | awk '{print $2}')
CELL_AREA=${CELL_AREA:-0}
SAT=false; grep -q 'original vs cells: PASS (SAT proof' "$OUT/synth.log" && SAT=true

# 3. 1P-SRAM inventory of the SINGLE netlist: expect exactly
#    2x RM_IHPSG13_1P_512x32 + 1x RM_IHPSG13_1P_512x16 (2-core v2.0.4, 5 KB).
MACROS=$(grep -oE 'RM_IHPSG13_[A-Za-z0-9_]+' "$OUT/cells_v2.v" 2>/dev/null | sort | uniq -c | awk '{print $2":"$1}' | tr '\n' ' ')
N32=$(grep -oE 'RM_IHPSG13_1P_512x32_c2_bm_bist' "$OUT/cells_v2.v" 2>/dev/null | wc -l | tr -d ' ')
N16=$(grep -oE 'RM_IHPSG13_1P_512x16_c2_bm_bist' "$OUT/cells_v2.v" 2>/dev/null | wc -l | tr -d ' ')
SRAM1P=false
[ "${N32:-0}" = "2" ] && [ "${N16:-0}" = "1" ] && SRAM1P=true
LIBS=(-lib "$STDCELL_SLOW")
for m in $(grep -oE 'RM_IHPSG13_[A-Za-z0-9_]+' "$OUT/cells_v2.v" 2>/dev/null | sort -u); do
  f=$REF/sg13cmos5l_sram/lib/${m}_slow_1p08V_125C.lib
  [ -f "$f" ] || f=$(ls "$REF"/sg13cmos5l_sram/lib/${m}_slow_*.lib 2>/dev/null | head -n1)
  [ -n "${f:-}" ] && [ -f "$f" ] && LIBS+=(-lib "$f")
done

# 4. Post-synth hold fix on the SINGLE netlist (same two-stage recipe as v1):
#    pin-level holdfix.py on A_ADDR/A_DIN escalated 1..3 until slow hold clean,
#    then path-based holdfix2.py (no-op when clean).
HOLDFIX=$SELF/holdfix.py
HOLDFIX2=$SELF/holdfix2.py
DLYCELL=sg13cmos5l_dlygate4sd3_1
HOLD_STAGES=0; HOLD_DLY=0; HOLD_APPLIED=false
HOLD_PINS="A_ADDR,A_DIN"
fix_net() { # $1 = in, $2 = out, $3 = stages
  if grep -q 'RM_IHPSG13_' "$1" && [ -f "$HOLDFIX" ]; then
    if python3 "$HOLDFIX" "$1" "$2" "$DLYCELL" "$3" "$HOLD_PINS" >"$OUT/holdfix.log" 2>&1; then
      return 0
    fi
    echo "holdfix(N=$3) failed, using un-fixed netlist" >&2
  fi
  cp "$1" "$2"
}
try_hold() { # escalate 1..3 stages until lsta slow hold is clean
  local n
  for n in 1 2 3; do
    fix_net "$OUT/cells_v2.v" "$OUT/cells_v2_hf.v" "$n"
    if "$LSTA" -q "${LIBS[@]}" "$OUT/cells_v2_hf.v" >"$OUT/lsta_try_$n.log" 2>&1; then
      if [ "$(awk '/^  hold/ {print $5}' "$OUT/lsta_try_$n.log")" = "0" ]; then
        echo "$n"; return 0
      fi
    fi
  done
  echo "0"; return 1
}
NSTAGES=0
HAS_SRAM=false; grep -q 'RM_IHPSG13_' "$OUT/cells_v2.v" 2>/dev/null && HAS_SRAM=true
if $HAS_SRAM && [ -f "$HOLDFIX" ]; then
  NSTAGES=$(try_hold) || NSTAGES=0
fi
if [ "$NSTAGES" != "0" ]; then
  HOLD_APPLIED=true; HOLD_STAGES=$NSTAGES
  HOLD_DLY=$(grep -oE 'inserted [0-9]+' "$OUT/holdfix.log" | awk '{print $2}')
  HOLD_DLY=${HOLD_DLY:-0}
  if [ -f "$HOLDFIX2" ]; then
    H2LIBS=()
    _k=0
    for _a in "${LIBS[@]}"; do
      _k=$((_k+1))
      if [ "$_a" = "-lib" ]; then continue; fi
      H2LIBS+=(--lib "$_a")
    done
    python3 "$HOLDFIX2" "$OUT/cells_v2_hf.v" "$OUT/cells_v2_hf.v" \
      --cell "$DLYCELL" --lsta "$LSTA" "${H2LIBS[@]}" >"$OUT/holdfix2.log" 2>&1 || true
  fi
else
  cp "$OUT/cells_v2.v" "$OUT/cells_v2_hf.v"
fi

# 5. lsta at the slow corner on the ONE hold-fixed netlist (signoff).
FMAX=0; HOLD_VIOL=-1
if "$LSTA" -q "${LIBS[@]}" "$OUT/cells_v2_hf.v" >"$OUT/lsta_slow.log" 2>&1; then
  FMAX=$(grep -oE 'Fmax [0-9.]+ MHz' "$OUT/lsta_slow.log" | awk '{print $2}'); FMAX=${FMAX:-0}
  HOLD_VIOL=$(awk '/^  hold/ {print $5}' "$OUT/lsta_slow.log"); HOLD_VIOL=${HOLD_VIOL:--1}
fi
HOLD_OK=false; [ "$HOLD_VIOL" = "0" ] && HOLD_OK=true
FMAX_OK=false; python3 -c "import sys; sys.exit(0 if float('$FMAX')>=float('$FMAX_TGT') else 1)" 2>/dev/null && FMAX_OK=true
FMAX_OK120=false; python3 -c "import sys; sys.exit(0 if float('$FMAX')>=120 else 1)" 2>/dev/null && FMAX_OK120=true

# 6. fastpnr detailed route of the SAME netlist. Recipe (-util 0.21
#    -adjust 0.20 -density 0.5) verified clean on the 2-core netlist
#    (43k cells, 3 SRAMs): 0 conflicts, 0 unconnected, 0 pins w/o access.
#    (The TT 8x4 floorplan itself is checked by audit_isa_v2.py, not by the
#    routed DEF die size.)
DIE_AREA=0; ROUTED=false
if "$PNR" -util 0.21 -adjust 0.20 -density 0.5 -j 4 -droute -o "$OUT/routed.def" "$OUT/cells_v2_hf.v" >"$OUT/fastpnr.log" 2>&1; then
  read -r DW DH < <(awk '/^Die/ {print $2, $4}' "$OUT/fastpnr.log")
  if [ -n "${DW:-}" ] && [ -n "${DH:-}" ]; then
    DIE_AREA=$(awk -v w="$DW" -v h="$DH" 'BEGIN{printf "%.2f", w*h}')
  fi
  if grep -q '0 conflicts, 0 unconnected nets' "$OUT/fastpnr.log" && \
     grep -q '0 pins without access' "$OUT/fastpnr.log"; then
    ROUTED=true
  fi
fi

# 7. audit_isa_v2.py on the SAME netlist: 2x 512x32 + 1x 512x16 + 0 latches +
# floorplan. --physical-only skips the ISA JSON content checks (spec/ owned
# by the spec team; v2.0.4 RTL is 2-core while isa_v2.json still says 4).
AUDIT_OK=false; AUDIT_LOG="$OUT/audit.log"
if python3 "$AUDIT" --physical-only --netlist "$OUT/cells_v2_hf.v" >"$AUDIT_LOG" 2>&1; then
  AUDIT_OK=true
else
  AUDIT_OK=false
fi

# 8. Compact single-netlist JSON scorecard on stdout (logs stay in $OUT).
MACJSON=$(printf '%s' "$MACROS" | awk 'NF{for(i=1;i<=NF;i++) printf "%s\"%s\"", (i>1?",":""), $i}')
OK=false
if $IVERILOG && $SAT && $SRAM1P && $HOLD_OK && $ROUTED && $FMAX_OK && $AUDIT_OK; then OK=true; fi
printf '{"ok":%s,"single_netlist":%s,"top":"%s","map":"%s",' \
  "$OK" "true" "$TOP" "$FAMAP"
printf '"iverilog_ok":%s,"sat_equiv":%s,' "$IVERILOG" "$SAT"
printf '"sram_1p":%s,"sram_512x32":%s,"sram_512x16":%s,"sram_macros":[%s],"audit_ok":%s,' \
  "$SRAM1P" "${N32:-0}" "${N16:-0}" "$MACJSON" "$AUDIT_OK"
printf '"cell_area_um2":%s,"die_area_um2":%s,' "$CELL_AREA" "$DIE_AREA"
printf '"slow_fmax_mhz":%s,"fmax_target_mhz":%s,"fmax_ok":%s,"fmax_ok_120":%s,"hold_violations":%s,"hold_ok":%s,"holdfix_applied":%s,"holdfix_stages":%s,"holdfix_dly":%s,' \
  "$FMAX" "$FMAX_TGT" "$FMAX_OK" "$FMAX_OK120" "$HOLD_VIOL" "$HOLD_OK" "$HOLD_APPLIED" "$HOLD_STAGES" "$HOLD_DLY"
printf '"routed_ok":%s,"netlist":"%s","elapsed_s":%d,"out":%s}\n' \
  "$ROUTED" "cells_v2_hf.v" $((SECONDS - START)) "$(json_str "$OUT")"
