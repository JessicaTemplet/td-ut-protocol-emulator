open Hardcaml
open Tt_core

(* UART 8N1 echo at 115200 baud (50 MHz clock) through tt_um_dual's real
   pins. Nothing in the chip is UART-specific: µE0 times the bits with
   WAIT, assembles the received byte with the bit pipe on an all-zero
   profile (a plain LSB-first byte assembler, no config bytes loaded),
   and sends the echo through the transmit pipe (also a plain LSB-first
   shifter with that profile). µE1 pops each received byte and pushes it
   back with TX_ECHO, so the data that goes out is decided at run time.

   Half duplex: µE0 receives a frame, then transmits the echo, then
   listens again; only µE0 has a timer, so one engine cannot time both
   directions at once. A host must wait for each echo. Bytes sent during
   an echo are lost, and can come back as a wrong byte, but the program
   always recovers: after a framing error, and at power-up, it waits for
   the line to be idle for 8 bit times before it takes a falling edge as
   a start bit. So it starts listening 8 bit times after `go`.

   Checks, against an independent sender and receiver in this file:
   - echoed bytes equal the bytes sent, for several data patterns;
   - every transition of the echoed frame lies within one clock of a
     bit boundary at the nominal period (50e6 / 115200 = 434.03
     cycles), so the transmit side is exact;
   - the sender's baud rate swept in 0.25% steps: the measured
     tolerance window must reach at least +-3.5% on both sides, and the
     two sides must agree within 1%, which is what a centred sample
     point gives;
   - a frame with its stop bit low raises FERR (uio 2), and frames
     before it leave FERR low;
   - a low glitch shorter than half a bit on the idle line is rejected
     by the start-bit check, and the next real frame still echoes;
   - RX low at `go` (nothing driving it yet), then frames straight away:
     the first may be dropped, but none is misread;
   - a host that does not wait (frames back to back): after it pauses,
     the next byte echoes correctly.

   pins: uio 0 RX (input), uio 1 TX, uio 2 FERR (sticky framing error). *)

let rx = 0
let tx = 1
let ferr = 2
let clock_hz = 50_000_000.0
let baud = 115_200.0
let bit_cycles = clock_hz /. baud (* 434.03 *)

(* Wait payloads (prescale 0, so ticks are cycles). A "WAIT n; one
   single-cycle instruction" step lasts n + 2 cycles, measured with this
   bench (each echoed bit is exactly 434 cycles with t_bit = 432).
   t_half puts the start-bit check, and so every later sample, at the
   middle of the bit: the swept window is symmetric with it. *)
let t_bit = 432
let t_half = 213

let t_gate = 215 (* half a bit: 217 cycles per idle-gate sample *)
let gate_samples = 16 (* 8 bit times *)

let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n

(* A two-pass label assembler: [`L name] marks an address, [`I f] is one
   word, [f] looking up label addresses. *)
let assemble items =
  let tbl = Hashtbl.create 8 in
  ignore
    (List.fold_left
       (fun a it -> match it with `L n -> Hashtbl.replace tbl n a; a | `I _ -> a + 1)
       0 items);
  let lbl n = try Hashtbl.find tbl n with Not_found -> failwith ("label " ^ n) in
  List.filter_map (function `L _ -> None | `I f -> Some (f lbl)) items

let i w = `I (fun _ -> w)
let j f = `I f

(* The echo: start bit, the 8 bits µE1 pushed, stop bit, then on to [next]. *)
let send next =
  [ i (Engine.emit_state ~pin:tx ~level:false) ]
  @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.emit_tx ~pin:tx ()) ]))
  @ [ i (wait t_bit)
    ; i (Engine.emit_state ~pin:tx ~level:true)
    ; i (wait t_bit)
    ; j (fun l -> Engine.branch_flag ~flag:7 ~branch_if_set:false ~target:(l next)) (* flag 7 is always 0 *)
    ]

let phys_prog =
  assemble
    ([ i (Engine.emit_state ~pin:ferr ~level:false); i (Engine.emit_state ~pin:tx ~level:true) ]
    (* gate: RX must read high at 16 samples half a bit apart (8 bit times)
       before a falling edge counts as a start bit. Inside a frame the line
       is never high that long and then falls, so after the gate the next
       falling edge is a real start bit: a line that is low or busy at
       power-up, or after a framing error, cannot be misread. *)
    @ [ `L "gate" ]
    @ List.concat
        (List.init gate_samples (fun _ ->
             [ i (wait t_gate); j (fun l -> Engine.branch_cond ~pin:rx ~branch_if_high:false ~target:(l "gate")) ]))
    @ [ `L "loop"
      ; i (Engine.pipe_ctrl_ext ~reset:true ()) (* byte assembly starts clean *)
      ; i (Engine.wait_edge ~pin:rx ~falling:true ~payload:0) (* start bit *)
      ; i (wait t_half)
      ; j (fun l -> Engine.branch_cond ~pin:rx ~branch_if_high:true ~target:(l "loop")) (* glitch *)
      ]
    @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.pipe_bit ~pin:rx) ]))
    @ [ i (wait t_bit)
      ; j (fun l -> Engine.branch_cond ~pin:rx ~branch_if_high:true ~target:(l "send")) (* stop bit high *)
      ; i (Engine.emit_state ~pin:ferr ~level:true)
      ]
    (* framing error: the byte (already with µE1) is still echoed, then
       the gate resynchronises before listening again *)
    @ send "gate"
    @ [ `L "send" ]
    @ send "loop")

let protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; tx_echo ()
    ; (* received bytes have bit 15 clear, so this always jumps *)
      branch_word ~bit:15 ~branch_if_one:false ~target:0
    ]

module Sim = Cyclesim.With_interface (I) (O)

(* Same real-pin load sequence as test_tt_um_dual_spi.ml (copied, by the
   project's self-contained-test convention). *)
let load_and_go ~(sim : Sim.t) ~phys_prog ~protocol_prog =
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let cycle () = Cyclesim.cycle sim in
  let settle () = for _ = 1 to 3 do cycle () done in
  let set_uio ~strobe ~byte_sel ~go ~engine_sel =
    inputs.uio_in :=
      Bits.of_int ~width:8 ((engine_sel lsl 3) lor (go lsl 2) lor (byte_sel lsl 1) lor strobe)
  in
  inputs.rst_n := Bits.gnd;
  inputs.ui_in := Bits.of_int ~width:8 0;
  set_uio ~strobe:0 ~byte_sel:0 ~go:0 ~engine_sel:0;
  for _ = 1 to 4 do cycle () done;
  inputs.rst_n := Bits.vdd;
  cycle ();
  let pulse_byte ~engine_sel ~byte_sel ~data =
    inputs.ui_in := Bits.of_int ~width:8 data;
    set_uio ~strobe:0 ~byte_sel ~go:0 ~engine_sel;
    settle ();
    set_uio ~strobe:1 ~byte_sel ~go:0 ~engine_sel;
    settle ();
    set_uio ~strobe:0 ~byte_sel ~go:0 ~engine_sel;
    settle ()
  in
  pulse_byte ~engine_sel:0 ~byte_sel:0 ~data:0;
  let load_prog ~engine_sel prog =
    List.iter
      (fun w ->
        pulse_byte ~engine_sel ~byte_sel:0 ~data:(w land 0xFF);
        pulse_byte ~engine_sel ~byte_sel:1 ~data:((w lsr 8) land 0xFF))
      prog
  in
  load_prog ~engine_sel:0 phys_prog;
  load_prog ~engine_sel:1 protocol_prog;
  let checksum_of prog =
    List.fold_left (fun acc w -> acc lxor (w land 0xFF) lxor ((w lsr 8) land 0xFF)) 0 prog
  in
  let expected = checksum_of phys_prog lxor checksum_of protocol_prog in
  let checksum_ok = Bits.to_int !(outputs.uo_out) = expected in
  set_uio ~strobe:0 ~byte_sel:0 ~go:1 ~engine_sel:0;
  settle ();
  set_uio ~strobe:0 ~byte_sel:0 ~go:0 ~engine_sel:0;
  settle ();
  checksum_ok

(* An event on the RX line: a UART frame or a low glitch. *)
type event =
  | Frame of { byte : int; stop_ok : bool }
  | Glitch of int (* low for this many cycles *)

(* Line level of a frame [t] cycles after its start, at period [p]. *)
let frame_level ~p ~byte ~stop_ok t =
  let k = int_of_float (Float.of_int t /. p) in
  if k = 0 then 0
  else if k <= 8 then (byte lsr (k - 1)) land 1
  else if k = 9 then if stop_ok then 1 else 0
  else 1

type result = {
  echoed : int list; (* bytes decoded from TX *)
  widths_ok : bool; (* every TX transition within 1 cycle of a bit boundary *)
  ferr_level : int list; (* FERR (driven) after each event's slot *)
  checksum_ok : bool;
}

(* Play [events] on RX, one slot of [slot_bits] nominal bits each (or
   [slots], one per event), at the sender's period bit_cycles * (1 +
   offset), after [lead] cycles at [lead_level]. The default lead idles the
   line high past the program's 8-bit idle gate. *)
let run ?(slot_bits = 22.0) ?slots ?(lead = 4000) ?(lead_level = 1) ~offset events =
  let sim = Vcd_env.wrap "uart" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let p = bit_cycles *. (1.0 +. offset) in
  let slots =
    match slots with Some l -> l | None -> List.map (fun _ -> slot_bits) events
  in
  (* independent receiver on TX *)
  let echoed = ref [] in
  let widths_ok = ref true in
  let frame_start = ref None in
  let prev_tx = ref 1 in
  let ferr_level = ref [] in
  let t = ref 0 in
  let step level =
    inputs.uio_in := Bits.of_int ~width:8 (level lsl rx);
    Cyclesim.cycle sim;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    if (oe lsr tx) land 1 = 0 then widths_ok := false;
    let txl = (out lsr tx) land 1 in
    (match !frame_start with
     | None -> if txl = 0 && !prev_tx = 1 then frame_start := Some !t
     | Some s ->
       let d = !t - s in
       if txl <> !prev_tx then begin
         let k = Float.round (Float.of_int d /. bit_cycles) in
         if Float.abs (Float.of_int d -. (k *. bit_cycles)) > 1.0 then widths_ok := false
       end;
       if Float.of_int d >= 10.0 *. bit_cycles then frame_start := None);
    prev_tx := txl;
    incr t
  in
  (* bit-centre sampling: record TX level at each centre of the current frame *)
  let samples = Hashtbl.create 16 in
  let step_and_sample level =
    let before = !frame_start in
    step level;
    match before, !frame_start with
    | Some s, _ ->
      let d = !t - 1 - s in
      for k = 0 to 9 do
        if d = int_of_float ((Float.of_int k +. 0.5) *. bit_cycles) then
          Hashtbl.replace samples k ((Bits.to_int !(outputs.uio_out) lsr tx) land 1)
      done;
      if d = int_of_float (9.5 *. bit_cycles) then begin
        let b = ref 0 in
        for k = 1 to 8 do
          b := !b lor ((try Hashtbl.find samples k with Not_found -> 1) lsl (k - 1))
        done;
        if Hashtbl.find_opt samples 0 <> Some 0 || Hashtbl.find_opt samples 9 <> Some 1 then
          widths_ok := false;
        echoed := !b :: !echoed;
        Hashtbl.reset samples
      end
    | None, _ -> ()
  in
  for _ = 1 to lead do step_and_sample lead_level done;
  List.iter2
    (fun ev slot_bits ->
      let slot = int_of_float (slot_bits *. bit_cycles) in
      for i = 0 to slot - 1 do
        let level =
          match ev with
          | Frame { byte; stop_ok } -> frame_level ~p ~byte ~stop_ok i
          | Glitch n -> if i < n then 0 else 1
        in
        step_and_sample level
      done;
      let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
      ferr_level := (if (oe lsr ferr) land 1 = 1 then (out lsr ferr) land 1 else -1) :: !ferr_level)
    events slots;
  { echoed = List.rev !echoed; widths_ok = !widths_ok; ferr_level = List.rev !ferr_level; checksum_ok }

let () =
  Printf.printf "=== UART 8N1 echo at 115200 baud through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words\n" (List.length phys_prog)
    (List.length protocol_prog);
  let ok = ref true in
  let check name c =
    Printf.printf "  %-58s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in

  (* 1. data patterns at the nominal rate *)
  let bytes = [ 0x55; 0xA3; 0x00; 0xFF; 0x80; 0x01; 0x3C ] in
  let r = run ~offset:0.0 (List.map (fun byte -> Frame { byte; stop_ok = true }) bytes) in
  Printf.printf "  sent   %s\n  echoed %s\n"
    (String.concat " " (List.map (Printf.sprintf "%02x") bytes))
    (String.concat " " (List.map (Printf.sprintf "%02x") r.echoed));
  check "load checksum" r.checksum_ok;
  check "echoed bytes equal sent bytes" (r.echoed = bytes);
  check "every TX edge within 1 cycle of a 434.03-cycle boundary" r.widths_ok;
  check "FERR stays low on good frames" (List.for_all (fun l -> l = 0) r.ferr_level);

  (* 2. framing error *)
  let r =
    (* after a framing error the gate needs 8 idle bit times: the host pauses *)
    run ~offset:0.0 ~slot_bits:30.0
      [ Frame { byte = 0x5A; stop_ok = true }; Frame { byte = 0x5A; stop_ok = false }; Frame { byte = 0x21; stop_ok = true } ]
  in
  Printf.printf "  framing: FERR after each frame %s, echoed %s\n"
    (String.concat " " (List.map string_of_int r.ferr_level))
    (String.concat " " (List.map (Printf.sprintf "%02x") r.echoed));
  check "FERR low after a good frame, high after a low stop bit" (r.ferr_level = [ 0; 1; 1 ]);
  check "frames after a framing error still echo" (r.echoed = [ 0x5A; 0x5A; 0x21 ]);

  (* 3. glitch rejection *)
  let r = run ~offset:0.0 [ Glitch 150; Frame { byte = 0xC3; stop_ok = true } ] in
  check "a 150-cycle glitch is not taken for a start bit" (r.echoed = [ 0xC3 ]);

  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  let frames l = List.map (fun byte -> Frame { byte; stop_ok = true }) l in

  (* 4. RX low at go (nothing driving it yet), frames straight away *)
  let sent = [ 0x55; 0xA3; 0x3C ] in
  let r = run ~offset:0.0 ~lead:0 ~lead_level:0 ~slot_bits:30.0 (frames sent) in
  Printf.printf "  RX low at go: sent %s, echoed %s
" (hex sent) (hex r.echoed);
  check "RX low at go: no byte misread (the first may be dropped)"
    (r.echoed = sent || r.echoed = List.tl sent);
  check "RX low at go: FERR stays low" (List.for_all (fun l -> l = 0) r.ferr_level);
  let r = run ~offset:0.0 ~lead:0 ~lead_level:0 ~slot_bits:30.0 (frames [ 0xFF; 0x00; 0x81 ]) in
  Printf.printf "  RX low at go, 0xFF first: echoed %s
" (hex r.echoed);
  check "RX low at go, 0xFF first: no byte misread"
    (r.echoed = [ 0xFF; 0x00; 0x81 ] || r.echoed = [ 0x00; 0x81 ]);

  (* 5. a host that does not wait: back to back, then a pause, then one byte *)
  let burst = [ 0x11; 0x22; 0x33; 0x44; 0x55; 0x66 ] in
  let r =
    run ~offset:0.0
      ~slots:(List.map (fun _ -> 10.0) burst @ [ 40.0; 30.0 ])
      (frames (burst @ [ 0xC3; 0x7E ]))
  in
  Printf.printf "  back to back %s, then c3 7e after a pause: echoed %s
" (hex burst) (hex r.echoed);
  check "after a burst and a pause, the next bytes echo correctly"
    (match List.rev r.echoed with b :: a :: _ -> a = 0xC3 && b = 0x7E | _ -> false);

  (* 6. baud tolerance sweep *)
  let passes off =
    let bs = [ 0x55; 0x0F; 0xF0 ] in
    let r = run ~offset:off (List.map (fun byte -> Frame { byte; stop_ok = true }) bs) in
    r.echoed = bs && List.for_all (fun l -> l = 0) r.ferr_level
  in
  let rec edge step k = if k > 40 || not (passes (step *. Float.of_int k)) then k - 1 else edge step (k + 1) in
  let hi = Float.of_int (edge 0.0025 1) *. 0.25 and lo = Float.of_int (edge (-0.0025) 1) *. 0.25 in
  Printf.printf "  sender baud tolerance: -%.2f%% .. +%.2f%% (0.25%% steps)\n" lo hi;
  check "tolerance reaches +-3.5% on both sides" (lo >= 3.5 && hi >= 3.5);
  check "tolerance window symmetric within 1% (centred sample point)" (Float.abs (hi -. lo) <= 1.0);

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
