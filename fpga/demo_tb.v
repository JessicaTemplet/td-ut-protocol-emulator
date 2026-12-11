// Simulation check of fpga/demo_top.v (scripts/run_fpga_demo.sh sim):
// short rerun period, then the internal result must be PASS (or, with
// -DBREAK, FAIL) on two consecutive runs, and the status LED must blink.
`timescale 1ns/1ps
module demo_tb;
  reg clk = 0;
  always #18.5 clk = ~clk;  // 27 MHz, the Tang Nano oscillator
`ifdef BREAK
  localparam BRK = 1;
`else
  localparam BRK = 0;
`endif
  wire st, ok, done, err, alive;
  demo_top #(.LED_ACTIVE_LOW(0), .RERUN_BITS(14), .BLINK_SLOW(8), .BLINK_FAST(5), .BREAK_LOOPBACK(BRK))
    top (.clk(clk), .led_status(st), .led_ok(ok), .led_done(done), .led_err(err), .led_alive(alive));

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
    if (fails == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end
  initial begin #20_000_000; $display("RESULT: FAIL (timeout)"); $finish; end
endmodule
