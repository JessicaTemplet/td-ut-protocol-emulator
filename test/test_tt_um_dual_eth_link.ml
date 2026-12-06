open Hardcaml
open Tt_core

(* A 10BASE-T link, not just a frame: 10 Mbit Ethernet transmit with
   normal link pulses, through tt_um_dual's real pins.

   A 10BASE-T port with nothing to send still has to show it is there:
   every 16 ms (+-8 ms) it sends a link pulse, a single positive pulse
   about 100 ns wide. Without them the link partner reports the link
   down and ignores the frames. The pulses are a program's job, not
   hardware: emits and timed waits.

   The program (µE0, prescale 255, so a timer tick is 256 clocks, 5.12 us):
   - idle: TX+ and TX- both driven low (zero differential);
   - a link pulse: TX+ high for 5 clocks (100 ns), TX- low;
   - then 16 slots of 195 ticks (about 1 ms each, 16 ms in all); after
     each slot it checks SEND (uio 5) so a frame waits at most about 1 ms;
   - SEND high: one EMIT_TX run sends the frame and its CRC-32 (the same
     profile and frame as test_tt_um_dual_eth_tx), the line stays high
     for TP_IDL, then back to idle; SENT (uio 3) goes high until the host
     drops SEND, and the 16 ms count starts again (a frame shows the link
     is up as well as a pulse does).
   µE1 waits for SEND, pushes the frame, waits for SEND to drop, repeats.

   The bench raises SEND twice, between pulses, and checks against its
   own references (the same decoder and bitwise CRC-32 as
   test_tt_um_dual_eth_tx): every pulse exactly 5 clocks, TX- low and both
   pins driven throughout; the line at zero differential between pulses;
   pulse spacing inside 16 ms +-8 ms (and what it actually is); no pulse
   during a frame; both frames decode with the right CRC; SEND to frame
   start under 1.1 ms; TP_IDL at least 250 ns from the last rising edge;
   SENT up after each frame and down after SEND. Cyclesim treats every
   register as rising edge, so during a frame the bench reads the
   transmitter's two half-cycle levels (as test_tt_um_dual_eth_tx does);
   the real double-edge pin is checked in cocotb. *)

let tx_pin = 0
let sent_pin = 3
let underrun_pin = 4
let send_pin = 5
let prescale = 255
let p = 5
let slots = 16
let slot_ticks = 195
(* clocks TX+ stays high in a link pulse, and how many instructions keep
   the line high after a frame (TP_IDL) *)
let pulse_pad = 4
let tp_idl_pad = 12

(* ---- references ---- *)
let crc32 bytes =
  let c = ref 0xFFFFFFFF in
  List.iter
    (fun b ->
      for k = 0 to 7 do
        let bit = (b lsr k) land 1 in
        let fb = (!c land 1) lxor bit in
        c := !c lsr 1;
        if fb = 1 then c := !c lxor 0xEDB88320
      done)
    bytes;
  !c lxor 0xFFFFFFFF

let fcs body = List.init 4 (fun k -> (crc32 body lsr (8 * k)) land 0xFF)
let preamble = List.init 7 (fun _ -> 0x55) @ [ 0xD5 ]

let body =
  [ 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0x02; 0x00; 0x5E; 0x10; 0x00; 0x01; 0x08; 0x00 ]
  @ List.init 46 (fun k -> (k * 37) land 0xFF)

let decode halves =
  let h = Array.of_list halves in
  let n = Array.length h / (2 * p) in
  let bad = ref None in
  let bits =
    List.init n (fun k ->
      let b = h.((2 * p * k) + p) in
      for m = 0 to (2 * p) - 1 do
        let want = if m < p then 1 - b else b in
        if h.((2 * p * k) + m) <> want && !bad = None then bad := Some k
      done;
      b)
  in
  let rec bytes = function
    | b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: r ->
      (b0 lor (b1 lsl 1) lor (b2 lsl 2) lor (b3 lsl 3) lor (b4 lsl 4) lor (b5 lsl 5) lor (b6 lsl 6) lor (b7 lsl 7))
      :: bytes r
    | _ -> []
  in
  (bytes bits, !bad, Array.length h mod (2 * p))

(* ---- the program ---- *)
let cfg =
  [ 0xD8; 0; 0x8F; 0x20; 0x83; 0xFF; 0xFF; 0xE3; 0x20; 0xB8; 0xED; 0xFF; 0xFF; 0xBB; 0xDE; 0; 0; 0; p; 0; 0; 0; 0; 0 ]

let phys =
  (* two copies of the 16 ms loop: A checks for SEND going high, B (after
     a frame) for SEND going low, so the link pulses never stop while the
     host takes its time; B hands over to A at the same slot, so the count
     is not disturbed *)
  let pulse = 6 in
  let nlp_a = 3 in
  let slots_a = nlp_a + pulse in
  let send = slots_a + (2 * slots) + 2 in
  let after_underrun = send + 4 in
  let nlp_b = after_underrun + tp_idl_pad + 4 in
  let slots_b = nlp_b + pulse in
  let drop = slots_b + (2 * slots) + 2 in
  Engine.(
    let always target =
      (* the transmit pipe's `more` flag does not change while nothing is
         sent, so this pair always branches *)
      [ branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target
      ; branch_flag ~flag:flag_tx_more ~branch_if_set:false ~target
      ]
    in
    let link_pulse =
      (emit_state ~pin:tx_pin ~level:true :: List.init pulse_pad (fun _ -> emit_state ~pin:(tx_pin + 1) ~level:false))
      @ [ emit_state ~pin:tx_pin ~level:false ]
    in
    let loop check =
      List.concat (List.init slots (fun k -> [ wait_edge ~pin:7 ~falling:true ~payload:slot_ticks; check k ]))
    in
    [ release_pin ~pin:6 (* a timed wait cannot be the first instruction *)
    ; emit_state ~pin:(tx_pin + 1) ~level:false
    ; emit_state ~pin:tx_pin ~level:false (* idle: zero differential *)
    ]
    (* nlp_a *)
    @ link_pulse
    @ loop (fun _ -> branch_cond ~pin:send_pin ~branch_if_high:true ~target:send)
    @ always nlp_a
    (* send *)
    @ [ pipe_ctrl_ext ~tx_reset:true ()
      ; emit_tx_run ~differential:true ~pin:tx_pin ()
      ; branch_flag ~flag:flag_tx_underrun ~branch_if_set:false ~target:after_underrun
      ; emit_state ~pin:underrun_pin ~level:true
      ]
    @ List.init tp_idl_pad (fun _ -> emit_state ~pin:(tx_pin + 1) ~level:false)
    @ [ emit_state ~pin:tx_pin ~level:false (* end of TP_IDL: back to idle *)
      ; emit_state ~pin:sent_pin ~level:true
      ]
    @ always slots_b (* the 16 ms count starts at TP_IDL *)
    (* nlp_b *)
    @ link_pulse
    @ loop (fun k -> branch_cond ~pin:send_pin ~branch_if_high:false ~target:(drop + (3 * k)))
    @ always nlp_b
    (* drop: SEND is low after slot k; SENT down, carry on in A after slot k *)
    @ List.concat
        (List.init slots (fun k -> emit_state ~pin:sent_pin ~level:false :: always (slots_a + (2 * (k + 1))))))

let protocol =
  let frame = preamble @ body in
  let n = List.length frame in
  Protocol_engine.(
    [ branch_pin ~pin:send_pin ~branch_if_high:false ~target:0 ]
    @ List.mapi (fun k b -> tx_push ~last:(k = n - 1) b) frame
    @ [ branch_pin ~pin:send_pin ~branch_if_high:true ~target:(n + 1)
      ; (* nothing is ever popped, so bit 15 of the last word stays 0 *)
        branch_word ~bit:15 ~branch_if_one:false ~target:0
      ])

module Sim = Cyclesim.With_interface (I) (O)

let failures = ref 0
let check name ok =
  Printf.printf "  %-78s %s\n" name (if ok then "ok" else "FAIL");
  if not ok then incr failures

let lo x = x land 0xFF
let hi x = (x lsr 8) land 0xFF
let bit x k = (x lsr k) land 1
let ms cycles = float_of_int cycles /. 50_000.

let () =
  Printf.printf "=== tt_um_dual_eth_link ===\n";
  check "bench CRC-32 of \"123456789\" is 0xCBF43926"
    (crc32 (List.map Char.code (List.init 9 (fun k -> "123456789".[k]))) = 0xCBF43926);
  check (Printf.sprintf "program fits: %d µE0 words, %d µE1 words" (List.length phys) (List.length protocol))
    (List.length phys <= 512 && List.length protocol <= 512);
  let sim = Sim.create ~config:Cyclesim.Config.trace_all tt_um_dual in
  let reg name =
    match Cyclesim.lookup_reg_by_name sim name with Some r -> r | None -> failwith ("no register " ^ name)
  in
  let r_active = reg "mtx_active" and r_b = reg "mtx_b" in
  let n_a =
    match Cyclesim.lookup_node_by_name sim "mtx_a_next" with Some n -> n | None -> failwith "no node mtx_a_next"
  in
  let inputs = Cyclesim.inputs sim and outputs = Cyclesim.outputs sim in
  let cycle () = Cyclesim.cycle sim in
  let settle () = for _ = 1 to 3 do cycle () done in
  let uio = ref 0 in
  let set v =
    uio := v;
    inputs.uio_in := Bits.of_int ~width:8 v
  in
  let set_load ~cfg_sel ~engine_sel ~go ~byte_sel ~strobe =
    set ((cfg_sel lsl 4) lor (engine_sel lsl 3) lor (go lsl 2) lor (byte_sel lsl 1) lor strobe)
  in
  inputs.ena := Bits.vdd;
  inputs.rst_n := Bits.gnd;
  set 0;
  for _ = 1 to 4 do cycle () done;
  inputs.rst_n := Bits.vdd;
  cycle ();
  let pulse ~cfg_sel ~engine_sel ~byte_sel ~data =
    inputs.ui_in := Bits.of_int ~width:8 data;
    set_load ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:0;
    settle ();
    set_load ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:1;
    settle ();
    set_load ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:0;
    settle ()
  in
  pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:prescale;
  List.iter (fun data -> pulse ~cfg_sel:1 ~engine_sel:0 ~byte_sel:0 ~data) cfg;
  List.iter
    (fun w ->
      pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:(lo w);
      pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:1 ~data:(hi w))
    phys;
  List.iter
    (fun w ->
      pulse ~cfg_sel:0 ~engine_sel:1 ~byte_sel:0 ~data:(lo w);
      pulse ~cfg_sel:0 ~engine_sel:1 ~byte_sel:1 ~data:(hi w))
    protocol;
  set_load ~cfg_sel:0 ~engine_sel:0 ~go:1 ~byte_sel:0 ~strobe:0;
  settle ();
  set 0;
  (* ---- run, recording at the pins ---- *)
  let t = ref 0 in
  let pulses = ref [] (* (start, width, tx- low and both driven throughout) *) in
  let in_pulse = ref None and pulse_ok = ref true in
  let frames = ref [] (* (send raised, frame start, frame end, halves, tp_idl, last_rise_to_drop) *) in
  let halves = ref [] and frame_start = ref 0 and was_active = ref false in
  let prev_a = ref 0 in
  let after_frame = ref None (* frame end cycle, waiting for the line to drop *) in
  let idle_bad = ref 0 and idle_seen = ref 0 and started = ref false in
  let send_at = ref (-1) and sent_seen = ref false and sent_dropped = ref 0 in
  let pulse_in_frame = ref false in
  let underrun = ref false in
  let tp = ref [] in
  let step () =
    cycle ();
    incr t;
    let act = Cyclesim.Reg.to_int r_active = 1 in
    prev_a := Cyclesim.Node.to_int n_a;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    let tx = bit out tx_pin and txn = bit out (tx_pin + 1) in
    let driven = bit oe tx_pin = 1 && bit oe (tx_pin + 1) = 1 in
    if bit oe underrun_pin = 1 && bit out underrun_pin = 1 then underrun := true;
    if act then begin
      if not !was_active then begin
        frame_start := !t;
        halves := []
      end;
      halves := Cyclesim.Reg.to_int r_b :: !prev_a :: !halves;
      if !in_pulse <> None then pulse_in_frame := true
    end
    else if !was_active then after_frame := Some (!t, List.rev !halves);
    (match !after_frame with
     | Some (fend, hv) when (not act) && tx = 0 ->
       (* half-cycles from the last rising edge inside the frame to its end *)
       let h = Array.of_list hv in
       let n = Array.length h in
       let k = ref (n - 1) in
       while !k > 0 && not (h.(!k - 1) = 0 && h.(!k) = 1) do decr k done;
       tp := (!t - fend, (2 * (!t - fend)) + (n - !k)) :: !tp;
       frames := (!send_at, !frame_start, fend, hv) :: !frames;
       after_frame := None
     | _ -> ());
    if (not act) && !after_frame = None then begin
      (* outside frames: idle or a link pulse *)
      (match !in_pulse with
       | None when tx = 1 && driven ->
         in_pulse := Some !t;
         pulse_ok := txn = 0
       | Some s when tx = 0 ->
         pulses := (s, !t - s, !pulse_ok && driven) :: !pulses;
         in_pulse := None
       | Some _ -> if not (driven && txn = 0) then pulse_ok := false
       | None -> ());
      if !started && !in_pulse = None then begin
        incr idle_seen;
        if not (driven && tx = 0 && txn = 0) then incr idle_bad
      end;
      if driven && tx = 0 && txn = 0 then started := true
    end;
    if bit oe sent_pin = 1 && bit out sent_pin = 1 then sent_seen := true;
    was_active := act
  in
  let run_until cond limit =
    let t0 = !t in
    while (not (cond ())) && !t - t0 < limit do step () done
  in
  let npulses () = List.length !pulses in
  let raise_send () =
    send_at := !t;
    sent_seen := false;
    set (1 lsl send_pin)
  in
  let sent_lag = ref [] in
  let sent_cycle () =
    (* SENT is up: drop SEND, then SENT must follow at the next slot check *)
    set 0;
    let t0 = !t in
    let limit = 60_000 in
    run_until (fun () ->
      let oe = Bits.to_int !(outputs.uio_oe) and out = Bits.to_int !(outputs.uio_out) in
      bit oe sent_pin = 1 && bit out sent_pin = 0) limit;
    sent_lag := (!t - t0) :: !sent_lag;
    if !t - t0 < limit then incr sent_dropped
  in
  let cyc_ms x = int_of_float (x *. 50_000.) in
  (* two pulses, then SEND 4 ms after the second *)
  run_until (fun () -> npulses () >= 2) (cyc_ms 40.);
  run_until (fun () -> false) (cyc_ms 4.);
  raise_send ();
  run_until (fun () -> !sent_seen) (cyc_ms 3.);
  sent_cycle ();
  (* the next pulse, then SEND again 2.5 ms later *)
  let n_before = npulses () in
  run_until (fun () -> npulses () > n_before) (cyc_ms 30.);
  run_until (fun () -> false) (cyc_ms 2.5);
  raise_send ();
  run_until (fun () -> !sent_seen) (cyc_ms 3.);
  (* this time the host keeps SEND high for 20 ms: the pulses must go on *)
  let n_held = npulses () in
  run_until (fun () -> false) (cyc_ms 20.);
  let pulsed_while_held = npulses () > n_held in
  sent_cycle ();
  let n_before = npulses () in
  run_until (fun () -> npulses () > n_before) (cyc_ms 30.);
  let pulses = List.rev !pulses and frames = List.rev !frames and tp = List.rev !tp in
  Printf.printf "    %d pulses at (ms): %s\n" (List.length pulses)
    (String.concat " " (List.map (fun (s, w, _) -> Printf.sprintf "%.3f(%d)" (ms s) w) pulses));
  check (Printf.sprintf "%d link pulses, each exactly 5 clocks (100 ns) high" (List.length pulses))
    (List.length pulses = 5 && List.for_all (fun (_, w, _) -> w = 5) pulses);
  check "TX- low and both pins driven through every pulse" (List.for_all (fun (_, _, ok) -> ok) pulses);
  check (Printf.sprintf "between pulses and frames the line is at zero (both low, driven): %d cycles" !idle_seen)
    (!idle_bad = 0 && !idle_seen > 0);
  (* spacing: pulse to pulse, or frame end to the next pulse *)
  let events =
    List.map (fun (s, _, _) -> (s, `Pulse)) pulses @ List.map (fun (_, _, fend, _) -> (fend, `Frame)) frames
    |> List.sort compare
  in
  let gaps =
    let rec go = function
      | (a, ka) :: ((b, `Pulse) :: _ as rest) -> (ka, b - a) :: go rest
      | _ :: rest -> go rest
      | [] -> []
    in
    go events
  in
  let pp = List.filter_map (fun (k, g) -> if k = `Pulse then Some g else None) gaps in
  let fp = List.filter_map (fun (k, g) -> if k = `Frame then Some g else None) gaps in
  Printf.printf "    pulse to pulse (ms): %s; frame end to next pulse (ms): %s\n"
    (String.concat " " (List.map (fun g -> Printf.sprintf "%.3f" (ms g)) pp))
    (String.concat " " (List.map (fun g -> Printf.sprintf "%.3f" (ms g)) fp));
  let in_window g = ms g >= 8. && ms g <= 24. in
  check "pulse to pulse inside 16 ms +-8 ms, and within 16 ms +-0.2 ms"
    (pp <> [] && List.for_all (fun g -> in_window g && abs_float (ms g -. 16.) <= 0.2) pp);
  check "after a frame, the next pulse inside 16 ms +-8 ms (the count restarts)"
    (List.length fp = 2 && List.for_all in_window fp);
  check "no link pulse during a frame" (not !pulse_in_frame);
  check "two frames sent" (List.length frames = 2);
  List.iteri
    (fun k (sa, fs, _, hv) ->
      let got, bad, rest = decode hv in
      let want = preamble @ body @ fcs body in
      check
        (Printf.sprintf "frame %d: SEND to frame start %.3f ms (under 1.1 ms)" (k + 1) (ms (fs - sa)))
        (fs - sa > 0 && ms (fs - sa) < 1.1);
      check (Printf.sprintf "frame %d: Manchester cells and CRC-32 correct" (k + 1))
        (bad = None && rest = 0 && got = want))
    frames;
  List.iteri
    (fun k (after_cell, from_rise) ->
      check
        (Printf.sprintf "frame %d: TP_IDL high %d ns after the last bit, %d ns after the last rising edge (>= 250)"
           (k + 1) (20 * after_cell) (10 * from_rise))
        (10 * from_rise >= 250 && 20 * after_cell <= 350))
    tp;
  check "a link pulse while the host still holds SEND after a frame" pulsed_while_held;
  check
    (Printf.sprintf "SENT up after each frame, down within 1.1 ms of SEND dropping (%s ms)"
       (String.concat ", " (List.rev_map (fun c -> Printf.sprintf "%.3f" (ms c)) !sent_lag)))
    (!sent_dropped = 2 && List.for_all (fun c -> ms c < 1.1) !sent_lag);
  check "no underrun" (not !underrun);
  Printf.printf "RESULT: %s\n" (if !failures = 0 then "PASS" else "FAIL");
  if !failures > 0 then exit 1
