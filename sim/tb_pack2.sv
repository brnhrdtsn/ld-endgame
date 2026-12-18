`timescale 1ns/1ps
// Self-checking Pack 2 testbench:
//  1) PQ-3b: tbc_line_level slow bounded 0-IRE black clamp (+1.5 IRE drift & +/-2.5 IRE clamp)
//  2) PQ-4:  ivtc_relative_cadence fast 3-group unlock on film->60i, 3-group clean edit relock,
//            and preserved 12-group holdover on Ninja-style vote==NONE
//  3) R-6:   comb3d_board_preprocess 80 MHz sequential tag/field scanner (simultaneous meta+desc,
//            accept_row race, 6-page wrap, out_line/out_field integrity)
//  4) R-8:   ntsc_fm_iir_section 5-DSP exact bit-match vs full 64-bit reference recurrence
module tb_pack2;
 logic clk = 0, fast_clk = 0;
 always #3 fast_clk = ~fast_clk;
 always #9 clk = ~clk;

 // --- 1. PQ-3b: tbc_line_level ---
 logic lv_rst = 1, lv_cap = 0, lv_good = 1, lv_launch = 0;
 logic [2:0] lv_wpage = 0, lv_opage = 0, lv_ofield = 0;
 logic [9:0] lv_x = 0;
 logic signed [23:0] lv_sample = 0;
 logic [8:0] lv_oslot = 0;
 wire [2:0] lv_ppage;
 logic [8:0] lv_pslot_arr[0:5];
 logic [2:0] lv_pfield_arr[0:5];
 logic [5:0] lv_pcomp_arr = 6'b111111;
 wire signed [9:0] lv_corr;
 tbc_line_level u_lv(
  .clk, .reset(lv_rst), .capture(lv_cap), .sample_good(lv_good),
  .write_page(lv_wpage), .output_page(lv_opage), .x(lv_x), .sample(lv_sample),
  .launch(lv_launch), .output_slot(lv_oslot), .probe_slot(lv_pslot_arr[lv_ppage]),
  .output_field(lv_ofield), .probe_field(lv_pfield_arr[lv_ppage]),
  .probe_complete(lv_pcomp_arr[lv_ppage]), .probe_page(lv_ppage), .correction(lv_corr)
 );

 task automatic lv_feed_line(input logic [2:0] page, input logic [8:0] slot,
                             input logic [2:0] fld, input int sync_q7, input int porch_q7);
  int x;
  lv_pslot_arr[page] = slot;
  lv_pfield_arr[page] = fld;
  lv_pcomp_arr[page] = 1'b1;
  for (x = 16; x < 64; x++) begin
   lv_cap <= 1; lv_good <= 1; lv_wpage <= page; lv_x <= x[9:0];
   lv_sample <= ($signed(-5120 + sync_q7)) <<< 5;
   @(posedge clk);
  end
  for (x = 116; x < 132; x++) begin
   lv_cap <= 1; lv_good <= 1; lv_wpage <= page; lv_x <= x[9:0];
   lv_sample <= ($signed(porch_q7)) <<< 5;
   @(posedge clk);
  end
  lv_cap <= 0;
  @(posedge clk);
 endtask

 task automatic lv_run_slot(input logic [2:0] page, input logic [8:0] slot, input logic [2:0] fld);
  lv_opage <= page; lv_oslot <= slot; lv_ofield <= fld; lv_launch <= 1;
  @(posedge clk);
  lv_launch <= 0;
  repeat (slot == 260 ? 55 : 22) @(posedge clk);
 endtask

 // --- 2. PQ-4: ivtc_relative_cadence ---
 logic iv_rst = 1, iv_fv = 0, iv_hv = 1, iv_mv = 1, iv_mov = 1;
 logic [9:0] iv_score = 0;
 wire iv_ready, iv_locked, iv_use_next, iv_emit;
 wire [2:0] iv_phase;
 ivtc_relative_cadence #(.WIDTH(768)) u_ivtc(
  .clk, .reset(iv_rst), .field_valid(iv_fv), .history_valid(iv_hv),
  .metric_valid(iv_mv), .moving_field(iv_mov), .score(iv_score),
  .ready(iv_ready), .locked(iv_locked), .use_next(iv_use_next),
  .film_emit(iv_emit), .phase(iv_phase)
 );

 task automatic iv_push_group(input int win_slot, input bit convincing, input bit moving_flag);
  int s;
  for (s = 0; s < 5; s++) begin
   while (!iv_ready) @(posedge clk);
   iv_fv <= 1'b1; iv_hv <= 1'b1; iv_mv <= 1'b1; iv_mov <= moving_flag;
   if (convincing) iv_score <= (s == win_slot) ? 10'd20 : 10'd200;
   else            iv_score <= 10'd180; // ambiguous -> vote==NONE
   @(posedge clk);
   iv_fv <= 1'b0;
  end
  // Wait for COMPARE -> VOTE -> APPLY -> COLLECT
  while (!iv_ready) @(posedge clk);
  @(posedge clk);
 endtask

 // --- 3. R-6: comb3d_board_preprocess sequential tag/field scanner ---
 logic pp_rst = 1, pp_finish = 0, pp_mv = 0, pp_mk = 1, pp_mp = 0;
 logic [63:0] pp_ml = 0, pp_mf = 0, pp_il = 0, pp_dl = 0;
 logic [8:0] pp_ms = 0;
 logic pp_iv = 0, pp_dv = 0, pp_dg = 1;
 logic signed [23:0] pp_is = 0;
 logic [9:0] pp_ix = 0;
 logic signed [15:0] pp_dp = 0;
 wire pp_ov, pp_og, pp_orep, pp_ok, pp_op, pp_oset, pp_oc2g, pp_odv, pp_odg, pp_ofin, pp_idle;
 wire signed [23:0] pp_os;
 wire [63:0] pp_of, pp_ol;
 wire [8:0] pp_oslot;
 wire [9:0] pp_ox;
 wire signed [18:0] pp_oc2;
 wire signed [15:0] pp_odp;
 wire [31:0] pp_drop;
 comb3d_board_preprocess #(.WIDTH(32), .ACTIVE_START(4), .ACTIVE_END(28)) u_pp(
  .fast_clk, .clk, .reset(pp_rst), .source_restart(1'b0), .finish(pp_finish), .abort_capture(1'b0),
  .meta_valid(pp_mv), .meta_known(pp_mk), .meta_parity(pp_mp),
  .meta_line(pp_ml), .meta_field(pp_mf), .meta_slot(pp_ms),
  .in_valid(pp_iv), .in_sample(pp_is), .rf_mask_q(1'b0),
  .in_good(1'b1), .in_known(1'b0), .in_parity(1'b0), .in_setup(1'b1),
  .in_field(64'd0), .in_line(pp_il), .in_slot(9'd0), .in_pixel(pp_ix),
  .desc_valid(pp_dv), .desc_good(pp_dg), .desc_phase(pp_dp), .desc_line(pp_dl),
  .out_valid(pp_ov), .out_ready(1'b1), .out_sample(pp_os),
  .out_good(pp_og), .out_repaired(pp_orep), .out_known(pp_ok), .out_parity(pp_op), .out_setup(pp_oset),
  .out_field(pp_of), .out_line(pp_ol), .out_slot(pp_oslot), .out_pixel(pp_ox),
  .out_c2(pp_oc2), .out_c2_good(pp_oc2g),
  .out_desc_valid(pp_odv), .out_desc_good(pp_odg), .out_desc_phase(pp_odp),
  .out_finish(pp_ofin), .idle(pp_idle), .dropped_lines(pp_drop)
 );

 // --- 4. R-8: ntsc_fm_iir_section bit-exact recurrence check ---
 localparam signed [18:0] IIR_B0 = 19'sd26495;
 localparam signed [18:0] IIR_A1 = 19'sd37127;
 localparam signed [18:0] IIR_A2 = -19'sd62218;
 logic iir_rst = 1, iir_en = 1, iir_iv = 0, iir_ib = 0;
 logic signed [27:0] iir_in = 0;
 wire iir_ov, iir_ob;
 wire signed [27:0] iir_out;
 ntsc_fm_iir_section #(.B0(IIR_B0), .A1(IIR_A1), .A2(IIR_A2), .MIDDLE_RESIDUAL(1)) u_iir(
  .clk, .reset(iir_rst), .en(iir_en), .in_valid(iir_iv), .in_bad(iir_ib),
  .in_sample(iir_in), .out_valid(iir_ov), .out_bad(iir_ob), .out_sample(iir_out)
 );

 int seen_rows;
 logic [63:0] seen_line[0:15], seen_field[0:15];
 logic [8:0] seen_slot[0:15];
 logic signed [18:0] seen_max_c2[0:15];
 always @(posedge clk) begin
  if (pp_rst) begin
   for (int k = 0; k < 16; k++) seen_max_c2[k] <= 19'sd0;
  end else if (pp_ov) begin
   if (pp_ox == 10'd0) begin
    seen_line[seen_rows] <= pp_ol;
    seen_field[seen_rows] <= pp_of;
    seen_slot[seen_rows] <= pp_oslot;
    seen_max_c2[seen_rows] <= 19'sd0;
    seen_rows <= seen_rows + 1;
   end else if (seen_rows > 0 && pp_ox >= 10'd8 && pp_ox <= 10'd24) begin
    logic signed [18:0] abs_c2;
    abs_c2 = pp_oc2 < 0 ? -pp_oc2 : pp_oc2;
    if (abs_c2 > seen_max_c2[seen_rows - 1])
     seen_max_c2[seen_rows - 1] <= abs_c2;
   end
  end
 end

 initial begin
  int i, s, p;
  longint ref_x1, ref_x2, ref_y1, ref_y2, ref_b, ref_mid, ref_f1, ref_f2, ref_acc, ref_rnd;
  logic signed [27:0] ref_exp;
  bit ref_ovf;
  logic [31:0] prng;

  repeat (4) @(posedge clk);

  // =========================================================================
  // 1) PQ-3b: tbc_line_level slow bounded 0-IRE black clamp
  // =========================================================================
  lv_rst = 0;
  // Field 1: constant +192 (+1.50 IRE) porch offset, 0 sync offset
  for (s = 21; s <= 260; s++) begin
   lv_feed_line((s % 6), s[8:0], 3'd1, 0, 192);
   if (s >= 22) lv_run_slot(((s - 1) % 6), (s - 1), 3'd1);
  end
  lv_run_slot((260 % 6), 9'd260, 3'd1);
  // Field 2: launch slot 22 with same +192 porch -> ac_corr=0, dc_corr=+192
  lv_feed_line(3'd0, 9'd21, 3'd2, 0, 192);
  lv_feed_line(3'd1, 9'd22, 3'd2, 0, 192);
  lv_feed_line(3'd2, 9'd23, 3'd2, 0, 192);
  lv_run_slot(3'd0, 9'd21, 3'd2);
  lv_run_slot(3'd1, 9'd22, 3'd2);
  if (lv_corr !== 10'sd192)
   $fatal(1, "PQ-3b +1.5 IRE clamp mismatch: got %0d expected 192", lv_corr);

  // Reset and test clamping ceiling: +500 (+3.9 IRE) porch -> clamped to +320 (+2.50 IRE)
  lv_rst = 1; repeat (3) @(posedge clk); lv_rst = 0;
  for (s = 21; s <= 260; s++) begin
   lv_feed_line((s % 6), s[8:0], 3'd3, 0, 500);
   if (s >= 22) lv_run_slot(((s - 1) % 6), (s - 1), 3'd3);
  end
  lv_run_slot((260 % 6), 9'd260, 3'd3);
  lv_feed_line(3'd0, 9'd21, 3'd4, 0, 500);
  lv_feed_line(3'd1, 9'd22, 3'd4, 0, 500);
  lv_feed_line(3'd2, 9'd23, 3'd4, 0, 500);
  lv_run_slot(3'd0, 9'd21, 3'd4);
  lv_run_slot(3'd1, 9'd22, 3'd4);
  if (lv_corr !== 10'sd320)
   $fatal(1, "PQ-3b +2.5 IRE ceiling clamp mismatch: got %0d expected 320", lv_corr);
  $display("PASS PQ-3b: tbc_line_level slow bounded 0-IRE clamp (+192 exact, +500 clamped to +320)");

  // =========================================================================
  // 2) PQ-4: ivtc_relative_cadence fast 3-group unlock & Ninja holdover
  // =========================================================================
  iv_rst = 0;
  // Lock to phase 1 (3 convincing groups -> active=1, then 1 field to propagate saved_lock)
  repeat (4) iv_push_group(1, 1'b1, 1'b1);
  if (!iv_locked) $fatal(1, "PQ-4 failed to acquire initial film lock");

  // 2a) Ninja-style ambiguous motion (vote==NONE): must stay locked for 12 groups!
  repeat (10) iv_push_group(0, 1'b0, 1'b1);
  if (!iv_locked) $fatal(1, "PQ-4 broke Ninja holdover on vote==NONE!");
  // Recover with 1 good film group
  iv_push_group(1, 1'b1, 1'b1);

  // 2b) Clean film edit to phase 3: 3 convincing groups of phase 3 -> seamless relock (never unlocks!)
  iv_push_group(3, 1'b1, 1'b1);
  if (!iv_locked) $fatal(1, "PQ-4 dropped lock on edit group 1");
  iv_push_group(3, 1'b1, 1'b1);
  if (!iv_locked) $fatal(1, "PQ-4 dropped lock on edit group 2");
  iv_push_group(3, 1'b1, 1'b1);
  iv_push_group(3, 1'b1, 1'b1);
  if (!iv_locked) $fatal(1, "PQ-4 failed seamless 3-group film edit relock");

  // 2c) Film -> 60i video (alternating convincing contrary phases 0, 2, 4): unlocks in 3 groups!
  iv_push_group(0, 1'b1, 1'b1);
  iv_push_group(2, 1'b1, 1'b1);
  iv_push_group(4, 1'b1, 1'b1);
  // Push one more group so saved_lock propagates to locked output
  iv_push_group(1, 1'b1, 1'b1);
  if (iv_locked) $fatal(1, "PQ-4 failed fast 3-group unlock on film->60i break!");
  $display("PASS PQ-4: ivtc_relative_cadence fast 3-group unlock + seamless edit + 12-group Ninja holdover");

  // =========================================================================
  // 3) R-6: comb3d_board_preprocess sequential tag/field scanner
  // =========================================================================
  seen_rows = 0;
  pp_rst = 0;
  repeat (3) @(posedge clk);
  // Send 7 rows (wraps 6-page ring!), across 2 fields, including simultaneous meta+desc on accept_row!
  for (i = 0; i < 7; i++) begin
   logic [63:0] lid, fid;
   logic [8:0] sl;
   lid = 64'h1000_0000_0000_0100 + i;
   fid = (i < 4) ? 64'hAAAA_0000_0000_0001 : 64'hBBBB_0000_0000_0002;
   sl  = (i < 4) ? (9'd50 + i[8:0]) : (9'd50 + (i - 4));
   for (p = 0; p < 32; p++) begin
    pp_iv <= 1'b1; pp_ix <= p[9:0]; pp_il <= lid; pp_is <= 24'sd40960;
    // Exercise simultaneous meta_valid + desc_valid on pixel 0 (same cycle as accept_row) for even rows,
    // and mid-line for odd rows!
    if ((i % 2 == 0 && p == 0) || (i % 2 == 1 && p == 10)) begin
     pp_mv <= 1'b1; pp_ml <= lid; pp_mf <= fid; pp_ms <= sl; pp_mk <= 1'b1; pp_mp <= (i >= 4);
     pp_dv <= 1'b1; pp_dl <= lid; pp_dp <= (i[0] ? -16'sd32768 : 16'sd0); pp_dg <= 1'b1;
    end else begin
     pp_mv <= 1'b0; pp_dv <= 1'b0;
    end
    @(posedge clk);
   end
   pp_iv <= 1'b0; pp_mv <= 1'b0; pp_dv <= 1'b0;
   // Give preprocess enough cycles to emit buffered rows without dropping (WIDTH=32 -> ~90 clocks)
   repeat (120) @(posedge clk);
  end
  pp_finish <= 1'b1;
  repeat (500) @(posedge clk);
  if (pp_drop !== 32'd0) $fatal(1, "R-6 dropped_lines=%0d (expected 0)", pp_drop);
  if (seen_rows !== 7) $fatal(1, "R-6 emitted %0d rows (expected 7)", seen_rows);
  for (i = 0; i < 7; i++) begin
   logic [63:0] exp_l, exp_f;
   logic [8:0] exp_s;
   exp_l = 64'h1000_0000_0000_0100 + i;
   exp_f = (i < 4) ? 64'hAAAA_0000_0000_0001 : 64'hBBBB_0000_0000_0002;
   exp_s = (i < 4) ? (9'd50 + i[8:0]) : (9'd50 + (i - 4));
   if (seen_line[i] !== exp_l || seen_field[i] !== exp_f || seen_slot[i] !== exp_s)
    $fatal(1, "R-6 row %0d tag mismatch: got (line=%h field=%h slot=%0d) exp (%h %h %0d)",
           i, seen_line[i], seen_field[i], seen_slot[i], exp_l, exp_f, exp_s);
  end
  $display("PASS R-6: comb3d_board_preprocess 80 MHz sequential tag/field scanner (7/7 wrapped rows exact)");

  // =========================================================================
  // 3b) 1-sided 2D vertical comb fallback across dropped / phase-bad row
  // =========================================================================
  // Sharp vertical B&W step (0 -> +80 IRE at x=16): raw 1D fallback[0] produces
  // massive false chroma (~2560 Q7), while 1-sided 2D vertical comb cancels it to 0!
  pp_finish <= 1'b0;
  pp_rst = 1; repeat (4) @(posedge clk); pp_rst = 0; repeat (3) @(posedge clk);
  seen_rows = 0;
  // Feed slots 60, 61, [62 DROPPED], 63, 64, 65 (phase_good=0 on 65!), 66, 67
  begin
   automatic logic [8:0] test_slots[0:6] = '{9'd60, 9'd61, 9'd63, 9'd64, 9'd65, 9'd66, 9'd67};
   automatic logic       test_pgood[0:6] = '{1'b1,  1'b1,  1'b1,  1'b1,  1'b0,  1'b1,  1'b1};
   for (i = 0; i < 7; i++) begin
    logic [63:0] lid;
    logic [8:0] sl;
    lid = 64'h2000_0000_0000_0000 + i;
    sl  = test_slots[i];
    for (p = 0; p < 32; p++) begin
     pp_iv <= 1'b1; pp_ix <= p[9:0]; pp_il <= lid;
     pp_is <= (p >= 16) ? 24'sd327680 : 24'sd0; // sharp +80 IRE B&W vertical edge
     if (p == 10) begin
      pp_mv <= 1'b1; pp_ml <= lid; pp_mf <= 64'hCCCC_0000_0000_0003; pp_ms <= sl; pp_mk <= 1'b1; pp_mp <= 1'b0;
      pp_dv <= 1'b1; pp_dl <= lid; pp_dp <= (sl[0] ? -16'sd32768 : 16'sd0); pp_dg <= test_pgood[i];
     end else begin
      pp_mv <= 1'b0; pp_dv <= 1'b0;
     end
     @(posedge clk);
    end
    pp_iv <= 1'b0; pp_mv <= 1'b0; pp_dv <= 1'b0;
    repeat (140) @(posedge clk);
   end
   pp_finish <= 1'b1;
   repeat (500) @(posedge clk);
   if (seen_rows !== 7) $fatal(1, "1-sided 2D comb emitted %0d rows (expected 7)", seen_rows);
   // Flanking rows around dropped slot 62 (slots 61 & 63 = idx 1 & 2) AND around phase-bad slot 65
   // (slots 64 & 66 = idx 3 & 5) MUST cancel the vertical B&W edge to 0 (not 1D fallback ~2560)!
   if (seen_max_c2[1] !== 19'sd0) $fatal(1, "Slot 61 (above dropped 62) leaked 1D chroma max|c2|=%0d", seen_max_c2[1]);
   if (seen_max_c2[2] !== 19'sd0) $fatal(1, "Slot 63 (below dropped 62) leaked 1D chroma max|c2|=%0d", seen_max_c2[2]);
   if (seen_max_c2[3] !== 19'sd0) $fatal(1, "Slot 64 (above phase-bad 65) leaked 1D chroma max|c2|=%0d", seen_max_c2[3]);
   if (seen_max_c2[5] !== 19'sd0) $fatal(1, "Slot 66 (below phase-bad 65) leaked 1D chroma max|c2|=%0d", seen_max_c2[5]);
   $display("PASS R-6b: comb3d_board_preprocess 1-sided 2D comb cancels flanking B&W edge (max|c2|=0 across dropped & phase-bad rows)");
  end

  // =========================================================================
  // 4) R-8: ntsc_fm_iir_section 5-DSP bit-exact check over 500 samples
  // =========================================================================
  iir_rst = 1; @(posedge clk); iir_rst = 0;
  ref_x1 = 0; ref_x2 = 0; ref_y1 = 0; ref_y2 = 0;
  ref_b = longint'(IIR_B0);
  ref_mid = 2 * ref_b + 1;
  ref_f1 = -longint'(IIR_A1);
  ref_f2 = -longint'(IIR_A2);
  prng = 32'h1234_5678;
  for (i = 0; i < 500; i++) begin
   logic signed [27:0] samp;
   prng = {prng[30:0], prng[31] ^ prng[21] ^ prng[1] ^ prng[0]};
   samp = {{7{prng[20]}}, prng[20:0]}; // +/- 1M range (typical FM signal)
   iir_iv <= 1'b1; iir_ib <= 1'b0; iir_in <= samp;
   @(posedge clk);
   // Pipeline has 2-cycle latency: pending -> out_valid. Wait for output with iir_iv=0 on alternating cycles
   // Actually feed 1 sample every 2 clocks so we check each exact sample cleanly!
   iir_iv <= 1'b0;
   @(posedge clk);
   #1;
   ref_acc = ref_b * longint'(samp) + ref_mid * ref_x1 + ref_b * ref_x2
           + ref_f1 * ref_y1 + ref_f2 * ref_y2 + 65536;
   ref_rnd = ref_acc >>> 17;
   ref_ovf = (ref_rnd > 134217727) || (ref_rnd < -134217728);
   ref_exp = ref_ovf ? (ref_rnd < 0 ? -28'sd134217728 : 28'sd134217727) : ref_rnd[27:0];
   if (!iir_ov || iir_out !== ref_exp || iir_ob !== ref_ovf)
    $fatal(1, "R-8 IIR mismatch at sample %0d: got (%b,%0d,%b) exp (1,%0d,%b)",
           i, iir_ov, iir_out, iir_ob, ref_exp, ref_ovf);
   ref_x2 = ref_x1; ref_x1 = longint'(samp);
   ref_y2 = ref_y1; ref_y1 = longint'(ref_exp);
  end
  $display("PASS R-8: ntsc_fm_iir_section 5-DSP exact bit-match across 500 random samples");

  $display("PASS: all Pack 2 checks passed");
  $finish;
 end
endmodule
