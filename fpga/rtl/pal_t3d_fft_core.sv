`timescale 1ns/1ps
// Complete 16x32x8 Collapsed 3D BBC Transform PAL Engine + 16x16 2D Fallback @ 240 MHz.
// 0-LSB bit-exact with gen_tpal_rtl_vectors.py (74.6 dB PSNR vs 64-bit double-precision rfftn!).
//
// Pipeline / Inter-tile Overlap:
//   - Accepts start for tile T (runs X-FFT -> Y-FFT -> Z-FFT -> Fused SymFilter+Zeval -> Y-IFFT -> X-IFFT).
//   - Pulses xbuf_free as soon as Y-FFT finishes reading X_buf; caller may assert preload_start
//     to overlap Tile T+1's 256-cycle X-FFT with Tile T's 350-cycle Z-FFT/Filter/Y-IFFT backend!
//     (When preloaded, Tile T+1 skips X-FFT directly into Y-FFT -> ~690 cycles/tile = 12.8 ms/field!)
//   - mode_2d=1 skips Z-FFT and runs 16x16 2D Transform PAL on single field z_out (startup/EOF/scene cuts).
module pal_t3d_fft_core #(
 parameter bit PACE2_OUT = 1'b0,
 parameter bit ONLY_2D   = 1'b0
) (
 input  logic               clk,
 input  logic               reset,
 // Tile launch
 input  logic               start,
 input  logic               out_odd,      // 0 = even field (z=3), 1 = odd field (z=4)
 input  logic               mode_2d,      // 0 = full 3D 16x32x8, 1 = 2D 16x16 fallback on z_out
 input  logic [10:0]        t_sq_q10,     // squared threshold in Q10 (164=0.4^2, 256=0.5^2, 369=0.6^2)
 output logic               ready,
 // Optional overlapped X-FFT preload of next tile into X_buf after Y-FFT finishes
 output logic               xbuf_free,    // high while X_buf is idle during backend (Z/Filt/Yinv)
 input  logic               preload_start,
 input  logic               preload_odd,
 input  logic               preload_mode_2d,
 // Read port to external Ping-Pong Super-Column Input RAM (1-cycle synchronous read latency!)
 output logic               in_rd_en,
 output logic [2:0]         in_rd_z,
 output logic [3:0]         in_rd_y,
 output logic               in_rd_half,   // 0: px[0..7], 1: px[8..15]
 input  logic [95:0]        in_rd_data,   // 8 x signed 12-bit Q4 centered IRE packed [12*k +: 12]
 // Output chroma stream (16 lines x 16 signed 14-bit Q4 pixels)
 output logic               out_valid,
 output logic [3:0]         out_y,
 output logic signed [13:0] out_px [0:15],
 output logic               done
);
 localparam logic signed [15:0] C_SQRT2     = 16'sd11585; // 1/sqrt(2) Q14
 localparam logic signed [15:0] INV_WZ3_Q14 = 16'sd17032; // 1/w_z(3) Q14

 // ---- Lookup tables (exact Q14 matching gen_tpal_rtl_vectors.py) ----
 function automatic logic signed [15:0] wzy_lut(input logic [2:0] z, input logic [3:0] m, input logic m2d);
  logic [1:0] zr;
  logic [3:0] mr;
  if (m2d) begin
   case (m[3] ? (4'd15 - m) : m)
    4'd0: return 16'sd157;   4'd1: return 16'sd1381;  4'd2: return 16'sd3641;  4'd3: return 16'sd6594;
    4'd4: return 16'sd9790;  4'd5: return 16'sd12743; 4'd6: return 16'sd15003; default: return 16'sd16227;
   endcase
  end else begin
   zr = z[2] ? (2'd3 - z[1:0]) : z[1:0];
   mr = z[2] ? (4'd15 - m)     : m;
   case ({zr, mr})
    6'd0:  return 16'sd13;    6'd1:  return 16'sd71;    6'd2:  return 16'sd165;   6'd3:  return 16'sd281;
    6'd4:  return 16'sd403;   6'd5:  return 16'sd510;   6'd6:  return 16'sd587;   6'd7:  return 16'sd623;
    6'd8:  return 16'sd611;   6'd9:  return 16'sd553;   6'd10: return 16'sd459;   6'd11: return 16'sd343;
    6'd12: return 16'sd221;   6'd13: return 16'sd114;   6'd14: return 16'sd37;    6'd15: return 16'sd1;
    6'd16: return 16'sd12;    6'd17: return 16'sd298;   6'd18: return 16'sd924;   6'd19: return 16'sd1795;
    6'd20: return 16'sd2776;  6'd21: return 16'sd3721;  6'd22: return 16'sd4483;  6'd23: return 16'sd4948;
    6'd24: return 16'sd5045;  6'd25: return 16'sd4759;  6'd26: return 16'sd4133;  6'd27: return 16'sd3262;
    6'd28: return 16'sd2281;  6'd29: return 16'sd1336;  6'd30: return 16'sd574;   6'd31: return 16'sd109;
    6'd32: return 16'sd244;   6'd33: return 16'sd1285;  6'd34: return 16'sd2994;  6'd35: return 16'sd5108;
    6'd36: return 16'sd7308;  6'd37: return 16'sd9256;  6'd38: return 16'sd10658; 6'd39: return 16'sd11300;
    6'd40: return 16'sd11083; 6'd41: return 16'sd10042; 6'd42: return 16'sd8333;  6'd43: return 16'sd6219;
    6'd44: return 16'sd4019;  6'd45: return 16'sd2071;  6'd46: return 16'sd669;   6'd47: return 16'sd27;
    6'd48: return 16'sd38;    6'd49: return 16'sd930;   6'd50: return 16'sd2881;  6'd51: return 16'sd5593;
    6'd52: return 16'sd8652;  6'd53: return 16'sd11595; 6'd54: return 16'sd13972; 6'd55: return 16'sd15420;
    6'd56: return 16'sd15722; 6'd57: return 16'sd14830; 6'd58: return 16'sd12879; 6'd59: return 16'sd10167;
    6'd60: return 16'sd7108;  6'd61: return 16'sd4165;  6'd62: return 16'sd1788;  default: return 16'sd340;
   endcase
  end
 endfunction

 function automatic logic signed [15:0] w32_r(input logic [3:0] k);
  case (k)
   4'd0:  return  16'sd16384; 4'd1:  return  16'sd16069; 4'd2:  return  16'sd15137; 4'd3:  return  16'sd13623;
   4'd4:  return  16'sd11585; 4'd5:  return  16'sd9102;  4'd6:  return  16'sd6270;  4'd7:  return  16'sd3196;
   4'd8:  return  16'sd0;     4'd9:  return -16'sd3196;  4'd10: return -16'sd6270;  4'd11: return -16'sd9102;
   4'd12: return -16'sd11585; 4'd13: return -16'sd13623; 4'd14: return -16'sd15137; default: return -16'sd16069;
  endcase
 endfunction

 function automatic logic signed [15:0] w32_i(input logic [3:0] k, input logic conj);
  logic signed [15:0] v;
  case (k)
   4'd0:  v =  16'sd0;     4'd1:  v = -16'sd3196;  4'd2:  v = -16'sd6270;  4'd3:  v = -16'sd9102;
   4'd4:  v = -16'sd11585; 4'd5:  v = -16'sd13623; 4'd6:  v = -16'sd15137; 4'd7:  v = -16'sd16069;
   4'd8:  v = -16'sd16384; 4'd9:  v = -16'sd16069; 4'd10: v = -16'sd15137; 4'd11: v = -16'sd13623;
   4'd12: v = -16'sd11585; 4'd13: v = -16'sd9102;  4'd14: v = -16'sd6270;  default: v = -16'sd3196;
  endcase
  return conj ? -v : v;
 endfunction

 // 41 unique (y, xi) symmetry pairs: 0..15 -> (0..15, xi=0), 16..31 -> (0..15, xi=1),
 // 32..40 -> ({0,1,2,3,4,9,10,11,12}, xi=2)
 function automatic logic [6:0] pair_yx(input logic [5:0] idx);
  if (idx < 6'd16)      return {3'd0, idx[3:0]};
  else if (idx < 6'd32) return {3'd1, idx[3:0]};
  else begin
   case (idx - 6'd32)
    6'd0: return {3'd2, 4'd0};  6'd1: return {3'd2, 4'd1};  6'd2: return {3'd2, 4'd2};
    6'd3: return {3'd2, 4'd3};  6'd4: return {3'd2, 4'd4};  6'd5: return {3'd2, 4'd9};
    6'd6: return {3'd2, 4'd10}; 6'd7: return {3'd2, 4'd11}; default: return {3'd2, 4'd12};
   endcase
  end
 endfunction

 function automatic logic signed [17:0] sat18_21(input logic signed [20:0] v);
  if (v > 21'sd131071)  return  18'sd131071;
  if (v < -21'sd131072) return -18'sd131072;
  return v[17:0];
 endfunction

 function automatic logic signed [17:0] sat18_36(input logic signed [35:0] v);
  if (v > 36'sd131071)  return  18'sd131071;
  if (v < -36'sd131072) return -18'sd131072;
  return v[17:0];
 endfunction

 // ==========================================================================
 // 1. Dedicated X-FFT / X-IFFT Unit & 4-Bank X_buf (4 M20Ks)
 // ==========================================================================
 logic               xf_busy, xf_ready_flag, xf_mode_2d, xf_odd;
 logic [7:0]         xf_rd_cnt;   // 0..255 (3D) or 0..31 (2D): {z[2:0], y[3:0], half}
 logic               xf_rd_v;
 logic [7:0]         xf_rd_tag_d;
 logic signed [11:0] xf_in_px [0:7];

 always_comb begin
  for (int k = 0; k < 8; k++) xf_in_px[k] = $signed(in_rd_data[12*k +: 12]);
 end

 logic               xfft_fwd_out_v;
 logic [6:0]         xfft_fwd_out_tag;
 logic signed [17:0] xfft_fwd_r [0:4], xfft_fwd_i [0:4];
 logic               xfft_inv_v;
 logic [3:0]         xfft_inv_y;
 logic signed [17:0] xfft_inv_r [0:4], xfft_inv_i [0:4];

 pal_t3d_xfft u_xfft (
  .clk, .reset,
  .fwd_valid(xf_rd_v), .fwd_half(xf_rd_tag_d[0]), .fwd_tag(xf_rd_tag_d[7:1]), .fwd_px(xf_in_px),
  .fwd_out_valid(xfft_fwd_out_v), .fwd_out_tag(xfft_fwd_out_tag),
  .fwd_out_r(xfft_fwd_r), .fwd_out_i(xfft_fwd_i),
  .inv_valid(xfft_inv_v), .inv_y(xfft_inv_y), .inv_in_r(xfft_inv_r), .inv_in_i(xfft_inv_i),
  .inv_out_valid(out_valid), .inv_out_y(out_y), .inv_out_px(out_px)
 );

 // 4 x 256 x 36 M20K X_buf:
 //   xe0: even y (y[0]=0), xi in {0,1,2} -> addr {z[2:0], y[3:1], xi[1:0]}
 //   xe1: even y (y[0]=0), xi in {3,4}   -> addr {1'b0, z[2:0], y[3:1], xi[0]}
 //   xo0: odd  y (y[0]=1), xi in {0,1,2} -> addr {z[2:0], y[3:1], xi[1:0]}
 //   xo1: odd  y (y[0]=1), xi in {3,4}   -> addr {1'b0, z[2:0], y[3:1], xi[0]}
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] x_e0 [0:255];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] x_e1 [0:255];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] x_o0 [0:255];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] x_o1 [0:255];
 logic [35:0] xe0_q, xe1_q, xo0_q, xo1_q;

 // X_buf writer FSMs (separate even/odd 3-cycle writers since fwd_out_valid fires every 2 clks alternating y[0]!)
 logic [1:0]         xw_e_st, xw_o_st; // 0=idle, 1=write xi=0&3, 2=write xi=1&4, 3=write xi=2
 logic [5:0]         xw_e_zy, xw_o_zy; // {z[2:0], y[3:1]}
 logic signed [17:0] xw_e_r [0:4], xw_e_i [0:4];
 logic signed [17:0] xw_o_r [0:4], xw_o_i [0:4];
 logic [7:0]         xf_written_cnt;   // counts completed lines written to X_buf (128 in 3D, 16 in 2D)

 logic       xe0_we, xe1_we, xo0_we, xo1_we;
 logic [7:0] xe0_wa, xe1_wa, xo0_wa, xo1_wa;
 logic [35:0] xe0_wd, xe1_wd, xo0_wd, xo1_wd;
 always_comb begin
  xe0_we = 1'b0; xe1_we = 1'b0; xo0_we = 1'b0; xo1_we = 1'b0;
  xe0_wa = 8'd0; xe1_wa = 8'd0; xo0_wa = 8'd0; xo1_wa = 8'd0;
  xe0_wd = 36'd0; xe1_wd = 36'd0; xo0_wd = 36'd0; xo1_wd = 36'd0;
  case (xw_e_st)
   2'd1: begin
    xe0_we = 1'b1; xe0_wa = {xw_e_zy, 2'd0}; xe0_wd = {xw_e_r[0], xw_e_i[0]};
    xe1_we = 1'b1; xe1_wa = {1'b0, xw_e_zy, 1'b0}; xe1_wd = {xw_e_r[3], xw_e_i[3]};
   end
   2'd2: begin
    xe0_we = 1'b1; xe0_wa = {xw_e_zy, 2'd1}; xe0_wd = {xw_e_r[1], xw_e_i[1]};
    xe1_we = 1'b1; xe1_wa = {1'b0, xw_e_zy, 1'b1}; xe1_wd = {xw_e_r[4], xw_e_i[4]};
   end
   2'd3: begin
    xe0_we = 1'b1; xe0_wa = {xw_e_zy, 2'd2}; xe0_wd = {xw_e_r[2], xw_e_i[2]};
   end
   default: ;
  endcase
  case (xw_o_st)
   2'd1: begin
    xo0_we = 1'b1; xo0_wa = {xw_o_zy, 2'd0}; xo0_wd = {xw_o_r[0], xw_o_i[0]};
    xo1_we = 1'b1; xo1_wa = {1'b0, xw_o_zy, 1'b0}; xo1_wd = {xw_o_r[3], xw_o_i[3]};
   end
   2'd2: begin
    xo0_we = 1'b1; xo0_wa = {xw_o_zy, 2'd1}; xo0_wd = {xw_o_r[1], xw_o_i[1]};
    xo1_we = 1'b1; xo1_wa = {1'b0, xw_o_zy, 1'b1}; xo1_wd = {xw_o_r[4], xw_o_i[4]};
   end
   2'd3: begin
    xo0_we = 1'b1; xo0_wa = {xw_o_zy, 2'd2}; xo0_wd = {xw_o_r[2], xw_o_i[2]};
   end
   default: ;
  endcase
 end

 // X_buf read address (from Y-FFT loader)
 logic       xb_re;
 logic [2:0] xb_rz;
 logic [2:0] xb_rm;  // y[3:1] = 0..7
 logic [2:0] xb_rxi; // 0..4
 wire [7:0] xb_ra0 = {xb_rz, xb_rm, xb_rxi[1:0]};
 wire [7:0] xb_ra1 = {1'b0, xb_rz, xb_rm, (xb_rxi == 3'd4)};

 always_ff @(posedge clk) begin
  if (xe0_we) x_e0[xe0_wa] <= xe0_wd;
  if (xe1_we) x_e1[xe1_wa] <= xe1_wd;
  if (xo0_we) x_o0[xo0_wa] <= xo0_wd;
  if (xo1_we) x_o1[xo1_wa] <= xo1_wd;
  if (xb_re) begin
   xe0_q <= x_e0[xb_ra0];
   xe1_q <= x_e1[xb_ra1];
   xo0_q <= x_o0[xb_ra0];
   xo1_q <= x_o1[xb_ra1];
  end
 end

 // ==========================================================================
 // 2. Shared 16-pt Radix-4 Y-FFT / Y-IFFT & 8-Bank F_mem (8 M20Ks)
 // ==========================================================================
 logic               yfft_in_v, yfft_in_inv, yfft_ready, yfft_out_v;
 logic signed [17:0] yfft_in_r [0:15], yfft_in_i [0:15];
 logic signed [17:0] yfft_out_r [0:15], yfft_out_i [0:15];

 pal_fft16_r4 u_yfft (
  .clk, .reset,
  .in_valid(yfft_in_v), .in_inverse(yfft_in_inv),
  .in_xr(yfft_in_r), .in_xi(yfft_in_i),
  .ready(yfft_ready),
  .out_valid(yfft_out_v), .out_xr(yfft_out_r), .out_xi(yfft_out_i)
 );

 // 8 x 128 x 36 M20K F_mem[0..7], addressed by {xi[2:0], y[3:0]} (0..79)
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem0 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem1 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem2 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem3 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem4 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem5 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem6 [0:127];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] f_mem7 [0:127];
 logic [35:0] fm_q [0:7];

 logic [7:0]  fm_we;
 logic [6:0]  fm_wa [0:7];
 logic [35:0] fm_wd [0:7];
 logic        fm_re;
 logic [6:0]  fm_ra;

 always_ff @(posedge clk) begin
  if (fm_we[0]) f_mem0[fm_wa[0]] <= fm_wd[0];
  if (fm_we[1]) f_mem1[fm_wa[1]] <= fm_wd[1];
  if (fm_we[2]) f_mem2[fm_wa[2]] <= fm_wd[2];
  if (fm_we[3]) f_mem3[fm_wa[3]] <= fm_wd[3];
  if (fm_we[4]) f_mem4[fm_wa[4]] <= fm_wd[4];
  if (fm_we[5]) f_mem5[fm_wa[5]] <= fm_wd[5];
  if (fm_we[6]) f_mem6[fm_wa[6]] <= fm_wd[6];
  if (fm_we[7]) f_mem7[fm_wa[7]] <= fm_wd[7];
  if (fm_re) begin
   fm_q[0] <= f_mem0[fm_ra];
   fm_q[1] <= f_mem1[fm_ra];
   fm_q[2] <= f_mem2[fm_ra];
   fm_q[3] <= f_mem3[fm_ra];
   fm_q[4] <= f_mem4[fm_ra];
   fm_q[5] <= f_mem5[fm_ra];
   fm_q[6] <= f_mem6[fm_ra];
   fm_q[7] <= f_mem7[fm_ra];
  end
 end

 // Yout_mem (128 x 36 M20K, 1 M20K) storing post-filter/zeval/W32_conj/INV_WZ3 (xi=0..4, y=0..15)
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] yout_mem [0:127];
 logic        yo_we, yo_re;
 logic [6:0]  yo_wa, yo_ra;
 logic [35:0] yo_wd, yo_q;
 always_ff @(posedge clk) begin
  if (yo_we) yout_mem[yo_wa] <= yo_wd;
  if (yo_re) yo_q <= yout_mem[yo_ra];
 end

 // Xinv_buf: 5 x 16 x 36 in 5 free M20Ks (frees ~90 MLAB ALMs, 1-cycle read of all 5 X-bins per y!)
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] xinv_0 [0:15];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] xinv_1 [0:15];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] xinv_2 [0:15];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] xinv_3 [0:15];
 (* ramstyle = "M20K, no_rw_check" *) logic [35:0] xinv_4 [0:15];
 logic [4:0]  xinv_we;
 logic [3:0]  xinv_wa, xinv_ra;
 logic [35:0] xinv_wd;
 logic [35:0] xinv_q [0:4];
 always_ff @(posedge clk) begin
  if (xinv_we[0]) xinv_0[xinv_wa] <= xinv_wd;
  if (xinv_we[1]) xinv_1[xinv_wa] <= xinv_wd;
  if (xinv_we[2]) xinv_2[xinv_wa] <= xinv_wd;
  if (xinv_we[3]) xinv_3[xinv_wa] <= xinv_wd;
  if (xinv_we[4]) xinv_4[xinv_wa] <= xinv_wd;
  xinv_q[0] <= xinv_0[xinv_ra];
  xinv_q[1] <= xinv_1[xinv_ra];
  xinv_q[2] <= xinv_2[xinv_ra];
  xinv_q[3] <= xinv_3[xinv_ra];
  xinv_q[4] <= xinv_4[xinv_ra];
 end

 // ==========================================================================
 // 3. Shared DSP Banks (ALL strictly FF -> DSP -> FF @ 240 MHz!)
 // ==========================================================================
 // 3A. WZY Windowing Multipliers (4 x 18x16 = 2 physical DSPs): scales 2 complex values/clk
 logic signed [17:0] wz_er, wz_ei, wz_or, wz_oi;
 logic signed [15:0] wz_ce, wz_co;
 (* multstyle = "dsp" *) logic signed [33:0] wz_per, wz_pei, wz_por, wz_poi;

 // 3B. W32 Complex Multiplier + INV_WZ3 Gain Multiplier (4 + 2 = 6 mults = 3 physical DSPs)
 // Unconditional w32_*_d packs 100% into hard Agilex 5 MPDSP INPUT_REGs (+2.0 ns @ 240 MHz!)
 logic signed [17:0] w32_ar, w32_ai, w32_ar_d, w32_ai_d;
 logic signed [15:0] w32_wr, w32_wi, w32_wr_d, w32_wi_d;
 (* multstyle = "dsp" *) logic signed [33:0] w32_prr, w32_pii, w32_pri, w32_pir;

 logic signed [17:0] gain_ar, gain_ai;
 (* multstyle = "dsp" *) logic signed [33:0] gain_pr, gain_pi;

 // 3C. Shared Z-FFT / Z-Eval INV_SQRT2 Multipliers (4 mults = 2 physical DSPs; never overlap!)
 logic signed [20:0] zc_a [0:3];
 (* multstyle = "dsp" *) logic signed [36:0] zc_p [0:3];

 // 3D. 2-Lane Symmetry Filter Squarers + Explicit 18x11 Threshold Multipliers (8 squarers = 4 DSPs + 8 18x11 = 4 DSPs!)
 logic signed [17:0] sf_ar0, sf_ai0, sf_br0, sf_bi0;
 logic signed [17:0] sf_ar1, sf_ai1, sf_br1, sf_bi1;
 (* multstyle = "dsp" *) logic signed [35:0] sf_pr0, sf_pi0, sf_qr0, sf_qi0;
 (* multstyle = "dsp" *) logic signed [35:0] sf_pr1, sf_pi1, sf_qr1, sf_qi1;
 logic [35:0] sf_mi0, sf_mr0, sf_mi1, sf_mr1;
 logic [10:0] sf_tsq_r;
 (* multstyle = "dsp" *) logic [28:0] sf_ti0_lo, sf_ti0_hi, sf_tr0_lo, sf_tr0_hi;
 (* multstyle = "dsp" *) logic [28:0] sf_ti1_lo, sf_ti1_hi, sf_tr1_lo, sf_tr1_hi;

 always_ff @(posedge clk) begin
  wz_per <= wz_er * wz_ce; wz_pei <= wz_ei * wz_ce;
  wz_por <= wz_or * wz_co; wz_poi <= wz_oi * wz_co;

  sf_pr0 <= sf_ar0 * sf_ar0; sf_pi0 <= sf_ai0 * sf_ai0;
  sf_qr0 <= sf_br0 * sf_br0; sf_qi0 <= sf_bi0 * sf_bi0;

  sf_ti0_lo <= sf_mi0[17:0] * sf_tsq_r; sf_ti0_hi <= sf_mi0[35:18] * sf_tsq_r;
  sf_tr0_lo <= sf_mr0[17:0] * sf_tsq_r; sf_tr0_hi <= sf_mr0[35:18] * sf_tsq_r;

  if (!ONLY_2D) begin
   w32_ar_d <= w32_ar; w32_ai_d <= w32_ai;
   w32_wr_d <= w32_wr; w32_wi_d <= w32_wi;
   w32_prr <= w32_ar_d * w32_wr_d; w32_pii <= w32_ai_d * w32_wi_d;
   w32_pri <= w32_ar_d * w32_wi_d; w32_pir <= w32_ai_d * w32_wr_d;

   gain_pr <= gain_ar * INV_WZ3_Q14;
   gain_pi <= gain_ai * INV_WZ3_Q14;

   for (int k = 0; k < 4; k++) zc_p[k] <= zc_a[k] * C_SQRT2;

   sf_pr1 <= sf_ar1 * sf_ar1; sf_pi1 <= sf_ai1 * sf_ai1;
   sf_qr1 <= sf_br1 * sf_br1; sf_qi1 <= sf_bi1 * sf_bi1;

   sf_ti1_lo <= sf_mi1[17:0] * sf_tsq_r; sf_ti1_hi <= sf_mi1[35:18] * sf_tsq_r;
   sf_tr1_lo <= sf_mr1[17:0] * sf_tsq_r; sf_tr1_hi <= sf_mr1[35:18] * sf_tsq_r;
  end else begin
   w32_ar_d <= 18'sd0; w32_ai_d <= 18'sd0; w32_wr_d <= 16'sd0; w32_wi_d <= 16'sd0;
   w32_prr <= 34'sd0; w32_pii <= 34'sd0; w32_pri <= 34'sd0; w32_pir <= 34'sd0;
   gain_pr <= 34'sd0; gain_pi <= 34'sd0;
   for (int k = 0; k < 4; k++) zc_p[k] <= 37'sd0;
   sf_pr1 <= 36'sd0; sf_pi1 <= 36'sd0; sf_qr1 <= 36'sd0; sf_qi1 <= 36'sd0;
   sf_ti1_lo <= 29'd0; sf_ti1_hi <= 29'd0; sf_tr1_lo <= 29'd0; sf_tr1_hi <= 29'd0;
  end
 end

 // ==========================================================================
 // 4. Main Backend Controller FSM
 // ==========================================================================
 typedef enum logic [2:0] {
  B_IDLE   = 3'd0,
  B_WAIT_X = 3'd1,
  B_YFFT   = 3'd2,
  B_ZFFT   = 3'd3,
  B_FILT   = 3'd4,
  B_YIFFT  = 3'd5,
  B_XIFFT  = 3'd6
 } bstate_t;
 bstate_t bstate;

 logic        cur_odd, cur_m2d;
 logic [10:0] cur_tsq;

 // --- Y-FFT loader & unloaders (B_YFFT) ---
 logic [2:0]  yl_xi, yl_z, yl_m; // outer xi=0..4, inner z=0..7 (or z=z_out in 2D), sub m=0..7
 logic        yl_active, yl_done_iss, yl_2d_gap;
 logic        yl_s1_v, yl_s2_v, yl_s3_v;
 logic [2:0]  yl_s1_xi, yl_s1_z, yl_s1_m, yl_s2_xi, yl_s2_z, yl_s2_m, yl_s3_xi, yl_s3_z, yl_s3_m;
 logic        yl_s3_launch;
 logic [5:0]  yfft_issued_cnt, yfft_done_cnt;

 // Tiny FIFO tagging each launched Y-FFT with {xi[2:0], z[2:0]} (max 2 in flight in u_yfft!)
 logic [5:0]  ytag_q0, ytag_q1;
 logic [1:0]  ytag_cnt;

 // Alternating unload buffers: ubuf0 handles odd-parity z (z[0]==0 in 3D, needs W32!), ubuf1 handles even-parity z (z[0]==1, no W32!)
 // In 2D mode, ubuf1 handles all 5 FFTs straight into f_mem0 (no W32!).
 logic               u0_act, u1_act;
 logic [2:0]         u0_xi, u0_z, u1_xi, u1_z;
 logic [3:0]         u0_k, u1_k;
 logic signed [17:0] u0_r [0:15], u0_i [0:15];
 logic signed [17:0] u1_r [0:15], u1_i [0:15];
 // W32 4-cycle pipeline for u0 (u0_act -> u0_m_v -> u0_m2_v -> u0_w_v -> u0_c_v -> F_mem, hard DSP INPUT_REG + FF->M20K!)
 logic               u0_m_v, u0_m2_v, u0_w_v, u0_c_v;
 logic [2:0]         u0_m_xi, u0_m_z, u0_m2_xi, u0_m2_z, u0_w_xi, u0_w_z, u0_c_xi, u0_c_z;
 logic [3:0]         u0_m_k, u0_m2_k, u0_w_k, u0_c_k;
 logic signed [17:0] u0_cr, u0_ci;
 // 1-cycle registered M20K write stage for u1 (breaks 16:1 mux -> M20K critical path!)
 logic               u1_c_v;
 logic [2:0]         u1_c_xi, u1_c_z;
 logic [3:0]         u1_c_k;
 logic signed [17:0] u1_cr, u1_ci;

 // --- Z-FFT 5-stage pipeline (B_ZFFT: 81 cycles!) ---
 logic [6:0]         zf_cnt;     // 0..79 ({xi, y} via flat counter)
 logic [2:0]         zf_xi;
 logic [3:0]         zf_y;
 logic               zf_iss, zf_s0_v, zf_s1_v, zf_s2_v, zf_s3_v, zf_s4_v, zf_s5_v;
 logic [6:0]         zf_s0_a, zf_s1_a, zf_s2_a, zf_s3_a, zf_s4_a, zf_s5_a;
 logic signed [17:0] z1_r [0:7], z1_i [0:7]; // after Stage 0
 logic signed [17:0] z2_r [0:7], z2_i [0:7]; // after Stage 1
 logic signed [17:0] z3_r [0:7], z3_i [0:7]; // held through DSP mult stage
 logic signed [17:0] z4_r [0:7], z4_i [0:7]; // held 1 more cycle for mp capture
 logic signed [17:0] z5_t1r, z5_t1i, z5_t3r, z5_t3i;
 logic signed [17:0] z5_r1, z5_i1, z5_r3, z5_i3;
 logic [35:0]        z5_wd0, z5_wd2, z5_wd4, z5_wd6;

 // --- Fused 41-Pair Symmetry Filter + Z-Eval + W32_conj + INV_WZ3 (B_FILT) ---
 logic [5:0]         fl_p;       // pair index 0..40
 logic [2:0]         fl_sub;     // 0..3 in 3D (4 clks/pair), 0..1 in 2D (2 clks/pair)
 logic               fl_iss;
 logic               fl_rd_v;
 logic               fl_rd_side; // 0=A(y,xi), 1=B(yr,xri)
 logic [5:0]         fl_rd_p;
 // Latched pair arrays (fl_a_nxt double-buffers A while previous pair finishes ph=2,3!)
 logic signed [17:0] fl_a_nxt_r [0:7], fl_a_nxt_i [0:7];
 logic signed [17:0] fl_a_r [0:7], fl_a_i [0:7];
 logic signed [17:0] fl_b_r [0:7], fl_b_i [0:7];
 logic               fl_pair_v;
 logic [5:0]         fl_pair_idx;
 logic [1:0]         fl_lane_ph; // 0..3 -> z_base = 0, 2, 4, 6

 // Symmetry filter 6-stage pipeline (every stage <= 2.2 ns @ 240 MHz!):
 //   fl_pair_v (load sq) -> sf1_v (sq DSP) -> sf2_v (sum -> load 18x11) -> sf3_v (18x11 DSP)
 //   -> sf4_v (29b combine -> sf5_ti/tr) -> sf5_v (47b cmp + gate -> sf6_a/b) -> sf6_v (4-way Z-Eval accum!)
 logic               sf1_v, sf2_v, sf3_v, sf4_v, sf5_v, sf6_v;
 logic [5:0]         sf1_p, sf2_p, sf3_p, sf4_p, sf5_p;
 logic [1:0]         sf1_ph, sf2_ph, sf3_ph, sf4_ph, sf5_ph, sf6_ph;
 logic               sf1_self, sf2_self, sf3_self, sf4_self, sf5_self, sf6_self;
 logic [2:0]         sf1_z0, sf1_z1, sf1_zr0, sf1_zr1;
 logic [2:0]         sf2_z0, sf2_z1, sf2_zr0, sf2_zr1;
 logic [2:0]         sf3_z0, sf3_z1, sf3_zr0, sf3_zr1;
 logic [2:0]         sf4_z0, sf4_z1, sf4_zr0, sf4_zr1;
 logic [2:0]         sf5_z0, sf5_z1, sf5_zr0, sf5_zr1;
 logic [2:0]         sf6_z0, sf6_z1, sf6_zr0, sf6_zr1;
 logic               sf1_car0, sf1_car1, sf2_car0, sf2_car1, sf3_car0, sf3_car1, sf4_car0, sf4_car1, sf5_car0, sf5_car1;
 logic [35:0]        sf4_mi0, sf4_mr0, sf4_mi1, sf4_mr1;
 logic [35:0]        sf5_mi0, sf5_mr0, sf5_mi1, sf5_mr1;
 logic [46:0]        sf5_ti0, sf5_tr0, sf5_ti1, sf5_tr1;
 logic signed [17:0] sf1_ar0_h, sf1_ai0_h, sf1_br0_h, sf1_bi0_h, sf1_ar1_h, sf1_ai1_h, sf1_br1_h, sf1_bi1_h;
 logic signed [17:0] sf2_ar0_h, sf2_ai0_h, sf2_br0_h, sf2_bi0_h, sf2_ar1_h, sf2_ai1_h, sf2_br1_h, sf2_bi1_h;
 logic signed [17:0] sf3_ar0_h, sf3_ai0_h, sf3_br0_h, sf3_bi0_h, sf3_ar1_h, sf3_ai1_h, sf3_br1_h, sf3_bi1_h;
 logic signed [17:0] sf4_ar0_h, sf4_ai0_h, sf4_br0_h, sf4_bi0_h, sf4_ar1_h, sf4_ai1_h, sf4_br1_h, sf4_bi1_h;
 logic signed [17:0] sf5_ar0_h, sf5_ai0_h, sf5_br0_h, sf5_bi0_h, sf5_ar1_h, sf5_ai1_h, sf5_br1_h, sf5_bi1_h;
 logic [6:0]         sf6_aa, sf6_ba;
 logic signed [17:0] sf6_a0r, sf6_a0i, sf6_b0r, sf6_b0i, sf6_a1r, sf6_a1i, sf6_b1r, sf6_b1i;

 // Streaming 4-phase Z-Eval accumulators (replaces fa/fb/ze0 1,152-FF arrays + 8-input adder trees, 0-LSB exact!)
 logic signed [20:0] acc_a_s0, acc_a_s1, acc_b_s0, acc_b_s1;
 logic signed [20:0] acc_ca_r, acc_ca_i, acc_cb_r, acc_cb_i;
 logic               ze0_v, ze1_v, ze2_v, ze3_v;
 logic               ze0_self, ze1_self, ze2_self, ze3_self;
 logic [6:0]         ze0_aa, ze0_ba, ze1_aa, ze1_ba, ze2_aa, ze2_ba, ze3_aa, ze3_ba; // {xi, y}
 logic signed [20:0] ze1_a_s0, ze1_a_s1, ze1_b_s0, ze1_b_s1;
 logic signed [20:0] ze2_a_s0, ze2_a_s1, ze2_b_s0, ze2_b_s1;
 logic signed [20:0] ze3_a_s0, ze3_a_s1, ze3_b_s0, ze3_b_s1;
 logic signed [20:0] ze3_ca_r, ze3_ca_i, ze3_cb_r, ze3_cb_i;
 logic signed [17:0] ze_out_ar, ze_out_ai, ze_out_br, ze_out_bi;
 logic               ze_out_v, ze_out_self;
 logic [6:0]         ze_out_aa, ze_out_ba;
 // Serialize the 2 outputs (A then B) through W32_conj -> INV_WZ3 -> pg3 -> Yout_mem (strictly FF->M20K!)
 logic               post_b_pend;
 logic [6:0]         post_b_addr;
 logic signed [17:0] post_br, post_bi;
 logic               pw1_v, pw2_v, pw3_v, pg1_v, pg2_v, pg3_v;
 logic [6:0]         pw1_a, pw2_a, pw3_a, pg1_a, pg2_a, pg3_a;
 logic signed [17:0] pw1_r, pw1_i, pw2_r, pw2_i, pw3_r, pw3_i, pg1_r, pg1_i, pg2_r, pg2_i, pg3_r, pg3_i;
 logic [6:0]         fl_written_cnt; // counts entries written to Yout_mem (80 total!)

 // --- Inverse Y-IFFT & X-IFFT (B_YIFFT, B_XIFFT) ---
 // Reuses u1_r/u1_i/u1_act/u1_xi/u1_k for Y-IFFT unloading (-576 FFs, -500 ALUTs; B_YFFT & B_YIFFT never overlap!)
 logic [2:0]         yi_xi, yi_done_cnt;
 logic [3:0]         yi_k;
 logic               yi_rd_act, yi_rd_v, yi_s1_v, yi_launch;
 logic [3:0]         yi_rd_k, yi_s1_k;
 logic [2:0]         yi_rd_xi;
 logic [2:0]         yitag_q0, yitag_q1;
 logic [1:0]         yitag_cnt;

 logic [4:0]         xi_cnt; // 0..15 + drain
 logic               xi_rd_v, xi_pace;
 logic [3:0]         xi_rd_y;
 logic [4:0]         xi_out_cnt;

 // ---- Status outputs ----
 assign ready     = (bstate == B_IDLE) && !reset;
 // X_buf is completely free once B_YFFT finishes reading it (during B_ZFFT, B_FILT, B_YIFFT —
 // wait: keep preload strictly before B_XIFFT so u_xfft's DFT DSPs never collide with inv_valid!
 // Wait: B_ZFFT(88) + B_FILT(190) + B_YIFFT(90) = 368 clks > 264 clks of X-FFT, so launching preload
 // at B_ZFFT entry finishes 100 clks BEFORE B_XIFFT!)
 assign xbuf_free = (bstate == B_ZFFT) && !xf_busy && !xf_ready_flag && !reset;

 // ---- Input RAM read address (driven by X-FFT front-end) ----
 assign in_rd_en   = xf_busy;
 assign in_rd_z    = xf_mode_2d ? (xf_odd ? 3'd4 : 3'd3) : xf_rd_cnt[7:5];
 assign in_rd_y    = xf_rd_cnt[4:1];
 assign in_rd_half = xf_rd_cnt[0];

 // ---- F_mem port muxing across mutually exclusive backend states ----
 always_comb begin
  fm_we = 8'd0;
  for (int z = 0; z < 8; z++) begin
   fm_wa[z] = 7'd0;
   fm_wd[z] = 36'd0;
  end
  fm_re = 1'b0;
  fm_ra = 7'd0;

  if (bstate == B_YFFT) begin
   if (u0_c_v) begin
    fm_we[u0_c_z] = 1'b1;
    fm_wa[u0_c_z] = {u0_c_xi, u0_c_k};
    fm_wd[u0_c_z] = {u0_cr, u0_ci};
   end
   if (u1_c_v) begin
    logic [2:0] tz;
    tz = cur_m2d ? 3'd0 : u1_c_z;
    fm_we[tz] = 1'b1;
    fm_wa[tz] = {u1_c_xi, u1_c_k};
    fm_wd[tz] = {u1_cr, u1_ci};
   end
  end else if (bstate == B_ZFFT) begin
   fm_re = zf_iss;
   fm_ra = {zf_xi, zf_y};
   if (zf_s5_v) begin
    fm_we = 8'hFF;
    for (int z = 0; z < 8; z++) fm_wa[z] = zf_s5_a;
    fm_wd[0] = z5_wd0;
    fm_wd[4] = z5_wd4;
    fm_wd[1] = {sat18_21((21'(z5_r1) + 21'(z5_t1r) + 21'sd1) >>> 1), sat18_21((21'(z5_i1) + 21'(z5_t1i) + 21'sd1) >>> 1)};
    fm_wd[5] = {sat18_21((21'(z5_r1) - 21'(z5_t1r) + 21'sd1) >>> 1), sat18_21((21'(z5_i1) - 21'(z5_t1i) + 21'sd1) >>> 1)};
    fm_wd[2] = z5_wd2;
    fm_wd[6] = z5_wd6;
    fm_wd[3] = {sat18_21((21'(z5_r3) + 21'(z5_t3r) + 21'sd1) >>> 1), sat18_21((21'(z5_i3) + 21'(z5_t3i) + 21'sd1) >>> 1)};
    fm_wd[7] = {sat18_21((21'(z5_r3) - 21'(z5_t3r) + 21'sd1) >>> 1), sat18_21((21'(z5_i3) - 21'(z5_t3i) + 21'sd1) >>> 1)};
   end
  end else if (bstate == B_FILT) begin
   if (fl_iss && (fl_sub == 3'd0 || fl_sub == 3'd1)) begin
    logic [6:0] yx;
    logic [2:0] xi, xri;
    logic [3:0] y, yr;
    yx  = pair_yx(fl_p);
    xi  = yx[6:4];
    y   = yx[3:0];
    xri = 3'd4 - xi;
    yr  = (y > 4'd8) ? (4'd8 - y) : (4'd8 - y); // Note: (24 - y) & 15 == (8 - y) & 15!
    fm_re = 1'b1;
    fm_ra = (fl_sub == 3'd0) ? {xi, y} : {xri, yr};
   end
  end
 end

 // ---- Yout_mem & Xinv_buf port wiring ----
 always_comb begin
  yo_we = 1'b0; yo_wa = 7'd0; yo_wd = 36'd0;
  yo_re = 1'b0; yo_ra = 7'd0;
  if (bstate == B_FILT && pg3_v) begin
   yo_we = 1'b1;
   yo_wa = pg3_a;
   yo_wd = {pg3_r, pg3_i};
  end else if (bstate == B_YIFFT && yi_rd_act) begin
   yo_re = 1'b1;
   yo_ra = {yi_xi, yi_k};
  end
 end

 always_comb begin
  xinv_we = 5'd0; xinv_wa = 4'd0; xinv_wd = 36'd0;
  if (bstate == B_YIFFT && u1_c_v) begin
   xinv_we[u1_c_xi] = 1'b1;
   xinv_wa          = u1_c_k;
   xinv_wd          = {u1_cr, u1_ci};
  end
 end
 assign xinv_ra = xi_cnt[3:0];

 // Feed X-IFFT from Xinv_buf (1-cycle MLAB read latency!)
 assign xfft_inv_v = xi_rd_v;
 assign xfft_inv_y = xi_rd_y;
 always_comb begin
  for (int b = 0; b < 5; b++) begin
   xfft_inv_r[b] = $signed(xinv_q[b][35:18]);
   xfft_inv_i[b] = $signed(xinv_q[b][17:0]);
  end
 end

 // ---- X_buf read enable during B_YFFT ----
 assign xb_re  = (bstate == B_YFFT) && yl_active && !(cur_m2d && yl_2d_gap);
 assign xb_rz  = cur_m2d ? (cur_odd ? 3'd4 : 3'd3) : yl_z;
 assign xb_rm  = yl_m;
 assign xb_rxi = yl_xi;

 // ---- Shared Y-FFT launch mux (B_YFFT forward vs B_YIFFT inverse) ----
 assign yfft_in_v   = (bstate == B_YFFT && yl_s3_launch) || (bstate == B_YIFFT && yi_launch);
 assign yfft_in_inv = (bstate == B_YIFFT);

 // ==========================================================================
 // 5. Sequential Control & Datapaths
 // ==========================================================================
 always_ff @(posedge clk) begin
  if (reset) begin
   xf_busy <= 1'b0; xf_ready_flag <= 1'b0; xf_mode_2d <= ONLY_2D; xf_odd <= 1'b0;
   xf_rd_cnt <= 8'd0; xf_rd_v <= 1'b0; xf_rd_tag_d <= 8'd0;
   xw_e_st <= 2'd0; xw_o_st <= 2'd0; xf_written_cnt <= 8'd0;

   bstate <= B_IDLE; done <= 1'b0;
   cur_odd <= 1'b0; cur_m2d <= ONLY_2D; cur_tsq <= 11'd164;

   yl_active <= 1'b0; yl_done_iss <= 1'b0; yl_2d_gap <= 1'b0; yl_xi <= 3'd0; yl_z <= 3'd0; yl_m <= 3'd0;
   yl_s1_v <= 1'b0; yl_s2_v <= 1'b0; yl_s3_v <= 1'b0; yl_s3_launch <= 1'b0;
   yfft_issued_cnt <= 6'd0; yfft_done_cnt <= 6'd0; ytag_cnt <= 2'd0;
   u0_act <= 1'b0; u1_act <= 1'b0; u0_m_v <= 1'b0; u0_m2_v <= 1'b0; u0_w_v <= 1'b0; u0_c_v <= 1'b0; u1_c_v <= 1'b0;

   zf_iss <= 1'b0; zf_xi <= 3'd0; zf_y <= 4'd0; zf_cnt <= 7'd0;
   zf_s0_v <= 1'b0; zf_s1_v <= 1'b0; zf_s2_v <= 1'b0; zf_s3_v <= 1'b0; zf_s4_v <= 1'b0; zf_s5_v <= 1'b0;

   fl_iss <= 1'b0; fl_p <= 6'd0; fl_sub <= 3'd0; fl_rd_v <= 1'b0; fl_pair_v <= 1'b0;
   sf1_v <= 1'b0; sf2_v <= 1'b0; sf3_v <= 1'b0; sf4_v <= 1'b0; sf5_v <= 1'b0; sf6_v <= 1'b0;
   ze0_v <= 1'b0; ze1_v <= 1'b0; ze2_v <= 1'b0; ze3_v <= 1'b0; ze_out_v <= 1'b0;
   post_b_pend <= 1'b0; pw1_v <= 1'b0; pw2_v <= 1'b0; pw3_v <= 1'b0; pg1_v <= 1'b0; pg2_v <= 1'b0; pg3_v <= 1'b0;
   fl_written_cnt <= 7'd0;

   yi_rd_act <= 1'b0; yi_rd_v <= 1'b0; yi_s1_v <= 1'b0; yi_launch <= 1'b0;
   yi_xi <= 3'd0; yi_k <= 4'd0; yi_done_cnt <= 3'd0; yitag_cnt <= 2'd0;
   xi_cnt <= 5'd0; xi_rd_v <= 1'b0; xi_pace <= 1'b0; xi_out_cnt <= 5'd0;
  end else begin
   done <= 1'b0;

   // ------------------------------------------------------------------------
   // 5A. Independent X-FFT Front-End (runs on start OR overlapped preload_start!)
   // ------------------------------------------------------------------------
   xf_rd_v     <= xf_busy;
   xf_rd_tag_d <= xf_mode_2d ? {xf_odd ? 3'd4 : 3'd3, xf_rd_cnt[4:0]} : xf_rd_cnt;
   if (xf_busy) begin
    if (xf_rd_cnt == (xf_mode_2d ? 8'd31 : 8'd255)) begin
     xf_busy <= 1'b0;
    end else begin
     xf_rd_cnt <= xf_rd_cnt + 8'd1;
    end
   end else if (preload_start && xbuf_free) begin
    xf_busy        <= 1'b1;
    xf_ready_flag  <= 1'b0;
    xf_mode_2d     <= ONLY_2D ? 1'b1 : preload_mode_2d;
    xf_odd         <= preload_odd;
    xf_rd_cnt      <= 8'd0;
    xf_written_cnt <= 8'd0;
   end

   // X_buf even/odd 3-cycle writers
   if (xw_e_st != 2'd0) begin
    if (xw_e_st == 2'd3) begin
     xw_e_st <= 2'd0;
     xf_written_cnt <= xf_written_cnt + 8'd1;
    end else xw_e_st <= xw_e_st + 2'd1;
   end
   if (xw_o_st != 2'd0) begin
    if (xw_o_st == 2'd3) begin
     xw_o_st <= 2'd0;
     xf_written_cnt <= xf_written_cnt + 8'd1;
    end else xw_o_st <= xw_o_st + 2'd1;
   end
   // Note: xw_e_st and xw_o_st finish 2 cycles apart -> never both == 3 on same cycle!
   if (xfft_fwd_out_v) begin
    if (!xfft_fwd_out_tag[0]) begin
     xw_e_st <= 2'd1;
     xw_e_zy <= xfft_fwd_out_tag[6:1];
     for (int b = 0; b < 5; b++) begin xw_e_r[b] <= xfft_fwd_r[b]; xw_e_i[b] <= xfft_fwd_i[b]; end
    end else begin
     xw_o_st <= 2'd1;
     xw_o_zy <= xfft_fwd_out_tag[6:1];
     for (int b = 0; b < 5; b++) begin xw_o_r[b] <= xfft_fwd_r[b]; xw_o_i[b] <= xfft_fwd_i[b]; end
    end
   end
   if (!xf_ready_flag && (xf_written_cnt == (xf_mode_2d ? 8'd16 : 8'd128))) begin
    xf_ready_flag <= 1'b1;
   end

   // ------------------------------------------------------------------------
   // 5B. Backend FSM
   // ------------------------------------------------------------------------
   case (bstate)
    B_IDLE: begin
     if (start) begin
      cur_odd <= out_odd;
      cur_m2d <= ONLY_2D ? 1'b1 : mode_2d;
      cur_tsq <= t_sq_q10;
      sf_tsq_r <= t_sq_q10;
      if (xf_ready_flag && (xf_mode_2d == (ONLY_2D ? 1'b1 : mode_2d)) && (!(ONLY_2D ? 1'b1 : mode_2d) || (xf_odd == out_odd))) begin
       // Preloaded X_buf is ALREADY ready -> jump straight to B_YFFT!
       xf_ready_flag   <= 1'b0;
       xf_written_cnt  <= 8'd0;
       bstate          <= B_YFFT;
       yl_active       <= 1'b1; yl_done_iss <= 1'b0; yl_2d_gap <= 1'b0;
       yl_xi           <= 3'd0; yl_z <= 3'd0; yl_m <= 3'd0;
       yl_s1_v         <= 1'b0; yl_s2_v <= 1'b0; yl_s3_v <= 1'b0; yl_s3_launch <= 1'b0;
       yfft_issued_cnt <= 6'd0; yfft_done_cnt <= 6'd0; ytag_cnt <= 2'd0;
       u0_act          <= 1'b0; u1_act <= 1'b0; u0_m_v <= 1'b0; u0_m2_v <= 1'b0; u0_w_v <= 1'b0; u0_c_v <= 1'b0; u1_c_v <= 1'b0;
      end else begin
       // Start X-FFT first (or wait for running preload to finish)
       if (!xf_busy) begin
        xf_busy        <= 1'b1;
        xf_ready_flag  <= 1'b0;
        xf_mode_2d     <= ONLY_2D ? 1'b1 : mode_2d;
        xf_odd         <= out_odd;
        xf_rd_cnt      <= 8'd0;
        xf_written_cnt <= 8'd0;
       end
       bstate <= B_WAIT_X;
      end
     end
    end

    B_WAIT_X: begin
     if (xf_ready_flag) begin
      xf_ready_flag   <= 1'b0;
      xf_written_cnt  <= 8'd0;
      bstate          <= B_YFFT;
      yl_active       <= 1'b1; yl_done_iss <= 1'b0; yl_2d_gap <= 1'b0;
      yl_xi           <= 3'd0; yl_z <= 3'd0; yl_m <= 3'd0;
      yl_s1_v         <= 1'b0; yl_s2_v <= 1'b0; yl_s3_v <= 1'b0; yl_s3_launch <= 1'b0;
      yfft_issued_cnt <= 6'd0; yfft_done_cnt <= 6'd0; ytag_cnt <= 2'd0;
      u0_act          <= 1'b0; u1_act <= 1'b0; u0_m_v <= 1'b0; u0_m2_v <= 1'b0; u0_w_v <= 1'b0; u0_c_v <= 1'b0; u1_c_v <= 1'b0;
     end
    end

    // ---- Step 2: Forward 16-pt Y-FFT (40 FFTs in 3D, 5 in 2D; 8 clks/FFT!) ----
    B_YFFT: begin
     // Loader: reads 2 y's/clk from X_buf -> 8 clks per (xi, z) in 3D, 16 clks per xi in 2D (so u1 finishes f_mem0!)
     if (yl_active) begin
      if (yl_m == 3'd7) begin
       yl_m <= 3'd0;
       if (cur_m2d) begin
        if (!yl_2d_gap) begin
         if (yl_xi == 3'd4) begin yl_active <= 1'b0; yl_done_iss <= 1'b1; end
         else               yl_2d_gap <= 1'b1;
        end else begin
         yl_2d_gap <= 1'b0;
         yl_xi     <= yl_xi + 3'd1;
        end
       end else begin
        if (yl_z == 3'd7) begin
         yl_z <= 3'd0;
         if (yl_xi == 3'd4) begin yl_active <= 1'b0; yl_done_iss <= 1'b1; end
         else yl_xi <= yl_xi + 3'd1;
        end else yl_z <= yl_z + 3'd1;
       end
      end else yl_m <= yl_m + 3'd1;
     end

     // Stage yl_s1 (X_buf RAM output ready -> feed WZY DSP inputs!)
     yl_s1_v  <= yl_active && !(cur_m2d && yl_2d_gap);
     yl_s1_xi <= yl_xi;
     yl_s1_z  <= cur_m2d ? (cur_odd ? 3'd4 : 3'd3) : yl_z;
     yl_s1_m  <= yl_m;

     yl_s2_v  <= yl_s1_v;
     yl_s2_xi <= yl_s1_xi;
     yl_s2_z  <= yl_s1_z;
     yl_s2_m  <= yl_s1_m;
     if (yl_s1_v) begin
      logic [35:0] ve, vo;
      ve = (yl_s1_xi < 3'd3) ? xe0_q : xe1_q;
      vo = (yl_s1_xi < 3'd3) ? xo0_q : xo1_q;
      wz_er <= $signed(ve[35:18]); wz_ei <= $signed(ve[17:0]);
      wz_or <= $signed(vo[35:18]); wz_oi <= $signed(vo[17:0]);
      wz_ce <= wzy_lut(yl_s1_z, {yl_s1_m, 1'b0}, cur_m2d);
      wz_co <= wzy_lut(yl_s1_z, {yl_s1_m, 1'b1}, cur_m2d);
     end

     // Stage yl_s3 (1 clk after DSP input load -> wz_per/pei/por/poi ready -> fill yfft_in_r/i; launch on m==7!)
     yl_s3_v      <= yl_s2_v;
     yl_s3_xi     <= yl_s2_xi;
     yl_s3_z      <= yl_s2_z;
     yl_s3_m      <= yl_s2_m;
     yl_s3_launch <= 1'b0;
     if (yl_s3_v) begin
      yfft_in_r[{yl_s3_m, 1'b0}] <= sat18_36((36'(wz_per) + 36'sd8192) >>> 14);
      yfft_in_i[{yl_s3_m, 1'b0}] <= sat18_36((36'(wz_pei) + 36'sd8192) >>> 14);
      yfft_in_r[{yl_s3_m, 1'b1}] <= sat18_36((36'(wz_por) + 36'sd8192) >>> 14);
      yfft_in_i[{yl_s3_m, 1'b1}] <= sat18_36((36'(wz_poi) + 36'sd8192) >>> 14);
      if (yl_s3_m == 3'd7) begin
       yl_s3_launch    <= 1'b1;
       yfft_issued_cnt <= yfft_issued_cnt + 6'd1;
       if (ytag_cnt == 2'd0 || (ytag_cnt == 2'd1 && yfft_out_v)) begin
        ytag_q0 <= {yl_s3_xi, yl_s3_z};
       end else begin
        ytag_q1 <= {yl_s3_xi, yl_s3_z};
       end
       ytag_cnt <= ytag_cnt + (yfft_out_v ? 2'd0 : 2'd1);
      end else if (yfft_out_v) begin
       ytag_q0  <= ytag_q1;
       ytag_cnt <= ytag_cnt - 2'd1;
      end
     end else if (yfft_out_v) begin
      ytag_q0  <= ytag_q1;
      ytag_cnt <= ytag_cnt - 2'd1;
     end

     // u0 unloader through W32 DSP (hard INPUT_REG + OUTPUT_REG) + registered M20K write stage u0_c_v!
     u0_m_v  <= u0_act;  u0_m_xi  <= u0_xi;   u0_m_z  <= u0_z;   u0_m_k  <= u0_k;
     u0_m2_v <= u0_m_v;  u0_m2_xi <= u0_m_xi; u0_m2_z <= u0_m_z; u0_m2_k <= u0_m_k;
     u0_w_v  <= u0_m2_v; u0_w_xi  <= u0_m2_xi; u0_w_z <= u0_m2_z; u0_w_k <= u0_m2_k;
     u0_c_v  <= u0_w_v;  u0_c_xi  <= u0_w_xi; u0_c_z  <= u0_w_z; u0_c_k  <= u0_w_k;
     if (u0_w_v) begin
      u0_cr <= sat18_36((36'(w32_prr) - 36'(w32_pii) + 36'sd8192) >>> 14);
      u0_ci <= sat18_36((36'(w32_pri) + 36'(w32_pir) + 36'sd8192) >>> 14);
     end
     if (u0_act) begin
      w32_ar <= u0_r[u0_k]; w32_ai <= u0_i[u0_k];
      w32_wr <= w32_r(u0_k); w32_wi <= w32_i(u0_k, 1'b0);
      if (u0_k == 4'd15) u0_act <= 1'b0;
      else               u0_k   <= u0_k + 4'd1;
     end

     // u1 direct unloader (16 clks) + 1-cycle registered M20K write stage u1_c_v!
     u1_c_v <= u1_act; u1_c_xi <= u1_xi; u1_c_z <= u1_z; u1_c_k <= u1_k;
     if (u1_act) begin
      u1_cr <= u1_r[u1_k];
      u1_ci <= u1_i[u1_k];
      if (u1_k == 4'd15) u1_act <= 1'b0;
      else               u1_k   <= u1_k + 4'd1;
     end

     // Unload completed Y-FFT into u0 (odd-parity z in 3D -> W32!) or u1 (even-parity z or 2D -> direct!)
     if (yfft_out_v) begin
      logic [2:0] oxi, oz;
      oxi = ytag_q0[5:3];
      oz  = ytag_q0[2:0];
      yfft_done_cnt <= yfft_done_cnt + 6'd1;
      if (!cur_m2d && !oz[0]) begin
       u0_act <= 1'b1; u0_xi <= oxi; u0_z <= oz; u0_k <= 4'd0;
       for (int k = 0; k < 16; k++) begin u0_r[k] <= yfft_out_r[k]; u0_i[k] <= yfft_out_i[k]; end
      end else begin
       u1_act <= 1'b1; u1_xi <= oxi; u1_z <= oz; u1_k <= 4'd0;
       for (int k = 0; k < 16; k++) begin u1_r[k] <= yfft_out_r[k]; u1_i[k] <= yfft_out_i[k]; end
      end
     end

     // Done when all FFTs finished and both unloaders drained!
     if (yfft_done_cnt == (cur_m2d ? 6'd5 : 6'd40) && !u0_act && !u0_m_v && !u0_m2_v && !u0_w_v && !u0_c_v && !u1_act && !u1_c_v) begin
      if (cur_m2d) begin
       bstate <= B_FILT;
       fl_iss <= 1'b1; fl_p <= 6'd0; fl_sub <= 3'd0; fl_rd_v <= 1'b0; fl_pair_v <= 1'b0;
       sf1_v <= 1'b0; sf2_v <= 1'b0; sf3_v <= 1'b0; sf4_v <= 1'b0; sf5_v <= 1'b0; sf6_v <= 1'b0;
       ze0_v <= 1'b0; ze1_v <= 1'b0; ze2_v <= 1'b0; ze3_v <= 1'b0; ze_out_v <= 1'b0;
       post_b_pend <= 1'b0; pw1_v <= 1'b0; pw2_v <= 1'b0; pw3_v <= 1'b0; pg1_v <= 1'b0; pg2_v <= 1'b0; pg3_v <= 1'b0;
       fl_written_cnt <= 7'd0;
      end else begin
       bstate <= B_ZFFT;
       zf_iss <= 1'b1; zf_xi <= 3'd0; zf_y <= 4'd0; zf_cnt <= 7'd0;
       zf_s0_v <= 1'b0; zf_s1_v <= 1'b0; zf_s2_v <= 1'b0; zf_s3_v <= 1'b0; zf_s4_v <= 1'b0; zf_s5_v <= 1'b0;
      end
     end
    end

    // ---- Step 3: Forward 8-pt Z-FFT (80 cycles @ 1/clk!) ----
    B_ZFFT: begin
     if (zf_iss) begin
      if (zf_y == 4'd15) begin
       zf_y <= 4'd0;
       if (zf_xi == 3'd4) zf_iss <= 1'b0;
       else               zf_xi  <= zf_xi + 3'd1;
      end else zf_y <= zf_y + 4'd1;
     end
     zf_s0_v <= zf_iss; zf_s0_a <= {zf_xi, zf_y};

     // Stage 0: DIT bit-reversal [0,4,2,6,1,5,3,7] + m=2 butterflies (>>1)
     zf_s1_v <= zf_s0_v; zf_s1_a <= zf_s0_a;
     if (zf_s0_v) begin
      logic signed [17:0] r0,i0, r1,i1, r2,i2, r3,i3, r4,i4, r5,i5, r6,i6, r7,i7;
      r0=$signed(fm_q[0][35:18]); i0=$signed(fm_q[0][17:0]);
      r1=$signed(fm_q[4][35:18]); i1=$signed(fm_q[4][17:0]);
      r2=$signed(fm_q[2][35:18]); i2=$signed(fm_q[2][17:0]);
      r3=$signed(fm_q[6][35:18]); i3=$signed(fm_q[6][17:0]);
      r4=$signed(fm_q[1][35:18]); i4=$signed(fm_q[1][17:0]);
      r5=$signed(fm_q[5][35:18]); i5=$signed(fm_q[5][17:0]);
      r6=$signed(fm_q[3][35:18]); i6=$signed(fm_q[3][17:0]);
      r7=$signed(fm_q[7][35:18]); i7=$signed(fm_q[7][17:0]);
      z1_r[0] <= sat18_21((21'(r0)+21'(r1)+21'sd1)>>>1); z1_i[0] <= sat18_21((21'(i0)+21'(i1)+21'sd1)>>>1);
      z1_r[1] <= sat18_21((21'(r0)-21'(r1)+21'sd1)>>>1); z1_i[1] <= sat18_21((21'(i0)-21'(i1)+21'sd1)>>>1);
      z1_r[2] <= sat18_21((21'(r2)+21'(r3)+21'sd1)>>>1); z1_i[2] <= sat18_21((21'(i2)+21'(i3)+21'sd1)>>>1);
      z1_r[3] <= sat18_21((21'(r2)-21'(r3)+21'sd1)>>>1); z1_i[3] <= sat18_21((21'(i2)-21'(i3)+21'sd1)>>>1);
      z1_r[4] <= sat18_21((21'(r4)+21'(r5)+21'sd1)>>>1); z1_i[4] <= sat18_21((21'(i4)+21'(i5)+21'sd1)>>>1);
      z1_r[5] <= sat18_21((21'(r4)-21'(r5)+21'sd1)>>>1); z1_i[5] <= sat18_21((21'(i4)-21'(i5)+21'sd1)>>>1);
      z1_r[6] <= sat18_21((21'(r6)+21'(r7)+21'sd1)>>>1); z1_i[6] <= sat18_21((21'(i6)+21'(i7)+21'sd1)>>>1);
      z1_r[7] <= sat18_21((21'(r6)-21'(r7)+21'sd1)>>>1); z1_i[7] <= sat18_21((21'(i6)-21'(i7)+21'sd1)>>>1);
     end

     // Stage 1: m=4 butterflies (W=1,-j, no shift)
     zf_s2_v <= zf_s1_v; zf_s2_a <= zf_s1_a;
     if (zf_s1_v) begin
      z2_r[0] <= sat18_21(21'(z1_r[0])+21'(z1_r[2])); z2_i[0] <= sat18_21(21'(z1_i[0])+21'(z1_i[2]));
      z2_r[2] <= sat18_21(21'(z1_r[0])-21'(z1_r[2])); z2_i[2] <= sat18_21(21'(z1_i[0])-21'(z1_i[2]));
      z2_r[1] <= sat18_21(21'(z1_r[1])+21'(z1_i[3])); z2_i[1] <= sat18_21(21'(z1_i[1])-21'(z1_r[3]));
      z2_r[3] <= sat18_21(21'(z1_r[1])-21'(z1_i[3])); z2_i[3] <= sat18_21(21'(z1_i[1])+21'(z1_r[3]));
      z2_r[4] <= sat18_21(21'(z1_r[4])+21'(z1_r[6])); z2_i[4] <= sat18_21(21'(z1_i[4])+21'(z1_i[6]));
      z2_r[6] <= sat18_21(21'(z1_r[4])-21'(z1_r[6])); z2_i[6] <= sat18_21(21'(z1_i[4])-21'(z1_i[6]));
      z2_r[5] <= sat18_21(21'(z1_r[5])+21'(z1_i[7])); z2_i[5] <= sat18_21(21'(z1_i[5])-21'(z1_r[7]));
      z2_r[7] <= sat18_21(21'(z1_r[5])-21'(z1_i[7])); z2_i[7] <= sat18_21(21'(z1_i[5])+21'(z1_r[7]));
     end

     // Stage 2a: load INV_SQRT2 DSP inputs (zc_a[0..3])
     zf_s3_v <= zf_s2_v; zf_s3_a <= zf_s2_a;
     if (zf_s2_v) begin
      for (int z = 0; z < 8; z++) begin z3_r[z] <= z2_r[z]; z3_i[z] <= z2_i[z]; end
      zc_a[0] <= 21'(z2_r[5]) + 21'(z2_i[5]);
      zc_a[1] <= 21'(z2_i[5]) - 21'(z2_r[5]);
      zc_a[2] <= 21'(z2_i[7]) - 21'(z2_r[7]);
      zc_a[3] <= -21'(z2_r[7]) - 21'(z2_i[7]);
     end

     // Stage 2b: align with DSP output zc_p, then Stage 2c registers rounded t1/t3 + even-z outputs before F_mem!
     zf_s4_v <= zf_s3_v; zf_s4_a <= zf_s3_a;
     for (int z = 0; z < 8; z++) begin z4_r[z] <= z3_r[z]; z4_i[z] <= z3_i[z]; end
     zf_s5_v <= zf_s4_v; zf_s5_a <= zf_s4_a;
     if (zf_s4_v) begin
      z5_t1r <= sat18_36((36'(zc_p[0]) + 36'sd8192) >>> 14);
      z5_t1i <= sat18_36((36'(zc_p[1]) + 36'sd8192) >>> 14);
      z5_t3r <= sat18_36((36'(zc_p[2]) + 36'sd8192) >>> 14);
      z5_t3i <= sat18_36((36'(zc_p[3]) + 36'sd8192) >>> 14);
      z5_r1  <= z4_r[1]; z5_i1 <= z4_i[1];
      z5_r3  <= z4_r[3]; z5_i3 <= z4_i[3];
      z5_wd0 <= {sat18_21((21'(z4_r[0]) + 21'(z4_r[4]) + 21'sd1) >>> 1), sat18_21((21'(z4_i[0]) + 21'(z4_i[4]) + 21'sd1) >>> 1)};
      z5_wd4 <= {sat18_21((21'(z4_r[0]) - 21'(z4_r[4]) + 21'sd1) >>> 1), sat18_21((21'(z4_i[0]) - 21'(z4_i[4]) + 21'sd1) >>> 1)};
      z5_wd2 <= {sat18_21((21'(z4_r[2]) + 21'(z4_i[6]) + 21'sd1) >>> 1), sat18_21((21'(z4_i[2]) - 21'(z4_r[6]) + 21'sd1) >>> 1)};
      z5_wd6 <= {sat18_21((21'(z4_r[2]) - 21'(z4_i[6]) + 21'sd1) >>> 1), sat18_21((21'(z4_i[2]) + 21'(z4_r[6]) + 21'sd1) >>> 1)};
     end
     if (zf_s5_v) zf_cnt <= zf_cnt + 7'd1;

     if (zf_cnt == 7'd80) begin
      bstate <= B_FILT;
      fl_iss <= 1'b1; fl_p <= 6'd0; fl_sub <= 3'd0; fl_rd_v <= 1'b0; fl_pair_v <= 1'b0;
      sf1_v <= 1'b0; sf2_v <= 1'b0; sf3_v <= 1'b0; sf4_v <= 1'b0; sf5_v <= 1'b0; sf6_v <= 1'b0;
      ze0_v <= 1'b0; ze1_v <= 1'b0; ze2_v <= 1'b0; ze3_v <= 1'b0; ze_out_v <= 1'b0;
      post_b_pend <= 1'b0; pw1_v <= 1'b0; pw2_v <= 1'b0; pw3_v <= 1'b0; pg1_v <= 1'b0; pg2_v <= 1'b0; pg3_v <= 1'b0;
      fl_written_cnt <= 7'd0;
     end
    end

    // ---- Step 4: Fused 41-Pair Symmetry Filter + Z-Eval + W32_conj + INV_WZ3 ----
    B_FILT: begin
     // 4A. Pair reader (4 clks/pair in 3D, 2 clks/pair in 2D)
     fl_rd_v    <= fl_iss && (fl_sub == 3'd0 || fl_sub == 3'd1);
     fl_rd_side <= (fl_sub == 3'd1);
     fl_rd_p    <= fl_p;
     if (fl_iss) begin
      if (fl_sub == (cur_m2d ? 3'd1 : 3'd3)) begin
       fl_sub <= 3'd0;
       if (fl_p == 6'd40) fl_iss <= 1'b0;
       else               fl_p   <= fl_p + 6'd1;
      end else fl_sub <= fl_sub + 3'd1;
     end

     // Capture A into fl_a_nxt on side 0; latch BOTH A and B atomically on side 1 (exact ph=3 boundary!)
     if (fl_rd_v && !fl_rd_side) begin
      for (int z = 0; z < 8; z++) begin
       fl_a_nxt_r[z] <= $signed(fm_q[z][35:18]);
       fl_a_nxt_i[z] <= $signed(fm_q[z][17:0]);
      end
     end
     if (fl_rd_v && fl_rd_side) begin
      for (int z = 0; z < 8; z++) begin
       fl_a_r[z] <= fl_a_nxt_r[z];
       fl_a_i[z] <= fl_a_nxt_i[z];
       fl_b_r[z] <= $signed(fm_q[z][35:18]);
       fl_b_i[z] <= $signed(fm_q[z][17:0]);
      end
      fl_pair_v   <= 1'b1;
      fl_pair_idx <= fl_rd_p;
      fl_lane_ph  <= 2'd0;
     end else if (fl_pair_v) begin
      if (cur_m2d || fl_lane_ph == 2'd3) fl_pair_v <= 1'b0;
      else                               fl_lane_ph <= fl_lane_ph + 2'd1;
     end

     // 4B. 2-Lane Symmetry Filter DSP Pipeline:
     //   fl_pair_v (load squarers) -> sf1_v (sum sq -> load tmul) -> sf2_v (tmul ready) -> sf3_v (compare & accum!)
     sf1_v <= fl_pair_v;
     if (fl_pair_v) begin
      logic [6:0] yx;
      logic [2:0] xi, xri, z0, z1, zr0, zr1;
      logic [3:0] y, yr;
      logic       hi, self_yx;
      yx      = pair_yx(fl_pair_idx);
      xi      = yx[6:4]; y = yx[3:0];
      xri     = 3'd4 - xi; yr = 4'd8 - y;
      hi      = (y > 4'd8);
      self_yx = (xi == xri) && (y == yr);
      z0      = cur_m2d ? 3'd0 : {fl_lane_ph, 1'b0};
      z1      = cur_m2d ? 3'd0 : {fl_lane_ph, 1'b1};
      zr0     = cur_m2d ? 3'd0 : (hi ? (3'd6 - z0) : (3'd2 - z0));
      zr1     = cur_m2d ? 3'd0 : (hi ? (3'd6 - z1) : (3'd2 - z1));

      sf1_p    <= fl_pair_idx; sf1_ph <= fl_lane_ph;
      sf1_self <= self_yx;
      sf1_z0   <= z0; sf1_z1 <= z1; sf1_zr0 <= zr0; sf1_zr1 <= zr1;
      sf1_car0 <= cur_m2d ? self_yx : (self_yx && !hi && (z0 == zr0));
      sf1_car1 <= cur_m2d ? self_yx : (self_yx && !hi && (z1 == zr1));

      sf_ar0 <= fl_a_r[z0];  sf_ai0 <= fl_a_i[z0];  sf_br0 <= fl_b_r[zr0]; sf_bi0 <= fl_b_i[zr0];
      sf_ar1 <= fl_a_r[z1];  sf_ai1 <= fl_a_i[z1];  sf_br1 <= fl_b_r[zr1]; sf_bi1 <= fl_b_i[zr1];
      sf1_ar0_h <= fl_a_r[z0]; sf1_ai0_h <= fl_a_i[z0]; sf1_br0_h <= fl_b_r[zr0]; sf1_bi0_h <= fl_b_i[zr0];
      sf1_ar1_h <= fl_a_r[z1]; sf1_ai1_h <= fl_a_i[z1]; sf1_br1_h <= fl_b_r[zr1]; sf1_bi1_h <= fl_b_i[zr1];
     end

     sf2_v <= sf1_v;
     sf2_p <= sf1_p; sf2_ph <= sf1_ph; sf2_self <= sf1_self;
     sf2_z0 <= sf1_z0; sf2_z1 <= sf1_z1; sf2_zr0 <= sf1_zr0; sf2_zr1 <= sf1_zr1;
     sf2_car0 <= sf1_car0; sf2_car1 <= sf1_car1;
     sf2_ar0_h <= sf1_ar0_h; sf2_ai0_h <= sf1_ai0_h; sf2_br0_h <= sf1_br0_h; sf2_bi0_h <= sf1_bi0_h;
     sf2_ar1_h <= sf1_ar1_h; sf2_ai1_h <= sf1_ai1_h; sf2_br1_h <= sf1_br1_h; sf2_bi1_h <= sf1_bi1_h;

     sf3_v <= sf2_v;
     sf3_p <= sf2_p; sf3_ph <= sf2_ph; sf3_self <= sf2_self;
     sf3_z0 <= sf2_z0; sf3_z1 <= sf2_z1; sf3_zr0 <= sf2_zr0; sf3_zr1 <= sf2_zr1;
     sf3_car0 <= sf2_car0; sf3_car1 <= sf2_car1;
     sf3_ar0_h <= sf2_ar0_h; sf3_ai0_h <= sf2_ai0_h; sf3_br0_h <= sf2_br0_h; sf3_bi0_h <= sf2_bi0_h;
     sf3_ar1_h <= sf2_ar1_h; sf3_ai1_h <= sf2_ai1_h; sf3_br1_h <= sf2_br1_h; sf3_bi1_h <= sf2_bi1_h;
     if (sf2_v) begin
      sf_mi0 <= sf_pr0 + sf_pi0; sf_mr0 <= sf_qr0 + sf_qi0;
      sf_mi1 <= sf_pr1 + sf_pi1; sf_mr1 <= sf_qr1 + sf_qi1;
     end

     sf4_v <= sf3_v;
     sf4_p <= sf3_p; sf4_ph <= sf3_ph; sf4_self <= sf3_self;
     sf4_z0 <= sf3_z0; sf4_z1 <= sf3_z1; sf4_zr0 <= sf3_zr0; sf4_zr1 <= sf3_zr1;
     sf4_car0 <= sf3_car0; sf4_car1 <= sf3_car1;
     sf4_mi0 <= sf_mi0; sf4_mr0 <= sf_mr0; sf4_mi1 <= sf_mi1; sf4_mr1 <= sf_mr1;
     sf4_ar0_h <= sf3_ar0_h; sf4_ai0_h <= sf3_ai0_h; sf4_br0_h <= sf3_br0_h; sf4_bi0_h <= sf3_bi0_h;
     sf4_ar1_h <= sf3_ar1_h; sf4_ai1_h <= sf3_ai1_h; sf4_br1_h <= sf3_br1_h; sf4_bi1_h <= sf3_bi1_h;

     // Stage sf4 -> sf5: Combine explicit 18x11 DSP partial products (29-bit add -> FF, ~1.7 ns!)
     sf5_v <= sf4_v;
     sf5_p <= sf4_p; sf5_ph <= sf4_ph; sf5_self <= sf4_self;
     sf5_z0 <= sf4_z0; sf5_z1 <= sf4_z1; sf5_zr0 <= sf4_zr0; sf5_zr1 <= sf4_zr1;
     sf5_car0 <= sf4_car0; sf5_car1 <= sf4_car1;
     sf5_mi0 <= sf4_mi0; sf5_mr0 <= sf4_mr0; sf5_mi1 <= sf4_mi1; sf5_mr1 <= sf4_mr1;
     sf5_ar0_h <= sf4_ar0_h; sf5_ai0_h <= sf4_ai0_h; sf5_br0_h <= sf4_br0_h; sf5_bi0_h <= sf4_bi0_h;
     sf5_ar1_h <= sf4_ar1_h; sf5_ai1_h <= sf4_ai1_h; sf5_br1_h <= sf4_br1_h; sf5_bi1_h <= sf4_bi1_h;
     if (sf4_v) begin
      sf5_ti0 <= {sf_ti0_hi + {18'd0, sf_ti0_lo[28:18]}, sf_ti0_lo[17:0]};
      sf5_tr0 <= {sf_tr0_hi + {18'd0, sf_tr0_lo[28:18]}, sf_tr0_lo[17:0]};
      sf5_ti1 <= {sf_ti1_hi + {18'd0, sf_ti1_lo[28:18]}, sf_ti1_lo[17:0]};
      sf5_tr1 <= {sf_tr1_hi + {18'd0, sf_tr1_lo[28:18]}, sf_tr1_lo[17:0]};
     end

     // Stage sf5 -> sf6: 47-bit threshold compare + zero-gate + pair address decode (~2.0 ns!)
     sf6_v <= sf5_v;
     sf6_ph <= sf5_ph; sf6_self <= sf5_self;
     sf6_z0 <= sf5_z0; sf6_z1 <= sf5_z1; sf6_zr0 <= sf5_zr0; sf6_zr1 <= sf5_zr1;
     if (sf5_v) begin
      logic k0, k1;
      logic [6:0] yx;
      logic [2:0] xi, xri;
      logic [3:0] y, yr;
      k0 = sf5_car0 || (({1'b0, sf5_mi0, 10'd0} >= sf5_tr0) && ({1'b0, sf5_mr0, 10'd0} >= sf5_ti0));
      k1 = sf5_car1 || (({1'b0, sf5_mi1, 10'd0} >= sf5_tr1) && ({1'b0, sf5_mr1, 10'd0} >= sf5_ti1));
      yx = pair_yx(sf5_p); xi = yx[6:4]; y = yx[3:0]; xri = 3'd4 - xi; yr = 4'd8 - y;
      sf6_aa  <= {xi, y};
      sf6_ba  <= {xri, yr};
      sf6_a0r <= k0 ? sf5_ar0_h : 18'sd0; sf6_a0i <= k0 ? sf5_ai0_h : 18'sd0;
      sf6_b0r <= k0 ? sf5_br0_h : 18'sd0; sf6_b0i <= k0 ? sf5_bi0_h : 18'sd0;
      sf6_a1r <= k1 ? sf5_ar1_h : 18'sd0; sf6_a1i <= k1 ? sf5_ai1_h : 18'sd0;
      sf6_b1r <= k1 ? sf5_br1_h : 18'sd0; sf6_b1i <= k1 ? sf5_bi1_h : 18'sd0;
     end

     // 4C+4D. Streaming 4-Phase Z-Eval Accumulation (from registered sf6_a/b -> ~2.1 ns @ 240 MHz!)
     if (!cur_m2d) ze0_v <= 1'b0;
     if (sf6_v) begin
      if (cur_m2d) begin
       ze_out_v    <= 1'b1;
       ze_out_self <= sf6_self;
       ze_out_aa   <= sf6_aa;
       ze_out_ba   <= sf6_ba;
       ze_out_ar   <= sf6_a0r; ze_out_ai <= sf6_a0i;
       ze_out_br   <= sf6_b0r; ze_out_bi <= sf6_b0i;
      end else begin
       logic signed [20:0] da0, da1, db0, db1, dcar, dcai, dcbr, dcbi;
       logic signed [20:0] na0, na1, nb0, nb1, ncar, ncai, ncbr, ncbi;
       if (cur_odd) begin
        // z=4: even z0/zr0 add, odd z1/zr1 subtract!
        da0 = 21'(sf6_a0r) - 21'(sf6_a1r); da1 = 21'(sf6_a0i) - 21'(sf6_a1i);
        db0 = 21'(sf6_b0r) - 21'(sf6_b1r); db1 = 21'(sf6_b0i) - 21'(sf6_b1i);
        dcar = 21'sd0; dcai = 21'sd0; dcbr = 21'sd0; dcbi = 21'sd0;
       end else begin
        // z=3: even z0/zr0 -> {0:+r,+i; 2:+i,-r; 4:-r,-i; 6:-i,+r}
        case (sf6_z0[2:1])
         2'd0: begin da0 =  21'(sf6_a0r); da1 =  21'(sf6_a0i); end
         2'd1: begin da0 =  21'(sf6_a0i); da1 = -21'(sf6_a0r); end
         2'd2: begin da0 = -21'(sf6_a0r); da1 = -21'(sf6_a0i); end
         default: begin da0 = -21'(sf6_a0i); da1 =  21'(sf6_a0r); end
        endcase
        case (sf6_zr0[2:1])
         2'd0: begin db0 =  21'(sf6_b0r); db1 =  21'(sf6_b0i); end
         2'd1: begin db0 =  21'(sf6_b0i); db1 = -21'(sf6_b0r); end
         2'd2: begin db0 = -21'(sf6_b0r); db1 = -21'(sf6_b0i); end
         default: begin db0 = -21'(sf6_b0i); db1 =  21'(sf6_b0r); end
        endcase
        // z=3: odd z1/zr1 -> 1/sqrt(2) terms {1:(-r-i, r-i); 3:(r-i, r+i); 5:(r+i, -r+i); 7:(-r+i, -r-i)}
        case (sf6_z1[2:1])
         2'd0: begin dcar = -21'(sf6_a1r) - 21'(sf6_a1i); dcai =  21'(sf6_a1r) - 21'(sf6_a1i); end
         2'd1: begin dcar =  21'(sf6_a1r) - 21'(sf6_a1i); dcai =  21'(sf6_a1r) + 21'(sf6_a1i); end
         2'd2: begin dcar =  21'(sf6_a1r) + 21'(sf6_a1i); dcai = -21'(sf6_a1r) + 21'(sf6_a1i); end
         default: begin dcar = -21'(sf6_a1r) + 21'(sf6_a1i); dcai = -21'(sf6_a1r) - 21'(sf6_a1i); end
        endcase
        case (sf6_zr1[2:1])
         2'd0: begin dcbr = -21'(sf6_b1r) - 21'(sf6_b1i); dcbi =  21'(sf6_b1r) - 21'(sf6_b1i); end
         2'd1: begin dcbr =  21'(sf6_b1r) - 21'(sf6_b1i); dcbi =  21'(sf6_b1r) + 21'(sf6_b1i); end
         2'd2: begin dcbr =  21'(sf6_b1r) + 21'(sf6_b1i); dcbi = -21'(sf6_b1r) + 21'(sf6_b1i); end
         default: begin dcbr = -21'(sf6_b1r) + 21'(sf6_b1i); dcbi = -21'(sf6_b1r) - 21'(sf6_b1i); end
        endcase
       end
       na0  = (sf6_ph == 2'd0) ? da0  : (acc_a_s0 + da0);
       na1  = (sf6_ph == 2'd0) ? da1  : (acc_a_s1 + da1);
       nb0  = (sf6_ph == 2'd0) ? db0  : (acc_b_s0 + db0);
       nb1  = (sf6_ph == 2'd0) ? db1  : (acc_b_s1 + db1);
       ncar = (sf6_ph == 2'd0) ? dcar : (acc_ca_r + dcar);
       ncai = (sf6_ph == 2'd0) ? dcai : (acc_ca_i + dcai);
       ncbr = (sf6_ph == 2'd0) ? dcbr : (acc_cb_r + dcbr);
       ncbi = (sf6_ph == 2'd0) ? dcbi : (acc_cb_i + dcbi);
       acc_a_s0 <= na0;  acc_a_s1 <= na1;  acc_b_s0 <= nb0;  acc_b_s1 <= nb1;
       acc_ca_r <= ncar; acc_ca_i <= ncai; acc_cb_r <= ncbr; acc_cb_i <= ncbi;
       if (sf6_ph == 2'd3) begin
        ze0_v    <= 1'b1;
        ze0_self <= sf6_self;
        ze0_aa   <= sf6_aa;
        ze0_ba   <= sf6_ba;
       end
      end
     end else if (cur_m2d) begin
      ze_out_v <= 1'b0;
     end

     if (!cur_m2d) begin
      // 0-logic-level FF -> DSP zc_a transfer (breaks sf6 adder -> DSP input path!)
      ze1_v <= ze0_v; ze1_self <= ze0_self; ze1_aa <= ze0_aa; ze1_ba <= ze0_ba;
      if (ze0_v) begin
       ze1_a_s0 <= acc_a_s0; ze1_a_s1 <= acc_a_s1; ze1_b_s0 <= acc_b_s0; ze1_b_s1 <= acc_b_s1;
       zc_a[0]  <= acc_ca_r; zc_a[1]  <= acc_ca_i; zc_a[2]  <= acc_cb_r; zc_a[3]  <= acc_cb_i;
      end

      ze2_v <= ze1_v; ze2_self <= ze1_self; ze2_aa <= ze1_aa; ze2_ba <= ze1_ba;
      ze2_a_s0 <= ze1_a_s0; ze2_a_s1 <= ze1_a_s1; ze2_b_s0 <= ze1_b_s0; ze2_b_s1 <= ze1_b_s1;

      ze3_v <= ze2_v; ze3_self <= ze2_self; ze3_aa <= ze2_aa; ze3_ba <= ze2_ba;
      ze3_a_s0 <= ze2_a_s0; ze3_a_s1 <= ze2_a_s1; ze3_b_s0 <= ze2_b_s0; ze3_b_s1 <= ze2_b_s1;
      if (ze2_v) begin
       ze3_ca_r <= 21'((37'(zc_p[0]) + 37'sd8192) >>> 14);
       ze3_ca_i <= 21'((37'(zc_p[1]) + 37'sd8192) >>> 14);
       ze3_cb_r <= 21'((37'(zc_p[2]) + 37'sd8192) >>> 14);
       ze3_cb_i <= 21'((37'(zc_p[3]) + 37'sd8192) >>> 14);
      end

      ze_out_v <= ze3_v; ze_out_self <= ze3_self; ze_out_aa <= ze3_aa; ze_out_ba <= ze3_ba;
      if (ze3_v) begin
       if (cur_odd) begin
        ze_out_ar <= sat18_21((ze3_a_s0 + 21'sd1) >>> 1);
        ze_out_ai <= sat18_21((ze3_a_s1 + 21'sd1) >>> 1);
        ze_out_br <= sat18_21((ze3_b_s0 + 21'sd1) >>> 1);
        ze_out_bi <= sat18_21((ze3_b_s1 + 21'sd1) >>> 1);
       end else begin
        ze_out_ar <= sat18_21((ze3_a_s0 + ze3_ca_r + 21'sd1) >>> 1);
        ze_out_ai <= sat18_21((ze3_a_s1 + ze3_ca_i + 21'sd1) >>> 1);
        ze_out_br <= sat18_21((ze3_b_s0 + ze3_cb_r + 21'sd1) >>> 1);
        ze_out_bi <= sat18_21((ze3_b_s1 + ze3_cb_i + 21'sd1) >>> 1);
       end
      end
     end

     // 4E. Post-Z-Eval Serializer (A then B) -> W32_conj (if 3D odd) -> INV_WZ3 (if 3D) -> pg3 -> Yout_mem!
     pw1_v <= 1'b0;
     if (ze_out_v) begin
      pw1_v <= 1'b1; pw1_a <= ze_out_aa; pw1_r <= ze_out_ar; pw1_i <= ze_out_ai;
      w32_ar <= ze_out_ar; w32_ai <= ze_out_ai;
      w32_wr <= w32_r(ze_out_aa[3:0]); w32_wi <= w32_i(ze_out_aa[3:0], 1'b1);
      if (!ze_out_self) begin
       post_b_pend <= 1'b1; post_b_addr <= ze_out_ba; post_br <= ze_out_br; post_bi <= ze_out_bi;
      end else post_b_pend <= 1'b0;
     end else if (post_b_pend) begin
      post_b_pend <= 1'b0;
      pw1_v <= 1'b1; pw1_a <= post_b_addr; pw1_r <= post_br; pw1_i <= post_bi;
      w32_ar <= post_br; w32_ai <= post_bi;
      w32_wr <= w32_r(post_b_addr[3:0]); w32_wi <= w32_i(post_b_addr[3:0], 1'b1);
     end

     // Align with 2-cycle W32 DSP INPUT_REG+OUTPUT_REG latency (pw1 -> pw2 -> pw3 -> pg1 -> pg2 -> pg3 -> Yout_mem!)
     pw2_v <= pw1_v; pw2_a <= pw1_a; pw2_r <= pw1_r; pw2_i <= pw1_i;
     pw3_v <= pw2_v; pw3_a <= pw2_a; pw3_r <= pw2_r; pw3_i <= pw2_i;
     pg1_v <= pw3_v; pg1_a <= pw3_a;
     if (pw3_v) begin
      logic signed [17:0] wr_out, wi_out;
      if (!cur_m2d && cur_odd) begin
       wr_out = sat18_36((36'(w32_prr) - 36'(w32_pii) + 36'sd8192) >>> 14);
       wi_out = sat18_36((36'(w32_pri) + 36'(w32_pir) + 36'sd8192) >>> 14);
      end else begin
       wr_out = pw3_r; wi_out = pw3_i;
      end
      gain_ar <= wr_out; gain_ai <= wi_out;
      pg1_r   <= wr_out; pg1_i   <= wi_out;
     end
     pg2_v <= pg1_v; pg2_a <= pg1_a; pg2_r <= pg1_r; pg2_i <= pg1_i;
     pg3_v <= pg2_v; pg3_a <= pg2_a;
     if (pg2_v) begin
      pg3_r <= cur_m2d ? pg2_r : sat18_36((36'(gain_pr) + 36'sd8192) >>> 14);
      pg3_i <= cur_m2d ? pg2_i : sat18_36((36'(gain_pi) + 36'sd8192) >>> 14);
     end
     if (pg3_v) fl_written_cnt <= fl_written_cnt + 7'd1;

     if (fl_written_cnt == 7'd80) begin
      bstate <= B_YIFFT;
      yi_rd_act <= 1'b1; yi_xi <= 3'd0; yi_k <= 4'd0;
      yi_rd_v <= 1'b0; yi_s1_v <= 1'b0; yi_launch <= 1'b0;
      yi_done_cnt <= 3'd0; u1_act <= 1'b0; u1_c_v <= 1'b0; yitag_cnt <= 2'd0;
     end
    end

    // ---- Step 5: Inverse 16-pt Y-IFFT (5 FFTs, 16 clks/read = 80 clks + 16 drain) ----
    B_YIFFT: begin
     yi_rd_v <= yi_rd_act; yi_rd_k <= yi_k; yi_rd_xi <= yi_xi;
     if (yi_rd_act) begin
      if (yi_k == 4'd15) begin
       yi_k <= 4'd0;
       if (yi_xi == 3'd4) yi_rd_act <= 1'b0;
       else               yi_xi     <= yi_xi + 3'd1;
      end else yi_k <= yi_k + 4'd1;
     end

     yi_launch <= 1'b0;
     if (yi_rd_v) begin
      yfft_in_r[yi_rd_k] <= $signed(yo_q[35:18]);
      yfft_in_i[yi_rd_k] <= $signed(yo_q[17:0]);
      if (yi_rd_k == 4'd15) begin
       yi_launch <= 1'b1;
       if (yitag_cnt == 2'd0 || (yitag_cnt == 2'd1 && yfft_out_v)) yitag_q0 <= yi_rd_xi;
       else                                                        yitag_q1 <= yi_rd_xi;
       yitag_cnt <= yitag_cnt + (yfft_out_v ? 2'd0 : 2'd1);
      end else if (yfft_out_v) begin
       yitag_q0  <= yitag_q1;
       yitag_cnt <= yitag_cnt - 2'd1;
      end
     end else if (yfft_out_v) begin
      yitag_q0  <= yitag_q1;
      yitag_cnt <= yitag_cnt - 2'd1;
     end

     u1_c_v <= u1_act; u1_c_xi <= u1_xi; u1_c_k <= u1_k;
     if (u1_act) begin
      u1_cr <= u1_r[u1_k];
      u1_ci <= u1_i[u1_k];
     end
     if (yfft_out_v) begin
      u1_act      <= 1'b1;
      u1_xi       <= yitag_q0;
      u1_k        <= 4'd0;
      yi_done_cnt <= yi_done_cnt + 3'd1;
      for (int k = 0; k < 16; k++) begin u1_r[k] <= yfft_out_r[k]; u1_i[k] <= yfft_out_i[k]; end
     end else if (u1_act) begin
      if (u1_k == 4'd15) u1_act <= 1'b0;
      else               u1_k   <= u1_k + 4'd1;
     end

     // Wait until Xinv_buf is completely written AND any overlapped X-FFT preload has finished using u_xfft DFT DSPs!
     if (yi_done_cnt == 3'd5 && !u1_act && !u1_c_v && !xf_busy && !xfft_fwd_out_v && xw_e_st == 2'd0 && xw_o_st == 2'd0 &&
         ((xf_written_cnt == 8'd0) || xf_ready_flag)) begin
      bstate     <= B_XIFFT;
      xi_cnt     <= 5'd0;
      xi_rd_v    <= 1'b0;
      xi_pace    <= 1'b0;
      xi_out_cnt <= 5'd0;
     end
    end

    // ---- Step 6: Inverse 5-bin X-IFFT (16 lines @ 1 line/clk or 1 line/2 clks if PACE2_OUT=1 -> out_valid/out_px) ----
    B_XIFFT: begin
     if (PACE2_OUT) begin
      xi_rd_v <= (xi_cnt < 5'd16) && !xi_pace;
      xi_rd_y <= xi_cnt[3:0];
      if (xi_cnt < 5'd16) begin
       xi_pace <= !xi_pace;
       if (!xi_pace) xi_cnt <= xi_cnt + 5'd1;
      end
     end else begin
      xi_rd_v <= (xi_cnt < 5'd16);
      xi_rd_y <= xi_cnt[3:0];
      if (xi_cnt < 5'd16) xi_cnt <= xi_cnt + 5'd1;
     end
     if (out_valid) begin
      if (xi_out_cnt == 5'd15) begin
       bstate <= B_IDLE;
       done   <= 1'b1;
      end else xi_out_cnt <= xi_out_cnt + 5'd1;
     end
    end

    default: bstate <= B_IDLE;
   endcase
  end
 end
endmodule
