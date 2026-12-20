// Active-line 3-row rolling YIQ buffer + zero-ringing Shadow-Weighted 5x3
// Patch-NLM (Y) + Joint-Luma-Gated 5x3 C-NR (I/Q, horizontal stride 4) +
// 13-tap De-Halo + 13-tap Luma-Guided Joint Bilateral Chroma (#5) +
// YIQ->RGB8 output matrix. Zero DDR; 80 MHz clk I/O + 240 MHz fast_clk
// 1-lane serial compute engine (1:3 phase-aligned core_pll clocks).
//
// Each active pixel is time-folded across 14 fast_clk cycles (800*14 + 2400
// S_BWD + ~220 overhead = ~13,820 fast clocks = ~4,607 core clocks < 5,084
// core clocks/line = ~10% real-time headroom; >1,100 fast clk margin at -2% CLV):
//   - S_BWD runs at 3 fast_clk/px (= 800 core clocks) with 1-op/cycle 240 MHz
//     stages and 3 shared blend_q5 DSPs.
//   - S_RUN collapses all 14 active Y/C bilateral taps into ONE serial lane
//     (3 multipliers, 1 weight engine, 3 cap8_abs13, 4 smooth121_8, 1-M20K sr_y
//     + 2-M20K sr_iq).
//   - S4/S5 normalization shares ONE 10x5 + ONE 21x16 multiplier across Y/I/Q.
//   - 13-tap De-Halo + 13-tap JB-Chroma (#5) share 2-M20K circular dh_mem,
//     1-tap/clk serial min/max + 1-lane JB-Chroma, 1 shared 5x5 multiplier,
//     and 1 shared 22x14 + 13x6 multiplier for JB norm/blend.
//   - S7 YIQ->RGB8 + S_PREFILL calibration share ONE registered 14x14 DSP.
// Every 240 MHz stage is cleanly pipelined (<=2-3 LUT levels, DSP-to-FF,
// registered pipe_en_f) for clean 0.000 ns TNS timing closure.
// 100% bit-exact (0-LSB diff) vs the original 80 MHz unrolled implementation.
module ntsc_yiq_dnr_preview #(parameter bit USE_LINE_SETUP = 0, parameter bit OUTPUT_YCBCR10 = 0)(
 input logic clk,
 input wire  fast_clk,
 input logic reset, setup_75,
 input logic in_setup = 1'b1,
 input logic [8:0] luma_gain_q8 = 9'd256, chroma_gain_q8 = 9'd256,
 input logic [1:0] dnr_y_mode, dnr_c_mode,
 input logic [1:0] dehalo_mode = 2'd0,
 input logic [1:0] cti_mode = 2'd0,
 output logic [1:0] dnr_y_applied, dnr_c_applied,
 output logic [1:0] dehalo_applied,
 output logic [1:0] cti_applied,
 output logic ire0_applied,
 input logic in_valid, output wire in_ready,
 input logic signed [26:0] in_y_iq, in_i_iq, in_q_iq,
 input logic in_luma_good, in_good, in_field_known, in_parity,
 input logic [63:0] in_field_start, in_line_index,
 input logic [8:0] in_slot, input logic [9:0] in_pixel,
 output logic out_valid, input logic out_ready,
 output logic [23:0] out_rgb,
 output logic [29:0] out_ycbcr10,
 output logic out_good, out_colour_good, out_parity,
 output logic [63:0] out_field_start, out_line_index,
 output logic [9:0] out_x, output logic [8:0] out_y,
 output logic line_rejected,
 output wire drain_idle
);
 // ---------------------------------------------------------------------------
 // Helpers
 // ---------------------------------------------------------------------------
 function automatic logic signed [11:0] q12_to_q4(input logic signed [26:0] v);
  logic signed [26:0] r;
  r = (v + 27'sd128) >>> 8;
  if (r > 27'sd2047) q12_to_q4 = 12'sd2047;
  else if (r < -27'sd2048) q12_to_q4 = -12'sd2048;
  else q12_to_q4 = r[11:0];
 endfunction

 function automatic logic [11:0] abs13(input logic signed [12:0] v);
  logic signed [12:0] m;
  m = v[12] ? -v : v;
  abs13 = m[11:0];
 endfunction

 function automatic logic [7:0] cap8_abs13(input logic signed [12:0] v);
  logic [11:0] a;
  a = abs13(v);
  cap8_abs13 = (a >= 12'd255) ? 8'd255 : a[7:0];
 endfunction

 function automatic logic [7:0] smooth121_8(input logic [7:0] a, b, c);
  logic [9:0] s;
  s = 10'(a) + (10'(b) << 1) + 10'(c) + 10'd2;
  smooth121_8 = s[9:2];
 endfunction

 function automatic logic [4:0] jb_gauss_lut(input logic [3:0] idx);
  case (idx)
   4'd0:  jb_gauss_lut = 5'd16;
   4'd1:  jb_gauss_lut = 5'd15;
   4'd2:  jb_gauss_lut = 5'd14;
   4'd3:  jb_gauss_lut = 5'd11;
   4'd4:  jb_gauss_lut = 5'd8;
   4'd5:  jb_gauss_lut = 5'd6;
   4'd6:  jb_gauss_lut = 5'd4;
   4'd7:  jb_gauss_lut = 5'd2;
   4'd8:  jb_gauss_lut = 5'd1;
   4'd9:  jb_gauss_lut = 5'd1;
   default: jb_gauss_lut = 5'd0;
  endcase
 endfunction

 function automatic logic [4:0] clamp16(input logic signed [13:0] v);
  if (v <= 14'sd0) clamp16 = 5'd0;
  else if (v >= 14'sd16) clamp16 = 5'd16;
  else clamp16 = v[4:0];
 endfunction

 function automatic logic signed [11:0] clamp12(input logic signed [13:0] v);
  if (v > 14'sd2047) clamp12 = 12'sd2047;
  else if (v < -14'sd2048) clamp12 = -12'sd2048;
  else clamp12 = v[11:0];
 endfunction

 function automatic logic signed [12:0] clamp13(input logic signed [14:0] v);
  if (v > 15'sd4095) clamp13 = 13'sd4095;
  else if (v < -15'sd4096) clamp13 = -13'sd4096;
  else clamp13 = v[12:0];
 endfunction

 function automatic logic signed [12:0] q8_to_q5(input logic signed [15:0] v);
  logic signed [16:0] r;
  r = (17'(v) + 17'sd4) >>> 3;
  if (r > 17'sd4095) q8_to_q5 = 13'sd4095;
  else if (r < -17'sd4096) q8_to_q5 = -13'sd4096;
  else q8_to_q5 = r[12:0];
 endfunction

 function automatic logic signed [15:0] iir_step_q8(
  input logic signed [15:0] state_q8,
  input logic signed [15:0] target_q8,
  input logic [2:0] alpha_q4
 );
  logic signed [16:0] d, res;
  logic signed [19:0] prod;
  d = 17'(target_q8) - 17'(state_q8);
  case (alpha_q4)
   3'd1: prod = 20'(d);
   3'd2: prod = 20'(d) <<< 1;
   3'd3: prod = (20'(d) <<< 1) + 20'(d);
   3'd4: prod = 20'(d) <<< 2;
   default: prod = 20'sd0;
  endcase
  res = 17'(state_q8) + 17'((prod + 20'sd8) >>> 4);
  if (res > 17'sd32767) iir_step_q8 = 16'sd32767;
  else if (res < -17'sd32768) iir_step_q8 = -16'sd32768;
  else iir_step_q8 = res[15:0];
 endfunction

 // Split iir_step_q8 helper for 240 MHz: part 1 computes (alpha * (target - state) + 8) >>> 4
 function automatic logic signed [16:0] iir_delta_q8(
  input logic signed [15:0] state_q8,
  input logic signed [15:0] target_q8,
  input logic [2:0] alpha_q4
 );
  logic signed [16:0] d;
  logic signed [19:0] prod;
  d = 17'(target_q8) - 17'(state_q8);
  case (alpha_q4)
   3'd1: prod = 20'(d);
   3'd2: prod = 20'(d) <<< 1;
   3'd3: prod = (20'(d) <<< 1) + 20'(d);
   3'd4: prod = 20'(d) <<< 2;
   default: prod = 20'sd0;
  endcase
  iir_delta_q8 = 17'((prod + 20'sd8) >>> 4);
 endfunction

 function automatic logic signed [15:0] clamp16s(input logic signed [16:0] res);
  if (res > 17'sd32767) clamp16s = 16'sd32767;
  else if (res < -17'sd32768) clamp16s = -16'sd32768;
  else clamp16s = res[15:0];
 endfunction

 function automatic logic [3:0] bayer4x4(input logic [1:0] y2, input logic [1:0] x2);
  case ({y2, x2})
   4'h0: bayer4x4 = 4'd0;  4'h1: bayer4x4 = 4'd8;  4'h2: bayer4x4 = 4'd2;  4'h3: bayer4x4 = 4'd10;
   4'h4: bayer4x4 = 4'd12; 4'h5: bayer4x4 = 4'd4;  4'h6: bayer4x4 = 4'd14; 4'h7: bayer4x4 = 4'd6;
   4'h8: bayer4x4 = 4'd3;  4'h9: bayer4x4 = 4'd11; 4'hA: bayer4x4 = 4'd1;  4'hB: bayer4x4 = 4'd9;
   4'hC: bayer4x4 = 4'd15; 4'hD: bayer4x4 = 4'd7;  4'hE: bayer4x4 = 4'd13; default: bayer4x4 = 4'd5;
  endcase
 endfunction

 function automatic logic [9:0] clamp10_s28(input logic signed [27:0] s);
  if (s <= 28'sd0)         clamp10_s28 = 10'd0;
  else if (s >= 28'sd1023) clamp10_s28 = 10'd1023;
  else                     clamp10_s28 = s[9:0];
 endfunction

 function automatic logic [7:0] clamp8_dither(input logic signed [27:0] v, input logic [3:0] b);
  logic signed [13:0] s;
  s = 14'((v + $signed({14'd0, b, 10'd512})) >>> 14);
  if (s <= 14'sd0) clamp8_dither = 8'd0;
  else if (s >= 14'sd255) clamp8_dither = 8'd255;
  else clamp8_dither = s[7:0];
 endfunction

 function automatic logic [1:0] next_bank(input logic [1:0] b);
  next_bank = b + 2'd1;
 endfunction

 function automatic logic [6:0] mul_sp_14ph(input logic [3:0] ph, input logic [4:0] rw);
  logic [6:0] r;
  r = {2'd0, rw};
  case (ph)
   4'd0, 4'd2, 4'd11, 4'd13: mul_sp_14ph = r;
   4'd1, 4'd12:              mul_sp_14ph = r << 1;
   4'd3, 4'd5, 4'd8, 4'd10:  mul_sp_14ph = (r << 1) + r;
   4'd6, 4'd7:               mul_sp_14ph = r << 2;
   default:                  mul_sp_14ph = (r << 2) + (r << 1);
  endcase
 endfunction

 function automatic logic [6:0] mul_sp_c_14ph(input logic [3:0] ph, input logic [4:0] rw);
  logic [6:0] r;
  r = {2'd0, rw};
  if (ph <= 4'd2 || ph >= 4'd11) mul_sp_c_14ph = (r << 1) + r;
  else                           mul_sp_c_14ph = r << 2;
 endfunction

 function automatic logic signed [11:0] core_dark_ch(
  input logic signed [11:0] c_val,
  input logic [4:0] keep5
 );
  logic signed [17:0] acc;
  if (keep5 >= 5'd16) return c_val;
  acc = (keep5[0] ? 18'(c_val)         : 18'sd0)
      + (keep5[1] ? (18'(c_val) <<< 1) : 18'sd0)
      + (keep5[2] ? (18'(c_val) <<< 2) : 18'sd0)
      + (keep5[3] ? (18'(c_val) <<< 3) : 18'sd0)
      + 18'sd8;
  return 12'(acc >>> 4);
 endfunction

 function automatic logic [37:0] pick_bank(
  input logic [1:0] b, input logic [37:0] d0, d1, d2, d3
 );
  case (b)
   2'd0: pick_bank = d0;
   2'd1: pick_bank = d1;
   2'd2: pick_bank = d2;
   default: pick_bank = d3;
  endcase
 endfunction

 // ---------------------------------------------------------------------------
 // Reciprocal ROMs (240 MHz fast_clk, 1 M20K each)
 // ---------------------------------------------------------------------------
 (* ramstyle = "M20K" *) logic [12:0] jb_recip_rom [0:511];
 initial begin
  for (int i = 0; i < 512; i++) begin
   if (i < 16) jb_recip_rom[i] = 13'd4096;
   else        jb_recip_rom[i] = 13'(65536 / i);
  end
 end

 (* ramstyle = "M20K" *) logic [9:0] recip_rom [0:511];
 initial begin
  for (int i = 0; i < 512; i++) begin
   if (i == 0) recip_rom[i] = 10'd0;
   else begin
    int val;
    val = (65536 + i) / (2 * i + 1);
    recip_rom[i] = (val > 1023) ? 10'd1023 : val[9:0];
   end
  end
 end

 // ---------------------------------------------------------------------------
 // M20K Line & Window Memories (ALL single-clock fast_clk!)
 // ---------------------------------------------------------------------------
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank0 [0:799];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank1 [0:799];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank2 [0:799];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank3 [0:799];
 (* ramstyle = "M20K, no_rw_check" *) logic [38:0] iir_fwd [0:2047];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] iir_v   [0:799];
 (* ramstyle = "M20K, no_rw_check" *) logic [38:0] sr_y_mem [0:31];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] sr_iq_lo [0:31];
 (* ramstyle = "M20K, no_rw_check" *) logic [36:0] sr_iq_hi [0:31];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] dh_mem_lo [0:15];
 (* ramstyle = "M20K, no_rw_check" *) logic [11:0] dh_mem_hi [0:15];

 // ===========================================================================
 // SECTION 1: 80 MHz (clk) Input Capture, Forward IIR, Job Dispatch & Output
 // ===========================================================================
 logic collecting;
 logic [9:0] expected_pixel;
 logic [8:0] cap_slot;
 logic cap_parity, cap_setup;
 logic [63:0] cap_field_id, cap_line_id;

 logic have_prev, have_cur;
 logic [1:0] bank_prev, bank_cur, bank_wr;
 logic [8:0] cur_slot;
 logic cur_parity, cur_setup;
 logic [63:0] cur_field_id, cur_line_id;
 logic flush_after_emit, clear_after_emit;

 // Active job metadata (written on 80 MHz clk while job_busy_80==0, captured into fast_clk regs at S_IDLE!)
 logic [1:0] e_top_bank, e_mid_bank, e_bot_bank;
 logic [8:0] e_slot;
 logic e_parity, e_setup;
 logic [63:0] e_field_id, e_line_id;
 logic [1:0] y_mode_active, c_mode_active, dehalo_mode_active, cti_mode_active;
 logic [8:0] e_luma_gain, e_chroma_gain;
 logic [1:0] bwd_bank_job;
 logic bwd_first_line_job, bwd_launch_prefill_job, job_is_bwd;

 assign dnr_y_applied = y_mode_active;
 assign dnr_c_applied = c_mode_active;
 assign dehalo_applied = dehalo_mode_active;
 assign cti_applied = cti_mode_active;
 assign ire0_applied = ~e_setup;

 // 80 MHz <-> 240 MHz synchronous toggle bridges
 logic job_busy_80;
 logic job_start_tog_80, job_done_tog_80;
 logic job_start_tog_240, job_done_tog_240;

 logic w80_tog, w240_tog;
 logic [1:0]  w80_bank;
 logic [9:0]  w80_addr;
 logic [37:0] w80_word;

 logic f80_tog, f240_tog;
 logic [10:0] f80_wa;
 logic [38:0] f80_wd;

 logic out_tog_240, out_tog_80, out_tog_80_f;
 logic [23:0] out_xfer_rgb;
 logic [29:0] out_xfer_ycbcr;
 logic out_xfer_good, out_xfer_cgood;
 logic [9:0] out_xfer_x;

 wire emit_busy = job_busy_80;
 wire eligible = in_field_known && in_slot >= 9'd21 && in_slot < 9'd261;
 wire pre_flush_req = !collecting && have_cur &&
                      in_valid && in_pixel == 10'd0 && eligible &&
                      (in_field_start != cur_field_id || in_parity != cur_parity ||
                       in_slot != cur_slot + 9'd1);
 wire need_pre_flush = pre_flush_req && !emit_busy && !out_valid;
 wire end_of_line_wait = collecting && in_valid && in_pixel == 10'd909 && (emit_busy || out_valid);

 assign in_ready = !reset && !flush_after_emit && !clear_after_emit &&
                   !pre_flush_req && !end_of_line_wait;
 wire accepted = in_valid && in_ready;
 wire matches_line = eligible && in_slot == cap_slot && in_parity == cap_parity &&
                     in_field_start == cap_field_id && in_line_index == cap_line_id &&
                     in_pixel == expected_pixel;

 wire signed [11:0] wr_y_q4 = q12_to_q4(in_y_iq);
 wire signed [11:0] wr_i_q4 = q12_to_q4(in_i_iq);
 wire signed [11:0] wr_q_q4 = q12_to_q4(in_q_iq);
 wire [37:0] wr_word = {in_luma_good, in_good, wr_y_q4, wr_i_q4, wr_q_q4};
 wire wr_en = accepted && collecting && matches_line && in_pixel >= 10'd113 && in_pixel <= 10'd909;
 wire [9:0] wr_addr = in_pixel - 10'd113;

 // 80 MHz Forward IIR preset parameters
 logic [2:0] iir_a_c_80, iir_a_y_80;
 logic [11:0] iir_ty_c_80, iir_ty_y_80;
 logic [12:0] iir_tc_c_80;
 always_comb begin
  case (c_mode_active)
   2'd1: begin iir_a_c_80 = 3'd3; iir_tc_c_80 = 13'd64;  iir_ty_c_80 = 12'd72; end
   2'd2: begin iir_a_c_80 = 3'd2; iir_tc_c_80 = 13'd88;  iir_ty_c_80 = 12'd80; end
   2'd3: begin iir_a_c_80 = 3'd1; iir_tc_c_80 = 13'd120; iir_ty_c_80 = 12'd96; end
   default: begin iir_a_c_80 = 3'd0; iir_tc_c_80 = 13'd0; iir_ty_c_80 = 12'd0; end
  endcase
  case (y_mode_active)
   2'd2: begin iir_a_y_80 = 3'd4; iir_ty_y_80 = 12'd32; end
   2'd3: begin iir_a_y_80 = 3'd3; iir_ty_y_80 = 12'd45; end
   default: begin iir_a_y_80 = 3'd0; iir_ty_y_80 = 12'd0; end
  endcase
 end
 wire iir_enabled = (c_mode_active != 2'd0) || (y_mode_active >= 2'd2);

 logic signed [15:0] fwd_y_q8, fwd_i_q8, fwd_q_q8;
 logic signed [11:0] fwd_prev_y;
 logic fwd_prev_lg, fwd_prev_cg;

 always_ff @(posedge clk) begin
  if (reset) begin
   collecting <= 1'b0;
   expected_pixel <= 10'd0;
   cap_slot <= 9'd0; cap_parity <= 1'b0; cap_setup <= 1'b1; cap_field_id <= 64'd0; cap_line_id <= 64'd0;
   have_prev <= 1'b0; have_cur <= 1'b0;
   bank_prev <= 2'd0; bank_cur <= 2'd0; bank_wr <= 2'd0;
   cur_slot <= 9'd0; cur_parity <= 1'b0; cur_setup <= 1'b1; cur_field_id <= 64'd0; cur_line_id <= 64'd0;
   flush_after_emit <= 1'b0; clear_after_emit <= 1'b0;
   e_top_bank <= 2'd0; e_mid_bank <= 2'd0; e_bot_bank <= 2'd0;
   e_slot <= 9'd0; e_parity <= 1'b0; e_setup <= 1'b1; e_field_id <= 64'd0; e_line_id <= 64'd0;
   e_luma_gain <= 9'd256; e_chroma_gain <= 9'd256;
   y_mode_active <= 2'd0; c_mode_active <= 2'd0; dehalo_mode_active <= 2'd0; cti_mode_active <= 2'd0;
   bwd_bank_job <= 2'd0; bwd_first_line_job <= 1'b0; bwd_launch_prefill_job <= 1'b0; job_is_bwd <= 1'b0;
   job_busy_80 <= 1'b0; job_start_tog_80 <= 1'b0; job_done_tog_80 <= 1'b0;
   w80_tog <= 1'b0; w80_bank <= 2'd0; w80_addr <= 10'd0; w80_word <= 38'd0;
   f80_tog <= 1'b0; f80_wa <= 11'd0; f80_wd <= 39'd0;
   fwd_y_q8 <= 16'sd0; fwd_i_q8 <= 16'sd0; fwd_q_q8 <= 16'sd0;
   fwd_prev_y <= 12'sd0; fwd_prev_lg <= 1'b0; fwd_prev_cg <= 1'b0;
   out_tog_80 <= 1'b0;
   out_valid <= 1'b0; out_rgb <= 24'd0; out_ycbcr10 <= {10'd0, 10'd512, 10'd512}; out_good <= 1'b0; out_colour_good <= 1'b0;
   out_parity <= 1'b0; out_field_start <= 64'd0; out_line_index <= 64'd0;
   out_x <= 10'd0; out_y <= 9'd0; line_rejected <= 1'b0;
  end else begin
   line_rejected <= 1'b0;

   if (wr_en) begin
    w80_bank <= bank_wr;
    w80_addr <= wr_addr;
    w80_word <= wr_word;
    w80_tog  <= ~w80_tog;
   end

   if (wr_en && iir_enabled) begin
    logic signed [15:0] fy_n, fi_n, fq_n;
    logic signed [11:0] fy_q4, fi_q4, fq_q4;
    logic [11:0] dy_f, dy_fy;
    logic [12:0] dc_f;
    logic ok_fc, ok_fy;
    if (wr_addr == 10'd0) begin
     fy_n = {wr_y_q4, 4'b0};
     fi_n = {wr_i_q4, 4'b0};
     fq_n = {wr_q_q4, 4'b0};
    end else begin
     fy_q4 = 12'((fwd_y_q8 + 16'sd8) >>> 4);
     fi_q4 = 12'((fwd_i_q8 + 16'sd8) >>> 4);
     fq_q4 = 12'((fwd_q_q8 + 16'sd8) >>> 4);
     dy_f  = abs13(13'(wr_y_q4) - 13'(fwd_prev_y));
     dc_f  = {1'b0, abs13(13'(wr_i_q4) - 13'(fi_q4))} +
             {1'b0, abs13(13'(wr_q_q4) - 13'(fq_q4))};
     ok_fc = (c_mode_active != 2'd0) && in_luma_good && in_good &&
             fwd_prev_lg && fwd_prev_cg && (dy_f <= iir_ty_c_80) && (dc_f <= iir_tc_c_80);
     fi_n  = ok_fc ? iir_step_q8(fwd_i_q8, {wr_i_q4, 4'b0}, iir_a_c_80) : {wr_i_q4, 4'b0};
     fq_n  = ok_fc ? iir_step_q8(fwd_q_q8, {wr_q_q4, 4'b0}, iir_a_c_80) : {wr_q_q4, 4'b0};
     dy_fy = abs13(13'(wr_y_q4) - 13'(fy_q4));
     ok_fy = (y_mode_active >= 2'd2) && in_luma_good && fwd_prev_lg &&
             (dy_f <= iir_ty_y_80) && (dy_fy <= iir_ty_y_80);
     fy_n  = ok_fy ? iir_step_q8(fwd_y_q8, {wr_y_q4, 4'b0}, iir_a_y_80) : {wr_y_q4, 4'b0};
    end
    fwd_y_q8 <= fy_n; fwd_i_q8 <= fi_n; fwd_q_q8 <= fq_n;
    fwd_prev_y <= wr_y_q4; fwd_prev_lg <= in_luma_good; fwd_prev_cg <= in_good;
    f80_wa <= {bank_wr[0], wr_addr};
    f80_wd <= {q8_to_q5(fy_n), q8_to_q5(fi_n), q8_to_q5(fq_n)};
    f80_tog <= ~f80_tog;
   end

   if (!out_valid || out_ready) begin
    if (out_tog_240 != out_tog_80) begin
     out_valid       <= 1'b1;
     out_rgb         <= out_xfer_rgb;
     out_ycbcr10     <= out_xfer_ycbcr;
     out_good        <= out_xfer_good;
     out_colour_good <= out_xfer_cgood;
     out_parity      <= e_parity;
     out_field_start <= e_field_id;
     out_line_index  <= e_line_id;
     out_x           <= out_xfer_x;
     out_y           <= 9'((e_slot - 9'd21) * 9'd2);
     out_tog_80      <= out_tog_240;
    end else begin
     out_valid <= 1'b0;
    end
   end

   if (job_done_tog_240 != job_done_tog_80) begin
    job_done_tog_80 <= job_done_tog_240;
    if (flush_after_emit) begin
     e_top_bank <= bank_prev; e_mid_bank <= bank_cur; e_bot_bank <= bank_cur;
     e_slot <= cur_slot; e_parity <= cur_parity; e_setup <= cur_setup;
     e_field_id <= cur_field_id; e_line_id <= cur_line_id;
     e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
     flush_after_emit <= 1'b0; clear_after_emit <= 1'b1;
     job_is_bwd <= 1'b0;
     job_start_tog_80 <= ~job_start_tog_80;
    end else if (clear_after_emit) begin
     have_cur <= 1'b0; have_prev <= 1'b0; clear_after_emit <= 1'b0; job_busy_80 <= 1'b0;
    end else begin
     job_busy_80 <= 1'b0;
    end
   end

   if (!have_cur && !collecting && !emit_busy && !out_valid) begin
    y_mode_active <= dnr_y_mode; c_mode_active <= dnr_c_mode;
    dehalo_mode_active <= dehalo_mode; cti_mode_active <= cti_mode;
    e_setup <= setup_75;
   end

   if (need_pre_flush) begin
    e_top_bank <= have_prev ? bank_prev : bank_cur;
    e_mid_bank <= bank_cur; e_bot_bank <= bank_cur;
    e_slot <= cur_slot; e_parity <= cur_parity; e_setup <= cur_setup;
    e_field_id <= cur_field_id; e_line_id <= cur_line_id;
    e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
    clear_after_emit <= 1'b1; flush_after_emit <= 1'b0;
    job_is_bwd <= 1'b0; job_busy_80 <= 1'b1;
    job_start_tog_80 <= ~job_start_tog_80;
   end

   if (accepted) begin
    if (in_pixel == 10'd0) begin
     if (collecting) line_rejected <= 1'b1;
     collecting <= eligible; expected_pixel <= 10'd1;
     cap_slot <= in_slot; cap_parity <= in_parity;
     cap_setup <= USE_LINE_SETUP ? in_setup : setup_75;
     cap_field_id <= in_field_start; cap_line_id <= in_line_index;
     if (eligible && !have_cur && !emit_busy && !out_valid) begin
      y_mode_active <= dnr_y_mode; c_mode_active <= dnr_c_mode;
      dehalo_mode_active <= dehalo_mode; cti_mode_active <= cti_mode;
     end
    end else if (collecting) begin
     if (!matches_line) begin
      collecting <= 1'b0; line_rejected <= 1'b1;
     end else if (in_pixel == 10'd909) begin
      collecting <= 1'b0;
      if (!have_cur) begin
       bank_cur <= bank_wr; cur_slot <= cap_slot; cur_parity <= cap_parity;
       cur_setup <= cap_setup; cur_field_id <= cap_field_id; cur_line_id <= cap_line_id;
       bank_wr <= next_bank(bank_wr);
       if (cap_slot == 9'd260) begin
        have_cur <= 1'b1; have_prev <= 1'b0;
        e_top_bank <= bank_wr; e_mid_bank <= bank_wr; e_bot_bank <= bank_wr;
        e_slot <= cap_slot; e_parity <= cap_parity; e_setup <= cap_setup;
        e_field_id <= cap_field_id; e_line_id <= cap_line_id;
        e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
        clear_after_emit <= 1'b1; flush_after_emit <= 1'b0;
        bwd_bank_job <= bank_wr; bwd_first_line_job <= 1'b1; bwd_launch_prefill_job <= 1'b1;
        job_is_bwd <= iir_enabled; job_busy_80 <= 1'b1;
        job_start_tog_80 <= ~job_start_tog_80;
       end else begin
        have_cur <= 1'b1; have_prev <= 1'b0;
        if (iir_enabled) begin
         bwd_bank_job <= bank_wr; bwd_first_line_job <= 1'b1; bwd_launch_prefill_job <= 1'b0;
         job_is_bwd <= 1'b1; job_busy_80 <= 1'b1;
         job_start_tog_80 <= ~job_start_tog_80;
        end
       end
      end else begin
       e_top_bank <= have_prev ? bank_prev : bank_cur;
       e_mid_bank <= bank_cur; e_bot_bank <= bank_wr;
       e_slot <= cur_slot; e_parity <= cur_parity; e_setup <= cur_setup;
       e_field_id <= cur_field_id; e_line_id <= cur_line_id;
       e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
       have_prev <= 1'b1; bank_prev <= bank_cur; bank_cur <= bank_wr; bank_wr <= next_bank(bank_wr);
       cur_slot <= cap_slot; cur_parity <= cap_parity; cur_setup <= cap_setup;
       cur_field_id <= cap_field_id; cur_line_id <= cap_line_id;
       flush_after_emit <= (cap_slot == 9'd260); clear_after_emit <= 1'b0;
       bwd_bank_job <= bank_wr; bwd_first_line_job <= 1'b0; bwd_launch_prefill_job <= 1'b1;
       job_is_bwd <= iir_enabled; job_busy_80 <= 1'b1;
       job_start_tog_80 <= ~job_start_tog_80;
      end
     end else begin
      expected_pixel <= expected_pixel + 10'd1;
     end
    end
   end
  end
 end

 // ===========================================================================
 // SECTION 2: 240 MHz (fast_clk) 1-Lane Serial Processing Engine
 // ===========================================================================
 logic reset_f;
 always_ff @(posedge fast_clk) reset_f <= reset;

 typedef enum logic [2:0] {
  S_IDLE    = 3'd0,
  S_BWD     = 3'd1,
  S_PREFILL = 3'd2,
  S_RUN     = 3'd3,
  S_DRAIN   = 3'd4
 } emit_state_t;

 emit_state_t emit_state;

 // Fast-clock registered copies of job metadata (eliminates ALL 80->240 skew on datapaths!)
 logic [1:0] f_top_bank, f_mid_bank, f_bot_bank, f_bwd_bank;
 logic [8:0] f_slot;
 logic f_parity, f_setup, f_bwd_first, f_bwd_launch_pre;
 logic [1:0] f_y_mode, f_c_mode, f_dh_mode, f_cti_mode;
 logic [8:0] f_luma_gain, f_chroma_gain;

 // Fast-clock registered preset tables (decoded once at S_IDLE job launch!)
 logic [2:0] f_iir_a_c, f_iir_a_y;
 logic [11:0] f_iir_ty_c, f_iir_ty_y;
 logic [12:0] f_iir_tc_c;
 logic [4:0] f_iir_bl_c, f_iir_av_c;
 logic signed [12:0] f_Ty_md, f_Tc_md, f_Ty_diff, f_Tc_diff, f_Tyc;
 logic [4:0] f_Sy_md, f_Sc_md, f_Sy_diff, f_Sc_diff;
 logic [1:0] f_rsh_y, f_rsh_c;
 logic [4:0] f_dhb_str5, f_jb_str_m;
 logic [8:0] f_dhb_cap_q4;

 // Registered stall gate: s7_bayer_v && s7_bayer_ch==2 is 1 cycle BEFORE emit!
 // Instead of gating 5000+ FFs combinationally from out_tog_240!=out_tog_80_f,
 // use a 1-entry skid register (s7_skid_v) right before out_xfer -> pipe_en_f_r is a PURE FF!
 logic s7_skid_v;
 logic [23:0] s7_skid_rgb;
 logic [29:0] s7_skid_ycbcr;
 logic s7_skid_lg, s7_skid_cg;
 logic [9:0] s7_skid_x;
 logic pipe_en_f;
 wire out_buf_full_f = (out_tog_240 != out_tog_80_f);

 // ---------------------------------------------------------------------------
 // 2A. S_BWD @ 240 MHz: 3 fast_clk/px (= 800 core clocks, 1-op/cycle stages!)
 // ---------------------------------------------------------------------------
 logic [2:0] bwd_warmup_cnt;
 logic bwd_rd_done;
 logic [1:0] bwd_ph; // 0, 1, 2
 logic [9:0] bwd_x;

 // Stage B0: M20K output register (separates M20K access from arithmetic!)
 logic b0_v, b0_first_px, b0_second_px, b0_last;
 logic [9:0] b0_x;
 logic b0r_v, b0r_first_px, b0r_second_px, b0r_last;
 logic [9:0] b0r_x;
 logic [37:0] b0r_raw;
 logic [38:0] b0r_fwd;
 logic [39:0] b0r_vword;

 // 3-cycle IIR feedback loop: B1A (sub+abs) -> B1B (gate+iir_delta) -> B1C (update bwd_q8!)
 logic b1a_v, b1a_first_px, b1a_last, b1a_lg, b1a_cg;
 logic [9:0] b1a_x;
 logic signed [11:0] b1a_raw_y, b1a_raw_i, b1a_raw_q;
 logic [11:0] b1a_dy_b, b1a_dy_by, b1a_di_b, b1a_dq_b, b1a_hd1, b1a_hd2;
 logic [38:0] b1a_fwd;
 logic [39:0] b1a_vword;

 logic b1b_v, b1b_first_px, b1b_last, b1b_lg, b1b_cg, b1b_ok_bc, b1b_ok_by;
 logic [9:0] b1b_x;
 logic signed [11:0] b1b_raw_y, b1b_raw_i, b1b_raw_q;
 logic signed [16:0] b1b_dy_q8, b1b_di_q8, b1b_dq_q8;
 logic [11:0] b1b_hd_y;
 logic [38:0] b1b_fwd;
 logic [39:0] b1b_vword;

 logic signed [15:0] bwd_y_q8, bwd_i_q8, bwd_q_q8;
 logic signed [11:0] bwd_prev_y, bwd_prev2_y;
 logic bwd_prev_lg, bwd_prev2_lg, bwd_prev_cg;

 // Feed-forward B1C (q8_to_q5 + vd_y) -> B1D (sym + bl_y_eff) -> B2 (DSP in reg) -> B2M (DSP out reg)
 logic b1c_v, b1c_last, b1c_lg, b1c_cg, b1c_v_lg, b1c_v_cg;
 logic [9:0] b1c_x;
 logic signed [11:0] b1c_raw_y, b1c_raw_i, b1c_raw_q, b1c_v_y;
 logic signed [15:0] b1c_by_q8, b1c_bi_q8, b1c_bq_q8;
 logic [11:0] b1c_hd_y;
 logic signed [12:0] b1c_ef_y, b1c_ef_i, b1c_ef_q, b1c_v_i, b1c_v_q;

 logic b1d_v, b1d_last, b1d_lg, b1d_cg, b1d_v_lg, b1d_v_cg;
 logic [9:0] b1d_x;
 logic signed [11:0] b1d_raw_y, b1d_raw_i, b1d_raw_q, b1d_v_y;
 logic signed [12:0] b1d_ef_y, b1d_ef_i, b1d_ef_q, b1d_eb_y, b1d_eb_i, b1d_eb_q, b1d_v_i, b1d_v_q;
 logic [11:0] b1d_vh_y;

 // B2: 2 phases (ph=0: Y & I blend, ph=1: Q blend) with ZERO-MUX REGISTERED DSP inputs!
 logic b2_v, b2_ph, b2_last, b2_lg, b2_cg, b2_v_lg, b2_v_cg;
 logic [9:0] b2_x;
 logic signed [11:0] b2_raw_y, b2_raw_i, b2_raw_q, b2_v_y;
 logic signed [13:0] b2_dy_in_r, b2_dc_in_r, b2_dq_hold_r;
 logic [4:0] b2_bl_y_eff;
 logic signed [12:0] b2_v_i, b2_v_q;

 // B2M: pure DSP output register!
 logic b2m_v, b2m_ph, b2m_last, b2m_lg, b2m_cg, b2m_v_lg, b2m_v_cg;
 logic [9:0] b2m_x;
 logic signed [11:0] b2m_raw_y, b2m_raw_i, b2m_raw_q, b2m_v_y;
 logic signed [12:0] b2m_v_i, b2m_v_q;
 (* multstyle = "dsp" *) logic signed [19:0] b2_prod_y, b2_prod_c;

 // B2P: finish horizontal blend -> reg ih/qh -> B3A0 (abs diffs) -> B3A1 (ok_vc + DSP in reg) -> B3M (DSP out reg) -> B3B -> B3W (M20K wr reg)
 logic b2p_v, b2p_last, b2p_lg, b2p_cg, b2p_v_lg, b2p_v_cg;
 logic [9:0] b2p_x;
 logic signed [11:0] b2p_raw_y, b2p_raw_i, b2p_raw_q, b2p_v_y, b2p_y_out;
 logic signed [12:0] b2p_ih, b2p_qh, b2p_v_i, b2p_v_q;

 logic b3a0_v, b3a0_last, b3a0_lg, b3a0_cg, b3a0_v_lg, b3a0_v_cg;
 logic [9:0] b3a0_x;
 logic signed [11:0] b3a0_raw_y, b3a0_raw_i, b3a0_raw_q, b3a0_y_out;
 logic signed [12:0] b3a0_ih, b3a0_qh, b3a0_v_i, b3a0_v_q;
 logic [11:0] b3a0_dy_vc, b3a0_di_vc, b3a0_dq_vc;

 logic b3a1_v, b3a1_ph, b3a1_last, b3a1_lg, b3a1_cg, b3a1_ok_vc;
 logic [9:0] b3a1_x;
 logic signed [11:0] b3a1_raw_y, b3a1_raw_i, b3a1_raw_q, b3a1_y_out;
 logic signed [12:0] b3a1_ih, b3a1_qh, b3a1_v_i, b3a1_v_q;
 logic signed [13:0] b3a1_dc_in_r, b3a1_dq_hold_r;

 logic b3m_v, b3m_ph, b3m_last, b3m_lg, b3m_cg, b3m_ok_vc;
 logic [9:0] b3m_x;
 logic signed [11:0] b3m_raw_y, b3m_raw_i, b3m_raw_q, b3m_y_out;
 logic signed [12:0] b3m_ih, b3m_qh, b3m_v_i, b3m_v_q;
 (* multstyle = "dsp" *) logic signed [19:0] b3_prod_c;

 logic b3b_v, b3b_last, b3b_lg, b3b_cg;
 logic [9:0] b3b_x;
 logic signed [11:0] b3b_raw_y, b3b_raw_i, b3b_raw_q, b3b_y_out;
 logic signed [12:0] b3b_iv_n, b3b_qv_n;

 // B3W: registered M20K write data (0 logic before M20K write port!)
 logic b3w_v, b3w_last;
 logic [9:0]  b3w_wa;
 logic [37:0] b3w_wd;
 logic [39:0] b3w_v_wd;

 wire bwd_we = !reset_f && pipe_en_f && (emit_state == S_BWD) && b3w_v;
 wire bwd_rd_en = !reset_f && pipe_en_f && (emit_state == S_BWD) && (bwd_warmup_cnt == 3'd0) && !bwd_rd_done && (bwd_ph == 2'd0);

 wire w240_fire = !reset_f && (w80_tog != w240_tog);
 wire f240_fire = !reset_f && (f80_tog != f240_tog);
 wire b0_we = (w240_fire && w80_bank == 2'd0) || (bwd_we && f_bwd_bank == 2'd0);
 wire b1_we = (w240_fire && w80_bank == 2'd1) || (bwd_we && f_bwd_bank == 2'd1);
 wire b2_we = (w240_fire && w80_bank == 2'd2) || (bwd_we && f_bwd_bank == 2'd2);
 wire b3_we = (w240_fire && w80_bank == 2'd3) || (bwd_we && f_bwd_bank == 2'd3);
 wire [9:0]  b0_wa = (w240_fire && w80_bank == 2'd0) ? w80_addr : b3w_wa;
 wire [9:0]  b1_wa = (w240_fire && w80_bank == 2'd1) ? w80_addr : b3w_wa;
 wire [9:0]  b2_wa = (w240_fire && w80_bank == 2'd2) ? w80_addr : b3w_wa;
 wire [9:0]  b3_wa = (w240_fire && w80_bank == 2'd3) ? w80_addr : b3w_wa;
 wire [37:0] b0_wd = (w240_fire && w80_bank == 2'd0) ? w80_word : b3w_wd;
 wire [37:0] b1_wd = (w240_fire && w80_bank == 2'd1) ? w80_word : b3w_wd;
 wire [37:0] b2_wd = (w240_fire && w80_bank == 2'd2) ? w80_word : b3w_wd;
 wire [37:0] b3_wd = (w240_fire && w80_bank == 2'd3) ? w80_word : b3w_wd;

 logic [9:0] rd_addr;
 logic rd_en;
 logic [37:0] b0_q, b1_q, b2_q, b3_q;
 logic [38:0] iir_fwd_q;
 logic [39:0] iir_v_q;

 always_ff @(posedge fast_clk) begin
  if (b0_we) bank0[b0_wa] <= b0_wd;
  if (b1_we) bank1[b1_wa] <= b1_wd;
  if (b2_we) bank2[b2_wa] <= b2_wd;
  if (b3_we) bank3[b3_wa] <= b3_wd;
  if (rd_en) begin
   b0_q <= bank0[rd_addr];
   b1_q <= bank1[rd_addr];
   b2_q <= bank2[rd_addr];
   b3_q <= bank3[rd_addr];
  end
  if (f240_fire) iir_fwd[f80_wa] <= f80_wd;
  if (bwd_rd_en) iir_fwd_q <= iir_fwd[{f_bwd_bank[0], bwd_x}];
  if (bwd_we)    iir_v[b3w_wa] <= b3w_v_wd;
  if (bwd_rd_en) iir_v_q <= iir_v[bwd_x];
 end

 wire [37:0] top_rd_word = pick_bank(f_top_bank, b0_q, b1_q, b2_q, b3_q);
 wire [37:0] mid_rd_word = pick_bank(f_mid_bank, b0_q, b1_q, b2_q, b3_q);
 wire [37:0] bot_rd_word = pick_bank(f_bot_bank, b0_q, b1_q, b2_q, b3_q);
 wire [37:0] bwd_rd_word = pick_bank(f_bwd_bank, b0_q, b1_q, b2_q, b3_q);

 // ---------------------------------------------------------------------------
 // 2B. S_PREFILL & S_RUN (14 fast_clk/px, 1-Lane Serial + 1-M20K sr_y + 2-M20K sr_iq)
 // ---------------------------------------------------------------------------
 logic [12:0] wy_top [0:5], wy_mid [0:5], wy_bot [0:5];
 logic [38:0] in_y15, in_y16;
 logic [38:0] sr_y_q;
 logic [4:0]  iq_wp;
 logic [74:0] iq_tap16_r, iq_center_r, iq_col_r;
 logic [37:0] iq_rd_lo_q;
 logic [36:0] iq_rd_hi_q;

 // S_PREFILL counter (0..55):
 //   cnt 1..7:   cal DSP inputs -> cnt 2..8: DSP prod -> cnt 3..9: cal_cy..cal_cqb!
 //   cnt 4..18:  15 shifts into sr_y_mem/sr_iq
 //   cnt 18..23: read sr_y_mem[4..9] -> wy[0..5] (arrives cnt 19..24)
 //   cnt 24..37: NLM warmup pass 1 (14 cycles: diff_r on cnt, cap8+shift on cnt+1 -> completes cnt 38!)
 //   cnt 38:     shift #16 (m=15)
 //   cnt 39..52: NLM warmup pass 2 (14 cycles: diff_r on cnt, cap8+shift on cnt+1 -> completes cnt 53!)
 //   cnt 53:     shift #17 (m=16) + enter S_RUN!
 logic [5:0] prefill_cnt;
 logic [9:0] run_x;
 logic [3:0] run_ph;
 logic [7:0] drain_cnt;

 wire [38:0] y_wr_pack = {
  top_rd_word[37], top_rd_word[35:24],
  mid_rd_word[37], mid_rd_word[35:24],
  bot_rd_word[37], bot_rd_word[35:24]
 };
 wire [74:0] iq_wr_pack = {
  top_rd_word[36], top_rd_word[23:0],
  mid_rd_word[36], mid_rd_word[23:0],
  bot_rd_word[36], bot_rd_word[23:0]
 };
 wire [74:0] iq_rd_pack = {iq_rd_lo_q, iq_rd_hi_q};

 wire sr_shift_en = !reset_f && pipe_en_f && (
  (emit_state == S_PREFILL && (
   (prefill_cnt >= 6'd4 && prefill_cnt <= 6'd18) ||
   (prefill_cnt == 6'd38) || (prefill_cnt == 6'd53)
  )) ||
  (emit_state == S_RUN && run_ph == 4'd13 && run_x < 10'd796)
 );

 always_comb begin
  rd_en = 1'b0;
  rd_addr = 10'd0;
  if (!reset_f && pipe_en_f) begin
   if (bwd_rd_en) begin
    rd_en = 1'b1;
    rd_addr = bwd_x;
   end else if (emit_state == S_PREFILL && prefill_cnt >= 6'd3 && prefill_cnt <= 6'd17) begin
    rd_en = 1'b1;
    rd_addr = (prefill_cnt <= 6'd11) ? 10'd0 : {4'd0, prefill_cnt - 6'd11};
   end else if (emit_state == S_PREFILL && prefill_cnt == 6'd37) begin
    rd_en = 1'b1;
    rd_addr = 10'd7;
   end else if (emit_state == S_PREFILL && prefill_cnt == 6'd52) begin
    rd_en = 1'b1;
    rd_addr = 10'd8;
   end else if (emit_state == S_RUN && run_ph == 4'd12) begin
    rd_en = 1'b1;
    rd_addr = (run_x + 10'd9 > 10'd796) ? 10'd796 : (run_x + 10'd9);
   end
  end
 end

 logic [4:0] sry_raddr;
 logic sry_ren;
 always_comb begin
  sry_ren = 1'b0;
  sry_raddr = 5'd0;
  if (!reset_f && pipe_en_f) begin
   if (emit_state == S_PREFILL) begin
    if (prefill_cnt >= 6'd18 && prefill_cnt <= 6'd23) begin
     sry_ren = 1'b1; sry_raddr = prefill_cnt[4:0] - 5'd14; // items 4..9
    end else if (prefill_cnt == 6'd37) begin
     sry_ren = 1'b1; sry_raddr = 5'd10; // item 10 -> shifts into wy[5] at cnt=38
    end else if (prefill_cnt == 6'd50) begin
     sry_ren = 1'b1; sry_raddr = 5'd0;  // m=0 -> arrives cnt=51 for cy_col0
    end else if (prefill_cnt == 6'd51) begin
     sry_ren = 1'b1; sry_raddr = 5'd1;  // m=1 -> arrives cnt=52 for cy_col0
    end else if (prefill_cnt == 6'd52) begin
     sry_ren = 1'b1; sry_raddr = 5'd11; // item 11 -> shifts into wy[5] at cnt=53
    end else if (prefill_cnt == 6'd53) begin
     sry_ren = 1'b1; sry_raddr = 5'd3;  // m=3 -> arrives S_RUN ph=0 for cy_col4
    end
   end else if (emit_state == S_RUN) begin
    case (run_ph)
     4'd0: begin sry_ren = 1'b1; sry_raddr = iq_wp - 5'd13; end // m=4
     4'd1: begin sry_ren = 1'b1; sry_raddr = iq_wp - 5'd12; end // m=5
     4'd4: begin sry_ren = 1'b1; sry_raddr = iq_wp - 5'd6;  end // m=11
     4'd5: begin sry_ren = 1'b1; sry_raddr = iq_wp - 5'd5;  end // m=12
     4'd6: begin sry_ren = 1'b1; sry_raddr = iq_wp - 5'd4;  end // m=13
     4'd9: begin
      sry_ren = 1'b1;
      sry_raddr = (run_x < 10'd796) ? (iq_wp - 5'd16) : (iq_wp - 5'd17);
     end
     4'd10: begin
      sry_ren = 1'b1;
      sry_raddr = (run_x < 10'd796) ? (iq_wp - 5'd15) : (iq_wp - 5'd16);
     end
     4'd12: begin
      sry_ren = 1'b1;
      sry_raddr = iq_wp - 5'd5;
     end
     4'd13: begin
      sry_ren = 1'b1;
      sry_raddr = (run_x < 10'd796) ? (iq_wp - 5'd13) : (iq_wp - 5'd14);
     end
     default: ;
    endcase
   end
  end
 end

 logic [4:0] iq_raddr;
 logic iq_ren;
 always_comb begin
  iq_ren = 1'b0;
  iq_raddr = 5'd0;
  if (!reset_f && pipe_en_f) begin
   if (emit_state == S_PREFILL) begin
    if (prefill_cnt == 6'd51) begin
     iq_ren = 1'b1; iq_raddr = 5'd8; // m=8 (center) -> arrives cnt=52
    end else if (prefill_cnt == 6'd52) begin
     iq_ren = 1'b1; iq_raddr = 5'd0; // m=0 -> arrives cnt=53
    end
   end else if (emit_state == S_RUN) begin
    case (run_ph)
     4'd1: begin iq_ren = 1'b1; iq_raddr = iq_wp - 5'd13; end // m=4
     4'd6: begin iq_ren = 1'b1; iq_raddr = iq_wp - 5'd5;  end // m=12
     4'd11: begin
      iq_ren = 1'b1;
      iq_raddr = (run_x < 10'd796) ? (iq_wp - 5'd16) : (iq_wp - 5'd17);
     end
     4'd12: begin
      iq_ren = 1'b1;
      iq_raddr = (run_x < 10'd796) ? (iq_wp - 5'd8) : (iq_wp - 5'd9);
     end
     default: ;
    endcase
   end
  end
 end

 always_ff @(posedge fast_clk) begin
  if (sr_shift_en) begin
   sr_y_mem[iq_wp] <= y_wr_pack;
   sr_iq_lo[iq_wp] <= iq_wr_pack[74:37];
   sr_iq_hi[iq_wp] <= iq_wr_pack[36:0];
  end
  if (sry_ren) sr_y_q <= sr_y_mem[sry_raddr];
  if (iq_ren) begin
   iq_rd_lo_q <= sr_iq_lo[iq_raddr];
   iq_rd_hi_q <= sr_iq_hi[iq_raddr];
  end
 end

 logic signed [13:0] cy_acc_t, cy_acc_m, cy_acc_b;
 logic signed [11:0] cy_cur_t, cy_cur_m, cy_cur_b;
 logic [2:0] clg_cur;
 logic signed [11:0] cy_col0_next_t, cy_col0_next_m, cy_col0_next_b;
 logic [2:0] clg_col0_next;

 wire c_lg_s0 = wy_mid[2][12];
 wire c_cg_s0 = iq_center_r[49];
 wire signed [11:0] c_y_s0 = $signed(wy_mid[2][11:0]);
 wire signed [11:0] c_i_s0 = $signed(iq_center_r[48:37]);
 wire signed [11:0] c_q_s0 = $signed(iq_center_r[36:25]);
 wire signed [11:0] c_yv_s0 = 12'((14'($signed(wy_top[2][11:0])) +
                                   14'($signed(wy_bot[2][11:0])) + 14'sd1) >>> 1);
 wire signed [11:0] c_yh_s0 = 12'((14'($signed(wy_mid[1][11:0])) + (14'(c_y_s0) <<< 1) +
                                   14'($signed(wy_mid[3][11:0])) + 14'sd2) >>> 2);

 // Per-pixel Shadow/FlatY setup (shallow 1-op/cycle stages across ph=0..6, registered DSP!)
 //   ph=0: y_lp_r, gv_r, gh1_r, gh2_r
 //   ph=1: spread_r, sh_r
 //   ph=2: eff_shy_r
 //   ph=3: sh_m1_a/b, sh_m2_a/b (Ty/Tc inputs)
 //   ph=4: sh_p1_r, sh_p2_r (Ty/Tc DSP out); sh_m1_a/b, sh_m2_a/b (Sy/Sc inputs)
 //   ph=5: Ty_r, Tc_r READY! sh_p1_r, sh_p2_r (Sy/Sc DSP out)
 //   ph=6: Sy_r, Sc_r READY!
 logic signed [11:0] y_lp_r;
 logic [11:0] gv_r, gh1_r, gh2_r, spread_r;
 logic [4:0] sh_r, eff_shy_r;
 logic signed [12:0] sh_m1_b, sh_m2_b;
 (* multstyle = "dsp" *) logic signed [18:0] sh_p1_r, sh_p2_r;
 logic signed [12:0] Ty_r, Tc_r;
 logic [4:0] Sy_r, Sc_r;

 // 1-Lane Serial Tap Selection (S0A)
 logic [12:0] tap_y_s0;
 logic [24:0] tap_iq_s0;
 logic tap_clg_s0;
 logic signed [11:0] tap_cy_s0;
 always_comb begin
  case (run_ph)
   4'd0:  begin tap_y_s0 = wy_top[0]; tap_iq_s0 = iq_col_r[74:50];    tap_clg_s0 = clg_cur[2]; tap_cy_s0 = cy_cur_t; end
   4'd1:  begin tap_y_s0 = wy_mid[0]; tap_iq_s0 = iq_col_r[49:25];    tap_clg_s0 = clg_cur[1]; tap_cy_s0 = cy_cur_m; end
   4'd2:  begin tap_y_s0 = wy_bot[0]; tap_iq_s0 = iq_col_r[24:0];     tap_clg_s0 = clg_cur[0]; tap_cy_s0 = cy_cur_b; end
   4'd3:  begin tap_y_s0 = wy_top[1]; tap_iq_s0 = iq_col_r[74:50];    tap_clg_s0 = clg_cur[2]; tap_cy_s0 = cy_cur_t; end
   4'd4:  begin tap_y_s0 = wy_mid[1]; tap_iq_s0 = iq_col_r[49:25];    tap_clg_s0 = clg_cur[1]; tap_cy_s0 = cy_cur_m; end
   4'd5:  begin tap_y_s0 = wy_bot[1]; tap_iq_s0 = iq_col_r[24:0];     tap_clg_s0 = clg_cur[0]; tap_cy_s0 = cy_cur_b; end
   4'd6:  begin tap_y_s0 = wy_top[2]; tap_iq_s0 = iq_center_r[74:50]; tap_clg_s0 = clg_cur[2]; tap_cy_s0 = cy_cur_t; end
   4'd7:  begin tap_y_s0 = wy_bot[2]; tap_iq_s0 = iq_center_r[24:0];  tap_clg_s0 = clg_cur[0]; tap_cy_s0 = cy_cur_b; end
   4'd8:  begin tap_y_s0 = wy_top[3]; tap_iq_s0 = iq_col_r[74:50];    tap_clg_s0 = clg_cur[2]; tap_cy_s0 = cy_cur_t; end
   4'd9:  begin tap_y_s0 = wy_mid[3]; tap_iq_s0 = iq_col_r[49:25];    tap_clg_s0 = clg_cur[1]; tap_cy_s0 = cy_cur_m; end
   4'd10: begin tap_y_s0 = wy_bot[3]; tap_iq_s0 = iq_col_r[24:0];     tap_clg_s0 = clg_cur[0]; tap_cy_s0 = cy_cur_b; end
   4'd11: begin tap_y_s0 = wy_top[4]; tap_iq_s0 = iq_tap16_r[74:50];  tap_clg_s0 = clg_cur[2]; tap_cy_s0 = cy_cur_t; end
   4'd12: begin tap_y_s0 = wy_mid[4]; tap_iq_s0 = iq_tap16_r[49:25];  tap_clg_s0 = clg_cur[1]; tap_cy_s0 = cy_cur_m; end
   default: begin tap_y_s0 = wy_bot[4]; tap_iq_s0 = iq_tap16_r[24:0]; tap_clg_s0 = clg_cur[0]; tap_cy_s0 = cy_cur_b; end
  endcase
 end

 // Pipelined 1-Lane Systolic Patch-NLM (#7):
 //   Cycle 0 (S0A): mux + sub13 -> nlm_diff_r[0..2] (<= 2 LUT levels!)
 //   Cycle 1 (S0B): cap8_abs13(nlm_diff_r) -> nlm_d + shift history + select smooth121 inputs!
 logic [7:0] nlm_tm_h [0:4][0:1], nlm_mb_h [0:4][0:1];
 logic [7:0] nlm_bm_h [0:4][0:1], nlm_mt_h [0:4][0:1];
 logic [7:0] nlm_d1_h [0:2][0:2];
 logic [7:0] nlm_d2_h [0:2][0:3];
 logic [7:0] nlm_d1_now_r [0:2], nlm_d2_now_r [0:2];
 logic signed [12:0] nlm_diff_r [0:2];
 logic nlm_s0b_shift;
 logic [3:0] nlm_s0b_ph;

 logic [3:0] nlm_warm_ph;
 wire nlm_warmup_pass1 = (emit_state == S_PREFILL) && (prefill_cnt >= 6'd24 && prefill_cnt <= 6'd37);
 wire nlm_warmup_pass2 = (emit_state == S_PREFILL) && (prefill_cnt >= 6'd39 && prefill_cnt <= 6'd52);
 wire nlm_eval_en = nlm_warmup_pass1 || nlm_warmup_pass2 || (emit_state == S_RUN);
 wire [3:0] nlm_eval_ph = (emit_state == S_RUN) ? run_ph : nlm_warm_ph;

 logic signed [11:0] nlm_sA [0:2], nlm_rA [0:2];
 always_comb begin
  for (int m = 0; m < 3; m++) begin nlm_sA[m] = 12'sd0; nlm_rA[m] = 12'sd0; end
  case (nlm_eval_ph)
   4'd0:  begin nlm_sA[0] = $signed(wy_top[1][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[1][11:0]); nlm_rA[1] = $signed(wy_bot[3][11:0]); end
   4'd1:  begin nlm_sA[0] = $signed(wy_top[5][11:0]); nlm_rA[0] = $signed(wy_top[3][11:0]); nlm_sA[1] = $signed(wy_mid[5][11:0]); nlm_rA[1] = $signed(wy_mid[3][11:0]); nlm_sA[2] = $signed(wy_bot[5][11:0]); nlm_rA[2] = $signed(wy_bot[3][11:0]); end
   4'd2:  begin nlm_sA[0] = $signed(wy_bot[1][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[1][11:0]); nlm_rA[1] = $signed(wy_top[3][11:0]); end
   4'd3:  begin nlm_sA[0] = $signed(wy_top[2][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[2][11:0]); nlm_rA[1] = $signed(wy_bot[3][11:0]); end
   4'd4:  begin nlm_sA[0] = $signed(wy_top[4][11:0]); nlm_rA[0] = $signed(wy_top[3][11:0]); nlm_sA[1] = $signed(wy_mid[4][11:0]); nlm_rA[1] = $signed(wy_mid[3][11:0]); nlm_sA[2] = $signed(wy_bot[4][11:0]); nlm_rA[2] = $signed(wy_bot[3][11:0]); end
   4'd5:  begin nlm_sA[0] = $signed(wy_bot[2][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[2][11:0]); nlm_rA[1] = $signed(wy_top[3][11:0]); end
   4'd6:  begin nlm_sA[0] = $signed(wy_top[3][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[3][11:0]); nlm_rA[1] = $signed(wy_bot[3][11:0]); end
   4'd7:  begin nlm_sA[0] = $signed(wy_bot[3][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[3][11:0]); nlm_rA[1] = $signed(wy_top[3][11:0]); end
   4'd8:  begin nlm_sA[0] = $signed(wy_top[4][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[4][11:0]); nlm_rA[1] = $signed(wy_bot[3][11:0]); end
   4'd10: begin nlm_sA[0] = $signed(wy_bot[4][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[4][11:0]); nlm_rA[1] = $signed(wy_top[3][11:0]); end
   4'd11: begin nlm_sA[0] = $signed(wy_top[5][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[5][11:0]); nlm_rA[1] = $signed(wy_bot[3][11:0]); end
   4'd13: begin nlm_sA[0] = $signed(wy_bot[5][11:0]); nlm_rA[0] = $signed(wy_mid[3][11:0]); nlm_sA[1] = $signed(wy_mid[5][11:0]); nlm_rA[1] = $signed(wy_top[3][11:0]); end
   default: ;
  endcase
 end

 // 240 MHz 1-Lane S_RUN pipeline: S0B -> S0C -> S0D -> S0E -> S1 -> S2 -> S3
 //   Tap 0 timing alignment:
 //     run_ph==0 (posedge): S0B latched (tap 0); y_lp_r/gv/gh1/gh2 latched
 //     run_ph==1 (posedge): S0C latched (tap 0: nlm_d + smooth inputs); spread_r/sh_r latched
 //     run_ph==2 (posedge): S0D latched (tap 0: h0/h1/h2); eff_shy_r latched
 //     run_ph==3 (posedge): S0E latched (tap 0: pdist); sh_m1/m2 Ty/Tc inputs latched
 //     run_ph==4 (posedge): S0F latched (tap 0: hold 1 cyc); sh_p1/p2 Ty/Tc DSP out latched
 //     run_ph==5 (posedge): Ty_r/Tc_r latched! WAIT: S0F reads Ty_r/Tc_r ON run_ph==5? No, Ty_r latched at posedge 5 -> valid DURING run_ph==6!
 //     CHECK THAT!!
 //       posedge 0: y_lp_r, gv_r, gh1_r, gh2_r | s0b (tap 0)
 //       posedge 1: spread_r, sh_r             | s0c (tap 0)
 //       posedge 2: eff_shy_r                  | s0d (tap 0)
 //       posedge 3: sh_m1/m2 (Ty/Tc inputs)    | s0e (tap 0)
 //       posedge 4: sh_p1/p2 (Ty/Tc DSP)       | s0f (tap 0) -> WAIT: let's compute Ty_r/Tc_r directly at posedge 4 (only 1 add after DSP? No, keep DSP->FF!)
 //       Even cleaner: compute y_lp/gv/gh at ph=0 -> spread/sh at ph=1 -> eff_shy at ph=2 -> DSP out at ph=3 (mux->DSP? No, sh_r->DSP is 1 reg->DSP, only 2ns!)
 //       WAIT A SECOND! Look at eff_shy_r -> sh_p1_r:
 //         On ph=2 (posedge): eff_shy_r & sh_r are BOTH REGISTERED! And f_Ty_diff / f_Tc_diff are REGISTERED!
 //         So on ph=3: `eff_shy_r * f_Ty_diff` is ALREADY **PURE FF -> DSP -> FF**!! We DON'T need a separate input-register cycle `ph=3`!
 //       CHECK THAT!!
 //         posedge 0: y_lp_r, gv_r, gh1_r, gh2_r | s0b (tap 0: dy/dyc/di/dq, nlm_diff_r)
 //         posedge 1: spread_r, sh_r             | s0c (tap 0: ady/adyc/cd, nlm_d + smooth inputs)
 //         posedge 2: eff_shy_r                  | s0d (tap 0: h0/h1/h2)
 //         posedge 3: sh_p1_r <= eff_shy_r * f_Ty_diff (PURE FF->DSP->FF!), sh_p2_r <= sh_r * f_Tc_diff | s0e (tap 0: pdist!)
 //         posedge 4: Ty_r <= f_Ty_md + (sh_p1_r>>>4), Tc_r <= f_Tc_md + (sh_p2_r>>>4); sh_p1_r <= eff_shy_r * f_Sy_diff, sh_p2_r <= sh_r * f_Sc_diff! | s0f (tap 0: 1-cycle align!)
 //         posedge 5: Sy_r, Sc_r latched! | s0g (tap 0: rw0_y, rw0_c using REGISTERED Ty_r, Tc_r!)
 //         posedge 6:                     | s1  (tap 0: wy, wc = mul_sp_14ph(rw0)!)
 //       CHECK TAP 13 (last tap of pixel x):
 //         tap 13 enters s0g on run_ph == (5 + 13) % 14 = run_ph == 4 of pixel x+1!
 //         At run_ph == 4 of pixel x+1: Ty_r, Tc_r STILL hold pixel x's values (overwritten at posedge 4!) -> EXACT!
 //         And Sy_r, Sc_r STILL hold pixel x's values (overwritten at posedge 5!) -> latched into s0g_Sy/Sc on s0f_ph==13 (at posedge 4 of pixel x+1!) -> EXACT!!
 logic s0b_v, s0b_y_lg, s0b_c_ok, s0b_is_mid;
 logic [3:0] s0b_ph;
 logic [9:0] s0b_x;
 logic s0b_lg, s0b_cg;
 logic signed [11:0] s0b_cy, s0b_ci, s0b_cq, s0b_yv;
 logic signed [12:0] s0b_dy, s0b_dyc, s0b_di, s0b_dq;

 logic s0c_v, s0c_y_lg, s0c_c_ok, s0c_is_mid;
 logic [3:0] s0c_ph;
 logic [9:0] s0c_x;
 logic s0c_lg, s0c_cg;
 logic signed [11:0] s0c_cy, s0c_ci, s0c_cq, s0c_yv;
 logic [11:0] s0c_ady, s0c_adyc;
 logic [12:0] s0c_cd;
 logic signed [8:0] s0c_dy;
 logic signed [9:0] s0c_di, s0c_dq;
 logic [7:0] s0c_sm_a0, s0c_sm_b0, s0c_sm_c0;
 logic [7:0] s0c_sm_a1, s0c_sm_b1, s0c_sm_c1;
 logic [7:0] s0c_sm_a2, s0c_sm_b2, s0c_sm_c2;

 logic s0d_v, s0d_y_lg, s0d_c_ok, s0d_is_mid;
 logic [3:0] s0d_ph;
 logic [9:0] s0d_x;
 logic s0d_lg, s0d_cg;
 logic signed [11:0] s0d_cy, s0d_ci, s0d_cq, s0d_yv;
 logic [11:0] s0d_ady, s0d_adyc;
 logic [12:0] s0d_cd;
 logic signed [8:0] s0d_dy;
 logic signed [9:0] s0d_di, s0d_dq;
 logic [7:0] s0d_h0, s0d_h1, s0d_h2;

 logic s0e_v, s0e_y_lg, s0e_c_ok;
 logic [3:0] s0e_ph;
 logic [9:0] s0e_x;
 logic s0e_lg, s0e_cg;
 logic signed [11:0] s0e_cy, s0e_ci, s0e_cq, s0e_yv;
 logic [11:0] s0e_ady, s0e_adyc;
 logic [12:0] s0e_cd;
 logic signed [8:0] s0e_dy;
 logic signed [9:0] s0e_di, s0e_dq;
 logic [7:0] s0e_pdist;

 logic s0f_v, s0f_y_lg, s0f_c_ok;
 logic [3:0] s0f_ph;
 logic [9:0] s0f_x;
 logic s0f_lg, s0f_cg;
 logic signed [11:0] s0f_cy, s0f_ci, s0f_cq, s0f_yv;
 logic [11:0] s0f_ady, s0f_adyc;
 logic [12:0] s0f_cd;
 logic signed [8:0] s0f_dy;
 logic signed [9:0] s0f_di, s0f_dq;
 logic [7:0] s0f_pdist;

 // S0G: rw0_y & rw0_c (separates clamp16 from mul_sp_14ph!)
 logic s0g_v, s0g_y_lg, s0g_c_ok;
 logic [3:0] s0g_ph;
 logic [9:0] s0g_x;
 logic s0g_lg, s0g_cg;
 logic signed [11:0] s0g_cy, s0g_ci, s0g_cq, s0g_yv;
 logic [4:0] s0g_Sy, s0g_Sc, s0g_rw0_y, s0g_rw0_c;
 logic signed [8:0] s0g_dy;
 logic signed [9:0] s0g_di, s0g_dq;

 logic s1_v;
 logic [3:0] s1_ph;
 logic [9:0] s1_x;
 logic s1_lg, s1_cg;
 logic signed [11:0] s1_cy, s1_ci, s1_cq, s1_yv;
 logic [4:0] s1_Sy, s1_Sc;
 logic [6:0] s1_wy, s1_wc;
 logic signed [8:0] s1_dy;
 logic signed [9:0] s1_di, s1_dq;

 logic s2_v;
 logic [3:0] s2_ph;
 logic [9:0] s2_x;
 logic s2_lg, s2_cg;
 logic signed [11:0] s2_cy, s2_ci, s2_cq, s2_yv;
 logic [4:0] s2_Sy, s2_Sc;
 (* multstyle = "dsp" *) logic signed [16:0] s2_py;
 (* multstyle = "dsp" *) logic signed [17:0] s2_pi, s2_pq;
 logic [6:0] s2_wy, s2_wc;

 logic signed [19:0] acc_y;
 logic signed [20:0] acc_i, acc_q;
 logic [9:0] acc_dy, acc_dc;

 // ---------------------------------------------------------------------------
 // 2C. Stage S4/S5 Normalization (1 shared 10x5 + 1 shared 21x16 DSP, 10 steps)
 // ---------------------------------------------------------------------------
 logic s4_v;
 logic [3:0] s4_step; // 0..9 (DSP inputs registered so 100% FF->DSP->FF!)
 logic [9:0] s4_x;
 logic s4_lg, s4_cg;
 logic signed [11:0] s4_cy, s4_ci, s4_cq, s4_yv;
 logic [4:0] s4_Sy, s4_Sc;
 logic signed [19:0] tot_y;
 logic signed [20:0] tot_i, tot_q;
 logic [9:0] tot_dy, tot_dc;
 logic [9:0] recip_q, recip_y_r, recip_c_r;
 logic [9:0] s4_m10_a_r;
 logic [4:0] s4_m10_b_r;
 (* multstyle = "dsp" *) logic [14:0] s4_mul10_r;
 logic signed [20:0] s4_m21_a_r;
 logic [14:0] s4_m21_b_r;
 (* multstyle = "dsp" *) logic signed [36:0] s5_prod;
 logic signed [11:0] y_filt_r, i_filt_r;

 // recip_rom address: step 2 reads Y recip, step 3 reads C recip
 wire [10:0] s4_den_y = 11'd128 + 11'((s4_mul10_r + 15'd8) >> 4);
 wire [10:0] s4_den_c = 11'd64  + 11'((s4_mul10_r + 15'd8) >> 4);
 wire [8:0]  recip_addr = (s4_step == 4'd2) ? s4_den_y[9:1] : s4_den_c[9:1];
 always_ff @(posedge fast_clk) if (pipe_en_f) recip_q <= recip_rom[recip_addr];

 // ---------------------------------------------------------------------------
 // 2D. 13-Tap De-Halo + 13-Tap JB-Chroma (#5) (2-M20K dh_mem + 1-tap/clk!)
 // ---------------------------------------------------------------------------
 logic [37:0] dh_rd_lo_q;
 logic [11:0] dh_rd_hi_q;
 logic dh_mem_we;
 logic [3:0] dh_mem_wa;
 logic [37:0] dh_mem_wlo;
 logic [11:0] dh_mem_whi;

 logic dh_active;
 logic [3:0] dh_ph;
 logic [9:0] dh_cx;
 logic [2:0] dh_tail;
 logic [3:0] dh_tail_ph;
 logic [9:0] dh_tail_cx;

 // 1-cycle M20K output register for dh_mem (separates M20K access from JB/DH comparators!)
 logic dh_tap_v;
 logic [3:0] dh_tap_ph;
 logic [9:0] dh_tap_cx;
 logic [37:0] dh_tap_lo_r;
 logic [11:0] dh_tap_hi_r;

 logic dh_c_lg, dh_c_cg;
 logic signed [11:0] dh_c_y, dh_c_ym, dh_c_i, dh_c_q;

 logic signed [13:0] dh_l_sum3, dh_r_sum3;
 logic signed [11:0] dh_l_hi3, dh_l_lo3, dh_l_bm2, dh_l_pkn, dh_l_pkf;
 logic signed [11:0] dh_r_hi3, dh_r_lo3, dh_r_bm2, dh_r_pkn, dh_r_pkf;

 // De-Halo Stage B (14 shallow 1-op steps: 0..6 left, 7..13 right)
 //   step 0 / 7:  bg, bg_max -> regs! (l_peak/r_peak precomputed on launch!)
 //   step 1 / 8:  w_rim..w_depth, def_c -> regs!
 //   step 2..6 / 9..13: 5 steps through 1 shared 5x5 mult -> dhb_w_eff!
 logic dhb_active;
 logic [3:0] dhb_step; // 0..13
 logic dhb_c_lg;
 logic signed [11:0] dhb_c_y;
 logic signed [13:0] dhb_l_sum3, dhb_r_sum3;
 logic signed [11:0] dhb_l_hi3, dhb_l_lo3, dhb_l_bm2, dhb_l_pkn, dhb_l_peak;
 logic signed [11:0] dhb_r_hi3, dhb_r_lo3, dhb_r_bm2, dhb_r_pkn, dhb_r_peak;
 logic signed [11:0] dhb_bg_r, dhb_hi3_r, dhb_lo3_r, dhb_bgmax_r, dhb_pkn_r, dhb_peak_r;
 logic [4:0] dhb_w_rim, dhb_w_flat, dhb_w_opp, dhb_w_near, dhb_w_depth;
 logic [4:0] dhb_w1, dhb_w2, dhb_w3, dhb_w4, dhb_w_eff;
 logic [8:0] dhb_def_c, dhb_def_c_prev, dhb_lift_l;

 // 1 single shared 5x5 multiplier for De-Halo Stage B (steps 2..6, 9..13)
 logic [4:0] m5_a, m5_b;
 wire [4:0] m5_out = 5'((10'(m5_a) * 10'(m5_b) + 10'd8) >> 4);
 always_comb begin
  case (dhb_step)
   4'd2, 4'd9:  begin m5_a = dhb_w_rim;  m5_b = dhb_w_flat;  end
   4'd3, 4'd10: begin m5_a = dhb_w_opp;  m5_b = dhb_w_near;  end
   4'd4, 4'd11: begin m5_a = dhb_w1;     m5_b = dhb_w2;      end
   4'd5, 4'd12: begin m5_a = dhb_w3;     m5_b = dhb_w_depth; end
   default:     begin m5_a = dhb_w4;     m5_b = f_dhb_str5;  end // step 6, 13
  endcase
 end
 // Pure registered 9x4 DSP for De-Halo lift (shared left on step 7, right on S5D step 0!)
 (* multstyle = "dsp" *) logic [12:0] dhb_lift_prod_r;

 // Feed-forward Stage S5D (5 shallow 1-op cycles after dhb_step==13: right lift -> y_dh_fin -> ud4/cs4 -> keep5 -> core_dark_ch -> S6!)
 logic s5d_v;
 logic [2:0] s5d_step; // 0..4
 logic s5d_lg, s5d_cg;
 logic [9:0] s5d_x;
 logic signed [11:0] s5d_cy, s5d_i, s5d_q, s5d_y_dh;
 logic [8:0] s5d_lift_l, s5d_def_r;
 logic [4:0] s5d_weff_r;
 logic [12:0] s5d_cm;
 logic [4:0] s5d_ud4, s5d_cs4, s5d_keep5;

 // 1-Lane Serial JB-Chroma (#5) pipeline
 logic jb1_v, jb1_ok, jb1_first, jb1_last;
 logic [2:0] jb1_abs_d;
 logic [11:0] jb1_dy;
 logic signed [12:0] jb1_di, jb1_dq;
 logic [9:0] jb1_x;
 logic jb1_c_lg, jb1_c_cg;
 logic signed [11:0] jb1_c_i, jb1_c_q;

 logic jb2_v, jb2_first, jb2_last;
 logic [4:0] jb2_w;
 logic signed [12:0] jb2_di, jb2_dq;
 logic [9:0] jb2_x;
 logic jb2_c_lg, jb2_c_cg;
 logic signed [11:0] jb2_c_i, jb2_c_q;
 logic [8:0] jb_ws_r;
 logic signed [11:0] jb_ymin_r, jb_ymax_r;
 logic [4:0] jb_g_rng_r;

 logic jb3_v, jb3_first, jb3_last;
 (* multstyle = "dsp" *) logic signed [18:0] jb3_pi, jb3_pq;
 logic [9:0] jb3_x;
 logic jb3_c_lg, jb3_c_cg;
 logic signed [11:0] jb3_c_i, jb3_c_q;
 logic [12:0] jb_inv_r;
 logic [4:0] jb_bl_hold;

 logic signed [21:0] jb_ni_r, jb_nq_r;

 // JB5: 6-step serial norm (registered inputs -> 1 shared 22x14 DSP) + blend (1 shared 13x6 DSP)!
 logic jb5_v;
 logic [2:0] jb5_step;
 logic [9:0] jb5_x;
 logic jb5_lg, jb5_cg, jb5_en;
 logic signed [11:0] jb5_i, jb5_q, jb5_i_out;
 logic signed [21:0] jb5_ni, jb5_nq, jb5_norm_a_r;
 logic [12:0] jb5_inv;
 logic [4:0] jb5_bl;
 logic signed [12:0] jb5_di, jb5_dq, jb5_bl_a_r;
 (* multstyle = "dsp" *) logic signed [35:0] jb5_norm_p;
 (* multstyle = "dsp" *) logic signed [18:0] jb5_bl_p;

 // dh_mem read address
 logic [3:0] dh_raddr;
 logic dh_ren;
 always_comb begin
  dh_ren = 1'b0;
  dh_raddr = 4'd0;
  if (!reset_f && pipe_en_f && dh_active && dh_ph <= 4'd12) begin
   integer rel_d, px_i;
   dh_ren = 1'b1;
   case (dh_ph)
    4'd0:  rel_d =  0;
    4'd1:  rel_d = -6;
    4'd2:  rel_d = -5;
    4'd3:  rel_d = -4;
    4'd4:  rel_d = -3;
    4'd5:  rel_d = -2;
    4'd6:  rel_d = -1;
    4'd7:  rel_d =  1;
    4'd8:  rel_d =  2;
    4'd9:  rel_d =  3;
    4'd10: rel_d =  4;
    4'd11: rel_d =  5;
    default: rel_d = 6;
   endcase
   px_i = integer'(dh_cx) + rel_d;
   if (px_i < 0) px_i = 0;
   else if (px_i > 799) px_i = 799;
   dh_raddr = px_i[3:0];
  end
 end

 always_ff @(posedge fast_clk) begin
  if (dh_mem_we) begin
   dh_mem_lo[dh_mem_wa] <= dh_mem_wlo;
   dh_mem_hi[dh_mem_wa] <= dh_mem_whi;
  end
  if (dh_ren) begin
   dh_rd_lo_q <= dh_mem_lo[dh_raddr];
   dh_rd_hi_q <= dh_mem_hi[dh_raddr];
  end
 end

 wire [8:0] jb_ws_next = (jb2_first ? 9'd16 : jb_ws_r) + {4'd0, jb2_w};
 always_ff @(posedge fast_clk) if (pipe_en_f && jb2_v && jb2_last) jb_inv_r <= jb_recip_rom[jb_ws_next];

 // ---------------------------------------------------------------------------
 // 2E. Stage S6/S7 YIQ -> RGB8 + S_PREFILL Calibration (1 REGISTERED 14x14 DSP!)
 //   Stage S6A: mux inputs -> s7_ma_r, s7_mb_r (pure mux -> FF!)
 //   Stage S6B: s7_prod_r <= s7_ma_r * s7_mb_r (pure FF -> DSP -> FF!)
 //   Stage S7A: accumulate s7_y_term / s7_acc / s7_sum_r (1 add -> FF!)
 //   Stage S7B: clamp8_dither(s7_sum_r, b_idx) -> rgb_r_hold / rgb_g_hold / s7_skid!
 // ---------------------------------------------------------------------------
 logic signed [13:0] cal_cy, cal_cir, cal_cqr, cal_cig, cal_cqg, cal_cib, cal_cqb;
 logic s6_v;
 logic [2:0] s6_step; // 0..6
 logic [9:0] s6_x;
 logic s6_lg, s6_cg;
 logic signed [11:0] s6_y, s6_i, s6_q;

 logic signed [13:0] s7_ma_r, s7_mb_r, s7_ma_d, s7_mb_d;
 logic s7m_v, s7m2_v;
 logic [2:0] s7m_step, s7m2_step;
 logic [9:0] s7m_x, s7m2_x;
 logic s7m_lg, s7m_cg, s7m2_lg, s7m2_cg;

 (* multstyle = "dsp" *) logic signed [27:0] s7_prod_r;
 logic s7_v;
 logic [2:0] s7_step;
 logic [9:0] s7_x;
 logic s7_lg, s7_cg;
 logic signed [26:0] s7_y_term, s7_acc;

 // Stage S7B: registered sum -> clamp8_dither -> rgb_r/g/skid (splits 28-bit add from dither+clamp!)
 logic s7b_v;
 logic [1:0] s7b_ch; // 0: R, 1: G, 2: B
 logic [9:0] s7b_x;
 logic s7b_lg, s7b_cg;
 logic signed [27:0] s7b_sum;
 logic [7:0] rgb_r_hold, rgb_g_hold;
 logic [9:0] y10_hold, cr10_hold;

 wire fast_pipe_empty = !s0b_v && !s0c_v && !s0d_v && !s0e_v && !s0f_v && !s0g_v &&
                        !s1_v && !s2_v && !s4_v &&
                        !dh_active && !dh_tap_v && (dh_tail == 3'd0) && !dhb_active && !s5d_v &&
                        !jb1_v && !jb2_v && !jb3_v && !jb5_v &&
                        !s6_v && !s7m_v && !s7m2_v && !s7_v && !s7b_v && !s7_skid_v &&
                        !out_buf_full_f;

 // ===========================================================================
 // Main 240 MHz Sequential Process
 // ===========================================================================
 // Track 80 MHz toggle in fast_clk without a reset mux (out_tog_80 resets to 0 on core reset;
 // keeping out_tog_80_f mux-free avoids false-positive structural CDC-50004 warnings on same-PLL transfer).
 always_ff @(posedge fast_clk) begin
  out_tog_80_f <= out_tog_80;
 end

 always_ff @(posedge fast_clk) begin
  if (reset_f) begin
   emit_state <= S_IDLE;
   job_start_tog_240 <= 1'b0; job_done_tog_240 <= 1'b0;
   w240_tog <= 1'b0; f240_tog <= 1'b0;
   out_tog_240 <= 1'b0;
   out_xfer_rgb <= 24'd0; out_xfer_ycbcr <= {10'd0, 10'd512, 10'd512}; out_xfer_good <= 1'b0; out_xfer_cgood <= 1'b0; out_xfer_x <= 10'd0;
   s7_skid_v <= 1'b0; s7_skid_rgb <= 24'd0; s7_skid_ycbcr <= {10'd0, 10'd512, 10'd512}; s7_skid_lg <= 1'b0; s7_skid_cg <= 1'b0; s7_skid_x <= 10'd0;
   pipe_en_f <= 1'b1;

   f_top_bank <= 2'd0; f_mid_bank <= 2'd0; f_bot_bank <= 2'd0; f_bwd_bank <= 2'd0;
   f_slot <= 9'd0; f_parity <= 1'b0; f_setup <= 1'b1; f_bwd_first <= 1'b0; f_bwd_launch_pre <= 1'b0;
   f_y_mode <= 2'd0; f_c_mode <= 2'd0; f_dh_mode <= 2'd0; f_cti_mode <= 2'd0;
   f_luma_gain <= 9'd256; f_chroma_gain <= 9'd256;
   f_iir_a_c <= 3'd0; f_iir_a_y <= 3'd0; f_iir_ty_c <= 12'd0; f_iir_ty_y <= 12'd0;
   f_iir_tc_c <= 13'd0; f_iir_bl_c <= 5'd0; f_iir_av_c <= 5'd16;
   f_Ty_md <= 13'sd0; f_Tc_md <= 13'sd0; f_Ty_diff <= 13'sd0; f_Tc_diff <= 13'sd0; f_Tyc <= 13'sd0;
   f_Sy_md <= 5'd0; f_Sc_md <= 5'd0; f_Sy_diff <= 5'd0; f_Sc_diff <= 5'd0;
   f_rsh_y <= 2'd2; f_rsh_c <= 2'd3; f_dhb_str5 <= 5'd0; f_dhb_cap_q4 <= 9'd0; f_jb_str_m <= 5'd0;

   cal_cy <= 14'sd2823; cal_cir <= 14'sd2700; cal_cqr <= 14'sd1753;
   cal_cig <= -14'sd769; cal_cqg <= -14'sd1826; cal_cib <= -14'sd3119; cal_cqb <= 14'sd4802;

   bwd_warmup_cnt <= 3'd0; bwd_rd_done <= 1'b0; bwd_ph <= 2'd0; bwd_x <= 10'd0;
   b0_v <= 1'b0; b0r_v <= 1'b0; b1a_v <= 1'b0; b1b_v <= 1'b0; b1c_v <= 1'b0; b1d_v <= 1'b0;
   b2_v <= 1'b0; b2_ph <= 1'b0; b2m_v <= 1'b0; b2p_v <= 1'b0;
   b3a0_v <= 1'b0; b3a1_v <= 1'b0; b3a1_ph <= 1'b0; b3m_v <= 1'b0; b3b_v <= 1'b0; b3w_v <= 1'b0;
   bwd_y_q8 <= 16'sd0; bwd_i_q8 <= 16'sd0; bwd_q_q8 <= 16'sd0;
   bwd_prev_y <= 12'sd0; bwd_prev2_y <= 12'sd0; bwd_prev_lg <= 1'b0; bwd_prev2_lg <= 1'b0; bwd_prev_cg <= 1'b0;

   prefill_cnt <= 6'd0; run_x <= 10'd0; run_ph <= 4'd0; drain_cnt <= 8'd0;
   iq_wp <= 5'd0; iq_tap16_r <= 75'd0; iq_center_r <= 75'd0; iq_col_r <= 75'd0;
   in_y15 <= 39'd0; in_y16 <= 39'd0;
   cy_acc_t <= 14'sd0; cy_acc_m <= 14'sd0; cy_acc_b <= 14'sd0;
   cy_cur_t <= 12'sd0; cy_cur_m <= 12'sd0; cy_cur_b <= 12'sd0; clg_cur <= 3'd0;
   cy_col0_next_t <= 12'sd0; cy_col0_next_m <= 12'sd0; cy_col0_next_b <= 12'sd0; clg_col0_next <= 3'd0;
   y_lp_r <= 12'sd0; gv_r <= 12'd0; gh1_r <= 12'd0; gh2_r <= 12'd0; spread_r <= 12'd0;
   sh_r <= 5'd0; eff_shy_r <= 5'd0; sh_m1_b <= 13'sd0; sh_m2_b <= 13'sd0; sh_p1_r <= 19'sd0; sh_p2_r <= 19'sd0;
   Ty_r <= 13'sd0; Tc_r <= 13'sd0; Sy_r <= 5'd0; Sc_r <= 5'd0;
   nlm_warm_ph <= 4'd0;

   for (int k = 0; k < 5; k++) begin
    for (int j = 0; j < 2; j++) begin
     nlm_tm_h[k][j] <= 8'd0; nlm_mb_h[k][j] <= 8'd0;
     nlm_bm_h[k][j] <= 8'd0; nlm_mt_h[k][j] <= 8'd0;
    end
   end
   for (int r = 0; r < 3; r++) begin
    for (int j = 0; j < 3; j++) nlm_d1_h[r][j] <= 8'd0;
    for (int j = 0; j < 4; j++) nlm_d2_h[r][j] <= 8'd0;
    nlm_d1_now_r[r] <= 8'd0; nlm_d2_now_r[r] <= 8'd0; nlm_diff_r[r] <= 13'sd0;
   end
   nlm_s0b_shift <= 1'b0; nlm_s0b_ph <= 4'd0;

   s0b_v <= 1'b0; s0c_v <= 1'b0; s0d_v <= 1'b0; s0e_v <= 1'b0; s0f_v <= 1'b0; s0g_v <= 1'b0;
   s1_v <= 1'b0; s2_v <= 1'b0;
   acc_y <= 20'sd0; acc_i <= 21'sd0; acc_q <= 21'sd0; acc_dy <= 10'd0; acc_dc <= 10'd0;
   s4_v <= 1'b0; s4_step <= 4'd0; s4_mul10_r <= 15'd0; s5_prod <= 37'sd0;
   y_filt_r <= 12'sd0; i_filt_r <= 12'sd0;

   dh_mem_we <= 1'b0; dh_mem_wa <= 4'd0; dh_mem_wlo <= 38'd0; dh_mem_whi <= 12'd0;
   dh_active <= 1'b0; dh_ph <= 4'd0; dh_cx <= 10'd0;
   dh_tap_v <= 1'b0; dh_tap_ph <= 4'd0; dh_tap_cx <= 10'd0; dh_tap_lo_r <= 38'd0; dh_tap_hi_r <= 12'd0;
   dh_tail <= 3'd0; dh_tail_ph <= 4'd0; dh_tail_cx <= 10'd0;
   dh_c_lg <= 1'b0; dh_c_cg <= 1'b0; dh_c_y <= 12'sd0; dh_c_ym <= 12'sd0; dh_c_i <= 12'sd0; dh_c_q <= 12'sd0;
   dhb_active <= 1'b0; dhb_step <= 4'd0; dhb_w_eff <= 5'd0; dhb_def_c_prev <= 9'd0; dhb_lift_prod_r <= 13'd0;
   s5d_v <= 1'b0; s5d_step <= 3'd0;
   jb1_v <= 1'b0; jb2_v <= 1'b0; jb3_v <= 1'b0; jb5_v <= 1'b0; jb5_step <= 3'd0;
   jb_ws_r <= 9'd16; jb_ni_r <= 22'sd0; jb_nq_r <= 22'sd0; jb_g_rng_r <= 5'd0;
   s6_v <= 1'b0; s6_step <= 3'd0; s7m_v <= 1'b0; s7m2_v <= 1'b0; s7_v <= 1'b0; s7b_v <= 1'b0;
   rgb_r_hold <= 8'd0; rgb_g_hold <= 8'd0;
   y10_hold   <= 10'd0; cr10_hold <= 10'd512;
  end else begin
   // Track 80 MHz toggle handshakes unconditionally
   if (w80_tog != w240_tog) w240_tog <= w80_tog;
   if (f80_tog != f240_tog) f240_tog <= f80_tog;

   // Drain 1-entry skid buffer to 80 MHz out_xfer whenever out_xfer is free!
   if (s7_skid_v && !out_buf_full_f) begin
    out_xfer_rgb   <= s7_skid_rgb;
    out_xfer_ycbcr <= s7_skid_ycbcr;
    out_xfer_good  <= s7_skid_lg;
    out_xfer_cgood <= s7_skid_cg;
    out_xfer_x     <= s7_skid_x;
    out_tog_240    <= ~out_tog_240;
    s7_skid_v      <= 1'b0;
   end
   // Pure registered pipe_en_f: stalls ONLY while skid buffer is occupied and out_xfer is still full!
   pipe_en_f <= !(s7_skid_v && out_buf_full_f);

   if (pipe_en_f) begin
    s0b_v <= 1'b0;
    nlm_s0b_shift <= 1'b0;
    dh_mem_we <= 1'b0;

    case (emit_state)
     S_IDLE: begin
      if (job_start_tog_80 != job_start_tog_240) begin
       job_start_tog_240 <= job_start_tog_80;
       // Capture ALL job parameters onto fast_clk registers once per line!
       f_top_bank <= e_top_bank; f_mid_bank <= e_mid_bank; f_bot_bank <= e_bot_bank; f_bwd_bank <= bwd_bank_job;
       f_slot <= e_slot; f_parity <= e_parity; f_setup <= e_setup;
       f_bwd_first <= bwd_first_line_job; f_bwd_launch_pre <= bwd_launch_prefill_job;
       f_y_mode <= y_mode_active; f_c_mode <= c_mode_active;
       f_dh_mode <= dehalo_mode_active; f_cti_mode <= cti_mode_active;
       f_luma_gain <= e_luma_gain; f_chroma_gain <= e_chroma_gain;
       case (c_mode_active)
        2'd1: begin f_iir_a_c <= 3'd3; f_iir_tc_c <= 13'd64;  f_iir_ty_c <= 12'd72; f_iir_bl_c <= 5'd10; f_iir_av_c <= 5'd8;
                    f_Tc_md <= 13'sd112; f_Tc_diff <= 13'sd96;  f_Tyc <= 13'sd176; f_rsh_c <= 2'd3; f_Sc_md <= 5'd9;  f_Sc_diff <= 5'd5; end
        2'd2: begin f_iir_a_c <= 3'd2; f_iir_tc_c <= 13'd88;  f_iir_ty_c <= 12'd80; f_iir_bl_c <= 5'd14; f_iir_av_c <= 5'd6;
                    f_Tc_md <= 13'sd144; f_Tc_diff <= 13'sd144; f_Tyc <= 13'sd192; f_rsh_c <= 2'd3; f_Sc_md <= 5'd12; f_Sc_diff <= 5'd4; end
        2'd3: begin f_iir_a_c <= 3'd1; f_iir_tc_c <= 13'd120; f_iir_ty_c <= 12'd96; f_iir_bl_c <= 5'd16; f_iir_av_c <= 5'd4;
                    f_Tc_md <= 13'sd192; f_Tc_diff <= 13'sd192; f_Tyc <= 13'sd224; f_rsh_c <= 2'd3; f_Sc_md <= 5'd14; f_Sc_diff <= 5'd2; end
        default: begin f_iir_a_c <= 3'd0; f_iir_tc_c <= 13'd0; f_iir_ty_c <= 12'd0; f_iir_bl_c <= 5'd0; f_iir_av_c <= 5'd16;
                       f_Tc_md <= 13'sd0; f_Tc_diff <= 13'sd0; f_Tyc <= 13'sd0; f_rsh_c <= 2'd3; f_Sc_md <= 5'd0; f_Sc_diff <= 5'd0; end
       endcase
       case (y_mode_active)
        2'd1: begin f_iir_a_y <= 3'd0; f_iir_ty_y <= 12'd0;
                    f_Ty_md <= 13'sd24; f_Ty_diff <= 13'sd40;  f_rsh_y <= 2'd2; f_Sy_md <= 5'd3; f_Sy_diff <= 5'd6;  end
        2'd2: begin f_iir_a_y <= 3'd4; f_iir_ty_y <= 12'd32;
                    f_Ty_md <= 13'sd30; f_Ty_diff <= 13'sd66;  f_rsh_y <= 2'd2; f_Sy_md <= 5'd4; f_Sy_diff <= 5'd7;  end
        2'd3: begin f_iir_a_y <= 3'd3; f_iir_ty_y <= 12'd45;
                    f_Ty_md <= 13'sd44; f_Ty_diff <= 13'sd108; f_rsh_y <= 2'd3; f_Sy_md <= 5'd5; f_Sy_diff <= 5'd10; end
        default: begin f_iir_a_y <= 3'd0; f_iir_ty_y <= 12'd0;
                       f_Ty_md <= 13'sd0; f_Ty_diff <= 13'sd0; f_rsh_y <= 2'd2; f_Sy_md <= 5'd0; f_Sy_diff <= 5'd0; end
       endcase
       case (dehalo_mode_active)
        2'd1:    begin f_dhb_str5 <= 5'd9;  f_dhb_cap_q4 <= 9'd192; end
        2'd2:    begin f_dhb_str5 <= 5'd13; f_dhb_cap_q4 <= 9'd256; end
        2'd3:    begin f_dhb_str5 <= 5'd15; f_dhb_cap_q4 <= 9'd320; end
        default: begin f_dhb_str5 <= 5'd0;  f_dhb_cap_q4 <= 9'd0;   end
       endcase
       case (cti_mode_active)
        2'd1:    f_jb_str_m <= 5'd9;
        2'd2:    f_jb_str_m <= 5'd14;
        2'd3:    f_jb_str_m <= 5'd16;
        default: f_jb_str_m <= 5'd0;
       endcase

       if (job_is_bwd) begin
        bwd_warmup_cnt <= 3'd6; bwd_rd_done <= 1'b0; bwd_ph <= 2'd0; bwd_x <= 10'd796;
        b0_v <= 1'b0; b0r_v <= 1'b0; b1a_v <= 1'b0; b1b_v <= 1'b0; b1c_v <= 1'b0; b1d_v <= 1'b0;
        b2_v <= 1'b0; b2_ph <= 1'b0; b2m_v <= 1'b0; b2p_v <= 1'b0;
        b3a0_v <= 1'b0; b3a1_v <= 1'b0; b3a1_ph <= 1'b0; b3m_v <= 1'b0; b3b_v <= 1'b0; b3w_v <= 1'b0;
        emit_state <= S_BWD;
       end else begin
        prefill_cnt <= 6'd0;
        emit_state <= S_PREFILL;
       end
      end
     end

     // -----------------------------------------------------------------------
     // S_BWD: 3 fast_clk/px (every stage 1 op <= 2.2 ns, 3 shared blend DSPs!)
     // -----------------------------------------------------------------------
     S_BWD: begin
      if (bwd_warmup_cnt != 3'd0) begin
       bwd_warmup_cnt <= bwd_warmup_cnt - 3'd1;
       b0_v <= 1'b0;
      end else if (!bwd_rd_done) begin
       if (bwd_ph == 2'd0) begin
        b0_v <= 1'b1; b0_x <= bwd_x;
        b0_first_px  <= (bwd_x == 10'd796);
        b0_second_px <= (bwd_x == 10'd795);
        b0_last      <= (bwd_x == 10'd0);
        bwd_ph <= 2'd1;
       end else if (bwd_ph == 2'd1) begin
        b0_v <= 1'b0; bwd_ph <= 2'd2;
       end else begin
        b0_v <= 1'b0; bwd_ph <= 2'd0;
        if (bwd_x == 10'd0) bwd_rd_done <= 1'b1;
        else bwd_x <= bwd_x - 10'd1;
       end
      end else begin
       b0_v <= 1'b0;
      end

      // B0 -> B0R: register M20K outputs cleanly (0 logic after M20K!)
      b0r_v <= b0_v;
      if (b0_v) begin
       b0r_x <= b0_x; b0r_first_px <= b0_first_px; b0r_second_px <= b0_second_px; b0r_last <= b0_last;
       b0r_raw <= bwd_rd_word; b0r_fwd <= iir_fwd_q; b0r_vword <= iir_v_q;
      end

      // B0R -> B1A (Loop Cycle 0): sub + abs13 only! (bwd_*_q8 already updated from prev px!)
      b1a_v <= b0r_v;
      if (b0r_v) begin
       logic raw_lg, raw_cg;
       logic signed [11:0] raw_y, raw_i, raw_q, by_q4, bi_q4, bq_q4;
       raw_lg = b0r_raw[37]; raw_cg = b0r_raw[36];
       raw_y  = $signed(b0r_raw[35:24]); raw_i = $signed(b0r_raw[23:12]); raw_q = $signed(b0r_raw[11:0]);
       b1a_first_px <= b0r_first_px; b1a_last <= b0r_last; b1a_x <= b0r_x;
       b1a_lg <= raw_lg; b1a_cg <= raw_cg;
       b1a_raw_y <= raw_y; b1a_raw_i <= raw_i; b1a_raw_q <= raw_q;
       b1a_fwd <= b0r_fwd; b1a_vword <= b0r_vword;
       if (b0r_first_px) begin
        b1a_dy_b <= 12'd0; b1a_dy_by <= 12'd0; b1a_di_b <= 12'd0; b1a_dq_b <= 12'd0;
        b1a_hd1 <= 12'd0; b1a_hd2 <= 12'd0;
       end else begin
        by_q4 = 12'((bwd_y_q8 + 16'sd8) >>> 4);
        bi_q4 = 12'((bwd_i_q8 + 16'sd8) >>> 4);
        bq_q4 = 12'((bwd_q_q8 + 16'sd8) >>> 4);
        b1a_dy_b  <= abs13(13'(raw_y) - 13'(bwd_prev_y));
        b1a_dy_by <= abs13(13'(raw_y) - 13'(by_q4));
        b1a_di_b  <= abs13(13'(raw_i) - 13'(bi_q4));
        b1a_dq_b  <= abs13(13'(raw_q) - 13'(bq_q4));
        b1a_hd1   <= bwd_prev_lg ? abs13(13'(raw_y) - 13'(bwd_prev_y)) : 12'd0;
        b1a_hd2   <= (!b0r_second_px && bwd_prev2_lg) ? abs13(13'(raw_y) - 13'(bwd_prev2_y)) : (bwd_prev_lg ? abs13(13'(raw_y) - 13'(bwd_prev_y)) : 12'd0);
       end
      end

      // B1A -> B1B (Loop Cycle 1): gate checks + iir_delta_q8!
      b1b_v <= b1a_v;
      if (b1a_v) begin
       logic [12:0] dc_b;
       dc_b = {1'b0, b1a_di_b} + {1'b0, b1a_dq_b};
       b1b_first_px <= b1a_first_px; b1b_last <= b1a_last; b1b_x <= b1a_x;
       b1b_lg <= b1a_lg; b1b_cg <= b1a_cg;
       b1b_raw_y <= b1a_raw_y; b1b_raw_i <= b1a_raw_i; b1b_raw_q <= b1a_raw_q;
       b1b_fwd <= b1a_fwd; b1b_vword <= b1a_vword;
       b1b_hd_y <= (b1a_hd1 > b1a_hd2) ? b1a_hd1 : b1a_hd2;
       b1b_ok_bc <= !b1a_first_px && (f_c_mode != 2'd0) && b1a_lg && b1a_cg &&
                    bwd_prev_lg && bwd_prev_cg && (b1a_dy_b <= f_iir_ty_c) && (dc_b <= f_iir_tc_c);
       b1b_ok_by <= !b1a_first_px && (f_y_mode >= 2'd2) && b1a_lg && bwd_prev_lg &&
                    (b1a_dy_b <= f_iir_ty_y) && (b1a_dy_by <= f_iir_ty_y);
       b1b_dy_q8 <= iir_delta_q8(bwd_y_q8, {b1a_raw_y, 4'b0}, f_iir_a_y);
       b1b_di_q8 <= iir_delta_q8(bwd_i_q8, {b1a_raw_i, 4'b0}, f_iir_a_c);
       b1b_dq_q8 <= iir_delta_q8(bwd_q_q8, {b1a_raw_q, 4'b0}, f_iir_a_c);
      end

      // B1B -> B1C (Loop Cycle 2): final add+clamp16 update to bwd_*_q8! (Ready for next px B1A!)
      b1c_v <= b1b_v;
      if (b1b_v) begin
       logic signed [15:0] by_n, bi_n, bq_n;
       by_n = b1b_ok_by ? clamp16s(17'(bwd_y_q8) + b1b_dy_q8) : {b1b_raw_y, 4'b0};
       bi_n = b1b_ok_bc ? clamp16s(17'(bwd_i_q8) + b1b_di_q8) : {b1b_raw_i, 4'b0};
       bq_n = b1b_ok_bc ? clamp16s(17'(bwd_q_q8) + b1b_dq_q8) : {b1b_raw_q, 4'b0};
       bwd_y_q8 <= by_n; bwd_i_q8 <= bi_n; bwd_q_q8 <= bq_n;
       bwd_prev2_y <= bwd_prev_y; bwd_prev2_lg <= bwd_prev_lg;
       bwd_prev_y  <= b1b_raw_y;  bwd_prev_lg  <= b1b_lg; bwd_prev_cg <= b1b_cg;

       b1c_last <= b1b_last; b1c_x <= b1b_x; b1c_lg <= b1b_lg; b1c_cg <= b1b_cg;
       b1c_raw_y <= b1b_raw_y; b1c_raw_i <= b1b_raw_i; b1c_raw_q <= b1b_raw_q;
       b1c_by_q8 <= by_n; b1c_bi_q8 <= bi_n; b1c_bq_q8 <= bq_n;
       b1c_hd_y  <= b1b_hd_y;
       b1c_ef_y  <= $signed(b1b_fwd[38:26]); b1c_ef_i <= $signed(b1b_fwd[25:13]); b1c_ef_q <= $signed(b1b_fwd[12:0]);
       b1c_v_lg  <= b1b_vword[39]; b1c_v_cg <= b1b_vword[38];
       b1c_v_y   <= $signed(b1b_vword[37:26]); b1c_v_i <= $signed(b1b_vword[25:13]); b1c_v_q <= $signed(b1b_vword[12:0]);
      end

      // B1C -> B1D (Feed-forward): q8_to_q5 + vd_y/vh_y!
      b1d_v <= b1c_v;
      if (b1c_v) begin
       logic [11:0] vd_y;
       b1d_last <= b1c_last; b1d_x <= b1c_x; b1d_lg <= b1c_lg; b1d_cg <= b1c_cg;
       b1d_raw_y <= b1c_raw_y; b1d_raw_i <= b1c_raw_i; b1d_raw_q <= b1c_raw_q;
       b1d_v_lg <= b1c_v_lg; b1d_v_cg <= b1c_v_cg;
       b1d_v_y <= b1c_v_y; b1d_v_i <= b1c_v_i; b1d_v_q <= b1c_v_q;
       b1d_ef_y <= b1c_ef_y; b1d_ef_i <= b1c_ef_i; b1d_ef_q <= b1c_ef_q;
       b1d_eb_y <= q8_to_q5(b1c_by_q8); b1d_eb_i <= q8_to_q5(b1c_bi_q8); b1d_eb_q <= q8_to_q5(b1c_bq_q8);
       vd_y = (f_bwd_first || !b1c_v_lg) ? 12'd0 : abs13(13'(b1c_raw_y) - 13'(b1c_v_y));
       b1d_vh_y <= (vd_y > b1c_hd_y) ? vd_y : b1c_hd_y;
      end

      // B1D -> B2 (2 phases: ph=0 Y&I, ph=1 Q): sym + blend diffs + bl_y_eff -> REGISTERED DSP INPUTS!
      if (b1d_v) begin
       logic signed [12:0] sy, si, sq;
       logic [4:0] fg_y;
       sy = 13'((14'(b1d_ef_y) + 14'(b1d_eb_y) + 14'sd1) >>> 1);
       si = 13'((14'(b1d_ef_i) + 14'(b1d_eb_i) + 14'sd1) >>> 1);
       sq = 13'((14'(b1d_ef_q) + 14'(b1d_eb_q) + 14'sd1) >>> 1);
       fg_y = clamp16((14'sd72 - 14'($signed({2'b0, b1d_vh_y}))) >>> 1);
       b2_v <= 1'b1; b2_ph <= 1'b0;
       b2_last <= b1d_last; b2_x <= b1d_x; b2_lg <= b1d_lg; b2_cg <= b1d_cg;
       b2_raw_y <= b1d_raw_y; b2_raw_i <= b1d_raw_i; b2_raw_q <= b1d_raw_q;
       b2_v_lg <= b1d_v_lg; b2_v_cg <= b1d_v_cg;
       b2_v_y <= b1d_v_y; b2_v_i <= b1d_v_i; b2_v_q <= b1d_v_q;
       b2_dy_in_r   <= 14'(sy) - 14'($signed({b1d_raw_y, 1'b0}));
       b2_dc_in_r   <= 14'(si) - 14'($signed({b1d_raw_i, 1'b0}));
       b2_dq_hold_r <= 14'(sq) - 14'($signed({b1d_raw_q, 1'b0}));
       b2_bl_y_eff  <= (f_y_mode == 2'd3)
                       ? 5'(((10'(fg_y) << 3) + (10'(fg_y) << 1) + 10'(fg_y) + 10'd8) >> 4)
                       : (fg_y >> 1);
      end else if (b2_v) begin
       if (!b2_ph) begin
        b2_ph <= 1'b1;
        b2_dc_in_r <= b2_dq_hold_r; // load Q for ph=1 (ZERO mux before DSP!)
       end else b2_v <= 1'b0;
      end

      // B2 -> B2M: PURE FF -> DSP -> FF (ZERO mux before DSP!)
      b2m_v <= b2_v; b2m_ph <= b2_ph;
      if (b2_v) begin
       b2_prod_c <= 20'(b2_dc_in_r) * $signed({15'd0, f_iir_bl_c});
       if (!b2_ph) begin
        b2_prod_y <= 20'(b2_dy_in_r) * $signed({15'd0, b2_bl_y_eff});
        b2m_last <= b2_last; b2m_x <= b2_x; b2m_lg <= b2_lg; b2m_cg <= b2_cg;
        b2m_raw_y <= b2_raw_y; b2m_raw_i <= b2_raw_i; b2m_raw_q <= b2_raw_q;
        b2m_v_lg <= b2_v_lg; b2m_v_cg <= b2_v_cg;
        b2m_v_y <= b2_v_y; b2m_v_i <= b2_v_i; b2m_v_q <= b2_v_q;
       end
      end

      // B2M -> B2P: finish horizontal blend -> reg y_out, ih, qh!
      b2p_v <= b2m_v && b2m_ph;
      if (b2m_v) begin
       if (!b2m_ph) begin
        logic signed [12:0] y_q5;
        y_q5 = clamp13(15'($signed({b2m_raw_y, 1'b0})) + 15'((b2_prod_y + 20'sd8) >>> 4));
        b2p_y_out <= (f_y_mode >= 2'd2 && b2m_lg) ? clamp12((14'(y_q5) + 14'sd1) >>> 1) : b2m_raw_y;
        b2p_ih    <= (f_c_mode != 2'd0 && b2m_lg && b2m_cg)
                     ? clamp13(15'($signed({b2m_raw_i, 1'b0})) + 15'((b2_prod_c + 20'sd8) >>> 4))
                     : $signed({b2m_raw_i, 1'b0});
        b2p_last <= b2m_last; b2p_x <= b2m_x; b2p_lg <= b2m_lg; b2p_cg <= b2m_cg;
        b2p_raw_y <= b2m_raw_y; b2p_raw_i <= b2m_raw_i; b2p_raw_q <= b2m_raw_q;
        b2p_v_lg <= b2m_v_lg; b2p_v_cg <= b2m_v_cg;
        b2p_v_y <= b2m_v_y; b2p_v_i <= b2m_v_i; b2p_v_q <= b2m_v_q;
       end else begin
        b2p_qh <= (f_c_mode != 2'd0 && b2m_lg && b2m_cg)
                  ? clamp13(15'($signed({b2m_raw_q, 1'b0})) + 15'((b2_prod_c + 20'sd8) >>> 4))
                  : $signed({b2m_raw_q, 1'b0});
       end
      end

      // B2P -> B3A0: vertical abs diffs (1 op!)
      b3a0_v <= b2p_v;
      if (b2p_v) begin
       b3a0_last <= b2p_last; b3a0_x <= b2p_x; b3a0_lg <= b2p_lg; b3a0_cg <= b2p_cg;
       b3a0_raw_y <= b2p_raw_y; b3a0_raw_i <= b2p_raw_i; b3a0_raw_q <= b2p_raw_q;
       b3a0_y_out <= b2p_y_out; b3a0_ih <= b2p_ih; b3a0_qh <= b2p_qh;
       b3a0_v_lg <= b2p_v_lg; b3a0_v_cg <= b2p_v_cg;
       b3a0_v_i <= b2p_v_i; b3a0_v_q <= b2p_v_q;
       b3a0_dy_vc <= abs13(13'(b2p_raw_y) - 13'(b2p_v_y));
       b3a0_di_vc <= abs13(13'(b2p_ih >>> 1) - 13'(b2p_v_i >>> 1));
       b3a0_dq_vc <= abs13(13'(b2p_qh >>> 1) - 13'(b2p_v_q >>> 1));
      end

      // B3A0 -> B3A1 (2 phases: ph=0 I, ph=1 Q): ok_vc + REGISTERED DSP inputs!
      if (b3a0_v) begin
       logic [12:0] dc_vc;
       dc_vc = {1'b0, b3a0_di_vc} + {1'b0, b3a0_dq_vc};
       b3a1_v <= 1'b1; b3a1_ph <= 1'b0;
       b3a1_last <= b3a0_last; b3a1_x <= b3a0_x; b3a1_lg <= b3a0_lg; b3a1_cg <= b3a0_cg;
       b3a1_raw_y <= b3a0_raw_y; b3a1_raw_i <= b3a0_raw_i; b3a1_raw_q <= b3a0_raw_q;
       b3a1_y_out <= b3a0_y_out; b3a1_ih <= b3a0_ih; b3a1_qh <= b3a0_qh;
       b3a1_v_i <= b3a0_v_i; b3a1_v_q <= b3a0_v_q;
       b3a1_ok_vc <= (f_c_mode != 2'd0) && b3a0_lg && b3a0_cg &&
                     !f_bwd_first && b3a0_v_lg && b3a0_v_cg &&
                     (b3a0_dy_vc <= f_iir_ty_c) && (dc_vc <= f_iir_tc_c);
       b3a1_dc_in_r   <= 14'(b3a0_ih) - 14'(b3a0_v_i);
       b3a1_dq_hold_r <= 14'(b3a0_qh) - 14'(b3a0_v_q);
      end else if (b3a1_v) begin
       if (!b3a1_ph) begin
        b3a1_ph <= 1'b1;
        b3a1_dc_in_r <= b3a1_dq_hold_r; // load Q for ph=1 (ZERO mux before DSP!)
       end else b3a1_v <= 1'b0;
      end

      // B3A1 -> B3M: PURE FF -> DSP -> FF (ZERO mux before DSP!)
      b3m_v <= b3a1_v; b3m_ph <= b3a1_ph;
      if (b3a1_v) begin
       b3_prod_c <= 20'(b3a1_dc_in_r) * $signed({15'd0, f_iir_av_c});
       if (!b3a1_ph) begin
        b3m_last <= b3a1_last; b3m_x <= b3a1_x; b3m_lg <= b3a1_lg; b3m_cg <= b3a1_cg;
        b3m_ok_vc <= b3a1_ok_vc;
        b3m_raw_y <= b3a1_raw_y; b3m_raw_i <= b3a1_raw_i; b3m_raw_q <= b3a1_raw_q;
        b3m_y_out <= b3a1_y_out; b3m_ih <= b3a1_ih; b3m_qh <= b3a1_qh;
        b3m_v_i <= b3a1_v_i; b3m_v_q <= b3a1_v_q;
       end
      end

      // B3M -> B3B: finish vertical blend -> reg iv_n, qv_n!
      b3b_v <= b3m_v && b3m_ph;
      if (b3m_v) begin
       if (!b3m_ph) begin
        b3b_last <= b3m_last; b3b_x <= b3m_x; b3b_lg <= b3m_lg; b3b_cg <= b3m_cg;
        b3b_raw_y <= b3m_raw_y; b3b_raw_i <= b3m_raw_i; b3b_raw_q <= b3m_raw_q; b3b_y_out <= b3m_y_out;
        b3b_iv_n <= (f_c_mode == 2'd0 || !b3m_lg || !b3m_cg) ? $signed({b3m_raw_i, 1'b0})
                    : b3m_ok_vc ? clamp13(15'(b3m_v_i) + 15'((b3_prod_c + 20'sd8) >>> 4))
                    : b3m_ih;
       end else begin
        b3b_qv_n <= (f_c_mode == 2'd0 || !b3m_lg || !b3m_cg) ? $signed({b3m_raw_q, 1'b0})
                    : b3m_ok_vc ? clamp13(15'(b3m_v_q) + 15'((b3_prod_c + 20'sd8) >>> 4))
                    : b3m_qh;
       end
      end

      // B3B -> B3W: round/clamp -> REGISTERED M20K write data (0 logic into M20K!)
      b3w_v <= b3b_v;
      if (b3b_v) begin
       logic signed [11:0] bi_o, bq_o;
       bi_o = (f_c_mode == 2'd0) ? b3b_raw_i : clamp12((14'(b3b_iv_n) + 14'sd1) >>> 1);
       bq_o = (f_c_mode == 2'd0) ? b3b_raw_q : clamp12((14'(b3b_qv_n) + 14'sd1) >>> 1);
       b3w_last <= b3b_last;
       b3w_wa   <= b3b_x;
       b3w_wd   <= {b3b_lg, b3b_cg, b3b_y_out, bi_o, bq_o};
       b3w_v_wd <= {b3b_lg, b3b_cg, b3b_raw_y, b3b_iv_n, b3b_qv_n};
      end

      if (b3w_v && b3w_last) begin
       b3w_v <= 1'b0;
       if (f_bwd_launch_pre) begin
        emit_state <= S_PREFILL;
        prefill_cnt <= 6'd0;
       end else begin
        emit_state <= S_IDLE;
        job_done_tog_240 <= ~job_done_tog_240;
       end
      end
     end

     // -----------------------------------------------------------------------
     // S_PREFILL: 54 fast cycles (pipelined cal + 17-tap fill + 2x14 NLM warmup)
     // -----------------------------------------------------------------------
     S_PREFILL: begin
      if (prefill_cnt == 6'd0) begin
       iq_wp <= 5'd0;
       for (int k = 0; k < 5; k++) begin
        for (int j = 0; j < 2; j++) begin
         nlm_tm_h[k][j] <= 8'd0; nlm_mb_h[k][j] <= 8'd0;
         nlm_bm_h[k][j] <= 8'd0; nlm_mt_h[k][j] <= 8'd0;
        end
       end
       for (int r = 0; r < 3; r++) begin
        for (int j = 0; j < 3; j++) nlm_d1_h[r][j] <= 8'd0;
        for (int j = 0; j < 4; j++) nlm_d2_h[r][j] <= 8'd0;
       end
      end

      // Pipelined matrix calibration (cnt 1..7: load s7_ma/mb -> cnt 2..8: DSP in reg -> cnt 3..9: DSP out -> cnt 4..10: cal_*)
      if (prefill_cnt >= 6'd1 && prefill_cnt <= 6'd7) begin
       s7_mb_r <= $signed({5'd0, (prefill_cnt == 6'd1) ? f_luma_gain : f_chroma_gain});
       case (prefill_cnt)
        6'd1: s7_ma_r <= f_setup ? 14'sd2823  : 14'sd2611;
        6'd2: s7_ma_r <= f_setup ? 14'sd2700  : 14'sd2497;
        6'd3: s7_ma_r <= f_setup ? 14'sd1753  : 14'sd1621;
        6'd4: s7_ma_r <= f_setup ? -14'sd769  : -14'sd712;
        6'd5: s7_ma_r <= f_setup ? -14'sd1826 : -14'sd1689;
        6'd6: s7_ma_r <= f_setup ? -14'sd3119 : -14'sd2885;
        default: s7_ma_r <= f_setup ? 14'sd4802 : 14'sd4442;
       endcase
      end
      case (prefill_cnt)
       6'd4:  cal_cy  <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd5:  cal_cir <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd6:  cal_cqr <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd7:  cal_cig <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd8:  cal_cqg <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd9:  cal_cib <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       6'd10: cal_cqb <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       default: ;
      endcase

      // Shifts #1..#15 (cnt 4..18)
      if (prefill_cnt >= 6'd4 && prefill_cnt <= 6'd18) begin
       in_y15     <= in_y16;
       in_y16     <= y_wr_pack;
       iq_tap16_r <= iq_wr_pack;
       iq_wp      <= iq_wp + 5'd1;
      end

      // Load wy[0..5] = sr_y_mem[4..9] (cnt 19..24)
      if (prefill_cnt >= 6'd19 && prefill_cnt <= 6'd24) begin
       for (int k = 0; k < 5; k++) begin
        wy_top[k] <= wy_top[k + 1];
        wy_mid[k] <= wy_mid[k + 1];
        wy_bot[k] <= wy_bot[k + 1];
       end
       wy_top[5] <= sr_y_q[38:26];
       wy_mid[5] <= sr_y_q[25:13];
       wy_bot[5] <= sr_y_q[12:0];
      end

      // Direct 4-bit NLM warmup phase counter (no 6-bit subtractor before 14:1 mux!)
      if (prefill_cnt == 6'd23 || prefill_cnt == 6'd38) nlm_warm_ph <= 4'd0;
      else if (nlm_warmup_pass1 || nlm_warmup_pass2)    nlm_warm_ph <= nlm_warm_ph + 4'd1;

      // Shifts #16 (cnt=38) and #17 (cnt=53) — 1 cycle AFTER NLM diff pass finishes so pipelined NLM commits!
      if (prefill_cnt == 6'd38 || prefill_cnt == 6'd53) begin
       for (int k = 0; k < 5; k++) begin
        wy_top[k] <= wy_top[k + 1];
        wy_mid[k] <= wy_mid[k + 1];
        wy_bot[k] <= wy_bot[k + 1];
       end
       wy_top[5]  <= sr_y_q[38:26];
       wy_mid[5]  <= sr_y_q[25:13];
       wy_bot[5]  <= sr_y_q[12:0];
       in_y15     <= in_y16;
       in_y16     <= y_wr_pack;
       iq_tap16_r <= iq_wr_pack;
       iq_wp      <= iq_wp + 5'd1;
      end

      // Pre-load cy_col0, iq_center_r, iq_col_r for run_x=0
      if (prefill_cnt == 6'd51) begin
       cy_acc_t <= 14'($signed(sr_y_q[37:26]));
       cy_acc_m <= 14'($signed(sr_y_q[24:13]));
       cy_acc_b <= 14'($signed(sr_y_q[11:0]));
       clg_cur  <= {sr_y_q[38], sr_y_q[25], sr_y_q[12]};
      end
      if (prefill_cnt == 6'd52) begin
       cy_cur_t    <= 12'((cy_acc_t + 14'($signed(sr_y_q[37:26])) + 14'sd1) >>> 1);
       cy_cur_m    <= 12'((cy_acc_m + 14'($signed(sr_y_q[24:13])) + 14'sd1) >>> 1);
       cy_cur_b    <= 12'((cy_acc_b + 14'($signed(sr_y_q[11:0]))  + 14'sd1) >>> 1);
       iq_center_r <= iq_rd_pack;
      end
      if (prefill_cnt == 6'd53) begin
       iq_col_r   <= iq_rd_pack;
       emit_state <= S_RUN;
       run_x      <= 10'd0;
       run_ph     <= 4'd0;
      end else begin
       prefill_cnt <= prefill_cnt + 6'd1;
      end
     end

     // -----------------------------------------------------------------------
     // S_RUN: 14 fast_clk/px, 1-Lane Serial Bilateral + Pipelined Patch-NLM
     // -----------------------------------------------------------------------
     S_RUN: begin
      // 1. Shallow per-pixel Shadow/FlatY setup (ph=0..5 -> Ty/Tc ready at posedge 4, Sy/Sc at posedge 5!)
      case (run_ph)
       4'd0: begin
        logic signed [14:0] y_lp_sum;
        y_lp_sum = 15'($signed(wy_top[2][11:0])) + 15'($signed(wy_bot[2][11:0])) +
                   15'($signed(wy_mid[0][11:0])) + 15'($signed(wy_mid[4][11:0])) +
                   (15'(c_y_s0) <<< 2);
        y_lp_r <= y_lp_sum[14:3];
        gv_r   <= abs13(13'($signed(wy_bot[2][11:0])) - 13'($signed(wy_top[2][11:0])));
        gh1_r  <= abs13(13'($signed(wy_mid[3][11:0])) - 13'($signed(wy_mid[1][11:0])));
        gh2_r  <= abs13(13'($signed(wy_mid[4][11:0])) - 13'($signed(wy_mid[0][11:0])));
       end
       4'd1: begin
        logic [11:0] gmax1;
        gmax1    = (gv_r > gh1_r) ? gv_r : gh1_r;
        spread_r <= (gmax1 > gh2_r) ? gmax1 : gh2_r;
        sh_r     <= clamp16(14'((14'sd960 - 14'(y_lp_r)) >>> 5));
       end
       4'd2: begin
        logic [4:0] fl_v, fl_sc;
        fl_v = clamp16((14'sd104 - 14'($signed({2'b0, spread_r}))) >>> 2);
        case (f_y_mode)
         2'd1: fl_sc = 5'(((10'(fl_v) << 3) + 10'(fl_v) + 10'd8) >> 4);
         2'd2: fl_sc = 5'(((10'(fl_v) << 4) - (10'(fl_v) << 1) + 10'd8) >> 4);
         2'd3: fl_sc = fl_v;
         default: fl_sc = 5'd0;
        endcase
        eff_shy_r <= (fl_sc > sh_r) ? fl_sc : sh_r;
        sh_m1_b   <= f_Ty_diff; // pre-load Ty/Tc DSP B inputs (ZERO mux before DSP!)
        sh_m2_b   <= f_Tc_diff;
       end
       4'd3: begin // PURE FF -> DSP -> FF for Ty/Tc + pre-load Sy/Sc B inputs!
        sh_p1_r <= $signed({1'b0, eff_shy_r}) * sh_m1_b;
        sh_p2_r <= $signed({1'b0, sh_r})      * sh_m2_b;
        sh_m1_b <= $signed({8'd0, f_Sy_diff});
        sh_m2_b <= $signed({8'd0, f_Sc_diff});
       end
       4'd4: begin // Latch Ty_r/Tc_r + PURE FF -> DSP -> FF for Sy/Sc!
        Ty_r <= f_Ty_md + 13'(sh_p1_r >>> 4);
        Tc_r <= f_Tc_md + 13'(sh_p2_r >>> 4);
        sh_p1_r <= $signed({1'b0, eff_shy_r}) * sh_m1_b;
        sh_p2_r <= $signed({1'b0, sh_r})      * sh_m2_b;
       end
       4'd5: begin // Latch Sy_r/Sc_r!
        Sy_r <= f_Sy_md + 5'(sh_p1_r >>> 4);
        Sc_r <= f_Sc_md + 5'(sh_p2_r >>> 4);
       end
       default: ;
      endcase

      // 2. Serial 3-row chroma-luma smoother & iq_col_r updates
      case (run_ph)
       4'd0: begin
        cy_acc_t <= 14'($signed(sr_y_q[37:26]));
        cy_acc_m <= 14'($signed(sr_y_q[24:13]));
        cy_acc_b <= 14'($signed(sr_y_q[11:0]));
       end
       4'd1: begin
        cy_acc_t <= cy_acc_t + (14'($signed(sr_y_q[37:26])) <<< 1);
        cy_acc_m <= cy_acc_m + (14'($signed(sr_y_q[24:13])) <<< 1);
        cy_acc_b <= cy_acc_b + (14'($signed(sr_y_q[11:0]))  <<< 1);
        clg_col0_next <= {sr_y_q[38], sr_y_q[25], sr_y_q[12]};
       end
       4'd2: begin
        cy_cur_t <= 12'((cy_acc_t + 14'($signed(sr_y_q[37:26])) + 14'sd2) >>> 2);
        cy_cur_m <= 12'((cy_acc_m + 14'($signed(sr_y_q[24:13])) + 14'sd2) >>> 2);
        cy_cur_b <= 12'((cy_acc_b + 14'($signed(sr_y_q[11:0]))  + 14'sd2) >>> 2);
        clg_cur  <= clg_col0_next;
        iq_col_r <= iq_rd_pack;
       end
       4'd5: begin
        cy_acc_t <= 14'($signed(sr_y_q[37:26]));
        cy_acc_m <= 14'($signed(sr_y_q[24:13]));
        cy_acc_b <= 14'($signed(sr_y_q[11:0]));
        cy_cur_t <= 12'((14'($signed(wy_top[1][11:0])) + (14'($signed(wy_top[2][11:0])) <<< 1) + 14'($signed(wy_top[3][11:0])) + 14'sd2) >>> 2);
        cy_cur_b <= 12'((14'($signed(wy_bot[1][11:0])) + (14'($signed(wy_bot[2][11:0])) <<< 1) + 14'($signed(wy_bot[3][11:0])) + 14'sd2) >>> 2);
        clg_cur  <= {wy_top[2][12], wy_mid[2][12], wy_bot[2][12]};
       end
       4'd6: begin
        cy_acc_t <= cy_acc_t + (14'($signed(sr_y_q[37:26])) <<< 1);
        cy_acc_m <= cy_acc_m + (14'($signed(sr_y_q[24:13])) <<< 1);
        cy_acc_b <= cy_acc_b + (14'($signed(sr_y_q[11:0]))  <<< 1);
        clg_col0_next <= {sr_y_q[38], sr_y_q[25], sr_y_q[12]};
       end
       4'd7: begin
        cy_cur_t <= 12'((cy_acc_t + 14'($signed(sr_y_q[37:26])) + 14'sd2) >>> 2);
        cy_cur_m <= 12'((cy_acc_m + 14'($signed(sr_y_q[24:13])) + 14'sd2) >>> 2);
        cy_cur_b <= 12'((cy_acc_b + 14'($signed(sr_y_q[11:0]))  + 14'sd2) >>> 2);
        clg_cur  <= clg_col0_next;
        iq_col_r <= iq_rd_pack;
       end
       4'd10: begin
        cy_acc_t <= 14'($signed(sr_y_q[37:26]));
        cy_acc_m <= 14'($signed(sr_y_q[24:13]));
        cy_acc_b <= 14'($signed(sr_y_q[11:0]));
        clg_col0_next <= {sr_y_q[38], sr_y_q[25], sr_y_q[12]};
        cy_cur_t <= 12'((14'($signed(in_y15[37:26])) + 14'($signed(in_y16[37:26])) + 14'sd1) >>> 1);
        cy_cur_m <= 12'((14'($signed(in_y15[24:13])) + 14'($signed(in_y16[24:13])) + 14'sd1) >>> 1);
        cy_cur_b <= 12'((14'($signed(in_y15[11:0]))  + 14'($signed(in_y16[11:0]))  + 14'sd1) >>> 1);
        clg_cur  <= {in_y16[38], in_y16[25], in_y16[12]};
       end
       4'd11: begin
        cy_col0_next_t <= 12'((cy_acc_t + 14'($signed(sr_y_q[37:26])) + 14'sd1) >>> 1);
        cy_col0_next_m <= 12'((cy_acc_m + 14'($signed(sr_y_q[24:13])) + 14'sd1) >>> 1);
        cy_col0_next_b <= 12'((cy_acc_b + 14'($signed(sr_y_q[11:0]))  + 14'sd1) >>> 1);
       end
       4'd12: begin
        iq_col_r <= iq_rd_pack;
       end
       default: ;
      endcase

      // 3. Stage S0A -> S0B: capture 1-lane diffs
      s0b_v      <= 1'b1;
      s0b_ph     <= run_ph;
      s0b_x      <= run_x;
      s0b_lg     <= c_lg_s0; s0b_cg <= c_cg_s0;
      s0b_cy     <= c_y_s0;  s0b_ci <= c_i_s0; s0b_cq <= c_q_s0; s0b_yv <= c_yv_s0;
      s0b_y_lg   <= tap_y_s0[12];
      s0b_c_ok   <= tap_clg_s0 && tap_iq_s0[24];
      s0b_dy     <= 13'($signed(tap_y_s0[11:0])) - 13'(c_y_s0);
      s0b_dyc    <= 13'(tap_cy_s0) - 13'(c_yh_s0);
      s0b_di     <= 13'($signed(tap_iq_s0[23:12])) - 13'(c_i_s0);
      s0b_dq     <= 13'($signed(tap_iq_s0[11:0]))  - 13'(c_q_s0);
      s0b_is_mid <= (run_ph == 4'd1 || run_ph == 4'd4 || run_ph == 4'd9 || run_ph == 4'd12);

      // End of 14-phase pixel: shift rolling window
      if (run_ph == 4'd13) begin
       run_ph <= 4'd0;
       cy_cur_t <= cy_col0_next_t; cy_cur_m <= cy_col0_next_m; cy_cur_b <= cy_col0_next_b;
       clg_cur  <= clg_col0_next;
       iq_center_r <= iq_rd_pack;
       if (run_x < 10'd796) begin
        for (int k = 0; k < 5; k++) begin
         wy_top[k] <= wy_top[k + 1];
         wy_mid[k] <= wy_mid[k + 1];
         wy_bot[k] <= wy_bot[k + 1];
        end
        wy_top[5]  <= sr_y_q[38:26];
        wy_mid[5]  <= sr_y_q[25:13];
        wy_bot[5]  <= sr_y_q[12:0];
        in_y15     <= in_y16;
        in_y16     <= y_wr_pack;
        iq_tap16_r <= iq_wr_pack;
        iq_wp      <= iq_wp + 5'd1;
       end
       if (run_x == 10'd799) begin
        emit_state <= S_DRAIN;
        drain_cnt <= 8'd0;
       end else begin
        run_x <= run_x + 10'd1;
       end
      end else begin
       run_ph <= run_ph + 4'd1;
      end
     end

     S_DRAIN: begin
      if (drain_cnt >= 8'd145 && fast_pipe_empty) begin
       emit_state <= S_IDLE;
       job_done_tog_240 <= ~job_done_tog_240;
      end else if (drain_cnt < 8'd255) begin
       drain_cnt <= drain_cnt + 8'd1;
      end
     end
    endcase

    // ------------------------------------------------------------------------
    // Pipelined Patch-NLM Stage 0 (mux + sub13 -> nlm_diff_r)
    // ------------------------------------------------------------------------
    if (nlm_eval_en) begin
     for (int m = 0; m < 3; m++) nlm_diff_r[m] <= 13'(nlm_sA[m]) - 13'(nlm_rA[m]);
     nlm_s0b_ph    <= nlm_eval_ph;
     nlm_s0b_shift <= nlm_warmup_pass1 || nlm_warmup_pass2 || (emit_state == S_RUN && run_x < 10'd796);
    end

    // ------------------------------------------------------------------------
    // S0B -> S0C: cap8_abs13(nlm_diff_r) -> nlm_d + history shift + abs13(dy/dyc/di/dq)
    // ------------------------------------------------------------------------
    s0c_v      <= s0b_v;
    s0c_ph     <= s0b_ph;
    s0c_x      <= s0b_x;
    s0c_lg     <= s0b_lg; s0c_cg <= s0b_cg;
    s0c_cy     <= s0b_cy; s0c_ci <= s0b_ci; s0c_cq <= s0b_cq; s0c_yv <= s0b_yv;
    s0c_y_lg   <= s0b_y_lg;
    s0c_c_ok   <= s0b_c_ok;
    s0c_is_mid <= s0b_is_mid;
    s0c_dy     <= s0b_dy[8:0];
    s0c_di     <= s0b_di[9:0];
    s0c_dq     <= s0b_dq[9:0];
    begin
     logic [7:0] nd [0:2];
     for (int m = 0; m < 3; m++) nd[m] = cap8_abs13(nlm_diff_r[m]);
     if (s0b_v) begin
      s0c_ady  <= abs13(s0b_dy);
      s0c_adyc <= abs13(s0b_dyc);
      s0c_cd   <= {1'b0, abs13(s0b_di)} + {1'b0, abs13(s0b_dq)};
      case (s0b_ph)
       4'd0: begin
        s0c_sm_a0 <= nlm_tm_h[0][1]; s0c_sm_b0 <= nlm_tm_h[0][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mb_h[0][1]; s0c_sm_b1 <= nlm_mb_h[0][0]; s0c_sm_c1 <= nd[1];
       end
       4'd1: begin
        s0c_sm_a0 <= nlm_d2_h[0][3]; s0c_sm_b0 <= nlm_d2_h[0][2]; s0c_sm_c0 <= nlm_d2_h[0][1];
        s0c_sm_a1 <= nlm_d2_h[1][3]; s0c_sm_b1 <= nlm_d2_h[1][2]; s0c_sm_c1 <= nlm_d2_h[1][1];
        s0c_sm_a2 <= nlm_d2_h[2][3]; s0c_sm_b2 <= nlm_d2_h[2][2]; s0c_sm_c2 <= nlm_d2_h[2][1];
       end
       4'd2: begin
        s0c_sm_a0 <= nlm_bm_h[0][1]; s0c_sm_b0 <= nlm_bm_h[0][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mt_h[0][1]; s0c_sm_b1 <= nlm_mt_h[0][0]; s0c_sm_c1 <= nd[1];
       end
       4'd3: begin
        s0c_sm_a0 <= nlm_tm_h[1][1]; s0c_sm_b0 <= nlm_tm_h[1][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mb_h[1][1]; s0c_sm_b1 <= nlm_mb_h[1][0]; s0c_sm_c1 <= nd[1];
       end
       4'd4: begin
        s0c_sm_a0 <= nlm_d1_h[0][2]; s0c_sm_b0 <= nlm_d1_h[0][1]; s0c_sm_c0 <= nlm_d1_h[0][0];
        s0c_sm_a1 <= nlm_d1_h[1][2]; s0c_sm_b1 <= nlm_d1_h[1][1]; s0c_sm_c1 <= nlm_d1_h[1][0];
        s0c_sm_a2 <= nlm_d1_h[2][2]; s0c_sm_b2 <= nlm_d1_h[2][1]; s0c_sm_c2 <= nlm_d1_h[2][0];
       end
       4'd5: begin
        s0c_sm_a0 <= nlm_bm_h[1][1]; s0c_sm_b0 <= nlm_bm_h[1][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mt_h[1][1]; s0c_sm_b1 <= nlm_mt_h[1][0]; s0c_sm_c1 <= nd[1];
       end
       4'd6: begin
        s0c_sm_a0 <= nlm_tm_h[2][1]; s0c_sm_b0 <= nlm_tm_h[2][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mb_h[2][1]; s0c_sm_b1 <= nlm_mb_h[2][0]; s0c_sm_c1 <= nd[1];
       end
       4'd7: begin
        s0c_sm_a0 <= nlm_bm_h[2][1]; s0c_sm_b0 <= nlm_bm_h[2][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mt_h[2][1]; s0c_sm_b1 <= nlm_mt_h[2][0]; s0c_sm_c1 <= nd[1];
       end
       4'd8: begin
        s0c_sm_a0 <= nlm_tm_h[3][1]; s0c_sm_b0 <= nlm_tm_h[3][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mb_h[3][1]; s0c_sm_b1 <= nlm_mb_h[3][0]; s0c_sm_c1 <= nd[1];
       end
       4'd9: begin
        s0c_sm_a0 <= nlm_d1_h[0][1]; s0c_sm_b0 <= nlm_d1_h[0][0]; s0c_sm_c0 <= nlm_d1_now_r[0];
        s0c_sm_a1 <= nlm_d1_h[1][1]; s0c_sm_b1 <= nlm_d1_h[1][0]; s0c_sm_c1 <= nlm_d1_now_r[1];
        s0c_sm_a2 <= nlm_d1_h[2][1]; s0c_sm_b2 <= nlm_d1_h[2][0]; s0c_sm_c2 <= nlm_d1_now_r[2];
       end
       4'd10: begin
        s0c_sm_a0 <= nlm_bm_h[3][1]; s0c_sm_b0 <= nlm_bm_h[3][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mt_h[3][1]; s0c_sm_b1 <= nlm_mt_h[3][0]; s0c_sm_c1 <= nd[1];
       end
       4'd11: begin
        s0c_sm_a0 <= nlm_tm_h[4][1]; s0c_sm_b0 <= nlm_tm_h[4][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mb_h[4][1]; s0c_sm_b1 <= nlm_mb_h[4][0]; s0c_sm_c1 <= nd[1];
       end
       4'd12: begin
        s0c_sm_a0 <= nlm_d2_h[0][1]; s0c_sm_b0 <= nlm_d2_h[0][0]; s0c_sm_c0 <= nlm_d2_now_r[0];
        s0c_sm_a1 <= nlm_d2_h[1][1]; s0c_sm_b1 <= nlm_d2_h[1][0]; s0c_sm_c1 <= nlm_d2_now_r[1];
        s0c_sm_a2 <= nlm_d2_h[2][1]; s0c_sm_b2 <= nlm_d2_h[2][0]; s0c_sm_c2 <= nlm_d2_now_r[2];
       end
       default: begin
        s0c_sm_a0 <= nlm_bm_h[4][1]; s0c_sm_b0 <= nlm_bm_h[4][0]; s0c_sm_c0 <= nd[0];
        s0c_sm_a1 <= nlm_mt_h[4][1]; s0c_sm_b1 <= nlm_mt_h[4][0]; s0c_sm_c1 <= nd[1];
       end
      endcase
     end
     if (nlm_s0b_shift) begin
      case (nlm_s0b_ph)
       4'd0: begin nlm_tm_h[0][1] <= nlm_tm_h[0][0]; nlm_tm_h[0][0] <= nd[0]; nlm_mb_h[0][1] <= nlm_mb_h[0][0]; nlm_mb_h[0][0] <= nd[1]; end
       4'd1: begin for (int r = 0; r < 3; r++) nlm_d2_now_r[r] <= nd[r]; end
       4'd2: begin nlm_bm_h[0][1] <= nlm_bm_h[0][0]; nlm_bm_h[0][0] <= nd[0]; nlm_mt_h[0][1] <= nlm_mt_h[0][0]; nlm_mt_h[0][0] <= nd[1]; end
       4'd3: begin nlm_tm_h[1][1] <= nlm_tm_h[1][0]; nlm_tm_h[1][0] <= nd[0]; nlm_mb_h[1][1] <= nlm_mb_h[1][0]; nlm_mb_h[1][0] <= nd[1]; end
       4'd4: begin for (int r = 0; r < 3; r++) nlm_d1_now_r[r] <= nd[r]; end
       4'd5: begin nlm_bm_h[1][1] <= nlm_bm_h[1][0]; nlm_bm_h[1][0] <= nd[0]; nlm_mt_h[1][1] <= nlm_mt_h[1][0]; nlm_mt_h[1][0] <= nd[1]; end
       4'd6: begin nlm_tm_h[2][1] <= nlm_tm_h[2][0]; nlm_tm_h[2][0] <= nd[0]; nlm_mb_h[2][1] <= nlm_mb_h[2][0]; nlm_mb_h[2][0] <= nd[1]; end
       4'd7: begin nlm_bm_h[2][1] <= nlm_bm_h[2][0]; nlm_bm_h[2][0] <= nd[0]; nlm_mt_h[2][1] <= nlm_mt_h[2][0]; nlm_mt_h[2][0] <= nd[1]; end
       4'd8: begin nlm_tm_h[3][1] <= nlm_tm_h[3][0]; nlm_tm_h[3][0] <= nd[0]; nlm_mb_h[3][1] <= nlm_mb_h[3][0]; nlm_mb_h[3][0] <= nd[1]; end
       4'd9: begin for (int r = 0; r < 3; r++) begin nlm_d1_h[r][2] <= nlm_d1_h[r][1]; nlm_d1_h[r][1] <= nlm_d1_h[r][0]; nlm_d1_h[r][0] <= nlm_d1_now_r[r]; end end
       4'd10: begin nlm_bm_h[3][1] <= nlm_bm_h[3][0]; nlm_bm_h[3][0] <= nd[0]; nlm_mt_h[3][1] <= nlm_mt_h[3][0]; nlm_mt_h[3][0] <= nd[1]; end
       4'd11: begin nlm_tm_h[4][1] <= nlm_tm_h[4][0]; nlm_tm_h[4][0] <= nd[0]; nlm_mb_h[4][1] <= nlm_mb_h[4][0]; nlm_mb_h[4][0] <= nd[1]; end
       4'd12: begin for (int r = 0; r < 3; r++) begin nlm_d2_h[r][3] <= nlm_d2_h[r][2]; nlm_d2_h[r][2] <= nlm_d2_h[r][1]; nlm_d2_h[r][1] <= nlm_d2_h[r][0]; nlm_d2_h[r][0] <= nlm_d2_now_r[r]; end end
       default: begin nlm_bm_h[4][1] <= nlm_bm_h[4][0]; nlm_bm_h[4][0] <= nd[0]; nlm_mt_h[4][1] <= nlm_mt_h[4][0]; nlm_mt_h[4][0] <= nd[1]; end
      endcase
     end
    end

    // S0C -> S0D: 3 smooth121_8
    s0d_v <= s0c_v; s0d_ph <= s0c_ph; s0d_x <= s0c_x;
    s0d_lg <= s0c_lg; s0d_cg <= s0c_cg;
    s0d_cy <= s0c_cy; s0d_ci <= s0c_ci; s0d_cq <= s0c_cq; s0d_yv <= s0c_yv;
    s0d_y_lg <= s0c_y_lg; s0d_c_ok <= s0c_c_ok; s0d_is_mid <= s0c_is_mid;
    s0d_ady <= s0c_ady; s0d_adyc <= s0c_adyc; s0d_cd <= s0c_cd;
    s0d_dy <= s0c_dy; s0d_di <= s0c_di; s0d_dq <= s0c_dq;
    if (s0c_v) begin
     s0d_h0 <= smooth121_8(s0c_sm_a0, s0c_sm_b0, s0c_sm_c0);
     s0d_h1 <= smooth121_8(s0c_sm_a1, s0c_sm_b1, s0c_sm_c1);
     s0d_h2 <= smooth121_8(s0c_sm_a2, s0c_sm_b2, s0c_sm_c2);
    end

    // S0D -> S0E: final Patch-NLM pdist
    s0e_v <= s0d_v; s0e_ph <= s0d_ph; s0e_x <= s0d_x;
    s0e_lg <= s0d_lg; s0e_cg <= s0d_cg;
    s0e_cy <= s0d_cy; s0e_ci <= s0d_ci; s0e_cq <= s0d_cq; s0e_yv <= s0d_yv;
    s0e_y_lg <= s0d_y_lg; s0e_c_ok <= s0d_c_ok;
    s0e_ady <= s0d_ady; s0e_adyc <= s0d_adyc; s0e_cd <= s0d_cd;
    s0e_dy <= s0d_dy; s0e_di <= s0d_di; s0e_dq <= s0d_dq;
    if (s0d_v) begin
     s0e_pdist <= s0d_is_mid ? smooth121_8(s0d_h0, s0d_h1, s0d_h2)
                             : 8'((9'(s0d_h0) + 9'(s0d_h1) + 9'd1) >> 1);
    end

    // S0E -> S0F: 1-cycle alignment so tap 0 reads registered Ty_r/Tc_r on run_ph==5!
    s0f_v <= s0e_v; s0f_ph <= s0e_ph; s0f_x <= s0e_x;
    s0f_lg <= s0e_lg; s0f_cg <= s0e_cg;
    s0f_cy <= s0e_cy; s0f_ci <= s0e_ci; s0f_cq <= s0e_cq; s0f_yv <= s0e_yv;
    s0f_y_lg <= s0e_y_lg; s0f_c_ok <= s0e_c_ok;
    s0f_ady <= s0e_ady; s0f_adyc <= s0e_adyc; s0f_cd <= s0e_cd;
    s0f_dy <= s0e_dy; s0f_di <= s0e_di; s0f_dq <= s0e_dq; s0f_pdist <= s0e_pdist;

    // S0F -> S0G: range weights rw0_y, rw0_c using registered Ty_r/Tc_r/Sy_r/Sc_r!
    s0g_v <= s0f_v; s0g_ph <= s0f_ph; s0g_x <= s0f_x;
    s0g_lg <= s0f_lg; s0g_cg <= s0f_cg;
    s0g_cy <= s0f_cy; s0g_ci <= s0f_ci; s0g_cq <= s0f_cq; s0g_yv <= s0f_yv;
    s0g_y_lg <= s0f_y_lg; s0g_c_ok <= s0f_c_ok;
    s0g_dy <= s0f_dy; s0g_di <= s0f_di; s0g_dq <= s0f_dq;
    if (s0f_v) begin
     logic signed [13:0] y_num, c_num, yc_num;
     logic [4:0] wy_st, wc_st;
     y_num = (14'($signed({2'b0, s0f_ady})) >= 14'(Ty_r))
             ? 14'sd0
             : (14'(Ty_r) - 14'($signed({6'd0, s0f_pdist})));
     s0g_rw0_y <= clamp16(y_num >>> f_rsh_y);
     yc_num = 14'(f_Tyc) - 14'($signed({1'b0, s0f_adyc}));
     wy_st  = clamp16(yc_num >>> 3);
     c_num  = 14'(Tc_r) - 14'($signed({1'b0, s0f_cd}));
     wc_st  = clamp16(c_num >>> f_rsh_c);
     s0g_rw0_c <= (wy_st < wc_st) ? wy_st : wc_st;
     if (s0f_ph == 4'd13) begin
      s0g_Sy <= Sy_r;
      s0g_Sc <= Sc_r;
     end
    end

    // S0G -> S1: spatial weight multiply (1 LUT level!)
    s1_v <= s0g_v; s1_ph <= s0g_ph; s1_x <= s0g_x;
    s1_lg <= s0g_lg; s1_cg <= s0g_cg;
    s1_cy <= s0g_cy; s1_ci <= s0g_ci; s1_cq <= s0g_cq; s1_yv <= s0g_yv;
    s1_Sy <= s0g_Sy; s1_Sc <= s0g_Sc;
    s1_dy <= s0g_dy; s1_di <= s0g_di; s1_dq <= s0g_dq;
    if (s0g_v) begin
     s1_wy <= s0g_y_lg ? mul_sp_14ph(s0g_ph, s0g_rw0_y) : 7'd0;
     s1_wc <= s0g_c_ok ? mul_sp_c_14ph(s0g_ph, s0g_rw0_c) : 7'd0;
    end

    // S1 -> S2: PURE FF -> DSP -> FF (3 mults = 2 DSPs!)
    s2_v <= s1_v; s2_ph <= s1_ph; s2_x <= s1_x;
    s2_lg <= s1_lg; s2_cg <= s1_cg;
    s2_cy <= s1_cy; s2_ci <= s1_ci; s2_cq <= s1_cq; s2_yv <= s1_yv;
    s2_Sy <= s1_Sy; s2_Sc <= s1_Sc;
    s2_wy <= s1_wy; s2_wc <= s1_wc;
    if (s1_v) begin
     s2_py <= $signed({1'b0, s1_wy}) * s1_dy;
     s2_pi <= $signed({1'b0, s1_wc}) * s1_di;
     s2_pq <= $signed({1'b0, s1_wc}) * s1_dq;
    end

    // S2 -> S3 -> S4: 14-phase serial accumulate
    if (s2_v) begin
     if (s2_ph == 4'd0) begin
      acc_y  <= 20'(s2_py); acc_i <= 21'(s2_pi); acc_q <= 21'(s2_pq);
      acc_dy <= {3'd0, s2_wy}; acc_dc <= {3'd0, s2_wc};
     end else if (s2_ph != 4'd13) begin
      acc_y  <= acc_y  + 20'(s2_py); acc_i <= acc_i + 21'(s2_pi); acc_q <= acc_q + 21'(s2_pq);
      acc_dy <= acc_dy + {3'd0, s2_wy}; acc_dc <= acc_dc + {3'd0, s2_wc};
     end else begin
      tot_y  <= acc_y  + 20'(s2_py); tot_i <= acc_i + 21'(s2_pi); tot_q <= acc_q + 21'(s2_pq);
      tot_dy <= acc_dy + {3'd0, s2_wy}; tot_dc <= acc_dc + {3'd0, s2_wc};
      s4_v    <= 1'b1; s4_step <= 4'd0; s4_x <= s2_x;
      s4_lg   <= s2_lg; s4_cg <= s2_cg;
      s4_cy   <= s2_cy; s4_ci <= s2_ci; s4_cq <= s2_cq; s4_yv <= s2_yv;
      s4_Sy   <= s2_Sy; s4_Sc <= s2_Sc;
     end
    end

    // ------------------------------------------------------------------------
    // S4/S5: 10-step serial normalization (ALL DSP inputs & outputs registered!)
    //   step 0: load m10 = tot_dy * Sy
    //   step 1: mul10_r <= dy_sc; load m10 = tot_dc * Sc
    //   step 2: mul10_r <= dc_sc; recip_rom reads den_y (from step 1 mul10_r) -> arrives step 3!
    //   step 3: recip_y_r <= recip_q; recip_rom reads den_c (from step 2 mul10_r) -> arrives step 4!
    //   step 4: recip_c_r <= recip_q; load m10 = recip_y_r * Sy
    //   step 5: mul10_r <= eff_ry; load m10 = recip_c_r * Sc
    //   step 6: mul10_r <= eff_rc; load m21 = tot_y * eff_ry (from step 5 mul10_r)
    //   step 7: s5_prod <= prod_y; load m21 = tot_i * eff_rc (from step 6 mul10_r)
    //   step 8: y_filt_r <= clamp(s5_prod); s5_prod <= prod_i; load m21 = tot_q * eff_rc
    //   step 9: i_filt_r <= clamp(s5_prod); s5_prod <= prod_q
    //   step 10: q_filt_cur = clamp(s5_prod); write dh_mem & launch DH/JB!
    // ------------------------------------------------------------------------
    begin
     logic dh_launch_now;
     logic [9:0] dh_launch_cx;
     dh_launch_now = 1'b0;
     dh_launch_cx  = 10'd0;

     if (s4_v) begin
      logic signed [13:0] delta_s5;
      delta_s5 = 14'((s5_prod + 37'sd524288) >>> 20);
      // Registered DSPs (always compute from registered inputs -> pure FF->DSP->FF!)
      s4_mul10_r <= 15'(s4_m10_a_r) * 15'(s4_m10_b_r);
      s5_prod    <= s4_m21_a_r * $signed({1'b0, s4_m21_b_r});
      case (s4_step)
       4'd0: begin s4_m10_a_r <= tot_dy; s4_m10_b_r <= s4_Sy; s4_step <= 4'd1; end
       4'd1: begin s4_m10_a_r <= tot_dc; s4_m10_b_r <= s4_Sc; s4_step <= 4'd2; end
       4'd2: begin s4_step <= 4'd3; end // recip_rom reads den_y
       4'd3: begin recip_y_r <= recip_q; s4_step <= 4'd4; end // recip_rom reads den_c
       4'd4: begin recip_c_r <= recip_q; s4_m10_a_r <= recip_y_r; s4_m10_b_r <= s4_Sy; s4_step <= 4'd5; end
       4'd5: begin s4_m10_a_r <= recip_c_r; s4_m10_b_r <= s4_Sc; s4_step <= 4'd6; end
       4'd6: begin s4_m21_a_r <= 21'(tot_y); s4_m21_b_r <= s4_mul10_r; s4_step <= 4'd7; end
       4'd7: begin s4_m21_a_r <= tot_i;      s4_m21_b_r <= s4_mul10_r; s4_step <= 4'd8; end
       4'd8: begin
        y_filt_r   <= (f_y_mode != 2'd0 && s4_lg) ? clamp12(14'(s4_cy) + delta_s5) : s4_cy;
        s4_m21_a_r <= tot_q;
        s4_m21_b_r <= s4_m21_b_r;
        s4_step    <= 4'd9;
       end
       4'd9: begin
        i_filt_r <= (f_c_mode != 2'd0 && s4_cg) ? clamp12(14'(s4_ci) + delta_s5) : s4_ci;
        s4_step  <= 4'd10;
       end
       default: begin // step 10: finish Q, write dh_mem, launch DH/JB!
        logic signed [11:0] q_filt_cur, ym_cur;
        q_filt_cur = (f_c_mode != 2'd0 && s4_cg) ? clamp12(14'(s4_cq) + delta_s5) : s4_cq;
        ym_cur     = 12'((14'(s4_yv) + 14'(y_filt_r) + 14'sd1) >>> 1);
        dh_mem_we  <= 1'b1;
        dh_mem_wa  <= s4_x[3:0];
        dh_mem_wlo <= {s4_lg, s4_cg, y_filt_r, ym_cur, i_filt_r};
        dh_mem_whi <= q_filt_cur;
        if (s4_x == 10'd0) begin
         dh_tail <= 3'd0; dh_tail_ph <= 4'd0;
        end else if (s4_x >= 10'd6) begin
         dh_launch_now = 1'b1; dh_launch_cx = s4_x - 10'd6;
         if (s4_x == 10'd799) begin
          dh_tail <= 3'd6; dh_tail_ph <= 4'd0; dh_tail_cx <= 10'd794;
         end
        end
        s4_v <= 1'b0; s4_step <= 4'd0;
       end
      endcase
     end

     if (!dh_launch_now && dh_tail != 3'd0) begin
      if (dh_tail_ph == 4'd13) begin
       dh_tail_ph <= 4'd0; dh_tail <= dh_tail - 3'd1;
       dh_launch_now = 1'b1; dh_launch_cx = dh_tail_cx;
       dh_tail_cx <= dh_tail_cx + 10'd1;
      end else begin
       dh_tail_ph <= dh_tail_ph + 4'd1;
      end
     end

     // -----------------------------------------------------------------------
     // 13-Tap Serial De-Halo Stage A + 1-Lane JB-Chroma Stage 1
     //   1-cycle M20K output register (dh_tap_*) separates M20K from comparators!
     //   dh_ph==0..12 issues reads -> dh_tap_v pulses 13x (dh_tap_ph==1..13)
     // -----------------------------------------------------------------------
     dh_tap_v <= dh_active && (dh_ph >= 4'd1);
     if (dh_active && (dh_ph >= 4'd1)) begin
      dh_tap_ph   <= dh_ph; // 1 = center k=6, 2..13 = 12 neighbors!
      dh_tap_cx   <= dh_cx;
      dh_tap_lo_r <= dh_rd_lo_q;
      dh_tap_hi_r <= dh_rd_hi_q;
     end

     if (dh_active) begin
      if (dh_ph == 4'd13) begin
       dh_ph <= 4'd0;
       if (!dh_launch_now) dh_active <= 1'b0;
      end else begin
       dh_ph <= dh_ph + 4'd1;
      end
     end
     if (dh_launch_now) begin
      dh_active <= 1'b1; dh_ph <= 4'd0; dh_cx <= dh_launch_cx;
     end

     jb1_v <= 1'b0;
     if (dh_tap_v) begin
      if (dh_tap_ph == 4'd1) begin
       dh_c_lg <= dh_tap_lo_r[37]; dh_c_cg <= dh_tap_lo_r[36];
       dh_c_y  <= $signed(dh_tap_lo_r[35:24]); dh_c_ym <= $signed(dh_tap_lo_r[23:12]);
       dh_c_i  <= $signed(dh_tap_lo_r[11:0]);  dh_c_q  <= $signed(dh_tap_hi_r);
       dh_l_sum3 <= 14'sd0; dh_l_hi3 <= -12'sd2048; dh_l_lo3 <= 12'sd2047;
       dh_l_bm2  <= 12'sd0; dh_l_pkn <= -12'sd2048; dh_l_pkf <= -12'sd2048;
       dh_r_sum3 <= 14'sd0; dh_r_hi3 <= -12'sd2048; dh_r_lo3 <= 12'sd2047;
       dh_r_bm2  <= 12'sd0; dh_r_pkn <= -12'sd2048; dh_r_pkf <= -12'sd2048;
      end else begin
       logic t_lg, t_cg, ok_k;
       logic signed [11:0] t_y, t_ym, t_i, t_q, yn_k, yv_k, ik, qk;
       logic [2:0] abs_d;
       t_lg = dh_tap_lo_r[37]; t_cg = dh_tap_lo_r[36];
       t_y  = $signed(dh_tap_lo_r[35:24]); t_ym = $signed(dh_tap_lo_r[23:12]);
       t_i  = $signed(dh_tap_lo_r[11:0]);  t_q  = $signed(dh_tap_hi_r);
       yn_k = t_lg ? t_y : dh_c_y;

       case (dh_tap_ph)
        4'd2: begin if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
        4'd3: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
        4'd4: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
        4'd5: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
        4'd6: begin dh_l_bm2 <= yn_k; if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
        4'd7: begin if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
        4'd8: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; end
        4'd9: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; dh_r_bm2 <= yn_k; end
        4'd10: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
        4'd11: begin if (yn_k > dh_l_pkf) dh_l_pkf <= yn_k; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
        4'd12: begin if (yn_k > dh_l_pkf) dh_l_pkf <= yn_k; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
        default: begin // dh_tap_ph==13: pre-compute l_peak & r_peak cleanly!
         logic signed [11:0] l_pkf_fin;
         l_pkf_fin = (yn_k > dh_l_pkf) ? yn_k : dh_l_pkf;
         dhb_active <= 1'b1; dhb_step <= 4'd0;
         dhb_c_lg <= dh_c_lg; dhb_c_y <= dh_c_y;
         dhb_l_sum3 <= dh_l_sum3; dhb_l_hi3 <= dh_l_hi3; dhb_l_lo3 <= dh_l_lo3;
         dhb_l_bm2  <= dh_l_bm2;  dhb_l_pkn <= dh_l_pkn;
         dhb_l_peak <= (dh_l_pkn > l_pkf_fin) ? dh_l_pkn : l_pkf_fin;
         dhb_r_sum3 <= dh_r_sum3; dhb_r_hi3 <= dh_r_hi3; dhb_r_lo3 <= dh_r_lo3;
         dhb_r_bm2  <= dh_r_bm2;  dhb_r_pkn <= dh_r_pkn;
         dhb_r_peak <= (dh_r_pkn > dh_r_pkf) ? dh_r_pkn : dh_r_pkf;
        end
       endcase

       ok_k = t_lg && t_cg;
       yv_k = ok_k ? t_ym : dh_c_ym;
       ik   = ok_k ? t_i  : dh_c_i;
       qk   = ok_k ? t_q  : dh_c_q;
       case (dh_tap_ph)
        4'd2, 4'd13: abs_d = 3'd6;
        4'd3, 4'd12: abs_d = 3'd5;
        4'd4, 4'd11: abs_d = 3'd4;
        4'd5, 4'd10: abs_d = 3'd3;
        4'd6, 4'd9:  abs_d = 3'd2;
        default:     abs_d = 3'd1;
       endcase
       jb1_v <= 1'b1; jb1_ok <= ok_k;
       jb1_first <= (dh_tap_ph == 4'd2); jb1_last <= (dh_tap_ph == 4'd13);
       jb1_abs_d <= abs_d;
       jb1_dy <= abs13(13'(yv_k) - 13'(dh_c_ym));
       jb1_di <= 13'(ik) - 13'(dh_c_i);
       jb1_dq <= 13'(qk) - 13'(dh_c_q);
       jb1_x <= dh_tap_cx; jb1_c_lg <= dh_c_lg; jb1_c_cg <= dh_c_cg;
       jb1_c_i <= dh_c_i; jb1_c_q <= dh_c_q;
       if (dh_tap_ph == 4'd2) begin
        jb_ymin_r <= (yv_k < dh_c_ym) ? yv_k : dh_c_ym;
        jb_ymax_r <= (yv_k > dh_c_ym) ? yv_k : dh_c_ym;
       end else begin
        if (yv_k < jb_ymin_r) jb_ymin_r <= yv_k;
        if (yv_k > jb_ymax_r) jb_ymax_r <= yv_k;
       end
      end
     end

     // -----------------------------------------------------------------------
     // De-Halo Stage B (14 shallow 1-op steps: 0..6 left, 7..13 right) -> S5D!
     // -----------------------------------------------------------------------
     if (dhb_active) begin
      case (dhb_step)
       4'd0, 4'd7: begin
        logic is_r;
        logic signed [11:0] hi3, lo3, bm2, pkn, peak_v;
        is_r   = (dhb_step == 4'd7);
        hi3    = is_r ? dhb_r_hi3  : dhb_l_hi3;
        lo3    = is_r ? dhb_r_lo3  : dhb_l_lo3;
        bm2    = is_r ? dhb_r_bm2  : dhb_l_bm2;
        pkn    = is_r ? dhb_r_pkn  : dhb_l_pkn;
        peak_v = is_r ? dhb_r_peak : dhb_l_peak;
        dhb_bg_r    <= 12'((is_r ? dhb_r_sum3 : dhb_l_sum3) - 14'(hi3) - 14'(lo3));
        dhb_hi3_r   <= hi3;
        dhb_lo3_r   <= lo3;
        dhb_bgmax_r <= (bm2 > hi3) ? bm2 : hi3;
        dhb_pkn_r   <= pkn;
        dhb_peak_r  <= peak_v;
        if (is_r) dhb_lift_prod_r <= 13'(dhb_def_c_prev) * 13'(dhb_w_eff[3:0]);
        dhb_step <= dhb_step + 4'd1;
       end
       4'd1, 4'd8: begin
        logic signed [12:0] rim, spr, opp, near_d, def_d;
        logic signed [13:0] rim_pos, ratio_lim;
        rim    = 13'(dhb_peak_r)  - 13'(dhb_bg_r);
        spr    = 13'(dhb_hi3_r)   - 13'(dhb_lo3_r);
        opp    = 13'(dhb_bgmax_r) - 13'(dhb_bg_r);
        near_d = 13'(dhb_pkn_r)   - 13'(dhb_c_y);
        def_d  = 13'(dhb_bg_r)    - 13'(dhb_c_y);
        dhb_w_rim  <= clamp16((14'(rim) - 14'sd224) >>> 4);
        dhb_w_flat <= clamp16((14'sd192 - 14'(spr)) >>> 3);
        dhb_w_opp  <= clamp16((14'sd160 - 14'(opp)) >>> 3);
        dhb_w_near <= clamp16((14'(near_d) - 14'sd32) >>> 3);
        rim_pos    = (rim > 13'sd0) ? 14'(rim) : 14'sd0;
        ratio_lim  = ((rim_pos <<< 1) + rim_pos) >>> 3;
        dhb_w_depth <= clamp16((ratio_lim + 14'sd128 - 14'(def_d)) >>> 3);
        if (def_d <= 13'sd0) dhb_def_c <= 9'd0;
        else if (def_d >= $signed({4'd0, f_dhb_cap_q4})) dhb_def_c <= f_dhb_cap_q4;
        else dhb_def_c <= def_d[8:0];
        if (dhb_step == 4'd8) dhb_lift_l <= 9'((dhb_lift_prod_r + 13'd8) >> 4);
        dhb_step <= dhb_step + 4'd1;
       end
       4'd2, 4'd9:  begin dhb_w1 <= m5_out; dhb_step <= dhb_step + 4'd1; end
       4'd3, 4'd10: begin dhb_w2 <= m5_out; dhb_step <= dhb_step + 4'd1; end
       4'd4, 4'd11: begin dhb_w3 <= m5_out; dhb_step <= dhb_step + 4'd1; end
       4'd5, 4'd12: begin dhb_w4 <= m5_out; dhb_step <= dhb_step + 4'd1; end
       4'd6: begin
        dhb_w_eff      <= m5_out;
        dhb_def_c_prev <= dhb_def_c;
        dhb_step       <= 4'd7;
       end
       default: begin // step 13: launch feed-forward S5D (right lift + shadow coring -> S6)!
        s5d_v      <= 1'b1;
        s5d_step   <= 3'd0;
        s5d_lg     <= jb5_lg;
        s5d_cg     <= jb5_cg;
        s5d_x      <= jb5_x;
        s5d_cy     <= dhb_c_y;
        s5d_i      <= jb5_i_out;
        s5d_q      <= jb5_q;
        s5d_lift_l <= dhb_lift_l;
        s5d_def_r  <= dhb_def_c;
        s5d_weff_r <= m5_out;
        if (!(dh_tap_v && dh_tap_ph == 4'd13)) dhb_active <= 1'b0;
        dhb_step <= 4'd0;
       end
      endcase
     end

     // -----------------------------------------------------------------------
     // Feed-forward S5D (5 shallow 1-op cycles): right lift -> y_dh -> shadow coring -> S6!
     // -----------------------------------------------------------------------
     if (s5d_v) begin
      case (s5d_step)
       3'd0: begin // PURE FF -> DSP -> FF for right lift!
        dhb_lift_prod_r <= 13'(s5d_def_r) * 13'(s5d_weff_r[3:0]);
        s5d_step <= 3'd1;
       end
       3'd1: begin // y_dh_fin + cm_v
        logic [8:0] lift_r, lift_max;
        lift_r   = 9'((dhb_lift_prod_r + 13'd8) >> 4);
        lift_max = (s5d_lift_l > lift_r) ? s5d_lift_l : lift_r;
        s5d_y_dh <= (f_dh_mode != 2'd0 && s5d_lg)
                    ? clamp12(14'(s5d_cy) + 14'({5'd0, lift_max}))
                    : s5d_cy;
        s5d_cm   <= {1'b0, abs13(13'(s5d_i))} + {1'b0, abs13(13'(s5d_q))};
        s5d_step <= 3'd2;
       end
       3'd2: begin // ud4, cs4
        s5d_ud4  <= clamp16((14'sd224 - 14'(s5d_y_dh)) >>> 3);
        s5d_cs4  <= clamp16((14'sd56 - 14'($signed({1'b0, s5d_cm}))) >>> 1);
        s5d_step <= 3'd3;
       end
       3'd3: begin // uc4 -> keep5
        logic [4:0] uc4, att4;
        if (f_c_mode >= 2'd2 && s5d_lg && s5d_cg && s5d_y_dh < 12'sd224 && s5d_cm < 13'd56) begin
         uc4  = 5'((10'(s5d_ud4) * 10'(s5d_cs4) + 10'd8) >> 4);
         att4 = (f_c_mode == 2'd3) ? ((uc4 >> 1) + (uc4 >> 3)) : (uc4 >> 1);
         s5d_keep5 <= 5'd16 - att4;
        end else begin
         s5d_keep5 <= 5'd16;
        end
        s5d_step <= 3'd4;
       end
       default: begin // step 4: core_dark_ch -> launch S6!
        s6_v    <= 1'b1;
        s6_step <= 3'd0;
        s6_x    <= s5d_x;
        s6_lg   <= s5d_lg;
        s6_cg   <= s5d_cg;
        s6_y    <= s5d_y_dh;
        s6_i    <= core_dark_ch(s5d_i, s5d_keep5);
        s6_q    <= core_dark_ch(s5d_q, s5d_keep5);
        s5d_v   <= 1'b0;
        s5d_step <= 3'd0;
       end
      endcase
     end

     // -----------------------------------------------------------------------
     // 1-Lane JB-Chroma Pipeline: JB1 -> JB2 -> JB3 -> JB4 -> JB5 (registered DSPs!)
     // -----------------------------------------------------------------------
     jb2_v <= jb1_v; jb2_first <= jb1_first; jb2_last <= jb1_last;
     jb2_x <= jb1_x; jb2_c_lg <= jb1_c_lg; jb2_c_cg <= jb1_c_cg;
     jb2_c_i <= jb1_c_i; jb2_c_q <= jb1_c_q;
     jb2_di <= jb1_di; jb2_dq <= jb1_dq;
     if (jb1_v) begin
      logic [3:0] g_idx;
      logic [4:0] g_val, w_sp;
      g_idx = (jb1_dy[11:3] >= 9'd15) ? 4'd15 : jb1_dy[6:3];
      g_val = jb_gauss_lut(g_idx);
      case (jb1_abs_d)
       3'd6, 3'd5: w_sp = g_val + (g_val >> 1);
       3'd4, 3'd3: w_sp = g_val + (g_val >> 2);
       default:    w_sp = g_val;
      endcase
      jb2_w <= jb1_ok ? w_sp : 5'd0;
      if (jb1_last) begin
       // Pipelined g_rng -> multiply by f_jb_str_m on jb2_last (1 op per cycle!)
       jb_g_rng_r <= clamp16((14'(jb_ymax_r) - 14'(jb_ymin_r) - 14'sd36) >>> 2);
      end
     end

     jb3_v <= jb2_v; jb3_first <= jb2_first; jb3_last <= jb2_last;
     jb3_x <= jb2_x; jb3_c_lg <= jb2_c_lg; jb3_c_cg <= jb2_c_cg;
     jb3_c_i <= jb2_c_i; jb3_c_q <= jb2_c_q;
     if (jb2_v) begin
      jb_ws_r <= jb_ws_next;
      jb3_pi  <= 19'(jb2_di) * $signed({14'd0, jb2_w});
      jb3_pq  <= 19'(jb2_dq) * $signed({14'd0, jb2_w});
      if (jb2_last) jb_bl_hold <= 5'((10'(jb_g_rng_r) * 10'(f_jb_str_m) + 10'd8) >> 4);
     end

     if (jb3_v) begin
      logic signed [21:0] ni_n, nq_n;
      ni_n = (jb3_first ? 22'sd0 : jb_ni_r) + 22'(jb3_pi);
      nq_n = (jb3_first ? 22'sd0 : jb_nq_r) + 22'(jb3_pq);
      jb_ni_r <= ni_n; jb_nq_r <= nq_n;
      if (jb3_last) begin
       jb5_v <= 1'b1; jb5_step <= 3'd0;
       jb5_x <= jb3_x; jb5_lg <= jb3_c_lg; jb5_cg <= jb3_c_cg;
       jb5_en <= (f_cti_mode != 2'd0 && jb3_c_lg && jb3_c_cg);
       jb5_i <= jb3_c_i; jb5_q <= jb3_c_q;
       jb5_ni <= ni_n; jb5_nq <= nq_n;
       jb5_norm_a_r <= ni_n; // pre-load I norm input!
       jb5_inv <= jb_inv_r; jb5_bl <= jb_bl_hold;
      end
     end

     // JB5: 6-step serial norm + blend (ALL DSP inputs & outputs registered -> FF->DSP->FF!)
     if (jb5_v) begin
      jb5_norm_p <= 36'(jb5_norm_a_r) * $signed({23'd0, jb5_inv});
      jb5_bl_p   <= 19'(jb5_bl_a_r)   * $signed({14'd0, jb5_bl});
      case (jb5_step)
       3'd0: begin jb5_norm_a_r <= jb5_nq; jb5_step <= 3'd1; end // norm_p <= ni*inv
       3'd1: begin // norm_p <= nq*inv; jb5_di ready from step 0 norm_p!
        jb5_di <= 13'((jb5_norm_p + 36'sd32768) >>> 16);
        jb5_bl_a_r <= 13'((jb5_norm_p + 36'sd32768) >>> 16);
        jb5_step <= 3'd2;
       end
       3'd2: begin // bl_p <= di*bl; jb5_dq ready from step 1 norm_p!
        jb5_dq <= 13'((jb5_norm_p + 36'sd32768) >>> 16);
        jb5_bl_a_r <= 13'((jb5_norm_p + 36'sd32768) >>> 16);
        jb5_step <= 3'd3;
       end
       3'd3: begin // bl_p <= dq*bl; finalize I from step 2 bl_p!
        jb5_i_out <= (jb5_en && jb5_bl != 5'd0)
                     ? clamp12(14'(jb5_i) + 14'((jb5_bl_p + 19'sd8) >>> 4))
                     : jb5_i;
        jb5_step <= 3'd4;
       end
       default: begin // step 4: finalize Q from step 3 bl_p!
        jb5_q <= (jb5_en && jb5_bl != 5'd0)
                 ? clamp12(14'(jb5_q) + 14'((jb5_bl_p + 19'sd8) >>> 4))
                 : jb5_q;
        jb5_v <= 1'b0; jb5_step <= 3'd0;
       end
      endcase
     end

     // -----------------------------------------------------------------------
     // S6 -> S7M -> S7 -> S7B -> s7_skid (PURE FF->DSP->FF + split add/dither!)
     // -----------------------------------------------------------------------
     s7m_v <= s6_v; s7m_step <= s6_step; s7m_x <= s6_x; s7m_lg <= s6_lg; s7m_cg <= s6_cg;
     if (s6_v) begin
      if (OUTPUT_YCBCR10) begin
       // C4: 5-step direct AGC-normalized Y10/Cr10/Cb10 (skips G row & 240 MHz Bayer dither!)
       case (s6_step)
        3'd0: begin s7_ma_r <= 14'(s6_y); s7_mb_r <= cal_cy;  end
        3'd1: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cir; end
        3'd2: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqr; end
        3'd3: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cib; end
        default: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqb; end
       endcase
       if (s6_step == 3'd4) begin s6_v <= 1'b0; s6_step <= 3'd0; end
       else s6_step <= s6_step + 3'd1;
      end else begin
       case (s6_step)
        3'd0: begin s7_ma_r <= 14'(s6_y); s7_mb_r <= cal_cy;  end
        3'd1: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cir; end
        3'd2: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqr; end
        3'd3: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cig; end
        3'd4: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqg; end
        3'd5: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cib; end
        default: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqb; end
       endcase
       if (s6_step == 3'd6) begin s6_v <= 1'b0; s6_step <= 3'd0; end
       else s6_step <= s6_step + 3'd1;
      end
     end

     // Dedicated unconditional (pipe_en_f-only) DSP input & output registers -> packs 100% inside hard Agilex 5 DSP!
     s7_ma_d   <= s7_ma_r;
     s7_mb_d   <= s7_mb_r;
     s7m2_v    <= s7m_v; s7m2_step <= s7m_step; s7m2_x <= s7m_x; s7m2_lg <= s7m_lg; s7m2_cg <= s7m_cg;
     s7_prod_r <= s7_ma_d * s7_mb_d;
     s7_v      <= s7m2_v; s7_step <= s7m2_step; s7_x <= s7m2_x; s7_lg <= s7m2_lg; s7_cg <= s7m2_cg;

     // Stage S7A: accumulate 28-bit sum ONLY (<= 1.8 ns!)
     s7b_v <= 1'b0;
     if (s7_v) begin
      logic signed [26:0] s7p_s;
      s7p_s = $signed(s7_prod_r[26:0]);
      if (OUTPUT_YCBCR10) begin
       case (s7_step)
        3'd0: begin s7b_v <= 1'b1; s7b_ch <= 2'd0; s7b_sum <= 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
        3'd1: s7_acc <= s7p_s;
        3'd2: begin s7b_v <= 1'b1; s7b_ch <= 2'd1; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
        3'd3: s7_acc <= s7p_s;
        default: begin s7b_v <= 1'b1; s7b_ch <= 2'd2; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
       endcase
      end else begin
       case (s7_step)
        3'd0: s7_y_term <= s7p_s;
        3'd1: s7_acc    <= s7_y_term + s7p_s;
        3'd2: begin s7b_v <= 1'b1; s7b_ch <= 2'd0; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
        3'd3: s7_acc    <= s7_y_term + s7p_s;
        3'd4: begin s7b_v <= 1'b1; s7b_ch <= 2'd1; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
        3'd5: s7_acc    <= s7_y_term + s7p_s;
        default: begin s7b_v <= 1'b1; s7b_ch <= 2'd2; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_x <= s7_x; s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
       endcase
      end
     end

     // Stage S7B: 10-bit YCbCr clamp (C4) or Bayer dither + clamp8 (legacy RGB8) -> s7_skid
     if (s7b_v) begin
      if (OUTPUT_YCBCR10) begin
       logic [9:0] ch10;
       ch10 = (s7b_ch == 2'd0)
              ? clamp10_s28((s7b_sum + 28'sd2048) >>> 12)
              : clamp10_s28(28'sd512 + ((s7b_sum + 28'sd4096) >>> 13));
       case (s7b_ch)
        2'd0: y10_hold  <= ch10;
        2'd1: cr10_hold <= ch10;
        default: begin
         s7_skid_v     <= 1'b1;
         s7_skid_rgb   <= 24'd0;
         s7_skid_ycbcr <= s7b_lg ? {y10_hold, cr10_hold, ch10} : {10'd0, 10'd512, 10'd512};
         s7_skid_lg    <= s7b_lg;
         s7_skid_cg    <= s7b_cg;
         s7_skid_x     <= s7b_x;
        end
       endcase
      end else begin
       logic [3:0] b_idx;
       logic [7:0] ch8;
       b_idx = bayer4x4({~f_slot[0], f_parity}, s7b_x[1:0]);
       ch8   = clamp8_dither(s7b_sum, b_idx);
       case (s7b_ch)
        2'd0: rgb_r_hold <= ch8;
        2'd1: rgb_g_hold <= ch8;
        default: begin
         s7_skid_v     <= 1'b1;
         s7_skid_rgb   <= s7b_lg ? {rgb_r_hold, rgb_g_hold, ch8} : 24'd0;
         s7_skid_ycbcr <= {10'd0, 10'd512, 10'd512};
         s7_skid_lg    <= s7b_lg;
         s7_skid_cg    <= s7b_cg;
         s7_skid_x     <= s7b_x;
        end
       endcase
      end
     end
    end
   end
  end
 end

 assign drain_idle = !collecting && !emit_busy && !out_valid && !in_valid;
endmodule
