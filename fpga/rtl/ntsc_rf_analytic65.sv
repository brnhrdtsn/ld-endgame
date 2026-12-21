`timescale 1ns/1ps
// Single-history 65-tap parallel analytic RF filter (symmetric I + antisymmetric Q).
// 40 MSPS input at 80 MHz core clock (2 clocks/sample). Uses 9 rf_native_mac (I) +
// 8 hilbert_native_mac (Q) sharing one 11-bit raw ADC history register (0 M20Ks, 0 240 MHz logic).
module ntsc_rf_analytic65 #(
 parameter I_COEFFICIENT_FILE = "analytic65_i.bin",
 parameter Q_COEFFICIENT_FILE = "analytic65_q.bin",
 parameter OUTER_I_COEFFICIENT_FILE = "analytic65_outer_i.bin",
 parameter OUTER_Q_COEFFICIENT_FILE = "analytic65_outer_q.bin",
 parameter integer SHIFT = 13
)(
 input  logic        clk, reset, en,
 input  logic        rf_mtf_mode = 1'b0,
 output logic        rf_mtf_applied,
 input  logic        in_valid, in_good,
 output logic        in_ready,
 input  logic [9:0]  in_sample,
 input  logic [63:0] in_index,
 output logic        out_valid, out_good,
 output logic signed [17:0] out_i, out_q,
 output logic [63:0] out_index,
 output wire         drain_idle
);
 localparam integer TAPS  = 65;
 localparam integer HALF  = 32;
 localparam integer DELAY = 32;

 logic signed [17:0] coeff_i [0:TAPS-1];
 logic signed [17:0] coeff_q [0:TAPS-1];
 logic signed [17:0] coeff_out_i [0:TAPS-1];
 logic signed [17:0] coeff_out_q [0:TAPS-1];
 initial begin
  $readmemb(I_COEFFICIENT_FILE, coeff_i);
  $readmemb(Q_COEFFICIENT_FILE, coeff_q);
  $readmemb(OUTER_I_COEFFICIENT_FILE, coeff_out_i);
  $readmemb(OUTER_Q_COEFFICIENT_FILE, coeff_out_q);
 end

 logic have_input;
 logic [63:0] pending_index;
 wire guarded = in_good && (!have_input || ((pending_index != (64'hffffffffffffffff - 64'(DELAY))) && (in_index == pending_index + 64'(DELAY + 1))));
 wire signed [10:0] centered = 11'($signed({1'b0, in_sample, 1'b0}) - 12'sd1023);

 logic signed [10:0] history [0:TAPS-2];
 logic [TAPS-2:0] good_history;
 logic signed [10:0] window_data [0:TAPS-1];

 logic busy, done, pending_good, pending_present, profile_active;
 logic [6:0] count;

 assign in_ready = en && !busy && !reset;
 assign rf_mtf_applied = profile_active;

 always_comb begin
  window_data[0] = guarded ? centered : 11'sd0;
  for (int k = 1; k < TAPS; k++) begin
   window_data[k] = history[k-1];
  end
 end

 // 9 symmetric MAC lanes for I (lanes 0..7 = 4 taps each, lane 8 = center tap 32)
 // 8 antisymmetric MAC lanes for Q (lanes 0..7 = 4 taps each, center tap 32 = 0)
 // Notice history[63-4*l] and history[61-4*l] serve both Cycle 0 (!busy) and Cycle 1 (busy)
 // without a 2:1 mux on the right-hand pre-adder inputs!
 wire signed [63:0] acc_i [0:8];
 wire signed [63:0] acc_q [0:7];
 wire mac_en = en && (busy || in_valid) && !reset;

 for (genvar l = 0; l < 8; l++) begin : lanes
  wire signed [10:0] a0 = busy ? history[4*l + 1] : window_data[4*l];
  wire signed [10:0] b0 = history[63 - 4*l];
  wire signed [10:0] a1 = busy ? history[4*l + 3] : window_data[4*l + 2];
  wire signed [10:0] b1 = history[61 - 4*l];

  wire signed [17:0] ci0 = profile_active ? (busy ? coeff_out_i[4*l + 1] : coeff_out_i[4*l])
                                          : (busy ? coeff_i[4*l + 1]     : coeff_i[4*l]);
  wire signed [17:0] ci1 = profile_active ? (busy ? coeff_out_i[4*l + 3] : coeff_out_i[4*l + 2])
                                          : (busy ? coeff_i[4*l + 3]     : coeff_i[4*l + 2]);
  rf_native_mac mac_i(
   .clk(clk), .ena({2'b00, mac_en}), .accumulate(busy),
   .ax(ci0), .ay(18'($signed(a0))), .az(18'($signed(b0))),
   .bx(ci1), .by(18'($signed(a1))), .bz(18'($signed(b1))),
   .resulta(acc_i[l])
  );

  wire signed [17:0] cq0 = profile_active ? (busy ? coeff_out_q[4*l + 1] : coeff_out_q[4*l])
                                          : (busy ? coeff_q[4*l + 1]     : coeff_q[4*l]);
  wire signed [17:0] cq1 = profile_active ? (busy ? coeff_out_q[4*l + 3] : coeff_out_q[4*l + 2])
                                          : (busy ? coeff_q[4*l + 3]     : coeff_q[4*l + 2]);
  hilbert_native_mac mac_q(
   .clk(clk), .ena({2'b00, mac_en}), .accumulate(busy),
   .ax(cq0), .ay(18'($signed(a0))), .az(18'($signed(b0))),
   .bx(cq1), .by(18'($signed(a1))), .bz(18'($signed(b1))),
   .resulta(acc_q[l])
  );
 end

 // Center tap for I (tap 32; hQ[32] == 0), folding +(1 <<< (SHIFT-1)) rounding bias on Cycle 0 (!busy)
 wire signed [10:0] c_a0 = busy ? 11'sd0 : window_data[32];
 wire signed [17:0] c_c0 = busy ? 18'sd0 : (profile_active ? coeff_out_i[32] : coeff_i[32]);
 wire signed [17:0] c_bx = busy ? 18'sd0 : 18'sd1;
 wire signed [17:0] c_by = busy ? 18'sd0 : 18'(1 <<< (SHIFT - 1));
 rf_native_mac mac_center_i(
  .clk(clk), .ena({2'b00, mac_en}), .accumulate(busy),
  .ax(c_c0), .ay(18'($signed(c_a0))), .az(18'sd0),
  .bx(c_bx), .by(c_by),               .bz(18'sd0),
  .resulta(acc_i[8])
 );

 // 2-level pipelined ternary adder tree directly from registered DSP outputs (saves 840 FFs!)
 logic signed [29:0] i_s1 [0:2], i_s2;
 logic signed [29:0] q_s1 [0:2], q_s2;
 logic [1:0] valid_pipe, good_pipe;

 // Reset-free datapath & index registers (clean LAB control-set packing)
 always_ff @(posedge clk) begin
  if (en) begin
   if (done) out_index <= pending_index;
   if (!busy && in_valid) pending_index <= in_index - 64'(DELAY);

   // Stage 1: 3:1 ternary sums directly from registered DSP accumulators (+ Q rounding bias)
   i_s1[0] <= 30'($signed(acc_i[0][29:0])) + 30'($signed(acc_i[1][29:0])) + 30'($signed(acc_i[2][29:0]));
   i_s1[1] <= 30'($signed(acc_i[3][29:0])) + 30'($signed(acc_i[4][29:0])) + 30'($signed(acc_i[5][29:0]));
   i_s1[2] <= 30'($signed(acc_i[6][29:0])) + 30'($signed(acc_i[7][29:0])) + 30'($signed(acc_i[8][29:0]));
   q_s1[0] <= 30'($signed(acc_q[0][29:0])) + 30'($signed(acc_q[1][29:0])) + 30'($signed(acc_q[2][29:0]));
   q_s1[1] <= 30'($signed(acc_q[3][29:0])) + 30'($signed(acc_q[4][29:0])) + 30'($signed(acc_q[5][29:0]));
   q_s1[2] <= 30'($signed(acc_q[6][29:0])) + 30'($signed(acc_q[7][29:0])) + (30'sd1 <<< (SHIFT - 1));

   // Stage 2: final 3:1 ternary sums (already pre-biased for arithmetic right shift)
   i_s2 <= i_s1[0] + i_s1[1] + i_s1[2];
   q_s2 <= q_s1[0] + q_s1[1] + q_s1[2];
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   have_input <= 0;
   busy <= 0; done <= 0; count <= 0; profile_active <= 1'b0;
   pending_present <= 0; pending_good <= 0;
   good_history <= '0;
   valid_pipe <= '0; good_pipe <= '0;
   for (int k = 0; k < TAPS - 1; k++) history[k] <= '0;
  end else if (en) begin
   done <= busy;
   valid_pipe[0] <= done && pending_present;
   good_pipe[0]  <= pending_good;
   valid_pipe[1] <= valid_pipe[0];
   good_pipe[1]  <= good_pipe[0];

   if (busy) begin
    busy <= 0;
    profile_active <= rf_mtf_mode;
   end else if (in_valid) begin
    busy <= 1;
    have_input <= 1;
    history[0] <= guarded ? centered : 11'sd0;
    for (int k = 1; k < TAPS - 1; k++) history[k] <= history[k-1];
    good_history <= {good_history[TAPS-3:0], guarded};
    if (count < TAPS) count <= count + 7'd1;
    pending_present <= (count >= DELAY) && (in_index >= DELAY);
    pending_good    <= guarded && (&good_history);
   end else begin
    profile_active <= rf_mtf_mode;
   end
  end
 end

 wire signed [29:0] rounded_i = i_s2 >>> SHIFT;
 wire signed [29:0] rounded_q = q_s2 >>> SHIFT;
 wire clip_i = (rounded_i > 30'sd131071) || (rounded_i < -30'sd131072);
 wire clip_q = (rounded_q > 30'sd131071) || (rounded_q < -30'sd131072);

 assign out_valid = valid_pipe[1] && !reset;
 assign out_good  = good_pipe[1] && !clip_i && !clip_q;
 assign out_i     = clip_i ? (rounded_i[29] ? -18'sd131072 : 18'sd131071) : 18'(rounded_i);
 assign out_q     = clip_q ? (rounded_q[29] ? -18'sd131072 : 18'sd131071) : 18'(rounded_q);
 assign drain_idle = !busy && !done && !(|valid_pipe);
endmodule
