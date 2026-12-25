# TD-µT on an FPGA: a self-test that needs nothing but the board

`demo_top.v` runs the shipped chip (`src/tt_um_dual.v`, unchanged; the six SRAM macros become block RAM,
`sram_fpga.v`) with a small sequencer in front of it that plays the host. At power-up, and again about once a
second, it:

1. resets the chip,
2. loads the on-chip loopback self-test over the chip's own byte-serial loader pins (`selftest_rom.vh`, generated
   from `gl_test/selftest_vectors.json`, the program the cocotb bench runs on the RTL and the gate-level netlist),
3. checks the load checksum the chip reports on `uo_out`, pulses `go`,
4. watches the chip's PASS (`uio[4]`) and DONE (`uio[5]`) flags.

The self-test sends a USB low-speed packet out through the transmit pipe and back in through the receive pipe,
looped inside the chip, and µE1 checks what came back. Nothing has to be wired, there is no host software, and the
result does not depend on the board's clock frequency (no PLL).

## What you should see

| LED | Meaning |
|---|---|
| **status** | **slow blink (about 1 per second) = PASS**, fast blink = FAIL, steady = no result yet |
| ok | the chip's PASS flag |
| done | the chip's DONE flag |
| err | load checksum wrong, DONE without PASS, or no DONE in time |
| alive | toggles at every rerun, about once a second |

It also prints one line per run on a serial port (115200 8N1), so the result can be read as text:

```
run 0000: PASS chk=ok done=1 ok=1
run 0001: PASS chk=ok done=1 ok=1
```

The control prints `FAIL` and `ok=0`. `chk=BAD` means the load checksum was wrong. On the Tang Nano 20K this is the
onboard USB serial port, the second port of the USB debugger (for example `tio -b 115200 /dev/ttyUSB1` on Linux).
The ULX3S uses its FTDI port. The OrangeCrab has no USB serial port, so it shows LEDs only.

The status LED is the one to look at: blinking reads the same whichever way the board wires its LEDs. On a board
whose LEDs light low, the other four show inverted if `LED_ACTIVE_LOW` is set wrong.

## Boards

| Board | Bitstream | Flash | LEDs |
|---|---|---|---|
| Sipeed Tang Nano 20K | `demo_tangnano20k.fs` | `openFPGALoader -b tangnano20k demo_tangnano20k.fs` | status, ok, done, err, alive = LED 0-4 |
| Radiona ULX3S (85F; `ULX3S_SIZE=12/25/45` for others) | `demo_ulx3s_85f.bit` | `openFPGALoader -b ulx3s demo_ulx3s_85f.bit` | status, ok, done, err, alive = LED 0-4 |
| OrangeCrab r0.2 (25F) | `demo_orangecrab.bit` | DFU bootloader: `cp demo_orangecrab.bit d.dfu && dfu-suffix -v 1209 -p 5af0 -a d.dfu && dfu-util -D d.dfu` (hold the button while plugging in) | one RGB LED: green = status, red = err, blue = alive |

`openFPGALoader` without `-f` loads into SRAM, so nothing on the board is overwritten; power-cycling restores
whatever was there.

Build them yourself (open-source tools only, from a Python venv, see the script header):

```bash
scripts/run_fpga_demo.sh sim          # simulation: PASS, and FAIL with the loopback broken
scripts/run_fpga_demo.sh all          # sim + all three bitstreams into build/fpga_demo/<board>/
scripts/run_fpga_demo.sh tangnano20k  # one board
```

### Any other board

It needs about 7,000 LUT4s (on Gowin, 6,840 LUT4s plus 1,958 carry cells that share the same slots), 6 small block
RAMs (512 x 8) and 5 output pins. That rules out the Tang Nano 9K (8,640 slots: placement fails) and the iCE40UP5K
boards (iCEBreaker, UPduino, the Tiny Tapeout FPGA demo board), but most mid-size boards fit. Add to your
vendor project (Vivado, Quartus, Gowin IDE, ...): `src/tt_um_dual.v`, `fpga/sram_fpga.v`, `fpga/demo_top.v`, with
`fpga/` on the include path (for `selftest_rom.vh`). Make `demo_top` the top, assign `clk` to any oscillator from
about 10 to 50 MHz and the five `led_*` outputs to LEDs, and set the parameter `LED_ACTIVE_LOW` to 1 if your LEDs
light when the pin is low. The rerun period is 2^25 clocks (about 0.7 s at 50 MHz, 3 s at 12 MHz); change
`RERUN_BITS`, `BLINK_SLOW` and `BLINK_FAST` for a very different clock.

### The control

A slow blink alone could be anything, so every board also has a control bitstream, `demo_<board>_control`, on the
release. It is the same design with the parameter `BREAK_LOOPBACK` set to 1: the configuration loads with the
loopback turned off, so the packet never comes back. **Run both:** the normal file must blink slowly (PASS), the
control must blink fast (FAIL), with err on and ok off. The only difference between the two is that one byte of the
configuration, so the pair shows the chip is really running the test. Build it with
`CONTROL=1 scripts/run_fpga_demo.sh <board>`. The simulation checks both builds.

## Status

Checked in simulation (`demo_tb.v`, the chip's RTL in iverilog): PASS on consecutive runs in 449 clocks, FAIL with
the loopback broken, and the status blink rate. Each board, normal and control, builds and meets its own clock with margin (numbers
from `scripts/run_fpga_demo.sh all`, open-source timing models):

| Board | Logic | Block RAM | Max clock (board clock) |
|---|---|---|---|
| Tang Nano 20K | 6,840 LUT4 (32%), 2,662 FF | 6 of 46 | 77.7 MHz (27 MHz) |
| ULX3S 85F | 6,988 LUT4 (8%), 2,662 FF | 6 of 208 | 50.8 MHz (25 MHz) |
| OrangeCrab 25F | 6,988 LUT4 (28%), 2,660 FF | 6 of 56 | 49.1 MHz (24 MHz from the PLL; at the board's 48 MHz the control build missed timing) |

**Run on a real Tang Nano 20K** on 2026-12-14, thanks to Carl Karsten, who connected his board to
[fpgas.online](https://fpgas.online/) (pi21, at Pumping Station: One in Chicago). Both release bitstreams were loaded
into SRAM with `openFPGALoader` on the board's Raspberry Pi and watched over the site's camera. The camera overexposes
the LEDs and they wash each other out, so by eye it was not possible to be sure which ones were blinking. That is why
the demo was rerun with the result printed on the serial port (below).

![The PASS pattern on the real board](../docs/img/fpga_pass.gif)

*The normal file on the Tang Nano 20K, from the site's camera (full 15 s clip:
[`fpga_pass.mp4`](../docs/img/fpga_pass.mp4)). From the USB end up: status blinking, ok and done steady (they merge into
one glow, the camera overexposes them), err off, alive blinking at half the rate. The purple board beside it in the clip
is a Tiny Tapeout demo board on the same rig; it is not running this design.*

The blink rates were worked out later from the clip, timing each LED's brightness edges frame by frame (30 per second):

| LED | Measured | Expected at 27 MHz |
|---|---|---|
| status | 0.805 Hz | 0.805 Hz for PASS (2^25 clocks); FAIL would be 6.44 Hz |
| alive | 0.403 Hz | 0.402 Hz (toggles once per rerun) |

There is no clip of the control; the evidence for its FAIL is the serial output.

The rerun, the same evening, used the `fpga-demo-v2` bitstreams, which also print the result on the serial port,
loaded the same way and read on the Pi. The normal file printed lines like these, with every line read saying PASS,
up to run 02EF (752 runs since it was loaded):

```
run 02EE: PASS chk=ok done=1 ok=1
run 02EF: PASS chk=ok done=1 ok=1
```

Loading the control restarted the count and printed FAIL on every run, the same line the simulation gives:

```
run 0000: FAIL chk=ok done=1 ok=0
run 0001: FAIL chk=ok done=1 ok=0
```

The ULX3S and OrangeCrab bitstreams have not been run on a board yet. If you run one, a photo or short video of the
LEDs, and which board, is very welcome.
