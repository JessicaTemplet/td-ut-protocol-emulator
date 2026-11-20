open Hardcaml
open Signal

(* ============================================================
   Shadow trace store: 64 records per engine in one 512x8 SRAM macro
   (the same RM_IHPSG13_1P_512x8_c3_bm_bist part the instruction memories
   use), behind a 4-record flip-flop staging FIFO.

   Shadow (shadow.ml) pushes a 64-bit record in the cycle of the compare
   that made it. The record lands in the staging FIFO (the old 4 x 64 trace
   FIFO, unchanged), and a drain writes it into the SRAM one byte per write
   cycle: record r, byte k at address 8r + k, so the host's byte-wise readout
   maps straight onto the macro's shape. Only then does it count: `count`
   (0..64) is the number of complete records in the SRAM, oldest first, and
   the readout only ever shows those, so a record is never seen half
   written. `pending` says the staging FIFO still holds records on their way
   in. Shadow sees `full` = staging full, and drops and counts exactly as it
   did with the 4-deep FIFO.

   The macro has one address port. Writes and readout reads share it, and a
   write cycle is never followed by another, so the readout gets the port at
   least every other cycle: a host's byte select reaches `head_byte` within
   4 cycles, however busy the drain is. The drain therefore takes 16 cycles
   per record (320 ns at 50 MHz); a burst of records faster than that is
   absorbed by the 4 staging slots, and beyond them dropped and counted.

   `head_byte` is a register loaded only after a read cycle (on a write
   cycle the macro's output shows the byte written, write-through), so it
   never shows drain traffic. It reads 0 while count = 0: the SRAM is not
   reset, and an empty store must not show what it powered up as.
   ============================================================ *)

let records = 64
let count_bits = 7 (* 0..64 *)

(* One 512x8 synchronous single-port RAM: read data one cycle after the
   address, write-through on a write. [Sram.byte_lane] is the hard macro;
   this is the Cyclesim model of the same contract. *)
let behavioral_ram ~instance:_ ~clk ~write_enable ~addr ~din =
  (Ram.create ~collision_mode:Ram.Collision_mode.Write_before_read ~size:512
     ~write_ports:[| { Write_port.write_clock = clk; write_address = addr; write_enable; write_data = din } |]
     ~read_ports:[| { Read_port.read_clock = clk; read_address = addr; read_enable = one 1 } |]
     ()).(0)

let create ~ram ~instance ~clk ~rst_n ~push ~record ~pop ~byte_sel =
  let spec = Reg_spec.create ~clock:clk ~clear:((~:) rst_n) () in
  let stage_pop = wire 1 in
  let stage_head, stage_empty, stage_full, _ =
    Shadow_fifo.create_sized ~depth:4 ~ptr_width:2 ~clk ~rst_n ~push ~push_data:record ~pop:stage_pop
  in
  let count = wire count_bits and beat = wire 3 and wr_rec = wire 6 and rd_rec = wire 6 in
  let prev_write = wire 1 in
  let store_full = count ==:. records in
  let write = (~:stage_empty) &: (~:store_full) &: (~:prev_write) in
  prev_write <== reg spec write;
  let commit = write &: (beat ==:. 7) in
  let do_pop = pop &: (count <>:. 0) in
  stage_pop <== commit;
  beat <== reg_fb ~enable:(one 1) spec ~width:3 ~f:(fun cur -> mux2 write (cur +:. 1) cur);
  wr_rec <== reg_fb ~enable:(one 1) spec ~width:6 ~f:(fun cur -> mux2 commit (cur +:. 1) cur);
  rd_rec <== reg_fb ~enable:(one 1) spec ~width:6 ~f:(fun cur -> mux2 do_pop (cur +:. 1) cur);
  count
  <== reg_fb ~enable:(one 1) spec ~width:count_bits ~f:(fun cur ->
        mux2 (commit &: (~:do_pop)) (cur +:. 1) (mux2 (do_pop &: (~:commit)) (cur -:. 1) cur));
  let din = mux beat (List.init 8 (fun k -> select stage_head ((8 * k) + 7) (8 * k))) in
  let addr = mux2 write (concat_msb [ wr_rec; beat ]) (concat_msb [ rd_rec; byte_sel ]) in
  let dout = ram ~instance ~clk ~write_enable:write ~addr ~din in
  let read_last = reg spec (~:write) in
  let held = reg_fb ~enable:(one 1) spec ~width:8 ~f:(fun cur -> mux2 read_last dout cur) in
  let head_byte = held &: repeat (count <>:. 0) 8 in
  (head_byte, count, ~:stage_empty, stage_full)
