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
#   - optional PRE[<name>]: shell command run once before the bench (e.g. vector generation);
#     the bench FAILs if it exits non-zero
#   - optional POST[<name>]: shell command run after EACH parameter run (e.g. diff against an oracle);
#     the run FAILs if it exits non-zero; its output is appended to the run's log
#   - parameters to sweep must be parameters of the TB top module; each entry in
#     PARAMS below is one run, e.g. "DEPTH=4,DATA_W=8" -> -P sync_fifo_tb.DEPTH=4 ...
#
# Adding a bench: one line in DIRS, one in FILES, optionally one in PARAMS, add to ORDER.

set -u
OSS_CAD="${OSS_CAD:-$HOME/Downloads/oss-cad-suite}"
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
  [uart_tx]=prim
  [uart_rx]=prim
  [crc32_byte]=eth
  [eth_mac]=eth
  [eth_udp_rx]=eth
  [rgmii_rx_phy]=eth
  [free_list]=book
  [order_store]=book
  [order_map]=book
  [level_book]=book
  [itch_parser]=itch
  [moldudp64_rx]=itch
  [book_engine]=book
  [book_engine_reject]=book
  [core]=top
  [top_v2]=top
  [top_m3]=top
  [top_scope_test]=top
  [risk_gate]=risk
  [udp_tx]=eth
  [event_formatter]=top
  [eth_mac_tx]=eth
  [rgmii_tx_phy]=eth
  [rx_to_core]=eth
  [top_v1]=top
)
declare -A FILES=(
  [sync_fifo]="$SRC/prim/sync_fifo.v"
  [bit_sync]="$SRC/prim/bit_sync.v"
  [reset_sync]="$SRC/prim/reset_sync.v"
  [bram_sdp]="$SRC/prim/bram_sdp.v"
  [async_fifo]="$SRC/prim/async_fifo.v"
  [byte_frame_parser]="$SRC/prim/byte_frame_parser.v"
  [sorted_insert]="$SRC/prim/sorted_insert.v"
  [uart_tx]="$SRC/prim/uart_tx.v"
  [uart_rx]="$SRC/prim/uart_rx.v $SRC/prim/uart_tx.v"     # test 8 = loopback from uart_tx
  [crc32_byte]="$SRC/eth/crc32_byte.v"
  [eth_mac]="$SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v"
  [eth_udp_rx]="$SRC/eth/eth_udp_rx.v"
  [rgmii_rx_phy]="$SRC/eth/rgmii_rx_phy.v $SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v"
  [free_list]="$SRC/book/free_list.v $SRC/prim/sync_fifo.v"
  [order_store]="$SRC/book/order_store.v $SRC/prim/bram_sdp.v"
  [order_map]="$SRC/book/order_map.v $SRC/prim/bram_sdp.v"
  [level_book]="$SRC/book/level_book.v"
  [itch_parser]="$SRC/itch/itch_parser.v"
  [moldudp64_rx]="$SRC/itch/moldudp64_rx.v"
  [book_engine]="$SRC/book/book_engine.v $SRC/book/order_map.v $SRC/book/free_list.v $SRC/book/order_store.v $SRC/book/level_book.v $SRC/prim/bram_sdp.v $SRC/prim/sync_fifo.v"
  [book_engine_reject]="$SRC/book/book_engine.v $SRC/book/order_map.v $SRC/book/free_list.v $SRC/book/order_store.v $SRC/book/level_book.v $SRC/prim/bram_sdp.v $SRC/prim/sync_fifo.v"
  [core]="$SRC/top/core_top.v $SRC/itch/itch_parser.v $SRC/book/book_engine.v $SRC/book/order_map.v $SRC/book/free_list.v $SRC/book/order_store.v $SRC/book/level_book.v $SRC/prim/bram_sdp.v $SRC/prim/sync_fifo.v"
  [risk_gate]="$SRC/risk/risk_gate.v"
  [udp_tx]="$SRC/eth/udp_tx.v"
  [event_formatter]="$SRC/top/event_formatter.v"
  [eth_mac_tx]="$SRC/eth/eth_mac_tx.v $SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v"     # loopback into eth_mac (RX)
  [rgmii_tx_phy]="$SRC/eth/rgmii_tx_phy.v $SRC/eth/rgmii_rx_phy.v"                  # loopback into rgmii_rx_phy
  [rx_to_core]="$SRC/eth/rx_to_core.v $SRC/prim/async_fifo.v"
  [top_v1]="$SRC/top/top_v1.v $SRC/eth/rgmii_rx_phy.v $SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v $SRC/eth/eth_udp_rx.v $SRC/itch/moldudp64_rx.v $SRC/eth/rx_to_core.v $SRC/prim/async_fifo.v $SRC/prim/ts_counter.v $SRC/top/latency_readout.v $SRC/top/event_formatter.v $SRC/eth/udp_tx.v $SRC/eth/eth_mac_tx.v $SRC/eth/rgmii_tx_phy.v $SRC/top/stats_uart.v $SRC/prim/uart_tx.v $SRC/prim/reset_sync.v $SRC/prim/bit_sync.v $SRC/top/core_top.v $SRC/itch/itch_parser.v $SRC/book/book_engine.v $SRC/book/order_map.v $SRC/book/free_list.v $SRC/book/order_store.v $SRC/book/level_book.v $SRC/prim/bram_sdp.v $SRC/prim/sync_fifo.v"
  [top_scope_test]="$SRC/top/top_scope_test.v"
  [top_m3]="$SRC/top/top_m3.v $SRC/eth/rgmii_rx_phy.v $SRC/eth/eth_mac.v $SRC/eth/crc32_byte.v $SRC/eth/eth_udp_rx.v $SRC/top/stats_uart.v $SRC/prim/uart_tx.v $SRC/prim/reset_sync.v"
  [top_v2]="$SRC/top/top_v2.v $SRC/top/replay_bram.v $SRC/prim/ts_counter.v $SRC/top/latency_readout.v $SRC/top/stats_uart.v $SRC/prim/uart_tx.v $SRC/prim/reset_sync.v $SRC/prim/bit_sync.v $SRC/top/core_top.v $SRC/itch/itch_parser.v $SRC/book/book_engine.v $SRC/book/order_map.v $SRC/book/free_list.v $SRC/book/order_store.v $SRC/book/level_book.v $SRC/prim/bram_sdp.v $SRC/prim/sync_fifo.v"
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
  [eth_udp_rx]="CNT_W=16 CNT_W=3"
  [sorted_insert]="N=8,KEY_W=16,ASCENDING=0 N=8,KEY_W=16,ASCENDING=1 N=4,KEY_W=5,ASCENDING=0 N=16,KEY_W=8,ASCENDING=1"
  [free_list]="SLOT_W=10 SLOT_W=3"
  [order_store]="SLOT_W=10 SLOT_W=4"
  # CNT_W=4 in the small config so the saturating counters actually saturate
  [order_map]="B_W=9,WAYS=4 B_W=3,WAYS=2,CNT_W=4"
  [level_book]="N=16,ASCENDING=0 N=16,ASCENDING=1 N=4,ASCENDING=0 N=4,ASCENDING=1"
  [itch_parser]="CNT_W=16 CNT_W=3"
  [moldudp64_rx]="CNT_W=16 CNT_W=3"
  # small = SLOT_W=4 (15 orders), 4 levels, 8 buckets x 2 ways: NO_SLOT, MAP_FULL and level drops all reachable
  [book_engine]="SLOT_W=10,N=16,B_W=9,WAYS=4 SLOT_W=4,N=4,B_W=3,WAYS=2,CNT_W=3"
  # stalls inside messages | full rate (1 byte/cycle: the latency numbers for the roadmap)
  [core]="GAP_PCT=30 GAP_PCT=0"
  # full rate | 3 idle cycles between messages (exercises the replay read pause)
  [top_v2]="GAP=0 GAP=3"
  [top_m3]="STEP=3"
  [top_scope_test]="MODE=0 MODE=1"
  [risk_gate]="CNT_W=16 CNT_W=3"
  [udp_tx]="PAY_LEN=32 PAY_LEN=5"
  [eth_mac_tx]="IFG=12 IFG=2"
  # reader faster (no loss) | reader much slower (heavy overflow) | 0.3 % slower, no gaps (slow drift overflow)
  [rx_to_core]="RD_HALF=3700 RD_HALF=5300 RD_HALF=4013,GAP_PCT=0"
)
# run once before the bench, from the repo root
declare -A PRE=(
  [itch_parser]="cd python && python -m tools.parser_vectors"
  [moldudp64_rx]="cd python && python -m tools.mold_vectors"
  [eth_udp_rx]="cd python && python -m tools.udp_vectors"
  [rgmii_rx_phy]="cd python && python -m tools.rgmii_vectors"
  [top_m3]="cd python && python -m tools.rgmii_vectors"
  [risk_gate]="cd python && python -m tools.risk_vectors"
  [udp_tx]="cd python && python -m tools.tx_vectors"
  [event_formatter]="cd python && python -m tools.tx_vectors"
  [top_v1]="cd python && python -m tools.v1_vectors"
  [core]="cd python && python -m tools.hexgen"
  [top_v2]="cd python && python -m tools.hexgen --n 400 --out ../build/sim/m5"
)
# run after each parameter run, from the repo root
declare -A POST=(
  [core]="cd python && python -m tools.diff_dump ../build/sim/rtl_dump.txt ../build/sim/oracle_dump.txt"
)
ORDER="sync_fifo bit_sync reset_sync bram_sdp async_fifo byte_frame_parser sorted_insert uart_tx uart_rx crc32_byte eth_mac eth_udp_rx rgmii_rx_phy free_list order_store order_map level_book itch_parser moldudp64_rx book_engine book_engine_reject core top_v2 top_m3 top_scope_test risk_gate udp_tx event_formatter eth_mac_tx rgmii_tx_phy rx_to_core top_v1"

[ $# -gt 0 ] && ORDER="$*"
fails=0
for t in $ORDER; do
    [ -n "${FILES[$t]+x}" ] || { echo "unknown bench: $t"; fails=$((fails+1)); continue; }
    tb="$SIM_DIR/${DIRS[$t]}/${t}_tb.v"
    [ -f "$tb" ] || { printf '%-28s MISSING (%s)\n' "$t" "$tb"; fails=$((fails+1)); continue; }
    if [ -n "${PRE[$t]+x}" ]; then
        if ! (cd "$SIM_DIR/../.." && eval "${PRE[$t]}") > "$OUT/${t}_pre.log" 2>&1; then
            printf '%-28s PRE-STEP FAIL (%s)\n' "$t" "$OUT/${t}_pre.log"; fails=$((fails+1)); continue
        fi
    fi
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
        if [ $rc -eq 0 ] && [ -n "${POST[$t]+x}" ]; then
            (cd "$SIM_DIR/../.." && eval "${POST[$t]}") >> "$log" 2>&1 || rc=1
        fi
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
