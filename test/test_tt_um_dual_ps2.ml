open Hardcaml
open Tt_core

(* PS/2 keyboard to UART bridge through tt_um_dual's real pins.

   PS/2 was not a design target, and nothing in the chip knows it:
   - µE0 reads each device-clocked frame (start, 8 data bits LSB first,
     odd parity, stop) by waiting for CLK falling edges and stepping the
     bit pipe on DATA;
   - the parity bit is checked by the bit pipe's CRC as a 1-bit CRC
     (polynomial 1, init 0, residue 1: the XOR of data and parity must
     be 1), so the program spends no instructions on it;
   - after the stop bit µE0 holds CLK low, which is PS/2's own host
     inhibit: the keyboard keeps its next byte until CLK is released.
     That is the flow control that lets one engine forward each byte as
     UART (115200 8N1, through the transmit pipe) before it listens
     again;
   - µE1 relays each data byte to the transmit pipe and raises PERR on
     a parity failure (the byte is still forwarded).

   The bench plays a keyboard at the fast end of the PS/2 timing: a
   16.7 kHz clock, DATA set 5 us before the start bit's falling edge,
   and the next frame as soon as CLK has been high for 50 us. It queues
   its bytes back to back, obeys the inhibit, and drives open-drain CLK
   and DATA (wired AND with the chip). Checks:
   - the UART stream equals the key bytes, in order, decoded by an
     independent receiver; every TX edge within a cycle of a bit
     boundary;
   - the chip never pulls CLK low before a frame's 11th falling edge
     (that would abort the keyboard's transmission), and it does
     inhibit after every frame, for at least one UART byte time;
   - the keyboard really was held off (it had a byte waiting while CLK
     was low);
   - the inhibit is needed: the same program without it loses bytes
     against this keyboard, because the next start bit can arrive about
     4,250 cycles after a stop bit, before a UART byte (4,342 cycles)
     has gone out;
   - PERR stays low on good frames and goes high on a bad-parity frame.

   pins: uio 0 CLK, uio 1 DATA (both open drain, pulled up), uio 2 TX
   (UART out), uio 3 PERR. *)

let clk_pin = 0
let data_pin = 1
let tx = 2
let perr = 3
let bit_cycles = 50_000_000.0 /. 115_200.0
let t_bit = 432 (* "WAIT n; one-cycle instruction" = n + 2 cycles, as in test_tt_um_dual_uart.ml *)
let half = 1500 (* keyboard clock half period: 30 us, 16.7 kHz, the fastest PS/2 allows *)
let setup = 250 (* DATA low to the start bit's falling edge: 5 us, the minimum *)
let inhibit_hold = 2500 (* the keyboard waits for CLK high this long (50 us) before a frame *)
let frame_cycles = setup + half + (10 * 2 * half)

let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n

(* Profile 0: CRC on, width 1, polynomial 1, init 0, residue 1 (odd
   parity), LSB first; glitch filter 15 (an input change counts only after
   15 stable cycles, 300 ns: noise on a long keyboard cable cannot make a
   clock edge, and real PS/2 edges are microseconds apart). *)
let cfg_bytes = [ 0x08; 0xF0; 0; 1; 0; 0; 0; 1; 0 ]
let cfg_no_filter = [ 0x08; 0; 0; 1; 0; 0; 0; 1; 0 ]

(* [inhibit:false] replaces the per-frame inhibit with a no-op of the same
   length, and [startup:false] drops the startup inhibit: the checks that
   each is needed. *)
let phys_prog_with ?(startup = true) ~inhibit () =
  let head =
    Engine.[ release_pin ~pin:data_pin; emit_state ~pin:tx ~level:true ]
    @ (if startup then
         (* startup: hold CLK low for about 100 us, PS/2's host inhibit. A
            keyboard that was part way through a frame at `go` abandons it
            and sends that byte again later, so no frame is read from the
            middle. *)
         Engine.[ emit_state ~pin:clk_pin ~level:false ] @ List.init 5 (fun _ -> wait 1000)
       else [])
    @ Engine.[ release_pin ~pin:clk_pin ]
  in
  let loop = List.length head in
  let frame =
    Engine.
      [ pipe_ctrl_ext ~reset:true () (* loop: byte and parity start clean *)
      ; wait_edge ~pin:clk_pin ~falling:true ~payload:0 (* start bit *)
      ; branch_cond ~pin:data_pin ~branch_if_high:true ~target:loop (* not a start bit *)
      ]
    @ List.concat
        (List.init 9 (fun _ ->
             (* 8 data bits, then parity; the byte goes to µE1 after the 8th *)
             Engine.[ wait_edge ~pin:clk_pin ~falling:true ~payload:0; pipe_bit ~pin:data_pin ]))
    @ Engine.
        [ wait_edge ~pin:clk_pin ~falling:true ~payload:0 (* stop bit *)
        ; (if inhibit then emit_state ~pin:clk_pin ~level:false (* inhibit: the keyboard holds its next byte *)
           else release_pin ~pin:clk_pin)
        ; pipe_status (* parity result to µE1 *)
        ]
  in
  let uart =
    Engine.[ emit_state ~pin:tx ~level:false ]
    @ List.concat (List.init 8 (fun _ -> [ wait t_bit; Engine.emit_tx ~pin:tx () ]))
    @ Engine.
        [ wait t_bit
        ; emit_state ~pin:tx ~level:true
        ; wait t_bit
        ; release_pin ~pin:clk_pin (* the keyboard may send again *)
        ; branch_flag ~flag:7 ~branch_if_set:false ~target:loop
        ]
  in
  head @ frame @ uart

let phys_prog = phys_prog_with ~inhibit:true ()

let protocol_prog =
  let top = 1 in
  Protocol_engine.
    [ emit_state ~pin:perr ~level:false
    ; fifo_pop_instr (* top: the data byte *)
    ; branch_word ~bit:15 ~branch_if_one:true ~target:top (* a status word here: resync *)
    ; tx_echo ()
    ; fifo_pop_instr (* the status word *)
    ; branch_word ~bit:0 ~branch_if_one:true ~target:top (* crc_ok: parity good *)
    ; emit_state ~pin:perr ~level:true
    ; branch_word ~bit:15 ~branch_if_one:true ~target:top (* status words have bit 15 set *)
    ]

module Sim = Cyclesim.With_interface (I) (O)

(* Real-pin load with config bytes (cfg_sel = uio 4), as in
   test_tt_um_dual_usb.ml (copied, by the project's convention). *)
let load_and_go ~(sim : Sim.t) ~phys_prog ~cfg_bytes =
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

let odd_parity b =
  let rec pop x = if x = 0 then 0 else (x land 1) + pop (x lsr 1) in
  1 - (pop b land 1)

(* The 11 DATA levels of a frame. *)
let frame_bits ~byte ~parity_ok =
  let p = odd_parity byte in
  (0 :: List.init 8 (fun i -> (byte lsr i) land 1)) @ [ (if parity_ok then p else 1 - p); 1 ]

type result = {
  checksum_ok : bool;
  uart : int list;
  widths_ok : bool;
  late_aborts : int; (* frames the keyboard abandoned after the startup inhibit *)
  aborts : int; (* frames the keyboard abandoned, in all *)
  inhibits : int list; (* length of each period the chip held CLK low *)
  held_off : int; (* frames the keyboard had to delay because CLK was low *)
  perr_after : int list; (* PERR level once each frame has been forwarded *)
}

(* [mid_frame] starts the keyboard part way through a frame at `go`:
   (byte, cycles of it already sent). [spike] > 0 adds a low pulse of that
   many cycles on CLK in the middle of every high phase of a frame. *)
let run ?(phys_prog = phys_prog) ?(cfg_bytes = cfg_bytes) ?mid_frame ?(spike = 0) ?(give_up = false) frames =
  let sim = Vcd_env.wrap "ps2" (Sim.create tt_um_dual) in
  let checksum_ok = load_and_go ~sim ~phys_prog ~cfg_bytes in
  let spike_now = ref false in
  let inputs = Cyclesim.inputs sim in
  let outputs = Cyclesim.outputs sim in
  (* keyboard state *)
  let queue = ref frames in
  let bits = ref [||] in
  let pos = ref 0 (* cycle within the current frame *) in
  let in_frame = ref false in
  let cur = ref (0, true) in
  (match mid_frame with
   | Some (byte, done_cycles) ->
     cur := (byte, true);
     bits := Array.of_list (frame_bits ~byte ~parity_ok:true);
     in_frame := true;
     pos := done_cycles
   | None -> ());
  let aborts = ref 0 and late_aborts = ref 0 in
  let startup_window = 6000 in
  let high_for = ref 0 in
  let waiting_low = ref false in
  let held_off = ref 0 in
  let dev_clk = ref 1 and dev_data = ref 1 in
  (* chip-side observations *)
  let inhibits = ref [] and low_run = ref 0 in
  let perr_after = ref [] in
  let frame_end_t = ref [] in
  (* UART receiver on TX *)
  let uart = ref [] and widths_ok = ref true in
  let start = ref None and prev_tx = ref 1 and samples = Hashtbl.create 16 in
  let t = ref 0 in
  let host_clk = ref 1 and host_data = ref 1 in
  let finished () = !queue = [] && not !in_frame in
  let tail = ref 0 in
  let stalled = ref false in
  while not (!stalled || (finished () && !tail > 20 * int_of_float bit_cycles)) do
    if finished () then incr tail;
    let line_clk = !dev_clk land !host_clk in
    (* keyboard: start a frame once the line has been high long enough *)
    if not !in_frame then begin
      if line_clk = 1 then incr high_for else high_for := 0;
      (match !queue with
       | (byte, parity_ok) :: rest ->
         if line_clk = 0 then waiting_low := true;
         if !high_for >= inhibit_hold then begin
           if !waiting_low then incr held_off;
           waiting_low := false;
           queue := rest;
           cur := (byte, parity_ok);
           bits := Array.of_list (frame_bits ~byte ~parity_ok);
           in_frame := true;
           pos := 0
         end
       | [] -> ())
    end;
    if !in_frame then begin
      (* start bit: DATA set, CLK high for [setup], then low for [half];
         bits 1..10: DATA set, CLK high for [half], then low for [half] *)
      let k, high =
        if !pos < setup + half then (0, !pos < setup)
        else
          let p2 = !pos - setup - half in
          (1 + (p2 / (2 * half)), p2 mod (2 * half) < half)
      in
      if !pos < frame_cycles && high && !host_clk = 0 then begin
        (* CLK held low by the host before the 11th falling edge: abandon
           the frame and send the byte again once CLK is released *)
        incr aborts;
        if !t > startup_window then incr late_aborts;
        queue := !cur :: !queue;
        dev_clk := 1;
        dev_data := 1;
        in_frame := false;
        high_for := 0
      end
      else if !pos < frame_cycles then begin
        dev_data := !bits.(k);
        dev_clk := if high then 1 else 0;
        (let off = (!pos - setup - half) mod (2 * half) in
         spike_now := spike > 0 && k >= 1 && high && off >= half / 2 && off < (half / 2) + spike);
        incr pos
      end
      else begin
        dev_clk := 1;
        dev_data := 1;
        in_frame := false;
        high_for := 0;
        frame_end_t := !t :: !frame_end_t
      end
    end;
    let line_clk = !dev_clk land !host_clk and line_data = !dev_data land !host_data in
    let line_clk = if !spike_now then 0 else line_clk in
    spike_now := false;
    inputs.uio_in := Bits.of_int ~width:8 ((line_clk lsl clk_pin) lor (line_data lsl data_pin));
    Cyclesim.cycle sim;
    let out = Bits.to_int !(outputs.uio_out) and oe = Bits.to_int !(outputs.uio_oe) in
    let drive p = if (oe lsr p) land 1 = 1 then (out lsr p) land 1 else 1 in
    host_clk := drive clk_pin;
    host_data := drive data_pin;
    if !host_clk = 0 then incr low_run
    else if !low_run > 0 then begin
      inhibits := !low_run :: !inhibits;
      low_run := 0
    end;
    (* UART receiver *)
    if (oe lsr tx) land 1 = 0 then widths_ok := false;
    let txl = (out lsr tx) land 1 in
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
         perr_after :=
           (if (oe lsr perr) land 1 = 1 then (out lsr perr) land 1 else -1) :: !perr_after;
         Hashtbl.reset samples;
         start := None
       end);
    prev_tx := txl;
    incr t;
    if !t > 5_000_000 then (if give_up then stalled := true else failwith "bench timeout")
  done;
  {
    checksum_ok;
    uart = List.rev !uart;
    widths_ok = !widths_ok;
    aborts = !aborts;
    late_aborts = !late_aborts;
    inhibits = List.rev !inhibits;
    held_off = !held_off;
    perr_after = List.rev !perr_after;
  }

let () =
  Printf.printf "=== PS/2 keyboard -> UART bridge through tt_um_dual's real pins ===\n";
  Printf.printf "  program: uE0 %d words, uE1 %d words, %d config bytes\n" (List.length phys_prog)
    (List.length protocol_prog) (List.length cfg_bytes);
  let ok = ref true in
  let check name c =
    Printf.printf "  %-62s %s\n" name (if c then "ok" else "FAIL");
    if not c then ok := false
  in
  let hex l = String.concat " " (List.map (Printf.sprintf "%02x") l) in
  (* "a" make, "a" break, Enter make, then patterns *)
  let keys = [ 0x1C; 0xF0; 0x1C; 0x5A; 0x00; 0xFF; 0x80 ] in
  let r = run (List.map (fun b -> (b, true)) keys) in
  Printf.printf "  keyboard sent %s\n  UART out     %s\n" (hex keys) (hex r.uart);
  Printf.printf "  CLK inhibits (cycles): %s; keyboard held off %d times\n"
    (String.concat " " (List.map string_of_int r.inhibits))
    r.held_off;
  check "load checksum" r.checksum_ok;
  check "UART bytes equal the key bytes, in order" (r.uart = keys);
  check "every TX edge within 1 cycle of a 434.03-cycle boundary" r.widths_ok;
  check "no frame abandoned (CLK never pulled low mid-frame)" (r.aborts = 0);
  check "startup inhibit of at least 100 us, then one per frame of at least a UART byte"
    (match r.inhibits with
     | first :: rest ->
       first >= 5000
       && List.length rest = List.length keys
       && List.for_all (fun n -> Float.of_int n >= 10.0 *. bit_cycles) rest
     | [] -> false);
  check "the keyboard was held off by the inhibit" (r.held_off >= List.length keys - 1);
  check "PERR low on good frames" (List.for_all (fun l -> l = 0) r.perr_after);

  let r = run ~phys_prog:(phys_prog_with ~inhibit:false ()) (List.map (fun b -> (b, true)) keys) in
  Printf.printf "  without the inhibit: UART out %s
" (hex r.uart);
  check "without the inhibit this keyboard loses bytes (the inhibit is needed)" (r.uart <> keys);

  (* the keyboard is part way through a frame (0x29, 4 bits sent) at go *)
  let mid = (0x29, setup + half + (2 * half * 4) + 300) in
  let rest = [ 0x1C; 0xF0 ] in
  let r = run ~mid_frame:mid (List.map (fun b -> (b, true)) rest) in
  Printf.printf "  keyboard mid-frame at go: UART %s, frames abandoned %d (after startup %d)
" (hex r.uart)
    r.aborts r.late_aborts;
  check "mid-frame at go: the frame is abandoned once and resent whole"
    (r.uart = 0x29 :: rest && r.aborts = 1 && r.late_aborts = 0);
  check "mid-frame at go: PERR stays low" (List.for_all (fun l -> l = 0) r.perr_after);
  let r =
    run ~phys_prog:(phys_prog_with ~startup:false ~inhibit:true ()) ~mid_frame:mid
      (List.map (fun b -> (b, true)) rest)
  in
  Printf.printf "  without the startup inhibit: UART %s
" (hex r.uart);
  check "without the startup inhibit the first byte is misread (it is needed)" (r.uart <> 0x29 :: rest);

  (* noise: a 10-cycle (200 ns) low spike in every CLK high phase *)
  let r = run ~spike:10 (List.map (fun b -> (b, true)) keys) in
  Printf.printf "  200 ns CLK spikes, filter on: UART %s
" (hex r.uart);
  check "CLK spikes are ignored with the glitch filter on" (r.uart = keys && r.aborts = 0);
  let r = run ~spike:10 ~cfg_bytes:cfg_no_filter ~give_up:true (List.map (fun b -> (b, true)) keys) in
  Printf.printf "  200 ns CLK spikes, filter off: %d UART bytes (first %s), frames abandoned %d, gave up after 5M cycles
"
    (List.length r.uart) (hex (List.filteri (fun i _ -> i < 4) r.uart)) r.aborts;
  check "the same spikes corrupt the stream without it (it is needed)" (r.uart <> keys || r.aborts > 0);

  let r = run [ (0x1C, true); (0x32, false); (0x5A, true) ] in
  Printf.printf "  bad-parity run: UART %s, PERR after each %s\n" (hex r.uart)
    (String.concat " " (List.map string_of_int r.perr_after));
  check "bad parity raises PERR; the bytes are still forwarded"
    (r.uart = [ 0x1C; 0x32; 0x5A ] && List.nth r.perr_after 0 = 0 && List.nth r.perr_after 2 = 1);

  Printf.printf "RESULT: %s\n" (if !ok then "PASS" else "FAIL");
  if not !ok then exit 1
