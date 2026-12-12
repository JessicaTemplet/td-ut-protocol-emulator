open Hardcaml
open Tt_core

(* Random trial (docs/random_trial.md), protocol 9: a Modbus RTU server
   through tt_um_dual's real pins. Written after the draw, with the RTL
   frozen: nothing in the chip knows about Modbus.

   The chip is server 0x11 on an RS-485 line at 9600 bit/s, 8N2 (no parity
   and two stop bits, which the Modbus serial-line specification allows in
   place of even parity). It answers Read Holding Registers (function 0x03)
   for one register at address 0 with the value 0x1234:

     request  11 03 00 00 00 01 <CRC lo> <CRC hi>
     reply    11 03 02 12 34    <CRC lo> <CRC hi>

   A request for another server, another function or register, or with a bad
   CRC, gets no reply.

   How the program works:
   - µE0 receives bytes the way the UART example does (timed waits from the
     start edge, the receive pipe assembling each byte), but never resets the
     pipe between bytes, so the pipe's CRC-16 (poly 0xA001 reflected, init
     0xFFFF) runs over the whole frame. After the 8 bytes of a good request
     it holds 0. µE0 pushes a status word after every byte.
   - µE1 compares the first 6 bytes bit by bit with BRANCH_COND_WORD and
     checks crc_ok after the eighth. It talks back to µE0 on two looped pins
     (`.loopback`, pads never driven): REPLY when the request was good and
     RESYNC when it was not.
   - RESYNC sends µE0 to an idle gate: the line must stay idle for 3.5
     characters (38.5 bit times, sampled every half bit) before a start bit
     counts again. That is Modbus RTU's own frame separator, so the rest of
     a frame meant for someone else, and that server's reply, are skipped,
     and the next frame is read from its first byte. The gate also runs at
     power-up.
   - REPLY makes µE0 wait 3.5 characters of silence, raise DE, send the 5
     bytes µE1 pushed through the transmit pipe, have the pipe append its
     own CRC-16 of them (low byte first, as Modbus sends it), and drop DE.

   Checks, against an independent Modbus master and RS-485 bus model in this
   file, which computes its own CRCs:
   - a good request gets exactly the expected 7-byte reply, CRC included;
   - the reply starts at least 3.5 characters after the request ends, and
     DE is high only around the reply;
   - no reply for: another server address, a bad CRC, another register,
     another function; and the next good request after each one is answered;
   - two good requests in a row get two replies;
   - the master's bit rate off by +-1.5% still works.

   pins: uio 0 RX, uio 1 TX, uio 2 DE (RS-485 driver enable),
   uio 5 RESYNC and uio 6 REPLY (looped back inside the chip, µE1 to µE0). *)

let rx = 0
let tx = 1
let de = 2
let resync = 5
let reply_pin = 6
let prescale = 7 (* a tick every 8 cycles *)
let bit_cycles = 50e6 /. 9600.0 (* 5208.33 *)
let t_bit = 649 (* ticks: measured below, 651 ticks per bit *)
let t_half = 324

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

(* One character out of the transmit pipe: start, 8 data bits, 2 stop bits. *)
let send_char =
  [ i (Engine.emit_state ~pin:tx ~level:false) ]
  @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.emit_tx ~pin:tx ()) ]))
  @ [ i (wait t_bit); i (Engine.emit_state ~pin:tx ~level:true); i (wait t_bit); i (wait t_bit) ]

let phys_prog =
  assemble
    ([ i (Engine.emit_state ~pin:tx ~level:true); i (Engine.emit_state ~pin:de ~level:false) ]
    (* the idle gate: 77 samples half a bit apart must all read idle *)
    @ [ `L "gate" ]
    @ List.concat
        (List.init 77 (fun _ ->
             [ i (wait t_half); j (fun f -> Engine.branch_cond ~pin:rx ~branch_if_high:false ~target:(f "gate")) ]))
    @ [ i (Engine.pipe_ctrl_ext ~reset:true ()); i Engine.pipe_status (* marker: a frame starts *) ]
    @ [ `L "rx"
      ; i (Engine.wait_edge ~pin:rx ~falling:true ~payload:0)
      ; i (wait t_half)
      ; j (fun f -> Engine.branch_cond ~pin:rx ~branch_if_high:true ~target:(f "rx")) (* a glitch *)
      ]
    @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.pipe_bit ~pin:rx) ]))
    @ [ i Engine.pipe_status
      ; i (wait t_bit) (* the middle of the first stop bit *)
      ; j (fun f -> Engine.branch_cond ~pin:rx ~branch_if_high:false ~target:(f "ferr"))
      ; j (fun f -> Engine.branch_cond ~pin:resync ~branch_if_high:true ~target:(f "gate"))
      ; j (fun f -> Engine.branch_cond ~pin:reply_pin ~branch_if_high:true ~target:(f "reply"))
      ; goto "rx"
      ; `L "ferr" (* a framing error: resynchronise. µE1 is not told; the next
                     frame then fails its comparison, which resynchronises
                     both engines *)
      ; goto "gate"
      ; `L "reply"
      ; i (Engine.pipe_ctrl_ext ~tx_reset:true ())
      ]
    (* 3.5 characters of silence: 26 x 1000 ticks = 208,000 cycles *)
    @ List.init 26 (fun _ -> i (wait 998))
    @ [ i (Engine.emit_state ~pin:de ~level:true); i (wait t_bit); `L "data" ]
    @ send_char
    @ [ j (fun f -> Engine.branch_flag ~flag:Engine.flag_tx_more ~branch_if_set:true ~target:(f "data"))
      ; i (Engine.pipe_ctrl_ext ~tx_crc:true ())
      ; `L "crc"
      ]
    @ send_char
    @ [ j (fun f -> Engine.branch_flag ~flag:Engine.flag_tx_more ~branch_if_set:true ~target:(f "crc"))
      ; i (Engine.emit_state ~pin:de ~level:false)
      ; i (Engine.pipe_ctrl_ext ~reset:true ()) (* the receive CRC for the next request *)
      ; i Engine.pipe_status (* reply sent *)
      ; goto "rx"
      ])

let request = [ 0x11; 0x03; 0x00; 0x00; 0x00; 0x01 ]
let answer = [ 0x11; 0x03; 0x02; 0x12; 0x34 ]

let protocol_prog =
  let open Protocol_engine in
  let br bit one l = j (fun f -> branch_word ~bit ~branch_if_one:one ~target:(f l)) in
  (* pop a data byte, skipping status words *)
  let pop_data l = [ `L l; i fifo_pop_instr; br 15 true l ] in
  (* the byte must equal [v]: any other bit sends us to "bad_byte" *)
  let expect k v =
    pop_data (Printf.sprintf "b%d" k)
    @ List.init 8 (fun b -> br b ((v lsr b) land 1 = 0) "bad_byte")
    @ [ i fifo_pop_instr (* its status word *) ]
  in
  assemble
    ([ i (emit_state ~pin:resync ~level:false)
     ; i (emit_state ~pin:reply_pin ~level:false)
     ; `L "frame"
     ]
    @ List.concat (List.mapi expect request)
    @ pop_data "b6" @ [ i fifo_pop_instr ] (* CRC low byte and its status *)
    @ pop_data "b7"
    @ [ i fifo_pop_instr (* the status after the whole frame *)
      ; br 0 false "bad_crc" (* crc_ok *)
      ; i (emit_state ~pin:reply_pin ~level:true)
      ]
    @ List.mapi (fun k b -> i (tx_push ~last:(k = List.length answer - 1) b)) answer
    @ [ `L "sent"
      ; i fifo_pop_instr (* µE0's status word once the reply is out *)
      ; br 15 false "sent"
      ; i (emit_state ~pin:reply_pin ~level:false)
      ; j (fun f -> branch_word ~bit:15 ~branch_if_one:true ~target:(f "frame"))
      ; `L "bad_byte"
      ; i fifo_pop_instr (* the byte's status word *)
      ; `L "bad_crc"
      ; i (emit_state ~pin:resync ~level:true)
      ; `L "gate_wait" (* until the gate's marker: the next word with bit 15 *)
      ; i fifo_pop_instr
      ; br 15 false "gate_wait"
      ; i (emit_state ~pin:resync ~level:false)
      ; br 15 true "frame"
      ])

(* profile 0: CRC on, reflected, 16 bits, poly 0xA001, init 0xFFFF, residue 0;
   then the loopback mask at index 24 *)
let cfg_bytes =
  let p = [ 0x18; 0x00; 0x0F; 0x01; 0xA0; 0xFF; 0xFF; 0x00; 0x00 ] in
  p @ List.init (24 - List.length p) (fun _ -> 0) @ [ (1 lsl resync) lor (1 lsl reply_pin) ]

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

(* ---- the independent Modbus master ---- *)

(* Modbus CRC-16: poly 0x8005 reflected (0xA001), init 0xFFFF, sent low byte first *)
let crc16 bytes =
  List.fold_left
    (fun crc b ->
      let c = ref (crc lxor b) in
      for _ = 1 to 8 do
        c := if !c land 1 = 1 then (!c lsr 1) lxor 0xA001 else !c lsr 1
      done;
      !c)
    0xFFFF bytes

let with_crc bytes = let c = crc16 bytes in bytes @ [ c land 0xFF; c lsr 8 ]

type result = {
  checksum_ok : bool;
  replies : int list list; (* bytes of each reply, in order *)
  gaps_ok : bool; (* each reply starts >= 3.5 characters after a request ends *)
  de_ok : bool; (* TX only moves while DE is high, DE high only around replies *)
}

(* Send [frames], each after [gap] bit times of idle line, at the master's
   period bit_cycles * (1 + offset). *)
let run ?(offset = 0.0) ?(gap = 180.0) frames =
  let sim = Vcd_env.wrap "modbus" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let p = bit_cycles *. (1.0 +. offset) in
  (* the master's line, as a list of (start cycle, end cycle, level) runs of bits *)
  let lead = 300_000.0 in (* 6 ms of idle line: the gate at power-up *)
  let bits_of_frame f = List.concat_map (fun b -> [ 0 ] @ List.init 8 (fun k -> (b lsr k) land 1) @ [ 1; 1 ]) f in
  let starts = ref [] and ends = ref [] in
  let wave = ref [] in
  let t0 = ref lead in
  List.iter
    (fun f ->
      let bits = bits_of_frame f in
      starts := !t0 :: !starts;
      List.iteri (fun k b -> wave := (!t0 +. (Float.of_int k *. p), b) :: !wave) bits;
      let e = !t0 +. (Float.of_int (List.length bits) *. p) in
      ends := e :: !ends;
      t0 := e +. (gap *. p))
    frames;
  let wave = Array.of_list (List.rev !wave) in
  let ends = List.rev !ends in
  let total = int_of_float !t0 in
  let wi = ref 0 in
  let level = ref 1 in
  let replies = ref [] and cur = ref [] and last_byte_end = ref 0 in
  let gaps_ok = ref true and de_ok = ref true in
  let ustart = ref None and tx_prev = ref 1 in
  let ubits = Array.make 11 1 in
  let de_rise = ref (-1) in
  let de_prev = ref 0 in
  for t = 0 to total do
    (* the master *)
    while !wi < Array.length wave && Float.of_int t >= fst wave.(!wi) do
      level := snd wave.(!wi);
      incr wi
    done;
    let master = !level in
    inputs.uio_in := Bits.of_int ~width:8 (master lsl rx);
    Cyclesim.cycle sim;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    let dev = if (oe lsr de) land 1 = 1 then (out lsr de) land 1 else 0 in
    let txl = if (oe lsr tx) land 1 = 1 then (out lsr tx) land 1 else 1 in
    if dev = 0 && txl = 0 then de_ok := false;
    if dev = 1 && !de_prev = 0 then de_rise := t;
    if dev = 0 && !de_prev = 1 then begin
      (* DE high for at most the reply plus 2 bit times *)
      if Float.of_int (t - !de_rise) > (7.0 *. 11.0 +. 2.0) *. bit_cycles then de_ok := false
    end;
    de_prev := dev;
    (* receiver on the bus while DE is high, at the nominal rate *)
    let bus = if dev = 1 then txl else 1 in
    (match !ustart with
     | None ->
       if bus = 0 && !tx_prev = 1 then begin
         ustart := Some t;
         if !cur = [] then begin
           (* a new reply: it must start >= 3.5 characters after the last request ended *)
           let ended = List.filter (fun e -> e <= Float.of_int t) ends in
           (match List.rev ended with
            | e :: _ -> if Float.of_int t -. e < 38.5 *. bit_cycles then gaps_ok := false
            | [] -> gaps_ok := false)
         end
       end
     | Some s ->
       let d = t - s in
       for k = 0 to 10 do
         if d = int_of_float ((Float.of_int k +. 0.5) *. bit_cycles) then ubits.(k) <- bus
       done;
       if d = int_of_float (10.5 *. bit_cycles) then begin
         let b = ref 0 in
         for k = 1 to 8 do b := !b lor (ubits.(k) lsl (k - 1)) done;
         if ubits.(0) <> 0 || ubits.(9) <> 1 || ubits.(10) <> 1 then de_ok := false;
         cur := !b :: !cur;
         last_byte_end := t;
         ustart := None
       end);
    (* a reply ends after 1.5 characters of silence *)
    if !cur <> [] && !ustart = None && Float.of_int (t - !last_byte_end) > 16.5 *. bit_cycles then begin
      replies := List.rev !cur :: !replies;
      cur := []
    end;
    tx_prev := bus
  done;
  if !cur <> [] then replies := List.rev !cur :: !replies;
  { checksum_ok; replies = List.rev !replies; gaps_ok = !gaps_ok; de_ok = !de_ok }

let () =
  Printf.printf "=== Modbus RTU server (0x11, 9600 8N2) through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words\n" (List.length phys_prog) (List.length protocol_prog);
  if List.length phys_prog > 512 || List.length protocol_prog > 512 then failwith "program too big";
  let ok = ref true in
  let check name c =
    Printf.printf "  %-62s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  let show r = String.concat " | " (List.map hex r.replies) in
  let good = with_crc request in
  let expected = with_crc answer in
  Printf.printf "  request  %s\n  expected %s\n" (hex good) (hex expected);

  let r = run [ good ] in
  Printf.printf "  reply    %s\n" (show r);
  check "load checksum" r.checksum_ok;
  check "a good request gets the expected reply, CRC included" (r.replies = [ expected ]);
  check "the reply starts >= 3.5 characters after the request" r.gaps_ok;
  check "DE high only around the reply, TX quiet otherwise" r.de_ok;

  let r = run [ good; good ] in
  check "two good requests get two replies" (r.replies = [ expected; expected ]);

  List.iter
    (fun (name, bad) ->
      let r = run [ bad; good ] in
      Printf.printf "  %s: %s -> %s\n" name (hex bad) (show r);
      check (name ^ ": no reply, then the next request is answered") (r.replies = [ expected ] && r.gaps_ok && r.de_ok))
    [ ("another server", with_crc [ 0x12; 0x03; 0x00; 0x00; 0x00; 0x01 ])
    ; ("bad CRC", (let f = with_crc request in List.mapi (fun k b -> if k = 7 then b lxor 0x40 else b) f))
    ; ("another register", with_crc [ 0x11; 0x03; 0x00; 0x01; 0x00; 0x01 ])
    ; ("another function", with_crc [ 0x11; 0x04; 0x00; 0x00; 0x00; 0x01 ])
    ; ("a longer frame for another server", with_crc [ 0x05; 0x10; 0x00; 0x00; 0x00; 0x02; 0x04; 0x11; 0x03; 0x00; 0x00 ])
    ];

  List.iter
    (fun off ->
      let r = run ~offset:off [ good ] in
      check (Printf.sprintf "master bit rate %+.1f%%" (off *. 100.0)) (r.replies = [ expected ]))
    [ -0.015; 0.015 ];

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
