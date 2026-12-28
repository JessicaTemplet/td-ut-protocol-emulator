# TD-µT: one chip, thirteen programs, no protocol blocks

*Entry for Jane Street's protocol emulator ASIC competition. Tiny Tapeout, IHP CMOS5L, 8x4 tiles, 50 MHz.*

## The short version

TD-µT is for anyone who needs to stand in for one side of a serial bus, or check a real device against it, on the
bench.

It has no UART, no SPI block, no I2C block and no CAN controller. It has two small microcode engines, a 4-entry FIFO
between them, and a handful of generic helpers that do bit-level work too fast for software (a configurable CRC and
bit-stuffing pipe, a digital PLL for bit-clock recovery, a glitch filter). Every protocol is a program loaded over
the chip's own pins.

Thirteen programs run on it, covering eight protocols. I count a protocol once however many roles the chip plays in
it: SPI and I2C each run as master and as target, USB low speed and 10 Mbit Ethernet each send and receive, and
Ethernet transmit has a second program for the full 10BASE-T link. Six of the thirteen were added after the
hardware was frozen, and three of those put the chip on the *other* side of the bus (SPI target, I2C target, CAN
node), where something else sets the pace and the chip has to keep up. Ethernet transmit is the one that needed
hardware: a generic Manchester transmitter that uses both clock edges, because no program can put an edge half a
clock in.

To take my own choice out of it, I also committed a list of ten protocols with no programs, and let a public
random beacon pick three after the commit was pushed. It picked DALI, Modbus RTU and 1-Wire. All three run, with no
change to the hardware ([`random_trial.md`](random_trial.md), and section 2).

| | |
|---|---|
| Programs (13) | SPI master, I2C master, UART echo, PS/2 keyboard to UART bridge, SWD host, SPI target, I2C target, CAN node (standard and extended frames), USB low-speed receive and transmit, 10 Mbit Ethernet receive and transmit, 10BASE-T link |
| Random trial | 3 of 3 pass: DALI receiver, Modbus RTU server, 1-Wire bus master, drawn by drand from a list of 10 committed beforehand. No hardware change. sigrok's decoders agree. |
| Hardware changes for the six late programs | None. They ran on the 8x4 layout as it was already hardened. The RTL changed later for Ethernet transmit (section 2) and for the two Shadow fixes (section 3), and was hardened again. |
| Clock | 50 MHz, timing met at all three corners (worst setup slack +0.14 ns, worst hold +0.049 ns, worst case across corners) |
| Area | 8x4 tiles, 47.5% utilization, six IHP 512x8 SRAM macros |
| Verification | 51 Cyclesim suites, 20 cocotb tests on the shipped Verilog (19 on the gate-level netlist), an independently written model of a 10BASE-T receiving station, an unbounded formal proof of the FIFO, an unbounded formal proof that Shadow of a Drive program logs nothing (which found two RTL bugs, both fixed), the post-layout netlist proved equivalent to the RTL (304 of 304 partitions), 63 injected hardware faults all caught. Every check and its command: [`verification.md`](../verification.md). |
| FPGA | The self-contained self-test passes on a real Tang Nano 20K, and its control build fails, run on Carl Karsten's board through fpgas.online. Bitstreams for the ULX3S and OrangeCrab are checked in simulation only. The Verilog also meets 50 MHz on a Tang Nano 20K. |
| Toolchain | `tdasm`, an assembler and loader with 15 example programs (the 13, a second USB receive that uses the clock recovery, and the self-test) |
| Unusual tricks | Shadow mode (the same program generates traffic *or* checks a real device against it), on-chip loopback self-test, CRC syndrome readout for locating a flipped bit, a timing-margin warning before the CRC starts failing |
| How it was built | The architecture and most of the RTL and tests are mine. Claude (through Claude Code) wrote most of the documentation and the `tdasm` assembler, reviewed and corrected the tests, and helped find bugs and fix sign-off problems; every piece Claude touched has a check that doesn't depend on Claude being right ([section 8](#8-how-it-was-built-and-how-ai-tools-were-used)). |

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

**Two engines, split by time scale.** µE0 is the physical layer: it waits for edges, times bits and drives pins,
timed to the cycle, so a program's timing is readable from its text. µE1 is the protocol layer: it pops 16-bit
words from µE0, branches on them and decides what to send back. µE1 never touches timing, so a protocol's slow
decisions (is this my address?) don't stretch its fast ones. The FIFO between them has hardware backpressure, and
since a bug there would be silent and catastrophic, it is the piece with an unbounded formal proof.

**The bit pipe is the reason this is fast enough.** A pure microcode engine at 50 MHz can bit-bang UART, but not
USB with stuffing and CRC16 on the fly. The bit pipe does NRZI decode, bit un-stuffing, a configurable CRC (any
width up to 32, any polynomial, init and residue) and byte assembly, one bit per `pipe_bit` instruction, and its
transmit side does the same in reverse. What it does is set by a *profile*: 24 bytes in a 4-profile table, loaded
with the program and rewritable by µE1 while running. Nothing in it says "USB" or "CAN": CAN's CRC-15, USB's CRC5
and CRC16, Ethernet's CRC-32 and PS/2's odd parity (a 1-bit CRC, it turns out) are all just profiles.

**Clock recovery and Manchester.** A second-order digital PLL places a sample strobe mid-bit, so a receive loop
needs no calibrated waits and tolerates a sender whose clock is off. It also decodes Manchester, so 10 Mbit
Ethernet receive is one µE0 instruction per frame. The Manchester transmitter is the mirror image (section 2).

**Loading.** A host strobes a prescale byte, the profile bytes and both programs into the chip's own pins, reads
back an XOR checksum and pulses `go`. `tdasm` writes the sequence. Each engine has 512 words in two IHP 512x8
SRAM macros.

**Safety rails.** Every input goes through a 2-flop synchronizer and a two-stage glitch filter: one stage ignores a
change that doesn't last n clocks, the other ignores any change until the last one has held for a set gap, so a
contact bouncing right after a real edge is removed without delaying the edge. A program that runs past its last
loaded instruction halts with its pins held instead of executing whatever the SRAM powered up with. Where both
engines drive the same pin, µE1 wins, by a documented rule rather than by accident.

The instruction set fits on one screen: [`tools/tdasm/readme.md`](../tools/tdasm/readme.md), with the encodings in
`lib/engine.ml` and `lib/protocol_engine.ml`.

## 2. Protocols

Every row runs as a program on the same chip. "Verified" means against an independently written model of the
other device in the bench, through the real `tt_um` pins, at the shipped 50 MHz clock.

| Program | Role | Speed | What makes it interesting |
|---|---|---|---|
| SPI master | controller | Set by the program | The first program. Proof the split works. |
| I2C master read | controller | Set by the program | Open-drain via `release`, ACK checked by µE1. |
| UART 8N1 echo | both ends | 115200 baud | No UART hardware. Sender baud tolerance -5.50% to +5.25%. |
| PS/2 keyboard to UART | host, UART out | PS/2 spec | Odd parity as a 1-bit CRC; PS/2's own host inhibit as flow control. |
| SWD host | controller | Set by the program | Reads an ARM debug port's DPIDR, retries on WAIT, stops on FAULT. |
| SPI target | **target** | SCK up to 4.17 MHz (one cycle faster fails) | 0x9F returns a 3-byte ID, anything else is echoed; a transaction can end mid-byte. |
| I2C target | **target** | 100 kHz to 1 MHz, and 3 MHz out of spec | A PCF8574-style I/O expander at 0x20, clock stretching for free. |
| CAN node | **peer** | 500 kbit/s | Standard and extended frames, ACKs good frames only, outputs change only after the CRC passes. 160 random frames, 23 corrupted. |
| USB low-speed receive | device side | 1.5 Mbit/s | Four instructions. With clock recovery, senders from -2% to +2% (USB allows 1.5%). |
| USB low-speed transmit | device side | 1.5 Mbit/s | µE1 picks the packet at run time. Differential D-/D+, correct EOP. |
| 10 Mbit Ethernet receive | receiver | 10 Mbit/s (5 clocks a bit) | One µE0 instruction per frame. 30 of 30 frames with ±10 ns of jitter. |
| 10 Mbit Ethernet transmit | sender | 10 Mbit/s | One µE0 instruction per frame, every edge on the 10 ns grid. |
| 10BASE-T link | sender, idle and busy | a link pulse every 16 ms | Pulses keep going while the host holds SEND. Accepted by the receiving-station model at its strictest settings. |

The two engines are two layers of one protocol (timing, and decisions), not two independent protocol engines, so
the chip runs one protocol program at a time. It plays both roles, and one program can bridge two protocols (PS/2
in, UART out).

The design was frozen around controller roles. Target roles are harder for a microcode machine, because the other
side sets the pace and a slow decision is a missed bit. Each target got there with a trick rather than hardware:

- **SPI target.** The first version topped out at 2.78 MHz. The bottleneck wasn't µE0 sampling bits, it was µE1
  taking too long to decide whether the byte was 0x9F. µE0 now hands µE1 the first 7 bits early, µE1 decides on
  those, and checks the eighth when it arrives. 4.17 MHz.
- **I2C target.** I2C lets a target hold SCL low while it thinks, so µE1's slow ACK decision just stretches the
  clock, and a master that is too fast gets slowed to what the chip can serve.
- **CAN extended frames.** The bit pipe finds a CRC at a byte boundary. A standard CAN frame can be padded so its
  CRC lands on one; an extended frame's CRC always ends four bits past one. µE0 now follows CAN's stuffing rule
  itself and pushes a marker for every stuff bit, so µE1 can count its way to the CRC. Pure program change.

### Three protocols picked at random

Every program above was chosen by me, which leaves room to argue that I chose what the hardware happened to suit.
So before writing any more, I committed a list of ten protocols the chip had no program for (1-Wire, DMX512, LIN,
HDMI-CEC, NEC infrared, Wiegand, WS2812, DALI, I2S, Modbus RTU), each with what its program would have to do, plus
a script that picks three using a drand beacon round that had not been published yet. The commit reached GitHub
2.5 hours before that round. The rules: no change under `lib/`, `src/` or `bin/`, anything unfinished counts as a
fail, no redraw.

The draw picked DALI, Modbus RTU and 1-Wire. All three pass their benches and sigrok's decoders:

- **DALI receiver.** Bi-phase at 1200 bit/s. Every bit is timed from the last mid-bit edge, so a sender ±12% off
  still decodes (the standard allows ±10%).
- **Modbus RTU server.** µE1 checks the request bit by bit, and the transmit pipe generates the reply's CRC-16.
  Requests for anyone else are skipped using Modbus's own 3.5-character silence, which µE1 asks for over a looped
  pin.
- **1-Wire bus master.** Every slot is the same code: an open-drain EMIT_TX writes the bit, and a read slot is a
  write-1 slot. The transmit pipe counts the slots, and the receive pipe checks the ROM's CRC-8.

Two first attempts failed, both noted in [`random_trial.md`](random_trial.md). The DALI program sent its UART
bytes bit-reversed, because both pipes shared an MSB-first profile, and one instruction fixed it. The Modbus bench
had the load checksum wrong. Neither was a hardware problem.

### Ethernet transmit, the one that needed hardware

10 Mbit Ethernet at 50 MHz is 5 clocks a bit, and Manchester puts an edge mid-bit: 2.5 clocks in. A rising-edge
register can only put it at 2 or 3, 10 ns off before anything else goes wrong, against ±11 ns in the UNH-IOL
conformance tests (±5.5 ns in TI's guidance for the low-power variant). That spends the budget before the pads,
the driver and the cable get a say.
No program fixes that, so this is the one protocol I added hardware for after the freeze: a unit whose output is an XOR
of a rising-edge and a falling-edge register, which gives a 10 ns grid with no glitches and no clock multiplexer on
the pad. It isn't an Ethernet block. It Manchester-encodes whatever the transmit pipe hands it, at whatever bit
period the profile sets, so any Manchester line up to 10 Mbit/s gets the same half-clock placement. cocotb records
every edge at 1 ns resolution; all of them land on the grid.

Two bugs are worth telling, because the tests that should have caught them were passing.

- **The negative blip.** After a frame, 10BASE-T wants the line held positive (TP_IDL), then quiet. The suite
  checked the first cycle after the frame, and it was fine. The *second* cycle went negative: the transmit
  instruction shares an opcode with the ordinary pin-setting one, and when it finished, the ordinary path wrote
  the pipe's idle bit over the end of the frame. The link-pulse program found it, being the first test to watch
  the line long after a frame. The fix is one condition; the suite now checks every cycle of the hold, and a
  mutation puts the bug back to prove it would be caught.
- **The slow corner.** The first harden with the transmitter missed timing at the slow corner (1.08 V, 125 °C)
  by 0.19 ns. The falling-edge register has half a clock to reach a pad, and its XOR sat in front of four layers
  of pin muxes. I moved the XOR to the very end (`rest ^ (mask & q_n)`, same logic), and the re-harden met timing
  with +0.525 ns. The final layout, built with the tools Tiny Tapeout uses for this shuttle, has +0.14 ns. That is
  much less than the +2.20 ns the chip had before Ethernet transmit, and this register still starts the worst path on
  the die. That path ends at `uo_out[7]`, a debug mirror of the pins; the worst one ending at a `uio` pin has
  +0.55 ns. It passes, but it is the thinnest setup margin I have, and I'd rather say so than let the old number stand.

The link program came from reading the conformance tests instead of the summary of them. An idle 10BASE-T port
must send a link pulse every 16 ms ±8 ms, measured from the end of the last frame. My first version stopped
pulsing after a frame until the host dropped SEND, so a host holding SEND for 9 ms would have taken the link down.
It now has two loops with identical timing, and the suite holds SEND for 20 ms to check a pulse still arrives.

Without a board there is no real link partner, so I wrote one. `gl_test/tenbase_t.py` models the receiving end
from the published test limits, shares no code with the chip or the other benches, and takes the strict end of
every range: 10 pulses before the link comes up, every zero crossing within 5.5 ns of where it belongs, TP_IDL
never negative. Before it grades the chip it grades itself, on 11 lines from its own encoder, including a
rising-edge-only transmitter and this chip's own negative-blip bug. It rejects both, then accepts every frame the
chip sends.

## 3. Things this architecture makes possible

None of these is a protocol block; they fall out of the engine split and the generic bit pipe.

**Shadow mode: the same program as generator or checker.** Each engine runs in Drive (normal), Shadow or Check.
In Shadow the engine runs the *same program with the same timing*, but its pads are released and every drive
becomes a claim checked against the wire, which something else is driving: the device under test, a reference
device, or the other engine. A mismatch is logged with the program counter of the claim, the pins that disagreed,
what the wire showed and a timestamp, so a program written to *emulate* one side of a protocol also *verifies* a
real implementation of that side. Check mode compares while still driving, which catches bus contention. Each
engine keeps 64 records in its own SRAM, read back over the pins.

Nothing about when an instruction executes depends on the mode, and a test checks the program counters agree on
every cycle. That Shadow of a Drive program gives zero mismatches I first called true "by construction". A formal
proof (`scripts/run_formal_shadow.sh`) showed it was not quite: a Manchester frame is one stalled instruction that
drives its pins with no claim of its own, so a compare landing in its first cycles checked the newly driven pin
against a wire two cycles old, and Shadow of the Ethernet transmit logged a false mismatch at the very settle the
docs recommend. The comparator now holds while a frame runs, and the property is proved for every program,
configuration and input, without a depth bound. The control is the reverse: a
program with one deliberately wrong claim, run in Shadow against a correct driver, must log exactly a mismatch at
that claim's program counter, with the right pin and the level the wire actually had, and an episode end at the
next claim. It does, on the chip's real pins with nothing attached (`test_tt_um_dual_shadow`: pc 4 and pc 6, as
predicted) and in cocotb on the shipped Verilog. A full trace store drops and counts instead of stalling the
engine. A checker that changes the timing it checks is not a checker.

There is headroom left in the instruction set (several instructions have reserved payload bits, CAPTURE's and
FIFO_POP's among them), and the checker's contract already covers whatever goes there: Shadow compares the pin
registers that EMIT_STATE latches, not a list of instructions, so a new instruction that drives pins through those
registers is checked with no change to Shadow.

**Also:** µE1 switches the bit pipe's profile mid-packet (USB's CRC5 tokens and CRC16 data in one program); the
status word carries the clock recovery's timing margin, so a degrading link warns before the CRC fails; a failed
CRC's syndrome names the flipped bit (unique for all 80 single-bit errors in a USB data packet); and a loopback mask
lets the chip test itself with nothing attached (section 7).

## 4. Verification approach

The principle: **every claim gets a test that would fail if the claim were false, and I check that it fails.**
Every check and its command is in [`verification.md`](../verification.md).

**Independently written references, not self-consistency.** Every protocol test checks the chip against a model of
the other device written separately in the bench: a USB encoder, a CAN frame builder with its own CRC-15, an SPI
master, an I2C master that checks the chip's ACKs, a keyboard at the fast end of the PS/2 timing, an ARM debug
port. The chip never grades its own homework. Where the standard publishes a check value (USB's SETUP token,
Ethernet's CRC-32 residue) the test uses it.

**Controls.** For every mechanism a program depends on, a run with that mechanism removed must fail: the SPI target
without its MISO release, the I2C target without clock stretching, the CAN node without stuff marks (5 extended
frames, none ACKed), the PS/2 bridge without each of its three protections. A test that passes either way isn't
testing anything.

**Mutation testing.** `scripts/run_tx_mutation_test.sh` injects 63 deliberate hardware faults, one at a time, into
a scratch copy of the RTL: a wrong CRC polynomial (in both directions, which loopback alone can't see), Shadow
comparing inverted, a Shadow engine still driving its pins, the trace store committing a record before its last
byte, a Manchester mid-bit edge half a clock late, a Manchester frame that doesn't hold the Shadow comparator, and
so on. The suites catch every one, which also means none of the 63 is an equivalent mutant: an equivalent one would
survive. One candidate is left out on purpose, and the script says why: a rounding change in the clock recovery
moves the learned period by 0.02 cycle over 3000 bits, which no test can separate from jitter, so it could only
ever "survive". Program-level faults (a parity bit cleared in the SWD request, the UART's half-bit wait mistimed)
are checked the same way by hand.

**Measured limits, not assumed ones.** Where a spec number matters, the test sweeps until it breaks; the limits
in section 2 are where things broke, not where I stopped looking.

**Formal proof where exhaustive matters.** The inter-engine FIFO is proved with SymbiYosys (PDR) on the generated
Verilog for *all* reachable states and input sequences: flags agree with fill level, data comes out in order with
nothing lost or duplicated, push-when-full and pop-when-empty are ignored, and a full FIFO always makes room. Six
cover statements show the proof isn't vacuous.

**Netlist against RTL.** Yosys eqy proves the post-layout netlist computes what `tt_um_dual.v` computes, for all
inputs, cut at matched flip-flops: 304 of 304 partitions proved, and a single NAND2→NOR2 swap in the netlist is
caught.

**Someone else's decoders.** The benches' device models were written alongside the chip, so they could share a
misreading of a protocol. As a check against that, sigrok's own protocol decoders, written by other people for real logic analysers, read the chip's pins in seven protocol simulations (UART, SPI, I2C, SWD, CAN, USB transmit, PS/2 to UART) and agree with the benches byte for byte. For CAN, sigrok's decoder (libsigrokdecode 0.5.3)
reads data bytes from remote frames, which have none, so the script runs a copy with only that fixed. sigrok's
PS/2 decoder reads 12 clock edges per 11-bit frame, so for PS/2 the check is the chip's UART output.
sigrok also flags one bench frame: ID 0x7FF, which the original CAN 2.0 specification does not allow a node
to send. The chip ACKs it. `scripts/run_sigrok.sh`, picture in `docs/img/sigrok.svg`.

**The shipped Verilog and the gate-level netlist.** The Hardcaml simulations use a behavioral RAM and treat every
register as rising-edge, so they can't see the real SRAM macros or the Manchester transmitter's falling-edge half.
A cocotb bench loads and runs all thirteen programs through the real pins on the exact `tt_um_dual.v` that gets hardened,
with IHP's vendor SRAM model, and again on the post-layout netlist. The one test skipped at gate level needs 11
link pulses (too long to simulate there); the same program runs against the lenient partner instead.

**The toolchain is tested against the hardware.** Every `tdasm` example assembles to exactly the bytes in the
cocotb vectors, which are generated from the Hardcaml programs. `scripts/run_regression.sh` reruns the suites, the
injected faults, cocotb on the Verilog and the FIFO proof, and fails if any committed copy is stale, so the repository can't quietly drift from what was tested.

## 5. Physical design

- **Process and flow:** IHP `ihp-sg13cmos5l` through Tiny Tapeout's flow (LibreLane), 8x4 tiles. Magic DRC 0, LVS
  clean, antenna 0, no slew or capacitance violations, TT precheck passes, all on the final harden.
- **Clock:** 50 MHz. I tried 70, then 60. At 60 MHz the last failing path was the clock recovery's phase update,
  a true feedback loop: pipelining it would change how the receiver tracks, and the measured USB and Ethernet
  tolerances were the reason for having it. I set the fallback rules before trying ("only numbers measured at the
  shipped clock get quoted"), so 50 MHz was a decision rather than a negotiation. Every number in this document is
  measured at 50 MHz.
- **SRAM macros:** six IHP 512x8 macros in one row. The standard power generator can't reach their power pins, so
  `src/pdn_macro_bridge.tcl` draws the connections by hand.
- **What 8x4 bought:** storage, not logic: the Shadow trace grew from 4 records to 64 per engine. The first 8x4
  harden failed Magic DRC on one rule beside a macro that KLayout's deck called clean (Magic checks the macro's
  blackbox without the rule's run-length condition). A thin routing keep-out beside each macro made both agree.

## 6. Limits, honestly

- **Half duplex where µE0 is the only timer.** The UART echo can't receive while sending; a host that doesn't wait
  for each echo loses bytes until it pauses.
- **CAN is error-passive, and one ID drives the outputs.** An error-active CAN node must keep error counters, and
  µE1 has no registers to keep them in, so the node never sends active error frames (the standard allows that) and
  it ACKs only good frames. On a bus that needs an error-active node, keep a conventional CAN controller there and
  use this one to listen, ACK and react. Extended frames are received, CRC-checked and ACKed, but only standard ID
  0x123 drives the outputs. Another ID is a program change, not a hardware one: edit the bit tests in µE1's ID
  check in `can_node.tds` and reload.
- **SPI target tops out at SCK 4.17 MHz.** Fine for configuration-style devices, not for flash-speed SPI.
- **Ethernet transmit stops at the pin.** TX+ and TX- need an off-chip line driver and transformer, and nothing
  has been plugged into a real partner. The station model checks timing, framing, the CRC and the link rules, and
  says nothing about amplitude, pulse shape, the pads or the cable. No auto-negotiation; an auto-negotiating
  partner falls back on seeing plain link pulses.
- **FPGA: one board run.** On a Tang Nano 20K, with block RAM for the SRAM macros: 30% of the
  LUTs, 76.2 to 80.7 MHz on three seeds (an earlier build gave 62.1, so I'd count on about 60). Open-source timing
  models, arbitrary pins, no PLL: a fit-and-timing check, not a prototype. There is also a self-contained demo
  ([`fpga/README.md`](../fpga/README.md)): a sequencer loads the loopback self-test over the chip's own loader pins and
  shows PASS on an LED, with a control build that must FAIL. Carl Karsten connected his Tang Nano 20K to
  fpgas.online so I could run both remotely. Over the webcam the LEDs washed each other out, and by eye I couldn't be
  sure which ones were blinking. So I added a serial line per run and ran it again: the normal file printed
  `PASS chk=ok done=1 ok=1` on every line read, 752 runs, and the control printed `FAIL chk=ok done=1 ok=0` from its first run. The blink rates came later, from
  going through a [15-second clip](img/fpga_pass.mp4) of the normal file frame by frame: the status LED blinks at
  0.805 Hz, the PASS rate (FAIL would be 6.44). It is the self-test only, at 27 MHz, not a protocol against outside
  hardware.
- **This is simulation and gate-level evidence, not silicon.** The chip hasn't been fabricated.

## 7. Using it

1. Run `selftest.tds` first on a new chip. PASS on `uio[4]` means the engines, FIFO, both pipes and the loader all
   work, with nothing attached.
2. Write a program in `tdasm` syntax: a `.phys` section for µE0, a `.protocol` section for µE1, profile bytes.
3. `tdasm --load` writes the byte sequence; any microcontroller strobes it into the chip, checks the checksum and
   pulses `go`. On the Tiny Tapeout demo board, [`host/tdut_host.py`](../host/README.md) does this from the RP2 in
   MicroPython; its exact pin sequence is checked in cocotb on the RTL and the gate-level netlist, though it has not
   run on a real demo board yet.

## 8. How it was built, and how AI tools were used

The RTL is written in Hardcaml (OCaml); the Verilog is generated. The assembler is written in Axiom.

I used Claude (Anthropic's model, through Claude Code) throughout. The chip's architecture and most of its RTL
are mine, and so are most of the tests, which Claude reviewed and corrected (most of them needed it). Claude wrote
the vast majority of the documentation, ran long debugging sessions with me, and wrote the `tdasm` assembler and loader in
Axiom. Every piece Claude touched has a check that doesn't depend on Claude being right:

| Claude | Checked by | What the check caught | Me |
|---|---|---|---|
| Wrote the assembler (`tools/tdasm`) | Every one of the 15 examples must assemble to exactly the bytes the hardware's own programs generate; 14 malformed sources must each be refused | No encoder bug on record. Building it turned up three instruction-set changes that would be silent on a chip without the bit pipe, so the assembler targets this design only, and one rule that was too strict (a label name refused in both engines) | None of the assembler itself. I picked Axiom and contribute to the language (bug reports, the Windows target), but it turns out spotting bugs in a language and writing confidently in it are different skills. I tried. |
| Reviewed and corrected the Cyclesim and cocotb benches | Models of the other device written separately from the RTL, and a control run for each mechanism that must fail | Bugs in the benches themselves: the SWD target model read the pulled-up turnaround cycle as a start bit; the UART bench sent a frame with no idle line first, which exposed a real power-up case the chip now handles; the transmit suite checked only the first cycle after a frame and missed the negative blip until the link-pulse program found it | Wrote most of the benches. Most of them had mistakes Claude caught, so they are a joint effort. |
| Proposed the faults and wrote the mutation script | 63 injected faults, all caught, so none is equivalent; one candidate left out, with the reason in the script | It keeps the fixes honest: the negative blip went back in as a mutant to prove the new check catches it | Agreed the list. |
| Found RTL bugs | A finding counts only with a test that reproduces it | A whole-design review before the 70 MHz harden found the run-time pins reaching logic unsynchronized (STA's worst path started at `uio_in[3]`), now a 2-flop synchronizer. A directed test caught a race where a pipe instruction right after a profile switch lost its first bit (7 ones read back instead of 8), now an interlock | Fixed them. |
| Found and fixed sign-off problems in the CMOS5L retarget and the hardens | LVS, Magic DRC, antenna, timing at three corners and TT precheck on every harden | The SRAM macros' power pins out of reach of the standard power generator (now drawn by hand), a Magic DRC rule beside the macros that KLayout passed, the 0.195 ns slow-corner miss, and a LibreLane 3.1.0 bug that stopped the build when I moved to Tiny Tapeout's `ttihp27a` release (a mid-flow report fails with more than one timing corner, so those reports are skipped) | Reviewed and approved the fixes. |
| Wrote the documentation | Every number rechecked against the repo and the latest run before it goes in; rounded-up numbers get unrounded | Its own drift: a status summary still describing an older, smaller chip, inline code dropped from the datasheet page, an FPGA figure rounded from 74.7 up to 75 | Documentation was my weak spot: I glossed over things, Claude called me on it, and we moved the writing to Claude so it would be thorough and accurate. I review it. |
| Made some of the commits for me; 21 of them, 2026-11-14 to 2026-12-15, carry a `Co-Authored-By: Claude` line | `git log -i --grep='co-authored-by: claude'` lists all 21 | The line overstates it. Claude Code adds it by default to the commits it makes, whoever wrote the work. On these it means Claude reviewed, corrected and committed the work, not that it co-wrote it, except where a row above says it did the writing | Didn't know the line was being added until a check before submission. I left it on those 21, because removing it would rewrite the public history that the random trial's timestamp depends on ([`random_trial.md`](random_trial.md)). Later commits leave it off, including ones Claude Code makes for me. |

Neither of us caught the biggest mistake of the project. For weeks the design was built for IHP's sg13g2 process,
not the competition's CMOS5L. I found out when I asked an unrelated question in the Tiny Tapeout Discord, and
someone asked which process I was on, then pointed out it wasn't the one I was asking about. After checking that
against Jane Street's own announcement, Claude helped speed up the retarget. So that one goes to a stranger on
Discord, and the lesson stuck: check the assumption everything else rests on against a primary source.

A test written by the same hand as the code can share its blind spot, whether that hand is mine or a model's. That
is why every row above ends in a check that doesn't care who wrote the thing it checks. A mutation that survives
doesn't care who wrote it either.

## 9. Where to look

- [`verification.md`](../verification.md): every check, its command and the latest results.
- [`readme.md`](../readme.md): the map of the repository.
- [`build_log.md`](../build_log.md): the current status, then every bug, dead end and measurement, oldest first.
- [`docs/design/design_rationale.txt`](design/design_rationale.txt): why it's built this way, and every change of
  direction.
- [`tools/tdasm/`](../tools/tdasm/): the instruction set, the assembler and the example programs.
