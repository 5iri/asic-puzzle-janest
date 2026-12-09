#!/usr/bin/env bash
# PE-256 v2.0.4 release signoff flow (2-core + shared 512x16 LA, TT 8x4).
#
# Thin entry point over run_flow.sh (single implementation): enforces the
# SINGLE-NETLIST signoff on ONE hold-fixed routed netlist reporting area,
# slow Fmax, 0 hold, 0 conflicts, SAT equiv and audit_isa_v2.py --netlist
# (2x 512x32 + 1x 512x16, 0 latches). The accepted v2.0.4 release signs off
# at 60 MHz (120 MHz miss recorded), so the Fmax gate defaults to 60;
# pass --fmax 120 for the stretch goal. fmax_ok_120 is always reported.
#
# Usage: run_flow_v2.sh [--top NAME] [--rtl DIR] [--out DIR] [--map area|delay] [--fmax MHZ]
set -u
SELF=$(cd "$(dirname "$0")" && pwd)
HAS_FMAX=false
for a in "$@"; do [ "$a" = "--fmax" ] && HAS_FMAX=true; done
if $HAS_FMAX; then
  exec "$SELF/run_flow.sh" "$@"
else
  exec "$SELF/run_flow.sh" --fmax 60 "$@"
fi
