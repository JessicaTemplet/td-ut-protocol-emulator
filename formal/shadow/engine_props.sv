// Part 1 of the formal Shadow proof: µE0 announces every change of its pins.
//
// µE0 alone (the real Hardcaml RTL, engine.v), with every input free and its
// program SRAM replaced by a stand-in whose read data is a fresh arbitrary
// value every cycle (sram_free.v): any program, any instruction stream, any
// pin activity, any FIFO state. One assumption: the first two clock cycles
// are in reset, and reset stays off afterwards.
//
// Property: whenever pins_out or pins_oe differs from its value at the last
// rising edge, the engine is showing `emit_claim` (an EMIT registered the
// change) or `shadow_hold` (a Manchester frame owns the pins). This is the
// contract the comparator relies on (compare_props.sv). It is checked on
// every half-clock step (multiclock), so the falling-edge half of a
// Manchester bit is covered too.
module engine_props (
    input clk, input rst_n,
    input [7:0] pins_in, input [7:0] prescale, input run,
    input write_enable, input [8:0] write_addr, input [15:0] write_data,
    input push_stall, input [191:0] rx_cfg, input [191:0] tx_cfg,
    input [15:0] tx_fifo_data, input tx_fifo_empty, input ext_rx_crc_init,
    input profile_settling
);
  wire [7:0] pins_out, pins_oe;
  wire emit_claim, shadow_hold;
  engine dut (
      .clk(clk), .rst_n(rst_n), .pins_in(pins_in), .prescale(prescale), .run(run),
      .write_enable(write_enable), .write_addr(write_addr), .write_data(write_data),
      .push_stall(push_stall), .rx_cfg(rx_cfg), .tx_cfg(tx_cfg),
      .tx_fifo_data(tx_fifo_data), .tx_fifo_empty(tx_fifo_empty),
      .ext_rx_crc_init(ext_rx_crc_init), .profile_settling(profile_settling),
      .pins_out(pins_out), .pins_oe(pins_oe), .emit_claim(emit_claim), .shadow_hold(shadow_hold)
  );

  reg [1:0] age = 2'd0;
  always @(posedge clk) if (age != 2'd3) age <= age + 2'd1;
  always @* if (age < 2'd2) assume (!rst_n); else assume (rst_n);

  reg [15:0] last;  // the pins at the last rising edge
  always @(posedge clk) last <= {pins_out, pins_oe};

  always @* if (age >= 2'd3) assert ({pins_out, pins_oe} == last || emit_claim || shadow_hold);

  cover property (age >= 2'd3 && shadow_hold);
  cover property (age >= 2'd3 && emit_claim && {pins_out, pins_oe} != last);
endmodule
