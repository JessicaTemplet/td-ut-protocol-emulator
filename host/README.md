# Host driver for the Tiny Tapeout demo board

`tdut_host.py` is a MicroPython driver for the demo board's RP2 (Tiny Tapeout's `ttboard` SDK,
[tt-micropython-firmware](https://github.com/TinyTapeout/tt-micropython-firmware)). It selects `tt_um_dual`,
loads a program over the chip's own byte-serial loader, checks the load checksum the chip reports, and starts it.

Quick check, nothing connected: copy `tdut_host.py` and `gl_test/selftest_vectors.json` to the board, then

```python
import tdut_host
tdut_host.selftest()          # TD-uT self-test: PASS (done=1 ok=1)
```

The self-test sends a USB packet out through the transmit pipe and back in through the receive pipe, inside the
chip. Any other program is a vectors file from `tdasm` (or `scripts/run_gen_vectors.sh`):

```python
b = tdut_host.Board()
b.load_and_go(tdut_host.read_vectors("spi_vectors.json"))
b.run_clock(50_000_000)       # then wire the device under test to uio
```

The load is clocked by hand from the RP2 (about 900 clocks, so it does not depend on the clock speed); after `go`
the Pico stops driving `uio` and the program owns it.

**What is checked:** `load_steps()`, the exact pin sequence the board plays, runs in the cocotb bench against the
chip's RTL and the gate-level netlist (`host_driver_loads_self_test` in `gl_test/test.py`): the chip's checksum
matches the driver's and the self-test passes. **What is not:** the `Board` class's SDK calls have not run on a
demo board yet.
