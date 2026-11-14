#!/usr/bin/env bash
# Run testbenches with Icarus and report PASS/FAIL per bench and parameter set.
# Usage (Git Bash, from anywhere):
#   rtl/sim/run_tests.sh               all benches, all parameter sets
#   rtl/sim/run_tests.sh sync_fifo     only that bench
# Needs OSS CAD Suite (OSS_CAD overrides its location). Outputs go to build/sim/
# (gitignored). Exit code = number of failing runs.
#
# Bench contract (same as ml_fpga):
#   - bench file rtl/sim/<dir>/<name>_tb.v, top module <name>_tb
#   - prints "ALL PASS" on success, a line containing "FAIL" on any mismatch
#   - parameters to sweep must be parameters of the TB top module; each entry in
#     PARAMS below is one run, e.g. "DEPTH=4,DATA_W=8" -> -P sync_fifo_tb.DEPTH=4 ...
#
# Adding a bench: one line in DIRS, one in FILES, optionally one in PARAMS, add to ORDER.

set -u
OSS_CAD="${OSS_CAD:-/c/Users/Chris/Downloads/oss-cad-suite}"
export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"

SIM_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SIM_DIR/../src"
OUT="$SIM_DIR/../../build/sim"
mkdir -p "$OUT"

declare -A DIRS=(
  [sync_fifo]=prim
  [bit_sync]=prim
  [reset_sync]=prim
  [bram_sdp]=prim
  [async_fifo]=prim
  [byte_frame_parser]=prim
  [sorted_insert]=prim
  [crc32_byte]=eth
  [eth_mac]=eth
)
declare -A FILES=(
  [sync_fifo]="$SRC/prim/sync_fifo.v"
  [bit_sync]="$SRC/prim/bit_sync.v"
  [reset_sync]="$SRC/prim/reset_sync.v"
  [bram_sdp]="$SRC/prim/bram_sdp.v"
  [async_fifo]="$SRC/prim/async_fifo.v"
  [byte_frame_parser]="$SRC/prim/byte_frame_parser.v"
  [sorted_insert]="$SRC/prim/sorted_insert.v"
  [crc32_byte]="$SRC/eth/crc32_byte.v"
  [eth_mac]="$SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v"
)
# space-separated parameter sets; empty or missing = run once with TB defaults
declare -A PARAMS=(
  [sync_fifo]="DEPTH=4,DATA_W=8 DEPTH=512,DATA_W=32"
  [bit_sync]="STAGES=2 STAGES=3"
  [reset_sync]="STAGES=2 STAGES=3 STAGES=4"
  [bram_sdp]="RDW_NEW=0 RDW_NEW=1 RDW_NEW=0,DEPTH=1024,DATA_W=32 RDW_NEW=1,DEPTH=1024,DATA_W=32"
  # wr faster | rd faster | near-equal non-integer ratio + phase | bigger DEPTH
  [async_fifo]="WR_HALF=4000,RD_HALF=6500 WR_HALF=7000,RD_HALF=3000 WR_HALF=5000,RD_HALF=5130,RD_PHASE=1700 DEPTH=16,WR_HALF=3300,RD_HALF=4100,RD_PHASE=900"
  [byte_frame_parser]="DROP_W=16 DROP_W=3"
  [eth_mac]="CNT_W=16 CNT_W=3"
  [sorted_insert]="N=8,KEY_W=16,ASCENDING=0 N=8,KEY_W=16,ASCENDING=1 N=4,KEY_W=5,ASCENDING=0 N=16,KEY_W=8,ASCENDING=1"
)
ORDER="sync_fifo bit_sync reset_sync bram_sdp async_fifo byte_frame_parser sorted_insert crc32_byte eth_mac"

[ $# -gt 0 ] && ORDER="$*"
fails=0
for t in $ORDER; do
    [ -n "${FILES[$t]+x}" ] || { echo "unknown bench: $t"; fails=$((fails+1)); continue; }
    tb="$SIM_DIR/${DIRS[$t]}/${t}_tb.v"
    [ -f "$tb" ] || { printf '%-28s MISSING (%s)\n' "$t" "$tb"; fails=$((fails+1)); continue; }
    sets="${PARAMS[$t]:-default}"
    for ps in $sets; do
        pflags=""
        tag="$t"
        if [ "$ps" != default ]; then
            for kv in ${ps//,/ }; do pflags="$pflags -P ${t}_tb.$kv"; done
            tag="$t[$ps]"
        fi
        name="${t}_${ps//[=,]/_}"
        log="$OUT/${name}.log"
        if ! iverilog -g2012 -Wall $pflags -s "${t}_tb" -o "$OUT/${name}.vvp" "$tb" ${FILES[$t]} > "$log" 2>&1; then
            printf '%-28s COMPILE FAIL (%s)\n' "$tag" "$log"; fails=$((fails+1)); continue
        fi
        (cd "$SIM_DIR/${DIRS[$t]}" && vvp -n "$OUT/${name}.vvp") >> "$log" 2>&1
        rc=$?
        if [ $rc -ne 0 ] || grep -q "FAIL" "$log"; then
            printf '%-28s FAIL (%s)\n' "$tag" "$log"; fails=$((fails+1))
        elif grep -q "ALL PASS" "$log"; then
            printf '%-28s pass\n' "$tag"
        else
            printf '%-28s NO RESULT (%s)\n' "$tag" "$log"; fails=$((fails+1))
        fi
    done
done
echo "$fails failing"
exit $fails
