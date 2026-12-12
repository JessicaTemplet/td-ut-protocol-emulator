open Hardcaml
open Tt_core

(* Random trial (docs/random_trial.md), protocol 7: a DALI forward-frame
   receiver through tt_um_dual's real pins. Written after the draw, with the
   RTL frozen: nothing in the chip knows about DALI.

   DALI (IEC 62386-101) sends forward frames at 1200 bit/s, bi-phase
   (Manchester) coded: every bit has a transition in its middle, a 1 rising
   and a 0 falling, so the second half of a bit is its value. A frame is a
   start bit (a 1), 16 data bits MSB first (address byte, then command
   byte), and at least two bit times of idle (high) as the stop condition.
   The half-bit time Te is 416.7 us.

   The chip receives each forward frame and sends its address and command
   bytes out as UART at 9600 8N1. A frame that breaks the stop condition
   raises ERR (sticky) and is not sent.

   How the program works:
   - Prescale 7 (a tick every 8 cycles) gives µE0 waits up to 164 us, so a
     DALI bit is a few waits.
   - Every bit is timed from the previous bit's mid-bit edge: µE0 waits
     1.5 Te to the middle of the next bit's first half, reads the line, and
     then waits for the opposite edge (rising if the first half was low,
     falling if it was high) and samples just after it into the receive
     pipe. The pipe's MSB-first byte assembly hands µE1 the address and the
     command bytes. Resynchronising on every bit means the sender's
     half-bit time can be anywhere from 0.75 Te to 1.5 Te of nominal; the
     test sweeps the +-10% the standard allows a sender, and more.
   - After the sixteenth bit the line must stay high at 1.5 Te and 2.5 Te.
     If it does, µE0 sends the two bytes µE1 relayed into the transmit
     pipe, which points at profile 1 (all zero: LSB first, as UART sends;
     the receive pipe's profile 0 is MSB first); if not, it raises ERR and empties the transmit pipe onto a
     looped pin (`.loopback`, pad never driven), so stale bytes never reach
     the UART.
   - An idle gate (3 Te of high line) at power-up and after an error makes
     the next falling edge a real start bit.

   Checks, against an independent DALI sender and UART receiver in this
   file:
   - each forward frame's two bytes come out on UART, for several patterns
     (all ones, all zeros, alternating, broadcast commands);
   - the sender's half-bit time off by -12% .. +12% still decodes;
   - a frame with a 17th data bit (no stop condition after 16) raises ERR,
     sends nothing, and the next good frame still comes out.

   pins: uio 0 DALI (the bus through its interface, idle high), uio 1 TX,
   uio 2 ERR, uio 6 DRAIN (looped back inside the chip). *)

let dali = 0
let tx = 1
let err = 2
let drain = 6
let prescale = 7 (* a tick every 8 cycles *)
let te = 50e6 /. 2400.0 (* half-bit time, 20833 cycles *)
let uart_cycles = 50e6 /. 9600.0
let t_uart = 649 (* ticks: 5208 cycles *)

let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n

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
let goto l = j (fun f -> Engine.branch_flag ~flag:7 ~branch_if_set:false ~target:(f l))
let br_high l = j (fun f -> Engine.branch_cond ~pin:dali ~branch_if_high:true ~target:(f l))
let br_low l = j (fun f -> Engine.branch_cond ~pin:dali ~branch_if_high:false ~target:(f l))

(* 1.5 Te = 31,250 cycles = 3906 ticks *)
let wait_1_5te = [ i (wait 975); i (wait 975); i (wait 975); i (wait 975) ]
(* Te = 2604 ticks *)
let wait_te = [ i (wait 866); i (wait 866); i (wait 866) ]

let bit k =
  let z = Printf.sprintf "zero%d" k and n = Printf.sprintf "next%d" k in
  wait_1_5te
  @ [ br_high z
    ; i (Engine.wait_edge ~pin:dali ~falling:false ~payload:0) (* rising: a 1 *)
    ; i (Engine.pipe_bit ~pin:dali)
    ; goto n
    ; `L z
    ; i (Engine.wait_edge ~pin:dali ~falling:true ~payload:0) (* falling: a 0 *)
    ; i (Engine.pipe_bit ~pin:dali)
    ; `L n
    ]

let uart_char =
  [ i (Engine.emit_state ~pin:tx ~level:false) ]
  @ List.concat (List.init 8 (fun _ -> [ i (wait t_uart); i (Engine.emit_tx ~pin:tx ()) ]))
  @ [ i (wait t_uart); i (Engine.emit_state ~pin:tx ~level:true); i (wait t_uart) ]

let phys_prog =
  assemble
    ([ i (Engine.emit_state ~pin:tx ~level:true)
     ; i (Engine.emit_state ~pin:err ~level:false)
     ; i (Engine.pipe_ctrl_ext ~sel_tx:true ~profile:1 ()) (* UART: profile 1, all zero, LSB first *)
     ; `L "gate"
     ]
    (* 6 samples Te/2 apart must read high: a low of at least Te restarts it *)
    @ List.concat (List.init 6 (fun _ -> [ i (wait 649); i (wait 649); br_low "gate" ]))
    @ [ `L "frame"
      ; i (Engine.pipe_ctrl_ext ~reset:true ())
      ; i (Engine.wait_edge ~pin:dali ~falling:true ~payload:0) (* start bit *)
      ; i (wait 649) (* Te/4 later the line must still be low *)
      ; br_high "frame"
      ; i (Engine.wait_edge ~pin:dali ~falling:false ~payload:0) (* the start bit's mid-bit edge *)
      ]
    @ List.concat (List.init 16 bit)
    (* stop condition: high at 1.5 Te and 2.5 Te after the last mid-bit edge *)
    @ wait_1_5te
    @ [ br_low "error" ]
    @ wait_te
    @ [ br_low "error" ]
    @ uart_char
    @ uart_char
    @ [ goto "frame"; `L "error"; i (Engine.emit_state ~pin:err ~level:true) ]
    @ List.init 16 (fun _ -> i (Engine.emit_tx ~pin:drain ()))
    @ [ goto "gate" ])

let protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr; tx_echo (); branch_word ~bit:15 ~branch_if_one:false ~target:0 ]

(* profile 0: MSB-first byte assembly and shifting, glitch filter 15 cycles;
   the loopback mask at index 24 *)
let cfg_bytes = [ 0x20; 0xF0 ] @ List.init 22 (fun _ -> 0) @ [ 1 lsl drain ]

module Sim = Cyclesim.With_interface (I) (O)

let load_and_go ~(sim : Sim.t) ~phys_prog ~protocol_prog ~cfg_bytes =
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let cycle () = Cyclesim.cycle sim in
  let settle () = for _ = 1 to 3 do cycle () done in
  let set ~cfg_sel ~engine_sel ~go ~byte_sel ~strobe =
    inputs.uio_in :=
      Bits.of_int ~width:8
        ((cfg_sel lsl 4) lor (engine_sel lsl 3) lor (go lsl 2) lor (byte_sel lsl 1) lor strobe)
  in
  inputs.rst_n := Bits.gnd;
  inputs.ui_in := Bits.of_int ~width:8 0;
  set ~cfg_sel:0 ~engine_sel:0 ~go:0 ~byte_sel:0 ~strobe:0;
  for _ = 1 to 4 do cycle () done;
  inputs.rst_n := Bits.vdd;
  cycle ();
  let pulse ~cfg_sel ~engine_sel ~byte_sel ~data =
    inputs.ui_in := Bits.of_int ~width:8 data;
    set ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:0;
    settle ();
    set ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:1;
    settle ();
    set ~cfg_sel ~engine_sel ~go:0 ~byte_sel ~strobe:0;
    settle ()
  in
  pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:prescale;
  List.iter (fun data -> pulse ~cfg_sel:1 ~engine_sel:0 ~byte_sel:0 ~data) cfg_bytes;
  let load engine_sel prog =
    List.iter
      (fun w ->
        pulse ~cfg_sel:0 ~engine_sel ~byte_sel:0 ~data:(w land 0xFF);
        pulse ~cfg_sel:0 ~engine_sel ~byte_sel:1 ~data:((w lsr 8) land 0xFF))
      prog
  in
  load 0 phys_prog;
  load 1 protocol_prog;
  let xor_words = List.fold_left (fun a w -> a lxor (w land 0xFF) lxor ((w lsr 8) land 0xFF)) 0 in
  let expected =
    (* the prescale byte is not part of the checksum (dual_loader.ml) *)
    List.fold_left ( lxor ) 0 cfg_bytes lxor xor_words phys_prog lxor xor_words protocol_prog
  in
  let ok = Bits.to_int !(outputs.uo_out) = expected in
  set ~cfg_sel:0 ~engine_sel:0 ~go:1 ~byte_sel:0 ~strobe:0;
  settle ();
  set ~cfg_sel:0 ~engine_sel:0 ~go:0 ~byte_sel:0 ~strobe:0;
  settle ();
  ok

(* ---- the independent DALI sender ---- *)

(* Half-bit levels of a forward frame: start bit, then [nbits] data bits
   MSB first. A bit b is (not b) then b. *)
let halves ?(nbits = 16) v =
  [ 0; 1 ] @ List.concat (List.init nbits (fun k -> let b = (v lsr (nbits - 1 - k)) land 1 in [ 1 - b; b ]))

type result = { checksum_ok : bool; uart : int list; err_level : int; framing_ok : bool }

(* Each frame: its half-bit levels, then [gap] ms of idle line. *)
let run ?(scale = 1.0) ?(gap_ms = 10.0) frames =
  let sim = Vcd_env.wrap "dali" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let h = te *. scale in
  let gap = gap_ms *. 50_000.0 in
  (* changes of level: (time, level) *)
  let events = ref [] and t0 = ref 100_000.0 in
  List.iter
    (fun hs ->
      List.iteri (fun k l -> events := (!t0 +. (Float.of_int k *. h), l) :: !events) hs;
      let e = !t0 +. (Float.of_int (List.length hs) *. h) in
      events := (e, 1) :: !events;
      t0 := e +. gap)
    frames;
  let events = Array.of_list (List.rev !events) in
  let total = int_of_float !t0 in
  let ei = ref 0 and level = ref 1 in
  let uart = ref [] and ustart = ref None and tx_prev = ref 1 and framing_ok = ref true in
  let ubits = Array.make 10 1 in
  for t = 0 to total do
    while !ei < Array.length events && Float.of_int t >= fst events.(!ei) do
      level := snd events.(!ei);
      incr ei
    done;
    inputs.uio_in := Bits.of_int ~width:8 (!level lsl dali);
    Cyclesim.cycle sim;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    let txl = if (oe lsr tx) land 1 = 1 then (out lsr tx) land 1 else 1 in
    (match !ustart with
     | None -> if txl = 0 && !tx_prev = 1 then ustart := Some t
     | Some s ->
       let d = t - s in
       for k = 0 to 9 do
         if d = int_of_float ((Float.of_int k +. 0.5) *. uart_cycles) then ubits.(k) <- txl
       done;
       if d = int_of_float (9.5 *. uart_cycles) then begin
         let b = ref 0 in
         for k = 1 to 8 do b := !b lor (ubits.(k) lsl (k - 1)) done;
         if ubits.(0) <> 0 || ubits.(9) <> 1 then framing_ok := false;
         uart := !b :: !uart;
         ustart := None
       end);
    tx_prev := txl
  done;
  let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
  let err_level = if (oe lsr err) land 1 = 1 then (out lsr err) land 1 else -1 in
  { checksum_ok; uart = List.rev !uart; err_level; framing_ok = !framing_ok }

let () =
  Printf.printf "=== DALI forward-frame receiver through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words\n" (List.length phys_prog) (List.length protocol_prog);
  if List.length phys_prog > 512 then failwith "program too big";
  let ok = ref true in
  let check name c =
    Printf.printf "  %-58s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  let bytes_of fs = List.concat_map (fun v -> [ v lsr 8; v land 0xFF ]) fs in
  (* broadcast OFF, broadcast RECALL MAX LEVEL, short address 5 direct arc
     level 0x80, group 3 command 0x05, all ones, all zeros, alternating *)
  let frames = [ 0xFF00; 0xFF05; 0x0A80; 0x8705; 0xFFFF; 0x0000; 0xAA55 ] in
  let r = run (List.map halves frames) in
  Printf.printf "  sent %s\n  UART %s\n" (hex (bytes_of frames)) (hex r.uart);
  check "load checksum" r.checksum_ok;
  check "every frame's address and command bytes come out" (r.uart = bytes_of frames);
  check "ERR stays low" (r.err_level = 0);
  check "UART framing" r.framing_ok;

  List.iter
    (fun s ->
      let fs = [ 0xFF05; 0x5AA5; 0x0000 ] in
      let r = run ~scale:s (List.map halves fs) in
      check (Printf.sprintf "sender half-bit time %+.0f%%" ((s -. 1.0) *. 100.0)) (r.uart = bytes_of fs && r.err_level = 0))
    [ 0.88; 0.90; 1.10; 1.12 ];

  let r = run [ halves 0x1234; halves ~nbits:17 0x1ABCD; halves 0x00FE ] in
  Printf.printf "  17-bit frame between good ones: UART %s, ERR %d\n" (hex r.uart) r.err_level;
  check "a frame without its stop condition raises ERR and sends nothing" (r.uart = [ 0x12; 0x34; 0x00; 0xFE ] && r.err_level = 1);

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
