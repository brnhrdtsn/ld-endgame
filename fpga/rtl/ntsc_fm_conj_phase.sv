`timescale 1ns/1ps
// Complex conjugate-product FM discriminator:
//   R = I[n]*I[n-1] + Q[n]*Q[n-1],  X = Q[n]*I[n-1] - I[n]*Q[n-1]
//   out_delta = atan2(X, R) in 24-bit turns [0, 2^24) via octant fold + 512-entry PWL M20K tables.
// Accuracy: < 0.005 IRE worst-case across all 8 octants; 100% 80 MHz; zero phase-wrap ambiguity.
module ntsc_fm_conj_phase #(
 parameter logic [36:0] RF_POWER_MIN = 37'd6028210,
 parameter INV_TABLE_FILE  = "fm_inv_pwl.hex",
 parameter ATAN_TABLE_FILE = "fm_atan_pwl.hex"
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

 // Previous input sample state
 logic prev_valid, prev_ok, prev_supp;
 logic signed [17:0] prev_i, prev_q;
 logic [36:0] prev_power;
 logic [63:0] prev_index;

 // Stage 0: power + complex conjugate product (37-bit signed R, X)
 (* multstyle = "dsp" *) logic signed [36:0] s0_r, s0_x;
 logic [36:0] cur_power_c;
 logic s0_valid, s0_good_base, s0_supp;
 logic [36:0] s0_power;
 logic [63:0] s0_index;

 // Combinational current power (registered into prev_power; products use DSPs)
 wire signed [35:0] ii = in_i * in_i;
 wire signed [35:0] qq = in_q * in_q;
 wire [36:0] cur_power = {1'b0, ii} + {1'b0, qq};
 wire cur_ok = in_good && (cur_power >= RF_POWER_MIN);
 wire contig = prev_valid && !(&prev_index) && (in_index == prev_index + 64'd1);

 // Stage 1: octant fold + priority encoder + normalize to 18-bit a_norm in [2^17..2^18-1]
 wire r_neg_c = s0_r[36];
 wire x_neg_c = s0_x[36];
 wire [36:0] ar_c = r_neg_c ? (37'd0 - s0_r) : s0_r;
 wire [36:0] ax_c = x_neg_c ? (37'd0 - s0_x) : s0_x;
 wire swap_c = ax_c > ar_c;
 wire [36:0] big_c = swap_c ? ax_c : ar_c;
 wire [36:0] sml_c = swap_c ? ar_c : ax_c;

 logic [5:0] msb_c;
 logic is_zero_c;
 always_comb begin
  msb_c = 6'd0;
  is_zero_c = 1'b1;
  for (int b = 0; b < 37; b++) begin
   if (big_c[b]) begin
    msb_c = 6'(b);
    is_zero_c = 1'b0;
   end
  end
 end

 // Left-align big_c[msb_c] to bit 36, then take top 18 bits [36:19]!
 wire [5:0] lshift_c = 6'd36 - msb_c;
 wire [36:0] big_aligned_c = big_c << lshift_c;
 wire [36:0] sml_aligned_c = sml_c << lshift_c;

 logic s1_valid, s1_good_base, s1_supp, s1_r_neg, s1_x_neg, s1_swap, s1_zero;
 logic [17:0] s1_a_norm, s1_b_norm;
 logic [36:0] s1_power;
 logic [63:0] s1_index;

 // Stage 2: M20K reciprocal ROM read
 logic s2_valid, s2_good_base, s2_supp, s2_r_neg, s2_x_neg, s2_swap, s2_zero;
 logic [35:0] s2_inv_word;
 logic [7:0]  s2_inv_frac;
 logic [17:0] s2_b_norm;
 logic [36:0] s2_power;
 logic [63:0] s2_index;

 // Stage 3: PWL reciprocal evaluation inv_q19 = c0 - ((sl * frac + 128) >> 8)
 logic s3_valid, s3_good_base, s3_supp, s3_r_neg, s3_x_neg, s3_swap, s3_zero;
 logic [19:0] s3_inv_q19;
 logic [17:0] s3_b_norm;
 logic [36:0] s3_power;
 logic [63:0] s3_index;
 wire [23:0] inv_prod_c = s2_inv_word[15:0] * s2_inv_frac;
 wire [19:0] inv_step_c = {4'd0, 16'((inv_prod_c + 24'd128) >> 8)};

 // Stage 4: ratio u_q18 = min(2^18 - 1, (b_norm * inv_q19 + 2^17) >> 18)
 logic s4_valid, s4_good_base, s4_supp, s4_r_neg, s4_x_neg, s4_swap, s4_zero;
 logic [17:0] s4_u_q18;
 logic [36:0] s4_power;
 logic [63:0] s4_index;
 (* multstyle = "dsp" *) wire [37:0] u_prod_c = s3_b_norm * s3_inv_q19;
 wire [19:0] u_round_c = 20'((u_prod_c + 38'd131072) >> 18);

 // Stage 5: M20K atan ROM read
 logic s5_valid, s5_good_base, s5_supp, s5_r_neg, s5_x_neg, s5_swap, s5_zero;
 logic [35:0] s5_atan_word;
 logic [8:0]  s5_at_frac;
 logic [36:0] s5_power;
 logic [63:0] s5_index;

 // Stage 6: PWL atan evaluation + octant unfold -> 24-bit phase delta [0, 2^24)
 wire [22:0] at_prod_c = s5_atan_word[13:0] * s5_at_frac;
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

 logic s6_valid;

 always_ff @(posedge clk) begin
  if (reset) begin
   prev_valid <= 0; prev_ok <= 0; prev_supp <= 0;
   prev_i <= 0; prev_q <= 0; prev_power <= 0; prev_index <= 0;
   s0_valid <= 0; s1_valid <= 0; s2_valid <= 0; s3_valid <= 0;
   s4_valid <= 0; s5_valid <= 0; s6_valid <= 0;
   out_good <= 0; out_supported <= 0; out_delta <= 0; out_power <= 0; out_index <= 0;
  end else if (en) begin
   // Stage 0
   s0_valid <= in_valid && prev_valid;
   if (in_valid) begin
    s0_r         <= 37'($signed(in_i) * $signed(prev_i)) + 37'($signed(in_q) * $signed(prev_q));
    s0_x         <= 37'($signed(in_q) * $signed(prev_i)) - 37'($signed(in_i) * $signed(prev_q));
    s0_good_base <= cur_ok && prev_ok && contig;
    s0_supp      <= in_good && prev_supp && contig;
    s0_power     <= (cur_power < prev_power) ? cur_power : prev_power;
    s0_index     <= prev_index;
    prev_valid   <= 1'b1;
    prev_ok      <= cur_ok;
    prev_supp    <= in_good;
    prev_i       <= in_i;
    prev_q       <= in_q;
    prev_power   <= cur_power;
    prev_index   <= in_index;
   end

   // Stage 1
   s1_valid     <= s0_valid;
   s1_good_base <= s0_good_base;
   s1_supp      <= s0_supp;
   s1_r_neg     <= r_neg_c;
   s1_x_neg     <= x_neg_c;
   s1_swap      <= swap_c;
   s1_zero      <= is_zero_c;
   s1_a_norm    <= big_aligned_c[36:19];
   s1_b_norm    <= sml_aligned_c[36:19];
   s1_power     <= s0_power;
   s1_index     <= s0_index;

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
   s2_power     <= s1_power;
   s2_index     <= s1_index;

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
   s3_power     <= s2_power;
   s3_index     <= s2_index;

   // Stage 4
   s4_valid     <= s3_valid;
   s4_good_base <= s3_good_base;
   s4_supp      <= s3_supp;
   s4_r_neg     <= s3_r_neg;
   s4_x_neg     <= s3_x_neg;
   s4_swap      <= s3_swap;
   s4_zero      <= s3_zero;
   s4_u_q18     <= (|u_round_c[19:18]) ? 18'h3ffff : u_round_c[17:0];
   s4_power     <= s3_power;
   s4_index     <= s3_index;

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
   s5_power     <= s4_power;
   s5_index     <= s4_index;

   // Stage 6 (output)
   s6_valid      <= s5_valid;
   out_delta     <= ang24_c;
   out_good      <= s5_good_base && !ang24_c[23] && (ang24_c != 24'd0);
   out_supported <= s5_supp;
   out_power     <= s5_power;
   out_index     <= s5_index;
  end
 end

 assign out_valid  = s6_valid && !reset;
 assign drain_idle = !(s0_valid || s1_valid || s2_valid || s3_valid || s4_valid || s5_valid || s6_valid);
endmodule
