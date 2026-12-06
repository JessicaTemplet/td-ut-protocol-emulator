open Hardcaml
open Signal

(* ============================================================
   Per-pin digital glitch filter, two stages.

   1. Stability: a pin's filtered level only changes after the raw level
      has differed from it for `n` CONSECUTIVE samples; a shorter
      excursion is discarded and the counter restarts. So a pulse of
      width < n clocks is invisible to everything downstream (edge
      detection, bit sampling, CAPTURE), and a real transition is delayed
      by n clocks.

   2. Interval validation (`min_gap`, 0 = off): after the filtered level
      changes, it cannot change again until `min_gap` clocks have passed.
      A raw change that arrives sooner is held, not taken: if the line has
      gone back by the time the gap is up, the change never happened; if
      it is still there, it is taken then. This is what removes ringing
      and reflections right after a real edge, which can be wider than any
      `n` a protocol can afford (a stability filter delays EVERY edge by
      n; the interval check costs nothing on an edge that comes on time).
      A program sets `min_gap` below its shortest legal edge-to-edge time
      (a half bit for most protocols).

   n = 0 and min_gap = 0 is a pure combinational bypass (zero latency,
   zero behaviour change), so the filter is invisible to every program
   that does not configure it. While `run` is low the filter just follows
   the raw pin, so there is no false edge when the core starts.
   ============================================================ *)
module I = struct
  type 'a t = {
    clk     : 'a;
    rst_n   : 'a;
    run     : 'a;
    pins_in : 'a; [@bits 8]
    n       : 'a; [@bits 4]
    min_gap : 'a; [@bits 8]
  } [@@deriving sexp_of, hardcaml]
end

module O = struct
  type 'a t = { pins_out : 'a; [@bits 8] } [@@deriving sexp_of, hardcaml]
end

let create (i : Signal.t I.t) =
  let spec = Reg_spec.create ~clock:i.clk ~clear:((~:) i.rst_n) () in
  let bypass = (i.n ==:. 0) &&: (i.min_gap ==:. 0) in
  let pin k =
    let raw = select i.pins_in k k in
    let filt = wire 1 in
    let cnt = wire 4 in
    let gap = wire 8 in
    let differs = raw ^: filt in
    (* saturating, so a change held by the interval check keeps its count *)
    let cnt_inc = mux2 (cnt ==:. 15) cnt (cnt +:. 1) in
    let gap_ok = gap >=: i.min_gap in
    let accept = differs &&: (cnt_inc >=: i.n) &&: gap_ok in
    filt
    <== reg_fb ~enable:(one 1) spec ~width:1 ~f:(fun cur ->
          mux2 (~:(i.run)) raw (mux2 accept raw cur));
    cnt
    <== reg_fb ~enable:(one 1) spec ~width:4 ~f:(fun cur ->
          ignore cur;
          mux2 ((~:(i.run)) |: (~:differs) |: accept) (zero 4) cnt_inc);
    (* clocks the filtered level has held, saturating at 255: 1 in the
       first cycle after a change, so a level always holds at least
       `min_gap` clocks. A level taken while `run` is low counts as old. *)
    gap
    <== reg_fb ~enable:(one 1) spec ~width:8 ~f:(fun cur ->
          mux2 (~:(i.run)) (ones 8)
            (mux2 accept (of_int ~width:8 1) (mux2 (cur ==:. 255) cur (cur +:. 1))));
    mux2 bypass raw filt
  in
  { O.pins_out = concat_msb (List.init 8 (fun k -> pin (7 - k))) }
