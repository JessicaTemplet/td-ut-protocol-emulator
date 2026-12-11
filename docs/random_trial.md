# Random trial: three protocols the chip was not built for

The claim this chip makes is that its two engines can be programmed for serial protocols nobody had in mind when
the hardware was designed. The fifteen example programs support that claim, but I chose them, so they could have
been chosen to suit the hardware. This trial removes my choice.

**Status: committed, not drawn yet.** This file, the list below and `scripts/random_pick.py` were pushed before
the draw. Their commit is the frozen point the rules refer to.

## The list

None of these has a program in this repository at the time of the commit, and I have not written one anywhere
else. Every one has a sigrok protocol decoder, so each result can be checked by code that neither I nor the chip's
design had anything to do with.

| # | Protocol | Role and what the program must do | sigrok decoder |
|---|---|---|---|
| 0 | 1-Wire | Bus master: reset pulse, presence detect, Read ROM (0x33), read the 64-bit ROM with the Dallas/Maxim CRC-8 checked, the 8 ROM bytes out on UART, a CRC error on a pin. | `onewire_link`, `onewire_network` |
| 1 | DMX512 | Transmitter at 250 kbit/s: break, mark-after-break, start code 0x00, 4 slots of fixed values, repeating. | `dmx512` |
| 2 | LIN | Responder at 19200 bit/s: after a break, sync and a PID for frame ID 0x10, it sends 2 fixed data bytes and their enhanced (LIN 2.x) checksum. It stays silent for every other ID. | `lin` |
| 3 | HDMI-CEC | Follower at logical address 4 on the open-drain line: it ACKs every block of a frame addressed to 4 and no block of a frame addressed to anyone else. A `<Standby>` (opcode 0x36) addressed to 4 raises a pin. | `cec` |
| 4 | NEC infrared | Receiver on an IR receiver module's output: each NEC frame's address and command bytes out on UART. Repeat codes are ignored. | `ir_nec` |
| 5 | Wiegand 26-bit | Receiver on D0/D1: the facility code and the 16-bit card number out on UART (3 bytes), and a parity error on a pin if either parity bit is wrong. | `wiegand` |
| 6 | WS2812 | LED driver: bytes in on UART, each group of 3 sent as one pixel (GRB, 800 kHz), followed by the reset (latch) gap. | `rgb_led_ws281x` |
| 7 | DALI | Control-gear receiver at 1200 bit/s, Manchester coded: each 16-bit forward frame's address and command bytes out on UART. | `dali` |
| 8 | I2S | Transmitter (controller): generates BCLK and WS and sends a fixed 16-bit stereo square wave. | `i2s` |
| 9 | Modbus RTU | Server at address 0x11, 9600 bit/s: it answers a Read Holding Registers request (function 0x03) for register 0 with a fixed value, the CRC-16 checked on the request and generated on the reply. A request for another address, or with a bad CRC, gets no reply. | `modbus` |

## The draw

The randomness is the [drand](https://drand.love) quicknet beacon run by the League of Entropy: the first round at
or after **2026-12-11 19:00 UTC**, round **34737412**. Nobody knows its value in advance and anybody can look it up
afterwards, at `https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/public/34737412`.

`scripts/random_pick.py` fetches the round and picks three protocols. For i = 0, 1, 2 it takes SHA-256 of the
randomness bytes followed by the byte i, reduces it modulo the number of protocols left, and removes that entry.
Given the randomness, anybody can rerun it offline: `python3 scripts/random_pick.py <randomness>`.

## The rules

1. **No hardware changes.** Nothing under `lib/`, `src/` or `bin/` changes after the commit that published this
   file. `git diff <that commit> -- lib/ src/ bin/` must come out empty for all of the trial's work. The chip being
   taped out is the chip that runs these programs.
2. **What passing means.** For each protocol drawn: a program for the two engines, and a Cyclesim test that loads it
   through the `tt_um` pins exactly as a host would and runs it against a model of the other device. The sigrok
   decoder named above must also decode the chip's pins with no errors and agree with the test.
3. **Every result is reported.** A protocol drawn and not finished counts as a fail, and it goes in this file as a
   fail with the reason. So does a protocol I could only partly do.
4. **No redraw.** The three drawn protocols are the trial.

## Results

Not drawn yet.
