#!/usr/bin/env bash
# Bitstream for the Colorlight 5A-75B v8.2: yosys -> nextpnr-ecp5 -> ecppack
# Usage (Git Bash, from anywhere):
#   rtl/build/build.sh <top> ["PARAM=val ..."] [src files...]
#   rtl/build/build.sh top_m3 "STEP=1"
#   rtl/build/build.sh top_v1
#   CORE_MHZ=20 rtl/build/build.sh top_v2 "N=8"     core clock other than 125 MHz: regenerates the PLL (ecppll),
#                                                   sets CORE_HZ to match and uses it as the nextpnr target
# Without src files the list is taken from rtl/sim/run_tests.sh (FILES[<top>]) plus rtl/src/top/pll_core.v.
# Output in build/<top>/: <top>.json, <top>.config, <top>.bit, yosys.log, nextpnr.log, report.json (Fmax per clock)
# Load into SRAM (not flash) while experimenting:  openFPGALoader -c <your cable> build/<top>/<top>.bit
#
# LUT mapping uses `abc`, not synth_ecp5's default `abc9`: abc9 crashes with this OSS CAD Suite build on Windows
# (cause and evidence in rtl/synth_check.sh). Everything else is the stock synth_ecp5 script.
set -eu
OSS_CAD="${OSS_CAD:-$HOME/Downloads/oss-cad-suite}"
export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LPF="$ROOT/rtl/board/colorlight_5a75b_v82.lpf"
FREQ_MHZ="${FREQ_MHZ:-125}"            # nextpnr target for clocks without a FREQUENCY constraint (the PLL output)

top="$1"; params="${2:-}"; shift; [ $# -gt 0 ] && shift
win() { cygpath -m "$1" 2>/dev/null || echo "$1"; }

if [ $# -eq 0 ]; then
    line=$(sed -n "s/^  \[$top\]=\"\(\$SRC.*\)\"\$/\1/p" "$ROOT/rtl/sim/run_tests.sh")
    [ -n "$line" ] || { echo "no FILES[$top] in run_tests.sh; pass the sources"; exit 1; }
    set -- $(echo "$line" | sed "s|\$SRC|$ROOT/rtl/src|g")
    grep -q "pll_core" "$ROOT/rtl/src/top/$top.v" 2>/dev/null && set -- "$@" "$ROOT/rtl/src/top/pll_core.v"
fi
if [ -n "${CORE_MHZ:-}" ]; then
    # replace the fixed 125 MHz PLL by one generated for CORE_MHZ; CORE_HZ must match it (it sets the UART divisor,
    # the stats period and the replay autostart)
    mkdir -p "$ROOT/build/$top"
    ecppll -i 25 -o "$CORE_MHZ" -n pll_core -f "$(win "$ROOT/build/$top/pll_core.gen.v")" > "$ROOT/build/$top/ecppll.log" 2>&1 \
        || { echo "ecppll cannot make $CORE_MHZ MHz from 25 MHz:"; tail -3 "$ROOT/build/$top/ecppll.log"; exit 1; }
    keep=(); for f in "$@"; do case "$f" in */pll_core.v) ;; *) keep+=("$f") ;; esac; done
    set -- "${keep[@]}" "$ROOT/build/$top/pll_core.gen.v"
    params="$params CORE_HZ=$(awk "BEGIN{printf \"%d\", $CORE_MHZ*1000000}")"
    FREQ_MHZ="$CORE_MHZ"                  # the nextpnr target follows the core clock
fi
srcs=""; for f in "$@"; do srcs="$srcs $(win "$f")"; done

OUT="$ROOT/build/$top"; mkdir -p "$OUT"
chp=""; for kv in $params; do chp="$chp -set ${kv%%=*} ${kv#*=}"; done
[ -n "$chp" ] && chp="chparam$chp $top;"

echo "== yosys ($top $params)"
map_luts="check -latchonly -assert; techmap -map +/lattice/latches_map.v; abc -dress -lut 4:7; clean"
yosys -q -l "$(win "$OUT/yosys.log")" -p "read_verilog -sv $srcs; $chp \
    synth_ecp5 -top $top -run :map_luts; $map_luts; \
    synth_ecp5 -top $top -run map_cells: -json $(win "$OUT/$top.json"); \
    tee -q -o $(win "$OUT/ports.txt") select -list -module $top i:* o:*" > /dev/null

# every top-level port must be pinned: nextpnr would put an unconstrained one on a random pin
missing=0
for p in $(sed -n 's|^[^/]*/||p' "$OUT/ports.txt"); do
    grep -qE "LOCATE COMP \"$p(\[0\])?\"" "$LPF" || { echo "ERROR: port '$p' has no LOCATE in $LPF"; missing=1; }
done
[ $missing -eq 0 ] || exit 1

echo "== nextpnr-ecp5"
nextpnr-ecp5 --25k --package CABGA256 --speed 7 --freq "$FREQ_MHZ" \
    --json "$(win "$OUT/$top.json")" --lpf "$(win "$LPF")" \
    --textcfg "$(win "$OUT/$top.config")" --report "$(win "$OUT/report.json")" \
    --timing-allow-fail -l "$(win "$OUT/nextpnr.log")" > /dev/null 2>&1 \
    || { echo "nextpnr failed:"; grep -E "ERROR" "$OUT/nextpnr.log" | head; exit 1; }
grep -A40 "Device utilisation" "$OUT/nextpnr.log" | grep -E "TRELLIS_COMB|TRELLIS_FF|TRELLIS_RAMW|DP16KD|MULT18|EHXPLLL|TRELLIS_IO|IOLOGIC" | sed 's/^Info: */  /'
grep -E "Max frequency for clock" "$OUT/nextpnr.log" | tail -n 20 | sed 's/^Info: */  /' | awk '!seen[$0]++'

echo "== ecppack"
ecppack --compress "$(win "$OUT/$top.config")" "$(win "$OUT/$top.bit")"
echo "bitstream: build/$top/$top.bit"
