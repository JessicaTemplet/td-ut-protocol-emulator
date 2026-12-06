open Hardcaml
open Tt_core

(* 10 Mbit Ethernet TRANSMIT through tt_um_dual's real pins.

   µE1 pushes a frame (preamble, start-of-frame delimiter, 60 bytes) into
   the transmit FIFO; ONE µE0 instruction (EMIT_TX run, differential on
   uio 0/1) sends all of it as a Manchester line, appends the CRC-32 and
   finishes with the line high and its complement low from the last bit
   boundary on (the start of 10BASE-T's TP_IDL); the program holds that
   for 3 bit times and releases both pins.

   The line is built on a half-clock grid (manchester_tx.ml): each clock
   carries a first-half and a second-half level, and a falling-edge
   register puts the second one on the pin. Cyclesim treats every
   register as rising edge, so this bench reads the two half-cycle levels
   (registers `mtx_a`, `mtx_b`) instead of the pin while the frame is
   going out; the real double-edge pin is checked on the Verilog in
   cocotb. Everything else (before, after, output enables, flags) is read
   at the pins.

   Checked against references written here, not taken from the design:
   - a Manchester decoder that requires every bit cell to be exactly P
     half-cycles of the complement, then P of the bit (so the mid-bit edge
     sits exactly in the middle, on the half-clock grid), IEEE 802.3
     polarity (a 1 goes low to high);
   - a bitwise CRC-32 (checked against the standard check value of
     "123456789") for the frame check sequence the hardware appends.
   Also: bit periods 4, 5 (10 Mbit/s at 50 MHz) and 7; a profile with no
   CRC; and a µE1 that falls behind (the frame stops, the underrun flag
   is set). *)

let tx_pin = 0
let done_pin = 3
let underrun_pin = 4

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

(* half-cycle levels -> bytes, or the index of the first malformed cell *)
let decode ~p halves =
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
  (bytes bits, n, !bad, Array.length h mod (2 * p))

(* ---- the program ---- *)
let cfg ~p ~crc =
  [ (if crc then 0xD8 else 0); 0; (if crc then 0x8F else 0); 0x20; 0x83; 0xFF; 0xFF; 0xE3; 0x20; 0xB8; 0xED; 0xFF
  ; 0xFF; 0xBB; 0xDE; 0; 0; 0; p; 0; 0; 0; 0; 0 ]

let phys ~p =
  Engine.
    [ release_pin ~pin:6
    ; pipe_ctrl_ext ~tx_reset:true ()
    ; emit_tx_run ~differential:true ~pin:tx_pin ()
    ; branch_flag ~flag:flag_tx_underrun ~branch_if_set:false ~target:5
    ; emit_state ~pin:underrun_pin ~level:true
    ; wait_edge ~pin:7 ~falling:true ~payload:(3 * p)
    ; release_pin ~pin:tx_pin
    ; release_pin ~pin:(tx_pin + 1)
    ; emit_state ~pin:done_pin ~level:true
    ; wait_edge ~pin:7 ~falling:true ~payload:0
    ]

let protocol ~last bytes =
  let n = List.length bytes in
  List.mapi (fun k b -> Protocol_engine.tx_push ~last:(last && k = n - 1) b) bytes
  @ [ Protocol_engine.fifo_pop_instr ]

module Sim = Cyclesim.With_interface (I) (O)

let failures = ref 0
let check name ok =
  Printf.printf "  %-74s %s\n" name (if ok then "ok" else "FAIL");
  if not ok then incr failures

let lo x = x land 0xFF
let hi x = (x lsr 8) land 0xFF
let bit x k = (x lsr k) land 1

type result =
  { halves : int list
  ; active_cycles : int
  ; oe_before : int (* uio_oe bits 0,1 before the frame *)
  ; after_level : int (* pin 0 level / oe the cycle after the run *)
  ; after_pair : int
  ; after_oe : int
  ; released : bool
  ; held : int (* cycles TX stayed high, TX- low, both driven, after the run *)
  ; held_ok : bool (* and nothing else on the pair until the release *)
  ; done_ : bool
  ; underrun : bool
  }

let run ~p ~crc ~last bytes =
  let sim = Sim.create ~config:Cyclesim.Config.trace_all tt_um_dual in
  let reg name =
    match Cyclesim.lookup_reg_by_name sim name with
    | Some r -> r
    | None ->
      let names =
        (Cyclesim.traced sim).Cyclesim.Traced.internal_signals
        |> List.concat_map (fun (s : Cyclesim.Traced.internal_signal) -> s.mangled_names)
        |> List.filter (fun n -> String.length n >= 3 && String.sub n 0 3 = "mtx")
      in
      failwith ("no register " ^ name ^ "; have: " ^ String.concat " " names)
  in
  let r_active = reg "mtx_active" and r_b = reg "mtx_b" in
  (* the first-half register itself is unused downstream (the pin takes its
     next value), so it is optimized away; the bench reads that next value *)
  let n_a =
    match Cyclesim.lookup_node_by_name sim "mtx_a_next" with
    | Some n -> n
    | None -> failwith "no node mtx_a_next"
  in
  let get r = Cyclesim.Reg.to_int r in
  let prev_a = ref 0 in
  let inputs = Cyclesim.inputs sim and outputs = Cyclesim.outputs sim in
  let cycle () = Cyclesim.cycle sim in
  let settle () = for _ = 1 to 3 do cycle () done in
  let set ~cfg_sel ~engine_sel ~go ~byte_sel ~strobe =
    inputs.uio_in
    := Bits.of_int ~width:8
         ((cfg_sel lsl 4) lor (engine_sel lsl 3) lor (go lsl 2) lor (byte_sel lsl 1) lor strobe)
  in
  inputs.ena := Bits.vdd;
  inputs.rst_n := Bits.gnd;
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
  pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:0;
  List.iter (fun data -> pulse ~cfg_sel:1 ~engine_sel:0 ~byte_sel:0 ~data) (cfg ~p ~crc);
  List.iter
    (fun w ->
      pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:0 ~data:(lo w);
      pulse ~cfg_sel:0 ~engine_sel:0 ~byte_sel:1 ~data:(hi w))
    (phys ~p);
  List.iter
    (fun w ->
      pulse ~cfg_sel:0 ~engine_sel:1 ~byte_sel:0 ~data:(lo w);
      pulse ~cfg_sel:0 ~engine_sel:1 ~byte_sel:1 ~data:(hi w))
    (protocol ~last bytes);
  let oe_before = Bits.to_int !(outputs.uio_oe) land 3 in
  set ~cfg_sel:0 ~engine_sel:0 ~go:1 ~byte_sel:0 ~strobe:0;
  settle ();
  set ~cfg_sel:0 ~engine_sel:0 ~go:0 ~byte_sel:0 ~strobe:0;
  let halves = ref [] and active_cycles = ref 0 and was_active = ref false in
  let after = ref None in
  let released = ref false and early = ref false in
  let held = ref 0 and held_ok = ref true in
  let limit = 100 + ((List.length bytes + 8) * 8 * p) in
  for _ = 1 to limit do
    cycle ();
    let act = get r_active = 1 in
    (* node values are as evaluated before the clock edge, so the next
       value read now is what the register took at this edge *)
    prev_a := Cyclesim.Node.to_int n_a;
    if act then begin
      incr active_cycles;
      halves := get r_b :: !prev_a :: !halves
    end;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    if act && bit oe done_pin = 1 then early := true;
    if !was_active && (not act) && !after = None then after := Some (bit out tx_pin, bit out (tx_pin + 1), oe land 3);
    if !after <> None && oe land 3 = 0 then released := true;
    if !after <> None && (not !released) && (not act) && oe land 3 = 3 then begin
      if bit out tx_pin = 1 && bit out (tx_pin + 1) = 0 then incr held else held_ok := false
    end;
    was_active := act
  done;
  let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
  let lv, pr, aoe = Option.value !after ~default:(-1, -1, -1) in
  { halves = List.rev !halves
  ; active_cycles = !active_cycles
  ; oe_before
  ; after_level = lv
  ; after_pair = pr
  ; after_oe = aoe
  ; released = !released
  ; held = !held
  ; held_ok = !held_ok
  ; done_ = bit oe done_pin = 1 && bit out done_pin = 1 && not !early
  ; underrun = bit oe underrun_pin = 1 && bit out underrun_pin = 1
  }

let () =
  Printf.printf "=== 10 Mbit Ethernet TX through tt_um_dual's real pins ===\n";
  check "bench CRC-32 of \"123456789\" is 0xCBF43926"
    (crc32 (List.init 9 (fun k -> Char.code "123456789".[k])) = 0xCBF43926);
  let frame = preamble @ body in
  let want = frame @ fcs body in
  List.iter
    (fun p ->
      let r = run ~p ~crc:true ~last:true frame in
      let got, nbits, bad, rest = decode ~p r.halves in
      let tag = Printf.sprintf "P=%d%s:" p (if p = 5 then " (10 Mbit/s at 50 MHz)" else "") in
      (match bad with
       | Some k when Sys.getenv_opt "ETHTX_DEBUG" <> None ->
         let h = Array.of_list r.halves in
         Printf.printf "    bad cell %d of %d (rest %d):" k nbits rest;
         for m = max 0 ((2 * p * k) - (2 * p)) to min (Array.length h - 1) ((2 * p * (k + 2)) - 1) do
           if m mod (2 * p) = 0 then print_string " |";
           print_int h.(m)
         done;
         print_newline ()
       | _ -> ());
      check (Printf.sprintf "%s every bit cell is P half-cycles of ~bit then P of bit" tag) (bad = None && rest = 0);
      check (Printf.sprintf "%s %d bits decode to preamble, SFD, frame and its CRC-32" tag nbits)
        (got = want && nbits = 8 * List.length want);
      check (Printf.sprintf "%s one instruction for the frame: %d clocks = P per bit" tag r.active_cycles)
        (r.active_cycles = p * 8 * List.length want);
      if p = 5 then begin
        check "pins released before the frame (both oe low)" (r.oe_before = 0);
        check "after the run: TX high, TX- low, both driven (TP_IDL)" (r.after_level = 1 && r.after_pair = 0 && r.after_oe = 3);
        check
          (Printf.sprintf "TP_IDL held (TX high, TX- low) for %d clocks, until the program lets go" r.held)
          (r.held_ok && r.held >= 3 * p);
        check "then both released, done flag up, no underrun" (r.released && r.done_ && not r.underrun)
      end)
    [ 5; 4; 7 ];
  (* no CRC in the profile: the frame ends with the data *)
  let r = run ~p:5 ~crc:false ~last:true frame in
  let got, _, bad, _ = decode ~p:5 r.halves in
  check "profile without a CRC: the data and nothing after it" (bad = None && got = frame);
  (* µE1 pushes 10 bytes and never marks the last one: the frame stops when
     the 11th is due, and the flag says why *)
  let short = List.init 10 (fun k -> 0x30 + k) in
  let r = run ~p:5 ~crc:true ~last:false short in
  let got, _, bad, _ = decode ~p:5 r.halves in
  check "underrun: the 10 bytes go out, then the frame stops" (bad = None && got = short);
  check "underrun: flag set, the program still ends the frame" (r.underrun && r.done_);
  Printf.printf "RESULT: %s\n" (if !failures = 0 then "PASS" else "FAIL");
  if !failures > 0 then exit 1
