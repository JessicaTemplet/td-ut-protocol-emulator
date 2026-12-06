// FPGA wrapper for the timing check in scripts/run_fpga_timing.sh: the TT
// pins as FPGA I/O, with uio as real tristate pins and ena tied high.
module fpga_top (input clk, input rst_n, input [7:0] ui_in, output [7:0] uo_out, inout [7:0] uio);
  wire [7:0] uio_out, uio_oe;
  tt_um_dual dut (.ui_in(ui_in), .uo_out(uo_out), .uio_in(uio), .uio_out(uio_out),
                  .uio_oe(uio_oe), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  genvar i;
  generate for (i = 0; i < 8; i = i + 1) begin : g
    assign uio[i] = uio_oe[i] ? uio_out[i] : 1'bz;
  end endgenerate
endmodule
