#!/bin/bash
# Independent check of the protocol waveforms with sigrok's decoders.
#
# Runs seven Cyclesim protocol suites with TDUT_VCD set (test/vcd_env.ml), so
# each writes its first simulation as a VCD; reduces each to the chip's pins
# (scripts/vcd_pins.py); decodes the pins with sigrok-cli and checks what the
# decoders read (scripts/sigrok_check.py). Output in build/sigrok/.
# Needs sigrok-cli (sudo apt install sigrok-cli) and the OCaml switch.
cd "$(dirname "$0")/.." || exit 1
D=build/sigrok
rm -rf "$D"; mkdir -p "$D"
eval "$(opam env --switch=hardcaml-env)"
dune build 2>&1 | head -20
for t in uart spi i2c can swd ps2 usb_tx; do
  TDUT_VCD=$PWD/$D dune exec test/test_tt_um_dual_$t.exe > "$D/$t.log" 2>&1 \
    || { echo "test_tt_um_dual_$t failed, see $D/$t.log"; exit 1; }
done
# Lines that idle low: the SPI mode 0 clock (uio0), USB D+ at low speed (uio1).
for t in uart i2c can swd ps2; do python3 scripts/vcd_pins.py "$D/${t}_1.vcd" "$D/$t.pins.vcd" || exit 1; done
python3 scripts/vcd_pins.py "$D/spi_1.vcd" "$D/spi.pins.vcd" 0 || exit 1
python3 scripts/vcd_pins.py "$D/usb_tx_1.vcd" "$D/usb_tx.pins.vcd" 1 || exit 1
# sigrok's CAN decoder (libsigrokdecode 0.5.3) reads DLC data bytes from a
# remote frame too, though a remote frame has no data field (it says so in its
# own comments), so it loses its place on the bench's remote frame with DLC 4.
# Use a copy, can_rtr, with only that fixed: no data bytes when RTR is recessive.
SYS=$(dirname "$(python3 -c 'import glob; print(glob.glob("/usr/share/libsigrokdecode/decoders/can/pd.py")[0])')")
mkdir -p "$D/pd" && cp -r "$SYS" "$D/pd/can_rtr" || exit 1
python3 - "$D/pd/can_rtr/pd.py" <<'PY' || exit 1
import sys
p = sys.argv[1]; s = open(p).read()
old = "self.last_databit = self.dlc_start + 3 + (dlc2len(self.dlc) * 8)"
assert s.count(old) == 2 and s.count("id = 'can'") == 1
std, ext = s.split(old, 1)[0], s.split(old, 1)[1]
s = (std + "self.last_databit = self.dlc_start + 3 + (0 if (not self.fd and self.bits[12] == 1) else dlc2len(self.dlc) * 8)"
     + ext.replace(old, "self.last_databit = self.dlc_start + 3 + (0 if (not self.fd and self.rtr == 1) else dlc2len(self.dlc) * 8)"))
open(p, "w").write(s.replace("id = 'can'", "id = 'can_rtr'"))
PY
export SIGROKDECODE_DIR=$PWD/$D/pd
cd "$D" && python3 ../../scripts/sigrok_check.py
