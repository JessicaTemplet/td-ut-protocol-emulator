open Hardcaml
open Signal
open Tt_core

(* Emits the Verilog for the formal Shadow proof (formal/shadow/,
   scripts/run_formal_shadow.sh), from the same Hardcaml source the tape-out
   uses:

     gen_formal_shadow.exe engine  -> µE0 alone (Engine.create_asic, SRAM macros as instances)
     gen_formal_shadow.exe compare -> the pin path into µE0's comparator
     gen_formal_shadow.exe dual    -> the whole dual-engine core (Dual.create_asic)

   `compare` is the one piece not taken whole from a module: it repeats
   dual.ml's three-line pin path (two-flop synchronizer, glitch filter) in
   front of Shadow.create, so the comparator can be proved on its own. The
   `dual` model, proved to a bounded depth with the real wiring, is the
   cross-check that this matches. *)

module Compare = struct
  module I = struct
    type 'a t = {
      clk       : 'a;
      rst_n     : 'a;
      run       : 'a;
      enable    : 'a; (* Shadow or Check mode bit *)
      settle    : 'a; [@bits 16]
      glitch_n  : 'a; [@bits 4]
      glitch_gap : 'a; [@bits 8]
      wire_in   : 'a; [@bits 8] (* the pins, as the pads see them *)
      claim     : 'a;
      hold      : 'a;
      claim_pc  : 'a; [@bits 9]
      pins_out  : 'a; [@bits 8]
      pins_oe   : 'a; [@bits 8]
      timestamp : 'a; [@bits 32]
      full      : 'a;
    } [@@deriving sexp_of, hardcaml]
  end

  module O = struct
    type 'a t = {
      push   : 'a;
      record : 'a; [@bits 64]
    } [@@deriving sexp_of, hardcaml]
  end

  let create (i : Signal.t I.t) =
    (* dual.ml: sync_spec, pins_sync, Glitch_filter *)
    let sync_spec = Reg_spec.create ~clock:i.clk ~clear:((~:) i.rst_n) () in
    let pins_sync = reg sync_spec (reg sync_spec i.wire_in) in
    let pins_in =
      (Glitch_filter.create
         { Glitch_filter.I.clk = i.clk; rst_n = i.rst_n; run = i.run; pins_in = pins_sync
         ; n = i.glitch_n; min_gap = i.glitch_gap })
        .Glitch_filter.O.pins_out
    in
    let s =
      Shadow.create
        { Shadow.I.clk = i.clk; rst_n = i.rst_n; enable = i.enable &: i.run; settle = i.settle
        ; claim = i.claim; hold = i.hold; claim_pc = i.claim_pc; pins_in; pins_out = i.pins_out
        ; pins_oe = i.pins_oe; timestamp = i.timestamp; full = i.full }
    in
    { O.push = s.Shadow.O.push; record = s.Shadow.O.record }
end

module E = Circuit.With_interface (Engine.I) (Engine.O)
module C = Circuit.With_interface (Compare.I) (Compare.O)
module D = Circuit.With_interface (Dual.I) (Dual.O)

let () =
  match Sys.argv with
  | [| _; "engine" |] -> Rtl.print Verilog (E.create_exn ~name:"engine" Engine.create_asic)
  | [| _; "compare" |] -> Rtl.print Verilog (C.create_exn ~name:"compare" Compare.create)
  | [| _; "dual" |] -> Rtl.print Verilog (D.create_exn ~name:"dual" Dual.create_asic)
  | _ -> prerr_endline "usage: gen_formal_shadow.exe engine|compare|dual"; exit 2
