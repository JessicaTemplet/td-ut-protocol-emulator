#!/bin/bash
# Build the self-contained FPGA demo (fpga/demo_top.v, see fpga/README.md).
#
#   scripts/run_fpga_demo.sh sim            simulate it (iverilog): PASS, and FAIL with the loopback broken
#   scripts/run_fpga_demo.sh tangnano20k    bitstream for a board (also: ulx3s, orangecrab)
#   scripts/run_fpga_demo.sh all            sim, then every board
#
# Bitstreams go to build/fpga_demo/<board>/. ULX3S_SIZE=12|25|45|85 picks the
# ULX3S's ECP5 size (default 85). CONTROL=1 builds the control instead
# (BREAK_LOOPBACK=1: the loopback is off, so the board must show FAIL), named
# demo_<board>_control.
# Needs, by default from a venv at ~/fpga-venv (FPGA_BIN=<dir> to use another):
#   python3 -m venv ~/fpga-venv
#   ~/fpga-venv/bin/pip install yowasp-yosys yowasp-nextpnr-himbaechel-gowin yowasp-nextpnr-ecp5 apycula
cd "$(dirname "$0")/.." || exit 1
BIN=${FPGA_BIN:-$HOME/fpga-venv/bin}
OUT=build/fpga_demo
SRC="fpga/sram_fpga.v src/tt_um_dual.v fpga/demo_top.v"
SUF=""; PRE=""
if [ "${CONTROL:-0}" = 1 ]; then SUF="_control"; PRE="chparam -set BREAK_LOOPBACK 1 demo_top;"; fi
mkdir -p "$OUT"

python3 tools/gen_fpga_rom.py gl_test/selftest_vectors.json fpga/selftest_rom.vh >/dev/null || exit 1

sim() {
  local rc=0
  for v in "" BREAK; do
    local d=""; [ -n "$v" ] && d="-DBREAK"
    iverilog -g2012 $d -I fpga -o "$OUT/tb$v" fpga/demo_tb.v $SRC || return 1
    echo "== sim ${v:-normal}${v:+ (loopback broken, must FAIL)}"
    vvp -n "$OUT/tb$v" | grep -E '^(run|status|uart|RESULT)' | tee "$OUT/sim$v.log"
    grep -q 'RESULT: PASS' "$OUT/sim$v.log" || rc=1
  done
  return $rc
}

gowin() {  # board device family cst
  local b=$1$SUF dev=$2 fam=$3 d="$OUT/$1$SUF"
  mkdir -p "$d"
  "$BIN/yowasp-yosys" -q -p "read_verilog -I fpga $SRC; $PRE synth_gowin -top demo_top -json $d/top.json" \
    > "$d/yosys.log" 2>&1 || { echo "$b: yosys failed, see $d/yosys.log"; return 1; }
  "$BIN/yowasp-nextpnr-himbaechel-gowin" --json "$d/top.json" --write "$d/pnr.json" \
    --device "$dev" --vopt family="$fam" --vopt cst="$4" --freq 27 > "$d/pnr.log" 2>&1 \
    || { echo "$b: nextpnr failed, see $d/pnr.log"; return 1; }
  "$BIN/gowin_pack" -d "$fam" -o "$d/demo_$b.fs" "$d/pnr.json" > "$d/pack.log" 2>&1 \
    || { echo "$b: gowin_pack failed, see $d/pack.log"; return 1; }
  report "$b" "$d" 27
}

ecp5() {  # board size package constraints top freq [yosys commands before synthesis]
  local b=$1$SUF d="$OUT/$1$SUF"
  mkdir -p "$d"
  "$BIN/yowasp-yosys" -q -p "read_verilog -I fpga $SRC fpga/boards/orangecrab_top.v fpga/boards/orangecrab_pll.v; $PRE $7 hierarchy -top $5; synth_ecp5 -top $5 -json $d/top.json" \
    > "$d/yosys.log" 2>&1 || { echo "$b: yosys failed, see $d/yosys.log"; return 1; }
  "$BIN/yowasp-nextpnr-ecp5" --json "$d/top.json" --textcfg "$d/top.config" --"$2" --package "$3" \
    --lpf "$4" --freq "$6" > "$d/pnr.log" 2>&1 || { echo "$b: nextpnr failed, see $d/pnr.log"; return 1; }
  "$BIN/yowasp-ecppack" --compress --input "$d/top.config" --bit "$d/demo_$b.bit" > "$d/pack.log" 2>&1 \
    || { echo "$b: ecppack failed, see $d/pack.log"; return 1; }
  report "$b" "$d" "$6"
}

report() {  # board dir MHz
  local fmax util
  fmax=$(grep -o "Max frequency for clock[^)]*)[^(]*" "$2/pnr.log" | tail -1)
  util=$(grep -E "^Info:\s+(LUT4|TRELLIS_COMB|DFF|TRELLIS_FF|BSRAM|DP16KD):" "$2/pnr.log" | sed 's/^Info: *//' | tr -s ' ' | paste -sd ';' -)
  echo "$1: $(ls "$2"/demo_* 2>/dev/null)  [$util]  $fmax (board clock $3 MHz)"
}

board() {
  case "$1" in
    tangnano20k) gowin tangnano20k GW2AR-LV18QN88C8/I7 GW2A-18C fpga/boards/tangnano20k.cst ;;
    ulx3s)       local s=${ULX3S_SIZE:-85}  # ULX3S LEDs are lit high
                 ecp5 "ulx3s_${s}f" "${s}k" CABGA381 fpga/boards/ulx3s.lpf demo_top 25 "chparam -set LED_ACTIVE_LOW 0 demo_top; chparam -set CLK_HZ 25000000 demo_top;" ;;
    orangecrab)  ecp5 orangecrab 25k CSFBGA285 fpga/boards/orangecrab.pcf orangecrab_top 24 ;;
    *) echo "unknown board $1"; return 1 ;;
  esac
}

case "${1:-all}" in
  sim) sim ;;
  all) sim || exit 1; rc=0; for b in tangnano20k ulx3s orangecrab; do board $b || rc=1; done; exit $rc ;;
  *) board "$1" ;;
esac
