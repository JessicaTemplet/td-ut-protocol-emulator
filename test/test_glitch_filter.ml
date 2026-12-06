open Hardcaml
open Tt_core

(* Standalone proof of glitch_filter.ml.
   - n=0 is an exact combinational bypass (every existing program).
   - With n=3: a pulse shorter than 3 clocks never appears; a pulse of
     3 or more passes, delayed; a real level passes after exactly n
     clocks; a glitch interrupting an accepted change restarts the count.
   - While run=0 the filter follows the raw pin (no startup false edge). *)

module Sim = Cyclesim.With_interface (Glitch_filter.I) (Glitch_filter.O)

let failures = ref 0
let check name ok =
  Printf.printf "  %-70s %s\n" name (if ok then "ok" else "FAIL");
  if not ok then incr failures

let new_sim ~n ~run =
  let sim = Sim.create Glitch_filter.create in
  let i = Cyclesim.inputs sim in
  let o = Cyclesim.outputs sim in
  let cycle () = Cyclesim.cycle sim in
  i.rst_n := Bits.gnd;
  i.run := Bits.gnd;
  i.pins_in := Bits.of_int ~width:8 0;
  i.n := Bits.of_int ~width:4 n;
  cycle (); cycle ();
  i.rst_n := Bits.vdd;
  cycle ();
  if run then i.run := Bits.vdd;
  (i, o, cycle)

(* drive pin 0 through [levels] (one per clock), return filtered pin 0 after each clock *)
let trace ~n levels =
  let i, o, cycle = new_sim ~n ~run:true in
  List.map
    (fun l ->
      i.pins_in := Bits.of_int ~width:8 l;
      cycle ();
      Bits.to_int !(o.pins_out) land 1)
    levels

let trace_g ~n ~gap levels =
  let i, o, cycle = new_sim ~n ~run:true in
  i.min_gap := Bits.of_int ~width:8 gap;
  List.map
    (fun l ->
      i.pins_in := Bits.of_int ~width:8 l;
      cycle ();
      Bits.to_int !(o.pins_out) land 1)
    levels

(* all 8 pins, outputs read before the edge (the bypass is combinational) *)
let trace_all ~n ~gap lines =
  let sim = Sim.create Glitch_filter.create in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs ~clock_edge:Before sim in
  i.rst_n := Bits.gnd; i.run := Bits.gnd;
  i.pins_in := Bits.of_int ~width:8 0;
  i.n := Bits.of_int ~width:4 n; i.min_gap := Bits.of_int ~width:8 gap;
  Cyclesim.cycle sim; Cyclesim.cycle sim;
  i.rst_n := Bits.vdd; Cyclesim.cycle sim;
  i.run := Bits.vdd;
  List.map
    (fun v ->
      i.pins_in := Bits.of_int ~width:8 v;
      Cyclesim.cycle sim;
      let before = Bits.to_int !(o.pins_out) in
      before)
    lines

let () =
  Printf.printf "=== glitch_filter ===\n";
  (* bypass: combinational, identical to raw with no latency (read the
     outputs as they are BEFORE the clock edge, for the current inputs) *)
  let same = ref true in
  let sim = Sim.create Glitch_filter.create in
  let si = Cyclesim.inputs sim and so = Cyclesim.outputs ~clock_edge:Before sim in
  si.rst_n := Bits.vdd; si.run := Bits.vdd; si.n := Bits.of_int ~width:4 0;
  List.iter
    (fun v ->
      si.pins_in := Bits.of_int ~width:8 v;
      Cyclesim.cycle sim;
      if Bits.to_int !(so.pins_out) <> v then same := false)
    [ 0x00; 0xFF; 0xA5; 0x5A; 0x01; 0x80; 0x00 ];
  check "n=0: output equals input in the same cycle (pure bypass)" !same;

  let t = trace ~n:3 [ 0; 0; 0; 1; 0; 0; 0; 0 ] in
  check "n=3: a 1-clock pulse is invisible" (List.for_all (( = ) 0) t);
  let t = trace ~n:3 [ 0; 0; 1; 1; 0; 0; 0; 0 ] in
  check "n=3: a 2-clock pulse is invisible" (List.for_all (( = ) 0) t);
  let t = trace ~n:3 [ 0; 0; 1; 1; 1; 0; 0; 0; 0; 0 ] in
  check "n=3: a 3-clock pulse passes (delayed)" (List.exists (( = ) 1) t);
  let t = trace ~n:3 (List.init 4 (fun _ -> 0) @ List.init 8 (fun _ -> 1)) in
  (* the raw pin first reads 1 at clock 4; the filtered level flips on the
     clock edge that takes in the 3rd consecutive 1 (clock 6), so it reads 1
     from clock index 6 *)
  let first_one = List.length (List.filter (( = ) 0) t) in
  check "n=3: a real change is accepted on the 3rd consecutive sample" (first_one = 4 + 2);
  (* 1 1 0 1 1 1: the 0 restarts the count, so the 3rd consecutive 1 is at clock 9 *)
  let t = trace ~n:3 (List.init 4 (fun _ -> 0) @ [ 1; 1; 0; 1; 1; 1; 1; 1; 1 ]) in
  let first_one = List.length (List.filter (( = ) 0) t) in
  check "n=3: a glitch mid-change restarts the count" (first_one = 4 + 2 + 1 + 2);
  (* before run the filter follows the raw pin, so starting with pin high is not an edge *)
  let sim = Sim.create Glitch_filter.create in
  let si = Cyclesim.inputs sim and so = Cyclesim.outputs sim in
  si.rst_n := Bits.gnd; si.run := Bits.gnd; si.n := Bits.of_int ~width:4 3;
  si.pins_in := Bits.of_int ~width:8 0xFF;
  Cyclesim.cycle sim; Cyclesim.cycle sim;
  si.rst_n := Bits.vdd;
  Cyclesim.cycle sim; Cyclesim.cycle sim;
  check "run=0: follows the raw pin (no false edge at start)" (Bits.to_int !(so.pins_out) = 0xFF);
  si.run := Bits.vdd;
  Cyclesim.cycle sim; Cyclesim.cycle sim;
  check "and stays put once running" (Bits.to_int !(so.pins_out) = 0xFF);
  (* ---- stage 2: interval validation ---- *)
  let ones k = List.init k (fun _ -> 1) and zeros k = List.init k (fun _ -> 0) in
  let edges t =
    let rec go acc = function a :: (b :: _ as r) -> go (if a <> b then acc + 1 else acc) r | _ -> acc in
    go 0 t
  in
  (* a real rising edge at clock 4, a 5-clock bounce low 8 clocks later,
     then high until a real falling edge at clock 40 *)
  let ringing = zeros 4 @ ones 8 @ zeros 5 @ ones 23 @ zeros 12 in
  let t = trace_g ~n:1 ~gap:16 ringing in
  check "gap=16, n=1: a bounce inside the gap never appears (2 edges, not 4)" (edges (0 :: t) = 2);
  let first_one = List.length (List.filter (( = ) 0) (List.filteri (fun k _ -> k < 10) t)) in
  check "gap=16, n=1: the real edge is not delayed by the interval check" (first_one = 4);
  let t = trace_g ~n:1 ~gap:0 ringing in
  check "control, gap=0: the same ringing shows up as two extra edges" (edges (0 :: t) = 4);
  let t = trace_g ~n:5 ~gap:0 ringing in
  check "control, n=5 alone: a 5-clock ring still gets through" (edges (0 :: t) = 4);
  let t = trace_g ~n:6 ~gap:0 ringing in
  let first_one = List.length (List.filter (( = ) 0) (List.filteri (fun k _ -> k < 12) t)) in
  check "control, n=6: rejects it, but every edge now waits 6 clocks" (edges (0 :: t) = 2 && first_one >= 4 + 5);
  (* a change that comes early and stays is taken exactly when the gap is up *)
  let t = trace_g ~n:1 ~gap:10 (zeros 4 @ ones 3 @ zeros 20) in
  let held = List.length (List.filter (( = ) 1) t) in
  check "gap=10: an early change that stays is taken when the gap is up (level held 10)" (held = 10);
  (* bypass only when both stages are off *)
  let sim = Sim.create Glitch_filter.create in
  let si = Cyclesim.inputs sim and so = Cyclesim.outputs ~clock_edge:Before sim in
  si.rst_n := Bits.gnd; si.run := Bits.gnd; si.min_gap := Bits.of_int ~width:8 4;
  si.pins_in := Bits.of_int ~width:8 0xFF;
  Cyclesim.cycle sim; Cyclesim.cycle sim;
  si.rst_n := Bits.vdd; Cyclesim.cycle sim;
  si.run := Bits.vdd; Cyclesim.cycle sim;
  si.pins_in := Bits.of_int ~width:8 0x00;
  check "n=0, gap=4: not a bypass (the change is registered)" (Bits.to_int !(so.pins_out) = 0xFF);
  (* random lines against an independent model, every pin at once *)
  let model ~n ~gap lines =
    (* per pin: filtered level, consecutive differing samples, cycles held *)
    let filt = Array.make 8 0 and run = Array.make 8 0 and held = Array.make 8 255 in
    List.map
      (fun v ->
        let out = ref 0 in
        for p = 0 to 7 do
          let raw = (v lsr p) land 1 in
          (* read before the clock edge: the level as it stood, or raw in bypass *)
          out := !out lor ((if n = 0 && gap = 0 then raw else filt.(p)) lsl p);
          let took =
            if raw <> filt.(p) then begin
              run.(p) <- min 15 (run.(p) + 1);
              run.(p) >= max n 1 && held.(p) >= gap
            end else (run.(p) <- 0; false)
          in
          if took then (filt.(p) <- raw; run.(p) <- 0; held.(p) <- 1) else held.(p) <- min 255 (held.(p) + 1)
        done;
        !out)
      lines
  in
  let rng = Random.State.make [| 7 |] in
  List.iter
    (fun (n, gap) ->
      let lines =
        List.init 3000 (fun _ ->
          (* mostly stable, with bursts: each pin flips with probability 1/6 *)
          Random.State.int rng 256 land Random.State.int rng 256 land Random.State.int rng 256)
      in
      let cur = ref 0 in
      let lines = List.map (fun flip -> cur := !cur lxor flip; !cur) lines in
      let got = trace_all ~n ~gap lines and want = model ~n ~gap lines in
      check (Printf.sprintf "random lines, 8 pins, 3000 clocks, n=%d gap=%d: matches the model" n gap) (got = want))
    [ 0, 0; 0, 6; 1, 1; 2, 9; 3, 0; 4, 17; 15, 255 ];
  Printf.printf "RESULT: %s\n" (if !failures = 0 then "PASS" else "FAIL");
  if !failures > 0 then exit 1
