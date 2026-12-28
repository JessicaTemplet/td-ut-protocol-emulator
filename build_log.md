# Build log: TD-µT protocol emulator (Tiny Tapeout, IHP CMOS5L)

## Current status (2026-12-28)

- **Target:** `tt_um_dual`, IHP `ihp-sg13cmos5l`, 8x4 tiles, 50 MHz. Deadline **2027-01-18**.
- **Size:** 29,654 standard cells (2,578 flops, 6,009 repair buffers) + 6 SRAM macros, 47.5% utilization, 13.9 mW.
- **Timing:** met at all three corners. Worst setup +0.138 ns (slow), worst hold +0.049 ns (fast).
- **Sign-off:** Magic DRC 0, route DRC 0, LVS clean, antenna 0, TT precheck pass on the `ttihp27a` release. CI
  (`gds`, `precheck`, `gl_test`, `docs`) passes on `0473fdc`.
- **Tests:** 51 Cyclesim suites; 63 of 63 injected faults caught; cocotb 20 of 20 on the shipped Verilog, 19 of 19
  on the gate-level netlist (one too long for gate level, skipped); formal proofs of the FIFO and of Shadow; the netlist
  proved equivalent to the RTL; FPGA fit at 50 MHz.
- **Programs:** 13, covering SPI, I2C, UART, PS/2, SWD, CAN, USB low speed and 10 Mbit Ethernet, plus the random
  trial's DALI, Modbus RTU and 1-Wire.
- **On hardware:** the self-test has run on a real Tang Nano 20K (PASS, and FAIL for the control).
- **Not done:** submission, a protocol against outside hardware, silicon.
- Every check and its command: [`verification.md`](verification.md). Contest write-up: [`docs/writeup.md`](docs/writeup.md).

Below: the original plan item by item, then the **Build log** (every bug, dead end and measurement, oldest first).
Reasons behind the larger changes of direction are in `docs/design/design_rationale.txt`.

## The original 10-item plan, and what happened to each

| # | Item | Status | Outcome |
|---|---|---|---|
| 1 | Verify the RAM macro assumption | **Done** | A 512x16 macro exists only as dual-port at 12 tiles (half the chip). Switched to two single-port 512x8 macros per engine. |
| 2 | RAM sharing + dual-engine load path on real pins | **Done** | Separate memory per engine; `dual_loader.ml` (adds `engine_sel`) and `tt_um_dual` wired onto the `tt_um` pins, with a documented per-pin arbitration policy. |
| 3 | Early synthesis pass | **Done, and it changed the project** | Found instruction RAM inferred as ~16,000 flip-flops (118,642 cells, ~5x over budget); fixed with the hard SRAM macro. Also uncovered the wrong-process problem (see below). After the fix: 1,926 standard cells + 4 macros. |
| 4 | SPI, then I2C microcode | **Done** | Both run in Cyclesim, through the real `tt_um_dual` pins, and on the shipped Verilog + hardened netlist in cocotb. I2C uses the open-drain pin path. |
| 5 | Formal verification of the FIFO | **Done for the FIFO** | SymbiYosys unbounded proof (PDR) of order/flags/drop semantics and pop-/push-liveness, with covers; plus a bounded-exhaustive check of all 4^10 sequences. System-level "no deadlock" across both engines is directed simulation on top of the proved FIFO contract. |
| 6 | Hardware NRZI / bit-stuffing / CRC, then glitch filter | **Done** | `lib/bitpipe.ml`: one configurable unit, one `PIPE_BIT` instruction per bit (USB low speed and CAN are two configurations); `lib/glitch_filter.ml`: N-consecutive-samples filter. Checked against an independent transmitter, real USB vectors (SETUP token, GET_DESCRIPTOR CRC16), 300 random USB packets, 300 random CAN frames, all single-bit corruptions. Second stage (interval check, `min_gap` in profile byte 15) added later, see Build log section 19. |
| 7 | Demonstrate one high-speed protocol (USB low-speed or CAN) | **Done (USB low speed, receive)** | A four-instruction loop receives USB low-speed packets on the dual-engine core, through the real pins and in cocotb on the shipped Verilog. The same program keeps up down to 8 cycles per bit (6.25 Mbit/s at 50 MHz). Since then: USB transmit, per-edge resync (clock recovery), CAN, and 10 Mbit Ethernet receive and transmit. |
| 8 | Final synthesis and gate-budget check | **Done, with the bit pipe** | Re-hardened with the bit pipe in, then electrical-rule cleanup: 4,018 standard cells + 4 macros against a ~24k budget (1,926 before the bit pipe). LVS, Magic DRC, route DRC and antenna 0; setup WNS +7.3 ns, hold WNS +0.057 ns; 0 max-slew, max-cap and max-fanout at every corner; TT precheck passes on the new GDS. Current (8x4, everything in): 29,654 standard cells + 6 macros, 47.5% utilization, worst setup slack +0.138 ns, worst hold slack +0.049 ns, all checks clean (Build log section 21). |
| 9 | Freeze the tape-out target | **Done** | `tt_um_dual`. `tt_um_template` and `tt_um_system` are still generated (into `build/`) as tested fallbacks. |
| 10 | Submission packaging | **Mostly done** | `info.yaml`, docs, pinout, CI workflow, README exist. The 8x4 version is on GitHub and CI is green on it with the `ttihp27a` release (`0473fdc`: gds, precheck, gl_test, docs). Remaining: submit. |

## Verified so far

- 51 Cyclesim suites (`scripts/run_regression.sh`), covering every block and every program through the real
  `tt_um_dual` pins
- 63 injected hardware faults, each caught (`scripts/run_tx_mutation_test.sh`)
- FIFO bounded-exhaustive check and SymbiYosys unbounded proof, each mutation-checked so they can fail
- SymbiYosys unbounded proof that Shadow of a Drive program logs nothing (`scripts/run_formal_shadow.sh`)
- Netlist against RTL with Yosys eqy: 304 of 304 partitions proved (`scripts/run_eqy.sh`)
- cocotb on the shipped `tt_um_dual.v` with the vendor SRAM model: 20 of 20; on the hardened 8x4 gate-level netlist:
  19 of 19, with the strict 10BASE-T link test skipped (11 link pulses is too long at gate level)
- An independently written model of a 10BASE-T receiving station checking the transmitted line in cocotb
- sigrok's decoders on seven protocol suites (10 of 10 checks) and on the random trial (11 of 11)
- Physical (8x4, 50 MHz): LVS clean, Magic DRC 0, route DRC 0, antenna 0, worst setup slack +0.138 ns, worst hold slack
  +0.049 ns, no max-slew, max-cap or max-fanout violations at any corner
- TT precheck (KLayout `ihp-sg13cmos5l` deck, pin, boundary, layer, cell-name checks): pass
- `tdasm`: 15 examples assemble to exactly the cocotb vectors; 14 malformed sources refused
- FPGA: places and routes on the Tang Nano 20K at 50 MHz (`scripts/run_fpga_timing.sh`); the self-test demo has run on a
  real one (`fpga/README.md`)
- `scripts/run_regression.sh` re-runs the suites, the injected faults, cocotb on the Verilog and the FIFO proof; the other
  checks have their own commands (`verification.md`)

## Remaining work, in order

### A. Ship what exists
1. ~~Push the 8x4 work to GitHub and let the real CI run.~~ Done: green on `25590ac`, then on `0473fdc` with `ttihp27a`.
2. Submit through the competition's process.

### B. Optional
- ~~**Hardware halt / program-overrun guard.**~~ Done and hardened. See Build log section 13.
- ~~**Runtime-data output.**~~ Done and hardened: `TX_PUSH`/`TX_ECHO` from µE1 and `EMIT_TX` on µE0. See Build log
  section 9.
- **System-level formal proof** that the two engines cannot deadlock (currently directed simulation).
- A real 10BASE-T partner on an FPGA board (Build log section 19, "Not covered").

### C. The differentiators (the original thesis)
- Done: hardware NRZI, bit-stuffing and CRC as one generic bit pipe; the N-sample glitch filter; USB low-speed receive
  simulated end to end and on the shipped Verilog; item 8 re-run with everything in.
- Done since (hardened): the transmit path, the runtime profile table, and USB transactions mixing CRC5 tokens
  and CRC16 data in one run.
- Done since (hardened): per-edge resync for a real 1.5%-tolerant USB link (bit-clock recovery).
- Done since (hardened): Manchester decoding and 10 Mbit Ethernet receive.
- Done since (programs only, nothing to re-harden): UART echo, a PS/2 keyboard to UART bridge, and an SWD host
  reading DPIDR. See Build log section 18.
- Done since (programs only, nothing to re-harden): the chip as an SPI target, an I2C target and a CAN node. See
  Build log section 18.
- Done since (RTL change, re-hardened): 10 Mbit Ethernet transmit and the glitch filter's interval check. See
  Build log section 19.

Every RTL change above ended with the full loop: regression, harden, precheck, gate-level bench.

## Reproducing

See `readme.md`: prerequisites, `scripts/run_regression.sh`, the hardening commands, and the pinned tool versions
(tt-support-tools `main`, LibreLane 3.1.0, which fetches its own IHP-Open-PDK build).


---

# Build log

The working record of the build, oldest first, kept to build facts only: what was made, what broke, how each problem
was diagnosed, and what was measured. Tool paths are relative to the
project root or `~`.

## 1. Single-engine foundation (RTL and Cyclesim)

Method that held for the whole project: test every increment before building on it. Almost every bug below was caught
this way, cheaply, before it compounded.

| Module | What it is |
|---|---|
| `lib/tt_core.ml` | Hardwired UART RX core (`tt_um_logic`, the original proof of concept), plus the wrappers that put the programmable cores on real `tt_um` pins |
| `lib/timer.ml` | Prescaled wait timer |
| `lib/engine.ml` | The ISA: `WAIT_EDGE`, `EMIT_STATE`, `SHIFT_IO`, `BRANCH_COND`; 16-bit word `[15:14] opcode / [13:11] pin_sel / [10] mode / [9:0] payload` |
| `lib/loader.ml` | Byte-serial program loader (no address bus) |
| `lib/system.ml` | Loader + engine glue |

**Bugs found and fixed in the original core and engine**
1. `tt_core.ml`: the half-bit state left after one cycle instead of waiting for the counter, so the first UART sample
   fired at cycle 51 instead of ~75. Fixed by gating the transition on `counter == 0`.
2. `tt_core.ml`: reloading on `counter == 0` added a spurious dwell cycle each period (51-cycle spacing, not 50).
   Redesigned so the reload happens on the same cycle the counter expires. This became the pattern for `timer.ml`.
3. `tt_core.ml`: `falling` edge detection was not gated by "idle", so a legitimate mid-frame 1-to-0 transition was
   read as a new start bit. Fixed with `start_edge = falling && ~running`.
4. `engine.ml`: the same bug class at ISA level. Fixed-duration waits reused the edge-match condition, so a data
   transition advanced the PC early. Now `payload == 0` means edge-only wait and nonzero means timer-only wait, never both.
5. `engine.ml`, swapping the compile-time ROM for a real RAM: `load` (which arms the timer with the current
   instruction's payload) was a blind register one cycle after `advance`. Against a registered-read RAM it fired mid-bubble
   and armed the timer with the previous instruction's stale payload, so the first timed wait hung forever. A first fix
   (an explicit bubble-stall gate) worked but added two extra cycles of dispatch overhead, enough to walk the sample
   point into the wrong bit by the end of the frame (silent corruption, caught by the bit-comparison, not the spacing
   check). Real fix: feed the RAM read address with `next_pc` (the PC after this cycle's advance), so `instr` and `pc`
   stay in lockstep with zero bubble.

**Measured, not a bug:** the engine reproduces the hardwired UART RX functionally with a fixed +2 raw-cycle dispatch
overhead per `WAIT`-to-`SHIFT` pair. It vanishes once the prescaler is above ~2, so it only matters at full clock rate.
An assembler must compensate (`payload = desired_cycles - overhead`).

**Range problem and `timer.ml`:** the 10-bit payload cannot hold a 9600-baud bit period at 50 MHz (5208 cycles vs a
1023 maximum). A programmable prescaler, set once, makes the payload count scaled ticks; verified at 9600 baud
(prescale 5, payload 868) with zero drift.

**Loader protocol** (while `run=0`): `ui_in[7:0]` = data, `uio_in[0]` = strobe, `[1]` = byte_sel (0 low byte, 1 high
byte), `[2]` = go. The write address auto-increments from 0 on reset; the high-byte strobe commits the word. `go` latches
`run` until reset and everything after is ignored, so the pins are free for the program to reuse. Strobe and go pass
through a 2-FF synchronizer. A running 8-bit XOR checksum is exposed so the host can verify the load before `go`. The
first strobe after reset loads the prescale byte (costs no pins, makes the timing base programmable).

**EMIT_STATE / BRANCH_COND:** `EMIT_STATE` drives a held output register. `BRANCH_COND` branches on a pin *level*
(not an edge, since `WAIT_EDGE` owns edges). Fixed-count loops need no hardware counter, they are unrolled. No bugs on
this slice, credited to the zero-bubble fetch discipline being solid by then.

**Pin mux** (1-of-8 inputs, 8 sticky output registers): adding it reintroduced the false-edge bug class, because the
edge detector's previous-sample register still held the old pin's level for the first cycle after `pin_sel` changed.
Fixed with a `pin_sel_stable` guard (an edge counts only once `pin_sel` held for a full prior cycle). The guard test
was checked to have teeth: deleting the guard made it fail with a visibly wrong PC trace.

**Pins moved onto `uio` for true bidirectional I/O:** I2C's open-drain SDA/SCL needs a pin that can be released.
`EMIT_STATE` payload bit 0 became a release flag (0 drives, 1 tri-states; backward compatible). `uio_out`/`uio_oe`
carry the engine's outputs once `run=1` and are forced to 0 while loading, so the chip never contends with the host
on the loader pads. `uo_out` shows the checksum before run and mirrors `pins_out` after.

**`tt_um_system` missing `ena` port:** the first real `tt_tool.py --create-user-config` failed with "port 'ena'
missing". No Cyclesim test could catch it. Added `ena` to `Tt_core.I.t`, deliberately unused.

## 2. Dual-engine architecture

New modules, built bottom-up: `shadow_fifo.ml`, `protocol_engine.ml` (µE1), `dual.ml`, `dual_loader.ml`, and
`tt_um_dual` in `tt_core.ml`. The single-engine path stayed alongside as a tested fallback.

- **FIFO:** 4 entries, push/pop with simultaneous push+pop. Named `Shadow_fifo`, not `Fifo`, because Hardcaml ships a
  `Fifo` and `tt_core.ml`'s `open Hardcaml` silently shadowed a sibling module of that name.
- **µE0 producer half:** `SHIFT_IO` payload bit 0 is a push flag. A pushing `SHIFT_IO` stalls the fetch stage when
  the FIFO is full (the hardware form of backpressure); a non-pushing one never stalls, so mid-frame bit timing is
  never at backpressure's mercy. Bug: `byte_ready`/`byte_data` were first raw combinational reads of `instr`, which is
  one RAM-latency ahead of `pc`. Made them registered so they read pc-aligned like `pins_out`.
- **µE1 ISA** (separate from µE0's): `FIFO_POP` (stalls until non-empty), `EMIT_STATE`, `BRANCH_COND_WORD` (branch on
  a bit of the last popped word), `BRANCH_PIN` (raw pin bypass).
- **`dual.ml`:** the three-way circular dependency (µE0 needs FIFO `full`, the FIFO needs µE0 push and µE1 pop, µE1 needs
  FIFO data) is closed with wire forward references. `run` and `protocol_run` are separate inputs, which is load-bearing
  for testing: µE1 pops in 1 cycle and µE0 takes 8 to assemble a byte, so with lockstep enables the FIFO never fills.
- **`dual_loader.ml`:** adds `engine_sel` (0 = µE0, 1 = µE1) and two write ports and address counters; one checksum
  over both engines; one `run` latch driving both. Tested with interleaved phys/protocol words.
- **`tt_um_dual` pin arbitration** (one 8-bit `uio` bus, two engines each with their own `pins_out`/`pins_oe`):
  per pin, OR the output enables, and where both claim a pin the **protocol engine's value wins**. This is a documented
  assumption, not a proven scheme. Neither SPI nor I2C contends a pin, so it is only exercised by a synthetic test.
- `test_dual.ml` proves backpressure (5th push stalls and holds with the FIFO full) and that order is preserved
  once µE1 drains. Directed simulation only, which the formal work in section 6 later backed for the FIFO.

## 3. RAM macro: the findings that reshaped the project

**Macro assumption was wrong.** The blueprint budgeted one shared 512x16 macro (~6,000 gates). The catalog offers a
512x16 only as dual-port at 12 tiles (half the 24-tile chip). Load and run never overlap in this design, so
dual-port was never needed. Decision: two single-port 512x8 macros per engine (four total), separate memories per
engine, which is what `engine.ml` and `protocol_engine.ml` already did.

**First real synthesis (LibreLane) result: 118,642 cells vs a ~24,000 budget (~5x over).** 16,076 sequential cells,
within a few percent of 2 x 512 x 16 = 16,384, i.e. both instruction memories built as flip-flops. Yosys's log showed
`memory_map` creating individual registers for both RAMs; nothing told it to use a hard macro. The run took ~3 hours,
and 29,053 repair buffers, 16,097 hold buffers and 137,032 fill cells were fallout from the oversized design. Decision:
use the real SRAM macro, not the flip-flop fallback. The 118,642-cell run is kept as the "before" baseline.

**Macro integration** (`RM_IHPSG13_1P_512x8_c3_bm_bist`, already present in the installed PDK):
- Datasheet contract: one shared address port; `A_MEN=1, A_REN=1, A_WEN=0` is a read and `A_WEN=1` is write-through,
  so tying `A_REN` high and driving `A_WEN` with `write_enable` reproduces `Write_before_read`. `A_BM` all ones,
  `A_DLY` tied to 1 (mandatory), BIST pins tied off.
- LibreLane wants a real Verilog module instantiation plus `MACROS`, `EXTRA_VERILOG_MODELS` and `PDN_MACRO_CONNECTIONS`,
  not a synthesis mapping flag. `lib/sram.ml` instantiates two macros (low and high byte) with Hardcaml `Instantiation`.
- **Cyclesim cannot simulate the macro.** `Instantiation` is always scheduled as a combinational primitive, so
  the `next_pc` feedback through the macro reads as an unbroken zero-delay loop ("Combinational loop") and broke 12 of
  14 suites. Fix: every layer keeps `create` (behavioral `Ram.create`, what every test uses) and gains `create_asic`
  (`Sram.create_512x16`, used only by `bin/main.ml` to generate the shipped Verilog). Both wrap one shared
  `create_generic`. This leaves a verification gap, closed later by the cocotb bench on the shipped Verilog (section 6).
- Yosys cannot parse the vendor model's SDF-style `$setuphold` timing checks. Fix: a hand-written `(* blackbox *)` stub
  with only the port list (`src/RM_IHPSG13_1P_512x8_c3_bm_bist_blackbox.v`), standard for synthesis.

## 4. Physical design on the (wrong) process, then retargeting

Worked on `ihp-sg13g2` first. Lessons that carried over:
- `FP_SIZING` defaults to `relative`, which ignores `DIE_AREA`. The floorplan DEF read 508.8 x 527.5 instead of
  1289.28 x 710.64 µm. Fix: `FP_SIZING: absolute`. The earlier belief that the die "shrinks later" was wrong, caused by
  reading the requested value in `config.json` instead of the step's DEF output.
- Default macro PDN template never reached the macro's Metal4 pins (PDN-0232, "grid does not contain any shapes"),
  fixed on sg13g2 with `add_pdn_connect -grid macro -layers "Metal4 ..."`.
- Macro x-offset had to be a multiple of the PDN stripe pitch or the macro's pin comb landed out of phase with the stripes.
- Tried `GRT_MACRO_EXTENSION: 2` (worse: overflow 17 to 217, reverted) and `DPL_CELL_PADDING=1` (byte-for-byte no effect
  at ~2.8% utilization).
- With the macro blackboxed, synthesis dropped to 1,328 cells (186 sequential) at 2.785% utilization, from 118,642.
- Magic DRC reported 1,115,481 errors, all transistor-level rules inside the vendor macro. `MAGIC_DRC_MAGLEFS` with a
  LEF-derived abstract fixed it, **but only once the file was named exactly like the macro** (a `_maglef` suffix made
  Magic name the cell differently so it never matched; the count stayed byte-identical until the log was read).
  KLayout has no equivalent knob, so a script (`blackbox_macro_gds.py`) cleared the macro cell in a copy of the GDS
  and re-ran the deck: zero violations. That copy is verification-only and never the submission GDS.

**The sg13g2 work was against the wrong target.** The competition's own announcement says IHP **CMOS5L**
(`ihp-sg13cmos5l`), a different tech path in Tiny Tapeout's tools, and other public entries use it. The RTL
(ISA, engines, FIFO, loaders, tests) is process-independent and carried over. The toolchain was rebuilt:
- tt-support-tools branch `ihp-sg13cmos5l`, LibreLane `3.1.0.dev3`, PDK from a pinned IHP-Open-PDK commit
  (not via ciel). The template's devcontainer still names sg13g2 and is stale; the workflows are authoritative.
- The same 512x8 macro exists under CMOS5L (the `sg13cmos5l_sram` directory is a symlink to `sg13g2_sram`).
- Metal stack is Metal1-4 plus TopMetal1 (no TopMetal2). Tile sizes are identical (6x4 = 1289.28 x 710.64 µm).
- Macro DRC control, KLayout deck on the standalone macro GDS: `ihp-sg13g2.drc` = 1,830 violations (811 Sdiod.d,
  811 Sdiod.e, 208 Cnt.c.digibnd); `ihp-sg13cmos5l.drc` = 0. The "precheck sees the macro interior" risk does not
  apply on CMOS5L.

**CMOS5L bring-up**
- First run (v5, killed): global-routing overflow 1,762 at 4.5% usage, 99% in the bottom ~250 µm band by the macros;
  detailed routing thrashed over 4 hours (3,065 to 422 violations in 54 iterations).
- `src/config.json` was rebased onto the CMOS5L template's own config (adds `PL_TARGET_DENSITY_PCT: 60`,
  `GRT_ALLOW_CONGESTION: 1`, `FP_PDN_VPITCH: 50`, etc.).
- Three PDN hypotheses failed (a Metal4-to-TopMetal1 bridge, `-grid_over_pg_pins`, and no macro grid). Failed runs
  after that died on a stale `runs/wokwi/` directory, so delete it before re-running.
- **Root cause**, found by reading the generated DEF rather than logs: pdngen cuts Metal4 stripes around macros, and in
  a CMOS5L tile the grid is Metal4-only (`RT_MAX_LAYER = Metal4`, `FP_PDN_MULTILAYER = 0`). That is the same layer as the
  macro's PG pins, with no layer above to drop a via from, so no pdngen setting can reach them. The PSM-0038 "unconnected
  shapes" were the macro's own 11.24 µm pin comb, not stripes.
- **Fix, part 1, floorplan:** in the macro LEF every signal pin is on the bottom edge and the top edge carries all
  three PG nets. All four macros now sit in one row, orientation FS, y=14, x = 10/280/580/880, power edge facing a
  channel above the core bottom, signal edge facing open logic. (The old 2x2 stack put signal pins ~6 µm from the die
  boundary, the real cause of v5's congestion.)
- **Fix, part 2, `src/pdn_macro_bridge.tcl`:** wraps `pdngen` to draw one Metal3 strap per net across the core in the
  channel, Metal4 stubs under each power-edge macro pin (160 = 4 x 40), and Via3 arrays at same-net crossings.
- **LVS caught a short PSM could not** (PSM checks nets separately): the first strap placement covered the other net's
  Metal3 landing pads of pdngen's rail-to-stripe via stacks. Straps are now centred on a rail of their own net, and a
  geometric VPWR x VGND overlap check over wires, vias and pins reports 0.
- **Result (`runs/full2`):** PSM 0 violations, GRT overflow 0 (was 1,762), detailed routing 0 violations in 5 min
  (was 422 after 4+ h), antenna clean, IR drop 0.01%, LVS "Circuits match uniquely", precheck KLayout deck 0.
- Magic's own GDS streamout adds a stray Via3 cut beside each bridge array (344 `V3.b`), absent from the KLayout
  streamout that ships. For `ihp-sg13cmos5l` the TT precheck does not run Magic DRC at all; the gate is the KLayout deck.
- **13 Magic DRC errors** (10 M2.f, 2 M3.f, 1 M2.d) on the macros' signal edge made LibreLane exit non-zero.
  Clearing `MAGIC_DRC_MAGLEFS` was tried and gave 120,951 errors (CMOS5L's SRAMID exemptions do not cover Magic's deck
  fully), so the abstract stays. The abstract's LEF-OBS-derived `obsm2`/`obsm3` were being read as >10 µm wide metal.
  Fix: regenerate the abstract under the CMOS5L tech and post-process it with `trim_maglef.py` (clip obsm2/obsm3 to start
  1.5 µm in from the signal edge, lengthen 68 Metal2 pin stubs to 0.6 µm). Magic DRC then reports 0, and only Magic reads this file.
- **`runs/full3`:** "Flow complete.", Magic 0, LVS 0, route DRC 0, antenna 0, setup WNS +8.35 ns, hold WNS +0.11 ns,
  0.95 mW; KLayout precheck deck on its GDS: 0 violations.
- `run_to.sh <tag>` re-runs the flow into `runs/<tag>` with the same container, PDK and merged config as
  `tt_tool.py --harden --ihp` (e.g. `--to OpenROAD.GeneratePDN` for ~2-minute PDN iterations).

## 5. Protocol microcode

Both programs run on `Dual` (isolating microcode correctness from pin arbitration), then through the real `tt_um_dual`
pins and loader, and later in cocotb on the shipped Verilog and the hardened netlist.

- **SPI master, mode 0, full duplex** (`test_spi_master.ml`): µE0 bit-bangs SCLK with `EMIT_STATE` and timed waits, drives
  MOSI and samples MISO via `SHIFT_IO`; µE1 pops the byte and branches on its MSB to drive a response pin. A software
  slave in the testbench checks both directions bit for bit. Test bug found: the slave rotated its shift register on the
  same cycle it saw SCLK rise, but µE0 samples one cycle later (everything is registered off the same decode). The
  rotation must happen on the opposite edge. That timing rule was applied from the start in the I2C test.
- **ISA limitation found:** `EMIT_STATE`'s level is a compile-time bit, so MOSI is a fixed unrolled byte. Runtime
  data needs a new output shift-register opcode or per-transfer reprogramming. Closed later by the transmit path, section 9.
- **I2C master, open-drain read** (`test_i2c_master.ml`): START, 8-bit address, ACK check via a µE0 `BRANCH_COND`
  (NACK jumps to the STOP code, which is also the normal end path, with the target address asserted against the program
  length), 8 data bits via `SHIFT_IO`, master NACK, STOP. The open-drain bus is a real wired-AND in the testbench fed
  back into the engine. Tested with a slave that always ACKs and one that never does (the abort branch would otherwise
  be untested). The only failure was the test's own miscounted SCL-edge total (18 vs the correct 19).
- Both ported to the real pins (`test_tt_um_dual_spi.ml`, `test_tt_um_dual_i2c.ml`), passing first time.
- **CAPTURE mode** (`SHIFT_IO` with `mode=1`, a previously unused bit): pushes a 16-bit record
  `{pin_sel[15:13], level[12], elapsed[11:0]}` into the shared FIFO, with `elapsed` a free-running 12-bit counter that
  resets on each capture and saturates. It turns µE0 into a timestamped logic-analyzer channel with no new FIFO, and µE1
  needed no changes. `dual.ml` ORs `byte_ready`/`capture_ready` into one push port and muxes the data. Tested at engine
  level and through the real FIFO. No microcode yet runs it against an unknown waveform.

## 6. Verification and submission checks

- **Real `tt_tool` flow and TT precheck** (`--create-user-config`, `--harden`, `--create-tt-submission`, then
  `tt/precheck/precheck.py --tech ihp-sg13cmos5l`). The first attempt failed the precheck's **pin check**: every
  VPWR/VGND LEF port must reach within 10 µm of both die edges, but pdngen cut each Metal4 stripe around the macro row,
  leaving 40 segments starting at y = 124.86. LVS, Magic and KLayout were all clean; the rule only exists in the
  precheck. Fix: `PDN_OBSTRUCTIONS` blocks Metal4 stripes over each macro column above the macros, so only the six
  full-height stripe pairs in the gaps survive and feed the rails above. Result: precheck passes, Magic/LVS/route DRC/
  antenna/PSM all 0, setup WNS +8.6 ns, hold WNS +0.11 ns, worst IR drop 0.074%, 10 max-slew (slow corner), 0 max-cap,
  1,926 standard cells + 4 macros.
- **cocotb on the shipped Verilog** (`gl_test/`): runs `tt_um_dual.v` including the vendor SRAM model, since
  Cyclesim only simulates a behavioral RAM. SPI and I2C pass at RTL and on the hardened gate-level netlist, with the same
  simulated time (23,681 ns for SPI). Local notes: stock iverilog 12 never drives the vendor flops' `delayed_*` nets (from
  `$setuphold`), leaving every flop X, so `gl_test/patch_stdcell.py` ties them (`PATCH_STDCELL=no` with TT's iverilog 13
  fork, which CI uses). The std-cell UDP file must be in the source list; the template Makefile omits it. The gate-level
  bench takes the netlist from `tt_submission/tt_um_dual.v`, not the power-pin `.pnl.v`.
- **Finding:** instruction SRAM is not cleared, so a program that runs off its last word executes arbitrary bits (X in
  sim; Cyclesim's zero-filled RAM hides it). Convention: end programs with a halt (an edge-only wait on an idle pin).
  Not enforced in hardware, because that would change the RTL and invalidate the layout.
- **FIFO liveness, bounded-exhaustive:** all 4^10 = 1,048,576 push/pop sequences from reset on the real RTL against a
  reference model, checking flags, order, no loss or duplication, ignored push-when-full / pop-when-empty, and that a
  drain empties within 4 pops and a fill fills within 4 pushes. Complete for this design because control state saturates
  inside the bound. Mutation-checked (a wrong reference fails with 677k and 12.7M violations). ~25 s.
- **FIFO unbounded proof:** SymbiYosys with `abc pdr` (IC3) on the real generated `Shadow_fifo`, wrapped by
  `formal/fifo_props.sv` (free inputs, reference queue, flag/level/order/liveness assertions, 6 covers). Prove PASS and
  cover PASS (all 6 reached); a too-tight liveness bound and a wrong spec both fail with counterexamples. ~30 s. Only the
  FIFO is formally proved; the system-level no-deadlock argument remains directed simulation on top of the proved FIFO contract.
- **I2C added to the cocotb bench** at RTL and gate level.

## 7. Bit pipe, glitch filter and USB low-speed receive

- `lib/bitpipe.ml`: one configurable unit (NRZI, bit un-stuffing, CRC, byte assembly) used by one `PIPE_BIT` instruction
  per bit. USB low speed and CAN are two configurations.
- `lib/glitch_filter.ml`: N-consecutive-samples filter, integrated into µE0. µE1 branch now tests all 16 word bits.
- Checked against an independent transmitter, real USB vectors (a SETUP token and a GET_DESCRIPTOR CRC16), 300 random
  USB packets, 300 random CAN frames and every single-bit corruption.
- A four-instruction receive loop on the dual-engine core passes through the real pins and in cocotb on the shipped
  Verilog (good and corrupted packet), and keeps up down to 8 cycles per bit (6.25 Mbit/s at 50 MHz). Receive only; no
  transmit path and no per-edge resync. Windowed interval validation is not built. See `docs/design/design_rationale.txt`,
  Deviation 7.
- Re-harden with the bit pipe in: flow complete, LVS 0, Magic DRC 0, antenna 0, no setup/hold violations, new
  `tt_submission/` generated. Gate-level cocotb on the new netlist: SPI, I2C and USB good/corrupted all pass (4/4).
  Post-bit-pipe numbers: 3,704 standard cells + 4 macros (was 1,926), setup WNS +6.3 ns, hold WNS +0.11 ns, route DRC 0,
  14 max-slew warnings at the slow corner. TT precheck passes on the new GDS.
  Signoff STA also reports, with timing met at every corner:
  - Max-cap: 2 at the slow corner, 3 at typ and fast. All are SRAM macro data-out pins (`A_DOUT`) driving slightly
    more than their 0.064 pF limit; the worst is `mue1_instr_hi/A_DOUT[2]` at 0.074 pF (16% over).
  - Max-fanout: 31 at every corner (fanout does not depend on corner) against a limit of 8. 28 are clock-tree leaf
    buffers (`clkbuf_leaf_*`) driving 11 to 19 flops each; CTS groups sinks by its own clustering rules, and clock
    slew and skew are checked separately. The other 3 are resizer-inserted `fanout*` buffers driving 10.
  None of these block precheck. All three were cleared later (see "Electrical-rule cleanup" below).
- Full regression with the bit pipe in: all pass, including the formal FIFO proof. One earlier regression run reported
  the formal FIFO step as failed, with the FIFO, its generator and the proof files unchanged since the last pass; the
  same proof passed on every rerun, and the cause could not be recovered because each step's log overwrote the last.
  `run_regression.sh` now keeps every step's full log in `regress_logs/` and prints the tail of any failing step. The same
  change closed a silent pass: a failed vector generator left the committed vectors untouched, so the stale-vector
  check compared them against themselves and passed.
- Electrical-rule cleanup (`src/config.json`, comment `//0d`): all max-slew, max-cap and max-fanout warnings to 0 at
  every corner. Fanout: `MAX_FANOUT_CONSTRAINT` 10 → 8 (the stdcell libs' `default_max_fanout`) and
  `CTS_SINK_CLUSTERING_SIZE` 8. Slew/cap: the four macros sit in one row along the die bottom, so SRAM nets are long
  (µE1's write enable was 913 µm on one `buf_1`, most address/data nets 550–900 µm), and hold fixing puts weak
  `dlygate4sd3_1` cells in front of the address pins, each then driving ~300 µm. Took four runs, each fixing one layer:
  post-GRT design repair with wider margins cleared cap and fanout but left 18 slew; a 300 µm max wire length fixed
  the 913 µm net; a 50% post-GRT slew margin (global-route estimates under-call these routed slews by ~1.5–2×)
  cleared µE1, leaving 12 on µE0; a 200 µm max wire length cleared the rest. Final, via `tt_tool.py --harden`: 4,018
  standard cells + 4 macros (+314), setup WNS +7.34 ns, hold WNS +0.057 ns, 2.01 mW (+0.26), worst IR drop 2.1 mV (0.17%),
  LVS/Magic DRC/route DRC/antenna 0, TT precheck passes, gate-level cocotb 4/4.

## 8. Toolchain: `tdasm`

- `tools/tdasm/` is the assembler and program loader: one `.tds` source holds both engines' programs (labels,
  prescale, bit-pipe config), and it writes a listing, vectors JSON in `gl_test`'s format, and the byte-serial load
  script for a host with the expected load checksum. It is written in Axiom, pinned to 0.7.9 (ported from 0.7.8 on 2026-10-24, output unchanged).
- Checked against the hardware's own vectors: the SPI, I2C and USB example sources assemble to exactly the prescale,
  config bytes and words `test/gen_vectors.ml` produces, and nine malformed sources are each refused with the right
  error. Kept out of `run_regression.sh` so the chip's regression does not depend on a third-party compiler.
- Found while building it: three ISA changes are silent on a chip without the bit pipe (config bytes would load as
  program bytes, word bits 8-15 alias bits 0-7, `pipe_*` runs as CAPTURE), so the assembler targets this design only.

## 9. Transmit path and runtime profile table

Started from `docs/design/design_note_tx_clock_recovery.md` (the proposal as written, before any of it was built); the reasons and alternatives are in `docs/design/design_rationale.txt`,
Deviation 8.

- `lib/profile_table.ml`: four 16-byte bit-pipe profiles (profile p byte k at config index 32p + k, so the original 9
  bytes are profile 0 unchanged), separate RX and TX pointers, a second write port for µE1's `CFG_WR`. The table lives in
  `Dual` and the loader only produces write strobes; its index is 7 bits.
- `lib/bitpipe.ml`: profile decoding, the run-length stuffing rule and the CRC step factored out so the transmit pipe uses
  the same code; CRC widened to 32 bits (bytes 9 to 15).
- `lib/txpipe.ml`: shift-out with auto-load, CRC over data then CRC append, stuff insertion, NRZI encode, and a `more` flag.
- µE0: `EMIT_TX` (with open-drain and differential forms), `PIPE_CTRL` gains `tx_reset`, `tx_crc`, `sel_rx`, `sel_tx` and a
  profile number in `pin_sel`, `BRANCH_COND` gains a flag form (payload bit 9). µE1: `TX_PUSH`, `TX_ECHO`, `CFG_WR`,
  `PROFILE`, all in the previously unused `mode = 1` half of `FIFO_POP`'s opcode.
- `out_reg`/`oe_reg` now latch on `advance` instead of `run`, because an `EMIT_TX` can stall and a stalled one must not
  latch; for `EMIT_STATE`, which never stalls, the two are the same.

**Bugs found**
1. **Timer, shipped since the RAM fetch fix:** a timed `WAIT` right after an instruction with payload 1 expired on its
   first cycle. Found because `test_dual_tx` checks that every USB bit cell is the same length: a `WAIT` after a
   `release_pin` no-op lasted 1 cycle. Consequence on the submitted design: the I2C master's SCL high phase was 2
   cycles, not 4. The I2C tests had a cycle budget sized from those short waits. Fixed in `timer.ml`, budgets resized
   (`half_period + 3` per half: the wait plus up to two pin instructions), and the I2C test now asserts the shortest SCL
   high phase.
2. **Test bytes that could not fail:** the mutation check's "TX profile pointer ignored" survived. The SPI and `CFG_WR`
   scenarios sent 0xA5 / 0x5A, which read the same MSB- and LSB-first. Replaced with 0xA6 / 0x3B; the mutant is caught.
3. Mutants that left a variable unused failed to build under dune's dev profile (warnings as errors) and were reported
   as errors, not results; mutants now build with `--profile release`.
4. Files rewritten from Windows through the `\\wsl.localhost` path lose their executable bit (`run_regression.sh` then
   "ran" silently as nothing). Restored with `chmod`; check `git diff --summary` for mode changes before committing.

**Verified** (details in Deviation 8): `test_txpipe` (reference encoders and loopback, 600 random packets),
`test_dual_tx` (UART, SPI full duplex, USB ACK and DATA0 at 33 cycles a bit, `CFG_WR`, open-drain, the timer
regression), `test_usb_transaction` (CRC5 token + CRC16 data in one run, controls, a USB-to-UART bridge),
`test_tt_um_dual_usb_tx` and cocotb's `usb_low_speed_transmit` through the real pins, `run_tx_mutation_test.sh` (13 of 13
caught), and `tdasm` (`usb_tx.tds` matches the vector, `.profile` placement, five new refusals). Full regression passes,
including every pre-existing suite unchanged. Not yet hardened.

## 10. Bit-clock recovery

Reasons and the measured gain choice are in `docs/design/design_rationale.txt`, Deviation 9.

- `lib/clock_recovery.ml`: 12.8 fixed-point phase and period, mid-bit strobe made sticky (`pending`, cleared by the
  sync `PIPE_BIT`), acceptance window, phase gain shift, and a period estimate (the second-order term) clamped to
  P +- P/16. `overrun` is BRANCH_COND flag 1. Profiles are now 24 bytes; bytes 16 to 21 configure the recovery.
- µE0: `PIPE_BIT` payload bit 0 waits for the strobe, bit 1 skips the sample (`pipe_sync`).

**Found while building it**
1. **Proportional-only loses lock.** The first version, as the design note proposed, failed the jitter-and-offset
   check: gain shift 1 at -2% rejected real edges once its phase error outgrew the window. Added the period estimate.
2. **Choosing the period gain by sweep, not by rule.** A guessed rule (freq shift = gain shift + 2) was unstable for
   snap correction at -1.5%; the sweep (`REC_SWEEP=1 ./run_clock_recovery_test.sh`) showed freq shift 4 is the one value
   that holds every offset for gain shifts 0 to 3.
3. **A rounding bias I overstated.** Arithmetic shifts round toward minus infinity; the shifts now round toward zero.
   I first wrote that the bias was a whole cycle per packet; measured in closed loop it is 0.02 cycle, and the comment
   says so.
4. **Arm on an idle line.** The tt_um and cocotb benches rejected a packet the Dual-level test accepted. Replaying the
   committed vector at Dual level passed, which ruled out an RTL/Cyclesim mismatch; the difference was the pins reading
   0 just after `go`, so the rise to idle J was taken as the first bit boundary. Programs now wait for idle J before
   arming, and the test shows the unwaited version failing.
5. Harness bugs, each caught by a check failing for the wrong reason: a strobe after the last bit indexed past the end
   of the bit table; shell escaping twice turned a scratch-directory variable into an empty string (nothing was
   written outside the scratch area; variables now only go through script files).

**Verified:** `test_clock_recovery` (unit, model boundary, control, glitch, overrun, unbiased period),
`test_usb_rx_recovery` (USB at -2% to +2% with jitter, the timed loop as control, the arming rule),
`test_tt_um_dual_usb_rec` and cocotb `usb_receive_with_clock_recovery` on the same committed vector, `tdasm`
(`usb_rx_rec.tds` matches the vector), mutation check 18 of 18. Not yet hardened.

## 11. Link-health reporting

Reasons are in `docs/design/design_rationale.txt`, Deviation 10.

- `clock_recovery.ml`: the worst edge error since arm, and a 6-cycle sequential divider turning it into 64ths of the bit
  period (`margin`, `margin_busy`).
- Status word bits [7:3] carry the margin; `PIPE_STATUS` waits while the divider is busy. `PIPE_STATUS` payload[1:0]
  selects the word: status, CRC low half, CRC high half, learned period (`pipe_crc_lo`, `pipe_crc_hi`, `pipe_period`).
- The recovery gl_test vector gained a DEGRADED flag (µE1 pin 4, from status bit 7) and a third line with +-7 cycles of
  jitter; `tdasm`'s `usb_rx_rec.tds` and the Cyclesim twin follow it.

All checks passed on the first run. **Verified:** `test_link_health` (exact margin, monotonic with offset and jitter,
80-of-80 syndromes located, learned period, the degraded flag ahead of CRC failure), the same flag through the pins
and in cocotb, mutation check 22 of 22, `tdasm` parity. Not yet hardened.

## 12. 10 Mbit Ethernet receive

Reasons, the six measured steps that shaped the decoder, and the tolerance table are in
`docs/design/design_rationale.txt`, Deviation 11.

- `clock_recovery.ml`: Manchester mode (P/4 classification, the level a quarter cell after the mid-bit point, two-miss
  frame end, one-slot delay, rising-edge arm). `bitpipe.ml`: sync-word hunt and octet CRC (profile bytes 22 and 23). `engine.ml`:
  `PIPE_BIT run` and the lost-byte flag.
- `test_ethernet` (with `ETH_SWEEP` and `ETH_BITERR` as measurement tools), `test_tt_um_dual_eth`, cocotb
  `ethernet_receive`, `tdasm` `eth_rx.tds`.
- Found along the way, besides the decoder steps: with the FIFO full, `PIPE_STATUS` waits forever, so a program checks
  the lost-byte flag first; and two more shell-quoting slips (variables in an inline `bash -c` expanded in the wrong
  shell), each failing loudly before touching anything.

**Measured:** 50 MHz, 30/30 frames at +-0.01% with +-0.5 cycle (10 ns) of jitter; 70 MHz, 30/30 with +-0.75 cycle
(10.7 ns). Not yet hardened.

## 13. Input synchronizer, halt guard, loopback self-test

Reasons are in `docs/design/design_rationale.txt`, Deviation 12. Found in a whole-design review before the 70 MHz
harden: the run-time pins reached logic unsynchronized (STA's worst fast-corner setup path started at `uio_in[3]`).

- `dual.ml`: 2-FF synchronizer on `pins_in` (`Dual.sync_latency` = 2). Three benches that drive pins on exact cycles
  (`test_dual`, `test_dual_capture`, `test_usb_rx_recovery`) failed with it, each because its stimulus was now two
  cycles early relative to the engine; they start the stream `sync_latency` cycles before `run`, so each engine sees
  exactly the sequence it saw before. Every other suite and the cocotb bench passed unchanged.
- `halt_guard.ml`, used by both engines; `halted` outputs on both engines and on `Dual`. `test_halt_guard`.
- `profile_table.ml`: loopback mask at index 24 (`loopback_index`). `tt_core.ml`: masked pins read the chip's own output
  and their pads are not driven. The self-test program is in `test/gen_vectors.ml` (`st_*`), `gl_test/selftest_vectors.json`,
  `test_tt_um_dual_selftest` and cocotb `loopback_self_test`.
- `tdasm`: `.loopback <mask>` writes index 24 (after profile 0 padded to 24 bytes, or into its padding when later
  profiles follow); `examples/selftest.tds` matches `selftest_vectors.json`; sources without it assemble byte-identically.

**Verified:** all suites, the new ones included; cocotb 8/8 on the regenerated Verilog; the mutation check with six new
faults, each caught. Not yet hardened.

## 14. Timing closure at 70 MHz

Reasons and the fallback rules are in `docs/design/design_rationale.txt`, Deviation 13.

- First 70 MHz harden (before any of this): setup -13.06 ns slow / -3.15 ns typical, hold -0.043 ns. Root cause: RX
  profile pointer -> 4:1 x 192-bit profile select -> clock-recovery arithmetic -> `margin_busy` -> `advance` -> fetch.
- Iterated with post-synthesis STA (`scripts/run_to.sh <tag> --to OpenROAD.STAPrePNR`, about a minute, all corners)
  in a throwaway worktree, then ported. Slow-corner WNS: -17.7 -> -10.2 (A, profile select registered) -> -5.3 (B,
  recovery outputs off `advance`) -> -1.66 (C) -> about -0.8 ns (D, phase correction and wrap as parallel candidates).
- `test_usb_transaction` failed after cut A (a CRC reload landing on the old profile); fixed by `after_select`.
  Writing `test_profile_switch` for it found an older bug: a `PIPE_BIT` right after a switch with reset lost its first
  bit (0xff80). Fixed by the `settling` interlock covering all `select_latency` cycles. Not on `main`, which predates
  the profile table.
- `src/config.json`: `PNR_CORNERS` = all three corners (the resizer only repaired typical before);
  `GRT_RESIZER_HOLD_SLACK_MARGIN` 0.1.
- Mutation check: two new mutants, three patterns updated to the new code; 37 of 37 caught.
- Second 70 MHz harden: DRC, LVS and antenna clean, no slew, cap or fanout violations, hold met at every
  corner (fast-corner worst 0.003 ns), setup met at typical (+2.59 ns) and fast (+6.56 ns), **setup failed at slow by
  -4.23 ns** (329 endpoints). 17,720 standard cells (16,133 before) with 4,884 repair buffers; 30.6% utilization. The
  three failing groups: the clock recovery's Manchester frame-end check (a config bit, through the phase arithmetic,
  into `v_wrapped >= P/4`, -4.23 ns), µE0's instruction SRAM through decode (-2.27 ns), and µE1's (-1.22 ns). The
  SRAM paths spend about 2 ns in wire buffers before their first gate: the macros sit far from the logic.

## 15. Shadow mode

Reasons are in `docs/design/design_rationale.txt`, Deviation 14.

- `shadow.ml` (new): one comparator per engine; `Shadow_fifo.create_sized` (any power-of-two depth, any width; the two
  4 x 16 inter-engine instances are unchanged); two 4 x 64 trace FIFOs and a shared 32-bit timestamp in `dual.ml`;
  engines export `emit_claim` (a registered copy of their emit-advance) and `claim_pc`; Shadow masks the engine's
  output enables in `dual.ml`. Config bytes 25-29 (`profile_table.ml`): mode, µE0 settle, µE1 settle. Readout on
  `ui_in`/`uo_out` in `tt_core.ml`, behind the mode byte's `trace_readout` bit.
- `test_shadow` (two cores on a shared wire, Drive vs Shadow): round trip, injection with an independently computed
  timestamp, storm, overflow and the carried drop count, µE1, check mode, and the settle boundary at exactly
  `Dual.sync_latency`. `test_tt_um_dual_shadow`: the on-chip check through the real pins, nothing attached, records
  read back through the readout; with `trace_readout` clear, `uo_out` is unchanged. Cocotb `shadow_self_check` replays it.
- First run of the pin-level test: no records. Not a Shadow fault: a timed `WAIT` as a program's FIRST instruction
  never expires, because the timer is armed by the advance into an instruction and nothing advances into pc 0. Every
  existing program starts with something else; the Shadow test programs now start with a no-op `release_pin`. Logged
  as a follow-up rather than fixed here (it changes the engine's reset behavior). Second run: record 2 read back with
  its type bit clear. Also not the hardware: OCaml's native int is 63 bits, so the bench dropped bit 63 assembling the
  record; it now reads records as `Int64`.
- Mutation check: nine Shadow and readout faults added (compare inverted, released pins checked, no storm
  suppression, settle off by one, drops never counted, a Shadow engine still driving, the two streams swapped on pop,
  readout active without its mode bit, pop on the level instead of the edge).

## 16. Clock: 60 MHz tried, 50 MHz chosen

- 60 MHz harden 1 (Shadow included): DRC/LVS/antenna clean, hold met everywhere (fast +0.08 ns), typical +2.71 ns, fast
  +7.46 ns, slow **-5.42 ns** on one startpoint (a recovery config bit) into the learned period's update. The SRAM
  fetch paths passed. 24,936 cells (7,009 repair buffers), 43% utilization: Shadow added about 7,200 cells and 730 flops.
- Cut G (bit-exact): the period update's sum and difference in parallel, the clamp compares rewritten as the step
  against bounds independent of it. Recovery, Ethernet, link-health and USB transaction suites unchanged.
- 60 MHz harden 2: slow **-2.73 ns** (27 endpoints) on the phase update itself, typical +4.33, fast +8.58, hold +0.11
  fast; plus one Magic DRC error (Metal2 wide spacing, M2.f, 0.2 um wide just right of `mue0_instr_lo`'s edge), which
  stops the flow before the submission files.
- Ethernet at 6 clocks a bit (added to `test_ethernet` for the decision, then dropped): reliable to +-0.5 cycle (8.3 ns),
  2 to 3 frames of 3 at 0.75; 50 MHz is reliable to 10 ns. No protocol reason for 60.
- Chosen: 50 MHz, with two margin changes: FIFO data slots without reset, recovery period select registered. The
  first regression after them failed one check, cocotb `shadow_self_check`: reading the trace view after the last pop
  showed an empty FIFO's never-written head slot, X in simulation without the reset. The view now reads 0 while the
  selected FIFO is empty.
- **50 MHz harden: closed.** Setup WNS slow +1.49 ns, typical +8.28, fast +12.20; hold slow +0.60,
  typical +0.27, fast +0.09; no violations at any corner; LVS, Magic DRC, route DRC and antenna 0; no slew, cap or
  fanout violations. 24,159 standard cells (6,701 repair buffers), 2,409 flops, 43% utilization. The Magic M2.f error of
  the second 60 MHz run did not recur. TT precheck: pass (0 errors, 33 checks). Gate-level cocotb on
  `tt_submission/tt_um_dual.v` at 50 MHz: 9 of 9, `shadow_self_check` included. (`gl_test/Makefile` pointed at the
  powered `pnl` netlist, whose cells carry VDD/VSS pins the std-cell models do not declare; it now names the
  submission netlist, the one CI uses.)

## 17. Deeper Shadow trace (8x4)

The 8x4 tiles are spent on storage, where the extra area helps (area was never the limit on logic). Each engine's
Shadow trace goes from 4 records to 64.

- `trace_store.ml` (new): one more `RM_IHPSG13_1P_512x8` per engine (`mue0_trace`, `mue1_trace`), the part the
  instruction memories already use, so no new macro abstract, blackbox or power scheme. A record's 8 bytes sit at
  addresses 8r..8r+7, which is the readout's byte-at-a-time shape. Shadow still pushes into the old 4 x 64 flop FIFO,
  now a staging buffer; a drain writes each record into the SRAM one byte per write cycle and only then counts it, so
  the readout never shows a half-written record. Writes and reads share the macro's one address port and a write
  cycle is never followed by another, so the readout reaches the port at least every other cycle: a new byte select
  shows within 4 cycles however busy the drain is. The cost is a drain rate of one record per 16 cycles (320 ns at
  50 MHz); faster bursts are held by the 4 staging slots, then dropped and counted as before (storm suppression already
  limits an episode to two records).
- Readout change: the status byte (`ui_in[1]`) is now `{pending, count[6:0]}` for the engine `ui_in[6]` selects (0..64
  records held, and whether more are on their way in), since two 7-bit counts no longer fit one byte. A host waits
  8 cycles after changing `ui_in` instead of 3 (2 synchronizer cycles, then the SRAM read).
- Placement: bottom row, FS, like the other four, at x = 1180 and 1480. Each gap between macros has to keep one
  full-height VPWR/VGND stripe pair (stripes at 12.88 + 50n um); x = 1170/1460 would leave the new gaps with none.
  1480 is the furthest right this stripe phase allows: the macro ends 7.4 um from the 1724.16 um die edge.
  `PDN_MACRO_CONNECTIONS` and `PDN_OBSTRUCTIONS` cover the two new instances; `pdn_macro_bridge.tcl` already handles any
  number of FS macros.
- Tests: `test_shadow` reads records the way a host does (byte selects, then a pop) and adds: 80 records with nothing
  read leave 64 held and 4 pending, 12 dropped and carried by the next record; popping lets the pending ones in; all
  66 that follow come back in order. A burst at twice the drain rate drops and counts the excess, and every record read
  is whole. `test_tt_um_dual_shadow` checks the new status byte and that an empty store reads 0. Cocotb
  `shadow_deep_trace` runs on the vendor SRAM model: 68 records, 64 held plus pending, all read back in order with
  nothing dropped and the pointers wrapped. Five mutations added (commit before the last byte, full one record early,
  drain traffic shown, stale bytes on an empty store, pop on empty).
- Magic DRC keep-out: the first full harden failed on one Magic error, M2.f (0.6 um spacing to metal wider than
  10 um), at x = 879.4 beside `mue1_instr_hi`. A signal wire on the Metal2 track 0.54 um from the macro side ran
  next to it for about 4 um. The real rule only applies past a 10 um parallel run, and the KLayout CMOS5L deck on
  that run's real GDS reported 0 violations, but Magic checks the blackbox without the run-length condition and
  fails the flow (and so the TT GitHub Action). `ROUTING_OBSTRUCTIONS` now keeps a 0.6 um Metal2 strip clear down
  each side of all six macros (pins are on the top edge, so no pin access is lost).
- Harden (`tt_tool --harden`, 50 MHz, all three corners): Magic DRC 0, route DRC 0, LVS clean, antenna 0, no
  max slew/cap violations. Worst setup slack +2.20 ns (slow corner), worst hold slack +0.10 ns (fast corner).
  Utilization 42.4%, 6 macros, 10.3 mW. TT precheck passes on the 8x4 template.
- Gate level: the cocotb bench on the hardened 8x4 netlist (`tt_submission/tt_um_dual.v`, all six SRAM macros on the
  vendor model) passes 10 of 10, `shadow_deep_trace` included (`scripts/run_gl_test.sh gates`, about 9 minutes).

## 18. Protocols the chip was not designed for: UART, PS/2, SWD, SPI and I2C targets, CAN

Programs only: no RTL change, so `src/tt_um_dual.v` and the hardened layout are unchanged. Each protocol has a pin-level
Cyclesim suite against an independent device model in the bench, a cocotb test on the shipped Verilog, vectors in
`gl_test/`, and a `tdasm` example that assembles to exactly those vectors.

- **UART 8N1 echo at 115200** (`test_tt_um_dual_uart`, `uart_echo.tds`; µE0 99 words, µE1 3). Timed waits, the bit
  pipe and the transmit pipe on the all-zero default profile (no config bytes), µE1 relaying with `TX_ECHO`. A
  "WAIT n; one single-cycle instruction" step lasts n + 2 cycles, so `WAIT 432` gives a 434-cycle bit. Measured: every
  echoed edge within one clock of the 434.03-cycle grid; sender tolerance -5.50% to +5.25% in 0.25% steps (the limit
  for a centred sample point is about 5.5%); a 150-cycle glitch rejected; a low stop bit raises FERR.
  - Idle gate: at power-up and after a framing error, RX must read high at 16 samples half a bit apart (8 bit times)
    before a falling edge counts as a start bit. Without it, a line that is low at `go` (nothing driving it yet) or a
    host already mid-stream gives a wrong byte that looks valid. With it, RX low at `go` then frames straight away
    drops at most the first and misreads none. Costs 32 words.
  - Half duplex, a limit of the chip and not fixable in a program: µE1 has no timer, so only µE0 can time bits, and it
    cannot receive while it sends. A host that sends back to back loses every other byte (checked: every byte that
    does come back has the right value, and the next byte after a pause echoes). Hosts that wait for each echo, the
    usual way to drive an echo or command interface, see no loss.
- **PS/2 keyboard to UART bridge** (`test_tt_um_dual_ps2`, `ps2_uart.tds`; 55 and 8 words, 9 config bytes). Odd parity
  is the bit pipe's CRC at width 1 (polynomial 1, residue 1). After each stop bit µE0 holds CLK low (PS/2's host
  inhibit) while the byte goes out as UART. First version of the bench: the bridge passed with the inhibit removed,
  because a 12.5 kHz keyboard leaves about 6,500 cycles between a stop bit and the next start bit, more than a UART byte
  (4,342). The bench keyboard now runs at the fast end of the PS/2 timing (16.7 kHz, 5 us start-bit setup, 50 us
  idle), where the gap is about 4,250 cycles, and the suite runs the same program without the inhibit as a control: it
  garbles the stream (`1c f8 87 6b b0 80` for `1c f0 1c 5a 00 ff 80`).
  - Start-up inhibit: CLK held low for 100 us after `go`. The keyboard model abandons a frame when the host pulls CLK
    low before its 11th falling edge and sends that byte again, as a real keyboard does. Started part way through a
    frame, the bridge forwards `29 1c f0` with one frame abandoned; without the start-up inhibit it reads the tail of
    the frame as a byte (`11 1c f0`).
  - Glitch filter at 15 cycles (300 ns; real PS/2 edges are microseconds apart), so noise on a long keyboard cable
    cannot make a clock edge. With a 200 ns low spike in every CLK high phase the stream is exact; without the filter
    the same spikes make every frame fail and the keyboard resends forever.
- **SWD host reading DPIDR** (`test_tt_um_dual_swd`, `swd_dpidr.tds`; 95 and 38 words, 9 config bytes). µE1 pushes
  the line reset, idle and request bytes; µE0 clocks them out with one loop on the transmit pipe's `more` flag. µE0
  hands the three ACK bits to µE1, which reads on for OK, pushes the request again for WAIT (µE0's send loop stalls
  until it arrives) and raises ERR otherwise. Data parity is even parity as a 1-bit CRC. The 32-bit data phase is one
  loop too: after OK µE1 pushes four 0xFF bytes, and each pass sends one of their bits open drain to a spare pin, so
  nothing is driven and `more` drops after exactly 32 passes. The first version unrolled it (248 words for µE0), which
  left little room for a second program in the same load. Checked: OK, WAIT twice then OK (three requests), FAULT,
  bad data parity, the spare pin never driven; in every run the host changes SWDIO only while SWCLK is low and never
  drives it together with the target.
- **SPI target, mode 0** (`test_tt_um_dual_spi_target`, `spi_target.tds`; 58 and 22 words, 25 config bytes with the
  loopback mask). Every earlier program makes the chip the master; here an external master clocks it. µE0 follows SCK
  by polling pin levels with CS checked on every bit, shifts MOSI in and sends MISO from the transmit pipe on each
  falling edge. µE1 decides each reply byte as the byte before it arrives: 0x9F returns the ID 7D 10 2A, anything else
  is echoed one byte later. A status word from µE0 ends each transaction. Checked: ID read, echo, transactions cut
  short between bytes and mid-byte, CS glitches, a transaction already running at `go` (skipped, the next one
  answers), a 6-cycle CS gap, MISO released within 8 cycles of CS high and driven at every rising edge while CS is low.
  - Measured limit: SCK up to 4.17 MHz (half period 6 cycles at 50 MHz); the suite also runs half period 5 and checks
    that it fails, so the stated limit is measured. The first version managed 2.78 MHz. Echo alone kept up to 4.17
    MHz, so the limit was µE1 recognising 0x9F (pop, eight bit tests, push) before the first ID bit was due, not µE0's
    polling. Now µE0 hands µE1 each byte twice, after 7 bits and after 8, and µE1 tests bits 7..1 while the 8th bit is
    still being clocked. With the whole byte in, only bit 0 is left to test (12 more µE1 words). CS rising after
    exactly 7 bits is checked too.
  - CS rising while SCK is still high, after a byte's 8th rising edge, leaves one reply queued. µE0 drains it into
    pin 7, looped back inside the chip so its pad is never driven. Control without the drain: the next transaction's
    MISO is shifted by a byte (`ff 12 | 34 ff 7d 10`).
- **I2C target: a 6-bit I/O expander at 0x20** (`test_tt_um_dual_i2c_target`, `i2c_target.tds`; 151 and 46 words, 1
  config byte). PCF8574-style quasi-bidirectional pins: a written 0 drives the pin low, a 1 releases it, a read returns
  the levels. µE0 finds START, follows the master's SCL and, on the first bit of each written byte, polls both lines
  so a STOP or repeated START is seen there. Every ACK is decided by µE1: after the 8th bit µE0 holds SCL low and sends
  the ACK bit open drain from the transmit pipe, where µE1 pushes 0x00 or 0xFF. The pipe stalls until µE1 pushes, so
  I2C clock stretching costs nothing extra.
  - At 100 kHz, 400 kHz and 1 MHz µE1 decides within the master's low phase and the chip never stretches SCL. Against
    a 3 MHz master (out of spec) it stretches 238 cycles in all and every transfer is right; control without the
    stretch: wrong answers.
  - Another address is NACKed and SDA is never driven during that transaction. Also checked: a 3-byte write, a write
    then a repeated START and a 2-byte read, and a STOP right after the address.
  - A master that breaks the rule "NACK the last byte you read" and ACKs it, then sends STOP or a repeated START: µE0
    polls SDA during the next byte's first clock, as on a written byte, so with that bit a 1 (SDA released) the STOP
    or START is seen and the bus is free. With that bit a 0 the chip holds SDA low and no STOP can happen, as on any
    I2C target; the usual nine-clock bus recovery reaches the ACK slot, where the chip lets go. All three are checked
    at every speed, and a control run without the poll shows the next transactions going wrong. (15 words.)
- **CAN node, 500 kbit/s** (`test_tt_um_dual_can`, `can_node.tds`; 156 and 333 words, 25 config bytes). Classic CAN,
  standard (11-bit) and extended (29-bit) frames, through a transceiver on RX and TX. The bit-clock recovery
  (100-cycle period) starts at the start-of-frame edge; the receive pipe destuffs (either polarity) and runs CRC-15
  over every bit. µE0 pushes one word at the end of every bit and ends the frame at seven recessive bits; µE1 reads
  the ID and DLC, counts the data bytes, checks the CRC at its position, and drives TX dominant itself for the ACK
  slot, timed by counting µE0's words.
  - Alignment: a frame's bits up to the end of its CRC are 34 + 8n, so the CRC would end mid-byte, where µE1 cannot
    see it. Before each frame µE0 feeds six bits of its own (101011, through a looped pin) into the pipe, and the
    profile's CRC seed (0x5600, found by running the CRC backwards) makes those six bits bring the register to exactly
    0, CAN's own start value. The CRC is unchanged and now ends on a byte boundary. Control without the six bits: no
    frame is ACKed.
  - µE1 has no data register, so it parks the received byte that holds data bits 7..4 in the transmit FIFO and raises a looped COMMIT
    pin only if the ID matched and the CRC passed; at the end of the frame µE0 replays the byte onto uio 7..4 or drops
    it. A corrupted frame never reaches the outputs.
  - Extended frames: the alignment bits suit standard frames only (they go in before the frame's type is known), and
    an extended frame's CRC ends four bits after a byte boundary (6 + 54 + 8n). µE1 counts those four frame bits on
    µE0's words and checks the CRC on the fourth, but a stuff bit can fall among them and the pipe's words do not show
    it. So µE0 follows the run of equal bits on the line itself (CAN's stuffing rule: one state per run length and
    level, 40 words more), and for a stuff bit it pushes a mark instead of a status word: a capture record on pin 5,
    bits 15..13 = 101, which µE1 tells from a status word by bit 13 and from µE0's end marker (111) by bit 14. Still
    one word per bit, so the ACK timing is unchanged. The extended path in µE1 (about 90 words) is shared by every
    extended frame: checked and ACKed, never applied to the outputs, not even one whose 11-bit base is 0x123.
    Control: without the marks (a status word for stuff bits too) the five random extended frames with a stuff bit
    among the CRC's last four bits are not ACKed.
  - First version: extended frames were ignored and not ACKed (harmless while another node ACKs them, but not a
    complete receiver).
  - Checked: every DLC 0..8, other IDs, remote frames (including DLC 4), back to back frames, error frames cutting a
    standard and an extended frame, extended frames with every DLC, remote ones and corrupted ones (ID, DLC, data and
    CRC bits), senders at -0.5% and +0.5% with 3 cycles of jitter, and 160 random frames (41 extended, 23 corrupted, 3
    ending in a stuff bit after the CRC, 5 extended with a stuff bit among the CRC's last four bits): exactly the good
    ones ACKed, TX dominant only in ACK slots.
  - Error handling: the node behaves as a permanently error-passive receiver. Such a node may only send passive
    (recessive) error flags, which leave the bus unchanged, so not acknowledging a bad frame is what the bus sees from
    it. An error-active node must keep the standard's transmit and receive error counters so that a faulty node
    cannot jam the bus; µE1 has no registers to keep them in, so the program does not go error active.
- Found along the way, none in the chip:
  - The first cocotb UART run echoed `d5` for `55`. Reproduced exactly in Cyclesim by removing that bench's idle lead:
    loading leaves `uio_in` at 0, so a frame sent with no idle-high time first has no start edge to find. That is a
    real-use problem too (a line not yet driven at `go`), which is what the idle gate above fixes.
  - The SWD target model went straight back to idle after its response and took the pulled-up line in the
    turnaround cycle for a start bit, so a WAIT retry failed. It now skips the turnaround cycle, as a CMSIS-DAP-style
    host clocks it.
  - `tdasm` refuses a label name used in both engines (`notok`), although a label can only be branched to from its
    own engine. The SWD example names µE1's `not_ok`.
- Mutations, run by hand (not in `run_tx_mutation_test.sh`): UART with `WAIT 430` (edges off the grid) and with the
  half-bit wait at 60 (glitch accepted, tolerance -9.5% to +1.5%); SWD with the request's parity bit cleared, and with
  µE1 treating WAIT as an error, and with the data counter one byte short. Each fails its suite.
- `test/gen_vectors.ml` holds verbatim copies of the six programs (each test exe is self-contained);
  `scripts/check_vector_copies.sh`, run by the regression, fails if a copy no longer matches its test.
- Gate level: with the six programs merged into 8x4, the cocotb bench on the same hardened 8x4 netlist (no RTL change,
  so no re-harden) passes 16 of 16 (about 81 minutes).

## 19. 10 Mbit Ethernet transmit and the glitch filter's interval check

RTL change: `src/tt_um_dual.v` is regenerated and the design is hardened again (numbers below). The two items the
blueprint listed and the first build left out.

- **Manchester transmit** (`lib/manchester_tx.ml`, started by `emit_tx P diff run`, EMIT_TX payload bit 3). One µE0
  instruction sends the whole frame. Each bit is taken from the transmit pipe (µE1 pushes the bytes, the pipe runs the
  CRC-32 from the profile and appends it when µE1's last byte is out), and the unit drives P half-cycles of ~bit then P
  of bit, where P is the profile's bit period (bytes 18-19). At the end it holds the line high with the pair
  complemented (TP_IDL), on both pins in the same cycle; the program decides how long to hold it and releases the pins.
  If µE1 has no byte ready when one is due, the frame stops and flag 3 (`tx_underrun`) is set.
  - Why both clock edges: 10 Mbit/s at 50 MHz is 5 clocks a bit, so the mid-bit edge is due 2.5 clocks in. A
    rising-edge-only output would put it 10 ns early or late before any other jitter. The UNH-IOL 10BASE-T MAU tests
    allow zero crossings +-11 ns from the half-bit grid with the twisted-pair model and +-20 ns without (tests 14.1.10,
    14.1.11); TI's 10BASE-Te guidance is +-5.5 ns and +-8 ns (SNLA266B 3.3.2.3, 3.3.2.4). 10 ns is outside TI's numbers
    and uses almost all of UNH's +-11 ns, leaving nothing for the pads, the driver and the cable. The output is an XOR pair: q_p on the rising edge, q_n on the falling edge,
    pin = q_p xor q_n, which gives a 10 ns grid without a clock multiplexer on the pad path.
  - Checked in Cyclesim (`test_tt_um_dual_eth_tx`, 16 checks): the line sampled per half cycle, every bit cell against
    an independent decoder, the frame against a bench CRC-32 (itself checked on "123456789"), at P = 4, 5 and 7; one
    instruction lasting exactly P clocks per bit; pins released before the frame; TP_IDL after it; a profile without a
    CRC; underrun after 10 bytes. Cyclesim ignores falling edges, so the half-cycle level is read from the unit's next
    values; the real falling-edge register is checked in cocotb.
  - Checked in cocotb on the Verilog (`ethernet_transmit` in `gl_test/test.py`): edges recorded at 1 ns resolution.
    Every TX edge lies on the 10 ns grid, the mid-bit edges really are on falling clock edges (576 of 880), TX- is the
    exact complement of TX throughout, and the decoded frame matches `zlib.crc32`.
  - Found by cocotb, not Cyclesim: the first version ended the frame by releasing the program's `emit_state` lines one
    pin at a time, so for 40 ns TX- was not the complement of TX. The unit now ends the frame on both pins at once.
  - Found by the link-pulse program below, after the first harden of this section had started (it was stopped): one
    clock after the frame, TX went low and TX- high, so TP_IDL was a 20 ns blip followed by a negative line. EMIT_TX
    shares its opcode with EMIT_STATE, and when the run instruction advanced, the generic emit path latched the
    transmit pipe's idle line bit into TX and its complement into TX-. The suites had checked the first cycle after
    the frame and that TX- stayed the complement, both true. Fixed by keeping a run's pins out of that path; the eth_tx
    suite now checks TX high and TX- low for every cycle of the hold, cocotb checks no edge for 250 ns after the last
    bit, and a mutation puts the bug back (caught).
- **Glitch filter interval check** (`lib/glitch_filter.ml`, `min_gap` in profile 0 byte 15, which was reserved).
  The first stage needs a change to hold n clocks; the second refuses a change until the accepted level has held
  `min_gap` clocks. A bounce right after a real edge is removed without delaying the edge itself. The counter
  saturates at 255; with n = 0 and min_gap = 0 the filter is a pure bypass as before.
  - Checked (`test_glitch_filter`, 22 checks): with gap 16 and n 1 a bounce 8 clocks after the edge never appears and
    the real edge is not delayed; controls show the same ringing as two extra edges with gap 0, getting through a
    stability filter of 5, and only rejected by a stability filter of 6 at the cost of delaying every edge 6 clocks; an
    early change that stays is taken as soon as the gap is up; 7 random runs (3000 clocks, all 8 pins, n and gap from
    0/0 to 15/255) match an independent model.
- Mutations: 11 added to `scripts/run_tx_mutation_test.sh` (62 in all): the interval check ignored, not restarted
  by a change, or one clock short; the bypass ignoring `min_gap`; Manchester polarity inverted; the mid-bit edge half
  a clock late; a bit cell one clock long; the CRC never appended; underrun never flagged; the instruction not waiting
  for the frame; the generic emit path overwriting TP_IDL. All 11 are caught. Not mutated: the falling-edge register (Cyclesim cannot see it; the cocotb grid
  and falling-edge checks are what cover it).
- **A 10BASE-T link: link pulses while idle** (`test_tt_um_dual_eth_link`, `eth_link.tds`; programs only). A port
  with nothing to send still sends a link pulse, one positive pulse of about 100 ns, every 16 ms +-8 ms, or the link
  partner reports the link down. The program idles with TX+ and TX- both driven low, sends the pulse as `emit` lines
  (5 clocks, exactly 100 ns), and counts the 16 ms as 16 timed waits of 195 ticks at prescale 255 (a tick is 256
  clocks). Loop A checks SEND (uio 5) after each wait, so a frame waits at most about 1 ms. On SEND it sends the frame
  with one `emit_tx run`, holds TP_IDL for 300 ns and raises SENT. The 16 ms count starts again at TP_IDL, in loop B,
  which has the same timing but waits for SEND to drop and then hands back to loop A at the same slot. µE1 pushes the
  frame each time SEND goes high. 151 µE0 words, 71 µE1 words.
  - The first version had one loop and waited for SEND to drop in a tight loop after the frame, with no pulses. The
    UNH-IOL tests measure 16 ms +-8 ms from the start of TP_IDL to the next pulse (test 14.1.1), so a host holding SEND
    for more than about 8 ms would have broken the link. Loop B fixes that; the suite now holds SEND for 20 ms after
    the second frame and checks a pulse arrives meanwhile.
  - Checked in Cyclesim against the eth_tx references (3.6 million clocks, about 2 minutes): 5 pulses, each exactly 5
    clocks with TX- low and both pins driven; the pair at zero between pulses and frames; pulse to pulse 15.97 ms;
    TP_IDL to the next pulse 15.97 ms; no pulse during a frame; two frames, both decoding with the right CRC-32, SEND to
    frame start under 1.1 ms; TP_IDL 300 ns after the last bit; a pulse while SEND is still held; SENT down within
    1 ms of SEND dropping; no underrun.
  - In cocotb on the Verilog, with exact edge times from an `Edge` trigger: every pulse 100 ns, the pair at zero
    between pulses, the spacing, the frame (on the 10 ns grid, against `zlib.crc32`), TP_IDL, and the count
    restarting at TP_IDL. At RTL it runs the real 16 ms; gate level cannot simulate 40 ms in reasonable time, so there
    the same program words load with prescale 3 (slots 64 times shorter). Pulse width, frame and TP_IDL do not depend
    on the prescale and are checked exactly as at RTL; the load checksum does not cover the prescale byte.
- **An independent receiving station** (`gl_test/tenbase_t.py`). Without an FPGA or silicon there is no real link
  partner, so the cocotb benches pass the recorded line to a model of one, written from the published test limits and
  sharing nothing with the transmitter or the benches' own decoders. Where the standard allows a range it takes the
  strictest end: link pulses accepted only 7 to 25 ms apart (link_test_min may be 2 to 7 ms, link_test_max 25 to
  150 ms), 10 of them before the link comes up (lc_max may be 2 to 10), the link lost after 50 ms of silence (50 to
  150 ms), and, like an auto-negotiating partner, no link from data alone, so frames sent early are dropped (UNH-IOL
  tests 14.3.1 to 14.3.4 and 14.3.6). Its receiver has no sample clock: it times the zero crossings (a crossing
  more than 3/4 bit after the last mid-bit one is the next mid-bit crossing), locks on the preamble, finds the
  delimiter, and checks the FCS by the CRC-32 residue, whole bytes, frame length, every crossing within +-5.5 ns of
  the half-bit grid (TI's tighter figure), the transmitter's 16 ms +-8 ms rule, and TP_IDL positive for at least
  250 ns from the last rising edge, then zero, never negative. The 250 ns is my reading of the standard's TP_IDL
  template (Figure 14-10), not a number either source states in text.
  - It checks itself first, on lines from its own encoder (11 cases): 10 pulses bring the link up and 9 do not;
    pulses 30 ms or 5 ms apart never do; 60 ms of silence drops it; a flipped bit, rising mid-bit edges 10 ns late
    (what a rising-edge-only output would do), TP_IDL turning negative (this chip's bug above), TP_IDL of 150 ns and
    a frame with extra bits are each rejected; pulses 30 ms apart break the transmitter rule.
  - On the Verilog (RTL): `ethernet_transmit`'s frame is accepted, worst zero crossing 0 ns off the grid (the bench
    samples every 1 ns), TP_IDL 430 ns (the eth_tx program holds 3 bit times before releasing the pins);
    `ethernet_link_pulses` (real 16 ms timing, the lenient count of 2) and `ethernet_link_strict_partner` (prescale 3,
    timers scaled to match, the strict count of 10: link up after the 10th pulse) each have the frame accepted, 0 ns
    off the grid, TP_IDL 350 ns from the last rising edge, no transmitter rule broken. The strict test needs 11 pulses
    and is skipped at gate level; the gate-level run checks the same program with the lenient count.
- `tdasm`: the `run` flag on `emit_tx`, the `tx_underrun` flag name, `examples/eth_tx.tds` and `examples/eth_link.tds`,
  which assemble to exactly `gl_test/eth_tx_vectors.json` and `gl_test/eth_link_vectors.json`.
- Slow-corner timing fix: the first 8x4 harden with the transmitter missed setup at the slow corner
  (`nom_slow_1p08V_125C`) by 0.195 ns, 4 endpoints, all from `q_n` (the falling-edge register) to `uo_out` through
  the debug mirror; `uio_out` passed with +0.26 ns. `q_n` launches on the falling edge, so it gets half a clock
  (10 ns) less TT's 4 ns output delay, and its XOR sat in front of the pin muxes. Every pin is now
  `base ^ (mask & q_n)`, with `base` and `mask` built from rising-edge logic only and the XOR the last gate before
  the pad. It is the same logic, and the full regression (48 suites, 62 of 62 mutations, cocotb 19 of 19, vectors,
  formal) passed on it before the re-harden.
- Harden at 8x4 (after the fix, 50 MHz, all three corners): Magic DRC 0, route DRC 0, LVS clean (circuits match
  uniquely), antenna 0, no max slew/cap violations, no setup or hold violations. Worst setup slack +0.525 ns slow,
  +2.413 typical, +3.515 fast; worst hold +0.582 slow, +0.248 typical, +0.061 fast. The worst setup path is now
  `q_n` to `uio_out[6]`, so the falling-edge half, not the clock recovery, sets the margin (it was +2.20 ns before
  Ethernet transmit). Utilization 43.9%, 26,161 standard cells (6,978 repair buffers), 2,578 flops, 6 macros,
  10.8 mW. TT precheck passes on the 8x4 template.
- Gate level: the cocotb bench on the hardened netlist (`tt_submission/tt_um_dual.v`, six SRAM macros on the
  vendor model) passes 18 of 18, with `ethernet_link_strict_partner` skipped as planned (`scripts/run_gl_test.sh
  gates`, about 71 minutes).
- Not covered: TX+/TX- need an off-chip line driver and transformer, as for receive, and nothing here has been
  connected to a real 10BASE-T partner; the receiving station above is a model, and it says nothing about amplitude,
  the pulse template's shape, the pads or the cable. A real partner needs an FPGA build of `src/tt_um_dual.v` or the
  silicon. I checked the FPGA route as far as it goes without a board: the shipped Verilog, with the six SRAMs
  swapped for block RAM (a clean swap, since the byte mask is tied to all ones), synthesizes with yosys and places
  and routes with nextpnr on the Tang Nano 20K's GW2AR-18 at 30% of the LUTs, 16% of the flip-flops and 6 of 46
  block RAMs, and meets 50 MHz on three seeds (`scripts/run_fpga_timing.sh`: 74.7, 74.8 and 76.0 MHz; an earlier
  build of the same Verilog from a scratch directory gave 62.1 to 75.9 MHz, so I'd only count on about 60 MHz). Those
  are nextpnr's open-source Gowin
  timing models, with arbitrary pins and no PLL yet (the board has a 27 MHz oscillator); if 50 MHz cannot be made
  exactly, 40 MHz with 4 clocks per bit still gives exact 10 Mbit/s. Auto-negotiation (fast link pulse bursts) is not
  sent; a 10BASE-T-only port does not need it, and a partner that auto-negotiates falls back to 10BASE-T on seeing
  normal link pulses (parallel detection).

## 20. Proofs, re-harden, host driver, FPGA demo, sigrok and the random trial (2026-12-10 to 12-15)

- **Shadow proof** (`formal/shadow/`, `scripts/run_formal_shadow.sh`): Shadow of a Drive program logs nothing, for every
  program, configuration and input. It found two holes, both fixed in the RTL. A Manchester frame drives the pins with no
  claim of its own, so a compare landing in the frame logged a false mismatch (Shadow of the Ethernet transmit program at
  settle 2 or 3): the engine now raises `shadow_hold` during a frame and the comparator restarts its settle count after
  it. And a compare already due could fire in the cycle the comparator was turned off: compares are now gated by the
  enable. `test_shadow` covers the Ethernet program at settle 2, 3, 4 and 10, and one mutation was added (63 in all).
- **Netlist against RTL** (`formal/eqy/`, `scripts/run_eqy.sh`): all 304 partitions proved, first on the Dec 5 harden and
  then on the one below (and later on the final layout, section 21). How the cuts are chosen is in `verification.md`.
- **Re-harden** after the Shadow fixes (8x4, 50 MHz): DRC, LVS and antenna clean, setup WNS +0.792 ns (slow), hold WNS
  +0.075 ns (fast), 26,405 standard cells, 44.0% utilization, 11.0 mW, TT precheck passes. Gate-level cocotb 18 of 18,
  and the host-driver test on its own.
- **Host driver** (`host/tdut_host.py`): MicroPython loader for the Tiny Tapeout demo board. Its pin sequence runs in
  cocotb at RTL and gate level; it has not run on a demo board.
- **FPGA self-test demo** (`fpga/demo_top.v`): bitstreams for three boards, each with a control that must fail. Both Tang
  Nano 20K files ran on Carl Karsten's board on 2026-12-14: PASS, and FAIL for the control. Details: `fpga/README.md`.
  The LEDs could not be read by eye over the webcam, so the result comes from the serial line. A clip of the PASS run
  (`docs/img/fpga_pass.mp4`), timed frame by frame later, has the status LED at 0.805 Hz, the rate the RTL sets for PASS.
  The fit check, rerun on the current RTL on 2026-12-24, gives 76.2, 78.6 and 80.7 MHz.
- **sigrok** (`scripts/run_sigrok.sh`): sigrok's decoders agree with the benches on seven protocols.
- **Random trial** (`docs/random_trial.md`): DALI, Modbus RTU and 1-Wire, drawn by drand from a list committed first. All
  three pass with no hardware change.

## 21. Moving to Tiny Tapeout's `ttihp27a` release (2026-12-27)

- **Why.** The submission form asks for the hosted `ttihp27a` precheck. CI was still on `tt-gds-action@ihp-cmos5l`, the
  branch the CMOS5L template used in October; Tiny Tapeout has since moved CMOS5L into its main tools. The two workflow
  files now match the current template, apart from the `gl_test` folder and `viewer` running only on `master`.
- **First run failed after 4 minutes:** `[STA-0103] -scene keyword required with multi-scene analysis`, in the first
  mid-flow timing report. LibreLane 3.1.0's `sta/corner.tcl` calls `report_power` without naming a corner, which fails
  when `PNR_CORNERS` lists more than one; 3.1.0.dev3 named it. 3.1.1 still has the bug.
- **Workaround:** `meta.substituting_steps` in `src/config.json` removes the four `OpenROAD.STAMidPNR` steps. They only
  write reports. Placement, clock tree and routing still use all three corners, and the final timing check still runs.
- **Result** ([run](https://github.com/JessicaTemplet/td-ut-protocol-emulator/actions/runs/52107537247)):
  DRC, LVS and antenna clean, no slew, cap or fanout violations, precheck passes, gate-level cocotb 19 of 19 (the strict
  link test skipped, as before). Same RTL, new tools:

  | | 2026-12-10 | 2026-12-27 |
  |---|---|---|
  | Worst setup slack (slow corner) | +0.792 ns | +0.138 ns |
  | Worst hold slack (fast corner) | +0.075 ns | +0.049 ns |
  | Max-fanout warnings | 4 | 0 |
  | Standard cells | 26,405 | 29,654 |
  | Utilization | 44.0% | 47.5% |
  | Power | 11.0 mW | 13.9 mW |

- **The margin is thinner.** The worst setup path still starts at `q_n`, the Manchester transmitter's falling-edge
  register, and now ends at `uo_out[7]`, the debug mirror of the pins. The XOR that the RTL puts last is no longer last
  on that path: synthesis moved logic behind it. The worst path ending at a `uio` pin has +0.552 ns.
- **The new default synthesis recipe stays.** LibreLane 3.1.0 also changed `SYNTH_STRATEGY`'s default from `AREA 0` to
  `DELAY 4`, and `src/config.json` never set it. To see whether that was what cost the margin, commit `946882c` (branch
  `ttihp27a-test`) pinned `AREA 0` again. It gave fewer cells (25,725) but missed setup at the slow corner by 1.429 ns
  (5 violations), and the
  [run](https://github.com/JessicaTemplet/td-ut-protocol-emulator/actions/runs/52124339920) failed. So the recipe is not
  what made the margin thinner, and the default is kept.
- **Netlist against RTL**, rerun on this layout: all 304 partitions proved, after two fixes to how the setup pairs
  registers. The new netlist has buffers after 277 registers, and the setup kept the buffer's net name instead of the
  register's, so the proof got stuck; `formal/eqy/tt_um_dual.eqy` now hides those names. Then 9 partitions failed, because
  the netlist flop called `_112` holds the RTL register `_2518`; it is now paired explicitly in `scripts/run_eqy.sh`, as
  `_108` already was. Each pairing is itself proved.

## 22. Practical notes

- Dune quirk: `lib/tt_core.ml` shares its name with the library, which suppresses automatic submodule aliasing, so
  sibling modules need explicit `module X = X` lines in `tt_core.ml`.
- CI and LibreLane read `src/tt_um_dual.v`; `scripts/run_main.sh` regenerates it in place (`bin/main.ml`).
- Repository reorganized (2026-10-24) so the root holds only what Tiny Tapeout and dune expect. The 25 one-line
  `run_<suite>_test.sh` wrappers were replaced by `scripts/run_test.sh <suite>` and a suite list in
  `scripts/run_regression.sh`; the remaining runners and the macro-abstract tools moved into `scripts/`; the Verilog
  generator moved from `src/` to `bin/`, so `src/` is exactly what LibreLane reads. The duplicate root copy of
  `tt_um_dual.v` is gone (the generator writes `src/tt_um_dual.v` directly, and the regression now fails if the
  committed copy is stale), and the two fallback tops are generated into `build/` instead of being committed.
  Script names in earlier Build log entries refer to their old root-level locations.
- `tt_tool.py --harden` wipes `runs/wokwi/` itself; stale or forked run directories break `--overwrite` resumes.
- PyYAML must be built against libyaml (`pip install --force-reinstall --no-binary pyyaml pyyaml`) or LibreLane
  fails with `module 'yaml' has no attribute 'CBaseLoader'`.
- Magic and KLayout run inside the LibreLane Docker image the flow uses; mount the project and run the tool directly
  for one-off checks. Precheck must be run from `tt/precheck/` (it resolves its deck files relative to the working
  directory) with an absolute `--gds` path so it can find `info.yaml`.
- When a fix produces a byte-for-byte identical failure, first check from the tool's own log whether the fix engaged
  at all before concluding the approach is wrong (the Magic abstract filename, `DPL_CELL_PADDING`, the die-area report).
- When a tool reports a requested value, read the step's own output instead (the die area from the DEF, not `config.json`).
