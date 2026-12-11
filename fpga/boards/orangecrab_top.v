// OrangeCrab has one RGB LED: green = the status blink (slow = PASS,
// fast = FAIL), red = error, blue = rerun toggle.
module orangecrab_top (input clk48, output rgb_led0_r, output rgb_led0_g, output rgb_led0_b);
  wire ok_unused, done_unused;
  demo_top #(.LED_ACTIVE_LOW(1), .RERUN_BITS(26), .BLINK_SLOW(25), .BLINK_FAST(22)) demo (
    .clk(clk48), .led_status(rgb_led0_g), .led_ok(ok_unused), .led_done(done_unused),
    .led_err(rgb_led0_r), .led_alive(rgb_led0_b));
endmodule
