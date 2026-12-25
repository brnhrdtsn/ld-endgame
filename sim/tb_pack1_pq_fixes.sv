`timescale 1ns/1ps
// Self-checking unit testbench for Pack 1 PQ fixes & M20K cleanups:
//  1) PQ-2: fm_repair_eligibility accepts next-line lagged interior + bottom lines (up to 645k)
//  2) PQ-3a: tbc_line_level centers [y-1, y, y+1] with [1, 2, 1]/4 and boundary [1, 1]/2
//  3) PQ-5: bwdif_component rounds (+4096 >>> 13) with zero -0.5 LSB truncation bias
//  4) PQ-6: burst32_phase bounded 4-line dropout/RF-mask/phase-amp outlier holdover + re-lock
//  5) ivtc_metric_reader: zero-stall 256-bit AXI read burst + tile repeat_peak accuracy
module tb_pack1_pq_fixes;
 logic clk = 0;
 always #5 clk = ~clk;

 // --- 1. PQ-2: fm_repair_eligibility ---
 logic fm_rst = 1, fm_ev = 0, fm_eg = 0, fm_el = 0, fm_fv = 0, fm_fk = 0;
 logic [63:0] fm_ei = 0, fm_fs = 0, fm_qf = 0;
 logic [6:0] fm_ql = 0;
 wire fm_allowed;
 fm_repair_eligibility u_fm(
  .clk, .reset(fm_rst), .stream_break(1'b0), .vertical_event(1'b0),
  .edge_valid(fm_ev), .edge_good(fm_eg), .edge_locked(fm_el), .edge_index(fm_ei),
  .field_valid(fm_fv), .field_known(fm_fk), .field_start(fm_fs),
  .query_first(fm_qf), .query_length(fm_ql), .allowed(fm_allowed)
 );

 // --- 2. PQ-3a: tbc_line_level ---
 logic lv_rst = 1, lv_cap = 0, lv_good = 1, lv_launch = 0;
 logic [2:0] lv_wp = 0, lv_op = 0, lv_of = 0;
 logic [9:0] lv_x = 0;
 logic signed [23:0] lv_samp = 0;
 logic [8:0] lv_oslot = 21;
 wire [2:0] lv_ppage;
 wire signed [9:0] lv_corr;
 logic [8:0] page_slots [0:5];
 logic [2:0] page_fields [0:5];
 logic page_comp [0:5];
 tbc_line_level u_lv(
  .clk, .reset(lv_rst), .capture(lv_cap), .sample_good(lv_good),
  .write_page(lv_wp), .output_page(lv_op), .x(lv_x), .sample(lv_samp),
  .launch(lv_launch), .output_slot(lv_oslot), .probe_slot(page_slots[lv_ppage]),
  .output_field(lv_of), .probe_field(page_fields[lv_ppage]),
  .probe_complete(page_comp[lv_ppage]), .probe_page(lv_ppage), .correction(lv_corr)
 );

 // --- 3. PQ-5: bwdif_component ---
 logic bw_rst = 1, bw_v = 0;
 logic [1:0] bw_mode = 0;
 logic [143:0] bw_taps = 0;
 wire bw_rdy, bw_ov;
 wire [7:0] bw_px;
 bwdif_component u_bw(
  .clk, .reset(bw_rst), .in_valid(bw_v), .in_ready(bw_rdy),
  .taps(bw_taps), .mode(bw_mode),
  .out_valid(bw_ov), .out_ready(1'b1), .pixel(bw_px)
 );

 // --- 4. PQ-6: burst32_phase ---
 logic bp_rst = 1, bp_sv = 0, bp_sg = 1, bp_rfbad_q = 0, bp_gap = 0, bp_mv = 0, bp_mg = 1, bp_mk = 1, bp_mp = 0;
 logic [9:0] bp_px = 0;
 logic [63:0] bp_sl = 0, bp_ml = 0;
 logic [8:0] bp_ms = 0;
 logic signed [23:0] bp_s = 0;
 wire bp_ov, bp_og, bp_os;
 wire signed [15:0] bp_oph;
 wire [7:0] bp_oamp;
 wire [63:0] bp_ol;
 burst32_phase u_bp(
  .clk, .reset(bp_rst), .cancel(1'b0),
  .sample_valid(bp_sv), .sample_good(bp_sg), .sample_rf_bad_q(bp_rfbad_q), .line_gap(bp_gap),
  .pixel(bp_px), .sample_line(bp_sl), .sample_data(bp_s),
  .meta_valid(bp_mv), .meta_good(bp_mg), .meta_known(bp_mk), .meta_parity(bp_mp),
  .meta_slot(bp_ms), .meta_line(bp_ml),
  .out_valid(bp_ov), .out_good(bp_og), .out_strong(bp_os), .out_phase(bp_oph), .out_amp(bp_oamp), .out_line(bp_ol)
 );

 // --- 5. R-1: ivtc_metric_reader ---
 logic im_rst = 1, im_jv = 0;
 wire im_jr, im_done, im_good, im_fault, im_arvalid, im_rready;
 wire [9:0] im_rscore;
 wire [5:0] im_rpeak;
 wire [4:0] im_pp, im_np;
 wire [31:0] im_jc;
 wire [29:0] im_araddr;
 wire [7:0] im_arlen;
 logic im_arready = 1, im_rvalid = 0, im_rlast = 0;
 logic [255:0] im_rdata = 0;
 ivtc_metric_reader #(.WIDTH(64), .ROWS(16)) u_im(
  .clk, .reset(im_rst), .memory_ready(1'b1), .cancel(1'b0),
  .job_valid(im_jv), .job_ready(im_jr),
  .previous_bank(4'd1), .center_bank(4'd2), .next_bank(4'd3),
  .parity(1'b0), .sealed_luma_good(1'b1),
  .done(im_done), .done_ready(1'b1), .good(im_good), .fault(im_fault),
  .relative_score(im_rscore), .repeat_peak(im_rpeak),
  .previous_peak(im_pp), .next_peak(im_np), .job_cycles(im_jc),
  .araddr(im_araddr), .arlen(im_arlen), .arvalid(im_arvalid), .arready(im_arready),
  .rdata(im_rdata), .rresp(2'd0), .rid(7'd0), .rlast(im_rlast), .rvalid(im_rvalid), .rready(im_rready)
 );

 // Regression guard: ivtc_metric_reader must never stall rready mid-burst
 // (stalling rready locks shared LPDDR4B read arbiters and starves 60i BWDIF).
 always @(posedge clk) begin
  if (!im_rst && im_rvalid && !im_rready)
   $fatal(1, "ivtc_metric_reader stalled rready during active AXI read burst!");
 end
 // Simple AXI responder for ivtc_metric_reader: bank 1 vs bank 3 identical except row 6 has +40 delta on 4 px of tile 0
 logic [29:0] axi_addr;
 logic [7:0] axi_len, axi_beat;
 logic axi_busy = 0;
 int im_burst_count = 0;
 always @(posedge clk) begin
  if (im_rst) begin
   axi_busy <= 0; im_rvalid <= 0; im_rlast <= 0; im_burst_count <= 0;
  end else if (!axi_busy && im_arvalid && im_arready) begin
   axi_busy <= 1; axi_addr <= im_araddr; axi_len <= im_arlen; axi_beat <= 0;
   im_burst_count <= im_burst_count + 1;
  end else if (axi_busy) begin
   if (!im_rvalid || im_rready) begin
    logic [3:0] bank_id;
    logic [7:0] r_id;
    logic [255:0] word;
    bank_id = axi_addr[23:20];
    r_id = axi_addr[19:12];
    for (int b = 0; b < 32; b++) begin
     int gx;
     gx = int'(axi_beat) * 32 + b;
     // 4 pixels in row 6 (gx 17..20 -> smoothed delta > 8 on 4 columns, x4 stride weight = 16)
     if (bank_id == 4'd3 && r_id == 8'd6 && gx >= 17 && gx < 21)
      word[8*b +: 8] = 8'd140;
     else
      word[8*b +: 8] = 8'd100;
    end
    im_rdata <= word;
    im_rvalid <= 1'b1;
    im_rlast <= (axi_beat == axi_len);
    if (axi_beat == axi_len) axi_busy <= 0;
    else axi_beat <= axi_beat + 8'd1;
   end
  end else if (im_rvalid && im_rready) begin
   im_rvalid <= 0; im_rlast <= 0;
  end
 end

 task automatic feed_burst_line_ex(
  input logic [63:0] lno, input logic [8:0] slot, input bit good_win,
  input int amp_q12, input real deg_shift, input int rf_bad_px
 );
  real rad, phase0, s_val;
  rad = deg_shift * 3.141592653589793 / 180.0;
  for (int x = 0; x <= 111; x++) begin
   @(negedge clk);
   bp_rfbad_q = (rf_bad_px >= 0 && x == rf_bad_px + 1);
   if (x <= 110) begin
    bp_sv = 1; bp_px = x[9:0]; bp_sl = lno; bp_gap = 0;
    bp_sg = (x >= 78 && x <= 109) ? good_win : 1'b1;
    if (amp_q12 != 0 && x >= 78 && x <= 109) begin
     phase0 = (real'((x + int'(lno[0])*2) & 3)) * 1.5707963267948966 + rad;
     s_val = $cos(phase0) * real'(amp_q12);
     bp_s = 24'($rtoi(s_val));
    end else bp_s = 24'sd0;
   end else begin
    bp_sv = 0;
   end
   @(posedge clk);
  end
  @(negedge clk); bp_sv = 0; bp_rfbad_q = 0;
  repeat (160) @(posedge clk); // let sequential-shift CORDIC finish (137 clks vs ~4,400 clks/line)
  @(negedge clk);
  bp_mv = 1; bp_mg = 1; bp_mk = 1; bp_mp = 0; bp_ms = slot; bp_ml = lno;
  @(posedge clk);
  @(negedge clk); bp_mv = 0;
  #1;
 endtask

 task automatic feed_burst_line(input logic [63:0] lno, input logic [8:0] slot, input bit good_win, input bit is_strong);
  feed_burst_line_ex(lno, slot, good_win, is_strong ? 81920 : 0, 0.0, -1);
 endtask

 task automatic cap_level_row(input logic [2:0] page, input logic [8:0] slot, input logic [2:0] fid, input int sync_ire_q7, input int porch_ire_q7);
  page_slots[page] = slot; page_fields[page] = fid; page_comp[page] = 1'b1;
  for (int x = 0; x < 140; x++) begin
   @(negedge clk);
   lv_cap = 1; lv_good = 1; lv_wp = page; lv_x = x[9:0];
   if (x >= 16 && x < 64) lv_samp = (sync_ire_q7 - 40*128) <<< 5;
   else if (x >= 116 && x < 132) lv_samp = porch_ire_q7 <<< 5;
   else lv_samp = 24'sd0;
   @(posedge clk);
  end
  @(negedge clk); lv_cap = 0;
 endtask

 initial begin
  repeat (4) @(posedge clk);
  fm_rst = 0; lv_rst = 0; bw_rst = 0; bp_rst = 0; im_rst = 0;
  repeat (2) @(posedge clk);

  // 1) Test PQ-2: fm_repair_eligibility
  @(negedge clk); fm_fv = 1; fm_fk = 1; fm_fs = 64'd10000; @(posedge clk);
  @(negedge clk); fm_fv = 0;
  // Two adjacent edges at field_age = 610,000 (line ~240, previously rejected by <= 580,000!)
  @(negedge clk); fm_ev = 1; fm_eg = 1; fm_el = 1; fm_ei = 64'd617458; @(posedge clk);
  @(negedge clk); fm_ev = 0; @(posedge clk);
  @(negedge clk); fm_ev = 1; fm_eg = 1; fm_el = 1; fm_ei = 64'd620000; @(posedge clk);
  @(negedge clk); fm_ev = 0;
  // Query lagged next-line interior (line_start + 2542 + 700 = 623242, len=20) -> MUST be allowed!
  fm_qf = 64'd623242; fm_ql = 7'd20;
  @(posedge clk); #1;
  if (!fm_allowed) $fatal(1, "PQ-2 FAIL: lagged next-line interior at line 240 was rejected!");
  // Query inside next-line H-sync/burst (line_start + 2542 + 200) -> MUST be rejected!
  @(negedge clk); fm_qf = 64'd622742; fm_ql = 7'd20;
  @(posedge clk); #1;
  if (fm_allowed) $fatal(1, "PQ-2 FAIL: H-sync/burst offset on next line was erroneously allowed!");
  $display("PASS PQ-2: fm_repair_eligibility lagged-line interior & bottom-line coverage");

  // 2) Test PQ-5: bwdif_component rounding (+4096 >>> 13 and +1 >>> 1)
  // taps[0..1] = center (-1,+1) = c, e; taps[2..3] = center (-3,+3); taps[4..17] = temporal neighbors
  // Edge mode (mode=1): near_sum = 100 + 101 = 201 -> (201+1)>>1 = 101 (temporal neighbors at 101 so clamp allows 101!)
  @(negedge clk);
  bw_v = 1; bw_mode = 2'd1;
  bw_taps = {{14{8'd101}}, 8'd101, 8'd100, 8'd101, 8'd100};
  @(posedge clk); @(negedge clk); bw_v = 0;
  while (!bw_ov) @(posedge clk);
  #1;
  if (bw_px !== 8'd101) $fatal(1, "PQ-5 FAIL: edge_mode expected 101 (rounded), got %0d", bw_px);
  // History-free BWDIF (mode=3, unclipped): near=(100+101)=201, far=(100+101)=201 -> exact 100.5 -> rounds to 101!
  @(negedge clk);
  bw_v = 1; bw_mode = 2'd3;
  bw_taps = {{14{8'd101}}, 8'd101, 8'd100, 8'd101, 8'd100};
  @(posedge clk); @(negedge clk); bw_v = 0;
  while (!bw_ov) @(posedge clk);
  #1;
  if (bw_px !== 8'd101) $fatal(1, "PQ-5 FAIL: BWDIF 100.5 expected 101 (rounded), got %0d", bw_px);
  $display("PASS PQ-5: bwdif_component unbiased +0.5 LSB rounding");

  // 3) Test PQ-6: burst32_phase bounded 4-line dropout / RF-mask / outlier holdover & re-lock
  feed_burst_line(64'd10, 9'd40, 1'b1, 1'b1);
  if (!bp_og || !bp_os) $fatal(1, "PQ-6 FAIL: strong line 10 did not lock!");
  begin
   logic signed [15:0] ph10, ph_exp;
   ph10 = bp_oph;
   // Lines 11..14: 4 consecutive burst dropouts (window_good=0) -> MUST hold alternating predicted phase!
   for (int k = 1; k <= 4; k++) begin
    ph_exp = (k & 1) ? (ph10 ^ 16'sh8000) : ph10;
    feed_burst_line(64'd10 + 64'(k), 9'd40 + 9'(k), 1'b0, 1'b0);
    if (!bp_og || bp_os || bp_oamp !== 8'd0 || bp_oph !== ph_exp)
     $fatal(1, "PQ-6 FAIL: dropout hold line +%0d bad! og=%0d os=%0d amp=%0d ph=%04x exp=%04x",
            k, bp_og, bp_os, bp_oamp, bp_oph, ph_exp);
   end
   // Line 15: 5th consecutive dropout -> MUST stop cascading!
   feed_burst_line(64'd15, 9'd45, 1'b0, 1'b0);
   if (bp_og) $fatal(1, "PQ-6 FAIL: burst dropout holdover cascaded past 4 lines!");

   // Line 16: clean strong re-lock; Line 17: sample_rf_bad_q asserted on last burst pixel (x=109)
   feed_burst_line(64'd16, 9'd46, 1'b1, 1'b1);
   if (!bp_og || !bp_os) $fatal(1, "PQ-6 FAIL: line 16 did not re-lock!");
   ph10 = bp_oph;
   feed_burst_line_ex(64'd17, 9'd47, 1'b1, 81920, 20.0, 109);
   if (!bp_og || bp_os || bp_oamp !== 8'd0 || bp_oph !== (ph10 ^ 16'sh8000))
    $fatal(1, "PQ-6 FAIL: sample_rf_bad_q on x=109 did not trigger holdover! og=%0d os=%0d ph=%04x exp=%04x",
           bp_og, bp_os, bp_oph, ph10 ^ 16'sh8000);

   // Lines 18..20: multi-line NOTLD-style radial scratch (2.5x amp spike, +15 deg, -22 deg, sample_rf_bad_q=0)
   feed_burst_line_ex(64'd18, 9'd48, 1'b1, 204800, 0.0, -1); // 2.5x amp spike
   if (!bp_og || bp_os || bp_oamp !== 8'd0 || bp_oph !== ph10)
    $fatal(1, "PQ-6 FAIL: 2.5x amp spike not rejected! og=%0d os=%0d amp=%0d ph=%04x", bp_og, bp_os, bp_oamp, bp_oph);
   feed_burst_line_ex(64'd19, 9'd49, 1'b1, 81920, 15.0, -1); // +15 deg outlier
   if (!bp_og || bp_os || bp_oamp !== 8'd0 || bp_oph !== (ph10 ^ 16'sh8000))
    $fatal(1, "PQ-6 FAIL: +15 deg outlier not rejected! og=%0d os=%0d ph=%04x", bp_og, bp_os, bp_oph);
   feed_burst_line_ex(64'd20, 9'd50, 1'b1, 81920, -22.0, -1); // -22 deg outlier (4th consecutive held line)
   if (!bp_og || bp_os || bp_oamp !== 8'd0 || bp_oph !== ph10)
    $fatal(1, "PQ-6 FAIL: -22 deg outlier not rejected! og=%0d os=%0d ph=%04x", bp_og, bp_os, bp_oph);

   // Line 21: clean strong burst resumes -> immediate strong lock (hold_run resets)
   feed_burst_line(64'd21, 9'd51, 1'b1, 1'b1);
   if (!bp_og || !bp_os) $fatal(1, "PQ-6 FAIL: clean line 21 after 4 held lines did not re-lock!");

   // Lines 22..26: sustained genuine +45 deg phase step -> holds 4 lines, re-locks on 5th line!
   for (int k = 1; k <= 4; k++) begin
    feed_burst_line_ex(64'd21 + 64'(k), 9'd51 + 9'(k), 1'b1, 81920, 45.0, -1);
    if (!bp_og || bp_os) $fatal(1, "PQ-6 FAIL: phase step line +%0d should hold!", k);
   end
   feed_burst_line_ex(64'd26, 9'd56, 1'b1, 81920, 45.0, -1);
   if (!bp_og || !bp_os) $fatal(1, "PQ-6 FAIL: sustained +45 deg step failed to re-lock on line 5!");
  end
  $display("PASS PQ-6: burst32_phase bounded 4-line RF-mask/phase-amp outlier holdover & re-lock");

  // 4) Test PQ-3a: tbc_line_level centered [y-1, y, y+1]
  // Establish baseline of 0 on field 1 (240 lines), then inject impulse ONLY on slot 50 of field 2!
  // With centered [1,2,1]/4: slot 50 gets 2x weight, slots 49 & 51 get 1x weight (symmetric!).
  // (Old shifted filter gave slot 48=1x, 49=2x, 50=1x, 51=0!)
  // Quick synthetic field 1 (slots 21..260 all at 0)
  for (int s = 21; s <= 260; s++) begin
   automatic logic [2:0] p = 3'(s % 6);
   cap_level_row(p, 9'(s), 3'd1, 0, 0);
  end
  for (int s = 21; s <= 260; s++) begin
   automatic logic [2:0] p = 3'(s % 6);
   // Ensure prev/curr/next pages hold matching slots
   if (s > 21) begin page_slots[(p+5)%6] = 9'(s-1); page_fields[(p+5)%6] = 3'd1; page_comp[(p+5)%6] = 1'b1; end
   page_slots[p] = 9'(s); page_fields[p] = 3'd1; page_comp[p] = 1'b1;
   if (s < 260) begin page_slots[(p+1)%6] = 9'(s+1); page_fields[(p+1)%6] = 3'd1; page_comp[(p+1)%6] = 1'b1; end
   @(negedge clk); lv_launch = 1; lv_op = p; lv_oslot = 9'(s); lv_of = 3'd1;
   @(posedge clk); @(negedge clk); lv_launch = 0;
   repeat (s == 260 ? 55 : 16) @(posedge clk);
  end
  // Field 2: launch slot 21 first, then jump to impulse on slot 50 (+128 Q7 = +1 IRE on sync & porch -> weighted=1024 -> /32=32)
  cap_level_row(3'd0, 9'd21, 3'd2, 0, 0);
  cap_level_row(3'd1, 9'd22, 3'd2, 0, 0);
  @(negedge clk); lv_launch = 1; lv_op = 3'd0; lv_oslot = 9'd21; lv_of = 3'd2;
  @(posedge clk); @(negedge clk); lv_launch = 0; repeat (16) @(posedge clk);
  // Pages for slots 48, 49, 50, 51, 52 (pages 2, 3, 4, 5, 0)
  cap_level_row(3'd2, 9'd48, 3'd2, 0, 0);
  cap_level_row(3'd3, 9'd49, 3'd2, 0, 0);
  cap_level_row(3'd4, 9'd50, 3'd2, 128, 128);
  cap_level_row(3'd5, 9'd51, 3'd2, 0, 0);
  cap_level_row(3'd0, 9'd52, 3'd2, 0, 0);
  begin
   logic signed [7:0] c49, c50, c51;
   @(negedge clk); lv_launch = 1; lv_op = 3'd3; lv_oslot = 9'd49; lv_of = 3'd2;
   @(posedge clk); @(negedge clk); lv_launch = 0; repeat (16) @(posedge clk); c49 = lv_corr;
   @(negedge clk); lv_launch = 1; lv_op = 3'd4; lv_oslot = 9'd50; lv_of = 3'd2;
   @(posedge clk); @(negedge clk); lv_launch = 0; repeat (16) @(posedge clk); c50 = lv_corr;
   @(negedge clk); lv_launch = 1; lv_op = 3'd5; lv_oslot = 9'd51; lv_of = 3'd2;
   @(posedge clk); @(negedge clk); lv_launch = 0; repeat (16) @(posedge clk); c51 = lv_corr;
   if (c49 !== 8'sd32 || c50 !== 8'sd64 || c51 !== 8'sd32)
    $fatal(1, "PQ-3a FAIL: expected centered [32, 64, 32], got [%0d, %0d, %0d]", c49, c50, c51);
  end
  $display("PASS PQ-3a: tbc_line_level centered [y-1, y, y+1] = [32, 64, 32]");

  // 5) Test R-1: ivtc_metric_reader 32-bit unpack
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  begin
   automatic int g = 0;
   while (!im_done && g < 20000) begin @(posedge clk); g++; end
   if (!im_done || !im_good || im_fault) $fatal(1, "R-1 FAIL: ivtc_metric_reader done=%0d good=%0d fault=%0d", im_done, im_good, im_fault);
   if (im_rpeak < 6'd16 || im_rpeak > 6'd24) $fatal(1, "R-1 FAIL: ivtc_metric_reader expected repeat_peak in [16..24], got %0d", im_rpeak);
   if (im_burst_count !== 8) $fatal(1, "R-1 FAIL: expected 8 bursts (4 stride-4 rows x 2 planes), got %0d", im_burst_count);
  end
  $display("PASS R-1: ivtc_metric_reader zero-stall + stride-4 (repeat_peak=%0d, bursts=%0d)", im_rpeak, im_burst_count);

  $display("PASS ALL PACK 1 PQ & M20K CHECKS");
  $finish;
 end
endmodule
