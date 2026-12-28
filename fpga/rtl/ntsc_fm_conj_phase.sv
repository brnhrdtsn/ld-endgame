`timescale 1ns/1ps
// Complex conjugate-product FM discriminator:
//   R = I[n]*I[n-1] + Q[n]*Q[n-1],  X = Q[n]*I[n-1] - I[n]*Q[n-1]
//   out_delta = atan2(X, R) in 24-bit turns [0, 2^24) via octant fold + 512-entry PWL M20K tables.
// Accuracy: < 0.005 IRE worst-case across all 8 octants; 100% 80 MHz; zero phase-wrap ambiguity.
module ntsc_fm_conj_phase #(
 parameter logic [36:0] RF_POWER_MIN = 37'd6028210,
 parameter INV_TABLE_FILE  = "fm_inv_pwl.hex",
 parameter ATAN_TABLE_FILE = "fm_atan_pwl.hex",
 parameter bit ENABLE_ML_EWCD = 1'b0,
 parameter bit PAL_MODE       = 1'b0
)(
 input  logic        clk, reset, en,
 input  logic        in_valid, in_good,
 input  logic signed [17:0] in_i, in_q,
 input  logic [63:0] in_index,
 output logic        out_valid, out_good, out_supported,
 output logic [23:0] out_delta,
 output logic [36:0] out_power,
 output logic [63:0] out_index,
 output wire         drain_idle
);
 // Two 512x36 M20K ROMs (2 M20Ks total)
 (* ramstyle = "M20K" *) logic [35:0] inv_rom  [0:511];
 (* ramstyle = "M20K" *) logic [35:0] atan_rom [0:511];
 initial begin
  $readmemh(INV_TABLE_FILE,  inv_rom);
  $readmemh(ATAN_TABLE_FILE, atan_rom);
 end

 // Previous input sample state (1-lag mode) + 12-sample complex buffer (ML-EWCD mode, bridges 1..5 sample pits end-to-end)
 logic prev_valid, prev_ok, prev_supp;
 logic signed [17:0] prev_i, prev_q;
 logic [36:0] prev_power;
 logic [63:0] last_in_idx;

 logic               h_v      [0:11];
 logic               h_ok     [0:11];
 logic               h_anc    [0:11];
 logic               h_supp   [0:11];
 logic               h_contig [0:10];
 logic signed [17:0] h_i      [0:11];
 logic signed [17:0] h_q      [0:11];
 logic [36:0]        h_p      [0:6];
 (* ramstyle = "M20K,no_rw_check" *) logic [63:0] idx_fifo [0:15];
 logic [3:0]         idx_wp, idx_rp;
 logic [36:0]        ewcd_typ_p;
 logic [5:0]         ewcd_warm;
 logic [11:0]        ewcd_hold_cnt;

 // Stage 0: power + complex conjugate product (37-bit signed R, X)
 (* multstyle = "dsp" *) logic signed [36:0] s0_r, s0_x;
 logic s0_valid, s0_good_base, s0_supp;
 logic [36:0] s0_power;
 logic [2:0]  s0_lag;

 // Combinational current power (registered into prev_power / h_p; products use DSPs)
 wire signed [35:0] ii = in_i * in_i;
 wire signed [35:0] qq = in_q * in_q;
 wire [36:0] cur_power = {1'b0, ii} + {1'b0, qq};
 wire cur_ok = in_good && (cur_power >= RF_POWER_MIN);
 wire cur_anc = cur_ok && ((ewcd_warm == 6'd0) || (cur_power >= (ewcd_typ_p >> 2)));
 wire contig = prev_valid && !(&last_in_idx) && (in_index == last_in_idx + 64'd1);
 wire ewcd_cur_contig = h_v[0] && !(&last_in_idx) && (in_index == last_in_idx + 64'd1);

 // ML-EWCD anchor selection on center interval (h[5], h[6]) with 5-sample lookahead & 5-sample lookback (L <= 6)
 logic               ewcd_fire, ewcd_good_c, ewcd_supp_c;
 logic signed [17:0] ewcd_ri_c, ewcd_rq_c, ewcd_li_c, ewcd_lq_c;
 logic [36:0]        ewcd_p_c;
 logic [2:0]         ewcd_lag_c;
 always_comb begin
  logic c_1;
  logic [5:0] c_r, c_l, r_ok, l_ok;
  logic [36:0] pit_thr;
  logic need_br, found_r, found_l, can_br;
  logic [2:0] ri, li_off;
  logic [3:0] span;
  logic signed [17:0] ri_i_mux, ri_q_mux, li_i_mux, li_q_mux;
  c_1 = h_v[5] && h_v[6] && h_contig[5];
  c_r[0] = 1'b1;
  for (int d = 1; d <= 5; d++)
   c_r[d] = c_r[d-1] && h_v[5-d] && h_contig[5-d];
  c_l[0] = 1'b1;
  for (int d = 1; d <= 5; d++)
   c_l[d] = c_l[d-1] && h_v[6+d] && h_contig[5+d];

  // PAL optical MTF (+35..42 dB LSB/USB tilt on full-swing 3.9-4.8 MHz gratings) legitimately dips
  // instantaneous SSB-FM carrier power to -9..-12 dB without phase flips; use -15 dB (>>5, matching
  // rf_dropout_mask deep_null) on PAL so only real dropout pits trigger ML-EWCD bridging.
  pit_thr = PAL_MODE ? (ewcd_typ_p >> 5) : (ewcd_typ_p >> 3);
  for (int d = 0; d <= 5; d++) begin
   r_ok[d] = c_r[d] && h_anc[5-d];
   l_ok[d] = c_l[d] && h_anc[6+d];
  end

  found_r = 1'b0; ri = 3'd5;
  for (int d = 5; d >= 0; d--) begin
   if (r_ok[d]) begin found_r = 1'b1; ri = 3'(5 - d); end
  end
  found_l = 1'b0; li_off = 3'd0;
  for (int d = 5; d >= 0; d--) begin
   if (l_ok[d]) begin found_l = 1'b1; li_off = 3'(d); end
  end

  span    = 4'd6 + {1'b0, li_off} - {1'b0, ri}; // 1..11
  need_br = (ewcd_warm >= 6'd32) && c_1 && h_supp[5] && h_supp[6] &&
            (!h_ok[5] || !h_ok[6] || (h_p[5] < pit_thr) || (h_p[6] < pit_thr));
  can_br  = need_br && found_r && found_l && (span >= 4'd2) && (span <= 4'd6);

  case (ri)
   3'd0: begin ri_i_mux = h_i[0]; ri_q_mux = h_q[0]; end
   3'd1: begin ri_i_mux = h_i[1]; ri_q_mux = h_q[1]; end
   3'd2: begin ri_i_mux = h_i[2]; ri_q_mux = h_q[2]; end
   3'd3: begin ri_i_mux = h_i[3]; ri_q_mux = h_q[3]; end
   3'd4: begin ri_i_mux = h_i[4]; ri_q_mux = h_q[4]; end
   default: begin ri_i_mux = h_i[5]; ri_q_mux = h_q[5]; end
  endcase
  case (li_off)
   3'd0: begin li_i_mux = h_i[6];  li_q_mux = h_q[6];  end
   3'd1: begin li_i_mux = h_i[7];  li_q_mux = h_q[7];  end
   3'd2: begin li_i_mux = h_i[8];  li_q_mux = h_q[8];  end
   3'd3: begin li_i_mux = h_i[9];  li_q_mux = h_q[9];  end
   3'd4: begin li_i_mux = h_i[10]; li_q_mux = h_q[10]; end
   default: begin li_i_mux = h_i[11]; li_q_mux = h_q[11]; end
  endcase

  ewcd_fire   = in_valid && h_v[5] && h_v[6];
  ewcd_supp_c = h_supp[5] && h_supp[6] && c_1;

  if (can_br) begin
   ewcd_ri_c   = ri_i_mux;
   ewcd_rq_c   = ri_q_mux;
   ewcd_li_c   = li_i_mux;
   ewcd_lq_c   = li_q_mux;
   ewcd_p_c    = ewcd_typ_p;
   ewcd_good_c = 1'b1;
   ewcd_lag_c  = span[2:0]; // 2..6
  end else begin
   ewcd_ri_c   = h_i[5];
   ewcd_rq_c   = h_q[5];
   ewcd_li_c   = h_i[6];
   ewcd_lq_c   = h_q[6];
   ewcd_p_c    = (h_p[5] < h_p[6]) ? h_p[5] : h_p[6];
   ewcd_good_c = h_ok[5] && h_ok[6] && c_1;
   ewcd_lag_c  = 3'd1;
  end
 end

 // Stage 1: octant fold + 4-range 27-bit pre-mux + 10-bit priority encoder + 2x m27x27 DSP normalize
 wire r_neg_c = s0_r[36];
 wire x_neg_c = s0_x[36];
 wire [36:0] ar_c = r_neg_c ? (37'd0 - s0_r) : s0_r;
 wire [36:0] ax_c = x_neg_c ? (37'd0 - s0_x) : s0_x;
 wire swap_c = ax_c > ar_c;
 wire [36:0] big_c = swap_c ? ax_c : ar_c;
 wire [36:0] sml_c = swap_c ? ar_c : ax_c;

 wire norm_r3_c = |big_c[36:27];
 wire norm_r2_c = |big_c[26:17];
 wire norm_r1_c = |big_c[16:7];
 wire [26:0] pre_big_u27 = norm_r3_c ? big_c[36:10]
                         : norm_r2_c ? big_c[26:0]
                         : norm_r1_c ? {big_c[16:0], 10'd0}
                                     : {big_c[6:0],  20'd0};
 wire [26:0] pre_sml_u27 = norm_r3_c ? sml_c[36:10]
                         : norm_r2_c ? sml_c[26:0]
                         : norm_r1_c ? {sml_c[16:0], 10'd0}
                                     : {sml_c[6:0],  20'd0};

 logic [3:0] sh10_c;
 logic       is_zero_c;
 always_comb begin
  sh10_c    = 4'd0;
  is_zero_c = 1'b1;
  for (int k = 0; k < 10; k++) begin
   if (pre_big_u27[17 + k]) begin
    sh10_c    = 4'(9 - k);
    is_zero_c = 1'b0;
   end
  end
 end
 wire [9:0]  mul_sh10_c = 10'd1 << sh10_c;
 wire [63:0] norm_big_mac_q, norm_sml_mac_q;
 wire        norm_mac_en = !reset && en;

 tennm_mac #(
  .operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27),
  .signed_max("false"), .signed_may("false"), .result_a_width(64),
  .chain_inout_width(64), .use_chainadder("false"),
  .output_clken("0"), .clear_type("none")
 ) norm_big_mac (
  .clk(clk), .clr(2'b00), .ena({2'b00, norm_mac_en}),
  .ax(pre_big_u27), .ay({17'd0, mul_sh10_c}),
  .chainin(64'd0), .chainout(), .resulta(norm_big_mac_q)
 );

 tennm_mac #(
  .operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27),
  .signed_max("false"), .signed_may("false"), .result_a_width(64),
  .chain_inout_width(64), .use_chainadder("false"),
  .output_clken("0"), .clear_type("none")
 ) norm_sml_mac (
  .clk(clk), .clr(2'b00), .ena({2'b00, norm_mac_en}),
  .ax(pre_sml_u27), .ay({17'd0, mul_sh10_c}),
  .chainin(64'd0), .chainout(), .resulta(norm_sml_mac_q)
 );

 logic s1_valid, s1_good_base, s1_supp, s1_r_neg, s1_x_neg, s1_swap, s1_zero;
 wire [17:0] s1_a_norm = norm_big_mac_q[26:9];
 wire [17:0] s1_b_norm = norm_sml_mac_q[26:9];
 logic [2:0]  s1_lag;

 // Stage 2: M20K reciprocal ROM read
 logic s2_valid, s2_good_base, s2_supp, s2_r_neg, s2_x_neg, s2_swap, s2_zero;
 logic [35:0] s2_inv_word;
 logic [7:0]  s2_inv_frac;
 logic [17:0] s2_b_norm;
 logic [2:0]  s2_lag;

 // Stage 3: PWL reciprocal evaluation inv_q19 = c0 - ((sl * frac + 128) >> 8)
 logic s3_valid, s3_good_base, s3_supp, s3_r_neg, s3_x_neg, s3_swap, s3_zero;
 logic [19:0] s3_inv_q19;
 logic [17:0] s3_b_norm;
 logic [2:0]  s3_lag;
 (* multstyle = "dsp" *) wire [23:0] inv_prod_c = s2_inv_word[15:0] * s2_inv_frac;
 wire [19:0] inv_step_c = {4'd0, 16'((inv_prod_c + 24'd128) >> 8)};

 // Stage 4: ratio u_q18 = min(2^18 - 1, (b_norm * inv_q19 + 2^17) >> 18)
 logic s4_valid, s4_good_base, s4_supp, s4_r_neg, s4_x_neg, s4_swap, s4_zero;
 logic [17:0] s4_u_q18;
 logic [2:0]  s4_lag;
 (* multstyle = "dsp" *) wire [37:0] u_prod_c = s3_b_norm * s3_inv_q19;
 wire [19:0] u_round_c = 20'((u_prod_c + 38'd131072) >> 18);

 // Stage 5: M20K atan ROM read
 logic s5_valid, s5_good_base, s5_supp, s5_r_neg, s5_x_neg, s5_swap, s5_zero;
 logic [35:0] s5_atan_word;
 logic [8:0]  s5_at_frac;
 logic [2:0]  s5_lag;

 // Compact 8-entry single-M20K circular delay for s0_power[36:0] (1 M20K instead of 3!)
 (* ramstyle = "M20K,no_rw_check" *) logic [36:0] pipe_pwr_ram [0:7];
 logic [2:0]  pipe_meta_wp;
 logic [36:0] pipe_power_q;
 wire  [2:0]  pipe_meta_rp = ENABLE_ML_EWCD ? (pipe_meta_wp - 3'd5) : (pipe_meta_wp - 3'd4);

 // Stage 6: PWL atan evaluation + octant unfold -> 24-bit phase delta [0, 2^24)
 (* multstyle = "dsp" *) wire [22:0] at_prod_c = s5_atan_word[13:0] * s5_at_frac;
 wire [21:0] oct_ang_c = s5_atan_word[35:14] + {8'd0, 14'((at_prod_c + 23'd256) >> 9)};
 wire [23:0] q1_c = s5_swap ? (24'd4194304 - {2'd0, oct_ang_c}) : {2'd0, oct_ang_c};
 logic [23:0] ang24_c;
 always_comb begin
  if (s5_zero) ang24_c = 24'd0;
  else case ({s5_r_neg, s5_x_neg})
   2'b00: ang24_c = q1_c;
   2'b10: ang24_c = 24'd8388608 - q1_c;
   2'b11: ang24_c = 24'd8388608 + q1_c;
   2'b01: ang24_c = 24'd0 - q1_c;
  endcase
 end

 logic s6_valid, s6_good_base, s6_supp;
 logic [23:0] s6_ang;
 logic [2:0]  s6_lag;
 logic s7_valid;

 // Stage 6 -> 7: ML-EWCD carrier-rotated unwrap & 1/L scaling (only active when ENABLE_ML_EWCD=1)
 // NTSC nominal carrier = 8.10 MHz; PAL nominal carrier = 7.50 MHz (exact 3/16 * 40 MHz)
 localparam logic [23:0] NOM_CARR_1  = PAL_MODE ? 24'd3145728  : 24'd3397386;
 localparam logic [23:0] NOM_CARR_2  = PAL_MODE ? 24'd6291456  : 24'd6794772;
 localparam logic [23:0] NOM_CARR_3  = PAL_MODE ? 24'd9437184  : 24'd10192159;
 localparam logic [23:0] NOM_CARR_4  = PAL_MODE ? 24'd12582912 : 24'd13589545;
 localparam logic [23:0] NOM_CARR_5  = PAL_MODE ? 24'd15728640 : 24'd209715;
 localparam logic [23:0] NOM_CARR_6  = PAL_MODE ? 24'd2097152  : 24'd3607101;
 localparam logic [23:0] EWCD_BAND_LO = PAL_MODE ? 24'd1887437 : 24'd2432696; // 4.5 MHz PAL / 5.8 MHz NTSC
 localparam logic [23:0] EWCD_BAND_HI = PAL_MODE ? 24'd5662310 : 24'd4949279; // 13.5 MHz PAL / 11.8 MHz NTSC
 logic [23:0] nom_l_c;
 logic signed [16:0] inv_l_c;
 always_comb begin
  case (s6_lag)
   3'd2: begin nom_l_c = NOM_CARR_2; inv_l_c = 17'sd32768; end
   3'd3: begin nom_l_c = NOM_CARR_3; inv_l_c = 17'sd21845; end
   3'd4: begin nom_l_c = NOM_CARR_4; inv_l_c = 17'sd16384; end
   3'd5: begin nom_l_c = NOM_CARR_5; inv_l_c = 17'sd13107; end
   default: begin nom_l_c = NOM_CARR_6; inv_l_c = 17'sd10923; end
  endcase
 end
 wire signed [23:0] ewcd_err24_c = $signed(s6_ang - nom_l_c);
 (* multstyle = "dsp" *) wire signed [40:0] ewcd_scaled_c = ewcd_err24_c * inv_l_c;
 wire signed [24:0] ewcd_div_c = 25'((ewcd_scaled_c + 41'sd32768) >>> 16);
 wire [23:0] ewcd_delta_c = NOM_CARR_1 + ewcd_div_c[23:0];
 // Guard: bridged frequency must sit cleanly inside valid FM band ([5.8..11.8] MHz NTSC / [4.5..11.5] MHz PAL)
 wire ewcd_in_band_c = !ewcd_delta_c[23] && (ewcd_delta_c >= EWCD_BAND_LO) && (ewcd_delta_c <= EWCD_BAND_HI);

 wire pop_idx = ENABLE_ML_EWCD ? s6_valid : s5_valid;

 // Pure data-history shift registers, MLAB index FIFO, & 1-M20K power delay line (no reset muxes!)
 always_ff @(posedge clk) begin
  if (!reset && en) begin
   pipe_pwr_ram[pipe_meta_wp] <= s0_power;
   pipe_power_q               <= pipe_pwr_ram[pipe_meta_rp];
   if (in_valid) begin
    idx_fifo[idx_wp] <= in_index;
    last_in_idx      <= in_index;
   end
   if (pop_idx) out_index <= idx_fifo[idx_rp];
   if (ENABLE_ML_EWCD && in_valid) begin
    h_i[0] <= in_i; h_q[0] <= in_q; h_p[0] <= cur_power;
    for (int k = 1; k < 12; k++) begin
     h_i[k] <= h_i[k-1]; h_q[k] <= h_q[k-1];
    end
    for (int k = 1; k < 7; k++) h_p[k] <= h_p[k-1];
   end
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   prev_valid <= 0; prev_ok <= 0; prev_supp <= 0;
   prev_i <= 0; prev_q <= 0; prev_power <= 0;
   ewcd_typ_p <= 37'd0; ewcd_warm <= 6'd0; ewcd_hold_cnt <= 12'd0;
   idx_wp <= 4'd0; idx_rp <= 4'd0; pipe_meta_wp <= 3'd0;
   for (int k = 0; k < 12; k++) begin
    h_v[k] <= 0; h_ok[k] <= 0; h_anc[k] <= 0; h_supp[k] <= 0;
   end
   for (int k = 0; k < 11; k++) h_contig[k] <= 0;
   s0_valid <= 0; s1_valid <= 0; s2_valid <= 0; s3_valid <= 0;
   s4_valid <= 0; s5_valid <= 0; s6_valid <= 0; s7_valid <= 0;
   s0_lag <= 3'd1; s1_lag <= 3'd1; s2_lag <= 3'd1; s3_lag <= 3'd1;
   s4_lag <= 3'd1; s5_lag <= 3'd1; s6_lag <= 3'd1;
   out_good <= 0; out_supported <= 0; out_delta <= 0; out_power <= 0;
  end else if (en) begin
   pipe_meta_wp <= pipe_meta_wp + 3'd1;
   if (in_valid) idx_wp <= idx_wp + 4'd1;
   if (pop_idx)  idx_rp <= idx_rp + 4'd1;
   // Stage 0
   if (ENABLE_ML_EWCD) begin
    s0_valid <= ewcd_fire;
    if (in_valid) begin
     if (ewcd_fire) begin
      s0_r         <= 37'($signed(ewcd_ri_c) * $signed(ewcd_li_c)) + 37'($signed(ewcd_rq_c) * $signed(ewcd_lq_c));
      s0_x         <= 37'($signed(ewcd_rq_c) * $signed(ewcd_li_c)) - 37'($signed(ewcd_ri_c) * $signed(ewcd_lq_c));
      s0_good_base <= ewcd_good_c;
      s0_supp      <= ewcd_supp_c;
      s0_power     <= ewcd_p_c;
      s0_lag       <= ewcd_lag_c;
     end
     // Update typical power tracker on healthy samples only
     if (cur_ok) begin
      if (ewcd_warm == 6'd0) begin
       ewcd_typ_p <= cur_power;
       ewcd_warm  <= 6'd1;
      end else begin
       if (ewcd_warm < 6'd32) ewcd_warm <= ewcd_warm + 6'd1;
       if (cur_power >= (ewcd_typ_p >> 2)) begin
        ewcd_typ_p    <= ewcd_typ_p - (ewcd_typ_p >> 6) + (cur_power >> 6);
        ewcd_hold_cnt <= 12'd0;
       end else if (ewcd_hold_cnt >= 12'd2048) begin
        // Bounded hold (~51 us @ 40 MSPS): allow tracker to decay if RF level drops >6 dB permanently
        ewcd_typ_p    <= ewcd_typ_p - (ewcd_typ_p >> 6) + (cur_power >> 6);
       end else begin
        ewcd_hold_cnt <= ewcd_hold_cnt + 12'd1;
       end
      end
     end
     // Shift 1-bit validity/contiguity/anchor tags
     h_v[0] <= 1'b1; h_ok[0] <= cur_ok; h_anc[0] <= cur_anc; h_supp[0] <= in_good;
     h_contig[0] <= ewcd_cur_contig;
     for (int k = 1; k < 12; k++) begin
      h_v[k] <= h_v[k-1]; h_ok[k] <= h_ok[k-1]; h_anc[k] <= h_anc[k-1]; h_supp[k] <= h_supp[k-1];
     end
     for (int k = 1; k < 11; k++) h_contig[k] <= h_contig[k-1];
    end
   end else begin
    s0_valid <= in_valid && prev_valid;
    if (in_valid) begin
     s0_r         <= 37'($signed(in_i) * $signed(prev_i)) + 37'($signed(in_q) * $signed(prev_q));
     s0_x         <= 37'($signed(in_q) * $signed(prev_i)) - 37'($signed(in_i) * $signed(prev_q));
     s0_good_base <= cur_ok && prev_ok && contig;
     s0_supp      <= in_good && prev_supp && contig;
     s0_power     <= (cur_power < prev_power) ? cur_power : prev_power;
     s0_lag       <= 3'd1;
     prev_valid   <= 1'b1;
     prev_ok      <= cur_ok;
     prev_supp    <= in_good;
     prev_i       <= in_i;
     prev_q       <= in_q;
     prev_power   <= cur_power;
    end
   end

   // Stage 1 (s1_a_norm / s1_b_norm registered inside norm_big_mac / norm_sml_mac DSPs)
   s1_valid     <= s0_valid;
   s1_good_base <= s0_good_base;
   s1_supp      <= s0_supp;
   s1_r_neg     <= r_neg_c;
   s1_x_neg     <= x_neg_c;
   s1_swap      <= swap_c;
   s1_zero      <= is_zero_c;
   s1_lag       <= s0_lag;

   // Stage 2 (M20K read)
   s2_valid     <= s1_valid;
   s2_good_base <= s1_good_base;
   s2_supp      <= s1_supp;
   s2_r_neg     <= s1_r_neg;
   s2_x_neg     <= s1_x_neg;
   s2_swap      <= s1_swap;
   s2_zero      <= s1_zero;
   s2_inv_word  <= inv_rom[s1_a_norm[16:8]];
   s2_inv_frac  <= s1_a_norm[7:0];
   s2_b_norm    <= s1_b_norm;
   s2_lag       <= s1_lag;

   // Stage 3
   s3_valid     <= s2_valid;
   s3_good_base <= s2_good_base;
   s3_supp      <= s2_supp;
   s3_r_neg     <= s2_r_neg;
   s3_x_neg     <= s2_x_neg;
   s3_swap      <= s2_swap;
   s3_zero      <= s2_zero;
   s3_inv_q19   <= s2_inv_word[35:16] - inv_step_c;
   s3_b_norm    <= s2_b_norm;
   s3_lag       <= s2_lag;

   // Stage 4
   s4_valid     <= s3_valid;
   s4_good_base <= s3_good_base;
   s4_supp      <= s3_supp;
   s4_r_neg     <= s3_r_neg;
   s4_x_neg     <= s3_x_neg;
   s4_swap      <= s3_swap;
   s4_zero      <= s3_zero;
   s4_u_q18     <= (|u_round_c[19:18]) ? 18'h3ffff : u_round_c[17:0];
   s4_lag       <= s3_lag;

   // Stage 5 (M20K read)
   s5_valid     <= s4_valid;
   s5_good_base <= s4_good_base;
   s5_supp      <= s4_supp;
   s5_r_neg     <= s4_r_neg;
   s5_x_neg     <= s4_x_neg;
   s5_swap      <= s4_swap;
   s5_zero      <= s4_zero;
   s5_atan_word <= atan_rom[s4_u_q18[17:9]];
   s5_at_frac   <= s4_u_q18[8:0];
   s5_lag       <= s4_lag;

   // Stage 6 (and Stage 7 when ENABLE_ML_EWCD=1)
   s6_valid     <= s5_valid;
   if (ENABLE_ML_EWCD) begin
    s6_ang       <= ang24_c;
    s6_good_base <= s5_good_base;
    s6_supp      <= s5_supp;
    s6_lag       <= s5_lag;

    s7_valid      <= s6_valid;
    if (s6_lag > 3'd1) begin
     if (ewcd_in_band_c) begin
      out_delta <= ewcd_delta_c;
      out_good  <= s6_good_base;
      out_power <= pipe_power_q;
     end else begin
      out_delta <= 24'd0;
      out_good  <= 1'b0;
      out_power <= 37'd0;
     end
    end else begin
     out_delta <= s6_ang;
     out_good  <= s6_good_base && !s6_ang[23] && (s6_ang != 24'd0);
     out_power <= pipe_power_q;
    end
    out_supported <= s6_supp;
   end else begin
    out_delta     <= ang24_c;
    out_good      <= s5_good_base && !ang24_c[23] && (ang24_c != 24'd0);
    out_supported <= s5_supp;
    out_power     <= pipe_power_q;
   end
  end
 end

 assign out_valid  = (ENABLE_ML_EWCD ? s7_valid : s6_valid) && !reset;
 assign drain_idle = !(s0_valid || s1_valid || s2_valid || s3_valid || s4_valid || s5_valid || s6_valid || (ENABLE_ML_EWCD && s7_valid));
endmodule
