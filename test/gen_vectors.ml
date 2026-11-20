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
