#!/bin/bash
# Regenerate gl_test/{spi,i2c,usb,usb_tx,usb_rec,eth,selftest,shadow,shadow_deep,uart,ps2,swd,spi_target,i2c_target,can,eth_tx,eth_link}_vectors.json from the Hardcaml microcode definitions.
cd "$(dirname "$0")/.." || exit 1
eval "$(opam env --switch=hardcaml-env)"
dune build ./test/gen_vectors.exe || exit 1
./_build/default/test/gen_vectors.exe > gl_test/spi_vectors.json &&
./_build/default/test/gen_vectors.exe i2c > gl_test/i2c_vectors.json &&
./_build/default/test/gen_vectors.exe usb > gl_test/usb_vectors.json &&
./_build/default/test/gen_vectors.exe usb_tx > gl_test/usb_tx_vectors.json &&
./_build/default/test/gen_vectors.exe usb_rec > gl_test/usb_rec_vectors.json &&
./_build/default/test/gen_vectors.exe eth > gl_test/eth_vectors.json &&
./_build/default/test/gen_vectors.exe selftest > gl_test/selftest_vectors.json &&
./_build/default/test/gen_vectors.exe shadow > gl_test/shadow_vectors.json &&
./_build/default/test/gen_vectors.exe shadow_deep > gl_test/shadow_deep_vectors.json &&
./_build/default/test/gen_vectors.exe uart > gl_test/uart_vectors.json &&
./_build/default/test/gen_vectors.exe ps2 > gl_test/ps2_vectors.json &&
./_build/default/test/gen_vectors.exe swd > gl_test/swd_vectors.json &&
./_build/default/test/gen_vectors.exe spi_target > gl_test/spi_target_vectors.json &&
./_build/default/test/gen_vectors.exe i2c_target > gl_test/i2c_target_vectors.json &&
./_build/default/test/gen_vectors.exe can > gl_test/can_vectors.json &&
./_build/default/test/gen_vectors.exe eth_tx > gl_test/eth_tx_vectors.json &&
./_build/default/test/gen_vectors.exe eth_link > gl_test/eth_link_vectors.json &&
echo "wrote gl_test/spi_vectors.json gl_test/i2c_vectors.json gl_test/usb_vectors.json gl_test/usb_tx_vectors.json gl_test/usb_rec_vectors.json gl_test/eth_vectors.json gl_test/selftest_vectors.json gl_test/shadow_vectors.json gl_test/shadow_deep_vectors.json gl_test/uart_vectors.json gl_test/ps2_vectors.json gl_test/swd_vectors.json gl_test/spi_target_vectors.json gl_test/i2c_target_vectors.json gl_test/can_vectors.json gl_test/eth_tx_vectors.json gl_test/eth_link_vectors.json"
