`timescale 1ns/1ps
module tb_ntsc_fm_analytic_conj;
 logic clk = 0;
 always #6.25 clk = ~clk; // 80 MHz

 // ---- DUT 1: ntsc_rf_analytic65 ----
 logic reset = 1, en = 1, in_valid = 0, in_good = 0, rf_mtf_mode = 0;
 logic [9:0] in_sample = 10'd512;
 logic [63:0] in_index = 64'd0;
 wire in_ready, a_valid, a_good, a_drain, rf_mtf_applied;
 wire signed [17:0] a_i, a_q;
 wire [63:0] a_index;

 ntsc_rf_analytic65 #(
  .I_COEFFICIENT_FILE("../../../fpga/data/analytic65_i.bin"),
  .Q_COEFFICIENT_FILE("../../../fpga/data/analytic65_q.bin"),
  .OUTER_I_COEFFICIENT_FILE("../../../fpga/data/analytic65_outer_i.bin"),
  .OUTER_Q_COEFFICIENT_FILE("../../../fpga/data/analytic65_outer_q.bin"),
  .SHIFT(13)
 ) dut_analytic (
  .clk, .reset, .en, .rf_mtf_mode, .rf_mtf_applied, .in_valid, .in_good, .in_ready,
  .in_sample, .in_index,
  .out_valid(a_valid), .out_good(a_good),
  .out_i(a_i), .out_q(a_q), .out_index(a_index), .drain_idle(a_drain)
 );

 // ---- DUT 2: ntsc_fm_conj_phase (chained behind analytic65) ----
 wire c_valid, c_good, c_supp, c_drain;
 wire [23:0] c_delta;
 wire [36:0] c_power;
 wire [63:0] c_index;

 ntsc_fm_conj_phase #(
  .RF_POWER_MIN(37'd6028210),
  .INV_TABLE_FILE("../../../fpga/data/fm_inv_pwl.hex"),
  .ATAN_TABLE_FILE("../../../fpga/data/fm_atan_pwl.hex")
 ) dut_conj (
  .clk, .reset, .en,
  .in_valid(a_valid), .in_good(a_good),
  .in_i(a_i), .in_q(a_q), .in_index(a_index),
  .out_valid(c_valid), .out_good(c_good), .out_supported(c_supp),
  .out_delta(c_delta), .out_power(c_power), .out_index(c_index),
  .drain_idle(c_drain)
 );

 // ---- Standalone DUT 2b: ntsc_fm_conj_phase for direct octant/amplitude sweep ----
 logic s_reset = 1, s_en = 1, s_in_valid = 0, s_in_good = 0;
 logic signed [17:0] s_in_i = 0, s_in_q = 0;
 logic [63:0] s_in_index = 0;
 wire s_valid, s_good, s_supp, s_drain;
 wire [23:0] s_delta;
 wire [36:0] s_power;
 wire [63:0] s_index;

 ntsc_fm_conj_phase #(
  .RF_POWER_MIN(37'd6028210),
  .INV_TABLE_FILE("../../../fpga/data/fm_inv_pwl.hex"),
  .ATAN_TABLE_FILE("../../../fpga/data/fm_atan_pwl.hex")
 ) dut_conj_standalone (
  .clk, .reset(s_reset), .en(s_en),
  .in_valid(s_in_valid), .in_good(s_in_good),
  .in_i(s_in_i), .in_q(s_in_q), .in_index(s_in_index),
  .out_valid(s_valid), .out_good(s_good), .out_supported(s_supp),
  .out_delta(s_delta), .out_power(s_power), .out_index(s_index),
  .drain_idle(s_drain)
 );

 // ---- Standalone DUT 2c: ntsc_fm_conj_phase with A3 ML-EWCD enabled ----
 logic e_reset = 1, e_en = 1, e_in_valid = 0, e_in_good = 0;
 logic signed [17:0] e_in_i = 0, e_in_q = 0;
 logic [63:0] e_in_index = 0;
 wire e_valid, e_good, e_supp, e_drain;
 wire [23:0] e_delta;
 wire [36:0] e_power;
 wire [63:0] e_index;

 ntsc_fm_conj_phase #(
  .RF_POWER_MIN(37'd6028210),
  .INV_TABLE_FILE("../../../fpga/data/fm_inv_pwl.hex"),
  .ATAN_TABLE_FILE("../../../fpga/data/fm_atan_pwl.hex"),
  .ENABLE_ML_EWCD(1'b1)
 ) dut_conj_ewcd (
  .clk, .reset(e_reset), .en(e_en),
  .in_valid(e_in_valid), .in_good(e_in_good),
  .in_i(e_in_i), .in_q(e_in_q), .in_index(e_in_index),
  .out_valid(e_valid), .out_good(e_good), .out_supported(e_supp),
  .out_delta(e_delta), .out_power(e_power), .out_index(e_index),
  .drain_idle(e_drain)
 );
 // Golden reference coefficients (Profile 0 Balanced + Profile 1 Outer CLV)
 logic signed [17:0] ci [0:64];
 logic signed [17:0] cq [0:64];
 logic signed [17:0] co_i [0:64];
 logic signed [17:0] co_q [0:64];
 initial begin
  $readmemb("../../../fpga/data/analytic65_i.bin", ci);
  $readmemb("../../../fpga/data/analytic65_q.bin", cq);
  $readmemb("../../../fpga/data/analytic65_outer_i.bin", co_i);
  $readmemb("../../../fpga/data/analytic65_outer_q.bin", co_q);
 end

 // Golden queue for analytic65 outputs
 typedef struct {
  logic        good;
  logic signed [17:0] gi, gq;
  logic [63:0] idx;
 } a_exp_t;
 a_exp_t a_q_exp[$];

 logic signed [10:0] ref_hist [0:64];
 logic [64:0] ref_ghist;
 logic ref_have = 0;
 logic [63:0] ref_last_idx = 0;
 int ref_count = 0;
 int a_checked = 0;

 task automatic push_ref(input logic good, input logic [9:0] samp, input logic [63:0] idx, input logic prof);
  logic g;
  logic signed [10:0] cent;
  longint sum_i, sum_q, ri, rq;
  logic clip_i, clip_q;
  a_exp_t item;
  g = good && (!ref_have || (ref_last_idx != 64'hffff_ffff_ffff_ffff && idx == ref_last_idx + 64'd1));
  cent = 11'($signed({1'b0, samp, 1'b0}) - 12'sd1023);
  for (int k = 64; k > 0; k--) begin
   ref_hist[k] = ref_hist[k-1];
   ref_ghist[k] = ref_ghist[k-1];
  end
  ref_hist[0] = g ? cent : 11'sd0;
  ref_ghist[0] = g;
  ref_have = 1;
  ref_last_idx = idx;
  if (ref_count >= 32 && idx >= 32) begin
   sum_i = 0; sum_q = 0;
   for (int k = 0; k < 65; k++) begin
    sum_i += longint'(prof ? co_i[k] : ci[k]) * longint'(ref_hist[k]);
    sum_q += longint'(prof ? co_q[k] : cq[k]) * longint'(ref_hist[k]);
   end
   ri = (sum_i + 64'sd4096) >>> 13;
   rq = (sum_q + 64'sd4096) >>> 13;
   clip_i = (ri > 131071) || (ri < -131072);
   clip_q = (rq > 131071) || (rq < -131072);
   item.good = (&ref_ghist) && !clip_i && !clip_q;
   item.gi = clip_i ? (ri < 0 ? -18'sd131072 : 18'sd131071) : 18'(ri);
   item.gq = clip_q ? (rq < 0 ? -18'sd131072 : 18'sd131071) : 18'(rq);
   item.idx = idx - 64'd32;
   a_q_exp.push_back(item);
  end
  if (ref_count < 65) ref_count++;
 endtask

 // Monitor analytic65 bit-exactness on every clock!
 always @(posedge clk) begin
  if (!reset && en && a_valid) begin
   a_exp_t exp;
   if (a_q_exp.size() == 0) begin
    $display("FAIL analytic65 unexpected output idx=%0d", a_index);
    $fatal(1);
   end
   exp = a_q_exp.pop_front();
   if (a_good !== exp.good || a_i !== exp.gi || a_q !== exp.gq || a_index !== exp.idx) begin
    $display("FAIL analytic65 mismatch at #%0d: got (g=%b i=%0d q=%0d idx=%0d) exp (g=%b i=%0d q=%0d idx=%0d)",
     a_checked, a_good, a_i, a_q, a_index, exp.good, exp.gi, exp.gq, exp.idx);
    $fatal(1);
   end
   a_checked++;
  end
 end

 // Collect chained FM outputs for frequency/rejection checks
 real fm_mhz_vals[$];
 always @(posedge clk) begin
  if (!reset && en && c_valid && c_good) begin
   real mhz;
   mhz = (real'(c_delta) / 16777216.0) * 40.0;
   fm_mhz_vals.push_back(mhz);
  end
 end

 // Standalone conj_phase golden queue
 typedef struct {
  logic good, supp;
  logic [23:0] exp_delta;
  logic [36:0] exp_power;
  logic [63:0] exp_idx;
  logic is_zero;
 } c_exp_t;
 c_exp_t s_q_exp[$];
 logic s_prev_v = 0, s_prev_ok = 0, s_prev_supp = 0;
 logic signed [17:0] s_prev_i = 0, s_prev_q = 0;
 logic [36:0] s_prev_p = 0;
 logic [63:0] s_prev_idx = 0;
 int s_checked = 0;
 int s_max_err = 0;

 task automatic push_s_ref(input logic good, input logic signed [17:0] vi, input logic signed [17:0] vq, input logic [63:0] idx);
  longint p, r, x;
  logic cur_ok, contig;
  real ang;
  int ref24;
  c_exp_t item;
  p = longint'(vi)*longint'(vi) + longint'(vq)*longint'(vq);
  cur_ok = good && (p >= 6028210);
  contig = s_prev_v && (s_prev_idx != 64'hffff_ffff_ffff_ffff) && (idx == s_prev_idx + 64'd1);
  if (s_prev_v) begin
   r = longint'(vi)*longint'(s_prev_i) + longint'(vq)*longint'(s_prev_q);
   x = longint'(vq)*longint'(s_prev_i) - longint'(vi)*longint'(s_prev_q);
   if (r == 0 && x == 0) begin
    ref24 = 0;
    item.is_zero = 1;
   end else begin
    ang = $atan2(real'(x), real'(r));
    if (ang < 0.0) ang = ang + 6.283185307179586;
    ref24 = int'($floor(ang / 6.283185307179586 * 16777216.0 + 0.5)) & 24'hffffff;
    item.is_zero = 0;
   end
   item.exp_delta = 24'(ref24);
   item.good = cur_ok && s_prev_ok && contig && (ref24 > 0) && (ref24 < 8388608);
   item.supp = good && s_prev_supp && contig;
   item.exp_power = (37'(p) < s_prev_p) ? 37'(p) : s_prev_p;
   item.exp_idx = s_prev_idx;
   s_q_exp.push_back(item);
  end
  s_prev_v = 1; s_prev_ok = cur_ok; s_prev_supp = good;
  s_prev_i = vi; s_prev_q = vq; s_prev_p = 37'(p); s_prev_idx = idx;
 endtask

 always @(posedge clk) begin
  if (!s_reset && s_en && s_valid) begin
   c_exp_t exp;
   int err;
   if (s_q_exp.size() == 0) begin
    $display("FAIL standalone conj_phase unexpected output");
    $fatal(1);
   end
   exp = s_q_exp.pop_front();
   err = int'(s_delta) - int'(exp.exp_delta);
   if (err > 8388608) err -= 16777216;
   if (err < -8388608) err += 16777216;
   if (err < 0) err = -err;
   if (err > s_max_err) s_max_err = err;
   if (err > 35 || s_supp !== exp.supp || s_power !== exp.exp_power || s_index !== exp.exp_idx ||
       (exp.is_zero && s_delta !== 0) ||
       ((!exp.is_zero && exp.exp_delta > 100 && exp.exp_delta < 8388500) && s_good !== exp.good)) begin
    $display("FAIL standalone conj_phase #%0d: delta=%0d exp=%0d err=%0d g=%b/%b supp=%b/%b p=%0d/%0d idx=%0d/%0d",
     s_checked, s_delta, exp.exp_delta, err, s_good, exp.good, s_supp, exp.supp, s_power, exp.exp_power, s_index, exp.exp_idx);
    $fatal(1);
   end
   s_checked++;
  end
 end

 int unsigned rng = 32'h1234_5678;
 function automatic int unsigned next_rng();
  rng = rng ^ (rng << 13);
  rng = rng ^ (rng >> 17);
  rng = rng ^ (rng << 5);
  return rng;
 endfunction

 task automatic drive_tone(input real freq_mhz, input real aud_amp, input int n_samples, input logic do_stalls, input logic prof_mode, output real mean_mhz, output real rms_ire);
  real ph, val, sum_f, sum_sq, mean_f;
  int code, start_q;
  logic [63:0] idx;
  // Reset both DUTs cleanly
  @(negedge clk);
  reset = 1; in_valid = 0; en = 1; rf_mtf_mode = prof_mode;
  a_q_exp.delete(); fm_mhz_vals.delete();
  ref_have = 0; ref_count = 0; ref_ghist = 0;
  for (int k = 0; k < 65; k++) ref_hist[k] = 0;
  repeat (4) @(posedge clk);
  @(negedge clk); reset = 0;
  // Wait 2 idle clocks so profile_active latches prof_mode cleanly before first sample
  repeat (2) @(posedge clk);
  if (rf_mtf_applied !== prof_mode) begin
   $display("FAIL rf_mtf_applied=%b expected %b after idle latch", rf_mtf_applied, prof_mode);
   $fatal(1);
  end

  idx = 64'd100;
  for (int n = 0; n < n_samples; n++) begin
   ph = 6.283185307179586 * freq_mhz * real'(n) / 40.0;
   val = 0.72 * $cos(ph)
       + aud_amp * $cos(6.283185307179586 * 2.30 * real'(n) / 40.0)
       + aud_amp * $cos(6.283185307179586 * 2.81 * real'(n) / 40.0);
   code = int'($floor(511.5 + 511.5 * val + 0.5));
   if (code < 0) code = 0; if (code > 1023) code = 1023;

   // Wait until in_ready, exercising optional stalls
   do begin
    @(negedge clk);
    en = do_stalls ? ((next_rng() & 3) != 0) : 1'b1;
    in_valid = 1'b1;
    in_good = 1'b1;
    in_sample = 10'(code);
    in_index = idx;
    @(posedge clk);
   end while (!(en && in_ready));
   push_ref(1'b1, 10'(code), idx, rf_mtf_applied);
   idx = idx + 64'd1;
  end
  // Drain
  @(negedge clk); in_valid = 0; en = 1;
  repeat (30) @(posedge clk);

  start_q = 40;
  sum_f = 0.0;
  for (int k = start_q; k < fm_mhz_vals.size(); k++) sum_f += fm_mhz_vals[k];
  mean_f = sum_f / real'(fm_mhz_vals.size() - start_q);
  sum_sq = 0.0;
  for (int k = start_q; k < fm_mhz_vals.size(); k++) begin
   real df;
   df = (fm_mhz_vals[k] - mean_f) * 1.0e6 / (1.7e6 / 140.0);
   sum_sq += df * df;
  end
  mean_mhz = mean_f;
  rms_ire = $sqrt(sum_sq / real'(fm_mhz_vals.size() - start_q));
 endtask

 initial begin
  real m_mhz, r_ire;
  // 1. Standalone octant/amplitude/stall/discontinuity sweep on ntsc_fm_conj_phase
  s_reset = 1; s_en = 1; s_in_valid = 0;
  repeat (4) @(posedge clk);
  @(negedge clk); s_reset = 0;
  begin
   automatic logic [63:0] sidx = 64'd1000;
   for (int k = 0; k < 4000; k++) begin
    automatic int unsigned r = next_rng();
    automatic real ang = (real'(k % 360) * 6.283185307179586 / 360.0) + real'(r & 255) * 1e-4;
    automatic real mag = (k % 100 == 0) ? 0.0 : (k % 20 == 0) ? 1000.0 : (500.0 + real'(r[23:8]));
    automatic int vi = int'($floor(mag * $cos(ang)));
    automatic int vq = int'($floor(mag * $sin(ang)));
    if (vi > 131071) vi = 131071; if (vi < -131072) vi = -131072;
    if (vq > 131071) vq = 131071; if (vq < -131072) vq = -131072;
    @(negedge clk);
    s_en = (r[2:0] != 0);
    s_in_valid = s_en && (r[4:3] != 0);
    s_in_good = (r[7:5] != 0);
    s_in_i = 18'(vi);
    s_in_q = 18'(vq);
    s_in_index = sidx;
    if (s_en && s_in_valid) begin
     push_s_ref(s_in_good, s_in_i, s_in_q, s_in_index);
     sidx = (r[12:8] == 5'h1f) ? (sidx + 64'd5) : (sidx + 64'd1);
    end
    @(posedge clk);
   end
   @(negedge clk); s_en = 1; s_in_valid = 0;
   repeat (15) @(posedge clk);
   if (!s_drain) begin $display("FAIL standalone drain_idle"); $fatal(1); end
  end
  $display("PASS standalone ntsc_fm_conj_phase: %0d vectors checked, max_err=%0d LSBs", s_checked, s_max_err);

  // 2. End-to-end analytic65 -> conj_phase on 7.6 MHz, 8.1 MHz, 9.3 MHz (Profile 0 Balanced)
  drive_tone(7.6, 0.0, 260, 1'b1, 1'b0, m_mhz, r_ire);
  $display("Tone 7.600 MHz (P0 stalls): meas=%0.6f MHz, raw_rms=%0.4f IRE", m_mhz, r_ire);
  if ((m_mhz - 7.6) > 0.005 || (7.6 - m_mhz) > 0.005 || r_ire > 1.2) $fatal(1);

  drive_tone(8.1, 0.0, 260, 1'b1, 1'b0, m_mhz, r_ire);
  $display("Tone 8.100 MHz (P0 stalls): meas=%0.6f MHz, raw_rms=%0.4f IRE", m_mhz, r_ire);
  if ((m_mhz - 8.1) > 0.005 || (8.1 - m_mhz) > 0.005 || r_ire > 1.2) $fatal(1);

  drive_tone(9.3, 0.0, 260, 1'b0, 1'b0, m_mhz, r_ire);
  $display("Tone 9.300 MHz (P0):        meas=%0.6f MHz, raw_rms=%0.4f IRE", m_mhz, r_ire);
  if ((m_mhz - 9.3) > 0.005 || (9.3 - m_mhz) > 0.005 || r_ire > 1.2) $fatal(1);

  // 3. Strong -15 dBc Audio L (2.30 MHz) + Audio R (2.81 MHz) rejection test on BOTH profiles!
  drive_tone(8.1, 0.12, 320, 1'b0, 1'b0, m_mhz, r_ire);
  $display("Tone 8.100 MHz + -15dBc Aud L/R (P0): meas=%0.6f MHz, raw_rms=%0.4f IRE", m_mhz, r_ire);
  if ((m_mhz - 8.1) > 0.005 || (8.1 - m_mhz) > 0.005 || r_ire > 1.8) $fatal(1);

  drive_tone(8.1, 0.12, 320, 1'b1, 1'b1, m_mhz, r_ire);
  $display("Tone 8.100 MHz + -15dBc Aud L/R (P1): meas=%0.6f MHz, raw_rms=%0.4f IRE", m_mhz, r_ire);
  if ((m_mhz - 8.1) > 0.005 || (8.1 - m_mhz) > 0.005 || r_ire > 1.8) $fatal(1);

  // 4. Live mid-stream toggle 0 -> 1 -> 0 with bit-exact sample-boundary checking
  begin
   automatic logic [63:0] tidx = 64'd100;
   @(negedge clk);
   reset = 1; in_valid = 0; en = 1; rf_mtf_mode = 1'b0;
   a_q_exp.delete(); fm_mhz_vals.delete();
   ref_have = 0; ref_count = 0; ref_ghist = 0;
   for (int k = 0; k < 65; k++) ref_hist[k] = 0;
   repeat (4) @(posedge clk);
   @(negedge clk); reset = 0;
   repeat (2) @(posedge clk);
   for (int n = 0; n < 240; n++) begin
    automatic real ph = 6.283185307179586 * 8.1 * real'(n) / 40.0;
    automatic int code = int'($floor(511.5 + 511.5 * 0.72 * $cos(ph) + 0.5));
    automatic logic used_prof;
    if (n == 90) rf_mtf_mode = 1'b1;
    if (n == 170) rf_mtf_mode = 1'b0;
    do begin
     @(negedge clk);
     en = 1'b1; in_valid = 1'b1; in_good = 1'b1; in_sample = 10'(code); in_index = tidx;
     used_prof = rf_mtf_applied;
     @(posedge clk);
    end while (!(en && in_ready));
    push_ref(1'b1, 10'(code), tidx, used_prof);
    tidx = tidx + 64'd1;
   end
   @(negedge clk); in_valid = 0; en = 1;
   repeat (30) @(posedge clk);
   if (rf_mtf_applied !== 1'b0) begin $display("FAIL final rf_mtf_applied"); $fatal(1); end
   $display("PASS live mid-stream RF MTF 0->1->0 toggle bit-exact!");
  end

  if (!a_drain || !c_drain) begin $display("FAIL drain_idle a=%b c=%b", a_drain, c_drain); $fatal(1); end

  // 5. A3 ML-EWCD optical-pit bridging test (1-, 3-, 5-sample pits bridged < 2 IRE; 12-sample scratch passed through!)
  begin
   automatic real max_pit_err_ire = 0.0;
   automatic int pit_bridged_cnt = 0;
   automatic int wide_low_pwr_cnt = 0;
   automatic real true_mhz = 8.60; // ~+41 IRE video tone
   e_reset = 1; e_en = 1; e_in_valid = 0;
   repeat (4) @(posedge clk);
   @(negedge clk); e_reset = 0;
   for (int n = 0; n < 300; n++) begin
    automatic real ph = 6.283185307179586 * true_mhz * real'(n) / 40.0;
    automatic real amp = 32000.0;
    automatic int vi, vq;
    // Inject 1-sample pit at n=100, 3-sample pit at n=130..132, 5-sample pit at n=160..164, 12-sample scratch at n=210..221
    if (n == 100 || (n >= 130 && n <= 132) || (n >= 160 && n <= 164) || (n >= 210 && n <= 221)) begin
     // Carrier collapses to 2% with flipped phase (would cause huge >100 IRE FM click!)
     vi = int'($floor(600.0 * $cos(ph + 2.8)));
     vq = int'($floor(600.0 * $sin(ph + 2.8)));
    end else begin
     vi = int'($floor(amp * $cos(ph)));
     vq = int'($floor(amp * $sin(ph)));
    end
    @(negedge clk);
    e_in_valid = 1'b1; e_in_good = 1'b1;
    e_in_i = 18'(vi); e_in_q = 18'(vq); e_in_index = 64'(n);
    @(posedge clk);
    #1;
    if (e_valid) begin
     automatic real m_f = (real'(e_delta) / 16777216.0) * 40.0;
     automatic real e_ire = (m_f - true_mhz) * 1.0e6 / (1.7e6 / 140.0);
     if (e_ire < 0.0) e_ire = -e_ire;
     if ((e_index >= 64'd99 && e_index <= 64'd100) ||
         (e_index >= 64'd129 && e_index <= 64'd132) ||
         (e_index >= 64'd159 && e_index <= 64'd164)) begin
      if (!e_good || e_power < 37'd500_000_000) begin
       $display("FAIL A3 ML-EWCD did not bridge narrow pit idx=%0d good=%b pwr=%0d", e_index, e_good, e_power);
       $fatal(1);
      end
      if (e_ire > max_pit_err_ire) max_pit_err_ire = e_ire;
      pit_bridged_cnt++;
     end
     if (e_index >= 64'd212 && e_index <= 64'd218) begin
      if (e_power < 37'd50_000_000) wide_low_pwr_cnt++;
     end
    end
   end
   @(negedge clk); e_in_valid = 1'b0;
   repeat (20) @(posedge clk);
   if (!e_drain) begin $display("FAIL A3 ML-EWCD drain_idle"); $fatal(1); end
   if (pit_bridged_cnt != 12 || max_pit_err_ire > 1.0) begin
    $display("FAIL A3 ML-EWCD narrow pit check: cnt=%0d (exp 12), max_err=%.3f IRE", pit_bridged_cnt, max_pit_err_ire);
    $fatal(1);
   end
   if (wide_low_pwr_cnt < 5) begin
    $display("FAIL A3 ML-EWCD wide scratch handoff check: low_pwr_cnt=%0d", wide_low_pwr_cnt);
    $fatal(1);
   end
   $display("PASS A3 ML-EWCD: 1/3/5-sample pits bridged (12/12, max_err=%.4f IRE), 12-sample scratch handed off (%0d low-pwr)", max_pit_err_ire, wide_low_pwr_cnt);

   // 5B (R-11): Permanent >10 dB RF level drop MUST decay ewcd_typ_p after ~2048 samples and recover cur_anc!
   begin
    logic [36:0] typ_hi, typ_lo;
    e_reset = 1; e_en = 1; e_in_valid = 0;
    repeat (4) @(posedge clk);
    @(negedge clk); e_reset = 0;
    // Phase 1: 120 samples at high amplitude 30000
    for (int n = 0; n < 120; n++) begin
     automatic real ph = 6.283185307179586 * 8.60 * real'(n) / 40.0;
     @(negedge clk);
     e_in_valid = 1'b1; e_in_good = 1'b1;
     e_in_i = 18'(int'($floor(30000.0 * $cos(ph))));
     e_in_q = 18'(int'($floor(30000.0 * $sin(ph))));
     e_in_index = 64'(n);
     @(posedge clk);
    end
    typ_hi = dut_conj_ewcd.ewcd_typ_p;
    // Phase 2: 2400 samples at low amplitude 6000 (>13 dB drop, still well above RF_POWER_MIN!)
    for (int n = 120; n < 2520; n++) begin
     automatic real ph = 6.283185307179586 * 8.60 * real'(n) / 40.0;
     @(negedge clk);
     e_in_valid = 1'b1; e_in_good = 1'b1;
     e_in_i = 18'(int'($floor(6000.0 * $cos(ph))));
     e_in_q = 18'(int'($floor(6000.0 * $sin(ph))));
     e_in_index = 64'(n);
     @(posedge clk);
    end
    typ_lo = dut_conj_ewcd.ewcd_typ_p;
    @(negedge clk); e_in_valid = 1'b0;
    repeat (20) @(posedge clk);
    if (!(typ_lo < (typ_hi >> 2))) begin
     $display("FAIL R-11 ewcd_typ_p failed to decay after sustained >13 dB RF drop: hi=%0d lo=%0d", typ_hi, typ_lo);
     $fatal(1);
    end
    $display("PASS R-11: ewcd_typ_p decayed cleanly after bounded hold (hi=%0d -> lo=%0d)!", typ_hi, typ_lo);
   end
  end

  $display("PASS ALL ANALYTIC65 + CONJ_PHASE CHECKS (analytic bit-exact samples=%0d)", a_checked);
  $finish;
 end
endmodule
