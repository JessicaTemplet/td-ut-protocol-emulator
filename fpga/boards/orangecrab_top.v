// OrangeCrab has one RGB LED: green = the status blink (slow = PASS,
// fast = FAIL), red = error, blue = rerun toggle. The chip runs at 24 MHz
// from the ECP5 PLL: at the board's 48 MHz the timing margin was too thin.
module orangecrab_top (input clk48, output rgb_led0_r, output rgb_led0_g, output rgb_led0_b);
  wire clk24, locked, ok_unused, done_unused;
  orangecrab_pll pll (.clkin(clk48), .clkout0(clk24), .locked(locked));
  demo_top #(.LED_ACTIVE_LOW(1), .CLK_HZ(24_000_000)) demo (
    .clk(clk24), .led_status(rgb_led0_g), .led_ok(ok_unused), .led_done(done_unused),
    .led_err(rgb_led0_r), .led_alive(rgb_led0_b));
endmodule
