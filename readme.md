# TD-µT: reprogrammable dual-engine protocol emulator (Tiny Tapeout, IHP CMOS5L)

> **Start with [`docs/writeup.md`](docs/writeup.md)**: the contest write-up, how the chip works and how I know it
> works. This README is the map of the repository.

A chip that plays either side of a serial bus (SPI, I2C, UART, PS/2, SWD, CAN, USB low speed, 10 Mbit Ethernet) from
programs loaded over its own pins, for anyone who needs to emulate a device, or check a real one, on the bench.
Entry for Jane Street's open-source protocol emulator ASIC challenge (Tiny Tapeout, **IHP `ihp-sg13cmos5l`**, 8x4
tiles, 50 MHz). Written in [Hardcaml](https://github.com/janestreet/hardcaml); the shipped Verilog is generated.

[![gds](https://github.com/JessicaTemplet/td-ut-protocol-emulator/actions/workflows/gds.yaml/badge.svg)](https://github.com/JessicaTemplet/td-ut-protocol-emulator/actions/workflows/gds.yaml)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.25735203.svg)](https://doi.org/10.5281/zenodo.25735203)
Latest local results: [`verification.md`](verification.md#latest-results).

![The hardened 8x4 layout](docs/img/layout.png)

*The hardened layout, 1724 x 711 µm, routing metals only (Metal2 red, Metal3 teal, Metal4 orange). The six SRAM
macros sit along the bottom edge: two per engine for instructions and one per engine for the Shadow trace. Rendered
from the GDS by `scripts/render_layout.py`.*

```mermaid
flowchart LR
  subgraph IN["inputs"]
    pins["tt_um pins"] --> sync["2-flop synchronizer"] --> gf["glitch filter<br/>stability + interval"]
    lb["loopback mask<br/>(self-test)"] --> gf
  end
  ld["loader<br/>byte-serial, checksum"] --> E0
  ld --> E1
  ld --> PT
  gf --> E0["µE0 physical engine<br/>512 words, timer,<br/>edges, pins"]
  gf --> E1
  E0 -- "4-entry FIFO<br/>hardware backpressure" --> E1["µE1 protocol engine<br/>512 words, decisions"]
  E1 -- "TX FIFO" --> E0
  E0 <--> BP["bit pipe RX / TX<br/>NRZI, stuffing, CRC up to 32"]
  BP <--> CR["clock recovery<br/>digital PLL, Manchester decode,<br/>link-health monitor"]
  BP --> MT["Manchester TX<br/>both clock edges"]
  PT["profile table<br/>4 x 24 bytes"] --> BP
  E1 -- "CFG_WR / PROFILE" --> PT
  E0 --> ARB["pin arbitration<br/>(µE1 wins)"]
  E1 --> ARB
  MT --> ARB
  ARB --> out["uio / uo pads"]
  E0 --> SH["Shadow comparators<br/>Drive / Shadow / Check"]
  E1 --> SH
  gf --> SH
  SH --> TS["trace store<br/>64 records per engine (SRAM)"] --> rd["readout on uo_out"]
```

**Shadow mode is the part to look at first.** Every program can run three ways. In Drive it is the device. In
Shadow the same program, with the same cycle timing, releases its pads and turns every drive into a claim checked
against the wire, so a program written to *emulate* one side of a protocol also *verifies* a real device on that
side. Check mode compares while still driving, which catches bus contention. Each mismatch is recorded with the
program counter of the claim, the pins that disagreed, what the wire showed and a timestamp; each engine keeps 64
records in its own SRAM, read back over the pins. Shadow cannot change when anything executes, and Shadow of a Drive
program logs nothing: **formally proved** for every program, configuration and input, unbounded
(`scripts/run_formal_shadow.sh`; the proof found two corner cases, both fixed in the RTL). A deliberately wrong claim
logs exactly the expected records at the expected program counters (`test_shadow`, `test_tt_um_dual_shadow`, cocotb
`shadow_self_check`).

![Shadow catching one wrong claim](docs/img/shadow_catch.svg)

*Core A drives a program; core B runs the same program in Shadow with one EMIT changed to claim the wrong level on
pin 0. B logs one record at the compare (the claim's pc, the pin that disagreed, what the wire showed) and an
episode-end record once its claims agree again. Cycle-accurate data from the RTL in Cyclesim (`test/fig_shadow.ml`,
plotted by `scripts/plot_shadow.py`).*

**Hardware evidence.** Not fabricated yet. The 8x4 layout hardens clean at 50 MHz (DRC, LVS, antenna, timing at all
three corners, TT precheck) and the post-layout netlist passes the same cocotb bench as the RTL. The shipped Verilog
also runs on an FPGA as a self-contained self-test (no host, no wiring): bitstreams for the Tang Nano 20K, the ULX3S and
the OrangeCrab, checked in simulation. The Tang Nano 20K pair has run on a real board, thanks to Carl Karsten: it
prints PASS on its serial port, and the control prints FAIL ([`fpga/README.md`](fpga/README.md),
[video](docs/img/fpga_pass.mp4),
downloads: [Tang Nano 20K with the serial line](https://github.com/JessicaTemplet/td-ut-protocol-emulator/releases/tag/fpga-demo-v2),
[all three boards](https://github.com/JessicaTemplet/td-ut-protocol-emulator/releases/tag/fpga-demo-v1)). For the Tiny
Tapeout demo board, `host/tdut_host.py` (MicroPython) loads and runs programs from the board's RP2. Its pin sequence
is checked in cocotb; it has not run on a demo board yet.

## Documents

* [`docs/writeup.md`](docs/writeup.md): the contest write-up.
* [`verification.md`](verification.md): every check, its command and the latest results.
* [`docs/random_trial.md`](docs/random_trial.md): three protocols picked by a public random beacon, and how they went.
* [`build_log.md`](build_log.md): where the project stands, the original plan item by item, then the build log itself
  (every bug, dead end and measurement, oldest first).
* [`docs/design/design_blueprint.txt`](docs/design/design_blueprint.txt): the original architecture, with as-built revision notes.
* [`docs/design/design_rationale.txt`](docs/design/design_rationale.txt): why it is built this way, and every major change of direction
  (wrong-process retarget, flip-flop RAM, macro power, verification).
* [`docs/design/design_note_tx_clock_recovery.md`](docs/design/design_note_tx_clock_recovery.md): the October proposal for
  the transmit path, clock recovery, link health and Ethernet receive, kept as written before any of it was built.
* [`tools/tdasm/`](tools/tdasm/): the assembler and program loader, with the instruction set for both engines and example
  programs (SPI master, I2C master read, UART echo, PS/2 keyboard to UART bridge, SWD host, SPI target, I2C target, CAN
  node, USB low-speed receive and transmit, 10 Mbit Ethernet receive and transmit, loopback self-test). It writes the load sequence for a host and vectors cocotb can
  replay. Written in [Axiom](https://github.com/chrispaig3/Axiom).

## Repository layout

| Path | Contents |
|---|---|
| `lib/` | The Hardcaml RTL: engines, loader, FIFO, bit pipe, glitch filter, pin wiring (`tt_core.ml`). |
| `bin/main.ml` | Verilog generation: writes `src/tt_um_dual.v` (and the two fallback tops into `build/`, not committed). |
| `src/` | What LibreLane hardens: the generated top `tt_um_dual.v`, `config.json`, the SRAM blackbox stub, the Magic DRC abstract and the macro power scripts. |
| `test/` | The Cyclesim suites and the vector/formal generators. |
| `gl_test/` | The cocotb bench for the shipped Verilog and the gate-level netlist (CI's `gl_test` job). |
| `formal/` | SymbiYosys proofs of the FIFO and of Shadow (`formal/shadow/`), and the netlist-vs-RTL equivalence check (`formal/eqy/`). |
| `fpga/` | Self-contained FPGA self-test demo for three boards, plus the Tang Nano 20K fit-and-timing check ([`fpga/README.md`](fpga/README.md)). |
| `host/` | MicroPython driver for the Tiny Tapeout demo board: loads a program, checks the checksum, starts it ([`host/README.md`](host/README.md)). |
| `tools/tdasm/` | The assembler and program loader. |
| `scripts/` | Regression, Verilog generation, cocotb, formal and partial-flow runners; `maglef/` regenerates the SRAM DRC abstract; `blackbox_macro_gds.py` checks our own logic's DRC with the macro interior removed. |
| `docs/` | `writeup.md` (the contest write-up), `info.md` (the Tiny Tapeout datasheet page), `random_trial.md`, `img/` (figures) and `design/` (architecture, rationale and the October design note). |

## What is verified, and how

Every claim has a test that fails if the claim is false, and the tests are checked by breaking the hardware on
purpose. Details, commands and the latest numbers: [`verification.md`](verification.md).

- **Cyclesim (51 suites):** every block, and every program through the real `tt_um` pins, against independently
  written models of the other device.
- **cocotb on the shipped Verilog (20 tests)** with IHP's vendor SRAM model, and **on the gate-level netlist (19)**,
  including the demo-board host driver's exact load sequence.
- **63 injected hardware faults**, each caught by the suites.
- **Formal:** an unbounded SymbiYosys proof of the inter-engine FIFO; an unbounded proof that Shadow of a Drive program
  logs nothing; and the post-layout netlist proved equivalent to the RTL (eqy, 304 of 304 partitions).
- **An independently written 10BASE-T receiving station** grading the Ethernet transmitter at its strictest settings.
- **Physical:** LibreLane harden and TT precheck, clean.
- **Assembler:** every `tdasm` example assembles to exactly the hardware's own vectors.
- **sigrok:** sigrok's own protocol decoders, written by other people for real logic analysers, read the chip's pins in seven protocol simulations (UART, SPI, I2C, SWD, CAN, USB transmit, PS/2 to UART) and agree with the benches byte for byte (`scripts/run_sigrok.sh`).
- **Random trial:** three protocols drawn by a public random beacon from a list of ten committed beforehand (DALI,
  Modbus RTU, 1-Wire), written afterwards with no hardware change. All three pass, and sigrok's decoders agree
  ([`docs/random_trial.md`](docs/random_trial.md), `scripts/run_sigrok_trial.sh`).
- **FPGA:** the self-test demo on three boards (simulation-checked), run on a real Tang Nano 20K (PASS, control FAIL),
  and fit and timing at 50 MHz on a Tang Nano 20K.

`scripts/run_regression.sh` reruns the Cyclesim suites, the injected faults, the generated-file checks, cocotb on the
Verilog and the FIFO proof. The harden, gate level, Shadow proof, equivalence check, assembler, sigrok and FPGA checks
each have their own command, listed in [`verification.md`](verification.md).

![Seven protocols on the chip's pins, decoded by sigrok](docs/img/sigrok.svg)

## Reproduce

Prerequisites: WSL/Linux, opam (switch `hardcaml-env` with `hardcaml`,
`ppx_hardcaml`, `dune`), `iverilog`, Docker (LibreLane runs containerized),
Python 3.12/3.13 (or `uv`) for cocotb.

```bash
scripts/run_regression.sh    # Cyclesim suites, injected faults, Verilog generation, cocotb on the Verilog, FIFO proof
```

Hardening (just under two hours in CI) uses the same commands as the Tiny Tapeout CI
(`TinyTapeout/tt-gds-action@ttihp27a`):

```bash
git clone https://github.com/TinyTapeout/tt-support-tools tt
python3 -m venv venv && source venv/bin/activate
pip install librelane==3.1.0 -r tt/requirements.txt   # LibreLane fetches the PDK itself
scripts/run_main.sh          # regenerates src/tt_um_dual.v
python3 tt/tt_tool.py --create-user-config --pdk ihp-sg13cmos5l
python3 tt/tt_tool.py --harden --pdk ihp-sg13cmos5l
python3 tt/tt_tool.py --create-tt-submission --pdk ihp-sg13cmos5l
```

## Things worth knowing

* **Self-test with nothing attached.** The 25th configuration byte is a
  loopback mask: masked `uio` pins read the chip's own output and their pads
  are not driven. `gl_test/selftest_vectors.json` is a complete bring-up test
  (USB packet out through the transmit pipe and back in through the receive
  pipe, PASS on `uio[4]`, DONE on `uio[5]`).
* **A program that runs past its end halts.** Instruction SRAM is not cleared
  on reset, so each engine tracks how far its program was loaded and stops
  (pins held) at the first address past it, by fall-through or by branch
  (`lib/halt_guard.ml`). Ending a program with an explicit halt, an edge-only
  `wait_edge ~payload:0` on a pin that never toggles, is still the clearer
  style.
* **Inputs are synchronized.** Every pin passes a 2-flop synchronizer before
  the engines see it, so programs see a pin change 2 cycles after it happens.
* **Two engines, one pin bus.** Where µE0 and µE1 both drive a `uio` pin,
  µE1 wins (`tt_core.ml` header documents the policy).
* **Macro power connectivity is hand-drawn.** The SRAM's power pins sit on
  Metal4, the top layer of this tile's PDN, so `pdngen` cannot reach them.
  `src/pdn_macro_bridge.tcl` adds Metal3 straps and Via3 arrays; the macros
  are placed flipped in one row (`src/config.json`). `src/*.mag` is a trimmed
  abstract used only by Magic DRC (`scripts/maglef/`).
* **CAN is error-passive, and only one ID drives outputs.** An error-active CAN node
  must keep error counters, and µE1 has no registers for them, so the node never
  sends active error frames (the standard allows this; it still ACKs only good
  frames). On a bus that needs an error-active node, keep a conventional CAN
  controller on it and use this one to listen, ACK and react. Only standard ID
  0x123 drives the outputs: to use another ID, change the `br_bit` tests in µE1's
  ID check in `tools/tdasm/examples/can_node.tds` and reload. No hardware change.

## Acknowledgements

* The assembler and program loader (`tools/tdasm`) is written in
  [Axiom](https://github.com/chrispaig3/Axiom), a language by Chris Paige
  ([@chrispaig3](https://github.com/chrispaig3)).
* The RTL is written in [Hardcaml](https://github.com/janestreet/hardcaml) by Jane Street.
* Hardened with the [Tiny Tapeout](https://tinytapeout.com) flow and LibreLane on IHP's open
  [`ihp-sg13cmos5l`](https://github.com/IHP-GmbH/IHP-Open-PDK) PDK.

To cite this project, use GitHub's "Cite this repository" button (from [`CITATION.cff`](CITATION.cff)).
The DOI [10.5281/zenodo.25735203](https://doi.org/10.5281/zenodo.25735203) always leads to the newest archived release;
v1.0.0 itself is [10.5281/zenodo.25735204](https://doi.org/10.5281/zenodo.25735204).

## AI Usage Disclosure

I used Claude (Anthropic) throughout: it wrote the assembler and most of the documentation, reviewed and corrected
my tests, found RTL bugs that I fixed, and found and fixed sign-off problems that I approved. The chip's architecture and most of its RTL
are mine. Who did what, and the check that covers each piece, is in the write-up:
[section 8](docs/writeup.md#8-how-it-was-built-and-how-ai-tools-were-used).
