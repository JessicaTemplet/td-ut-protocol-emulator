#!/bin/bash
# sigrok's decoders on the random trial's three programs (docs/random_trial.md):
# 1-Wire, Modbus RTU and DALI. Same method as scripts/run_sigrok.sh: each test
# writes its first simulation as a VCD, scripts/vcd_pins.py reduces it to the
# chip's pins, and scripts/sigrok_trial.py decodes them and checks the result.
# Output in build/sigrok_trial/. Needs sigrok-cli and the OCaml switch.
cd "$(dirname "$0")/.." || exit 1
D=build/sigrok_trial
rm -rf "$D"; mkdir -p "$D"
eval "$(opam env --switch=hardcaml-env)"
dune build 2>&1 | head -20
pids=()
for t in onewire modbus dali; do
  TDUT_VCD=$PWD/$D ./_build/default/test/test_tt_um_dual_$t.exe > "$D/$t.log" 2>&1 &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || { echo "a trial test failed, see $D/*.log"; exit 1; }; done
for t in onewire modbus dali; do python3 scripts/vcd_pins.py "$D/${t}_1.vcd" "$D/$t.pins.vcd" || exit 1; done
cd "$D" && python3 ../../scripts/sigrok_trial.py
