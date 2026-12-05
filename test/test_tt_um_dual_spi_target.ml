open Hardcaml
open Tt_core

(* SPI target (mode 0) through tt_um_dual's real pins.

   Every earlier SPI program makes the chip the master. Here an external
   master clocks it, and the chip answers like a small SPI device:
   - command 0x9F reads a 3-byte ID (0x7D 0x10 0x2A), the shape of the
     common "read ID" command;
   - any other command is echoed one byte later (each MISO byte is the
     MOSI byte before it), so the host can check the whole data path;
   - a transaction can end anywhere (CS high between bytes or mid-byte)
     and the next one starts clean.

   Nothing in the chip knows SPI target mode:
   - µE0 follows the master's clock by polling pin levels, CS checked on
     every bit, so a CS rise is never missed while it waits for SCK. A
     byte goes to µE1 twice, after its 7th and its 8th rising edge; MISO
     comes from the transmit pipe (profile 0 = MSB first), one bit per
     falling edge;
   - µE1 decodes the command from its first 7 bits while the 8th is still
     being clocked, so once the byte is complete only one test is left
     before the reply: that latency, not µE0's polling, sets the fastest
     SCK. It decides each reply byte when the byte before it arrives, and
     pushes exactly one byte per byte received, plus 0xFF for a
     command's own MISO. µE0 tells it a transaction ended with a status
     word (bit 15 set). Its reply for the next byte must be in the
     transmit pipe before the master's next rising edge;
   - MISO is released (tri-stated) whenever CS is high, so another
     device can share the bus. Pin 7 is looped back inside the chip
     (`.loopback 0x80`): a transaction that ends between the 8th rising
     and falling edge leaves one reply queued, and µE0 drains it into
     that pin, whose pad is never driven.

   The bench is an independent SPI master (mode 0, MSB first) that sets
   MOSI while SCK is low and samples MISO at each rising edge.

   pins: uio 0 CS (active low), uio 1 SCK, uio 2 MOSI, uio 3 MISO. *)

let cs = 0
let sck = 1
let mosi = 2
let miso = 3
let sink = 7
let id_bytes = [ 0x7D; 0x10; 0x2A ]

(* a tiny two-pass assembler: labels and instructions that may name them *)
type item = L of string | I of ((string -> int) -> int)

let assemble items =
  let tbl = Hashtbl.create 16 in
  let _ =
    List.fold_left
      (fun pc it ->
        match it with
        | L s -> Hashtbl.replace tbl s pc; pc
        | I _ -> pc + 1)
      0 items
  in
  let lookup s = try Hashtbl.find tbl s with Not_found -> failwith ("no label " ^ s) in
  List.filter_map (function L _ -> None | I f -> Some (f lookup)) items

let i w = I (fun _ -> w)
let br_high p l = I (fun f -> Engine.branch_cond ~pin:p ~branch_if_high:true ~target:(f l))
let br_low p l = I (fun f -> Engine.branch_cond ~pin:p ~branch_if_high:false ~target:(f l))
let jump l = I (fun f -> Engine.branch_flag ~flag:7 ~branch_if_set:false ~target:(f l))

(* [drain:false] replaces the drain with a no-op: the check that it is needed *)
let phys_items_with ~drain =
  let bit k =
    let r = Printf.sprintf "r%d" k and fl = Printf.sprintf "f%d" k in
    [ L r
    ; br_high cs "end"
    ; br_low sck r (* wait for SCK high *)
    ; i (if k >= 6 then Engine.shift_in_push ~pin:mosi else Engine.shift_in ~pin:mosi)
      (* after the 7th bit too: µE1 decodes bits 7..1 while the 8th is clocked *)
    ; L fl
    ; br_high cs (if k = 7 then "end_drain" else "end")
    ; br_high sck fl (* wait for SCK low *)
    ; i (Engine.emit_tx ~pin:miso ()) (* next MISO bit; after bit 7, the next byte's first *)
    ]
  in
  [ i (Engine.release_pin ~pin:miso)
  ; L "boot"
  ; br_low cs "boot" (* at go, let any transaction in progress finish *)
  ; L "idle"
  ; br_high cs "idle" (* CS low: a transaction starts *)
  ; i (Engine.emit_tx ~pin:miso ()) (* bit 7 of µE1's 0xFF before the first rising edge *)
  ]
  @ List.concat (List.init 8 bit)
  @ [ jump "r0"
    ; L "end_drain"
    ; i
        (if drain then Engine.emit_tx ~pin:sink () (* the reply to the byte just finished was never sent *)
         else Engine.release_pin ~pin:sink)
    ; L "end"
    ; i (Engine.release_pin ~pin:miso)
    ; i (Engine.pipe_ctrl_ext ~tx_reset:true ())
    ; i Engine.pipe_status (* tell µE1 the transaction ended *)
    ; jump "idle"
    ]

let phys_prog = assemble (phys_items_with ~drain:true)

let pb_one b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:true ~target:(f l))
let pb_zero b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:false ~target:(f l))

let protocol_items =
  let pop = i Protocol_engine.fifo_pop_instr in
  let push b = i (Protocol_engine.tx_push b) in
  (* Each byte arrives twice: after 7 bits (bits 7..1 of the byte in word
     bits 6..0) and after 8. The command is decoded from the first, so once
     the whole byte is in only bit 0 is left to test before the reply. *)
  let byte_pair = [ pop; pb_one 15 "start"; pop; pb_one 15 "start" ] in
  [ L "start"; push 0xFF (* the command byte's own MISO *); pop; pb_one 15 "start" ]
  (* 0x9F = 1001 1111: bits 7..1 are word bits 6..0 of the 7-bit word *)
  @ List.map
      (fun b -> if (0x9F lsr (b + 1)) land 1 = 1 then pb_zero b "e_full" else pb_one b "e_full")
      [ 6; 5; 4; 3; 2; 1; 0 ]
  @ [ pop; pb_one 15 "start"; pb_zero 0 "echo" (* the whole byte: bit 0 *)
    ; push (List.nth id_bytes 0) ]
  @ byte_pair
  @ [ push (List.nth id_bytes 1) ]
  @ byte_pair
  @ [ push (List.nth id_bytes 2); pb_zero 15 "loop"
    ; L "e_full"; pop; pb_one 15 "start"; pb_zero 15 "echo"
    ; L "loop" ]
  @ byte_pair
  @ [ L "echo"
    ; i (Protocol_engine.tx_echo ())
    ; pb_zero 15 "loop" (* data words have bit 15 clear: an unconditional jump *)
    ]

let protocol_prog = assemble protocol_items

(* profile 0: MSB first (byte 0 bit 5); padded to 24 bytes, then the
   loopback mask for pin 7 *)
let cfg_bytes = [ 0x20 ] @ List.init (Profile_table.loopback_index - 1) (fun _ -> 0) @ [ 1 lsl sink ]

module Sim = Cyclesim.With_interface (I) (O)

(* Real-pin load with config bytes (cfg_sel = uio 4), as in
   test_tt_um_dual_usb.ml (copied, by the project's convention). *)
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
  pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:0 (* prescale *);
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
  let expected = List.fold_left ( lxor ) 0 cfg_bytes lxor xor_words phys_prog lxor xor_words protocol_prog in
  let ok = Bits.to_int !(outputs.uo_out) = expected in
  set ~cfg_sel:0 ~engine_sel:0 ~go:1 ~byte_sel:0 ~strobe:0;
  settle ();
  set ~cfg_sel:0 ~engine_sel:0 ~go:0 ~byte_sel:0 ~strobe:0;
  settle ();
  ok

(* One bus action for the master. *)
type txn =
  | Bytes of int list (* CS low, these bytes, CS high *)
  | Bytes_end_high of int list (* the same, but CS rises while SCK is still high after the last bit *)
  | Partial of int * int (* CS low, the first n bits of a byte, CS high *)
  | Cs_glitch (* CS low then high with no clock *)

type result = {
  checksum_ok : bool;
  replies : int list list; (* MISO bytes per transaction (whole bytes only) *)
  released_ok : bool; (* MISO undriven whenever CS has been high a few cycles *)
  driven_ok : bool; (* MISO driven at every rising edge the master sampled *)
  sink_pad : bool; (* pin 7's pad was ever driven *)
}

let run ?(phys_prog = phys_prog) ?(lead = 200) ?(gap = 40) ?(start_low = false) ~half txns =
  let sim = Sim.create tt_um_dual in
  let inputs = Cyclesim.inputs sim and outputs = Cyclesim.outputs sim in
  (* at go the bus idles: CS high, or (start_low) a stray transaction in progress *)
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let cs_l = ref (if start_low then 0 else 1) and sck_l = ref 0 and mosi_l = ref 0 in
  let released_ok = ref true and driven_ok = ref true and sink_pad = ref false in
  let cs_high_for = ref 0 in
  let cycle () =
    inputs.uio_in := Bits.of_int ~width:8 ((!cs_l lsl cs) lor (!sck_l lsl sck) lor (!mosi_l lsl mosi));
    Cyclesim.cycle sim;
    let oe = Bits.to_int !(outputs.uio_oe) in
    if (oe lsr sink) land 1 = 1 then sink_pad := true;
    if !cs_l = 1 then incr cs_high_for else cs_high_for := 0;
    (* the chip polls CS every few cycles: allow 8 *)
    if !cs_high_for > 8 && (oe lsr miso) land 1 = 1 then released_ok := false
  in
  let wait n = for _ = 1 to n do cycle () done in
  let miso_now () =
    let oe = Bits.to_int !(outputs.uio_oe) and out = Bits.to_int !(outputs.uio_out) in
    if (oe lsr miso) land 1 = 0 then driven_ok := false;
    (out lsr miso) land 1
  in
  (* one bit: MOSI set while SCK is low, rising edge (sample MISO), falling edge *)
  let clock_bit ?(cs_rise_high = false) b =
    mosi_l := b;
    wait half;
    sck_l := 1;
    let m = miso_now () in
    wait half;
    if cs_rise_high then begin
      cs_l := 1;
      wait half
    end;
    sck_l := 0;
    m
  in
  let read_bytes ?(end_high = false) bs =
    let n = List.length bs in
    List.mapi
      (fun j byte ->
        let v = ref 0 in
        for k = 7 downto 0 do
          let cs_rise_high = end_high && j = n - 1 && k = 0 in
          v := (!v lsl 1) lor clock_bit ~cs_rise_high ((byte lsr k) land 1)
        done;
        !v)
      bs
  in
  if start_low then begin
    (* junk clocks from a transaction that began before go *)
    for _ = 1 to 5 do ignore (clock_bit 1) done;
    cs_l := 1
  end;
  wait lead;
  let replies =
    List.map
      (fun t ->
        cs_l := 0;
        wait half;
        let r =
          match t with
          | Bytes bs -> read_bytes bs
          | Bytes_end_high bs -> read_bytes ~end_high:true bs
          | Partial (byte, n) ->
            for k = 7 downto 8 - n do ignore (clock_bit ((byte lsr k) land 1)) done;
            []
          | Cs_glitch -> []
        in
        wait half;
        cs_l := 1;
        wait gap;
        r)
      txns
  in
  wait 50;
  { checksum_ok; replies; released_ok = !released_ok; driven_ok = !driven_ok; sink_pad = !sink_pad }

let () =
  Printf.printf "=== SPI target (mode 0) through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words, %d config bytes\n" (List.length phys_prog)
    (List.length protocol_prog) (List.length cfg_bytes);
  let ok = ref true in
  let check name c =
    Printf.printf "  %-66s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  let id_txn = Bytes [ 0x9F; 0; 0; 0 ] and id_reply = 0xFF :: id_bytes in
  let echo = [ 0x12; 0x34; 0x56; 0xA5; 0x00 ] in
  let echo_reply = 0xFF :: List.filteri (fun k _ -> k < List.length echo - 1) echo in
  let script =
    [ id_txn
    ; Bytes echo
    ; Bytes [ 0x9F; 0 ] (* ID read cut short *)
    ; Partial (0x9F, 3) (* CS high after 3 bits *)
    ; Partial (0x9F, 7) (* CS high after 7 bits: µE1 already has the first push *)
    ; Cs_glitch
    ; Bytes [ 0x9F ] (* command only: ends between bytes *)
    ; id_txn
    ; Bytes [ 0x55; 0xAA ]
    ]
  in
  let expect = [ id_reply; echo_reply; [ 0xFF; 0x7D ]; []; []; []; [ 0xFF ]; id_reply; [ 0xFF; 0x55 ] ] in
  let half = 25 (* 1 MHz SCK at 50 MHz *) in
  let r = run ~half script in
  List.iter (fun rep -> Printf.printf "  MISO: %s\n" (hex rep)) r.replies;
  check "load checksum (25 config bytes incl. the loopback mask)" r.checksum_ok;
  check "1 MHz: ID read, echo, cut-short and partial transactions all answer right" (r.replies = expect);
  check "MISO driven at every rising edge while CS is low" r.driven_ok;
  check "MISO released within 8 cycles of CS high (shared bus)" r.released_ok;
  check "pin 7 (the internal sink) never drives its pad" (not r.sink_pad);

  (* a transaction that was already running at go is ignored *)
  let r = run ~half ~start_low:true [ id_txn ] in
  check "a transaction in progress at go is skipped, the next one answers" (r.replies = [ id_reply ]);

  (* the CS gap: the chip needs only a few cycles between transactions *)
  let r = run ~half ~gap:6 [ id_txn; Bytes echo; id_txn ] in
  check "back to back with a 6-cycle (120 ns) CS gap" (r.replies = [ id_reply; echo_reply; id_reply ]);

  (* ending between the 8th rising and falling edge leaves one reply queued:
     drained into the sink, so the next transaction is not shifted *)
  let r = run ~half [ Bytes_end_high [ 0x12; 0x34 ]; id_txn; Bytes_end_high [ 0x9F ]; Bytes echo ] in
  check "CS rising while SCK is high: the queued reply is drained, next answers"
    (r.replies = [ [ 0xFF; 0x12 ]; id_reply; [ 0xFF ]; echo_reply ] && not r.sink_pad);
  let r =
    run ~phys_prog:(assemble (phys_items_with ~drain:false)) ~half
      [ Bytes_end_high [ 0x12; 0x34 ]; id_txn ]
  in
  Printf.printf "  without the drain: MISO %s\n" (String.concat " | " (List.map hex r.replies));
  check "without the drain the next transaction is shifted (the drain is needed)"
    (r.replies <> [ [ 0xFF; 0x12 ]; id_reply ]);

  (* speed: the fastest SCK this program keeps up with *)
  let works h =
    let r = run ~half:h script in
    r.replies = expect && r.driven_ok && r.released_ok
  in
  let rec sweep last h = if h < 3 || not (works h) then last else sweep h (h - 1) in
  let f = sweep 0 20 in
  Printf.printf "  fastest half period that works: %d cycles (SCK %.2f MHz at 50 MHz)\n" f
    (50.0 /. (2.0 *. Float.of_int (max f 1)));
  check "works at 2 MHz SCK (half period 12 cycles)" (f > 0 && f <= 12);
  check "one cycle faster fails (the stated limit is measured, not assumed)" (f > 3 && not (works (f - 1)));

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
