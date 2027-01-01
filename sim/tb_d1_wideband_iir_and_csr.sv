`timescale 1ns/1ps
// Self-checking testbench for D1 selectable wideband 5.4 MHz Butter6 post-FM IIR
// (ntsc_fm_iir_stream -> ntsc_fm_iir_local -> ntsc_fm_iir_block_pass -> ntsc_fm_iir_section)
// plus A1/D1 CSR CDC handshake (yiq_dnr_csr + vbi_philips_csr sel=8..13).
module tb_d1_wideband_iir_and_csr;
 logic clk = 1'b0, bus_clk = 1'b0;
 always #6.25 clk = ~clk;      // 80 MHz core_clk
 always #5.00 bus_clk = ~bus_clk; // 100 MHz hps_clk

 // --- DUT 1: ntsc_fm_iir_stream ---
 logic reset = 1'b1, finish = 1'b0, wideband = 1'b0;
 logic in_valid = 1'b0, in_good = 1'b1, in_orig = 1'b1, in_rep = 1'b0;
 logic signed [23:0] in_sample = 24'sd0;
 logic [63:0] in_index = 64'd0;
 wire in_ready, out_valid, out_good, out_orig, out_rep, drain_idle, fault, wb_applied;
 wire signed [23:0] out_sample;
 wire [63:0] out_index;

 ntsc_fm_iir_stream dut_iir (
  .clk, .reset, .finish,
  .in_valid, .in_ready, .in_sample, .in_good, .in_original_good(in_orig), .in_repaired(in_rep),
  .in_index,
  .out_valid, .out_ready(1'b1), .out_sample, .out_good, .out_original_good(out_orig), .out_repaired(out_rep),
  .out_index, .drain_idle, .fault,
  .wideband, .wideband_applied(wb_applied)
 );

 wire wb_idle_applied;
 ntsc_fm_iir_local dut_iir_idle (
  .clk, .reset, .epoch_valid(1'b0), .epoch_ready(),
  .capture_valid(1'b0), .capture_data(24'sd0), .capture_good(1'b0),
  .out_valid(), .out_ready(1'b1), .out_data(), .out_good(), .fault(), .history_level(),
  .wideband, .wideband_applied(wb_idle_applied)
 );

 // --- DUT 2: yiq_dnr_csr + vbi_philips_csr CDC integration ---
 logic bus_reset = 1'b1;
 logic cti_read = 1'b0, cti_write = 1'b0, vbi_read = 1'b0, vbi_write = 1'b0;
 logic [31:0] csr_wdata = 32'd0;
 wire [31:0] dnr_rdata, cti_rdata, vbi_rdata;
 wire cti_waitreq;
 wire [1:0] y_req, c_req, dh_req, cti_req, doc_req;
 wire mtf_req, ire0_req, deint_clr;
 wire [23:0] rf_eq_ctrl_bus;
 wire [8:0] p2_ctrl_bus;

 yiq_dnr_csr dut_csr (
  .bus_clk, .bus_reset, .core_clk(clk), .core_reset(reset),
  .read(1'b0), .write(1'b0), .writedata(csr_wdata), .byteenable(4'hF), .readdata(dnr_rdata),
  .y_requested(y_req), .c_requested(c_req), .dehalo_requested(dh_req),
  .rf_mtf_requested(mtf_req), .ire0_requested(ire0_req),
  .y_applied(2'd0), .c_applied(2'd0), .dehalo_applied(2'd0),
  .rf_mtf_applied(1'b0), .ire0_applied(1'b0),
  .cti_read, .cti_write, .cti_readdata(cti_rdata), .cti_waitrequest(cti_waitreq),
  .cti_requested(cti_req), .cti_applied(cti_req),
  .rf_eq_ctrl_bus(rf_eq_ctrl_bus),
  .p2_ctrl_bus(p2_ctrl_bus),
  .doc_mode_requested(doc_req)
 );

 logic [137:0] fake_tel = {1'b1, 1'b1, 16'h002A, 24'h123456, 24'h654321, 24'h0ABCDE, 24'h004800, 24'hFFD500};
 wire  [47:0]  fake_p2_tel = {24'hD12345, 4'h2, p2_ctrl_bus[0], p2_ctrl_bus[4], p2_ctrl_bus[3], p2_ctrl_bus[2], p2_ctrl_bus[1], 1'b1, 6'h3A, 8'h46};
 wire  [23:0]  fake_doc_temp = {4'hC, doc_req, doc_req, 16'h1234};
 wire  [23:0]  fake_doc_spat = 24'h90_ABCD;
 vbi_philips_csr dut_vbi (
  .bus_clk, .bus_reset, .core_clk(clk), .core_reset(reset),
  .read(vbi_read), .write(vbi_write), .writedata(csr_wdata), .byteenable(4'hF), .readdata(vbi_rdata),
  .f0_l16(24'd0), .f0_l17(24'd0), .f0_l18(24'd0),
  .f1_l16(24'd0), .f1_l17(24'd0), .f1_l18(24'd0),
  .valid_mask(6'd0), .field_seq(16'd0),
  .deint_status(24'd0), .deint_clear(deint_clr),
  .rf_eq_tel_bus(fake_tel), .rf_eq_req(rf_eq_ctrl_bus[16]), .fm_wb_req(rf_eq_ctrl_bus[17]),
  .p2_tel_bus(fake_p2_tel),
  .doc_temp_word(fake_doc_temp), .doc_spat_word(fake_doc_spat)
 );

 // Capture tap write and commit pulses in core_clk
 int tap_wr_seen = 0, tap_commit_seen = 0;
 logic [2:0] last_tap_idx;
 logic last_tap_imag;
 logic signed [15:0] last_tap_data;
 always_ff @(posedge clk) begin
  if (reset) begin
   tap_wr_seen <= 0; tap_commit_seen <= 0;
  end else begin
   if (rf_eq_ctrl_bus[22]) begin
    tap_wr_seen   <= tap_wr_seen + 1;
    last_tap_idx  <= rf_eq_ctrl_bus[21:19];
    last_tap_imag <= rf_eq_ctrl_bus[18];
    last_tap_data <= $signed(rf_eq_ctrl_bus[15:0]);
   end
   if (rf_eq_ctrl_bus[23]) tap_commit_seen <= tap_commit_seen + 1;
  end
 end

 localparam real PI = 3.141592653589793;

 real peak_out;
 int  out_cnt;
 always @(posedge clk) begin
  if (!reset && out_valid && out_good) begin
   if (out_cnt >= 260 && out_cnt < 900) begin
    automatic real v = real'(out_sample) / 4096.0;
    if (v < 0.0) v = -v;
    if (v > peak_out) peak_out = v;
   end
   out_cnt++;
  end
 end

 task automatic measure_tone_gain(input real freq_mhz, input logic wb_mode, output real gain_db);
  int n;
  @(negedge clk);
  reset = 1'b1; finish = 1'b0; in_valid = 1'b0; wideband = wb_mode;
  peak_out = 0.0; out_cnt = 0;
  repeat (6) @(posedge clk);
  @(negedge clk); reset = 1'b0;
  for (n = 0; n < 1300; n++) begin
   automatic real v = 50.0 * $sin(2.0 * PI * freq_mhz * real'(n) / 40.0);
   @(negedge clk);
   while (!in_ready) begin
    in_valid = 1'b0;
    @(posedge clk);
    @(negedge clk);
   end
   in_valid  = 1'b1;
   in_sample = 24'($rtoi(v * 4096.0));
   in_index  = 64'd100 + 64'(n);
   @(posedge clk);
   @(negedge clk);
   in_valid = 1'b0;
  end
  @(negedge clk); finish = 1'b1;
  for (int w = 0; w < 4000 && !drain_idle; w++) @(posedge clk);
  if (!drain_idle || fault) $fatal(1, "FAIL D1 IIR drain=%b fault=%b", drain_idle, fault);
  if (wb_applied !== wb_mode) $fatal(1, "FAIL D1 wb_applied=%b exp=%b", wb_applied, wb_mode);
  gain_db = 20.0 * $log10((peak_out + 1e-9) / 50.0);
 endtask

 task automatic vbi_read_sel(input logic [4:0] sel, input logic snap, output logic [23:0] val);
  int g;
  @(negedge bus_clk);
  csr_wdata = 32'h56420000 | ({25'd0, sel[4:3], 1'b0, snap, sel[2:0]});
  vbi_write = 1'b1; vbi_read = 1'b0;
  @(posedge bus_clk);
  @(negedge bus_clk);
  vbi_write = 1'b0; vbi_read = 1'b1;
  g = 0;
  do begin
   @(posedge bus_clk); #1; g++;
  end while (vbi_rdata[31:24] !== 8'h56 && g < 100);
  if (vbi_rdata[31:24] !== 8'h56) $fatal(1, "FAIL vbi_read_sel timeout sel=%0d rdata=%h", sel, vbi_rdata);
  val = vbi_rdata[23:0];
  @(negedge bus_clk); vbi_read = 1'b0;
 endtask

 real g42_std, g42_wb, g81_std, g81_wb;
 logic [23:0] rval;

 initial begin
  // 1. Measure 4.2 MHz & 8.1 MHz response in Standard (v1.0.2) vs Wideband (5.4 MHz Butter6)
  measure_tone_gain(4.2, 1'b0, g42_std);
  measure_tone_gain(4.2, 1'b1, g42_wb);
  measure_tone_gain(8.1, 1'b0, g81_std);
  measure_tone_gain(8.1, 1'b1, g81_wb);
  $display("PASS [1/2] D1 IIR: 4.2MHz std=%0.2f dB -> wb=%0.2f dB (+%0.2f dB) | 8.1MHz std=%0.2f dB -> wb=%0.2f dB",
           g42_std, g42_wb, g42_wb - g42_std, g81_std, g81_wb);
  if (g42_wb < -0.5 || (g42_wb - g42_std) < 1.1)
   $fatal(1, "FAIL D1 4.2 MHz wideband boost insufficient: std=%.2f wb=%.2f", g42_std, g42_wb);
  if (g81_wb > -45.0)
   $fatal(1, "FAIL D1 8.1 MHz carrier rejection insufficient: %.2f dB", g81_wb);

  // 2. Verify CSR CDC: 0x4354 unchanged, 0x5245 control + 0x525 tap write + vbi sel=8..13 readback!
  @(negedge bus_clk); bus_reset = 1'b0;
  @(negedge clk); reset = 1'b0;
  repeat (6) @(posedge bus_clk);
  // Check 0x4354 readback signature unchanged (compatible with old .ko!)
  if ((cti_rdata & 32'hfffffff0) !== 32'h43540000)
   $fatal(1, "FAIL CSR 0x4354 compat broken: %h", cti_rdata);
  // Write 0x525 tap idx=3, imag=1, data=-1234
  @(negedge bus_clk);
  csr_wdata = 32'h52500000 | (32'd3 << 17) | (32'd1 << 16) | (32'h0000_FFFF & (-16'sd1234));
  cti_write = 1'b1;
  @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0;
  repeat (15) @(posedge clk);
  // Write 0x5245 rf_eq_en=1, fm_wb=1, commit=1
  @(negedge bus_clk);
  csr_wdata = 32'h52450007;
  cti_write = 1'b1;
  @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0;
  repeat (15) @(posedge clk);
  if (tap_wr_seen != 1 || last_tap_idx != 3'd3 || last_tap_imag != 1'b1 || last_tap_data !== -16'sd1234)
   $fatal(1, "FAIL CSR tap CDC: seen=%0d idx=%0d imag=%0d data=%0d", tap_wr_seen, last_tap_idx, last_tap_imag, last_tap_data);
  if (tap_commit_seen != 1 || rf_eq_ctrl_bus[16] !== 1'b1 || rf_eq_ctrl_bus[17] !== 1'b1)
   $fatal(1, "FAIL CSR ctrl CDC: commit=%0d eq=%b wb=%b", tap_commit_seen, rf_eq_ctrl_bus[16], rf_eq_ctrl_bus[17]);
  if ((cti_rdata & 32'hfffffff0) !== 32'h43540000)
   $fatal(1, "FAIL CSR 0x4354 signature corrupted after 0x5245 write: %h", cti_rdata);

  // 2B: Verify R-3 cti_waitrequest backpressure on back-to-back tap+tap+commit writes on bus_clk!
  begin
   int wr_cyc, cm_cyc, cyc, wr_before, cm_before;
   int wait_tap2, wait_cm;
   wr_cyc = -1; cm_cyc = -1; wait_tap2 = 0; wait_cm = 0;
   wr_before = tap_wr_seen; cm_before = tap_commit_seen;
   // Tap write #1 (accepted immediately)
   @(negedge bus_clk);
   csr_wdata = 32'h52500000 | (32'd4 << 17) | (32'd0 << 16) | (32'h0000_FFFF & 16'sd11111);
   cti_write = 1'b1;
   do @(posedge bus_clk); while (cti_waitreq);
   // Back-to-back Tap write #2 (MUST observe cti_waitreq==1 until tap #1 ack returns!)
   @(negedge bus_clk);
   csr_wdata = 32'h52500000 | (32'd5 << 17) | (32'd0 << 16) | (32'h0000_FFFF & 16'sd12345);
   cti_write = 1'b1;
   #1;
   while (cti_waitreq) begin wait_tap2++; @(posedge bus_clk); #1; end
   @(posedge bus_clk);
   // Back-to-back Commit write (MUST observe cti_waitreq==1 until tap #2 ack returns!)
   @(negedge bus_clk);
   csr_wdata = 32'h52450007;
   cti_write = 1'b1;
   #1;
   while (cti_waitreq) begin wait_cm++; @(posedge bus_clk); #1; end
   @(posedge bus_clk);
   @(negedge bus_clk); cti_write = 1'b0;
   for (cyc = 0; cyc < 30; cyc++) begin
    @(posedge clk); #1;
    if (rf_eq_ctrl_bus[22] && wr_cyc < 0) wr_cyc = cyc;
    if (rf_eq_ctrl_bus[23] && cm_cyc < 0) cm_cyc = cyc;
   end
   if (wait_tap2 == 0 || wait_cm == 0 ||
       tap_wr_seen != wr_before + 2 || tap_commit_seen != cm_before + 1 ||
       last_tap_idx != 3'd5 || last_tap_data !== 16'sd12345) begin
    $fatal(1, "FAIL R-3 CSR back-to-back waitrequest: wait_tap2=%0d wait_cm=%0d wr=%0d/%0d cm=%0d/%0d idx=%0d data=%0d",
           wait_tap2, wait_cm, tap_wr_seen, wr_before + 2, tap_commit_seen, cm_before + 1, last_tap_idx, last_tap_data);
   end
   $display("PASS [2B/R-3] Back-to-back tap+tap+commit waitrequest verified (wait_tap2=%0d wait_cm=%0d, 0 dropped)!", wait_tap2, wait_cm);
  end

  // 2C: Verify ntsc_fm_iir_local wideband_applied updates immediately while idle (!fa && !ra && !oa)
  @(negedge clk); wideband = 1'b0; repeat (2) @(posedge clk); #1;
  if (wb_idle_applied !== 1'b0) $fatal(1, "FAIL idle wideband_applied=0 check: got %b", wb_idle_applied);
  @(negedge clk); wideband = 1'b1; repeat (2) @(posedge clk); #1;
  if (wb_idle_applied !== 1'b1) $fatal(1, "FAIL idle wideband_applied=1 check: got %b", wb_idle_applied);
  @(negedge clk); wideband = 1'b0; repeat (2) @(posedge clk); #1;
  if (wb_idle_applied !== 1'b0) $fatal(1, "FAIL idle wideband_applied=0 toggle-back check: got %b", wb_idle_applied);
  $display("PASS [2C] Idle ntsc_fm_iir_local wideband_applied follows wideband immediately (0->1->0)!");

  // Verify VBI CSR sel=8..13 atomic telemetry snapshot
  vbi_read_sel(5'd8, 1'b1, rval);
  if (rval !== 24'h002A_EF) $fatal(1, "FAIL sel=8 got %h exp 002AEF", rval);
  vbi_read_sel(5'd9, 1'b0, rval);
  if (rval !== 24'h123456) $fatal(1, "FAIL sel=9 got %h", rval);
  vbi_read_sel(5'd13, 1'b0, rval);
  if (rval !== 24'hFFD500) $fatal(1, "FAIL sel=13 got %h", rval);

  // 3. Verify Phase 2 CSR CDC (0x5032 write + stability filter + VBI sel=14..15 telemetry)
  if (p2_ctrl_bus !== {4'd4, 5'd0})
   $fatal(1, "FAIL P2 default reset value: %b", p2_ctrl_bus);
  @(negedge bus_clk);
  csr_wdata = 32'h5032_071F; // slope=7, all 5 enables=1
  cti_write = 1'b1;
  @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0;
  repeat (15) @(posedge clk);
  if (p2_ctrl_bus !== {4'd7, 5'b11111})
   $fatal(1, "FAIL P2 CDC write: got %b exp 0111_11111", p2_ctrl_bus);
  if ((cti_rdata & 32'hfffffff0) !== 32'h43540000)
   $fatal(1, "FAIL CSR 0x4354 signature corrupted after 0x5032 write: %h", cti_rdata);
  vbi_read_sel(5'd14, 1'b0, rval);
  if (rval !== {4'h2, 5'b11111, 1'b1, 6'h3A, 8'h46})
   $fatal(1, "FAIL sel=14 got %h", rval);
  vbi_read_sel(5'd15, 1'b0, rval);
  if (rval !== 24'hD12345)
   $fatal(1, "FAIL sel=15 got %h", rval);

  // 4. Verify v1.6.0 DOC mode CSR (0x444F0000 | 0..2, default 1, invalid 3 rejected) + VBI sel=22/23!
  if (doc_req !== 2'd1)
   $fatal(1, "FAIL DOC default reset value: got %0d exp 1", doc_req);
  @(negedge bus_clk); csr_wdata = 32'h444F_0000; cti_write = 1'b1; @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0; repeat (15) @(posedge clk);
  if (doc_req !== 2'd0) $fatal(1, "FAIL DOC write 0: got %0d", doc_req);
  @(negedge bus_clk); csr_wdata = 32'h444F_0002; cti_write = 1'b1; @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0; repeat (15) @(posedge clk);
  if (doc_req !== 2'd2) $fatal(1, "FAIL DOC write 2: got %0d", doc_req);
  @(negedge bus_clk); csr_wdata = 32'h444F_0003; cti_write = 1'b1; @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0; repeat (15) @(posedge clk);
  if (doc_req !== 2'd2) $fatal(1, "FAIL DOC invalid 3 not rejected: got %0d", doc_req);
  if ((cti_rdata & 32'hfffffff0) !== 32'h43540000)
   $fatal(1, "FAIL CSR 0x4354 signature corrupted after 0x444F write: %h", cti_rdata);
  vbi_read_sel(5'd22, 1'b0, rval);
  if (rval !== 24'hCA_1234) $fatal(1, "FAIL sel=22 got %h exp CA1234", rval);
  vbi_read_sel(5'd23, 1'b0, rval);
  if (rval !== 24'h90_ABCD) $fatal(1, "FAIL sel=23 got %h exp 90ABCD", rval);
  @(negedge bus_clk); csr_wdata = 32'h444F_0001; cti_write = 1'b1; @(posedge bus_clk);
  @(negedge bus_clk); cti_write = 1'b0; repeat (15) @(posedge clk);
  if (doc_req !== 2'd1) $fatal(1, "FAIL DOC write 1: got %0d", doc_req);
  vbi_read_sel(5'd22, 1'b0, rval);
  if (rval !== 24'hC5_1234) $fatal(1, "FAIL sel=22 after mode=1 got %h exp C51234", rval);
  $display("PASS [2/2] A1/D1/P2/DOC CSR CDC (0x4354 compat + 0x5245/0x525/0x5032/0x444F + VBI sel=8..15,22..23 telemetry)");
  $display("PASS ALL D1 WIDEBAND IIR + A1 CSR CHECKS");
  $finish;
 end
endmodule
