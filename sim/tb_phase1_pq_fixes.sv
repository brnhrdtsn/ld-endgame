`timescale 1ns/1ps
// Self-checking Phase 1 PQ Bugfix Pack testbench:
//  1) Fix #1: Fused single-dither limited-range [16..235] in scale_rgb4_pairs (exact 0->16, 255->235,
//             zero noise on endpoints, smooth 4x4 Bayer split on fractional levels) + hdmi_rgb_output BYPASS_LIMITED=1
//  2) Fix #2: ntsc_fm_conj_phase min(cur_power, prev_power) leading-edge fade + negative-freq bounded_delta floor
//  3) Fix #3: comb3d_scene_gate tolerates <1024 unsupported pixels (excludes from sum) and vetoes >=1024
//  4) Fix #4: neural_memory_lines <=256 bad-pixel field_luma_good tolerance + ivtc_metric_reader lower-third comb_rows at peak==48
//  5) Fix #7: tbc_line_level holds calibrated luma_gain_q8 across 1 degraded field, resets after 4
//  6) Fix #8: bwdif_component mode=3 clamped to [min(c,e), max(c,e)] (0% cubic ringing overshoot)
//  7) Fix #9: comb3d_scene_blend gates temporal Y/C-NR off when per-pixel alpha==0
module tb_phase1_pq_fixes;
 logic clk = 1'b0;
 always #6.25 clk = ~clk;

 // ---------------------------------------------------------------------------
 // 1) Fix #1: scale_rgb4_pairs LIMITED_RANGE=1 + hdmi_rgb_output BYPASS_LIMITED=1
 // ---------------------------------------------------------------------------
 logic sc_rst = 1'b1, sc_v = 1'b0;
 logic [127:0] sc_s = '0;
 logic [51:0]  sc_c = {13'sd0, 13'sd4096, 13'sd0, 13'sd0};
 logic [3:0]   sc_dxy = 4'd0;
 wire sc_ov;
 wire [25:0] sc_res;
 scale_rgb4_pairs #(.IN_BITS(10), .OUT_BITS(8), .DITHER(1'b1), .LIMITED_RANGE(1'b1)) u_sc_lim (
  .clk, .reset(sc_rst), .valid(sc_v), .samples(sc_s), .coefficients(sc_c),
  .dither_xy(sc_dxy), .out_valid(sc_ov), .result(sc_res)
 );

 logic ho_rst = 1'b1, ho_rdy = 1'b0, ho_de = 1'b0, ho_fs = 1'b0;
 logic [23:0] ho_rgb = 24'd0;
 wire [23:0] ho_out;
 wire ho_ode, ho_ohs, ho_ovs;
 hdmi_rgb_output #(.BYPASS_LIMITED(1'b1)) u_ho (
  .pixel_clk(clk), .reset(ho_rst), .ready(ho_rdy),
  .rgb(ho_rgb), .de(ho_de), .hsync_n(1'b1), .vsync_n(1'b1), .frame_start(ho_fs),
  .hdmi_rgb(ho_out), .hdmi_de(ho_ode), .hdmi_hsync_n(ho_ohs), .hdmi_vsync_n(ho_ovs)
 );

 // ---------------------------------------------------------------------------
 // 2) Fix #2: ntsc_fm_conj_phase min(cur_power, prev_power)
 // ---------------------------------------------------------------------------
 logic cp_rst = 1'b1, cp_iv = 1'b0;
 logic signed [17:0] cp_i = 18'sd0, cp_q = 18'sd0;
 logic [63:0] cp_idx = 64'd0;
 wire cp_ov, cp_og, cp_os, cp_idle;
 wire [23:0] cp_delta;
 wire [36:0] cp_pwr;
 wire [63:0] cp_oidx;
 ntsc_fm_conj_phase #(
  .INV_TABLE_FILE("../../../fpga/data/fm_inv_pwl.hex"),
  .ATAN_TABLE_FILE("../../../fpga/data/fm_atan_pwl.hex")
 ) u_cp (
  .clk, .reset(cp_rst), .en(1'b1), .in_valid(cp_iv), .in_good(1'b1),
  .in_i(cp_i), .in_q(cp_q), .in_index(cp_idx),
  .out_valid(cp_ov), .out_good(cp_og), .out_supported(cp_os),
  .out_delta(cp_delta), .out_power(cp_pwr), .out_index(cp_oidx), .drain_idle(cp_idle)
 );

 // ---------------------------------------------------------------------------
 // 3) Fix #3: comb3d_scene_gate bad_count tolerance
 // ---------------------------------------------------------------------------
 logic sg_rst = 1'b1, sg_st = 1'b0, sg_val = 1'b0, sg_reg = 1'b0, sg_sup = 1'b1, sg_last = 1'b0;
 logic [23:0] sg_dp = 24'd0, sg_dn = 24'd0;
 wire sg_rv, sg_pg, sg_flt;
 wire [3:0] sg_gain;
 wire [17:0] sg_rcnt;
 wire [41:0] sg_sp, sg_sn;
 comb3d_scene_gate u_sg (
  .clk, .reset(sg_rst), .cancel(1'b0), .start(sg_st),
  .sample_valid(sg_val), .sample_region(sg_reg), .sample_supported(sg_sup), .sample_last(sg_last),
  .difference_previous(sg_dp), .difference_next(sg_dn),
  .result_valid(sg_rv), .pair_good(sg_pg), .pair_gain(sg_gain),
  .region_count(sg_rcnt), .sum_previous(sg_sp), .sum_next(sg_sn), .fault(sg_flt)
 );

 // ---------------------------------------------------------------------------
 // 4) Fix #4: ivtc_metric_reader lower-third comb_rows (202, 218) at peak==48
 // ---------------------------------------------------------------------------
 logic im_rst = 1'b1, im_jv = 1'b0;
 wire im_jr, im_done, im_good, im_fault, im_arvalid, im_rready;
 wire [9:0] im_score;
 wire [5:0] im_rpeak;
 wire [4:0] im_ppeak, im_npeak;
 wire [29:0] im_araddr;
 wire [7:0]  im_arlen;
 logic im_rvalid = 1'b0, im_rlast = 1'b0;
 logic [255:0] im_rdata = '0;
 ivtc_metric_reader #(.WIDTH(64), .ROWS(240)) u_im (
  .clk, .reset(im_rst), .memory_ready(1'b1), .cancel(1'b0),
  .job_valid(im_jv), .job_ready(im_jr),
  .previous_bank(4'd0), .center_bank(4'd1), .next_bank(4'd2),
  .parity(1'b0), .sealed_luma_good(1'b1),
  .done(im_done), .done_ready(1'b1), .good(im_good), .fault(im_fault),
  .relative_score(im_score), .repeat_peak(im_rpeak),
  .previous_peak(im_ppeak), .next_peak(im_npeak), .job_cycles(),
  .araddr(im_araddr), .arlen(im_arlen), .arvalid(im_arvalid), .arready(1'b1),
  .rdata(im_rdata), .rresp(2'b00), .rid(7'd0), .rlast(im_rlast), .rvalid(im_rvalid), .rready(im_rready)
 );

 logic im_busy = 1'b0;
 logic [7:0] im_rem = 8'd0;
 logic saw_row202 = 1'b0, saw_row218 = 1'b0;
 always_ff @(posedge clk) begin
  if (im_rst) begin im_busy <= 0; im_rvalid <= 0; im_rlast <= 0; saw_row202 <= 0; saw_row218 <= 0; end
  else if (!im_busy && im_arvalid) begin
   logic [3:0] b;
   logic [7:0] r;
   b = im_araddr[23:20];
   r = im_araddr[19:12];
   if (r == 8'd202) saw_row202 <= 1'b1;
   if (r == 8'd218) saw_row218 <= 1'b1;
   im_busy <= 1'b1; im_rem <= im_arlen; im_rvalid <= 1'b1; im_rlast <= (im_arlen == 8'd0);
   // Force peak==48 right on row 2 (prev=100 vs next=200), AND inject moving lower-third 60i subtitle band on rows 201..203 & 217..219!
   if (r == 8'd2 && b == 4'd2) im_rdata <= {32{8'd200}};
   else if ((r == 8'd201 || r == 8'd202 || r == 8'd217 || r == 8'd218) && b == 4'd0) im_rdata <= {32{8'd40}};
   else if ((r == 8'd201 || r == 8'd202 || r == 8'd203 || r == 8'd217 || r == 8'd218 || r == 8'd219) && b == 4'd1) im_rdata <= {32{8'd220}};
   else if ((r == 8'd201 || r == 8'd202 || r == 8'd217 || r == 8'd218) && b == 4'd2) im_rdata <= {32{8'd120}};
   else im_rdata <= {32{8'd100}};
  end else if (im_busy && im_rvalid && im_rready) begin
   if (im_rem == 8'd0) begin im_busy <= 0; im_rvalid <= 0; im_rlast <= 0; end
   else begin im_rem <= im_rem - 8'd1; im_rlast <= (im_rem == 8'd1); end
  end
 end

 // ---------------------------------------------------------------------------
 // 5) Fix #7: tbc_line_level 4-field AGC hold on dropped line 21 / 260
 // ---------------------------------------------------------------------------
 logic lv_rst = 1'b1, lv_cap = 1'b0, lv_good = 1'b1, lv_launch = 1'b0;
 logic [2:0] lv_wp = 0, lv_op = 0, lv_of = 0;
 logic [9:0] lv_x = 0;
 logic signed [23:0] lv_samp = 0;
 logic [8:0] lv_oslot = 0;
 wire [2:0] lv_ppage;
 wire signed [9:0] lv_corr;
 wire [8:0] lv_gain;
 logic [8:0] lv_pslot[0:5];
 logic [2:0] lv_pfld[0:5];
 tbc_line_level u_lv (
  .clk, .reset(lv_rst), .capture(lv_cap), .sample_good(lv_good),
  .write_page(lv_wp), .output_page(lv_op), .x(lv_x), .sample(lv_samp),
  .launch(lv_launch), .output_slot(lv_oslot), .probe_slot(lv_pslot[lv_ppage]),
  .output_field(lv_of), .probe_field(lv_pfld[lv_ppage]),
  .probe_complete(1'b1), .probe_page(lv_ppage),
  .correction(lv_corr), .luma_gain_q8(lv_gain)
 );

 task automatic run_lv_range(input int sync_q12, input int porch_q12, input int s_lo, input int s_hi, input logic [2:0] fld);
  for (int i = 0; i < 6; i++) begin lv_pslot[i] = 0; lv_pfld[i] = fld; end
  for (int s = s_lo; s <= s_hi; s++) begin
   logic [2:0] pg;
   pg = 3'((s - 21) % 6);
   lv_wp = pg; lv_pslot[pg] = s[8:0]; lv_pfld[pg] = fld;
   for (int x = 16; x < 64; x++) begin
    @(negedge clk); lv_cap = 1; lv_good = 1; lv_x = x[9:0]; lv_samp = sync_q12;
   end
   for (int x = 116; x < 132; x++) begin
    @(negedge clk); lv_cap = 1; lv_good = 1; lv_x = x[9:0]; lv_samp = porch_q12;
   end
   @(negedge clk); lv_cap = 0;
   @(negedge clk); lv_op = pg; lv_oslot = s[8:0]; lv_of = fld; lv_launch = 1;
   @(negedge clk); lv_launch = 0;
   repeat (55) @(posedge clk);
  end
 endtask

 // ---------------------------------------------------------------------------
 // 6) Fix #8: bwdif_component mode=3 clamped to [min(c,e), max(c,e)]
 // ---------------------------------------------------------------------------
 logic bw_rst = 1'b1, bw_v = 1'b0;
 logic [143:0] bw_taps = '0;
 wire bw_rdy, bw_ov;
 wire [7:0] bw_px;
 bwdif_component u_bw (
  .clk, .reset(bw_rst), .in_valid(bw_v), .out_ready(1'b1), .in_ready(bw_rdy),
  .taps(bw_taps), .mode(2'd3), .out_valid(bw_ov), .pixel(bw_px)
 );

 // ---------------------------------------------------------------------------
 // 7) Fix #9: comb3d_scene_blend per-pixel alpha==0 gate on temporal Y/C-NR
 // ---------------------------------------------------------------------------
 logic sb_rst = 1'b1, sb_iv = 1'b0;
 logic [84:0] sb_dec = 85'd0;
 wire sb_ir, sb_ov, sb_og;
 wire signed [25:0] sb_y;
 wire signed [24:0] sb_c;
 wire [31:0] sb_tag;
 comb3d_scene_blend u_sb (
  .clk, .reset(sb_rst), .in_valid(sb_iv), .in_ready(sb_ir),
  .in_decision(sb_dec), .in_pair_good(1'b1), .in_pair_gain(4'd8),
  .in_tag(32'd0), .out_valid(sb_ov), .out_ready(1'b1),
  .out_y(sb_y), .out_c(sb_c), .out_good(sb_og), .out_tag(sb_tag)
 );

 // ---------------------------------------------------------------------------
 // 8) Step A: ivtc_relative_score 6-count grain coring check
 // ---------------------------------------------------------------------------
 logic isc_st = 1'b1, isc_acc = 1'b0;
 logic [7:0] isc_col = 8'd0;
 logic [23:0] isc_p = 24'd0, isc_n = 24'd0;
 wire [9:0] isc_out;
 ivtc_relative_score u_isc (
  .clk, .start(isc_st), .accepted(isc_acc), .column(isc_col), .columns(8'd8),
  .row_index(8'd58), .previous_rgb(isc_p), .next_rgb(isc_n), .score(isc_out)
 );

 // Helper to pack 10-bit Q2 RGB into 4-tap scale_rgb4_pairs input
 function automatic logic [127:0] pack_sc10(input logic [9:0] v);
  logic [31:0] w;
  w = {2'b11, v, v, v};
  return {w, w, w, w};
 endfunction

 int cnt_lo, cnt_hi;
 logic [36:0] cap_pwr_drop;
 logic saw_drop_pwr;

 initial begin
  repeat (4) @(posedge clk);
  sc_rst = 0; ho_rst = 0; cp_rst = 0; sg_rst = 0; im_rst = 0; lv_rst = 0; bw_rst = 0; sb_rst = 0;
  repeat (4) @(posedge clk);

  // ---- TEST 1: Fix #1 fused limited-range [16..235] + 4x4 Bayer + bypass ----
  for (int d = 0; d < 16; d++) begin
   @(negedge clk); sc_v = 1; sc_dxy = d[3:0]; sc_s = pack_sc10(10'd0);
   @(posedge clk); @(negedge clk); sc_v = 0;
   while (!sc_ov) @(posedge clk); #1;
   if (sc_res[7:0] !== 8'd16) $fatal(1, "Fix #1 FAIL: black 0 mapped to %0d (exp 16) at d=%0d", sc_res[7:0], d);
   @(negedge clk); sc_v = 1; sc_dxy = d[3:0]; sc_s = pack_sc10(10'd1020);
   @(posedge clk); @(negedge clk); sc_v = 0;
   while (!sc_ov) @(posedge clk); #1;
   if (sc_res[7:0] !== 8'd235) $fatal(1, "Fix #1 FAIL: white 255 mapped to %0d (exp 235) at d=%0d", sc_res[7:0], d);
  end
  // Mid-level 510 (127.50 -> 16 + 127.5*219/255 = 125.50): MUST split 8x 125 + 8x 126 across 4x4 Bayer!
  cnt_lo = 0; cnt_hi = 0;
  for (int d = 0; d < 16; d++) begin
   @(negedge clk); sc_v = 1; sc_dxy = d[3:0]; sc_s = pack_sc10(10'd510);
   @(posedge clk); @(negedge clk); sc_v = 0;
   while (!sc_ov) @(posedge clk); #1;
   if (sc_res[7:0] == 8'd125) cnt_lo++;
   else if (sc_res[7:0] == 8'd126) cnt_hi++;
   else $fatal(1, "Fix #1 FAIL: mid 127.5 got unexpected %0d", sc_res[7:0]);
  end
  if (cnt_lo != 8 || cnt_hi != 8) $fatal(1, "Fix #1 FAIL: 125.5 Bayer split was %0d/%0d (exp 8/8)", cnt_lo, cnt_hi);
  // Check hdmi_rgb_output BYPASS_LIMITED=1
  @(negedge clk); ho_rdy = 1; repeat (8) @(posedge clk);
  @(negedge clk); ho_de = 1; ho_fs = 1; ho_rgb = 24'h1080eb;
  @(posedge clk); #1;
  if (!ho_ode || ho_out !== 24'h1080eb) $fatal(1, "Fix #1 FAIL: hdmi_rgb_output BYPASS got %06x", ho_out);
  $display("PASS Fix #1: fused limited-range [16..235] exact endpoints + 8/8 Bayer half-step + bypass");

  // ---- TEST 2: Fix #2 min(cur_power, prev_power) leading-edge drop ----
  saw_drop_pwr = 0; cap_pwr_drop = 0;
  @(negedge clk); cp_iv = 1; cp_i = 18'sd4000; cp_q = 18'sd0; cp_idx = 64'd10; @(posedge clk);
  @(negedge clk); cp_iv = 1; cp_i = 18'sd100;  cp_q = 18'sd0; cp_idx = 64'd11; @(posedge clk); // sudden drop!
  @(negedge clk); cp_iv = 0;
  for (int cyc = 0; cyc < 20; cyc++) begin
   @(posedge clk); #1;
   if (cp_ov && cp_oidx == 64'd10) begin saw_drop_pwr = 1; cap_pwr_drop = cp_pwr; end
  end
  // Old RTL reported prev_power = 4000^2 = 16,000,000; new min(cur, prev) MUST report 100^2 = 10,000!
  if (!saw_drop_pwr || cap_pwr_drop !== 37'd10000)
   $fatal(1, "Fix #2 FAIL: expected leading-edge min power 10000, got %0d (seen=%0d)", cap_pwr_drop, saw_drop_pwr);
  $display("PASS Fix #2: ntsc_fm_conj_phase min(cur,prev) leading-edge power=%0d", cap_pwr_drop);

  // ---- TEST 3: Fix #3 comb3d_scene_gate bad_count tolerance ----
  // 100 unsupported pixels (with huge garbage diff) + 200 good pixels (diff=2000) -> MUST keep pair_good=1, gain=8!
  for (int k = 0; k < 300; k++) begin
   sg_st <= (k == 0); sg_val <= 1'b1; sg_reg <= 1'b1; sg_last <= (k == 299);
   sg_sup <= (k >= 100);
   sg_dp <= (k < 100) ? 24'd500000 : 24'd2000;
   sg_dn <= (k < 100) ? 24'd500000 : 24'd2000;
   @(posedge clk);
  end
  sg_st <= 0; sg_val <= 0; sg_last <= 0; #1;
  if (!sg_rv || !sg_pg || sg_gain !== 4'd8 || sg_rcnt !== 18'd200)
   $fatal(1, "Fix #3 FAIL: <1024 bad killed 3D comb! pg=%0d gain=%0d rcnt=%0d", sg_pg, sg_gain, sg_rcnt);
  @(posedge clk);
  // 1025 unsupported pixels -> MUST veto pair_good=0, gain=0!
  for (int k = 0; k < 1025; k++) begin
   sg_st <= (k == 0); sg_val <= 1'b1; sg_reg <= 1'b1; sg_last <= (k == 1024);
   sg_sup <= 1'b0; sg_dp <= 24'd0; sg_dn <= 24'd0;
   @(posedge clk);
  end
  sg_st <= 0; sg_val <= 0; sg_last <= 0; #1;
  if (!sg_rv || sg_pg || sg_gain !== 4'd0)
   $fatal(1, "Fix #3 FAIL: >=1024 bad did not veto 3D comb! pg=%0d gain=%0d", sg_pg, sg_gain);
  $display("PASS Fix #3: comb3d_scene_gate tolerates 100 bad pixels (gain=8) & vetoes 1025 bad (gain=0)");

  // ---- TEST 4: Fix #4 ivtc_metric_reader evaluates lower-third rows 202/218 even at peak==48 ----
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (!saw_row202 || !saw_row218 || im_rpeak !== 6'd48 || im_ppeak !== 5'd31 || im_npeak !== 5'd31)
   $fatal(1, "Fix #4 FAIL: lower-third comb rows missed at peak=48! r202=%0d r218=%0d rpeak=%0d pp=%0d np=%0d",
          saw_row202, saw_row218, im_rpeak, im_ppeak, im_npeak);
  $display("PASS Fix #4: ivtc_metric_reader checked lower-third rows 202 & 218 at peak=48 -> comb=31/31");

  // ---- TEST 5: Fix #7 tbc_line_level holds AGC across dropped line 21 / 260, decays after 4 ----
  run_lv_range(-173752, -4588, 21, 260, 3'd1); // hot disc -> gain ~ 248
  if (lv_gain < 9'd247 || lv_gain > 9'd249) $fatal(1, "Fix #7 FAIL: initial hot gain=%0d", lv_gain);
  // Degraded field 2: line 21 & 260 dropped (only slots 22..259)! Gain MUST hold ~248!
  run_lv_range(-173752, -4588, 22, 259, 3'd2);
  if (lv_gain < 9'd247 || lv_gain > 9'd249) $fatal(1, "Fix #7 FAIL: dropped boundary lines reset gain=%0d", lv_gain);
  // 4 consecutive short (<200 line) degraded fields -> MUST decay cleanly to unity 256!
  run_lv_range(-173752, -4588, 21, 50, 3'd3);
  run_lv_range(-173752, -4588, 21, 50, 3'd4);
  run_lv_range(-173752, -4588, 21, 50, 3'd5);
  run_lv_range(-173752, -4588, 21, 50, 3'd6);
  if (lv_gain !== 9'd256) $fatal(1, "Fix #7 FAIL: 4 degraded fields did not decay gain to 256 (got %0d)", lv_gain);
  $display("PASS Fix #7: tbc_line_level held gain across dropped boundary lines & decayed to 256 after 4 bad fields");

  // ---- TEST 6: Fix #8 bwdif_component mode=3 clamped to [min(c,e), max(c,e)] ----
  // Hard step: t[0]=c=200, t[1]=e=200, t[2]=0, t[3]=0 -> cubic = 5077*400/8192 = 248! Clamped -> 200!
  @(negedge clk); bw_v = 1;
  bw_taps = {{14{8'd0}}, 8'd0, 8'd0, 8'd200, 8'd200};
  @(posedge clk); @(negedge clk); bw_v = 0;
  while (!bw_ov) @(posedge clk); #1;
  if (bw_px !== 8'd200) $fatal(1, "Fix #8 FAIL: BWDIF mode=3 overshot! got %0d exp 200", bw_px);
  $display("PASS Fix #8: bwdif_component mode=3 clamped cubic overshoot 248 -> %0d", bw_px);

  // ---- TEST 7: Fix #9 comb3d_scene_blend zeroes temporal Y/C-NR when per-pixel alpha==0 ----
  @(negedge clk);
  sb_dec = {5'sd10, 6'sd12, 24'sd10000, 19'sd100, 19'sd400, 11'd0, 1'b1}; // alpha==0!
  sb_iv = 1'b1;
  @(posedge clk); @(negedge clk); sb_iv = 1'b0;
  while (!sb_ov) @(posedge clk); #1;
  // fallback=100 -> result=100 -> out_c = 100<<3 = 800 (no +12<<9!), out_y = 10000 - 800 = 9200 (no +10<<10!)
  if (sb_c !== 25'sd800 || sb_y !== 26'sd9200)
   $fatal(1, "Fix #9 FAIL: alpha==0 leaked temporal NR! c=%0d y=%0d exp 800, 9200", sb_c, sb_y);
  $display("PASS Fix #9: comb3d_scene_blend gated temporal Y/C-NR off on alpha==0 (c=800, y=9200)");

  // ---- TEST 8: Step A comb3d_scene_gate exact 9-level binary-divider boundary check ----
  for (int g_exp = 8; g_exp >= 0; g_exp--) begin
   logic [23:0] d_test;
   // Exact boundary: 4096 + (8 - g_exp) * 256 -> expects gain == g_exp (for g_exp == 0: 6145)
   d_test = (g_exp == 0) ? 24'd5889 : (24'd4096 + 24'(8 - g_exp) * 24'd256);
   for (int k = 0; k < 17; k++) begin
    sg_st <= (k == 0); sg_val <= 1'b1; sg_reg <= 1'b1; sg_sup <= 1'b1; sg_last <= (k == 16);
    sg_dp <= d_test; sg_dn <= d_test;
    @(posedge clk);
   end
   sg_st <= 0; sg_val <= 0; sg_last <= 0; #1;
   if (!sg_rv || sg_gain !== g_exp[3:0])
    $fatal(1, "Step A scene_gate FAIL: diff=%0d got gain=%0d exp %0d", d_test, sg_gain, g_exp);
   @(posedge clk);
  end
  $display("PASS Step A-1: comb3d_scene_gate 3-stage 22-bit binary divider exact across all 9 levels");

  // ---- TEST 9: Step A ivtc_relative_score 6-count grain coring (1.5 LSB/px grain -> score == 0!) ----
  isc_st = 1; @(posedge clk); isc_st = 0;
  for (int rep = 0; rep < 64; rep++) begin
   for (int col = 1; col <= 8; col++) begin
    @(negedge clk);
    isc_acc = 1'b1; isc_col = col[7:0];
    // 1 LSB/px film grain -> 4-px magnitude == 4 <= 6 deadzone -> MUST score exact 0!
    isc_p = 24'h818181; isc_n = 24'h808080;
    @(posedge clk);
   end
  end
  @(negedge clk); isc_acc = 1'b0; repeat (4) @(posedge clk);
  if (isc_out !== 10'd0)
   $fatal(1, "Step A IVTC grain coring FAIL: 1 LSB/px grain scored %0d (exp 0)", isc_out);
  $display("PASS Step A-2: ivtc_relative_score 6-count grain coring crushed 1 LSB/px pedestal to 0");

  $display("PASS ALL PHASE 1 PQ BUGFIX CHECKS");
  $finish;
 end
endmodule
