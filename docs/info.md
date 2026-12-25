## How it works

TD-uT is a reprogrammable, event-driven protocol emulator: two small
microcode engines (uE0 physical layer, uE1 protocol layer) coupled by
a 4-entry hardware FIFO with backpressure, instead of a fixed
UART/SPI/I2C block. Programs (16-bit microcode words) are loaded over
a byte-serial protocol using `ui_in`/`uio_in`, then the core is
released to run against real pins.

For framed, fast protocols uE0 has generic hardware helpers (not
protocol blocks), each off unless a program configures or uses it:

* **Bit pipe**: one `PIPE_BIT` instruction per bit performs NRZI decode,
  bit un-stuffing, a configurable CRC (width, polynomial, reflection,
  residue) and byte assembly. USB low speed and CAN are two
  configurations of the same hardware. Completed bytes go to uE1 through
  the FIFO, followed by a status word (CRC ok, stuffing error, alignment).
* **Glitch filter**: a pin change is accepted only after N consecutive
  stable samples, and (second stage) only once the previous level has
  held at least `min_gap` clocks, which drops a bounce right after a
  real edge without delaying the edge (both from the config; 0 and 0 =
  bypass).
* **Clock recovery**: a digital PLL places the sample point mid-bit, so a
  receiver tolerates a sender whose clock is off. It also decodes
  Manchester (10 Mbit Ethernet receive).
* **Manchester transmit**: one `EMIT_TX` instruction (with `run`) sends a whole
  frame from the transmit pipe (CRC appended) as a Manchester line on
  both clock edges, so 10 Mbit Ethernet at 50 MHz gets its mid-bit edge
  exactly 2.5 clocks in.

**Shadow mode**: either engine can run the same program with its pads
released, so every pin it would drive is checked against the wire
instead. That turns a program that emulates a device into one that checks
a real device. Mismatches are logged (64 records per engine) and read back
over `ui_in`/`uo_out` after `go`; the readout pins are in the pinout
table. Configuration bytes 25 to 29 set the mode and the settle delays
(`lib/profile_table.ml`).

This `tt_um_dual` target is the dual-engine core wired onto real
`tt_um` pins. See `readme.md` and `build_log.md` in the repository for the
architecture, verification and design rationale (`docs/design/`).

## How to test

### First: self-test with nothing attached

On the demo board: have the RP2 microcontroller strobe in the byte sequence from
`tdasm tools/tdasm/examples/selftest.tds --load selftest.load`, pulse
`go`, and watch `uio[4]` (PASS) and `uio[5]` (DONE). Nothing else needs
to be connected.

The configuration byte at index 24 (the 25th strobed with `cfg_sel`) is a
loopback mask: on a masked `uio` pin the chip reads its own output and does
not drive the pad. `gl_test/selftest_vectors.json` is a complete program
that sends a USB packet out through the transmit pipe and back in through
the receive pipe on `uio[0]`, then raises PASS on `uio[4]` and DONE on
`uio[5]`. DONE without PASS means the check failed. Inputs pass a 2-flop
synchronizer, and a program that runs past its last loaded word halts.

### Loading a program

Load a program via the byte-serial loader protocol: one prescale byte, then
optionally the configuration bytes (bit-pipe profiles, glitch
filter, loopback mask; raise `uio_in[4]` `cfg_sel` while strobing
them, layout in `tools/tdasm/readme.md`), then each 16-bit word low-byte/high-byte,
selecting `uE0`/`uE1` via `uio_in[3]`. Pulse `go`, then drive/observe
`uio_in`/`uio_out`/`uio_oe` as the shared protocol pin bus. `uo_out` shows a
running XOR checksum of everything loaded (config bytes included) until
`go`. See `lib/dual_loader.ml`, `test/test_tt_um_dual.ml` and
`test/test_tt_um_dual_usb.ml` for the exact bit-level protocol and worked
examples; every example program runs through these pins.
`tools/tdasm/examples/` has assembler sources for every demonstrated
program: SPI and I2C masters, USB low-speed receive and transmit, 10
Mbit Ethernet receive and transmit (with 10BASE-T link pulses), the
loopback self-test, and six protocols the chip was not designed for: a
UART echo, a PS/2 keyboard to UART bridge, an SWD host reading the
Arm debug port ID, and the chip on the other side of the bus as an SPI
target (ID read and echo), an I2C target (a 6-bit I/O expander at 0x20,
with clock stretching) and a CAN node (500 kbit/s, 11- and 29-bit IDs, CRC-15,
ACK, outputs for one ID updated only after the CRC passes).

## External hardware

None required for basic bring-up; an external pull-up is needed on
any pin used as an open-drain protocol line (e.g. I2C SDA/SCL). For the
USB low-speed receive demo, D- and D+ go on `uio[0]` and `uio[1]` (a
real USB connection also needs the usual series resistors and level
handling, which this chip does not provide). For 10 Mbit Ethernet
transmit, TX+ and TX- come out on `uio[0]` and `uio[1]` and need an
off-chip line driver and transformer. The link partner also expects
a link pulse every 16 ms while idle; the `eth_link` example program
sends them and a frame whenever `uio[5]` (SEND) goes high.
