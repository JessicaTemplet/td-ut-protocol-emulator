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
// BREAK_LOOPBACK=1 loads the configuration with the loopback turned off, so
// the packet never comes back: a control that must give FAIL.
module demo_top #(
  parameter LED_ACTIVE_LOW = 1,
  parameter RERUN_BITS = 25,   // rerun every 2^25 clocks: 1.2 s at 27 MHz
  parameter BLINK_SLOW = 24,   // PASS blink: clock / 2^25
  parameter BLINK_FAST = 21,   // FAIL blink: 8x faster
  parameter BREAK_LOOPBACK = 0
) (
  input  clk,
  output led_status, output led_ok, output led_done, output led_err, output led_alive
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

  wire pass = have_result & ~res_err;
  wire status = !have_result ? 1'b1 : pass ? tick[BLINK_SLOW] : tick[BLINK_FAST];
  wire [4:0] leds = {status, res_ok, res_done, res_err, alive};
  wire [4:0] pads = LED_ACTIVE_LOW ? ~leds : leds;
  assign {led_status, led_ok, led_done, led_err, led_alive} = pads;
endmodule
