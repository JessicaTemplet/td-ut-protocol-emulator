#!/usr/bin/env bash
# test/gen_vectors.ml carries copies of the UART, PS/2, SWD, SPI target,
# I2C target and CAN program
# definitions (each test exe is self-contained by project convention).
# Fail if a copy no longer matches its test file.
cd "$(dirname "$0")/.." || exit 1
status=0
for pair in Uart:uart Ps2:ps2 Swd:swd SpiTarget:spi_target I2cTarget:i2c_target Can:can EthTx:eth_tx EthLink:eth_link; do
  mod=${pair%%:*}; name=${pair##*:}
  want=$(tr -d '\r' < "test/test_tt_um_dual_$name.ml" | awk '/^module Sim/{exit} /^let /{f=1} f')
  got=$(tr -d '\r' < test/gen_vectors.ml | awk -v m="module $mod = struct" '$0==m{f=1;next} f&&/^end$/{f=0} f' | sed 's/^  //')
  if [ "$want" != "$got" ]; then
    echo "gen_vectors.ml module $mod differs from test_tt_um_dual_$name.ml"; status=1
  fi
done
[ $status = 0 ] && echo "vector copies match their tests"
exit $status
