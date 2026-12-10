// Formal stand-in for RM_IHPSG13_1P_512x8_c3_bm_bist with the vendor
// behavioural model's functional semantics (RM_IHPSG13_1P_core_behavioral_bm_bist.v,
// BIST port unused): masked synchronous write, registered read, write-through
// only when REN is also set, output held otherwise. No initial values, so the
// solver picks ANY starting contents: every program, every trace-store state.
module RM_IHPSG13_1P_512x8_c3_bm_bist (
    input A_CLK, input A_MEN, input A_WEN, input A_REN,
    input [8:0] A_ADDR, input [7:0] A_DIN, input A_DLY,
    output [7:0] A_DOUT, input [7:0] A_BM,
    input A_BIST_CLK, input A_BIST_EN, input A_BIST_MEN, input A_BIST_WEN,
    input A_BIST_REN, input [8:0] A_BIST_ADDR, input [7:0] A_BIST_DIN,
    input [7:0] A_BIST_BM
);
    reg [7:0] memory [0:511];
    reg [7:0] dr_r;
    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            memory[A_ADDR] <= (memory[A_ADDR] & ~A_BM) | (A_DIN & A_BM);
            if (A_REN) dr_r <= (memory[A_ADDR] & ~A_BM) | (A_DIN & A_BM);
        end else if (A_MEN && A_REN)
            dr_r <= memory[A_ADDR];
    end
    assign A_DOUT = dr_r;
endmodule
