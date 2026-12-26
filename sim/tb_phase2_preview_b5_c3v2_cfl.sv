`timescale 1ns/1ps
// Self-checking testbench for Phase 2 Preview Algorithms inside ntsc_yiq_dnr_preview:
//  1) 13-tap (x-6..x+6) Rim-Guided Dark-Halo Remover:
//     - Crushes dark black halos next to BOTH wide bright walls AND narrow 3-px backlit rims (T2 Sarah arm!) monotonically Off->Low->Med->High
//     - Exact 0-LSB untouched on bright vertical light strips (zero carved dark slits!), 2-px Crosshatch line, 2-px dark line, and 4-px Multiburst!
//  2) B4c: Matched-LPF 13-tap CfL Chroma Super-Resolution:
//     - Sharpens band-limited chroma transition along sharp luma edge with 0-LSB overshoot/ringing
//     - Exact 0-LSB false color on sharp high-contrast B&W edges (R==G==B!)
//  3) B5: RF-Envelope-Driven Heteroscedastic f^2-Subband Wiener:
//     - Autonomously tracks back-porch HF noise floor (b5_sig_h0 telemetry)
//     - Suppresses bright-wall HF FM noise >=50% (stronger with higher b5_slope)
//     - Preserves 0.7 MHz low-band texture AND high-contrast 4-px Multiburst cleanly!
//  4) Combined C3v2 + B4c CfL + B5 Wiener under random out_ready backpressure!
module tb_phase2_preview_b5_c3v2_cfl;
 logic clk = 1'b0, fast_clk = 1'b0;
 always begin
  #2.083 fast_clk = ~fast_clk;
  #2.083 fast_clk = ~fast_clk;
  #2.084 fast_clk = ~fast_clk; clk = ~clk;
 end // 80 MHz / 240 MHz 1:3 phase-aligned

 logic reset = 1'b1;
 logic [1:0] y_mode = 2'd0, c_mode = 2'd0, dh_mode = 2'd0, cti_mode = 2'd0;
 logic cfl_en = 1'b0, b5_en = 1'b0;
 logic [3:0] b5_slope = 4'd4;
 wire [1:0] y_app, c_app, dh_app, cti_app;
 wire ire0_app;
 wire [7:0] b5_sig_h0;

 logic in_valid = 1'b0;
 wire in_ready;
 logic signed [26:0] in_y_iq = 27'sd0, in_i_iq = 27'sd0, in_q_iq = 27'sd0;
 logic [63:0] in_field_start = 64'd1, in_line_index = 64'd0;
 logic [8:0] in_slot = 9'd253;
 logic [9:0] in_pixel = 10'd0;

 wire out_valid, out_good, out_colour_good, out_parity, line_rejected, drain_idle;
 logic out_ready = 1'b1;
 wire [23:0] out_rgb;
 wire [29:0] out_ycbcr10;
 wire [9:0] out_x;
 wire [8:0] out_y;
 int r9_neg_cov_errs = 0;

 ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(0), .OUTPUT_YCBCR10(0)) dut (
  .clk, .fast_clk, .reset, .setup_75(1'b1),
  .dnr_y_mode(y_mode), .dnr_c_mode(c_mode), .dehalo_mode(dh_mode), .cti_mode(cti_mode),
  .cfl_en(cfl_en), .b5_wiener_en(b5_en), .b5_slope(b5_slope),
  .dnr_y_applied(y_app), .dnr_c_applied(c_app), .dehalo_applied(dh_app), .cti_applied(cti_app),
  .ire0_applied(ire0_app), .b5_sig_h0(b5_sig_h0),
  .in_valid, .in_ready,
  .in_y_iq, .in_i_iq, .in_q_iq,
  .in_luma_good(1'b1), .in_good(1'b1), .in_field_known(1'b1), .in_parity(1'b0),
  .in_field_start, .in_line_index, .in_slot, .in_pixel,
  .out_valid, .out_ready,
  .out_rgb, .out_ycbcr10, .out_good, .out_colour_good, .out_parity,
  .out_field_start(), .out_line_index(), .out_x, .out_y,
  .line_rejected, .drain_idle
 );

 localparam int NROWS = 8;
 int img_y [0:NROWS-1][0:796]; // Q4 (1 IRE = 16)
 int img_i [0:NROWS-1][0:796];
 int img_q [0:NROWS-1][0:796];
 logic [23:0] got_rgb [0:NROWS-1][0:799];
 logic signed [11:0] got_s6_i [0:NROWS-1][0:799];
 logic signed [11:0] got_s6_q [0:NROWS-1][0:799];
 int got_cnt;
 int cfl_si_cov_errs = 0;

 always_ff @(posedge clk) begin
  if (reset) begin
   got_cnt <= 0;
  end else if (out_valid && out_ready && out_x < 10'd800) begin
   int r;
   r = (out_y >> 1) - (253 - 21);
   if (r >= 0 && r < NROWS) begin
    got_rgb[r][out_x] <= out_rgb;
    got_cnt <= got_cnt + 1;
   end
  end
 end

 always_ff @(posedge fast_clk) begin
  if (!reset && dut.pipe_en_f && dut.s6_v && dut.s6_step == 3'd0 && dut.out_x_cnt < 10'd800) begin
   int r;
   r = int'(dut.f_slot) - 253;
   if (r >= 0 && r < NROWS) begin
    got_s6_i[r][dut.out_x_cnt] <= dut.s6_i;
    got_s6_q[r][dut.out_x_cnt] <= dut.s6_q;
   end
  end
 end

 task automatic run_field(
  input logic [63:0] fid,
  input logic [1:0] ym, input logic [1:0] cm, input logic [1:0] dhm, input logic [1:0] ctim,
  input logic cfl, input logic b5, input logic [3:0] slp, input bit do_rst, input bit rand_bp
 );
  if (do_rst) begin
   @(negedge clk);
   reset = 1'b1; in_valid = 1'b0; out_ready = 1'b1;
   y_mode = ym; c_mode = cm; dh_mode = dhm; cti_mode = ctim;
   cfl_en = cfl; b5_en = b5; b5_slope = slp;
   repeat (4) @(posedge clk);
   @(negedge clk); reset = 1'b0;
   repeat (4) @(posedge clk);
  end else begin
   @(negedge clk);
   y_mode = ym; c_mode = cm; dh_mode = dhm; cti_mode = ctim;
   cfl_en = cfl; b5_en = b5; b5_slope = slp;
   got_cnt = 0;
   repeat (2) @(posedge clk);
  end

  for (int r = 0; r < NROWS; r++) begin
   for (int px = 0; px < 910; px++) begin
    @(negedge clk);
    in_valid = 1'b1;
    in_field_start = fid;
    in_line_index = fid * 10 + r;
    in_slot = 9'(253 + r); // 253..260 -> flushes cleanly at slot 260
    in_pixel = 10'(px);
    if (px >= 113) begin
     in_y_iq = 27'(img_y[r][px - 113]) <<< 8;
     in_i_iq = 27'(img_i[r][px - 113]) <<< 8;
     in_q_iq = 27'(img_q[r][px - 113]) <<< 8;
    end else begin
     in_y_iq = 27'sd0; in_i_iq = 27'sd0; in_q_iq = 27'sd0;
    end
    do begin
     if (rand_bp) out_ready = ($urandom % 3 != 0);
     else out_ready = 1'b1;
     @(posedge clk);
    end while (!in_ready);
   end
   @(negedge clk); in_valid = 1'b0; out_ready = 1'b1;
  end

  for (int cyc = 0; cyc < 50000; cyc++) begin
   if (rand_bp) out_ready = ($urandom % 3 != 0);
   else out_ready = 1'b1;
   @(posedge clk);
   if (drain_idle && got_cnt >= NROWS * 800) break;
  end
  out_ready = 1'b1;
  if (got_cnt != NROWS * 800)
   $fatal(1, "Timeout fid=%0d: got %0d / %0d pixels", fid, got_cnt, NROWS * 800);
 endtask

 function automatic real measure_hf_rms(input int r0, input int r1, input int x0, input int x1);
  real s2;
  int n;
  s2 = 0.0; n = 0;
  for (int r = r0; r <= r1; r++) begin
   for (int x = x0 + 1; x <= x1 - 1; x++) begin
    real c, m, d;
    c = real'(got_rgb[r][x][15:8]);
    m = 0.25 * real'(got_rgb[r][x - 1][15:8]) + 0.5 * c + 0.25 * real'(got_rgb[r][x + 1][15:8]);
    d = c - m;
    s2 += d * d;
    n++;
   end
  end
  return $sqrt(s2 / real'(n));
 endfunction

 function automatic real measure_swing(input int r, input int x0, input int x1);
  int lo, hi;
  lo = 255; hi = 0;
  for (int x = x0; x <= x1; x++) begin
   int g;
   g = int'(got_rgb[r][x][15:8]);
   if (g < lo) lo = g;
   if (g > hi) hi = g;
  end
  return real'(hi - lo);
 endfunction

 int errors = 0;
 logic [23:0] ref_off [0:799];

 initial begin
  // =========================================================================
  // TEST 1: 13-Tap Rim-Guided De-Halo (dark halo next to wide wall + narrow 3-px backlit rim)
  // =========================================================================
  for (int r = 0; r < NROWS; r++) begin
   for (int x = 0; x < 797; x++) begin
    img_i[r][x] = 0; img_q[r][x] = 0;
    if (x < 140)                    img_y[r][x] = 480;       // 30 IRE dark background
    else if (x == 140)              img_y[r][x] = 352;       // 22 IRE dark pre-edge shoulder
    else if (x == 141)              img_y[r][x] = 288;       // 18 IRE dark pre-edge halo trough (-12 IRE!)
    else if (x == 142)              img_y[r][x] = 768;       // 48 IRE rising edge
    else if (x < 222)               img_y[r][x] = 1200;      // 75 IRE wide bright plateau
    else if (x == 222)              img_y[r][x] = 768;       // 48 IRE falling edge
    else if (x == 223)              img_y[r][x] = 288;       // 18 IRE dark post-edge trough (-12 IRE!)
    else if (x == 224)              img_y[r][x] = 352;       // 22 IRE dark shoulder
    else if (x < 260)               img_y[r][x] = 480;       // 30 IRE dark background
    // Narrow 3-px backlit rim (T2 Sarah arm profile: 35 IRE wall -> 3-px 85 IRE rim -> 18 IRE dark halo -> 30 IRE arm!)
    else if (x >= 260 && x <= 262)  img_y[r][x] = 1360;      // 3-px bright backlit rim (85 IRE)
    else if (x == 263)              img_y[r][x] = 288;       // 18 IRE dark halo trench on arm (-12 IRE!)
    else if (x == 264)              img_y[r][x] = 352;       // 22 IRE halo shoulder
    else if (x < 320)               img_y[r][x] = 480;       // 30 IRE flat dark arm
    else if (x >= 350 && x <= 351)  img_y[r][x] = 1520;      // 2-px bright Crosshatch line on 10 IRE!
    else if (x >= 320 && x < 420)   img_y[r][x] = 160;       // 10 IRE Crosshatch bg
    else if (x >= 450 && x < 550)   img_y[r][x] = (x & 2) ? 1360 : 240; // 4-px Multiburst
    else if (x >= 600 && x <= 601)  img_y[r][x] = 160;       // 2-px thin dark line on 70 IRE!
    else                            img_y[r][x] = 1120;      // 70 IRE bg
   end
  end

  begin
   int d1_off, d1_lo, d1_md, d1_hi;
   int d2_off, d2_hi;
   int rm_off, rm_lo, rm_md, rm_hi;
   run_field(64'd100, 2'd0, 2'd0, 2'd0, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   for (int x = 0; x < 800; x++) ref_off[x] = got_rgb[4][x];
   d1_off = got_rgb[4][141][15:8]; d2_off = got_rgb[4][223][15:8];
   rm_off = got_rgb[4][263][15:8];

   run_field(64'd101, 2'd0, 2'd0, 2'd1, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   d1_lo = got_rgb[4][141][15:8]; rm_lo = got_rgb[4][263][15:8];

   run_field(64'd102, 2'd0, 2'd0, 2'd2, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   d1_md = got_rgb[4][141][15:8]; rm_md = got_rgb[4][263][15:8];

   run_field(64'd103, 2'd0, 2'd0, 2'd3, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   d1_hi = got_rgb[4][141][15:8]; d2_hi = got_rgb[4][223][15:8];
   rm_hi = got_rgb[4][263][15:8];

   if (!(d1_off < d1_lo && d1_lo < d1_md && d1_md < d1_hi && (d1_hi - d1_off) >= 20)) begin
    $display("FAIL 1A Rim-Guided dark pre-edge halo lift not monotonic: off=%0d lo=%0d md=%0d hi=%0d", d1_off, d1_lo, d1_md, d1_hi);
    errors++;
   end else if (!(rm_off < rm_lo && rm_lo < rm_md && rm_md < rm_hi && (rm_hi - rm_off) >= 20)) begin
    $display("FAIL 1B Rim-Guided narrow 3-px backlit rim halo lift failed (T2 Sarah arm): off=%0d lo=%0d md=%0d hi=%0d", rm_off, rm_lo, rm_md, rm_hi);
    errors++;
   end else if (!((d2_hi - d2_off) >= 20)) begin
    $display("FAIL 1C Rim-Guided falling-edge dark halo lift failed: d2 %0d->%0d", d2_off, d2_hi);
    errors++;
   end else begin
    $display("PASS 1A/B/C Rim-Guided De-Halo: pre-edge %0d->%0d->%0d->%0d, 3-px backlit rim %0d->%0d->%0d->%0d, post-edge %0d->%0d",
             d1_off, d1_lo, d1_md, d1_hi, rm_off, rm_lo, rm_md, rm_hi, d2_off, d2_hi);
   end

   // Bright 3-px highlight strip (x=260..262), Crosshatch (340..362), Multiburst (470..530), 2-px dark line (590..612) MUST be 0-LSB untouched!
   for (int x = 260; x <= 262; x++) if (got_rgb[4][x] !== ref_off[x]) begin
    $display("FAIL 1G Rim-Guided De-Halo altered bright 3-px highlight strip at x=%0d: got=%06x ref=%06x", x, got_rgb[4][x], ref_off[x]); errors++; break;
   end
   for (int x = 340; x <= 362; x++) if (got_rgb[4][x] !== ref_off[x]) begin
    $display("FAIL 1D Rim-Guided De-Halo touched Crosshatch at x=%0d: got=%06x ref=%06x", x, got_rgb[4][x], ref_off[x]); errors++; break;
   end
   for (int x = 470; x <= 530; x++) if (got_rgb[4][x] !== ref_off[x]) begin
    $display("FAIL 1E Rim-Guided De-Halo touched Multiburst at x=%0d: got=%06x ref=%06x", x, got_rgb[4][x], ref_off[x]); errors++; break;
   end
   for (int x = 590; x <= 612; x++) if (got_rgb[4][x] !== ref_off[x]) begin
    $display("FAIL 1F Rim-Guided De-Halo touched 2-px dark line at x=%0d: got=%06x ref=%06x", x, got_rgb[4][x], ref_off[x]); errors++; break;
   end
   $display("PASS 1D/E/F/G Bright 3-px strip, Crosshatch, Multiburst & thin dark line: exact 0-LSB untouched at High!");
  end

  // =========================================================================
  // TEST 2: B4c Matched-LPF CfL Chroma Super-Resolution + B&W Neutrality Gate
  // =========================================================================
  for (int r = 0; r < NROWS; r++) begin
   for (int x = 0; x < 797; x++) begin
    if (x < 400) begin
     // Sharp luma step at x=200 (20 -> 80 IRE) with soft 9-px blurred chroma ramp (x=196..204)
     img_y[r][x] = (x < 200) ? 320 : 1280;
     if (x <= 195)      begin img_i[r][x] = -480; img_q[r][x] = -240; end
     else if (x >= 205) begin img_i[r][x] =  480; img_q[r][x] =  240; end
     else begin
      img_i[r][x] = -480 + ((x - 195) * 96);
      img_q[r][x] = -240 + ((x - 195) * 48);
     end
    end else begin
     // Sharp high-contrast pure B&W bars (x=400..796, I=Q=0 -> MUST have exact 0-LSB false color!)
     img_y[r][x] = ((x / 20) & 1) ? 1440 : 240;
     img_i[r][x] = 0;
     img_q[r][x] = 0;
    end
   end
  end

  begin
   int step_off, step_cfl, bw_errs, ov_errs;
   int r_lo_off, r_hi_off;
   run_field(64'd200, 2'd0, 2'd0, 2'd0, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   for (int x = 0; x < 800; x++) ref_off[x] = got_rgb[4][x];
   // Chroma edge sharpness across x=199 -> x=200 measured via (R - B) jump!
   step_off = (int'(ref_off[200][23:16]) - int'(ref_off[200][7:0]))
            - (int'(ref_off[199][23:16]) - int'(ref_off[199][7:0]));
   r_lo_off = int'(ref_off[180][23:16]) - int'(ref_off[180][7:0]);
   r_hi_off = int'(ref_off[220][23:16]) - int'(ref_off[220][7:0]);

   run_field(64'd201, 2'd0, 2'd0, 2'd0, 2'd0, 1'b1, 1'b0, 4'd4, 1'b1, 1'b0);
   step_cfl = (int'(got_rgb[4][200][23:16]) - int'(got_rgb[4][200][7:0]))
            - (int'(got_rgb[4][199][23:16]) - int'(got_rgb[4][199][7:0]));

   // Check exact 0-LSB YIQ overshoot beyond local [I_min, I_max]=[-480,+480] and [Q_min, Q_max]=[-240,+240]!
   ov_errs = 0;
   for (int x = 190; x <= 210; x++) begin
    if (got_s6_i[4][x] < -12'sd480 || got_s6_i[4][x] > 12'sd480 ||
        got_s6_q[4][x] < -12'sd240 || got_s6_q[4][x] > 12'sd240) ov_errs++;
   end

   // Check exact 0-LSB B&W false color on x=420..760
   bw_errs = 0;
   for (int x = 420; x <= 760; x++) begin
    if (got_rgb[4][x] !== ref_off[x]) bw_errs++;
   end

   if (step_cfl < step_off * 2) begin
    $display("FAIL 2A B4c CfL edge tightening too weak: step_off=%0d -> step_cfl=%0d (exp >= 2x)", step_off, step_cfl);
    errors++;
   end else if (ov_errs != 0) begin
    $display("FAIL 2B B4c CfL overshoot detected (%0d pixels)", ov_errs);
    errors++;
   end else if (bw_errs != 0) begin
    $display("FAIL 2C B4c CfL leaked false color onto B&W region (%0d mismatches)", bw_errs);
    errors++;
   end else begin
    $display("PASS 2 B4c CfL Chroma-SR: edge (R-B) jump %0d -> %0d (%.1fx sharper!), 0 overshoot, 0-LSB B&W false color!",
             step_off, step_cfl, real'(step_cfl) / real'(step_off));
   end

   // TEST 2D: Regression guard for CfL+CTI distinct gain scaling
   begin
    int step_cfl0_cti2, step_cfl1_cti1, step_cfl1_cti2, step_cfl1_cti3;
    run_field(64'd202, 2'd0, 2'd0, 2'd0, 2'd2, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
    step_cfl0_cti2 = (int'(got_rgb[4][200][23:16]) - int'(got_rgb[4][200][7:0]))
                   - (int'(got_rgb[4][199][23:16]) - int'(got_rgb[4][199][7:0]));
    run_field(64'd203, 2'd0, 2'd0, 2'd0, 2'd1, 1'b1, 1'b0, 4'd4, 1'b1, 1'b0);
    step_cfl1_cti1 = (int'(got_rgb[4][200][23:16]) - int'(got_rgb[4][200][7:0]))
                   - (int'(got_rgb[4][199][23:16]) - int'(got_rgb[4][199][7:0]));
    run_field(64'd204, 2'd0, 2'd0, 2'd0, 2'd2, 1'b1, 1'b0, 4'd4, 1'b1, 1'b0);
    step_cfl1_cti2 = (int'(got_rgb[4][200][23:16]) - int'(got_rgb[4][200][7:0]))
                   - (int'(got_rgb[4][199][23:16]) - int'(got_rgb[4][199][7:0]));
    run_field(64'd205, 2'd0, 2'd0, 2'd0, 2'd3, 1'b1, 1'b0, 4'd4, 1'b1, 1'b0);
    step_cfl1_cti3 = (int'(got_rgb[4][200][23:16]) - int'(got_rgb[4][200][7:0]))
                   - (int'(got_rgb[4][199][23:16]) - int'(got_rgb[4][199][7:0]));
    if (!(step_cfl1_cti1 < step_cfl1_cti2 && step_cfl1_cti2 < step_cfl1_cti3 && step_cfl0_cti2 < step_cfl1_cti2)) begin
     $display("FAIL 2D CfL/CTI gain scaling broken: cfl0/cti2=%0d, cfl1/cti1=%0d, cfl1/cti2=%0d, cfl1/cti3=%0d",
              step_cfl0_cti2, step_cfl1_cti1, step_cfl1_cti2, step_cfl1_cti3);
     errors++;
    end else begin
     $display("PASS 2D CfL/CTI scaling verified: cfl0/cti2=%0d < cfl1/cti1=%0d < cfl1/cti2=%0d < cfl1/cti3=%0d",
              step_cfl0_cti2, step_cfl1_cti1, step_cfl1_cti2, step_cfl1_cti3);
    end
   end
  end

  // =========================================================================
  // TEST 3: B5 RF-Envelope-Driven Heteroscedastic f^2-Subband Wiener
  // =========================================================================
  for (int r = 0; r < NROWS; r++) begin
   for (int x = 0; x < 797; x++) begin
    int n_bp, n_hf, s_bp;
    // Uncorrelated pseudo-random HF back-porch noise (sigma ~ 1.4 IRE -> 90 Q6)
    s_bp = (((r * 131 + x * 97 + (r * x * 17)) ^ ((r << 5) + (x << 2))) & 63) - 32; // uniform [-2.0..+2.0 IRE], sigma=1.15 IRE
    n_bp = s_bp;
    // Strong alternating HF FM noise on bright wall (+/- 2.2..3.5 IRE)
    n_hf = (((x ^ r) & 1) ? 1 : -1) * (32 + (((x * 19 + r * 37) & 31)));
    img_i[r][x] = 0; img_q[r][x] = 0;
    if (x < 35) begin
     // Back porch (wr_addr 0..34 = in_pixel 113..147, tracked at wr_addr 8..22!)
     img_y[r][x] = n_bp;
    end else if (x < 240) begin
     // Bright noisy flat wall (Y = 85 IRE + strong HF FM noise)
     img_y[r][x] = 1360 + n_hf;
    end else if (x < 440) begin
     // Low-band smooth 0.7 MHz texture wave (period 20 px, +/-10 IRE, zero HF noise)
     img_y[r][x] = 800 + $rtoi($floor(160.0 * $sin(6.2831853 * real'(x) / 20.0) + 0.5));
    end else if (x < 640) begin
     // 4-px high-contrast Multiburst (50 +/- 30 IRE)
     img_y[r][x] = (x & 2) ? 1280 : 320;
    end else if (x == 700 || x == 704 || x == 708) begin
     // Fine 1-px vertically coherent hair strands (+3.5 IRE on 35 IRE midtone) -> MUST be preserved!
     img_y[r][x] = 560 + 56;
    end else begin
     // Midtone flat wall (35 IRE)
     img_y[r][x] = 560;
    end
   end
  end

  begin
   real hf_off, hf_s0, hf_s7, lo_off, lo_b5, mb_off, mb_b5;
   int hair_off, hair_low, hair_med;
   logic [7:0] sig_meas;
   // Field 1: warm up back-porch tracker (needs 1 field to lock sig_h0_q6!) + capture baseline Off
   run_field(64'd300, 2'd0, 2'd0, 2'd0, 2'd0, 1'b0, 1'b0, 4'd4, 1'b1, 1'b0);
   sig_meas = b5_sig_h0;
   hf_off = measure_hf_rms(2, 5, 50, 220);
   lo_off = measure_swing(4, 260, 420);
   mb_off = measure_swing(4, 460, 620);
   hair_off = int'(got_rgb[4][704][15:8]) - int'(got_rgb[4][702][15:8]);

   // Field 2 (no reset): default Low Y (y_mode=1, smin3 x16) -> fine 1-px vertical hair strand MUST stay >=90% crisp!
   run_field(64'd301, 2'd1, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd7, 1'b0, 1'b0);
   hair_low = int'(got_rgb[4][704][15:8]) - int'(got_rgb[4][702][15:8]);

   // Field 3 (no reset so locked b5_sig_h0 persists!): B5 Wiener Med with slope=0
   run_field(64'd302, 2'd2, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd0, 1'b0, 1'b0);
   hf_s0 = measure_hf_rms(2, 5, 50, 220);

   // Field 4 (no reset): B5 Wiener Med with slope=7 (strong bright-luma heteroscedastic scaling!)
   run_field(64'd303, 2'd2, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd7, 1'b0, 1'b0);
   hf_s7 = measure_hf_rms(2, 5, 50, 220);
   lo_b5 = measure_swing(4, 260, 420);
   mb_b5 = measure_swing(4, 460, 620);
   hair_med = int'(got_rgb[4][704][15:8]) - int'(got_rgb[4][702][15:8]);

   if (sig_meas < 8'd45 || sig_meas > 8'd180) begin
    $display("FAIL 3A B5 back-porch noise tracker out of range: b5_sig_h0=%0d Q6 (%.2f IRE)", sig_meas, real'(sig_meas)/64.0);
    errors++;
   end else if (!(hf_s7 < hf_off * 0.45 && hf_s7 < hf_s0)) begin
    $display("FAIL 3B B5 heteroscedastic bright-wall HF crush failed: off=%.2f slope0=%.2f slope7=%.2f", hf_off, hf_s0, hf_s7);
    errors++;
   end else if (lo_b5 < lo_off * 0.96 || mb_b5 < mb_off * 0.96) begin
    $display("FAIL 3C B5 attenuated low-band or Multiburst: lo %.1f->%.1f, mb %.1f->%.1f", lo_off, lo_b5, mb_off, mb_b5);
    errors++;
   end else if (hair_low * 10 < hair_off * 9 || hair_med * 10 < hair_off * 7) begin
    $display("FAIL 3D B5 softened vertically coherent 1-px hair strand: off=%0d low=%0d med=%0d", hair_off, hair_low, hair_med);
    errors++;
   end else begin
    $display("PASS 3 B5 f^2-Wiener+smin3: auto sig_h0=%.2f IRE, bright HF RMS %.2f->%.2f (s=0)->%.2f (s=7, -%.0f%%), hair %0d->%0d(Low)/%0d(Med), lo %.0f->%.0f, MB %.0f->%.0f!",
             real'(sig_meas)/64.0, hf_off, hf_s0, hf_s7, (1.0 - hf_s7/hf_off)*100.0, hair_off, hair_low, hair_med, lo_off, lo_b5, mb_off, mb_b5);
   end
  end

  // =========================================================================
  // TEST 4: Combined C3v2 + B4c CfL + B5 Wiener + C-DNR under random backpressure!
  // =========================================================================
  run_field(64'd400, 2'd2, 2'd2, 2'd2, 2'd0, 1'b1, 1'b1, 4'd5, 1'b0, 1'b1);
  $display("PASS 4 Combined C3v2 + B4c CfL + B5 Wiener + C-DNR under random out_ready backpressure (0 drops)");

  // =========================================================================
  // TEST 5: Regression guards — clean-disc noise floor (<0.50 IRE) & y_mode=3 14-bit saturation (>=3.8 IRE)
  // =========================================================================
  begin
   logic [7:0] sig_clean, sig_noisy;
   real hf_y2_hi, hf_y3_hi;
   // 5A: Clean disc (~0.25 IRE back-porch noise) must read < 0.44 IRE (not clamped at 0.50 IRE = 32!)
   for (int r = 0; r < NROWS; r++) begin
    for (int x = 0; x < 797; x++) begin
     int n_lo;
     n_lo = ((((r * 131 + x * 97 + (r * x * 17)) ^ ((r << 5) + (x << 2))) & 15) - 8);
     img_i[r][x] = 0; img_q[r][x] = 0;
     img_y[r][x] = (x < 35) ? n_lo : 800;
    end
   end
   run_field(64'd500, 2'd0, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd4, 1'b1, 1'b0);
   sig_clean = b5_sig_h0;
   if (sig_clean < 8'd8 || sig_clean >= 8'd28) begin
    $display("FAIL 5A clean-disc noise floor clamped/wrong: b5_sig_h0=%0d (%.2f IRE, exp 0.125..0.42 IRE)",
             sig_clean, real'(sig_clean)/64.0);
    errors++;
   end else begin
    $display("PASS 5A clean-disc blanking noise floor tracked below 0.50 IRE: %.2f IRE (Q6=%0d)",
             real'(sig_clean)/64.0, sig_clean);
   end

   // 5B: Heavy rotted-disc noise (~4.0 IRE -> sig_h0=255) at y_mode=3 MUST saturate f_b5_n2_base to 16383 (never wrap!)
   for (int r = 0; r < NROWS; r++) begin
    for (int x = 0; x < 797; x++) begin
     int n_hi;
     n_hi = (((x ^ r) & 1) ? 1 : -1) * 160;
     img_i[r][x] = 0; img_q[r][x] = 0;
     img_y[r][x] = (x < 35) ? n_hi : (x < 240 ? (1360 + ((((x ^ r) & 1) ? 1 : -1) * 48)) : 800);
    end
   end
   run_field(64'd501, 2'd0, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd4, 1'b1, 1'b0);
   sig_noisy = b5_sig_h0;
   run_field(64'd502, 2'd2, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd4, 1'b0, 1'b0);
   hf_y2_hi = measure_hf_rms(2, 5, 50, 220);
   run_field(64'd503, 2'd3, 2'd0, 2'd0, 2'd0, 1'b0, 1'b1, 4'd4, 1'b0, 1'b0);
   hf_y3_hi = measure_hf_rms(2, 5, 50, 220);
   if (sig_noisy < 8'd245 || dut.f_b5_n2_base !== 14'd16383 || hf_y3_hi > hf_y2_hi + 0.05) begin
    $display("FAIL 5B y_mode=3 wrapped/weakened on noisy disc: sig=%0d f_b5_n2_base=%0d hf_y2=%.2f hf_y3=%.2f",
             sig_noisy, dut.f_b5_n2_base, hf_y2_hi, hf_y3_hi);
    errors++;
   end else begin
    $display("PASS 5B y_mode=3 14-bit saturation verified on 3.98-IRE disc: f_b5_n2_base=%0d, hf y2=%.2f -> y3=%.2f",
             dut.f_b5_n2_base, hf_y2_hi, hf_y3_hi);
   end
  end

  if (cfl_si_cov_errs != 0) begin
   $display("FAIL CfL cfl_si_s pipeline overwrite detected (%0d corrupted pixels)!", cfl_si_cov_errs);
   errors++;
  end else begin
   $display("PASS 2E CfL cfl_si_s pipeline integrity monitor: 0 overwrites across all pixels!");
  end

  // =========================================================================
  // TEST 6 (R-9 & R-10): CfL hot-chroma non-wrapping + B5 13-bit recip ROM!
  // =========================================================================
  begin
   // R-10: verify shared_recip_rom[512 + 16] == 1986 (> 1023 old clamp!) and low-variance B5 uses it!
   if (dut.shared_recip_rom[512 + 16] !== 13'd1986) begin
    $display("FAIL R-10: shared_recip_rom[528]=%0d exp 1986", dut.shared_recip_rom[512 + 16]);
    errors++;
   end else begin
    $display("PASS R-10: B5 13-bit shared_recip_rom[528]=%0d (exact low-variance Wiener gain)!", dut.shared_recip_rom[512 + 16]);
   end
   // R-9: extreme full-scale correlated Y/I/Q edge (Y=-2048->+2047, I=-2048->+2047) MUST produce positive covariance (no 20b/24b wrap!)
   for (int r = 0; r < NROWS; r++) begin
    for (int x = 0; x < 797; x++) begin
     if (x == 200) begin
      img_y[r][x] = -2048; img_i[r][x] = -2048; img_q[r][x] = -2048;
     end else begin
      img_y[r][x] =  2047; img_i[r][x] =  2047; img_q[r][x] =  2047;
     end
    end
   end
   run_field(64'd600, 2'd0, 2'd0, 2'd0, 2'd3, 1'b1, 1'b0, 4'd4, 1'b1, 1'b0);
   if (r9_neg_cov_errs != 0) begin
    $display("FAIL R-9: CfL covariance wrapped negative on full-scale positive-correlated impulse (%0d hits)!", r9_neg_cov_errs);
    errors++;
   end else begin
    $display("PASS R-9: CfL 21b/25b covariance non-wrapping verified on full-scale impulse!");
   end
  end

  if (errors != 0) $fatal(1, "FAILED with %0d errors", errors);
  $display("PASS ALL PHASE 2 PREVIEW (C3v2 + B4c CfL + B5 f^2-WIENER) CHECKS!");
  $finish;
 end

 // White-box regression monitor: verify cfl_m_b at cfl_st==2 receives pixel N's snapshotted cfl_si (never pixel N+1's!)
 logic signed [12:0] mon_cfl_si_snap;
 logic               mon_cfl_st2_d1;
 always @(posedge fast_clk) begin
  if (reset) begin
   mon_cfl_si_snap <= 13'sd0;
   mon_cfl_st2_d1  <= 1'b0;
  end else begin
   if (dut.cfl2_v && dut.cfl2_last) mon_cfl_si_snap <= dut.cfl_si;
   mon_cfl_st2_d1 <= dut.cfl_active && (dut.cfl_st == 4'd2);
   if (mon_cfl_st2_d1 && dut.cfl_m_b !== 16'(mon_cfl_si_snap)) cfl_si_cov_errs++;
   if (dut.cfl_active && dut.cfl_st == 4'd5 && dut.cfl_covi_s < 0 && dut.f_cfl_en && dut.f_cti_mode == 2'd3)
    r9_neg_cov_errs++;
  end
 end
endmodule
