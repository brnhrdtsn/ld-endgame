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
 wire signed [6:0] ln_ohd;
 wire signed [4:0] ln_oynr = ln_odec[84:80];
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
  .out_scene_region(ln_scene_reg), .out_hd_delta(ln_ohd),
  .elapsed_clocks(ln_elapsed)
 );

 logic signed [18:0] mem_cur[0:909], mem_up[0:909], mem_dn[0:909], mem_prev[0:909], mem_next[0:909];
 logic signed [18:0] mem_pu[0:909], mem_pd[0:909], mem_nu[0:909], mem_nd[0:909];
 logic signed [18:0] mem_c2_cur[0:909], mem_c2_p[0:909], mem_c2_n[0:909];
 logic mem_sh[0:909];
 logic opp_tracks_pn = 1'b0;
 logic full_vlp_rows = 1'b0;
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
  ln_row_data[1] = {1'b1, mem_up[rd_x_q]};
  ln_row_data[3] = {1'b1, mem_dn[rd_x_q]};
  ln_row_phase[1] = 16'sh8000;
  ln_row_phase[3] = 16'sh8000;
  ln_row_data[12] = {1'b1, mem_prev[rd_x_q]};
  ln_row_data[15] = {1'b1, mem_next[rd_x_q]};
  ln_row_phase[12] = 16'sh8000;
  ln_row_phase[15] = 16'sh8000;
  if (opp_tracks_pn) begin
   ln_row_data[5]  = {1'b1, mem_prev[rd_x_q]};
   ln_row_data[6]  = {1'b1, mem_prev[rd_x_q]};
   ln_row_data[7]  = {1'b1, mem_prev[rd_x_q]};
   ln_row_data[8]  = {1'b1, mem_next[rd_x_q]};
   ln_row_data[9]  = {1'b1, mem_next[rd_x_q]};
   ln_row_data[10] = {1'b1, mem_next[rd_x_q]};
   ln_row_phase[5]  = 16'sh8000;
   ln_row_phase[6]  = 16'sh8000;
   ln_row_phase[7]  = 16'sh8000;
   ln_row_phase[8]  = 16'sh8000;
   ln_row_phase[9]  = 16'sh8000;
   ln_row_phase[10] = 16'sh8000;
   ln_row_data[11] = {1'b1, mem_up[rd_x_q]};
   ln_row_data[13] = {1'b1, mem_prev[rd_x_q]};
   ln_row_data[14] = {1'b1, mem_next[rd_x_q]};
   ln_row_data[16] = {1'b1, mem_next[rd_x_q]};
   ln_cached_c2[1] = {1'b1, mem_c2_p[rd_x_q]};
   ln_cached_c2[2] = {1'b1, mem_c2_p[rd_x_q]};
   ln_cached_c2[3] = {1'b1, mem_c2_p[rd_x_q]};
   ln_cached_c2[4] = {1'b1, mem_c2_n[rd_x_q]};
  end
  if (full_vlp_rows) begin
   ln_row_data[11] = {1'b1, mem_pu[rd_x_q]};
   ln_row_data[13] = {1'b1, mem_pd[rd_x_q]};
   ln_row_data[14] = {1'b1, mem_nu[rd_x_q]};
   ln_row_data[16] = {1'b1, mem_nd[rd_x_q]};
  end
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
   mem_up[i]     = 19'sd5120;
   mem_dn[i]     = 19'sd5120;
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
   mem_up[i]     = 19'sd5120;
   mem_dn[i]     = 19'sd5120;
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
   mem_up[i]     = 19'sd11520;
   mem_dn[i]     = 19'sd11520;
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

  // ---- TEST 5: Moving black-to-sky silhouette edge on non-repeat field (t-2 != t != t+2) ----
  // Reproduces The Rock opening credits defect: flat sky precedes a moving 5..10 px silhouette
  // edge where OTF pre-emphasis triggers original_shallow=1. Must NOT paint black/white needles!
  //   Case 5A (leading edge, black moving right): t-2 black x>=300, t black x>=305, t+2 black x>=310
  //     At x=300..304: t-2=7.5 IRE, t=55 IRE, t+2=55 IRE -> must stay ~55 IRE (not crushed to 7.5!)
  //   Case 5B (trailing edge, black moving right): t-2 black x<500, t black x<505, t+2 black x<510
  //     At x=505..509: t-2=55 IRE, t=55 IRE, t+2=7.5 IRE -> must stay ~55 IRE (not crushed to 7.5!)
  //     At x=500..504: t-2=55 IRE, t=7.5 IRE, t+2=7.5 IRE -> must stay ~7.5 IRE (no white needle!)
  //   Case 5C (mid-ramp pixel): t-2=7.5 IRE, t=30 IRE (edge ramp), t+2=55 IRE -> must stay ~30 IRE!
  //   Case 5D (10-px fast pan): t-2 black x>=640, t black x>=650, t+2 black x>=660 -> clean edge!
  for (i = 0; i < 910; i++) begin
   automatic logic is_blk_p = (i >= 300 && i < 500) || (i >= 640 && i < 740);
   automatic logic is_blk_c = (i >= 305 && i < 505) || (i >= 650 && i < 750);
   automatic logic is_blk_n = (i >= 310 && i < 510) || (i >= 660 && i < 760);
   mem_prev[i]   = is_blk_p ? 19'sd960 : 19'sd7040;
   mem_cur[i]    = (i == 305 || i == 650) ? 19'sd3840 : (is_blk_c ? 19'sd960 : 19'sd7040);
   mem_up[i]     = mem_cur[i];
   mem_dn[i]     = mem_cur[i];
   mem_next[i]   = is_blk_n ? 19'sd960 : 19'sd7040;
   mem_c2_cur[i] = 19'sd0;
   mem_c2_p[i]   = 19'sd0;
   mem_c2_n[i]   = 19'sd0;
   mem_sh[i]     = (i >= 299 && i <= 311) || (i >= 499 && i <= 511) || (i >= 639 && i <= 662);
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  begin
   automatic int bad_5a = 0, bad_5b = 0, bad_5w = 0, bad_5c = 0, bad_5d = 0;
   automatic logic signed [25:0] y_302 = 26'sd0, y_507 = 26'sd0, y_502 = 26'sd0, y_305 = 26'sd0, y_650 = 26'sd0;
   while (!ln_done) begin
    @(posedge clk);
    if (ln_ovalid) begin
     // 55 IRE = 225280 in Q12; 7.5 IRE = 30720; 30 IRE = 122880
     if (ln_opixel >= 10'd300 && ln_opixel <= 10'd304) begin
      if (ln_opixel == 10'd302) y_302 = ln_oy;
      if (ln_oy < 26'sd190000) bad_5a++;
     end
     if (ln_opixel == 10'd305) begin
      y_305 = ln_oy;
      if (ln_oy < 26'sd100000 || ln_oy > 26'sd150000) bad_5c++;
     end
     if (ln_opixel >= 10'd500 && ln_opixel <= 10'd504) begin
      if (ln_opixel == 10'd502) y_502 = ln_oy;
      if (ln_oy > 26'sd60000) bad_5w++;
     end
     if (ln_opixel >= 10'd505 && ln_opixel <= 10'd509) begin
      if (ln_opixel == 10'd507) y_507 = ln_oy;
      if (ln_oy < 26'sd190000) bad_5b++;
     end
     if (ln_opixel >= 10'd640 && ln_opixel <= 10'd649 && ln_oy < 26'sd190000) bad_5d++;
     if (ln_opixel == 10'd650) begin
      y_650 = ln_oy;
      if (ln_oy < 26'sd100000 || ln_oy > 26'sd150000) bad_5d++;
     end
     if (ln_opixel >= 10'd651 && ln_opixel <= 10'd659 && ln_oy > 26'sd60000) bad_5d++;
    end
   end
   if (ln_fault || bad_5a != 0 || bad_5b != 0 || bad_5w != 0 || bad_5c != 0 || bad_5d != 0) begin
    $display("FAIL Test 5 moving-edge needle guard: bad_5a=%0d(y302=%0d) bad_5b=%0d(y507=%0d) bad_5w=%0d(y502=%0d) bad_5c=%0d(y305=%0d) bad_5d=%0d(y650=%0d)",
             bad_5a, y_302, bad_5b, y_507, bad_5w, y_502, bad_5c, y_305, bad_5d, y_650);
    $fatal(1);
   end
   $display("  [OK] Test 5: moving silhouette edges clean (y302=%0d y507=%0d y502=%0d y305=%0d y650=%0d, 0 needles)",
            y_302, y_507, y_502, y_305, y_650);
  end

  // ---- TEST 6: Fast-scene bright object between dark t-2 & t+2 (w2=4!) + occluded spotlight ----
  // Reproduces fast whip-pan past vertical black bars (prev=black, cur=bright wall, next=black -> w2=4!)
  // AND running-leg occlusion (prev=75 IRE, cur=65 IRE, next=black after 100px of matching next=black).
  // Because same-field y-1 & y+1 match cur (not a 1-line RF impulse), sh_click MUST stay 0!
  for (i = 0; i < 910; i++) begin
   if (i >= 400 && i <= 425) begin
    // Fast-pan bright wall (35 IRE) flanked by black in t-2 & t+2 (w2==4!)
    // Include Case 6D: +5 IRE FM noise pixel at x=415 and -5 IRE noise pixel at x=418
    // (previously triggered 1-px black specks when fixed 4 IRE vertical gate fired!)
    mem_prev[i] = 19'sd640;   // 5 IRE black
    mem_cur[i]  = (i == 415) ? 19'sd5120 : (i == 418) ? 19'sd3840 : 19'sd4480;
    mem_up[i]   = 19'sd4480;
    mem_dn[i]   = 19'sd4480;
    mem_next[i] = 19'sd640;   // 5 IRE black
   end else if (i >= 600 && i <= 620) begin
    // Occluded spotlight (cur=65 IRE, y-1=58 IRE, y+1=70 IRE; prev=75 IRE, next=5 IRE)
    mem_prev[i] = 19'sd9600;
    mem_cur[i]  = 19'sd8320;
    mem_up[i]   = 19'sd7424;
    mem_dn[i]   = 19'sd8960;
    mem_next[i] = 19'sd640;
   end else if (i >= 500 && i < 600) begin
    // 100-px dark foreground matching next=5 IRE while prev=35 IRE (locks 1-sided EMA onto next!)
    mem_prev[i] = 19'sd4480;
    mem_cur[i]  = 19'sd640;
    mem_up[i]   = 19'sd640;
    mem_dn[i]   = 19'sd640;
    mem_next[i] = 19'sd640;
   end else if (i >= 700 && i <= 725) begin
    // Case 6C: Fast-moving dark silhouette (5 IRE) crossing bright sky (70 IRE in t-2 & t+2 -> w2==4!)
    // Must stay ~5 IRE (0 white dashes!)
    mem_prev[i] = 19'sd8960;
    mem_cur[i]  = 19'sd640;
    mem_up[i]   = 19'sd640;
    mem_dn[i]   = 19'sd640;
    mem_next[i] = 19'sd8960;
   end else begin
    mem_prev[i] = 19'sd640;
    mem_cur[i]  = 19'sd640;
    mem_up[i]   = 19'sd640;
    mem_dn[i]   = 19'sd640;
    mem_next[i] = 19'sd640;
   end
   mem_c2_cur[i] = 19'sd0;
   mem_c2_p[i]   = 19'sd0;
   mem_c2_n[i]   = 19'sd0;
   mem_sh[i]     = (i >= 405 && i <= 420) || (i >= 604 && i <= 616) || (i >= 705 && i <= 720);
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  begin
   automatic int bad_6a = 0, bad_6b = 0, bad_6c = 0;
   automatic logic signed [25:0] y_412 = 26'sd0, y_610 = 26'sd0, y_712 = 26'sd0;
   while (!ln_done) begin
    @(posedge clk);
    if (ln_ovalid) begin
     // 35 IRE = 143360 in Q12; 65 IRE = 266240; 5 IRE = 20480
     if (ln_opixel >= 10'd405 && ln_opixel <= 10'd420) begin
      if (ln_opixel == 10'd412) y_412 = ln_oy;
      if (ln_oy < 26'sd120000) bad_6a++;
     end
     if (ln_opixel >= 10'd604 && ln_opixel <= 10'd616) begin
      if (ln_opixel == 10'd610) y_610 = ln_oy;
      if (ln_oy < 26'sd220000) bad_6b++;
     end
     if (ln_opixel >= 10'd705 && ln_opixel <= 10'd720) begin
      if (ln_opixel == 10'd712) y_712 = ln_oy;
      if (ln_oy > 26'sd45000) bad_6c++;
     end
    end
   end
   if (ln_fault || bad_6a != 0 || bad_6b != 0 || bad_6c != 0) begin
    $display("FAIL Test 6 fast-scene guard: bad_6a=%0d(y412=%0d) bad_6b=%0d(y610=%0d) bad_6c=%0d(y712=%0d)",
             bad_6a, y_412, bad_6b, y_610, bad_6c, y_712);
    $fatal(1);
   end
   $display("  [OK] Test 6: fast-pan bright wall (y412=%0d), occluded spot (y610=%0d) & dark-on-bright (y712=%0d) 100%% preserved (0 black/white dashes)",
            y_412, y_610, y_712);
  end

  // ---- TEST 7: V7_C3 asymmetric temporal Y-NR on 1-sided moving horizontal edge ----
  //   Case 7A (x=240..360): 1-sided moving edge (t+2 shifted -20 IRE -> symmetric 3D & 5-field Y-NR off)
  //     with anti-correlated ~2.4 MHz (period-6) +/-2 IRE crosstalk wave between t and t-2.
  //     Asymmetric Y-NR MUST cancel >40% of the wave via out_hd_delta while keeping out_ynr_delta==0.
  //   Case 7B (x=500..600): Scene cut (t-2=+50 IRE, t=30 IRE + wave, t+2=10 IRE).
  //     Asymmetric Y-NR MUST stay 0 (out_hd_delta==0, zero ghosting across cuts).
  //   Case 7C (x=680..760): Static scene (t-2 == t == t+2 = 30 IRE).
  //     Asymmetric Y-NR MUST stay 0 (out_hd_delta==0, symmetric 3D/Y-NR untouched).
  opp_tracks_pn = 1'b1;
  for (i = 0; i < 910; i++) begin
   // Smooth ~2.4 MHz (period-6) +/-2.0 IRE sine-like crosstalk wave (Q7)
   automatic int p6 = i % 6;
   automatic int wv = (p6 == 1 || p6 == 2) ? 256 : (p6 == 4 || p6 == 5) ? -256 : 0;
   // Realistic 10 IRE NTSC blue-wall subcarrier (4fsc: +1, 0, -1, 0; inverted on up/dn/t-2/t+2)
   automatic int ch = ((i % 4) == 0) ? 1280 : ((i % 4) == 2) ? -1280 : 0;
   if (i >= 200 && i <= 400) begin
    mem_cur[i]    = 19'(3840 + wv + ch); // 30 IRE wall + wave + chroma
    mem_up[i]     = 19'(2560 - ch);      // 20 IRE horizontal pipe immediately above
    mem_dn[i]     = 19'(3840 + wv - ch); // 30 IRE wall below (2D 1-sided dn wins -> used1s=0)
    mem_prev[i]   = 19'(3904 - wv - ch); // anti-correlated t-2 wave (+0.5 IRE drift), matching chroma
    mem_next[i]   = 19'(1280 - ch);      // 10 IRE moved object in t+2 (symmetric 3D/Y-NR off)
    mem_c2_cur[i] = 19'(ch);
    mem_c2_p[i]   = 19'(-ch);
    mem_c2_n[i]   = 19'(-ch);
   end else if (i >= 460 && i <= 640) begin
    mem_cur[i]    = 19'(3840 + ch);      // 30 IRE flat scene cut
    mem_up[i]     = 19'(3840 - ch);
    mem_dn[i]     = 19'(3840 - ch);
    mem_prev[i]   = 19'(6400 - ch);      // 50 IRE (+20 IRE cut)
    mem_next[i]   = 19'(1280 - ch);      // 10 IRE (-20 IRE cut)
    mem_c2_cur[i] = 19'(ch);
    mem_c2_p[i]   = 19'(-ch);
    mem_c2_n[i]   = 19'(-ch);
   end else begin
    mem_cur[i]    = 19'(3840 + ch);      // 30 IRE static + chroma
    mem_up[i]     = 19'(3840 - ch);
    mem_dn[i]     = 19'(3840 - ch);
    mem_prev[i]   = 19'(3840 - ch);
    mem_next[i]   = 19'(3840 - ch);
    mem_c2_cur[i] = 19'(ch);
    mem_c2_p[i]   = 19'(-ch);
    mem_c2_n[i]   = 19'(-ch);
   end
   mem_sh[i]     = 1'b0;
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  begin
   automatic longint raw_abs = 0, res_abs = 0;
   automatic int bad_7a_ynr = 0, bad_7b = 0, bad_7c = 0;
   while (!ln_done) begin
    @(posedge clk);
    if (ln_ovalid) begin
     // out_hd_delta is Q2 (1 LSB = 1/4 IRE = 32 Q7, <<<10 in Q12) subtracted from y2d in comb3d_scene_blend
     if (ln_opixel >= 10'd240 && ln_opixel <= 10'd360) begin
      automatic int p6 = int'(ln_opixel) % 6;
      automatic int wv = (p6 == 1 || p6 == 2) ? 256 : (p6 == 4 || p6 == 5) ? -256 : 0;
      automatic int corr = wv - (int'(ln_ohd) * 32);
      raw_abs += (wv < 0) ? -wv : wv;
      res_abs += (corr < 0) ? -corr : corr;
      if (ln_oynr != 5'sd0) bad_7a_ynr++;
     end
     if (ln_opixel >= 10'd500 && ln_opixel <= 10'd600) begin
      if (ln_ohd != 7'sd0) bad_7b++;
     end
     if (ln_opixel >= 10'd680 && ln_opixel <= 10'd760) begin
      if (ln_ohd != 7'sd0) bad_7c++;
     end
    end
   end
   if (ln_fault || (res_abs * 100) >= (raw_abs * 60) || bad_7a_ynr != 0 || bad_7b != 0 || bad_7c != 0) begin
    $display("FAIL Test 7 V7_C3 asym Y-NR: raw_abs=%0d res_abs=%0d bad_7a_ynr=%0d bad_7b=%0d bad_7c=%0d",
             raw_abs, res_abs, bad_7a_ynr, bad_7b, bad_7c);
    $fatal(1);
   end
   $display("  [OK] Test 7: V7_C3 asym Y-NR wave abs %0d -> %0d (-%0d%%), scene-cut=0, static=0",
            raw_abs, res_abs, (raw_abs - res_abs) * 100 / raw_abs);
  end
  opp_tracks_pn = 1'b0;

  // ---- TEST 8: Static diagonal chroma-beat (C2_BEAT) + 1-line color flash rejection + 4-way corner (S3) ----
  //   Case 8A (x=244..247): Narrow 3-px colored diagonal notch (Y=60 + 22 IRE chroma on 5 IRE black,
  //     shifted 1 px diagonally across y-1/y/y+1; t-2 == t+2 opposite phase) -> d_vlp > 4 IRE without
  //     C2_BEAT, MUST stay 3D-locked (alpha >= 700/1024)!
  //   Case 8B (x=420..460): Flat 1-line-tall +8 IRE 1-frame luma flash on saturated color (C=20 IRE)
  //     -> h_edge guard MUST reject C2_BEAT and keep alpha == 0 (1-line flash 100% preserved)!
  //   Case 8C (x=610..630): Static 4-way color corner (d_raw=0, ag=0, but +/-24 IRE 2D-comb c2 error so
  //     2D candidates outscore 3D) -> S3 MUST keep alpha >= 900/1024 (no SMPTE cyan-corner black speck)!
  //   Case 8D (x=724..726): High-chroma (1.35x) diagonal notch (d_raw=13.5 IRE, d_vlp=5.7 IRE) ->
  //     v8b C2_BEAT ceilings (15.0/7.5 IRE, >>3) MUST keep alpha >= 850/1024!
  full_vlp_rows = 1'b1;
  for (i = 0; i < 910; i++) begin
   automatic int cs = ((i % 4) == 0) ? 1 : ((i % 4) == 2) ? -1 : 0;
   automatic int ch22 = cs * 2816; // 22 IRE subcarrier (Q7)
   automatic int ch20 = cs * 2560; // 20 IRE subcarrier (Q7)
   mem_cur[i]  = 19'sd640; mem_up[i]   = 19'sd640; mem_dn[i]   = 19'sd640;
   mem_prev[i] = 19'sd640; mem_pu[i]   = 19'sd640; mem_pd[i]   = 19'sd640;
   mem_next[i] = 19'sd640; mem_nu[i]   = 19'sd640; mem_nd[i]   = 19'sd640;
   mem_c2_cur[i] = 19'sd0; mem_c2_p[i] = 19'sd0;   mem_c2_n[i] = 19'sd0;
   mem_sh[i] = 1'b0;
   if (i >= 220 && i <= 280) begin
    // Case 8A: Static diagonal V-notch chroma beat (2-px orange peak at x=244..245 between black
    // strokes, partial opposite-phase cancel on up): d_raw=10.0 IRE, d_vlp=4.25 IRE (>4.0 cutoff
    // without C2_BEAT -> alpha=0!), bp4=20 IRE -> C2_BEAT restores alpha >= 700/1024!
    automatic int c_cur = (i == 244 || i == 245) ? 2048 :
                          (i == 242 || i == 243 || i == 246 || i == 247) ? -512 : 0; // Q7 (+/-16/-4 IRE)
    automatic int c_up  = (i == 244) ? -1024 : 0; // partial opposite-phase cancel on y-1
    automatic int y_cur = (i >= 242 && i <= 247) ? 7680 : 640; // 60 IRE orange notch vs 5 IRE black
    mem_cur[i]  = 19'(y_cur + c_cur);
    mem_up[i]   = 19'(y_cur + c_up);
    mem_dn[i]   = 19'sd640;
    mem_prev[i] = 19'(y_cur - c_cur);
    mem_pu[i]   = 19'(y_cur - c_up);
    mem_pd[i]   = 19'sd640;
    mem_next[i] = mem_prev[i]; mem_nu[i] = mem_pu[i]; mem_nd[i] = mem_pd[i];
    mem_c2_cur[i] = (i >= 242 && i <= 247) ? 19'(1024)  : 19'sd0; // 8 IRE >= 4 IRE
    mem_c2_p[i]   = (i >= 242 && i <= 247) ? 19'(-1024) : 19'sd0;
    mem_c2_n[i]   = mem_c2_p[i];
   end else if (i >= 360 && i <= 500) begin
    // Case 8B: Flat 1-line-tall +8 IRE luma flash on saturated color (Y=30->38 IRE on cur only)
    mem_cur[i]  = 19'(3840 + 1024 + ch20);
    mem_up[i]   = 19'(3840 - ch20);
    mem_dn[i]   = 19'(3840 - ch20);
    mem_prev[i] = 19'(3840 - ch20);
    mem_pu[i]   = 19'(3840 + ch20);
    mem_pd[i]   = 19'(3840 + ch20);
    mem_next[i] = mem_prev[i]; mem_nu[i] = mem_pu[i]; mem_nd[i] = mem_pd[i];
    mem_c2_cur[i] = 19'(ch20);
    mem_c2_p[i]   = 19'(-ch20);
    mem_c2_n[i]   = 19'(-ch20);
   end else if (i >= 580 && i <= 660) begin
    // Case 8C: Static 4-way corner (t==t-2==t+2 in luma, opposite-phase chroma),
    // with +/-24 IRE 2D-comb c2 error so 2D candidates (k=0..3) beat k=6,7!
    mem_cur[i]  = 19'(3840 + ch20);
    mem_up[i]   = 19'(3840 - ch20);
    mem_dn[i]   = 19'(3840 - ch20);
    mem_prev[i] = 19'(3840 - ch20);
    mem_pu[i]   = 19'(3840 + ch20);
    mem_pd[i]   = 19'(3840 + ch20);
    mem_next[i] = mem_prev[i]; mem_nu[i] = mem_pu[i]; mem_nd[i] = mem_pd[i];
    if (i >= 605 && i <= 635) begin
     // Inject opposite-phase 2D-comb error (+/-24 IRE) into cached_c2[0] vs [5,6]
     mem_c2_cur[i] = 19'(ch20 + 3072);
     mem_c2_p[i]   = 19'(-ch20 - 3072);
     mem_c2_n[i]   = 19'(-ch20 - 3072);
    end else begin
     mem_c2_cur[i] = 19'(ch20);
     mem_c2_p[i]   = 19'(-ch20);
     mem_c2_n[i]   = 19'(-ch20);
    end
   end else if (i >= 700 && i <= 760) begin
    // Case 8D: High-chroma (1.35x live DE25) diagonal V-notch: d_raw=13.5 IRE, d_vlp=5.7 IRE ->
    // v8b C2_BEAT (d_raw<=15, d_vlp<=7.5, >>3) keeps alpha >= 850/1024!
    automatic int c_cur = (i == 724 || i == 725) ? 2765 :
                          (i == 722 || i == 723 || i == 726 || i == 727) ? -691 : 0;
    automatic int c_up  = (i == 724) ? -1382 : 0;
    automatic int y_cur = (i >= 722 && i <= 727) ? 7680 : 640;
    mem_cur[i]  = 19'(y_cur + c_cur);
    mem_up[i]   = 19'(y_cur + c_up);
    mem_dn[i]   = 19'sd640;
    mem_prev[i] = 19'(y_cur - c_cur);
    mem_pu[i]   = 19'(y_cur - c_up);
    mem_pd[i]   = 19'sd640;
    mem_next[i] = mem_prev[i]; mem_nu[i] = mem_pu[i]; mem_nd[i] = mem_pd[i];
    mem_c2_cur[i] = (i >= 722 && i <= 727) ? 19'(1280)  : 19'sd0;
    mem_c2_p[i]   = (i >= 722 && i <= 727) ? 19'(-1280) : 19'sd0;
    mem_c2_n[i]   = mem_c2_p[i];
   end
  end
  @(posedge clk); ln_start <= 1'b1;
  @(posedge clk); ln_start <= 1'b0;
  begin
   automatic int min_a_8a = 1024, max_a_8b = 0, min_a_8c = 1024, min_a_8d = 1024;
   while (!ln_done) begin
    @(posedge clk);
    if (ln_ovalid) begin
     automatic int a_now = int'(ln_odec[11:1]);
     if (ln_opixel >= 10'd244 && ln_opixel <= 10'd246 && a_now < min_a_8a) min_a_8a = a_now;
     if (ln_opixel >= 10'd420 && ln_opixel <= 10'd460 && a_now > max_a_8b) max_a_8b = a_now;
     if (ln_opixel >= 10'd610 && ln_opixel <= 10'd630 && a_now < min_a_8c) min_a_8c = a_now;
     if (ln_opixel >= 10'd724 && ln_opixel <= 10'd726 && a_now < min_a_8d) min_a_8d = a_now;
    end
   end
   if (ln_fault || min_a_8a < 850 || max_a_8b != 0 || min_a_8c < 900 || min_a_8d < 850) begin
    $display("FAIL Test 8 C2_BEAT+S3: min_a_8a=%0d(>=850) max_a_8b=%0d(==0) min_a_8c=%0d(>=900) min_a_8d=%0d(>=850)",
             min_a_8a, max_a_8b, min_a_8c, min_a_8d);
    $fatal(1);
   end
   $display("  [OK] Test 8: C2_BEAT notch min_a=%0d/1024 (hot 1.35x min_a=%0d/1024), 1L flash max_a=%0d/1024, S3 corner min_a=%0d/1024",
            min_a_8a, min_a_8d, max_a_8b, min_a_8c);
  end
  full_vlp_rows = 1'b0;

  $display("PASS ALL PQ PACK 9 CHECKS");
  $finish;
 end
endmodule
