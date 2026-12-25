open Hardcaml
open Tt_core

(* Data for docs/img/shadow_catch.svg (plotted by scripts/plot_shadow.py).

   The injection case of test_shadow.ml, recorded cycle by cycle: core A runs
   a program in Drive, core B runs the same program in Shadow except that one
   EMIT claims the wrong level on pin 0. Prints CSV on stdout: per cycle the
   wire, B's claimed levels, B's claim strobe and pc; then one line per trace
   record B logged. *)

module Sim = Cyclesim.With_interface (Dual.I) (Dual.O)

let settle = 4
let b = Bits.of_int
let get r = Bits.to_int !r

type core = {
  sim : (Bits.t ref Dual.I.t, Bits.t ref Dual.O.t) Cyclesim.t;
  i : Bits.t ref Dual.I.t;
  o : Bits.t ref Dual.O.t;
}

let make ~mode ~phys ~proto =
  let sim = Sim.create Dual.create in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs sim in
  i.rst_n := Bits.gnd;
  i.pins_in := b ~width:8 0xFF;
  i.prescale := b ~width:8 0;
  Cyclesim.cycle sim;
  i.rst_n := Bits.vdd;
  let cfg k v =
    i.cfg_addr := b ~width:7 k;
    i.cfg_data := b ~width:8 v;
    i.cfg_we := Bits.vdd;
    Cyclesim.cycle sim
  in
  cfg Profile_table.shadow_mode_index mode;
  cfg Profile_table.e0_settle_index settle;
  cfg (Profile_table.e0_settle_index + 1) 0;
  cfg Profile_table.e1_settle_index settle;
  cfg (Profile_table.e1_settle_index + 1) 0;
  i.cfg_we := Bits.gnd;
  let load we addr data prog =
    List.iteri
      (fun k w ->
        addr := b ~width:9 k;
        data := b ~width:16 w;
        we := Bits.vdd;
        Cyclesim.cycle sim)
      prog;
    we := Bits.gnd
  in
  load i.phys_write_enable i.phys_write_addr i.phys_write_data phys;
  load i.protocol_write_enable i.protocol_write_addr i.protocol_write_data proto;
  { sim; i; o }

let drive c =
  let p_oe = get c.o.protocol_pins_oe and p_out = get c.o.protocol_pins_out in
  let e_oe = get c.o.phys_pins_oe and e_out = get c.o.phys_pins_out in
  ((p_oe lor e_oe), (p_oe land p_out) lor (lnot p_oe land e_out))

let wire_of cores =
  List.fold_left (fun w c -> let oe, v = drive c in (w land lnot oe) lor (v land oe)) 0xFF cores

let gap = 12
let halt = Engine.wait_edge ~pin:7 ~falling:true ~payload:0

(* test_shadow.ml's program: a UART-ish line on pin 0, a clock and data pair on
   pins 1 and 2 *)
let program ?(flip = -1) () =
  let levels = [ 0; 1; 0; 1; 1; 0; 0; 1; 0; 1 ] in
  let body =
    List.concat
      (List.mapi
         (fun k l ->
           [ Engine.emit_state ~pin:0 ~level:(l = 1);
             Engine.emit_state ~pin:2 ~level:(k land 1 = 0);
             Engine.emit_state ~pin:1 ~level:(k land 1 = 1);
             Engine.wait_edge ~pin:0 ~falling:false ~payload:gap ])
         levels)
  in
  List.mapi (fun k w -> if k = flip then w lxor (1 lsl 10) else w) body @ [ halt ]

let () =
  let proto = [ Protocol_engine.fifo_pop_instr ] in
  let a = make ~mode:0 ~phys:(program ()) ~proto in
  let s = make ~mode:Profile_table.mode_e0_shadow ~phys:(program ~flip:12 ()) ~proto in
  List.iter (fun c -> c.i.run := Bits.vdd; c.i.protocol_run := Bits.vdd) [ a; s ];
  print_endline "t,wire,claim,claim_strobe,pc,count";
  for t = 0 to 399 do
    let w = wire_of [ a; s ] in
    List.iter (fun c -> c.i.pins_in := b ~width:8 w) [ a; s ];
    Printf.printf "%d,%d,%d,%d,%d,%d\n" t w (get s.o.phys_pins_out) (get s.o.e0_claim)
      (get s.o.phys_pc) (get s.o.trace0_count + get s.o.trace0_pending);
    Cyclesim.cycle a.sim;
    Cyclesim.cycle s.sim
  done;
  (* read the records back as a host would *)
  let rec read acc =
    if get s.o.trace0_count = 0 && get s.o.trace0_pending = 0 then List.rev acc
    else if get s.o.trace0_count = 0 then (Cyclesim.cycle s.sim; read acc)
    else begin
      let r = ref 0L in
      for k = 0 to 7 do
        s.i.trace_byte_sel := b ~width:3 k;
        for _ = 1 to 4 do Cyclesim.cycle s.sim done;
        r := Int64.logor !r (Int64.shift_left (Int64.of_int (get s.o.trace0_head)) (8 * k))
      done;
      s.i.trace_pop0 := Bits.vdd;
      Cyclesim.cycle s.sim;
      s.i.trace_pop0 := Bits.gnd;
      Cyclesim.cycle s.sim;
      Cyclesim.cycle s.sim;
      read (!r :: acc)
    end
  in
  List.iter
    (fun r ->
      let f hi lo = Int64.to_int (Int64.logand (Int64.shift_right_logical r lo) (Int64.pred (Int64.shift_left 1L (hi - lo + 1)))) in
      Printf.printf "record,%d,%d,%d,%d,%d\n" (f 63 63) (f 62 54) (f 53 46) (f 45 38) (f 31 0))
    (read [])
