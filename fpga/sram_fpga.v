// FPGA stand-in for the IHP 512x8 SRAM macro. The design ties A_BM to all
// ones and A_MEN/A_REN high, so this is a plain synchronous-read block RAM.
module RM_IHPSG13_1P_512x8_c3_bm_bist (
  input A_CLK, input A_MEN, input A_WEN, input A_REN, input [8:0] A_ADDR,
  input [7:0] A_DIN, input A_DLY, output reg [7:0] A_DOUT, input [7:0] A_BM,
  input A_BIST_CLK, input A_BIST_EN, input A_BIST_MEN, input A_BIST_WEN,
  input A_BIST_REN, input [8:0] A_BIST_ADDR, input [7:0] A_BIST_DIN, input [7:0] A_BIST_BM);
  reg [7:0] mem [0:511];
  always @(posedge A_CLK) if (A_MEN) begin
    if (A_WEN) mem[A_ADDR] <= A_DIN;
    if (A_REN) A_DOUT <= mem[A_ADDR];
  end
endmodule
