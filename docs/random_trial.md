# Random trial: three protocols the chip was not built for

The claim this chip makes is that its two engines can be programmed for serial protocols nobody had in mind when
the hardware was designed. The fifteen example programs support that claim, but I chose them, so they could have
been chosen to suit the hardware. This trial removes my choice.

**Status: drawn and done. All three protocols pass.** The list, the rules and `scripts/random_pick.py` were pushed in
commit `ec42346`, which GitHub received at 16:29:31 UTC on 2026-12-11 (the time its CI runs started), 2.5 hours
before the draw. That commit is the frozen point the rules refer to. The list, the draw and the rules below are
exactly as committed. Only this status line and the results section were written afterwards.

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

### The draw

```
$ python3 scripts/random_pick.py
draw time 2026-12-11T19:00:00Z, drand quicknet round 34737412
signature  90a263a5749b1a26dc5c5a72355f4cd5b7386e43597a9386fc50945c96a66586886e8d1359da6107b47e742272615c25
randomness 584f9304a473b3639578b7782e9716c653f38556a31ae81ae9a65a470bd6b95b
pick 1: DALI forward-frame receiver
pick 2: Modbus RTU server
pick 3: 1-Wire bus master
```

### Summary

| # | Protocol | Result | Program (µE0 / µE1 words of 512) | Test | sigrok |
|---|---|---|---|---|---|
| 7 | DALI | **Pass** | 254 / 3 | `test_tt_um_dual_dali`, 9 checks | `dali` and `uart`, 4 checks |
| 9 | Modbus RTU | **Pass** | 262 / 91 | `test_tt_um_dual_modbus`, 12 checks | `uart` and `modbus`, 3 checks |
| 0 | 1-Wire | **Pass** | 400 / 33 | `test_tt_um_dual_onewire`, 22 checks | `onewire_link`, `onewire_network` and `uart`, 4 checks |

`git diff ec42346 a09ca52 -- lib/ src/ bin/` is empty; `a09ca52` (2026-12-25) is well after the trial's work was
finished. Since then one file there has changed: `src/config.json`, on 2026-12-27, a build setting that gets round a
LibreLane 3.1.0 bug (`build_log.md`, section 21). The hardware description is still the same:
`git diff ec42346 -- lib/ bin/ src/tt_um_dual.v` is empty. The programs live in the tests, the same way as the other protocols'
programs, and each test file says how its program works. `scripts/run_sigrok_trial.sh` reruns the three tests,
records their pins, and runs the sigrok checks (11 of 11 pass, sigrok-cli 0.7.2, libsigrokdecode 0.5.3).

### DALI forward-frame receiver

The chip decodes each 16-bit forward frame (1200 bit/s, bi-phase) and sends the address and command bytes out
as UART at 9600 bit/s. Every bit is timed from the previous bit's mid-bit edge, so the program follows a
sender whose timing drifts. The receive pipe assembles the bytes MSB first.

- Seven frames (broadcast Off, broadcast Recall Max, short address 5 arc level 128, group 3, all ones, all
  zeros, alternating) come out byte for byte.
- A sender with its half-bit time off by -12%, -10%, +10% or +12% still decodes. The standard allows a sender
  ±10%.
- A frame with a 17th bit, which breaks the stop condition, raises ERR and sends nothing, and the next good
  frame still comes out.
- sigrok's DALI decoder reads the same 7 frames on the bus (Immediate Off, Recall Maximum Level, Arc Power
  Level 128 and so on), and its UART decoder reads the same 14 bytes on the chip's TX.

**First attempt:** the UART bytes came out bit-reversed. The receive and transmit pipes both used profile 0,
which I had set to MSB first for DALI, so the UART went out MSB first too. The fix was in the program: one
instruction points the transmit pipe at profile 1, which is all zeros (LSB first). Nothing else changed.

**Not covered:** backward frames (8 bits, sent by control gear to the controller). Those weren't part of the
task. Receiving one would leave the program waiting for a 9th bit's edge until the next frame starts, and that
frame would be misread.

### Modbus RTU server

The chip is server 0x11 on RS-485 at 9600 bit/s. It answers Read Holding Registers for register 0 with 0x1234,
and the reply's CRC-16 is generated by the transmit pipe. µE1 compares the request bit by bit and signals µE0
through two looped pins: REPLY or RESYNC. RESYNC makes µE0 wait for Modbus's own 3.5-character silence before it
reads another frame.

- A good request (`11 03 00 00 00 01 86 9A`) gets exactly `11 03 02 12 34 74 F0`. The reply starts at least
  3.5 characters after the request ends, and DE is high only around the reply.
- Two requests in a row get two replies.
- No reply for another server, a bad CRC, another register, another function, or a longer frame for another
  server. The next good request after each one is answered.
- A client off by ±1.5% still works.
- sigrok's Modbus decoder reads the request and the reply as exactly 10 rows, and both CRCs are correct.

**Choices:** 8N2 framing (no parity, two stop bits), which the Modbus serial-line specification allows in place of
the default even parity. The chip has no way to compute a parity bit for a byte it transmits.

**First attempt:** the server worked in every case, but the test failed its load-checksum check. The bug was
in my bench: it included the prescale byte in the checksum, and the loader doesn't. I fixed the bench, not the
program.

**Not covered:** a framing error resynchronises µE0 but doesn't tell µE1. The next frame then fails µE1's
comparison, which resynchronises both engines. No test exercises this path.

### 1-Wire bus master

The chip resets the bus, checks for presence, sends Read ROM and reads the 64-bit ROM. The receive pipe checks
the CRC-8. The chip then sends the 8 bytes out as UART at 115200. Every time slot is the same code: µE1 pushes
0x33 and then 0xFF per byte, and an open-drain EMIT_TX writes the bit (a read slot is a write-1 slot). The
transmit pipe's `more` flag counts the 8 slots in each byte.

- Three ROMs (a DS18B20-style family 0x28 code, a nearly all-zero one and an all-ones one) come out byte for
  byte, and the device decodes the command as 0x33.
- Every timing the master controls is inside the standard-speed limits: reset low and high ≥ 480 µs, write-1
  and read low 1 to 15 µs, write-0 low 60 to 120 µs, slot ≥ 60 µs, recovery ≥ 1 µs.
- A ROM with a wrong CRC byte still comes out, and CRCERR goes high.
- With no device, NOPRES goes high and nothing is sent.
- sigrok's 1-Wire decoders read the reset and presence, ROM command 0x33 Read ROM, and the device's ROM on
  the bus. Its UART decoder reads the same 8 bytes on TX.

It passed on the first run.

**Not covered:** the program reads once after `go`. Searching a bus with several devices (Search ROM) wasn't
part of the task.
