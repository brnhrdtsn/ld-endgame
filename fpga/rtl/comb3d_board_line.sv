// 240 MHz (1:3 phase-aligned fast_clk) time-folded 3D comb line engine + 1-lane scorer.
// Preserves 100% 0-LSB bit-exact output vs the 80 MHz reference while folding:
//   - 3x comb3d_low_dsp (12 DSPs) + 17x history/band -> 1-stream box4->tri7 engine (0 DSPs)
//   - 21 wide M20Ks + 80 ALMs of MLABs -> 16 compact M20Ks (clean dedicated RAM blocks), 0 MLABs
//   - 2-lane candidate eval + 2-lane comb3d_board_select (9 DSPs) -> 1-lane 240 MHz engine (3 DSPs)
//   - Registered fast_clk control (f_en_r, f_clear_r, f_col_r, t_r) + pipelined 240 MHz stages
module comb3d_board_line #(
 parameter integer WIDTH=910,ACTIVE_START=134,ACTIVE_END=894,
 parameter bit PAL_MODE=1'b0
)(
 input logic fast_clk,
 input logic clk,reset,start,output wire ready,
 input wire [19:0] row_data[0:16],
 input wire [19:0] cached_c2[0:6],
 input wire [16:0] row_valid,row_phase_good,
 input wire [16:0] row_vswitch=17'd0,
 input wire signed [15:0] row_phase[0:16],
 input wire signed [5:0] original_residual,
 input wire original_repaired=1'b0,
 input wire original_shallow=1'b0,
 input wire [3:0] donor_repaired=4'b0000, // {t+2, t-2, t+1, t-1} donor-field dropout flags
 input wire [1:0] vert_repaired=2'b00,    // {y+1, y-1} same-field vertical neighbor dropout flags
 input wire [1:0] doc_mode=2'd1,          // 0=Off, 1=Normal (Temporal+Spatial ELA), 2=Heavy Rot
 input wire scene_pair_good,
 input wire dup_prev=1'b0,
 input wire dup_next=1'b0,
 output wire cache_read,output wire donor_read,output wire [1:0] cache_micro,output wire [9:0] cache_x,
 output wire out_valid,input wire out_ready,
 output wire signed [25:0] out_y,output wire signed [24:0] out_c,
 output wire out_good,output wire [9:0] out_pixel,
 output logic done,output wire fault,
 output wire [84:0] out_decision,output wire [23:0] out_difference_previous,out_difference_next,
 output wire out_scene_region,
 output wire signed [6:0] out_hd_delta,
 output wire out_doc_temp_hit,output wire out_doc_spat_hit,
 output logic [31:0] elapsed_clocks
);
 localparam integer CENTRE[0:6]='{2,1,3,6,9,12,15};

 // ==========================================================================
 // Shared helper functions (100% identical semantics to 80 MHz reference)
 // ==========================================================================
 function automatic logic [23:0] magnitude(input logic signed [23:0] v);
  return v[23] ? 24'(-v) : 24'(v);
 endfunction
 function automatic logic [11:0] limit_motion(input logic [23:0] value);
  return value >= 24'd2048 ? 12'd2048 : value[11:0];
 endfunction
 function automatic logic signed [18:0] sat19(input logic signed [21:0] v);
  if (v > 22'sd262143) return 19'sd262143;
  if (v < -22'sd262144) return -19'sd262144;
  return v[18:0];
 endfunction
 function automatic logic phase_opp_f(
  input logic g_ref, input logic g_cand,
  input logic v_ref, input logic v_cand,
  input logic signed [15:0] p_ref, input logic signed [15:0] p_cand
 );
  logic signed [15:0] delta;
  delta = p_cand - p_ref - 16'sh8000;
  return g_ref && g_cand && (!PAL_MODE || (v_ref == v_cand)) && (delta >= -16'sd1024) && (delta <= 16'sd1024);
 endfunction
 function automatic logic phase_same_f(
  input logic g_ref, input logic g_cand,
  input logic v_ref, input logic v_cand,
  input logic signed [15:0] p_ref, input logic signed [15:0] p_cand
 );
  logic signed [15:0] delta;
  delta = p_cand - p_ref;
  return g_ref && g_cand && (!PAL_MODE || (v_ref == v_cand)) && (delta >= -16'sd1024) && (delta <= 16'sd1024);
 endfunction
 function automatic logic signed [8:0] clamp9_q3(input logic signed [15:0] v);
  if (v > 16'sd255) return 9'sd255;
  if (v < -16'sd255) return -9'sd255;
  return v[8:0];
 endfunction
 function automatic logic signed [12:0] clamp13_b(input logic signed [20:0] v);
  logic signed [14:0] s;
  s = 15'(v >>> 7);
  if (s > 15'sd4095) return 13'sd4095;
  if (s < -15'sd4095) return -13'sd4095;
  return s[12:0];
 endfunction
 function automatic logic [13:0] abs14_s(input logic signed [13:0] v);
  return v[13] ? 14'(-v) : 14'(v);
 endfunction
 function automatic logic signed [10:0] clamp11_c2(input logic signed [19:0] v);
  logic signed [14:0] s;
  s = 15'(v >>> 5);
  if (s > 15'sd1023) return 11'sd1023;
  if (s < -15'sd1023) return -11'sd1023;
  return s[10:0];
 endfunction
 function automatic logic [11:0] abs12_s(input logic signed [11:0] v);
  return v[11] ? 12'(-v) : 12'(v);
 endfunction
 function automatic logic signed [11:0] clamp12_q4(input logic signed [19:0] v);
  logic signed [16:0] s;
  s = 17'((v + 20'sd4) >>> 3);
  if (s > 17'sd2047)       return  12'sd2047;
  else if (s < -17'sd2048) return -12'sd2048;
  else                     return s[11:0];
 endfunction
 function automatic logic [12:0] abs13_s(input logic signed [12:0] v);
  return v[12] ? 13'(-v) : 13'(v);
 endfunction
 function automatic logic signed [9:0] clamp10_q2(input logic signed [19:0] v);
  logic signed [14:0] s;
  s = 15'(v >>> 5);
  if (s > 15'sd511)  return 10'sd511;
  if (s < -15'sd512) return -10'sd512;
  return s[9:0];
 endfunction
 function automatic logic [5:0] abs6_q1_from_4q2(input logic signed [12:0] v);
  logic [12:0] a;
  logic [9:0]  q;
  a = v[12] ? 13'(-v) : 13'(v);
  q = (a + 13'd4) >> 3;
  return (q >= 10'd63) ? 6'd63 : q[5:0];
 endfunction
 function automatic logic [5:0] max5_u6(
  input logic [5:0] a0, input logic [5:0] a1, input logic [5:0] a2,
  input logic [5:0] a3, input logic [5:0] a4
 );
  logic [5:0] m01, m23, m03;
  m01 = (a0 > a1) ? a0 : a1;
  m23 = (a2 > a3) ? a2 : a3;
  m03 = (m01 > m23) ? m01 : m23;
  return (m03 > a4) ? m03 : a4;
 endfunction
 function automatic logic signed [7:0] clip8_c2(input logic signed [10:0] v);
  logic signed [10:0] s;
  s = v >>> 1;
  if (s > 11'sd127)  return 8'sd127;
  if (s < -11'sd128) return -8'sd128;
  return s[7:0];
 endfunction
 function automatic logic [2:0] ramp4_q3(input logic [5:0] val, input logic [6:0] hi);
  logic signed [7:0] d;
  d = $signed({1'b0, hi}) - $signed({2'b0, val});
  if (d <= 8'sd0) return 3'd0;
  if (d >= 8'sd7) return 3'd4;
  return 3'((d + 8'sd1) >>> 1);
 endfunction
 function automatic logic [5:0] ynr_recip8(input logic [4:0] w);
  case (w)
   5'd1:  return 6'd51; 5'd2:  return 6'd43; 5'd3:  return 6'd37; 5'd4:  return 6'd32;
   5'd5:  return 6'd28; 5'd6:  return 6'd26; 5'd7:  return 6'd23; 5'd8:  return 6'd21;
   5'd9:  return 6'd20; 5'd10: return 6'd18; 5'd11: return 6'd17; 5'd12: return 6'd16;
   5'd13: return 6'd15; 5'd14: return 6'd14; 5'd15: return 6'd13; 5'd16: return 6'd13;
   default: return 6'd0;
  endcase
 endfunction
 function automatic logic signed [20:0] blend4_20(
  input logic signed [19:0] base_v, input logic signed [19:0] donor_v, input logic [2:0] w
 );
  logic signed [20:0] diff, qdiff;
  diff  = 21'(donor_v) - 21'(base_v);
  qdiff = (diff + 21'sd2) >>> 2;
  case (w)
   3'd1: return 21'(base_v) + qdiff;
   3'd2: return (21'(base_v) + 21'(donor_v) + 21'sd1) >>> 1;
   3'd3: return 21'(donor_v) - qdiff;
   3'd4: return 21'(donor_v);
   default: return 21'(base_v);
  endcase
 endfunction
 function automatic logic [4:0] u5(input logic signed [12:0] v);
  return v[4:0];
 endfunction
 function automatic logic [10:0] agreement_weight(input logic [11:0] value);
  if (value <= 12'd1024) return 11'd1024;
  if (value >= 12'd3072) return 11'd0;
  return 11'((13'd3072 - 13'(value) + 13'd1) >> 1);
 endfunction
 function automatic logic signed [36:0] score_bias(input logic dup_twin, input logic [1:0] k_hi);
  case ({dup_twin, k_hi})
   3'b0_00: return  37'sd0;
   3'b0_01: return -37'sd1986000;
   3'b0_10: return -37'sd3972000;
   3'b0_11: return -37'sd5958000;
   3'b1_00: return -37'sd32000000;
   3'b1_01: return -37'sd33986000;
   3'b1_10: return -37'sd35972000;
   default: return -37'sd37958000;
  endcase
 endfunction

 // ==========================================================================
 // 80 MHz core-domain control, cache reader, line-constant latches, output reg
 // ==========================================================================
 logic busy, feeding;
 logic [11:0] column;
 logic [1:0]  micro;

 logic out_reg_v;
 logic signed [25:0] out_reg_y;
 logic signed [24:0] out_reg_c;
 logic out_reg_good;
 logic [9:0]  out_reg_pixel;
 logic [84:0] out_reg_dec;
 logic signed [6:0] out_reg_hd;
 logic out_reg_doc_temp, out_reg_doc_spat;

 // Registered 80 MHz -> 240 MHz step command.
 logic f_clear, f_en;
 logic [1:0]  f_micro;

 // Line-constant phase flags latched on start.
 logic po_2_1, po_2_3, po_2_6, po_2_9, po_2_12, po_2_15;
 logic ps_2_6, ps_2_9, ps_2_12, ps_2_15;
 logic po_12_11, po_12_13, po_15_14, po_15_16;
 logic pair_phase_ok_r;
 logic [6:0] ref_phase_s;
 logic [16:0] row_valid_r;
 logic scene_pair_good_r, dup_prev_r, dup_next_r;
 logic [1:0] doc_mode_r;

 wire local_reset = reset || (start && ready);
 wire advance     = !out_reg_v || out_ready;
 assign ready      = !busy && !reset;
 assign cache_read = feeding && advance && (micro == 2'd0) && (column < WIDTH);
 assign donor_read = feeding && advance && (column < WIDTH);
 assign cache_micro = micro;
 assign cache_x    = 10'(column);

 assign out_valid               = out_reg_v;
 assign out_y                   = out_reg_y;
 assign out_c                   = out_reg_c;
 assign out_good                = out_reg_good;
 assign out_pixel               = out_reg_pixel;
 assign out_decision            = out_reg_dec;
 assign out_hd_delta            = out_reg_hd;
 assign out_doc_temp_hit        = out_reg_doc_temp;
 assign out_doc_spat_hit        = out_reg_doc_spat;
 assign out_difference_previous = 24'd0;
 assign out_difference_next     = 24'd0;
 assign out_scene_region        = 1'b0;
 assign fault                   = 1'b0;

 // 240 MHz phase slot registered purely into fast_clk domain (eliminates 80->240 high-fanout bottleneck!).
 wire [1:0] slot;
 fast_slots schedule(.clk(clk), .fast_clk(fast_clk), .slot(slot));

 logic f_clear_r, f_en_r, f_col_in_w_r;
 (* maxfan = 48 *) logic [11:0] f_col_r;
 (* maxfan = 48 *) logic [3:0]  t;
 // fast_clk-domain copies of line-constant flags (latched on f_clear_r -> zero 80->240 path!).
 logic po_2_1_f, po_2_3_f, po_2_6_f, po_2_9_f, po_2_12_f, po_2_15_f;
 logic ps_2_6_f, ps_2_9_f, ps_2_12_f, ps_2_15_f;
 logic po_12_11_f, po_12_13_f, po_15_14_f, po_15_16_f;
 logic pair_phase_ok_f, scene_pair_good_f, dup_prev_f, dup_next_f;
 logic [1:0] doc_mode_f;
 logic [6:0] ref_phase_s_f;
 logic [16:0] row_valid_f;

 always_ff @(posedge fast_clk) begin
  f_clear_r <= f_clear;
  f_en_r    <= f_en && !f_clear;
  t         <= ({2'd0, f_micro} << 1) + {2'd0, f_micro} + {2'd0, slot}; // 0..11
  if (f_clear) begin
   f_col_r           <= 12'd0;
   f_col_in_w_r      <= 1'b1;
   po_2_1_f          <= po_2_1;
   po_2_3_f          <= po_2_3;
   po_2_6_f          <= po_2_6;
   po_2_9_f          <= po_2_9;
   po_2_12_f         <= po_2_12;
   po_2_15_f         <= po_2_15;
   ps_2_6_f          <= ps_2_6;
   ps_2_9_f          <= ps_2_9;
   ps_2_12_f         <= ps_2_12;
   ps_2_15_f         <= ps_2_15;
   po_12_11_f        <= po_12_11;
   po_12_13_f        <= po_12_13;
   po_15_14_f        <= po_15_14;
   po_15_16_f        <= po_15_16;
   pair_phase_ok_f   <= pair_phase_ok_r;
   ref_phase_s_f     <= ref_phase_s;
   row_valid_f       <= row_valid_r;
   scene_pair_good_f <= scene_pair_good_r;
   dup_prev_f        <= dup_prev_r;
   dup_next_f        <= dup_next_r;
   doc_mode_f        <= doc_mode_r;
  end else if (f_en_r && (t == 4'd11)) begin
   f_col_r      <= f_col_r + 12'd1;
   f_col_in_w_r <= (f_col_r < 12'(WIDTH - 1));
  end
 end

 // Registered 240 -> 80 MHz output latch (updated on t == 1, stable for 9+ fast cycles before clk samples).
 logic out_v_f;
 logic signed [25:0] out_y_f;
 logic signed [24:0] out_c_f;
 logic out_good_f;
 logic [9:0]  out_pixel_f;
 logic [84:0] out_dec_f;
 logic signed [6:0] out_hd_f;
 logic out_doc_temp_f, out_doc_spat_f;

 // ==========================================================================
 // 240 MHz Storage: 9 Compact M20Ks in Clean Reset-Free Dedicated RAM Blocks
 // ==========================================================================
 (* ramstyle="M20K, no_rw_check" *) logic [3:0][9:0] lp_s24_mem [0:31]; // 1 M20K (merges lp_s4 + lp_s2 w/ 10b byte-enables)
 (* ramstyle="M20K, no_rw_check" *) logic signed [21:0] lp_b4_mem [0:63]; // 1 M20K
 (* ramstyle="M20K, no_rw_check" *) logic [39:0] bt_prev_mem [0:15]; // 1 M20K (merges box4_prev[20:0] + tri7_prev[18:0])
 logic [39:0] lp_s24_q;
 logic signed [21:0] lp_b4_q;
 logic [39:0] bt_prev_q;

 (* ramstyle="M20K, no_rw_check" *) logic [39:0] yc_mem   [0:255]; // 1 M20K
 (* ramstyle="M20K, no_rw_check" *) logic [21:0] band_mem [0:255]; // 1 M20K
 (* ramstyle="M20K, no_rw_check" *) logic [21:0] low_mem  [0:255]; // 1 M20K
 (* dont_retime *) logic [39:0] yc_q;
 logic [21:0] band_q, low_q;

 (* ramstyle="M20K, no_rw_check" *) logic [75:0] diff_mem [0:7]; // 2 M20Ks
 (* ramstyle="M20K, no_rw_check" *) logic [39:0] aux_mem  [0:255]; // 1 M20K (5-in-1: orig + vlp_ag + mot_sm_hd + p2d_hist + sm_hist)
 logic [75:0] diff_q;
 logic [39:0] aux_q, aux_wd_r;
 logic [7:0]  aux_wa_r, aux_ra_r;
 logic        aux_we_r;
 logic [16:0] mot_hi_lat;
 logic [38:0] p2d_s0_q_r;
 logic [7:0]  p2d_yhf_old_r;
 logic [9:0]  p2d_dot_lo_old_r;
 logic [17:0] sm_hist_hi_r;

 // ==========================================================================
 // Sub-Engine 1 & 2 state / pipeline registers
 // ==========================================================================
 (* ramstyle="logic" *) logic [3:0] tri7_hi_ff [0:8];
 logic [6:0] good_hist [0:8];
 logic [3:0] c2_ghist  [0:6];

 logic signed [18:0] vh_p_r, vh_n_r;
 logic vh_pg_r, vh_ng_r;
 logic s1_v, s2_v, s3_v;
 logic [3:0] s1_id, s2_id, s3_id;
 logic signed [18:0] s1_in;
 logic [19:0] s1_c2, s2_c2;
 logic signed [21:0] s2_box4, s2_bold4;
 logic signed [23:0] s2_tprev;
 logic signed [20:0] s2_band, s3_low_r;
 logic signed [19:0] s2_yv;
 logic s2_bgood, s2_c2_3ok, s2_lgood, s3_lgood;

 logic signed [20:0] low_c0_r, low_c1_r, low_c2_r, low_c5_r, low_c6_r;
 logic low_g0_r, low_g1_r, low_g2_r, low_g5_r, low_g6_r;
 logic signed [19:0] yv_c0_r, yv_c1_r, yv_vhi_r, yv_vlo_r;
 logic yv_g0_r, yv_g1_r, yv_vok_r;
 logic signed [8:0] v_exc_sr [0:3];
 logic signed [20:0] band_c0_r, band_c1_r, band_c2_r;
 logic signed [12:0] bp2_now_r;
 logic bg_c0_r, bg_c1_r, bg_c2_r;

 logic signed [20:0] motion_low [0:2];
 logic motion_low_good, doc_lp_good;
 logic signed [20:0] vlp_0_r, vlp_p_r, vlp_n_r;
 logic vlp_0_good_r, vlp_p_good_r, vlp_n_good_r, vlp_c_active_r;
 logic vlp_c4_0_r, vlp_c4_pn_r, c5_ge4_r, c6_ge4_r;
 logic [4:0] vlp_c4_p_sr, vlp_c4_n_sr;
 logic signed [9:0]  bpd_dp0_r, bpd_dn0_r;
 logic signed [9:0]  bpd_dp_sr [0:3];
 logic signed [9:0]  bpd_dn_sr [0:3];
 logic signed [12:0] bp_p_s_r, bp_n_s_r;
 logic [5:0] bp_p_q1_r, bp_n_q1_r, bpd_p5_r, bpd_n5_r;
 logic [5:0] bpd_p_max_sr [0:3];
 logic [5:0] bpd_n_max_sr [0:3];
 logic signed [10:0] lp0_q2_sr [0:3];
 logic signed [11:0] he_diff_r;
 logic he_now_r, he_act_r, lppn5_ok_r, beat_pre_ok_r;
 logic [3:0] he_lp_sr;
 logic signed [20:0] vlp_p_cur;
 logic vlp_pg_cur;

 // Motion / VLP / Signed-Mean / Agreement regs.
 logic signed [23:0] alu24_diff_r;
 logic signed [19:0] diff_s_r;
 logic signed [21:0] vlp_n_s_r;
 logic signed [13:0] alu14_s_r;
 logic [23:0] d_raw_p_r, d_raw_n_r, d_vlp_p_r, d_vlp_n_r;
 logic [23:0] diff_now_r, diff_history [0:1];
 logic [1:0]  diff_good;
 logic [11:0] average_history [0:3];
 logic [3:0]  average_good;
 logic [12:0] ag_prev_r;

 logic [11:0] motion_history [0:7];
 logic [7:0]  motion_good;
 logic [11:0] motion_now_r, motion_max_acc, motion_max_r;
 logic motion_valid_r;
 logic [5:0]  lp_pn_history [0:3];
 logic [3:0]  lp_pn_good;
 logic [5:0]  lp_pn_now_r, lp_pn_max_acc;
 logic [6:0]  lp_pn_d0, lp_pn_d1;
 logic [19:0] motion_wr_lat;

 logic [2:0]  sm_ptr;
 logic signed [12:0] sm_dp_sum, sm_dn_sum, sm_dpn_sum;
 logic signed [8:0]  sm_dp_cur, sm_dn_cur, sm_dpn_cur;
 logic [9:0]  sm_mp_r, sm_mn_r, sm_msy_r;
 logic [12:0] sm_wr_lat;
 logic [11:0] sm_pn_wr_lat;
 logic [17:0] vlp_pack_r;

 // Phasor #9A v2 + #5B+ c2v + #9B Hanging-Dot regs.
 logic signed [12:0] p2d_b0 [0:3], p2d_bu [0:1], p2d_bd [0:1];
 logic [3:0]  p2d_bg;
 logic [1:0]  p2d_bgud;
 logic signed [10:0] p2d_c0_sr [0:6];
 logic [6:0]  p2d_c0_ok;
 logic [11:0] p2d_c2v_ovu_prev, p2d_c2v_svu_prev, p2d_c2v_ovd_prev, p2d_c2v_svd_prev, p2d_c2v_ud_prev;
 logic [11:0] c2v_ovu_r, c2v_svu_r, c2v_ovd_r, c2v_svd_r, c2v_ud_r;
 logic [12:0] c2v_ovu_p_r, c2v_svu_p_r, c2v_ovd_p_r, c2v_svd_p_r, c2v_ud_p_r;
 logic p2d_c2v_ok_prev, p2d_c2v_ok_cur, p2d_c2v_pair_r;
 logic [7:0]  p2d_c2v_sr;
 logic signed [10:0] c0_q2_r, cu_q2_r, cd_q2_r;
 logic c0_ok_lat; // latched at t==0 while cached_c2[0] is stable!
 logic signed [11:0] y2d_c_r; // computed at t==1 while row_data[2] & cached_c2[0] are stable!
 logic y2d_ok_r;

 // Shared 12x12 signed DSP (DSP #2): Phasor #9A v2 (t=0..3) + select mw*aw (t=4).
 logic signed [11:0] ph_ma_r, ph_mb_r;
 (* multstyle = "dsp" *) logic signed [23:0] ph_mul_r;
 logic signed [15:0] ph_p0_r;
 logic signed [11:0] ph_cross_r, ph_dot_r;

 logic [14:0] ov_u_r, ov_d_r, sv_u_r, sv_d_r, oh_m_r, oh_p_r, sh_m_r, sh_p_r;
 logic [14:0] p2d_ov_lat, p2d_sv_lat, p2d_oh_lat, p2d_sh_lat;
 logic [13:0] p2d_sf_lat;
 logic signed [11:0] p2d_cross_lat, p2d_dot_lat;
 logic [10:0] p2d_sfc_lat;
 logic [7:0]  p2d_yhf_lat;
 logic p2d_ok_lat;

 logic [2:0]  p2d_ptr;
 logic [6:0]  p2d_ok_h;
 logic [17:0] p2d_ov_sum, p2d_sv_sum, p2d_oh_sum, p2d_sh_sum;
 logic [16:0] p2d_sf_sum;
 logic signed [14:0] p2d_cross_sum, p2d_dot_sum;
 logic [13:0] p2d_sfc_sum;
 logic [10:0] p2d_yhf_sum;
 logic p2d_bypass_r;

 // Pipelined serial restoring divider (1 single 24-bit sub/cmp per 240 MHz cycle!).
 logic signed [23:0] sf5p5_r, sf35p5_r, div_rem_s_r, div_rem_hs_r;
 logic [23:0] sf_x16_r, div_rem_r, div_rem_h_r;
 logic [4:0]  div_q_r, div_q_h_r;
 logic        div_sat_r, div_sat_h_r;
 logic [4:0]  p2d_gv_r, p2d_gh_r, p2d_bt_keep_r;

 // Idea #9B hanging-dot MAP regs (2-stage pipelined dcv_s_r -> dcv_ud/u/d for 240 MHz margin!).
 logic signed [11:0] hd_y_sr [0:5];
 logic [5:0]  hd_y_ok;
 logic signed [20:0] dcv_s_r;
 logic        dcv_ok_r;
 logic [11:0] dcv_ud_r, dcv_u_r, dcv_d_r, hd_dcv_now_r, hd_dcv_prev;
 logic [3:0]  hd_g4_cur, hd_g4_d [0:7];
 logic signed [11:0] hd_ydot_cur, hd_yd_d [0:5];
 logic hd_flat_cur;
 logic [3:0]  hd_ok_d;
 logic signed [6:0] hd_delta_cand_r;

 // Sub-Engine 2: Consumer (cur_x = f_col_r - 12).
 wire signed [12:0] cur_x  = $signed({1'b0, f_col_r}) - 13'sd12;
 wire signed [12:0] next_x = $signed({1'b0, f_col_r}) - 13'sd11;

 logic [39:0] yc0_xp1_r, yc0_x_r;
 logic signed [19:0] neg_c0_xp1_r;
 logic [21:0] b0_x_r, b5_x_r, b6_x_r, b0_x_nxt;
 logic [21:0] low0_x_r, low1_x_r, low2_x_r, low3_x_r, low4_x_r, low5_x_r, low6_x_r, low0_x_nxt;
 logic [26:0] orig_x_r, orig_x_nxt, orig_wr_lat;
 logic [3:0]  drep_x_r, drep_x_nxt; // {t+2, t-2, t+1, t-1} donor repaired flags delay-matched to orig_x
 logic [1:0]  vrep_x_nxt;           // {y+1, y-1} vertical neighbor repaired flags delay-matched to next_x
 // 3-Direction Moving-Scene Edge-Directed Spatial DOC (ELA: -45, 0, +45 deg, 0 extra M20Ks, 0 DSPs!)
 logic signed [11:0] sp_up_y [0:2], sp_dn_y [0:2]; // Q4 luma at {next_x+1, next_x, next_x-1}
 logic signed [11:0] sp_up_c [0:1], sp_dn_c [0:1]; // Q4 chroma at {next_x+1, next_x}
 logic [2:0]         sp_up_ok, sp_dn_ok;
 logic [12:0]        ela_d0_r, ela_dp_r, ela_dm_r;
 logic signed [11:0] ela_yv_r, ela_yp_r, ela_ym_r;
 logic signed [11:0] ela_y_both_r, ela_c_both_r, ela_y_up_r, ela_c_up_r, ela_y_dn_r, ela_c_dn_r;
 logic               ela_ok_up_r, ela_ok_dn_r;
 logic signed [19:0] doc_yspat_nxt, doc_cspat_nxt, doc_yspat_r, doc_cspat_r;
 logic               doc_spat_ok_nxt, doc_spat_cok_nxt, doc_spat_ok_r, doc_spat_cok_r;
 logic signed [19:0] doc_ybase_r, doc_cbase_r;
 logic               doc_temp_hit_r, doc_spat_hit_r;
 logic               p1_doc_temp_r, p1_doc_spat_r, p2_doc_temp_r, p2_doc_spat_r;
 logic [56:0] mot_sm_hd_x_r, mot_sm_hd_x_nxt;
 logic [17:0] vlp_xp1_r, vlp_x_r;
 logic [12:0] ag_x_r;
 logic signed [8:0] vexc_x_r;
 logic [7:0]        vexc_abs_r;
 logic        next_in_ap_r, cur_in_ap_r;

 logic signed [19:0] ynr_ym1_next, ynr_yp1_next;
 logic signed [18:0] cnr_cm1_next, cnr_cp1_next;
 logic cnr_m1_ok_next, cnr_p1_ok_next;
 (* dont_retime *) logic signed [19:0] doc_yp_next, doc_yn_next;
 (* dont_retime *) logic signed [18:0] doc_cp_next, doc_cn_next;
 (* dont_retime *) logic doc_p_ok_next, doc_n_ok_next;
 (* dont_retime *) logic signed [19:0] doc_yp, doc_yn, doc_c_t2_r, doc_y_oth_r, doc_c_dn0_r;
 (* dont_retime *) logic signed [18:0] doc_cp, doc_cn;
 (* dont_retime *) logic doc_p_ok, doc_n_ok, doc_cpn_ok_r, doc_achrom_r, doc_c_t2_val_r, doc_oth_ok_r, doc_sh_ok_r, doc_1s_ok_r, doc_dup_ok_r;
 (* dont_retime *) logic [2:0] doc_w2_r, doc_wy_r, doc_wc_r;
 // Co-sited t+-1 adjacent-field backup DOC pre-computed at t==8 & t==10 (zero t==11 timing impact!)
 logic signed [19:0] doc_adj_y_r, doc_adj_c_r;
 logic [20:0]        doc_adj_yd_r, doc_adj_cd_r;
 logic [2:0]         doc_adj_w_r;
 logic               doc_adj_cok_r;
 logic signed [19:0] ynr_ym1, ynr_yp1;
 logic signed [18:0] cnr_cm1, cnr_cp1;
 logic cnr_m1_ok, cnr_p1_ok;

 // DOC 2-stage registers (Stage 0 @ t=0 -> Stage 1 @ t=1 -> EMA update @ t=2) + shared supp0_r / pair_ok_r.
 logic [7:0] doc_ema_p, doc_ema_n;
 logic       doc_ema_upd_r, doc_click_d1_r;
 logic [7:0] doc_dp8_r, doc_dn8_r;
 logic [4:0] doc_1s_d [0:3];
 logic [3:0] doc_clean_cnt;
 logic [2:0] doc_cooldown;
 logic doc_active_r, shallow_click_r, shallow_snow_r, shallow_boost_r;
 logic [2:0] doc_wyeff_r, doc_wceff_r;
 logic signed [19:0] doc_ysp_r, doc_csp_r, doc_ydn_r, doc_cdn_r;
 logic signed [23:0] doc_original_r;
 logic signed [21:0] doc_spatial_r;
 logic signed [21:0] spatial_gated_r;
 logic supp0_r, pair_ok_r;

 // 1-lane candidate evaluation pipeline (k = 0..7 across t = 0..11, c5 finishes k=7 at next t=0).
 logic c1_v, c2_v, c3_v, c4_v, c5_v;
 logic [2:0] c1_k, c2_k, c3_k, c4_k, c5_k;
 logic c1_bounds, c1_phase, c1_diff_we;
 logic c1_xp1_in_w, c1_xp1_in_ap, c1_xdxp1_in_w, c1_xdxp1_in_ap, c1_xdx_in_w, c1_xdx_in_ap, c1_cur_in_w, c1_in_ap_x;
 logic [18:0] c2_dy, c2_dc;
 logic [19:0] c2_hy_sum;
 logic [20:0] c2_hc_sum;
 logic [37:0] c2_hist_wr;
 logic c2_ref_ok, c2_single_ok, c2_diff_we;
 logic signed [20:0] c2_cand_b;
 logic c3_ref_ok, c3_single_ok;
 logic signed [20:0] c3_cand_b;
 logic c4_ref_ok, c4_single_ok;
 logic signed [20:0] c4_cand_b;
 logic signed [36:0] c5_sc_r;
 logic c5_single_ok;
 logic signed [20:0] c5_cand_b;

 // Two shared 25x15 signed DSPs (DSP #0 and DSP #1) with unconditional f_en_r-only input & output regs!
 logic signed [25:0] dsp0_a_r, dsp1_a_r;
 logic signed [15:0] dsp0_b_r, dsp1_b_r;
 (* multstyle = "dsp" *) logic signed [41:0] dsp0_p_r, dsp1_p_r;

 // 1-lane best-candidate tracker.
 logic signed [36:0] best_score_r;
 logic [2:0]  best_index_r;
 logic signed [20:0] best_band_r;
 logic best_single_r;

 // 2-stage select post-winner pipeline (P1 = cur_x - 1, P2 = cur_x - 2).
 logic p1_valid_r, p1_good_r, p1_pair_ok_r, p1_pair_en_r, p1_used1s_r;
 logic [9:0]  p1_pixel_r;
 logic signed [23:0] p1_orig_r;
 logic signed [20:0] p1_cb_r;
 logic signed [21:0] p1_sp_r, p1_fallback_r, p1_temporal_r;
 logic [11:0] p1_motion_r, p1_agree_r;
 logic [10:0] p1_mw_r, p1_aw_r, p1_alpha_r;
 logic signed [15:0] p1_ynr_acc_r;
 logic [5:0]  p1_ynr_eff_r;
 logic        p1_ynr_asym_r;
 logic signed [4:0] p1_ynr_r;
 logic signed [5:0] p1_cnr_r;
 logic signed [6:0] p1_hd_r;

 logic p2_valid_r, p2_good_r, p2_used1s_r;
 logic [9:0]  p2_pixel_r;
 logic signed [23:0] p2_orig_r;
 logic signed [21:0] p2_fallback_r, p2_temporal_r;
 logic [10:0] p2_alpha_r;
 logic signed [4:0] p2_ynr_r;
 logic signed [5:0] p2_cnr_r;
 logic signed [6:0] p2_hd_r;

 // 5-field temporal Y/C NR 3-stage serial engine (Stage A @ t=2,4,6,8 -> B @ t=3,5,7,9 -> C @ t=4,6,8,10).
 logic signed [21:0] cnr_c3d_r;
 logic signed [19:0] ynr_y3d_r;
 logic [4:0]  ynr_wsum_r;
 logic [2:0]  ynr_base_g4_r, asym_gp_r, asym_gn_r;
 logic cnr_base_ok_r, cnr_vflat_r, ynr_vflat_r, ynr_asym_r, asym_vflat_r;
 logic [23:0] dy_lim_c_r, dc_lim_c_r, dy_lim_yop_r;
 logic [11:0] y_cap0_r, y_cap1_r;
 logic signed [15:0] ynr_acc_r;
 logic signed [23:0] cnr_acc_r;
 logic [2:0]  cnr_cnt_r;
 logic [23:0] nr_dy_r, nr_dc_r;
 logic signed [21:0] nr_cdiff_r;
 logic signed [20:0] nr_ydiff_r, nr_ydiff_b_r;
 logic [20:0] nr_abs_yd_r;
 logic nr_cok_r, nr_yok_r;
 logic [1:0]  nr_fld_r;
 logic [2:0]  nr_wf_r;
 logic [5:0]  ynr_eff_r6_r;

 // ==========================================================================
 // Clean Dedicated M20K Blocks (Reset-Free, 1W+1R Simple Dual Port, Zero Bypass)
 // ==========================================================================
 logic signed [18:0] row_s [0:16];
 logic [16:0] row_g;
 always_comb begin
  for (int r = 0; r < 17; r++) begin
   row_s[r] = (f_col_in_w_r && row_valid_f[r]) ? $signed(row_data[r][18:0]) : 19'sd0;
   row_g[r] = f_col_in_w_r && row_valid_f[r] && row_data[r][19];
  end
 end
 wire [26:0] original_wr_data = {
  original_shallow && row_valid_f[2] && f_col_in_w_r,
  original_repaired && row_valid_f[2] && f_col_in_w_r,
  row_g[2],
  24'((24'(row_s[2]) <<< 5) + ((row_valid_f[2] && f_col_in_w_r) ? 24'(original_residual) : 24'sd0))
 };

 logic [7:0] yc_rd_addr, band_rd_addr, low_rd_addr;
 always_comb begin
  yc_rd_addr   = 8'd0;
  band_rd_addr = 8'd0;
  low_rd_addr  = 8'd0;
  case (t)
   4'd0: begin
    yc_rd_addr   = {3'd0, u5(cur_x - 13'sd1)};
    band_rd_addr = {3'd0, u5(cur_x - 13'sd2)};
    low_rd_addr  = {3'd0, u5(cur_x - 13'sd2)};
   end
   4'd1: begin
    yc_rd_addr   = {3'd0, u5(cur_x + 13'sd3)};
    band_rd_addr = {3'd0, u5(cur_x + 13'sd2)};
    low_rd_addr  = {3'd0, u5(cur_x + 13'sd2)};
   end
   4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7: begin
    yc_rd_addr   = {3'(t - 4'd1), u5(cur_x + 13'sd1)};
    band_rd_addr = {3'(t - 4'd1), u5(cur_x)};
    low_rd_addr  = {3'(t - 4'd1), u5(cur_x)};
   end
   4'd8: begin
    yc_rd_addr   = {3'd0, u5(next_x + 13'sd1)};
    band_rd_addr = {3'd0, u5(next_x)};
    low_rd_addr  = {3'd0, u5(next_x)};
   end
   4'd9: begin
    yc_rd_addr   = {3'd0, u5(next_x)};
    band_rd_addr = {3'd5, u5(next_x)};
    low_rd_addr  = {3'd5, u5(next_x)};
   end
   4'd10: begin
    yc_rd_addr   = {3'd1, u5(next_x + 13'sd2)}; // y-1 at next_x+2 (arrives t=11 for ELA shift reg!)
    band_rd_addr = {3'd6, u5(next_x)};
    low_rd_addr  = {3'd6, u5(next_x)};
   end
   default: begin
    yc_rd_addr   = {3'd2, u5(next_x + 13'sd2)}; // y+1 at next_x+2 (arrives next pixel t=0!)
    band_rd_addr = 8'd0;
    low_rd_addr  = {3'd1, u5(next_x)};
   end
  endcase
 end

 logic [56:0] mot_wdata;
 always_comb begin
  logic [4:0] g5_base, gb_eff, g5_now;
  logic signed [6:0] hd_out;
  g5_base   = p2d_bypass_r ? 5'd16 : ((p2d_gv_r > p2d_gh_r) ? p2d_gv_r : p2d_gh_r);
  gb_eff    = (p2d_c2v_sr[7] || p2d_c2v_sr[6]) ? 5'd16 : g5_base;
  g5_now    = (gb_eff < p2d_bt_keep_r) ? gb_eff : p2d_bt_keep_r;
  hd_out    = (g5_now >= 5'd12) ? hd_delta_cand_r : 7'sd0;
  mot_wdata = {sm_pn_wr_lat, hd_out, g5_now, sm_wr_lat, motion_wr_lat};
 end

 wire signed [18:0] lp_s4_w = f_col_r[1] ? $signed(lp_s24_q[38:20]) : $signed(lp_s24_q[18:0]);
 wire signed [18:0] lp_s2_w = f_col_r[1] ? $signed(lp_s24_q[18:0])  : $signed(lp_s24_q[38:20]);
 wire signed [23:0] s2_tprev_eff = (f_col_r >= 12'd1) ? s2_tprev : 24'sd0;
 wire signed [23:0] tri7_new_w   = s2_tprev_eff + 24'(s2_box4) - 24'(s2_bold4);

 // Dedicated M20K inference block (no f_clear_r -> 100% native M20K with zero bypass FFs!).
 always_ff @(posedge fast_clk) begin
  if (f_en_r) begin
   // lp_s24 (10-bit byte-enable half-words) / lp_b4 / bt_prev
   if (s1_v) begin
    if (f_col_r[1]) begin
     lp_s24_mem[{s1_id, f_col_r[0]}][2] <= s1_in[9:0];
     lp_s24_mem[{s1_id, f_col_r[0]}][3] <= {1'b0, s1_in[18:10]};
    end else begin
     lp_s24_mem[{s1_id, f_col_r[0]}][0] <= s1_in[9:0];
     lp_s24_mem[{s1_id, f_col_r[0]}][1] <= {1'b0, s1_in[18:10]};
    end
   end
   if (s2_v) begin
    lp_b4_mem[{s2_id, f_col_r[1:0]}] <= s2_box4;
    bt_prev_mem[s2_id]               <= {tri7_new_w[18:0], s2_box4[20:0]};
   end
   lp_s24_q  <= lp_s24_mem[{t, f_col_r[0]}];
   lp_b4_q   <= lp_b4_mem[{t, f_col_r[1:0]}];
   bt_prev_q <= bt_prev_mem[(t <= 4'd8) ? t : 4'd15];

   // yc_mem / band_mem (with 3-px c2_good folded into bit [21]) / low_mem
   if (s2_v && (s2_id <= 4'd6)) begin
    yc_mem[{s2_id[2:0], f_col_r[4:0]}]          <= {s2_c2[19], s2_c2[18:0], s2_yv};
    band_mem[{s2_id[2:0], 5'(f_col_r - 12'd2)}] <= {s2_bgood && s2_c2_3ok, s2_band};
   end
   if (s3_v && (s3_id <= 4'd6)) begin
    low_mem[{s3_id[2:0], 5'(f_col_r - 12'd3)}]  <= {s3_lgood, s3_low_r};
   end
   yc_q   <= yc_mem[yc_rd_addr];
   band_q <= band_mem[band_rd_addr];
   low_q  <= low_mem[low_rd_addr];

   // diff_mem & 5-in-1 pre-registered aux_mem
   if (c2_v && c2_diff_we) diff_mem[c2_k] <= {c2_hist_wr[37:19], c2_dy, c2_hist_wr[18:0], c2_dc};
   diff_q <= diff_mem[t[2:0]];

   if (aux_we_r) aux_mem[aux_wa_r] <= aux_wd_r;
   aux_q <= aux_mem[aux_ra_r];
  end
 end
 // synthesis translate_off
 always_ff @(posedge fast_clk) begin
  if (f_en_r && !f_clear_r) begin
   if (aux_we_r) assert (aux_wa_r != aux_ra_r) else $fatal(1, "comb3d_board_line: aux_mem RW collision");
   if (s2_v) begin
    assert ($signed(s2_box4[20:0]) == s2_box4) else $fatal(1, "comb3d_board_line: s2_box4 overflow");
    assert ($signed(tri7_new_w[22:0]) == tri7_new_w) else $fatal(1, "comb3d_board_line: tri7_new overflow");
   end
  end
 end
 // synthesis translate_on

 // ==========================================================================
 // Shared combinational muxes & ALUs (240 MHz shallow 1-op units)
 // ==========================================================================
 logic signed [18:0] se1_cur_s;
 logic se1_cur_g;
 logic [19:0] se1_cur_c2;
 always_comb begin
  se1_cur_s  = 19'sd0;
  se1_cur_g  = 1'b0;
  se1_cur_c2 = 20'd0;
  case (t)
   4'd0: begin se1_cur_s = row_s[CENTRE[0]]; se1_cur_g = row_g[CENTRE[0]]; se1_cur_c2 = cached_c2[0]; end
   4'd1: begin se1_cur_s = row_s[CENTRE[1]]; se1_cur_g = row_g[CENTRE[1]]; se1_cur_c2 = cached_c2[1]; end
   4'd2: begin se1_cur_s = row_s[CENTRE[2]]; se1_cur_g = row_g[CENTRE[2]]; se1_cur_c2 = cached_c2[2]; end
   4'd3: begin se1_cur_s = row_s[CENTRE[3]]; se1_cur_g = row_g[CENTRE[3]]; se1_cur_c2 = cached_c2[3]; end
   4'd4: begin se1_cur_s = row_s[CENTRE[4]]; se1_cur_g = row_g[CENTRE[4]]; se1_cur_c2 = cached_c2[4]; end
   4'd5: begin se1_cur_s = row_s[CENTRE[5]]; se1_cur_g = row_g[CENTRE[5]]; se1_cur_c2 = cached_c2[5]; end
   4'd6: begin se1_cur_s = row_s[CENTRE[6]]; se1_cur_g = row_g[CENTRE[6]]; se1_cur_c2 = cached_c2[6]; end
   4'd7: begin se1_cur_s = vh_p_r;           se1_cur_g = vh_pg_r;          se1_cur_c2 = 20'd0;        end
   4'd8: begin se1_cur_s = vh_n_r;           se1_cur_g = vh_ng_r;          se1_cur_c2 = 20'd0;        end
   default: ;
  endcase
 end

 // 2-stage pipelined 24-bit sub -> abs unit (t=0..2 -> t=1..3; zero mux+sub+abs in 1 cycle!).
 logic signed [23:0] alu24_a, alu24_b;
 always_comb begin
  alu24_a = 24'sd0; alu24_b = 24'sd0;
  case (t)
   4'd0: begin alu24_a = 24'(motion_low[0]); alu24_b = 24'(motion_low[1]); end
   4'd1: begin alu24_a = 24'(motion_low[0]); alu24_b = 24'(motion_low[2]); end
   4'd2: begin alu24_a = 24'(vlp_0_r);       alu24_b = 24'(vlp_p_r);       end
   default: ;
  endcase
 end
 wire [23:0] alu24_abs = magnitude(alu24_diff_r);

 // Dedicated 2nd-stage abs+clamp for dcv_ud/u/d (reads ONLY registered dcv_s_r/dcv_ok_r!).
 wire [20:0] dcv_abs_w = dcv_s_r[20] ? (21'd0 - 21'(dcv_s_r)) : 21'(dcv_s_r);
 wire [11:0] dcv_q_w   = dcv_ok_r ? ((dcv_abs_w[20:3] >= 18'd4095) ? 12'd4095 : dcv_abs_w[14:3]) : 12'd0;

 // 2-stage pipelined 14-bit add/sub -> abs unit (Stage 1 @ t -> alu14_s_r, Stage 2 abs @ t+1!).
 logic signed [13:0] alu14_a, alu14_b;
 logic alu14_add;
 always_comb begin
  alu14_a = 14'sd0; alu14_b = 14'sd0; alu14_add = 1'b0;
  case (t)
   4'd0: begin alu14_a = 14'(clamp11_c2(20'($signed(cached_c2[0][18:0])))); alu14_b = 14'(clamp11_c2(20'($signed(cached_c2[1][18:0])))); end
   4'd1: begin alu14_a = 14'(c0_q2_r);   alu14_b = 14'(cu_q2_r);   alu14_add = 1'b1; end
   4'd2: begin alu14_a = 14'(c0_q2_r);   alu14_b = 14'(cd_q2_r);                     end
   4'd3: begin alu14_a = 14'(c0_q2_r);   alu14_b = 14'(cd_q2_r);   alu14_add = 1'b1; end
   4'd4: begin alu14_a = 14'(cu_q2_r);   alu14_b = 14'(cd_q2_r);                     end
   4'd5: begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(p2d_bu[1]);                   end
   4'd6: begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(p2d_bd[1]);                   end
   4'd7: begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(p2d_bu[1]); alu14_add = 1'b1; end
   4'd8: begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(p2d_bd[1]); alu14_add = 1'b1; end
   4'd9: begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(p2d_b0[3]);                   end
   4'd10:begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(bp2_now_r);                   end
   4'd11:begin alu14_a = 14'(p2d_b0[1]); alu14_b = 14'(bp2_now_r); alu14_add = 1'b1; end
   default: ;
  endcase
 end
 wire [13:0] alu14_abs = abs14_s(alu14_s_r);

 // Dedicated registered DSP multiplies (3 physical DSPs total, zero reset, unconditional f_en_r-only input regs!).
 always_ff @(posedge fast_clk) begin
  if (f_en_r) begin
   // DSP #0: candidate ys*700 (t=2..9), spatial_gate (t=10), P1->P2 blend (t=11).
   case (t)
    4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8, 4'd9: begin
     logic [20:0] ys;
     ys = 21'(c2_dy) + 21'(c2_hy_sum);
     dsp0_a_r <= $signed({5'd0, ys});
     dsp0_b_r <= 16'sd700;
    end
    4'd10: begin
     logic signed [21:0] sp_nxt;
     sp_nxt   = next_in_ap_r ? (22'($signed(yc_q[38:20])) <<< 2) : 22'sd0;
     dsp0_a_r <= 26'(sp_nxt);
     dsp0_b_r <= $signed({11'd0, mot_sm_hd_x_nxt[37:33]});
    end
    4'd11: begin
     dsp0_a_r <= 26'(23'(p1_temporal_r) - 23'(p1_fallback_r));
     dsp0_b_r <= p1_valid_r ? $signed({5'd0, p1_alpha_r}) : 16'sd0;
    end
    default: begin
     dsp0_a_r <= 26'sd0;
     dsp0_b_r <= 16'sd0;
    end
   endcase

   // DSP #1: P1 mw_diff*21845 (t=0), P1 ynr_acc*ynr_eff (t=1), candidate cs*147 (t=2..9), C-NR recip (t=10).
   case (t)
    4'd0: begin
     logic [11:0] mwd;
     mwd = (p1_motion_r <= 12'd512) ? 12'd1536 : (p1_motion_r >= 12'd2048) ? 12'd0 : (12'd2048 - p1_motion_r);
     dsp1_a_r <= $signed({14'd0, mwd});
     dsp1_b_r <= 16'sd21845;
    end
    4'd1: begin
     dsp1_a_r <= 26'(p1_ynr_acc_r);
     dsp1_b_r <= $signed({10'd0, p1_ynr_eff_r});
    end
    4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8, 4'd9: begin
     logic [21:0] cs;
     cs = 22'(c2_dc) + 22'(c2_hc_sum);
     dsp1_a_r <= $signed({4'd0, cs});
     dsp1_b_r <= 16'sd147;
    end
    4'd10: begin
     dsp1_a_r <= 26'(cnr_acc_r);
     case (cnr_cnt_r)
      3'd4:       dsp1_b_r <= 16'sd51;
      3'd2:       dsp1_b_r <= 16'sd85;
      3'd3, 3'd1: dsp1_b_r <= 16'sd64;
      default:    dsp1_b_r <= 16'sd0;
     endcase
    end
    default: begin
     dsp1_a_r <= 26'sd0;
     dsp1_b_r <= 16'sd0;
    end
   endcase

   // DSP #2: Phasor #9A v2 (t=0..3) + select mw*aw (t=4) + hanging-dot yd*ge (t=5).
   case (t)
    4'd0: begin ph_ma_r <= 12'(clip8_c2(p2d_c0_sr[5])); ph_mb_r <= 12'(clip8_c2(p2d_c0_sr[0])); end
    4'd1: begin ph_ma_r <= 12'(clip8_c2(p2d_c0_sr[4])); ph_mb_r <= 12'(clip8_c2(p2d_c0_sr[1])); end
    4'd2: begin ph_ma_r <= 12'(clip8_c2(p2d_c0_sr[5])); ph_mb_r <= 12'(clip8_c2(p2d_c0_sr[1])); end
    4'd3: begin ph_ma_r <= 12'(clip8_c2(p2d_c0_sr[4])); ph_mb_r <= 12'(clip8_c2(p2d_c0_sr[0])); end
    4'd4: begin ph_ma_r <= $signed({1'b0, p1_mw_r});    ph_mb_r <= $signed({1'b0, p1_aw_r});    end
    4'd5: begin
     logic osc;
     logic [3:0] ge;
     osc = (hd_yd_d[3] != 12'sd0) && (hd_yd_d[1] != 12'sd0) && (hd_yd_d[5] != 12'sd0) &&
           (hd_yd_d[3][11] != hd_yd_d[1][11]) && (hd_yd_d[3][11] != hd_yd_d[5][11]);
     ge  = (hd_ok_d[3] && osc) ? hd_g4_d[7] : 4'd0;
     ph_ma_r <= hd_yd_d[3];
     ph_mb_r <= $signed({8'd0, ge});
    end
    default: begin ph_ma_r <= 12'sd0; ph_mb_r <= 12'sd0; end
   endcase

   dsp0_p_r <= dsp0_a_r * dsp0_b_r;
   dsp1_p_r <= dsp1_a_r * dsp1_b_r;
   ph_mul_r <= ph_ma_r  * ph_mb_r;
  end
 end

 // ==========================================================================
 // Reset-Free Pure Data-Pipeline Registers (saves ~500 ALMs of f_clear muxes!)
 // ==========================================================================
 always_ff @(posedge fast_clk) begin
  if (f_en_r) begin
   // Sub-Engine 1 data registers
   if (t == 4'd0) begin
    vh_p_r  <= {14'((21'(row_s[11]) + (21'(row_s[12]) <<< 1) + 21'(row_s[13]) + 21'sd64) >>> 7), 5'd0};
    vh_n_r  <= {14'((21'(row_s[14]) + (21'(row_s[15]) <<< 1) + 21'(row_s[16]) + 21'sd64) >>> 7), 5'd0};
    vh_pg_r <= row_g[11] && row_g[12] && row_g[13];
    vh_ng_r <= row_g[14] && row_g[15] && row_g[16];
    c0_ok_lat <= cached_c2[0][19];
   end
   if (t == 4'd1) begin
    logic signed [20:0] y2d_s;
    logic signed [17:0] y2d_q4_s;
    y2d_s    = 21'(row_s[2]) - 21'($signed(cached_c2[0][18:0]));
    y2d_q4_s = 18'((y2d_s + 21'sd4) >>> 3);
    if (y2d_q4_s > 18'sd2047)       y2d_c_r <= 12'sd2047;
    else if (y2d_q4_s < -18'sd2048) y2d_c_r <= -12'sd2048;
    else                            y2d_c_r <= y2d_q4_s[11:0];
    y2d_ok_r <= row_g[2] && cached_c2[0][19];
   end
   if (t <= 4'd8) begin
    s1_id <= t;
    s1_in <= se1_cur_s;
    s1_c2 <= se1_cur_c2;
   end
   s2_id <= s1_id;
   if (s1_v) begin
    logic signed [18:0] s_old4, s_old2;
    logic signed [21:0] b_old4, b_prev;
    logic raw_t2_ap;
    s_old4    = (f_col_r >= 12'd4) ? lp_s4_w : 19'sd0;
    s_old2    = (f_col_r >= 12'd2) ? lp_s2_w : 19'sd0;
    b_old4    = (f_col_r >= 12'd4) ? lp_b4_q : 22'sd0;
    b_prev    = (f_col_r >= 12'd1) ? 22'($signed(bt_prev_q[20:0])) : 22'sd0;
    raw_t2_ap = ($signed({1'b0, f_col_r}) - 13'sd2 >= ACTIVE_START) &&
                ($signed({1'b0, f_col_r}) - 13'sd2 <  ACTIVE_END);
    s2_box4   <= b_prev + 22'(s1_in) - 22'(s_old4);
    s2_bold4  <= b_old4;
    s2_tprev  <= 24'($signed({tri7_hi_ff[s1_id], bt_prev_q[39:21]}));
    if (s1_id >= 4'd5)
     s2_band  <= raw_t2_ap ? (21'(s_old2) <<< 2) : 21'sd0;
    else
     s2_band  <= raw_t2_ap ? ((21'(s_old2) <<< 1) - 21'(s_old4) - 21'(s1_in)) : 21'sd0;
    s2_yv     <= 20'(s1_in) - 20'($signed(s1_c2[18:0]));
    s2_c2     <= s1_c2;
    s2_bgood  <= &good_hist[s1_id][4:0];
    s2_c2_3ok <= (s1_id <= 4'd6) && (&c2_ghist[s1_id[2:0]][3:1]);
    s2_lgood  <= &good_hist[s1_id][6:0];
   end
   s3_id    <= s2_id;
   s3_lgood <= s2_lgood;
   if (s2_v) begin
    s3_low_r         <= 21'((tri7_new_w + 24'sd2) >>> 2);
    tri7_hi_ff[s2_id]<= tri7_new_w[22:19];
    case (s2_id)
     4'd0: begin
      band_c0_r <= s2_band; bp2_now_r <= clamp13_b(s2_band); bg_c0_r <= s2_bgood;
      yv_c0_r   <= s2_yv;   yv_g0_r   <= s2_c2[19] && good_hist[0][0];
     end
     4'd1: begin
      band_c1_r <= s2_band; bg_c1_r <= s2_bgood;
      yv_c1_r   <= s2_yv;   yv_g1_r <= s2_c2[19] && good_hist[1][0];
     end
     4'd2: begin
      band_c2_r <= s2_band; bg_c2_r <= s2_bgood;
      yv_vhi_r  <= (yv_c1_r > s2_yv) ? yv_c1_r : s2_yv;
      yv_vlo_r  <= (yv_c1_r < s2_yv) ? yv_c1_r : s2_yv;
      yv_vok_r  <= yv_g0_r && yv_g1_r && s2_c2[19] && good_hist[2][0];
     end
     default: ;
    endcase
   end
   if (s3_v) begin
    case (s3_id)
     4'd0: begin low_c0_r <= s3_low_r; low_g0_r <= s3_lgood; end
     4'd1: begin low_c1_r <= s3_low_r; low_g1_r <= s3_lgood; end
     4'd2: begin low_c2_r <= s3_low_r; low_g2_r <= s3_lgood; end
     4'd5: begin low_c5_r <= s3_low_r; low_g5_r <= s3_lgood; end
     4'd6: begin low_c6_r <= s3_low_r; low_g6_r <= s3_lgood; end
     4'd7: begin vlp_p_cur <= s3_low_r; vlp_pg_cur <= s3_lgood && po_12_11_f && po_12_13_f; end
     default: ;
    endcase
   end

   // 2-stage pipelined alu24_diff_r and alu14_s_r (unconditional Stage 1!).
   alu24_diff_r <= alu24_a - alu24_b;
   alu14_s_r    <= alu14_add ? (alu14_a + alu14_b) : (alu14_a - alu14_b);

   // Shared 24-bit & 14-bit ALU Stage 2 + motion / c2v / p2d data pipeline registers
   case (t)
    4'd0: begin
     diff_s_r   <= 20'(row_s[12]) - 20'(row_s[15]);
     vlp_n_s_r  <= 22'(vlp_0_r) - 22'(vlp_n_r);
     sh_p_r     <= {1'b0, alu14_abs};
     p2d_oh_lat <= p2d_ok_lat ? (oh_m_r + oh_p_r) : 15'd0;
     begin
      logic signed [15:0] lps;
      logic [15:0] lpa;
      lps = 16'($signed(motion_low[1][20:6])) - 16'($signed(motion_low[2][20:6]));
      lpa = lps[15] ? 16'(-lps) : lps;
      lp_pn_now_r <= (lpa >= 16'd63) ? 6'd63 : lpa[5:0];
     end
     bpd_dp0_r <= clamp10_q2(20'(row_s[2]) - 20'(row_s[12]));
     bpd_dn0_r <= clamp10_q2(20'(row_s[2]) - 20'(row_s[15]));
     begin
      logic [18:0] c5a, c6a;
      c5a = cached_c2[5][18] ? (19'd0 - cached_c2[5][18:0]) : cached_c2[5][18:0];
      c6a = cached_c2[6][18] ? (19'd0 - cached_c2[6][18:0]) : cached_c2[6][18:0];
      c5_ge4_r <= cached_c2[5][19] && (c5a >= 19'd384);
      c6_ge4_r <= cached_c2[6][19] && (c6a >= 19'd384);
     end
     c0_q2_r        <= clamp11_c2(20'($signed(cached_c2[0][18:0])));
     cu_q2_r        <= clamp11_c2(20'($signed(cached_c2[1][18:0])));
     cd_q2_r        <= clamp11_c2(20'($signed(cached_c2[2][18:0])));
     p2d_c2v_ok_cur <= cached_c2[0][19] && po_2_1_f && cached_c2[1][19] && po_2_3_f && cached_c2[2][19] &&
                       ($signed({1'b0, f_col_r}) >= ACTIVE_START) && ($signed({1'b0, f_col_r}) < ACTIVE_END);
    end
    4'd1: begin
     d_raw_p_r  <= alu24_abs;
     c2v_ovu_r  <= alu14_abs[11:0];
     p2d_sh_lat <= p2d_ok_lat ? (sh_m_r + sh_p_r) : 15'd0;
     begin
      logic [19:0] da;
      logic [21:0] va;
      da = diff_s_r[19] ? (20'd0 - 20'(diff_s_r)) : 20'(diff_s_r);
      va = vlp_n_s_r[21] ? (22'd0 - 22'(vlp_n_s_r)) : 22'(vlp_n_s_r);
      diff_now_r <= {2'd0, da, 2'b00};
      d_vlp_n_r  <= {2'd0, va};
     end
     begin
      logic signed [14:0] yds;
      logic [12:0] dle, dlo;
      yds = ((15'(hd_y_sr[3]) <<< 1) - 15'(hd_y_sr[1]) - 15'(hd_y_sr[5]) + 15'sd2) >>> 2;
      if (yds > 15'sd2047)       hd_ydot_cur <= 12'sd2047;
      else if (yds < -15'sd2048) hd_ydot_cur <= -12'sd2048;
      else                       hd_ydot_cur <= yds[11:0];
      dle = abs13_s(13'(hd_y_sr[1]) - 13'(hd_y_sr[5]));
      dlo = abs13_s(13'(hd_y_sr[2]) - 13'(hd_y_sr[4]));
      hd_flat_cur <= hd_y_ok[2] && hd_y_ok[4] && (dle <= 13'd128) && (dlo <= 13'd128);
     end
     bp_p_s_r  <= (13'(bpd_dp_sr[1]) <<< 1) - 13'(bpd_dp_sr[3]) - 13'(bpd_dp0_r);
     bp_n_s_r  <= (13'(bpd_dn_sr[1]) <<< 1) - 13'(bpd_dn_sr[3]) - 13'(bpd_dn0_r);
     he_diff_r <= 12'($signed(motion_low[0][17:7])) - 12'(lp0_q2_sr[3]);
    end
    4'd2: begin
     d_raw_n_r <= alu24_abs;
     c2v_svu_r <= alu14_abs[11:0];
     bp_p_q1_r <= abs6_q1_from_4q2(bp_p_s_r);
     bp_n_q1_r <= abs6_q1_from_4q2(bp_n_s_r);
     he_now_r  <= (abs12_s(he_diff_r) >= 12'd24);
     if (f_col_r != 12'd0) begin
      logic signed [23:0] sf_s;
      sf_s     = $signed({7'b0, p2d_sf_sum});
      sf5p5_r  <= (sf_s <<< 2) + sf_s + (sf_s >>> 1);
      sf_x16_r <= {7'd0, p2d_sf_sum} << 4;
     end
    end
    4'd3: begin
     d_vlp_p_r <= alu24_abs;
     c2v_ovd_r <= alu14_abs[11:0];
     begin
      logic [5:0] bp_p5, bp_n5;
      logic he_ok, lppn_ok, n_ok, p_raw_ok;
      bp_p5   = max5_u6(bp_p_q1_r, bpd_p_max_sr[0], bpd_p_max_sr[1], bpd_p_max_sr[2], bpd_p_max_sr[3]);
      bp_n5   = max5_u6(bp_n_q1_r, bpd_n_max_sr[0], bpd_n_max_sr[1], bpd_n_max_sr[2], bpd_n_max_sr[3]);
      he_ok   = he_now_r || (|he_lp_sr);
      lppn_ok = (lp_pn_now_r <= 6'd28) && (lp_pn_history[0] <= 6'd28) &&
                (lp_pn_history[1] <= 6'd28) && (lp_pn_history[2] <= 6'd28) && (lp_pn_history[3] <= 6'd28);
      p_raw_ok = (d_raw_p_r >= 24'd512) && (d_raw_p_r <= 24'd7680);
      n_ok     = (d_raw_n_r >= 24'd512) && (d_raw_n_r <= 24'd7680) && (d_vlp_n_r <= 24'd3840) &&
                 (({3'd0, d_vlp_n_r} << 3) <= (({3'd0, d_raw_n_r} << 2) + {3'd0, d_raw_n_r})) &&
                 (bp_n5 >= 6'd20) && ({10'd0, bp_n5, 8'd0} >= ((d_vlp_n_r << 1) + d_vlp_n_r));
      bpd_p5_r      <= bp_p5;
      bpd_n5_r      <= bp_n5;
      he_act_r      <= he_ok;
      lppn5_ok_r    <= lppn_ok;
      beat_pre_ok_r <= (f_col_r >= 12'd8) && vlp_0_good_r && vlp_p_good_r && vlp_n_good_r &&
                       vlp_c4_0_r && vlp_c4_pn_r && he_ok && lppn_ok && p_raw_ok && n_ok && (bp_p5 >= 6'd20);
     end
     if (f_col_r != 12'd0) begin
      logic signed [23:0] sf_s;
      sf_s     = $signed({7'b0, p2d_sf_sum});
      sf35p5_r <= (sf_s <<< 5) + (sf_s <<< 1) + sf_s + (sf_s >>> 1);
     end
    end
    4'd4: begin
     c2v_svd_r <= alu14_abs[11:0];
     // Stage 1 of dcv_ud (cached_c2[1] - cached_c2[2]) -> registered for t=5!
     dcv_s_r  <= 21'($signed(cached_c2[1][18:0])) - 21'($signed(cached_c2[2][18:0]));
     dcv_ok_r <= po_2_1_f && cached_c2[1][19] && po_2_3_f && cached_c2[2][19];
     if (f_col_r != 12'd0) begin
      logic fp, fn, beat_ok;
      logic [23:0] dm2_eff, dp2_eff, d_mot_base, d_vlp_max, d_mot_eff;
      logic [7:0]  dm2_q4, dp2_q4;
      logic [9:0]  mm;
      logic [5:0]  sm_mot, sm_sym;
      fp = vlp_0_good_r && vlp_p_good_r && vlp_c_active_r &&
           (d_raw_p_r >= 24'd1024) && (d_raw_p_r <= 24'd5376) && (d_vlp_p_r < d_raw_p_r);
      fn = vlp_0_good_r && vlp_n_good_r && vlp_c_active_r &&
           (d_raw_n_r >= 24'd1024) && (d_raw_n_r <= 24'd5376) && (d_vlp_n_r < d_raw_n_r);
      dm2_eff = fp ? d_vlp_p_r : d_raw_p_r;
      dp2_eff = fn ? d_vlp_n_r : d_raw_n_r;
      dm2_q4  = (dm2_eff >= 24'd8160) ? 8'd255 : 8'((dm2_eff + 24'd16) >> 5);
      dp2_q4  = (dp2_eff >= 24'd8160) ? 8'd255 : 8'((dp2_eff + 24'd16) >> 5);
      // Static diagonal chroma-beat relief ONLY on d_mot_eff (always paired with aw & best_index>=4;
      // vlp_pack_r / 1-sided fallback / V7_C3 / DOC stay bit-for-bit untouched!).
      beat_ok = beat_pre_ok_r && (sm_msy_r <= 10'd16) && (d_vlp_p_r <= 24'd3840) &&
                (({3'd0, d_vlp_p_r} << 3) <= (({3'd0, d_raw_p_r} << 2) + {3'd0, d_raw_p_r})) &&
                ({10'd0, bpd_p5_r, 8'd0} >= ((d_vlp_p_r << 1) + d_vlp_p_r));
      d_mot_base = (dm2_eff > dp2_eff) ? dm2_eff : dp2_eff;
      d_vlp_max  = (d_vlp_p_r > d_vlp_n_r) ? d_vlp_p_r : d_vlp_n_r;
      d_mot_eff  = beat_ok ? (d_vlp_max >> 3) : d_mot_base;
      motion_now_r   <= limit_motion(d_mot_eff);
      motion_max_acc <= limit_motion(d_mot_eff);
      motion_valid_r <= motion_low_good && (&motion_good);
      vlp_pack_r     <= {fn, dp2_q4, fp, dm2_q4};
      mm = (sm_mp_r > sm_mn_r) ? sm_mp_r : sm_mn_r;
      sm_mot = (mm >= 10'd63) ? 6'd63 : mm[5:0];
      sm_sym = (sm_msy_r >= 10'd63) ? 6'd63 : sm_msy_r[5:0];
      sm_wr_lat <= {motion_low_good && (&motion_good), sm_sym, sm_mot};
      sm_pn_wr_lat <= {(sm_mn_r >= 10'd63) ? 6'd63 : sm_mn_r[5:0],
                       (sm_mp_r >= 10'd63) ? 6'd63 : sm_mp_r[5:0]};
      // Precompute signed divider remainders ONLY (no compare on this cycle!).
      div_rem_s_r  <= (24'($signed({2'b0, p2d_ov_sum}) - $signed({2'b0, p2d_sv_sum})) <<< 4) - sf5p5_r;
      div_rem_hs_r <= (24'($signed({2'b0, p2d_oh_sum}) - $signed({2'b0, p2d_sh_sum})) <<< 4) - sf35p5_r;
     end
    end
    4'd5: begin
     logic signed [20:0] v_dhi, v_dlo, v_q;
     logic signed [8:0]  v_exc_now;
     c2v_ud_r <= alu14_abs[11:0];
     dcv_ud_r <= dcv_q_w;
     // Signed 9-bit Q2 vertical outlier excess outside [min(y-1,y+1), max(y-1,y+1)]
     // (1 LSB = 0.25 IRE, clamped to [-255..+255] = +/-63.75 IRE; 0 if inside or unavailable).
     v_dhi = 21'(yv_c0_r) - 21'(yv_vhi_r);
     v_dlo = 21'(yv_c0_r) - 21'(yv_vlo_r);
     if (!yv_vok_r) begin
      v_exc_now = 9'sd0;
     end else if (v_dhi > 21'sd0) begin
      v_q       = v_dhi >>> 5;
      v_exc_now = (v_q > 21'sd255) ? 9'sd255 : v_q[8:0];
     end else if (v_dlo < 21'sd0) begin
      v_q       = v_dlo >>> 5;
      v_exc_now = (v_q < -21'sd255) ? -9'sd255 : v_q[8:0];
     end else begin
      v_exc_now = 9'sd0;
     end
     for (int j = 3; j > 0; j--) v_exc_sr[j] <= v_exc_sr[j-1];
     v_exc_sr[0] <= v_exc_now;
     // Stage 1 of dcv_u (cached_c2[0] + cached_c2[1]) -> registered for t=6!
     dcv_s_r  <= 21'($signed(cached_c2[0][18:0])) + 21'($signed(cached_c2[1][18:0]));
     dcv_ok_r <= cached_c2[0][19] && po_2_1_f && cached_c2[1][19];
     begin
      logic [11:0] mp;
      mp = (motion_history[0] > motion_history[1]) ? motion_history[0] : motion_history[1];
      motion_max_acc <= (mp > motion_max_acc) ? mp : motion_max_acc;
     end
     // Saturation check for BOTH gv and gh dividers (pure 24-bit compares against 0 / sf_x16_r!).
     if (f_col_r != 12'd0) begin
      if (div_rem_s_r <= 24'sd0 || p2d_sf_sum == 17'd0) begin
       div_rem_r <= 24'd0; div_q_r <= 5'd0; div_sat_r <= 1'b1;
      end else if (div_rem_s_r[23:0] >= sf_x16_r) begin
       div_rem_r <= 24'd0; div_q_r <= 5'd16; div_sat_r <= 1'b1;
      end else begin
       div_rem_r <= div_rem_s_r[23:0]; div_q_r <= 5'd0; div_sat_r <= 1'b0;
      end
      if (div_rem_hs_r <= 24'sd0 || p2d_sf_sum == 17'd0) begin
       div_rem_h_r <= 24'd0; div_q_h_r <= 5'd0; div_sat_h_r <= 1'b1;
      end else if (div_rem_hs_r[23:0] >= sf_x16_r) begin
       div_rem_h_r <= 24'd0; div_q_h_r <= 5'd16; div_sat_h_r <= 1'b1;
      end else begin
       div_rem_h_r <= div_rem_hs_r[23:0]; div_q_h_r <= 5'd0; div_sat_h_r <= 1'b0;
      end
     end
    end
    4'd6: begin
     ov_u_r  <= {1'b0, alu14_abs};
     dcv_u_r <= dcv_q_w;
     // Stage 1 of dcv_d (cached_c2[0] + cached_c2[2]) -> registered for t=7!
     dcv_s_r  <= 21'($signed(cached_c2[0][18:0])) + 21'($signed(cached_c2[2][18:0]));
     dcv_ok_r <= cached_c2[0][19] && po_2_3_f && cached_c2[2][19];
     begin
      logic [11:0] mp;
      mp = (motion_history[2] > motion_history[3]) ? motion_history[2] : motion_history[3];
      motion_max_acc <= (mp > motion_max_acc) ? mp : motion_max_acc;
     end
     // Stage 1 of c2v pair sums (all 5 c2v_*_r registered since t=5 -> Stage 2 at t=7!).
     c2v_ovu_p_r <= {1'b0, c2v_ovu_r} + {1'b0, p2d_c2v_ovu_prev};
     c2v_svu_p_r <= {1'b0, c2v_svu_r} + {1'b0, p2d_c2v_svu_prev};
     c2v_ovd_p_r <= {1'b0, c2v_ovd_r} + {1'b0, p2d_c2v_ovd_prev};
     c2v_svd_p_r <= {1'b0, c2v_svd_r} + {1'b0, p2d_c2v_svd_prev};
     c2v_ud_p_r  <= {1'b0, c2v_ud_r}  + {1'b0, p2d_c2v_ud_prev};
     // gv bit 3 + gh bit 3
     if (f_col_r != 12'd0) begin
      if (!div_sat_r && (div_rem_r >= ({7'd0, p2d_sf_sum} << 3))) begin
       div_q_r[3] <= 1'b1; div_rem_r <= div_rem_r - ({7'd0, p2d_sf_sum} << 3);
      end
      if (!div_sat_h_r && (div_rem_h_r >= ({7'd0, p2d_sf_sum} << 3))) begin
       div_q_h_r[3] <= 1'b1; div_rem_h_r <= div_rem_h_r - ({7'd0, p2d_sf_sum} << 3);
      end
     end
    end
    4'd7: begin
     ov_d_r  <= {1'b0, alu14_abs};
     dcv_d_r <= dcv_q_w;
     begin
      logic [11:0] mp;
      mp = (motion_history[4] > motion_history[5]) ? motion_history[4] : motion_history[5];
      motion_max_acc <= (mp > motion_max_acc) ? mp : motion_max_acc;
     end
     // Stage 2 of c2v compares -> p2d_c2v_pair_r (consumed at t=11!).
     begin
      logic [13:0] ov_p, sv_p;
      logic [15:0] sv_x3, ud_x3;
      logic [14:0] svu_x3, svd_x3;
      ov_p   = {1'b0, c2v_ovu_p_r} + {1'b0, c2v_ovd_p_r};
      sv_p   = {1'b0, c2v_svu_p_r} + {1'b0, c2v_svd_p_r};
      sv_x3  = {1'b0, sv_p,        1'b0} + {2'b0, sv_p};
      ud_x3  = {2'b0, c2v_ud_p_r,  1'b0} + {3'b0, c2v_ud_p_r};
      svu_x3 = {1'b0, c2v_svu_p_r, 1'b0} + {2'b0, c2v_svu_p_r};
      svd_x3 = {1'b0, c2v_svd_p_r, 1'b0} + {2'b0, c2v_svd_p_r};
      p2d_c2v_pair_r <= p2d_c2v_ok_cur && p2d_c2v_ok_prev && (
        ((ov_p        >= 14'd48) && (sv_x3  <= {2'b0, ov_p})        && (ud_x3 <= {2'b0, ov_p})) ||
        ((c2v_ovu_p_r >= 13'd48) && (svu_x3 <= {2'b0, c2v_ovu_p_r}) && (c2v_svd_p_r <= c2v_ovd_p_r)) ||
        ((c2v_ovd_p_r >= 13'd48) && (svd_x3 <= {2'b0, c2v_ovd_p_r}) && (c2v_svu_p_r <= c2v_ovu_p_r)));
     end
     // gv bit 2 + gh bit 2
     if (f_col_r != 12'd0) begin
      if (!div_sat_r && (div_rem_r >= ({7'd0, p2d_sf_sum} << 2))) begin
       div_q_r[2] <= 1'b1; div_rem_r <= div_rem_r - ({7'd0, p2d_sf_sum} << 2);
      end
      if (!div_sat_h_r && (div_rem_h_r >= ({7'd0, p2d_sf_sum} << 2))) begin
       div_q_h_r[2] <= 1'b1; div_rem_h_r <= div_rem_h_r - ({7'd0, p2d_sf_sum} << 2);
      end
     end
    end
    4'd8: begin
     sv_u_r <= {1'b0, alu14_abs};
     begin
      logic [11:0] mp, m1;
      mp = (motion_history[6] > motion_history[7]) ? motion_history[6] : motion_history[7];
      m1 = (mp > motion_max_acc) ? mp : motion_max_acc;
      motion_max_r <= m1;
      if (f_col_r != 12'd0) motion_wr_lat <= {lp_pn_d1, motion_valid_r, m1};
     end
     // Stage 1 of dcv max -> hd_dcv_now_r (Stage 2 ramp at t=9!).
     begin
      logic [11:0] m1;
      m1 = (dcv_ud_r > dcv_u_r) ? dcv_ud_r : dcv_u_r;
      hd_dcv_now_r <= (m1 > dcv_d_r) ? m1 : dcv_d_r;
     end
     begin
      logic [5:0] p0;
      p0 = (lp_pn_history[0] > lp_pn_history[1]) ? lp_pn_history[0] : lp_pn_history[1];
      lp_pn_max_acc <= (p0 > lp_pn_now_r) ? p0 : lp_pn_now_r;
     end
     // gv bit 1 + gh bit 1
     if (f_col_r != 12'd0) begin
      if (!div_sat_r && (div_rem_r >= ({7'd0, p2d_sf_sum} << 1))) begin
       div_q_r[1] <= 1'b1; div_rem_r <= div_rem_r - ({7'd0, p2d_sf_sum} << 1);
      end
      if (!div_sat_h_r && (div_rem_h_r >= ({7'd0, p2d_sf_sum} << 1))) begin
       div_q_h_r[1] <= 1'b1; div_rem_h_r <= div_rem_h_r - ({7'd0, p2d_sf_sum} << 1);
      end
     end
    end
    4'd9: begin
     sv_d_r <= {1'b0, alu14_abs};
     // Stage 2 of dcv ramp -> hd_g4_cur!
     begin
      logic [12:0] env;
      logic signed [13:0] rmp;
      env = {1'b0, hd_dcv_now_r} + {1'b0, hd_dcv_prev};
      rmp = ($signed({1'b0, env}) - 14'sd96) >>> 3;
      if (rmp <= 14'sd0)       hd_g4_cur <= 4'd0;
      else if (rmp >= 14'sd14) hd_g4_cur <= 4'd14;
      else                     hd_g4_cur <= rmp[3:0];
     end
     // gv bit 0 -> p2d_gv_r; gh bit 0 + not_v_grat -> p2d_gh_r!
     if (f_col_r != 12'd0) begin
      logic [4:0] gv_fin, gh_fin;
      logic not_v_grat;
      gv_fin = div_q_r;
      if (!div_sat_r && (div_rem_r >= {7'd0, p2d_sf_sum})) gv_fin[0] = 1'b1;
      p2d_gv_r <= gv_fin;
      gh_fin = div_q_h_r;
      if (!div_sat_h_r && (div_rem_h_r >= {7'd0, p2d_sf_sum})) gh_fin[0] = 1'b1;
      not_v_grat = ({2'b0, p2d_sv_sum} << 2) <= (({3'b0, p2d_sf_sum} << 3) + {3'b0, p2d_sf_sum});
      p2d_gh_r  <= not_v_grat ? gh_fin : 5'd0;
     end
    end
    4'd10: begin
     oh_m_r <= {1'b0, alu14_abs};
     sh_m_r <= {1'b0, abs14_s(14'(p2d_b0[1]) + 14'(p2d_b0[3]))};
     if (f_col_r != 12'd0) begin
      // Phasor #9A v2 bt_keep evaluation.
      begin
       logic [14:0] cross_abs;
       logic signed [17:0] cross_ext, dot_ext;
       logic ph_ok;
       cross_abs = p2d_cross_sum[14] ? 15'(-p2d_cross_sum) : 15'(p2d_cross_sum);
       cross_ext = $signed({3'd0, cross_abs});
       dot_ext   = 18'(p2d_dot_sum);
       ph_ok     = !p2d_bypass_r && (p2d_yhf_sum >= 11'd392) && (p2d_sfc_sum >= 14'd14) && (cross_abs >= 15'd12);
       if (!ph_ok)                                               p2d_bt_keep_r <= 5'd16;
       else if ((cross_ext <<< 1) > ((dot_ext <<< 1) + dot_ext)) p2d_bt_keep_r <= 5'd0;
       else if ((cross_ext <<< 2) > ((dot_ext <<< 2) + dot_ext)) p2d_bt_keep_r <= 5'd4;
       else if (cross_ext > dot_ext)                             p2d_bt_keep_r <= 5'd8;
       else if ((cross_ext <<< 2) > ((dot_ext <<< 1) + dot_ext)) p2d_bt_keep_r <= 5'd12;
       else                                                      p2d_bt_keep_r <= 5'd16;
      end
     end
    end
    4'd11: begin
     logic ok_p, c2_bt_ok;
     logic [11:0] c2_sf_abs;
     logic [13:0] yhf_abs;
     ok_p = p2d_bg[1] && p2d_bg[3] && bg_c0_r && p2d_bgud[1] &&
            ($signed({1'b0, f_col_r}) - 13'sd4 >= ACTIVE_START) &&
            ($signed({1'b0, f_col_r}) - 13'sd4 <  ACTIVE_END);
     c2_bt_ok  = ok_p && p2d_c0_ok[0] && p2d_c0_ok[1] && p2d_c0_ok[3] && p2d_c0_ok[4] && p2d_c0_ok[5];
     c2_sf_abs = abs12_s(12'(p2d_c0_sr[3]));
     yhf_abs   = abs14_s(14'(hd_ydot_cur));
     p2d_ok_lat  <= ok_p;
     oh_p_r      <= {1'b0, alu14_abs};
     if (ok_p) begin
      p2d_ov_lat    <= (po_2_1_f && po_2_3_f) ? (ov_u_r + ov_d_r) : (po_2_1_f ? (ov_u_r << 1) : (ov_d_r << 1));
      p2d_sv_lat    <= (po_2_1_f && po_2_3_f) ? (sv_u_r + sv_d_r) : (po_2_1_f ? (sv_u_r << 1) : (sv_d_r << 1));
      p2d_sf_lat    <= abs14_s(14'(p2d_b0[1]));
      p2d_cross_lat <= c2_bt_ok ? ph_cross_r : 12'sd0;
      p2d_dot_lat   <= c2_bt_ok ? ph_dot_r   : 12'sd0;
      p2d_sfc_lat   <= c2_bt_ok ? c2_sf_abs[10:0] : 11'd0;
      p2d_yhf_lat   <= (hd_y_ok[1] && hd_y_ok[3] && hd_y_ok[5]) ? ((yhf_abs >= 14'd255) ? 8'd255 : yhf_abs[7:0]) : 8'd0;
     end else begin
      p2d_ov_lat <= 15'd0; p2d_sv_lat <= 15'd0;
      p2d_sf_lat <= 14'd0; p2d_cross_lat <= 12'sd0; p2d_dot_lat <= 12'sd0; p2d_sfc_lat <= 11'd0; p2d_yhf_lat <= 8'd0;
     end
    end
    default: ;
   endcase

   // Shared DSP #2 output capture (ph_ma_r/ph_mb_r driven unconditionally in DSP block above).
   case (t)
    4'd2: ph_p0_r    <= ph_mul_r[15:0];
    4'd3: ph_cross_r <= 12'((17'(ph_p0_r) - 17'($signed(ph_mul_r[15:0]))) >>> 4);
    4'd4: ph_p0_r    <= ph_mul_r[15:0];
    4'd5: ph_dot_r   <= 12'((17'(ph_p0_r) + 17'($signed(ph_mul_r[15:0]))) >>> 4);
    4'd6: begin
     logic [21:0] ap;
     ap = ph_mul_r[21:0] + 22'd512;
     p1_alpha_r <= p1_pair_en_r ? 11'(ap >> 10) : 11'd0;
    end
    4'd7: begin
     logic signed [11:0] q2s;
     q2s = 12'(($signed(ph_mul_r[16:0]) + 17'sd32) >>> 6);
     if (q2s > 12'sd63)       hd_delta_cand_r <= 7'sd63;
     else if (q2s < -12'sd64) hd_delta_cand_r <= -7'sd64;
     else                     hd_delta_cand_r <= q2s[6:0];
    end
    default: ;
   endcase

   // Pre-registered 5-in-1 aux_mem address/data pipeline + aux_q capture & direct-load consumer regs!
   case (t)
    4'd0: begin
     orig_wr_lat <= original_wr_data;
     aux_ra_r    <= {5'd18, p2d_ptr};
     p2d_s0_q_r  <= aux_q[38:0];
     // Capture y+1 (s=2) at next_x+1 (issued at prev pixel t=11 -> arrived now!)
     sp_dn_y[2]  <= sp_dn_y[1]; sp_dn_y[1] <= sp_dn_y[0]; sp_dn_y[0] <= clamp12_q4($signed(yc_q[19:0]));
     sp_dn_c[1]  <= sp_dn_c[0]; sp_dn_c[0] <= clamp12_q4(20'($signed(yc_q[38:20])));
    end
    4'd1: begin
     aux_wa_r     <= {5'd17, p2d_ptr};
     aux_wd_r     <= {1'b0, p2d_dot_lat[11:10], p2d_sfc_lat, p2d_cross_lat, p2d_sf_lat};
     aux_ra_r     <= {5'd19, p2d_ptr};
     sm_hist_hi_r <= aux_q[26:9];
    end
    4'd2: begin
     aux_wa_r      <= {5'd18, p2d_ptr};
     aux_wd_r      <= {2'd0, p2d_yhf_lat, p2d_oh_lat, p2d_ov_lat};
     aux_ra_r      <= 8'hFF;
     p2d_yhf_old_r <= aux_q[37:30];
     // Spatial ELA Stage 1 @ t=2 (12-bit Q4 gradients & averages for next_x, zero critical path!)
     ela_d0_r <= abs13_s(13'(sp_up_y[1]) - 13'(sp_dn_y[1]));
     ela_dp_r <= abs13_s(13'(sp_up_y[0]) - 13'(sp_dn_y[2]));
     ela_dm_r <= abs13_s(13'(sp_up_y[2]) - 13'(sp_dn_y[0]));
     ela_yv_r <= 12'((13'(sp_up_y[1]) + 13'(sp_dn_y[1]) + 13'sd1) >>> 1);
     ela_yp_r <= 12'((13'(sp_up_y[0]) + 13'(sp_dn_y[2]) + 13'sd1) >>> 1);
     ela_ym_r <= 12'((13'(sp_up_y[2]) + 13'(sp_dn_y[0]) + 13'sd1) >>> 1);
    end
    4'd3: begin
     aux_wa_r         <= {5'd19, p2d_ptr};
     aux_wd_r         <= {p2d_dot_lat[9:0], p2d_sh_lat, p2d_sv_lat};
     aux_ra_r         <= 8'hFF;
     p2d_dot_lo_old_r <= aux_q[39:30];
     // Spatial ELA Stage 2 @ t=3: min-gradient direction with +2.0 IRE (+32 Q4) vertical bias
     begin
      logic        p_wins, diag_ok, use_diag;
      logic [12:0] best_dd;
      logic signed [11:0] best_dy;
      p_wins   = (ela_dp_r <= ela_dm_r);
      best_dd  = p_wins ? ela_dp_r : ela_dm_r;
      best_dy  = p_wins ? ela_yp_r : ela_ym_r;
      diag_ok  = p_wins ? (sp_up_ok[0] && sp_dn_ok[2]) : (sp_up_ok[2] && sp_dn_ok[0]);
      use_diag = diag_ok && ((best_dd + 13'd32) < ela_d0_r);
      ela_y_both_r <= use_diag ? best_dy : ela_yv_r;
      ela_c_both_r <= -12'((13'(sp_up_c[1]) + 13'(sp_dn_c[1]) + 13'sd1) >>> 1);
      ela_y_up_r   <= sp_up_y[1];
      ela_c_up_r   <= -sp_up_c[1];
      ela_y_dn_r   <= sp_dn_y[1];
      ela_c_dn_r   <= -sp_dn_c[1];
      ela_ok_up_r  <= sp_up_ok[1];
      ela_ok_dn_r  <= sp_dn_ok[1];
     end
    end
    4'd4: begin
     aux_wa_r <= {5'd16, sm_ptr};
     aux_wd_r <= {13'd0, sm_dpn_cur, sm_dn_cur, sm_dp_cur};
     aux_ra_r <= 8'hFF;
    end
    4'd5: begin
     aux_wa_r <= {3'd1, 5'(f_col_r - 12'd4)};
     aux_wd_r <= {v_exc_sr[3], ag_prev_r, vlp_pack_r};
     aux_ra_r <= {3'd2, u5(next_x)};
    end
    4'd6: begin
     aux_wa_r <= {3'd3, 5'(f_col_r - 12'd9)};
     aux_wd_r <= {23'd0, mot_hi_lat};
     aux_ra_r <= {3'd3, u5(next_x)};
    end
    4'd7: begin
     aux_ra_r              <= {3'd0, u5(next_x)};
     mot_sm_hd_x_nxt[39:0] <= aux_q;
    end
    4'd8: begin
     logic signed [19:0] cm1_al, cp1_al;
     logic signed [20:0] yd_s, cd_s;
     aux_ra_r               <= {3'd1, u5(next_x + 13'sd1)};
     mot_sm_hd_x_nxt[56:40] <= aux_q[16:0];
     // N3 Stage 1 @ t==8: co-sited t+-1 (y-1 & y+1) average & agreement (ym1/yp1 registered since t==6!)
     cm1_al = po_2_6_f ? -20'(cnr_cm1_next) : 20'(cnr_cm1_next);
     cp1_al = po_2_9_f ? -20'(cnr_cp1_next) : 20'(cnr_cp1_next);
     yd_s   = 21'(ynr_ym1_next) - 21'(ynr_yp1_next);
     cd_s   = 21'(cm1_al) - 21'(cp1_al);
     doc_adj_y_r  <= 20'((21'(ynr_ym1_next) + 21'(ynr_yp1_next) + 21'sd1) >>> 1);
     doc_adj_c_r  <= 20'((21'(cm1_al) + 21'(cp1_al) + 21'sd1) >>> 1);
     doc_adj_yd_r <= yd_s[20] ? 21'(-yd_s) : 21'(yd_s);
     doc_adj_cd_r <= cd_s[20] ? 21'(-cd_s) : 21'(cd_s);
    end
    4'd9: begin
     aux_ra_r     <= {3'd1, u5(next_x)};
     orig_x_nxt   <= aux_q[26:0];
     drep_x_nxt   <= aux_q[30:27];
     vrep_x_nxt   <= aux_q[32:31];
     yc0_xp1_r    <= yc_q;
     neg_c0_xp1_r <= -20'($signed(yc_q[38:20]));
     b0_x_nxt     <= band_q;
     low0_x_nxt   <= low_q;
     next_in_ap_r <= (next_x >= ACTIVE_START) && (next_x < ACTIVE_END);
    end
    4'd10: begin
     logic [3:0] drep_wr;
     logic [1:0] vrep_wr;
     logic up_cln, dn_cln, up_cok, dn_cok;
     // Write orig_wr_lat + delay-matched donor & vertical repaired flags into aux_mem slot 0!
     drep_wr   = f_col_in_w_r ? {donor_repaired[3] && row_valid_f[15], donor_repaired[2] && row_valid_f[12],
                                 donor_repaired[1] && row_valid_f[9],  donor_repaired[0] && row_valid_f[6]} : 4'b0000;
     vrep_wr   = f_col_in_w_r ? {vert_repaired[1] && row_valid_f[3], vert_repaired[0] && row_valid_f[1]} : 2'b00;
     aux_wa_r  <= {3'd0, f_col_r[4:0]};
     aux_wd_r  <= {7'd0, vrep_wr, drep_wr, orig_wr_lat};
     aux_ra_r  <= {5'd17, p2d_ptr};
     vlp_xp1_r <= aux_q[17:0];
     yc0_x_r   <= yc_q;
     b5_x_r    <= band_q;
     low5_x_r  <= low_q;
     // Spatial ELA Stage 3 @ t==10: multi-line rot clean-neighbor gating using vrep_x_nxt
     up_cln = ela_ok_up_r && row_valid_f[1] && !vrep_x_nxt[0];
     dn_cln = ela_ok_dn_r && row_valid_f[3] && !vrep_x_nxt[1];
     up_cok = up_cln && po_2_1_f;
     dn_cok = dn_cln && po_2_3_f;
     if (up_cln && dn_cln) begin
      doc_yspat_nxt    <= 20'(ela_y_both_r) <<< 3;
      doc_cspat_nxt    <= 20'((up_cok && dn_cok) ? ela_c_both_r : (up_cok ? ela_c_up_r : ela_c_dn_r)) <<< 3;
      doc_spat_ok_nxt  <= 1'b1;
      doc_spat_cok_nxt <= up_cok || dn_cok;
     end else if (up_cln) begin
      doc_yspat_nxt    <= 20'(ela_y_up_r) <<< 3;
      doc_cspat_nxt    <= 20'(ela_c_up_r) <<< 3;
      doc_spat_ok_nxt  <= 1'b1;
      doc_spat_cok_nxt <= up_cok;
     end else if (dn_cln) begin
      doc_yspat_nxt    <= 20'(ela_y_dn_r) <<< 3;
      doc_cspat_nxt    <= 20'(ela_c_dn_r) <<< 3;
      doc_spat_ok_nxt  <= 1'b1;
      doc_spat_cok_nxt <= dn_cok;
     end else begin
      doc_yspat_nxt    <= 20'sd0;
      doc_cspat_nxt    <= 20'sd0;
      doc_spat_ok_nxt  <= 1'b0;
      doc_spat_cok_nxt <= 1'b0;
     end
     // N3 Stage 2 @ t==10: gate co-sited t+-1 backup weight on clean donors & tight agreement
     if (!cnr_m1_ok_next || !cnr_p1_ok_next || drep_x_nxt[0] || drep_x_nxt[1]) doc_adj_w_r <= 3'd0;
     else if (doc_adj_yd_r <= ((doc_mode_f == 2'd2) ? 21'd768  : 21'd512))  doc_adj_w_r <= 3'd4;
     else if (doc_adj_yd_r <= ((doc_mode_f == 2'd2) ? 21'd1024 : 21'd768))  doc_adj_w_r <= 3'd3;
     else if (doc_adj_yd_r <= ((doc_mode_f == 2'd2) ? 21'd1408 : 21'd1024)) doc_adj_w_r <= 3'd2;
     else                                                                    doc_adj_w_r <= 3'd0;
     doc_adj_cok_r <= (po_2_6_f || ps_2_6_f) && (po_2_9_f || ps_2_9_f) && (doc_adj_cd_r <= 21'd1024);
    end
    4'd11: begin
     aux_wa_r      <= {3'd2, 5'(f_col_r - 12'd8)};
     aux_wd_r      <= mot_wdata[39:0];
     mot_hi_lat    <= mot_wdata[56:40];
     aux_ra_r      <= {5'd16, sm_ptr};
     // Capture y-1 (s=1) at next_x+2 (issued at t=10 -> arrived now for next pixel's ELA!)
     sp_up_y[2]  <= sp_up_y[1]; sp_up_y[1] <= sp_up_y[0]; sp_up_y[0] <= clamp12_q4($signed(yc_q[19:0]));
     sp_up_c[1]  <= sp_up_c[0]; sp_up_c[0] <= clamp12_q4(20'($signed(yc_q[38:20])));
     doc_yspat_r    <= doc_yspat_nxt;
     doc_cspat_r    <= doc_cspat_nxt;
     doc_spat_ok_r  <= doc_spat_ok_nxt;
     doc_spat_cok_r <= doc_spat_cok_nxt;
     vlp_x_r       <= aux_q[17:0];
     ag_x_r        <= aux_q[30:18];
     vexc_x_r      <= $signed(aux_q[39:31]);
     vexc_abs_r    <= aux_q[39] ? 8'(-$signed(aux_q[39:31])) : aux_q[38:31];
     b0_x_r        <= b0_x_nxt;
     b6_x_r        <= band_q;
     low0_x_r      <= low0_x_nxt;
     low6_x_r      <= low_q;
     orig_x_r      <= orig_x_nxt;
     drep_x_r      <= drep_x_nxt;
     mot_sm_hd_x_r <= mot_sm_hd_x_nxt;
     cur_in_ap_r   <= next_in_ap_r;
     cnr_cm1       <= cnr_cm1_next; cnr_cp1   <= cnr_cp1_next;
     cnr_m1_ok     <= cnr_m1_ok_next && !drep_x_nxt[0];
     cnr_p1_ok     <= cnr_p1_ok_next && !drep_x_nxt[1];
     ynr_ym1       <= ynr_ym1_next; ynr_yp1   <= ynr_yp1_next;
     doc_yp        <= doc_yp_next;  doc_yn    <= doc_yn_next;
     doc_cp        <= doc_cp_next;  doc_cn    <= doc_cn_next;
     doc_p_ok      <= doc_p_ok_next && !drep_x_nxt[2];
     doc_n_ok      <= doc_n_ok_next && !drep_x_nxt[3];
     begin
      logic        doc_p_eff, doc_n_eff, dup_p_ok, dup_n_ok, use_1s_p, use_1s_n, cpn_ok;
      logic [6:0]  doc_ag;
      logic [2:0]  w2, w1, wy, wc;
      logic signed [19:0] y_avg_n, c_t2_n, c_sp_n, y_sp_n, y_dn_n, c_dn_n;
      doc_p_eff = doc_p_ok_next && !drep_x_nxt[2];
      doc_n_eff = doc_n_ok_next && !drep_x_nxt[3];
      dup_p_ok  = dup_prev_f && doc_p_eff;
      dup_n_ok  = dup_next_f && doc_n_eff;
      y_avg_n = 20'((21'(doc_yp_next) + 21'(doc_yn_next) + 21'sd1) >>> 1);
      c_t2_n  = 20'(-((20'(doc_cp_next) + 20'(doc_cn_next) + 20'sd1) >>> 1));
      cpn_ok  = (doc_cp_next >= doc_cn_next)
                ? ((20'(doc_cp_next) - 20'(doc_cn_next)) <= 20'sd1024)
                : ((20'(doc_cn_next) - 20'(doc_cp_next)) <= 20'sd1024);
      doc_ag  = mot_sm_hd_x_nxt[19:13];
      if (!doc_p_eff || !doc_n_eff || !doc_ag[6])                         w2 = 3'd0;
      else if (doc_ag[5:0] <= ((doc_mode_f == 2'd2) ? 6'd16 : 6'd12))     w2 = 3'd4;
      else if (doc_ag[5:0] <= ((doc_mode_f == 2'd2) ? 6'd24 : 6'd20))     w2 = 3'd3;
      else if (doc_ag[5:0] <= ((doc_mode_f == 2'd2) ? 6'd34 : 6'd28))     w2 = 3'd2;
      else if (doc_ag[5:0] <= ((doc_mode_f == 2'd2) ? 6'd44 : 6'd36))     w2 = 3'd1;
      else                                                                w2 = 3'd0;
      use_1s_p = doc_1s_d[3][4] && doc_p_eff;
      use_1s_n = doc_1s_d[3][3] && doc_n_eff;
      w1       = doc_1s_d[3][2:0];
      c_sp_n   = next_in_ap_r ? 20'($signed(yc0_x_r[38:20])) : 20'sd0;
      y_sp_n   = 20'($signed(orig_x_nxt[23:5])) - c_sp_n;
      wy = 3'd0; wc = 3'd0;
      y_dn_n = y_sp_n; c_dn_n = c_sp_n;
      if (dup_p_ok || dup_n_ok) begin
       // N2: exact field-wide 2:3 film duplicate twin -> zero-motion full rescue even on moving scenes!
       wy = 3'd4;
       if (dup_p_ok) begin
        wc = po_2_12_f ? 3'd4 : 3'd0; y_dn_n = doc_yp_next; c_dn_n = 20'(-20'(doc_cp_next));
       end else begin
        wc = po_2_15_f ? 3'd4 : 3'd0; y_dn_n = doc_yn_next; c_dn_n = 20'(-20'(doc_cn_next));
       end
      end else if (w2 >= 3'd2) begin
       wy = w2; wc = (po_2_12_f && po_2_15_f) ? w2 : 3'd0;
       y_dn_n = y_avg_n; c_dn_n = c_t2_n;
      end else if (doc_clean_cnt >= 4'd8 && (use_1s_p || use_1s_n) && (w1 != 3'd0)) begin
       wy = w1;
       if (use_1s_p) begin
        wc = po_2_12_f ? w1 : 3'd0; y_dn_n = doc_yp_next; c_dn_n = 20'(-20'(doc_cp_next));
       end else begin
        wc = po_2_15_f ? w1 : 3'd0; y_dn_n = doc_yn_next; c_dn_n = 20'(-20'(doc_cn_next));
       end
      end else if (orig_x_nxt[25] && (doc_adj_w_r != 3'd0)) begin
       // N3: co-sited (t-1 + t+1)/2 adjacent-field backup for deep dropouts (24p middle fields & double-dropouts!)
       wy = doc_adj_w_r; wc = doc_adj_cok_r ? doc_adj_w_r : 3'd0;
       y_dn_n = doc_adj_y_r; c_dn_n = doc_adj_c_r;
      end else if (w2 != 3'd0) begin
       wy = w2; wc = (po_2_12_f && po_2_15_f) ? w2 : 3'd0;
       y_dn_n = y_avg_n; c_dn_n = c_t2_n;
      end
      doc_c_t2_r     <= c_t2_n;
      doc_cpn_ok_r   <= cpn_ok;
      doc_c_t2_val_r <= doc_p_eff && doc_n_eff && po_2_12_f && po_2_15_f && cpn_ok;
      doc_achrom_r   <= (doc_cp_next >= -19'sd768) && (doc_cp_next <= 19'sd768) &&
                        (doc_cn_next >= -19'sd768) && (doc_cn_next <= 19'sd768);
      doc_w2_r       <= w2;
      doc_dup_ok_r   <= dup_p_ok || dup_n_ok;
      doc_1s_ok_r    <= (doc_clean_cnt >= 4'd8) && (use_1s_p || use_1s_n) && (w1 >= 3'd3);
      doc_wy_r       <= wy;
      doc_wc_r       <= wc;
      doc_ysp_r      <= y_sp_n;
      doc_csp_r      <= c_sp_n;
      doc_ydn_r      <= y_dn_n;
      doc_c_dn0_r    <= c_dn_n;
      doc_y_oth_r    <= (dup_p_ok || (!dup_n_ok && use_1s_p)) ? doc_yn_next : doc_yp_next;
      doc_oth_ok_r   <= (dup_p_ok || (!dup_n_ok && use_1s_p)) ? doc_n_eff : doc_p_eff;
      doc_sh_ok_r    <= next_in_ap_r && orig_x_nxt[26] && !orig_x_nxt[25] && orig_x_nxt[24] &&
                        ((y_sp_n < 20'sd10880) || (y_dn_n < 20'sd10880));
     end
    end
    default: aux_ra_r <= 8'hFF;
   endcase
   if (t == 4'd0) low1_x_r <= low_q;

   // --- DOC Stage 0 @ t == 0 (lightweight decision + supp0_r / pair_ok_r; NO blend4_20!) ---
   if (t == 4'd0) begin
    logic in_ap, doc_on, heavy_rot, sh_boost, sh_click, sh_c_click, rep_c_click, sh_snow, sh_spat_clk, use_spat_deep, d_act;
    logic signed [21:0] sp_pay;
    logic signed [20:0] y_err_s, y_oth_s, c_err_s, c_t2_err_s;
    logic [20:0] y_err_abs, y_oth_abs, c_err_abs, c_t2_err_abs;
    logic [7:0]  y_err_half_q2;
    logic v_same_sign, v_corrob_clk, v_corrob_snw;
    logic supp0, supp5, supp6;

    in_ap     = cur_in_ap_r;
    doc_on    = (doc_mode_f != 2'd0);
    heavy_rot = (doc_mode_f == 2'd2);
    sp_pay    = 22'(doc_csp_r) <<< 2;

    y_err_s       = 21'(doc_ysp_r) - 21'(doc_ydn_r);
    y_err_abs     = y_err_s[20] ? 21'(-y_err_s) : 21'(y_err_s);
    y_oth_s       = 21'(doc_ysp_r) - 21'(doc_y_oth_r);
    y_oth_abs     = y_oth_s[20] ? 21'(-y_oth_s) : 21'(y_oth_s);
    // Vertical corroboration: same-field y-1/y+1 excess must match BOTH sign and >= 50% of
    // |y - donor| (Q7>>6 = half-magnitude in Q2), so 4..10 IRE FM noise on a fast-moving object
    // (where |y - donor| = 30+ IRE) can never punch 1-px black/white specks!
    y_err_half_q2 = (|y_err_abs[20:14] || y_err_abs[13:6] >= 8'd250) ? 8'd250 : y_err_abs[13:6];
    v_same_sign   = (vexc_x_r != 9'sd0) && (vexc_x_r[8] == y_err_s[20]);
    v_corrob_clk  = v_same_sign && (vexc_abs_r > 8'd16) && (vexc_abs_r >= y_err_half_q2);
    v_corrob_snw  = v_same_sign && (vexc_abs_r > 8'd6)  && (vexc_abs_r >= y_err_half_q2);
    sh_boost      = doc_on && doc_sh_ok_r && (doc_w2_r >= 3'd3);
    sh_click      = doc_on && doc_sh_ok_r && v_corrob_clk && (y_err_abs > 21'd512) &&
                    ((doc_w2_r >= 3'd2) || doc_dup_ok_r || (doc_1s_ok_r && (!doc_oth_ok_r || y_oth_abs > 21'd512)));
    c_err_s       = 21'(doc_csp_r) - 21'(doc_c_dn0_r);
    c_err_abs     = c_err_s[20] ? 21'(-c_err_s) : 21'(c_err_s);
    c_t2_err_s    = 21'(doc_csp_r) - 21'(doc_c_t2_r);
    c_t2_err_abs  = c_t2_err_s[20] ? 21'(-c_t2_err_s) : 21'(c_t2_err_s);
    // Shallow-fade chroma click: RF power dipped (< 19/32), both t+-2 donors are phase-opposite
    // and agree in luma (w2 >= 3) and chroma (|doc_cp - doc_cn| <= 8 IRE), yet spatial chroma
    // jumped by > 12 IRE (1536 Q7). Replaces corrupt chroma cleanly while preserving luma.
    sh_c_click    = doc_on && in_ap && orig_x_r[26] && !orig_x_r[25] && orig_x_r[24] &&
                    (doc_w2_r >= 3'd3) && po_2_12_f && po_2_15_f &&
                    doc_cpn_ok_r && (c_err_abs > 21'd1536);
    // Moving-dropout chroma click:
    rep_c_click   = doc_on && in_ap && orig_x_r[24] && doc_c_t2_val_r && (
                    (orig_x_r[25] && (doc_wc_r < 3'd4) && (c_t2_err_abs > 21'd1536)) ||
                    (orig_x_r[26] && !orig_x_r[25] && (doc_w2_r < 3'd3) && doc_achrom_r && (c_t2_err_abs > 21'd2048)));
    sh_snow       = sh_boost && v_corrob_snw && (y_err_abs > 21'd192) && !sh_click;
    // Moving-scene 3-direction Spatial ELA fallback:
    //  - Normal & Heavy Rot: deep dropout where temporal DOC was motion-vetoed (wy==0) or partial (wy<4)
    //  - Heavy Rot only: strong vertically-corroborated shallow spark (>6 IRE outside [y-1, y+1]) when wy==0
    use_spat_deep = doc_on && in_ap && orig_x_r[24] && orig_x_r[25] && doc_spat_ok_r && (doc_wy_r < 3'd4);
    sh_spat_clk   = heavy_rot && doc_sh_ok_r && !sh_click && !sh_snow && doc_spat_ok_r && (doc_wy_r == 3'd0) && (vexc_abs_r > 8'd24);
    d_act         = doc_on && in_ap && orig_x_r[24] &&
                    ((orig_x_r[25] && ((doc_wy_r != 3'd0) || doc_spat_ok_r)) ||
                     sh_click || sh_snow || sh_c_click || rep_c_click || sh_spat_clk);

    doc_active_r    <= d_act;
    shallow_click_r <= sh_click || sh_c_click || rep_c_click || sh_spat_clk;
    shallow_snow_r  <= sh_snow;
    shallow_boost_r <= sh_boost;
    if (use_spat_deep) begin
     // Blend clean Spatial ELA (as base) with any partial temporal weight wy -> 0% corrupted RF leakage!
     doc_ybase_r    <= doc_yspat_r;
     doc_wyeff_r    <= doc_wy_r;
     doc_cbase_r    <= doc_spat_cok_r ? doc_cspat_r : doc_csp_r;
     doc_wceff_r    <= rep_c_click ? 3'd4 : doc_wc_r;
     doc_cdn_r      <= rep_c_click ? doc_c_t2_r : doc_c_dn0_r;
     doc_temp_hit_r <= (doc_wy_r >= 3'd2);
     doc_spat_hit_r <= (doc_wy_r < 3'd2);
    end else if (sh_spat_clk) begin
     doc_ybase_r    <= doc_yspat_r;
     doc_wyeff_r    <= 3'd0;
     doc_cbase_r    <= doc_spat_cok_r ? doc_cspat_r : doc_csp_r;
     doc_wceff_r    <= rep_c_click ? 3'd4 : 3'd0;
     doc_cdn_r      <= rep_c_click ? doc_c_t2_r : doc_c_dn0_r;
     doc_temp_hit_r <= 1'b0;
     doc_spat_hit_r <= 1'b1;
    end else begin
     doc_ybase_r    <= doc_ysp_r;
     doc_cbase_r    <= doc_csp_r;
     doc_wyeff_r    <= ((sh_c_click || rep_c_click) && !sh_click && !sh_snow && !(orig_x_r[25] && (doc_wy_r != 3'd0))) ? 3'd0 : (sh_snow ? 3'd2 : doc_wy_r);
     doc_wceff_r    <= rep_c_click ? 3'd4 : (sh_snow ? ((po_2_12_f && po_2_15_f) ? 3'd2 : 3'd0) : doc_wc_r);
     doc_cdn_r      <= rep_c_click ? doc_c_t2_r : doc_c_dn0_r;
     doc_temp_hit_r <= d_act;
     doc_spat_hit_r <= 1'b0;
    end

    supp0 = (cur_x >= 13'sd1 && cur_x < WIDTH - 1) && b0_x_r[21] && low0_x_r[21];
    supp5 = (cur_x >= 13'sd1 && cur_x < WIDTH - 1) && b5_x_r[21] && low5_x_r[21];
    supp6 = (cur_x >= 13'sd1 && cur_x < WIDTH - 1) && b6_x_r[21] && low6_x_r[21];
    supp0_r   <= supp0;
    pair_ok_r <= !d_act && in_ap && scene_pair_good_f && supp0 && supp5 && supp6 &&
                 mot_sm_hd_x_r[12] && ag_x_r[12] && pair_phase_ok_f &&
                 !drep_x_r[2] && !drep_x_r[3];

    // Capture spatial_gated_r (from DSP #0 loaded at t=10 of prev pixel) for cur_x!
    begin
     logic [4:0] g5;
     g5 = mot_sm_hd_x_r[37:33];
     spatial_gated_r <= (g5 >= 5'd16) ? sp_pay : ((g5 == 5'd0) ? 22'sd0 : 22'(($signed(dsp0_p_r[27:0]) + 28'sd8) >>> 4));
    end

    // Precompute cnr_c3d_r at t == 0 (using registered cur_in_ap_r -> ynr_y3d_r is a single 20-bit sub at t == 1!).
    begin
     logic signed [20:0] centre_raw_q9, prev_b_v, next_b_v;
     centre_raw_q9 = cur_in_ap_r ? 21'($signed(orig_x_r[23:3])) : 21'sd0;
     prev_b_v      = cur_in_ap_r ? $signed(b5_x_r[20:0]) : 21'sd0;
     next_b_v      = cur_in_ap_r ? $signed(b6_x_r[20:0]) : 21'sd0;
     cnr_c3d_r    <= 22'((24'(centre_raw_q9)*24'sd2 - 24'(prev_b_v) - 24'(next_b_v) + 24'sd2) >>> 2);
    end

    // Snapshot previous pixel's finalized NR regs into P1 (C-NR recip from DSP #1 loaded at t=10!).
    p1_ynr_acc_r  <= ynr_acc_r;
    p1_ynr_eff_r  <= ynr_eff_r6_r;
    p1_ynr_asym_r <= ynr_asym_r;
    begin
     logic signed [15:0] sq9, sg9, dq3;
     sq9 = 16'(($signed(dsp1_p_r[23:0]) + 24'sd128) >>> 8);
     case (ynr_base_g4_r)
      3'd1:    sg9 = (sq9 + 16'sd2) >>> 2;
      3'd2:    sg9 = (sq9 + 16'sd1) >>> 1;
      3'd3:    sg9 = 16'(((18'(sq9) <<< 1) + 18'(sq9) + 18'sd2) >>> 2);
      3'd4:    sg9 = sq9;
      default: sg9 = 16'sd0;
     endcase
     dq3 = (sg9 + 16'sd32) >>> 6;
     if (dq3 > 16'sd31)       p1_cnr_r <= 6'sd31;
     else if (dq3 < -16'sd31) p1_cnr_r <= -6'sd31;
     else                     p1_cnr_r <= dq3[5:0];
    end
    p1_aw_r       <= agreement_weight(p1_agree_r);
   end

   // --- DOC Stage 1 + Y/C NR Base Setup @ t == 1 (precomputes all sh4 thresholds once!) ---
   if (t == 4'd1) begin
    logic signed [20:0] y_bl_q7, c_bl_q7;
    logic signed [21:0] orig_q7, sh_diff;
    logic signed [18:0] orig_sat_q7;
    logic [4:0] sh4_base, sh4_m0;
    logic [6:0] m_hi_q3;
    logic [2:0] wm4, ws4, g4_m0;
    logic asym_en;

    y_bl_q7 = blend4_20(doc_ybase_r, doc_ydn_r, doc_wyeff_r);
    c_bl_q7 = blend4_20(doc_cbase_r, doc_cdn_r, doc_wceff_r);
    orig_q7 = 22'(y_bl_q7) + 22'(c_bl_q7);
    if (orig_q7 > 22'sd262143)       orig_sat_q7 = 19'sd262143;
    else if (orig_q7 < -22'sd262144) orig_sat_q7 = -19'sd262144;
    else                             orig_sat_q7 = orig_q7[18:0];
    doc_original_r <= {orig_sat_q7, 5'd0};
    doc_spatial_r  <= 22'(c_bl_q7) <<< 2;

    sh_diff = (22'sd32768 - 22'($signed(low0_x_r[20:0]))) >>> 10;
    if (sh_diff <= 22'sd0)       sh4_base = 5'd0;
    else if (sh_diff >= 22'sd16) sh4_base = 5'd16;
    else                         sh4_base = sh_diff[4:0];
    sh4_m0 = (shallow_boost_r && !shallow_click_r && sh4_base < 5'd8) ? 5'd8 : sh4_base;

    dy_lim_c_r   <= 24'd1792 + ({19'd0, sh4_m0} << 6) + ({19'd0, sh4_m0} << 4);
    dc_lim_c_r   <= 24'd6144 + ({19'd0, sh4_m0} << 7) + ({19'd0, sh4_m0} << 6);
    dy_lim_yop_r <= 24'd768  + ({19'd0, sh4_m0} << 4) + ({19'd0, sh4_m0} << 3);
    y_cap0_r     <= 12'd544  + ({7'd0, sh4_m0} << 5)  - ({7'd0, sh4_m0} << 1);
    y_cap1_r     <= 12'd416  + ({7'd0, sh4_m0} << 4)  + ({7'd0, sh4_m0} << 3);

    m_hi_q3 = 7'd15 + {3'd0, sh4_base[4:1]};
    wm4     = ramp4_q3(mot_sm_hd_x_r[25:20], m_hi_q3);
    ws4     = ramp4_q3(mot_sm_hd_x_r[31:26], m_hi_q3);
    if (cur_in_ap_r && !doc_active_r && pair_ok_r && orig_x_r[24] && low0_x_r[21]) begin
     if (shallow_boost_r && !shallow_click_r) g4_m0 = 3'd4;
     else if (mot_sm_hd_x_r[32])              g4_m0 = 3'((6'(wm4) * 6'(ws4) + 6'd2) >> 2);
     else                                     g4_m0 = 3'd0;
    end else begin
     g4_m0 = 3'd0;
    end
    // Asymmetric 1-sided temporal Y-NR (V7_C3): activates ONLY when symmetric 5-field Y-NR
    // is off (g4_m0 == 0, e.g. one temporal side moved near a horizontal edge) and Phasor #9A
    // left full 2D chroma intact (g5 >= 16 -> y2d == doc_ysp_r). Uses post-2D-comb y2d so
    // chroma-mismatch speckles cannot leak, and routes through 2D-fallback out_hd_delta.
    asym_en = cur_in_ap_r && !doc_active_r && orig_x_r[24] && low0_x_r[21] &&
              mot_sm_hd_x_r[32] && (mot_sm_hd_x_r[37:33] >= 5'd16) && (g4_m0 == 3'd0);
    ynr_y3d_r     <= asym_en ? doc_ysp_r : (20'($signed(orig_x_r[23:5])) - 20'(cnr_c3d_r >>> 2));
    ynr_base_g4_r <= g4_m0;
    ynr_asym_r    <= asym_en;
    asym_gp_r     <= asym_en ? ramp4_q3(mot_sm_hd_x_r[50:45], 7'd14) : 3'd0;
    asym_gn_r     <= asym_en ? ramp4_q3(mot_sm_hd_x_r[56:51], 7'd14) : 3'd0;
    cnr_base_ok_r <= (g4_m0 != 3'd0);
    cnr_acc_r     <= 24'sd0;
    cnr_cnt_r     <= 3'd0;
    ynr_acc_r     <= 16'sd0;
    ynr_wsum_r    <= 5'd0;

    // Compute P1's fallback & winner flags from freshly finalized best_* (c5 finished k=7 at t=0!).
    begin
     logic signed [20:0] c_raw_p1;
     c_raw_p1 = 21'(p1_orig_r >>> 3);
     p1_used1s_r   <= (best_index_r >= 3'd6) && best_single_r;
     p1_pair_en_r  <= p1_pair_ok_r && ((best_index_r >= 3'd4) ||
                      ((p1_motion_r <= 12'd1024) && (p1_agree_r <= 12'd2048)));
     p1_fallback_r <= (best_index_r >= 3'd6 && best_single_r) ? 22'((23'(c_raw_p1) - 23'(best_band_r) + 23'sd1) >>> 1) :
                      ((best_index_r >= 3'd4 || best_index_r < 3'd2) && best_single_r) ? 22'((23'(p1_cb_r) - 23'(best_band_r) + 23'sd1) >>> 1) : p1_sp_r;
    end

    // Finalize P2 output from DSP #0 (loaded at t==11 of prev pixel -> dsp0_p_r valid at t==1!).
    begin
     logic signed [34:0] bp;
     logic signed [22:0] res2;
     logic in_ap_p2;
     logic signed [4:0] ld;
     logic signed [5:0] cd;
     bp       = $signed(dsp0_p_r[34:0]) + 35'sd512;
     res2     = 23'(p2_fallback_r) + 23'(bp >>> 10);
     in_ap_p2 = (p2_pixel_r >= ACTIVE_START) && (p2_pixel_r < ACTIVE_END);
     ld       = in_ap_p2 ? p2_ynr_r : 5'sd0;
     cd       = in_ap_p2 ? p2_cnr_r : 6'sd0;
     out_c_f     <= 25'(res2) <<< 3;
     out_y_f     <= 26'(p2_orig_r) - (26'(res2) <<< 3);
     out_good_f  <= p2_good_r;
     out_pixel_f <= p2_pixel_r;
     out_dec_f      <= {ld, cd, p2_orig_r, sat19(p2_fallback_r), sat19(p2_temporal_r), p2_alpha_r, p2_good_r};
     out_hd_f       <= (in_ap_p2 && !p2_used1s_r) ? p2_hd_r : 7'sd0;
     out_doc_temp_f <= in_ap_p2 && p2_doc_temp_r;
     out_doc_spat_f <= in_ap_p2 && p2_doc_spat_r;
    end
   end

   // Capture P1's mw (at t=2) and P1's ynr_delta (at t=3) from DSP #1!
   if (t == 4'd2) begin
    p1_mw_r <= (p1_motion_r <= 12'd512) ? 11'd1024 :
               (p1_motion_r >= 12'd2048) ? 11'd0 :
               11'((dsp1_p_r[26:0] + 27'd16384) >> 15);
   end
   if (t == 4'd3) begin
    logic signed [22:0] yq2;
    yq2 = ($signed(dsp1_p_r[22:0]) + 23'sd4096) >>> 13;
    if (yq2 > 23'sd15)       p1_ynr_r <= 5'sd15;
    else if (yq2 < -23'sd16) p1_ynr_r <= -5'sd16;
    else                     p1_ynr_r <= yq2[4:0];
   end

   // --- 1-Lane Candidate Evaluator Data Stages (t = 0..11) ---
   if (t <= 4'd7) begin
    logic [2:0] k0, s0;
    logic signed [12:0] x_dx, xp1_0, x_dx_p1_0;
    k0        = t[2:0];
    s0        = (k0 < 3'd2) ? 3'd0 : (k0 - 3'd1);
    x_dx      = (k0 == 3'd0) ? (cur_x - 13'sd2) : (k0 == 3'd1) ? (cur_x + 13'sd2) : cur_x;
    xp1_0     = cur_x + 13'sd1;
    x_dx_p1_0 = x_dx + 13'sd1;
    c1_k           <= k0;
    c1_bounds      <= (cur_x >= 13'sd1) && (cur_x < WIDTH - 1) && (x_dx >= 13'sd1) && (x_dx < WIDTH - 1);
    c1_phase       <= (k0 < 3'd2) || ref_phase_s_f[s0];
    c1_xp1_in_w    <= (xp1_0 >= 13'sd0) && (xp1_0 < WIDTH);
    c1_xp1_in_ap   <= (xp1_0 >= ACTIVE_START) && (xp1_0 < ACTIVE_END);
    c1_xdxp1_in_w  <= (x_dx_p1_0 >= 13'sd0) && (x_dx_p1_0 < WIDTH);
    c1_xdxp1_in_ap <= (x_dx_p1_0 >= ACTIVE_START) && (x_dx_p1_0 < ACTIVE_END);
    c1_xdx_in_w    <= (x_dx >= 13'sd0) && (x_dx < WIDTH);
    c1_xdx_in_ap   <= (x_dx >= ACTIVE_START) && (x_dx < ACTIVE_END);
    c1_cur_in_w    <= (cur_x >= 13'sd0) && (cur_x < WIDTH);
    c1_in_ap_x     <= cur_in_ap_r;
   end

   c2_k <= c1_k;
   if (c1_v) begin
    logic signed [19:0] y0_raw, ry_raw;
    logic signed [18:0] c0_raw, rc_raw;
    logic signed [19:0] neg_c0_raw;
    logic signed [20:0] y_diff_pos, y_diff_neg, rb, rl, cb;
    logic signed [19:0] c_sum_pos, c_sum_neg;
    logic [20:0] y_diff_a;
    logic [19:0] c_sum_a;
    logic vlp_f_xp1, vlp_f_x;
    logic [23:0] vlp_d_x, low_diff_k;
    logic [18:0] dy_sat, dc_sat;
    logic [20:0] abs_c, abs_b;
    logic signed [21:0] sum_cb;
    logic [21:0] abs_sum, abs_tot;
    logic suppk, low_flat, c_flat, h_ok, is_dup_k, donor_rep_k;
    logic [19:0] dc_env_k;

    if (c1_k == 3'd3) low2_x_r <= low_q;
    if (c1_k == 3'd4) begin
     low3_x_r <= low_q;
     ynr_ym1_next <= $signed(yc_q[19:0]); cnr_cm1_next <= $signed(yc_q[38:20]); cnr_m1_ok_next <= yc_q[39];
    end
    if (c1_k == 3'd5) begin
     low4_x_r <= low_q;
     ynr_yp1_next <= $signed(yc_q[19:0]); cnr_cp1_next <= $signed(yc_q[38:20]); cnr_p1_ok_next <= yc_q[39];
    end
    if (c1_k == 3'd6) begin
     doc_yp_next <= $signed(yc_q[19:0]); doc_cp_next <= $signed(yc_q[38:20]); doc_p_ok_next <= yc_q[39];
    end
    if (c1_k == 3'd7) begin
     doc_yn_next <= $signed(yc_q[19:0]); doc_cn_next <= $signed(yc_q[38:20]); doc_n_ok_next <= yc_q[39];
    end

    y0_raw     = c1_xp1_in_w    ? $signed(yc0_xp1_r[19:0])  : 20'sd0;
    c0_raw     = c1_xp1_in_ap   ? $signed(yc0_xp1_r[38:20]) : 19'sd0;
    neg_c0_raw = c1_xp1_in_ap   ? neg_c0_xp1_r              : 20'sd0;
    ry_raw     = c1_xdxp1_in_w  ? $signed(yc_q[19:0])       : 20'sd0;
    rc_raw     = c1_xdxp1_in_ap ? $signed(yc_q[38:20])      : 19'sd0;
    rb         = c1_xdx_in_ap   ? $signed(band_q[20:0])     : 21'sd0;
    rl         = c1_xdx_in_w    ? $signed(low_q[20:0])      : 21'sd0;
    cb         = c1_in_ap_x     ? $signed(b0_x_r[20:0])     : 21'sd0;

    vlp_f_xp1 = (c1_k >= 3'd6) && c1_xp1_in_ap &&
                ((c1_k == 3'd6) ? vlp_xp1_r[8] : vlp_xp1_r[17]);
    vlp_f_x   = (c1_k >= 3'd6) && c1_in_ap_x &&
                ((c1_k == 3'd6) ? vlp_x_r[8] : vlp_x_r[17]);
    vlp_d_x   = {11'd0, ((c1_k == 3'd6) ? vlp_x_r[7:0] : vlp_x_r[16:9]), 5'd0};

    // Parallel |y0 - ry| and |c0 + rc| (1 carry chain instead of 2 serial chains after yc_mem!).
    y_diff_pos = 21'(y0_raw) - 21'(ry_raw);
    y_diff_neg = 21'(ry_raw) - 21'(y0_raw);
    y_diff_a   = y_diff_pos[20] ? 21'(y_diff_neg) : 21'(y_diff_pos);
    c_sum_pos  = 20'(c0_raw) + 20'(rc_raw);
    c_sum_neg  = neg_c0_raw  - 20'(rc_raw);
    c_sum_a    = c_sum_pos[19] ? 20'(c_sum_neg) : 20'(c_sum_pos);
    dy_sat     = (|y_diff_a[20:17]) ? 19'd524287 : {y_diff_a[16:0], 2'b00};
    dc_sat     = (|c_sum_a[19:17])  ? 19'd524287 : {c_sum_a[16:0],  2'b00};

    c2_dy      <= vlp_f_xp1 ? {6'd0, ((c1_k == 3'd6) ? vlp_xp1_r[7:0] : vlp_xp1_r[16:9]), 5'd0} : dy_sat;
    c2_dc      <= dc_sat;
    c2_hy_sum  <= 20'(diff_q[75:57]) + 20'(diff_q[56:38]);
    c2_hc_sum  <= 21'(diff_q[37:19]) + {1'b0, diff_q[18:0], 1'b0};
    c2_hist_wr <= {diff_q[56:38], diff_q[18:0]};
    c2_ref_ok  <= c1_bounds && c1_phase;
    c2_cand_b  <= rb;

    suppk      = band_q[21] && low_q[21];
    is_dup_k   = ((c1_k == 3'd6) && dup_prev_f) || ((c1_k == 3'd7) && dup_next_f);
    low_diff_k = vlp_f_x ? vlp_d_x : magnitude(24'(c1_cur_in_w ? $signed(low0_x_r[20:0]) : 21'sd0) - 24'(rl));
    low_flat   = low_diff_k <= (is_dup_k ? 24'd3072 : (c1_k < 3'd2) ? 24'd1024 : (c1_k >= 3'd6) ? 24'd384 : 24'd2048);
    dc_env_k   = {3'd0, diff_q[18:2]} + c_sum_a;
    c_flat     = (c1_k < 3'd4) || ((c1_k >= 3'd6) && (dc_env_k <= (is_dup_k ? 20'd1536 : 20'd192)));

    abs_c   = cb[20] ? 21'(-cb) : 21'(cb);
    abs_b   = rb[20] ? 21'(-rb) : 21'(rb);
    sum_cb  = 22'(cb) + 22'(rb);
    abs_sum = sum_cb[21] ? 22'(-sum_cb) : 22'(sum_cb);
    abs_tot = 22'(abs_c) + 22'(abs_b);
    h_ok    = (cb != 21'sd0) && (rb != 21'sd0) && (cb[20] != rb[20]) &&
              (abs_sum <= (abs_tot >> 2)) && (mot_sm_hd_x_r[37:33] >= 5'd8);

    case (c1_k)
     3'd4:    donor_rep_k = drep_x_r[0];
     3'd5:    donor_rep_k = drep_x_r[1];
     3'd6:    donor_rep_k = drep_x_r[2];
     3'd7:    donor_rep_k = drep_x_r[3];
     default: donor_rep_k = 1'b0;
    endcase

    c2_single_ok <= !doc_active_r && !donor_rep_k && c1_in_ap_x && c1_bounds && c1_phase && supp0_r && suppk &&
                    low_flat && c_flat && ((c1_k >= 3'd2) || h_ok);
   end

   c3_k <= c2_k; c3_ref_ok <= c2_ref_ok; c3_single_ok <= c2_single_ok; c3_cand_b <= c2_cand_b;
   c4_k <= c3_k; c4_ref_ok <= c3_ref_ok; c4_single_ok <= c3_single_ok; c4_cand_b <= c3_cand_b;

   // Stage c4 -> c5: score sum ONLY (no compare on this cycle!).
   c5_k <= c4_k; c5_single_ok <= c4_single_ok; c5_cand_b <= c4_cand_b;
   if (c4_v) begin
    logic c4_dup_twin;
    c4_dup_twin = c4_single_ok && (((c4_k == 3'd6) && dup_prev_f) || ((c4_k == 3'd7) && dup_next_f));
    c5_sc_r <= c4_ref_ok ? ($signed(dsp0_p_r[36:0]) + $signed(dsp1_p_r[36:0]) + score_bias(c4_dup_twin, c4_k[2:1])) : 37'sd993000000;
    if (c4_k == 3'd7) begin
     logic in_ap_x;
     logic signed [23:0] orig_in;
     logic signed [20:0] cb;
     logic signed [21:0] sp_in;
     in_ap_x = cur_in_ap_r;
     orig_in = doc_active_r ? doc_original_r : $signed(orig_x_r[23:0]);
     sp_in   = doc_active_r ? doc_spatial_r  : spatial_gated_r;
     cb      = in_ap_x ? $signed(b0_x_r[20:0]) : 21'sd0;
     p1_pixel_r    <= cur_x[9:0];
     p1_good_r     <= orig_x_r[24];
     p1_orig_r     <= orig_in;
     p1_cb_r       <= cb;
     p1_sp_r       <= sp_in;
     p1_pair_ok_r  <= pair_ok_r;
     p1_temporal_r <= cnr_c3d_r;
     p1_motion_r   <= (mot_sm_hd_x_r[11:0] >= 12'd2048) ? 12'd2048 : mot_sm_hd_x_r[11:0];
     p1_agree_r    <= (ag_x_r[11:0] >= 12'd3072) ? 12'd3072 : ag_x_r[11:0];
     p1_hd_r       <= $signed(mot_sm_hd_x_r[44:38]);
     p1_doc_temp_r <= doc_temp_hit_r;
     p1_doc_spat_r <= doc_spat_hit_r;
    end
   end

   // Stage c5 (t=5..11 for k=0..6, t=0 of next pixel for k=7): single 37-bit compare + mux!
   if (c5_v) begin
    logic signed [36:0] prev_best_sc;
    prev_best_sc = (c5_k == 3'd0) ? 37'sh0fffffffff : best_score_r;
    if (c5_sc_r < prev_best_sc) begin
     best_score_r  <= c5_sc_r;
     best_index_r  <= c5_k;
     best_band_r   <= c5_cand_b;
     best_single_r <= c5_single_ok;
    end else if (c5_k == 3'd0) begin
     best_score_r  <= prev_best_sc;
     best_index_r  <= 3'd0;
     best_band_r   <= 21'sd0;
     best_single_r <= 1'b0;
    end
   end

   // Promote P1 -> P2 @ t=11 (DSP #0 loaded unconditionally in DSP block above).
   if (t == 4'd11) begin
    p2_good_r     <= p1_good_r;
    p2_used1s_r   <= p1_used1s_r;
    p2_pixel_r    <= p1_pixel_r;
    p2_orig_r     <= p1_orig_r;
    p2_fallback_r <= p1_fallback_r;
    p2_temporal_r <= p1_temporal_r;
    p2_alpha_r    <= p1_alpha_r;
    p2_ynr_r      <= p1_ynr_asym_r ? 5'sd0 : p1_ynr_r;
    p2_cnr_r      <= p1_cnr_r;
    p2_hd_r       <= (p1_ynr_asym_r && (p1_hd_r == 7'sd0)) ? -7'(p1_ynr_r) : p1_hd_r;
    p2_doc_temp_r <= p1_doc_temp_r;
    p2_doc_spat_r <= p1_doc_spat_r;
   end

   // --- 3-Stage Pipelined 5-Field Y/C NR (Stage A @ t=2,4,6,8 -> B @ t=3,5,7,9 -> C @ t=4,6,8,10) ---
   if (t == 4'd5) begin
    // low1_x_r & low2_x_r are BOTH registered now (zero M20K timing path!).
    logic [23:0] dyu, dyd;
    dyu = magnitude(24'($signed(low0_x_r[20:0])) - 24'($signed(low1_x_r[20:0])));
    dyd = magnitude(24'($signed(low0_x_r[20:0])) - 24'($signed(low2_x_r[20:0])));
    cnr_vflat_r  <= low1_x_r[21] && low2_x_r[21] && (dyu <= 24'd2048) && (dyd <= 24'd2048);
    ynr_vflat_r  <= low1_x_r[21] && low2_x_r[21] && (dyu <= 24'd1024) && (dyd <= 24'd1024);
    asym_vflat_r <= low1_x_r[21] && low2_x_r[21] && ((dyu <= 24'd768) || (dyd <= 24'd768));
   end

   // Stage A @ t=2,4,6,8 (reads ONLY registered low5/low6/low3/low4!).
   if (t == 4'd2 || t == 4'd4 || t == 4'd6 || t == 4'd8) begin
    logic signed [20:0] lf;
    logic signed [18:0] cc;
    logic signed [19:0] yn;
    logic po, ps, cok, yok;
    logic signed [21:0] cal, c_ref_base, cdiff, dy_pos, dy_neg, dc_neg;
    logic signed [20:0] ydiff, yd_neg;
    case (t)
     4'd2: begin
      nr_fld_r <= 2'd0; lf = $signed(low5_x_r[20:0]); cc = doc_cp; yn = doc_yp;
      po = po_2_12_f; ps = ps_2_12_f;
      cok = cnr_base_ok_r && doc_p_ok && low5_x_r[21];
      yok = ynr_asym_r ? ((asym_gp_r != 3'd0) && doc_p_ok && low5_x_r[21] && (po || ps))
                       : ((ynr_base_g4_r != 3'd0) && doc_p_ok && low5_x_r[21]);
     end
     4'd4: begin
      nr_fld_r <= 2'd1; lf = $signed(low6_x_r[20:0]); cc = doc_cn; yn = doc_yn;
      po = po_2_15_f; ps = ps_2_15_f;
      cok = cnr_base_ok_r && doc_n_ok && low6_x_r[21];
      yok = ynr_asym_r ? ((asym_gn_r != 3'd0) && doc_n_ok && low6_x_r[21] && (po || ps))
                       : ((ynr_base_g4_r != 3'd0) && doc_n_ok && low6_x_r[21]);
     end
     4'd6: begin
      nr_fld_r <= 2'd2; lf = $signed(low3_x_r[20:0]); cc = cnr_cm1; yn = ynr_ym1;
      po = po_2_6_f; ps = ps_2_6_f;
      cok = cnr_base_ok_r && cnr_vflat_r && cnr_m1_ok && low3_x_r[21];
      yok = ynr_asym_r ? (asym_vflat_r && cnr_m1_ok && low3_x_r[21])
                       : ((ynr_base_g4_r != 3'd0) && ynr_vflat_r && cnr_m1_ok && low3_x_r[21]);
     end
     default: begin
      nr_fld_r <= 2'd3; lf = $signed(low4_x_r[20:0]); cc = cnr_cp1; yn = ynr_yp1;
      po = po_2_9_f; ps = ps_2_9_f;
      cok = cnr_base_ok_r && cnr_vflat_r && cnr_p1_ok && low4_x_r[21];
      yok = ynr_asym_r ? (asym_vflat_r && cnr_p1_ok && low4_x_r[21])
                       : ((ynr_base_g4_r != 3'd0) && ynr_vflat_r && cnr_p1_ok && low4_x_r[21]);
     end
    endcase
    cal        = po ? -(22'(cc) <<< 2) : (22'(cc) <<< 2);
    c_ref_base = ynr_asym_r ? (22'(doc_csp_r) <<< 2) : cnr_c3d_r;
    cdiff      = cal - c_ref_base;
    dc_neg     = c_ref_base - cal;
    dy_pos = 22'($signed(low0_x_r[20:0])) - 22'(lf);
    dy_neg = 22'(lf) - 22'($signed(low0_x_r[20:0]));
    ydiff  = 21'(yn) - 21'(ynr_y3d_r);
    yd_neg = 21'(ynr_y3d_r) - 21'(yn);
    nr_dy_r     <= {2'd0, dy_pos[21] ? 22'(dy_neg) : 22'(dy_pos)};
    nr_dc_r     <= {2'd0, cdiff[21]  ? 22'(dc_neg) : 22'(cdiff)};
    nr_cdiff_r  <= cdiff;
    nr_ydiff_r  <= ydiff;
    nr_abs_yd_r <= ydiff[20] ? 21'(yd_neg) : 21'(ydiff);
    nr_cok_r    <= cok && (po || ps);
    nr_yok_r    <= yok;
   end

   // Stage B @ t=3,5,7,9 (compare against precomputed thresholds; update C-NR; latch wf for Stage C!).
   if (t == 4'd3 || t == 4'd5 || t == 4'd7 || t == 4'd9) begin
    logic [11:0] y_cap;
    logic [2:0]  wf, wf_raw, g_sm, g_ld, g_dc, g_min;
    if (nr_cok_r && (nr_dy_r <= dy_lim_c_r) && (nr_dc_r <= dc_lim_c_r)) begin
     cnr_acc_r <= cnr_acc_r + 24'(nr_cdiff_r);
     cnr_cnt_r <= cnr_cnt_r + 3'd1;
    end
    if (ynr_asym_r) begin
     if (!nr_yok_r) begin
      wf = 3'd0;
     end else if (nr_fld_r < 2'd2) begin
      g_sm = (nr_fld_r == 2'd0) ? asym_gp_r : asym_gn_r;
      if (nr_dy_r <= 24'd960)       g_ld = 3'd4;
      else if (nr_dy_r >= 24'd1472) g_ld = 3'd0;
      else                          g_ld = 3'((24'd1536 - nr_dy_r) >> 7);
      if (nr_dc_r <= 24'd1280)      g_dc = 3'd4;
      else if (nr_dc_r >= 24'd2304) g_dc = 3'd0;
      else                          g_dc = 3'((24'd2432 - nr_dc_r) >> 8);
      g_min = (g_sm < g_ld) ? ((g_sm < g_dc) ? g_sm : g_dc) : ((g_ld < g_dc) ? g_ld : g_dc);
      if (nr_abs_yd_r <= 21'd480)      wf_raw = 3'd4;
      else if (nr_abs_yd_r <= 21'd640) wf_raw = 3'd3;
      else if (nr_abs_yd_r <= 21'd800) wf_raw = 3'd2;
      else if (nr_abs_yd_r <= 21'd960) wf_raw = 3'd1;
      else                             wf_raw = 3'd0;
      wf = 3'(((5'(wf_raw) * 5'(g_min)) + 5'd2) >> 2);
     end else begin
      if (nr_dy_r <= 24'd256)      g_ld = 3'd4;
      else if (nr_dy_r >= 24'd512) g_ld = 3'd0;
      else                         g_ld = 3'((24'd544 - nr_dy_r) >> 6);
      if (nr_abs_yd_r <= 21'd448)      wf_raw = 3'd2;
      else if (nr_abs_yd_r <= 21'd672) wf_raw = 3'd1;
      else                             wf_raw = 3'd0;
      wf = 3'(((5'(wf_raw) * 5'(g_ld)) + 5'd2) >> 2);
     end
    end else begin
     y_cap = (nr_fld_r < 2'd2) ? y_cap0_r : y_cap1_r;
     if (!nr_yok_r || ((nr_fld_r >= 2'd2) && (nr_dy_r > dy_lim_yop_r))) wf = 3'd0;
     else if (nr_abs_yd_r <= {9'd0, (y_cap >> 2) + (y_cap >> 3)})        wf = 3'd4;
     else if (nr_abs_yd_r <= {9'd0, (y_cap >> 1)})                       wf = 3'd3;
     else if (nr_abs_yd_r <= {9'd0, (y_cap >> 1) + (y_cap >> 3)})        wf = 3'd2;
     else if (nr_abs_yd_r <= {9'd0, (y_cap >> 1) + (y_cap >> 2)})        wf = 3'd1;
     else                                                                wf = 3'd0;
    end
    nr_wf_r      <= wf;
    nr_ydiff_b_r <= nr_ydiff_r;
   end

   // Stage C @ t=4,6,8,10 (1 single 16-bit add for Y-NR!).
   if (t == 4'd4 || t == 4'd6 || t == 4'd8 || t == 4'd10) begin
    logic signed [15:0] wdiff;
    case (nr_wf_r)
     3'd1:    wdiff = 16'(nr_ydiff_b_r);
     3'd2:    wdiff = 16'(nr_ydiff_b_r <<< 1);
     3'd3:    wdiff = 16'((nr_ydiff_b_r <<< 1) + nr_ydiff_b_r);
     3'd4:    wdiff = 16'(nr_ydiff_b_r <<< 2);
     default: wdiff = 16'sd0;
    endcase
    if (nr_wf_r != 3'd0) begin
     ynr_acc_r  <= ynr_acc_r + wdiff;
     ynr_wsum_r <= ynr_wsum_r + {2'd0, nr_wf_r};
    end
   end

   // Y-NR recip @ t=11 (C-NR recip runs on DSP #1 at t=10 -> captured into p1_cnr_r at t=0!).
   if (t == 4'd11) begin
    logic [5:0] r8;
    r8 = ynr_recip8(ynr_wsum_r);
    if (ynr_asym_r) begin
     ynr_eff_r6_r <= r8;
    end else begin
     case (ynr_base_g4_r)
      3'd1:    ynr_eff_r6_r <= (r8 + 6'd2) >> 2;
      3'd2:    ynr_eff_r6_r <= (r8 + 6'd1) >> 1;
      3'd3:    ynr_eff_r6_r <= 6'(((8'(r8) << 1) + 8'(r8) + 8'd2) >> 2);
      3'd4:    ynr_eff_r6_r <= r8;
      default: ynr_eff_r6_r <= 6'd0;
     endcase
    end
   end
  end
 end

 // ==========================================================================
 // Resettable State / Control / Valid / History Registers (small f_clear_r fanout!)
 // ==========================================================================
 always_ff @(posedge fast_clk) begin
  if (f_clear_r) begin
   for (int s = 0; s < 9; s++) good_hist[s] <= 7'd0;
   for (int s = 0; s < 7; s++) c2_ghist[s] <= 4'd0;
   aux_we_r <= 1'b0;
   s1_v <= 1'b0; s2_v <= 1'b0; s3_v <= 1'b0;
   motion_low[0] <= 21'sd0; motion_low[1] <= 21'sd0; motion_low[2] <= 21'sd0;
   motion_low_good <= 1'b0; doc_lp_good <= 1'b0;
   vlp_0_r <= 21'sd0; vlp_p_r <= 21'sd0; vlp_n_r <= 21'sd0;
   vlp_0_good_r <= 1'b0; vlp_p_good_r <= 1'b0; vlp_n_good_r <= 1'b0; vlp_c_active_r <= 1'b0;
   vlp_c4_0_r <= 1'b0; vlp_c4_pn_r <= 1'b0; vlp_c4_p_sr <= 5'd0; vlp_c4_n_sr <= 5'd0;
   for (int j = 0; j < 4; j++) begin
    bpd_dp_sr[j] <= 10'sd0; bpd_dn_sr[j] <= 10'sd0;
    bpd_p_max_sr[j] <= 6'd0; bpd_n_max_sr[j] <= 6'd0;
    lp0_q2_sr[j] <= 11'sd0;
   end
   he_lp_sr <= 4'd0;
   diff_history[0] <= 24'd0; diff_history[1] <= 24'd0; diff_good <= 2'd0;
   for (int j = 0; j < 4; j++) begin average_history[j] <= 12'd0; lp_pn_history[j] <= 6'd0; end
   average_good <= 4'd0; lp_pn_good <= 4'd0; ag_prev_r <= 13'd0;
   for (int j = 0; j < 8; j++) motion_history[j] <= 12'd0;
   motion_good <= 8'd0; lp_pn_d0 <= 7'd0; lp_pn_d1 <= 7'd0;
   sm_ptr <= 3'd0; sm_dp_sum <= 13'sd0; sm_dn_sum <= 13'sd0; sm_dpn_sum <= 13'sd0;
   for (int j = 0; j < 4; j++) p2d_b0[j] <= 13'sd0;
   for (int j = 0; j < 2; j++) begin p2d_bu[j] <= 13'sd0; p2d_bd[j] <= 13'sd0; end
   p2d_bg <= 4'd0; p2d_bgud <= 2'd0;
   for (int j = 0; j < 7; j++) p2d_c0_sr[j] <= 11'sd0;
   p2d_c0_ok <= 7'd0;
   p2d_c2v_ovu_prev <= 12'd0; p2d_c2v_svu_prev <= 12'd0; p2d_c2v_ovd_prev <= 12'd0; p2d_c2v_svd_prev <= 12'd0; p2d_c2v_ud_prev <= 12'd0;
   p2d_c2v_ok_prev <= 1'b0; p2d_c2v_sr <= 8'd0;
   p2d_ptr <= 3'd0; p2d_ok_h <= 7'd0;
   p2d_ov_sum <= 18'd0; p2d_sv_sum <= 18'd0; p2d_oh_sum <= 18'd0; p2d_sh_sum <= 18'd0;
   p2d_sf_sum <= 17'd0; p2d_cross_sum <= 15'sd0; p2d_dot_sum <= 15'sd0; p2d_sfc_sum <= 14'd0; p2d_yhf_sum <= 11'd0;
   p2d_bypass_r <= 1'b1;
   for (int j = 0; j < 6; j++) begin hd_y_sr[j] <= 12'sd0; hd_yd_d[j] <= 12'sd0; end
   for (int j = 0; j < 8; j++) hd_g4_d[j] <= 4'd0;
   hd_y_ok <= 6'd0; hd_dcv_prev <= 12'd0; hd_ok_d <= 4'd0;
   doc_ema_p <= 8'd128; doc_ema_n <= 8'd128; doc_ema_upd_r <= 1'b0; doc_click_d1_r <= 1'b0; doc_clean_cnt <= 4'd0; doc_cooldown <= 3'd0;
   sp_up_ok <= 3'd0; sp_dn_ok <= 3'd0;
   for (int j = 0; j < 4; j++) doc_1s_d[j] <= 5'd0;
   c1_v <= 1'b0; c1_diff_we <= 1'b0; c2_v <= 1'b0; c2_diff_we <= 1'b0; c3_v <= 1'b0; c4_v <= 1'b0; c5_v <= 1'b0;
   p1_valid_r <= 1'b0; p2_valid_r <= 1'b0; out_v_f <= 1'b0;
  end else if (f_en_r) begin
   // Sub-Engine 1 valid & good_hist / c2_good_bits
   s1_v <= (t <= 4'd8);
   s2_v <= s1_v;
   s3_v <= s2_v;
   if (t <= 4'd8) begin
    good_hist[t] <= {good_hist[t][5:0], se1_cur_g};
    if (t <= 4'd6) c2_ghist[t[2:0]] <= {c2_ghist[t[2:0]][2:0], se1_cur_c2[19]};
   end
   case (t)
    4'd10:                                   aux_we_r <= 1'b1;
    4'd1, 4'd2, 4'd3, 4'd4, 4'd5, 4'd11:     aux_we_r <= (f_col_r != 12'd0);
    4'd6:                                    aux_we_r <= (f_col_r >= 12'd2);
    default:                                 aux_we_r <= 1'b0;
   endcase

   // Signed-mean running sums + ring pointer
   if (f_col_r != 12'd0) begin
    if (t == 4'd1) begin
     logic signed [8:0] dp_n, old_dp;
     logic signed [12:0] sum_n;
     logic [12:0] a;
     dp_n   = motion_low_good ? clamp9_q3(16'($signed(motion_low[0][20:6])) - 16'($signed(motion_low[1][20:6]))) : 9'sd0;
     old_dp = (f_col_r >= 12'd9) ? $signed(aux_q[8:0]) : 9'sd0;
     sum_n  = sm_dp_sum + 13'(dp_n) - 13'(old_dp);
     a      = sum_n[12] ? 13'(-sum_n) : 13'(sum_n);
     sm_dp_cur <= dp_n; sm_dp_sum <= sum_n; sm_mp_r <= 10'((14'(a) + 14'd4) >> 3);
    end
    if (t == 4'd2) begin
     logic signed [8:0] dn_n, old_dn;
     logic signed [12:0] sum_n;
     logic [12:0] a;
     dn_n   = motion_low_good ? clamp9_q3(16'($signed(motion_low[0][20:6])) - 16'($signed(motion_low[2][20:6]))) : 9'sd0;
     old_dn = (f_col_r >= 12'd9) ? $signed(sm_hist_hi_r[8:0]) : 9'sd0;
     sum_n  = sm_dn_sum + 13'(dn_n) - 13'(old_dn);
     a      = sum_n[12] ? 13'(-sum_n) : 13'(sum_n);
     sm_dn_cur <= dn_n; sm_dn_sum <= sum_n; sm_mn_r <= 10'((14'(a) + 14'd4) >> 3);
    end
    if (t == 4'd3) begin
     logic signed [8:0] dpn_n, old_dpn;
     logic signed [12:0] sum_n;
     logic [12:0] a;
     dpn_n   = motion_low_good ? clamp9_q3(16'($signed(motion_low[1][20:6])) - 16'($signed(motion_low[2][20:6]))) : 9'sd0;
     old_dpn = (f_col_r >= 12'd9) ? $signed(sm_hist_hi_r[17:9]) : 9'sd0;
     sum_n   = sm_dpn_sum + 13'(dpn_n) - 13'(old_dpn);
     a       = sum_n[12] ? 13'(-sum_n) : 13'(sum_n);
     sm_dpn_cur <= dpn_n; sm_dpn_sum <= sum_n; sm_msy_r <= 10'((14'(a) + 14'd4) >> 3);
    end
    if (t == 4'd4) sm_ptr <= sm_ptr + 3'd1;
   end

   // Agreement history update @ t == 5
   if (t == 4'd5) begin
    logic [23:0] af;
    logic [11:0] an, am;
    logic av, agv;
    af  = 24'((26'(diff_history[1]) + (26'(diff_history[0]) << 1) + 26'(diff_now_r) + 26'd2) >> 2);
    an  = (af >= 24'd3072) ? 12'd3072 : af[11:0];
    av  = row_g[12] && row_g[15] && (&diff_good);
    am  = (average_history[1] > an) ? average_history[1] : an;
    if (average_history[3] > am) am = average_history[3];
    agv = av && average_good[1] && average_good[3];
    ag_prev_r <= {agv, am};
    diff_history[1] <= diff_history[0];
    diff_history[0] <= diff_now_r;
    diff_good <= {diff_good[0], row_g[12] && row_g[15]};
    for (int j = 3; j > 0; j--) average_history[j] <= average_history[j-1];
    average_history[0] <= an;
    average_good <= {average_good[2:0], av};
   end

   // Motion & lp_pn history shifts @ t == 8, 9
   if (t == 4'd8 && f_col_r != 12'd0) begin
    for (int j = 7; j > 0; j--) motion_history[j] <= motion_history[j-1];
    motion_history[0] <= motion_now_r;
    motion_good <= {motion_good[6:0], motion_low_good};
   end
   if (t == 4'd9) begin
    hd_dcv_prev <= hd_dcv_now_r;
    if (f_col_r != 12'd0) begin
     logic [5:0] p0, p1;
     p0 = (lp_pn_history[2] > lp_pn_history[3]) ? lp_pn_history[2] : lp_pn_history[3];
     p1 = (p0 > lp_pn_max_acc) ? p0 : lp_pn_max_acc;
     for (int j = 3; j > 0; j--) lp_pn_history[j] <= lp_pn_history[j-1];
     lp_pn_history[0] <= lp_pn_now_r;
     lp_pn_good <= {lp_pn_good[2:0], doc_lp_good};
     lp_pn_d0   <= {doc_lp_good && (&lp_pn_good), p1};
     lp_pn_d1   <= lp_pn_d0;
    end
   end

   // p2d running sums (t = 1..9)
   if (f_col_r != 12'd0) begin
    case (t)
     4'd1: begin
      logic [13:0] old_sf;
      old_sf = (f_col_r >= 12'd8) ? p2d_s0_q_r[13:0] : 14'd0;
      p2d_sf_sum <= p2d_sf_sum + 17'(p2d_sf_lat) - 17'(old_sf);
      p2d_ok_h   <= {p2d_ok_h[5:0], p2d_ok_lat};
     end
     4'd2: begin
      p2d_ov_sum <= p2d_ov_sum + 18'(p2d_ov_lat) - 18'((f_col_r >= 12'd8) ? aux_q[14:0]  : 15'd0);
      p2d_oh_sum <= p2d_oh_sum + 18'(p2d_oh_lat) - 18'((f_col_r >= 12'd8) ? aux_q[29:15] : 15'd0);
     end
     4'd3: begin
      p2d_sv_sum <= p2d_sv_sum + 18'(p2d_sv_lat) - 18'((f_col_r >= 12'd8) ? aux_q[14:0]  : 15'd0);
      p2d_sh_sum <= p2d_sh_sum + 18'(p2d_sh_lat) - 18'((f_col_r >= 12'd8) ? aux_q[29:15] : 15'd0);
      p2d_ptr    <= (p2d_ptr == 3'd6) ? 3'd0 : (p2d_ptr + 3'd1);
     end
     4'd4: p2d_bypass_r <= !(&p2d_ok_h) || !(po_2_1_f || po_2_3_f) || (p2d_sf_sum < 17'd14);
     4'd6: p2d_cross_sum <= p2d_cross_sum + 15'(p2d_cross_lat) - 15'((f_col_r >= 12'd8) ? $signed(p2d_s0_q_r[25:14]) : 12'sd0);
     4'd7: p2d_dot_sum   <= p2d_dot_sum   + 15'(p2d_dot_lat)   - 15'((f_col_r >= 12'd8) ? $signed({p2d_s0_q_r[38:37], p2d_dot_lo_old_r}) : 12'sd0);
     4'd8: p2d_sfc_sum   <= p2d_sfc_sum   + 14'(p2d_sfc_lat)   - 14'((f_col_r >= 12'd8) ? p2d_s0_q_r[36:26] : 11'd0);
     4'd9: p2d_yhf_sum   <= p2d_yhf_sum   + 11'(p2d_yhf_lat)   - 11'((f_col_r >= 12'd8) ? p2d_yhf_old_r : 8'd0);
     default: ;
    endcase
   end

   // Per-pixel shift registers @ t == 11 (uses ONLY registered fast_clk signals, zero clk row_data reads!)
   if (t == 4'd11) begin
    logic ok_p;
    ok_p = p2d_bg[1] && p2d_bg[3] && bg_c0_r && p2d_bgud[1] &&
           ($signed({1'b0, f_col_r}) - 13'sd4 >= ACTIVE_START) &&
           ($signed({1'b0, f_col_r}) - 13'sd4 <  ACTIVE_END);
    for (int j = 3; j > 0; j--) p2d_b0[j] <= p2d_b0[j-1];
    p2d_b0[0] <= bp2_now_r;
    p2d_bu[1] <= p2d_bu[0]; p2d_bu[0] <= clamp13_b(band_c1_r);
    p2d_bd[1] <= p2d_bd[0]; p2d_bd[0] <= clamp13_b(band_c2_r);
    p2d_bg    <= {p2d_bg[2:0], bg_c0_r};
    p2d_bgud  <= {p2d_bgud[0], (!po_2_1_f || bg_c1_r) && (!po_2_3_f || bg_c2_r)};
    for (int j = 6; j > 0; j--) p2d_c0_sr[j] <= p2d_c0_sr[j-1];
    p2d_c0_sr[0] <= c0_q2_r;
    p2d_c0_ok <= {p2d_c0_ok[5:0], c0_ok_lat && ($signed({1'b0, f_col_r}) >= ACTIVE_START) && ($signed({1'b0, f_col_r}) < ACTIVE_END)};
    vlp_c_active_r <= (abs12_s(12'(p2d_c0_sr[0])) >= 12'd24) || (abs12_s(12'(p2d_c0_sr[1])) >= 12'd24) ||
                      (abs12_s(12'(p2d_c0_sr[2])) >= 12'd24) || (abs12_s(12'(p2d_c0_sr[3])) >= 12'd24) ||
                      (abs12_s(12'(p2d_c0_sr[4])) >= 12'd24);
    vlp_c4_0_r     <= (abs12_s(12'(p2d_c0_sr[0])) >= 12'd12) || (abs12_s(12'(p2d_c0_sr[1])) >= 12'd12) ||
                      (abs12_s(12'(p2d_c0_sr[2])) >= 12'd12) || (abs12_s(12'(p2d_c0_sr[3])) >= 12'd12) ||
                      (abs12_s(12'(p2d_c0_sr[4])) >= 12'd12);
    vlp_c4_pn_r    <= (|vlp_c4_p_sr) && (|vlp_c4_n_sr);
    vlp_c4_p_sr    <= {vlp_c4_p_sr[3:0], c5_ge4_r};
    vlp_c4_n_sr    <= {vlp_c4_n_sr[3:0], c6_ge4_r};
    for (int j = 3; j > 0; j--) begin
     bpd_dp_sr[j]    <= bpd_dp_sr[j-1];
     bpd_dn_sr[j]    <= bpd_dn_sr[j-1];
     bpd_p_max_sr[j] <= bpd_p_max_sr[j-1];
     bpd_n_max_sr[j] <= bpd_n_max_sr[j-1];
     lp0_q2_sr[j]    <= lp0_q2_sr[j-1];
    end
    bpd_dp_sr[0]    <= bpd_dp0_r;
    bpd_dn_sr[0]    <= bpd_dn0_r;
    bpd_p_max_sr[0] <= bp_p_q1_r;
    bpd_n_max_sr[0] <= bp_n_q1_r;
    lp0_q2_sr[0]    <= $signed(motion_low[0][17:7]);
    he_lp_sr        <= {he_lp_sr[2:0], he_now_r};
    p2d_c2v_ovu_prev <= c2v_ovu_r; p2d_c2v_svu_prev <= c2v_svu_r;
    p2d_c2v_ovd_prev <= c2v_ovd_r; p2d_c2v_svd_prev <= c2v_svd_r;
    p2d_c2v_ud_prev  <= c2v_ud_r;  p2d_c2v_ok_prev  <= p2d_c2v_ok_cur;
    p2d_c2v_sr       <= {p2d_c2v_sr[6:0], p2d_c2v_pair_r};
    for (int j = 5; j > 0; j--) hd_y_sr[j] <= hd_y_sr[j-1];
    hd_y_sr[0] <= y2d_c_r;
    hd_y_ok <= {hd_y_ok[4:0], y2d_ok_r};
    for (int j = 7; j > 0; j--) hd_g4_d[j] <= hd_g4_d[j-1];
    hd_g4_d[0] <= hd_g4_cur;
    for (int j = 5; j > 0; j--) hd_yd_d[j] <= hd_yd_d[j-1];
    hd_yd_d[0] <= hd_ydot_cur;
    hd_ok_d <= {hd_ok_d[2:0], ok_p && hd_y_ok[1] && hd_y_ok[3] && hd_y_ok[5] && hd_flat_cur};

    // Promote motion_low & VLP (s3_id == 8 finishes right here at t == 11!).
    motion_low[0]   <= low_c0_r;
    motion_low[1]   <= low_c5_r;
    motion_low[2]   <= low_c6_r;
    motion_low_good <= low_g0_r && low_g5_r && low_g6_r;
    doc_lp_good     <= low_g5_r && low_g6_r;
    vlp_0_r         <= 21'((23'(low_c1_r) + (23'(low_c0_r) <<< 1) + 23'(low_c2_r) + 23'sd2) >>> 2);
    vlp_0_good_r    <= low_g1_r && low_g2_r && low_g0_r && po_2_1_f && po_2_3_f;
    vlp_p_r         <= vlp_p_cur;
    vlp_p_good_r    <= vlp_pg_cur;
    vlp_n_r         <= s3_low_r;
    vlp_n_good_r    <= s3_lgood && po_15_14_f && po_15_16_f;
   end

   // Spatial ELA shift-register valid flags (resettable on f_clear_r)
   if (t == 4'd0) begin
    logic signed [12:0] rx;
    rx = next_x + 13'sd1;
    sp_dn_ok <= {sp_dn_ok[1:0], yc_q[39] && (rx >= 13'sd0) && (rx < WIDTH)};
   end else if (t == 4'd11) begin
    logic signed [12:0] rx;
    rx = next_x + 13'sd2;
    sp_up_ok <= {sp_up_ok[1:0], yc_q[39] && (rx >= 13'sd0) && (rx < WIDTH)};
   end

   // DOC 1-sided film-cadence EMA update (pipelined: click latch @ t == 1, abs/clamp @ t == 2, EMA @ t == 3)
   if (t == 4'd1) begin
    doc_click_d1_r <= orig_x_r[25] || shallow_click_r;
   end else if (t == 4'd2) begin
    doc_ema_upd_r <= 1'b0;
    if (cur_in_ap_r) begin
     if (doc_click_d1_r) begin
      doc_cooldown <= 3'd4;
     end else if (doc_cooldown != 3'd0) begin
      doc_cooldown <= doc_cooldown - 3'd1;
     end else if (low0_x_r[21] && low5_x_r[21] && low6_x_r[21] && !drep_x_r[2] && !drep_x_r[3]) begin
      logic up, un;
      logic [7:0] bema, dp8, dn8;
      logic [2:0] w1n;
      logic signed [17:0] dps, dns;
      logic [17:0] dpa, dna;
      // Require strict 1-sided film-cadence asymmetry: one temporal side locked (< 2 IRE)
      // while the opposite side is clearly moving (>= 3 IRE and >= +2 IRE above locked side).
      // Prevents flat sky/dark regions (both EMAs ~0) from coin-flipping onto a stale field!
      up   = (doc_ema_p < 8'd64) && (doc_ema_n >= 8'd96) && (doc_ema_n >= (doc_ema_p + 8'd64));
      un   = (doc_ema_n < 8'd64) && (doc_ema_p >= 8'd96) && (doc_ema_p >= (doc_ema_n + 8'd64));
      bema = up ? doc_ema_p : doc_ema_n;
      if (!(up || un))        w1n = 3'd0;
      else if (bema <= 8'd32) w1n = 3'd4;
      else if (bema <= 8'd44) w1n = 3'd3;
      else if (bema <= 8'd56) w1n = 3'd2;
      else                    w1n = 3'd1;
      for (int j = 3; j > 0; j--) doc_1s_d[j] <= doc_1s_d[j-1];
      doc_1s_d[0] <= {up, un, w1n};
      dps = 18'($signed(low0_x_r[20:4])) - 18'($signed(low5_x_r[20:4]));
      dns = 18'($signed(low0_x_r[20:4])) - 18'($signed(low6_x_r[20:4]));
      dpa = dps[17] ? 18'(-dps) : dps;
      dna = dns[17] ? 18'(-dns) : dns;
      dp8 = (dpa >= 18'd255) ? 8'd255 : dpa[7:0];
      dn8 = (dna >= 18'd255) ? 8'd255 : dna[7:0];
      doc_dp8_r     <= dp8;
      doc_dn8_r     <= dn8;
      doc_ema_upd_r <= 1'b1;
     end
    end
   end else if (t == 4'd3 && doc_ema_upd_r) begin
    if (doc_clean_cnt == 4'd0) begin
     doc_ema_p <= doc_dp8_r; doc_ema_n <= doc_dn8_r;
    end else begin
     doc_ema_p <= 8'($signed({2'b00, doc_ema_p}) + (($signed({2'b00, doc_dp8_r}) - $signed({2'b00, doc_ema_p})) >>> 5));
     doc_ema_n <= 8'($signed({2'b00, doc_ema_n}) + (($signed({2'b00, doc_dn8_r}) - $signed({2'b00, doc_ema_n})) >>> 5));
    end
    if (doc_clean_cnt < 4'd8) doc_clean_cnt <= doc_clean_cnt + 4'd1;
    doc_ema_upd_r <= 1'b0;
   end

   // Candidate & output valid flags
   c1_v       <= (t <= 4'd7) && (cur_x >= -13'sd2) && (cur_x < WIDTH);
   c1_diff_we <= (t <= 4'd7) && (cur_x >= -13'sd2) && (cur_x < WIDTH);
   c2_v       <= c1_v;
   c2_diff_we <= c1_diff_we;
   c3_v       <= c2_v && (cur_x >= 13'sd0);
   c4_v       <= c3_v;
   c5_v       <= c4_v;
   if (t == 4'd11) begin
    p1_valid_r <= c4_v && (c4_k == 3'd7);
    p2_valid_r <= p1_valid_r;
   end
   if (t == 4'd1) out_v_f <= p2_valid_r;
  end
 end

 // ==========================================================================
 // 80 MHz core-domain state machine & lossless skid output bridge
 // ==========================================================================
 wire out_fire = out_reg_v && out_ready;
 wire new_out  = busy && f_en && (f_micro == 2'd3) && out_v_f;

 always_ff @(posedge clk) begin
  if (local_reset) begin
   busy <= !reset; feeding <= !reset; column <= 12'd0; micro <= 2'd0;
   done <= 1'b0; elapsed_clocks <= 32'd0;
   out_reg_v <= 1'b0; out_reg_y <= 26'sd0; out_reg_c <= 25'sd0; out_reg_good <= 1'b0;
   out_reg_pixel <= 10'd0; out_reg_dec <= 85'd0; out_reg_hd <= 7'sd0;
   out_reg_doc_temp <= 1'b0; out_reg_doc_spat <= 1'b0;
   f_clear <= 1'b1; f_en <= 1'b0; f_micro <= 2'd0;
   po_2_1   <= phase_opp_f(row_phase_good[2],  row_phase_good[1],  row_vswitch[2],  row_vswitch[1],  row_phase[2],  row_phase[1]);
   po_2_3   <= phase_opp_f(row_phase_good[2],  row_phase_good[3],  row_vswitch[2],  row_vswitch[3],  row_phase[2],  row_phase[3]);
   po_2_6   <= phase_opp_f(row_phase_good[2],  row_phase_good[6],  row_vswitch[2],  row_vswitch[6],  row_phase[2],  row_phase[6]);
   po_2_9   <= phase_opp_f(row_phase_good[2],  row_phase_good[9],  row_vswitch[2],  row_vswitch[9],  row_phase[2],  row_phase[9]);
   po_2_12  <= phase_opp_f(row_phase_good[2],  row_phase_good[12], row_vswitch[2],  row_vswitch[12], row_phase[2],  row_phase[12]);
   po_2_15  <= phase_opp_f(row_phase_good[2],  row_phase_good[15], row_vswitch[2],  row_vswitch[15], row_phase[2],  row_phase[15]);
   ps_2_6   <= phase_same_f(row_phase_good[2], row_phase_good[6],  row_vswitch[2],  row_vswitch[6],  row_phase[2],  row_phase[6]);
   ps_2_9   <= phase_same_f(row_phase_good[2], row_phase_good[9],  row_vswitch[2],  row_vswitch[9],  row_phase[2],  row_phase[9]);
   ps_2_12  <= phase_same_f(row_phase_good[2], row_phase_good[12], row_vswitch[2],  row_vswitch[12], row_phase[2],  row_phase[12]);
   ps_2_15  <= phase_same_f(row_phase_good[2], row_phase_good[15], row_vswitch[2],  row_vswitch[15], row_phase[2],  row_phase[15]);
   po_12_11 <= phase_opp_f(row_phase_good[12], row_phase_good[11], row_vswitch[12], row_vswitch[11], row_phase[12], row_phase[11]);
   po_12_13 <= phase_opp_f(row_phase_good[12], row_phase_good[13], row_vswitch[12], row_vswitch[13], row_phase[12], row_phase[13]);
   po_15_14 <= phase_opp_f(row_phase_good[15], row_phase_good[14], row_vswitch[15], row_vswitch[14], row_phase[15], row_phase[14]);
   po_15_16 <= phase_opp_f(row_phase_good[15], row_phase_good[16], row_vswitch[15], row_vswitch[16], row_phase[15], row_phase[16]);
   pair_phase_ok_r <= phase_opp_f(row_phase_good[2], row_phase_good[12], row_vswitch[2], row_vswitch[12], row_phase[2], row_phase[12]) &&
                      phase_opp_f(row_phase_good[2], row_phase_good[15], row_vswitch[2], row_vswitch[15], row_phase[2], row_phase[15]);
   ref_phase_s <= {
    phase_opp_f(row_phase_good[2], row_phase_good[15], row_vswitch[2], row_vswitch[15], row_phase[2], row_phase[15]),
    phase_opp_f(row_phase_good[2], row_phase_good[12], row_vswitch[2], row_vswitch[12], row_phase[2], row_phase[12]),
    phase_opp_f(row_phase_good[2], row_phase_good[9],  row_vswitch[2], row_vswitch[9],  row_phase[2], row_phase[9]),
    phase_opp_f(row_phase_good[2], row_phase_good[6],  row_vswitch[2], row_vswitch[6],  row_phase[2], row_phase[6]),
    phase_opp_f(row_phase_good[2], row_phase_good[3],  row_vswitch[2], row_vswitch[3],  row_phase[2], row_phase[3]),
    phase_opp_f(row_phase_good[2], row_phase_good[1],  row_vswitch[2], row_vswitch[1],  row_phase[2], row_phase[1]),
    1'b1
   };
   row_valid_r       <= row_valid;
   scene_pair_good_r <= scene_pair_good;
   dup_prev_r        <= dup_prev;
   dup_next_r        <= dup_next;
   doc_mode_r        <= doc_mode;
  end else begin
   done <= 1'b0;
   if (busy) elapsed_clocks <= elapsed_clocks + 32'd1;
   f_clear <= 1'b0;

   if (advance && feeding) begin
    micro <= micro + 2'd1;
    if (micro == 2'd3) begin
     column <= column + 12'd1;
     if (column == 12'(WIDTH + 14)) feeding <= 1'b0;
    end
    f_en    <= 1'b1;
    f_micro <= micro;
   end else begin
    f_en <= 1'b0;
   end

   if (new_out) begin
    // synthesis translate_off
    assert (!out_reg_v || out_fire) else $fatal(1, "comb3d_board_line: new_out while out_reg stalled");
    // synthesis translate_on
    out_reg_v <= 1'b1; out_reg_y <= out_y_f; out_reg_c <= out_c_f; out_reg_good <= out_good_f;
    out_reg_pixel <= out_pixel_f; out_reg_dec <= out_dec_f; out_reg_hd <= out_hd_f;
    out_reg_doc_temp <= out_doc_temp_f; out_reg_doc_spat <= out_doc_spat_f;
   end else if (out_fire) begin
    out_reg_v <= 1'b0;
   end

   if (out_fire && out_reg_pixel == 10'(WIDTH - 1)) begin
    busy <= 1'b0; feeding <= 1'b0; done <= 1'b1; f_en <= 1'b0;
   end
  end
 end
endmodule
