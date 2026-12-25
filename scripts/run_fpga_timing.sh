#!/bin/bash
# Place-and-route timing check of the shipped Verilog (src/tt_um_dual.v) on the
# Tang Nano 20K's FPGA (Gowin GW2AR-18), at 50 MHz, over three placer seeds.
# The six IHP SRAM macros are replaced by fpga/sram_fpga.v (plain block RAM).
# This checks fit and timing only: the pins are arbitrary, there is no PLL, and
# the timing comes from nextpnr's open-source Gowin models.
#
# Needs yowasp-yosys and yowasp-nextpnr-himbaechel-gowin; by default from a
# venv at ~/fpga-venv:
#   python3 -m venv ~/fpga-venv
#   ~/fpga-venv/bin/pip install yowasp-yosys yowasp-nextpnr-himbaechel-gowin
# (FPGA_BIN=<dir> to use another location.)
cd "$(dirname "$0")/.." || exit 1
BIN=${FPGA_BIN:-$HOME/fpga-venv/bin}
OUT=build/fpga
mkdir -p "$OUT"
md5sum src/tt_um_dual.v
"$BIN/yowasp-yosys" -q -p "read_verilog fpga/sram_fpga.v src/tt_um_dual.v fpga/fpga_top.v; \
  synth_gowin -top fpga_top -json $OUT/top.json" > "$OUT/yosys.log" 2>&1 \
  || { echo "yosys failed, see $OUT/yosys.log"; exit 1; }
fail=0
for seed in 1 2 3; do
  log=$OUT/pnr_$seed.log
  if "$BIN/yowasp-nextpnr-himbaechel-gowin" --json "$OUT/top.json" \
       --device GW2AR-LV18QN88C8/I7 --vopt family=GW2A-18C --vopt cst=fpga/tangnano20k.cst \
       --freq 50 --seed $seed > "$log" 2>&1; then
    echo "seed $seed: $(grep -o "Max frequency for clock.*" "$log" | tail -1)"
  else
    echo "seed $seed: nextpnr failed, see $log"; fail=1
  fi
done
grep -E "^Info:\s+(LUT4|DFF|BSRAM):" "$OUT/pnr_1.log"
exit $fail
