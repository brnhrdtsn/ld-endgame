`timescale 1ns/1ps
// 16-point complex Radix-4 DIF FFT / IFFT (18-bit signed Re/Im, Q14 twiddles, 1/4 total scaling).
// Sustained throughput: 1 complete 16-point FFT every 8 clocks @ 240 MHz (6 physical Agilex 5 DSPs).
// Every multiply is strictly FF -> DSP -> FF for clean 240 MHz timing closure.
module pal_fft16_r4 (
 input  logic               clk,
 input  logic               reset,
 input  logic               in_valid,
 input  logic               in_inverse,
 input  logic signed [17:0] in_xr [0:15],
 input  logic signed [17:0] in_xi [0:15],
 output logic               ready,
 output logic               out_valid,
 output logic signed [17:0] out_xr [0:15],
 output logic signed [17:0] out_xi [0:15]
);
 // Exact Q14 twiddles W16^m = exp(-j*2*pi*m/16) for m=0..15 (inverse negates imag)
 function automatic logic signed [15:0] tw_r(input logic [3:0] m);
  case (m)
   4'd0:  return  16'sd16384;
   4'd1:  return  16'sd15137;
   4'd2:  return  16'sd11585;
   4'd3:  return  16'sd6270;
   4'd4:  return  16'sd0;
   4'd5:  return -16'sd6270;
   4'd6:  return -16'sd11585;
   4'd7:  return -16'sd15137;
   4'd8:  return -16'sd16384;
   4'd9:  return -16'sd15137;
   4'd10: return -16'sd11585;
   4'd11: return -16'sd6270;
   4'd12: return  16'sd0;
   4'd13: return  16'sd6270;
   4'd14: return  16'sd11585;
   default: return 16'sd15137;
  endcase
 endfunction

 function automatic logic signed [15:0] tw_i(input logic [3:0] m, input logic inv);
  logic signed [15:0] v;
  case (m)
   4'd0:  v =  16'sd0;
   4'd1:  v = -16'sd6270;
   4'd2:  v = -16'sd11585;
   4'd3:  v = -16'sd15137;
   4'd4:  v = -16'sd16384;
   4'd5:  v = -16'sd15137;
   4'd6:  v = -16'sd11585;
   4'd7:  v = -16'sd6270;
   4'd8:  v =  16'sd0;
   4'd9:  v =  16'sd6270;
   4'd10: v =  16'sd11585;
   4'd11: v =  16'sd15137;
   4'd12: v =  16'sd16384;
   4'd13: v =  16'sd15137;
   4'd14: v =  16'sd11585;
   default: v = 16'sd6270;
  endcase
  return inv ? -v : v;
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

 // Stage-0 input register file (active cycles 0..3) and Stage-0 output buffer (ping-ponged? No, 8-cycle schedule!)
 // Schedule per FFT (sustained 1 FFT every 8 cycles! Overlapping Stage 1 of FFT N with Stage 0 of FFT N+1!):
 //   cy 0..3:  S0a  reads a_buf[k, k+4, k+8, k+12] -> registers half-butterfly a0/a1/b0/b1
 //   cy 1..4:  S0a1 finishes butterfly + sat18 -> registers y0..y3 & twiddles into DSP inputs
 //   cy 2..5:  S0b  DSP multiply -> p_*_r
 //   cy 3..6:  S0c  Q14 round/sat -> writes s0_buf[k, k+4, k+8, k+12]
 //   cy 7..10: S1   reads s0_buf[4g..4g+3] -> registers half-butterfly a0/a1/b0/b1
 //   cy 8..11: S1b  finishes butterfly + sat18 -> writes out_xr/i[g, g+4, g+8, g+12]
 //   cy 12:    out_valid = 1!
 // Notice: FFT N finishes reading s0_buf on cy 10; FFT N+1 starts writing s0_buf on cy 11!
 //   ZERO ping-pong needed, ZERO hazard, EXACT 8-cycle initiation interval, <=3 LUT levels @ 240 MHz!
 logic               s0a_active;
 logic [1:0]         s0a_k;
 logic               s0a_inv;
 logic signed [17:0] a_r [0:15], a_i [0:15];

 // Pipeline stage S0a -> S0a1 (registered Stage-0 half-butterfly)
 logic               s0a1_v;
 logic [1:0]         s0a1_k;
 logic               s0a1_inv;
 logic signed [19:0] s0a1_a0r, s0a1_a0i, s0a1_a1r, s0a1_a1i;
 logic signed [19:0] s0a1_b0r, s0a1_b0i, s0a1_b1r, s0a1_b1i;

 // Pipeline stage S0a1 -> S0b (DSP inputs)
 logic               s0b_v;
 logic [1:0]         s0b_k;
 logic               s0b_inv;
 logic signed [17:0] s0b_y0r, s0b_y0i;
 logic signed [17:0] s0b_y1r, s0b_y1i, s0b_y2r, s0b_y2i, s0b_y3r, s0b_y3i;
 logic signed [15:0] s0b_w1r, s0b_w1i, s0b_w2r, s0b_w2i, s0b_w3r, s0b_w3i;

 // Pipeline stage S0b -> S0c (12 hard 18x16 DSP multipliers = 6 physical Agilex 5 DSPs!)
 logic               s0c_v;
 logic [1:0]         s0c_k;
 logic               s0c_inv;
 logic signed [17:0] s0c_y0r, s0c_y0i;
 (* multstyle = "dsp" *) logic signed [33:0] p1rr, p1ii, p1ri, p1ir;
 (* multstyle = "dsp" *) logic signed [33:0] p2rr, p2ii, p2ri, p2ir;
 (* multstyle = "dsp" *) logic signed [33:0] p3rr, p3ii, p3ri, p3ir;

 // Stage-0 output / Stage-1 input buffer (16 complex 18b)
 logic signed [17:0] s0_r [0:15], s0_i [0:15];
 logic               s1_active, s1_inv;
 logic [1:0]         s1_g;
 // Pipeline stage S1 -> S1b (registered Stage-1 half-butterfly)
 logic               s1b_v, s1b_inv;
 logic [1:0]         s1b_g;
 logic signed [19:0] s1b_a0r, s1b_a0i, s1b_a1r, s1b_a1i;
 logic signed [19:0] s1b_b0r, s1b_b0i, s1b_b1r, s1b_b1i;
 logic [2:0]         cd_cnt; // 8-cycle launch cooldown (0 = ready)

 assign ready = (cd_cnt == 3'd0) && !reset;

 // Combinational Stage-0a (4:1 mux + 1st add/sub) and Stage-0a1 (2nd add/sub)
 logic signed [17:0] b0_x0r, b0_x0i, b0_x1r, b0_x1i, b0_x2r, b0_x2i, b0_x3r, b0_x3i;
 logic signed [19:0] b0_a0r, b0_a0i, b0_a1r, b0_a1i, b0_b0r, b0_b0i, b0_b1r, b0_b1i;
 logic signed [20:0] b0_y0r, b0_y0i, b0_y1r, b0_y1i, b0_y2r, b0_y2i, b0_y3r, b0_y3i;
 always_comb begin
  case (s0a_k)
   2'd0: begin
    b0_x0r=a_r[0];  b0_x0i=a_i[0];  b0_x1r=a_r[4];  b0_x1i=a_i[4];
    b0_x2r=a_r[8];  b0_x2i=a_i[8];  b0_x3r=a_r[12]; b0_x3i=a_i[12];
   end
   2'd1: begin
    b0_x0r=a_r[1];  b0_x0i=a_i[1];  b0_x1r=a_r[5];  b0_x1i=a_i[5];
    b0_x2r=a_r[9];  b0_x2i=a_i[9];  b0_x3r=a_r[13]; b0_x3i=a_i[13];
   end
   2'd2: begin
    b0_x0r=a_r[2];  b0_x0i=a_i[2];  b0_x1r=a_r[6];  b0_x1i=a_i[6];
    b0_x2r=a_r[10]; b0_x2i=a_i[10]; b0_x3r=a_r[14]; b0_x3i=a_i[14];
   end
   default: begin
    b0_x0r=a_r[3];  b0_x0i=a_i[3];  b0_x1r=a_r[7];  b0_x1i=a_i[7];
    b0_x2r=a_r[11]; b0_x2i=a_i[11]; b0_x3r=a_r[15]; b0_x3i=a_i[15];
   end
  endcase
  b0_a0r = 20'(b0_x0r) + 20'(b0_x2r); b0_a0i = 20'(b0_x0i) + 20'(b0_x2i);
  b0_a1r = 20'(b0_x0r) - 20'(b0_x2r); b0_a1i = 20'(b0_x0i) - 20'(b0_x2i);
  b0_b0r = 20'(b0_x1r) + 20'(b0_x3r); b0_b0i = 20'(b0_x1i) + 20'(b0_x3i);
  b0_b1r = 20'(b0_x1r) - 20'(b0_x3r); b0_b1i = 20'(b0_x1i) - 20'(b0_x3i);
  b0_y0r = (21'(s0a1_a0r) + 21'(s0a1_b0r) + 21'sd1) >>> 1;
  b0_y0i = (21'(s0a1_a0i) + 21'(s0a1_b0i) + 21'sd1) >>> 1;
  b0_y2r = (21'(s0a1_a0r) - 21'(s0a1_b0r) + 21'sd1) >>> 1;
  b0_y2i = (21'(s0a1_a0i) - 21'(s0a1_b0i) + 21'sd1) >>> 1;
  if (!s0a1_inv) begin
   b0_y1r = (21'(s0a1_a1r) + 21'(s0a1_b1i) + 21'sd1) >>> 1;
   b0_y1i = (21'(s0a1_a1i) - 21'(s0a1_b1r) + 21'sd1) >>> 1;
   b0_y3r = (21'(s0a1_a1r) - 21'(s0a1_b1i) + 21'sd1) >>> 1;
   b0_y3i = (21'(s0a1_a1i) + 21'(s0a1_b1r) + 21'sd1) >>> 1;
  end else begin
   b0_y1r = (21'(s0a1_a1r) - 21'(s0a1_b1i) + 21'sd1) >>> 1;
   b0_y1i = (21'(s0a1_a1i) + 21'(s0a1_b1r) + 21'sd1) >>> 1;
   b0_y3r = (21'(s0a1_a1r) + 21'(s0a1_b1i) + 21'sd1) >>> 1;
   b0_y3i = (21'(s0a1_a1i) - 21'(s0a1_b1r) + 21'sd1) >>> 1;
  end
 end

 // Combinational Stage-1a (4:1 mux + 1st add/sub) and Stage-1b (2nd add/sub)
 logic signed [17:0] b1_x0r, b1_x0i, b1_x1r, b1_x1i, b1_x2r, b1_x2i, b1_x3r, b1_x3i;
 logic signed [19:0] b1_a0r, b1_a0i, b1_a1r, b1_a1i, b1_b0r, b1_b0i, b1_b1r, b1_b1i;
 logic signed [20:0] b1_y0r, b1_y0i, b1_y1r, b1_y1i, b1_y2r, b1_y2i, b1_y3r, b1_y3i;
 always_comb begin
  case (s1_g)
   2'd0: begin
    b1_x0r=s0_r[0];  b1_x0i=s0_i[0];  b1_x1r=s0_r[1];  b1_x1i=s0_i[1];
    b1_x2r=s0_r[2];  b1_x2i=s0_i[2];  b1_x3r=s0_r[3];  b1_x3i=s0_i[3];
   end
   2'd1: begin
    b1_x0r=s0_r[4];  b1_x0i=s0_i[4];  b1_x1r=s0_r[5];  b1_x1i=s0_i[5];
    b1_x2r=s0_r[6];  b1_x2i=s0_i[6];  b1_x3r=s0_r[7];  b1_x3i=s0_i[7];
   end
   2'd2: begin
    b1_x0r=s0_r[8];  b1_x0i=s0_i[8];  b1_x1r=s0_r[9];  b1_x1i=s0_i[9];
    b1_x2r=s0_r[10]; b1_x2i=s0_i[10]; b1_x3r=s0_r[11]; b1_x3i=s0_i[11];
   end
   default: begin
    b1_x0r=s0_r[12]; b1_x0i=s0_i[12]; b1_x1r=s0_r[13]; b1_x1i=s0_i[13];
    b1_x2r=s0_r[14]; b1_x2i=s0_i[14]; b1_x3r=s0_r[15]; b1_x3i=s0_i[15];
   end
  endcase
  b1_a0r = 20'(b1_x0r) + 20'(b1_x2r); b1_a0i = 20'(b1_x0i) + 20'(b1_x2i);
  b1_a1r = 20'(b1_x0r) - 20'(b1_x2r); b1_a1i = 20'(b1_x0i) - 20'(b1_x2i);
  b1_b0r = 20'(b1_x1r) + 20'(b1_x3r); b1_b0i = 20'(b1_x1i) + 20'(b1_x3i);
  b1_b1r = 20'(b1_x1r) - 20'(b1_x3r); b1_b1i = 20'(b1_x1i) - 20'(b1_x3i);
  b1_y0r = (21'(s1b_a0r) + 21'(s1b_b0r) + 21'sd1) >>> 1;
  b1_y0i = (21'(s1b_a0i) + 21'(s1b_b0i) + 21'sd1) >>> 1;
  b1_y2r = (21'(s1b_a0r) - 21'(s1b_b0r) + 21'sd1) >>> 1;
  b1_y2i = (21'(s1b_a0i) - 21'(s1b_b0i) + 21'sd1) >>> 1;
  if (!s1b_inv) begin
   b1_y1r = (21'(s1b_a1r) + 21'(s1b_b1i) + 21'sd1) >>> 1;
   b1_y1i = (21'(s1b_a1i) - 21'(s1b_b1r) + 21'sd1) >>> 1;
   b1_y3r = (21'(s1b_a1r) - 21'(s1b_b1i) + 21'sd1) >>> 1;
   b1_y3i = (21'(s1b_a1i) + 21'(s1b_b1r) + 21'sd1) >>> 1;
  end else begin
   b1_y1r = (21'(s1b_a1r) - 21'(s1b_b1i) + 21'sd1) >>> 1;
   b1_y1i = (21'(s1b_a1i) + 21'(s1b_b1r) + 21'sd1) >>> 1;
   b1_y3r = (21'(s1b_a1r) + 21'(s1b_b1i) + 21'sd1) >>> 1;
   b1_y3i = (21'(s1b_a1i) - 21'(s1b_b1r) + 21'sd1) >>> 1;
  end
 end

 // Unconditional DSP pipeline registers (no reset on DSP multipliers!)
 always_ff @(posedge clk) begin
  p1rr <= s0b_y1r * s0b_w1r; p1ii <= s0b_y1i * s0b_w1i;
  p1ri <= s0b_y1r * s0b_w1i; p1ir <= s0b_y1i * s0b_w1r;
  p2rr <= s0b_y2r * s0b_w2r; p2ii <= s0b_y2i * s0b_w2i;
  p2ri <= s0b_y2r * s0b_w2i; p2ir <= s0b_y2i * s0b_w2r;
  p3rr <= s0b_y3r * s0b_w3r; p3ii <= s0b_y3i * s0b_w3i;
  p3ri <= s0b_y3r * s0b_w3i; p3ir <= s0b_y3i * s0b_w3r;
 end

 // Control + Datapath
 always_ff @(posedge clk) begin
  if (reset) begin
   cd_cnt     <= 3'd0;
   s0a_active <= 1'b0; s0a_k <= 2'd0; s0a_inv <= 1'b0;
   s0a1_v     <= 1'b0; s0a1_k <= 2'd0; s0a1_inv <= 1'b0;
   s0b_v      <= 1'b0; s0b_k <= 2'd0; s0b_inv <= 1'b0;
   s0c_v      <= 1'b0; s0c_k <= 2'd0; s0c_inv <= 1'b0;
   s1_active  <= 1'b0; s1_g  <= 2'd0; s1_inv  <= 1'b0;
   s1b_v      <= 1'b0; s1b_g <= 2'd0; s1b_inv <= 1'b0;
   out_valid  <= 1'b0;
  end else begin
   out_valid <= 1'b0;
   if (cd_cnt != 3'd0) cd_cnt <= cd_cnt - 3'd1;

   // Launch new FFT (8-cycle initiation interval: cd_cnt 7->0)
   if (in_valid && ready) begin
    for (int i = 0; i < 16; i++) begin
     a_r[i] <= in_xr[i];
     a_i[i] <= in_xi[i];
    end
    s0a_active <= 1'b1;
    s0a_k      <= 2'd0;
    s0a_inv    <= in_inverse;
    cd_cnt     <= 3'd7;
   end else if (s0a_active) begin
    if (s0a_k == 2'd3) s0a_active <= 1'b0;
    else               s0a_k <= s0a_k + 2'd1;
   end

   // S0a -> S0a1
   s0a1_v   <= s0a_active;
   s0a1_k   <= s0a_k;
   s0a1_inv <= s0a_inv;
   if (s0a_active) begin
    s0a1_a0r <= b0_a0r; s0a1_a0i <= b0_a0i;
    s0a1_a1r <= b0_a1r; s0a1_a1i <= b0_a1i;
    s0a1_b0r <= b0_b0r; s0a1_b0i <= b0_b0i;
    s0a1_b1r <= b0_b1r; s0a1_b1i <= b0_b1i;
   end

   // S0a1 -> S0b
   s0b_v   <= s0a1_v;
   s0b_k   <= s0a1_k;
   s0b_inv <= s0a1_inv;
   if (s0a1_v) begin
    s0b_y0r <= sat18_21(b0_y0r); s0b_y0i <= sat18_21(b0_y0i);
    s0b_y1r <= sat18_21(b0_y1r); s0b_y1i <= sat18_21(b0_y1i);
    s0b_y2r <= sat18_21(b0_y2r); s0b_y2i <= sat18_21(b0_y2i);
    s0b_y3r <= sat18_21(b0_y3r); s0b_y3i <= sat18_21(b0_y3i);
    s0b_w1r <= tw_r({2'd0, s0a1_k});
    s0b_w1i <= tw_i({2'd0, s0a1_k}, s0a1_inv);
    s0b_w2r <= tw_r({1'd0, s0a1_k, 1'b0});
    s0b_w2i <= tw_i({1'd0, s0a1_k, 1'b0}, s0a1_inv);
    s0b_w3r <= tw_r(4'({2'd0, s0a1_k} + {1'd0, s0a1_k, 1'b0}));
    s0b_w3i <= tw_i(4'({2'd0, s0a1_k} + {1'd0, s0a1_k, 1'b0}), s0a1_inv);
   end

   // S0b -> S0c
   s0c_v   <= s0b_v;
   s0c_k   <= s0b_k;
   s0c_inv <= s0b_inv;
   s0c_y0r <= s0b_y0r;
   s0c_y0i <= s0b_y0i;

   // S0c -> s0_r/s0_i
   if (s0c_v) begin
    logic signed [35:0] t1r, t1i, t2r, t2i, t3r, t3i;
    t1r = (36'(p1rr) - 36'(p1ii) + 36'sd8192) >>> 14;
    t1i = (36'(p1ri) + 36'(p1ir) + 36'sd8192) >>> 14;
    t2r = (36'(p2rr) - 36'(p2ii) + 36'sd8192) >>> 14;
    t2i = (36'(p2ri) + 36'(p2ir) + 36'sd8192) >>> 14;
    t3r = (36'(p3rr) - 36'(p3ii) + 36'sd8192) >>> 14;
    t3i = (36'(p3ri) + 36'(p3ir) + 36'sd8192) >>> 14;
    s0_r[{2'd0, s0c_k}]       <= s0c_y0r;
    s0_i[{2'd0, s0c_k}]       <= s0c_y0i;
    s0_r[{2'd1, s0c_k}]       <= sat18_36(t1r);
    s0_i[{2'd1, s0c_k}]       <= sat18_36(t1i);
    s0_r[{2'd2, s0c_k}]       <= sat18_36(t2r);
    s0_i[{2'd2, s0c_k}]       <= sat18_36(t2i);
    s0_r[{2'd3, s0c_k}]       <= sat18_36(t3r);
    s0_i[{2'd3, s0c_k}]       <= sat18_36(t3i);
    if (s0c_k == 2'd3) begin
     s1_active <= 1'b1;
     s1_g      <= 2'd0;
     s1_inv    <= s0c_inv;
    end
   end

   // Stage 1a -> Stage 1b
   s1b_v   <= s1_active;
   s1b_g   <= s1_g;
   s1b_inv <= s1_inv;
   if (s1_active) begin
    s1b_a0r <= b1_a0r; s1b_a0i <= b1_a0i;
    s1b_a1r <= b1_a1r; s1b_a1i <= b1_a1i;
    s1b_b0r <= b1_b0r; s1b_b0i <= b1_b0i;
    s1b_b1r <= b1_b1r; s1b_b1i <= b1_b1i;
    if (s1_g == 2'd3) s1_active <= 1'b0;
    else              s1_g <= s1_g + 2'd1;
   end

   // Stage 1b -> digit-reversed output
   if (s1b_v) begin
    out_xr[{2'd0, s1b_g}] <= sat18_21(b1_y0r);
    out_xi[{2'd0, s1b_g}] <= sat18_21(b1_y0i);
    out_xr[{2'd1, s1b_g}] <= sat18_21(b1_y1r);
    out_xi[{2'd1, s1b_g}] <= sat18_21(b1_y1i);
    out_xr[{2'd2, s1b_g}] <= sat18_21(b1_y2r);
    out_xi[{2'd2, s1b_g}] <= sat18_21(b1_y2i);
    out_xr[{2'd3, s1b_g}] <= sat18_21(b1_y3r);
    out_xi[{2'd3, s1b_g}] <= sat18_21(b1_y3i);
    if (s1b_g == 2'd3) out_valid <= 1'b1;
   end
  end
 end
endmodule
