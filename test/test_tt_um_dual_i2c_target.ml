open Hardcaml
open Tt_core

(* I2C target through tt_um_dual's real pins: a 6-bit I/O expander.

   Every earlier I2C program makes the chip the master. Here an external
   master addresses it, and the chip behaves like the common
   quasi-bidirectional I/O expanders (PCF8574 style) at 7-bit address
   0x20:
   - a write sets pins uio 7..2 from bits 7..2 of each data byte: a 0
     drives the pin low, a 1 releases it (pulled up, usable as an input);
   - a read returns the levels of uio 7..2 in bits 7..2 (bits 1..0 read
     0), sampled when the byte starts, so a released pin reads what the
     outside world drives;
   - any other address is not acknowledged, and the chip never touches
     SDA or SCL during that transaction.

   Nothing in the chip knows I2C target mode:
   - µE0 finds START (SDA falling while SCL is high) and follows the
     master's clock. On the first bit of each written byte it polls both
     lines, so a STOP or repeated START there is seen instead of a data
     bit, and tells µE1 with a status word (bit 15 set);
   - every ACK is decided by µE1. After the 8th bit µE0 holds SCL low
     (I2C clock stretching) and takes the ACK bit from the transmit pipe:
     µE1 pushes 0x00 (ACK) or 0xFF (NACK), and the pipe stalls until it
     does, so the master simply waits however long µE1 needs. A read
     byte is stretched the same way while µE1 relays the sampled pins;
   - µE1 compares the address, follows the R/W bit, and on a write sets
     the six pins itself (µE1 owns uio 7..2, µE0 owns SCL and SDA).

   The bench is an independent I2C master with open-drain lines and
   pull-ups that honours clock stretching, plus external switches on the
   I/O pins (open drain too: a pin reads low if either side pulls it).

   pins: uio 0 SCL, uio 1 SDA (both open drain, pulled up), uio 7..2 the
   I/O pins. *)

let scl = 0
let sda = 1
let address = 0x20
let io_pins = [ 7; 6; 5; 4; 3; 2 ]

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
let wait_fall p = i (Engine.wait_edge ~pin:p ~falling:true ~payload:0)
let wait_rise p = i (Engine.wait_edge ~pin:p ~falling:false ~payload:0)
let hold_scl = i (Engine.emit_state ~pin:scl ~level:false)
let free p = i (Engine.release_pin ~pin:p)
let marker = i Engine.pipe_status

(* the ACK bit, decided by µE1: hold SCL low, take the bit from the transmit
   pipe (stalls until µE1 pushed it), drop the rest of that byte, let SCL go,
   clock the 9th bit. [stretch:false] skips holding SCL: the check that the
   stretch is needed. *)
let ack_bit ~stretch ~on_nack =
  (if stretch then [ hold_scl ] else [])
  @ [ i (Engine.emit_tx ~open_drain:true ~pin:sda ())
    ; i (Engine.pipe_ctrl_ext ~tx_reset:true ())
    ; free scl
    ; wait_rise scl
    ]
  @ (match on_nack with Some l -> [ br_high sda l ] | None -> [])
  @ [ wait_fall scl ]

(* [read_stop:false] leaves out the STOP check on a read byte's first bit: the
   check that it is needed *)
let phys_items_with ~stretch ?(read_stop = true) () =
  [ free scl; free sda; L "idle"; wait_fall sda; br_low scl "idle" (* START: SDA fell with SCL high *)
  ; L "addr"; wait_fall scl ]
  @ List.concat (List.init 7 (fun _ -> [ wait_rise scl; i (Engine.shift_in ~pin:sda); wait_fall scl ]))
  @ [ wait_rise scl; i (Engine.shift_in_push ~pin:sda) (* address and R/W to µE1 *); br_high sda "a_rd"
    ; wait_fall scl ]
  @ ack_bit ~stretch ~on_nack:(Some "idle")
  @ [ free sda; jump "wb" ]
  @ [ L "a_rd"; wait_fall scl ]
  @ ack_bit ~stretch ~on_nack:(Some "idle")
  @ [ hold_scl; free sda (* our ACK ends *); jump "rb_sample" ]
  (* a written byte. First bit: SCL high, then either SCL falls (a data bit)
     or SDA changes (STOP if it rose, repeated START if it fell). *)
  @ [ L "wb"; wait_rise scl; i (Engine.shift_in ~pin:sda); br_high sda "w_hi"
    ; L "w_lo"; br_low scl "w_bits"; br_high sda "w_lo_chk"; jump "w_lo"
    ; L "w_lo_chk"; br_low scl "w_bits" (* SCL had fallen: a data change *); marker; jump "idle" (* STOP *)
    ; L "w_hi"; br_low scl "w_bits"; br_low sda "w_hi_chk"; jump "w_hi"
    ; L "w_hi_chk"; br_low scl "w_bits"; marker; jump "addr" (* repeated START *)
    ; L "w_bits" ]
  @ List.concat
      (List.init 7 (fun k ->
           [ wait_rise scl
           ; i (if k = 6 then Engine.shift_in_push ~pin:sda else Engine.shift_in ~pin:sda)
           ; wait_fall scl
           ]))
  @ ack_bit ~stretch ~on_nack:None
  @ [ free sda; jump "wb" ]
  (* a read byte: SCL held low while the pins are sampled and µE1 relays them *)
  @ [ L "rb"; hold_scl; L "rb_sample"
    ; i (Engine.wait_edge ~pin:scl ~falling:false ~payload:3) (* our SCL low reaches the input *) ]
  @ List.map (fun p -> i (Engine.shift_in ~pin:p)) io_pins
  @ [ i (Engine.shift_in ~pin:scl); i (Engine.shift_in_push ~pin:scl) (* bits 1..0: SCL, held low *)
    ; i (Engine.emit_tx ~open_drain:true ~pin:sda ()) (* bit 7, once µE1 has relayed the byte *)
    ; free scl ]
  (* bit 7's clock: a master that ACKed the previous byte and now sends STOP
     or a repeated START (instead of a NACK) changes SDA while SCL is high.
     If our bit 7 is a 1 the line is released and that is seen here; if it
     is a 0 we hold SDA low and no STOP can happen, as on any I2C target:
     the master's usual nine-clock bus recovery reaches the ACK slot, where
     we let go. *)
  @ (if not read_stop then [ wait_rise scl; wait_fall scl; jump "r_bits" ] else [])
  @ [ wait_rise scl; br_high sda "r_hi"
    ; L "r_lo"; br_low scl "r_bits"; br_high sda "r_lo_chk"; jump "r_lo"
    ; L "r_lo_chk"; br_low scl "r_bits"; i (Engine.pipe_ctrl_ext ~tx_reset:true ()); marker; jump "idle" (* STOP *)
    ; L "r_hi"; br_low scl "r_bits"; br_low sda "r_hi_chk"; jump "r_hi"
    ; L "r_hi_chk"; br_low scl "r_bits"; i (Engine.pipe_ctrl_ext ~tx_reset:true ()); marker; free sda; jump "addr" (* repeated START *)
    ; L "r_bits"; i (Engine.emit_tx ~open_drain:true ~pin:sda ()) ]
  @ List.concat (List.init 6 (fun _ -> [ wait_rise scl; wait_fall scl; i (Engine.emit_tx ~open_drain:true ~pin:sda ()) ]))
  @ [ wait_rise scl; wait_fall scl; free sda (* the master's ACK bit *)
    ; wait_rise scl; br_high sda "r_nack"; wait_fall scl; jump "rb"
    ; L "r_nack"; marker; jump "idle" (* the master is done reading *) ]

let phys_prog = assemble (phys_items_with ~stretch:true ())

let pb_one b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:true ~target:(f l))
let pb_zero b l = I (fun f -> Protocol_engine.branch_word ~bit:b ~branch_if_one:false ~target:(f l))
let pop = i Protocol_engine.fifo_pop_instr
let push b = i (Protocol_engine.tx_push b)

let protocol_items =
  [ L "top"; pop; pb_one 15 "top" (* a status word between transactions *) ]
  (* the 7-bit address is in bits 7..1 *)
  @ List.map
      (fun b -> if (address lsr (b - 1)) land 1 = 1 then pb_zero b "nack" else pb_one b "nack")
      [ 7; 6; 5; 4; 3; 2; 1 ]
  @ [ pb_one 0 "rd"; push 0x00 (* ACK the address: a write *)
    ; L "wloop"; pop; pb_one 15 "top" (* STOP or repeated START *); push 0x00 (* ACK the byte *) ]
  @ List.concat_map
      (fun p ->
        let r = Printf.sprintf "rel%d" p and n = Printf.sprintf "next%d" p in
        [ pb_one p r; i (Protocol_engine.emit_state ~pin:p ~level:false); pb_zero 15 n; L r
        ; i (Protocol_engine.release_pin ~pin:p); L n ])
      io_pins
  @ [ pb_zero 15 "wloop"
    ; L "rd"; push 0x00 (* ACK the address: a read *)
    ; L "rloop"; pop; pb_one 15 "top" (* the master NACKed: done *); i (Protocol_engine.tx_echo ())
    ; pb_zero 15 "rloop"
    ; L "nack"; push 0xFF; pb_zero 15 "top" ]

let protocol_prog = assemble protocol_items

(* profile 0: MSB first *)
let cfg_bytes = [ 0x20 ]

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

(* I2C timing in cycles at 50 MHz *)
type timing = { t_low : int; t_high : int; t_hold : int; t_su_sta : int; t_hd_sta : int; t_su_sto : int; t_buf : int }

(* Fast-mode (400 kHz) minimums, rounded up *)
let fast = { t_low = 65; t_high = 30; t_hold = 5; t_su_sta = 30; t_hd_sta = 30; t_su_sto = 30; t_buf = 65 }
let standard = { t_low = 235; t_high = 200; t_hold = 15; t_su_sta = 235; t_hd_sta = 200; t_su_sto = 200; t_buf = 235 }
(* Fast-mode Plus (1 MHz) *)
let fast_plus = { t_low = 25; t_high = 13; t_hold = 3; t_su_sta = 13; t_hd_sta = 13; t_su_sto = 13; t_buf = 25 }

exception Stuck

type bench = {
  step : unit -> unit;
  wait : int -> unit;
  scl_m : int ref;
  sda_m : int ref;
  ext : int ref; (* external switches on uio 7..2: bit p low pulls pin p low *)
  line : int -> int;
  sda_touched : bool ref; (* the chip drove SDA low *)
  stretch : int ref; (* cycles the chip held SCL low after the master released it *)
}

let make_bench ?(phys_prog = phys_prog) () =
  let sim = Sim.create tt_um_dual in
  let inputs = Cyclesim.inputs sim and outputs = Cyclesim.outputs sim in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let scl_m = ref 1 and sda_m = ref 1 and ext = ref 0xFF in
  let chip = ref 0xFF in
  let sda_touched = ref false and stretch = ref 0 in
  let line p =
    let m = if p = scl then !scl_m else if p = sda then !sda_m else 1 in
    m land ((!chip lsr p) land 1) land ((!ext lsr p) land 1)
  in
  let budget = ref 0 in
  let step () =
    let v = List.fold_left (fun a p -> a lor (line p lsl p)) 0 [ 0; 1; 2; 3; 4; 5; 6; 7 ] in
    inputs.uio_in := Bits.of_int ~width:8 v;
    Cyclesim.cycle sim;
    let oe = Bits.to_int !(outputs.uio_oe) and out = Bits.to_int !(outputs.uio_out) in
    (* a driven 1 is treated as released: the chip only ever pulls low *)
    chip := lnot (oe land lnot out) land 0xFF;
    if (!chip lsr sda) land 1 = 0 then sda_touched := true;
    incr budget;
    if !budget > 2_000_000 then raise Stuck
  in
  let wait n = for _ = 1 to n do step () done in
  ( checksum_ok,
    { step; wait; scl_m; sda_m; ext; line; sda_touched; stretch } )

(* the master. Every SCL release waits for the line to go high (stretching). *)
let scl_up b t =
  b.scl_m := 1;
  let n = ref 0 in
  while b.line scl = 0 do
    b.step ();
    incr n
  done;
  b.stretch := !(b.stretch) + !n;
  ignore t

let start b t =
  b.sda_m := 0;
  b.wait t.t_hd_sta;
  b.scl_m := 0;
  b.wait t.t_hold

(* SCL is low: put a bit on SDA, clock it, return SDA as sampled mid-high *)
let bit b t v =
  b.wait t.t_hold;
  b.sda_m := v;
  b.wait (t.t_low - t.t_hold);
  scl_up b t;
  b.wait (t.t_high / 2);
  let s = b.line sda in
  b.wait (t.t_high - (t.t_high / 2));
  b.scl_m := 0;
  s

let write_byte b t v =
  for k = 7 downto 0 do ignore (bit b t ((v lsr k) land 1)) done;
  bit b t 1 = 0 (* ACK *)

let read_byte b t ~ack =
  let v = ref 0 in
  for _ = 7 downto 0 do v := (!v lsl 1) lor bit b t 1 done;
  ignore (bit b t (if ack then 0 else 1));
  !v

let stop b t =
  b.wait t.t_hold;
  b.sda_m := 0;
  b.wait (t.t_low - t.t_hold);
  scl_up b t;
  b.wait t.t_su_sto;
  b.sda_m := 1;
  b.wait t.t_buf

let rep_start b t =
  b.wait t.t_hold;
  b.sda_m := 1;
  b.wait (t.t_low - t.t_hold);
  scl_up b t;
  b.wait t.t_su_sta;
  start b t

(* a write transaction: the ACK of the address and of each byte *)
let write ?(finish = true) b t addr bytes =
  start b t;
  let a = write_byte b t ((addr lsl 1) lor 0) in
  let acks = if a then List.map (write_byte b t) bytes else [] in
  if finish then stop b t;
  a :: acks

let read ?(already_started = false) b t addr n =
  if not already_started then start b t;
  let a = write_byte b t ((addr lsl 1) lor 1) in
  let r = if a then List.init n (fun k -> read_byte b t ~ack:(k < n - 1)) else [] in
  stop b t;
  (a, r)

(* the level each I/O pin shows (bit p) *)
let pins b = List.fold_left (fun a p -> a lor (b.line p lsl p)) 0 io_pins

let () =
  Printf.printf "=== I2C target (6-bit I/O expander at 0x%02X) through tt_um_dual's real pins ===\n" address;
  Printf.printf "  program: uE0 %d words, uE1 %d words, %d config bytes\n" (List.length phys_prog)
    (List.length protocol_prog) (List.length cfg_bytes);
  let ok = ref true in
  let check name c =
    Printf.printf "  %-68s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let scenario ?(in_spec = true) name t =
    let checksum_ok, b = make_bench () in
    b.wait 100;
    if name = "400 kHz" then check "load checksum" checksum_ok;
    (* power-up: every I/O pin released *)
    let up = pins b in
    let acks = write b t address [ 0b1010_1100 ] in
    let after1 = pins b in
    (* a read with the outside world pulling pin 7 low too *)
    b.ext := 0xFF land lnot (1 lsl 7);
    let ra, rv = read b t address 1 in
    b.ext := 0xFF;
    (* a different device's transaction: no ACK, SDA never driven, and the
       master never slowed (the chip may hold SCL low during the address ACK
       while µE1 decides, but only inside the master's own low phase) *)
    b.sda_touched := false;
    let s0 = !(b.stretch) in
    let other = write b t 0x50 [ 0x00; 0xFF; 0x5A ] in
    let other_r, _ = read b t 0x21 1 in
    let quiet = (not !(b.sda_touched)) && ((not in_spec) || !(b.stretch) = s0) in
    (* several bytes: pins follow each one, the last one stays *)
    let acks3 = write b t address [ 0xFF; 0x00; 0b0111_1100 ] in
    let after3 = pins b in
    (* write, then a repeated START and a 2-byte read, in one transaction *)
    let wa = write ~finish:false b t address [ 0b1100_0000 ] in
    rep_start b t;
    let ra2, rv2 = read ~already_started:true b t address 2 in
    let after4 = pins b in
    (* a STOP straight after the address *)
    let empty = write b t address [] in
    let ra5, rv5 = read b t address 1 in
    (* Masters that break the rule "NACK the last byte you read": they ACK it
       and then send STOP, or a repeated START. With pin 7 released the next
       bit we would send is a 1 (SDA released), so the chip sees the STOP or
       START on that bit's clock. *)
    ignore (write b t address [ 0xFC ]);
    start b t;
    let x1 = write_byte b t ((address lsl 1) lor 1) in
    let xv1 = read_byte b t ~ack:true in
    stop b t;
    b.sda_touched := false;
    let xo = write b t 0x50 [ 0x00 ] in
    let x_quiet = not !(b.sda_touched) in
    let x_after = write b t address [ 0xAC ] in
    let x_pins = pins b in
    start b t;
    let y1 = write_byte b t ((address lsl 1) lor 1) in
    let yv1 = read_byte b t ~ack:true in
    rep_start b t;
    let yr, yv = read ~already_started:true b t address 1 in
    (* With our next bit a 0 (pin 7 low) SDA stays low and STOP cannot
       happen; nine clocks of bus recovery, then STOP, and the bus is free. *)
    ignore (write b t address [ 0x7C ]);
    start b t;
    let z1 = write_byte b t ((address lsl 1) lor 1) in
    let zv1 = read_byte b t ~ack:true in
    stop b t;
    let stuck = b.line sda = 0 in
    for _ = 1 to 9 do ignore (bit b t 1) done;
    stop b t;
    let z_free = b.line sda = 1 && b.line scl = 1 in
    let z_after = write b t address [ 0xAC ] in
    let zr, zv = read b t address 1 in
    Printf.printf "  %s: ACK then STOP read %02x, ACK then rep-START read %02x %s, ACK then STOP (bit 0) read %02x stuck %b\n"
      name xv1 yv1 (String.concat " " (List.map (Printf.sprintf "%02x") yv)) zv1 stuck;
    check (name ^ ": master ACKs the last byte, then STOP: seen, bus free, next ones right")
      (x1 && xv1 = 0xFC && xo = [ false ] && x_quiet && x_after = [ true; true ] && x_pins = 0xAC);
    check (name ^ ": master ACKs the last byte, then repeated START: seen, read right")
      (y1 && yv1 = 0xAC && yr && yv = [ 0xAC ]);
    check (name ^ ": next bit a 0: SDA held, nine-clock recovery and STOP free the bus")
      (z1 && zv1 = 0x7C && stuck && z_free && z_after = [ true; true ] && zr && zv = [ 0xAC ]);
    Printf.printf "  %s: pins at power-up %02x, after 0xAC %02x, read %s (pin 7 pulled low outside)\n" name up after1
      (String.concat " " (List.map (Printf.sprintf "%02x") rv));
    Printf.printf "  %s: after 3 bytes %02x, rep-START read %s, chip stretched SCL %d cycles in all\n" name after3
      (String.concat " " (List.map (Printf.sprintf "%02x") rv2)) !(b.stretch);
    check (name ^ ": all I/O pins released at power-up") (up = 0xFC);
    check (name ^ ": write 0xAC ACKed, pins 7..2 = 101011") (acks = [ true; true ] && after1 = 0xAC);
    check (name ^ ": read returns the pin levels (pin 7 pulled low outside)") (ra && rv = [ 0x2C ]);
    check (name ^ (if in_spec then ": other addresses NACKed, SDA never driven, master never slowed" else ": other addresses NACKed, SDA never driven"))
      (other = [ false ] && (not other_r) && quiet);
    check (name ^ ": 3-byte write: every byte ACKed, the last one stays") (acks3 = [ true; true; true; true ] && after3 = 0x7C);
    check (name ^ ": write, repeated START, 2-byte read") (wa = [ true; true ] && ra2 && rv2 = [ 0xC0; 0xC0 ] && after4 = 0xC0);
    check (name ^ ": a STOP right after the address, then a read") (empty = [ true ] && ra5 && rv5 = [ 0xC0 ]);
    !(b.stretch)
  in
  let s_std = scenario "100 kHz" standard in
  let s_fast = scenario "400 kHz" fast in
  let s_plus = scenario "1 MHz" fast_plus in
  check "100 kHz to 1 MHz: µE1 decides inside the master's low phase (no stretch)"
    (s_std = 0 && s_fast = 0 && s_plus = 0);
  (* A master faster than any I2C mode. The stretch makes correctness
     independent of how long µE1 takes: the chip slows the master down
     instead of answering late. *)
  let beyond = { t_low = 8; t_high = 8; t_hold = 1; t_su_sta = 8; t_hd_sta = 8; t_su_sto = 8; t_buf = 16 } in
  (* out of spec the chip holds SCL in every address ACK until µE1 has
     compared the address, so it also slows other devices there *)
  let s_beyond = scenario ~in_spec:false "3 MHz (out of spec)" beyond in
  check "3 MHz master: the chip stretches SCL and every transfer is still right" (s_beyond > 0);
  let without =
    try
      let _, b = make_bench ~phys_prog:(assemble (phys_items_with ~stretch:false ())) () in
      b.wait 100;
      let acks = write b beyond address [ 0xAC; 0x00; 0xFF ] in
      let _, rv = read b beyond address 2 in
      acks = [ true; true; true; true ] && rv = [ 0xFC; 0xFC ]
    with Stuck -> false
  in
  check "without the stretch the 3 MHz master gets wrong answers (it is needed)" (not without);
  let without_stop_check =
    try
      let _, b = make_bench ~phys_prog:(assemble (phys_items_with ~stretch:true ~read_stop:false ())) () in
      b.wait 100;
      ignore (write b fast address [ 0xFC ]);
      start b fast;
      ignore (write_byte b fast ((address lsl 1) lor 1));
      ignore (read_byte b fast ~ack:true);
      stop b fast;
      b.sda_touched := false;
      let xo = write b fast 0x50 [ 0x00 ] in
      let quiet = not !(b.sda_touched) in
      let after = write b fast address [ 0xAC ] in
      xo = [ false ] && quiet && after = [ true; true ] && pins b = 0xAC
    with Stuck -> false
  in
  check "without the read STOP check, ACK then STOP breaks the next ones (it is needed)" (not without_stop_check);

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
