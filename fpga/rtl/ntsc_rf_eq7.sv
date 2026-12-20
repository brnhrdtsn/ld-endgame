`timescale 1ns/1ps
// A1: 7-Tap Complex RF Dispersion & Bounded MTF Equalizer (40 MSPS @ 80 MHz core_clk).
// Cascades directly after ntsc_rf_analytic65 (0.05 deg max passband phase error across 4.5-11.7 MHz).
// Uses 8 rf_native_mac DSPs (4 for I_out, 4 for Q_out), 0 M20Ks, ~200 ALMs, 0 240 MHz logic.
// Coefficients are signed 16-bit Q14 (16384 = 1.0). Reset / !eq_enable loads bit-exact identity
// (hr[3]=16384, all others 0) so toggling eq_enable live has zero sample jump or index discontinuity.
module ntsc_rf_eq7 (
 input  logic        clk, reset, en,
 input  logic        eq_enable,
 input  logic        tap_wr_en,
 input  logic [2:0]  tap_wr_idx,  // 0..6
 input  logic        tap_wr_imag, // 0 = hr, 1 = hi
 input  logic signed [15:0] tap_wr_data,
 input  logic        tap_commit,  // 1-cycle strobe: atomically copy shadow -> active bank
 output logic        eq_applied,

 input  logic        in_valid, in_good,
 output logic        in_ready,
 input  logic signed [17:0] in_i, in_q,
 input  logic [63:0] in_index,

 output logic        out_valid, out_good,
 output logic signed [17:0] out_i, out_q,
 output logic [63:0] out_index,
 output wire         drain_idle
);
 localparam integer TAPS  = 7;
 localparam integer DELAY = 3;
 localparam integer SHIFT = 14;

 // Double-buffered Q14 complex coefficients (shadow written by CSR, active swapped cleanly when !busy)
 logic signed [15:0] sh_r [0:TAPS-1], sh_i [0:TAPS-1];
 logic signed [15:0] act_r [0:TAPS-1], act_i [0:TAPS-1];
 logic               commit_pending, en_active;

 logic have_input;
 logic [63:0] last_input;
 wire guarded = in_good && (!have_input || (!(&last_input) && in_index == last_input + 64'd1));

 logic signed [17:0] hist_i [0:TAPS-2], hist_q [0:TAPS-2];
 logic [TAPS-2:0]    good_hist;
 logic               busy, done, pending_present, pending_good;
 logic [3:0]         count;
 logic [63:0]        pending_index;

 assign in_ready   = en && !busy && !reset;
 assign eq_applied = en_active;

 // Cycle 0 (!busy): tap 0 = in, tap 1 = hist[0], tap 2 = hist[1], ..., tap 6 = hist[5]
 // Cycle 1 (busy):  tap 0 = hist[0], tap 1 = hist[1], tap 2 = hist[2], ..., tap 6 = hist[6]
 wire signed [17:0] in_i_g = guarded ? in_i : 18'sd0;
 wire signed [17:0] in_q_g = guarded ? in_q : 18'sd0;

 wire signed [17:0] mi_i [0:3], mi_q [0:3];
 wire signed [17:0] cr_m [0:3], ci_m [0:3], neg_ci_m [0:3];

 // DSP 0: tap 0 (c0) / tap 1 (c1)
 assign mi_i[0] = busy ? hist_i[1] : in_i_g;
 assign mi_q[0] = busy ? hist_q[1] : in_q_g;
 assign cr_m[0] = busy ? 18'(act_r[1]) : 18'(act_r[0]);
 assign ci_m[0] = busy ? 18'(act_i[1]) : 18'(act_i[0]);

 // DSP 1: tap 2 (c0) / tap 3 (c1)
 assign mi_i[1] = busy ? hist_i[3] : hist_i[1];
 assign mi_q[1] = busy ? hist_q[3] : hist_q[1];
 assign cr_m[1] = busy ? 18'(act_r[3]) : 18'(act_r[2]);
 assign ci_m[1] = busy ? 18'(act_i[3]) : 18'(act_i[2]);

 // DSP 2: tap 4 (c0) / tap 5 (c1)
 assign mi_i[2] = busy ? hist_i[5] : hist_i[3];
 assign mi_q[2] = busy ? hist_q[5] : hist_q[3];
 assign cr_m[2] = busy ? 18'(act_r[5]) : 18'(act_r[4]);
 assign ci_m[2] = busy ? 18'(act_i[5]) : 18'(act_i[4]);

 // DSP 3: tap 6 (c0) / zero (c1)
 assign mi_i[3] = busy ? 18'sd0    : hist_i[5];
 assign mi_q[3] = busy ? 18'sd0    : hist_q[5];
 assign cr_m[3] = busy ? 18'sd0    : 18'(act_r[6]);
 assign ci_m[3] = busy ? 18'sd0    : 18'(act_i[6]);

 for (genvar l = 0; l < 4; l++) begin : neg_gen
  assign neg_ci_m[l] = -ci_m[l];
 end

 wire mac_en = en && (busy || in_valid) && !reset;
 wire signed [63:0] acc_i [0:3], acc_q [0:3];

 for (genvar l = 0; l < 4; l++) begin : mac_lanes
  // I_out lane: hr[k]*I[k] + (-hi[k])*Q[k]
  rf_native_mac mac_i (
   .clk(clk), .ena({2'b00, mac_en}), .accumulate(busy),
   .ax(cr_m[l]),     .ay(mi_i[l]), .az(18'sd0),
   .bx(neg_ci_m[l]), .by(mi_q[l]), .bz(18'sd0),
   .resulta(acc_i[l])
  );
  // Q_out lane: hi[k]*I[k] + hr[k]*Q[k]
  rf_native_mac mac_q (
   .clk(clk), .ena({2'b00, mac_en}), .accumulate(busy),
   .ax(ci_m[l]),     .ay(mi_i[l]), .az(18'sd0),
   .bx(cr_m[l]),     .by(mi_q[l]), .bz(18'sd0),
   .resulta(acc_q[l])
  );
 end

 // 2-level pipelined 37-bit signed adder tree directly from registered DSP outputs (saves 360 FFs!)
 logic signed [36:0] i_s1 [0:1], i_s2;
 logic signed [36:0] q_s1 [0:1], q_s2;
 logic [1:0]  valid_pipe, good_pipe;
 logic [63:0] indices [0:1];

 // Data-only pipeline registers (qualified by valid_pipe -> zero reset muxes!)
 always_ff @(posedge clk) begin
  if (!reset && en) begin
   if (done) indices[0] <= pending_index;
   indices[1] <= indices[0];
   i_s1[0] <= 37'($signed(acc_i[0][36:0])) + 37'($signed(acc_i[1][36:0]));
   i_s1[1] <= 37'($signed(acc_i[2][36:0])) + 37'($signed(acc_i[3][36:0]));
   q_s1[0] <= 37'($signed(acc_q[0][36:0])) + 37'($signed(acc_q[1][36:0]));
   q_s1[1] <= 37'($signed(acc_q[2][36:0])) + 37'($signed(acc_q[3][36:0]));
   i_s2    <= i_s1[0] + i_s1[1];
   q_s2    <= q_s1[0] + q_s1[1];
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   for (int k = 0; k < TAPS; k++) begin
    sh_r[k]  <= (k == DELAY) ? 16'sd16384 : 16'sd0;
    sh_i[k]  <= 16'sd0;
    act_r[k] <= (k == DELAY) ? 16'sd16384 : 16'sd0;
    act_i[k] <= 16'sd0;
   end
   for (int k = 0; k < TAPS - 1; k++) begin
    hist_i[k] <= 18'sd0;
    hist_q[k] <= 18'sd0;
   end
   commit_pending <= 1'b0;
   en_active      <= 1'b0;
   have_input <= 1'b0; last_input <= 64'd0;
   busy <= 1'b0; done <= 1'b0; count <= 4'd0;
   pending_present <= 1'b0; pending_good <= 1'b0; pending_index <= 64'd0;
   good_hist <= '0;
   valid_pipe <= '0; good_pipe <= '0;
  end else begin
   // Shadow tap writes & commit latch run unconditionally even while pipeline is stalled
   if (tap_wr_en && tap_wr_idx < TAPS[2:0]) begin
    if (tap_wr_imag) sh_i[tap_wr_idx] <= tap_wr_data;
    else             sh_r[tap_wr_idx] <= tap_wr_data;
   end
   if (tap_commit) commit_pending <= 1'b1;

   // Atomic bank swap & enable update only between samples (!busy); act_r/act_i directly hold effective taps!
   if (!busy) begin
    en_active <= eq_enable;
    if (!eq_enable) begin
     for (int k = 0; k < TAPS; k++) begin
      act_r[k] <= (k == DELAY) ? 16'sd16384 : 16'sd0;
      act_i[k] <= 16'sd0;
     end
     if (commit_pending) commit_pending <= 1'b0;
    end else if (!en_active || commit_pending) begin
     for (int k = 0; k < TAPS; k++) begin
      act_r[k] <= sh_r[k];
      act_i[k] <= sh_i[k];
     end
     commit_pending <= 1'b0;
    end
   end

   if (en) begin
    done          <= busy;
    valid_pipe[0] <= done && pending_present;
    good_pipe[0]  <= pending_good;
    valid_pipe[1] <= valid_pipe[0];
    good_pipe[1]  <= good_pipe[0];

    if (busy) begin
     busy <= 1'b0;
    end else if (in_valid) begin
     busy       <= 1'b1;
     have_input <= 1'b1;
     last_input <= in_index;
     hist_i[0]  <= in_i_g;
     hist_q[0]  <= in_q_g;
     for (int k = 1; k < TAPS - 1; k++) begin
      hist_i[k] <= hist_i[k-1];
      hist_q[k] <= hist_q[k-1];
     end
     good_hist <= {good_hist[TAPS-3:0], guarded};
     if (count < TAPS[3:0]) count <= count + 4'd1;
     pending_present <= (count >= DELAY[3:0]) && (in_index >= 64'(DELAY));
     pending_good    <= guarded && (&good_hist);
     pending_index   <= in_index - 64'(DELAY);
    end
   end
  end
 end

 wire signed [36:0] rounded_i = (i_s2 + (37'sd1 <<< (SHIFT - 1))) >>> SHIFT;
 wire signed [36:0] rounded_q = (q_s2 + (37'sd1 <<< (SHIFT - 1))) >>> SHIFT;
 wire clip_i = (rounded_i > 37'sd131071) || (rounded_i < -37'sd131072);
 wire clip_q = (rounded_q > 37'sd131071) || (rounded_q < -37'sd131072);

 assign out_valid  = valid_pipe[1] && !reset;
 assign out_good   = good_pipe[1] && !clip_i && !clip_q;
 assign out_i      = clip_i ? (rounded_i[36] ? -18'sd131072 : 18'sd131071) : 18'(rounded_i);
 assign out_q      = clip_q ? (rounded_q[36] ? -18'sd131072 : 18'sd131071) : 18'(rounded_q);
 assign out_index  = indices[1];
 assign drain_idle = !busy && !done && !(|valid_pipe);
endmodule
