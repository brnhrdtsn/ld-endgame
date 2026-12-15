`timescale 1ns/1ps
// Self-checking PQ Pack 9 (#1 v3) testbench:
//   1) rf_dropout_mask: 2-segment OTF freq-norm bright-edge immunity, pixel_shallow (<59.4%), deep dropout
//   2) comb3d_board_line: shallow-fade Bayesian click rescue (>4 IRE) & 50% snow blend (1.5..4 IRE)
//   3) comb3d_board_line: 1-sided film-cadence shallow click rescue (moving film w2==0)
//   4) comb3d_board_line: >=85 IRE highlight guard immunity (bright speculars never crushed)
module tb_pq_pack9;
 logic clk = 1'b0, fast_clk = 1'b0;
 always begin
  #2.083 fast_clk = ~fast_clk;
  #2.083 fast_clk = ~fast_clk;
  #2.084 fast_clk = ~fast_clk; clk = ~clk;
 end
 logic core_rst = 1'b1;

 // 1) rf_dropout_mask
 logic dm_valid = 1'b0;
 logic [63:0] dm_rf_idx = 64'd0, dm_px_idx = 64'd0;
 logic [17:0] dm_pwr = 18'd0;
 logic signed [23:0] dm_rf_samp = 24'sd0;
 wire dm_mask, dm_shallow;

 rf_dropout_mask dut_dm (
  .clk, .reset(core_rst), .valid(dm_valid),
  .rf_index(dm_rf_idx), .pixel_index(dm_px_idx),
  .power_sample(dm_pwr), .rf_sample(dm_rf_samp),
  .pixel_mask(dm_mask), .pixel_shallow(dm_shallow)
 );

 // 2) comb3d_board_line
 logic ln_start = 1'b0;
 wire ln_ready, ln_cache_read, ln_ovalid, ln_ogood, ln_done, ln_fault, ln_scene_reg;
 wire [9:0] ln_cache_x, ln_opixel;
 wire signed [25:0] ln_oy;
 wire signed [24:0] ln_oc;
 wire [84:0] ln_odec;
 wire [23:0] ln_odp, ln_odn;
 wire [31:0] ln_elapsed;
 logic [19:0] ln_row_data[0:16];
 logic [19:0] ln_cached_c2[0:6];
 logic [16:0] ln_row_valid, ln_row_phase_good;
 logic signed [15:0] ln_row_phase[0:16];
 logic signed [5:0] ln_orig_res = 6'sd0;
 logic ln_orig_rep = 1'b0, ln_orig_shallow = 1'b0;

 comb3d_board_line dut_line (
  .fast_clk,
  .clk, .reset(core_rst), .start(ln_start), .ready(ln_ready),
  .row_data(ln_row_data), .cached_c2(ln_cached_c2),
  .row_valid(ln_row_valid), .row_phase_good(ln_row_phase_good), .row_phase(ln_row_phase),
  .original_residual(ln_orig_res), .original_repaired(ln_orig_rep), .original_shallow(ln_orig_shallow),
  .scene_pair_good(1'b1),
  .cache_read(ln_cache_read), .cache_x(ln_cache_x),
  .out_valid(ln_ovalid), .out_ready(1'b1), .out_y(ln_oy), .out_c(ln_oc),
  .out_good(ln_ogood), .out_pixel(ln_opixel), .done(ln_done), .fault(ln_fault),
  .out_decision(ln_odec), .out_difference_previous(ln_odp), .out_difference_next(ln_odn),
  .out_scene_region(ln_scene_reg), .elapsed_clocks(ln_elapsed)
 );

 logic signed [18:0] mem_cur[0:909], mem_prev[0:909], mem_next[0:909];
 logic signed [18:0] mem_c2_cur[0:909], mem_c2_p[0:909], mem_c2_n[0:909];
 logic mem_sh[0:909];
 logic [9:0] rd_x_q = 10'd0;

 always_ff @(posedge clk) begin
  if (ln_cache_read) rd_x_q <= ln_cache_x;
 end

 always_comb begin
  for (int r = 0; r < 17; r++) begin
   ln_row_data[r] = {1'b1, mem_cur[rd_x_q]};
   ln_row_valid[r] = 1'b1;
   ln_row_phase_good[r] = 1'b1;
   ln_row_phase[r] = 16'sd0;
  end
  ln_row_phase[1] = 16'sh8000;
  ln_row_phase[3] = 16'sh8000;
  ln_row_data[12] = {1'b1, mem_prev[rd_x_q]};
  ln_row_data[15] = {1'b1, mem_next[rd_x_q]};
  ln_row_phase[12] = 16'sh8000;
  ln_row_phase[15] = 16'sh8000;
  for (int s = 0; s < 7; s++) ln_cached_c2[s] = {1'b1, mem_c2_cur[rd_x_q]};
  ln_cached_c2[5] = {1'b1, mem_c2_p[rd_x_q]};
  ln_cached_c2[6] = {1'b1, mem_c2_n[rd_x_q]};
  ln_orig_res = 6'sd0;
  ln_orig_rep = 1'b0;
  ln_orig_shallow = mem_sh[rd_x_q];
 end

 int i;
 logic mask_bright, shal_bright, mask_fade, shal_fade, mask_deep, shal_deep;
 logic signed [25:0] rescued_y_x300, snow_y_x350, onesided_y_x400, hi_y_x450;
 int rescued_seen, snow_seen, onesided_seen, hi_seen;

 initial begin
  repeat (8) @(posedge clk);
  core_rst = 1'b0;
  repeat (8) @(posedge clk);

  // ---- TEST 1: rf_dropout_mask 2-seg OTF bright-edge immunity + pixel_shallow ----
  for (i = 0; i < 640; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd10000; dm_rf_samp <= 24'sd0;
  end
  // Bright white 100 IRE at power=5000 (MUST NOT flag shallow!)
  for (i = 640; i < 688; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd5000; dm_rf_samp <= 24'sd409600;
  end
  for (i = 688; i < 800; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd10000; dm_rf_samp <= 24'sd0;
  end
  // 0 IRE shallow fade at power=5000 (MUST flag pixel_shallow=1, mask=0!)
  for (i = 800; i < 848; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd5000; dm_rf_samp <= 24'sd0;
  end
  for (i = 848; i < 960; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd10000; dm_rf_samp <= 24'sd0;
  end
  // Deep dropout at power=1000 (MUST flag pixel_mask=1, shallow=0!)
  for (i = 960; i < 1008; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd1000; dm_rf_samp <= 24'sd0;
  end
  for (i = 1008; i < 1248; i++) begin
   @(posedge clk);
   dm_valid <= 1'b1; dm_rf_idx <= 64'(i); dm_pwr <= 18'd10000; dm_rf_samp <= 24'sd0;
  end
  @(posedge clk); dm_valid <= 1'b0;

  dm_px_idx <= 64'd660; repeat (2) @(posedge clk);
  mask_bright = dm_mask; shal_bright = dm_shallow;
  dm_px_idx <= 64'd820; repeat (2) @(posedge clk);
  mask_fade = dm_mask; shal_fade = dm_shallow;
  dm_px_idx <= 64'd980; repeat (2) @(posedge clk);
  mask_deep = dm_mask; shal_deep = dm_shallow;
  if (mask_bright !== 1'b0 || shal_bright !== 1'b0) begin
   $display("FAIL OTF bright-edge immunity: mask=%b shal=%b", mask_bright, shal_bright); $fatal(1);
  end
  if (mask_fade !== 1'b0 || shal_fade !== 1'b1) begin
   $display("FAIL shallow-fade detect: mask=%b shal=%b", mask_fade, shal_fade); $fatal(1);
  end
  if (mask_deep !== 1'b1 || shal_deep !== 1'b0) begin
   $display("FAIL deep dropout detect: mask=%b shal=%b", mask_deep, shal_deep); $fatal(1);
  end
  $display("  [OK] Test 1: rf_dropout_mask 2-seg OTF bright-edge=0/0, shallow=0/1, deep=1/0");

  // ---- TEST 2: shallow-fade click rescue (>4 IRE) + 50% snow blend (1.5..4 IRE) ----
  for (i = 0; i < 910; i++) begin
   mem_cur[i]    = (i == 300) ? 19'sd8320 : (i == 350) ? 19'sd5504 : 19'sd5120;
   mem_prev[i]   = 19'sd5120;
   mem_next[i]   = 19'sd5120;
   mem_c2_cur[i] = 19'sd0;
   mem_c2_p[i]   = 19'sd0;
   mem_c2_n[i]   = 19'sd0;
   mem_sh[i]     = (i == 300) || (i == 350);
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  rescued_seen = 0; rescued_y_x300 = 26'sd0;
  snow_seen = 0; snow_y_x350 = 26'sd0;
  while (!ln_done) begin
   @(posedge clk);
   if (ln_ovalid && ln_opixel == 10'd300) begin rescued_seen = 1; rescued_y_x300 = ln_oy; end
   if (ln_ovalid && ln_opixel == 10'd350) begin snow_seen = 1; snow_y_x350 = ln_oy; end
  end
  if (ln_fault || !rescued_seen || rescued_y_x300 < 26'sd150000 || rescued_y_x300 > 26'sd178000) begin
   $display("FAIL shallow click rescue x=300: seen=%0d out_y=%0d", rescued_seen, rescued_y_x300); $fatal(1);
  end
  if (!snow_seen || snow_y_x350 < 26'sd167000 || snow_y_x350 > 26'sd173000) begin
   $display("FAIL shallow 50%% snow blend x=350: seen=%0d out_y=%0d", snow_seen, snow_y_x350); $fatal(1);
  end
  $display("  [OK] Test 2: shallow click x=300 out_y=%0d (~40 IRE) & 50%% snow blend x=350 out_y=%0d (~41.5 IRE)", rescued_y_x300, snow_y_x350);

  // ---- TEST 3: 1-sided film-cadence shallow click rescue (moving film: prev=40 IRE, next=80 IRE) ----
  for (i = 0; i < 910; i++) begin
   mem_cur[i]    = (i == 400) ? 19'sd8320 : 19'sd5120;
   mem_prev[i]   = 19'sd5120;
   mem_next[i]   = 19'sd10240;
   mem_c2_cur[i] = 19'sd0;
   mem_c2_p[i]   = 19'sd0;
   mem_c2_n[i]   = 19'sd0;
   mem_sh[i]     = (i == 400);
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  onesided_seen = 0; onesided_y_x400 = 26'sd0;
  while (!ln_done) begin
   @(posedge clk);
   if (ln_ovalid && ln_opixel == 10'd400) begin onesided_seen = 1; onesided_y_x400 = ln_oy; end
  end
  if (ln_fault || !onesided_seen || onesided_y_x400 < 26'sd150000 || onesided_y_x400 > 26'sd178000) begin
   $display("FAIL 1-sided film shallow click x=400: seen=%0d out_y=%0d", onesided_seen, onesided_y_x400); $fatal(1);
  end
  $display("  [OK] Test 3: 1-sided film-cadence shallow click rescue x=400 out_y=%0d (~40 IRE)", onesided_y_x400);

  // ---- TEST 4: >=85 IRE highlight guard immunity (donor=90 IRE, cur=100 IRE shallow -> preserved!) ----
  for (i = 0; i < 910; i++) begin
   mem_cur[i]    = (i == 450) ? 19'sd12800 : 19'sd11520; // 100 IRE vs 90 IRE
   mem_prev[i]   = 19'sd11520; // 90 IRE (>= 85 IRE highlight guard!)
   mem_next[i]   = 19'sd11520;
   mem_c2_cur[i] = 19'sd0;
   mem_c2_p[i]   = 19'sd0;
   mem_c2_n[i]   = 19'sd0;
   mem_sh[i]     = (i == 450);
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  hi_seen = 0; hi_y_x450 = 26'sd0;
  while (!ln_done) begin
   @(posedge clk);
   if (ln_ovalid && ln_opixel == 10'd450) begin hi_seen = 1; hi_y_x450 = ln_oy; end
  end
  // Must NOT be replaced by 90 IRE donor (368640); raw 3D keeps 1-px 100 IRE glint at >=95 IRE (389120)
  if (ln_fault || !hi_seen || hi_y_x450 < 26'sd385000) begin
   $display("FAIL >=85 IRE highlight guard x=450: seen=%0d out_y=%0d (expected >=385000, not 368640)", hi_seen, hi_y_x450); $fatal(1);
  end
  $display("  [OK] Test 4: >=85 IRE highlight guard preserved x=450 out_y=%0d (~100 IRE)", hi_y_x450);

  $display("PASS ALL PQ PACK 9 CHECKS");
  $finish;
 end
endmodule
