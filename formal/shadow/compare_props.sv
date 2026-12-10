// Part 2 of the formal Shadow proof: the comparator never logs a mismatch
// against a wire that follows the claims.
//
// The pin path into µE0's comparator (the real Hardcaml RTL, compare.v: the
// two-flop synchronizer, the glitch filter and Shadow.create, wired as in
// dual.ml). Everything is free except:
//   * reset for the first cycle, off afterwards; `run` never falls (the
//     loader's latch), the Shadow/Check enable may change at any time;
//   * the claims change only as part 1 (engine_props.sv) proves µE0's do:
//     pins_out/pins_oe differ from the last cycle only with claim or hold up;
//   * the wire follows the claims: every pin with pins_oe set shows pins_out
//     (nothing else drives a pin the engine drives); the others are free;
//   * while running, settle >= Dual.sync_latency (2) and the glitch filter is
//     off (n = 0, min_gap = 0), the settings Shadow is documented for;
//   * the trace store is never full (`bad`, the mismatch, does not depend on
//     it; a full store only drops the record).
// Property: no record that opens a mismatch episode is ever pushed.
module compare_props (
    input clk, input rst_n, input run, input enable,
    input [15:0] settle, input [3:0] glitch_n, input [7:0] glitch_gap,
    input [7:0] ext, input claim, input hold, input [8:0] claim_pc,
    input [7:0] pins_out, input [7:0] pins_oe, input [31:0] timestamp
);
  wire push;
  wire [63:0] record;
`ifdef CONTROL
  wire [7:0] wire_in = ((pins_oe & pins_out) | (~pins_oe & ext)) ^ 8'h01;  // pin 0 stuck wrong
`else
  wire [7:0] wire_in = (pins_oe & pins_out) | (~pins_oe & ext);
`endif
  compare dut (
      .clk(clk), .rst_n(rst_n), .run(run), .enable(enable), .settle(settle),
      .glitch_n(glitch_n), .glitch_gap(glitch_gap), .wire_in(wire_in),
      .claim(claim), .hold(hold), .claim_pc(claim_pc), .pins_out(pins_out),
      .pins_oe(pins_oe), .timestamp(timestamp), .full(1'b0),
      .push(push), .record(record)
  );

  reg init = 1'b1;
  always @(posedge clk) init <= 1'b0;
  always @* if (init) assume (!rst_n); else assume (rst_n);
  // `run` is the loader's latch (dual_loader.ml): once up it stays up until
  // reset. `enable` (the mode bit) stays free: µE1's CFG_WR can change it.
  reg run_was = 1'b0;
  always @(posedge clk) run_was <= run;
  always @* if (run_was) assume (run);

  reg [15:0] last;
  always @(posedge clk) last <= {pins_out, pins_oe};
  always @* if (!init) assume ({pins_out, pins_oe} == last || claim || hold);

`ifdef GLITCH
  // the stability filter on: a change reaches the comparator n cycles later
  // and the filter length fixed while running (a longer one set mid-run
  // delays a change already in flight past its compare)
  always @* if (run) assume (settle >= 16'd2 + glitch_n && glitch_gap == 8'd0);
  reg [3:0] n_was;
  always @(posedge clk) n_was <= glitch_n;
  always @* if (run_was) assume (glitch_n == n_was);
`else
  always @* if (run) assume (settle >= 16'd2 && glitch_n == 4'd0 && glitch_gap == 8'd0);
`endif

  always @* if (!init) assert (!(push && !record[63]));

  // Not vacuous: claims on driven pins happen while the comparator is on.
  // The `control` task (-D CONTROL) breaks the wire on pin 0 and must FAIL,
  // so the assertion can fire.
  cover property (!init && run && enable && claim && pins_oe != 8'd0);
endmodule
