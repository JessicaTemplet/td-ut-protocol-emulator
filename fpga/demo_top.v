// Self-contained FPGA demo of tt_um_dual: nothing to wire, no host.
//
// At power-up (and again every 2^RERUN_BITS clocks, about once a second) a
// small sequencer plays the host: it resets the chip, loads the on-chip
// loopback self-test (fpga/selftest_rom.vh, generated from
// gl_test/selftest_vectors.json, the same program the cocotb bench runs)
// over the chip's own byte-serial loader pins, checks the load checksum the
// chip reports on uo_out, pulses go, and watches the chip's PASS (uio 4) and
// DONE (uio 5) flags. The self-test sends a USB packet out through the
// transmit pipe and back in through the receive pipe inside the chip, so the
// result does not depend on the board or on the clock frequency.
//
// LEDs (status is the one to look at; its meaning does not depend on the
// board's LED polarity):
//   led_status  slow blink = PASS, fast blink = FAIL, steady = no result yet
//   led_ok      the chip's PASS flag      (from the last completed run)
//   led_done    the chip's DONE flag      (from the last completed run)
//   led_err     load checksum wrong, DONE without PASS, or no DONE in time
//   led_alive   toggles at every rerun
//
// After every run it also prints one line on uart_tx (8N1, CLK_HZ / BAUD), for
// example "run 001A: PASS chk=ok done=1 ok=1". The run number is hex and counts
// from power-up. On the Tang Nano 20K this is the onboard USB serial port.
//
// BREAK_LOOPBACK=1 loads the configuration with the loopback turned off, so
// the packet never comes back: a control that must give FAIL.
module demo_top #(
  parameter LED_ACTIVE_LOW = 1,
  parameter RERUN_BITS = 25,   // rerun every 2^25 clocks: 1.2 s at 27 MHz
  parameter BLINK_SLOW = 24,   // PASS blink: clock / 2^25
  parameter BLINK_FAST = 21,   // FAIL blink: 8x faster
  parameter BREAK_LOOPBACK = 0,
  parameter CLK_HZ = 27_000_000,
  parameter BAUD = 115_200
) (
  input  clk,
  output led_status, output led_ok, output led_done, output led_err, output led_alive,
  output uart_tx
);
`include "selftest_rom.vh"

  // the chip
  reg        dut_rst_n = 1'b0;
  reg  [7:0] ui = 8'd0;
  reg  [7:0] uio_drv = 8'd0;
  wire [7:0] uo, uio_out, uio_oe;
  tt_um_dual dut (.ui_in(ui), .uo_out(uo), .uio_in(uio_drv), .uio_out(uio_out),
                  .uio_oe(uio_oe), .ena(1'b1), .clk(clk), .rst_n(dut_rst_n));

  // the loopback mask is the 25th configuration byte (ROM entry 25)
  localparam LOOPBACK_ENTRY = 25;

  localparam S_RST = 3'd0, S_LOAD = 3'd1, S_CHECK = 3'd2, S_GO = 3'd3, S_RUN = 3'd4, S_END = 3'd5;
  reg [2:0]  state = S_RST;
  reg [7:0]  idx = 8'd0;
  reg [3:0]  phase = 4'd0;
  reg [15:0] wait_cnt = 16'd0;
  reg [7:0]  sent_xor = 8'd0;
  reg        load_bad = 1'b0;
  reg [RERUN_BITS-1:0] tick = 0;
  reg        have_result = 1'b0, res_ok = 1'b0, res_done = 1'b0, res_err = 1'b0, alive = 1'b0;

  wire [10:0] e = rom(idx);
  wire [7:0]  data = (BREAK_LOOPBACK != 0 && idx == LOOPBACK_ENTRY) ? 8'd0 : e[7:0];
  wire chip_ok   = uio_oe[PIN_OK] & uio_out[PIN_OK];
  wire chip_done = uio_oe[PIN_DONE] & uio_out[PIN_DONE];

  always @(posedge clk) begin
    tick <= tick + 1'b1;
    if (&tick) begin  // rerun
      state <= S_RST; wait_cnt <= 16'd0; alive <= ~alive;
    end else case (state)
      S_RST: begin  // chip reset low for 8 clocks, then 2 clocks high
        dut_rst_n <= wait_cnt >= 8; uio_drv <= 8'd0; ui <= 8'd0;
        idx <= 8'd0; phase <= 4'd0; sent_xor <= 8'd0;
        wait_cnt <= wait_cnt + 1'b1;
        if (wait_cnt == 9) state <= S_LOAD;
      end
      S_LOAD: begin  // one loader strobe per entry: 3 clocks set-up, 3 high, 3 low
        ui <= data;
        uio_drv <= {3'b000, e[10], e[9], 1'b0, e[8], (phase >= 3 && phase < 6) ? 1'b1 : 1'b0};
        phase <= phase + 1'b1;
        if (phase == 8) begin
          phase <= 4'd0;
          if (idx != 0) sent_xor <= sent_xor ^ data;  // the prescale is not in the checksum
          if (idx == ROM_N - 1) begin state <= S_CHECK; wait_cnt <= 16'd0; end
          else idx <= idx + 1'b1;
        end
      end
      S_CHECK: begin
        uio_drv <= 8'd0;
        wait_cnt <= wait_cnt + 1'b1;
        if (wait_cnt == 3) begin
          load_bad <= uo != sent_xor;
          state <= S_GO; wait_cnt <= 16'd0;
        end
      end
      S_GO: begin  // go high for 3 clocks, then low
        uio_drv <= (wait_cnt < 3) ? 8'b0000_0100 : 8'd0;
        wait_cnt <= wait_cnt + 1'b1;
        if (wait_cnt == 5) begin state <= S_RUN; wait_cnt <= 16'd0; end
      end
      S_RUN: begin  // the bench gives the self-test 3000 clocks; allow 65535
        uio_drv <= 8'd0;
        wait_cnt <= wait_cnt + 1'b1;
        if (load_bad || chip_done || &wait_cnt) begin
          have_result <= 1'b1;
          res_ok   <= chip_ok;
          res_done <= chip_done;
          res_err  <= load_bad | ~chip_done | ~chip_ok;
          state <= S_END;
        end
      end
      default: ;  // S_END: hold until the next rerun
    endcase
  end

  // ---- serial report: one line per run --------------------------------------
  localparam integer BAUD_DIV = CLK_HZ / BAUD;
  localparam MSG_LEN = 36;  // "run XXXX: PASS chk=ok done=1 ok=1\r\n"
  reg        end_q = 1'b0;       // a run ends when state enters S_END
  reg        sending = 1'b0;
  reg [15:0] run_no = 16'd0;
  reg [15:0] r_no = 16'd0;
  reg        r_pass = 1'b0, r_bad = 1'b0, r_done = 1'b0, r_ok = 1'b0;
  reg [5:0]  ch = 6'd0;
  reg [3:0]  bitn = 4'd0;
  reg [15:0] baud_cnt = 16'd0;
  reg [9:0]  shifter = 10'h3FF;
  reg        tx = 1'b1;
  assign uart_tx = tx;

  function [7:0] hexc(input [3:0] n);
    hexc = n < 10 ? 8'd48 + n : 8'd55 + n;
  endfunction
  function [7:0] msg(input [5:0] i);
    case (i)
      0: msg = "r"; 1: msg = "u"; 2: msg = "n"; 3: msg = " ";
      4: msg = hexc(r_no[15:12]); 5: msg = hexc(r_no[11:8]); 6: msg = hexc(r_no[7:4]); 7: msg = hexc(r_no[3:0]);
      8: msg = ":"; 9: msg = " ";
      10: msg = r_pass ? "P" : "F"; 11: msg = r_pass ? "A" : "A";
      12: msg = r_pass ? "S" : "I"; 13: msg = r_pass ? "S" : "L";
      14: msg = " "; 15: msg = "c"; 16: msg = "h"; 17: msg = "k"; 18: msg = "=";
      19: msg = r_bad ? "B" : "o"; 20: msg = r_bad ? "A" : "k"; 21: msg = r_bad ? "D" : " ";
      22: msg = r_bad ? " " : "d"; 23: msg = r_bad ? "d" : "o"; 24: msg = r_bad ? "o" : "n";
      25: msg = r_bad ? "n" : "e"; 26: msg = r_bad ? "e" : "=";
      27: msg = r_bad ? "=" : (r_done ? "1" : "0");
      28: msg = r_bad ? (r_done ? "1" : "0") : " ";
      29: msg = r_bad ? " " : "o"; 30: msg = r_bad ? "o" : "k"; 31: msg = r_bad ? "k" : "=";
      32: msg = r_bad ? "=" : (r_ok ? "1" : "0");
      33: msg = r_bad ? (r_ok ? "1" : "0") : " ";
      34: msg = 8'd13; default: msg = 8'd10;
    endcase
  endfunction

  always @(posedge clk) begin
    end_q <= state == S_END;
    if (!sending) begin
      tx <= 1'b1;
      if (state == S_END && !end_q) begin  // latch this run's result
        sending <= 1'b1; ch <= 6'd0; bitn <= 4'd0; baud_cnt <= 16'd0;
        r_no <= run_no; run_no <= run_no + 1'b1;
        r_pass <= ~res_err; r_bad <= load_bad; r_done <= res_done; r_ok <= res_ok;
      end
    end else if (baud_cnt != 0) begin
      baud_cnt <= baud_cnt - 1'b1;
    end else begin
      baud_cnt <= BAUD_DIV - 1;
      if (bitn == 0) begin shifter <= {1'b1, msg(ch), 1'b0}; tx <= 1'b0; bitn <= 4'd1; end
      else begin
        tx <= shifter[bitn];
        if (bitn == 9) begin
          bitn <= 4'd0;
          if (ch == MSG_LEN - 1) sending <= 1'b0; else ch <= ch + 1'b1;
        end else bitn <= bitn + 1'b1;
      end
    end
  end

  wire pass = have_result & ~res_err;
  wire status = !have_result ? 1'b1 : pass ? tick[BLINK_SLOW] : tick[BLINK_FAST];
  wire [4:0] leds = {status, res_ok, res_done, res_err, alive};
  wire [4:0] pads = LED_ACTIVE_LOW ? ~leds : leds;
  assign {led_status, led_ok, led_done, led_err, led_alive} = pads;
endmodule
