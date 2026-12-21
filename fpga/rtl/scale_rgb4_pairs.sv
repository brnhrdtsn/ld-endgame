// Four-tap Q12 RGB interpolation with per-channel neighbourhood limiting.
// Packed samples: {valid, colour-valid, R, G, B} with IN_BITS/OUT_BITS (8 or 10 Q2)
// and optional zero-mean 4x4 ordered Bayer dithering on the final 8-bit output.
// Three registered stages.
module scale_rgb4_pairs #(
 parameter int IN_BITS = 8,
 parameter int OUT_BITS = 8,
 parameter bit DITHER = 1'b0,
 parameter bit LIMITED_RANGE = 1'b0
)(
 input wire clk,reset,valid,
 input wire [4*(2+3*IN_BITS)-1:0] samples,
 input wire [51:0] coefficients,
 input wire [3:0] dither_xy = 4'd0,
 output logic out_valid,
 output wire [1+3*OUT_BITS:0] result
);
 localparam int IN_W = 2 + 3*IN_BITS;
 localparam int SHIFT = 12 + IN_BITS - OUT_BITS;
 localparam logic signed [25:0] MAX_OUT = (26'sd1 <<< OUT_BITS) - 26'sd1;
 function automatic logic [3:0] bayer4(input logic [3:0] xy);
  case (xy)
   4'd0:  bayer4 = 4'd0;  4'd1:  bayer4 = 4'd8;  4'd2:  bayer4 = 4'd2;  4'd3:  bayer4 = 4'd10;
   4'd4:  bayer4 = 4'd12; 4'd5:  bayer4 = 4'd4;  4'd6:  bayer4 = 4'd14; 4'd7:  bayer4 = 4'd6;
   4'd8:  bayer4 = 4'd3;  4'd9:  bayer4 = 4'd11; 4'd10: bayer4 = 4'd1;  4'd11: bayer4 = 4'd9;
   4'd12: bayer4 = 4'd15; 4'd13: bayer4 = 4'd7;  4'd14: bayer4 = 4'd13; default: bayer4 = 4'd5;
  endcase
 endfunction
 logic [2:0] vp,gp,cp;
 logic [3:0] d0,d1;
 wire [63:0] pairs[0:2][0:1];
 logic signed [25:0] sum[0:2];
 logic [IN_BITS-1:0] lo0[0:2],hi0[0:2],lo1[0:2],hi1[0:2];
 logic [OUT_BITS-1:0] rgb[0:2];
 always_ff @(posedge clk)begin
  if(reset)begin vp<=0;gp<=0;cp<=0;d0<=0;d1<=0;end
  else begin
   vp<={vp[1:0],valid};
   gp<={gp[1:0],samples[IN_W-1]&samples[2*IN_W-1]&samples[3*IN_W-1]&samples[4*IN_W-1]};
   cp<={cp[1:0],samples[IN_W-2]&samples[2*IN_W-2]&samples[3*IN_W-2]&samples[4*IN_W-2]};
   d0<=dither_xy;
   d1<=d0;
  end
 end
 // Subtle eighth-amplitude (+/-0.0625 LSB, centered at 0.5 LSB) 4x4 ordered Bayer
 // tie-breaking dither softens 8-bit contour steps around 0.44..0.56 LSB (exact
 // 50/50 split on half-LSB values) without adding visible 1-px Nyquist grain.
 wire signed [25:0] dither_bias = DITHER
  ? ((26'sd7 <<< (SHIFT - 4)) + (26'({21'd0, bayer4(d1), 1'b1}) <<< (SHIFT - 8)))
  : (26'sd1 <<< (SHIFT - 1));
 assign out_valid=vp[2];assign result={gp[2],cp[2],rgb[2],rgb[1],rgb[0]};
 for(genvar c=0;c<3;c++)begin: channels
  wire [IN_BITS-1:0] a=samples[c*IN_BITS+:IN_BITS],
                     b=samples[IN_W+c*IN_BITS+:IN_BITS],
                     d=samples[2*IN_W+c*IN_BITS+:IN_BITS],
                     e=samples[3*IN_W+c*IN_BITS+:IN_BITS];
  wire [IN_BITS-1:0] min0=a<b?a:b,min1=d<e?d:e,max0=a>b?a:b,max1=d>e?d:e;
  for(genvar j=0;j<2;j++)begin: pair
   localparam int T=2*j;
   rf_native_mac mac(.clk,.ena(3'b001),.accumulate(1'b0),
     .ax(18'($signed(coefficients[T*13+:13]))),.ay({{(18-IN_BITS){1'b0}},samples[T*IN_W+c*IN_BITS+:IN_BITS]}),.az(18'd0),
     .bx(18'($signed(coefficients[(T+1)*13+:13]))),.by({{(18-IN_BITS){1'b0}},samples[(T+1)*IN_W+c*IN_BITS+:IN_BITS]}),.bz(18'd0),
     .resulta(pairs[c][j]));
  end
  if (!DITHER && !LIMITED_RANGE && IN_BITS == OUT_BITS) begin : gen_fast_round_clamp
   // Exact algebraic identity: clamp((p0 + p1 + 2048) >>> 12, lo1, hi1) == (clamp(p0 + p1, lo1<<12, hi1<<12) + 2048) >>> 12.
   // Uses 3-input ternary adder and cuts Stage-2 sum registers from 26 bits to IN_BITS+3 bits.
   wire signed [25:0] sum_rnd = 26'($signed(pairs[c][0])) + 26'($signed(pairs[c][1])) + 26'sd2048;
   logic signed [IN_BITS+2:0] sum_q;
   wire signed [IN_BITS+2:0] lo_s = $signed({3'b000, lo1[c]});
   wire signed [IN_BITS+2:0] hi_s = $signed({3'b000, hi1[c]});
   always_ff @(posedge clk) begin
    lo0[c] <= min0 < min1 ? min0 : min1;
    hi0[c] <= max0 > max1 ? max0 : max1;
    lo1[c] <= lo0[c];
    hi1[c] <= hi0[c];
    sum_q  <= sum_rnd[IN_BITS+14:12];
    rgb[c] <= (sum_q < lo_s) ? lo1[c] :
              (sum_q > hi_s) ? hi1[c] : sum_q[OUT_BITS-1:0];
   end
  end else begin : gen_general_clamp_round
   wire signed [25:0] lo_q12 = 26'($signed({1'b0, lo1[c]})) <<< 12;
   wire signed [25:0] hi_q12 = 26'($signed({1'b0, hi1[c]})) <<< 12;
   wire signed [25:0] clamped_sum = (sum[c] < lo_q12) ? lo_q12 :
                                    (sum[c] > hi_q12) ? hi_q12 : sum[c];
   wire signed [25:0] rounded = (clamped_sum + dither_bias) >>> SHIFT;
   // Fused single-dither limited-range [16..235] conversion directly from high-precision
   // Q14 (IN_BITS=10 -> OUT_BITS=8) eliminates the un-dithered 36-level crush in hdmi_rgb_output.
   // Exact 219/255 in Q16 (56284/65536 = 0.8588257, max error 0.00055 LSB; 0->16, 255->235) via DSP.
   wire [15:0] full_q8 = (clamped_sum <= 26'sd0) ? 16'd0 :
                         (clamped_sum >= 26'sd4177920) ? 16'd65280 :
                         16'((clamped_sum + 26'sd32) >>> 6);
   (* multstyle = "dsp" *) wire [33:0] lim_prod = {2'b0, full_q8} * 18'd56284;
   wire [15:0] lim_q8  = lim_prod[31:16];
   // Subtle eighth-amplitude (+/-0.0625 LSB, centered at 0.500 LSB) 4x4 ordered Bayer
   // tie-breaking dither softens limited-range step boundaries without stamping a visible
   // 1-px checkerboard onto smooth DNR-cleaned walls or SMPTE bars.
   wire [7:0]  bayer_q8 = DITHER ? (8'd112 + {3'd0, bayer4(d1), 1'b1}) : 8'd128;
   wire [16:0] lim_sum = {1'b0, lim_q8} + {9'd0, bayer_q8};
   wire [8:0]  lim_out = 9'd16 + {1'b0, lim_sum[15:8]};
   always_ff @(posedge clk)begin
    lo0[c]<=min0<min1?min0:min1;hi0[c]<=max0>max1?max0:max1;
    lo1[c]<=lo0[c];hi1[c]<=hi0[c];
    sum[c]<=26'($signed(pairs[c][0]))+26'($signed(pairs[c][1]));
    if (LIMITED_RANGE && OUT_BITS == 8) begin
     rgb[c] <= (lim_out > 9'd235) ? 8'd235 : lim_out[7:0];
    end else begin
     if(rounded < 26'sd0) rgb[c] <= '0;
     else if(rounded > MAX_OUT) rgb[c] <= MAX_OUT[OUT_BITS-1:0];
     else rgb[c] <= rounded[OUT_BITS-1:0];
    end
   end
  end
 end
endmodule
