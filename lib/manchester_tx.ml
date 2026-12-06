open Hardcaml
open Signal

(* ============================================================
   Manchester transmit: the transmit pipe's bits, sent as a Manchester
   line on both clock edges (10BASE-T, 10 Mbit/s at 50 MHz).

   Why a unit, not a program: 10 Mbit Ethernet is 5 clocks a bit at
   50 MHz and every bit has a transition in its middle, 2.5 clocks in.
   No instruction loop is that fast, and no rising-edge register can put
   an edge 2.5 clocks in: on a 20 ns grid the mid-bit edge would land
   10 ns early or late before any other jitter, against +-11 ns in the
   UNH-IOL 10BASE-T tests (with the twisted-pair model) and +-5.5 ns in
   TI's 10BASE-Te guidance. So the line is built on a half-clock grid: each clock cycle
   carries two levels, `a` for its first half and `b` for its second,
   and a register on the falling edge puts `b` on the pin halfway
   through the cycle. A bit of P clocks is 2P half-cycles, so the
   mid-bit edge lands exactly P half-cycles in for any integer P, odd or
   even.

   The pair works as an XOR double-data-rate output: q_p (rising edge)
   takes a ^ q_n, q_n (falling edge) takes b ^ q_p, and the pin is
   q_p ^ q_n. Each register changes on its own edge only, so the XOR's
   inputs never change together and the output has no glitch; it is
   `a` from a rising edge to the next falling edge and `b` after.

   IEEE 802.3 Manchester: a bit's first half is its complement and its
   second half the bit itself (a 1 goes low to high mid-bit).

   One EMIT_TX run instruction sends a whole frame. The unit starts once
   the transmit FIFO has a byte, steps the transmit pipe once per bit,
   appends the CRC when the data runs out (if the profile has one), and
   finishes after the last CRC bit, with the line driven high (and its
   complement low) from the last bit boundary on: the start of 10BASE-T's
   TP_IDL. The program holds that for at least 2 bit times and releases
   the pins.
   A byte that is not there when a bit is due cannot be waited for: the
   frame stops there and the sticky `underrun` flag is set (µE1 must keep
   ahead, which at 8 bits per byte it does easily).

   `period` is the bit period in whole clocks (the profile's bytes 18,
   19, which clock recovery reads as the receive period). It needs to be
   at least 2. Cyclesim treats every register as rising edge, so the
   simulator sees `ddr` wrong; tests check `a` and `b`, and the real
   double-edge output is checked on the Verilog in cocotb.
   ============================================================ *)

module I = struct
  type 'a t = {
    clk         : 'a;
    rst_n       : 'a;
    go          : 'a; (* an EMIT_TX run instruction is current *)
    period      : 'a; [@bits 12]
    crc_en      : 'a;
    line        : 'a; (* the transmit pipe's next line bit *)
    more        : 'a;
    would_stall : 'a;
  } [@@deriving sexp_of, hardcaml]
end

module O = struct
  type 'a t = {
    step       : 'a;
    crc_append : 'a;
    active     : 'a;
    finished   : 'a; (* one cycle: the instruction may advance *)
    underrun   : 'a;
    a          : 'a; (* this cycle's first-half level *)
    b          : 'a; (* this cycle's second-half level *)
    b_next     : 'a; (* next cycle's: the level the pin keeps after a frame *)
    ddr        : 'a; (* the pin: a, then b (Verilog only) *)
    ddr_p      : 'a; (* ddr = ddr_p ^ ddr_n: the rising-edge register *)
    ddr_n      : 'a; (* and the falling-edge one (see tt_core.ml) *)
  } [@@deriving sexp_of, hardcaml]
end

let half_bits = 13

let create (i : Signal.t I.t) =
  let spec = Reg_spec.create ~clock:i.clk ~clear:((~:) i.rst_n) () in
  let spec_n = Reg_spec.override ~clock_edge:Edge.Falling spec in
  let active = wire 1 and fin = wire 1 and h = wire half_bits and d = wire 1 in
  let crc_phase = wire 1 and a_reg = wire 1 and b_reg = wire 1 in
  let p = uresize i.period half_bits in
  let level j bit = mux2 (j <: p) (~:bit) bit in

  let start = i.go &&: (~:active) &&: (~:fin) &&: (~:(i.would_stall)) in
  let h2 = h +:. 2 in
  let boundary = active &&: (h2 >=: sll p 1) in
  let next_bit = boundary &&: i.more &&: (~:(i.would_stall)) in
  let stop = boundary &&: (~:next_bit) in
  let underrun_now = boundary &&: i.more &&: i.would_stall in
  (* the cycle after a bit is taken, `more` says whether another follows;
     if not, the CRC (if any) is appended in time for the next boundary *)
  let crc_append = active &&: (h ==:. 0) &&: (~:(i.more)) &&: i.crc_en &&: (~:crc_phase) in
  let step = start |: next_bit in

  let active' = mux2 start vdd (mux2 stop gnd active) in
  let h' = mux2 step (zero half_bits) (mux2 active h2 h) in
  let d' = mux2 step i.line d in
  (* at the end of a frame the line goes high, on the last bit boundary
     (10BASE-T's end of frame, TP_IDL, starts with the line high), and
     stays there until the program changes it; idle, both halves hold *)
  let hold = (~:active') |: stop in
  let held = mux2 stop vdd b_reg in
  let a' = mux2 hold held (level h' d') -- "mtx_a_next" in
  let b' = mux2 hold held (level (h' +:. 1) d') in

  (* named so a Cyclesim bench can read the two half-cycle levels *)
  active <== (reg spec active' -- "mtx_active");
  fin <== reg spec stop;
  h <== reg spec h';
  d <== reg spec d';
  crc_phase <== reg_fb ~enable:(one 1) spec ~width:1 ~f:(fun cur ->
    mux2 start gnd (mux2 crc_append vdd cur));
  a_reg <== (reg spec a' -- "mtx_a");
  b_reg <== (reg spec b' -- "mtx_b");
  let underrun =
    reg_fb ~enable:(one 1) spec ~width:1 ~f:(fun cur -> mux2 start gnd (mux2 underrun_now vdd cur))
  in
  let q_n = wire 1 in
  let q_p = reg spec (a' ^: q_n) in
  q_n <== reg spec_n (b_reg ^: q_p);
  { O.step
  ; crc_append
  ; active
  ; finished = fin
  ; underrun
  ; a = a_reg
  ; b = b_reg
  ; b_next = b'
  ; ddr = q_p ^: q_n
  ; ddr_p = q_p
  ; ddr_n = q_n
  }
