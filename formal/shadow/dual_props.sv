// Cross-check of the formal Shadow proof, to a bounded depth: the whole
// dual-engine core (the real Hardcaml RTL, dual.v) with the real wiring
// between engine, pin path and comparator, so parts 1 and 2 are checked
// together and against dual.ml itself, not the copy of its pin path in
// compare.v.
//
// One core, µE0 driving (Shadow bit clear) with its comparator on (Check
// mode, chosen freely through the configuration): Check mode on a core that
// drives its own pins is exactly what a Shadow copy of the same program sees
// on the wire it drives (part 3, scripts/run_formal_shadow.sh). The SRAMs keep
// arbitrary but fixed contents (sram_fixed.v): any two programs, loaded or
// not. The loader's contract (dual_loader.ml): configuration and program
// writes only before `go`, one `run` latch for both engines. The wire on each
// pin is µE0's drive where it drives, free elsewhere. While running:
// settle >= 2 and the glitch filter off. Reset for two cycles, then off.
// Property: µE0's trace store stays empty.
module dual_props (
    input clk, input rst_n, input go,
    input [7:0] ext, input [7:0] prescale,
    input phys_write_enable, input [8:0] phys_write_addr, input [15:0] phys_write_data,
    input protocol_write_enable, input [8:0] protocol_write_addr, input [15:0] protocol_write_data,
    input cfg_we, input [6:0] cfg_addr, input [7:0] cfg_data,
    input trace_pop1, input [2:0] trace_byte_sel
);
  wire [7:0] out, oe, mode;
  wire pend0;
  wire [6:0] cnt0;
  wire [15:0] settle0;
  wire [3:0] gn;
  wire [7:0] gap;
  wire [7:0] wire_ = (oe & out) | (~oe & ext);
  reg run = 1'b0;
  always @(posedge clk) run <= !rst_n ? 1'b0 : (run | go);
  dual dut (
      .clk(clk), .rst_n(rst_n), .pins_in(wire_), .prescale(prescale), .run(run),
      .protocol_run(run),
      .phys_write_enable(phys_write_enable & !run), .phys_write_addr(phys_write_addr),
      .phys_write_data(phys_write_data),
      .protocol_write_enable(protocol_write_enable & !run), .protocol_write_addr(protocol_write_addr),
      .protocol_write_data(protocol_write_data),
      .cfg_we(cfg_we & !run), .cfg_addr(cfg_addr), .cfg_data(cfg_data),
      .trace_pop0(1'b0), .trace_pop1(trace_pop1), .trace_byte_sel(trace_byte_sel),
      .phys_pins_out(out), .phys_pins_oe(oe), .shadow_mode(mode),
      .trace0_pending(pend0), .trace0_count(cnt0),
      .e0_settle(settle0), .glitch_n(gn), .glitch_gap(gap)
  );
  // two clock cycles of reset (4 multiclock steps), then none
  reg [2:0] age = 3'd0;
  always @(posedge clk) if (age != 3'd7) age <= age + 3'd1;
  always @* if (age < 3'd2) assume (!rst_n); else assume (rst_n);
  always @* assume (!mode[0]);  // µE0 drives
  always @* if (run) assume (settle0 >= 16'd2 && gn == 4'd0 && gap == 8'd0);
  always @* if (age >= 3'd2) assert (!pend0 && cnt0 == 0);
endmodule
