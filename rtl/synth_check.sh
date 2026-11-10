#!/usr/bin/env bash
# Synthesize one module for ECP5 with yosys and print the cell statistics
# (used to confirm BRAM inference: look for DP16KD vs TRELLIS_DPR16X4 / FFs).
# Usage (Git Bash, from anywhere):
#   rtl/synth_check.sh <top_module> "<param overrides>" <src files...>
#   rtl/synth_check.sh sync_fifo "DEPTH=512 DATA_W=32" rtl/src/prim/sync_fifo.v
# Output: build/synth/<top>.stat (printed) and build/synth/<top>.log
#
# Toolchain workaround: on this OSS CAD Suite build every yosys-abc call from
# synth_ecp5 fails (return code -2; same family of crash as in
# ml_fpga/rtl/build.sh). We therefore stop synth_ecp5 BEFORE LUT mapping
# (-run :map_luts). RAM inference (DP16KD / LUT-RAM) and FF mapping have already
# happened by then, so RAM and FF counts are real; LUT counts are NOT (logic is
# still generic $_AND_/$_MUX_ gates). Fix the toolchain before trusting LUTs.
set -eu
OSS_CAD="${OSS_CAD:-/c/Users/Chris/Downloads/oss-cad-suite}"
export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"

top="$1"; params="$2"; shift 2
OUT="$(cd "$(dirname "$0")/.." && pwd)/build/synth"
mkdir -p "$OUT"
# yosys is a native Windows exe: paths inside its -p script must be C:/... style
win() { cygpath -m "$1" 2>/dev/null || echo "$1"; }
srcs=""
for f in "$@"; do srcs="$srcs $(win "$f")"; done

chp=""
for kv in $params; do chp="$chp -set ${kv%%=*} ${kv#*=}"; done
[ -n "$chp" ] && chp="chparam$chp $top;"

yosys -q -l "$(win "$OUT/$top.log")" -p "read_verilog -sv $srcs; $chp synth_ecp5 -top $top -run :map_luts; tee -q -o $(win "$OUT/$top.stat") stat" > /dev/null
awk '/ cells$/{p=1} p&&/^$/{exit} p' "$OUT/$top.stat"
