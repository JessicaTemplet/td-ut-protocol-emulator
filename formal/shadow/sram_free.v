// Formal stand-in for the SRAM macro: read data is a fresh arbitrary value on
// every cycle (anyseq). Anything proved with this stand-in holds for any SRAM
// contents and any read behaviour, so it over-approximates the real macro.
module RM_IHPSG13_1P_512x8_c3_bm_bist (
    input A_CLK, input A_MEN, input A_WEN, input A_REN,
    input [8:0] A_ADDR, input [7:0] A_DIN, input A_DLY,
    output [7:0] A_DOUT, input [7:0] A_BM,
    input A_BIST_CLK, input A_BIST_EN, input A_BIST_MEN, input A_BIST_WEN,
    input A_BIST_REN, input [8:0] A_BIST_ADDR, input [7:0] A_BIST_DIN,
    input [7:0] A_BIST_BM
);
    (* anyseq *) wire [7:0] free_dout;
    assign A_DOUT = free_dout;
endmodule
