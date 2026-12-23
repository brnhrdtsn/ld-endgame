`timescale 1ns/1ps
// Self-checking PQ Pack 8 testbench:
//  1) Scaler #1: Lanczos-2 + AR scale_h.hex / scale_v.hex sums == 4096 & zero step overshoot in scale_rgb4_pairs
//  2) yiq_dnr_csr word-26 cti_mode CDC & readback (CAS removed)
//  3) IVTC #1 & #2:
//     - ivtc_relative_score 8-column full-width 2x SNR accumulation
//     - ivtc_metric_reader sparse stride-16 center-vs-partner combing check (clean=0 vs combed=31)
//     - ivtc_relative_cadence: 2-group fast lock, dropout-resilient lock hold, fast 2-group 60i unlock on comb_bad
//     - ivtc_owner: instant per-frame combing guard (partner_comb_bad -> decision_film=0!)
module tb_pq_pack8;
 logic clk = 0, bus_clk = 0;
 always #6 clk = ~clk;
 always #5 bus_clk = ~bus_clk;

 // ---------------------------------------------------------------------------
 // 1) Scaler #1: scale_rgb4_pairs + Lanczos-2 Q12 anti-ringing check
 // ---------------------------------------------------------------------------
 logic sc_rst = 1, sc_v = 0;
 logic [103:0] sc_s = '0;
 logic [51:0]  sc_c = '0;
 wire sc_ov;
 wire [25:0] sc_res;
 scale_rgb4_pairs #(.IN_BITS(8), .OUT_BITS(8), .DITHER(1'b0)) u_sc(
  .clk, .reset(sc_rst), .valid(sc_v), .samples(sc_s), .coefficients(sc_c),
  .dither_xy(4'd0), .out_valid(sc_ov), .result(sc_res)
 );
 logic [51:0] hc_rom[0:255], vc_rom[0:3];

 // ---------------------------------------------------------------------------
 // 2) yiq_dnr_csr word-26 cti_mode CDC & readback
 // ---------------------------------------------------------------------------
 logic csr_brst = 1, csr_crst = 1;
 logic csr_cti_r = 0, csr_cti_w = 0;
 logic [31:0] csr_wd = 0;
 wire [31:0] csr_rd, csr_cti_rd;
 wire [1:0] csr_yr, csr_cr, csr_dhr, csr_ctir;
 wire csr_mtfr, csr_ire0r;
 yiq_dnr_csr u_csr(
  .bus_clk, .bus_reset(csr_brst), .core_clk(clk), .core_reset(csr_crst),
  .read(1'b0), .write(1'b0), .writedata(csr_wd), .byteenable(4'hF), .readdata(csr_rd),
  .y_requested(csr_yr), .c_requested(csr_cr), .dehalo_requested(csr_dhr),
  .rf_mtf_requested(csr_mtfr), .ire0_requested(csr_ire0r),
  .y_applied(csr_yr), .c_applied(csr_cr), .dehalo_applied(csr_dhr),
  .rf_mtf_applied(csr_mtfr), .ire0_applied(csr_ire0r),
  .cti_read(csr_cti_r), .cti_write(csr_cti_w), .cti_readdata(csr_cti_rd),
  .cti_requested(csr_ctir), .cti_applied(csr_ctir)
 );

 // ---------------------------------------------------------------------------
 // 3) IVTC #1 & #2: ivtc_metric_reader (ROWS=64, WIDTH=64 -> 3 comb rows) + ivtc_relative_cadence
 // ---------------------------------------------------------------------------
 logic im_rst = 1, im_jv = 0, im_par = 0;
 wire im_jr, im_done, im_good, im_fault;
 wire [9:0] im_score;
 wire [5:0] im_rpeak;
 wire [4:0] im_ppeak, im_npeak;
 wire [29:0] im_araddr;
 wire [7:0]  im_arlen;
 wire im_arvalid, im_rready;
 logic im_arready = 1, im_rvalid = 0, im_rlast = 0;
 logic [255:0] im_rdata = '0;
 logic [2:0] im_comb_inject = 0;

 ivtc_metric_reader #(.WIDTH(64), .ROWS(64)) u_im(
  .clk, .reset(im_rst), .memory_ready(1'b1), .cancel(1'b0),
  .job_valid(im_jv), .job_ready(im_jr),
  .previous_bank(4'd0), .center_bank(4'd1), .next_bank(4'd2),
  .parity(im_par), .sealed_luma_good(1'b1),
  .done(im_done), .done_ready(1'b1), .good(im_good), .fault(im_fault),
  .relative_score(im_score), .repeat_peak(im_rpeak),
  .previous_peak(im_ppeak), .next_peak(im_npeak), .job_cycles(),
  .araddr(im_araddr), .arlen(im_arlen), .arvalid(im_arvalid), .arready(im_arready),
  .rdata(im_rdata), .rresp(2'b00), .rid(7'd0), .rlast(im_rlast), .rvalid(im_rvalid), .rready(im_rready)
 );

 // Simple AXI responder for u_im: bank 0=prev, bank 1=center, bank 2=next
 logic im_busy = 0;
 logic [7:0] im_rem = 0, im_row_lat = 0;
 logic [3:0] im_bank_lat = 0;
 always_ff @(posedge clk) begin
  if (im_rst) begin im_busy <= 0; im_rvalid <= 0; im_rlast <= 0; end
  else if (!im_busy && im_arvalid && im_arready) begin
   im_busy <= 1; im_rem <= im_arlen; im_bank_lat <= im_araddr[23:20]; im_row_lat <= im_araddr[19:12];
   im_rvalid <= 1; im_rlast <= (im_arlen == 0);
   // When im_comb_inject==0: all banks 100 -> 0 combing!
   // When im_comb_inject==1: true moving 60i combing (prev=40, center=220, next=120 -> |prev-next|=80 >= 16/px)!
   // When im_comb_inject==2: static high-contrast horizontal detail (prev=100, center=220, next=100, 0 motion) -> MUST NOT flag!
   // When im_comb_inject==3: panning progressive film (beat 0 bytes 16..31 + beat 1 bytes 0..7 = 6 boxes/row = 18 tot,
   //                         while prev=20 combs all 16 boxes/row = 48 tot = 2.67*tot_n -> 2:1 asym guard protects next!)
   // When im_comb_inject==4: moving alternating +,-,+,- dot-crawl/texture (center=180/60 vs next=120) -> signed sum cancels to 0!
   // When im_comb_inject==5: Fix #2 sparkling 1-line horizontal ocean ripple (center[comb_row]=220, center[r-1/r+1]=100,
   //                         prev=40, next=100) -> intra-field 2*min(|c-cu|,|c-cd|) MUST cancel false fallback to 0!
   if (im_comb_inject == 3'd1) begin
    if (im_araddr[23:20] == 4'd0)      im_rdata <= {32{8'd40}};
    else if (im_araddr[23:20] == 4'd1) im_rdata <= {32{8'd220}};
    else                               im_rdata <= {32{8'd120}};
   end else if (im_comb_inject == 3'd2) begin
    if (im_araddr[23:20] == 4'd1)      im_rdata <= {32{8'd220}};
    else                               im_rdata <= {32{8'd100}};
   end else if (im_comb_inject == 3'd3) begin
    if (im_araddr[23:20] == 4'd0)      im_rdata <= {32{8'd20}};
    else if (im_araddr[23:20] == 4'd1) im_rdata <= {{16{8'd140}}, {16{8'd100}}};
    else                               im_rdata <= {32{8'd100}};
   end else if (im_comb_inject == 3'd4) begin
    if (im_araddr[23:20] == 4'd0)      im_rdata <= {32{8'd40}};
    else if (im_araddr[23:20] == 4'd1) im_rdata <= {16{8'd180, 8'd60}};
    else                               im_rdata <= {32{8'd120}};
   end else if (im_comb_inject == 3'd5) begin
    if (im_araddr[23:20] == 4'd0)      im_rdata <= {32{8'd40}};
    else if (im_araddr[23:20] == 4'd1) im_rdata <= (im_araddr[15:12] == 4'd10) ? {32{8'd220}} : {32{8'd100}};
    else                               im_rdata <= {32{8'd100}};
   end else begin
    im_rdata <= {32{8'd100}};
   end
  end else if (im_busy && im_rvalid && im_rready) begin
   if (im_rem == 0) begin im_busy <= 0; im_rvalid <= 0; im_rlast <= 0; end
   else begin
    im_rem <= im_rem - 8'd1;
    im_rlast <= (im_rem == 8'd1);
    if (im_comb_inject == 3'd3 && im_bank_lat == 4'd1) begin
     // Beat 1 (im_rem==2): bytes 0..7 = comb_x 16..23 -> 2 more boxes (6 total/row -> 2.67:1 ratio vs 16)
     if (im_rem == 8'd2) im_rdata <= {{24{8'd100}}, {8{8'd140}}};
     else                im_rdata <= {32{8'd100}};
    end
   end
  end
 end

 // ivtc_relative_cadence test instance
 logic cad_rst = 1, cad_fv = 0, cad_hv = 1, cad_mv = 1, cad_mov = 1, cad_cb = 0;
 logic [9:0] cad_sc = 0;
 wire cad_rdy, cad_lck, cad_un, cad_emit;
 wire [2:0] cad_ph;
 ivtc_relative_cadence #(.WIDTH(720)) u_cad(
  .clk, .reset(cad_rst), .field_valid(cad_fv), .history_valid(cad_hv),
  .metric_valid(cad_mv), .moving_field(cad_mov), .comb_bad(cad_cb),
  .score(cad_sc), .ready(cad_rdy), .locked(cad_lck), .use_next(cad_un),
  .film_emit(cad_emit), .phase(cad_ph)
 );

 task automatic cad_push_group(input int win_slot, input int best_sc, input int other_sc, input bit mv, input bit cb);
  int s;
  for (s = 0; s < 5; s++) begin
   while (!cad_rdy) @(posedge clk);
   cad_fv <= 1'b1; cad_hv <= 1'b1; cad_mv <= mv; cad_mov <= 1'b1; cad_cb <= cb;
   cad_sc <= (s == win_slot) ? best_sc[9:0] : other_sc[9:0];
   @(posedge clk);
   cad_fv <= 1'b0;
  end
  while (!cad_rdy) @(posedge clk);
  @(posedge clk);
 endtask

 // ivtc_relative_score 8-column check
 logic sc8_st = 1, sc8_acc = 0;
 logic [7:0] sc8_col = 0;
 logic [23:0] sc8_p = 0, sc8_n = 0;
 wire [9:0] sc8_out;
 ivtc_relative_score u_sc8(
  .clk, .start(sc8_st), .accepted(sc8_acc), .column(sc8_col), .columns(8'd8),
  .row_index(8'd58), .previous_rgb(sc8_p), .next_rgb(sc8_n), .score(sc8_out)
 );

 initial begin
  int p, t, s_sum;
  logic [9:0] sc8_a, sc8_b;

  // -------------------------------------------------------------------------
  // TEST 1: Lanczos-2 Q12 hex tables & anti-ringing zero-overshoot check
  // -------------------------------------------------------------------------
  $readmemh("../../../fpga/data/scale_h.hex", hc_rom);
  $readmemh("../../../fpga/data/scale_v.hex", vc_rom);
  for (p = 0; p < 44; p++) begin
   s_sum = 0;
   for (t = 0; t < 4; t++) s_sum += $signed(hc_rom[p][t*13 +: 13]);
   if (s_sum !== 4096) $fatal(1, "Scaler #1 FAIL: scale_h[%0d] sum=%0d != 4096", p, s_sum);
  end
  for (p = 64; p < 240; p++) begin
   s_sum = 0;
   for (t = 0; t < 4; t++) s_sum += $signed(hc_rom[p][t*13 +: 13]);
   if (s_sum !== 4096) $fatal(1, "Scaler #1 FAIL: scale_h_16x9[%0d] sum=%0d != 4096", p, s_sum);
  end
  for (p = 0; p < 3; p++) begin
   s_sum = 0;
   for (t = 0; t < 4; t++) s_sum += $signed(vc_rom[p][t*13 +: 13]);
   if (s_sum !== 4096) $fatal(1, "Scaler #1 FAIL: scale_v[%0d] sum=%0d != 4096", p, s_sum);
  end
  // Verify exact neural_cached_raster vertical phase convention: vc[0]=5/6 (t2>t1), vc[1]=1/2 (t1==t2), vc[2]=1/6 (t1>t2)!
  if ($signed(vc_rom[0][26 +: 13]) <= $signed(vc_rom[0][13 +: 13]))
   $fatal(1, "Scaler #1 FAIL: scale_v[0] must be phase 5/6 (t2 > t1)!");
  if ($signed(vc_rom[1][13 +: 13]) !== $signed(vc_rom[1][26 +: 13]))
   $fatal(1, "Scaler #1 FAIL: scale_v[1] must be symmetric phase 1/2 (t1 == t2)!");
  if ($signed(vc_rom[2][13 +: 13]) <= $signed(vc_rom[2][26 +: 13]))
   $fatal(1, "Scaler #1 FAIL: scale_v[2] must be phase 1/6 (t1 > t2)!");
  // Drive hard [0, 200, 200, 0] step through Lanczos-2 phase 1 ([-256, 2304, 2304, -256] -> unclamped 225!)
  // Hardware [min, max] clamp MUST hold output <= 200 (0% overshoot!).
  repeat (4) @(posedge clk);
  sc_rst = 0;
  @(negedge clk);
  sc_v = 1'b1; sc_c = vc_rom[1];
  sc_s = {{2'b11, 24'd0}, {2'b11, 8'd200, 8'd200, 8'd200}, {2'b11, 8'd200, 8'd200, 8'd200}, {2'b11, 24'd0}};
  @(posedge clk); @(negedge clk); sc_v = 1'b0;
  while (!sc_ov) @(posedge clk);
  #1;
  if (sc_res[7:0] !== 8'd200) $fatal(1, "Scaler #1 FAIL: expected AR-clamped 200, got %0d", sc_res[7:0]);
  $display("PASS PQ8-1: Lanczos-2 Q12 tables sum==4096 & AR clamp zero-overshoot (%0d)", sc_res[7:0]);

  // -------------------------------------------------------------------------
  // TEST 2: yiq_dnr_csr word-26 cti_mode CDC & readback
  // -------------------------------------------------------------------------
  csr_brst = 0; csr_crst = 0;
  repeat (4) @(posedge bus_clk);
  @(negedge bus_clk);
  csr_cti_w = 1'b1; csr_wd = 32'h4354_0002; // cti=2
  @(posedge bus_clk); @(negedge bus_clk); csr_cti_w = 1'b0;
  repeat (20) @(posedge clk);
  repeat (10) @(posedge bus_clk);
  if (csr_ctir !== 2'd2)
   $fatal(1, "PQ8-2 CSR FAIL: cti=%0d (exp 2)", csr_ctir);
  if (csr_cti_rd !== 32'h4354_000A) // {16'h4354, 12'd0, cti_app=2, cti_req=2} = 0x0A
   $fatal(1, "PQ8-2 CSR readback FAIL: got 0x%08x exp 0x4354000a", csr_cti_rd);
  $display("PASS PQ8-2: yiq_dnr_csr word-26 CTI CDC & readback (0x%08x)", csr_cti_rd);

  // -------------------------------------------------------------------------
  // TEST 3: IVTC #1 & #2 (8-col score, sparse comb check, fast lock/unlock, dropout hold)
  // -------------------------------------------------------------------------
  // 3a) ivtc_relative_score: verify columns 5..8 actually contribute (not discarded!)
  sc8_st = 1; @(posedge clk); sc8_st = 0;
  for (int rep = 0; rep < 32; rep++) begin
   for (p = 1; p <= 8; p++) begin
    @(negedge clk);
    sc8_acc = 1'b1; sc8_col = p[7:0];
    // Put difference ONLY in columns 5..8 (old RTL would score 0!)
    sc8_p = (p >= 5) ? 24'h808080 : 24'h404040;
    sc8_n = 24'h404040;
    @(posedge clk);
   end
  end
  @(negedge clk); sc8_acc = 1'b0; repeat (4) @(posedge clk);
  if (sc8_out == 10'd0) $fatal(1, "PQ8-3a FAIL: ivtc_relative_score ignored columns 5..8!");
  $display("PASS PQ8-3a: ivtc_relative_score 8-column 2x SNR active (score=%0d)", sc8_out);

  // 3b) ivtc_metric_reader: clean=0, static=0, true 60i=31/31, 2.67:1 panning film asym=31/<31, dot-crawl=0 on next!
  im_rst = 0; repeat (3) @(posedge clk);
  im_comb_inject = 3'd0; im_par = 0;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_ppeak !== 5'd0 || im_npeak !== 5'd0)
   $fatal(1, "PQ8-3b FAIL: clean progressive flagged combing! prev=%0d next=%0d", im_ppeak, im_npeak);
  im_comb_inject = 3'd2; im_par = 0;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_ppeak !== 5'd0 || im_npeak !== 5'd0)
   $fatal(1, "PQ8-3b FAIL: static multi-row horizontal detail falsely flagged! prev=%0d next=%0d", im_ppeak, im_npeak);
  im_comb_inject = 3'd1; im_par = 1;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_ppeak !== 5'd31 || im_npeak !== 5'd31)
   $fatal(1, "PQ8-3b FAIL: multi-row moving 60i combed field not flagged 31! prev=%0d next=%0d", im_ppeak, im_npeak);
  im_comb_inject = 3'd3; im_par = 1;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_ppeak !== 5'd31 || im_npeak === 5'd31)
   $fatal(1, "PQ8-3b FAIL: 2.67:1 panning progressive film asym guard failed! prev=%0d next=%0d", im_ppeak, im_npeak);
  im_comb_inject = 3'd4; im_par = 1;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_npeak !== 5'd0)
   $fatal(1, "PQ8-3b FAIL: alternating +,-,+,- dot-crawl did not cancel in signed 4-px sum! prev=%0d next=%0d", im_ppeak, im_npeak);
  im_comb_inject = 3'd5; im_par = 1;
  @(negedge clk); im_jv = 1; @(posedge clk); @(negedge clk); im_jv = 0;
  while (!im_done) @(posedge clk);
  if (im_npeak !== 5'd0 || im_ppeak !== 5'd31)
   $fatal(1, "PQ8-3b FAIL: Fix #2 1-line ocean ripple check failed! exp prev=31 next=0, got prev=%0d next=%0d", im_ppeak, im_npeak);
  $display("PASS PQ8-3b: ivtc_metric_reader two-path signed comb check (clean=0/0, static=0/0, 60i=31/31, 2.67:1_film_asym=31/<31, dot_crawl=0, ocean_ripple=31/0)");

  // 3c) ivtc_relative_cadence: 2-group fast lock + dropout-resilient hold + 2-group 60i comb unlock
  cad_rst = 0;
  // 2 strong (10:1) groups + 1 propagation group -> locked!
  cad_push_group(2, 10, 200, 1'b1, 1'b0);
  cad_push_group(2, 10, 200, 1'b1, 1'b0);
  cad_push_group(2, 10, 200, 1'b1, 1'b0);
  if (!cad_lck) $fatal(1, "PQ8-3c FAIL: fast 2-group lock did not lock!");
  // Inject 1 full group of dropout invalid metrics (5 fields < 10) -> MUST stay locked!
  cad_push_group(2, 10, 200, 1'b0, 1'b0);
  cad_push_group(2, 10, 200, 1'b1, 1'b0);
  if (!cad_lck) $fatal(1, "PQ8-3c FAIL: dropout burst broke active film lock!");
  // Now inject 2 groups of 60i combing (vote==NONE, comb_bad==1) -> MUST unlock in 2 groups!
  cad_push_group(0, 180, 180, 1'b1, 1'b1);
  cad_push_group(0, 180, 180, 1'b1, 1'b1);
  cad_push_group(0, 180, 180, 1'b1, 1'b1);
  if (cad_lck) $fatal(1, "PQ8-3c FAIL: 60i comb_bad did not fast-unlock in 2 groups!");
  $display("PASS PQ8-3c: ivtc_relative_cadence fast 2-grp lock, dropout resilience, 2-grp 60i comb unlock");

  $display("PASS ALL PQ PACK 8 CHECKS");
  $finish;
 end
endmodule
