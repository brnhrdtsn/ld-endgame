`timescale 1ns/1ps
// Self-checking testbench for yiq_dnr_csr + ntsc_yiq_dnr_preview:
//  1) CSR signature (0x444E), key-guarded writes, async 100MHz<->80MHz CDC & readback
//  2) Full 3-row rolling window + top/bottom edge replication + left/right clamping
//  3) Bit-exact match against integer Q4 reference model across:
//       - Bypass (Y=0, C=0)
//       - Sharp 75% SMPTE color bars at Med (Y=2, C=2): 0 LSB bleed/ringing!
//       - Noisy dark shadow patch: Y-only (2,0), C-only (0,2), Med (2,2), High (3,3)
//  4) Invalid-sample gating (luma_good=0 / colour_good=0)
//  5) Random out_ready backpressure & truncated-field pre-flush & field-boundary switch
module tb_yiq_shadow_dnr;
 logic bus_clk = 0, clk = 0, fast_clk = 0;
 always #5.00 bus_clk = ~bus_clk; // 100 MHz
 always begin
  #2.083 fast_clk = ~fast_clk;
  #2.083 fast_clk = ~fast_clk;
  #2.084 fast_clk = ~fast_clk; clk = ~clk;
 end // 80 MHz / 240 MHz 1:3 phase-aligned

 logic bus_reset = 1, reset = 1;
 logic csr_read = 0, csr_write = 0;
 logic [31:0] csr_wdata = 0;
 logic [3:0] csr_be = 4'hF;
 wire [31:0] csr_rdata;
 wire [1:0] dnr_y_req, dnr_c_req, dehalo_req, dnr_y_app, dnr_c_app, dehalo_app;
 wire rf_mtf_req, ire0_req, ire0_app;

 yiq_dnr_csr u_csr(
  .bus_clk, .bus_reset, .core_clk(clk), .core_reset(reset),
  .read(csr_read), .write(csr_write), .writedata(csr_wdata), .byteenable(csr_be),
  .readdata(csr_rdata),
  .y_requested(dnr_y_req), .c_requested(dnr_c_req), .dehalo_requested(dehalo_req),
  .rf_mtf_requested(rf_mtf_req), .ire0_requested(ire0_req),
  .y_applied(dnr_y_app), .c_applied(dnr_c_app), .dehalo_applied(dehalo_app),
  .rf_mtf_applied(rf_mtf_req), .ire0_applied(ire0_app)
 );

 logic setup_75 = 1;
 logic in_valid = 0;
 wire in_ready;
 logic signed [26:0] in_y_iq = 0, in_i_iq = 0, in_q_iq = 0;
 logic in_luma_good = 1, in_good = 1, in_field_known = 1, in_parity = 0;
 logic [63:0] in_field_start = 64'd100, in_line_index = 64'd0;
 logic [8:0] in_slot = 9'd21;
 logic [9:0] in_pixel = 10'd0;

 wire out_valid;
 logic out_ready = 1;
 wire [23:0] out_rgb;
 wire out_good, out_colour_good, out_parity;
 wire [63:0] out_field_start, out_line_index;
 wire [9:0] out_x;
 wire [8:0] out_y;
 wire line_rejected, drain_idle;
 int overlap_accepts = 0;

 ntsc_yiq_dnr_preview dut(
  .clk, .fast_clk, .reset, .setup_75,
  .dnr_y_mode(dnr_y_req), .dnr_c_mode(dnr_c_req), .dehalo_mode(dehalo_req),
  .dnr_y_applied(dnr_y_app), .dnr_c_applied(dnr_c_app), .dehalo_applied(dehalo_app),
  .ire0_applied(ire0_app),
  .in_valid, .in_ready,
  .in_y_iq, .in_i_iq, .in_q_iq,
  .in_luma_good, .in_good, .in_field_known, .in_parity,
  .in_field_start, .in_line_index, .in_slot, .in_pixel,
  .out_valid, .out_ready,
  .out_rgb, .out_good, .out_colour_good, .out_parity,
  .out_field_start, .out_line_index, .out_x, .out_y,
  .line_rejected, .drain_idle
 );

 always @(posedge clk) begin
  if (!reset && in_valid && in_ready && dut.emit_busy)
   overlap_accepts <= overlap_accepts + 1;
 end

 // -------------------------------------------------------------------------
 // Bit-exact reference model (matches RTL integer arithmetic 1:1)
 // -------------------------------------------------------------------------
 localparam int MAX_ROWS = 8;
 int ref_y [0:MAX_ROWS-1][0:796];
 int ref_i [0:MAX_ROWS-1][0:796];
 int ref_q [0:MAX_ROWS-1][0:796];
 int yh_ref [0:MAX_ROWS-1][0:796];
 int y_b5_ref [0:MAX_ROWS-1][0:799];
 int p4_plat_ref [0:MAX_ROWS-1][0:799];
 int p4_spr_ref [0:MAX_ROWS-1][0:799];
 int iir_i [0:MAX_ROWS-1][0:796];
 int iir_q [0:MAX_ROWS-1][0:796];
 bit ref_lg [0:MAX_ROWS-1][0:796];
 bit ref_cg [0:MAX_ROWS-1][0:796];
 logic [23:0] got_rgb [0:MAX_ROWS-1][0:799];
 bit got_seen [0:MAX_ROWS-1][0:799];
 int got_count;

 function automatic int iabs(input int v);
  iabs = (v < 0) ? -v : v;
 endfunction

 function automatic int iclamp(input int v, input int lo, input int hi);
  if (v < lo) iclamp = lo;
  else if (v > hi) iclamp = hi;
  else iclamp = v;
 endfunction

 function automatic int recip_ref(input int den);
  int idx;
  idx = den >> 1;
  if (idx <= 0) recip_ref = 0;
  else recip_ref = iclamp((65536 + idx) / (2 * idx + 1), 0, 1023);
 endfunction

 function automatic int bayer4x4_ref(input int y2, input int x2);
  case ({y2[1:0], x2[1:0]})
   4'h0: bayer4x4_ref = 0;  4'h1: bayer4x4_ref = 8;  4'h2: bayer4x4_ref = 2;  4'h3: bayer4x4_ref = 10;
   4'h4: bayer4x4_ref = 12; 4'h5: bayer4x4_ref = 4;  4'h6: bayer4x4_ref = 14; 4'h7: bayer4x4_ref = 6;
   4'h8: bayer4x4_ref = 3;  4'h9: bayer4x4_ref = 11; 4'hA: bayer4x4_ref = 1;  4'hB: bayer4x4_ref = 9;
   4'hC: bayer4x4_ref = 15; 4'hD: bayer4x4_ref = 7;  4'hE: bayer4x4_ref = 13; default: bayer4x4_ref = 5;
  endcase
 endfunction

 function automatic int iir_step_q8_ref(input int st, input int tgt, input int a);
  int d, prod, res;
  d = tgt - st;
  prod = d * a;
  res = st + ((prod + 8) >>> 4);
  return iclamp(res, -32768, 32767);
 endfunction

 function automatic int q8_to_q5_ref(input int v);
  return iclamp((v + 4) >>> 3, -4096, 4095);
 endfunction

 function automatic int blend_q5_ref(input int b, input int t, input int bl);
  int d, res;
  d = t - b;
  res = b + ((d * bl + 8) >>> 4);
  return iclamp(res, -4096, 4095);
 endfunction

 task automatic compute_iir_ref(input int nrows, input int ym, input int cm);
  int a_c, tc_c, ty_c, bl_c, av_c;
  int ef_i [0:796], ef_q [0:796];
  int v_y [0:796], v_i [0:796], v_q [0:796];
  bit v_lg [0:796], v_cg [0:796];
  case (cm)
   1: begin a_c = 3; tc_c = 64;  ty_c = 72; bl_c = 10; av_c = 8; end
   2: begin a_c = 2; tc_c = 88;  ty_c = 80; bl_c = 14; av_c = 6; end
   3: begin a_c = 1; tc_c = 120; ty_c = 96; bl_c = 16; av_c = 4; end
   default: begin a_c = 0; tc_c = 0; ty_c = 0; bl_c = 0; av_c = 16; end
  endcase

  // 1) Shadow-Adaptive 2-Pass Zero-Phase 2D Chroma IIR + 7-tap B5 Y_hi splitter
  for (int r = 0; r < nrows; r++) begin
   for (int x = 0; x < 797; x++) begin
    int ys0, ys1, ys2, ys3, ys4, ys5, ys6, yl_sum, yl_q4;
    ys0 = ref_y[r][iclamp(x - 3, 0, 796)];
    ys1 = ref_y[r][iclamp(x - 2, 0, 796)];
    ys2 = ref_y[r][iclamp(x - 1, 0, 796)];
    ys3 = ref_y[r][x];
    ys4 = ref_y[r][iclamp(x + 1, 0, 796)];
    ys5 = ref_y[r][iclamp(x + 2, 0, 796)];
    ys6 = ref_y[r][iclamp(x + 3, 0, 796)];
    yl_sum = 12 * ys3 + 9 * (ys2 + ys4) + 2 * (ys1 + ys5) - (ys0 + ys6) + 16;
    yl_q4  = yl_sum >>> 5;
    yh_ref[r][x] = iclamp(ys3 - yl_q4, -512, 511);
   end

   if (cm == 0) begin
    for (int x = 0; x < 797; x++) begin
     iir_i[r][x] = ref_i[r][x];
     iir_q[r][x] = ref_q[r][x];
    end
   end else begin
    int fi, fq, bi, bq, py;
    bit plg, pcg;
    // Forward pass (0 -> 796)
    for (int x = 0; x < 797; x++) begin
     int ry, ri, rq;
     bit rlg, rcg;
     ry = ref_y[r][x]; ri = ref_i[r][x]; rq = ref_q[r][x];
     rlg = ref_lg[r][x]; rcg = ref_cg[r][x];
     if (x == 0) begin
      fi = ri * 16; fq = rq * 16;
     end else begin
      int fi4, fq4, dyf, dcf, tc_eff;
      bit okc;
      fi4 = (fi + 8) >>> 4; fq4 = (fq + 8) >>> 4;
      dyf = iabs(ry - py);
      dcf = iabs(ri - fi4) + iabs(rq - fq4);
      tc_eff = (ry < 640) ? (tc_c + (tc_c >> 1)) : tc_c;
      okc = rlg && rcg && plg && pcg && (dyf <= ty_c) && (dcf <= tc_eff);
      fi  = okc ? iir_step_q8_ref(fi, ri * 16, a_c) : (ri * 16);
      fq  = okc ? iir_step_q8_ref(fq, rq * 16, a_c) : (rq * 16);
     end
     py = ry; plg = rlg; pcg = rcg;
     ef_i[x] = q8_to_q5_ref(fi);
     ef_q[x] = q8_to_q5_ref(fq);
    end
    // Backward + symmetric + vertical pass (796 -> 0)
    for (int x = 796; x >= 0; x--) begin
     int ry, ri, rq, ebi, ebq, si, sq, ih, qh, iv, qv;
     bit rlg, rcg;
     ry = ref_y[r][x]; ri = ref_i[r][x]; rq = ref_q[r][x];
     rlg = ref_lg[r][x]; rcg = ref_cg[r][x];
     if (x == 796) begin
      bi = ri * 16; bq = rq * 16;
     end else begin
      int bi4, bq4, dyb, dcb, tc_eff;
      bit okc;
      bi4 = (bi + 8) >>> 4; bq4 = (bq + 8) >>> 4;
      dyb = iabs(ry - py);
      dcb = iabs(ri - bi4) + iabs(rq - bq4);
      tc_eff = (ry < 640) ? (tc_c + (tc_c >> 1)) : tc_c;
      okc = rlg && rcg && plg && pcg && (dyb <= ty_c) && (dcb <= tc_eff);
      bi  = okc ? iir_step_q8_ref(bi, ri * 16, a_c) : (ri * 16);
      bq  = okc ? iir_step_q8_ref(bq, rq * 16, a_c) : (rq * 16);
     end
     py = ry; plg = rlg; pcg = rcg;
     ebi = q8_to_q5_ref(bi); ebq = q8_to_q5_ref(bq);
     si = (ef_i[x] + ebi + 1) >>> 1;
     sq = (ef_q[x] + ebq + 1) >>> 1;
     if (rlg && rcg) begin
      ih = blend_q5_ref(ri * 2, si, bl_c);
      qh = blend_q5_ref(rq * 2, sq, bl_c);
     end else begin
      ih = ri * 2; qh = rq * 2;
     end
     if (!rlg || !rcg || r == 0 || !v_lg[x] || !v_cg[x]) begin
      iv = ih; qv = qh;
     end else begin
      int dyv, dcv, tc_eff;
      bit okv;
      dyv = iabs(ry - v_y[x]);
      dcv = iabs((ih >>> 1) - (v_i[x] >>> 1)) + iabs((qh >>> 1) - (v_q[x] >>> 1));
      tc_eff = (ry < 640) ? (tc_c + (tc_c >> 1)) : tc_c;
      okv = (dyv <= ty_c) && (dcv <= tc_eff);
      iv = okv ? blend_q5_ref(v_i[x], ih, av_c) : ih;
      qv = okv ? blend_q5_ref(v_q[x], qh, av_c) : qh;
     end
     iir_i[r][x] = iclamp((iv + 1) >>> 1, -2048, 2047);
     iir_q[r][x] = iclamp((qv + 1) >>> 1, -2048, 2047);
     v_lg[x] = rlg; v_cg[x] = rcg; v_y[x] = ry; v_i[x] = iv; v_q[x] = qv;
    end
   end
  end

  // 2) Zero-Mean B5 f^2-Subband Wiener Luma + C3v2 4-px plateau precompute (nrows <= 5 -> sig2_h0_q8 = 64)
  for (int r = 0; r < nrows; r++) begin
   int r_top, r_bot;
   r_top = (r == 0) ? 0 : (r - 1);
   r_bot = (r == nrows - 1) ? (nrows - 1) : (r + 1);
   for (int x = 0; x < 800; x++) begin
    int cx, c_y, y_use, v0, v1, v2, v3, hi, lo;
    cx  = (x > 796) ? 796 : x;
    c_y = ref_y[r][cx];
    if (ym == 0 || !ref_lg[r][cx]) begin
     y_use = c_y;
    end else begin
     int yh_c, b5_tot, v_loc, n2_base, diff_vn, vsh, vnorm9, inv, diff_sh, g_p, gq8, yh_cl;
     bit high_snr;
     logic [18:0] vloc19;
     yh_c   = yh_ref[r][cx];
     b5_tot = 0;
     for (int ri = 0; ri < 3; ri++) begin
      int rr = (ri == 0) ? r_top : ((ri == 1) ? r : r_bot);
      for (int dx = -2; dx <= 2; dx++) begin
       int nx = iclamp(cx + dx, 0, 796);
       int w  = (rr == r && dx == 0) ? yh_c : (ref_lg[rr][nx] ? yh_ref[rr][nx] : yh_c);
       b5_tot += w * w;
      end
     end
     v_loc    = (b5_tot * 17 + 128) >> 8;
     vloc19   = v_loc[18:0];
     n2_base  = (ym == 1) ? 80 : ((ym == 2) ? 128 : 288);
     diff_vn  = (v_loc > n2_base) ? (v_loc - n2_base) : 0;
     high_snr = (v_loc >= (n2_base << 3));
     if      (vloc19[18]) begin vsh = 9; vnorm9 = vloc19[18:10]; end
     else if (vloc19[17]) begin vsh = 8; vnorm9 = vloc19[17:9];  end
     else if (vloc19[16]) begin vsh = 7; vnorm9 = vloc19[16:8];  end
     else if (vloc19[15]) begin vsh = 6; vnorm9 = vloc19[15:7];  end
     else if (vloc19[14]) begin vsh = 5; vnorm9 = vloc19[14:6];  end
     else if (vloc19[13]) begin vsh = 4; vnorm9 = vloc19[13:5];  end
     else if (vloc19[12]) begin vsh = 3; vnorm9 = vloc19[12:4];  end
     else if (vloc19[11]) begin vsh = 2; vnorm9 = vloc19[11:3];  end
     else if (vloc19[10]) begin vsh = 1; vnorm9 = vloc19[10:2];  end
     else                 begin vsh = 0; vnorm9 = vloc19[9:1];   end
     inv     = recip_ref(vnorm9 << 1);
     diff_sh = (diff_vn >> vsh) & 1023;
     g_p     = diff_sh * inv;
     if (v_loc < 2 || diff_vn == 0)         gq8 = 0;
     else if (high_snr || (g_p >> 8) >= 256) gq8 = 256;
     else                                   gq8 = (g_p >> 8) & 511;
     yh_cl = (yh_c * gq8 + 128) >>> 8;
     y_use = iclamp(c_y + (yh_cl - yh_c), -2048, 2047);
    end
    y_b5_ref[r][x] = y_use;
    v0 = y_b5_ref[r][iclamp(x - 3, 0, 799)];
    v1 = y_b5_ref[r][iclamp(x - 2, 0, 799)];
    v2 = y_b5_ref[r][iclamp(x - 1, 0, 799)];
    v3 = y_use;
    p4_plat_ref[r][x] = (v0 + v1 + v2 + v3 + 2) >>> 2;
    hi = v0; if (v1 > hi) hi = v1; if (v2 > hi) hi = v2; if (v3 > hi) hi = v3;
    lo = v0; if (v1 < lo) lo = v1; if (v2 < lo) lo = v2; if (v3 < lo) lo = v3;
    p4_spr_ref[r][x] = iclamp(hi - lo, 0, 255);
   end
  end
 endtask

 function automatic int c3v2_dehalo_ref(input int r, input int x, input int dm);
  int cx, cy, ym4, ym1, yp1, yp4;
  int c1_pl, c1_pr, c1_sl, c1_sr, c2_pl, c2_pr, c2_sl, c2_sr;
  int gd, sr, sl, ghere, astep_r, astep_l;
  int ps1, ov1, ap1, aov1, ps2, ov2, ap2, aov2;
  int str5, cap_q4, lim1, m1, c1_mag, lim2, m2, c2_mag;
  int best_mag, best_ap, max_st, m_att;
  bit ok1, ok2, best_neg, is_mono;
  if (dm == 0) return 0;
  cx = (x > 796) ? 796 : x;
  cy = y_b5_ref[r][x];
  case (dm)
   1: begin str5 = 9;  cap_q4 = 256; end
   2: begin str5 = 13; cap_q4 = 352; end
   default: begin str5 = 15; cap_q4 = 448; end
  endcase
  begin
   int xm5, xm4, xm1, xp1, xp4, xp6, xp8;
   xm5 = iclamp(x - 5, 0, 799); xm4 = iclamp(x - 4, 0, 799);
   xm1 = iclamp(x - 1, 0, 799); xp1 = iclamp(x + 1, 0, 799);
   xp4 = iclamp(x + 4, 0, 799); xp6 = iclamp(x + 6, 0, 799); xp8 = iclamp(x + 8, 0, 799);
   ym4   = ref_lg[r][(xm4 > 796) ? 796 : xm4] ? y_b5_ref[r][xm4]    : cy;
   ym1   = ref_lg[r][(xm1 > 796) ? 796 : xm1] ? y_b5_ref[r][xm1]    : cy;
   yp1   = ref_lg[r][(xp1 > 796) ? 796 : xp1] ? y_b5_ref[r][xp1]    : cy;
   yp4   = ref_lg[r][(xp4 > 796) ? 796 : xp4] ? y_b5_ref[r][xp4]    : cy;
   c1_pl = ref_lg[r][(xm4 > 796) ? 796 : xm4] ? p4_plat_ref[r][xm4] : cy;
   c1_sl = ref_lg[r][(xm4 > 796) ? 796 : xm4] ? p4_spr_ref[r][xm4]  : 255;
   c1_pr = ref_lg[r][(xp8 > 796) ? 796 : xp8] ? p4_plat_ref[r][xp8] : cy;
   c1_sr = ref_lg[r][(xp8 > 796) ? 796 : xp8] ? p4_spr_ref[r][xp8]  : 255;
   c2_pl = ref_lg[r][(xm5 > 796) ? 796 : xm5] ? p4_plat_ref[r][xm5] : cy;
   c2_sl = ref_lg[r][(xm5 > 796) ? 796 : xm5] ? p4_spr_ref[r][xm5]  : 255;
   c2_pr = ref_lg[r][(xp6 > 796) ? 796 : xp6] ? p4_plat_ref[r][xp6] : cy;
   c2_sr = ref_lg[r][(xp6 > 796) ? 796 : xp6] ? p4_spr_ref[r][xp6]  : 255;
  end
  gd = yp1 - ym1; sr = yp4 - yp1; sl = ym1 - ym4;
  ghere = iabs(gd) >> 1; astep_r = iabs(sr); astep_l = iabs(sl);

  ps1 = c1_pr - c1_pl; ap1 = iabs(ps1); ov1 = cy - c1_pl; aov1 = iabs(ov1);
  ok1 = (astep_r > 192) && ((ps1 < 0) == (sr < 0)) && (ps1 != 0) &&
        (ap1 * 8 > astep_r * 5) && (c1_sl * 4 < ap1) && (c1_sr * 4 < ap1) &&
        ((ps1 < 0 && ov1 > 6) || (ps1 > 0 && ov1 < -6));
  lim1 = (ap1 * 7) >> 4;
  m1   = (aov1 < lim1) ? aov1 : lim1;
  c1_mag = ok1 ? ((((m1 > cap_q4) ? cap_q4 : m1) * str5 + 8) >> 4) : 0;

  ps2 = c2_pr - c2_pl; ap2 = iabs(ps2); ov2 = cy - c2_pr; aov2 = iabs(ov2);
  ok2 = (astep_l > 192) && ((ps2 < 0) == (sl < 0)) && (ps2 != 0) &&
        (ap2 * 8 > astep_l * 5) && (c2_sl * 4 < ap2) && (c2_sr * 4 < ap2) &&
        ((ps2 > 0 && ov2 > 6) || (ps2 < 0 && ov2 < -6));
  lim2 = (ap2 * 7) >> 4;
  m2   = (aov2 < lim2) ? aov2 : lim2;
  c2_mag = ok2 ? ((((m2 > cap_q4) ? cap_q4 : m2) * str5 + 8) >> 4) : 0;

  if (c2_mag > c1_mag) begin
   best_mag = c2_mag; best_neg = !(ov2 < 0); best_ap = ap2;
  end else begin
   best_mag = c1_mag; best_neg = !(ov1 < 0); best_ap = ap1;
  end
  is_mono = (((cy - ym1) < 0) == ((yp1 - cy) < 0)) && (cy != ym1) && (yp1 != cy);
  max_st  = (astep_r > astep_l) ? astep_r : astep_l;
  if (best_ap > max_st) max_st = best_ap;
  m_att   = (is_mono && (ghere * 8 > max_st * 3)) ? (best_mag >> 2) : best_mag;
  return best_neg ? -m_att : m_att;
 endfunction

 function automatic logic [23:0] expected_pixel_dh(
  input int nrows, input int r, input int x,
  input int ym, input int cm, input int dm, input bit s75, input int slot_num
 );
  int cx, yf, if_, qf;
  bit c_lg, c_cg;
  int cY, cRI, cRQ, cGI, cGQ, cBI, cBQ;
  int R8, G8, B8;

  cx   = (x > 796) ? 796 : x;
  c_lg = ref_lg[r][cx];
  c_cg = ref_cg[r][cx];
  if (!c_lg) return 24'd0;

  yf  = (ym == 0 && dm == 0) ? ref_y[r][cx]
                             : iclamp(y_b5_ref[r][x] + c3v2_dehalo_ref(r, x, dm), -2048, 2047);
  if_ = (cm != 0) ? iir_i[r][cx] : ref_i[r][cx];
  qf  = (cm != 0) ? iir_q[r][cx] : ref_q[r][cx];

  if (cm >= 2 && c_lg && c_cg) begin
   int cm_v, ud4, cs4, uc4, att4, keep5;
   cm_v = iabs(if_) + iabs(qf);
   if (yf < 224 && cm_v < 56) begin
    ud4   = iclamp((224 - yf) >>> 3, 0, 16);
    cs4   = iclamp((56 - cm_v) >>> 1, 0, 16);
    uc4   = (ud4 * cs4 + 8) >> 4;
    att4  = (cm == 3) ? ((uc4 >> 1) + (uc4 >> 3)) : (uc4 >> 1);
    keep5 = 16 - att4;
    if_   = (if_ * keep5 + 8) >>> 4;
    qf    = (qf  * keep5 + 8) >>> 4;
   end
  end

  if (s75) begin
   cY = 2823; cRI = 2700; cRQ = 1753; cGI = -769; cGQ = -1826; cBI = -3119; cBQ = 4802;
  end else begin
   cY = 2611; cRI = 2497; cRQ = 1621; cGI = -712; cGQ = -1689; cBI = -2885; cBQ = 4442;
  end
  begin
   int dth;
   dth = 512 + 1024 * bayer4x4_ref(((~slot_num) & 1) << 1, x & 3);
   R8 = iclamp((yf * cY + if_ * cRI + qf * cRQ + dth) >>> 14, 0, 255);
   G8 = iclamp((yf * cY + if_ * cGI + qf * cGQ + dth) >>> 14, 0, 255);
   B8 = iclamp((yf * cY + if_ * cBI + qf * cBQ + dth) >>> 14, 0, 255);
  end
  expected_pixel_dh = {R8[7:0], G8[7:0], B8[7:0]};
 endfunction

 function automatic logic [23:0] expected_pixel(
  input int nrows, input int r, input int x,
  input int ym, input int cm, input bit s75, input int slot_num
 );
  expected_pixel = expected_pixel_dh(nrows, r, x, ym, cm, 0, s75, slot_num);
 endfunction

 // Capture output pixels automatically
 int base_slot = 21;
 always @(posedge clk) begin
  if (!reset && out_valid && out_ready) begin
   int row_idx;
   row_idx = (out_y >> 1) - (base_slot - 21);
   if (row_idx >= 0 && row_idx < MAX_ROWS && out_x < 800) begin
    got_rgb[row_idx][out_x] <= out_rgb;
    got_seen[row_idx][out_x] <= 1'b1;
    got_count <= got_count + 1;
   end
  end
 end

 task automatic csr_write_reg(input logic [31:0] val);
  @(posedge bus_clk);
  csr_write <= 1'b1;
  csr_read <= 1'b0;
  csr_wdata <= val;
  csr_be <= 4'hF;
  @(posedge bus_clk);
  csr_write <= 1'b0;
 endtask

 task automatic set_dnr_modes(input logic [1:0] ym, input logic [1:0] cm, input logic [1:0] dm = 2'd0);
  csr_write_reg({16'h444E, 1'b0, ~setup_75, 4'd0, dm, 4'd0, cm, ym});
  // Wait for CDC + 4-cycle core stability filter + echo back
  repeat (20) @(posedge bus_clk);
  if (dnr_y_req !== ym || dnr_c_req !== cm || dehalo_req !== dm)
   $fatal(1, "CSR CDC mismatch: got y=%0d c=%0d dh=%0d, expected y=%0d c=%0d dh=%0d",
          dnr_y_req, dnr_c_req, dehalo_req, ym, cm, dm);
  if (csr_rdata[31:16] !== 16'h444E || csr_rdata[3:0] !== {cm, ym} || csr_rdata[9:8] !== dm)
   $fatal(1, "CSR readback mismatch: got %08x", csr_rdata);
 endtask

 task automatic send_line(
  input int row_idx, input logic [8:0] slot, input logic [63:0] field_id,
  input bit rand_stall
 );
  for (int px = 0; px < 910; px++) begin
   in_valid <= 1'b1;
   in_slot <= slot;
   in_pixel <= px[9:0];
   in_field_start <= field_id;
   in_line_index <= 64'(slot);
   in_field_known <= 1'b1;
   in_parity <= 1'b0;
   if (px >= 113) begin
    in_y_iq <= 27'(ref_y[row_idx][px - 113]) <<< 8;
    in_i_iq <= 27'(ref_i[row_idx][px - 113]) <<< 8;
    in_q_iq <= 27'(ref_q[row_idx][px - 113]) <<< 8;
    in_luma_good <= ref_lg[row_idx][px - 113];
    in_good <= ref_cg[row_idx][px - 113];
   end else begin
    in_y_iq <= 27'sd0; in_i_iq <= 27'sd0; in_q_iq <= 27'sd0;
    in_luma_good <= 1'b1; in_good <= 1'b1;
   end
   do begin
    if (rand_stall) out_ready <= ($urandom % 3 != 0);
    else out_ready <= 1'b1;
    @(posedge clk);
   end while (!in_ready);
  end
  in_valid <= 1'b0;
  out_ready <= 1'b1;
 endtask

 task automatic run_case(
  input string name,
  input int nrows, input int start_slot, input logic [63:0] field_id,
  input int ym, input int cm, input bit rand_stall, input bit trigger_flush_with_new_field,
  input int dm = 0
 );
  int errs;
  base_slot = start_slot;
  got_count = 0;
  for (int r = 0; r < MAX_ROWS; r++)
   for (int x = 0; x < 800; x++) got_seen[r][x] = 1'b0;

  set_dnr_modes(ym[1:0], cm[1:0], dm[1:0]);
  repeat (4) @(posedge clk);

  for (int r = 0; r < nrows; r++) begin
   send_line(r, 9'(start_slot + r), field_id, rand_stall);
  end

  if (trigger_flush_with_new_field) begin
   // Present first pixel of a new field to trigger pre-flush of last pending row
   in_valid <= 1'b1;
   in_slot <= 9'd21;
   in_pixel <= 10'd0;
   in_field_start <= field_id + 64'd1;
   in_line_index <= 64'd21;
   in_field_known <= 1'b1;
   in_parity <= 1'b0;
   // Wait one cycle for NBA of in_valid / emit_state, then wait until pre-flush completes and in_ready accepts pixel 0
   @(posedge clk);
   while (!in_ready) begin
    if (rand_stall) out_ready <= ($urandom % 3 != 0);
    else out_ready <= 1'b1;
    @(posedge clk);
   end
   @(posedge clk);
   in_valid <= 1'b0;
   out_ready <= 1'b1;
   // Reset DUT cleanly after testing pre-flush trigger
   reset <= 1'b1;
   repeat (4) @(posedge clk);
   reset <= 1'b0;
   repeat (4) @(posedge clk);
  end else begin
   // Wait for drain_idle (for slot ending at 260)
   int guard = 0;
   while (!drain_idle && guard < 20000) begin
    if (rand_stall) out_ready <= ($urandom % 3 != 0);
    else out_ready <= 1'b1;
    @(posedge clk);
    guard++;
   end
   out_ready <= 1'b1;
   if (!drain_idle) $fatal(1, "%s: timed out waiting for drain_idle", name);
  end

  if (got_count != nrows * 800)
   $fatal(1, "%s: expected %0d output pixels, got %0d", name, nrows * 800, got_count);

  compute_iir_ref(nrows, ym, cm);
  errs = 0;
  for (int r = 0; r < nrows; r++) begin
   for (int x = 0; x < 800; x++) begin
    logic [23:0] exp;
    if (!got_seen[r][x]) $fatal(1, "%s: missing pixel r=%0d x=%0d", name, r, x);
    exp = expected_pixel_dh(nrows, r, x, ym, cm, dm, setup_75, start_slot + r);
    if (got_rgb[r][x] !== exp) begin
     if (errs < 8)
      $display("MISMATCH %s r=%0d x=%0d: got=%06x exp=%06x", name, r, x, got_rgb[r][x], exp);
     errs++;
    end
   end
  end
  if (errs != 0) $fatal(1, "%s: %0d pixel mismatches!", name, errs);
  $display("PASS: %s (%0d pixels, 0 mismatches)", name, got_count);
 endtask

 initial begin
  repeat (6) @(posedge bus_clk);
  bus_reset <= 1'b0;
  reset <= 1'b0;
  repeat (6) @(posedge clk);

  // 1) Verify CSR signature, key guard, and rf_mtf bit 12/13 CDC round-trip
  if (csr_rdata[31:16] !== 16'h444E) $fatal(1, "Bad CSR signature: %08x", csr_rdata);
  csr_write_reg(32'hBAD0000F);
  repeat (4) @(posedge bus_clk);
  if (csr_rdata[3:0] !== 4'h0) $fatal(1, "Invalid-key CSR write was not ignored!");
  csr_write_reg(32'h444E1000);
  repeat (16) @(posedge bus_clk);
  if (rf_mtf_req !== 1'b1 || csr_rdata[13:12] !== 2'b11)
   $fatal(1, "RF MTF CSR bit 12/13 failed: req=%b rdata=%08x", rf_mtf_req, csr_rdata);
  csr_write_reg(32'h444E0000);
  repeat (16) @(posedge bus_clk);
  if (rf_mtf_req !== 1'b0 || csr_rdata[13:12] !== 2'b00)
   $fatal(1, "RF MTF CSR clear failed: req=%b rdata=%08x", rf_mtf_req, csr_rdata);
  $display("PASS: CSR signature, key guard, and rf_mtf CDC");

  // 2) Case A: Sharp 75% SMPTE color bars (5 lines ending at slot 260)
  //    Verify Med (Y=2, C=2) produces EXACT SAME RGB as Bypass (Y=0, C=0)!
  for (int r = 0; r < 5; r++) begin
   for (int x = 0; x < 797; x++) begin
    automatic int bar = x / 100;
    ref_lg[r][x] = 1'b1;
    ref_cg[r][x] = 1'b1;
    case (bar)
     0: begin ref_y[r][x] = 1110; ref_i[r][x] =    0; ref_q[r][x] =    0; end // 75% Gray
     1: begin ref_y[r][x] =  983; ref_i[r][x] =  356; ref_q[r][x] = -345; end // Yellow
     2: begin ref_y[r][x] =  778; ref_i[r][x] = -662; ref_q[r][x] = -234; end // Cyan
     3: begin ref_y[r][x] =  651; ref_i[r][x] = -306; ref_q[r][x] = -579; end // Green
     4: begin ref_y[r][x] =  459; ref_i[r][x] =  306; ref_q[r][x] =  579; end // Magenta
     5: begin ref_y[r][x] =  332; ref_i[r][x] =  662; ref_q[r][x] =  234; end // Red
     6: begin ref_y[r][x] =  127; ref_i[r][x] = -356; ref_q[r][x] =  345; end // Blue
     default: begin ref_y[r][x] = 0; ref_i[r][x] = 0; ref_q[r][x] = 0; end    // Black
    endcase
   end
  end
  run_case("SMPTE_bars_bypass", 5, 256, 64'd1000, 0, 0, 1'b0, 1'b0);
  run_case("SMPTE_bars_med_zero_bleed", 5, 256, 64'd2000, 2, 2, 1'b0, 1'b0);
  // Explicit 0-LSB bleed check against Bypass on all bar interiors (and <=2 LSB at 1-sample digital step edges)!
  for (int r = 0; r < 5; r++)
   for (int x = 0; x < 800; x++) begin
    logic [23:0] exp_off;
    int mod100, dr, dg, db;
    exp_off = expected_pixel(5, r, x, 0, 0, setup_75, 256 + r);
    mod100  = x % 100;
    dr = int'(got_rgb[r][x][23:16]) - int'(exp_off[23:16]);
    dg = int'(got_rgb[r][x][15:8])  - int'(exp_off[15:8]);
    db = int'(got_rgb[r][x][7:0])   - int'(exp_off[7:0]);
    if (mod100 >= 3 && mod100 <= 96) begin
     if (got_rgb[r][x] !== exp_off)
      $fatal(1, "SMPTE interior bleed detected at r=%0d x=%0d: med=%06x off=%06x", r, x, got_rgb[r][x], exp_off);
    end else begin
     if (iabs(dr) > 2 || iabs(dg) > 2 || iabs(db) > 2)
      $fatal(1, "SMPTE edge bleed detected at r=%0d x=%0d: med=%06x off=%06x", r, x, got_rgb[r][x], exp_off);
    end
   end
  $display("PASS: SMPTE 75%% color bars 0-LSB interior & <=2-LSB digital step edge verified");

  // 3) Case B: Noisy dark shadow wall + bright edge + invalid dropout pixels
  for (int r = 0; r < 5; r++) begin
   for (int x = 0; x < 797; x++) begin
    int n_y, n_i, n_q;
    n_y = (($urandom % 65) - 32); // +/- 2 IRE
    n_i = (($urandom % 97) - 48); // +/- 3 IRE
    n_q = (($urandom % 97) - 48);
    ref_lg[r][x] = !((r == 2) && (x == 120 || x == 121));
    ref_cg[r][x] = !((r == 2) && (x == 240));
    if (x < 400) begin
     // Dark noisy blue shadow wall (Y=12 IRE, I=-8 IRE, Q=+12 IRE)
     ref_y[r][x] = 192 + n_y;
     ref_i[r][x] = -128 + n_i;
     ref_q[r][x] = 192 + n_q;
    end else begin
     // Bright warm highlight (Y=70 IRE, I=+10 IRE, Q=-4 IRE)
     ref_y[r][x] = 1120 + n_y;
     ref_i[r][x] = 160 + n_i;
     ref_q[r][x] = -64 + n_q;
    end
   end
  end
  run_case("Noisy_Y_only_Med", 5, 256, 64'd3000, 2, 0, 1'b0, 1'b0);
  run_case("Noisy_C_only_Med", 5, 256, 64'd4000, 0, 2, 1'b0, 1'b0);
  run_case("Noisy_YC_Med_backpressure", 5, 256, 64'd5000, 2, 2, 1'b1, 1'b0);
  run_case("Noisy_YC_High", 5, 256, 64'd6000, 3, 3, 1'b0, 1'b0);
  run_case("Truncated_field_preflush", 4, 21, 64'd7000, 1, 3, 1'b1, 1'b1);

  // Verify applied status echoed back through CSR to bus_clk
  repeat (20) @(posedge bus_clk);
  if (csr_rdata[7:4] !== 4'b1101)
   $fatal(1, "CSR applied readback mismatch: got %08x (expected bits[7:4]=4'b1101)", csr_rdata);

  // 4) Case C: Horizontal De-Halo bit-exact test (left + right dark rim halo + multiburst + thin dark line)
  for (int r = 0; r < 3; r++) begin
   for (int x = 0; x < 797; x++) begin
    ref_lg[r][x] = 1'b1;
    ref_cg[r][x] = 1'b1;
    ref_i[r][x] = 0;
    ref_q[r][x] = 0;
    if (x < 194) ref_y[r][x] = 608;                  // flat 38 IRE background
    else if (x == 194) ref_y[r][x] = 512;            // 32 IRE halo shoulder
    else if (x == 195) ref_y[r][x] = 448;            // 28 IRE dark halo trough (-10 IRE!)
    else if (x == 196) ref_y[r][x] = 640;            // 40 IRE rising slope
    else if (x >= 197 && x <= 203) ref_y[r][x] = 1392; // 87 IRE bright rim
    else if (x == 204) ref_y[r][x] = 640;            // falling slope
    else if (x == 205) ref_y[r][x] = 448;            // 28 IRE right-side dark halo trough
    else if (x == 206) ref_y[r][x] = 512;            // right halo shoulder
    else if (x < 350) ref_y[r][x] = 608;             // flat 38 IRE background
    else if (x >= 350 && x < 450) ref_y[r][x] = ((x & 2) ? 1280 : 160); // 4-px multiburst grating
    else if (x >= 500 && x <= 501) ref_y[r][x] = 160; // thin 2-px dark line on bright 70 IRE field
    else ref_y[r][x] = 1120;                         // 70 IRE bright field
   end
  end
  begin
   logic [7:0] y_off, y_low, y_med, y_hi, yr_off, yr_hi;
   run_case("DeHalo_Off",  3, 258, 64'd8000, 0, 0, 1'b0, 1'b0, 0);
   y_off  = got_rgb[1][195][23:16];
   yr_off = got_rgb[1][205][23:16];
   run_case("DeHalo_Low",  3, 258, 64'd8100, 0, 0, 1'b0, 1'b0, 1);
   y_low  = got_rgb[1][195][23:16];
   run_case("DeHalo_Med",  3, 258, 64'd8200, 0, 0, 1'b1, 1'b0, 2);
   y_med  = got_rgb[1][195][23:16];
   run_case("DeHalo_High", 3, 258, 64'd8300, 0, 0, 1'b0, 1'b0, 3);
   y_hi   = got_rgb[1][195][23:16];
   yr_hi  = got_rgb[1][205][23:16];
   if (!(y_off < y_low && y_low < y_med && y_med < y_hi))
    $fatal(1, "DeHalo left trough not strictly monotonic: off=%0d low=%0d med=%0d hi=%0d", y_off, y_low, y_med, y_hi);
   if (!(yr_off + 15 < yr_hi))
    $fatal(1, "DeHalo right trough not lifted: off=%0d hi=%0d", yr_off, yr_hi);
   // Verify multiburst (x=370..430) & thin dark line (x=500..501) untouched even at High!
   for (int x = 370; x <= 430; x++)
    if (got_rgb[1][x] !== expected_pixel(3, 1, x, 0, 0, setup_75, 259))
     $fatal(1, "DeHalo damaged multiburst at x=%0d: got=%06x exp=%06x", x, got_rgb[1][x], expected_pixel(3, 1, x, 0, 0, setup_75, 259));
   for (int x = 500; x <= 501; x++)
    if (got_rgb[1][x] !== expected_pixel(3, 1, x, 0, 0, setup_75, 259))
     $fatal(1, "DeHalo damaged thin dark line at x=%0d: got=%06x exp=%06x", x, got_rgb[1][x], expected_pixel(3, 1, x, 0, 0, setup_75, 259));
   // Verify applied dehalo bits [11:10] echoed through CSR
   repeat (20) @(posedge bus_clk);
   if (csr_rdata[11:8] !== 4'b1111)
    $fatal(1, "CSR dehalo applied readback mismatch: got %08x (expected bits[11:8]=4'hF)", csr_rdata);
   $display("PASS: DeHalo monotonic lift (L:%0d->%0d->%0d->%0d, R:%0d->%0d), multiburst & thin-line 0-LSB untouched",
            y_off, y_low, y_med, y_hi, yr_off, yr_hi);
  end

  if (overlap_accepts < 2000)
   $fatal(1, "4-bank overlap regression: only %0d pixels accepted during emit_busy!", overlap_accepts);
  $display("PASS: 4-bank capture/emit overlap verified (%0d pixels accepted while emit_busy)", overlap_accepts);

  // 5) Case D: Japan NTSC-J 0 IRE (setup_75=0) CSR bit 14/15 CDC + bit-exact matrix check
  csr_write_reg(32'h444E4000);
  repeat (16) @(posedge bus_clk);
  if (ire0_req !== 1'b1)
   $fatal(1, "CSR ire0 bit 14 CDC failed: ire0_req=%0b csr_rdata=%08x", ire0_req, csr_rdata);
  setup_75 = ~ire0_req;
  repeat (16) @(posedge bus_clk);
  if (csr_rdata[15:14] !== 2'b11)
   $fatal(1, "CSR ire0 applied readback mismatch: csr_rdata=%08x (expected bits[15:14]=2'b11)", csr_rdata);
  run_case("Japan_0IRE_Bypass", 3, 258, 64'd9000, 0, 0, 1'b0, 1'b0, 0);
  csr_write_reg(32'h444E0000);
  repeat (16) @(posedge bus_clk);
  setup_75 = ~ire0_req;
  repeat (16) @(posedge bus_clk);
  if (ire0_req !== 1'b0 || csr_rdata[15:14] !== 2'b00)
   $fatal(1, "CSR ire0 clear failed: ire0_req=%0b csr_rdata=%08x", ire0_req, csr_rdata);

  $display("PASS ALL YIQ SHADOW BILATERAL + C-NR + CSR CHECKS");
  $finish;
 end
endmodule
