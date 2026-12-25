`timescale 1ns/1ps
// Self-checking testbench for field-averaged Broadcast AGC:
//  1) tbc_line_level sync-span AGC (40.0 IRE -> 256, 41.3 IRE -> 248, 36.5 IRE -> 280, loss -> 256)
//  2) burst32_phase burst amplitude readout (40 IRE p-p -> 132, 0.9652 env -> 127, mono -> 0)
//  3) ntsc_yiq_dnr_preview prefill calibrated YIQ->RGB matrix (unity & LightYearsAhead hot disc)
module tb_agc_calibration;
 logic clk = 0, fast_clk = 0;
 always begin
  #2.083 fast_clk = ~fast_clk;
  #2.083 fast_clk = ~fast_clk;
  #2.084 fast_clk = ~fast_clk; clk = ~clk;
 end // 80 MHz / 240 MHz 1:3 phase-aligned

 // --- 1. tbc_line_level ---
 logic lv_rst = 1, lv_cap = 0, lv_good = 1, lv_launch = 0;
 logic [2:0] lv_wp = 0, lv_op = 0, lv_of = 0;
 logic [9:0] lv_x = 0;
 logic signed [23:0] lv_samp = 0;
 logic [8:0] lv_oslot = 0;
 wire [2:0] lv_ppage;
 wire signed [9:0] lv_corr;
 wire [8:0] lv_gain;
 logic [8:0] lv_pslot_arr [0:5];
 logic [2:0] lv_pfield_arr [0:5];
 logic [5:0] lv_pcomp = 6'b111111;

 tbc_line_level u_lv (
  .clk(clk), .reset(lv_rst), .capture(lv_cap), .sample_good(lv_good),
  .write_page(lv_wp), .output_page(lv_op), .x(lv_x), .sample(lv_samp),
  .launch(lv_launch), .output_slot(lv_oslot), .probe_slot(lv_pslot_arr[lv_ppage]),
  .output_field(lv_of), .probe_field(lv_pfield_arr[lv_ppage]),
  .probe_complete(lv_pcomp[lv_ppage]), .probe_page(lv_ppage),
  .correction(lv_corr), .luma_gain_q8(lv_gain)
 );

 task automatic run_lv_field(input int sync_ire_q12, input int porch_ire_q12, input int n_lines, input logic [2:0] fld);
  int s, x;
  logic [2:0] pg;
  for (int i = 0; i < 6; i++) begin lv_pslot_arr[i] = 0; lv_pfield_arr[i] = fld; end
  for (s = 21; s < 21 + n_lines; s++) begin
   pg = (s - 21) % 6;
   lv_wp = pg;
   lv_pslot_arr[pg] = s[8:0];
   lv_pfield_arr[pg] = fld;
   // Capture sync (16..63) and porch (116..131)
   for (x = 16; x < 64; x++) begin
    @(negedge clk); lv_cap = 1; lv_good = 1; lv_x = x[9:0]; lv_samp = sync_ire_q12;
   end
   for (x = 116; x < 132; x++) begin
    @(negedge clk); lv_cap = 1; lv_good = 1; lv_x = x[9:0]; lv_samp = porch_ire_q12;
   end
   @(negedge clk); lv_cap = 0;
   // Launch row
   @(negedge clk); lv_op = pg; lv_oslot = s[8:0]; lv_of = fld; lv_launch = 1;
   @(negedge clk); lv_launch = 0;
   repeat (60) @(posedge clk);
  end
  repeat (40) @(posedge clk);
 endtask

 // --- 2. burst32_phase ---
 logic b_rst = 1, b_sv = 0, b_sg = 1, b_mv = 0;
 logic signed [23:0] b_sd = 0;
 logic [9:0] b_px = 0;
 logic [63:0] b_line = 0;
 wire b_ov, b_og, b_ostrong;
 wire signed [15:0] b_ophase;
 wire [7:0] b_oamp;
 wire [63:0] b_oline;

 burst32_phase u_burst (
  .clk(clk), .reset(b_rst), .cancel(1'b0),
  .sample_valid(b_sv), .sample_good(b_sg), .line_gap(1'b0),
  .sample_data(b_sd), .pixel(b_px), .sample_line(b_line),
  .meta_valid(b_mv), .meta_good(1'b1), .meta_known(1'b1), .meta_parity(1'b0),
  .meta_slot(9'd30), .meta_line(b_line),
  .out_valid(b_ov), .out_good(b_og), .out_strong(b_ostrong),
  .out_phase(b_ophase), .out_amp(b_oamp), .out_line(b_oline)
 );

 task automatic run_burst_line(input int peak_q12, input logic [63:0] lid);
  int x;
  @(negedge clk); b_line = lid; b_sv = 1; b_sg = 1; b_px = 0; b_sd = 0;
  @(negedge clk); b_sv = 0;
  for (x = 78; x <= 109; x++) begin
   @(negedge clk);
   b_sv = 1; b_sg = 1; b_px = x[9:0];
   case (x % 4)
    0: b_sd = peak_q12;
    1: b_sd = 0;
    2: b_sd = -peak_q12;
    default: b_sd = 0;
   endcase
  end
  @(negedge clk); b_sv = 0;
  repeat (160) @(posedge clk); // let sequential-shift CORDIC finish
  @(negedge clk); b_mv = 1;
  @(negedge clk); b_mv = 0;
  @(posedge clk); #1;
 endtask

 // --- 3. ntsc_yiq_dnr_preview ---
 logic p_rst = 1, p_iv = 0;
 logic [8:0] p_lgain = 9'd256, p_cgain = 9'd256;
 logic signed [26:0] p_y = 0, p_i = 0, p_q = 0;
 logic [9:0] p_px = 0;
 logic [8:0] p_slot = 0;
 logic [63:0] p_line = 0;
 wire p_ir, p_ov, p_og, p_ocg, p_op, p_lrej, p_idle;
 wire [23:0] p_rgb;
 wire [9:0] p_ox;
 wire [8:0] p_oy;

 ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(0)) u_prev (
  .clk(clk), .fast_clk(fast_clk), .reset(p_rst), .setup_75(1'b1), .in_setup(1'b1),
  .luma_gain_q8(p_lgain), .chroma_gain_q8(p_cgain),
  .dnr_y_mode(2'd0), .dnr_c_mode(2'd0), .dehalo_mode(2'd0),
  .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .ire0_applied(),
  .in_valid(p_iv), .in_ready(p_ir),
  .in_y_iq(p_y), .in_i_iq(p_i), .in_q_iq(p_q),
  .in_luma_good(1'b1), .in_good(1'b1), .in_field_known(1'b1), .in_parity(1'b0),
  .in_field_start(64'd1), .in_line_index(p_line), .in_slot(p_slot), .in_pixel(p_px),
  .out_valid(p_ov), .out_ready(1'b1), .out_rgb(p_rgb),
  .out_good(p_og), .out_colour_good(p_ocg), .out_parity(p_op),
  .out_field_start(), .out_line_index(), .out_x(p_ox), .out_y(p_oy),
  .line_rejected(p_lrej), .drain_idle(p_idle)
 );

 logic [23:0] mid_rgb;
 logic mid_seen;
 always_ff @(posedge clk) begin
  if (p_rst) begin
   mid_rgb <= 24'd0;
   mid_seen <= 1'b0;
  end else if (p_ov && p_ox == 10'd400) begin
   mid_rgb <= p_rgb;
   mid_seen <= 1'b1;
  end
 end

 task automatic feed_preview_line(input logic [8:0] sl, input logic [63:0] lid, input int y_q12, input int i_q12, input int q_q12);
  int x;
  for (x = 0; x < 910; x++) begin
   @(negedge clk);
   p_iv = 1; p_slot = sl; p_line = lid; p_px = x[9:0];
   p_y = y_q12; p_i = i_q12; p_q = q_q12;
   do @(posedge clk); while (!p_ir);
  end
  @(negedge clk); p_iv = 0;
 endtask

 int errors = 0;
 initial begin
  // 1. Test tbc_line_level AGC
  repeat (4) @(posedge clk);
  lv_rst = 0;
  if (lv_gain !== 9'd256) begin $display("FAIL reset luma_gain=%0d", lv_gain); errors++; end
  // Nominal 40.00 IRE sync span (-40.0 IRE sync, 0.0 IRE porch)
  run_lv_field(-40 * 4096, 0, 240, 3'd1);
  if (lv_gain !== 9'd256) begin $display("FAIL nominal luma_gain=%0d exp 256", lv_gain); errors++; end
  else $display("PASS AGC-1a: nominal 40.00 IRE sync span -> luma_gain_q8=%0d", lv_gain);

  // Hot LightYearsAhead disc: sync=-42.42 IRE, porch=-1.12 IRE -> span=41.30 IRE (+1.30 IRE)
  lv_rst = 1; repeat (4) @(posedge clk); lv_rst = 0;
  run_lv_field(-173752, -4588, 240, 3'd2);
  if (lv_gain < 9'd247 || lv_gain > 9'd249) begin $display("FAIL hot disc luma_gain=%0d exp ~248", lv_gain); errors++; end
  else $display("PASS AGC-1b: LightYears 41.30 IRE sync span -> luma_gain_q8=%0d", lv_gain);

  // Weak disc: sync=-36.50 IRE, porch=0.0 IRE -> span=36.50 IRE (-3.50 IRE)
  lv_rst = 1; repeat (4) @(posedge clk); lv_rst = 0;
  run_lv_field(-149504, 0, 240, 3'd3);
  if (lv_gain < 9'd279 || lv_gain > 9'd281) begin $display("FAIL weak disc luma_gain=%0d exp ~280", lv_gain); errors++; end
  else $display("PASS AGC-1c: weak 36.50 IRE sync span -> luma_gain_q8=%0d", lv_gain);

  // 2. Test burst32_phase amplitude
  b_rst = 0;
  run_burst_line(81920, 64'd10); // exact 20.00 IRE peak (40 IRE p-p)
  if (!b_ostrong || b_oamp < 8'd131 || b_oamp > 8'd133) begin
   $display("FAIL burst32 40IRE: strong=%0d amp=%0d exp ~132", b_ostrong, b_oamp); errors++;
  end else $display("PASS AGC-2a: burst32 40.00 IRE p-p -> strong=1 amp=%0d", b_oamp);

  run_burst_line(79069, 64'd11); // 0.9652 enveloped 40 IRE p-p -> ~127
  if (!b_ostrong || b_oamp < 8'd126 || b_oamp > 8'd128) begin
   $display("FAIL burst32 env40: strong=%0d amp=%0d exp ~127", b_ostrong, b_oamp); errors++;
  end else $display("PASS AGC-2b: burst32 enveloped 40 IRE -> strong=1 amp=%0d", b_oamp);

  run_burst_line(0, 64'd12); // monochrome
  if (b_ostrong || b_oamp !== 8'd0) begin
   $display("FAIL burst32 mono: strong=%0d amp=%0d exp 0", b_ostrong, b_oamp); errors++;
  end else $display("PASS AGC-2c: burst32 monochrome -> strong=0 amp=0");

  // 3. Test ntsc_yiq_dnr_preview prefill calibrated YIQ->RGB
  // Ideal 75% Red in NTSC YIQ (above 7.5 IRE setup): Y=20.73 IRE, I=41.36 IRE, Q=14.68 IRE -> RGB=[191,0,0]
  // Hot LightYears 75% Red (+3.2% Y, +5.5% I/Q): Y=21.40 IRE (87654), I=43.63 IRE (178728), Q=15.49 IRE (63437)
  // With luma_gain_q8=248 (0.9688), chroma_gain_q8=243 (0.9492) -> RGB should be [191, 0, 0] (+/-1)!
  p_rst = 0; p_lgain = 9'd248; p_cgain = 9'd243;
  feed_preview_line(9'd21, 64'd100, 87654, 178728, 63437);
  feed_preview_line(9'd22, 64'd101, 87654, 178728, 63437);
  repeat (4000) @(posedge clk);
  if (!mid_seen || mid_rgb[23:16] < 8'd190 || mid_rgb[23:16] > 8'd193 || mid_rgb[15:8] > 8'd2 || mid_rgb[7:0] > 8'd2) begin
   $display("FAIL calibrated 75%% Red: seen=%0d RGB=(%0d,%0d,%0d) exp (191,0,0)", mid_seen, mid_rgb[23:16], mid_rgb[15:8], mid_rgb[7:0]);
   errors++;
  end else $display("PASS AGC-3a: calibrated hot 75%% Red -> RGB=(%0d,%0d,%0d)", mid_rgb[23:16], mid_rgb[15:8], mid_rgb[7:0]);

  if (errors != 0) $fatal(1, "tb_agc_calibration FAILED with %0d errors", errors);
  $display("ALL AGC CALIBRATION TESTS PASS");
  $finish;
 end
endmodule
