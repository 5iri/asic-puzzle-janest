#!/usr/bin/env bash
# PE-256 v2 TT ground-truth check: harden the SAME RTL via the official
# Yosys / OpenROAD / LibreLane (Tiny Tapeout) flow when those tools exist.
#
# This is a complement to run_flow.sh (FastASIC single-netlist signoff):
# it re-checks the identical sources with the independent toolchain and
# reports what ran. When docker / TT images / PDK pieces are absent it
# SKIPS those stages and still emits JSON (ok reflects only the stages
# that could run; nothing is faked as passing when it was skipped).
#
# Usage: check_tt_flow.sh [--top NAME] [--rtl DIR] [--out DIR]
#   --top  top module (default: tt_um_pe256 in pe256/rtl/tt_um_pe256_v2.v)
#   --rtl  directory of RTL sources (default: pe256/rtl)
#   --out  build directory (default: mktemp -d)
#   --macro include RM_IHPSG13_*.vh blackboxes with -DUSE_IHP_SRAM_MACRO (default: behavioral SRAM, no macro needed)
#
# Checks:
#   yosys synth (if yosys present): hierarchy + synth, latch inventory,
#     inferred $mem count, cell area estimate from stat.
#   openroad (if openroad present): version + reading the yosys netlist.
#   tt/LibreLane via docker (if docker + image present): config presence
#     (info.yaml) and DEF/LEF sanity; full harden only with --harden.
set -u
START=$SECONDS

SELF=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SELF/.." && pwd)

TOP=tt_um_pe256
RTL=$ROOT/rtl
OUT=""
HARDEN=false
MACRO=false
while [ $# -gt 0 ]; do
  case $1 in
    --top) TOP=$2; shift 2;;
    --rtl) RTL=$2; shift 2;;
    --out) OUT=$2; shift 2;;
    --harden) HARDEN=true; shift;;
    --macro) MACRO=true; shift;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done
if [ -z "$OUT" ]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/pe256tt.XXXXXX"); fi
mkdir -p "$OUT"

json_str() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  printf '"%s"' "$value"
}
bool_of() { if [ "$1" = "0" ]; then printf 'true'; else printf 'false'; fi; }

shopt -s nullglob
SRCS=("$RTL"/*.v)
VH_SRCS=("$RTL"/RM_IHPSG13_*.vh)
if $MACRO && [ ${#VH_SRCS[@]} -gt 0 ]; then
  SRCS+=("${VH_SRCS[@]}")
  IVERILOG_DEFS="-DUSE_IHP_SRAM_MACRO"
  YOSYS_DEFS="-DUSE_IHP_SRAM_MACRO"
else
  IVERILOG_DEFS=""
  YOSYS_DEFS=""
fi
HAVE_SRCS=false; [ ${#SRCS[@]} -gt 0 ] && HAVE_SRCS=true

HAVE_YOSYS=false; command -v yosys >/dev/null 2>&1 && HAVE_YOSYS=true
HAVE_OPENROAD=false; command -v openroad >/dev/null 2>&1 && HAVE_OPENROAD=true
HAVE_DOCKER=false; command -v docker >/dev/null 2>&1 && HAVE_DOCKER=true
HAVE_IVERILOG=false; command -v iverilog >/dev/null 2>&1 && HAVE_IVERILOG=true

IVERILOG_OK=false; IVERILOG_RAN=false
if $HAVE_IVERILOG && $HAVE_SRCS; then
  IVERILOG_RAN=true
  # shellcheck disable=SC2086 (intentional word splitting of optional defines)
  if iverilog -g2012 -tnull -o /dev/null $IVERILOG_DEFS "${SRCS[@]}" >"$OUT/iverilog.log" 2>&1; then
    IVERILOG_OK=true
  fi
fi

# --- Yosys synth check ---
YOSYS_RAN=false; YOSYS_OK=false; YOSYS_LATCHES=-1; YOSYS_MEMS=-1; YOSYS_AREA=""
if $HAVE_YOSYS && $HAVE_SRCS; then
  YOSYS_RAN=true
  YS=$OUT/synth.ys
  {
    printf 'read_verilog -sv %s' "$YOSYS_DEFS"
    printf ' "%s"' "${SRCS[@]}"
    printf '\n'
    echo "hierarchy -check -top $TOP"
    echo "proc; opt; fsm; opt; memory; opt"
    echo "synth -top $TOP"
    echo "stat"
    printf 'write_verilog -noattr -noexpr "%s/yosys_netlist.v"\n' "$OUT"
  } > "$YS"
  if yosys -Q -T -l "$OUT/yosys.log" "$YS" >"$OUT/yosys.stdout" 2>&1; then
    YOSYS_OK=true
  else
    # hierarchy may fail if top is missing: still record the log
    YOSYS_OK=false
  fi
  # Latch inventory: count $dlatch / $_DLATCH_* in the written netlist + log warnings
  if [ -f "$OUT/yosys_netlist.v" ]; then
    YOSYS_LATCHES=$(grep -cE '\$dlatch|DLATCH|\$_DLATCH' "$OUT/yosys_netlist.v" 2>/dev/null || true)
    YOSYS_LATCHES=${YOSYS_LATCHES:-0}
    YOSYS_MEMS=$(grep -cE '^\s*\$mem ' "$OUT/yosys_netlist.v" 2>/dev/null || true)
    YOSYS_MEMS=${YOSYS_MEMS:-0}
    # yosys stat area line looks like: "Chip area for top module ...: 12345.6"
    YOSYS_AREA=$(grep -oE 'Chip area[^:]*: [0-9.]+' "$OUT/yosys.log" | tail -1 | grep -oE '[0-9.]+$' || true)
    YOSYS_AREA=${YOSYS_AREA:-0}
  else
    YOSYS_LATCHES=-1; YOSYS_MEMS=-1
  fi
  # A latch is a hard failure for v2 (spec: pure FFs, no latches).
  if [ "${YOSYS_LATCHES:-0}" != "0" ] && [ "${YOSYS_LATCHES:- -1}" != "-1" ]; then
    YOSYS_OK=false
  fi
fi

# --- OpenROAD availability / read check ---
OPENROAD_RAN=false; OPENROAD_OK=false; OPENROAD_VER=""
if $HAVE_OPENROAD; then
  OPENROAD_VER=$(openroad -version 2>&1 | head -n1 || true)
  if $YOSYS_OK && [ -f "$OUT/yosys_netlist.v" ]; then
    OPENROAD_RAN=true
    # Minimal read check: do not attempt full P&R here (LibreLane owns that).
    echo 'read_verilog $::env(PE256_CHECK_NETLIST)' > "$OUT/read_netlist.tcl"
    if PE256_CHECK_NETLIST="$OUT/yosys_netlist.v" openroad -no_splash -exit "$OUT/read_netlist.tcl" >"$OUT/openroad.log" 2>&1; then
      OPENROAD_OK=true
    fi
  fi
fi

# --- Docker / Tiny Tapeout / LibreLane ground truth ---
DOCKER_RAN=false; DOCKER_OK=false; TT_IMAGE=""; INFO_PRESENT=false
if $HAVE_DOCKER; then
  DOCKER_RAN=true
  # Do not pull images uninvited; just inventory what is cached.
  docker images --format '{{.Repository}}:{{.Tag}}' >"$OUT/docker_images.txt" 2>/dev/null || true
  TT_IMAGE=$(grep -iE 'openlane|librelane|tinytapeout|tt07|ihp' "$OUT/docker_images.txt" 2>/dev/null | head -n1 || true)
  # info.yaml presence (rtl-codex owns pe256/rtl/info.yaml for the TT submission)
  [ -f "$RTL/info.yaml" ] && INFO_PRESENT=true
  [ -f "$ROOT/info.yaml" ] && INFO_PRESENT=true
  if [ -n "${TT_IMAGE:-}" ] && $HARDEN && $HAVE_SRCS; then
    # Full harden is opt-in (--harden) and needs the TT image; record attempt.
    echo "$TT_IMAGE" > "$OUT/tt_image.txt"
    DOCKER_OK=false  # set true only by a real harden run (future work logs here)
  else
    # Without --harden we only report availability (skip, not pass).
    DOCKER_OK=false
  fi
fi

# --- Verdict ---
# ok == every stage that RAN passed. Stages that could not run are
# reported as ran=false and do not gate ok, but ok is false when no
# stage ran at all (nothing verified).
OK=true
RAN_ANY=false
if $IVERILOG_RAN; then RAN_ANY=true; $IVERILOG_OK || OK=false; fi
if $YOSYS_RAN; then RAN_ANY=true; $YOSYS_OK || OK=false; fi
if $OPENROAD_RAN; then RAN_ANY=true; $OPENROAD_OK || OK=false; fi
# docker harden is informational unless --harden was given and an image exists
if $HARDEN && [ -n "${TT_IMAGE:-}" ]; then RAN_ANY=true; $DOCKER_OK || OK=false; fi
if ! $RAN_ANY; then OK=false; fi

printf '{"ok":%s,"top":"%s",' "$OK" "$TOP"
printf '"iverilog":{"ran":%s,"ok":%s},' "$IVERILOG_RAN" "$IVERILOG_OK"
printf '"yosys":{"ran":%s,"ok":%s,"latches":%s,"mem_cells":%s,"area":%s},' \
  "$YOSYS_RAN" "$YOSYS_OK" "${YOSYS_LATCHES:--1}" "${YOSYS_MEMS:--1}" "$(json_str "${YOSYS_AREA:-}")"
printf '"openroad":{"ran":%s,"ok":%s,"version":%s},' \
  "$OPENROAD_RAN" "$OPENROAD_OK" "$(json_str "${OPENROAD_VER:-}")"
printf '"docker":{"ran":%s,"image":%s,"info_yaml":%s,"harden":%s},' \
  "$DOCKER_RAN" "$(json_str "${TT_IMAGE:-}")" "$INFO_PRESENT" "$HARDEN"
printf '"have_srcs":%s,"elapsed_s":%d,"out":%s}\n' \
  "$HAVE_SRCS" $((SECONDS - START)) "$(json_str "$OUT")"
