open Tt_core

(* Emits gl_test/spi_vectors.json: the SPI-master microcode words that
   test_tt_um_dual_spi.ml runs through the Cyclesim model, in a form the
   cocotb testbench (gl_test/test.py) can replay against the REAL shipped
   Verilog (RTL with the hard SRAM macro model, and the post-hardening
   gate-level netlist). Regenerate with scripts/run_gen_vectors.sh; the committed
   JSON is what cocotb reads, so cocotb needs no OCaml toolchain.

   The program definitions are the same ones test_tt_um_dual_spi.ml uses
   (each test exe is self-contained by project convention); if you change
   the microcode there, change it here and regenerate. *)

let half_period = 4
let master_tx_byte = 0xA5
let slave_tx_byte = 0x96
let sclk = 0
let mosi = 1
let miso = 2
let cs_n = 3
let data_flag = 4

let spi_master_prog tx_byte =
  let bits = List.init 8 (fun i -> (tx_byte lsr (7 - i)) land 1 = 1) in
  Engine.[ emit_state ~pin:cs_n ~level:false
         ; wait_edge ~pin:0 ~falling:true ~payload:half_period
         ]
  @ List.concat
      (List.mapi
         (fun i bit ->
           let last = i = 7 in
           Engine.
             [ emit_state ~pin:mosi ~level:bit
             ; wait_edge ~pin:0 ~falling:true ~payload:half_period
             ; emit_state ~pin:sclk ~level:true
             ; (if last then shift_in_push ~pin:miso else shift_in ~pin:miso)
             ; wait_edge ~pin:0 ~falling:true ~payload:half_period
             ; emit_state ~pin:sclk ~level:false
             ])
         bits)
  @ Engine.[ emit_state ~pin:cs_n ~level:true
           (* HALT: an edge-only wait (payload 0) on a pin nothing ever
              toggles. Programs must not fall off the end: unwritten SRAM
              is arbitrary on silicon (X in simulation), and Cyclesim's
              zero-filled RAM is what hides that. *)
           ; wait_edge ~pin:7 ~falling:true ~payload:0
           ]

let protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; branch_word ~bit:7 ~branch_if_one:true ~target:4
    ; emit_state ~pin:data_flag ~level:false
    ; branch_word ~bit:7 ~branch_if_one:false ~target:5
    ; emit_state ~pin:data_flag ~level:true
    ; fifo_pop_instr
    ]

let json_list l = "[" ^ String.concat ", " (List.map string_of_int l) ^ "]"

(* ---- I2C master READ (same microcode as test_tt_um_dual_i2c.ml) ---- *)
let sda = 0
let scl = 1
let i2c_addr_rw_byte = 0xB5
let i2c_slave_data_byte = 0x6C (* MSB=0 -> DATA_FLAG ends up low *)
let i2c_data_flag = 2
let stop_addr = 105

let i2c_master_read_prog =
  let addr_bits = List.init 8 (fun i -> (i2c_addr_rw_byte lsr (7 - i)) land 1 = 1) in
  let drive_bit ~pin ~bit = if bit then Engine.release_pin ~pin else Engine.emit_state ~pin ~level:false in
  Engine.
    [ release_pin ~pin:sda
    ; release_pin ~pin:scl
    ; wait_edge ~pin:0 ~falling:true ~payload:half_period
    ; emit_state ~pin:sda ~level:false
    ; wait_edge ~pin:0 ~falling:true ~payload:half_period
    ; emit_state ~pin:scl ~level:false
    ]
  @ List.concat_map
      (fun bit ->
        Engine.
          [ drive_bit ~pin:sda ~bit
          ; wait_edge ~pin:0 ~falling:true ~payload:half_period
          ; release_pin ~pin:scl
          ; wait_edge ~pin:0 ~falling:true ~payload:half_period
          ; emit_state ~pin:scl ~level:false
          ])
      addr_bits
  @ Engine.
      [ release_pin ~pin:sda
      ; wait_edge ~pin:0 ~falling:true ~payload:half_period
      ; release_pin ~pin:scl
      ; wait_edge ~pin:0 ~falling:true ~payload:half_period
      ; branch_cond ~pin:sda ~branch_if_high:true ~target:stop_addr
      ; emit_state ~pin:scl ~level:false
      ]
  @ List.concat
      (List.init 8 (fun i ->
           let last = i = 7 in
           Engine.
             [ release_pin ~pin:sda
             ; wait_edge ~pin:0 ~falling:true ~payload:half_period
             ; release_pin ~pin:scl
             ; (if last then shift_in_push ~pin:sda else shift_in ~pin:sda)
             ; wait_edge ~pin:0 ~falling:true ~payload:half_period
             ; emit_state ~pin:scl ~level:false
             ]))
  @ Engine.
      [ release_pin ~pin:sda
      ; wait_edge ~pin:0 ~falling:true ~payload:half_period
      ; release_pin ~pin:scl
      ; wait_edge ~pin:0 ~falling:true ~payload:half_period
      ; emit_state ~pin:scl ~level:false
      ]
  @ (* stop_addr: *)
  Engine.
    [ emit_state ~pin:sda ~level:false
    ; wait_edge ~pin:0 ~falling:true ~payload:half_period
    ; release_pin ~pin:scl
    ; wait_edge ~pin:0 ~falling:true ~payload:half_period
    ; release_pin ~pin:sda
    ; wait_edge ~pin:0 ~falling:true ~payload:half_period
    (* HALT (see the SPI program): stops the engine falling into unwritten SRAM *)
    ; wait_edge ~pin:7 ~falling:true ~payload:0
    ]

(* same uE1 program as [protocol_prog] but DATA_FLAG is pin 2 here *)
let i2c_protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; branch_word ~bit:7 ~branch_if_one:true ~target:4
    ; emit_state ~pin:i2c_data_flag ~level:false
    ; branch_word ~bit:7 ~branch_if_one:false ~target:5
    ; emit_state ~pin:i2c_data_flag ~level:true
    ; fifo_pop_instr
    ]

(* ---- USB low-speed receive (same programs/config/timing as test_usb_rx.ml;
   B = 32 cycles/bit, t0 = 12, t_wait = 27 from its calibration) ---- *)
let usb_b = 32
let usb_t0 = 12
let usb_t_wait = 27
let usb_dm = 0
let usb_dp = 1
let usb_flag_ok = 2
let usb_flag_done = 3

let usb_program =
  Engine.
    [ pipe_ctrl ~reset:true ~prev_level:true ~crc_init:false
    ; wait_edge ~pin:usb_dm ~falling:true ~payload:0
    ; wait_edge ~pin:usb_dm ~falling:true ~payload:usb_t0
    ; branch_cond ~pin:usb_dm ~branch_if_high:false ~target:5
    ; wait_edge ~pin:usb_dm ~falling:true ~payload:usb_t_wait
    ; branch_cond ~pin:usb_dp ~branch_if_high:true ~target:8
    ; branch_cond ~pin:usb_dm ~branch_if_high:true ~target:11
    ; branch_cond ~pin:usb_dm ~branch_if_high:false ~target:13
    ; release_pin ~pin:7
    ; pipe_bit ~pin:usb_dm
    ; branch_cond ~pin:usb_dm ~branch_if_high:false ~target:4
    ; pipe_bit ~pin:usb_dm
    ; branch_cond ~pin:usb_dm ~branch_if_high:true ~target:4
    ; pipe_status
    ; wait_edge ~pin:7 ~falling:true ~payload:0
    ]

let usb_protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; branch_word ~bit:15 ~branch_if_one:true ~target:3
    ; branch_word ~bit:15 ~branch_if_one:false ~target:0
    ; branch_word ~bit:0 ~branch_if_one:false ~target:8
    ; branch_word ~bit:1 ~branch_if_one:true ~target:8
    ; branch_word ~bit:2 ~branch_if_one:false ~target:8
    ; emit_state ~pin:usb_flag_ok ~level:true
    ; branch_word ~bit:15 ~branch_if_one:true ~target:9
    ; emit_state ~pin:usb_flag_ok ~level:false
    ; emit_state ~pin:usb_flag_done ~level:true
    ; fifo_pop_instr
    ]

let usb_cfg_bytes =
  let lo x = x land 0xFF and hi x = (x lsr 8) land 0xFF in
  [ 0b011011; 6; (2 lsl 4) lor 15; lo 0xA001; hi 0xA001; lo 0xFFFF; hi 0xFFFF; lo 0xB001; hi 0xB001 ]

let bits_of_byte_lsb x = List.init 8 (fun i -> (x lsr i) land 1)

let usb_crc16 bytes =
  let crc = ref 0xFFFF in
  List.iter
    (fun by ->
      List.iter
        (fun bit ->
          let fb = (!crc land 1) lxor bit in
          crc := !crc lsr 1;
          if fb = 1 then crc := !crc lxor 0xA001)
        (bits_of_byte_lsb by))
    bytes;
  lnot !crc land 0xFFFF

let usb_stuff bits =
  let out = ref [] and ones = ref 0 in
  List.iter
    (fun x ->
      out := x :: !out;
      if x = 1 then incr ones else ones := 0;
      if !ones = 6 then (out := 0 :: !out; ones := 0))
    bits;
  List.rev !out

let usb_nrzi bits =
  let level = ref 1 in
  List.map (fun x -> if x = 0 then level := 1 - !level; !level) bits

(* symbols: 1 = J, 0 = K, 2 = SE0; ends with EOP (SE0 SE0 J) *)
let usb_packet_symbols payload =
  let c = usb_crc16 payload in
  let bits =
    bits_of_byte_lsb 0x80 @ bits_of_byte_lsb 0xC3
    @ List.concat_map bits_of_byte_lsb (payload @ [ c land 0xFF; (c lsr 8) land 0xFF ])
  in
  usb_nrzi (usb_stuff bits) @ [ 2; 2; 1 ]

let usb_payload = [ 0x80; 0x06; 0x00; 0x01; 0x00; 0x00; 0x40; 0x00 ] (* GET_DESCRIPTOR *)

(* ---- USB low-speed TRANSMIT (same program and profile as
   test_tt_um_dual_usb_tx.ml; 33 cycles a bit, i.e. 1.5 Mbit/s at 50 MHz).
   µE1 decides the packet at run time (TX_PUSH, last byte flagged); µE0
   sends it with one EMIT_TX per line bit, D+ the complement of D- in the
   same cycle, appends the CRC, then the EOP. ---- *)
let usb_tx_t = 30 (* WAIT payload; a bit cell is t + 3 cycles *)
let usb_tx_cell = usb_tx_t + 3

(* USB profile with crc_out_invert (bit 7): the CRC goes out complemented *)
let usb_tx_cfg_bytes =
  let lo x = x land 0xFF and hi x = (x lsr 8) land 0xFF in
  [ 0b1001_1011; 6; (2 lsl 4) lor 15; lo 0xA001; hi 0xA001; lo 0xFFFF; hi 0xFFFF; lo 0xB001; hi 0xB001 ]

let usb_tx_program =
  let t = usb_tx_t in
  let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n in
  Engine.
    [ pipe_ctrl_ext ~tx_reset:true ~prev_level:true ()
    ; emit_state ~pin:usb_dm ~level:true (* J *)
    ; emit_state ~pin:usb_dp ~level:false
    ; wait t (* 3: data loop *)
    ; emit_tx ~differential:true ~pin:usb_dm ()
    ; branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target:3
    ; pipe_ctrl_ext ~tx_crc:true ()
    ; wait (t - 1) (* the pipe_ctrl costs the cycle *)
    ; emit_tx ~differential:true ~pin:usb_dm ()
    ; release_pin ~pin:7 (* no-op standing in for the branch *)
    ; wait t (* 10: CRC loop *)
    ; emit_tx ~differential:true ~pin:usb_dm ()
    ; branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target:10
    ; wait t
    ; emit_state ~pin:usb_dm ~level:false (* SE0 *)
    ; emit_state ~pin:usb_dp ~level:false
    ; wait ((2 * t) + 4) (* two cells of SE0 *)
    ; emit_state ~pin:usb_dm ~level:true (* J *)
    ; wait t
    ; release_pin ~pin:usb_dm
    ; release_pin ~pin:usb_dp
    ; wait_edge ~pin:7 ~falling:true ~payload:0 (* halt *)
    ]

let usb_tx_packet = 0x80 :: 0xC3 :: usb_payload (* SYNC, DATA0, GET_DESCRIPTOR *)

let usb_tx_protocol_prog =
  let n = List.length usb_tx_packet in
  List.mapi (fun k b -> Protocol_engine.tx_push ~last:(k = n - 1) b) usb_tx_packet
  @ [ Protocol_engine.fifo_pop_instr (* halt *) ]

(* the expected line, one symbol per bit cell: 1 = J, 0 = K, 2 = SE0 *)
let usb_tx_symbols =
  let c = usb_crc16 usb_payload in
  usb_nrzi (usb_stuff (List.concat_map bits_of_byte_lsb (usb_tx_packet @ [ c land 0xFF; (c lsr 8) land 0xFF ])))
  @ [ 2; 2; 1 ]

(* ---- USB low-speed receive with bit-clock recovery (same program and
   profile as test_usb_rx_recovery.ml). The sender's clock is 1.5% fast
   (USB low speed's tolerance) with +-2 cycles of edge jitter; the line is
   given as one symbol per clock cycle so cocotb replays exactly what
   Cyclesim saw. The jitter comes from a fixed LCG, not Random, so the
   vector does not depend on the OCaml version. ---- *)
let rec_period = 33.0

let usb_rec_cfg_bytes =
  let fixed = int_of_float (rec_period *. 256.0) in
  usb_cfg_bytes @ List.init 7 (fun _ -> 0)
  @ [ 1 lor (usb_dm lsl 1) lor (1 lsl 4); fixed land 0xFF; (fixed lsr 8) land 0xFF; (fixed lsr 16) land 0x0F; 8; 1 lor (4 lsl 1) ]

let usb_rec_program =
  Engine.
    [ branch_cond ~pin:usb_dm ~branch_if_high:false ~target:0 (* wait for idle J *)
    ; pipe_ctrl ~reset:true ~prev_level:true ~crc_init:false
    ; pipe_sync
    ; branch_cond ~pin:usb_dp ~branch_if_high:true ~target:6
    ; branch_cond ~pin:usb_dm ~branch_if_high:true ~target:8
    ; branch_cond ~pin:usb_dm ~branch_if_high:false ~target:10
    ; pipe_bit ~pin:usb_dm
    ; branch_cond ~pin:7 ~branch_if_high:false ~target:2
    ; pipe_bit ~pin:usb_dm
    ; branch_cond ~pin:7 ~branch_if_high:false ~target:2
    ; pipe_status
    ; wait_edge ~pin:7 ~falling:true ~payload:0
    ]

(* µE1 for the recovery vector: test_usb_rx.ml's verdict, plus a DEGRADED
   flag from the status word's margin (bit 7: an edge a quarter bit or
   more off), raised whether or not the CRC passes *)
let usb_flag_degraded = 4

let usb_rec_protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; branch_word ~bit:15 ~branch_if_one:true ~target:3
    ; branch_word ~bit:15 ~branch_if_one:false ~target:0
    ; branch_word ~bit:7 ~branch_if_one:false ~target:5
    ; emit_state ~pin:usb_flag_degraded ~level:true
    ; branch_word ~bit:0 ~branch_if_one:false ~target:10
    ; branch_word ~bit:1 ~branch_if_one:true ~target:10
    ; branch_word ~bit:2 ~branch_if_one:false ~target:10
    ; emit_state ~pin:usb_flag_ok ~level:true
    ; branch_word ~bit:15 ~branch_if_one:true ~target:11
    ; emit_state ~pin:usb_flag_ok ~level:false
    ; emit_state ~pin:usb_flag_done ~level:true
    ; fifo_pop_instr
    ]

let usb_rec_line ~offset ~jitter symbols =
  let seed = ref 12345 in
  let rnd () = seed := ((!seed * 1103515245) + 12345) land 0x7FFFFFFF; float_of_int (!seed lsr 8) /. 8388608.0 in
  let syms = Array.of_list symbols in
  let n = Array.length syms in
  let pt = rec_period *. (1.0 +. offset) in
  let lead = 60.0 in
  let b = Array.init (n + 1) (fun k ->
    lead +. (float_of_int k *. pt) +. (if k > 0 && k < n then (rnd () *. 2.0 *. jitter) -. jitter else 0.0))
  in
  let total = int_of_float b.(n) + 400 in
  let k = ref 0 in
  List.init total (fun t ->
    let tf = float_of_int t in
    while !k < n && b.(!k + 1) <= tf do incr k done;
    if tf < b.(0) || !k >= n then 1 else syms.(!k))

(* ---- 10 Mbit Ethernet receive at 50 MHz (5 clocks a bit; same program
   and profile as test_ethernet.ml): Manchester decoding in the clock
   recovery, a hunt for the start-of-frame delimiter, CRC-32 judged at the
   last whole byte. One 64-byte frame with +-0.25 cycle of edge jitter, and
   the same frame with one data bit flipped; one line symbol per clock
   cycle, jitter from a fixed LCG. ---- *)
let eth_rx = 0
let eth_flag_ok = 2
let eth_flag_done = 3
let eth_flag_lost = 5

let eth_cfg_bytes =
  let fixed = 5 * 256 in
  [ 0x58; 0; 15; 0x20; 0x83; 0xFF; 0xFF; 0xE3; 0x20; 0xB8; 0xED; 0xFF; 0xFF; 0xBB; 0xDE; 0
  ; 1 lor (eth_rx lsl 1) lor (2 lsl 4) lor 0x80; fixed land 0xFF; (fixed lsr 8) land 0xFF; (fixed lsr 16) land 0x0F
  ; 1; 0; 0xD5; 3 ]

let eth_program =
  Engine.
    [ branch_cond ~pin:eth_rx ~branch_if_high:false ~target:0
    ; pipe_ctrl ~reset:true ~prev_level:false ~crc_init:false
    ; pipe_run ~pin:eth_rx
    ; branch_flag ~flag:flag_rx_lost ~branch_if_set:false ~target:5
    ; emit_state ~pin:eth_flag_lost ~level:true
    ; pipe_status
    ; wait_edge ~pin:7 ~falling:true ~payload:0
    ]

let eth_protocol_prog =
  Protocol_engine.
    [ fifo_pop_instr
    ; branch_word ~bit:15 ~branch_if_one:false ~target:0
    ; branch_word ~bit:0 ~branch_if_one:false ~target:5
    ; emit_state ~pin:eth_flag_ok ~level:true
    ; branch_word ~bit:15 ~branch_if_one:true ~target:6
    ; emit_state ~pin:eth_flag_ok ~level:false
    ; emit_state ~pin:eth_flag_done ~level:true
    ; fifo_pop_instr
    ]

let eth_crc32 bytes =
  let c = ref 0xFFFFFFFF in
  List.iter (fun b -> List.iter (fun bit -> let fb = (!c land 1) lxor bit in c := !c lsr 1; if fb = 1 then c := !c lxor 0xEDB88320) (bits_of_byte_lsb b)) bytes;
  !c lxor 0xFFFFFFFF

let eth_frame =
  let body = [ 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0xFF; 0x02; 0x00; 0x5E; 0x10; 0x00; 0x01; 0x08; 0x00 ]
             @ List.init 46 (fun k -> (k * 37) land 0xFF) in
  let fcs = eth_crc32 body in
  body @ List.init 4 (fun k -> (fcs lsr (8 * k)) land 0xFF)

let eth_line ~jitter bytes =
  let seed = ref 4242 in
  let rnd () = seed := ((!seed * 1103515245) + 12345) land 0x7FFFFFFF; float_of_int (!seed lsr 8) /. 8388608.0 in
  let bits = Array.of_list (List.concat_map bits_of_byte_lsb (List.init 7 (fun _ -> 0x55) @ [ 0xD5 ] @ bytes)) in
  let n = Array.length bits in
  let h = Array.init ((2 * n) + 1) (fun m -> 40.0 +. (float_of_int m *. 2.5) +. (if m > 0 then (rnd () *. 2.0 *. jitter) -. jitter else 0.0)) in
  let level m = if m >= 2 * n then 1 else (let b = bits.(m / 2) in if m land 1 = 0 then 1 - b else b) in
  let m = ref 0 in
  List.init (int_of_float h.(2 * n) + 100) (fun t ->
    let tf = float_of_int t in
    if tf < h.(0) then 1 else (while !m < 2 * n && h.(!m + 1) <= tf do incr m done; level !m))

(* ---- Loopback self-test (same program and configuration as
   test_tt_um_dual_selftest.ml). The configuration's 25th byte is the
   loopback mask (profile_table.ml): uio pin 0 reads the chip's own output
   and its pad is never driven. µE1 pushes a USB DATA0 packet; µE0 sends
   each line bit through the transmit pipe (NRZI, stuffing, CRC16
   appended) and samples it back through the receive pipe a few cycles
   later; µE1 checks the status word (CRC good, no stuffing error, byte
   aligned, 6 bytes) and raises the PASS flag. Nothing needs to be
   attached to the chip. ---- *)
let st_line = 0
let st_flag_ok = 4
let st_flag_done = 5
let st_wait = 4 (* emit -> sample: output register + 2-FF synchronizer + margin *)
let st_cfg_bytes = usb_tx_cfg_bytes @ List.init (Profile_table.loopback_index - 9) (fun _ -> 0) @ [ 1 lsl st_line ]
let st_packet = [ 0x80; 0xC3; 0xFF; 0xFF ] (* SYNC, DATA0, two all-ones bytes: stuffing *)

let st_program =
  let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n in
  Engine.
    [ pipe_ctrl_ext ~reset:true ~prev_level:true ~tx_reset:true () (* both pipes, idle J *)
    ; emit_state ~pin:st_line ~level:true (* J *)
    ; wait 8
    ; emit_tx ~pin:st_line () (* 3: data loop *)
    ; wait st_wait
    ; pipe_bit ~pin:st_line
    ; branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target:3
    ; pipe_ctrl_ext ~tx_crc:true ()
    ; emit_tx ~pin:st_line () (* 8: CRC loop *)
    ; wait st_wait
    ; pipe_bit ~pin:st_line
    ; branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target:8
    ; pipe_status
    ; release_pin ~pin:st_line
    ; wait_edge ~pin:7 ~falling:true ~payload:0 (* halt *)
    ]

let st_protocol_prog =
  let fail = 15 in
  let n = List.length st_packet in
  List.mapi (fun k b -> Protocol_engine.tx_push ~last:(k = n - 1) b) st_packet
  @ Protocol_engine.
      [ fifo_pop_instr (* 4 *)
      ; branch_word ~bit:15 ~branch_if_one:true ~target:7 (* status word *)
      ; branch_word ~bit:15 ~branch_if_one:false ~target:4 (* data byte: next *)
      ; branch_word ~bit:0 ~branch_if_one:false ~target:fail (* crc_ok *)
      ; branch_word ~bit:1 ~branch_if_one:true ~target:fail (* stuff_err *)
      ; branch_word ~bit:2 ~branch_if_one:false ~target:fail (* aligned *)
      ; branch_word ~bit:8 ~branch_if_one:true ~target:fail (* bytes = 6 = 0b0000110 *)
      ; branch_word ~bit:9 ~branch_if_one:false ~target:fail
      ; branch_word ~bit:10 ~branch_if_one:false ~target:fail
      ; branch_word ~bit:11 ~branch_if_one:true ~target:fail
      ; emit_state ~pin:st_flag_ok ~level:true
      ; emit_state ~pin:st_flag_done ~level:true (* 15 *)
      ; fifo_pop_instr (* halt *)
      ]

(* ---- Shadow on-chip check (same programs and configuration as
   test_tt_um_dual_shadow.ml). Loopback on uio pin 4; µE1 holds it high in
   Drive; µE0 in Shadow claims high, low (wrong), high. Expected: two µE0
   trace records, a mismatch at pc 4 and an episode end at pc 6, read back
   through ui_in / uo_out. ---- *)
let sh_pin = 4
let sh_settle = 4

let sh_cfg_bytes =
  List.init Profile_table.loopback_index (fun _ -> 0)
  @ [ 1 lsl sh_pin; Profile_table.(mode_e0_shadow lor mode_trace_readout); sh_settle; 0; sh_settle; 0 ]

let sh_program =
  let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n in
  Engine.
    [ release_pin ~pin:7 (* no-op: a timed wait cannot come first *)
    ; wait 30
    ; emit_state ~pin:sh_pin ~level:true
    ; wait 20
    ; emit_state ~pin:sh_pin ~level:false
    ; wait 20
    ; emit_state ~pin:sh_pin ~level:true
    ; wait 20
    ; wait_edge ~pin:6 ~falling:true ~payload:0
    ]

let sh_protocol_prog = Protocol_engine.[ emit_state ~pin:sh_pin ~level:true; fifo_pop_instr ]

(* The deep trace: same setup, but µE0 claims pin 4 low (wrong) then high 34
   times, one claim every 42 cycles: 68 records, more than the 64 the SRAM
   holds, none dropped (the last 4 wait in the staging FIFO), and the store's
   pointers wrap. *)
let sh_deep_episodes = 34

let sh_deep_program =
  let wait n = Engine.wait_edge ~pin:7 ~falling:true ~payload:n in
  Engine.[ release_pin ~pin:7; wait 30 ]
  @ List.concat
      (List.init sh_deep_episodes (fun _ ->
           Engine.[ emit_state ~pin:sh_pin ~level:false; wait 40; emit_state ~pin:sh_pin ~level:true; wait 40 ]))
  @ Engine.[ wait_edge ~pin:6 ~falling:true ~payload:0 ]

(* the copied modules below keep a few test-only values *)
[@@@warning "-32"]

(* ---- UART 8N1 echo at 115200 baud: copied verbatim from test_tt_um_dual_uart.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module Uart = struct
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
end

(* ---- PS/2 keyboard -> UART bridge: copied verbatim from test_tt_um_dual_ps2.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module Ps2 = struct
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
end

(* ---- SWD host reading DPIDR: copied verbatim from test_tt_um_dual_swd.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module Swd = struct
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
end

(* ---- SPI target (mode 0) answering a 0x9F ID read and echoing: copied verbatim from test_tt_um_dual_spi_target.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module SpiTarget = struct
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
end

(* ---- I2C target: 6-bit I/O expander at 0x20 with clock stretching: copied verbatim from test_tt_um_dual_i2c_target.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module I2cTarget = struct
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
end

(* ---- CAN node (ID 0x123, 500 kbit/s) with ACK and CRC-gated outputs: copied verbatim from test_tt_um_dual_can.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module Can = struct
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
end

(* ---- 10 Mbit Ethernet transmit: copied verbatim from test_tt_um_dual_eth_tx.ml
   (scripts/check_vector_copies.sh fails if they differ) ---- *)
module EthTx = struct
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
end

(* ---- 10BASE-T link (frames on SEND, link pulses while idle): copied verbatim from
   test_tt_um_dual_eth_link.ml ---- *)
module EthLink = struct
  let tx_pin = 0
  let sent_pin = 3
  let underrun_pin = 4
  let send_pin = 5
  let prescale = 255
  let p = 5
  let slots = 16
  let slot_ticks = 195
  (* clocks TX+ stays high in a link pulse, and how many instructions keep
     the line high after a frame (TP_IDL) *)
  let pulse_pad = 4
  let tp_idl_pad = 12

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

  let decode halves =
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
    (bytes bits, !bad, Array.length h mod (2 * p))

  (* ---- the program ---- *)
  let cfg =
    [ 0xD8; 0; 0x8F; 0x20; 0x83; 0xFF; 0xFF; 0xE3; 0x20; 0xB8; 0xED; 0xFF; 0xFF; 0xBB; 0xDE; 0; 0; 0; p; 0; 0; 0; 0; 0 ]

  let phys =
    (* two copies of the 16 ms loop: A checks for SEND going high, B (after
       a frame) for SEND going low, so the link pulses never stop while the
       host takes its time; B hands over to A at the same slot, so the count
       is not disturbed *)
    let pulse = 6 in
    let nlp_a = 3 in
    let slots_a = nlp_a + pulse in
    let send = slots_a + (2 * slots) + 2 in
    let after_underrun = send + 4 in
    let nlp_b = after_underrun + tp_idl_pad + 4 in
    let slots_b = nlp_b + pulse in
    let drop = slots_b + (2 * slots) + 2 in
    Engine.(
      let always target =
        (* the transmit pipe's `more` flag does not change while nothing is
           sent, so this pair always branches *)
        [ branch_flag ~flag:flag_tx_more ~branch_if_set:true ~target
        ; branch_flag ~flag:flag_tx_more ~branch_if_set:false ~target
        ]
      in
      let link_pulse =
        (emit_state ~pin:tx_pin ~level:true :: List.init pulse_pad (fun _ -> emit_state ~pin:(tx_pin + 1) ~level:false))
        @ [ emit_state ~pin:tx_pin ~level:false ]
      in
      let loop check =
        List.concat (List.init slots (fun k -> [ wait_edge ~pin:7 ~falling:true ~payload:slot_ticks; check k ]))
      in
      [ release_pin ~pin:6 (* a timed wait cannot be the first instruction *)
      ; emit_state ~pin:(tx_pin + 1) ~level:false
      ; emit_state ~pin:tx_pin ~level:false (* idle: zero differential *)
      ]
      (* nlp_a *)
      @ link_pulse
      @ loop (fun _ -> branch_cond ~pin:send_pin ~branch_if_high:true ~target:send)
      @ always nlp_a
      (* send *)
      @ [ pipe_ctrl_ext ~tx_reset:true ()
        ; emit_tx_run ~differential:true ~pin:tx_pin ()
        ; branch_flag ~flag:flag_tx_underrun ~branch_if_set:false ~target:after_underrun
        ; emit_state ~pin:underrun_pin ~level:true
        ]
      @ List.init tp_idl_pad (fun _ -> emit_state ~pin:(tx_pin + 1) ~level:false)
      @ [ emit_state ~pin:tx_pin ~level:false (* end of TP_IDL: back to idle *)
        ; emit_state ~pin:sent_pin ~level:true
        ]
      @ always slots_b (* the 16 ms count starts at TP_IDL *)
      (* nlp_b *)
      @ link_pulse
      @ loop (fun k -> branch_cond ~pin:send_pin ~branch_if_high:false ~target:(drop + (3 * k)))
      @ always nlp_b
      (* drop: SEND is low after slot k; SENT down, carry on in A after slot k *)
      @ List.concat
          (List.init slots (fun k -> emit_state ~pin:sent_pin ~level:false :: always (slots_a + (2 * (k + 1))))))

  let protocol =
    let frame = preamble @ body in
    let n = List.length frame in
    Protocol_engine.(
      [ branch_pin ~pin:send_pin ~branch_if_high:false ~target:0 ]
      @ List.mapi (fun k b -> tx_push ~last:(k = n - 1) b) frame
      @ [ branch_pin ~pin:send_pin ~branch_if_high:true ~target:(n + 1)
        ; (* nothing is ever popped, so bit 15 of the last word stays 0 *)
          branch_word ~bit:15 ~branch_if_one:false ~target:0
        ])
end

[@@@warning "+32"]

let () =
  match Array.to_list Sys.argv with
  | [ _; "shadow_deep" ] ->
    let records =
      List.concat
        (List.init sh_deep_episodes (fun e ->
             [ Printf.sprintf "{\"end\": 0, \"pc\": %d, \"mask\": %d}" (2 + (4 * e)) (1 lsl sh_pin)
             ; Printf.sprintf "{\"end\": 1, \"pc\": %d}" (4 + (4 * e))
             ]))
    in
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"pins\": {\"line\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"cycles\": %d,\n  \"records\": [%s]\n}\n"
      (json_list sh_cfg_bytes) sh_pin (json_list sh_deep_program) (json_list sh_protocol_prog)
      (200 + (sh_deep_episodes * 84)) (String.concat ", " records)
  | [ _; "spi_target" ] ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"half\": 25,\n  \"id_bytes\": %s,\n  \"pins\": {\"cs\": %d, \"sck\": %d, \"mosi\": %d, \"miso\": %d},\n  \"phys\": %s,\n  \"protocol\": %s\n}\n"
      (json_list SpiTarget.cfg_bytes) (json_list SpiTarget.id_bytes) SpiTarget.cs SpiTarget.sck SpiTarget.mosi
      SpiTarget.miso (json_list SpiTarget.phys_prog) (json_list SpiTarget.protocol_prog)
  | [ _; "i2c_target" ] ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"address\": %d,\n  \"pins\": {\"scl\": %d, \"sda\": %d},\n  \"phys\": %s,\n  \"protocol\": %s\n}\n"
      (json_list I2cTarget.cfg_bytes) I2cTarget.address I2cTarget.scl I2cTarget.sda
      (json_list I2cTarget.phys_prog) (json_list I2cTarget.protocol_prog)
  | [ _; "can" ] ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"bit_cycles\": %d,\n  \"node_id\": %d,\n  \"pins\": {\"rx\": %d, \"tx\": %d, \"pad\": %d, \"commit\": %d},\n  \"phys\": %s,\n  \"protocol\": %s\n}\n"
      (json_list Can.cfg_bytes) Can.bit_t Can.node_id Can.rx Can.tx Can.pad Can.commit
      (json_list Can.phys_prog) (json_list Can.protocol_prog)
  | [ _; "swd" ] ->
    Printf.printf
      "{
  \"prescale\": 0,
  \"cfg\": %s,
  \"bit_cycles\": %.4f,
  \"dpidr\": %d,
  \"pins\": {\"swclk\": %d, \"swdio\": %d, \"tx\": %d, \"err\": %d, \"perr\": %d},
  \"phys\": %s,
  \"protocol\": %s
}
"
      (json_list Swd.cfg_bytes) Swd.bit_cycles Swd.dpidr Swd.swclk Swd.swdio Swd.tx Swd.err Swd.perr
      (json_list Swd.phys_prog) (json_list Swd.protocol_prog)
  | [ _; "ps2" ] ->
    Printf.printf
      "{
  \"prescale\": 0,
  \"cfg\": %s,
  \"bit_cycles\": %.4f,
  \"half\": %d,
  \"setup\": %d,
  \"inhibit_hold\": %d,
  \"pins\": {\"clk\": %d, \"data\": %d, \"tx\": %d, \"perr\": %d},
  \"phys\": %s,
  \"protocol\": %s,
  \"frames\": [[28, true], [50, false], [90, true]]
}
"
      (json_list Ps2.cfg_bytes) Ps2.bit_cycles Ps2.half Ps2.setup Ps2.inhibit_hold Ps2.clk_pin Ps2.data_pin
      Ps2.tx Ps2.perr (json_list Ps2.phys_prog) (json_list Ps2.protocol_prog)
  | [ _; "uart" ] ->
    Printf.printf
      "{
  \"prescale\": 0,
  \"bit_cycles\": %.4f,
  \"idle_lead\": 4000,
  \"pins\": {\"rx\": %d, \"tx\": %d, \"ferr\": %d},
  \"phys\": %s,
  \"protocol\": %s,
  \"bytes\": %s
}
"
      Uart.bit_cycles Uart.rx Uart.tx Uart.ferr (json_list Uart.phys_prog) (json_list Uart.protocol_prog)
      (json_list [ 0x55; 0xA3 ])
  | [ _; "eth_tx" ] ->
    let p = 5 in
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"period\": %d,\n  \"cfg\": %s,\n  \"pins\": {\"tx\": %d, \"done\": %d, \"underrun\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"frame\": %s\n}\n"
      p (json_list (EthTx.cfg ~p ~crc:true)) EthTx.tx_pin EthTx.done_pin EthTx.underrun_pin
      (json_list (EthTx.phys ~p)) (json_list (EthTx.protocol ~last:true (EthTx.preamble @ EthTx.body)))
      (json_list EthTx.body)
  | [ _; "eth_link" ] ->
    Printf.printf
      "{\n  \"prescale\": %d,\n  \"period\": %d,\n  \"slots\": %d,\n  \"slot_ticks\": %d,\n  \"cfg\": %s,\n  \"pins\": {\"tx\": %d, \"sent\": %d, \"underrun\": %d, \"send\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"frame\": %s\n}\n"
      EthLink.prescale EthLink.p EthLink.slots EthLink.slot_ticks (json_list EthLink.cfg) EthLink.tx_pin
      EthLink.sent_pin EthLink.underrun_pin EthLink.send_pin (json_list EthLink.phys) (json_list EthLink.protocol)
      (json_list EthLink.body)
  | [ _; "shadow" ] ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"pins\": {\"line\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"records\": [{\"end\": 0, \"pc\": 4, \"mask\": %d}, {\"end\": 1, \"pc\": 6}]\n}\n"
      (json_list sh_cfg_bytes) sh_pin (json_list sh_program) (json_list sh_protocol_prog) (1 lsl sh_pin)
  | [ _; "eth" ] ->
    let bad = List.mapi (fun k b -> if k = 20 then b lxor 0x10 else b) eth_frame in
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cfg\": %s,\n  \"pins\": {\"rx\": %d, \"flag_ok\": %d, \"flag_done\": %d, \"flag_lost\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"good_line\": %s,\n  \"bad_line\": %s\n}\n"
      (json_list eth_cfg_bytes) eth_rx eth_flag_ok eth_flag_done eth_flag_lost (json_list eth_program)
      (json_list eth_protocol_prog) (json_list (eth_line ~jitter:0.25 eth_frame)) (json_list (eth_line ~jitter:0.25 bad))
  | [ _; "usb_rec" ] ->
    let good = usb_packet_symbols usb_payload in
    let bad = List.mapi (fun i s -> if i = 40 then 1 - s else s) good in
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"offset\": 0.015,\n  \"cfg\": %s,\n  \"pins\": {\"dm\": %d, \"dp\": %d, \"flag_ok\": %d, \"flag_done\": %d, \"flag_degraded\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"good_line\": %s,\n  \"bad_line\": %s,\n  \"jittery_line\": %s\n}\n"
      (json_list usb_rec_cfg_bytes) usb_dm usb_dp usb_flag_ok usb_flag_done usb_flag_degraded
      (json_list usb_rec_program) (json_list usb_rec_protocol_prog)
      (json_list (usb_rec_line ~offset:0.015 ~jitter:2.0 good))
      (json_list (usb_rec_line ~offset:0.015 ~jitter:2.0 bad))
      (* exact clock, heavy jitter: the CRC still passes, the margin warns *)
      (json_list (usb_rec_line ~offset:0.0 ~jitter:7.0 good))
  | [ _; "selftest" ] ->
    Printf.printf
      "{
  \"prescale\": 0,
  \"cfg\": %s,
  \"pins\": {\"line\": %d, \"ok\": %d, \"done\": %d},
  \"phys\": %s,
  \"protocol\": %s
}
"
      (json_list st_cfg_bytes) st_line st_flag_ok st_flag_done (json_list st_program)
      (json_list st_protocol_prog)
  | [ _; "usb_tx" ] ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"cell\": %d,\n  \"cfg\": %s,\n  \"pins\": {\"dm\": %d, \"dp\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"symbols\": %s\n}\n"
      usb_tx_cell (json_list usb_tx_cfg_bytes) usb_dm usb_dp (json_list usb_tx_program)
      (json_list usb_tx_protocol_prog) (json_list usb_tx_symbols)
  | [ _; "usb" ] ->
    let good = usb_packet_symbols usb_payload in
    let bad = List.mapi (fun i s -> if i = 36 then 1 - s else s) good in
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"b\": %d,\n  \"lead\": 40,\n  \"cfg\": %s,\n  \"pins\": {\"dm\": %d, \"dp\": %d, \"flag_ok\": %d, \"flag_done\": %d},\n  \"phys\": %s,\n  \"protocol\": %s,\n  \"good_symbols\": %s,\n  \"bad_symbols\": %s\n}\n"
      usb_b (json_list usb_cfg_bytes) usb_dm usb_dp usb_flag_ok usb_flag_done
      (json_list usb_program) (json_list usb_protocol_prog) (json_list good) (json_list bad)
  | [ _; "i2c" ] ->
    (* the halt is appended after stop_addr's code, so stop_addr is unchanged *)
    assert (List.length i2c_master_read_prog - 7 = stop_addr);
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"half_period\": %d,\n  \"addr_rw_byte\": %d,\n  \"slave_data_byte\": %d,\n  \"pins\": {\"sda\": %d, \"scl\": %d, \"data_flag\": %d},\n  \"phys\": %s,\n  \"protocol\": %s\n}\n"
      half_period i2c_addr_rw_byte i2c_slave_data_byte sda scl i2c_data_flag
      (json_list i2c_master_read_prog)
      (json_list i2c_protocol_prog)
  | _ ->
    Printf.printf
      "{\n  \"prescale\": 0,\n  \"half_period\": %d,\n  \"master_tx_byte\": %d,\n  \"slave_tx_byte\": %d,\n  \"pins\": {\"sclk\": %d, \"mosi\": %d, \"miso\": %d, \"cs_n\": %d, \"data_flag\": %d},\n  \"phys\": %s,\n  \"protocol\": %s\n}\n"
      half_period master_tx_byte slave_tx_byte sclk mosi miso cs_n data_flag
      (json_list (spi_master_prog master_tx_byte))
      (json_list protocol_prog)
