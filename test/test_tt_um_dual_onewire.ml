open Hardcaml
open Tt_core

(* Random trial (docs/random_trial.md), protocol 0: a 1-Wire bus master
   through tt_um_dual's real pins. Written after the draw, with the RTL
   frozen: nothing in the chip knows about 1-Wire.

   The chip resets the bus, checks for a presence pulse, sends Read ROM
   (0x33), reads the device's 64-bit ROM, checks its Dallas/Maxim CRC-8 and
   sends the 8 ROM bytes out as UART at 115200 8N1.

   How the program works:
   - Every time slot is the same code. µE0 pulls DQ low for 6 us, then
     EMIT_TX in open-drain mode puts the transmit pipe's next bit on DQ (a
     0 keeps it low for the whole slot, a 1 releases it), samples DQ into
     the receive pipe at 12 us, and releases DQ at 64 us. A read slot is
     just a write-1 slot, so µE1 pushes 0x33 for the command and 0xFF for
     each ROM byte, and the same loop writes and reads.
   - The transmit pipe counts the slots: µE1 marks every byte `last`, so
     the pipe's `more` flag drops after the eighth bit and the loop ends.
     The check sits right after EMIT_TX, before µE1 has seen the byte that
     slot is still reading.
   - The CRC-8 (x^8 + x^5 + x^4 + 1, reflected 0x8C, init 0) is the
     receive pipe's CRC, with crc_skip_bytes = 1 so the command byte read
     back during the write is left out. A good ROM leaves 0.
   - µE1 relays each ROM byte into the transmit pipe, where µE0's UART
     code sends it before reading the next. 1-Wire has no upper limit on
     the time between slots, so the bus just waits.

   Checks, against an independent 1-Wire device model and UART receiver in
   this file:
   - the UART bytes equal the device's ROM, the command it decoded is 0x33,
     CRCERR and NOPRES stay low;
   - every timing the master controls is inside the 1-Wire standard-speed
     limits: reset low >= 480 us, reset high >= 480 us, write-1 and read
     low 1..15 us, write-0 low 60..120 us, slot >= 60 us and recovery
     >= 1 us;
   - a ROM with a wrong CRC byte still comes out byte for byte, and CRCERR
     goes high;
   - with no device on the bus, NOPRES goes high and nothing is sent.

   pins: uio 0 DQ (open drain, pulled up), uio 1 TX, uio 2 CRCERR (µE1),
   uio 3 NOPRES. *)

let dq = 0
let tx = 1
let crcerr = 2
let nopres = 3
let us = 50 (* cycles per microsecond *)
let bit_cycles = 50e6 /. 115200.0
let t_bit = 432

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

(* a delay of about [c] cycles, in waits of at most 1000 *)
let delay c =
  let rec go c acc = if c <= 0 then List.rev acc else let n = min c 1000 in go (c - n) (i (wait (n - 2)) :: acc) in
  go c []

(* One time slot. [name] labels the loop; after the eighth bit it falls
   through. *)
let slots name =
  let head = [ i (Engine.emit_state ~pin:dq ~level:false); i (wait (6 * us - 2)); i (Engine.emit_tx ~open_drain:true ~pin:dq ()) ] in
  let tail = [ i (wait (6 * us - 2)); i (Engine.pipe_bit ~pin:dq) ] @ delay (52 * us) @ [ i (Engine.release_pin ~pin:dq) ] @ delay (5 * us) in
  [ `L name ]
  @ head
  @ [ j (fun f -> Engine.branch_flag ~flag:Engine.flag_tx_more ~branch_if_set:false ~target:(f (name ^ "_end"))) ]
  @ tail
  @ [ goto name; `L (name ^ "_end") ]
  @ tail

let uart_send =
  [ i (Engine.emit_state ~pin:tx ~level:false) ]
  @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.emit_tx ~pin:tx ()) ]))
  @ [ i (wait t_bit); i (Engine.emit_state ~pin:tx ~level:true); i (wait t_bit) ]

let phys_prog =
  assemble
    ([ i (Engine.emit_state ~pin:tx ~level:true)
     ; i (Engine.emit_state ~pin:nopres ~level:false)
     ; i (Engine.release_pin ~pin:dq)
     ; i (Engine.pipe_ctrl_ext ~reset:true ())
     ; i (Engine.emit_state ~pin:dq ~level:false) (* reset pulse *)
     ]
    @ delay (500 * us)
    @ [ i (Engine.release_pin ~pin:dq) ]
    @ delay (70 * us)
    @ [ j (fun f -> Engine.branch_cond ~pin:dq ~branch_if_high:true ~target:(f "nopres")) ]
    @ delay (420 * us)
    @ slots "cmd"
    @ List.concat (List.init 8 (fun k -> slots (Printf.sprintf "rom%d" k) @ delay us @ uart_send))
    @ [ i Engine.pipe_status (* CRC result for µE1 *)
      ; i (wait 0) (* halt *)
      ; `L "nopres"
      ; i (Engine.emit_state ~pin:nopres ~level:true)
      ; i (wait 0)
      ])

let protocol_prog =
  assemble
    Protocol_engine.(
      [ i (emit_state ~pin:crcerr ~level:false)
      ; i (tx_push ~last:true 0x33) (* Read ROM *)
      ; i (tx_push ~last:true 0xFF) (* read slots for ROM byte 0 *)
      ; i fifo_pop_instr (* the command, read back during the write *)
      ]
      @ List.concat
          (List.init 8 (fun k ->
               [ i fifo_pop_instr; i (tx_echo ~last:true ()) ]
               @ if k < 7 then [ i (tx_push ~last:true 0xFF) ] else []))
      @ [ i fifo_pop_instr (* the status word *)
        ; j (fun f -> branch_word ~bit:0 ~branch_if_one:true ~target:(f "park")) (* crc_ok *)
        ; i (emit_state ~pin:crcerr ~level:true)
        ; `L "park"
        ; i fifo_pop_instr
        ; j (fun f -> branch_word ~bit:15 ~branch_if_one:true ~target:(f "park"))
        ; j (fun f -> branch_word ~bit:15 ~branch_if_one:false ~target:(f "park"))
        ])

(* profile 0: CRC on, reflected; width 8, skip 1 byte; poly 0x8C; init 0; residue 0 *)
let cfg_bytes = [ 0x18; 0x00; 0x17; 0x8C; 0; 0; 0; 0; 0 ]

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

(* ---- the independent 1-Wire device ---- *)

(* Dallas/Maxim CRC-8, bit at a time, LSB first *)
let crc8 bytes =
  List.fold_left
    (fun crc b ->
      let c = ref crc in
      for k = 0 to 7 do
        let mix = (!c lxor (b lsr k)) land 1 in
        c := !c lsr 1;
        if mix = 1 then c := !c lxor 0x8C
      done;
      !c)
    0 bytes

let rom_with_crc seven = seven @ [ crc8 seven ]

type result = {
  checksum_ok : bool;
  uart : int list;
  command : int option;
  crcerr_level : int;
  nopres_level : int;
  timing_errors : string list;
  slots_seen : int;
}

let run ?(present = true) rom =
  let sim = Vcd_env.wrap "onewire" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim ~phys_prog ~protocol_prog ~cfg_bytes in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let rom_bits = List.concat_map (fun b -> List.init 8 (fun k -> (b lsr k) land 1)) rom |> Array.of_list in
  (* device state *)
  let errors = ref [] in
  let err s = if List.length !errors < 10 then errors := s :: !errors in
  let t = ref 0 in
  let master_prev = ref false in
  let fall_t = ref 0 and rise_t = ref (-1) and last_fall = ref (-1) in
  let presence = ref (-1, -1) in
  let slave_until = ref (-1) in
  let mode = ref `Idle in
  let cmd_bits = ref [] in
  let command = ref None in
  let rom_k = ref 0 in
  let slots = ref 0 in
  let sample_at = ref (-1) in
  let reset_release = ref (-1) in
  (* UART receiver on TX *)
  let uart = ref [] in
  let ustart = ref None and tx_prev = ref 1 in
  let ubits = Array.make 10 1 in
  let line = ref 1 in
  let total = 12_000 * us in
  while !t < total do
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    let master_low = (oe lsr dq) land 1 = 1 && (out lsr dq) land 1 = 0 in
    (* master edges *)
    if master_low && not !master_prev then begin
      fall_t := !t;
      if !last_fall >= 0 && !t - !last_fall < 60 * us then err (Printf.sprintf "slot %d us" ((!t - !last_fall) / us));
      if !rise_t >= 0 && !t - !rise_t < us then err "recovery < 1 us";
      if !reset_release >= 0 && !t - !reset_release < 480 * us then err "reset high < 480 us";
      reset_release := -1;
      last_fall := !t;
      if present then begin
        match !mode with
        | `Cmd -> sample_at := !t + (30 * us)
        | `Rom when !rom_k < 64 ->
          if rom_bits.(!rom_k) = 0 then slave_until := !t + (30 * us);
          incr rom_k;
          incr slots
        | _ -> ()
      end
    end;
    if (not master_low) && !master_prev then begin
      let d = !t - !fall_t in
      rise_t := !t;
      if d >= 480 * us then begin
        reset_release := !t;
        last_fall := -1;
        if present then begin
          presence := (!t + (30 * us), !t + (150 * us));
          mode := `Cmd;
          cmd_bits := []
        end
      end
      else if d >= 1 * us && d <= 15 * us then ()
      else if d >= 60 * us && d <= 120 * us then ()
      else err (Printf.sprintf "low for %d cycles" d)
    end;
    master_prev := master_low;
    if !t = !sample_at then begin
      cmd_bits := !line :: !cmd_bits;
      incr slots;
      if List.length !cmd_bits = 8 then begin
        let c = List.fold_left (fun a b -> (a lsl 1) lor b) 0 !cmd_bits in
        command := Some c;
        mode := if c = 0x33 then `Rom else `Idle
      end
    end;
    let p0, p1 = !presence in
    let slave_low = (!t >= p0 && !t < p1) || !t < !slave_until in
    line := if master_low || slave_low then 0 else 1;
    inputs.uio_in := Bits.of_int ~width:8 (!line lsl dq);
    Cyclesim.cycle sim;
    (* UART *)
    let txl = if (oe lsr tx) land 1 = 1 then (out lsr tx) land 1 else 1 in
    (match !ustart with
     | None -> if txl = 0 && !tx_prev = 1 then ustart := Some !t
     | Some s ->
       let d = !t - s in
       for k = 0 to 9 do
         if d = int_of_float ((Float.of_int k +. 0.5) *. bit_cycles) then ubits.(k) <- txl
       done;
       if d = int_of_float (9.5 *. bit_cycles) then begin
         let b = ref 0 in
         for k = 1 to 8 do b := !b lor (ubits.(k) lsl (k - 1)) done;
         if ubits.(0) <> 0 || ubits.(9) <> 1 then err "UART framing";
         uart := !b :: !uart;
         ustart := None
       end);
    tx_prev := txl;
    incr t
  done;
  let level p = let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    if (oe lsr p) land 1 = 1 then (out lsr p) land 1 else -1 in
  { checksum_ok; uart = List.rev !uart; command = !command; crcerr_level = level crcerr;
    nopres_level = level nopres; timing_errors = List.rev !errors; slots_seen = !slots }

let () =
  Printf.printf "=== 1-Wire bus master (Read ROM, CRC-8) through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words\n" (List.length phys_prog) (List.length protocol_prog);
  if List.length phys_prog > 512 || List.length protocol_prog > 512 then failwith "program too big";
  let ok = ref true in
  let check name c =
    Printf.printf "  %-58s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  List.iter
    (fun seven ->
      let rom = rom_with_crc seven in
      let r = run rom in
      Printf.printf "  ROM  %s\n  UART %s\n" (hex rom) (hex r.uart);
      List.iter (Printf.printf "    timing: %s\n") r.timing_errors;
      check "load checksum" r.checksum_ok;
      check "device decoded Read ROM (0x33)" (r.command = Some 0x33);
      check "72 slots (8 write, 64 read)" (r.slots_seen = 72);
      check "UART bytes equal the ROM" (r.uart = rom);
      check "CRCERR low, NOPRES low" (r.crcerr_level = 0 && r.nopres_level = 0);
      check "every master timing inside the standard-speed limits" (r.timing_errors = []))
    [ [ 0x28; 0xFF; 0x4C; 0x8A; 0x61; 0x16; 0x04 ]; [ 0x01; 0x00; 0x00; 0x00; 0x00; 0x00; 0x00 ]; [ 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0xFF ] ];
  (* bad CRC *)
  let seven = [ 0x28; 0x12; 0x34; 0x56; 0x78; 0x9A; 0x00 ] in
  let rom = seven @ [ crc8 seven lxor 0x01 ] in
  let r = run rom in
  Printf.printf "  bad CRC: ROM %s, UART %s\n" (hex rom) (hex r.uart);
  check "bad CRC: bytes still come out" (r.uart = rom);
  check "bad CRC: CRCERR high" (r.crcerr_level = 1);
  (* no device *)
  let r = run ~present:false (rom_with_crc [ 1; 2; 3; 4; 5; 6; 7 ]) in
  check "no device: NOPRES high" (r.nopres_level = 1);
  check "no device: nothing on UART" (r.uart = []);
  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
