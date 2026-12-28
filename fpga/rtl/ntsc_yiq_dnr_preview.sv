// Active-line 3-row rolling YIQ buffer + Phase 2 PQ Preview Engine:
//   - B5: RF-Envelope-Driven Heteroscedastic f^2-Subband Wiener Luma Denoiser
//         (auto back-porch MAD noise floor + 7-tap Y_low/Y_hi splitter + 3x5 local variance Wiener)
//   - Chroma 2-Pass Zero-Phase IIR + Joint-Luma-Gated 5x3 Shadow Chroma Bilateral + #2++ Ultra-Dark Coring
//   - 13-Tap Rim-Guided De-Halo (strictly additive dark-trench lift around bright rims; zero bright-strip cuts)
//   - B4c: 13-Tap Matched-LPF Chroma-from-Luma (CfL) Super-Resolution (with R^2 neutrality & gamut clamp)
//   - C4: Direct 10-bit YCbCr10 / legacy RGB8+Bayer output with Broadcast AGC matrix calibration
//
// Zero DDR; 80 MHz clk I/O + 240 MHz fast_clk 1-lane serial compute engine (1:3 phase-aligned core_pll).
// Every 240 MHz stage is cleanly pipelined (<=2-3 LUT levels, FF->DSP->FF, registered pipe_en_f).
module ntsc_yiq_dnr_preview #(
 parameter bit USE_LINE_SETUP = 0,
 parameter bit OUTPUT_YCBCR10 = 0,
 parameter bit PAL_MODE = 1'b0,
 localparam int OUT_Y_W = PAL_MODE ? 10 : 9
)(
 input logic clk,
 input wire  fast_clk,
 input logic reset, setup_75,
 input logic in_setup = 1'b1,
 input logic [8:0] luma_gain_q8 = 9'd256, chroma_gain_q8 = 9'd256,
 input logic [1:0] dnr_y_mode, dnr_c_mode,
 input logic [1:0] dehalo_mode = 2'd0,
 input logic [1:0] cti_mode = 2'd0,
 input logic cfl_en = 1'b0,
 input logic b5_wiener_en = 1'b0,
 input logic [3:0] b5_slope = 4'd4,
 output logic [1:0] dnr_y_applied, dnr_c_applied,
 output logic [1:0] dehalo_applied,
 output logic [1:0] cti_applied,
 output logic ire0_applied,
 output logic [7:0] b5_sig_h0,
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
 output logic [9:0] out_x, output logic [OUT_Y_W-1:0] out_y,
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

 function automatic logic [1:0] next_cbank(input logic [1:0] b);
  next_cbank = PAL_MODE ? (b + 2'd1) : ((b == 2'd2) ? 2'd0 : (b + 2'd1));
 endfunction

 function automatic logic signed [8:0] clamp9s(input logic signed [13:0] v);
  if (v > 14'sd255) clamp9s = 9'sd255;
  else if (v < -14'sd256) clamp9s = -9'sd256;
  else clamp9s = v[8:0];
 endfunction

 function automatic logic signed [9:0] clamp10s(input logic signed [13:0] v);
  if (v > 14'sd511) clamp10s = 10'sd511;
  else if (v < -14'sd512) clamp10s = -10'sd512;
  else clamp10s = v[9:0];
 endfunction

 function automatic logic signed [9:0] pick_yh_bank(
  input logic [1:0] b, input logic [1:0][9:0] d01, input logic [1:0][9:0] d23
 );
  case (b)
   2'd0: pick_yh_bank = $signed(d01[0]);
   2'd1: pick_yh_bank = $signed(d01[1]);
   2'd2: pick_yh_bank = $signed(d23[0]);
   default: pick_yh_bank = $signed(d23[1]);
  endcase
 endfunction

 function automatic logic [37:0] pick_bank4(
  input logic [1:0] b, input logic [37:0] d0, d1, d2, d3
 );
  case (b)
   2'd0: pick_bank4 = d0;
   2'd1: pick_bank4 = d1;
   2'd2: pick_bank4 = d2;
   default: pick_bank4 = d3;
  endcase
 endfunction

 function automatic logic [37:0] pick_bank3(
  input logic [1:0] b, input logic [37:0] d0, d1, d2
 );
  case (b)
   2'd0: pick_bank3 = d0;
   2'd1: pick_bank3 = d1;
   default: pick_bank3 = d2;
  endcase
 endfunction

 // ---------------------------------------------------------------------------
 // Merged 1024x13 Reciprocal ROM (240 MHz fast_clk, 1 M20K instead of 2!):
 //   [0..511]:    cfl_recip_rom (13b) — read ONLY at cfl_active && cfl_st==3 (slot 9 mod 14)
 //   [512..1023]: recip_rom     (10b) — read ONLY at s4_v       && s4_step==3 (slot 5 mod 14)
 // ---------------------------------------------------------------------------
 (* ramstyle = "M20K" *) logic [12:0] shared_recip_rom [0:1023];
 initial begin
  for (int i = 0; i < 512; i++) begin
   if (i < 16) shared_recip_rom[i] = 13'd4096;
   else        shared_recip_rom[i] = 13'(65536 / i);
   if (i == 0) shared_recip_rom[512 + i] = 13'd0;
   else begin
    int val;
    val = (65536 + i) / (2 * i + 1);
    shared_recip_rom[512 + i] = (val > 8191) ? 13'd8191 : val[12:0];
   end
  end
 end

 // ---------------------------------------------------------------------------
 // Geometry & M20K Line / Window Memories (ALL single-clock fast_clk!)
 // ---------------------------------------------------------------------------
 localparam int WIDTH_OUT    = PAL_MODE ? 928  : 800;
 localparam int BANK_DEPTH   = PAL_MODE ? 1024 : 800;
 localparam int YH_DEPTH     = PAL_MODE ? 2048 : 1024;
 localparam int YH_ADDR_W    = PAL_MODE ? 11   : 10;
 localparam logic [9:0] LAST_OUT_X   = 10'(WIDTH_OUT - 1); // 927 PAL, 799 NTSC
 localparam logic [9:0] MAX_WR_X     = 10'(WIDTH_OUT - 4); // 924 PAL, 796 NTSC (both % 4 == 0!)
 localparam logic [9:0] FLUSH_WR_X   = 10'(WIDTH_OUT - 6); // 922 PAL, 794 NTSC
 localparam logic [9:0] IN_X_START   = PAL_MODE ? 10'd84   : 10'd113;
 localparam logic [9:0] BP_X_START   = PAL_MODE ? 10'd52   : IN_X_START;
 localparam logic [9:0] IN_X_LAST    = IN_X_START + MAX_WR_X; // 1008 PAL, 909 NTSC
 localparam logic [9:0] LINE_LAST_PX = PAL_MODE ? 10'd1019 : 10'd909;
 localparam logic [8:0] FIRST_SLOT   = PAL_MODE ? 9'd22    : 9'd21;
 localparam logic [8:0] LAST_SLOT    = PAL_MODE ? 9'd309   : 9'd260;
 localparam logic [8:0] END_SLOT     = LAST_SLOT + 9'd1;
 localparam logic [YH_ADDR_W-1:0] LG_BASE = PAL_MODE ? 11'd1024 : 10'd800;
 localparam logic [YH_ADDR_W-1:0] LG_TAIL = LG_BASE + YH_ADDR_W'(MAX_WR_X >> 2);

 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank0 [0:BANK_DEPTH-1];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank1 [0:BANK_DEPTH-1];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank2 [0:BANK_DEPTH-1];
 (* ramstyle = "M20K, no_rw_check" *) logic [37:0] bank3 [0:PAL_MODE ? (BANK_DEPTH-1) : 1];
 (* ramstyle = "M20K, no_rw_check" *) logic [19:0] iir_fwd [0:2047]; // 10b bounded Q5 deltas {df_i[9:0], df_q[9:0]} (2 M20Ks)
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] iir_v   [0:BANK_DEPTH-1];  // {lg, cg, raw_y, iv_q5, qv_q5}
 (* ramstyle = "M20K, no_rw_check" *) logic [3:0][9:0] dh_mem_lo [0:31]; // [3]=cfl_ylp9, [2:0]={4'd0,lg,cg,y_filt,i_filt} (1 M20K)
 (* ramstyle = "M20K, no_rw_check" *) logic [11:0] dh_mem_hi [0:31]; // {q_filt} (1 M20K)
 (* ramstyle = "M20K, no_rw_check" *) logic [1:0][9:0] yh_b01 [0:YH_DEPTH-1]; // [0..MAX_WR_X]=y_hi, [LG_BASE..LG_TAIL]=lg_quad4
 (* ramstyle = "M20K, no_rw_check" *) logic [1:0][9:0] yh_b23 [0:YH_DEPTH-1]; // [0..MAX_WR_X]=y_hi, [LG_BASE..LG_TAIL]=lg_quad4

 // ===========================================================================
 // SECTION 1: 80 MHz (clk) Input Capture, Forward Chroma IIR, B5 Y_hi & Output
 // ===========================================================================
 logic collecting;
 logic [9:0] expected_pixel;
 logic [8:0] cap_slot;
 logic cap_parity, cap_setup;
 logic [63:0] cap_field_id, cap_line_id;

 logic have_prev, have_cur;
 logic [1:0] bank_prev, bank_cur, bank_wr;
 logic [1:0] c_bank_cur, c_bank_wr;
 logic [8:0] cur_slot;
 logic cur_parity, cur_setup;
 logic [63:0] cur_field_id, cur_line_id;
 logic flush_after_emit, clear_after_emit;

 logic [1:0] e_top_bank, e_mid_bank, e_bot_bank, e_mid_cbank;
 logic [8:0] e_slot;
 logic e_parity, e_setup;
 logic [63:0] e_field_id, e_line_id;
 logic [1:0] y_mode_active, c_mode_active, dehalo_mode_active, cti_mode_active;
 logic cfl_en_active, b5_en_active;
 logic [3:0] b5_slope_active;
 logic [8:0] e_luma_gain, e_chroma_gain;
 logic [1:0] bwd_cbank_job;
 logic bwd_fwd_bank_job;
 logic bwd_first_line_job, bwd_launch_prefill_job, job_is_bwd;

 assign dnr_y_applied = y_mode_active;
 assign dnr_c_applied = c_mode_active;
 assign dehalo_applied = dehalo_mode_active;
 assign cti_applied = cti_mode_active;
 assign ire0_applied = ~e_setup;

 wire [8:0] e_slot_rel = e_slot - FIRST_SLOT;
 assign out_parity      = e_parity;
 assign out_field_start = e_field_id;
 assign out_line_index  = e_line_id;
 assign out_y           = PAL_MODE ? OUT_Y_W'({e_slot_rel[8:0], 1'b0}) : OUT_Y_W'({e_slot_rel[7:0], 1'b0});

 logic job_busy_80;
 logic job_start_tog_80, job_done_tog_80;
 logic job_start_tog_240, job_done_tog_240;

 logic w80_tog, w240_tog;
 logic [1:0]  w80_bank;
 logic [9:0]  w80_addr;
 logic [37:0] w80_word;

 logic f80_tog, f240_tog;
 logic [10:0] f80_wa;
 logic [19:0] f80_wd;

 logic yh80_tog, yh240_tog;
 logic [1:0] yh80_bank;
 logic [YH_ADDR_W-1:0] yh80_addr;
 logic signed [9:0] yh80_val;

 logic [2:0] lg_quad_buf;
 logic lg80_tog, lg240_tog;
 logic [1:0] lg80_bank;
 logic [YH_ADDR_W-1:0] lg80_addr;
 logic [3:0] lg80_quad;

 // 80 MHz B5 7-tap [1,4,7,8,7,4,1]/32 Y_low/Y_hi splitter + back-porch MAD noise floor
 logic signed [11:0] b5_ysr [0:6];
 logic [1:0] b5_wr_flush;
 logic [1:0] b5_flush_bank;
 logic [9:0] b5_flush_addr;
 logic signed [11:0] b5_flush_y;

 logic        bp_have_field, bp_new_field;
 logic [8:0]  bp_prev_slot;
 logic [7:0]  bp_line_cnt;
 logic signed [9:0] bp_sr [0:7];
 logic [7:0]  bp_ok_sr;
 logic [16:0] bp_acc;
 logic [9:0]  bp_cnt;
 logic [7:0]  bp_meas_p2;
 logic        bp_updated, bp_ever_locked;
 logic        bp_s1_v, bp_s1_lg, bp_s1_last;
 logic signed [9:0] bp_s1_yh;
 logic        bp_s2_v;
 logic [7:0]  bp_s2_meas;
 logic [7:0]  sig_h0_q6;
 logic [11:0] sig2_h0_q8;
 assign b5_sig_h0 = sig_h0_q6;

 logic out_tog_240, out_tog_80, out_tog_80_f;
 logic [23:0] out_xfer_rgb;
 logic [29:0] out_xfer_ycbcr;
 logic out_xfer_good, out_xfer_cgood;
 logic [9:0] out_xfer_x;

 wire emit_busy = job_busy_80;
 wire eligible = in_field_known && in_slot >= FIRST_SLOT && in_slot < END_SLOT;
 wire pre_flush_req = !collecting && have_cur &&
                      in_valid && in_pixel == 10'd0 && eligible &&
                      (in_field_start != cur_field_id || in_parity != cur_parity ||
                       in_slot != cur_slot + 9'd1);
 wire need_pre_flush = pre_flush_req && !emit_busy && !out_valid;
 wire end_of_line_wait = collecting && in_valid && in_pixel == LINE_LAST_PX && (emit_busy || out_valid);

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
 wire wr_en = accepted && collecting && matches_line && in_pixel >= IN_X_START && in_pixel <= IN_X_LAST;
 wire [9:0] wr_addr = in_pixel - IN_X_START;
 wire bp_en = accepted && collecting && matches_line && in_pixel >= BP_X_START && in_pixel <= IN_X_LAST;
 wire [9:0] bp_x = in_pixel - BP_X_START;

 // 80 MHz Forward Chroma IIR preset parameters (Y is denoised exclusively by B5 f^2-Wiener!)
 logic [2:0]  iir_a_c_80;
 logic [11:0] iir_ty_c_80;
 logic [12:0] iir_tc_c_80;
 always_comb begin
  case (c_mode_active)
   2'd1: begin iir_a_c_80 = 3'd3; iir_tc_c_80 = 13'd64;  iir_ty_c_80 = 12'd72; end
   2'd2: begin iir_a_c_80 = 3'd2; iir_tc_c_80 = 13'd88;  iir_ty_c_80 = 12'd80; end
   2'd3: begin iir_a_c_80 = 3'd1; iir_tc_c_80 = 13'd120; iir_ty_c_80 = 12'd96; end
   default: begin iir_a_c_80 = 3'd0; iir_tc_c_80 = 13'd0; iir_ty_c_80 = 12'd0; end
  endcase
 end
 wire iir_enabled = (c_mode_active != 2'd0);

 logic signed [15:0] fwd_i_q8, fwd_q_q8;
 logic signed [11:0] fwd_prev_y;
 logic fwd_prev_lg, fwd_prev_cg;

 // DSP-mapped 80 MHz Forward Chroma IIR delta (1 Agilex 5 DSP -> eliminates 2x17b LUT mults!)
 wire signed [16:0] fwd_di_d = 17'($signed({wr_i_q4, 4'b0})) - 17'(fwd_i_q8);
 wire signed [16:0] fwd_dq_d = 17'($signed({wr_q_q4, 4'b0})) - 17'(fwd_q_q8);
 (* multstyle = "dsp" *) wire signed [20:0] fwd_di_p = fwd_di_d * $signed({1'b0, iir_a_c_80});
 (* multstyle = "dsp" *) wire signed [20:0] fwd_dq_p = fwd_dq_d * $signed({1'b0, iir_a_c_80});

 always_ff @(posedge clk) begin
  if (reset) begin
   collecting <= 1'b0;
   expected_pixel <= 10'd0;
   cap_slot <= 9'd0; cap_parity <= 1'b0; cap_setup <= 1'b1;
   cap_field_id <= 64'd0; cap_line_id <= 64'd0;
   have_prev <= 1'b0; have_cur <= 1'b0;
   bank_prev <= 2'd0; bank_cur <= 2'd0; bank_wr <= 2'd0;
   c_bank_cur <= 2'd0; c_bank_wr <= 2'd0;
   cur_slot <= 9'd0; cur_parity <= 1'b0; cur_setup <= 1'b1;
   cur_field_id <= 64'd0; cur_line_id <= 64'd0;
   flush_after_emit <= 1'b0; clear_after_emit <= 1'b0;
   e_top_bank <= 2'd0; e_mid_bank <= 2'd0; e_bot_bank <= 2'd0; e_mid_cbank <= 2'd0;
   e_slot <= FIRST_SLOT; e_parity <= 1'b0; e_setup <= !PAL_MODE;
   e_field_id <= 64'd0; e_line_id <= 64'd0;
   e_luma_gain <= 9'd256; e_chroma_gain <= 9'd256;
   y_mode_active <= 2'd0; c_mode_active <= 2'd0; dehalo_mode_active <= 2'd0; cti_mode_active <= 2'd0;
   cfl_en_active <= 1'b0; b5_en_active <= 1'b0; b5_slope_active <= 4'd4;
   bwd_cbank_job <= 2'd0; bwd_fwd_bank_job <= 1'b0;
   bwd_first_line_job <= 1'b0; bwd_launch_prefill_job <= 1'b0; job_is_bwd <= 1'b0;
   job_busy_80 <= 1'b0; job_start_tog_80 <= 1'b0; job_done_tog_80 <= 1'b0;
   w80_tog <= 1'b0; f80_tog <= 1'b0; yh80_tog <= 1'b0; lg80_tog <= 1'b0;
   lg_quad_buf <= 3'd0;
   b5_wr_flush <= 2'd0;
   bp_have_field <= 1'b0; bp_new_field <= 1'b1; bp_prev_slot <= 9'd0; bp_line_cnt <= 8'd0;
   bp_ok_sr <= 8'd0;
   bp_acc <= 17'd0; bp_cnt <= 10'd0; bp_meas_p2 <= 8'd32;
   bp_updated <= 1'b0; bp_ever_locked <= 1'b0;
   bp_s1_v <= 1'b0; bp_s2_v <= 1'b0;
   sig_h0_q6 <= 8'd32; sig2_h0_q8 <= 12'd64;
   fwd_prev_lg <= 1'b0; fwd_prev_cg <= 1'b0;
   out_tog_80 <= 1'b0;
   out_valid <= 1'b0; out_good <= 1'b0; out_colour_good <= 1'b0;
   out_x <= 10'd0; line_rejected <= 1'b0;
  end else begin
   line_rejected <= 1'b0;
   bp_s1_v <= 1'b0;
   bp_s2_v <= 1'b0;
   sig2_h0_q8 <= 12'(((16'(sig_h0_q6) * 16'(sig_h0_q6)) + 16'd8) >> 4);

   if (wr_en) begin
    w80_bank <= c_bank_wr;
    w80_addr <= wr_addr;
    w80_word <= wr_word;
    w80_tog  <= ~w80_tog;
    case (wr_addr[1:0])
     2'd0: begin
      lg_quad_buf[0] <= in_luma_good;
      if (wr_addr == MAX_WR_X) begin
       lg80_bank <= bank_wr;
       lg80_addr <= LG_TAIL;
       lg80_quad <= {3'b000, in_luma_good};
       lg80_tog  <= ~lg80_tog;
      end
     end
     2'd1: lg_quad_buf[1] <= in_luma_good;
     2'd2: lg_quad_buf[2] <= in_luma_good;
     default: begin
      lg80_bank <= bank_wr;
      lg80_addr <= LG_BASE + YH_ADDR_W'(wr_addr[9:2]);
      lg80_quad <= {in_luma_good, lg_quad_buf};
      lg80_tog  <= ~lg80_tog;
     end
    endcase
   end

   // 80 MHz B5 7-tap [-1, 2, 9, 12, 9, 2, -1]/32 symmetric-factored splitter + 3-stage bp MAD
   if (bp_en || b5_wr_flush != 2'd0) begin
    logic signed [11:0] y_in_s, ys0, ys1, ys2, ys3, ys4, ys5, ys6;
    logic signed [12:0] s24, s15, s06;
    logic signed [17:0] yl_sum;
    logic signed [11:0] yl_q4;
    logic signed [9:0]  yh_cur;
    logic do_emit_yh;
    logic [1:0] yh_b_cur;
    logic [9:0] yh_a_cur;
    y_in_s = bp_en ? wr_y_q4 : b5_flush_y;
    if ((bp_en && bp_x == 10'd0) || (PAL_MODE && wr_en && wr_addr == 10'd0)) begin
     ys0 = y_in_s; ys1 = y_in_s; ys2 = y_in_s; ys3 = y_in_s;
     ys4 = y_in_s; ys5 = y_in_s; ys6 = y_in_s;
     do_emit_yh = 1'b0;
     yh_b_cur = bank_wr; yh_a_cur = 10'd0;
     if (bp_en && bp_x == 10'd0 && bp_new_field) begin
      bp_have_field <= 1'b1;
      bp_new_field  <= 1'b0;
      bp_line_cnt <= 8'd0; bp_prev_slot <= 9'd0;
      bp_ok_sr <= 8'd0;
      bp_acc <= 17'd0; bp_cnt <= 10'd0; bp_meas_p2 <= 8'd32;
      bp_updated <= 1'b0;
     end
    end else begin
     ys0 = b5_ysr[1]; ys1 = b5_ysr[2]; ys2 = b5_ysr[3]; ys3 = b5_ysr[4];
     ys4 = b5_ysr[5]; ys5 = b5_ysr[6]; ys6 = y_in_s;
     if (wr_en) begin
      do_emit_yh = (wr_addr >= 10'd3);
      yh_b_cur = bank_wr; yh_a_cur = wr_addr - 10'd3;
      if (wr_addr == MAX_WR_X) begin
       b5_wr_flush <= 2'd3; b5_flush_bank <= bank_wr;
       b5_flush_addr <= FLUSH_WR_X; b5_flush_y <= wr_y_q4;
      end
     end else if (bp_en) begin
      do_emit_yh = 1'b0;
      yh_b_cur = bank_wr; yh_a_cur = 10'd0;
     end else begin
      do_emit_yh = 1'b1;
      yh_b_cur = b5_flush_bank; yh_a_cur = b5_flush_addr;
      b5_flush_addr <= b5_flush_addr + 10'd1;
      b5_wr_flush <= b5_wr_flush - 2'd1;
     end
    end
    b5_ysr[0] <= ys0; b5_ysr[1] <= ys1; b5_ysr[2] <= ys2; b5_ysr[3] <= ys3;
    b5_ysr[4] <= ys4; b5_ysr[5] <= ys5; b5_ysr[6] <= ys6;

    s24    = 13'(ys2) + 13'(ys4);
    s15    = 13'(ys1) + 13'(ys5);
    s06    = 13'(ys0) + 13'(ys6);
    yl_sum = (18'(ys3) <<< 3) + (18'(ys3) <<< 2)
           + (18'(s24) <<< 3) + 18'(s24)
           + (18'(s15) <<< 1) - 18'(s06) + 18'sd16;
    yl_q4  = 12'(yl_sum >>> 5);
    yh_cur = clamp10s(14'(ys3) - 14'(yl_q4));
    if (bp_en && bp_x >= 10'd11 && bp_x <= 10'd23 && bp_x[1:0] == 2'd3) begin
     bp_s1_v    <= 1'b1;
     bp_s1_yh   <= yh_cur;
     bp_s1_lg   <= in_luma_good;
     bp_s1_last <= (bp_x == 10'd23);
    end
    if (do_emit_yh) begin
     yh80_bank <= yh_b_cur;
     yh80_addr <= YH_ADDR_W'(yh_a_cur);
     yh80_val  <= yh_cur;
     yh80_tog  <= ~yh80_tog;
    end
   end

   // Stage 2: Back-porch vertical 2nd-diff MAD tracker
   if (bp_s1_v) begin
    logic signed [12:0] d2_s;
    logic [11:0] d2_a;
    logic [7:0]  d2_cl;
    logic [16:0] acc_n, p2_raw;
    logic [9:0]  cnt_n;
    logic [7:0]  p2_cl;
    logic bp_use_line, p2_hit;
    bp_use_line = (bp_line_cnt >= 8'd2) && (cap_slot == bp_prev_slot + 9'd1) &&
                  bp_s1_lg && bp_ok_sr[3] && bp_ok_sr[7] && !bp_updated;
    d2_s  = 13'(bp_s1_yh) - (13'(bp_sr[3]) <<< 1) + 13'(bp_sr[7]);
    d2_a  = d2_s[12] ? 12'(-d2_s) : d2_s[11:0];
    d2_cl = (|d2_a[11:8]) ? 8'd255 : d2_a[7:0];
    acc_n = bp_use_line ? (bp_acc + {9'd0, d2_cl}) : bp_acc;
    cnt_n = bp_use_line ? (bp_cnt + 10'd1) : bp_cnt;
    bp_acc <= acc_n;
    bp_cnt <= cnt_n;
    p2_hit = 1'b0;
    p2_raw = 17'd0;
    if (bp_use_line) begin
     case (cnt_n)
      10'd16:  begin p2_hit = 1'b1; p2_raw = {3'd0, acc_n[16:3]}; end
      10'd32:  begin p2_hit = 1'b1; p2_raw = {4'd0, acc_n[16:4]}; end
      10'd64:  begin p2_hit = 1'b1; p2_raw = {5'd0, acc_n[16:5]}; end
      10'd128: begin p2_hit = 1'b1; p2_raw = {6'd0, acc_n[16:6]}; end
      10'd256: begin p2_hit = 1'b1; p2_raw = {7'd0, acc_n[16:7]}; end
      10'd512: begin p2_hit = 1'b1; p2_raw = {8'd0, acc_n[16:8]}; end
      default: ;
     endcase
    end
    if (p2_raw < 17'd8)        p2_cl = 8'd8;
    else if (p2_raw > 17'd255) p2_cl = 8'd255;
    else                       p2_cl = p2_raw[7:0];
    if (p2_hit) bp_meas_p2 <= p2_cl;
    bp_sr[0] <= bp_s1_yh;
    for (int k = 1; k < 8; k++) bp_sr[k] <= bp_sr[k - 1];
    bp_ok_sr <= {bp_ok_sr[6:0], bp_s1_lg};

    if (bp_s1_last) begin
     if (cap_slot == bp_prev_slot + 9'd1 || bp_line_cnt == 8'd0) begin
      if (bp_line_cnt < 8'd255) bp_line_cnt <= bp_line_cnt + 8'd1;
     end else begin
      bp_line_cnt <= 8'd1;
     end
     bp_prev_slot <= cap_slot;
     if (!bp_updated && (cnt_n == 10'd512 || (cap_slot == LAST_SLOT && cnt_n >= 10'd16))) begin
      bp_s2_v    <= 1'b1;
      bp_s2_meas <= p2_hit ? p2_cl : bp_meas_p2;
     end
    end
   end

   // Stage 3: EMA update for sig_h0_q6
   if (bp_s2_v) begin
    logic [7:0] next_q6;
    if (!bp_ever_locked) begin
     next_q6 = bp_s2_meas;
     bp_ever_locked <= 1'b1;
    end else begin
     logic signed [9:0] diff_q6, d_ema, sum_q6;
     diff_q6 = 10'($signed({2'd0, bp_s2_meas})) - 10'($signed({2'd0, sig_h0_q6}));
     d_ema   = (diff_q6 + (diff_q6[9] ? 10'sd1 : 10'sd2)) >>> 2;
     sum_q6  = 10'($signed({2'd0, sig_h0_q6})) + d_ema;
     next_q6 = (sum_q6 < 10'sd8) ? 8'd8 : (sum_q6 > 10'sd255) ? 8'd255 : sum_q6[7:0];
    end
    sig_h0_q6  <= next_q6;
    bp_updated <= 1'b1;
   end

   // 80 MHz Forward Shadow-Adaptive Chroma-Only IIR (DSP-mapped delta!)
   if (wr_en && iir_enabled) begin
    logic signed [15:0] fi_n, fq_n;
    logic signed [11:0] fi_q4, fq_q4;
    logic [11:0] dy_f;
    logic [12:0] dc_f, tc_eff_f;
    logic ok_fc;
    if (wr_addr == 10'd0) begin
     fi_n = {wr_i_q4, 4'b0};
     fq_n = {wr_q_q4, 4'b0};
    end else begin
     fi_q4    = 12'((fwd_i_q8 + 16'sd8) >>> 4);
     fq_q4    = 12'((fwd_q_q8 + 16'sd8) >>> 4);
     dy_f     = abs13(13'(wr_y_q4) - 13'(fwd_prev_y));
     dc_f     = {1'b0, abs13(13'(wr_i_q4) - 13'(fi_q4))} +
                {1'b0, abs13(13'(wr_q_q4) - 13'(fq_q4))};
     tc_eff_f = (wr_y_q4 < 12'sd640) ? (iir_tc_c_80 + {1'b0, iir_tc_c_80[12:1]}) : iir_tc_c_80;
     ok_fc    = (c_mode_active != 2'd0) && in_luma_good && in_good &&
                fwd_prev_lg && fwd_prev_cg && (dy_f <= iir_ty_c_80) && (dc_f <= tc_eff_f);
     fi_n     = ok_fc ? clamp16s(17'(fwd_i_q8) + 17'((fwd_di_p + 21'sd8) >>> 4)) : {wr_i_q4, 4'b0};
     fq_n     = ok_fc ? clamp16s(17'(fwd_q_q8) + 17'((fwd_dq_p + 21'sd8) >>> 4)) : {wr_q_q4, 4'b0};
    end
    begin
     logic signed [13:0] df_i_s, df_q_s;
     df_i_s = 14'(q8_to_q5(fi_n)) - 14'($signed({wr_i_q4, 1'b0}));
     df_q_s = 14'(q8_to_q5(fq_n)) - 14'($signed({wr_q_q4, 1'b0}));
     fwd_i_q8 <= fi_n; fwd_q_q8 <= fq_n;
     fwd_prev_y <= wr_y_q4; fwd_prev_lg <= in_luma_good; fwd_prev_cg <= in_good;
     f80_wa <= {bank_wr[0], wr_addr};
     f80_wd <= {df_i_s[9:0], df_q_s[9:0]};
     f80_tog <= ~f80_tog;
    end
   end

   if (!out_valid || out_ready) begin
    if (out_tog_240 != out_tog_80) begin
     out_valid       <= 1'b1;
     out_rgb         <= out_xfer_rgb;
     out_ycbcr10     <= out_xfer_ycbcr;
     out_good        <= out_xfer_good;
     out_colour_good <= out_xfer_cgood;
     out_x           <= out_xfer_x;
     out_tog_80      <= out_tog_240;
    end else begin
     out_valid <= 1'b0;
    end
   end

   if ((job_done_tog_240 != job_done_tog_80) && (!flush_after_emit || ((!out_valid || out_ready) && (out_tog_240 == out_tog_80)))) begin
    job_done_tog_80 <= job_done_tog_240;
    if (flush_after_emit) begin
     e_top_bank <= bank_prev; e_mid_bank <= bank_cur; e_bot_bank <= bank_cur;
     e_mid_cbank <= c_bank_cur;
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
    cfl_en_active <= cfl_en; b5_en_active <= b5_wiener_en; b5_slope_active <= b5_slope;
    e_setup <= setup_75;
   end

   if (need_pre_flush) begin
    e_top_bank <= have_prev ? bank_prev : bank_cur;
    e_mid_bank <= bank_cur; e_bot_bank <= bank_cur;
    e_mid_cbank <= c_bank_cur;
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
     if (!bp_have_field || (in_field_start != cap_field_id)) bp_new_field <= 1'b1;
     cap_slot <= in_slot; cap_parity <= in_parity;
     cap_setup <= USE_LINE_SETUP ? in_setup : setup_75;
     cap_field_id <= in_field_start; cap_line_id <= in_line_index;
     if (eligible && !have_cur && !emit_busy && !out_valid) begin
      y_mode_active <= dnr_y_mode; c_mode_active <= dnr_c_mode;
      dehalo_mode_active <= dehalo_mode; cti_mode_active <= cti_mode;
      cfl_en_active <= cfl_en; b5_en_active <= b5_wiener_en; b5_slope_active <= b5_slope;
     end
    end else if (collecting) begin
     if (!matches_line) begin
      collecting <= 1'b0; line_rejected <= 1'b1;
     end else if (in_pixel == LINE_LAST_PX) begin
      collecting <= 1'b0;
      if (!have_cur) begin
       bank_cur <= bank_wr; c_bank_cur <= c_bank_wr;
       cur_slot <= cap_slot; cur_parity <= cap_parity;
       cur_setup <= cap_setup; cur_field_id <= cap_field_id; cur_line_id <= cap_line_id;
       bank_wr <= next_bank(bank_wr); c_bank_wr <= next_cbank(c_bank_wr);
       if (cap_slot == LAST_SLOT) begin
        have_cur <= 1'b1; have_prev <= 1'b0;
        e_top_bank <= bank_wr; e_mid_bank <= bank_wr; e_bot_bank <= bank_wr;
        e_mid_cbank <= c_bank_wr;
        e_slot <= cap_slot; e_parity <= cap_parity; e_setup <= cap_setup;
        e_field_id <= cap_field_id; e_line_id <= cap_line_id;
        e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
        clear_after_emit <= 1'b1; flush_after_emit <= 1'b0;
        bwd_cbank_job <= c_bank_wr; bwd_fwd_bank_job <= bank_wr[0];
        bwd_first_line_job <= 1'b1; bwd_launch_prefill_job <= 1'b1;
        job_is_bwd <= iir_enabled; job_busy_80 <= 1'b1;
        job_start_tog_80 <= ~job_start_tog_80;
       end else begin
        have_cur <= 1'b1; have_prev <= 1'b0;
        if (iir_enabled) begin
         bwd_cbank_job <= c_bank_wr; bwd_fwd_bank_job <= bank_wr[0];
         bwd_first_line_job <= 1'b1; bwd_launch_prefill_job <= 1'b0;
         job_is_bwd <= 1'b1; job_busy_80 <= 1'b1;
         job_start_tog_80 <= ~job_start_tog_80;
        end
       end
      end else begin
       e_top_bank <= have_prev ? bank_prev : bank_cur;
       e_mid_bank <= bank_cur; e_bot_bank <= bank_wr;
       e_mid_cbank <= c_bank_cur;
       e_slot <= cur_slot; e_parity <= cur_parity; e_setup <= cur_setup;
       e_field_id <= cur_field_id; e_line_id <= cur_line_id;
       e_luma_gain <= luma_gain_q8; e_chroma_gain <= chroma_gain_q8;
       have_prev <= 1'b1; bank_prev <= bank_cur; bank_cur <= bank_wr; bank_wr <= next_bank(bank_wr);
       c_bank_cur <= c_bank_wr; c_bank_wr <= next_cbank(c_bank_wr);
       cur_slot <= cap_slot; cur_parity <= cap_parity; cur_setup <= cap_setup;
       cur_field_id <= cap_field_id; cur_line_id <= cap_line_id;
       flush_after_emit <= (cap_slot == LAST_SLOT); clear_after_emit <= 1'b0;
       bwd_cbank_job <= c_bank_wr; bwd_fwd_bank_job <= bank_wr[0];
       bwd_first_line_job <= 1'b0; bwd_launch_prefill_job <= 1'b1;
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

 logic [1:0] f_top_bank, f_mid_bank, f_bot_bank, f_mid_cbank, f_bwd_cbank;
 logic f_bwd_fwd_bank;
 logic [8:0] f_slot;
 logic f_parity, f_setup, f_bwd_first, f_bwd_launch_pre;
 logic [1:0] f_y_mode, f_c_mode, f_dh_mode, f_cti_mode;
 logic f_cfl_en, f_b5_en;
 logic [3:0] f_b5_slope;
 logic [13:0] f_b5_n2_base;
 logic [8:0] f_luma_gain, f_chroma_gain;

 logic [2:0] f_iir_a_c;
 logic [11:0] f_iir_ty_c;
 logic [12:0] f_iir_tc_c;
 logic [4:0] f_iir_bl_c, f_iir_av_c;
 logic [4:0] f_dhb_str5;
 logic [8:0] f_dhb_cap_q4;

 wire cfl_en_eff = f_cfl_en || (f_cti_mode != 2'd0);

 logic s7_skid_v;
 logic [23:0] s7_skid_rgb;
 logic [29:0] s7_skid_ycbcr;
 logic s7_skid_lg, s7_skid_cg;
 logic [9:0] s7_skid_x;
 logic pipe_en_f;
 wire out_buf_full_f = (out_tog_240 != out_tog_80_f);

 // ---------------------------------------------------------------------------
 // 2A. S_BWD @ 240 MHz: Chroma-Only 2-Pass Zero-Phase IIR (3 fast_clk/px!)
 // ---------------------------------------------------------------------------
 logic [2:0] bwd_warmup_cnt;
 logic bwd_rd_done;
 logic [1:0] bwd_ph;
 logic [9:0] bwd_x, b2m_x, b3w_x;

 logic b0r_v, b0r_first_px, b0r_last;
 logic [37:0] b0r_raw;

 // Shared across 3-cycle-spaced b1a/b1b/b1c (only 1 pixel in {b1a,b1b,b1c} at any cycle!)
 logic b1a_v, b1_first_px, b1_last, b1_lg, b1_cg;
 logic signed [11:0] b1_raw_y, b1_raw_i, b1_raw_q;
 logic [11:0] b1a_dy_b, b1a_di_b, b1a_dq_b;
 logic signed [16:0] b1a_di_d_r, b1a_dq_d_r;

 logic b1b_v, b1b_ok_bc;
 logic signed [16:0] b1b_di_q8, b1b_dq_q8;

 logic signed [15:0] bwd_i_q8, bwd_q_q8;
 logic signed [11:0] bwd_prev_y;
 logic bwd_prev_lg, bwd_prev_cg;

 // DSP-mapped 240 MHz Backward Chroma IIR delta (pre-registered diff -> pure FF->DSP->FF!)
 (* multstyle = "dsp" *) wire signed [20:0] bwd_di_p = b1a_di_d_r * $signed({1'b0, f_iir_a_c});
 (* multstyle = "dsp" *) wire signed [20:0] bwd_dq_p = b1a_dq_d_r * $signed({1'b0, f_iir_a_c});

 logic b1c_v;
 logic signed [14:0] b1c_ef_i_m4r, b1c_ef_q_m4r;

 logic b2_v, b2_ph, b2_last, b2_lg, b2_cg;
 logic signed [11:0] b2_raw_y, b2_raw_i, b2_raw_q;
 logic signed [13:0] b2_dc_in_r, b2_dq_hold_r;

 logic b2m_v, b2m_ph;
 logic signed [19:0] b2_prod_c;

 // Shared across non-overlapping b2p and b3a0 stages
 logic b2p_v, b2p_last, b2p_lg, b2p_cg;
 logic signed [11:0] b2p_raw_y;
 logic signed [12:0] b2p_ih, b2p_qh;

 logic b3a0_v, b3a0_v_lg, b3a0_v_cg;
 logic signed [12:0] b3a0_v_i, b3a0_v_q;
 logic [11:0] b3a0_dy_vc, b3a0_di_vc, b3a0_dq_vc;

 logic b3a1_v, b3a1_ph, b3a1_last, b3a1_lg, b3a1_cg, b3a1_ok_vc;
 logic signed [11:0] b3a1_raw_y;
 logic signed [12:0] b3a1_ih, b3a1_qh, b3a1_v_i, b3a1_v_q;
 logic signed [13:0] b3a1_dc_in_r, b3a1_dq_hold_r;

 logic b3m_v, b3m_ph;
 logic signed [19:0] b3_prod_c;

 logic b3b_v, b3b_last, b3b_lg, b3b_cg;
 logic signed [11:0] b3b_raw_y;
 logic signed [12:0] b3b_iv_n, b3b_qv_n;

 wire signed [11:0] b3b_bi_o = clamp12((14'(b3b_iv_n) + 14'sd1) >>> 1);
 wire signed [11:0] b3b_bq_o = clamp12((14'(b3b_qv_n) + 14'sd1) >>> 1);
 wire [37:0] b3b_wd   = {b3b_lg, b3b_cg, b3b_raw_y, b3b_bi_o, b3b_bq_o};
 wire [39:0] b3b_v_wd = {b3b_lg, b3b_cg, b3b_raw_y, b3b_iv_n, b3b_qv_n};

 wire bwd_we        = pipe_en_f && (emit_state == S_BWD) && b3b_v;
 wire bwd_rd_en     = pipe_en_f && (emit_state == S_BWD) && (bwd_warmup_cnt == 3'd0) && !bwd_rd_done && (bwd_ph == 2'd0);
 wire bwd_fwd_rd_en = pipe_en_f && (emit_state == S_BWD) && b0r_v;
 wire bwd_v_rd_en   = pipe_en_f && (emit_state == S_BWD) && b2m_v && !b2m_ph;

 wire w240_fire  = !reset_f && (w80_tog != w240_tog);
 wire f240_fire  = !reset_f && (f80_tog != f240_tog);
 wire yh240_fire = !reset_f && (yh80_tog != yh240_tog);
 wire lg240_fire = !reset_f && !yh240_fire && (lg80_tog != lg240_tog);
 wire yh_wr_en   = yh240_fire || lg240_fire;
 wire [1:0] yh_wr_bank = yh240_fire ? yh80_bank : lg80_bank;
 wire [YH_ADDR_W-1:0] yh_wr_addr = yh240_fire ? yh80_addr : lg80_addr;
 wire [9:0] yh_wr_data = yh240_fire ? 10'(yh80_val) : {6'd0, lg80_quad};

 wire b0_we = (w240_fire && w80_bank == 2'd0) || (bwd_we && f_bwd_cbank == 2'd0);
 wire b1_we = (w240_fire && w80_bank == 2'd1) || (bwd_we && f_bwd_cbank == 2'd1);
 wire b2_we = (w240_fire && w80_bank == 2'd2) || (bwd_we && f_bwd_cbank == 2'd2);
 wire b3_we = PAL_MODE && ((w240_fire && w80_bank == 2'd3) || (bwd_we && f_bwd_cbank == 2'd3));
 wire [9:0]  b0_wa = (w240_fire && w80_bank == 2'd0) ? w80_addr : b3w_x;
 wire [9:0]  b1_wa = (w240_fire && w80_bank == 2'd1) ? w80_addr : b3w_x;
 wire [9:0]  b2_wa = (w240_fire && w80_bank == 2'd2) ? w80_addr : b3w_x;
 wire [9:0]  b3_wa = (w240_fire && w80_bank == 2'd3) ? w80_addr : b3w_x;
 wire [37:0] b0_wd = (w240_fire && w80_bank == 2'd0) ? w80_word : b3b_wd;
 wire [37:0] b1_wd = (w240_fire && w80_bank == 2'd1) ? w80_word : b3b_wd;
 wire [37:0] b2_wd = (w240_fire && w80_bank == 2'd2) ? w80_word : b3b_wd;
 wire [37:0] b3_wd = (w240_fire && w80_bank == 2'd3) ? w80_word : b3b_wd;

 logic [9:0] rd_addr;
 logic [YH_ADDR_W-1:0] yh_rd_addr;
 logic rd_en, yh_rd_en;
 logic [37:0] b0_q, b1_q, b2_q, b3_q;
 logic [1:0][9:0] yh_b01_q, yh_b23_q;
 logic [19:0] iir_fwd_q;
 logic [39:0] iir_v_q;

 always_ff @(posedge fast_clk) begin
  if (b0_we) bank0[b0_wa] <= b0_wd;
  if (b1_we) bank1[b1_wa] <= b1_wd;
  if (b2_we) bank2[b2_wa] <= b2_wd;
  if (PAL_MODE && b3_we) bank3[b3_wa] <= b3_wd;
  if (rd_en) begin
   b0_q <= bank0[rd_addr];
   b1_q <= bank1[rd_addr];
   b2_q <= bank2[rd_addr];
   if (PAL_MODE) b3_q <= bank3[rd_addr];
  end
  if (yh_wr_en && yh_wr_bank == 2'd0) yh_b01[yh_wr_addr][0] <= yh_wr_data;
  if (yh_wr_en && yh_wr_bank == 2'd1) yh_b01[yh_wr_addr][1] <= yh_wr_data;
  if (yh_wr_en && yh_wr_bank == 2'd2) yh_b23[yh_wr_addr][0] <= yh_wr_data;
  if (yh_wr_en && yh_wr_bank == 2'd3) yh_b23[yh_wr_addr][1] <= yh_wr_data;
  if (yh_rd_en) begin
   yh_b01_q <= yh_b01[yh_rd_addr];
   yh_b23_q <= yh_b23[yh_rd_addr];
  end
  if (f240_fire)     iir_fwd[f80_wa] <= f80_wd;
  if (bwd_fwd_rd_en) iir_fwd_q <= iir_fwd[{f_bwd_fwd_bank, bwd_x}];
  if (bwd_we)        iir_v[b3w_x] <= b3b_v_wd;
  if (bwd_v_rd_en)   iir_v_q <= iir_v[b2m_x];
 end

 wire [37:0] top_rd_word = PAL_MODE ? pick_bank4(f_top_bank,  b0_q, b1_q, b2_q, b3_q) : 38'd0;
 wire [37:0] mid_rd_word = PAL_MODE ? pick_bank4(f_mid_bank,  b0_q, b1_q, b2_q, b3_q) : pick_bank3(f_mid_cbank, b0_q, b1_q, b2_q);
 wire [37:0] bot_rd_word = PAL_MODE ? pick_bank4(f_bot_bank,  b0_q, b1_q, b2_q, b3_q) : 38'd0;
 wire [37:0] bwd_rd_word = PAL_MODE ? pick_bank4(f_bwd_cbank, b0_q, b1_q, b2_q, b3_q) : pick_bank3(f_bwd_cbank, b0_q, b1_q, b2_q);
 wire signed [9:0] top_yh_rd = pick_yh_bank(f_top_bank, yh_b01_q, yh_b23_q);
 wire signed [9:0] mid_yh_rd = pick_yh_bank(f_mid_bank, yh_b01_q, yh_b23_q);
 wire signed [9:0] bot_yh_rd = pick_yh_bank(f_bot_bank, yh_b01_q, yh_b23_q);

 // ---------------------------------------------------------------------------
 // 2B. S_PREFILL (12 cycles) & S_RUN (14 fast_clk/px: Zero-Mean B5 Wiener!)
 // ---------------------------------------------------------------------------
 logic [4:0] lg_sr_t, lg_sr_m, lg_sr_b; // [0..4] = x-2..x+2 luma_good for B5 wh!
 logic lg_nxt_t, lg_nxt_m, lg_nxt_b;
 logic signed [9:0] wh_top [0:4], wh_mid [0:4], wh_bot [0:4];
 logic [3:0] prefill_cnt; // 0..11
 logic [9:0] run_x;
 logic [3:0] run_ph;
 logic [7:0] drain_cnt;

 always_comb begin
  rd_en = 1'b0;
  rd_addr = 10'd0;
  if (pipe_en_f) begin
   if (bwd_rd_en) begin
    rd_en = 1'b1;
    rd_addr = bwd_x;
   end else if (emit_state == S_RUN && run_ph == 4'd1) begin
    rd_en = 1'b1;
    rd_addr = (run_x > MAX_WR_X) ? MAX_WR_X : run_x; // center pixel -> s2_pix_* at run_ph==2!
   end
  end
 end

 wire [9:0] run_nx_cl = (run_x + 10'd3 > MAX_WR_X) ? MAX_WR_X : (run_x + 10'd3);
 always_comb begin
  yh_rd_en = 1'b0;
  yh_rd_addr = '0;
  if (pipe_en_f) begin
   if (emit_state == S_PREFILL && prefill_cnt == 4'd4) begin
    yh_rd_en = 1'b1;
    yh_rd_addr = LG_BASE; // 4-px lg quad for x=0..3!
   end else if (emit_state == S_PREFILL && prefill_cnt >= 4'd5 && prefill_cnt <= 4'd9) begin
    yh_rd_en = 1'b1;
    yh_rd_addr = (prefill_cnt <= 4'd7) ? '0 : YH_ADDR_W'(prefill_cnt - 4'd7); // 0,0,0,1,2
   end else if (emit_state == S_RUN && run_ph == 4'd10 && run_x < MAX_WR_X) begin
    yh_rd_en = 1'b1;
    yh_rd_addr = LG_BASE + YH_ADDR_W'(run_nx_cl[9:2]); // 4-px lg quad for run_nx_cl!
   end else if (emit_state == S_RUN && run_ph == 4'd12) begin
    yh_rd_en = 1'b1;
    yh_rd_addr = YH_ADDR_W'(run_nx_cl);
   end
  end
 end

 // 1-Lane Serial B5 Tap Selection (14 outer taps of 3x5 wh window; center squared via b5_mul!)
 logic tap_lg_s0;
 logic signed [9:0] tap_wh_s0;
 always_comb begin
  case (run_ph)
   4'd0:    begin tap_lg_s0 = lg_sr_t[0]; tap_wh_s0 = wh_top[0]; end
   4'd1:    begin tap_lg_s0 = lg_sr_m[0]; tap_wh_s0 = wh_mid[0]; end
   4'd2:    begin tap_lg_s0 = lg_sr_b[0]; tap_wh_s0 = wh_bot[0]; end
   4'd3:    begin tap_lg_s0 = lg_sr_t[1]; tap_wh_s0 = wh_top[1]; end
   4'd4:    begin tap_lg_s0 = lg_sr_m[1]; tap_wh_s0 = wh_mid[1]; end
   4'd5:    begin tap_lg_s0 = lg_sr_b[1]; tap_wh_s0 = wh_bot[1]; end
   4'd6:    begin tap_lg_s0 = lg_sr_t[2]; tap_wh_s0 = wh_top[2]; end
   4'd7:    begin tap_lg_s0 = lg_sr_b[2]; tap_wh_s0 = wh_bot[2]; end
   4'd8:    begin tap_lg_s0 = lg_sr_t[3]; tap_wh_s0 = wh_top[3]; end
   4'd9:    begin tap_lg_s0 = lg_sr_m[3]; tap_wh_s0 = wh_mid[3]; end
   4'd10:   begin tap_lg_s0 = lg_sr_b[3]; tap_wh_s0 = wh_bot[3]; end
   4'd11:   begin tap_lg_s0 = lg_sr_t[4]; tap_wh_s0 = wh_top[4]; end
   4'd12:   begin tap_lg_s0 = lg_sr_m[4]; tap_wh_s0 = wh_mid[4]; end
   default: begin tap_lg_s0 = lg_sr_b[4]; tap_wh_s0 = wh_bot[4]; end
  endcase
 end

 // Ultra-lean 2-stage S_RUN pipeline: S1 (FF) -> S2 (wh^2 DSP) -> acc_s2!
 logic [9:0] s2_pix_x;
 logic s2_pix_lg, s2_pix_cg;
 logic signed [11:0] s2_pix_cy, s2_pix_ci, s2_pix_cq;
 logic signed [9:0]  s2_pix_wh_c, s2_pix_wh_v3;

 logic s1_v;
 logic [3:0] s1_ph;
 logic signed [9:0] s1_wh;

 logic s2_v;
 logic [3:0] s2_ph;
 logic signed [19:0] s2_py;
 logic [22:0] b5_acc_s2, b5_tot_s2;
 logic [18:0] b5_v3sq_s2;

 // ---------------------------------------------------------------------------
 // 2C. Stage S4/S5 Zero-Mean B5 f^2-Subband Wiener (ONE shared 15x12 DSP!)
 // ---------------------------------------------------------------------------
 logic s4_v, s4p_v, s4w_v;
 logic [3:0] s4_step; // 0..12
 logic [9:0] s4_x, s4w_x;
 logic s4_lg, s4_cg;
 logic signed [11:0] s4_cy, s4_ci, s4_cq, s4_y_out;
 logic signed [12:0] s4_yl_r;
 logic signed [9:0]  s4_b5_yh_c;
 logic [12:0] recip_q_d;

 logic [18:0] b5_vloc_r, b5_diff_vn_r;
 logic [9:0]  b5_es_r, b5_diff_sh_r;
 logic [3:0]  b5_vsh_r;
 logic [8:0]  b5_vnorm9_r;
 logic        b5_high_snr_r;
 logic signed [14:0] b5_mul_a, b5_mul_a_d;
 logic signed [14:0] b5_mul_b, b5_mul_b_d;
 logic signed [29:0] b5_mul_p;

 // ---------------------------------------------------------------------------
 // 2D. 13-Tap Rim-Guided De-Halo + 13-Tap B4c Matched-LPF CfL Chroma-SR
 // ---------------------------------------------------------------------------
 logic [3:0][9:0] dh_rd_lo_full_q;
 wire  [25:0] dh_rd_lo_q = {dh_rd_lo_full_q[2][5:0], dh_rd_lo_full_q[1], dh_rd_lo_full_q[0]};
 logic [11:0] dh_rd_hi_q;
 wire signed [8:0] cfl_ylp_q = $signed(dh_rd_lo_full_q[3][8:0]);
 logic dh_mem_we;
 logic [4:0] dh_mem_wa;
 logic [25:0] dh_mem_wlo;
 logic [11:0] dh_mem_whi;

 logic signed [11:0] cfl_ysr [0:6];
 logic cfl_lp_v;
 logic [4:0] cfl_lp_wa;
 logic signed [15:0] cfl_lp_ab;
 logic signed [12:0] cfl_lp_c;
 logic signed [11:0] cfl_lp_d;
 logic [1:0] cfl_lp_flush;
 logic [4:0] cfl_lp_fwa;
 logic cfl_ylp_we;
 logic [4:0] cfl_ylp_wa;
 logic signed [8:0] cfl_ylp_wd;

 logic dh_active;
 logic [3:0] dh_ph; // 0..12 (13 cycles: 0, -6..-1, +1..+6)
 logic [9:0] dh_cx;
 logic [3:0] dh_tail;
 logic [3:0] dh_tail_ph;
 logic [9:0] dh_tail_cx;

 logic dh_rd_v;
 logic [3:0] dh_rd_ph;
 logic dh_tap_v;
 logic [3:0] dh_tap_ph;
 logic [25:0] dh_tap_lo_r;
 logic [11:0] dh_tap_hi_r;
 logic signed [8:0] dh_tap_ylp_r;

 logic dh_c_lg, dh_c_cg;
 logic signed [11:0] dh_c_y, dh_c_i, dh_c_q;

 // 13-tap Rim-Guided De-Halo Stage A accumulators (dh_tap_ph = 0..12)
 logic signed [13:0] dh_l_sum3, dh_r_sum3;
 logic signed [11:0] dh_l_hi3, dh_l_lo3, dh_l_bm2, dh_l_pkn, dh_l_pkf;
 logic signed [11:0] dh_r_hi3, dh_r_lo3, dh_r_bm2, dh_r_pkn, dh_r_pkf;

 // De-Halo Stage B (14 shallow 1-op steps: 0..6 left, 7..13 right) -> S5D!
 logic dhb_active;
 logic [3:0] dhb_step; // 0..13
 logic dhb_c_lg, dhb_c_cg;
 logic signed [11:0] dhb_c_y, dhb_c_i, dhb_c_q;
 logic signed [13:0] dhb_l_sum3, dhb_r_sum3;
 logic signed [11:0] dhb_l_hi3, dhb_l_lo3, dhb_l_bm2, dhb_l_pkn, dhb_l_peak;
 logic signed [11:0] dhb_r_hi3, dhb_r_lo3, dhb_r_bm2, dhb_r_pkn, dhb_r_peak;
 logic signed [11:0] dhb_bg_r, dhb_hi3_r, dhb_lo3_r, dhb_bgmax_r, dhb_pkn_r, dhb_peak_r;
 logic signed [13:0] dhb_rim_pos_r, dhb_def_r, dhb_ratio_lim_r;
 logic [4:0] dhb_w_rim, dhb_w_flat, dhb_w_opp, dhb_w_near, dhb_w_depth;
 logic [4:0] dhb_w1, dhb_w2, dhb_w3, dhb_w4;
 logic [8:0] dhb_def_c, dhb_lift_l;
 logic [8:0] dhb_lift_a_r;
 logic [3:0] dhb_lift_b_r;
 (* multstyle = "dsp" *) logic [12:0] dhb_lift_prod_r;

 // 1 shared 5x5 multiplier for De-Halo Stage B (steps 2..6, 9..13)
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

 // Feed-forward Stage S5D (10 shallow 1-op cycles: CfL-I+RightLift -> CfL-Q -> cm -> ud4/cs4 -> uc4 -> keep5 -> DSP core -> S6!)
 logic s5d_v;
 logic [3:0] s5d_step;
 logic s5d_lg, s5d_cg, s5d_use_cfl;
 logic signed [11:0] s5d_cy, s5d_y_dh, s5d_i, s5d_q, s5d_imin, s5d_imax, s5d_qmin, s5d_qmax;
 logic [8:0] s5d_lift_l;
 logic signed [14:0] s5d_pred;
 logic [12:0] s5d_cm;
 logic [4:0] s5d_ud4, s5d_cs4, s5d_keep5;
 logic [9:0] s5d_uc4_prod_r;
 logic signed [17:0] s5d_core_i_r, s5d_core_q_r;
 (* multstyle = "dsp" *) wire [9:0] s5d_uc4_prod_w = {5'd0, s5d_ud4} * {5'd0, s5d_cs4};
 (* multstyle = "dsp" *) wire signed [17:0] s5d_core_i_w = s5d_i * $signed({1'b0, s5d_keep5});
 (* multstyle = "dsp" *) wire signed [17:0] s5d_core_q_w = s5d_q * $signed({1'b0, s5d_keep5});

 // B4c Matched-LPF CfL Chroma-SR pipeline (compact Q1 9-bit regression, FULL Q4 output!)
 logic signed [8:0]  cfl_y0_r, cfl_i0_r, cfl_q0_r;
 logic signed [11:0] cfl_yhi_c_r;
 logic signed [11:0] cfl_imin_r, cfl_imax_r, cfl_qmin_r, cfl_qmax_r;
 logic cfl1_v, cfl1_first, cfl1_last;
 logic signed [8:0]  cfl1_dy, cfl1_di, cfl1_dq;
 logic cfl2_v, cfl2_first, cfl2_last;
 logic [17:0] cfl2_pyy, cfl2_pii, cfl2_pqq;
 logic signed [17:0] cfl2_pyi, cfl2_pyq;
 logic signed [12:0] cfl_sy, cfl_si, cfl_sq;
 logic [19:0] cfl_syy, cfl_sii, cfl_sqq;
 logic signed [20:0] cfl_syi, cfl_syq;

 logic cfl_active;
 logic [3:0] cfl_st; // 0..12
 logic signed [11:0] cfl_yhi_s, cfl_imin_s, cfl_imax_s, cfl_qmin_s, cfl_qmax_s;
 logic signed [12:0] cfl_sy_s, cfl_si_s, cfl_sq_s;
 logic signed [20:0] cfl_syi_s, cfl_syq_s;
 logic [14:0] cfl_vy_s, cfl_vi_s, cfl_vq_s;
 logic signed [15:0] cfl_covi_s, cfl_covq_s;
 logic [2:0]  cfl_dsh_r;
 logic [8:0]  cfl_dnorm9_r;
 logic [12:0] shared_rom_q, cfl_inv_d, cfl_inv_dd;
 logic signed [24:0] cfl_t13_r;
 logic [2:0]  cfl_conf_r;
 logic [23:0] cfl_vv_hold, cfl_vv_th4, cfl_vv_th3;
 logic signed [9:0]  cfl_ai_r, cfl_aq_r;
 logic signed [15:0] cfl_m_a, cfl_m_b;
 logic signed [31:0] cfl_p;
 logic signed [11:0] cfl_norm_a_r;
 logic signed [9:0]  cfl_gp_a_r;
 logic [5:0]         cfl_gp_b_r;
 logic signed [16:0] cfl_gp_p;
 logic signed [12:0] cfl_bl_a_r;
 logic signed [9:0]  cfl_bl_b_r;
 logic signed [25:0] cfl_norm_p;
 logic signed [22:0] cfl_bl_p;

 // Shared 19-bit B5 shifter (serves BOTH b5_vnorm9_r at st=2 AND b5_diff_sh_r at st=5!)
 wire [18:0] b5_sh_out = ((s4_step == 4'd2) ? b5_vloc_r : b5_diff_vn_r) >> b5_vsh_r;

 // DSP-mapped CfL gain scaler (unconditional AX/AY -> OUT hard DSP!)
 // cfl_en=1 uses cti_mode Low(8/6)/Med(11/8)/High(14/10) (and Max 14/10 when cti=0 standalone);
 // cfl_en=0 uses gentler legacy CTI Low(6/4)/Med(8/6)/High(10/7) so both controls have distinct effect.
 wire        cfl_gp_is_q = (cfl_st == 4'd10);
 wire [3:0]  cfl_base_g  = f_cfl_en
                         ? ((f_cti_mode == 2'd1) ? (cfl_gp_is_q ? 4'd6  : 4'd8)
                          : (f_cti_mode == 2'd2) ? (cfl_gp_is_q ? 4'd8  : 4'd11)
                                                 : (cfl_gp_is_q ? 4'd10 : 4'd14))
                         : ((f_cti_mode == 2'd3) ? (cfl_gp_is_q ? 4'd7  : 4'd10)
                          : (f_cti_mode == 2'd2) ? (cfl_gp_is_q ? 4'd6  : 4'd8)
                                                 : (cfl_gp_is_q ? 4'd4  : 4'd6));
 logic [5:0] cfl_g6;
 always_comb begin
  case (cfl_conf_r)
   3'd1: cfl_g6 = {2'd0, cfl_base_g};
   3'd2: cfl_g6 = {1'd0, cfl_base_g, 1'b0};
   3'd3: cfl_g6 = {1'd0, cfl_base_g, 1'b0} + {2'd0, cfl_base_g};
   3'd4: cfl_g6 = {cfl_base_g, 2'b00};
   default: cfl_g6 = 6'd0;
  endcase
 end
 wire signed [9:0] cfl_a_sel = cfl_gp_is_q ? cfl_aq_r : cfl_ai_r;
 (* multstyle = "dsp" *) wire signed [16:0] cfl_gp_w = cfl_gp_a_r * $signed({1'b0, cfl_gp_b_r});

 // dh_mem + cfl_ylp_mem read address (dh_ph = 0..12 -> 0, -6..-1, +1..+6)
 logic [4:0] dh_raddr;
 logic dh_ren;
 always_comb begin
  dh_ren = 1'b0;
  dh_raddr = 5'd0;
  if (pipe_en_f && dh_active) begin
   logic signed [11:0] rel_d, px_i;
   dh_ren = 1'b1;
   case (dh_ph)
    4'd0:  rel_d =  12'sd0;
    4'd1:  rel_d = -12'sd6;
    4'd2:  rel_d = -12'sd5;
    4'd3:  rel_d = -12'sd4;
    4'd4:  rel_d = -12'sd3;
    4'd5:  rel_d = -12'sd2;
    4'd6:  rel_d = -12'sd1;
    4'd7:  rel_d =  12'sd1;
    4'd8:  rel_d =  12'sd2;
    4'd9:  rel_d =  12'sd3;
    4'd10: rel_d =  12'sd4;
    4'd11: rel_d =  12'sd5;
    default: rel_d = 12'sd6;
   endcase
   px_i = $signed({2'd0, dh_cx}) + rel_d;
   if (px_i < 12'sd0) px_i = 12'sd0;
   else if (px_i > $signed({2'd0, LAST_OUT_X})) px_i = $signed({2'd0, LAST_OUT_X});
   dh_raddr = px_i[4:0];
  end
 end

 wire [4:0] dh_lo_wa    = dh_mem_we ? dh_mem_wa : cfl_ylp_wa;
 wire       use_cfl_rom = cfl_active && (cfl_st == 4'd3);
 wire [9:0] shared_rom_addr = use_cfl_rom ? {1'b0, cfl_dnorm9_r} : {1'b1, b5_vnorm9_r};

 always_ff @(posedge fast_clk) begin
  if (dh_mem_we) begin
   dh_mem_lo[dh_lo_wa][0] <= dh_mem_wlo[9:0];
   dh_mem_lo[dh_lo_wa][1] <= dh_mem_wlo[19:10];
   dh_mem_lo[dh_lo_wa][2] <= {4'd0, dh_mem_wlo[25:20]};
   dh_mem_hi[dh_mem_wa]   <= dh_mem_whi;
  end
  if (cfl_ylp_we) begin
   dh_mem_lo[dh_lo_wa][3] <= {cfl_ylp_wd[8], cfl_ylp_wd};
  end
  if (dh_ren) begin
   dh_rd_lo_full_q <= dh_mem_lo[dh_raddr];
   dh_rd_hi_q      <= dh_mem_hi[dh_raddr];
  end
  if (pipe_en_f) begin
   shared_rom_q <= shared_recip_rom[shared_rom_addr];
   if (s4_v && s4_step == 4'd4)      recip_q_d <= shared_rom_q;
   if (cfl_active && cfl_st == 4'd4) cfl_inv_d <= shared_rom_q;
  end
 end
 // synthesis translate_off
 always @(posedge fast_clk) if (!reset_f && pipe_en_f) begin
  assert(!(dh_mem_we && cfl_ylp_we)) else $fatal(1, "dh_mem_lo write port collision");
  assert(!(s4_v && s4_step == 4'd3 && cfl_active && cfl_st == 4'd3)) else $fatal(1, "shared_recip_rom read port collision");
 end
 // synthesis translate_on

 // ---------------------------------------------------------------------------
 // 2E. Stage S6/S7 YIQ -> YCbCr10 / RGB8 + S_PREFILL Calibration (1 DSP!)
 // ---------------------------------------------------------------------------
 logic signed [13:0] cal_cy, cal_cir, cal_cqr, cal_cig, cal_cqg, cal_cib, cal_cqb;
 logic s6_v;
 logic [2:0] s6_step;
 logic s6_lg, s6_cg;
 logic signed [11:0] s6_y, s6_i, s6_q;

 logic signed [13:0] s7_ma_r, s7_mb_r, s7_ma_d, s7_mb_d;
 logic s7m_v, s7m2_v;
 logic [2:0] s7m_step, s7m2_step;
 logic s7m_lg, s7m_cg, s7m2_lg, s7m2_cg;

 logic signed [27:0] s7_prod_r;
 logic s7_v;
 logic [2:0] s7_step;
 logic s7_lg, s7_cg;
 logic signed [26:0] s7_y_term, s7_acc;

 logic s7b_v;
 logic [1:0] s7b_ch;
 logic [9:0] out_x_cnt;
 logic s7b_lg, s7b_cg;
 logic signed [27:0] s7b_sum;
 logic [7:0] rgb_r_hold, rgb_g_hold;
 logic [9:0] y10_hold, cr10_hold;

 wire fast_pipe_empty = !s1_v && !s2_v && !s4_v && !s4p_v && !s4w_v && !cfl_lp_v && (cfl_lp_flush == 2'd0) &&
                        !dh_active && !dh_rd_v && !dh_tap_v && (dh_tail == 4'd0) && !dhb_active && !s5d_v &&
                        !cfl1_v && !cfl2_v && !cfl_active &&
                        !s6_v && !s7m_v && !s7m2_v && !s7_v && !s7b_v && !s7_skid_v &&
                        !out_buf_full_f;

 wire dh_launch_s4   = s4w_v && (s4w_x >= 10'd9);
 wire dh_launch_tail = !dh_launch_s4 && (dh_tail != 4'd0) && (dh_tail_ph == 4'd13);
 wire dh_launch_now  = dh_launch_s4 || dh_launch_tail;
 wire [9:0] dh_launch_cx = dh_launch_s4 ? (s4w_x - 10'd9) : dh_tail_cx;

 // ===========================================================================
 // Main 240 MHz Sequential Process (Split: Control/Reset vs Reset-Free Datapath!)
 // ===========================================================================
 always_ff @(posedge fast_clk) begin
  out_tog_80_f <= out_tog_80;
 end

 // ---------------------------------------------------------------------------
 // Block A: Compact Control & Reset FSM (~150 FFs -> eliminates reset_f fanout!)
 // ---------------------------------------------------------------------------
 always_ff @(posedge fast_clk) begin
  if (reset_f) begin
   emit_state <= S_IDLE;
   job_start_tog_240 <= 1'b0; job_done_tog_240 <= 1'b0;
   w240_tog <= 1'b0; f240_tog <= 1'b0; yh240_tog <= 1'b0; lg240_tog <= 1'b0;
   out_tog_240 <= 1'b0;
   out_xfer_rgb <= 24'd0; out_xfer_ycbcr <= {10'd0, 10'd512, 10'd512}; out_xfer_good <= 1'b0; out_xfer_cgood <= 1'b0; out_xfer_x <= 10'd0;
   s7_skid_v <= 1'b0; s7_skid_rgb <= 24'd0; s7_skid_ycbcr <= {10'd0, 10'd512, 10'd512}; s7_skid_lg <= 1'b0; s7_skid_cg <= 1'b0; s7_skid_x <= 10'd0;
   pipe_en_f <= 1'b1;

   f_top_bank <= 2'd0; f_mid_bank <= 2'd0; f_bot_bank <= 2'd0;
   f_mid_cbank <= 2'd0; f_bwd_cbank <= 2'd0; f_bwd_fwd_bank <= 1'b0;
   f_slot <= 9'd0; f_parity <= 1'b0; f_setup <= 1'b1; f_bwd_first <= 1'b0; f_bwd_launch_pre <= 1'b0;
   f_y_mode <= 2'd0; f_c_mode <= 2'd0; f_dh_mode <= 2'd0; f_cti_mode <= 2'd0;
   f_cfl_en <= 1'b0; f_b5_en <= 1'b0; f_b5_slope <= 4'd4; f_b5_n2_base <= 14'd128;
   f_luma_gain <= 9'd256; f_chroma_gain <= 9'd256;
   f_iir_a_c <= 3'd0; f_iir_ty_c <= 12'd0; f_iir_tc_c <= 13'd0; f_iir_bl_c <= 5'd0; f_iir_av_c <= 5'd16;
   f_dhb_str5 <= 5'd0; f_dhb_cap_q4 <= 9'd0;

   cal_cy <= 14'sd2823; cal_cir <= 14'sd2700; cal_cqr <= 14'sd1753;
   cal_cig <= -14'sd769; cal_cqg <= -14'sd1826; cal_cib <= -14'sd3119; cal_cqb <= 14'sd4802;

   bwd_warmup_cnt <= 3'd0; bwd_rd_done <= 1'b0; bwd_ph <= 2'd0; bwd_x <= 10'd0; b2m_x <= 10'd0; b3w_x <= 10'd0;
   b0r_v <= 1'b0; b1a_v <= 1'b0; b1b_v <= 1'b0; b1c_v <= 1'b0;
   b2_v <= 1'b0; b2_ph <= 1'b0; b2m_v <= 1'b0; b2m_ph <= 1'b0; b2p_v <= 1'b0;
   b3a0_v <= 1'b0; b3a1_v <= 1'b0; b3a1_ph <= 1'b0; b3m_v <= 1'b0; b3m_ph <= 1'b0; b3b_v <= 1'b0;
   bwd_prev_lg <= 1'b0; bwd_prev_cg <= 1'b0;

   prefill_cnt <= 4'd0; run_x <= 10'd0; run_ph <= 4'd0; drain_cnt <= 8'd0; out_x_cnt <= 10'd0;
   s1_v <= 1'b0; s2_v <= 1'b0;
   s4_v <= 1'b0; s4_step <= 4'd0; s4p_v <= 1'b0; s4w_v <= 1'b0;

   dh_mem_we <= 1'b0;
   cfl_lp_v <= 1'b0; cfl_lp_flush <= 2'd0; cfl_ylp_we <= 1'b0;
   dh_active <= 1'b0; dh_ph <= 4'd0;
   dh_rd_v <= 1'b0; dh_rd_ph <= 4'd0;
   dh_tap_v <= 1'b0; dh_tap_ph <= 4'd0;
   dh_tail <= 4'd0; dh_tail_ph <= 4'd0;
   dhb_active <= 1'b0; dhb_step <= 4'd0;
   s5d_v <= 1'b0; s5d_step <= 4'd0;
   cfl1_v <= 1'b0; cfl2_v <= 1'b0; cfl_active <= 1'b0; cfl_st <= 4'd0;
   s6_v <= 1'b0; s6_step <= 3'd0; s7m_v <= 1'b0; s7m2_v <= 1'b0; s7_v <= 1'b0; s7b_v <= 1'b0;
   rgb_r_hold <= 8'd0; rgb_g_hold <= 8'd0;
   y10_hold   <= 10'd0; cr10_hold <= 10'd512;
  end else begin
   if (w80_tog != w240_tog) w240_tog <= w80_tog;
   if (f80_tog != f240_tog) f240_tog <= f80_tog;
   if (yh80_tog != yh240_tog) yh240_tog <= yh80_tog;
   else if (lg80_tog != lg240_tog) lg240_tog <= lg80_tog;

   if (s7_skid_v && !out_buf_full_f) begin
    out_xfer_rgb   <= s7_skid_rgb;
    out_xfer_ycbcr <= s7_skid_ycbcr;
    out_xfer_good  <= s7_skid_lg;
    out_xfer_cgood <= s7_skid_cg;
    out_xfer_x     <= s7_skid_x;
    out_tog_240    <= ~out_tog_240;
    s7_skid_v      <= 1'b0;
   end
   pipe_en_f <= !(s7_skid_v && out_buf_full_f);

   if (pipe_en_f) begin
    dh_mem_we <= 1'b0;
    cfl_ylp_we <= 1'b0;
    s1_v <= 1'b0;

    case (emit_state)
     S_IDLE: begin
      if (job_start_tog_80 != job_start_tog_240) begin
       job_start_tog_240 <= job_start_tog_80;
       f_top_bank <= e_top_bank; f_mid_bank <= e_mid_bank; f_bot_bank <= e_bot_bank;
       f_mid_cbank <= e_mid_cbank; f_bwd_cbank <= bwd_cbank_job; f_bwd_fwd_bank <= bwd_fwd_bank_job;
       f_slot <= e_slot; f_parity <= e_parity; f_setup <= e_setup;
       f_bwd_first <= bwd_first_line_job; f_bwd_launch_pre <= bwd_launch_prefill_job;
       f_y_mode <= y_mode_active; f_c_mode <= c_mode_active;
       f_dh_mode <= dehalo_mode_active; f_cti_mode <= cti_mode_active;
       f_cfl_en <= cfl_en_active; f_b5_en <= b5_en_active; f_b5_slope <= b5_slope_active;
       case (y_mode_active)
        2'd1:    f_b5_n2_base <= {3'd0, sig2_h0_q8[11:1]};
        2'd2:    f_b5_n2_base <= {1'd0, sig2_h0_q8, 1'b0};
        2'd3: begin
         logic [14:0] n2_hi;
         n2_hi = {1'b0, sig2_h0_q8, 2'b00} + {4'd0, sig2_h0_q8[11:1]};
         f_b5_n2_base <= n2_hi[14] ? 14'd16383 : n2_hi[13:0];
        end
        default: f_b5_n2_base <= 14'd0;
       endcase
       f_luma_gain <= e_luma_gain; f_chroma_gain <= e_chroma_gain;
       case (c_mode_active)
        2'd1: begin f_iir_a_c <= 3'd3; f_iir_tc_c <= 13'd64;  f_iir_ty_c <= 12'd72; f_iir_bl_c <= 5'd10; f_iir_av_c <= 5'd8; end
        2'd2: begin f_iir_a_c <= 3'd2; f_iir_tc_c <= 13'd88;  f_iir_ty_c <= 12'd80; f_iir_bl_c <= 5'd14; f_iir_av_c <= 5'd6; end
        2'd3: begin f_iir_a_c <= 3'd1; f_iir_tc_c <= 13'd120; f_iir_ty_c <= 12'd96; f_iir_bl_c <= 5'd16; f_iir_av_c <= 5'd4; end
        default: begin f_iir_a_c <= 3'd0; f_iir_tc_c <= 13'd0; f_iir_ty_c <= 12'd0; f_iir_bl_c <= 5'd0; f_iir_av_c <= 5'd16; end
       endcase
       case (dehalo_mode_active)
        2'd1:    begin f_dhb_str5 <= 5'd9;  f_dhb_cap_q4 <= 9'd192; end
        2'd2:    begin f_dhb_str5 <= 5'd13; f_dhb_cap_q4 <= 9'd256; end
        2'd3:    begin f_dhb_str5 <= 5'd15; f_dhb_cap_q4 <= 9'd320; end
        default: begin f_dhb_str5 <= 5'd0;  f_dhb_cap_q4 <= 9'd0;   end
       endcase

       if (job_is_bwd) begin
        bwd_warmup_cnt <= 3'd6; bwd_rd_done <= 1'b0; bwd_ph <= 2'd0;
        bwd_x <= MAX_WR_X; b2m_x <= MAX_WR_X; b3w_x <= MAX_WR_X;
        b0r_v <= 1'b0; b1a_v <= 1'b0; b1b_v <= 1'b0; b1c_v <= 1'b0;
        b2_v <= 1'b0; b2_ph <= 1'b0; b2m_v <= 1'b0; b2m_ph <= 1'b0; b2p_v <= 1'b0;
        b3a0_v <= 1'b0; b3a1_v <= 1'b0; b3a1_ph <= 1'b0; b3m_v <= 1'b0; b3m_ph <= 1'b0; b3b_v <= 1'b0;
        emit_state <= S_BWD;
       end else begin
        prefill_cnt <= 4'd0;
        emit_state <= S_PREFILL;
       end
      end
     end

     S_BWD: begin
      if (bwd_warmup_cnt != 3'd0) begin
       bwd_warmup_cnt <= bwd_warmup_cnt - 3'd1;
       b0r_v <= 1'b0;
      end else if (!bwd_rd_done) begin
       if (bwd_ph == 2'd0) begin
        b0r_v <= 1'b0; bwd_ph <= 2'd1;
       end else if (bwd_ph == 2'd1) begin
        b0r_v <= 1'b1; bwd_ph <= 2'd2;
       end else begin
        b0r_v <= 1'b0; bwd_ph <= 2'd0;
        if (bwd_x == 10'd0) bwd_rd_done <= 1'b1;
        else bwd_x <= bwd_x - 10'd1;
       end
      end else begin
       b0r_v <= 1'b0;
      end

      b1a_v <= b0r_v;
      b1b_v <= b1a_v;
      b1c_v <= b1b_v;
      if (b1b_v) begin
       bwd_prev_lg <= b1_lg; bwd_prev_cg <= b1_cg;
      end

      if (b1c_v) begin
       b2_v <= 1'b1; b2_ph <= 1'b0;
      end else if (b2_v) begin
       if (!b2_ph) b2_ph <= 1'b1;
       else b2_v <= 1'b0;
      end

      b2m_v <= b2_v; b2m_ph <= b2_ph;
      b2p_v <= b2m_v && b2m_ph;
      if (b2m_v && b2m_ph) b2m_x <= b2m_x - 10'd1;

      b3a0_v <= b2p_v;
      if (b3a0_v) begin
       b3a1_v <= 1'b1; b3a1_ph <= 1'b0;
      end else if (b3a1_v) begin
       if (!b3a1_ph) b3a1_ph <= 1'b1;
       else b3a1_v <= 1'b0;
      end

      b3m_v <= b3a1_v; b3m_ph <= b3a1_ph;
      b3b_v <= b3m_v && b3m_ph;
      if (b3b_v) begin
       b3w_x <= b3w_x - 10'd1;
       if (b3b_last) begin
        b3b_v <= 1'b0;
        if (f_bwd_launch_pre) begin
         emit_state <= S_PREFILL;
         prefill_cnt <= 4'd0;
        end else begin
         emit_state <= S_IDLE;
         job_done_tog_240 <= ~job_done_tog_240;
        end
       end
      end
     end

     S_PREFILL: begin
      case (prefill_cnt)
       4'd4:  cal_cy  <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd5:  cal_cir <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd6:  cal_cqr <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd7:  cal_cig <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd8:  cal_cqg <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd9:  cal_cib <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       4'd10: cal_cqb <= 14'(($signed(s7_prod_r[23:0]) + 24'sd128) >>> 8);
       default: ;
      endcase
      if (prefill_cnt == 4'd11) begin
       emit_state <= S_RUN;
       run_x      <= 10'd0;
       run_ph     <= 4'd0;
       out_x_cnt  <= 10'd0;
      end else begin
       prefill_cnt <= prefill_cnt + 4'd1;
      end
     end

     S_RUN: begin
      s1_v <= 1'b1;
      if (run_ph == 4'd13) begin
       run_ph <= 4'd0;
       if (run_x == LAST_OUT_X) begin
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
      if (drain_cnt >= 8'd190 && fast_pipe_empty) begin
       emit_state <= S_IDLE;
       job_done_tog_240 <= ~job_done_tog_240;
      end else if (drain_cnt < 8'd255) begin
       drain_cnt <= drain_cnt + 8'd1;
      end
     end
    endcase

    s2_v <= s1_v;
    if (s2_v && s2_ph == 4'd13) begin
     s4_v <= 1'b1; s4_step <= 4'd0;
    end

    if (cfl_lp_v) begin
     cfl_ylp_we <= 1'b1;
     cfl_lp_v   <= 1'b0;
    end
    if (cfl_lp_flush != 2'd0 || (s4w_v && s4w_x >= 10'd3)) begin
     cfl_lp_v <= 1'b1;
     if (cfl_lp_flush != 2'd0) cfl_lp_flush <= cfl_lp_flush - 2'd1;
    end

    s4p_v <= 1'b0;
    if (s4_v) begin
     if (s4_step == 4'd12) begin
      s4p_v   <= 1'b1;
      s4_v    <= 1'b0;
      s4_step <= 4'd0;
     end else begin
      s4_step <= s4_step + 4'd1;
     end
    end
    s4w_v <= s4p_v;
    if (s4w_v) begin
     dh_mem_we <= 1'b1;
     if (s4w_x == 10'd0) begin
      dh_tail <= 4'd0; dh_tail_ph <= 4'd0;
     end else if (s4w_x == LAST_OUT_X) begin
      dh_tail <= 4'd9; dh_tail_ph <= 4'd0;
      cfl_lp_flush <= 2'd3;
     end
    end

    if (!dh_launch_s4 && dh_tail != 4'd0) begin
     if (dh_tail_ph == 4'd13) begin
      dh_tail_ph <= 4'd0; dh_tail <= dh_tail - 4'd1;
     end else begin
      dh_tail_ph <= dh_tail_ph + 4'd1;
     end
    end

    if (dh_launch_now) begin
     dh_active <= 1'b1; dh_ph <= 4'd0;
    end else if (dh_active) begin
     if (dh_ph == 4'd12) begin dh_active <= 1'b0; dh_ph <= 4'd0; end
     else dh_ph <= dh_ph + 4'd1;
    end

    dh_rd_v   <= dh_active;
    dh_rd_ph  <= dh_ph;
    dh_tap_v  <= dh_rd_v;
    dh_tap_ph <= dh_rd_ph;

    cfl1_v <= 1'b0;
    if (dh_tap_v && dh_tap_ph != 4'd0) cfl1_v <= cfl_en_eff;

    if (dh_tap_v && dh_tap_ph == 4'd12) begin
     dhb_active <= 1'b1; dhb_step <= 4'd0;
    end else if (dhb_active) begin
     if (dhb_step == 4'd13) begin
      dhb_active <= 1'b0; dhb_step <= 4'd0;
     end else begin
      dhb_step <= dhb_step + 4'd1;
     end
    end

    if (dhb_active && dhb_step == 4'd13) begin
     s5d_v    <= 1'b1;
     s5d_step <= 4'd0;
    end else if (s5d_v) begin
     if (s5d_step == 4'd9) begin
      s6_v     <= 1'b1;
      s6_step  <= 3'd0;
      s5d_v    <= 1'b0;
      s5d_step <= 4'd0;
     end else begin
      s5d_step <= s5d_step + 4'd1;
     end
    end

    cfl2_v <= cfl1_v;
    if (cfl2_v && cfl2_last) begin
     cfl_active <= 1'b1; cfl_st <= 4'd0;
    end
    if (cfl_active) begin
     if (cfl_st == 4'd12) begin
      cfl_active <= 1'b0; cfl_st <= 4'd0;
     end else begin
      cfl_st <= cfl_st + 4'd1;
     end
    end

    s7m_v <= s6_v;
    if (s6_v) begin
     if (OUTPUT_YCBCR10) begin
      if (s6_step == 3'd4) begin s6_v <= 1'b0; s6_step <= 3'd0; end
      else s6_step <= s6_step + 3'd1;
     end else begin
      if (s6_step == 3'd6) begin s6_v <= 1'b0; s6_step <= 3'd0; end
      else s6_step <= s6_step + 3'd1;
     end
    end

    s7m2_v <= s7m_v;
    s7_v   <= s7m2_v;
    s7b_v  <= 1'b0;
    if (s7_v) begin
     if (OUTPUT_YCBCR10) begin
      if (s7_step == 3'd0 || s7_step == 3'd2 || s7_step >= 3'd4) s7b_v <= 1'b1;
     end else begin
      if (s7_step == 3'd2 || s7_step == 3'd4 || s7_step >= 3'd6) s7b_v <= 1'b1;
     end
    end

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
        s7_skid_x     <= out_x_cnt;
        out_x_cnt     <= out_x_cnt + 10'd1;
       end
      endcase
     end else begin
      logic [3:0] b_idx;
      logic [7:0] ch8;
      b_idx = bayer4x4({~f_slot[0], f_parity}, out_x_cnt[1:0]);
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
        s7_skid_x     <= out_x_cnt;
        out_x_cnt     <= out_x_cnt + 10'd1;
       end
      endcase
     end
    end
   end
  end
 end

 // ---------------------------------------------------------------------------
 // Block B: Reset-Free 240 MHz Datapath (~4,000 FFs -> zero reset_f CE bloat!)
 // ---------------------------------------------------------------------------
 always_ff @(posedge fast_clk) begin
  if (pipe_en_f) begin
   case (emit_state)
    S_BWD: begin
     if (bwd_warmup_cnt == 3'd0 && !bwd_rd_done && bwd_ph == 2'd1) begin
      b0r_first_px <= (bwd_x == MAX_WR_X);
      b0r_last     <= (bwd_x == 10'd0);
      b0r_raw      <= bwd_rd_word;
     end

     if (b0r_v) begin
      logic raw_lg, raw_cg;
      logic signed [11:0] raw_y, raw_i, raw_q, bi_q4, bq_q4;
      raw_lg = b0r_raw[37]; raw_cg = b0r_raw[36];
      raw_y  = $signed(b0r_raw[35:24]); raw_i = $signed(b0r_raw[23:12]); raw_q = $signed(b0r_raw[11:0]);
      b1_first_px <= b0r_first_px; b1_last <= b0r_last;
      b1_lg <= raw_lg; b1_cg <= raw_cg;
      b1_raw_y <= raw_y; b1_raw_i <= raw_i; b1_raw_q <= raw_q;
      b1a_di_d_r <= 17'($signed({raw_i, 4'b0})) - 17'(bwd_i_q8);
      b1a_dq_d_r <= 17'($signed({raw_q, 4'b0})) - 17'(bwd_q_q8);
      if (b0r_first_px) begin
       b1a_dy_b <= 12'd0; b1a_di_b <= 12'd0; b1a_dq_b <= 12'd0;
      end else begin
       bi_q4 = 12'((bwd_i_q8 + 16'sd8) >>> 4);
       bq_q4 = 12'((bwd_q_q8 + 16'sd8) >>> 4);
       b1a_dy_b <= abs13(13'(raw_y) - 13'(bwd_prev_y));
       b1a_di_b <= abs13(13'(raw_i) - 13'(bi_q4));
       b1a_dq_b <= abs13(13'(raw_q) - 13'(bq_q4));
      end
     end

     if (b1a_v) begin
      logic [12:0] dc_b, tc_eff_b;
      dc_b     = {1'b0, b1a_di_b} + {1'b0, b1a_dq_b};
      tc_eff_b = (b1_raw_y < 12'sd640) ? (f_iir_tc_c + {1'b0, f_iir_tc_c[12:1]}) : f_iir_tc_c;
      b1b_ok_bc <= !b1_first_px && b1_lg && b1_cg &&
                   bwd_prev_lg && bwd_prev_cg && (b1a_dy_b <= f_iir_ty_c) && (dc_b <= tc_eff_b);
      b1b_di_q8 <= 17'((bwd_di_p + 21'sd8) >>> 4);
      b1b_dq_q8 <= 17'((bwd_dq_p + 21'sd8) >>> 4);
     end

     if (b1b_v) begin
      logic signed [15:0] bi_n, bq_n;
      bi_n = b1b_ok_bc ? clamp16s(17'(bwd_i_q8) + b1b_di_q8) : {b1_raw_i, 4'b0};
      bq_n = b1b_ok_bc ? clamp16s(17'(bwd_q_q8) + b1b_dq_q8) : {b1_raw_q, 4'b0};
      bwd_i_q8 <= bi_n; bwd_q_q8 <= bq_n;
      bwd_prev_y <= b1_raw_y;
      b1c_ef_i_m4r <= 15'($signed(iir_fwd_q[19:10])) - 15'($signed({b1_raw_i, 1'b0}));
      b1c_ef_q_m4r <= 15'($signed(iir_fwd_q[9:0]))   - 15'($signed({b1_raw_q, 1'b0}));
     end

     if (b1c_v) begin
      logic signed [12:0] eb_i, eb_q;
      eb_i = q8_to_q5(bwd_i_q8);
      eb_q = q8_to_q5(bwd_q_q8);
      b2_last <= b1_last; b2_lg <= b1_lg; b2_cg <= b1_cg;
      b2_raw_y <= b1_raw_y; b2_raw_i <= b1_raw_i; b2_raw_q <= b1_raw_q;
      b2_dc_in_r   <= 14'((16'(b1c_ef_i_m4r) + 16'(eb_i) + 16'sd1) >>> 1);
      b2_dq_hold_r <= 14'((16'(b1c_ef_q_m4r) + 16'(eb_q) + 16'sd1) >>> 1);
     end else if (b2_v && !b2_ph) begin
      b2_dc_in_r <= b2_dq_hold_r;
     end

     if (b2_v) b2_prod_c <= b2_dc_in_r * $signed({1'b0, f_iir_bl_c});

     if (b2m_v) begin
      if (!b2m_ph) begin
       b2p_ih <= (b2_lg && b2_cg)
                 ? clamp13(15'($signed({b2_raw_i, 1'b0})) + 15'((b2_prod_c + 20'sd8) >>> 4))
                 : $signed({b2_raw_i, 1'b0});
       b2p_last <= b2_last; b2p_lg <= b2_lg; b2p_cg <= b2_cg;
       b2p_raw_y <= b2_raw_y;
      end else begin
       b2p_qh <= (b2_lg && b2_cg)
                 ? clamp13(15'($signed({b2_raw_q, 1'b0})) + 15'((b2_prod_c + 20'sd8) >>> 4))
                 : $signed({b2_raw_q, 1'b0});
      end
     end

     if (b2p_v) begin
      logic signed [11:0] v_y_now;
      logic signed [12:0] v_i_now, v_q_now;
      v_y_now = $signed(iir_v_q[37:26]);
      v_i_now = $signed(iir_v_q[25:13]);
      v_q_now = $signed(iir_v_q[12:0]);
      b3a0_v_lg <= iir_v_q[39]; b3a0_v_cg <= iir_v_q[38];
      b3a0_v_i <= v_i_now; b3a0_v_q <= v_q_now;
      b3a0_dy_vc <= abs13(13'(b2p_raw_y) - 13'(v_y_now));
      b3a0_di_vc <= abs13(13'(b2p_ih >>> 1) - 13'(v_i_now >>> 1));
      b3a0_dq_vc <= abs13(13'(b2p_qh >>> 1) - 13'(v_q_now >>> 1));
     end

     if (b3a0_v) begin
      logic [12:0] dc_vc, tc_eff_v;
      dc_vc    = {1'b0, b3a0_di_vc} + {1'b0, b3a0_dq_vc};
      tc_eff_v = (b2p_raw_y < 12'sd640) ? (f_iir_tc_c + {1'b0, f_iir_tc_c[12:1]}) : f_iir_tc_c;
      b3a1_last <= b2p_last; b3a1_lg <= b2p_lg; b3a1_cg <= b2p_cg;
      b3a1_raw_y <= b2p_raw_y;
      b3a1_ih <= b2p_ih; b3a1_qh <= b2p_qh;
      b3a1_v_i <= b3a0_v_i; b3a1_v_q <= b3a0_v_q;
      b3a1_ok_vc <= b2p_lg && b2p_cg && !f_bwd_first && b3a0_v_lg && b3a0_v_cg &&
                    (b3a0_dy_vc <= f_iir_ty_c) && (dc_vc <= tc_eff_v);
      b3a1_dc_in_r   <= 14'(b2p_ih) - 14'(b3a0_v_i);
      b3a1_dq_hold_r <= 14'(b2p_qh) - 14'(b3a0_v_q);
     end else if (b3a1_v && !b3a1_ph) begin
      b3a1_dc_in_r <= b3a1_dq_hold_r;
     end

     if (b3a1_v) b3_prod_c <= b3a1_dc_in_r * $signed({1'b0, f_iir_av_c});

     if (b3m_v) begin
      if (!b3m_ph) begin
       b3b_last <= b3a1_last; b3b_lg <= b3a1_lg; b3b_cg <= b3a1_cg;
       b3b_raw_y <= b3a1_raw_y;
       b3b_iv_n <= b3a1_ok_vc ? clamp13(15'(b3a1_v_i) + 15'((b3_prod_c + 20'sd8) >>> 4)) : b3a1_ih;
      end else begin
       b3b_qv_n <= b3a1_ok_vc ? clamp13(15'(b3a1_v_q) + 15'((b3_prod_c + 20'sd8) >>> 4)) : b3a1_qh;
      end
     end
    end

    S_PREFILL: begin
     if (prefill_cnt == 4'd5) begin
      lg_sr_t <= {top_yh_rd[2:0], top_yh_rd[0], top_yh_rd[0]};
      lg_sr_m <= {mid_yh_rd[2:0], mid_yh_rd[0], mid_yh_rd[0]};
      lg_sr_b <= {bot_yh_rd[2:0], bot_yh_rd[0], bot_yh_rd[0]};
     end
     if (prefill_cnt >= 4'd1 && prefill_cnt <= 4'd7) begin
      s7_mb_r <= $signed({5'd0, (prefill_cnt == 4'd1) ? f_luma_gain : f_chroma_gain});
      case (prefill_cnt)
       4'd1: s7_ma_r <= PAL_MODE ? 14'sd2611  : (f_setup ? 14'sd2823  : 14'sd2611);
       4'd2: s7_ma_r <= PAL_MODE ? 14'sd2977  : (f_setup ? 14'sd2700  : 14'sd2497);
       4'd3: s7_ma_r <= PAL_MODE ? 14'sd0     : (f_setup ? 14'sd1753  : 14'sd1621);
       4'd4: s7_ma_r <= PAL_MODE ? -14'sd1516 : (f_setup ? -14'sd769  : -14'sd712);
       4'd5: s7_ma_r <= PAL_MODE ? -14'sd1030 : (f_setup ? -14'sd1826 : -14'sd1689);
       4'd6: s7_ma_r <= PAL_MODE ? 14'sd0     : (f_setup ? -14'sd3119 : -14'sd2885);
       default: s7_ma_r <= PAL_MODE ? 14'sd5306 : (f_setup ? 14'sd4802 : 14'sd4442);
      endcase
     end
    end

    S_RUN: begin
     if (run_ph == 4'd2) begin
      logic signed [9:0] wt_c, wm_c, wb_c, m01, smin_v;
      wt_c = lg_sr_t[2] ? wh_top[2] : wh_mid[2];
      wm_c = wh_mid[2];
      wb_c = lg_sr_b[2] ? wh_bot[2] : wh_mid[2];
      if (wt_c > 10'sd0 && wm_c > 10'sd0 && wb_c > 10'sd0) begin
       m01    = (wt_c < wm_c) ? wt_c : wm_c;
       smin_v = (m01  < wb_c) ? m01  : wb_c;
      end else if (wt_c < 10'sd0 && wm_c < 10'sd0 && wb_c < 10'sd0) begin
       m01    = (wt_c > wm_c) ? wt_c : wm_c;
       smin_v = (m01  > wb_c) ? m01  : wb_c;
      end else begin
       smin_v = 10'sd0;
      end
      s2_pix_x     <= run_x;
      s2_pix_lg    <= mid_rd_word[37];
      s2_pix_cg    <= mid_rd_word[36];
      s2_pix_cy    <= $signed(mid_rd_word[35:24]);
      if (PAL_MODE) begin
       // Exact symmetric 3-line PAL-D delay-line demodulator [1, 2, 1]/4 on demodulated I (V) & Q (U)!
       // Eliminates differential-phase Hannover bars with zero half-line vertical chroma shift;
       // on top/bottom field edge lines, mirrors surviving neighbor -> (mid + neighbor)/2 cancels bars too!
       logic signed [11:0] mi, mq, ti, tq, bi, bq;
       logic t_ok, b_ok;
       mi   = $signed(mid_rd_word[23:12]);
       mq   = $signed(mid_rd_word[11:0]);
       t_ok = (f_top_bank != f_mid_bank) && top_rd_word[36];
       b_ok = (f_bot_bank != f_mid_bank) && bot_rd_word[36];
       ti   = t_ok ? $signed(top_rd_word[23:12]) : (b_ok ? $signed(bot_rd_word[23:12]) : mi);
       tq   = t_ok ? $signed(top_rd_word[11:0])  : (b_ok ? $signed(bot_rd_word[11:0])  : mq);
       bi   = b_ok ? $signed(bot_rd_word[23:12]) : (t_ok ? $signed(top_rd_word[23:12]) : mi);
       bq   = b_ok ? $signed(bot_rd_word[11:0])  : (t_ok ? $signed(top_rd_word[11:0])  : mq);
       s2_pix_ci <= mid_rd_word[36] ? 12'((14'(ti) + (14'(mi) <<< 1) + 14'(bi) + 14'sd2) >>> 2) : mi;
       s2_pix_cq <= mid_rd_word[36] ? 12'((14'(tq) + (14'(mq) <<< 1) + 14'(bq) + 14'sd2) >>> 2) : mq;
      end else begin
       s2_pix_ci    <= $signed(mid_rd_word[23:12]);
       s2_pix_cq    <= $signed(mid_rd_word[11:0]);
      end
      s2_pix_wh_c  <= wm_c;
      s2_pix_wh_v3 <= smin_v;
     end
     if (run_ph == 4'd11 && run_x < MAX_WR_X) begin
      lg_nxt_t <= top_yh_rd[run_nx_cl[1:0]];
      lg_nxt_m <= mid_yh_rd[run_nx_cl[1:0]];
      lg_nxt_b <= bot_yh_rd[run_nx_cl[1:0]];
     end
     s1_ph <= run_ph;
     s1_wh <= tap_lg_s0 ? tap_wh_s0 : wh_mid[2];
    end

    default: ;
   endcase

   // Unified 3x5 B5 y_hi + luma_good window shifter
   if ((emit_state == S_PREFILL && prefill_cnt >= 4'd6 && prefill_cnt <= 4'd10) ||
       (emit_state == S_RUN && run_ph == 4'd13 && run_x < MAX_WR_X)) begin
    for (int k = 0; k < 4; k++) begin
     wh_top[k] <= wh_top[k + 1];
     wh_mid[k] <= wh_mid[k + 1];
     wh_bot[k] <= wh_bot[k + 1];
    end
    wh_top[4] <= top_yh_rd;
    wh_mid[4] <= mid_yh_rd;
    wh_bot[4] <= bot_yh_rd;
    if (emit_state == S_RUN) begin
     lg_sr_t <= {lg_nxt_t, lg_sr_t[4:1]};
     lg_sr_m <= {lg_nxt_m, lg_sr_m[4:1]};
     lg_sr_b <= {lg_nxt_b, lg_sr_b[4:1]};
    end
   end

   // S1 -> S2: PURE FF -> DSP -> FF
   s2_ph <= s1_ph;
   if (s1_v) s2_py <= s1_wh * s1_wh;

   // Unconditional hard DSP pipelines (AX/AY -> OUTPUT_REG inside Agilex 5 DSPs!)
   b5_mul_a_d <= b5_mul_a;
   b5_mul_b_d <= b5_mul_b;
   b5_mul_p   <= b5_mul_a_d * b5_mul_b_d;
   cfl_p      <= cfl_m_a    * cfl_m_b;
   begin
    logic signed [15:0] cov_sh_in, cov_sh;
    logic signed [11:0] cov_norm_in;
    cov_sh_in = (cfl_st == 4'd5) ? cfl_covi_s : cfl_covq_s;
    cov_sh    = cov_sh_in >>> cfl_dsh_r;
    if (cov_sh > 16'sd1023)       cov_norm_in = 12'sd1023;
    else if (cov_sh < -16'sd1024) cov_norm_in = -12'sd1024;
    else                          cov_norm_in = cov_sh[11:0];
    cfl_norm_a_r <= cov_norm_in;
   end
   cfl_inv_dd <= cfl_inv_d;
   cfl_norm_p <= cfl_norm_a_r * $signed({1'b0, cfl_inv_dd});
   cfl_gp_a_r <= cfl_a_sel;
   cfl_gp_b_r <= cfl_g6;
   cfl_gp_p   <= cfl_gp_w;
   cfl_bl_a_r <= 13'(cfl_yhi_s);
   cfl_bl_b_r <= 10'(cfl_gp_p >>> 6);
   cfl_bl_p   <= cfl_bl_a_r * cfl_bl_b_r;

   // S2 -> S4: 14-phase serial accumulate for Zero-Mean B5 3x5 y_hi energy
   if (s2_v) begin
    if (s2_ph == 4'd0) begin
     b5_acc_s2 <= {3'd0, s2_py[19:0]};
    end else if (s2_ph != 4'd13) begin
     b5_acc_s2 <= b5_acc_s2 + {3'd0, s2_py[19:0]};
     if (s2_ph == 4'd8) begin
      b5_mul_a <= 15'(s2_pix_wh_v3);
      b5_mul_b <= 15'(s2_pix_wh_v3);
     end else if (s2_ph == 4'd10) begin
      b5_mul_a <= 15'(s2_pix_wh_c);
      b5_mul_b <= 15'(s2_pix_wh_c);
     end else if (s2_ph == 4'd11) begin
      logic signed [12:0] yl_c;
      logic [11:0] yl_pos;
      b5_v3sq_s2 <= b5_mul_p[18:0];
      yl_c     = 13'(s2_pix_cy) - 13'(s2_pix_wh_c);
      yl_pos   = (yl_c > 13'sd0) ? ((yl_c > 13'sd2047) ? 12'd2047 : yl_c[11:0]) : 12'd0;
      b5_mul_a <= {10'd0, f_b5_slope} + 15'd1;
      b5_mul_b <= $signed({3'd0, yl_pos});
     end
    end else begin
     b5_tot_s2  <= b5_acc_s2 + {3'd0, s2_py[19:0]} + {3'd0, b5_mul_p[19:0]};
     s4_x       <= s2_pix_x;
     s4_lg      <= s2_pix_lg; s4_cg <= s2_pix_cg;
     s4_cy      <= s2_pix_cy; s4_ci <= s2_pix_ci; s4_cq <= s2_pix_cq;
     s4_b5_yh_c <= s2_pix_wh_c;
    end
   end

   // CfL Matched-LPF 7-tap writer (1 cycle delayed via s4w_v so dh_mem_lo write port never collides!)
   if (cfl_lp_v) begin
    logic signed [17:0] cfl_sum, c7_term, d8_term;
    c7_term = (18'(cfl_lp_c) <<< 3) - 18'(cfl_lp_c);
    d8_term = (18'(cfl_lp_d) <<< 3) + 18'sd128;
    cfl_sum = 18'(cfl_lp_ab) + c7_term + d8_term;
    cfl_ylp_wa <= cfl_lp_wa;
    cfl_ylp_wd <= clamp9s(14'(cfl_sum >>> 8));
   end
   if (cfl_lp_flush != 2'd0 || (s4w_v && s4w_x >= 10'd3)) begin
    logic fl_en;
    logic signed [11:0] fy0, fy1, fy2, fy3, fy4, fy5, fy6;
    logic signed [12:0] sa, sb;
    fl_en = (cfl_lp_flush != 2'd0);
    fy0 = fl_en ? cfl_ysr[1] : cfl_ysr[0];
    fy1 = fl_en ? cfl_ysr[2] : cfl_ysr[1];
    fy2 = fl_en ? cfl_ysr[3] : cfl_ysr[2];
    fy3 = fl_en ? cfl_ysr[4] : cfl_ysr[3];
    fy4 = fl_en ? cfl_ysr[5] : cfl_ysr[4];
    fy5 = fl_en ? cfl_ysr[6] : cfl_ysr[5];
    fy6 = cfl_ysr[6];
    sa = 13'(fy0) + 13'(fy6);
    sb = 13'(fy1) + 13'(fy5);
    cfl_lp_ab <= 16'(sa) + (16'(sb) <<< 2);
    cfl_lp_c  <= 13'(fy2) + 13'(fy4);
    cfl_lp_d  <= fy3;
    cfl_lp_wa <= fl_en ? cfl_lp_fwa : 5'(s4w_x - 10'd3);
    if (fl_en) begin
     cfl_ysr[0] <= fy0; cfl_ysr[1] <= fy1; cfl_ysr[2] <= fy2; cfl_ysr[3] <= fy3;
     cfl_ysr[4] <= fy4; cfl_ysr[5] <= fy5; cfl_ysr[6] <= fy6;
     cfl_lp_fwa <= cfl_lp_fwa + 5'd1;
    end
   end

   // Stage S4/S5: B5 f^2-Subband Wiener (steps 0..12, then s4p_v -> s4w_v!)
   if (s4_v) begin
    case (s4_step)
     4'd0: begin
      logic [27:0] s2_x17;
      logic [18:0] vloc_15, v3_boost;
      logic [11:0] es_raw, es_cap;
      s2_x17    = ({5'd0, b5_tot_s2} << 4) + {5'd0, b5_tot_s2} + 28'd128;
      vloc_15   = s2_x17[26:8];
      v3_boost  = (f_y_mode == 2'd1)
                  ? ((|b5_v3sq_s2[18:15]) ? 19'h7FFFF : {b5_v3sq_s2[14:0], 4'b0000})
                  : ((|b5_v3sq_s2[18:17]) ? 19'h7FFFF : {b5_v3sq_s2[16:0], 2'b00});
      b5_vloc_r <= (v3_boost > vloc_15) ? v3_boost : vloc_15;
      es_raw    = 12'd256 + b5_mul_p[16:5];
      es_cap    = (f_y_mode == 2'd1) ? 12'd384 : 12'd640;
      b5_es_r   <= f_b5_en ? ((es_raw > es_cap) ? es_cap[9:0] : es_raw[9:0]) : 10'd256;
     end
     4'd1: begin
      b5_mul_a <= $signed({1'b0, f_b5_n2_base});
      b5_mul_b <= $signed({5'd0, b5_es_r});
      if      (b5_vloc_r[18]) b5_vsh_r <= 4'd9;
      else if (b5_vloc_r[17]) b5_vsh_r <= 4'd8;
      else if (b5_vloc_r[16]) b5_vsh_r <= 4'd7;
      else if (b5_vloc_r[15]) b5_vsh_r <= 4'd6;
      else if (b5_vloc_r[14]) b5_vsh_r <= 4'd5;
      else if (b5_vloc_r[13]) b5_vsh_r <= 4'd4;
      else if (b5_vloc_r[12]) b5_vsh_r <= 4'd3;
      else if (b5_vloc_r[11]) b5_vsh_r <= 4'd2;
      else if (b5_vloc_r[10]) b5_vsh_r <= 4'd1;
      else                    b5_vsh_r <= 4'd0;
     end
     4'd2: b5_vnorm9_r <= b5_sh_out[9:1]; // Shared 19-bit shifter!
     4'd4: begin
      logic [18:0] n2_now;
      n2_now        = {3'd0, b5_mul_p[23:8]};
      b5_diff_vn_r  <= (b5_vloc_r > n2_now) ? (b5_vloc_r - n2_now) : 19'd0;
      b5_high_snr_r <= (b5_vloc_r >= {n2_now[15:0], 3'd0});
     end
     4'd5: b5_diff_sh_r <= b5_sh_out[9:0]; // Exact same shared 19-bit shifter!
     4'd6: begin
      b5_mul_a <= $signed({5'd0, b5_diff_sh_r});
      b5_mul_b <= $signed({2'd0, recip_q_d}); // 13-bit exact reciprocal from M20K
     end
     4'd9: begin
      logic [8:0] gq8_now;
      if (b5_vloc_r < 19'd2 || b5_diff_vn_r == 19'd0)            gq8_now = 9'd0;
      else if (b5_high_snr_r || b5_mul_p[22:8] >= 15'd256)       gq8_now = 9'd256;
      else                                                       gq8_now = b5_mul_p[16:8];
      b5_mul_a <= 15'(s4_b5_yh_c);
      b5_mul_b <= $signed({6'd0, gq8_now});
     end
     4'd10: s4_yl_r <= 13'(s4_cy) - 13'(s4_b5_yh_c);
     4'd12: begin
      logic signed [11:0] y_use;
      logic signed [13:0] b5_yh_cl;
      b5_yh_cl = 14'((b5_mul_p + 30'sd128) >>> 8);
      y_use    = (f_y_mode != 2'd0 && s4_lg) ? clamp12(14'(s4_yl_r) + b5_yh_cl) : s4_cy;
      s4_y_out <= y_use;
      if (s4_x == 10'd0) begin
       for (int k = 0; k < 7; k++) cfl_ysr[k] <= y_use;
      end else begin
       for (int k = 0; k < 6; k++) cfl_ysr[k] <= cfl_ysr[k + 1];
       cfl_ysr[6] <= y_use;
      end
     end
     default: ;
    endcase
   end
   if (s4p_v) begin
    dh_mem_wa  <= s4_x[4:0];
    dh_mem_wlo <= {s4_lg, s4_cg, s4_y_out, s4_ci};
    dh_mem_whi <= s4_cq;
    s4w_x      <= s4_x;
   end
   if (s4w_v) begin
    if (s4w_x == LAST_OUT_X) begin
     dh_tail_cx <= LAST_OUT_X - 10'd8;
     cfl_lp_fwa <= LAST_OUT_X[4:0] - 5'd2;
    end
   end

   if (dh_launch_tail) dh_tail_cx <= dh_tail_cx + 10'd1;
   if (dh_launch_now)  dh_cx <= dh_launch_cx;

   dh_tap_lo_r  <= dh_rd_lo_q;
   dh_tap_hi_r  <= dh_rd_hi_q;
   dh_tap_ylp_r <= cfl_ylp_q;

   if (dh_tap_v) begin
    if (dh_tap_ph == 4'd0) begin
     logic signed [11:0] cy0, ci0, cq0;
     cy0 = $signed(dh_tap_lo_r[23:12]);
     ci0 = $signed(dh_tap_lo_r[11:0]);
     cq0 = $signed(dh_tap_hi_r);
     dh_c_lg <= dh_tap_lo_r[25]; dh_c_cg <= dh_tap_lo_r[24];
     dh_c_y  <= cy0; dh_c_i <= ci0; dh_c_q <= cq0;
     dh_l_sum3 <= 14'sd0; dh_l_hi3 <= -12'sd2048; dh_l_lo3 <= 12'sd2047;
     dh_l_bm2  <= 12'sd0; dh_l_pkn <= -12'sd2048; dh_l_pkf <= -12'sd2048;
     dh_r_sum3 <= 14'sd0; dh_r_hi3 <= -12'sd2048; dh_r_lo3 <= 12'sd2047;
     dh_r_bm2  <= 12'sd0; dh_r_pkn <= -12'sd2048; dh_r_pkf <= -12'sd2048;
     cfl_y0_r    <= dh_tap_ylp_r;
     cfl_i0_r    <= $signed(ci0[11:3]);
     cfl_q0_r    <= $signed(cq0[11:3]);
     cfl_yhi_c_r <= clamp12(14'(cy0) - 14'($signed({dh_tap_ylp_r, 3'b000})));
     cfl_imin_r  <= ci0; cfl_imax_r  <= ci0;
     cfl_qmin_r  <= cq0; cfl_qmax_r  <= cq0;
    end else begin
     logic t_lg, t_cg, ok_k;
     logic signed [11:0] t_y, t_i, t_q, yn_k, ik, qk;
     logic signed [8:0] ylp_k;
     t_lg = dh_tap_lo_r[25]; t_cg = dh_tap_lo_r[24];
     t_y  = $signed(dh_tap_lo_r[23:12]); t_i = $signed(dh_tap_lo_r[11:0]);
     t_q  = $signed(dh_tap_hi_r);
     yn_k = t_lg ? t_y : dh_c_y;

     case (dh_tap_ph)
      4'd1: begin if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
      4'd2: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
      4'd3: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkf) dh_r_pkf <= yn_k; end
      4'd4: begin dh_l_sum3 <= dh_l_sum3 + 14'(yn_k); if (yn_k > dh_l_hi3) dh_l_hi3 <= yn_k; if (yn_k < dh_l_lo3) dh_l_lo3 <= yn_k; if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
      4'd5: begin dh_l_bm2 <= yn_k; if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
      4'd6: begin if (yn_k > dh_r_pkn) dh_r_pkn <= yn_k; end
      4'd7: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; end
      4'd8: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; dh_r_bm2 <= yn_k; end
      4'd9: begin if (yn_k > dh_l_pkn) dh_l_pkn <= yn_k; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
      4'd10: begin dh_l_pkf <= (yn_k > dh_l_pkn) ? yn_k : dh_l_pkn; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
      4'd11: begin if (yn_k > dh_l_pkf) dh_l_pkf <= yn_k; dh_r_sum3 <= dh_r_sum3 + 14'(yn_k); if (yn_k > dh_r_hi3) dh_r_hi3 <= yn_k; if (yn_k < dh_r_lo3) dh_r_lo3 <= yn_k; end
      default: begin // dh_tap_ph==12: dh_l_pkf already folds dh_l_pkn (1 comparator level instead of 2 at 240 MHz!)
       dhb_c_lg   <= dh_c_lg; dhb_c_cg <= dh_c_cg;
       dhb_c_y    <= dh_c_y;  dhb_c_i  <= dh_c_i;  dhb_c_q <= dh_c_q;
       dhb_l_sum3 <= dh_l_sum3; dhb_l_hi3 <= dh_l_hi3; dhb_l_lo3 <= dh_l_lo3;
       dhb_l_bm2  <= dh_l_bm2;  dhb_l_pkn <= dh_l_pkn;
       dhb_l_peak <= (yn_k > dh_l_pkf) ? yn_k : dh_l_pkf;
       dhb_r_sum3 <= dh_r_sum3; dhb_r_hi3 <= dh_r_hi3; dhb_r_lo3 <= dh_r_lo3;
       dhb_r_bm2  <= dh_r_bm2;  dhb_r_pkn <= dh_r_pkn;
       dhb_r_peak <= (dh_r_pkn > dh_r_pkf) ? dh_r_pkn : dh_r_pkf;
      end
     endcase

     ok_k  = t_lg && t_cg;
     ik    = ok_k ? t_i : dh_c_i;
     qk    = ok_k ? t_q : dh_c_q;
     ylp_k = ok_k ? dh_tap_ylp_r : cfl_y0_r;
     cfl1_first <= (dh_tap_ph == 4'd1);
     cfl1_last  <= (dh_tap_ph == 4'd12);
     cfl1_dy    <= clamp9s(14'(ylp_k) - 14'(cfl_y0_r));
     cfl1_di    <= clamp9s(14'($signed(ik[11:3])) - 14'(cfl_i0_r));
     cfl1_dq    <= clamp9s(14'($signed(qk[11:3])) - 14'(cfl_q0_r));
     if (ik < cfl_imin_r) cfl_imin_r <= ik;
     if (ik > cfl_imax_r) cfl_imax_r <= ik;
     if (qk < cfl_qmin_r) cfl_qmin_r <= qk;
     if (qk > cfl_qmax_r) cfl_qmax_r <= qk;
    end
   end

   // Unconditional hard AX/AY -> OUT DSP for De-Halo lift (loaded on dhb_step==6 left & 13 right!)
   dhb_lift_prod_r <= {4'd0, dhb_lift_a_r} * {9'd0, dhb_lift_b_r};

   // 13-Tap Rim-Guided De-Halo Stage B (14 shallow 1-op steps: 0..6 left, 7..13 right) -> S5D!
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
     end
     4'd1, 4'd8: begin
      logic signed [12:0] rim, spr, opp, near_d, def_d;
      rim    = 13'(dhb_peak_r)  - 13'(dhb_bg_r);
      spr    = 13'(dhb_hi3_r)   - 13'(dhb_lo3_r);
      opp    = 13'(dhb_bgmax_r) - 13'(dhb_bg_r);
      near_d = 13'(dhb_pkn_r)   - 13'(dhb_c_y);
      def_d  = 13'(dhb_bg_r)    - 13'(dhb_c_y);
      dhb_w_rim     <= clamp16((14'(rim) - 14'sd224) >>> 4);
      dhb_w_flat    <= clamp16((14'sd192 - 14'(spr)) >>> 3);
      dhb_w_opp     <= clamp16((14'sd160 - 14'(opp)) >>> 3);
      dhb_w_near    <= clamp16((14'(near_d) - 14'sd32) >>> 3);
      dhb_rim_pos_r <= (rim > 13'sd0) ? 14'(rim) : 14'sd0;
      dhb_def_r     <= 14'(def_d);
      if (def_d <= 13'sd0) dhb_def_c <= 9'd0;
      else if (def_d >= $signed({4'd0, f_dhb_cap_q4})) dhb_def_c <= f_dhb_cap_q4;
      else dhb_def_c <= def_d[8:0];
      if (dhb_step == 4'd8) dhb_lift_l <= 9'((dhb_lift_prod_r + 13'd8) >> 4);
     end
     4'd2, 4'd9: begin
      dhb_w1          <= m5_out;
      dhb_ratio_lim_r <= ((dhb_rim_pos_r <<< 1) + dhb_rim_pos_r) >>> 3;
     end
     4'd3, 4'd10: begin
      dhb_w2      <= m5_out;
      dhb_w_depth <= clamp16((dhb_ratio_lim_r + 14'sd128 - dhb_def_r) >>> 3);
     end
     4'd4, 4'd11: dhb_w3 <= m5_out;
     4'd5, 4'd12: dhb_w4 <= m5_out;
     4'd6: begin
      dhb_lift_a_r <= dhb_def_c;
      dhb_lift_b_r <= m5_out[3:0];
     end
     default: begin // step 13: launch feed-forward S5D & load right lift DSP!
      s5d_lg       <= dhb_c_lg;
      s5d_cg       <= dhb_c_cg;
      s5d_use_cfl  <= cfl_en_eff && dhb_c_lg && dhb_c_cg;
      s5d_imin     <= cfl_imin_s;
      s5d_imax     <= cfl_imax_s;
      s5d_qmin     <= cfl_qmin_s;
      s5d_qmax     <= cfl_qmax_s;
      s5d_cy       <= dhb_c_y;
      s5d_i        <= dhb_c_i;
      s5d_q        <= dhb_c_q;
      s5d_lift_l   <= dhb_lift_l;
      dhb_lift_a_r <= dhb_def_c;
      dhb_lift_b_r <= m5_out[3:0];
     end
    endcase
   end

   // Feed-forward S5D (10 shallow 1-op cycles: CfL-I+RightLift -> CfL-Q -> cm -> ud4/cs4 -> uc4 -> keep5 -> DSP core -> S6!)
   if (s5d_v) begin
    case (s5d_step)
     4'd0: s5d_pred <= 15'(s5d_i) + 15'((cfl_bl_p + 23'sd128) >>> 8);
     4'd1: begin
      logic [8:0] lift_r, lift_max;
      lift_r   = 9'((dhb_lift_prod_r + 13'd8) >> 4);
      lift_max = (s5d_lift_l > lift_r) ? s5d_lift_l : lift_r;
      s5d_y_dh <= (f_dh_mode != 2'd0 && s5d_lg)
                  ? clamp12(14'(s5d_cy) + 14'({5'd0, lift_max}))
                  : s5d_cy;
      if (s5d_use_cfl) begin
       if (s5d_pred < 15'(s5d_imin))      s5d_i <= s5d_imin;
       else if (s5d_pred > 15'(s5d_imax)) s5d_i <= s5d_imax;
       else                               s5d_i <= s5d_pred[11:0];
      end
     end
     4'd2: s5d_pred <= 15'(s5d_q) + 15'((cfl_bl_p + 23'sd128) >>> 8);
     4'd3: begin
      if (s5d_use_cfl) begin
       if (s5d_pred < 15'(s5d_qmin))      s5d_q <= s5d_qmin;
       else if (s5d_pred > 15'(s5d_qmax)) s5d_q <= s5d_qmax;
       else                               s5d_q <= s5d_pred[11:0];
      end
     end
     4'd4: s5d_cm <= {1'b0, abs13(13'(s5d_i))} + {1'b0, abs13(13'(s5d_q))};
     4'd5: begin
      s5d_ud4 <= clamp16((14'sd224 - 14'(s5d_y_dh)) >>> 3);
      s5d_cs4 <= clamp16((14'sd56 - 14'($signed({1'b0, s5d_cm}))) >>> 1);
     end
     4'd6: s5d_uc4_prod_r <= s5d_uc4_prod_w;
     4'd7: begin
      logic [4:0] uc4, att4;
      if (f_c_mode >= 2'd2 && s5d_lg && s5d_cg && s5d_y_dh < 12'sd224 && s5d_cm < 13'd56) begin
       uc4  = 5'((s5d_uc4_prod_r + 10'd8) >> 4);
       att4 = (f_c_mode == 2'd3) ? ((uc4 >> 1) + (uc4 >> 3)) : (uc4 >> 1);
       s5d_keep5 <= 5'd16 - att4;
      end else begin
       s5d_keep5 <= 5'd16;
      end
     end
     4'd8: begin
      s5d_core_i_r <= s5d_core_i_w;
      s5d_core_q_r <= s5d_core_q_w;
     end
     default: begin
      s6_lg <= s5d_lg;
      s6_cg <= s5d_cg;
      s6_y  <= s5d_y_dh;
      s6_i  <= 12'((s5d_core_i_r + 18'sd8) >>> 4);
      s6_q  <= 12'((s5d_core_q_r + 18'sd8) >>> 4);
     end
    endcase
   end

   // B4c Matched-LPF CfL Chroma-SR (fully pipelined 1-op/cycle @ 240 MHz!)
   cfl2_first <= cfl1_first; cfl2_last <= cfl1_last;
   if (cfl1_v) begin
    logic signed [17:0] pyy_s, pii_s, pqq_s;
    pyy_s = cfl1_dy * cfl1_dy;
    pii_s = cfl1_di * cfl1_di;
    pqq_s = cfl1_dq * cfl1_dq;
    cfl2_pyy <= pyy_s[17:0];
    cfl2_pii <= pii_s[17:0];
    cfl2_pqq <= pqq_s[17:0];
    cfl2_pyi <= cfl1_dy * cfl1_di;
    cfl2_pyq <= cfl1_dy * cfl1_dq;
    cfl_sy   <= (cfl1_first ? 13'sd0 : cfl_sy) + 13'(cfl1_dy);
    cfl_si   <= (cfl1_first ? 13'sd0 : cfl_si) + 13'(cfl1_di);
    cfl_sq   <= (cfl1_first ? 13'sd0 : cfl_sq) + 13'(cfl1_dq);
   end

   if (cfl2_v) begin
    logic [19:0] syy_n, sii_n, sqq_n;
    logic signed [20:0] syi_n, syq_n;
    syy_n = (cfl2_first ? 20'd0  : cfl_syy) + {2'd0, cfl2_pyy};
    sii_n = (cfl2_first ? 20'd0  : cfl_sii) + {2'd0, cfl2_pii};
    sqq_n = (cfl2_first ? 20'd0  : cfl_sqq) + {2'd0, cfl2_pqq};
    syi_n = (cfl2_first ? 21'sd0 : cfl_syi) + 21'(cfl2_pyi);
    syq_n = (cfl2_first ? 21'sd0 : cfl_syq) + 21'(cfl2_pyq);
    cfl_syy <= syy_n; cfl_sii <= sii_n; cfl_sqq <= sqq_n;
    cfl_syi <= syi_n; cfl_syq <= syq_n;
    if (cfl2_last) begin
     cfl_yhi_s  <= cfl_yhi_c_r;
     cfl_imin_s <= cfl_imin_r;  cfl_imax_s <= cfl_imax_r;
     cfl_qmin_s <= cfl_qmin_r;  cfl_qmax_s <= cfl_qmax_r;
     cfl_sy_s   <= cfl_sy; cfl_si_s   <= cfl_si; cfl_sq_s   <= cfl_sq;
     cfl_syi_s  <= syi_n;  cfl_syq_s  <= syq_n;
     cfl_m_a    <= 16'(cfl_sy); cfl_m_b <= 16'(cfl_sy);
    end
   end

   if (cfl_active) begin
    logic signed [24:0] s25_in, diff25_s;
    logic signed [15:0] cov_cur;

    // Precompute 13*s25_in 1 cycle ahead so diff25_s is a SINGLE 25-bit subtractor (no wrap at max 13*syy/syi!)
    case (cfl_st)
     4'd0:    s25_in = $signed({5'd0, cfl_syy});
     4'd1:    s25_in = $signed({5'd0, cfl_sii});
     4'd2:    s25_in = $signed({5'd0, cfl_sqq});
     4'd3:    s25_in = 25'(cfl_syi_s);
     default: s25_in = 25'(cfl_syq_s);
    endcase
    if (cfl_st <= 4'd4) cfl_t13_r <= (s25_in <<< 3) + (s25_in <<< 2) + s25_in;

    diff25_s = cfl_t13_r - 25'($signed(cfl_p[24:0]));
    if ((diff25_s >>> 7) > 25'sd32767)       cov_cur = 16'sd32767;
    else if ((diff25_s >>> 7) < -25'sd32768) cov_cur = -16'sd32768;
    else                                     cov_cur = 16'(diff25_s >>> 7);

    case (cfl_st)
     4'd0: begin
      cfl_m_a <= 16'(cfl_si_s); cfl_m_b <= 16'(cfl_si_s);
     end
     4'd1: begin
      logic [24:0] dv;
      dv = diff25_s[24] ? 25'd0 : diff25_s[24:0];
      cfl_vy_s <= (dv[24:7] > 18'd32767) ? 15'd32767 : dv[21:7];
      cfl_m_a  <= 16'(cfl_sq_s); cfl_m_b <= 16'(cfl_sq_s);
     end
     4'd2: begin
      logic [24:0] dv;
      logic [15:0] den_s;
      dv = diff25_s[24] ? 25'd0 : diff25_s[24:0];
      cfl_vi_s <= (dv[24:7] > 18'd32767) ? 15'd32767 : dv[21:7];
      den_s = {1'b0, cfl_vy_s} + 16'd21;
      if      (den_s[15]) begin cfl_dsh_r <= 3'd7; cfl_dnorm9_r <= den_s[15:7]; end
      else if (den_s[14]) begin cfl_dsh_r <= 3'd6; cfl_dnorm9_r <= den_s[14:6]; end
      else if (den_s[13]) begin cfl_dsh_r <= 3'd5; cfl_dnorm9_r <= den_s[13:5]; end
      else if (den_s[12]) begin cfl_dsh_r <= 3'd4; cfl_dnorm9_r <= den_s[12:4]; end
      else if (den_s[11]) begin cfl_dsh_r <= 3'd3; cfl_dnorm9_r <= den_s[11:3]; end
      else if (den_s[10]) begin cfl_dsh_r <= 3'd2; cfl_dnorm9_r <= den_s[10:2]; end
      else if (den_s[9])  begin cfl_dsh_r <= 3'd1; cfl_dnorm9_r <= den_s[9:1];  end
      else                begin cfl_dsh_r <= 3'd0; cfl_dnorm9_r <= den_s[8:0];  end
      cfl_m_a <= 16'(cfl_sy_s); cfl_m_b <= 16'(cfl_si_s);
     end
     4'd3: begin
      logic [24:0] dv;
      dv = diff25_s[24] ? 25'd0 : diff25_s[24:0];
      cfl_vq_s <= (dv[24:7] > 18'd32767) ? 15'd32767 : dv[21:7];
      cfl_m_a  <= 16'(cfl_sy_s); cfl_m_b <= 16'(cfl_sq_s);
     end
     4'd4: begin
      cfl_covi_s <= cov_cur;
      cfl_m_a <= $signed({1'b0, cfl_vy_s}); cfl_m_b <= $signed({1'b0, cfl_vi_s});
     end
     4'd5: begin
      cfl_covq_s <= cov_cur;
      cfl_m_a <= cfl_covi_s; cfl_m_b <= cfl_covi_s;
     end
     4'd6: begin
      logic [23:0] vv_p;
      vv_p        = cfl_p[29:6];
      cfl_vv_hold <= vv_p;
      cfl_vv_th4  <= {1'b0, vv_p[23:1]} + {2'b0, vv_p[23:2]};
      cfl_vv_th3  <= {1'b0, vv_p[23:1]} + {3'b0, vv_p[23:3]};
      cfl_m_a <= $signed({1'b0, cfl_vy_s}); cfl_m_b <= $signed({1'b0, cfl_vq_s});
     end
     4'd7, 4'd9: begin
      logic is_q;
      logic [23:0] c2, vv2;
      logic [24:0] c2_x15;
      logic [14:0] vc_cur;
      logic [2:0]  conf_k;
      is_q   = (cfl_st == 4'd9);
      c2     = cfl_p[29:6];
      vv2    = {1'b0, cfl_vv_hold[23:1]};
      c2_x15 = {1'b0, c2} + {2'b0, c2[23:1]};
      vc_cur = is_q ? cfl_vq_s : cfl_vi_s;
      if (cfl_vy_s >= 15'd32 && vc_cur >= 15'd8) begin
       if      (c2 >= cfl_vv_th4)      conf_k = 3'd4;
       else if (c2 >= cfl_vv_th3)      conf_k = 3'd3;
       else if (c2 >= vv2)             conf_k = 3'd2;
       else if (c2_x15 >= {1'b0, vv2}) conf_k = 3'd1;
       else                            conf_k = 3'd0;
      end else begin
       conf_k = 3'd0;
      end
      cfl_conf_r <= conf_k;
      if (!is_q) begin
       logic signed [17:0] a_raw;
       a_raw = $signed(cfl_norm_p[25:8]);
       if (a_raw > 18'sd307)       cfl_ai_r <= 10'sd307;
       else if (a_raw < -18'sd307) cfl_ai_r <= -10'sd307;
       else                        cfl_ai_r <= a_raw[9:0];
       cfl_m_a <= cfl_covq_s; cfl_m_b <= cfl_covq_s;
      end
     end
     4'd8: begin
      logic signed [17:0] a_raw;
      logic [23:0] vv_p;
      a_raw = $signed(cfl_norm_p[25:8]);
      if (a_raw > 18'sd307)       cfl_aq_r <= 10'sd307;
      else if (a_raw < -18'sd307) cfl_aq_r <= -10'sd307;
      else                        cfl_aq_r <= a_raw[9:0];
      vv_p        = cfl_p[29:6];
      cfl_vv_hold <= vv_p;
      cfl_vv_th4  <= {1'b0, vv_p[23:1]} + {2'b0, vv_p[23:2]};
      cfl_vv_th3  <= {1'b0, vv_p[23:1]} + {3'b0, vv_p[23:3]};
     end
     default: ;
    endcase
   end

   // Stage S6 -> S7M -> S7 -> S7B datapath
   s7m_step <= s6_step; s7m_lg <= s6_lg; s7m_cg <= s6_cg;
   if (s6_v) begin
    if (OUTPUT_YCBCR10) begin
     case (s6_step)
      3'd0: begin s7_ma_r <= 14'(s6_y); s7_mb_r <= cal_cy;  end
      3'd1: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cir; end
      3'd2: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqr; end
      3'd3: begin s7_ma_r <= 14'(s6_i); s7_mb_r <= cal_cib; end
      default: begin s7_ma_r <= 14'(s6_q); s7_mb_r <= cal_cqb; end
     endcase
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
    end
   end

   s7_ma_d   <= s7_ma_r;
   s7_mb_d   <= s7_mb_r;
   s7m2_step <= s7m_step; s7m2_lg <= s7m_lg; s7m2_cg <= s7m_cg;
   s7_prod_r <= s7_ma_d * s7_mb_d;
   s7_step   <= s7m2_step; s7_lg <= s7m2_lg; s7_cg <= s7m2_cg;

   if (s7_v) begin
    logic signed [26:0] s7p_s;
    s7p_s = $signed(s7_prod_r[26:0]);
    if (OUTPUT_YCBCR10) begin
     case (s7_step)
      3'd0: begin s7b_ch <= 2'd0; s7b_sum <= 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
      3'd1: s7_acc <= s7p_s;
      3'd2: begin s7b_ch <= 2'd1; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
      3'd3: s7_acc <= s7p_s;
      default: begin s7b_ch <= 2'd2; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
     endcase
    end else begin
     case (s7_step)
      3'd0: s7_y_term <= s7p_s;
      3'd1: s7_acc    <= s7_y_term + s7p_s;
      3'd2: begin s7b_ch <= 2'd0; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
      3'd3: s7_acc    <= s7_y_term + s7p_s;
      3'd4: begin s7b_ch <= 2'd1; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
      3'd5: s7_acc    <= s7_y_term + s7p_s;
      default: begin s7b_ch <= 2'd2; s7b_sum <= 28'(s7_acc) + 28'(s7p_s); s7b_lg <= s7_lg; s7b_cg <= s7_cg; end
     endcase
    end
   end
  end
 end

 assign drain_idle = !collecting && !emit_busy && !out_valid && !in_valid;
endmodule
