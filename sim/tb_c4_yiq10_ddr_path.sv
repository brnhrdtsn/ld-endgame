`timescale 1ns/1ps
// Self-checking Phase 1 C4 testbench: 10-bit native YCbCr10 DDR field store path
//   T1: ntsc_yiq_dnr_preview (OUTPUT_YCBCR10=1) vs legacy RGB8 (OUTPUT_YCBCR10=0)
//       across SMPTE color bars, 100% white, black, invalid neutral-black, and AGC scaling
//   T2: bwdif_component #(.PX_BITS(10)) 10-bit precision, high-filter, mode=3 clamp, 1023 ceiling
//   T3: reconstructed_pixel #(.PX_BITS(10), .YCBCR10(1)) plane selection & neutral black {0,512,512}
//   T4: scale_rgb4_pairs (10->10) -> ycbcr10_to_rgb8_dither (LIMITED_RANGE=1, DITHER=1):
//       exact 16 black, exact 235 white, exact 50/50 Bayer split at half-LSB gray
module tb_c4_yiq10_ddr_path;
 // 1:3 phase-aligned 80 MHz / 240 MHz clocks
 logic fast_clk = 0;
 always #2 fast_clk = ~fast_clk;
 logic [1:0] clk_div = 0;
 logic clk = 0;
 always_ff @(posedge fast_clk) begin
  if (clk_div == 2'd2) begin clk_div <= 2'd0; clk <= ~clk; end
  else clk_div <= clk_div + 2'd1;
 end

 int errors = 0;

 // ==========================================================================
 // T1: ntsc_yiq_dnr_preview (OUTPUT_YCBCR10=1 vs OUTPUT_YCBCR10=0)
 // ==========================================================================
 logic p_rst = 1, p_iv = 0, p_lg = 1, p_cg = 1, p_setup = 1;
 logic [8:0] p_lgain = 9'd256, p_cgain = 9'd256;
 logic signed [26:0] p_y = 0, p_i = 0, p_q = 0;
 logic [9:0] p_px = 0;
 logic [8:0] p_slot = 0;
 logic [63:0] p_line = 0;

 wire p0_ir, p0_ov, p0_og, p0_ocg;
 wire [23:0] p0_rgb;
 wire [9:0] p0_ox;
 ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(0), .OUTPUT_YCBCR10(0)) u_prev_rgb (
  .clk, .fast_clk, .reset(p_rst), .setup_75(p_setup), .in_setup(p_setup),
  .luma_gain_q8(p_lgain), .chroma_gain_q8(p_cgain),
  .dnr_y_mode(2'd0), .dnr_c_mode(2'd0), .dehalo_mode(2'd0), .cti_mode(2'd0),
  .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .cti_applied(), .ire0_applied(),
  .in_valid(p_iv), .in_ready(p0_ir),
  .in_y_iq(p_y), .in_i_iq(p_i), .in_q_iq(p_q),
  .in_luma_good(p_lg), .in_good(p_cg), .in_field_known(1'b1), .in_parity(1'b0),
  .in_field_start(64'd1), .in_line_index(p_line), .in_slot(p_slot), .in_pixel(p_px),
  .out_valid(p0_ov), .out_ready(1'b1), .out_rgb(p0_rgb), .out_ycbcr10(),
  .out_good(p0_og), .out_colour_good(p0_ocg), .out_parity(),
  .out_field_start(), .out_line_index(), .out_x(p0_ox), .out_y(),
  .line_rejected(), .drain_idle()
 );

 wire p1_ir, p1_ov, p1_og, p1_ocg;
 wire [29:0] p1_ycbcr;
 wire [9:0] p1_ox;
 ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(0), .OUTPUT_YCBCR10(1)) u_prev_ycc (
  .clk, .fast_clk, .reset(p_rst), .setup_75(p_setup), .in_setup(p_setup),
  .luma_gain_q8(p_lgain), .chroma_gain_q8(p_cgain),
  .dnr_y_mode(2'd0), .dnr_c_mode(2'd0), .dehalo_mode(2'd0), .cti_mode(2'd0),
  .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .cti_applied(), .ire0_applied(),
  .in_valid(p_iv), .in_ready(p1_ir),
  .in_y_iq(p_y), .in_i_iq(p_i), .in_q_iq(p_q),
  .in_luma_good(p_lg), .in_good(p_cg), .in_field_known(1'b1), .in_parity(1'b0),
  .in_field_start(64'd1), .in_line_index(p_line), .in_slot(p_slot), .in_pixel(p_px),
  .out_valid(p1_ov), .out_ready(1'b1), .out_rgb(), .out_ycbcr10(p1_ycbcr),
  .out_good(p1_og), .out_colour_good(p1_ocg), .out_parity(),
  .out_field_start(), .out_line_index(), .out_x(p1_ox), .out_y(),
  .line_rejected(), .drain_idle()
 );

 // Convert p1_ycbcr directly with ycbcr10_to_rgb8_dither (full range, no dither) for T1 comparison
 wire conv_ov, conv_og, conv_ocg;
 wire [23:0] conv_rgb;
 ycbcr10_to_rgb8_dither #(.LIMITED_RANGE(1'b0), .DITHER(1'b0)) u_y2r_full (
  .clk, .reset(p_rst),
  .in_valid(p1_ov), .in_good(p1_og), .in_cgood(p1_ocg),
  .in_y10(p1_ycbcr[29:20]), .in_cr10(p1_ycbcr[19:10]), .in_cb10(p1_ycbcr[9:0]),
  .dither_xy(4'd0),
  .out_valid(conv_ov), .out_good(conv_og), .out_cgood(conv_ocg), .out_rgb(conv_rgb)
 );

 logic [23:0] cap_rgb0[0:799], cap_rgb1[0:799];
 logic [29:0] cap_ycc1[0:799];
 logic [9:0]  conv_x_d0, conv_x_d1;
 int cap0_cnt, cap1_cnt;

 always_ff @(posedge clk) begin
  if (p_rst) begin
   cap0_cnt <= 0; cap1_cnt <= 0;
   conv_x_d0 <= 0; conv_x_d1 <= 0;
  end else begin
   conv_x_d0 <= p1_ox;
   conv_x_d1 <= conv_x_d0;
   if (p0_ov) begin
    cap_rgb0[p0_ox] <= p0_rgb;
    cap0_cnt <= cap0_cnt + 1;
   end
   if (p1_ov) begin
    cap_ycc1[p1_ox] <= p1_ycbcr;
   end
   if (conv_ov) begin
    cap_rgb1[conv_x_d1] <= conv_rgb;
    cap1_cnt <= cap1_cnt + 1;
   end
  end
 end

 // 8 color bars + 100% white + invalid bad-pixel test strip across active x=0..799 (pixel 74..873)
 task automatic bar_yiq(input int px, output int y12, output int i12, output int q12, output logic lg, output logic cg);
  int ax;
  real r, g, b, yy, ii, qq;
  ax = px - 74;
  lg = 1'b1; cg = 1'b1;
  if (ax < 0 || ax >= 800) begin r = 0.0; g = 0.0; b = 0.0; end
  else if (ax < 80)  begin r = 1.00; g = 1.00; b = 1.00; end // 100% white
  else if (ax < 160) begin r = 0.75; g = 0.75; b = 0.75; end // 75% gray
  else if (ax < 240) begin r = 0.75; g = 0.75; b = 0.00; end // 75% yellow
  else if (ax < 320) begin r = 0.00; g = 0.75; b = 0.75; end // 75% cyan
  else if (ax < 400) begin r = 0.00; g = 0.75; b = 0.00; end // 75% green
  else if (ax < 480) begin r = 0.75; g = 0.00; b = 0.75; end // 75% magenta
  else if (ax < 560) begin r = 0.75; g = 0.00; b = 0.00; end // 75% red
  else if (ax < 640) begin r = 0.00; g = 0.00; b = 0.75; end // 75% blue
  else if (ax < 720) begin r = 0.00; g = 0.00; b = 0.00; end // black
  else               begin r = 0.50; g = 0.20; b = 0.80; lg = 1'b0; cg = 1'b0; end // invalid!
  // NTSC 7.5 IRE setup -> [7.5..100] IRE (or [0..100] when setup=0)
  yy = (p_setup ? 7.5 : 0.0) + (p_setup ? 92.5 : 100.0) * (0.299*r + 0.587*g + 0.114*b);
  ii = (p_setup ? 92.5 : 100.0) * (0.595716*r - 0.274453*g - 0.321263*b);
  qq = (p_setup ? 92.5 : 100.0) * (0.211456*r - 0.522591*g + 0.311135*b);
  y12 = int'(yy * 4096.0);
  i12 = int'(ii * 4096.0);
  q12 = int'(qq * 4096.0);
 endtask

 task automatic feed_bar_line(input logic [8:0] sl, input logic [63:0] lid);
  int x, y12, i12, q12;
  logic lg, cg;
  for (x = 0; x < 910; x++) begin
   bar_yiq(x, y12, i12, q12, lg, cg);
   @(negedge clk);
   p_iv = 1'b1; p_slot = sl; p_line = lid; p_px = x[9:0];
   p_y = y12; p_i = i12; p_q = q12; p_lg = lg; p_cg = cg;
   do @(posedge clk); while (!(p0_ir && p1_ir));
  end
  @(negedge clk); p_iv = 1'b0;
 endtask

 // ==========================================================================
 // T2: bwdif_component #(.PX_BITS(10))
 // ==========================================================================
 logic bw_rst = 1, bw_iv = 0;
 logic [179:0] bw_taps = '0;
 logic [1:0]   bw_mode = 2'd0;
 wire bw_ir, bw_ov;
 wire [9:0] bw_px;
 bwdif_component #(.PX_BITS(10)) u_bw10 (
  .clk, .reset(bw_rst), .in_valid(bw_iv), .out_ready(1'b1),
  .in_ready(bw_ir), .taps(bw_taps), .mode(bw_mode),
  .out_valid(bw_ov), .pixel(bw_px)
 );

 task automatic run_bw10(input logic [1:0] m, input logic [9:0] t[0:17], output logic [9:0] res);
  int k;
  for (k = 0; k < 18; k++) bw_taps[10*k +: 10] = t[k];
  bw_mode = m;
  @(negedge clk); bw_iv = 1'b1;
  do @(posedge clk); while (!bw_ir);
  @(negedge clk); bw_iv = 1'b0;
  do @(posedge clk); while (!bw_ov);
  res = bw_px;
 endtask

 // ==========================================================================
 // T3: reconstructed_pixel #(.PX_BITS(10), .YCBCR10(1))
 // ==========================================================================
 logic rp_rst = 1, rp_nat = 0, rp_de = 0, rp_val = 0;
 logic [9:0]  rp_x = 0;
 logic [63:0] rp_data = '0;
 wire [29:0] rp_out;
 wire rp_ode, rp_og, rp_ocg;
 wire [9:0] rp_ox;
 reconstructed_pixel #(.PX_BITS(10), .YCBCR10(1'b1)) u_rp10 (
  .clk, .reset(rp_rst), .native_line(rp_nat), .de(rp_de), .valid(rp_val),
  .x(rp_x), .data(rp_data), .rgb(rp_out),
  .out_de(rp_ode), .good(rp_og), .colour_good(rp_ocg), .out_x(rp_ox)
 );

 // ==========================================================================
 // T4: scale_rgb4_pairs (10->10) -> ycbcr10_to_rgb8_dither (LIMITED_RANGE=1)
 // ==========================================================================
 logic sc_rst = 1, sc_iv = 0;
 logic [127:0] sc_samples = '0;
 logic [51:0]  sc_coeff = {13'sd0, 13'sd0, 13'sd4096, 13'sd0}; // identity tap 1
 logic [3:0]   sc_dxy = 4'd0;
 wire sc_ov;
 wire [31:0] sc_res;
 scale_rgb4_pairs #(.IN_BITS(10), .OUT_BITS(10), .DITHER(1'b0), .LIMITED_RANGE(1'b0)) u_sc10 (
  .clk, .reset(sc_rst), .valid(sc_iv), .samples(sc_samples),
  .coefficients(sc_coeff), .dither_xy(4'd0), .out_valid(sc_ov), .result(sc_res)
 );
 logic [3:0] dxy_p0, dxy_p1, dxy_p2;
 always_ff @(posedge clk) begin
  if (sc_rst) begin dxy_p0 <= 0; dxy_p1 <= 0; dxy_p2 <= 0; end
  else begin dxy_p0 <= sc_dxy; dxy_p1 <= dxy_p0; dxy_p2 <= dxy_p1; end
 end
 wire t4_ov, t4_og, t4_ocg;
 wire [23:0] t4_rgb;
 ycbcr10_to_rgb8_dither #(.LIMITED_RANGE(1'b1), .DITHER(1'b1)) u_t4_out (
  .clk, .reset(sc_rst),
  .in_valid(sc_ov), .in_good(sc_res[31]), .in_cgood(sc_res[30]),
  .in_y10(sc_res[29:20]), .in_cr10(sc_res[19:10]), .in_cb10(sc_res[9:0]),
  .dither_xy(dxy_p2),
  .out_valid(t4_ov), .out_good(t4_og), .out_cgood(t4_ocg), .out_rgb(t4_rgb)
 );

 task automatic run_t4_pixel(
  input logic [9:0] y10, input logic [9:0] cr10, input logic [9:0] cb10,
  input logic [3:0] dxy, output logic [23:0] rgb_out
 );
  logic [31:0] w;
  w = {2'b11, y10, cr10, cb10};
  sc_samples = {w, w, w, w};
  sc_dxy = dxy;
  @(negedge clk); sc_iv = 1'b1;
  @(posedge clk);
  @(negedge clk); sc_iv = 1'b0;
  do @(posedge clk); while (!t4_ov);
  rgb_out = t4_rgb;
 endtask

 // ==========================================================================
 // Main Test Sequence
 // ==========================================================================
 initial begin
  int x, dr, dg, db, max_err;
  logic [9:0] bw_t[0:17];
  logic [9:0] bw_r;
  logic [23:0] rgb_out;

  repeat (10) @(posedge clk);
  p_rst = 0; bw_rst = 0; rp_rst = 0; sc_rst = 0;
  repeat (4) @(posedge clk);

  // ---- T1A: Nominal setup_75=1, unity AGC ----
  feed_bar_line(9'd21, 64'd21);
  feed_bar_line(9'd22, 64'd22);
  while (cap0_cnt < 800 || cap1_cnt < 800) @(posedge clk);
  repeat (10) @(posedge clk);

  max_err = 0;
  for (x = 10; x < 710; x++) begin
   dr = int'(cap_rgb1[x][23:16]) - int'(cap_rgb0[x][23:16]); if (dr < 0) dr = -dr;
   dg = int'(cap_rgb1[x][15:8])  - int'(cap_rgb0[x][15:8]);  if (dg < 0) dg = -dg;
   db = int'(cap_rgb1[x][7:0])   - int'(cap_rgb0[x][7:0]);   if (db < 0) db = -db;
   if (dr > max_err) max_err = dr;
   if (dg > max_err) max_err = dg;
   if (db > max_err) max_err = db;
  end
  if (max_err > 1) begin
   $display("FAIL T1A: SMPTE bar YCbCr10->RGB8 vs legacy RGB8 max_err=%0d (> 1 LSB)", max_err);
   for (int b = 0; b < 9; b++) begin
    automatic int cx = b * 80 + 40;
    $display("  bar %0d (x=%0d): legacy=%06h ycc10=%03d,%03d,%03d -> rgb=%06h",
             b, cx, cap_rgb0[cx], cap_ycc1[cx][29:20], cap_ycc1[cx][19:10], cap_ycc1[cx][9:0], cap_rgb1[cx]);
   end
   errors++;
  end else begin
   $display("PASS T1A: SMPTE 100%% white + 75%% bars YCbCr10 round-trip max_err=%0d LSB (legacy vs YCbCr10)", max_err);
  end

  // Check invalid pixel neutral black (x=760)
  if (cap_ycc1[760] !== {10'd0, 10'd512, 10'd512} || cap_rgb1[760] !== 24'h000000) begin
   $display("FAIL T1B: invalid pixel ycc=%08h rgb=%06h (exp neutral black 0/512/512 -> 000000)",
            cap_ycc1[760], cap_rgb1[760]);
   errors++;
  end else begin
   $display("PASS T1B: invalid pixel emits neutral black {0,512,512} -> RGB 000000");
  end

  // ---- T1C: AGC scaled (luma_gain=240, chroma_gain=280, setup_75=0) ----
  p_rst = 1; p_setup = 0; p_lgain = 9'd240; p_cgain = 9'd280;
  repeat (6) @(posedge clk);
  p_rst = 0;
  repeat (4) @(posedge clk);
  feed_bar_line(9'd21, 64'd21);
  feed_bar_line(9'd22, 64'd22);
  while (cap0_cnt < 800 || cap1_cnt < 800) @(posedge clk);
  repeat (10) @(posedge clk);

  max_err = 0;
  for (x = 10; x < 710; x++) begin
   dr = int'(cap_rgb1[x][23:16]) - int'(cap_rgb0[x][23:16]); if (dr < 0) dr = -dr;
   dg = int'(cap_rgb1[x][15:8])  - int'(cap_rgb0[x][15:8]);  if (dg < 0) dg = -dg;
   db = int'(cap_rgb1[x][7:0])   - int'(cap_rgb0[x][7:0]);   if (db < 0) db = -db;
   if (dr > max_err) max_err = dr;
   if (dg > max_err) max_err = dg;
   if (db > max_err) max_err = db;
  end
  if (max_err > 1) begin
   $display("FAIL T1C: AGC-scaled setup=0 YCbCr10 round-trip max_err=%0d (> 1 LSB)", max_err);
   errors++;
  end else begin
   $display("PASS T1C: AGC-scaled (luma=240, chroma=280, setup=0) G-invariance max_err=%0d LSB", max_err);
  end

  // ---- T2: bwdif_component #(.PX_BITS(10)) ----
  // 2A: constant 1023 ceiling (verifies zero signed overflow in accum_t & value_t)
  for (int k = 0; k < 18; k++) bw_t[k] = 10'd1023;
  run_bw10(2'd0, bw_t, bw_r);
  if (bw_r !== 10'd1023) begin
   $display("FAIL T2A: bwdif10 const 1023 -> %0d (exp 1023)", bw_r); errors++;
  end else $display("PASS T2A: bwdif10 full-scale 1023 ceiling -> %0d (zero overflow)", bw_r);

  // 2B: 10-bit ramp precision (c=512, e=513, t-1/t+1 center=512/513 -> 513 unbiased)
  for (int k = 0; k < 18; k++) bw_t[k] = 10'd512;
  bw_t[0] = 10'd512; bw_t[1] = 10'd513;
  bw_t[2] = 10'd510; bw_t[3] = 10'd515;
  bw_t[10] = 10'd512; bw_t[15] = 10'd513;
  run_bw10(2'd0, bw_t, bw_r);
  if (bw_r < 10'd512 || bw_r > 10'd513) begin
   $display("FAIL T2B: bwdif10 10-bit sub-LSB ramp -> %0d (exp 512..513)", bw_r); errors++;
  end else $display("PASS T2B: bwdif10 sub-LSB 10-bit ramp -> %0d", bw_r);

  // 2C: mode=3 spatial clamp [min(c,e), max(c,e)] on extreme overshoot
  for (int k = 0; k < 18; k++) bw_t[k] = 10'd500;
  bw_t[0] = 10'd800; bw_t[1] = 10'd800; bw_t[2] = 10'd0; bw_t[3] = 10'd0;
  run_bw10(2'd3, bw_t, bw_r);
  if (bw_r !== 10'd800) begin
   $display("FAIL T2C: bwdif10 mode=3 clamp -> %0d (exp 800)", bw_r); errors++;
  end else $display("PASS T2C: bwdif10 mode=3 spatial clamp -> %0d", bw_r);

  // ---- T3: reconstructed_pixel #(.PX_BITS(10), .YCBCR10(1)) ----
  @(negedge clk);
  rp_nat = 1'b1; rp_de = 1'b1; rp_val = 1'b1; rp_x = 10'd123;
  rp_data = {{2'b11, 10'd700, 10'd600, 10'd400}, {2'b11, 10'd300, 10'd520, 10'd480}};
  @(posedge clk);
  @(negedge clk);
  rp_nat = 1'b0; rp_x = 10'd124;
  @(posedge clk);
  @(negedge clk);
  rp_val = 1'b0; rp_x = 10'd125; // invalid -> must emit neutral black {0,512,512}
  @(posedge clk); #1;
  // Check outputs as they emerge from 3-stage pipe (after NBA update)
  if (!rp_ode || !rp_og || rp_ox !== 10'd123 || rp_out !== {10'd300, 10'd520, 10'd480}) begin
   $display("FAIL T3A: rp10 native=%0d ox=%0d out=%08h", rp_og, rp_ox, rp_out); errors++;
  end else $display("PASS T3A: rp10 native plane selected cleanly");
  @(posedge clk); #1;
  if (!rp_ode || !rp_og || rp_ox !== 10'd124 || rp_out !== {10'd700, 10'd600, 10'd400}) begin
   $display("FAIL T3B: rp10 other=%0d ox=%0d out=%08h", rp_og, rp_ox, rp_out); errors++;
  end else $display("PASS T3B: rp10 other plane selected cleanly");
  @(posedge clk); #1;
  if (!rp_ode || rp_og || rp_ox !== 10'd125 || rp_out !== {10'd0, 10'd512, 10'd512}) begin
   $display("FAIL T3C: rp10 invalid neutral black og=%0d ox=%0d out=%08h", rp_og, rp_ox, rp_out); errors++;
  end else $display("PASS T3C: rp10 invalid pixel outputs neutral black {0,512,512}");

  // ---- T4: scale_rgb4_pairs(10->10) -> ycbcr10_to_rgb8_dither(LIMITED_RANGE=1) ----
  begin
   automatic int c125 = 0;
   automatic int c126 = 0;
   for (int d = 0; d < 16; d++) begin
    // Black -> exact 16
    run_t4_pixel(10'd0, 10'd512, 10'd512, d[3:0], rgb_out);
    if (rgb_out !== 24'h101010) begin
     $display("FAIL T4A: black d=%0d -> %06h (exp 101010)", d, rgb_out); errors++;
    end
    // White (1020 = 255.0 Q2) -> exact 235
    run_t4_pixel(10'd1020, 10'd512, 10'd512, d[3:0], rgb_out);
    if (rgb_out !== 24'hEBEBEB) begin
     $display("FAIL T4B: white d=%0d -> %06h (exp EBEBEB)", d, rgb_out); errors++;
    end
    // Exact half-scale gray (510 = 127.5 Q2 -> limited 16 + 109.5 = 125.5 -> 50/50 split 125/126!)
    run_t4_pixel(10'd510, 10'd512, 10'd512, d[3:0], rgb_out);
    if (rgb_out[23:16] !== rgb_out[15:8] || rgb_out[15:8] !== rgb_out[7:0]) begin
     $display("FAIL T4C: neutral gray non-neutral rgb=%06h", rgb_out); errors++;
    end
    if (rgb_out[23:16] == 8'd125) c125++;
    else if (rgb_out[23:16] == 8'd126) c126++;
    else begin
     $display("FAIL T4C: half-gray d=%0d -> %0d (exp 125 or 126)", d, rgb_out[23:16]); errors++;
    end
   end
   if (c125 != 8 || c126 != 8) begin
    $display("FAIL T4D: half-gray 4x4 Bayer split = %0d/%0d (exp exact 8/8)", c125, c126); errors++;
   end else begin
    $display("PASS T4: 10->10 scaler -> YCbCr10->RGB8 limited [16..235] + exact 8/8 4x4 Bayer split");
   end
  end

  if (errors == 0) begin
   $display("ALL PASS: tb_c4_yiq10_ddr_path (0 errors)");
  end else begin
   $display("FAIL: tb_c4_yiq10_ddr_path (%0d errors)", errors);
   $fatal(1, "tb_c4_yiq10_ddr_path failed");
  end
  $finish;
 end
endmodule
