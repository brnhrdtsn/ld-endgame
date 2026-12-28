`timescale 1ns/1ps
// 16-pt Real Windowed 5-bin Forward X-FFT (k=2..6, 2 clks/line = 256 clks/tile!)
// and 5-bin Inverse X-IFFT (-> 16 real Q4 signed 14-bit px, 1 clk/line = 16 clks/tile!).
// Uses 4 physical Agilex 5 DSPs for symmetric wx windowing (8 px/clk) + 4 physical DSPs
// shared between forward DFT constants and inverse DFT constants (never overlap!).
// Every multiply is strictly FF -> DSP -> FF for clean 240 MHz timing closure.
module pal_t3d_xfft (
 input  logic               clk,
 input  logic               reset,
 // Forward half-line input (2 cycles/line: cy 0 fwd_half=0 px[0..7], cy 1 fwd_half=1 px[8..15])
 input  logic               fwd_valid,
 input  logic               fwd_half,
 input  logic [6:0]         fwd_tag,     // {z[2:0], y[3:0]}
 input  logic signed [11:0] fwd_px [0:7],
 // Forward 5-bin complex output (k=2..6, scaled 1/4)
 output logic               fwd_out_valid,
 output logic [6:0]         fwd_out_tag,
 output logic signed [17:0] fwd_out_r [0:4],
 output logic signed [17:0] fwd_out_i [0:4],
 // Inverse 5-bin complex input (1 line/clk; caller guarantees no overlap with fwd_out)
 input  logic               inv_valid,
 input  logic [3:0]         inv_y,
 input  logic signed [17:0] inv_in_r [0:4],
 input  logic signed [17:0] inv_in_i [0:4],
 // Inverse 16-pixel Q4 signed 14-bit chroma output
 output logic               inv_out_valid,
 output logic [3:0]         inv_out_y,
 output logic signed [13:0] inv_out_px [0:15]
);
 localparam logic signed [15:0] WX0 = 16'sd157;
 localparam logic signed [15:0] WX1 = 16'sd1381;
 localparam logic signed [15:0] WX2 = 16'sd3641;
 localparam logic signed [15:0] WX3 = 16'sd6594;
 localparam logic signed [15:0] WX4 = 16'sd9790;
 localparam logic signed [15:0] WX5 = 16'sd12743;
 localparam logic signed [15:0] WX6 = 16'sd15003;
 localparam logic signed [15:0] WX7 = 16'sd16227;

 localparam logic signed [15:0] C_SQRT2 = 16'sd11585; // 1/sqrt(2) Q14
 localparam logic signed [15:0] C_COS1  = 16'sd15137; // cos(pi/8) Q14
 localparam logic signed [15:0] C_SIN1  = 16'sd6270;  // sin(pi/8) Q14

 function automatic logic signed [17:0] sat18_21(input logic signed [20:0] v);
  if (v > 21'sd131071)  return  18'sd131071;
  if (v < -21'sd131072) return -18'sd131072;
  return v[17:0];
 endfunction

 function automatic logic signed [13:0] sat14_21(input logic signed [20:0] v);
  if (v > 21'sd8191)  return  14'sd8191;
  if (v < -21'sd8192) return -14'sd8192;
  return v[13:0];
 endfunction

 // Bank 1: 8 dedicated 12x16 windowing multipliers (4 physical Agilex 5 DSPs)
 logic signed [11:0] wa [0:7];
 logic signed [15:0] wb [0:7];
 (* multstyle = "dsp" *) logic signed [27:0] wp [0:7];

 // Bank 2: 8 shared 19x16 DFT multipliers (4 physical Agilex 5 DSPs, fwd OR inv)
 // Unconditional da_d/db_d stage packs 100% into hard Agilex 5 MPDSP INPUT_REGs (0 fabric FFs, +2 ns @ 240 MHz!)
 logic signed [18:0] da [0:7], da_d [0:7];
 logic signed [15:0] db [0:7], db_d [0:7];
 (* multstyle = "dsp" *) logic signed [34:0] dp [0:7];

 // Windowing pipeline: fwd_valid -> wm_v -> wcap -> ffold_v -> dm_v -> fdft_v -> fwd_out_valid
 // Note: |fwd_px| <= 2048, |wx| <= 16227 => |w_lo/w_hi| <= 32454 (fits signed [15:0] with ZERO saturation!)
 logic       wm_v, wm_half, wcap_v, wcap_half, ffold_v;
 logic [6:0] wm_tag, wcap_tag, ffold_tag;
 logic signed [15:0] w_lo [0:7], w_hi [0:7];

 // Folded sums (combinational from w_lo/w_hi, registered into DFT DSP inputs)
 logic signed [16:0] fold_s [0:7], fold_d [0:7];
 logic signed [17:0] fold_u [0:3];
 always_comb begin
  for (int n = 0; n < 8; n++) begin
   fold_s[n] = 17'(w_lo[n]) + 17'(w_hi[n]);
   fold_d[n] = 17'(w_lo[n]) - 17'(w_hi[n]);
  end
  for (int m = 0; m < 4; m++) fold_u[m] = 18'(fold_s[m]) - 18'(fold_s[m + 4]);
 end

 logic       dm_fwd_v, dm_inv_v, dm2_fwd_v, dm2_inv_v, fdft_v, idft_v, f3_v, i4_v, i5_v;
 logic [6:0] dm_tag, dm2_tag, fdft_tag, f3_tag;
 logic [3:0] dm_invy, dm2_invy, idft_y, i4_y, i5_y;
 // Shared rounded DFT DSP outputs (forward & inverse never overlap!)
 logic signed [20:0] dft_q [0:7];
 // 4-stage aligned sideband for forward (dm -> dm2 -> fdft -> f3)
 logic signed [18:0] f1_u0, f1_u2, f1_r4, f1_i4, f1_d0, f1_d4;
 logic signed [18:0] f1b_u0, f1b_u2, f1b_r4, f1b_i4, f1b_d0, f1b_d4;
 logic signed [18:0] f2_u0, f2_u2, f2_r4, f2_i4, f2_d0, f2_d4;
 logic signed [18:0] f3_u0, f3_u2, f3_r4, f3_i4, f3_d0, f3_d4;

 // 5-stage aligned sideband for inverse (inv_s1 -> dm -> dm2 -> idft -> i4 -> i5)
 logic       inv_s1_v;
 logic [3:0] inv_s1_y;
 logic signed [18:0] i1_sr26, i1_dr26, i1_si26, i1_di26;
 logic signed [18:0] i1_sr35, i1_dr35, i1_si35, i1_di35;
 logic signed [17:0] i1_r4, i1_i4;
 logic signed [18:0] i2_sr26, i2_di26, i2_sr35, i2_di35;
 logic signed [17:0] i2_r4, i2_i4;
 logic signed [18:0] i2b_sr26, i2b_di26, i2b_sr35, i2b_di35;
 logic signed [17:0] i2b_r4, i2b_i4;
 logic signed [18:0] i3_sr26, i3_di26, i3_sr35, i3_di35;
 logic signed [17:0] i3_r4, i3_i4;
 logic signed [18:0] i4_sr26, i4_di26, i4_sr35, i4_di35;
 logic signed [17:0] i4_r4, i4_i4;
 logic signed [20:0] i5_ev [0:7], i5_od [0:7];

 // Unconditional DSP multiplier arrays (da_d/db_d pack into hard MPDSP INPUT_REG!)
 always_ff @(posedge clk) begin
  for (int k = 0; k < 8; k++) begin
   wp[k]   <= wa[k] * wb[k];
   da_d[k] <= da[k];
   db_d[k] <= db[k];
   dp[k]   <= da_d[k] * db_d[k];
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   wm_v <= 1'b0; wcap_v <= 1'b0; ffold_v <= 1'b0;
   dm_fwd_v <= 1'b0; dm_inv_v <= 1'b0; dm2_fwd_v <= 1'b0; dm2_inv_v <= 1'b0;
   fdft_v <= 1'b0; idft_v <= 1'b0;
   f3_v <= 1'b0; i4_v <= 1'b0; i5_v <= 1'b0;
   inv_s1_v <= 1'b0;
   fwd_out_valid <= 1'b0; inv_out_valid <= 1'b0;
  end else begin
   fwd_out_valid <= 1'b0;
   inv_out_valid <= 1'b0;

   // --- Windowing DSP input stage ---
   wm_v    <= fwd_valid;
   wm_half <= fwd_half;
   wm_tag  <= fwd_tag;
   if (fwd_valid) begin
    for (int k = 0; k < 8; k++) wa[k] <= fwd_px[k];
    if (!fwd_half) begin
     wb[0] <= WX0; wb[1] <= WX1; wb[2] <= WX2; wb[3] <= WX3;
     wb[4] <= WX4; wb[5] <= WX5; wb[6] <= WX6; wb[7] <= WX7;
    end else begin
     wb[0] <= WX7; wb[1] <= WX6; wb[2] <= WX5; wb[3] <= WX4;
     wb[4] <= WX3; wb[5] <= WX2; wb[6] <= WX1; wb[7] <= WX0;
    end
   end

   // Windowing DSP output -> w_lo / w_hi (exact: (fwd_px*16*wb + 8192)>>>14 == (fwd_px*wb + 512)>>>10!)
   wcap_v    <= wm_v;
   wcap_half <= wm_half;
   wcap_tag  <= wm_tag;
   ffold_v   <= 1'b0;
   if (wcap_v) begin
    if (!wcap_half) begin
     for (int k = 0; k < 8; k++) w_lo[k] <= 16'((28'(wp[k]) + 28'sd512) >>> 10);
    end else begin
     for (int k = 0; k < 8; k++) w_hi[k] <= 16'((28'(wp[k]) + 28'sd512) >>> 10);
     ffold_v   <= 1'b1;
     ffold_tag <= wcap_tag;
    end
   end

   // --- Inverse pre-adder stage (inv_valid -> inv_s1) ---
   inv_s1_v <= inv_valid;
   inv_s1_y <= inv_y;
   if (inv_valid) begin
    i1_sr26 <= 19'(inv_in_r[0]) + 19'(inv_in_r[4]);
    i1_dr26 <= 19'(inv_in_r[0]) - 19'(inv_in_r[4]);
    i1_si26 <= 19'(inv_in_i[0]) + 19'(inv_in_i[4]);
    i1_di26 <= 19'(inv_in_i[0]) - 19'(inv_in_i[4]);
    i1_sr35 <= 19'(inv_in_r[1]) + 19'(inv_in_r[3]);
    i1_dr35 <= 19'(inv_in_r[1]) - 19'(inv_in_r[3]);
    i1_si35 <= 19'(inv_in_i[1]) + 19'(inv_in_i[3]);
    i1_di35 <= 19'(inv_in_i[1]) - 19'(inv_in_i[3]);
    i1_r4   <= inv_in_r[2];
    i1_i4   <= inv_in_i[2];
   end

   // --- Shared DFT DSP input stage (ffold_v OR inv_s1_v) ---
   dm_fwd_v <= 1'b0;
   dm_inv_v <= 1'b0;
   if (inv_s1_v) begin
    dm_inv_v <= 1'b1; dm_invy <= inv_s1_y;
    da[0] <= i1_dr26; db[0] <= C_SQRT2;
    da[1] <= i1_si26; db[1] <= C_SQRT2;
    da[2] <= i1_dr35; db[2] <= C_SIN1;
    da[3] <= i1_si35; db[3] <= C_COS1;
    da[4] <= i1_sr35; db[4] <= C_SQRT2;
    da[5] <= i1_di35; db[5] <= C_SQRT2;
    da[6] <= i1_dr35; db[6] <= C_COS1;
    da[7] <= i1_si35; db[7] <= C_SIN1;
    i2_sr26 <= i1_sr26; i2_di26 <= i1_di26;
    i2_sr35 <= i1_sr35; i2_di35 <= i1_di35;
    i2_r4   <= i1_r4;   i2_i4   <= i1_i4;
   end else if (ffold_v) begin
    dm_fwd_v <= 1'b1; dm_tag <= ffold_tag;
    da[0] <= 19'($signed(fold_u[1]) - $signed(fold_u[3])); db[0] <= C_SQRT2;
    da[1] <= 19'($signed(fold_u[1]) + $signed(fold_u[3])); db[1] <= C_SQRT2;
    da[2] <= 19'($signed(fold_d[6]) - $signed(fold_d[2])); db[2] <= C_SQRT2;
    da[3] <= 19'($signed(fold_d[2]) + $signed(fold_d[6])); db[3] <= C_SQRT2;
    da[4] <= 19'($signed(fold_d[1]) - $signed(fold_d[7])); db[4] <= C_SIN1;
    da[5] <= 19'($signed(fold_d[5]) - $signed(fold_d[3])); db[5] <= C_COS1;
    da[6] <= 19'($signed(fold_d[1]) + $signed(fold_d[7])); db[6] <= C_COS1;
    da[7] <= 19'($signed(fold_d[3]) + $signed(fold_d[5])); db[7] <= C_SIN1;
    f1_u0 <= 19'(fold_u[0]);
    f1_u2 <= 19'(fold_u[2]);
    f1_r4 <= 19'(fold_s[0]) - 19'(fold_s[2]) + 19'(fold_s[4]) - 19'(fold_s[6]);
    f1_i4 <= -(19'(fold_s[1]) - 19'(fold_s[3]) + 19'(fold_s[5]) - 19'(fold_s[7]));
    f1_d0 <= 19'(fold_d[0]);
    f1_d4 <= 19'(fold_d[4]);
   end

   // --- Align sidebands with 2-cycle DSP INPUT_REG + OUTPUT_REG latency (dm -> dm2 -> fdft / idft) ---
   dm2_fwd_v <= dm_fwd_v; dm2_tag <= dm_tag;
   f1b_u0 <= f1_u0; f1b_u2 <= f1_u2; f1b_r4 <= f1_r4; f1b_i4 <= f1_i4; f1b_d0 <= f1_d0; f1b_d4 <= f1_d4;
   fdft_v    <= dm2_fwd_v; fdft_tag <= dm2_tag;
   f2_u0  <= f1b_u0; f2_u2 <= f1b_u2; f2_r4 <= f1b_r4; f2_i4 <= f1b_i4; f2_d0 <= f1b_d0; f2_d4 <= f1b_d4;

   dm2_inv_v <= dm_inv_v; dm2_invy <= dm_invy;
   i2b_sr26 <= i2_sr26; i2b_di26 <= i2_di26; i2b_sr35 <= i2_sr35; i2b_di35 <= i2_di35;
   i2b_r4   <= i2_r4;   i2b_i4   <= i2_i4;
   idft_v    <= dm2_inv_v; idft_y <= dm2_invy;
   i3_sr26  <= i2b_sr26; i3_di26 <= i2b_di26; i3_sr35 <= i2b_sr35; i3_di35 <= i2b_di35;
   i3_r4    <= i2b_r4;   i3_i4   <= i2b_i4;

   // --- Stage A: Register Q14-rounded DFT DSP outputs (shared between forward & inverse, <=2 LUT levels @ 240 MHz!) ---
   if (fdft_v || idft_v) begin
    for (int k = 0; k < 8; k++) dft_q[k] <= 21'((35'(dp[k]) + 35'sd8192) >>> 14);
   end

   f3_v   <= fdft_v; f3_tag <= fdft_tag;
   f3_u0  <= f2_u0;  f3_u2  <= f2_u2; f3_r4 <= f2_r4; f3_i4 <= f2_i4; f3_d0 <= f2_d0; f3_d4 <= f2_d4;

   i4_v    <= idft_v;  i4_y    <= idft_y;
   i4_sr26 <= i3_sr26; i4_di26 <= i3_di26; i4_sr35 <= i3_sr35; i4_di35 <= i3_di35;
   i4_r4   <= i3_r4;   i4_i4   <= i3_i4;

   // --- Stage B (Forward): Combine registered dft_q -> 5 complex bins ---
   if (f3_v) begin
    fwd_out_valid <= 1'b1;
    fwd_out_tag   <= f3_tag;
    fwd_out_r[0]  <= sat18_21((21'(f3_u0) + dft_q[0] + 21'sd2) >>> 2);
    fwd_out_i[0]  <= sat18_21((-21'(f3_u2) - dft_q[1] + 21'sd2) >>> 2);
    fwd_out_r[1]  <= sat18_21((21'(f3_d0) + dft_q[2] + dft_q[4] + dft_q[5] + 21'sd2) >>> 2);
    fwd_out_i[1]  <= sat18_21((21'(f3_d4) - dft_q[3] - dft_q[6] + dft_q[7] + 21'sd2) >>> 2);
    fwd_out_r[2]  <= sat18_21((21'(f3_r4) + 21'sd2) >>> 2);
    fwd_out_i[2]  <= sat18_21((21'(f3_i4) + 21'sd2) >>> 2);
    fwd_out_r[3]  <= sat18_21((21'(f3_d0) + dft_q[2] - dft_q[4] - dft_q[5] + 21'sd2) >>> 2);
    fwd_out_i[3]  <= sat18_21((-21'(f3_d4) + dft_q[3] - dft_q[6] + dft_q[7] + 21'sd2) >>> 2);
    fwd_out_r[4]  <= sat18_21((21'(f3_u0) - dft_q[0] + 21'sd2) >>> 2);
    fwd_out_i[4]  <= sat18_21((21'(f3_u2) - dft_q[1] + 21'sd2) >>> 2);
   end

   // --- Stage B (Inverse): Register ev[0..7] & od[0..7] ---
   i5_v <= i4_v;
   i5_y <= i4_y;
   if (i4_v) begin
    logic signed [20:0] e26 [0:3], e4 [0:3];
    e26[0] = 21'(i4_sr26);
    e26[1] = dft_q[0] - dft_q[1];
    e26[2] = -21'(i4_di26);
    e26[3] = -dft_q[0] - dft_q[1];
    e4[0]  =  21'(i4_r4);
    e4[1]  = -21'(i4_i4);
    e4[2]  = -21'(i4_r4);
    e4[3]  =  21'(i4_i4);
    for (int n = 0; n < 4; n++) begin
     i5_ev[n]     <= e4[n] + e26[n];
     i5_ev[n + 4] <= e4[n] - e26[n];
    end
    i5_od[0] <= 21'(i4_sr35);
    i5_od[1] <= dft_q[2] - dft_q[3];
    i5_od[2] <= -dft_q[4] - dft_q[5];
    i5_od[3] <= -dft_q[6] + dft_q[7];
    i5_od[4] <= 21'(i4_di35);
    i5_od[5] <= dft_q[6] + dft_q[7];
    i5_od[6] <= dft_q[4] - dft_q[5];
    i5_od[7] <= -dft_q[2] - dft_q[3];
   end

   // --- Stage C (Inverse): Final ev +- od + 17 >>> 5 + sat14 (1 adder + sat -> FF!) ---
   if (i5_v) begin
    inv_out_valid <= 1'b1;
    inv_out_y     <= i5_y;
    for (int n = 0; n < 8; n++) begin
     inv_out_px[n]     <= sat14_21((i5_ev[n] + i5_od[n] + 21'sd17) >>> 5);
     inv_out_px[n + 8] <= sat14_21((i5_ev[n] - i5_od[n] + 21'sd17) >>> 5);
    end
   end
  end
 end
endmodule
