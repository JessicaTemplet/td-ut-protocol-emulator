# Design note: transmit path, bit-clock recovery, 10 Mbit Ethernet receive, link-health reporting

*Note added later: all of sections 2 to 5 have since been built, not always as proposed here. See Deviations 8 to 11
in [`design_rationale.txt`](design_rationale.txt). The rest is the proposal as it was written.*

Status: proposal for review. Nothing here is built. Written 2026-10-14 against the design on
`main` at `a7efa34` (tt_um_dual, 6x4, 3,704 cells + 4 SRAM macros, about 17% of the die used).

Every feature below fits in 6x4. Each one ends with the full loop: regression, harden, precheck,
gate-level cocotb.

## 0. Ordering and why

1. **Transmit path** (section 2). The biggest gain in flexibility, which the judges say matters
   most. Low risk, and it makes loopback verification possible for everything after it.
2. **Bit-clock recovery unit** (section 3). One block that serves two purposes: per-edge resync
   for USB on a real link, and the timing core of Manchester decoding.
3. **Link-health reporting** (section 4). Small additions to the status word that come almost free
   once 3 exists.
4. **10 Mbit Ethernet receive** (section 5). Builds on 3. The front end is the riskiest part, and
   it is off-chip.
5. **Off-chip auto-tuning** (section 6). Tooling only, no RTL.

Stopping after 1 still leaves a strong entry. Stopping after 3 or 4 adds a stretch-goal protocol.

## 1. Free encoding space in the current ISA (what the proposals use)

| Engine | Instruction | Bits used today | Free |
|---|---|---|---|
| µE0 | `EMIT_STATE` (op 01) | payload[0] = release | payload[9:1] |
| µE0 | `SHIFT_IO` mode 0 (op 10) | payload[0] = push | payload[9:1] |
| µE0 | `PIPE_CTRL` (op 10, mode 1, sub-op 3) | payload[2:0] | payload[7:3] |
| µE1 | `FIFO_POP` (op 00) | nothing (pin, mode and payload are 0 in every program) | mode, pin, payload |
| — | bit-pipe status word | {1, bytes[6:0], 5'b0, aligned, stuff_err, crc_ok} | bits [7:3] |
| — | loader config path | 9 bytes; `cfg_idx` is 4 bits and saturates at 15 | indices 9 to 14 (6 more bytes) |

Every proposal keeps the current encodings meaning exactly what they mean now. Existing programs,
`tdasm` output and the gl_test vectors stay valid.

## 2. Transmit path

**Problem.** `EMIT_STATE` drives a level that is fixed when the program is written. Nothing can
send data decided at run time: no SPI MOSI payload, no UART TX of received data, no I2C write
data, no USB transmit.

**Data flow.** The reverse of the receive path:

```
µE1 --TX_PUSH--> TX FIFO (second shadow_fifo instance) --TX_LOAD--> µE0 TX shift register --EMIT_TX--> pin
                                                                        |
                                                              (optional) TX bit pipe:
                                                              NRZI encode, stuff insert, CRC append
```

**New instructions.**

| Engine | Name | Encoding | Behaviour |
|---|---|---|---|
| µE1 | `TX_PUSH imm` | op 00, mode 1, pin[0] = 0, payload[7:0] = byte | Push an immediate byte into the TX FIFO. Stalls while it is full, like `FIFO_POP` stalls while empty. |
| µE1 | `TX_ECHO` | op 00, mode 1, pin[0] = 1 | Push the low byte of the last popped word (relay or echo). |
| µE0 | `TX_LOAD` | op 10, mode 0, payload[1] = 1 | Pop the TX FIFO into an 8-bit TX shift register. Stalls while it is empty. |
| µE0 | `EMIT_TX P` | op 01, payload[1] = 1 | Drive pin P with the shift register's next bit (order follows the bit pipe's `msb_first`) and shift. |
| µE0 | `PIPE_CTRL tx_*` | payload[7:3] | TX bit-pipe controls: enable encode, reset stream, append CRC (see below). |

Encoding decisions to check (open questions):
- `TX_PUSH` takes an 8-bit immediate. A 16-bit TX word would need two pushes, or a wider FIFO.
- With a 4-entry TX FIFO, µE1 can run 4 bytes ahead of µE0. That is enough for SPI and UART. A USB
  packet (8 data bytes + CRC) needs µE1 to keep up during transmit, so measure it.

**TX bit pipe (encode side of `bitpipe.ml`).** It mirrors receive and uses the same config bytes:
- NRZI encode: a 0 toggles the line, a 1 holds it.
- Stuff insert: after `stuff_limit` run bits, the next `EMIT_TX` sends the stuff bit and does
  **not** shift, so the program still issues exactly one instruction per line bit.
- CRC append: `PIPE_CTRL tx_crc` switches the bit source from the shift register to the running
  CRC register (inverted where the protocol requires it) for `crc_width` bits.
- With the pipe disabled (all-zero config), `EMIT_TX` is a plain shift-out. That is what SPI,
  UART and I2C use.

**Verification.**
- **Loopback:** wire TX pins to RX pins in Cyclesim and cocotb. The receive pipe was validated
  against an independent reference transmitter, so it can check the new transmit path. Run the
  same 300-random-packet USB and CAN sets in the transmit direction, and every packet must decode
  with crc_ok.
- **Independent encoder:** a plain-OCaml NRZI, stuffing and CRC encoder (the existing reference,
  turned around) compared bit for bit against `EMIT_TX` output. Loopback alone could hide a fault
  shared by encode and decode, such as the wrong CRC polynomial in both.
- **TX FIFO:** a second instance of `Shadow_fifo`, so the existing unbounded formal proof and the
  bounded-exhaustive check apply to it unchanged.
- **Mutations** (each must be caught): stuff bit not inserted, CRC not appended, NRZI polarity
  inverted, TX FIFO dropping a byte.
- **Protocol demos:** SPI full duplex with a runtime payload (MOSI from µE1), UART echo (RX byte
  goes out as TX via `TX_ECHO`), USB low-speed handshake packet (ACK) transmit.

**Area guess:** a 4x16 FIFO and control logic, an 8-bit shift register, and encode logic sharing
the CRC LFSR. Roughly a few hundred cells. Measure it.

## 3. Bit-clock recovery unit

**Problem.** USB receive samples on a free-running timer started at the SYNC edge, so the test bit
period must be an exact number of clocks. A real link (USB low speed allows about ±1.5%) drifts off
the sample point within a packet. Manchester decoding needs the same capability, only harder.

**Proposal.** One unit inside the bit pipe, configured through the spare config bytes:
- A phase counter that runs at the configured bit period (in clock cycles, with a fractional
  part, so 32.5 or 5 cycles both work).
- On every line edge inside the acceptance window, re-anchor the phase so the next sample lands
  mid-bit. This is the blueprint's "down-counter phase anchoring", built as a gentle correction
  (proportional, with a configurable gain shift) so a single glitch doesn't move the phase much.
- `PIPE_BIT` gains a mode where it waits for the unit's sample strobe instead of being preceded
  by a fixed `WAIT_EDGE ... T`. That also shortens the USB receive loop.

**Verification.** Reference transmitters with deliberate clock offset (±0.5%, ±1.5%, ±2.5%) and
jitter. The pass and fail boundary must match the model's prediction, with the free-running sampler
as a control: it should fail at offsets where the recovered one passes.

## 4. Link-health reporting (the "drift and fallback" idea)

The recovery unit is a live model of the sender's clock. When it drifts, every following bit is
wrong, and today the CRC is the only sign, after the packet is already lost. Two cheap reports
fix that:

- **Timing margin:** the worst-case distance between an edge and where the unit expected it,
  over the packet, quantized to 5 bits and placed in the status word's free bits [7:3]. µE1 can
  branch on it (`br_bit1 7 ...`) to flag a degrading link, resync, or discard the packet before
  the CRC fails.
- **CRC syndrome:** an optional second status word carrying the final CRC register. A bad packet
  then comes with the information needed to locate a single-bit error, worked out by the host. It
  is reported, never corrected: a receiver that repairs packets would accept what a
  standards-compliant device rejects, which is wrong for an emulator.

Write-up framing: present the receive path as a three-layer error-handling stack. Suppression is
the glitch filter and windowed interval validation. Mitigation is clock recovery and resync.
Detection is CRC, stuffing errors, margin and syndrome.

**Verification.** Margin must increase monotonically with injected clock offset and jitter in the
reference transmitter, and the syndrome must locate every injected single-bit error in the host
model.

## 5. 10 Mbit Ethernet receive (10BASE-T)

**Timing reality.** A bit is 100 ns, which is 5 clocks at 50 MHz. The current receive loop needs at
least 8 cycles per bit, so software-per-bit cannot work. Decoding has to be in hardware: the
recovery unit (section 3) with a Manchester mode. A mid-bit transition carries the data (IEEE
802.3: low-to-high is 1). Transitions at bit boundaries are ignored by masking edges within about
3/4 of a bit after the last mid-bit edge.

**Margin concern.** With 5 clocks per bit, the 3/4-bit mask is 3 to 4 clocks, which is coarse.
Options, in order of preference:
1. A higher system clock. Setup slack of +6.3 ns at 50 MHz suggests roughly 70 MHz might close
   (from one report, not proven), which gives about 7 clocks per bit.
2. Sample on both clock edges in the decoder only (a doubled effective rate, but it adds timing and
   verification complexity).
3. Accept 5x oversampling and characterize the jitter tolerance honestly in the write-up.

**CRC32.** Ethernet's FCS is CRC-32 (reflected polynomial 0xEDB88320, init 0xFFFFFFFF, good residue
0xDEBB20E3). The bit pipe's CRC is 16 bits wide at most. Widening it to 32 needs 4-byte polynomial,
init and residue fields: 1 flags + 1 stuffing + 1 width/skip + 4 + 4 + 4 = 15 config bytes. That is
exactly what the 4-bit `cfg_idx` can address (indices 0 to 14), so it fits with no loader change,
but nothing is left over for section 3's settings. **Open question:** widen `cfg_idx`, or move the
clock-recovery settings to a second config bank.

**Framing.** Preamble (0x55 repeated) and SFD (0xD5) through `PIPE_CTRL`/µE1 as USB's SYNC/PID are
today. Use the CRC skip count, which is the same mechanism.

**Front end (off-chip, the real risk).** 10BASE-T is a differential, transformer-coupled signal
(about ±2.5 V) with link pulses every 16 ms. The chip needs a Pmod with magnetics and a
comparator or PHY-style receiver turning it into one logic pin, plus squelch. For a simulation and
bench demo, drive TTL-level Manchester from an FPGA or a microcontroller instead, and say so plainly
in the write-up.

**Verification.** A reference Manchester encoder with real Ethernet frames and correct FCS, random
payloads, clock offset (10BASE-T allows ±0.01%, so test well past it), jitter, and single-bit
corruption that must be rejected. Gate-level cocotb at the chosen clock.

## 6. Off-chip auto-tuning (tooling, no RTL)

CAPTURE mode already records timestamped edges. A host tool (beside `tdasm`) reads a capture from
an unknown bus, estimates the bit period, jitter and glitch widths, and writes the bit-pipe config
(period, glitch N, sample offset, recovery gain) and a `.tds` skeleton.

This is where the surrogate idea fits: the model is fitted from data and stays outside the
timing-critical loop. The chip's CRC and margin reports check whether the fitted model was right.
If they fail, the tool refits from a new capture. That is the "verification and fallback" point
from the LinkedIn comment, made concrete.

## 7. Cross-cutting

- **tdasm:** new mnemonics (`tx_push`, `tx_echo`, `tx_load`, `emit_tx`, `pipe_ctrl tx_*`),
  `cfgMax` going from 9 to 15, and new golden vectors from `gen_vectors.ml`. `test.sh` keeps the
  assembler and the hardware in lockstep.
- **Halt guard:** a tiny addition worth folding into the first RTL change, so a program that runs
  past its last word stops instead of executing whatever is in SRAM.
- **Pins:** Ethernet RX uses 1 pin after the front end. Transmit uses whatever the program picks.
  No new loader pins are needed (TX data comes from µE1 at run time, not from the loader).
- **Docs:** each feature gets a Build log entry, a ROADMAP row and a rationale deviation, as the
  bit pipe did.

## 8. Open questions for review

1. TX word width: 8-bit pushes, or a 16-bit FIFO and two-byte pushes?
2. Ethernet clock: target a higher system clock, or accept 5x oversampling?
3. Config space: widen `cfg_idx`, or add a second config bank, for CRC32 plus clock recovery?
4. Is the Ethernet front-end board in scope, or is Ethernet simulation and TTL bench only?
5. Should 8x4 be used for a packet buffer SRAM (µE1 holding a whole frame), or skipped?
