open Hardcaml
open Tt_core

(* SWD (Arm Serial Wire Debug) host through tt_um_dual's real pins:
   line reset, then a read of the debug port's ID register (DPIDR), with
   WAIT retries, a FAULT stop and the data parity checked. The ID is then
   sent out as four UART bytes (115200 8N1), least significant first.

   No SWD hardware exists in the chip:
   - everything the host sends (56 clocks of SWDIO high for the line
     reset, idle zeros, the request 0xA5) is bytes µE1 pushes into the
     transmit pipe; µE0 clocks them out with one loop that ends when the
     pipe's `more` flag drops after the byte marked last;
   - µE0 reads the three ACK bits into its shift register and hands
     them to µE1, which decides: OK reads on, WAIT pushes the request
     again (µE0's send loop simply stalls until it arrives), anything
     else raises ERR;
   - the 32 data bits and their parity go through the bit pipe with a
     1-bit CRC (polynomial 1, init 0, residue 0: even parity), so the
     parity check costs no instructions; µE1 raises PERR on a mismatch;
   - the data phase is a loop, not 32 unrolled reads: the chip has no
     loop counter, so the transmit pipe is the counter. After OK, µE1
     pushes four 0xFF bytes (the last marked), and each pass of µE0's
     read loop also issues one open-drain EMIT_TX on a spare pin (a 1
     releases it, so nothing is driven); the loop runs while `more` is
     set, which is exactly 32 passes. This keeps µE0 at about 100 words,
     so several transfers fit in one program.

   The bench is an independent SWD target: it needs at least 50 clocks
   of SWDIO high and an idle bit before a request, samples on SWCLK
   rising edges, checks the request's start, stop, park and parity bits,
   and drives ACK, data and parity just after rising edges, releasing
   SWDIO for the turnarounds. Checks:
   - OK: the UART bytes are DPIDR (0x2BA01477), PERR and ERR low;
   - WAIT twice, then OK: three requests reach the target, same result;
   - FAULT: ERR high and nothing sent on UART;
   - a target that sends bad data parity: PERR high;
   - in every run: the host only changes SWDIO while SWCLK is low, and
     host and target never drive SWDIO at the same time.

   pins: uio 0 SWCLK, uio 1 SWDIO, uio 2 TX (UART), uio 3 ERR, uio 4 PERR. *)

let swclk = 0
let swdio = 1
let tx = 2
let err = 3
let perr = 4
let bit_cycles = 50_000_000.0 /. 115_200.0
let t_bit = 432 (* "WAIT n; one-cycle instruction" = n + 2 cycles, as in test_tt_um_dual_uart.ml *)
let h = 8 (* SWCLK half period: WAIT 8 plus one instruction, about 2.2 MHz *)
let dpidr = 0x2BA01477
let request = 0xA5 (* start 1, DP, read, A[3:2] = 0, parity 1, stop 0, park 1; LSB first *)

(* Profile 0: CRC on, width 1, polynomial 1, init 0, residue 0 (even
   parity), LSB first. The transmit pipe uses it too; with no CRC append
   it is a plain LSB-first shifter. *)
let cfg_bytes = [ 0x08; 0; 0; 1; 0; 0; 0; 0; 0 ]

let counter_pin = 6 (* EMIT_TX target for the data-phase loop; open drain with 0xFF bytes, so never driven *)
let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n
let halt = Engine.wait_edge ~pin:7 ~falling:true ~payload:0
let tx_more = Engine.flag_tx_more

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

let idle_cell = List.map i Engine.[ emit_state ~pin:swclk ~level:false; wait h; emit_state ~pin:swclk ~level:true; wait h ]

(* a read cell: SWCLK low, sample just before the rising edge, then high *)
let read_cell instr =
  List.map i Engine.[ emit_state ~pin:swclk ~level:false; wait h; instr; emit_state ~pin:swclk ~level:true; wait h ]

let phys_prog =
  assemble
    ([ i (Engine.emit_state ~pin:tx ~level:true); i (Engine.emit_state ~pin:swclk ~level:false) ]
    (* wr: one host bit per pass; SWDIO changes while SWCLK is low *)
    @ [ `L "wr"
      ; i (Engine.emit_state ~pin:swclk ~level:false)
      ; i (Engine.emit_tx ~pin:swdio ())
      ; i (wait h)
      ; i (Engine.emit_state ~pin:swclk ~level:true) (* the target samples here *)
      ; i (wait h)
      ; j (fun l -> Engine.branch_flag ~flag:tx_more ~branch_if_set:true ~target:(l "wr"))
      ; i (Engine.release_pin ~pin:swdio) (* turnaround: the target drives next *)
      ]
    @ idle_cell
    @ [ i (Engine.emit_state ~pin:swclk ~level:false)
      ; i (wait h)
      ; i (Engine.shift_in ~pin:swdio) (* ACK bit 0 *)
      ; j (fun l -> Engine.branch_cond ~pin:swdio ~branch_if_high:false ~target:(l "notok"))
      ; i (Engine.emit_state ~pin:swclk ~level:true)
      ; i (wait h)
      ]
    @ read_cell (Engine.shift_in ~pin:swdio)
    @ read_cell (Engine.shift_in_push ~pin:swdio) (* ACK to µE1 *)
    (* data: 32 bits in a loop that ends when the transmit pipe has sent the
       four 0xFF bytes µE1 pushed after OK (one EMIT_TX per pass, released
       since it is open drain), then the parity bit *)
    @ [ i (Engine.pipe_ctrl_ext ~reset:true ())
      ; `L "dloop"
      ; i (Engine.emit_state ~pin:swclk ~level:false)
      ; i (wait h)
      ; i (Engine.pipe_bit ~pin:swdio)
      ; i (Engine.emit_tx ~open_drain:true ~pin:counter_pin ())
      ; i (Engine.emit_state ~pin:swclk ~level:true)
      ; i (wait h)
      ; j (fun l -> Engine.branch_flag ~flag:tx_more ~branch_if_set:true ~target:(l "dloop"))
      ]
    @ read_cell (Engine.pipe_bit ~pin:swdio) (* parity *)
    @ [ i Engine.pipe_status ]
    @ idle_cell (* turnaround: the target lets go *)
    @ [ i (Engine.emit_state ~pin:swdio ~level:false) ]
    @ idle_cell @ idle_cell
    @ [ `L "uart"; i (Engine.emit_state ~pin:tx ~level:false) ]
    @ List.concat (List.init 8 (fun _ -> [ i (wait t_bit); i (Engine.emit_tx ~pin:tx ()) ]))
    @ [ i (wait t_bit)
      ; i (Engine.emit_state ~pin:tx ~level:true)
      ; i (wait t_bit)
      ; j (fun l -> Engine.branch_flag ~flag:tx_more ~branch_if_set:true ~target:(l "uart"))
      ; i halt
      ]
    (* notok: WAIT or FAULT: finish the ACK, turn around, back to the send loop *)
    @ [ `L "notok"; i (Engine.emit_state ~pin:swclk ~level:true); i (wait h) ]
    @ read_cell (Engine.shift_in ~pin:swdio)
    @ read_cell (Engine.shift_in_push ~pin:swdio)
    @ idle_cell
    @ [ j (fun l -> Engine.branch_flag ~flag:7 ~branch_if_set:false ~target:(l "wr")) ])

let protocol_prog =
  let open Protocol_engine in
  let bw ~bit ~one name = j (fun l -> branch_word ~bit ~branch_if_one:one ~target:(l name)) in
  assemble
    ([ i (emit_state ~pin:err ~level:false); i (emit_state ~pin:perr ~level:false) ]
    @ List.init 7 (fun _ -> i (tx_push 0xFF)) (* line reset: 56 clocks of SWDIO high *)
    @ [ i (tx_push 0x00) (* idle *)
      ; i (tx_push ~last:true request)
      ; `L "ack"
      ; i fifo_pop_instr (* ACK bits 0, 1, 2 in word bits 2, 1, 0 *)
      ; bw ~bit:2 ~one:false "notok"
      ; bw ~bit:1 ~one:true "fail" (* OK is 001 *)
      ; bw ~bit:0 ~one:true "fail"
      ]
    (* OK: count the 32 data bits for µE0's loop, forward the four data
       bytes, then check parity *)
    @ List.init 3 (fun _ -> i (tx_push 0xFF))
    @ [ i (tx_push ~last:true 0xFF) ]
    @ List.concat (List.init 4 (fun k -> [ i fifo_pop_instr; i (tx_echo ~last:(k = 3) ()) ]))
    @ [ i fifo_pop_instr (* status word *)
      ; bw ~bit:0 ~one:true "park" (* crc_ok: parity good *)
      ; i (emit_state ~pin:perr ~level:true)
      ; `L "park"
      ; i fifo_pop_instr (* nothing more arrives *)
      ; `L "notok" (* WAIT is ACK 010 *)
      ; bw ~bit:1 ~one:false "fail"
      ; bw ~bit:0 ~one:true "fail"
      ; i (tx_push 0x00)
      ; i (tx_push ~last:true request)
      ; bw ~bit:1 ~one:true "ack" (* bit 1 is still set *)
      ; `L "fail"
      ; i (emit_state ~pin:err ~level:true)
      ; i fifo_pop_instr
      ])

module Sim = Cyclesim.With_interface (I) (O)

(* Real-pin load with config bytes, as in test_tt_um_dual_usb.ml (copied,
   by the project's convention). *)
let load_and_go ~(sim : Sim.t) =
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

let parity x =
  let rec go x = if x = 0 then 0 else (x land 1) lxor go (x lsr 1) in
  go x

(* ---- independent SWD target ---- *)
type ack = Ok | Wait | Fault

type target_state =
  | Reset of int (* consecutive high samples seen *)
  | Need_idle (* reset done, waiting for an idle (low) bit *)
  | Idle
  | Request of int list (* bits so far, first first *)
  | Respond of int list (* bits still to drive, one per rising edge; [] = release next *)
  | Turnaround (* released; the next rising edge ends the turnaround cycle, its sample is ignored *)
  | Lockout (* protocol error: silent until a line reset *)

type result = {
  checksum_ok : bool;
  uart : int list;
  widths_ok : bool;
  err_level : int;
  perr_level : int;
  requests : int; (* valid requests the target accepted *)
  bad_requests : int;
  host_changed_while_high : bool;
  contention : bool;
  counter_driven : bool; (* the loop's EMIT_TX pin was ever driven *)
}

let run ~acks ~bad_parity =
  let sim = Vcd_env.wrap "swd" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  let acks = ref acks in
  let state = ref (Reset 0) in
  let t_oe = ref false and t_val = ref 1 in
  let requests = ref 0 and bad_requests = ref 0 in
  let host_changed_while_high = ref false and contention = ref false in
  let counter_driven = ref false in
  let prev_clk = ref 0 and prev_host_dio = ref (-1) in
  let host_clk = ref 0 and host_oe = ref false and host_val = ref 1 in
  let uart = ref [] and widths_ok = ref true in
  let start = ref None and prev_tx = ref 1 and samples = Hashtbl.create 16 in
  let t = ref 0 in
  let total = 120_000 in
  while !t < total do
    let line_dio = (if !host_oe then !host_val else 1) land if !t_oe then !t_val else 1 in
    inputs.uio_in := Bits.of_int ~width:8 ((!host_clk lsl swclk) lor (line_dio lsl swdio));
    Cyclesim.cycle sim;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    host_clk := if (oe lsr swclk) land 1 = 1 then (out lsr swclk) land 1 else 0;
    host_oe := (oe lsr swdio) land 1 = 1;
    host_val := (out lsr swdio) land 1;
    if !host_oe && !t_oe then contention := true;
    if (oe lsr counter_pin) land 1 = 1 then counter_driven := true;
    let host_dio = if !host_oe then !host_val else -1 in
    if host_dio <> !prev_host_dio && !prev_host_dio <> -1 && host_dio <> -1 && !host_clk = 1 then
      host_changed_while_high := true;
    prev_host_dio := host_dio;
    (* target acts on rising edges *)
    if !host_clk = 1 && !prev_clk = 0 then begin
      let dio = (if !host_oe then !host_val else 1) land if !t_oe then !t_val else 1 in
      match !state with
      | Reset n -> if dio = 1 then state := (if n + 1 >= 50 then Need_idle else Reset (n + 1)) else state := Reset 0
      | Need_idle -> if dio = 0 then state := Idle
      | Idle -> if dio = 1 then state := Request [ 1 ]
      | Request bits ->
        let bits = bits @ [ dio ] in
        if List.length bits < 8 then state := Request bits
        else begin
          match bits with
          | [ 1; apndp; rnw; a2; a3; par; 0; 1 ] when par = apndp lxor rnw lxor a2 lxor a3 && apndp = 0 && rnw = 1 && a2 = 0 && a3 = 0 ->
            incr requests;
            let a = match !acks with a :: rest -> acks := rest; a | [] -> Ok in
            (* the next rising edge ends the turnaround cycle; ACK bit 0 is driven
               right after it, as a CMSIS-DAP-style host expects *)
            let ack_bits = match a with Ok -> [ 1; 0; 0 ] | Wait -> [ 0; 1; 0 ] | Fault -> [ 0; 0; 1 ] in
            let data =
              if a = Ok then
                List.init 32 (fun i -> (dpidr lsr i) land 1) @ [ parity dpidr lxor if bad_parity then 1 else 0 ]
              else []
            in
            state := Respond (ack_bits @ data)
          | _ ->
            incr bad_requests;
            state := Lockout
        end
      | Respond (b :: rest) ->
        t_oe := true;
        t_val := b;
        state := Respond rest
      | Respond [] ->
        t_oe := false;
        state := Turnaround
      | Turnaround -> state := Idle
      | Lockout -> ()
    end;
    prev_clk := !host_clk;
    (* UART receiver *)
    let txl = if (oe lsr tx) land 1 = 1 then (out lsr tx) land 1 else 1 in
    (match !start with
     | None -> if txl = 0 && !prev_tx = 1 then start := Some !t
     | Some s ->
       let d = !t - s in
       if txl <> !prev_tx then begin
         let k = Float.round (Float.of_int d /. bit_cycles) in
         if Float.abs (Float.of_int d -. (k *. bit_cycles)) > 1.0 then widths_ok := false
       end;
       for k = 0 to 9 do
         if d = int_of_float ((Float.of_int k +. 0.5) *. bit_cycles) then Hashtbl.replace samples k txl
       done;
       if d = int_of_float (9.5 *. bit_cycles) then begin
         let b = ref 0 in
         for k = 1 to 8 do
           b := !b lor ((try Hashtbl.find samples k with Not_found -> 1) lsl (k - 1))
         done;
         if Hashtbl.find_opt samples 0 <> Some 0 || Hashtbl.find_opt samples 9 <> Some 1 then
           widths_ok := false;
         uart := !b :: !uart;
         Hashtbl.reset samples;
         start := None
       end);
    prev_tx := txl;
    incr t
  done;
  let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
  let level p = if (oe lsr p) land 1 = 1 then (out lsr p) land 1 else -1 in
  {
    checksum_ok;
    uart = List.rev !uart;
    widths_ok = !widths_ok;
    err_level = level err;
    perr_level = level perr;
    requests = !requests;
    bad_requests = !bad_requests;
    host_changed_while_high = !host_changed_while_high;
    contention = !contention;
    counter_driven = !counter_driven;
  }

let () =
  Printf.printf "=== SWD host: read DPIDR, forward it over UART, through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words, %d config bytes\n" (List.length phys_prog)
    (List.length protocol_prog) (List.length cfg_bytes);
  let ok = ref true in
  let check name c =
    Printf.printf "  %-62s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  let id_bytes = List.init 4 (fun i -> (dpidr lsr (8 * i)) land 0xFF) in
  let clean name r =
    check (name ^ ": host changes SWDIO only while SWCLK is low") (not r.host_changed_while_high);
    check (name ^ ": host and target never drive SWDIO together") (not r.contention);
    check (name ^ ": every request well formed") (r.bad_requests = 0);
    check (name ^ ": the loop-counter pin is never driven") (not r.counter_driven)
  in

  let r = run ~acks:[] ~bad_parity:false in
  Printf.printf "  OK: UART %s (DPIDR 0x%08X -> %s), requests %d, ERR %d, PERR %d\n" (hex r.uart) dpidr
    (hex id_bytes) r.requests r.err_level r.perr_level;
  check "load checksum" r.checksum_ok;
  check "OK: UART bytes are DPIDR, least significant first" (r.uart = id_bytes);
  check "OK: every TX edge within 1 cycle of a 434.03-cycle boundary" r.widths_ok;
  check "OK: one request, ERR and PERR low" (r.requests = 1 && r.err_level = 0 && r.perr_level = 0);
  clean "OK" r;

  let r = run ~acks:[ Wait; Wait ] ~bad_parity:false in
  Printf.printf "  WAIT, WAIT, OK: UART %s, requests %d, ERR %d\n" (hex r.uart) r.requests r.err_level;
  check "WAIT twice: the request is retried until OK" (r.requests = 3 && r.uart = id_bytes && r.err_level = 0);
  clean "WAIT" r;

  let r = run ~acks:[ Fault ] ~bad_parity:false in
  Printf.printf "  FAULT: UART %s, requests %d, ERR %d\n" (hex r.uart) r.requests r.err_level;
  check "FAULT: ERR high, nothing sent" (r.err_level = 1 && r.uart = [] && r.requests = 1);
  clean "FAULT" r;

  let r = run ~acks:[] ~bad_parity:true in
  Printf.printf "  bad parity: UART %s, PERR %d\n" (hex r.uart) r.perr_level;
  check "bad data parity: PERR high" (r.perr_level = 1 && r.uart = id_bytes);
  clean "parity" r;

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
