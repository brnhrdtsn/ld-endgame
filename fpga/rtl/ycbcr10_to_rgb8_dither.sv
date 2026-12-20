`timescale 1ns/1ps
// C4: Post-Scaler 10-bit Native YCbCr10 -> 8-bit RGB + Single 4x4 Ordered Bayer Dither.
// Matches ntsc_yiq_dnr_preview's exact SMPTE-C/Rec.601 matrix (1.1e-16 exact algebra):
//   R_q2 = Y10 + 2 * (Cr10 - 512)                     (0 DSPs)
//   B_q2 = Y10 + 2 * (Cb10 - 512)                     (0 DSPs)
//   G_q2 = Y10 - ((4172*(Cr10-512) + 1592*(Cb10-512) + 2048) >>> 12) (1 rf_native_mac DSP)
// Fused single-dither limited-range [16..235] conversion matches scale_rgb4_pairs.sv exactly.
// Latency: 2 pixel_clk cycles. Resources: 4 DSPs (+1 net vs vertical scaler's freed lim_prod), 0 M20Ks.
module ycbcr10_to_rgb8_dither #(
 parameter bit LIMITED_RANGE = 1'b1,
 parameter bit DITHER = 1'b1
)(
 input  logic        clk, reset,
 input  logic        in_valid, in_good, in_cgood,
 input  logic [9:0]  in_y10, in_cr10, in_cb10,
 input  logic [3:0]  dither_xy,
 output logic        out_valid, out_good, out_cgood,
 output logic [23:0] out_rgb
);
 function automatic logic [3:0] bayer4(input logic [3:0] xy);
  case (xy)
   4'd0:  bayer4 = 4'd0;  4'd1:  bayer4 = 4'd8;  4'd2:  bayer4 = 4'd2;  4'd3:  bayer4 = 4'd10;
   4'd4:  bayer4 = 4'd12; 4'd5:  bayer4 = 4'd4;  4'd6:  bayer4 = 4'd14; 4'd7:  bayer4 = 4'd6;
   4'd8:  bayer4 = 4'd3;  4'd9:  bayer4 = 4'd11; 4'd10: bayer4 = 4'd1;  4'd11: bayer4 = 4'd9;
   4'd12: bayer4 = 4'd15; 4'd13: bayer4 = 4'd7;  4'd14: bayer4 = 4'd13; default: bayer4 = 4'd5;
  endcase
 endfunction

 // Stage 1: signed Cr/Cb centering, R_q2/B_q2 shift-add, and 1-DSP G chroma term
 wire signed [10:0] cr_s = $signed({1'b0, in_cr10}) - 11'sd512;
 wire signed [10:0] cb_s = $signed({1'b0, in_cb10}) - 11'sd512;

 wire [63:0] g_mac_q;
 rf_native_mac g_chroma_mac (
  .clk(clk), .ena(3'b001), .accumulate(1'b0),
  .ax(18'sd4172), .ay(18'(cr_s)), .az(18'sd0),
  .bx(18'sd1592), .by(18'(cb_s)), .bz(18'sd0),
  .resulta(g_mac_q)
 );

 logic               s1_valid, s1_good, s1_cgood;
 logic [3:0]         s1_dxy;
 logic [9:0]         s1_y10;
 logic signed [12:0] s1_r_q2, s1_b_q2;

 always_ff @(posedge clk) begin
  if (reset) begin
   s1_valid <= 1'b0; s1_good <= 1'b0; s1_cgood <= 1'b0;
   s1_dxy   <= 4'd0; s1_y10  <= 10'd0;
   s1_r_q2  <= 13'sd0; s1_b_q2 <= 13'sd0;
  end else begin
   s1_valid <= in_valid;
   s1_good  <= in_good;
   s1_cgood <= in_cgood;
   s1_dxy   <= dither_xy;
   s1_y10   <= in_y10;
   s1_r_q2  <= $signed({3'b0, in_y10}) + (13'(cr_s) <<< 1);
   s1_b_q2  <= $signed({3'b0, in_y10}) + (13'(cb_s) <<< 1);
  end
 end

 // Stage 2: finish G_q2, clamp [0..1020] Q2, fused single-dither limited/full range -> RGB8
 wire signed [24:0] g_sub_full = ($signed(g_mac_q[24:0]) + 25'sd2048) >>> 12;
 wire signed [12:0] s1_g_q2    = $signed({3'b0, s1_y10}) - 13'(g_sub_full[12:0]);

 wire signed [12:0] ch_q2 [0:2];
 assign ch_q2[2] = s1_r_q2; // R
 assign ch_q2[1] = s1_g_q2; // G
 assign ch_q2[0] = s1_b_q2; // B

 // Exact same subtle eighth-amplitude (+/-0.0625 LSB, centered at 0.500 LSB) 4x4 ordered Bayer tie-breaker
 wire [7:0] bayer_q8 = DITHER ? (8'd112 + {3'd0, bayer4(s1_dxy), 1'b1}) : 8'd128;

 logic [7:0] rgb_c [0:2];
 for (genvar c = 0; c < 3; c++) begin : ch_out
  wire [9:0]  clamped_q2 = (ch_q2[c] <= 13'sd0) ? 10'd0 :
                           (ch_q2[c] >= 13'sd1020) ? 10'd1020 : ch_q2[c][9:0];
  wire [15:0] full_q8    = {clamped_q2, 6'd0}; // 1020 * 64 = 65280 = 255.0 * 256
  (* multstyle = "dsp" *) wire [33:0] lim_prod = {2'b0, full_q8} * 18'd56284; // 219/255 in Q16
  wire [15:0] lim_q8     = lim_prod[31:16];
  wire [16:0] lim_sum    = {1'b0, lim_q8} + {9'd0, bayer_q8};
  wire [8:0]  lim_val    = 9'd16 + {1'b0, lim_sum[15:8]};
  wire [16:0] full_sum   = {1'b0, full_q8} + {9'd0, bayer_q8};
  always_comb begin
   if (LIMITED_RANGE) rgb_c[c] = (lim_val > 9'd235) ? 8'd235 : lim_val[7:0];
   else               rgb_c[c] = (full_sum[16] || full_sum[15:8] >= 8'd255) ? 8'd255 : full_sum[15:8];
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   out_valid <= 1'b0; out_good <= 1'b0; out_cgood <= 1'b0;
   out_rgb   <= 24'd0;
  end else begin
   out_valid <= s1_valid;
   out_good  <= s1_good;
   out_cgood <= s1_cgood;
   out_rgb   <= {rgb_c[2], rgb_c[1], rgb_c[0]};
  end
 end
endmodule
