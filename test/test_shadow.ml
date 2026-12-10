open Hardcaml
open Tt_core

(* Shadow mode (shadow.ml) on the dual-engine core.

   Two cores, A and B, share one wire per pin (a pull-up wire: high unless a
   core drives it). A runs a program in Drive; B runs a program in Shadow, so
   B drives nothing and checks the wire against its own claims. Cases:

   - Round trip: B runs A's exact program. Zero records, B never drives a
     pad, and both cores' pcs agree on every cycle (Shadow changes nothing
     about when an instruction runs).
   - Injection: B's program differs from A's in one EMIT. Exactly one
     mismatch record, with that EMIT's pc, the mismatching pin, the level the
     wire actually had, and a timestamp computed here independently (the
     cycle the EMIT ran + 1 + settle), then one episode-end record.
   - Storm: a claim that stays wrong across many compares gives one record,
     not one per compare.
   - Overflow: more records than the store holds, nothing read: 64 kept in
     the SRAM and 4 more pending in the staging FIFO, the rest dropped and
     counted, and the next record pushed carries the count.
   - Burst: records arriving faster than the store drains (one per 16
     cycles): the staging FIFO absorbs four, the rest are dropped and counted,
     and every record read is whole and in order.
   Records are read the way a host reads them: one byte at a time through
   trace_byte_sel (trace_store.ml keeps them in a 512x8 SRAM), then a pop.
   - µE1: the same, for µE1's EMIT_STATE pins.
   - Check mode (one core, still driving): contention is caught, and the
     settle boundary is exact (a level the core drives is seen by its own
     compare at settle = Dual.sync_latency, not one cycle earlier).
   - Manchester: Shadow of the 10BASE-T transmit program (the same program
     and profile as test_tt_um_dual_eth_tx.ml). A frame is one stalled
     instruction that drives its pins with no claim of its own, so the
     comparator holds while it runs (shadow.ml, "Hold"). Round trip logs
     nothing at every settle from sync_latency up, including the half-bit
     settles 2 and 3 at which a compare lands in the first cycles of the
     frame (before the hold, that logged a false mismatch); a wrong claim
     just before the frame is still caught, by the first compare after it. *)

module Sim = Cyclesim.With_interface (Dual.I) (Dual.O)

let settle = 4
let prescale = 0
let failures = ref 0

let check name ok =
  Printf.printf "  %-74s %s\n" name (if ok then "ok" else "FAIL");
  if not ok then incr failures

type core = {
  sim : (Bits.t ref Dual.I.t, Bits.t ref Dual.O.t) Cyclesim.t;
  i : Bits.t ref Dual.I.t;
  o : Bits.t ref Dual.O.t;
}

let b = Bits.of_int
let get r = Bits.to_int !r

let make ?(settle = settle) ?(profile = []) ~mode ~phys ~proto () =
  let sim = Sim.create Dual.create in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs sim in
  let c = { sim; i; o } in
  i.rst_n := Bits.gnd;
  i.pins_in := b ~width:8 0xFF;
  i.prescale := b ~width:8 prescale;
  Cyclesim.cycle sim;
  i.rst_n := Bits.vdd;
  let cfg k v =
    i.cfg_addr := b ~width:7 k;
    i.cfg_data := b ~width:8 v;
    i.cfg_we := Bits.vdd;
    Cyclesim.cycle sim
  in
  List.iteri cfg profile;
  cfg Profile_table.shadow_mode_index mode;
  cfg Profile_table.e0_settle_index (settle land 0xFF);
  cfg (Profile_table.e0_settle_index + 1) (settle lsr 8);
  cfg Profile_table.e1_settle_index (settle land 0xFF);
  cfg (Profile_table.e1_settle_index + 1) (settle lsr 8);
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
  c

(* what a core puts on the wire: µE1 wins a pin both drive, as in tt_core *)
let drive c =
  let p_oe = get c.o.protocol_pins_oe and p_out = get c.o.protocol_pins_out in
  let e_oe = get c.o.phys_pins_oe and e_out = get c.o.phys_pins_out in
  let oe = p_oe lor e_oe in
  let v = (p_oe land p_out) lor (lnot p_oe land e_out) in
  (oe, v)

let wire_of cores =
  List.fold_left
    (fun w c ->
      let oe, v = drive c in
      (w land lnot oe) lor (v land oe))
    0xFF cores

type record = { end_ : bool; pc : int; body : int; dropped : int; ts : int }

let decode (r : Int64.t) =
  let f hi lo = Int64.to_int (Int64.logand (Int64.shift_right_logical r lo) (Int64.pred (Int64.shift_left 1L (hi - lo + 1)))) in
  { end_ = f 63 63 = 1; pc = f 62 54; body = f 53 38; dropped = f 37 32; ts = f 31 0 }

(* Run cores in lockstep on a shared wire for n cycles after run rises.
   Records are popped as they appear (unless ~drain:false), so a test sees
   them all in order. Returns per-core records and per-cycle pcs. *)
(* A host-style reader per core: pick an engine with a complete record, set
   each byte select and wait [byte_wait] cycles for it (trace_store.ml: at
   most 4), then pop, and let the count settle before looking again. *)
let byte_wait = 4

type reader = {
  mutable engine : int; (* -1: idle *)
  mutable k : int;
  mutable wait : int;
  mutable acc : Int64.t;
}

let new_reader () = { engine = -1; k = 0; wait = 0; acc = 0L }

let step_reader rd c (r0, r1) =
  c.i.trace_pop0 := Bits.gnd;
  c.i.trace_pop1 := Bits.gnd;
  if rd.wait > 0 then rd.wait <- rd.wait - 1
  else if rd.engine < 0 then begin
    let e = if get c.o.trace0_count > 0 then 0 else if get c.o.trace1_count > 0 then 1 else -1 in
    if e >= 0 then begin
      rd.engine <- e; rd.k <- 0; rd.acc <- 0L;
      c.i.trace_byte_sel := b ~width:3 0;
      rd.wait <- byte_wait
    end
  end
  else begin
    let head = if rd.engine = 0 then c.o.trace0_head else c.o.trace1_head in
    rd.acc <- Int64.logor rd.acc (Int64.shift_left (Int64.of_int (get head)) (8 * rd.k));
    rd.k <- rd.k + 1;
    if rd.k < 8 then begin
      c.i.trace_byte_sel := b ~width:3 rd.k;
      rd.wait <- byte_wait
    end
    else begin
      let acc = if rd.engine = 0 then r0 else r1 in
      acc := decode rd.acc :: !acc;
      (if rd.engine = 0 then c.i.trace_pop0 else c.i.trace_pop1) := Bits.vdd;
      rd.engine <- -1;
      rd.wait <- 2
    end
  end

let stores_empty c =
  get c.o.trace0_count = 0 && get c.o.trace1_count = 0
  && get c.o.trace0_pending = 0 && get c.o.trace1_pending = 0

(* Records are read as they appear (unless ~drain:false); after the n cycles
   the cores keep running until every store is empty, so a test sees all of
   them in order. *)
let run ?(drain = true) ?(on_cycle = fun _ -> ()) ?(force = fun _ w -> w) cores n =
  let recs = List.map (fun _ -> (ref [], ref [])) cores in
  let pcs = List.map (fun _ -> ref []) cores in
  let readers = List.map (fun _ -> new_reader ()) cores in
  List.iter (fun c -> c.i.run := Bits.vdd; c.i.protocol_run := Bits.vdd) cores;
  let t = ref 0 in
  let busy () = List.exists2 (fun c rd -> rd.engine >= 0 || not (stores_empty c)) cores readers in
  while !t < n || (drain && busy () && !t < n + 20_000) do
    on_cycle !t;
    let w = force !t (wire_of cores) in
    List.iter2
      (fun (c, rd) (r, pcl) ->
        c.i.pins_in := b ~width:8 w;
        if !t < n then pcl := get c.o.phys_pc :: !pcl;
        if drain then step_reader rd c r)
      (List.combine cores readers) (List.combine recs pcs);
    List.iter (fun c -> Cyclesim.cycle c.sim) cores;
    incr t
  done;
  ( List.map (fun (r0, r1) -> (List.rev !r0, List.rev !r1)) recs,
    List.map (fun p -> Array.of_list (List.rev !p)) pcs )

(* the cycle (counted from run's rise) on which instruction k ran: pc = k and
   the next cycle's pc moved on *)
let ran_at pcs k =
  let r = ref (-1) in
  Array.iteri (fun t p -> if !r < 0 && p = k && t + 1 < Array.length pcs && pcs.(t + 1) <> k then r := t) pcs;
  !r

let gap = 12 (* timer ticks between claims: well over settle *)

let halt = Engine.wait_edge ~pin:7 ~falling:true ~payload:0
let proto_halt = [ Protocol_engine.fifo_pop_instr ]

(* a UART-ish byte on pin 0 with an SPI-ish clock and data pair on pins 1, 2 *)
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
  let body = List.mapi (fun k w -> if k = flip then w lxor (1 lsl 10) else w) body in
  body @ [ halt ]

let n_cycles = 400

let () =
  Printf.printf "=== Shadow mode: Drive vs Shadow on a shared wire ===\n";
  (* -- round trip -- *)
  let a = make ~mode:0 ~phys:(program ()) ~proto:proto_halt () in
  let bsh = make ~mode:Profile_table.mode_e0_shadow ~phys:(program ()) ~proto:proto_halt () in
  let max_oe = ref 0 in
  let recs, pcs =
    run ~on_cycle:(fun _ -> max_oe := !max_oe lor get bsh.o.phys_pins_oe) [ a; bsh ] n_cycles
  in
  let pa = List.nth pcs 0 and pb = List.nth pcs 1 in
  check "round trip: B (Shadow) logs nothing" (fst (List.nth recs 1) = []);
  check "round trip: B never drives a pad" (!max_oe = 0);
  check "round trip: A and B pcs agree on every cycle" (pa = pb);
  check "round trip: both programs reached their halt" (pa.(n_cycles - 1) = List.length (program ()) - 1);

  (* -- injection: B's EMIT at index k claims the wrong level on pin 0 -- *)
  let k = 4 * 3 in
  let a = make ~mode:0 ~phys:(program ()) ~proto:proto_halt () in
  let bsh = make ~mode:Profile_table.mode_e0_shadow ~phys:(program ~flip:k ()) ~proto:proto_halt () in
  let recs, pcs = run [ a; bsh ] n_cycles in
  let r = fst (List.nth recs 1) in
  let pb = List.nth pcs 1 in
  check "injection: two records (mismatch, episode end)" (List.length r = 2);
  (match r with
   | [ m; e ] ->
     let mask = m.body lsr 8 and actual = m.body land 0xFF in
     let a_level = (List.nth [ 0; 1; 0; 1; 1; 0; 0; 1; 0; 1 ] 3) in
     (* a record names the claim that started the countdown: the last of
        the burst (pin 0, then pins 2 and 1), here k + 2 *)
     check "injection: mismatch record, pc of the burst's last claim (k + 2)" ((not m.end_) && m.pc = k + 2);
     check "injection: mask = pin 0 only" (mask = 1);
     check "injection: actual pin 0 = what A drove" (actual land 1 = a_level);
     let expect_ts = ran_at pb (k + 2) + 1 + settle in
     Printf.printf "    timestamp %d, computed %d\n" m.ts expect_ts;
     check "injection: timestamp = cycle the EMIT ran + 1 + settle" (m.ts = expect_ts);
     check "injection: episode end at the next burst's compare, nothing suppressed"
       (e.end_ && e.pc = k + 6 && e.body = 0 && e.ts > m.ts);
     check "injection: nothing dropped" (m.dropped = 0 && e.dropped = 0)
   | _ -> ());

  (* -- storm: B claims pin 3 high once; A never drives it, so the pull-up
        agrees ... so A drives pin 3 low first; every later compare (one per
        claim, 30 of them) still sees it wrong -- *)
  let with_pin3 l p = (Engine.emit_state ~pin:3 ~level:l) :: p in
  let a = make ~mode:0 ~phys:(with_pin3 false (program ())) ~proto:proto_halt () in
  let bsh =
    make ~mode:Profile_table.mode_e0_shadow ~phys:(with_pin3 true (program ())) ~proto:proto_halt ()
  in
  let recs, _ = run [ a; bsh ] n_cycles in
  let r = fst (List.nth recs 1) in
  check "storm: one record for a claim wrong across every compare" (List.length r = 1);
  (match r with
   | [ m ] -> check "storm: it is the opening mismatch, first burst (pc 3), pin 3" ((not m.end_) && m.pc = 3 && m.body lsr 8 = 8)
   | _ -> ());

  (* -- overflow: alternate wrong and right claims on pin 0, 40 episodes =
        80 records, one every 32 cycles (slower than the drain, so only
        capacity drops them), nothing read until the end -- *)
  let alt ?(gap = 30) ~claims flipped =
    List.concat
      (List.init claims (fun k ->
         let l = k land 1 = 1 in
         [ Engine.emit_state ~pin:0 ~level:(if flipped && k land 1 = 0 then not l else l);
           Engine.wait_edge ~pin:0 ~falling:false ~payload:gap ]))
    @ [ halt;
        Engine.emit_state ~pin:0 ~level:(not flipped); Engine.wait_edge ~pin:0 ~falling:false ~payload:gap;
        Engine.emit_state ~pin:0 ~level:true; Engine.wait_edge ~pin:0 ~falling:false ~payload:gap;
        Engine.wait_edge ~pin:6 ~falling:true ~payload:0 ]
  in
  let a = make ~mode:0 ~phys:(alt ~claims:80 false) ~proto:proto_halt () in
  let bsh = make ~mode:Profile_table.mode_e0_shadow ~phys:(alt ~claims:80 true) ~proto:proto_halt () in
  let _ = run ~drain:false [ a; bsh ] 3000 in
  Printf.printf "    store: %d records, pending %d\n" (get bsh.o.trace0_count) (get bsh.o.trace0_pending);
  check "overflow: the SRAM holds 64, and 4 more are pending in the staging FIFO"
    (get bsh.o.trace0_count = 64 && get bsh.o.trace0_pending = 1);
  (* read the oldest by hand: 8 byte selects, nothing popped *)
  let peek c =
    let acc = ref 0L in
    for k = 0 to 7 do
      c.i.trace_byte_sel := b ~width:3 k;
      for _ = 1 to byte_wait do Cyclesim.cycle c.sim done;
      acc := Int64.logor !acc (Int64.shift_left (Int64.of_int (get c.o.trace0_head)) (8 * k))
    done;
    decode !acc
  in
  let first = peek bsh in
  check "overflow: the oldest is the first mismatch, nothing dropped before it" ((not first.end_) && first.dropped = 0);
  (* pop four: the staging FIFO drains into the freed slots *)
  for _ = 1 to 4 do
    bsh.i.trace_pop0 := Bits.vdd;
    Cyclesim.cycle bsh.sim;
    bsh.i.trace_pop0 := Bits.gnd;
    for _ = 1 to 20 do Cyclesim.cycle bsh.sim done
  done;
  for _ = 1 to 100 do Cyclesim.cycle bsh.sim done;
  check "overflow: after 4 pops the 4 pending records moved in (64 held, none pending)"
    (get bsh.o.trace0_count = 64 && get bsh.o.trace0_pending = 0);
  (* release both cores past their halt (pin 7 low): one more episode *)
  let recs, _ = run ~force:(fun t w -> if t >= 2 then w land lnot 0x80 else w) [ a; bsh ] 200 in
  let r = fst (List.nth recs 1) in
  Printf.printf "    then read: %d records\n" (List.length r);
  check "overflow: then 64 old records and the new episode's two" (List.length r = 66);
  check "overflow: all in order (timestamps rise)"
    (let rec up = function x :: (y :: _ as tl) -> x.ts < y.ts && up tl | _ -> true in up r);
  (match List.nth_opt r 64 with
   | Some m ->
     Printf.printf "    dropped carried by the next record: %d\n" m.dropped;
     check "overflow: the first record after the drops carries their count (80 - 68 = 12)" ((not m.end_) && m.dropped = 12)
   | None -> ());
  (* 66 records went through, so the pointers have wrapped and the slot the
     read pointer names holds an old record: an empty store must still read 0 *)
  let e = peek bsh in
  check "overflow: emptied after the wrap, the store reads 0 (not the old record in that slot)"
    (get bsh.o.trace0_count = 0 && e.ts = 0 && e.pc = 0 && e.body = 0 && not e.end_);
  (* a pop on an empty store is ignored *)
  bsh.i.trace_pop0 := Bits.vdd;
  Cyclesim.cycle bsh.sim;
  bsh.i.trace_pop0 := Bits.gnd;
  for _ = 1 to 4 do Cyclesim.cycle bsh.sim done;
  check "overflow: a pop on an empty store leaves it empty" (get bsh.o.trace0_count = 0);

  (* -- burst: a record every 8 cycles, twice the drain rate, 20 of them -- *)
  let a = make ~mode:0 ~phys:(alt ~gap:6 ~claims:20 false) ~proto:proto_halt () in
  let bsh = make ~mode:Profile_table.mode_e0_shadow ~phys:(alt ~gap:6 ~claims:20 true) ~proto:proto_halt () in
  let recs, _ = run [ a; bsh ] 400 in
  let r = fst (List.nth recs 1) in
  let dropped = List.fold_left (fun n x -> n + x.dropped) 0 r in
  Printf.printf "    burst: %d records read, %d dropped (carried in the records)\n" (List.length r) dropped;
  check "burst: some dropped, and read + counted drops account for all 20 (a drop after the last record has no record to carry it)"
    (dropped > 0 && List.length r + dropped >= 19 && List.length r + dropped <= 20);
  check "burst: every record read is whole and in order (timestamps rise, first is a mismatch)"
    (let rec ok = function
       | x :: (y :: _ as tl) -> x.ts < y.ts && x.pc < 64 && ok tl
       | _ -> true
     in
     ok r && r <> [] && not (List.hd r).end_);

  (* -- µE1: same mechanism on µE1's EMIT_STATE pins (pins 4, 5) -- *)
  let p_prog flip =
    Protocol_engine.
      [ emit_state ~pin:4 ~level:true; emit_state ~pin:5 ~level:(not flip); emit_state ~pin:4 ~level:false ]
    @ proto_halt
  in
  let a = make ~mode:0 ~phys:[ halt ] ~proto:(p_prog false) () in
  let bsh = make ~mode:Profile_table.mode_e1_shadow ~phys:[ halt ] ~proto:(p_prog false) () in
  let recs, _ = run [ a; bsh ] 60 in
  check "uE1 round trip: nothing logged" (snd (List.nth recs 1) = []);
  let a = make ~mode:0 ~phys:[ halt ] ~proto:(p_prog false) () in
  let bsh = make ~mode:Profile_table.mode_e1_shadow ~phys:[ halt ] ~proto:(p_prog true) () in
  let recs, _ = run [ a; bsh ] 60 in
  (match snd (List.nth recs 1) with
   | [ m ] ->
     check "uE1 injection: one record, pin 5, pc of the last claim (one compare after it)"
       ((not m.end_) && m.body lsr 8 = 0x20 && m.pc = 2)
   | l -> check (Printf.sprintf "uE1 injection: one record (got %d)" (List.length l)) false);

  (* -- one core: µE1 drives pin 4, µE0 shadows it (the on-chip check that
        test_tt_um_dual_shadow runs through the real pins) -- *)
  let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n in
  let p0 =
    (* a timed wait cannot be a program's first instruction (the timer arms
       on the advance into it), so a no-op release comes first *)
    [ Engine.release_pin ~pin:7; wait 30; Engine.emit_state ~pin:4 ~level:true; wait 20; Engine.emit_state ~pin:4 ~level:false;
      wait 20; Engine.emit_state ~pin:4 ~level:true; wait 20; Engine.wait_edge ~pin:6 ~falling:true ~payload:0 ]
  in
  let c =
    make ~mode:Profile_table.mode_e0_shadow ~phys:p0
      ~proto:Protocol_engine.[ emit_state ~pin:4 ~level:true; fifo_pop_instr ] ()
  in
  let recs, _ = run [ c ] 400 in
  let r = fst (List.hd recs) in
  check "one core, uE1 drives, uE0 shadows: mismatch (pc 4) then episode end (pc 6)"
    (match r with [ m; e ] -> (not m.end_) && m.pc = 4 && e.end_ && e.pc = 6 | _ -> false);

  (* -- check mode: one core, driving, compares its own pins -- *)
  let prog = [ Engine.emit_state ~pin:0 ~level:true; Engine.wait_edge ~pin:0 ~falling:false ~payload:gap;
               Engine.emit_state ~pin:0 ~level:false; Engine.wait_edge ~pin:0 ~falling:false ~payload:gap;
               halt ] in
  let c = make ~mode:Profile_table.mode_e0_check ~phys:prog ~proto:proto_halt () in
  let recs, _ = run [ c ] 100 in
  check "check mode: a pad that follows the drive logs nothing" (fst (List.hd recs) = []);
  check "check mode: and the core still drives it" (get c.o.phys_pins_oe land 1 = 1);
  let c = make ~mode:Profile_table.mode_e0_check ~phys:prog ~proto:proto_halt () in
  let recs, _ = run ~force:(fun _ w -> w land lnot 1) [ c ] 100 in
  (match fst (List.hd recs) with
   | m :: _ -> check "check mode: a pad held low against a high drive is caught (pc 0)" ((not m.end_) && m.pc = 0)
   | [] -> check "check mode: contention caught" false);
  (* settle boundary: the core's own level change reaches its compare
     Dual.sync_latency cycles after the claim (the pad follows at once here) *)
  let at s = make ~settle:s ~mode:Profile_table.mode_e0_check ~phys:prog ~proto:proto_halt () in
  let c = at Dual.sync_latency in
  let recs, _ = run [ c ] 100 in
  check "settle = sync_latency: the core sees its own new level" (fst (List.hd recs) = []);
  let c = at (Dual.sync_latency - 1) in
  let recs, _ = run [ c ] 100 in
  (match fst (List.hd recs) with
   | m :: _ -> check "settle = sync_latency - 1: it still sees the old one (pc 2)" ((not m.end_) && m.pc = 2)
   | [] -> check "settle = sync_latency - 1: stale level seen" false);
  (* -- Manchester: Shadow of the Ethernet transmit program -- *)
  let p = 5 in
  let eth_profile =
    [ 0xD8; 0; 0x8F; 0x20; 0x83; 0xFF; 0xFF; 0xE3; 0x20; 0xB8; 0xED; 0xFF; 0xFF; 0xBB; 0xDE; 0; 0; 0; p; 0; 0; 0; 0; 0 ]
  in
  let eth_phys first =
    Engine.
      [ first
      ; pipe_ctrl_ext ~tx_reset:true ()
      ; emit_tx_run ~differential:true ~pin:0 ()
      ; branch_flag ~flag:flag_tx_underrun ~branch_if_set:false ~target:5
      ; emit_state ~pin:4 ~level:true
      ; wait_edge ~pin:7 ~falling:true ~payload:(3 * p)
      ; release_pin ~pin:0
      ; release_pin ~pin:1
      ; emit_state ~pin:3 ~level:true
      ; wait_edge ~pin:7 ~falling:true ~payload:0
      ]
  in
  let frame = List.init 7 (fun _ -> 0x55) @ [ 0xD5 ] @ List.init 60 (fun k -> (k * 37) land 0xFF) in
  let eth_proto =
    List.mapi (fun k v -> Protocol_engine.tx_push ~last:(k = List.length frame - 1) v) frame @ proto_halt
  in
  let eth_cycles = 4000 in
  let eth_pair ~settle ~b_first =
    let mk mode first = make ~settle ~profile:eth_profile ~mode ~phys:(eth_phys first) ~proto:eth_proto () in
    let a = mk 0 (Engine.release_pin ~pin:6) in
    let bsh = mk Profile_table.mode_e0_shadow b_first in
    let edges = ref 0 and last = ref 1 in
    let recs, pcs =
      run
        ~on_cycle:(fun _ ->
          let w = wire_of [ a ] land 1 in
          if w <> !last then incr edges;
          last := w)
        [ a; bsh ] eth_cycles
    in
    (fst (List.nth recs 1), List.nth pcs 0, List.nth pcs 1, !edges)
  in
  List.iter
    (fun settle ->
      let r, pa, pb, edges = eth_pair ~settle ~b_first:(Engine.release_pin ~pin:6) in
      check (Printf.sprintf "Manchester round trip, settle %d: nothing logged, pcs agree" settle) (r = [] && pa = pb);
      if settle = 2 then
        check "Manchester round trip: the frame went out and the program halted"
          (edges > 200 && pa.(eth_cycles - 1) = List.length (eth_phys (Engine.release_pin ~pin:6)) - 1))
    [ 2; 3; 4; 10 ];
  (* B claims pin 6 low where A releases it (the pull-up holds it high), two
     instructions before the frame starts: the compare that claim scheduled
     lands in the frame, so it is held, and the first compare after the frame
     reports it *)
  let r, pa, _, _ = eth_pair ~settle:2 ~b_first:(Engine.emit_state ~pin:6 ~level:false) in
  let frame_end = ran_at pa 2 in
  (match r with
   | m :: _ ->
     check "Manchester injection: caught after the frame, pin 6, actual high"
       ((not m.end_) && m.body lsr 8 = 0x40 && m.body land 0x40 <> 0 && m.ts > frame_end)
   | [] -> check "Manchester injection: a wrong claim before the frame is caught" false);
  Printf.printf "RESULT: %s\n" (if !failures = 0 then "PASS" else "FAIL");
  if !failures > 0 then exit 1
