# TD-µT: one chip, eleven protocols, no protocol hardware

*Entry for Jane Street's protocol emulator ASIC competition. Tiny Tapeout, IHP CMOS5L, 8x4 tiles, 50 MHz.*

> **DRAFT.** Items marked **[CONFIRM]** need checking or a decision before this ships.

## The short version

TD-µT has no UART, no SPI block, no I2C block and no CAN controller. It has two small microcode engines, a
4-entry FIFO between them, and a handful of generic helpers that do bit-level work fast enough that software
can't (a configurable CRC and bit-stuffing pipe, a digital PLL for bit-clock recovery, a glitch filter). Every
protocol is a program loaded over the chip's own pins.

Thirteen programs run on it today. Six of them are protocols the chip was never designed for, added after the
hardware was frozen, and three of those put the chip on the *other* side of the bus: an SPI target, an I2C
target and a CAN node, where something else sets the pace and the chip has to keep up. The newest two send
10 Mbit Ethernet, one of them as a complete 10BASE-T link with link pulses, and that one did need hardware: a
Manchester transmitter that uses both clock edges, because no program can put an edge half a clock in.

| | |
|---|---|
| Protocols demonstrated | SPI master, I2C master, UART, PS/2 keyboard to UART bridge, SWD host, SPI target, I2C target, CAN node (standard and extended frames), USB low-speed receive and transmit, 10 Mbit Ethernet receive and transmit (with 10BASE-T link pulses) |
| Hardware changes needed for the six late protocols | None. Same RTL, same hardened layout. (Ethernet transmit added one unit, section 2.) |
| Clock | 50 MHz, timing met at all three corners (worst setup slack +0.525 ns at the slow corner, worst hold +0.061 ns at the fast one) |
| Area | 8x4 tiles, 43.9% utilization, six IHP 512x8 SRAM macros |
| Verification | 48 Cyclesim suites, 19 cocotb tests on the shipped Verilog (18 on the gate-level netlist), an independent model of a 10BASE-T receiving station, an unbounded formal proof of the FIFO, 62 injected hardware faults all caught, an assembler checked against the hardware's own vectors |
| FPGA | Not built on a board yet. The shipped Verilog places and routes on a Tang Nano 20K at 30% of the LUTs and meets 50 MHz there too. |
| Toolchain | `tdasm`, an assembler and loader with 15 example programs |
| Unusual tricks | Shadow mode (the same program generates traffic *or* checks a real device against it), on-chip loopback self-test with nothing attached, CRC syndrome readout for locating a flipped bit, a timing-margin warning before the CRC starts failing |

The rest of this document is how it works, how I know it works, and where it doesn't.

## 1. Architecture

```mermaid
flowchart LR
  pins["tt_um pins<br/>(2-flop synchronizer,<br/>glitch filter)"] --> E0
  E0["µE0<br/>physical engine<br/>512 words<br/>timer, edges, pins"] -- "16-bit words<br/>4-entry FIFO,<br/>backpressure" --> E1["µE1<br/>protocol engine<br/>512 words<br/>decisions"]
  E1 -- "TX FIFO<br/>(bytes to send)" --> E0
  E0 <--> BP["bit pipe<br/>NRZI, stuffing, CRC,<br/>byte assembly"]
  BP <--> CR["clock recovery<br/>(digital PLL,<br/>Manchester decode)"]
  PT["profile table<br/>4 profiles x 24 bytes"] --> BP
  E1 -- "cfg_wr / profile" --> PT
  E0 --> SH["Shadow comparators<br/>+ 64-record trace SRAM<br/>per engine"]
  E1 --> SH
```

**Two engines, split by time scale.** µE0 is the physical layer: it waits for edges, times bits, drives and
samples pins, and feeds the bit pipe. Its instructions are timed to the cycle, so a program's timing is
predictable from its text. µE1 is the protocol layer: it pops 16-bit words from µE0, branches on their bits,
decides what to send back, and reconfigures the bit pipe at run time. µE1 never touches timing, which means a
protocol's slow decisions (is this my address? is this command 0x9F?) don't stretch its fast ones.

The FIFO between them has hardware backpressure: a full FIFO stalls µE0's push, an empty one stalls µE1's pop.
That is the one piece of the design where a bug would be silent and catastrophic, so it is the one piece with an
unbounded formal proof (section 4).

**The bit pipe is the reason this is fast enough.** A pure microcode engine at 50 MHz can bit-bang UART, but
not USB with stuffing and CRC16 on the fly. The bit pipe does NRZI decode, bit un-stuffing, a configurable CRC
(any width up to 32, any polynomial, init and residue) and byte assembly, one bit per `pipe_bit` instruction.
Its transmit side does the same in reverse. What it does is set by a *profile*: 24 bytes in a 4-profile table,
loaded with the program and rewritable by µE1 while running. Nothing in it says "USB" or "CAN": CAN's CRC-15,
USB's CRC5 and CRC16, Ethernet's CRC-32 and PS/2's odd parity (a 1-bit CRC, it turns out) are all just profiles.

**Clock recovery.** A second-order digital PLL places a sample strobe mid-bit, so a receive loop needs no
calibrated waits and tolerates a sender whose clock is off. It also decodes Manchester, which is how 10 Mbit
Ethernet receive is a single µE0 instruction per frame.

**Manchester transmit.** The mirror image: one µE0 instruction sends a whole Ethernet frame, taking bits from the
transmit pipe (which appends the CRC-32) and putting each on the pin as two half-bits. Its output uses both
clock edges, so edges land on a 10 ns grid instead of 20 ns (section 2 says why that matters).

**Loading.** After reset, a host sends a prescale byte, the profile bytes and both programs over the chip's own
pins, one strobed byte at a time, then reads back an XOR checksum and pulses `go`. `tdasm` writes the sequence.
Instruction memory is two IHP 512x8 SRAM macros per engine (one per byte lane), 512 words each.

**Safety rails.** Every input goes through a 2-flop synchronizer and a glitch filter with two stages: one ignores
a change that doesn't last n clocks, the other ignores any change until the last one has held for a set gap, so a
contact bouncing right after a real edge is removed without delaying the edge. A program that runs past its last loaded
instruction halts with its pins held instead of executing whatever the SRAM powered up with. Where both engines
drive the same pin, µE1 wins, by a documented rule rather than by accident.

The instruction set is small enough to fit on one screen. It is in
[`tools/tdasm/README.md`](../tools/tdasm/README.md); the encodings are in `lib/engine.ml` and
`lib/protocol_engine.ml`.

## 2. Protocols

Every row runs as a program on the same chip. "Verified" means against an independent model of the other
device in the bench, through the real `tt_um` pins, at the shipped 50 MHz clock.

| Program | Role | Speed | What makes it interesting |
|---|---|---|---|
| SPI master | controller | Set by the program (timed waits) | The first program. Proof the split works. |
| I2C master read | controller | Set by the program (timed waits) | Open-drain via `release`, ACK checked by µE1. |
| UART 8N1 echo | both ends | 115200 baud | No UART hardware at all. Sender baud tolerance measured at -5.50% to +5.25%. Waits for 8 bit times of idle line at power-up so a busy line is never misread. |
| PS/2 keyboard to UART | host (the keyboard clocks), UART out | PS/2 spec | Odd parity as a 1-bit CRC. Uses PS/2's own host inhibit as flow control. Three mechanisms (start-up inhibit, flow control, glitch filter), each shown necessary by a run without it. |
| SWD host | controller | Set by the program (timed waits) | Reads an ARM debug port's DPIDR, retries on WAIT, stops on FAULT. The 32-bit data phase is one loop counted by the transmit pipe. |
| SPI target | **target** | SCK up to 4.17 MHz (measured; one cycle faster fails) | The external master owns the clock. Command 0x9F returns a 3-byte ID; anything else is echoed. A transaction can end mid-byte. |
| I2C target | **target** | 100 kHz to 1 MHz, and a 3 MHz out-of-spec master | A PCF8574-style I/O expander at 0x20. µE1 decides every ACK while µE0 holds SCL low, so clock stretching comes for free. |
| CAN node | **peer** | 500 kbit/s | Standard and extended frames, CRC-15, ACKs every good frame and never a bad one, outputs change only after the CRC passes. 160 random frames, 23 of them corrupted. |
| USB low-speed receive | device side | 1.5 Mbit/s | Four instructions. With clock recovery, senders from -2% to +2% (USB allows 1.5%). |
| USB low-speed transmit | device side | 1.5 Mbit/s | µE1 picks the packet at run time. Differential D-/D+, correct EOP. |
| 10 Mbit Ethernet receive | receiver | 10 Mbit/s (5 clocks a bit) | One µE0 instruction per frame. 30 of 30 frames with ±10 ns of jitter. |
| 10 Mbit Ethernet transmit | sender | 10 Mbit/s | One µE0 instruction per frame, CRC-32 appended by the pipe, every edge on the 10 ns grid. |
| 10BASE-T link | sender, idle and busy | 10 Mbit/s, a link pulse every 16 ms | A port with nothing to send must still pulse every 16 ms ±8 ms or the other end drops the link. Two timing loops, so the pulses keep going while the host holds SEND. Accepted by an independent model of the receiving end at its strictest settings. |

The last six rows exist because of the competition's main question: can it do protocols it wasn't designed for?
The chip's design was frozen around controller roles. Target roles are harder for a microcode machine, because
the other side sets the pace and a slow decision is a missed bit. Each target program got there with a trick
rather than hardware:

- **SPI target.** The first version topped out at 2.78 MHz. The bottleneck wasn't µE0 sampling bits, it was µE1
  taking too long to decide whether the byte was 0x9F. µE0 now hands µE1 the first 7 bits early, µE1 decides on
  those, and checks the eighth when it arrives. 4.17 MHz.
- **I2C target.** I2C lets a target hold SCL low while it thinks. So the slow part (µE1 deciding whether to ACK)
  just stretches the clock, and a master that is too fast gets slowed to what the chip can serve.
- **CAN extended frames.** The bit pipe finds a CRC at a byte boundary. A standard CAN frame can be padded so its
  CRC lands on one; an extended frame's CRC always ends four bits past one. µE0 now follows CAN's stuffing rule
  itself and pushes a marker for every stuff bit, so µE1 can count its way to the CRC. Pure program change.

### Ethernet transmit, the one that needed hardware

10 Mbit Ethernet at 50 MHz is 5 clocks a bit, and Manchester puts an edge in the middle of every bit: 2.5 clocks
in. A register on the rising edge can only put it at 2 or 3, which is 10 ns off before anything else goes wrong.
The UNH-IOL 10BASE-T conformance tests allow ±11 ns, and TI's guidance for the low-power variant ±5.5 ns, so a
transmitter that starts 10 ns off has spent the whole budget before the pads, the driver and the cable get a say.
No program fixes that, so this is the one place I added hardware after the freeze: a unit whose output is an XOR
of a rising-edge and a falling-edge register, which gives a 10 ns grid with no glitches and no clock multiplexer
on the pad. cocotb records every edge at 1 ns resolution; all of them land on the grid.

Two bugs are worth telling, because the tests that should have caught them were passing.

- **The negative blip.** After a frame, 10BASE-T wants the line held positive for a while (TP_IDL) and then
  quiet. The transmit suite checked the first cycle after the frame and checked that TX- stayed the complement
  of TX. Both were true. What it didn't check was the *second* cycle, where the line went negative: the transmit
  instruction shares an opcode with the ordinary pin-setting one, and when it finished, the ordinary path wrote
  the pipe's idle bit over the end of the frame. The link-pulse program found it, because it was the first test
  that looked at the line for a long time after a frame. The fix is one condition, the suite now checks every
  cycle of the hold, and a mutation puts the bug back to prove it would be caught.
- **The slow corner.** The first harden with the transmitter missed timing at the slow corner (1.08 V, 125 °C)
  by 0.19 ns, on the debug mirror pins. The falling-edge register has half a clock to reach a pad, and its XOR
  was sitting in front of four layers of pin muxes. Logically nothing needed to change, so I moved the XOR to the
  very end: every pin is now `rest ^ (mask & q_n)`, with the muxes seeing only rising-edge logic.
  The re-harden met timing with +0.525 ns of setup slack at the slow corner. That is less than the +2.20 ns the
  chip had before Ethernet transmit, and the worst path is now this half-clock path, not the clock recovery. It
  passes, but it is the thinnest margin on the die, and I'd rather say so than let the old number stand.

The link program came from reading the conformance tests instead of the summary of them. A 10BASE-T port with
nothing to send must still send a 100 ns link pulse every 16 ms ±8 ms, and the tests measure that interval from
the end of the last frame, not the last pulse. My first version stopped pulsing after a frame until the host
dropped SEND, so a host that held SEND for 9 ms would have taken the link down. The program now has two loops
with identical timing, one waiting for SEND and one for it to drop, and the suite holds SEND for 20 ms to check a
pulse still arrives.

Without a board there is no real link partner, so I wrote one. `gl_test/tenbase_t.py` models the receiving end
from the published test limits and shares no code with the chip or the other benches. Wherever the standard
allows a range it takes the strict end: 10 pulses, each 7 to 25 ms after the last, before the link comes up; no
link from data alone (like the auto-negotiating network card in a modern laptop); every zero crossing within
5.5 ns of where it belongs; TP_IDL positive then zero, never negative. Before it grades the chip it grades itself,
on 11 lines from its own encoder, including a rising-edge-only transmitter and this chip's own negative-blip bug.
Both must be rejected, and are. Then it accepts every frame the chip sends.

## 3. Things this architecture makes possible

These fall out of the split between engines and the generic bit pipe. None of them is a protocol block.

**Shadow mode: the same program as generator or checker.** Each engine can run in Drive (normal) or Shadow. In
Shadow, the engine runs the *same program with the same timing*, but its pads are released and every drive
becomes a claim checked against the wire, which something else is driving: the device under test, a reference
device, or the other engine. A mismatch is logged with the program counter of the claim, which pins disagreed,
what the wire actually showed and a timestamp. So a program written to *emulate* one side of a protocol also
*verifies* a real implementation of that side, and the mismatch log says where and when the real device diverged.
Check mode compares while still driving, which catches bus contention. On 8x4 each engine keeps 64 such records in
its own SRAM, read back over the pins.

Shadow is designed not to disturb what it watches: nothing about when an instruction executes depends on the
mode, so Shadow of a Drive program gives zero mismatches by construction (and a test checks the program counters
agree on every cycle). A full trace store drops and counts instead of stalling the engine. A checker that
changes the timing it checks is not a checker.

**Profile switching mid-packet.** USB uses CRC5 for tokens and CRC16 for data, on the same wire. µE1 reads the
packet ID and switches the bit pipe's profile before the payload arrives, so one program decodes both. Controls
show that neither fixed profile can. The same mechanism runs a USB-to-UART bridge with two profiles at once.

**Link health, not just pass/fail.** The status word includes the clock recovery's timing margin, in 64ths of a
bit. µE1 can branch on it and raise a warning while the CRC is still passing, so a host learns a link is
degrading before it starts losing packets. For a failed CRC, µE1 can read the syndrome; for all 80 single-bit
errors in a USB data packet it is unique, so the host can name the flipped bit.

**Self-test with nothing attached.** One configuration byte is a loopback mask: masked pins read the chip's own
output and their pads are never driven. The self-test program sends a USB packet out through the transmit pipe
and back in through the receive pipe, checks CRC, stuffing, alignment and length, and raises PASS. It is the first
thing to run on a fresh chip, and it needs no external hardware.

## 4. Verification approach

The principle: **every claim gets a test that would fail if the claim were false, and I check that it fails.**
Most of what follows is that principle applied at different levels.

**Independent references, not self-consistency.** Every protocol test checks the chip against a model of the
other device written separately in the bench: a reference USB encoder, a CAN frame builder with its own CRC-15,
an SPI master, an I2C master that checks the chip's ACKs, a keyboard at the fast end of the PS/2 timing, an
ARM debug port. The chip never grades its own homework. Where the real standard publishes a check value (USB's
SETUP token, Ethernet's CRC-32 residue) the test uses it.

**Controls.** For every mechanism a program depends on, there is a run with that mechanism removed, and it must
fail. The SPI target without its MISO release, the I2C target without clock stretching, the CAN node without
stuff marks (5 extended frames, none ACKed), the PS/2 bridge without each of its three protections. A test that
passes either way isn't testing anything.

**Mutation testing.** `scripts/run_tx_mutation_test.sh` injects 62 deliberate hardware faults, one at a time, into
a scratch copy of the RTL: a wrong CRC polynomial (in both directions, which loopback alone can't see), Shadow
comparing inverted, a Shadow engine still driving its pins, the trace store committing a record before its last
byte, a Manchester mid-bit edge half a clock late, and so on across the transmit pipe, clock recovery,
synchronizer, glitch filter, halt guard and timer. The test suites catch every one. Program-level faults (a parity bit cleared in the SWD request, the
UART's half-bit wait mistimed) are checked the same way by hand.

**Measured limits, not assumed ones.** Where a spec number matters, the test sweeps until it breaks and reports
where. SPI target: 4.17 MHz passes, the next step up fails. UART: sender baud tolerance -5.50% to +5.25%. Clock
recovery: lock boundary measured at 6.75% against a model's prediction of 7.0%. Ethernet: ±10 ns of jitter, 30 of
30 frames. Jitter is stated in nanoseconds rather than clock cycles, so the number means the same thing whatever
the clock.

**Formal proof where exhaustive matters.** The inter-engine FIFO is proved with SymbiYosys (PDR) on the generated
Verilog for *all* reachable states and input sequences: flags agree with fill level, data comes out in order with
nothing lost or duplicated, push-when-full and pop-when-empty are ignored, and a full FIFO always makes room. Six
cover statements show the proof isn't vacuous. A bounded-exhaustive check of all 4^10 push/pop sequences backs it
up in simulation.

**The shipped Verilog and the gate-level netlist.** The Hardcaml simulations (48 Cyclesim suites) use a behavioral
RAM, so they can't see the real SRAM macros' byte lanes, shared address port or write-through timing, and they
treat every register as rising-edge, so they can't see the Manchester transmitter's falling-edge half either. A
cocotb bench (19 tests) loads and runs every program through the real pins on the exact `tt_um_dual.v` that gets
hardened, with IHP's vendor SRAM model, and then runs again on the post-layout gate-level netlist. Before the
Ethernet transmitter, that was 16 of 16 on the 8x4 netlist. With it, 18 of 18 pass at gate level.
The strict link-partner test needs 11 link pulses, too long for gate-level simulation, so it is skipped
there, and the same program is checked against the lenient partner.

**The toolchain is tested against the hardware.** Every `tdasm` example assembles to exactly the bytes in the
cocotb vectors, which are generated from the Hardcaml programs. If the assembler and the hardware disagree about
an encoding, the test fails. Fourteen malformed sources are each refused with the right error.

**One command.** `scripts/run_regression.sh` runs every suite, regenerates the Verilog and the vectors, and fails
if any committed copy is stale, so the repository can't quietly drift from what was tested.

## 5. Physical design

- **Process and flow:** IHP `ihp-sg13cmos5l` through Tiny Tapeout's flow (LibreLane), 8x4 tiles. Magic DRC 0, LVS
  clean, antenna 0, no slew or capacitance violations, TT precheck passes, all on the final harden with the
  Ethernet transmitter.
- **Clock:** 50 MHz. I tried 70, then 60. At 60 MHz the last failing path was the clock recovery's phase update,
  which is a true feedback loop: pipelining it would change how the receiver tracks, and the measured USB and
  Ethernet tolerances were the reason for having it. I set the fallback rules before trying ("only numbers
  measured at the shipped clock get quoted"), so 50 MHz was a decision rather than a negotiation. Every number in
  this document is measured at 50 MHz.
- **SRAM macros:** six IHP 512x8 macros in one flipped row along the bottom of the die. Their power pins sit on
  the same metal layer as the top of the tile's power grid, where the standard power generator can't reach them,
  so `src/pdn_macro_bridge.tcl` draws the connections by hand.
- **What 8x4 bought:** the extra area went to storage, not logic: the Shadow trace grew from 4 records to 64 per
  engine. The first 8x4 harden failed Magic DRC on one rule beside a macro; KLayout's deck on the real layout said
  it was clean, but Magic checks the macro's blackbox without the rule's run-length condition, and Magic failing
  fails the flow. A thin routing keep-out beside each macro made both tools agree.

## 6. Limits, honestly

- **Half duplex where µE0 is the only timer.** The UART echo can't receive while it is sending. A host that doesn't
  wait for each echo loses bytes; the program recovers when the host pauses.
- **CAN is error-passive.** An error-active CAN node must keep error counters, and µE1 has no registers to keep
  them in. The node never sends active error frames, which the standard allows, and it ACKs only good frames.
  Extended frames are received, CRC-checked and ACKed, but only standard ID 0x123 drives the outputs.
- **SPI target tops out at SCK 4.17 MHz.** Fine for configuration-style devices, not for flash-speed SPI.
- **Ethernet transmit stops at the pin.** TX+ and TX- need an off-chip line driver and transformer, as receive
  does, and nothing has been plugged into a real 10BASE-T partner. The receiving station is a model: it checks
  timing, framing, the CRC and the link rules, and says nothing about amplitude, pulse shape, the pads or the
  cable. No auto-negotiation either; a 10BASE-T-only port doesn't need it, and an auto-negotiating partner falls
  back on seeing plain link pulses.
- **FPGA: as far as it goes without a board.** The shipped Verilog, with the SRAM macros swapped for block RAM,
  places and routes on a Tang Nano 20K's Gowin GW2AR-18 at 30% of the LUTs and meets 50 MHz on three seeds (75 to
  76 MHz; an earlier build of the same Verilog gave 62, so I'd count on about 60). Those are open-source timing
  models, the pins are arbitrary and the PLL isn't set up, so it's a fit-and-timing check, not a prototype.
  `scripts/run_fpga_timing.sh` reruns it.
- **This is simulation and gate-level evidence, not silicon.** The chip hasn't been fabricated. Everything above is
  measured in simulation of the RTL, the shipped Verilog and the post-layout netlist.

## 7. Using it

1. Write a program in `tdasm` syntax: a `.phys` section for µE0, a `.protocol` section for µE1, profile bytes.
2. `tdasm --load` writes the byte sequence; any microcontroller (the Tiny Tapeout demo board's RP2040 included)
   strobes it into the chip, checks the checksum and pulses `go`.
3. Run `selftest.tds` first on a new chip. PASS on `uio[4]` means the engines, FIFO, both pipes and the loader all
   work, with nothing attached.

**[CONFIRM: MicroPython loader for the demo board, if it lands before the deadline.]**

## 8. How it was built, and how AI tools were used

The RTL is written in Hardcaml (OCaml); the Verilog is generated. The assembler is written in Axiom.

**[CONFIRM: this section is yours to write or rewrite. Below is a starting point built from the README's
disclosure; adjust the proportions to what actually happened.]**

I used Claude (Anthropic's model, through Claude Code) throughout. The chip's architecture and most of its RTL
are mine. Claude wrote most of the tests and much of the documentation, ran long debugging sessions with me, and
wrote the `tdasm` assembler and loader in Axiom, which is then checked byte for byte against vectors generated
from the hardware.

Neither of us caught the biggest mistake of the project. For weeks the design was built for IHP's sg13g2 process,
not the competition's CMOS5L. I found out when I asked an unrelated question in the Tiny Tapeout Discord, and
someone asked which process I was on, then pointed out it wasn't the one I was asking about. After checking that
against Jane Street's own announcement, Claude helped speed up the retarget. So that one goes to a stranger on
Discord, and the lesson stuck: check the assumption everything else rests on against a primary source.

The verification approach above is partly a response to working with an AI: tests against independent references,
controls that must fail and injected faults that must be caught are how I made sure neither of us was fooling the
other, or ourselves. A test written by the same hand as the code can share its blind spot, whether that hand is
mine or a model's. A mutation that survives doesn't care who wrote it.

## 9. Where to look

- [`README.md`](../README.md): the verification table with a command for every row.
- [`ROADMAP.md`](../ROADMAP.md): the build log, including every bug and measurement.
- [`docs/design/design_rationale.txt`](design/design_rationale.txt): why it's built this way, and every change of
  direction.
- [`tools/tdasm/`](../tools/tdasm/): the instruction set, the assembler and the example programs.
