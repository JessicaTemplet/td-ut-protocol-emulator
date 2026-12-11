(* With TDUT_VCD=<dir> set, the first TDUT_VCD_MAX (default 1) simulations a
   test creates are also written to <dir>/<name>_<n>.vcd, for
   scripts/run_sigrok.sh. Unset, it does nothing. *)
open Hardcaml

let count = Hashtbl.create 4

let wrap name sim =
  match Sys.getenv_opt "TDUT_VCD" with
  | None | Some "" -> sim
  | Some dir ->
    let n = try Hashtbl.find count name + 1 with Not_found -> 1 in
    Hashtbl.replace count name n;
    let max = Option.bind (Sys.getenv_opt "TDUT_VCD_MAX") int_of_string_opt in
    if n > Option.value max ~default:1 then sim
    else
    let oc = Out_channel.open_text (Printf.sprintf "%s/%s_%d.vcd" dir name n) in
    at_exit (fun () -> Out_channel.close oc);
    Vcd.wrap oc sim
