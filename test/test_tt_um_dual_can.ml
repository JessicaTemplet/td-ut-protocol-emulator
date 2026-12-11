open Hardcaml
open Tt_core

(* CAN node (classic CAN, 500 kbit/s) through tt_um_dual's real pins.

   The chip joins a CAN bus through a transceiver (RX, TX) and behaves
   like a small actuator node:
   - it receives every frame, standard (11-bit ID) or extended (29-bit),
     destuffs it and checks its CRC-15;
   - it acknowledges every good frame in the ACK slot (dominant), as each
     receiver on a CAN bus must, and never one with a bad CRC or a stuff
     error;
   - standard frames with ID 0x123 drive output pins uio 7..4 from bits
     7..4 of the first data byte, but only once the frame's CRC has
     passed: a corrupted frame never reaches the outputs.
   It is a permanently error-passive receiver: such a node may only send
   passive (recessive) error flags, which leave the bus unchanged, so a
   bad frame is simply not acknowledged. (An error-active node must keep
   error counters so a faulty node cannot jam the bus; µE1 has no
   registers to keep them in.)

   CAN was not a design target. How the chip does it:
   - the bit-clock recovery (period 100 cycles) starts at the
     start-of-frame edge and follows the sender; the receive pipe destuffs
     (either polarity, CAN's rule) and runs CRC-15 over every bit;
   - alignment: a frame's bits up to the end of its CRC are 34 + 8n, not a
     whole number of bytes, so the pipe would finish the CRC mid-byte where
     µE1 cannot see it. Before each frame µE0 feeds six bits of its own
     (101011, through an internal looped pin) into the pipe, and the
     profile's CRC seed is chosen so those six bits bring the CRC register
     to exactly 0, CAN's own start value. The CRC is unchanged, and it now
     ends on a byte boundary: the status word right after byte 5 + n holds
     its exact result;
   - µE0 pushes one word at the end of every bit and follows the run of
     equal bits on the line, CAN's stuffing rule: a stuff bit's word is a
     mark (a capture record, bits 15..13 = 101) instead of a status word,
     and seven recessive bits in a row end the frame. µE1 reads the ID and
     DLC, counts the data bytes, checks the CRC, waits for the delimiter,
     and drives TX dominant for the ACK slot itself, timed by counting
     words;
   - an extended frame's CRC ends four bits after a byte boundary
     (6 + 54 + 8n), and a stuff bit may fall among those four. µE1 counts
     the four frame bits on µE0's words, skipping stuff marks, and checks
     the CRC on the fourth; without the marks it would check one bit early;
   - µE1 has no data register, so it parks byte 3 (bits 6..3 = data bits
     7..4) in the transmit FIFO as soon as it arrives and raises a looped
     COMMIT pin only if the ID matched and the CRC passed. At the end of the
     frame µE0 replays that byte onto the outputs when COMMIT is set, and
     drops it otherwise.

   The bench is an independent CAN transmitter (its own CRC-15 and
   stuffing) on a wired-AND bus with the chip's TX, which checks for the
   ACK at the ACK slot's sample point.

   pins: uio 0 RX, uio 1 TX, uio 2 PAD and uio 3 COMMIT (both looped back
   inside the chip, `.loopback 0x0C`, pads never driven), uio 7..4 the
   outputs. *)

let rx = 0
let tx = 1
let pad = 2
let commit = 3
let outs = [ 7; 6; 5; 4 ]
let node_id = 0x123
let bit_t = 100 (* 500 kbit/s at 50 MHz *)
let pad_bits = [ 1; 0; 1; 0; 1; 1 ]

(* CRC-15/CAN (polynomial 0x4599, MSB first) and its inverse step *)
let crc_step s b =
  let fb = ((s lsr 14) land 1) lxor b in
  let s = (s lsl 1) land 0x7FFF in
  if fb = 1 then s lxor 0x4599 else s

let crc_unstep s' b =
  let fb = s' land 1 in
  let t = if fb = 1 then s' lxor 0x4599 else s' in
  (t lsr 1) lor (((fb lxor b) land 1) lsl 14)

(* the seed that the six pad bits bring to 0 *)
let seed = List.fold_left crc_unstep 0 (List.rev pad_bits)
let () = assert (List.fold_left crc_step seed pad_bits = 0)

type item = L of string | I of ((string -> int) -> int)

let assemble items =
  let tbl = Hashtbl.create 64 in
  let _ =
    List.fold_left
      (fun pc it ->
        match it with
        | L s ->
          if Hashtbl.mem tbl s then failwith ("duplicate label " ^ s);
          Hashtbl.replace tbl s pc;
          pc
        | I _ -> pc + 1)
      0 items
  in
  let lookup s = try Hashtbl.find tbl s with Not_found -> failwith ("no label " ^ s) in
  List.filter_map (function L _ -> None | I f -> Some (f lookup)) items

let i w = I (fun _ -> w)
let br_high p l = I (fun f -> Engine.branch_cond ~pin:p ~branch_if_high:true ~target:(f l))
let br_low p l = I (fun f -> Engine.branch_cond ~pin:p ~branch_if_high:false ~target:(f l))
let jump l = I (fun f -> Engine.branch_flag ~flag:7 ~branch_if_set:false ~target:(f l))
let wait n = i (Engine.wait_edge ~pin:7 ~falling:true ~payload:n)

(* The word µE0 pushes for a stuff bit instead of a status word: a capture
   record on pin 5, bits 15..13 = 101 (a status word has bit 13 clear while
   fewer than 32 bytes have arrived; the end marker, pin 7, is 111). *)
let stuff_mark = i (Engine.capture ~pin:5)

(* [with_pad:false] skips the six alignment bits, [stuff_marks:false] pushes
   a status word for stuff bits too: the checks that each is needed *)
let phys_items_with ~with_pad ?(stuff_marks = true) () =
  (* One state per bit, named by the run of equal bits so far on the line:
     s<level>_<n>, n = 1..4 equal bits; u<level> after five (the next bit is
     a stuff bit if it differs); r6 after six recessive (a seventh ends the
     frame); d6 after six or more dominant (an error flag). Every bit pushes
     one word at its end, so µE1 can time the ACK slot by counting words; a
     stuff bit's word is [stuff_mark], so µE1 can also count exactly the
     frame's own bits (an extended frame's CRC ends four bits after a byte
     boundary, and a stuff bit may fall among those four). *)
  let st l n = if n >= 5 then Printf.sprintf "u%d" l else Printf.sprintf "s%d_%d" l n in
  let bit_state lab ~(on1 : string * bool) ~(on0 : string * bool) =
    let push stuffed = if stuffed && stuff_marks then stuff_mark else i Engine.pipe_status in
    let z = lab ^ "_z" in
    [ L lab
    ; i (Engine.pipe_bit_sync ~pin:rx)
    ; br_low rx z
    ; wait 40 (* to the end of the bit *)
    ; push (snd on1)
    ; jump (fst on1)
    ; L z
    ; wait 40
    ; push (snd on0)
    ; jump (fst on0)
    ]
  in
  let runs =
    List.concat_map
      (fun l ->
        List.concat_map
          (fun n ->
            let same = (st l (n + 1), false) and other = (st (1 - l) 1, false) in
            if l = 1 then bit_state (st l n) ~on1:same ~on0:other else bit_state (st l n) ~on1:other ~on0:same)
          [ 1; 2; 3; 4 ])
      [ 1; 0 ]
  in
  let states =
    runs
    @ bit_state "u1" ~on1:("r6", false) ~on0:(st 0 1, true) (* a 0 here is a stuff bit *)
    @ bit_state "u0" ~on1:(st 1 1, true) ~on0:("d6", false) (* a 1 here is a stuff bit *)
    @ bit_state "r6" ~on1:("eof", false) ~on0:(st 0 1, false)
    @ bit_state "d6" ~on1:(st 1 1, false) ~on0:("d6", false)
  in
  List.map (fun p -> i (Engine.emit_state ~pin:p ~level:false)) outs
  (* bus integration at go: 11 recessive bit times in a row *)
  @ [ L "boot" ]
  @ List.concat (List.init 11 (fun _ -> [ wait (bit_t - 2); br_low rx "boot" ]))
  @ [ L "idle"; i (Engine.pipe_ctrl_ext ~reset:true ()) (* also arms the clock recovery *) ]
  @ (if with_pad then
       List.concat_map
         (fun b -> [ i (Engine.emit_state ~pin:pad ~level:(b = 1)); wait 5; i (Engine.pipe_bit ~pin:pad) ])
         pad_bits
     else [])
  @ [ i (Engine.pipe_bit_sync ~pin:rx) (* SOF: the clock starts at its edge *); jump (st 0 1) ]
  @ states
  (* seven recessive bits: the frame is over *)
  @ [ L "eof"; br_high commit "apply"
    ; i (Engine.capture ~pin:7) (* end marker for µE1 *)
    ; i (Engine.emit_tx ~pin:pad ()) (* drop the parked byte *)
    ; i (Engine.pipe_ctrl_ext ~tx_reset:true ())
    ; jump "idle"
    ; L "apply"
    ; i (Engine.capture ~pin:7)
    ; i (Engine.emit_tx ~pin:pad ()) (* bit 7 of byte 3 is DLC0 *) ]
  @ List.map (fun p -> i (Engine.emit_tx ~pin:p ())) outs
  @ [ i (Engine.pipe_ctrl_ext ~tx_reset:true ()); jump "idle" ]

let phys_prog = assemble (phys_items_with ~with_pad:true ())

let pb_one b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:true ~target:(f l))
let pb_zero b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:false ~target:(f l))
let pop = i Protocol_engine.fifo_pop_instr
let pemit p v = i (Protocol_engine.emit_state ~pin:p ~level:v)

(* µE1. Words: bit 15 clear = a data byte; bit 15 and 14 set = µE0's end
   marker (a capture record on pin 7); else a status word. *)
let protocol_items =
  let n = ref 0 in
  let fresh s =
    incr n;
    Printf.sprintf "%s_%d" s !n
  in
  (* wait for the next data byte; an end marker first means the frame was cut short *)
  let next_byte ~abort =
    let l = fresh "nb" and got = fresh "got" in
    [ L l; pop; pb_zero 15 got; pb_one 14 abort; pb_one 15 l; L got ]
  in
  (* expected bit [b] of the current byte, else go to [miss] *)
  let expect b v miss = if v = 1 then pb_zero b miss else pb_one b miss in
  let id_bit k = (node_id lsr k) land 1 in
  (* everything after byte 2's ID check, for a matching ([m]) or other ID *)
  let tail m =
    let s x = Printf.sprintf "%s_%s" x (if m then "m" else "o") in
    (* r more bytes to come (the data after byte 3, and the CRC's last byte).
       r = 1 means no data byte at all (DLC 0, or a remote frame): byte 3 is
       DLC0 and CRC bits, never applied, so even a matching frame continues
       in the other-ID chain *)
    let after_b3 r =
      if r = 1 then Printf.sprintf "e1_o" else s (Printf.sprintf "e%d" r)
    in
    let group g =
      (* DLC3..1 = 0 g: n = 2g + DLC0 *)
      [ L (s (Printf.sprintf "g%d" g)) ]
      @ next_byte ~abort:(s "abort_np")
      @ [ i (Protocol_engine.tx_echo ()) (* park byte 3 *); pb_one 7 (after_b3 ((2 * g) + 2)); pb_zero 7 (after_b3 ((2 * g) + 1)) ]
    in
    [ L (s "b2"); pb_one 4 "ext" (* IDE: an extended frame *)
    ; pb_one 5 (s "rtr") (* a remote frame has a DLC but no data *)
    ; pb_one 2 (s "n8") (* DLC 8..15 = 8 bytes *)
    ; pb_one 1 (s "hi"); pb_one 0 (s "g1"); pb_zero 0 (s "g0")
    ; L (s "hi"); pb_one 0 (s "g3"); pb_zero 0 (s "g2") ]
    @ List.concat_map group [ 0; 1; 2; 3 ]
    @ [ L (s "n8") ] @ next_byte ~abort:(s "abort_np") @ [ i (Protocol_engine.tx_echo ()); pb_zero 15 (after_b3 9) ]
    @ [ L (s "rtr") ] @ next_byte ~abort:(s "abort_np") @ [ i (Protocol_engine.tx_echo ()); pb_zero 15 (after_b3 1) ]
    @ List.concat_map
        (fun r -> [ L (s (Printf.sprintf "e%d" r)) ] @ next_byte ~abort:(s "abort_p"))
        [ 9; 8; 7; 6; 5; 4; 3; 2; 1 ]
    (* the word after the last byte is the status at the end of the CRC *)
    @ [ pop; pb_zero 0 (s "wait_end") (* crc_ok *); pb_one 1 (s "wait_end") (* stuff error *)
      ; L (s "delim"); pop; pb_one 13 (s "delim") (* a stuff bit after the CRC *)
      ; pb_one 2 (s "delim") (* until a status with aligned low: the delimiter's *)
      ; pemit tx false (* ACK slot *); pop; pemit tx true ]
    @ (if m then [ pemit commit true ] else [])
    @ [ pb_one 15 (s "wait_end")
      ; L (s "abort_np"); i (Protocol_engine.tx_push 0xFF) (* one parked byte per frame, always *)
      ; pb_one 15 (s "done") ]
    @ [ L (s "abort_p"); pb_one 15 (s "done") ]
    @ [ L (s "wait_end"); pop; pb_zero 15 (s "wait_end"); pb_zero 14 (s "wait_end") ]
    @ [ L (s "done"); pemit commit false; pb_one 15 "top" ]
  in
  [ pemit tx true; pemit commit false; L "top" ]
  @ next_byte ~abort:"abort0"
  (* byte 0: six pad bits, SOF, ID10 *)
  @ [ expect 0 (id_bit 10) "o0" ]
  @ next_byte ~abort:"abort0"
  @ List.map (fun k -> expect (k - 2) (id_bit k) "o1") [ 9; 8; 7; 6; 5; 4; 3; 2 ]
  @ next_byte ~abort:"abort0"
  @ [ expect 7 (id_bit 1) "b2_o"; expect 6 (id_bit 0) "b2_o"; pb_one 15 "b2_m" (* never: fall into the matched tail *) ]
  @ [ pb_zero 15 "b2_m" ]
  @ tail true
  @ [ L "o0" ] @ next_byte ~abort:"abort0" @ [ L "o1" ] @ next_byte ~abort:"abort0" @ [ pb_zero 15 "b2_o" ]
  @ tail false
  (* An extended frame (any ID): checked and ACKed, never applied. Bytes 2..5
     hold ID bits, SRR, IDE, RTR, r1, r0 and the DLC (byte 5 bits 6..3);
     after byte 5 come n data bytes and one byte of CRC, and the CRC's last
     four bits follow: four more frame bits, counted on µE0's words with
     stuff bits' marks skipped. *)
  @ [ L "ext"; i (Protocol_engine.tx_push 0xFF) (* the parked byte, never committed *) ]
  @ next_byte ~abort:"abort_p_o" (* byte 3 *)
  @ next_byte ~abort:"abort_p_o" (* byte 4: ..., RTR, r1 *)
  @ [ pb_one 1 "x_rtr" ]
  @ next_byte ~abort:"abort_p_o" (* byte 5: r0, DLC, data *)
  @ [ pb_one 6 "x9" (* DLC 8..15 *)
    ; pb_one 5 "x_hi"; pb_one 4 "x_01"; pb_one 3 "x2"; pb_zero 3 "x1"
    ; L "x_01"; pb_one 3 "x4"; pb_zero 3 "x3"
    ; L "x_hi"; pb_one 4 "x_11"; pb_one 3 "x6"; pb_zero 3 "x5"
    ; L "x_11"; pb_one 3 "x8"; pb_zero 3 "x7"
    ; L "x_rtr" ]
  @ next_byte ~abort:"abort_p_o"
  @ [ pb_zero 15 "x1" (* a remote frame: no data, whatever its DLC *) ]
  @ List.concat_map (fun r -> [ L (Printf.sprintf "x%d" r) ] @ next_byte ~abort:"abort_p_o") [ 9; 8; 7; 6; 5; 4; 3; 2; 1 ]
  @ [ pop; pb_one 14 "done_o" (* the status of the bit that completed the last byte *) ]
  @ List.concat_map
      (fun k ->
        let l = Printf.sprintf "xb%d" k in
        [ L l; pop; pb_one 14 "done_o"; pb_one 13 l (* a stuff bit: not a frame bit *) ])
      [ 1; 2; 3; 4 ]
  @ [ pb_zero 0 "wait_end_o" (* crc_ok after the CRC's last bit *); pb_one 1 "wait_end_o" (* stuff error *)
    ; L "x_delim"; pop; pb_one 14 "done_o"; pb_one 13 "x_delim" (* a stuff bit after the CRC *)
    ; pemit tx false (* ACK slot *); pop; pemit tx true; pb_one 15 "wait_end_o" ]
  @ [ L "abort0"; i (Protocol_engine.tx_push 0xFF); pb_one 15 "top" ]

let protocol_prog = assemble protocol_items

let profile =
  [ 0x2E (* stuffing (either polarity), CRC, MSB first *); 5; 14 (* CRC width 15 *); 0x99; 0x45
  ; seed land 0xFF; seed lsr 8; 0; 0 (* residue 0 *); 0; 0; 0; 0; 0; 0; 0
  ; 0x11 (* clock recovery on RX, gain shift 1 *); 0; bit_t; 0 (* period 100 cycles *)
  ; bit_t / 4 (* window *); 0x09 (* learn the period, shift 4 *); 0; 0 ]

let cfg_bytes = profile @ [ (1 lsl pad) lor (1 lsl commit) ]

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

(* ---- the independent CAN transmitter ---- *)
let bits_of v n = List.init n (fun k -> (v lsr (n - 1 - k)) land 1)

let stuff bits =
  let out = ref [] and run = ref 0 and last = ref (-1) in
  List.iter
    (fun b ->
      out := b :: !out;
      if b = !last then incr run
      else begin
        run := 1;
        last := b
      end;
      if !run = 5 then begin
        let s = 1 - b in
        out := s :: !out;
        last := s;
        run := 1
      end)
    bits;
  List.rev !out

type frame = {
  id : int;
  rtr : bool;
  ext : bool; (* send IDE = 1 (an extended frame's header) *)
  data : int list;
  flip : int option; (* flip this unstuffed bit after the CRC is computed: a corrupted frame *)
  abort_at : int option; (* send an error frame (6 dominant) at this line bit instead *)
}

let frame ?(rtr = false) ?(ext = false) ?flip ?abort_at id data = { id; rtr; ext; data; flip; abort_at }

(* the line bits up to and including the CRC (stuffed), and the unstuffed count *)
let rec frame_line f = stuff (frame_bits f)

(* the frame's own bits, SOF through the CRC, before stuffing *)
and frame_bits f =
  let dlc = List.length f.data in
  let head =
    [ 0 ] @ bits_of f.id 11 @ [ (if f.rtr then 1 else 0); (if f.ext then 1 else 0); 0 ] @ bits_of dlc 4
  in
  let head =
    if f.ext then
      (* extended: SOF, ID-A, SRR = 1, IDE = 1, ID-B (18), RTR, r1, r0, DLC *)
      [ 0 ] @ bits_of (f.id lsr 18) 11 @ [ 1; 1 ] @ bits_of f.id 18 @ [ (if f.rtr then 1 else 0); 0; 0 ] @ bits_of dlc 4
    else head
  in
  let body = head @ List.concat_map (fun b -> bits_of b 8) (if f.rtr then [] else f.data) in
  let crc = List.fold_left crc_step 0 body in
  let all = body @ bits_of crc 15 in
  match f.flip with Some k -> List.mapi (fun j b -> if j = k then 1 - b else b) all | None -> all

(* An extended frame's CRC ends four frame bits after a byte boundary (with
   the six alignment bits: 6 + 54 + 8n). True if the sender puts a stuff bit
   among those four bits, where only µE0's stuff marks let µE1 count them. *)
let stuffed_crc_tail f =
  let bits = frame_bits f in
  let u = List.length bits in
  let c = ref 0 and run = ref 0 and last = ref (-1) and hit = ref false in
  List.iter
    (fun b ->
      incr c;
      if b = !last then incr run
      else begin
        run := 1;
        last := b
      end;
      if !run = 5 then begin
        (* a stuff bit after frame bit !c *)
        if f.ext && !c >= u - 4 && !c <= u - 1 then hit := true;
        last := 1 - b;
        run := 1
      end)
    bits;
  !hit

type obs = {
  acked : bool list; (* per frame: the bus was dominant at the ACK slot's sample point *)
  outputs : int list; (* per frame: pins 7..4 after it (bit p = pin p), -1 if any undriven *)
  ack_window_ok : bool; (* the chip drove TX dominant only inside ACK slots *)
  commit_pad : bool; (* the looped pins' pads were ever driven *)
  checksum_ok : bool;
}

let run ?(phys_prog = phys_prog) ?(offset = 0.0) ?(jitter = 0) frames =
  let sim = Vcd_env.wrap "can" (Sim.create tt_um_dual) in
  let inputs = Cyclesim.inputs sim and outputs = Cyclesim.outputs sim in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let tbit = Float.of_int bit_t *. (1.0 +. offset) in
  let node_tx = ref 1 and chip_tx = ref 1 in
  let rng = Random.State.make [| 7 |] in
  let ack_window_ok = ref true and commit_pad = ref false in
  let allowed = ref false in
  let cycle () =
    let bus = !node_tx land !chip_tx in
    inputs.uio_in := Bits.of_int ~width:8 (bus lsl rx);
    Cyclesim.cycle sim;
    let oe = Bits.to_int !(outputs.uio_oe) and out = Bits.to_int !(outputs.uio_out) in
    chip_tx := if (oe lsr tx) land 1 = 1 && (out lsr tx) land 1 = 0 then 0 else 1;
    if (oe lsr pad) land 1 = 1 || (oe lsr commit) land 1 = 1 then commit_pad := true;
    if !chip_tx = 0 && not !allowed then ack_window_ok := false
  in
  let t = ref 0.0 and now = ref 0 in
  (* hold the bus at [level] for one bit and return the bus level at 75%
     (the sample point). [allow f]: the chip may drive dominant at fraction
     f of this bit (its ACK may start up to 10% of a bit early and end up to
     10% late; nowhere else). *)
  let send_bit ?(allow = fun _ -> false) level =
    let start = !t in
    t := !t +. tbit;
    let j = if jitter > 0 then Random.State.int rng ((2 * jitter) + 1) - jitter else 0 in
    let edge_end = int_of_float !t + j in
    let sample_at = int_of_float (start +. (0.75 *. tbit)) in
    let seen = ref 1 in
    node_tx := level;
    while !now < edge_end do
      allowed := allow ((Float.of_int !now -. start) /. tbit);
      cycle ();
      if !now = sample_at then seen := !node_tx land !chip_tx;
      incr now
    done;
    !seen
  in
  let idle n = for _ = 1 to n do ignore (send_bit 1) done in
  let read_outs () =
    let oe = Bits.to_int !(outputs.uio_oe) and out = Bits.to_int !(outputs.uio_out) in
    if List.for_all (fun p -> (oe lsr p) land 1 = 1) outs then out land 0xF0 else -1
  in
  idle 20 (* bus integration *);
  let acked = ref [] and outputs_after = ref [] in
  List.iter
    (fun f ->
      let line = frame_line f in
      (match f.abort_at with
       | Some k ->
         List.iteri (fun j b -> if j < k then ignore (send_bit b)) line;
         for _ = 1 to 6 do ignore (send_bit 0) done;
         idle 8 (* error delimiter *);
         acked := false :: !acked
       | None ->
         List.iter (fun b -> ignore (send_bit b)) line;
         ignore (send_bit ~allow:(fun f -> f >= 0.9) 1) (* CRC delimiter *);
         let a = send_bit ~allow:(fun _ -> true) 1 (* ACK slot *) in
         acked := (a = 0) :: !acked;
         ignore (send_bit ~allow:(fun f -> f < 0.1) 1) (* ACK delimiter *);
         idle 7 (* EOF *));
      idle 3 (* intermission *);
      outputs_after := read_outs () :: !outputs_after)
    frames;
  idle 30;
  {
    acked = List.rev !acked;
    outputs = List.rev !outputs_after;
    ack_window_ok = !ack_window_ok;
    commit_pad = !commit_pad;
    checksum_ok;
  }

let () =
  Printf.printf "=== CAN node (ID 0x%03X, 500 kbit/s) through tt_um_dual's real pins ===\n" node_id;
  Printf.printf "  program: uE0 %d words, uE1 %d words, %d config bytes; CRC seed 0x%04X\n"
    (List.length phys_prog) (List.length protocol_prog) (List.length cfg_bytes) seed;
  let ok = ref true in
  let check name c =
    Printf.printf "  %-70s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let show r =
    Printf.printf "    acked:   %s\n    outputs: %s\n"
      (String.concat " " (List.map (fun a -> if a then "A" else "-") r.acked))
      (String.concat " " (List.map (fun o -> if o < 0 then "--" else Printf.sprintf "%02x" o) r.outputs))
  in
  (* every DLC 0..8, matching and other IDs, a remote frame, back to back *)
  let frames =
    [ frame node_id [ 0xA5 ]
    ; frame 0x7FF [ 0x0F; 0x11 ] (* another ID: ACKed, outputs unchanged *)
    ; frame node_id [ 0x30; 0xFF; 0x00 ]
    ; frame 0x000 []
    ; frame node_id [ 0xC3; 1; 2; 3; 4; 5; 6; 7 ]
    ; frame node_id [] (* DLC 0: no data byte, outputs unchanged *)
    ; frame ~rtr:true node_id [] (* remote frame *)
    ; frame ~rtr:true node_id [ 0; 0; 0; 0 ] (* remote frame, DLC 4: still no data bytes *)
    ; frame 0x122 [ 0xFF; 0xFF; 0xFF; 0xFF ]
    ; frame node_id [ 0x5A; 0x00; 0x00; 0x00; 0x00 ]
    ; frame node_id [ 0x96; 9; 9; 9; 9; 9 ]
    ; frame node_id [ 0x00; 0; 0; 0; 0; 0; 0 ]
    ; frame node_id [ 0xF0; 0xF0 ]
    ]
  in
  let r = run frames in
  show r;
  check "load checksum (25 config bytes incl. the loopback mask)" r.checksum_ok;
  check "every frame ACKed (DLC 0..8, other IDs, remote frame, back to back)" (List.for_all Fun.id r.acked);
  check "outputs follow data byte 0 bits 7..4 of ID 0x123 frames only"
    (r.outputs = [ 0xA0; 0xA0; 0x30; 0x30; 0xC0; 0xC0; 0xC0; 0xC0; 0xC0; 0x50; 0x90; 0x00; 0xF0 ]);
  check "TX dominant only in ACK slots" r.ack_window_ok;
  check "the looped PAD and COMMIT pins never drive their pads" (not r.commit_pad);

  (* corrupted frames: a flipped bit (the sender's CRC no longer matches) *)
  let r =
    run
      [ frame node_id [ 0x60 ]
      ; frame ~flip:30 node_id [ 0xF0; 0x12 ] (* a data bit *)
      ; frame ~flip:8 node_id [ 0xF0 ] (* an ID bit *)
      ; frame ~flip:40 0x555 [ 0xF0; 0x12 ] (* a CRC bit *)
      ; frame node_id [ 0x90 ]
      ]
  in
  show r;
  check "corrupted frames are not ACKed, the good ones around them are"
    (r.acked = [ true; false; false; false; true ]);
  check "a corrupted frame never reaches the outputs" (r.outputs = [ 0x60; 0x60; 0x60; 0x60; 0x90 ]);
  check "TX dominant only in ACK slots (corrupted frames)" r.ack_window_ok;

  (* an error frame cuts a frame short; the node carries on *)
  let r =
    run
      [ frame ~abort_at:25 node_id [ 0x10; 0x20 ]
      ; frame node_id [ 0x30 ]
      ; frame ~ext:true ~abort_at:45 0x1234567 [ 0xF0; 0x0F ]
      ; frame node_id [ 0xE0 ]
      ]
  in
  show r;
  check "after error frames (in a standard and an extended frame) the node carries on"
    (r.acked = [ false; true; false; true ] && r.outputs = [ 0x00; 0x30; 0x30; 0xE0 ]);
  check "TX dominant only in ACK slots (error frames)" r.ack_window_ok;

  (* extended (29-bit) frames: every DLC, remote frames, one whose 11-bit
     base is 0x123 (it must not drive the outputs), corrupted ones *)
  let ext_frames =
    [ frame ~ext:true 0x1234567 [ 0xF0 ]
    ; frame ~ext:true 0x0000000 []
    ; frame ~ext:true 0x1FFFFFFF [ 0xFF; 0xFF ]
    ; frame ~ext:true (node_id lsl 18) [ 0x50; 1; 2 ] (* base ID 0x123, but extended *)
    ; frame ~ext:true 0x0ABCDEF [ 1; 2; 3; 4 ]
    ; frame ~ext:true 0x1555555 [ 0; 0; 0; 0; 0 ]
    ; frame ~ext:true 0x0AAAAAA [ 0xFF; 0; 0xFF; 0; 0xFF; 0 ]
    ; frame ~ext:true 0x1F0F0F0 [ 7; 7; 7; 7; 7; 7; 7 ]
    ; frame ~ext:true 0x0123456 [ 0x11; 0x22; 0x33; 0x44; 0x55; 0x66; 0x77; 0x88 ]
    ; frame ~ext:true ~rtr:true 0x1234567 [] (* remote *)
    ; frame ~ext:true ~rtr:true 0x1234567 [ 0; 0; 0 ] (* remote, DLC 3 *)
    ; frame node_id [ 0xD0 ] (* a standard frame between them still applies *)
    ; frame ~ext:true ~flip:20 0x1234567 [ 0xF0 ] (* an extended ID bit *)
    ; frame ~ext:true ~flip:42 0x1234567 [ 0xF0; 1 ] (* a data bit *)
    ; frame ~ext:true ~flip:60 0x1234567 [ 0xF0; 1 ] (* a CRC bit *)
    ; frame ~ext:true ~flip:36 0x1234567 [ 0xF0; 1 ] (* a DLC bit *)
    ; frame node_id [ 0x20 ]
    ]
  in
  let r = run ext_frames in
  show r;
  check "extended frames: every good one ACKed (DLC 0..8, remote), corrupted ones not"
    (r.acked = List.map (fun f -> f.flip = None) ext_frames);
  check "extended frames never drive the outputs (not even base ID 0x123)"
    (r.outputs = [ 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00; 0xD0; 0xD0; 0xD0; 0xD0; 0xD0; 0x20 ]);
  check "TX dominant only in ACK slots (extended frames)" r.ack_window_ok;

  (* a sender off by +-0.5% (CAN's oscillator budget) with 3 cycles of jitter *)
  let some =
    [ frame node_id [ 0x70; 1; 2; 3; 4; 5; 6; 7 ]; frame 0x2AA [ 0x55; 0xAA ]
    ; frame ~ext:true 0x0F0F0F0 [ 0; 0xFF; 0; 0xFF; 0; 0xFF; 0; 0xFF ]; frame node_id [ 0xB0 ] ]
  in
  List.iter
    (fun off ->
      let r = run ~offset:off ~jitter:3 some in
      check
        (Printf.sprintf "sender %+.1f%%, 3 cycles of jitter: all ACKed, outputs right" (off *. 100.0))
        (List.for_all Fun.id r.acked && r.outputs = [ 0x70; 0x70; 0x70; 0xB0 ] && r.ack_window_ok))
    [ -0.005; 0.005 ];

  (* 160 random frames: a third extended, of the standard ones half to
     0x123; DLC 0..8, data biased to 0x00/0xFF (long stuffing runs, stuff
     bits right after the CRC and among an extended CRC's last four bits),
     one in five with a flipped data or CRC bit *)
  let rng = Random.State.make [| 2027 |] in
  let byte () = match Random.State.int rng 4 with 0 -> 0x00 | 1 -> 0xFF | _ -> Random.State.int rng 256 in
  let frames, expect =
    List.split
      (List.init 160 (fun _ ->
           let ext = Random.State.int rng 3 = 0 in
           let id =
             if ext then Random.State.int rng 0x20000000
             else if Random.State.bool rng then node_id
             else Random.State.int rng 0x800
           in
           let n = Random.State.int rng 9 in
           let data = List.init n (fun _ -> byte ()) in
           let bad = Random.State.int rng 5 = 0 && n > 0 in
           (* bits 0..18 (39 extended) are the header; flip in the data or CRC only *)
           let hdr = if ext then 39 else 19 in
           let flip = if bad then Some (hdr + Random.State.int rng ((8 * n) + 15)) else None in
           (frame ~ext ?flip id data, ((if ext then -1 else id), data, bad))))
  in
  let r = run ~jitter:2 frames in
  let out = ref 0 in
  let want_outs =
    List.map
      (fun (id, data, bad) ->
        (match data with d :: _ when id = node_id && not bad -> out := d land 0xF0 | _ -> ());
        !out)
      expect
  in
  let bads = List.length (List.filter (fun (_, _, b) -> b) expect) in
  (* frames whose line ends with a stuff bit after the CRC: unstuffing the
     whole line gives one bit fewer than unstuffing all but its last bit *)
  let unstuffed_len line =
    let n = ref 0 and run = ref 0 and last = ref (-1) and skip = ref false in
    List.iter
      (fun b ->
        if !skip then begin
          skip := false;
          last := b;
          run := 1
        end
        else begin
          incr n;
          if b = !last then incr run
          else begin
            run := 1;
            last := b
          end;
          if !run = 5 then skip := true
        end)
      line;
    !n
  in
  let tail_stuffed =
    List.length
      (List.filter
         (fun f ->
           let l = frame_line f in
           unstuffed_len l = unstuffed_len (List.filteri (fun k _ -> k < List.length l - 1) l))
         frames)
  in
  Printf.printf "  random frames ending in a stuff bit after the CRC: %d\n" tail_stuffed;
  check "the random set includes frames with a stuff bit after the CRC" (tail_stuffed > 0);
  check
    (Printf.sprintf "160 random frames (%d corrupted, %d extended): exactly the good ones ACKed" bads
       (List.length (List.filter (fun f -> f.ext) frames)))
    (r.acked = List.map (fun (_, _, b) -> not b) expect);
  check "160 random frames: outputs follow the good standard ID 0x123 frames only" (r.outputs = want_outs);
  check "160 random frames: TX dominant only in ACK slots" r.ack_window_ok;
  let tail4 = List.filter (fun f -> f.flip = None && stuffed_crc_tail f) frames in
  Printf.printf "  good extended frames with a stuff bit among the CRC's last four bits: %d\n" (List.length tail4);
  check "the random set includes extended frames with a stuff bit in the CRC's last four bits" (List.length tail4 >= 3);
  (* without the stuff marks µE1 counts a stuff bit as a frame bit there and
     checks the CRC one bit early *)
  let r = run ~phys_prog:(assemble (phys_items_with ~with_pad:true ~stuff_marks:false ())) tail4 in
  show r;
  check "without the stuff marks those frames are not ACKed (the marks are needed)" (not (List.exists Fun.id r.acked));

  (* without the six alignment bits the CRC ends mid-byte: nothing is ACKed *)
  let r = run ~phys_prog:(assemble (phys_items_with ~with_pad:false ())) [ frame node_id [ 0xA5 ]; frame 0x100 [ 1; 2 ] ] in
  show r;
  check "without the alignment bits no frame is ACKed (they are needed)" (not (List.exists Fun.id r.acked));

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
