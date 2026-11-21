#!/usr/bin/env bash
# Synthesize one module for ECP5 with yosys and print the cell statistics
# (BRAM inference: DP16KD vs TRELLIS_DPR16X4 / FFs; LUT4 count; CCU2C carry cells).
# Usage (Git Bash, from anywhere):
#   rtl/synth_check.sh <top_module> "<param overrides>" <src files...>
#   rtl/synth_check.sh sync_fifo "DEPTH=512 DATA_W=32" rtl/src/prim/sync_fifo.v
# Output: build/synth/<top>.stat (printed) and build/synth/<top>.log
#
# Toolchain workaround (root cause found 2026-11-19, OSS CAD Suite 20260920, yosys 0.69+75):
#   synth_ecp5's LUT mapping runs `abc9`, which in this build writes its netlist with the
#   experimental `write_xaiger2` backend. On Windows that backend opens the file in TEXT mode,
#   so every 0x0a byte becomes 0x0d 0x0a. AIGER is binary: the header and the AND-gate deltas
#   are corrupted, yosys-abc segfaults while reading it ("return code -2"), and on larger
#   designs the writer already trips its own check `data_start == f->tellp()` (aiger.cc).
#   Proof: stripping the CRs from a failing input.xaig makes yosys-abc read and map it.
#   Not fixable from outside (the writer asserts before ABC runs), so we replace the one
#   `abc9 -W 300` step of synth_lattice's map_luts label with the classic mapper
#   `abc -dress -lut 4:7` (= what `synth_ecp5 -noabc9` used to run; ABC gets BLIF text).
#   Cost: classic ABC is not timing/box aware, so LUT depth may be a bit worse than abc9.
#   Checked 2026-11-19 (gate-level sim of the mapped netlist with the cells_sim_ecp5.v models):
#   sync_fifo passes sync_fifo_tb; core_top (+ -nobram -nodsp) passes core_tb on 42 messages and
#   diff_dump == oracle on all 42 blocks. -nobram is needed for gate-level sim only: in this yosys
#   release DP16KD in cells_sim_ecp5.v is an empty shell (no behaviour), its outputs simulate as X.
#   Remove this when a yosys build opens the xaiger2 file in binary mode.
set -eu
OSS_CAD="${OSS_CAD:-$HOME/Downloads/oss-cad-suite}"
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

# synth_ecp5 up to map_luts, then map_luts by hand (abc instead of abc9), then the rest
map_luts="check -latchonly -assert; techmap -map +/lattice/latches_map.v; abc -dress -lut 4:7; clean"
yosys -q -l "$(win "$OUT/$top.log")" -p "read_verilog -sv $srcs; $chp synth_ecp5 -top $top -run :map_luts; $map_luts; synth_ecp5 -top $top -run map_cells:; tee -q -o $(win "$OUT/$top.stat") stat" > /dev/null
awk '/ cells$/{p=1} p&&/^$/{exit} p' "$OUT/$top.stat"
