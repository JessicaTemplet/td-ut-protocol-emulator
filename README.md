# TD-µT: reprogrammable dual-engine protocol emulator (Tiny Tapeout, IHP CMOS5L)

Entry for Jane Street's open-source protocol emulator ASIC challenge
(Tiny Tapeout, **IHP `ihp-sg13cmos5l`**, 8x4 tiles). Two small microcode
engines (µE0 physical layer, µE1 protocol layer) coupled by a 4-entry FIFO
with hardware backpressure; UART/SPI/I2C are *programs* loaded over a
byte-serial pin protocol, not hardwired blocks. Written in
[Hardcaml](https://github.com/janestreet/hardcaml); the shipped Verilog is
generated. Architecture, design history and the plan are in the documents below.

## Documents

* [`ROADMAP.md`](ROADMAP.md): where the project stands, the original plan item by item, and what remains.
* [`docs/design/design_blueprint.txt`](docs/design/design_blueprint.txt): the original architecture, with as-built revision notes.
* [`docs/design/design_rationale.txt`](docs/design/design_rationale.txt): why it is built this way, and every major change of direction
  (wrong-process retarget, flip-flop RAM, macro power, verification).
* [`tools/tdasm/`](tools/tdasm/): the assembler and program loader, with the instruction set for both engines and example
  programs (SPI master, I2C master read, UART echo, PS/2 keyboard to UART bridge, SWD host, SPI target, I2C target, CAN
  node, USB low-speed receive and transmit, 10 Mbit Ethernet receive and transmit, loopback self-test). It writes the load sequence for a host and vectors cocotb can
  replay. Written in [Axiom](https://github.com/chrispaig3/Axiom).
* The detailed build log (every bug and measurement) is the "Build log" section of `ROADMAP.md`.

## Repository layout

| Path | Contents |
|---|---|
| `lib/` | The Hardcaml RTL: engines, loader, FIFO, bit pipe, glitch filter, pin wiring (`tt_core.ml`). |
| `bin/main.ml` | Verilog generation: writes `src/tt_um_dual.v` (and the two fallback tops into `build/`, not committed). |
| `src/` | What LibreLane hardens: the generated top `tt_um_dual.v`, `config.json`, the SRAM blackbox stub, the Magic DRC abstract and the macro power scripts. |
| `test/` | The Cyclesim suites and the vector/formal generators. |
| `gl_test/` | The cocotb bench for the shipped Verilog and the gate-level netlist (CI's `gl_test` job). |
| `formal/` | SymbiYosys proof of the FIFO. |
| `tools/tdasm/` | The assembler and program loader. |
| `scripts/` | Regression, Verilog generation, cocotb, formal and partial-flow runners; `maglef/` regenerates the SRAM DRC abstract; `blackbox_macro_gds.py` checks our own logic's DRC with the macro interior removed. |
| `docs/` | `info.md` (the Tiny Tapeout datasheet page) and `design/` (architecture and rationale). |

## What is verified, and how

| Layer | What it proves | Command |
|---|---|---|
| 48 Cyclesim suites (`test/`) | ISA, timer, loader, FIFO backpressure, dual-engine relay, CAPTURE mode, SPI, I2C, UART, PS/2 and SWD programs, SPI and I2C target and CAN node programs, the bit pipe and glitch filter, USB low-speed receive and transmit, the profile table, bit-clock recovery, link-health reporting, 10 Mbit Ethernet receive and transmit (with 10BASE-T link pulses), and the real `tt_um` pin wiring/arbitration. PDK-independent. | `scripts/run_regression.sh` (all) or `scripts/run_test.sh test_<name>` |
| Transmit path and profiles (`test_txpipe`, `test_dual_tx`, `test_usb_transaction`, `test_tt_um_dual_usb_tx`) | The transmit pipe bit for bit against independent USB and CAN reference encoders, and looped back through the receive pipe (600 random packets). On the dual-engine core, with the data chosen at run time by µE1: UART frames, SPI full duplex, USB low-speed ACK and DATA0 on differential D-/D+ at 1.5 Mbit/s (constant bit cell, correct EOP), `CFG_WR` retuning a profile at run time, open-drain output. A SETUP token (CRC5) and a DATA0 packet (CRC16) decoded in one run by switching profiles on the PID, with controls showing neither fixed profile can do both; a USB-to-UART bridge running two profiles at once. | `scripts/run_test.sh test_txpipe`, `scripts/run_test.sh test_dual_tx`, `scripts/run_test.sh test_usb_transaction` |
| Bit-clock recovery (`test_clock_recovery`, `test_usb_rx_recovery`, `test_tt_um_dual_usb_rec`) | A second-order digital PLL places one sample strobe mid-bit for every bit at integer and fractional periods, with sender offset and jitter, and rejects a mid-bit glitch; its measured lock boundary matches a model (7.0% predicted, 6.75% measured for 7-cell runs). The USB receive loop sampling from it receives packets from senders off by -2% to +2% with jitter, where the calibrated timed loop fails beyond 0.5% (the model's 0.52%). | `scripts/run_test.sh test_clock_recovery`, `scripts/run_test.sh test_usb_rx_recovery` |
| Link health (`test_link_health`) | The timing margin in the status word is exact for a displaced edge, never falls as offset or jitter grows, and warns (a µE1 branch on one status bit) at jitter levels where the CRC still passes. For all 80 single-bit errors in a USB data packet, the CRC syndrome µE1 reads matches an independent host model and is unique, so the host can locate the bit. | `scripts/run_test.sh test_link_health` |
| 10 Mbit Ethernet (`test_ethernet`, `test_tt_um_dual_eth`) | Manchester decoding in the clock recovery, a hunt for the start-of-frame delimiter and CRC-32 in the receive pipe, one µE0 instruction per frame. Frames byte for byte at 5 and 7 clocks a bit against independent references (CRC-32 check value, residue, Manchester encoder with jitter); a measured tolerance table (50 MHz: +-0.5 cycle / 10 ns of jitter, 70 MHz: +-0.75 cycle / 10.7 ns, 30 of 30 frames each); late lock, corruption, truncation, dribble bits, lost bytes. | `scripts/run_test.sh test_ethernet` |
| 10 Mbit Ethernet transmit (`test_tt_um_dual_eth_tx`) | One µE0 instruction sends a whole frame: the transmit pipe takes the bytes from µE1 and appends the CRC-32, and a Manchester unit drives the pin on both clock edges, so the mid-bit edge of a 5-clock bit lands exactly 2.5 clocks in (on a rising-edge-only grid it would be 10 ns off before any other jitter: UNH-IOL's 10BASE-T tests allow +-11 ns with the twisted-pair model, TI's 10BASE-Te guidance +-5.5 ns). Every bit cell checked against an independent decoder at half-clock resolution, the frame against a bench CRC-32, at 4, 5 and 7 clocks a bit; the frame ends high and complemented (TP_IDL); a profile with no CRC; µE1 falling behind (the frame stops, `tx_underrun` is set). In cocotb on the Verilog, every edge on the TX pin sits on the 10 ns half-clock grid, the mid-bit edges really fall on falling clock edges, TX- is the exact complement throughout and the decoded frame matches `zlib.crc32`. | `scripts/run_test.sh test_tt_um_dual_eth_tx` |
| 10BASE-T link pulses (`test_tt_um_dual_eth_link`) | A program, not hardware: while idle, a 100 ns link pulse every 16 ms (+-8 ms is the limit) so the link partner keeps the link up, and a frame whenever the host raises SEND. Pulse width exact, the pair at zero between pulses, spacing 15.97 ms, no pulse during a frame, two frames with the right CRC, SEND to frame start under 1.1 ms, TP_IDL at least 250 ns, the count restarting after each frame. The link pulses go on while the host holds SEND (the 16 ms counts from TP_IDL). This program found a real bug in the transmitter (TP_IDL turned negative one clock after the frame), now fixed and covered by a mutation. | `scripts/run_test.sh test_tt_um_dual_eth_link` |
| Independent 10BASE-T receiving station (`gl_test/tenbase_t.py`) | No FPGA or silicon yet, so the cocotb benches pass the recorded TX line to a model of the partner, written from the UNH-IOL and TI test limits and sharing no code with the design or the benches' decoders, at the strictest end of every allowed range: 10 link pulses 7 to 25 ms apart before the link comes up, no link from data alone, a clockless edge-timing receiver, the FCS by CRC residue, every zero crossing within +-5.5 ns, the 16 ms +-8 ms pulse rule, TP_IDL. It first checks itself on 11 cases, including a rising-edge-only output and the TP_IDL bug this chip had. Both Ethernet transmit tests pass it (0 ns off the grid); a strict-partner run brings the link up after the 10th pulse and accepts the frame. | `python3 gl_test/tenbase_t.py`; the cocotb tests `ethernet_transmit`, `ethernet_link_pulses`, `ethernet_link_strict_partner` |
| Protocols the chip was not designed for (`test_tt_um_dual_uart`, `test_tt_um_dual_ps2`, `test_tt_um_dual_swd`) | Programs only, no hardware change, each written to survive real use and not just the bench. **UART** 8N1 echo at 115200: every echoed edge within one clock of the bit grid, sender baud tolerance -5.50% to +5.25%, glitch and framing-error handling; at power-up and after a framing error it waits for 8 bit times of idle line, so a line that is low or busy at `go` is never misread. It is half duplex (only µE0 has a timer): a host that does not wait for each echo loses bytes, and the program recovers once it pauses. **PS/2 keyboard to UART bridge**: odd parity checked by the bit pipe as a 1-bit CRC, PS/2's own host inhibit (CLK held low) as flow control, a 100 us inhibit at start-up so a keyboard caught mid-frame resends instead of being read from the middle, and the glitch filter on so 200 ns spikes on CLK are ignored; each of the three is shown to be needed by a control run without it, against a keyboard at the fast end of the PS/2 timing. **SWD host**: line reset and a DPIDR read, WAIT retried until OK, FAULT stops with ERR, data parity as a 1-bit CRC, the ID sent on as UART; the 32-bit data phase is one loop counted by the transmit pipe (µE0 95 words); the host only changes SWDIO while SWCLK is low and never drives it together with the target. Each against an independent device model in the bench, with deliberate program faults each caught. | `scripts/run_test.sh test_tt_um_dual_uart`, `..._ps2`, `..._swd` |
| The chip on the other side of the bus (`test_tt_um_dual_spi_target`, `..._i2c_target`, `..._can`) | Programs only. Every earlier program makes the chip the master; here something else drives the bus. **SPI target** (mode 0): command 0x9F returns a 3-byte ID, anything else is echoed one byte later; MISO is released within 8 cycles of CS high, and a transaction may end anywhere, including mid-byte; measured limit SCK 4.17 MHz (one cycle faster fails), reached by having µE1 decode the command from its first 7 bits. **I2C target**: a PCF8574-style 6-bit I/O expander at 0x20, every ACK decided by µE1 while µE0 holds SCL low, so clock stretching comes free: no stretch at 100 kHz, 400 kHz or 1 MHz, and a 3 MHz out-of-spec master is stretched and still served right; other addresses are NACKed and SDA is never driven, and a master that wrongly ACKs the last byte it reads and then sends STOP is still seen. **CAN node** (500 kbit/s, standard and extended frames, outputs on ID 0x123): bit-clock recovery, destuffing and CRC-15 in the bit pipe, ACK in the ACK slot for every good frame and never for a bad one, outputs updated only after the CRC passes; µE0 follows CAN's stuffing rule itself and marks stuff bits so µE1 can find an extended frame's CRC, four bits past a byte boundary; 160 random frames (41 extended, 23 corrupted) and senders at ±0.5% with jitter. It never sends active error frames: an error-active node must keep error counters and µE1 has no registers for them, so it behaves as an error-passive node, which the standard allows. Each has a control run showing its key mechanism is needed (the SPI drain, the I2C stretch and read STOP check, the CAN alignment bits and stuff marks). | `scripts/run_test.sh test_tt_um_dual_spi_target`, `..._i2c_target`, `..._can` |
| Halt guard and loopback self-test (`test_halt_guard`, `test_tt_um_dual_selftest`) | A program falling through its end or branching to an unloaded address halts with its pins held (µE1 stops with the FIFO still holding what it never popped). With the loopback mask loaded over the pins, a USB DATA0 packet goes out through the transmit pipe and back in through the receive pipe on one `uio` pin and µE1 raises PASS, with nothing attached, the pad never driven, and the bench toggling that pad; with loopback off the test reports failure. | `scripts/run_test.sh test_halt_guard`, `scripts/run_test.sh test_tt_um_dual_selftest` |
| Mutation check (`scripts/run_tx_mutation_test.sh`) | 62 deliberate faults in the transmit pipe, profile table, TX FIFO, input synchronizer, halt guard, loopback, µE1's new instructions, the clock recovery, link health, the Manchester decoder, the hunt, the timer, Shadow, the trace readout, the trace store, the glitch filter's interval check and the Manchester transmitter are injected one at a time into a scratch copy; the tests catch every one. Includes a wrong CRC polynomial in both directions, which loopback alone cannot see. | `scripts/run_tx_mutation_test.sh` |
| Bit pipe and USB receive (`test_bitpipe`, `test_glitch_filter`, `test_usb_rx`, `test_tt_um_dual_usb`) | NRZI decode, bit un-stuffing, CRC and byte assembly against an independent reference transmitter: the real USB SETUP token and GET_DESCRIPTOR CRC16, 300 random USB packets, 300 random CAN frames (same unit, different configuration), every single-bit line corruption rejected. The glitch filter's two stages: a stability filter (a change must hold n clocks) and an interval check (after a change, the level holds at least `min_gap` clocks), which removes a bounce right after a real edge without delaying the edge itself; controls show a stability filter alone either lets the bounce through or delays every edge, and 7 random runs match an independent model on all 8 pins. A four-instruction loop on the dual-engine core receives USB low-speed packets, through the real pins with the configuration loaded over them; a glitch that corrupts a packet is absorbed by the filter; the same program keeps up down to 8 clock cycles per bit. Five deliberate hardware mutations are each caught. | `scripts/run_test.sh test_bitpipe`, `scripts/run_test.sh test_usb_rx` |
| FIFO bounded-exhaustive check (`test_shadow_fifo_exhaustive`) | Every one of the 4^10 push/pop sequences from reset, on the real RTL against a reference model: flags, data order, no loss/duplication, push-when-full and pop-when-empty ignored, plus drain and fill liveness from every reached state (a full FIFO always makes room, an empty one always accepts). The FIFO's control state saturates well inside the bound, so this is complete for this design. About 25 s. | `scripts/run_test.sh test_shadow_fifo_exhaustive` |
| FIFO unbounded formal proof (`formal/`, SymbiYosys + PDR) | The same properties proved for ALL reachable states and ALL input sequences (not just up to a bound) on the Hardcaml-generated RTL, against a reference queue: flag/level agreement, data order with no loss or duplication, dropped push-when-full and pop-when-empty, and pop-only / push-only liveness (a full FIFO always makes room, an empty one always accepts). Six cover statements confirm the proof is not vacuous. Needs [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build/releases) (`OSS_CAD=/path`, default `$HOME/oss-cad-suite`). About 30 s. | `scripts/run_formal_fifo.sh` |
| FPGA fit and timing (`fpga/`) | The shipped Verilog, with the six SRAM macros swapped for block RAM, through yosys and nextpnr for the Tang Nano 20K's Gowin GW2AR-18 at 50 MHz on three placer seeds: 30% of the LUTs, 6 of 46 block RAMs, 74.7 to 76.0 MHz. A step toward a real 10BASE-T partner on a board, not a board build: arbitrary pins, no PLL, open-source timing models. Needs yowasp-yosys and yowasp-nextpnr-himbaechel-gowin (see the script). 10 to 15 minutes. | `scripts/run_fpga_timing.sh` |
| cocotb on the shipped Verilog (`gl_test/`) | The **exact** `tt_um_dual.v` that gets hardened, including all six `RM_IHPSG13_1P_512x8` hard SRAM macros (two per engine for instructions, with their byte-lane wiring, shared address port and write-through timing, and one per engine for the Shadow trace) using the vendor behavioral model. Loads and runs the SPI master, the open-drain I2C master, USB low-speed receive (good and corrupted packets, from a 1.5%-fast sender through the clock recovery, and a jittery one the timing margin flags while its CRC still passes), 10 Mbit Ethernet receive (good and corrupted frame), USB low-speed transmit, the loopback self-test and the Shadow self-check over the real pins, a 68-record Shadow trace that fills the trace SRAM and wraps its pointers, the UART echo, the PS/2 to UART bridge, the SWD DPIDR read (with a WAIT retry), the chip as an SPI target, an I2C target and a CAN node over the real pins, and 10 Mbit Ethernet transmit with its double-edge output timed to the nanosecond, plus a 10BASE-T link (link pulses while idle, frames on request). Cyclesim cannot see this path: it simulates a behavioral RAM. | `scripts/run_test.sh test_gl` |
| Same bench, gate level | The hardened netlist behaves like the RTL. | `scripts/run_gl_test.sh gates` after copying the netlist to `gl_test/gate_level_netlist.v` |
| Physical (LibreLane via `tt_tool.py`) | Synthesis, PDN, routing, LVS, Magic DRC, antenna, timing. | see below |
| TT precheck | KLayout `ihp-sg13cmos5l.drc` deck and the pin/boundary checks on the final GDS. | see below |
| Assembler (`tools/tdasm/`) | The SPI, I2C, UART, PS/2, SWD, SPI target, I2C target, CAN, USB receive (with and without clock recovery), USB transmit, Ethernet receive, transmit and link and self-test example sources assemble to exactly the prescale, config bytes and words in `gl_test/*_vectors.json`, `.profile` bytes land where the profile table expects them, and fourteen malformed sources are each refused with the right error. Needs the Axiom compiler, so it is not part of `run_regression.sh`. | `tools/tdasm/test.sh` |

`gl_test/{spi,i2c,usb,usb_tx,usb_rec,eth,selftest,shadow,uart,ps2,swd,spi_target,i2c_target,can,eth_tx,eth_link}_vectors.json` are generated from the Hardcaml microcode
(`scripts/run_gen_vectors.sh`); `scripts/run_regression.sh` fails if the committed
copies, or `src/tt_um_dual.v`, are stale.

## Reproduce

Prerequisites: WSL/Linux, opam (switch `hardcaml-env` with `hardcaml`,
`ppx_hardcaml`, `dune`), `iverilog`, Docker (LibreLane runs containerized),
Python 3.12/3.13 (or `uv`) for cocotb.

```bash
scripts/run_regression.sh    # Cyclesim suites, Verilog generation, cocotb on the Verilog
```

Hardening (about an hour) uses the same commands as the Tiny Tapeout CI
(`TinyTapeout/tt-gds-action@ihp-cmos5l`):

```bash
git clone -b ihp-sg13cmos5l https://github.com/TinyTapeout/tt-support-tools tt
python3 -m venv venv && source venv/bin/activate
pip install librelane==3.1.0.dev3 -r tt/requirements.txt
# PDK: NOT via ciel. Check out IHP-Open-PDK `dev` at the commit pinned in
# tt-gds-action's install_sg13cmos5l.sh into $PDK_ROOT/ihp-sg13cmos5l
export PDK_ROOT=$HOME/ttsetup/pdk_cmos5l PDK=ihp-sg13cmos5l LIBRELANE_TAG=3.1.0.dev3
scripts/run_main.sh          # regenerates src/tt_um_dual.v
python3 tt/tt_tool.py --create-user-config --ihp
python3 tt/tt_tool.py --harden --ihp
python3 tt/tt_tool.py --create-tt-submission --ihp
```

## Things worth knowing

* **A program that runs past its end halts.** Instruction SRAM is not cleared
  on reset, so each engine tracks how far its program was loaded and stops
  (pins held) at the first address past it, by fall-through or by branch
  (`lib/halt_guard.ml`). Ending a program with an explicit halt, an edge-only
  `wait_edge ~payload:0` on a pin that never toggles, is still the clearer
  style.
* **Inputs are synchronized.** Every pin passes a 2-flop synchronizer before
  the engines see it, so programs see a pin change 2 cycles after it happens.
* **Self-test with nothing attached.** The 25th configuration byte is a
  loopback mask: masked `uio` pins read the chip's own output and their pads
  are not driven. `gl_test/selftest_vectors.json` is a complete bring-up test
  (USB packet out through the transmit pipe and back in through the receive
  pipe, PASS on `uio[4]`, DONE on `uio[5]`).
* **Two engines, one pin bus.** Where µE0 and µE1 both drive a `uio` pin,
  µE1 wins (`tt_core.ml` header documents the policy).
* **Macro power connectivity is hand-drawn.** The SRAM's power pins sit on
  Metal4, the top layer of this tile's PDN, so `pdngen` cannot reach them.
  `src/pdn_macro_bridge.tcl` adds Metal3 straps and Via3 arrays; the macros
  are placed flipped in one row (`src/config.json`). `src/*.mag` is a trimmed
  abstract used only by Magic DRC (`scripts/maglef/`).

## Acknowledgements

* The assembler and program loader (`tools/tdasm`) is written in
  [Axiom](https://github.com/chrispaig3/Axiom), a language by Chris Paige
  ([@chrispaig3](https://github.com/chrispaig3)).
* The RTL is written in [Hardcaml](https://github.com/janestreet/hardcaml) by Jane Street.
* Hardened with the [Tiny Tapeout](https://tinytapeout.com) flow and LibreLane on IHP's open
  [`ihp-sg13cmos5l`](https://github.com/IHP-GmbH/IHP-Open-PDK) PDK.

To cite this project, use GitHub's "Cite this repository" button (from [`CITATION.cff`](CITATION.cff)).

## AI Usage Disclosure

Claude was used to varying degrees throughout this process, primarily for tests, documentation, extended debugging sessions, and to accelerate realignment with the correct target. The assembler and loader (`tools/tdasm`) was written by Claude, in Axiom, and verified against the hardware's own test vectors. The majority of the chip's code is human written, with AI verification and review to prevent compounding failures and facilitate a better outcome than solo execution could have produced.
