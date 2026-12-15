// Simulation check of fpga/demo_top.v (scripts/run_fpga_demo.sh sim):
// short rerun period, then the internal result must be PASS (or, with
// -DBREAK, FAIL) on two consecutive runs, the status LED must blink, and the
// serial report must print one matching line per run.
`timescale 1ns/1ps
module demo_tb;
  reg clk = 0;
  always #18.5 clk = ~clk;  // 27 MHz, the Tang Nano oscillator
`ifdef BREAK
  localparam BRK = 1;
`else
  localparam BRK = 0;
`endif
  wire st, ok, done, err, alive, txd;
  localparam DIV = 8;  // CLK_HZ / BAUD: 8 clocks per bit, so a line fits in a short rerun period
  demo_top #(.LED_ACTIVE_LOW(0), .RERUN_BITS(14), .BLINK_SLOW(8), .BLINK_FAST(5), .BREAK_LOOPBACK(BRK),
             .CLK_HZ(DIV), .BAUD(1))
    top (.clk(clk), .led_status(st), .led_ok(ok), .led_done(done), .led_err(err), .led_alive(alive),
         .uart_tx(txd));

  // UART receiver: one line at a time into line[], checked on '\n'
  reg [7:0] line [0:63];
  integer   len = 0, lines = 0, k;
  reg [7:0] c;
  reg [8*12-1:0] want;
  initial forever begin
    @(negedge txd);
    repeat (DIV / 2) @(posedge clk);
    if (txd == 0) begin
      for (k = 0; k < 8; k = k + 1) begin repeat (DIV) @(posedge clk); c[k] = txd; end
      repeat (DIV) @(posedge clk);
      if (txd != 1) begin $display("uart: framing error"); fails = fails + 1; end
      if (c == 8'd10) begin
        $write("uart: ");
        for (k = 0; k < len; k = k + 1) if (line[k] != 13) $write("%c", line[k]);
        $write("\n");
        // "run NNNN: PASS chk=ok ..." with NNNN the line count in hex
        want = BRK ? "FAIL chk=ok " : "PASS chk=ok ";
        if (len != 35 || line[0] != "r" || line[7] != "0" + lines) fails = fails + 1;
        for (k = 0; k < 12; k = k + 1) if (line[10 + k] != want[8*(11-k) +: 8]) fails = fails + 1;
        if (BRK == 0 && !(line[27] == "1" && line[32] == "1")) fails = fails + 1;
        lines = lines + 1; len = 0;
      end else begin line[len] = c; len = len + 1; end
    end
  end

  integer runs = 0, st_edges = 0, fails = 0;
  reg st_q = 0;
  always @(posedge clk) begin st_q <= st; if (st != st_q) st_edges = st_edges + 1; end

  task check_run;
    begin
      $display("run %0d: ok=%0d done=%0d err=%0d load_bad=%0d run_cycles=%0d",
               runs, ok, done, err, top.load_bad, top.wait_cnt);
      if (BRK == 0 && !(ok && done && !err && !top.load_bad)) fails = fails + 1;
      if (BRK != 0 && !(err && !ok && !top.load_bad)) fails = fails + 1;
    end
  endtask

  initial begin
    // two full runs: each ends in S_END before the rerun at 2^14 clocks
    repeat (2) begin
      wait (top.state == 3'd5);
      @(posedge clk);
      runs = runs + 1;
      check_run;
      wait (top.state != 3'd5);
    end
    st_edges = 0;
    repeat (2048) @(posedge clk);
    $display("status LED edges in 2048 clocks: %0d (expect %0d)", st_edges, BRK ? 2048 / 32 : 2048 / 256);
    if (st_edges < (BRK ? 60 : 6) || st_edges > (BRK ? 68 : 10)) fails = fails + 1;
    $display("uart lines: %0d (expect 2)", lines);
    if (lines != 2) fails = fails + 1;
    if (fails == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end
  initial begin #20_000_000; $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
