`timescale 1ns/1ps
// Self-checking Pack 3 PQ testbench:
//  1) PQ-7:  rf_dropout_mask freezes reference during long dropouts (~400 us) so trailing
//            dropout tails remain masked instead of blinding the detector, yet adapts after >2048 groups
//  2) PQ-8:  tbc_pixel_repair unbiased rounding + 4*fsc horizontal fallback when both vertical donors are bad
//  3) PQ-9:  comb3d_scene_gate + comb3d_scene_blend smooth 9-level (0..8) ramp across 4096..6144
//  4) PQ-11: bwdif_component unbiased intermediate rounding on center/mean_before/mean_after/high_sum
module tb_pack3_pq;
 logic clk = 0;
 always #5 clk = ~clk;

 // --- 1. PQ-7: rf_dropout_mask ---
 logic dm_rst = 1, dm_val = 0;
 logic [63:0] dm_rfi = 0, dm_pxi = 0;
 logic [17:0] dm_pwr = 0;
 wire dm_mask;
 rf_dropout_mask u_dm(
  .clk, .reset(dm_rst), .valid(dm_val),
  .rf_index(dm_rfi), .pixel_index(dm_pxi), .power_sample(dm_pwr),
  .pixel_mask(dm_mask)
 );

 // --- 2. PQ-8: tbc_pixel_repair ---
 logic [24:0] rep_c, rep_a, rep_b, rep_l;
 logic rep_cm, rep_ap, rep_bp, rep_lp;
 wire [24:0] rep_out;
 tbc_pixel_repair u_rep(
  .enable(1'b1), .centre(rep_c), .above(rep_a), .below(rep_b),
  .centre_mask(rep_cm), .above_mask(1'b0), .below_mask(1'b0),
  .above_present(rep_ap), .below_present(rep_bp),
  .left(rep_l), .left_present(rep_lp), .result(rep_out)
 );

 // --- 3. PQ-9: comb3d_scene_gate + comb3d_scene_blend ---
 logic sg_rst = 1, sg_start = 0, sg_val = 0, sg_reg = 0, sg_supp = 1, sg_last = 0;
 logic [23:0] sg_dp = 0, sg_dn = 0;
 wire sg_rval, sg_good, sg_fault;
 wire [3:0] sg_gain;
 wire [17:0] sg_cnt;
 wire [41:0] sg_sp, sg_sn;
 comb3d_scene_gate u_sg(
  .clk, .reset(sg_rst), .cancel(1'b0), .start(sg_start),
  .sample_valid(sg_val), .sample_region(sg_reg), .sample_supported(sg_supp), .sample_last(sg_last),
  .difference_previous(sg_dp), .difference_next(sg_dn),
  .result_valid(sg_rval), .pair_good(sg_good), .pair_gain(sg_gain),
  .region_count(sg_cnt), .sum_previous(sg_sp), .sum_next(sg_sn), .fault(sg_fault)
 );

 logic sb_rst = 1, sb_iv = 0;
 wire sb_ir, sb_ov, sb_og;
 logic [84:0] sb_dec = 0;
 logic sb_pg = 0;
 logic [3:0] sb_gain = 4'd8;
 wire signed [25:0] sb_y;
 wire signed [24:0] sb_c;
 wire [31:0] sb_tag;
 comb3d_scene_blend u_sb(
  .clk, .reset(sb_rst), .in_valid(sb_iv), .in_ready(sb_ir),
  .in_decision(sb_dec), .in_pair_good(sb_pg), .in_pair_gain(sb_gain),
  .in_tag(32'd0), .out_valid(sb_ov), .out_ready(1'b1),
  .out_y(sb_y), .out_c(sb_c), .out_good(sb_og), .out_tag(sb_tag)
 );

 // --- 4. PQ-11: bwdif_component ---
 logic bw_rst = 1, bw_iv = 0;
 logic [143:0] bw_taps = 0;
 logic [1:0] bw_mode = 0;
 wire bw_ir, bw_ov;
 wire [7:0] bw_px;
 bwdif_component u_bw(
  .clk, .reset(bw_rst), .in_valid(bw_iv), .out_ready(1'b1),
  .in_ready(bw_ir), .taps(bw_taps), .mode(bw_mode),
  .out_valid(bw_ov), .pixel(bw_px)
 );

 task automatic sg_run_field(input logic [23:0] diff_val, output logic [3:0] got_gain, output logic got_good);
  int k;
  for (k = 0; k < 16; k++) begin
   sg_start <= (k == 0);
   sg_val   <= 1'b1;
   sg_reg   <= 1'b1;
   sg_supp  <= 1'b1;
   sg_last  <= (k == 15);
   sg_dp    <= diff_val;
   sg_dn    <= diff_val;
   @(posedge clk);
  end
  sg_start <= 1'b0; sg_val <= 1'b0; sg_last <= 1'b0;
  #1;
  if (!sg_rval || sg_fault) $fatal(1, "PQ-9 scene_gate fault=%b rval=%b", sg_fault, sg_rval);
  got_gain = sg_gain;
  got_good = sg_good;
  @(posedge clk);
 endtask

 task automatic dm_feed_groups(input int ngroups, input logic [17:0] pwr, inout logic [63:0] idx);
  int g, s;
  for (g = 0; g < ngroups; g++) begin
   for (s = 0; s < 8; s++) begin
    dm_val <= 1'b1;
    dm_rfi <= idx;
    dm_pwr <= pwr;
    idx = idx + 64'd1;
    @(posedge clk);
   end
  end
  dm_val <= 1'b0;
 endtask

 initial begin
  logic [63:0] rf_idx;
  logic [3:0] g_val;
  logic g_good;
  logic [7:0] b_t[0:17];

  repeat (4) @(posedge clk);

  // =========================================================================
  // 1) PQ-7: rf_dropout_mask holds reference across a 500-group (100 us) scratch
  // =========================================================================
  dm_rst = 0;
  rf_idx = 64'd8; // aligned to 8-sample group boundary
  // Prime with 40 clean groups at power = 40000
  dm_feed_groups(40, 18'd40000, rf_idx);
  // Now inject a long 600-group (4800 RF samples = 120 us, ~2 scanlines!) dropout at power = 1000
  // Without PQ-7 freeze, typical would decay from 40000 -> ~3800, making shoulder/seed stop firing!
  dm_feed_groups(600, 18'd1000, rf_idx);
  // Feed 30 clean groups so store_group (rf_index/8 - 18) flushes the tail of the dropout into masks[]
  dm_feed_groups(30, 18'd40000, rf_idx);
  // Query a sample near the VERY END of the 600-group scratch (group 40 + 580 = 620 -> rf_idx = 8 + 620*8)
  dm_pxi <= 64'd8 + 64'd620 * 64'd8;
  repeat (3) @(posedge clk);
  #1;
  if (dm_mask !== 1'b1)
   $fatal(1, "PQ-7 failed: rf_dropout_mask lost sensitivity at tail of 120us scratch (mask=0)!");
  // 1b) Shallow RF fade (15% of typical = 6000) MUST trigger under 6/32 (18.75%) seed; 25% (10000) MUST NOT!
  dm_feed_groups(100, 18'd40000, rf_idx);
  begin
   automatic logic [63:0] shallow_g = rf_idx >> 3;
   dm_feed_groups(4, 18'd6000, rf_idx); // 15% power shallow fade (NOTLD-like)
   dm_feed_groups(40, 18'd40000, rf_idx);
   dm_pxi <= (shallow_g + 64'd2) * 64'd8;
   repeat (3) @(posedge clk);
   #1;
   if (dm_mask !== 1'b1)
    $fatal(1, "RF seed 6/32 failed: 15%% shallow fade was not flagged!");
   shallow_g = rf_idx >> 3;
   dm_feed_groups(4, 18'd10000, rf_idx); // 25% power (clean dark/chroma dip)
   dm_feed_groups(40, 18'd40000, rf_idx);
   dm_pxi <= (shallow_g + 64'd2) * 64'd8;
   repeat (3) @(posedge clk);
   #1;
   if (dm_mask !== 1'b0)
    $fatal(1, "RF seed 6/32 false positive: 25%% clean dip was flagged!");
  end
  $display("PASS PQ-7: rf_dropout_mask preserved sensitivity through 120us scratch tail + 6/32 shallow fade check");

  // =========================================================================
  // 2) PQ-8: tbc_pixel_repair unbiased rounding + horizontal 4*fsc fallback
  // =========================================================================
  // 2a) Unbiased rounding: above = +1, below = +2 -> (1+2+1)>>1 = +2 (was +1)
  rep_c = {1'b1, 24'sd9999}; rep_cm = 1'b1;
  rep_a = {1'b1, 24'sd1};    rep_ap = 1'b1;
  rep_b = {1'b1, 24'sd2};    rep_bp = 1'b1;
  rep_l = {1'b1, 24'sd777};  rep_lp = 1'b1;
  #1;
  if (rep_out !== {1'b1, 24'sd2})
   $fatal(1, "PQ-8 unbiased rounding mismatch: got %0d exp 2", $signed(rep_out[23:0]));
  // 2b) Multi-line scratch: both vertical donors bad -> uses horizontal left donor!
  rep_ap = 1'b0; rep_bp = 1'b0; rep_lp = 1'b1;
  #1;
  if (rep_out !== {1'b1, 24'sd777})
   $fatal(1, "PQ-8 horizontal fallback mismatch: got %0d exp 777", $signed(rep_out[23:0]));
  // 2c) No donors at all -> retains centre
  rep_lp = 1'b0;
  #1;
  if (rep_out !== rep_c)
   $fatal(1, "PQ-8 no-donor fallback mismatch");
  $display("PASS PQ-8: tbc_pixel_repair unbiased rounding & horizontal multi-line fallback");

  // =========================================================================
  // 3) PQ-9: comb3d_scene_gate smooth 9-level ramp + comb3d_scene_blend scaling
  // =========================================================================
  sg_rst = 0; sb_rst = 0;
  @(posedge clk);
  sg_run_field(24'd3500, g_val, g_good);
  if (g_val !== 4'd8 || !g_good) $fatal(1, "PQ-9 diff=3500 got gain=%0d good=%b exp 8,1", g_val, g_good);
  sg_run_field(24'd5120, g_val, g_good);
  if (g_val !== 4'd4 || !g_good) $fatal(1, "PQ-9 diff=5120 got gain=%0d good=%b exp 4,1", g_val, g_good);
  sg_run_field(24'd5632, g_val, g_good);
  if (g_val !== 4'd2 || !g_good) $fatal(1, "PQ-9 diff=5632 got gain=%0d good=%b exp 2,1", g_val, g_good);
  sg_run_field(24'd6500, g_val, g_good);
  if (g_val !== 4'd0 || g_good)  $fatal(1, "PQ-9 diff=6500 got gain=%0d good=%b exp 0,0", g_val, g_good);

  // Verify comb3d_scene_blend scales alpha, luma_delta & chroma_delta smoothly at gain=4 (50%)
  // decision layout: [84:80]=luma_delta(+8), [79:74]=chroma_delta(+4), [73:50]=original(10000),
  //                  [49:31]=fallback(0), [30:12]=temporal(400), [11:1]=alpha(1024), [0]=good(1)
  sb_dec <= {5'sd8, 6'sd4, 24'sd10000, 19'sd0, 19'sd400, 11'd1024, 1'b1};
  sb_pg  <= 1'b1;
  sb_gain <= 4'd4;
  sb_iv <= 1'b1;
  @(posedge clk);
  sb_iv <= 1'b0;
  while (!sb_ov) @(posedge clk);
  #1;
  // alpha_eff = 512 -> result = 200 -> base_c = 200<<3 = 1600
  // chroma_delta_eff = 2 -> out_c = 1600 + (2<<9) = 2624
  // luma_delta_eff = 4 (Q2) -> out_y = 10000 - 1600 + (4<<10) = 10000 - 1600 + 4096 = 12496
  if (sb_c !== 25'sd2624 || sb_y !== 26'sd12496)
   $fatal(1, "PQ-9 scene_blend 50%% mismatch: got c=%0d y=%0d exp 2624, 12496", sb_c, sb_y);
  $display("PASS PQ-9: comb3d_scene_gate 9-level ramp + comb3d_scene_blend smooth scaling");

  // =========================================================================
  // 4) PQ-11: bwdif_component unbiased center/mean rounding
  // =========================================================================
  bw_rst = 0;
  @(posedge clk);
  // Set t[0]=t[1]=t[2]=t[3]=101, temporal center pair t[10]=100, t[15]=101 (odd sum -> 100.5 -> 101!)
  // Same-parity neighbors t[4..7]=101, opposite-parity t[8..17]=101 except t[10]=100
  for (int i = 0; i < 18; i++) b_t[i] = 8'd101;
  b_t[10] = 8'd100; // center_sum = 201 -> unbiased center = (201+1)>>1 = 101 (old floor = 100!)
  // zero_diff = 1 -> temporal_limit = 0, so lo=hi=d=center! With old floor d=100, pixel clamped to 100;
  // with PQ-11 unbiased d=101, pixel cleanly outputs 101!
  for (int i = 0; i < 18; i++) bw_taps[8*i +: 8] = b_t[i];
  bw_mode <= 2'd0;
  bw_iv <= 1'b1;
  @(posedge clk);
  bw_iv <= 1'b0;
  while (!bw_ov) @(posedge clk);
  #1;
  if (bw_px !== 8'd101)
   $fatal(1, "PQ-11 bwdif unbiased center mismatch: got %0d exp 101", bw_px);
  $display("PASS PQ-11: bwdif_component unbiased intermediate rounding (100.5 -> 101)");

  $display("PASS: all Pack 3 PQ checks passed");
  $finish;
 end
endmodule
