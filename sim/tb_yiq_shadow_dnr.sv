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
 int iir_y [0:MAX_ROWS-1][0:796];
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
  int a_c, tc_c, ty_c, bl_c, av_c, a_y, ty_y;
  int ef_y [0:796], ef_i [0:796], ef_q [0:796];
  int v_y [0:796], v_i [0:796], v_q [0:796];
  bit v_lg [0:796], v_cg [0:796];
  case (cm)
   1: begin a_c = 3; tc_c = 64;  ty_c = 72; bl_c = 10; av_c = 8; end
   2: begin a_c = 2; tc_c = 88;  ty_c = 80; bl_c = 14; av_c = 6; end
   3: begin a_c = 1; tc_c = 120; ty_c = 96; bl_c = 16; av_c = 4; end
   default: begin a_c = 0; tc_c = 0; ty_c = 0; bl_c = 0; av_c = 16; end
  endcase
  case (ym)
   2: begin a_y = 4; ty_y = 32; end
   3: begin a_y = 3; ty_y = 45; end
   default: begin a_y = 0; ty_y = 0; end
  endcase
  for (int r = 0; r < nrows; r++) begin
   if (cm == 0 && ym < 2) begin
    for (int x = 0; x < 797; x++) begin
     iir_y[r][x] = ref_y[r][x];
     iir_i[r][x] = ref_i[r][x];
     iir_q[r][x] = ref_q[r][x];
    end
   end else begin
    int fy, fi, fq, by, bi, bq, py, py2;
    bit plg, plg2, pcg;
    // Forward pass (0 -> 796)
    for (int x = 0; x < 797; x++) begin
     int ry, ri, rq;
     bit rlg, rcg;
     ry = ref_y[r][x]; ri = ref_i[r][x]; rq = ref_q[r][x];
     rlg = ref_lg[r][x]; rcg = ref_cg[r][x];
     if (x == 0) begin
      fy = ry * 16; fi = ri * 16; fq = rq * 16;
     end else begin
      int fy4, fi4, fq4, dyf, dcf, dyfy;
      bit okc, oky;
      fy4 = (fy + 8) >>> 4; fi4 = (fi + 8) >>> 4; fq4 = (fq + 8) >>> 4;
      dyf = iabs(ry - py);
      dcf = iabs(ri - fi4) + iabs(rq - fq4);
      okc = (cm != 0) && rlg && rcg && plg && pcg && (dyf <= ty_c) && (dcf <= tc_c);
      fi  = okc ? iir_step_q8_ref(fi, ri * 16, a_c) : (ri * 16);
      fq  = okc ? iir_step_q8_ref(fq, rq * 16, a_c) : (rq * 16);
      dyfy = iabs(ry - fy4);
      oky = (ym >= 2) && rlg && plg && (dyf <= ty_y) && (dyfy <= ty_y);
      fy  = oky ? iir_step_q8_ref(fy, ry * 16, a_y) : (ry * 16);
     end
     py = ry; plg = rlg; pcg = rcg;
     ef_y[x] = q8_to_q5_ref(fy);
     ef_i[x] = q8_to_q5_ref(fi);
     ef_q[x] = q8_to_q5_ref(fq);
    end
    // Backward + symmetric + vertical pass (796 -> 0)
    for (int x = 796; x >= 0; x--) begin
     int ry, ri, rq, eby, ebi, ebq, sy, si, sq, ih, qh, iv, qv, hd1, hd2, hd, vd, vh, fg, bly, yo5;
     bit rlg, rcg;
     ry = ref_y[r][x]; ri = ref_i[r][x]; rq = ref_q[r][x];
     rlg = ref_lg[r][x]; rcg = ref_cg[r][x];
     if (x == 796) begin
      by = ry * 16; bi = ri * 16; bq = rq * 16;
      hd1 = 0; hd2 = 0;
     end else begin
      int by4, bi4, bq4, dyb, dcb, dyby;
      bit okc, oky;
      by4 = (by + 8) >>> 4; bi4 = (bi + 8) >>> 4; bq4 = (bq + 8) >>> 4;
      dyb = iabs(ry - py);
      dcb = iabs(ri - bi4) + iabs(rq - bq4);
      okc = (cm != 0) && rlg && rcg && plg && pcg && (dyb <= ty_c) && (dcb <= tc_c);
      bi  = okc ? iir_step_q8_ref(bi, ri * 16, a_c) : (ri * 16);
      bq  = okc ? iir_step_q8_ref(bq, rq * 16, a_c) : (rq * 16);
      dyby = iabs(ry - by4);
      oky = (ym >= 2) && rlg && plg && (dyb <= ty_y) && (dyby <= ty_y);
      by  = oky ? iir_step_q8_ref(by, ry * 16, a_y) : (ry * 16);
      hd1 = plg ? dyb : 0;
      hd2 = (x != 795 && plg2) ? iabs(ry - py2) : hd1;
     end
     py2 = py; plg2 = plg; py = ry; plg = rlg; pcg = rcg;
     eby = q8_to_q5_ref(by); ebi = q8_to_q5_ref(bi); ebq = q8_to_q5_ref(bq);
     sy = (ef_y[x] + eby + 1) >>> 1;
     si = (ef_i[x] + ebi + 1) >>> 1;
     sq = (ef_q[x] + ebq + 1) >>> 1;
     if (cm != 0 && rlg && rcg) begin
      ih = blend_q5_ref(ri * 2, si, bl_c);
      qh = blend_q5_ref(rq * 2, sq, bl_c);
     end else begin
      ih = ri * 2; qh = rq * 2;
     end
     if (ym >= 2 && rlg) begin
      hd = (hd1 > hd2) ? hd1 : hd2;
      vd = (r == 0 || !v_lg[x]) ? 0 : iabs(ry - v_y[x]);
      vh = (vd > hd) ? vd : hd;
      fg = iclamp((72 - vh) >>> 1, 0, 16);
      bly = (ym == 3) ? ((fg * 11 + 8) >> 4) : (fg >> 1);
      yo5 = blend_q5_ref(ry * 2, sy, bly);
      iir_y[r][x] = iclamp((yo5 + 1) >>> 1, -2048, 2047);
     end else begin
      iir_y[r][x] = ry;
     end
     if (cm == 0 || !rlg || !rcg) begin
      iv = ri * 2; qv = rq * 2;
     end else if (r == 0 || !v_lg[x] || !v_cg[x]) begin
      iv = ih; qv = qh;
     end else begin
      int dyv, dcv;
      bit okv;
      dyv = iabs(ry - v_y[x]);
      dcv = iabs((ih >>> 1) - (v_i[x] >>> 1)) + iabs((qh >>> 1) - (v_q[x] >>> 1));
      okv = (dyv <= ty_c) && (dcv <= tc_c);
      iv = okv ? blend_q5_ref(v_i[x], ih, av_c) : ih;
      qv = okv ? blend_q5_ref(v_q[x], qh, av_c) : qh;
     end
     iir_i[r][x] = (cm == 0) ? ri : iclamp((iv + 1) >>> 1, -2048, 2047);
     iir_q[r][x] = (cm == 0) ? rq : iclamp((qv + 1) >>> 1, -2048, 2047);
     v_lg[x] = rlg; v_cg[x] = rcg; v_y[x] = ry; v_i[x] = iv; v_q[x] = qv;
    end
   end
  end
 endtask

 function automatic logic [23:0] expected_pixel(
  input int nrows, input int r, input int x,
  input int ym, input int cm, input bit s75, input int slot_num
 );
  int cx, r_top, r_bot, c_y, c_i, c_q;
  bit c_lg, c_cg;
  int y_lp, sh, gv, gh1, gh2, spread, flat, flat_sc, eff_shy;
  int Ty_dk, Ty_md, rsh_y, Sy_dk, Sy_md;
  int Tc_dk, Tc_md, Tyc, rsh_c, Sc_dk, Sc_md;
  int Ty, Tc, Sy, Sc;
  int num_y, den_y, num_i, num_q, den_c;
  int yf, if_, qf;
  int cY, cRI, cRQ, cGI, cGQ, cBI, cBQ;
  int R8, G8, B8;
  bit use_iir;

  use_iir = (cm != 0 || ym >= 2);
  cx = (x > 796) ? 796 : x;
  r_top = (r == 0) ? 0 : (r - 1);
  r_bot = (r == nrows - 1) ? (nrows - 1) : (r + 1);
  c_y  = use_iir ? iir_y[r][cx] : ref_y[r][cx];
  c_i  = use_iir ? iir_i[r][cx] : ref_i[r][cx];
  c_q  = use_iir ? iir_q[r][cx] : ref_q[r][cx];
  c_lg = ref_lg[r][cx];
  c_cg = ref_cg[r][cx];

  if (!c_lg) return 24'd0;

  case (ym)
   1: begin Ty_dk = 64;  Ty_md = 24; rsh_y = 2; Sy_dk = 9;  Sy_md = 3; end
   2: begin Ty_dk = 96;  Ty_md = 30; rsh_y = 2; Sy_dk = 11; Sy_md = 4; end
   3: begin Ty_dk = 152; Ty_md = 44; rsh_y = 3; Sy_dk = 15; Sy_md = 5; end
   default: begin Ty_dk = 0; Ty_md = 0; rsh_y = 2; Sy_dk = 0; Sy_md = 0; end
  endcase
  case (cm)
   1: begin Tc_dk = 208; Tc_md = 112; Tyc = 176; rsh_c = 3; Sc_dk = 14; Sc_md = 9;  end
   2: begin Tc_dk = 288; Tc_md = 144; Tyc = 192; rsh_c = 3; Sc_dk = 16; Sc_md = 12; end
   3: begin Tc_dk = 384; Tc_md = 192; Tyc = 224; rsh_c = 3; Sc_dk = 16; Sc_md = 14; end
   default: begin Tc_dk = 0; Tc_md = 0; Tyc = 0; rsh_c = 3; Sc_dk = 0; Sc_md = 0; end
  endcase

  y_lp = ((use_iir ? iir_y[r_top][cx] : ref_y[r_top][cx]) +
          (use_iir ? iir_y[r_bot][cx] : ref_y[r_bot][cx]) +
          (use_iir ? iir_y[r][iclamp(cx - 2, 0, 796)] : ref_y[r][iclamp(cx - 2, 0, 796)]) +
          (use_iir ? iir_y[r][iclamp(cx + 2, 0, 796)] : ref_y[r][iclamp(cx + 2, 0, 796)]) +
          4 * c_y) >>> 3;
  sh = iclamp((960 - y_lp) >>> 5, 0, 16);
  gv  = iabs((use_iir ? iir_y[r_bot][cx] : ref_y[r_bot][cx]) -
             (use_iir ? iir_y[r_top][cx] : ref_y[r_top][cx]));
  gh1 = iabs((use_iir ? iir_y[r][iclamp(cx + 1, 0, 796)] : ref_y[r][iclamp(cx + 1, 0, 796)]) -
             (use_iir ? iir_y[r][iclamp(cx - 1, 0, 796)] : ref_y[r][iclamp(cx - 1, 0, 796)]));
  gh2 = iabs((use_iir ? iir_y[r][iclamp(cx + 2, 0, 796)] : ref_y[r][iclamp(cx + 2, 0, 796)]) -
             (use_iir ? iir_y[r][iclamp(cx - 2, 0, 796)] : ref_y[r][iclamp(cx - 2, 0, 796)]));
  spread = (gv > gh1) ? ((gv > gh2) ? gv : gh2) : ((gh1 > gh2) ? gh1 : gh2);
  flat = iclamp((104 - spread) >>> 2, 0, 16);
  case (ym)
   1: flat_sc = (flat * 9 + 8) >> 4;
   2: flat_sc = (flat * 14 + 8) >> 4;
   3: flat_sc = flat;
   default: flat_sc = 0;
  endcase
  eff_shy = (flat_sc > sh) ? flat_sc : sh;
  Ty = Ty_md + ((eff_shy * (Ty_dk - Ty_md)) >>> 4);
  Tc = Tc_md + ((sh * (Tc_dk - Tc_md)) >>> 4);
  Sy = Sy_md + ((eff_shy * (Sy_dk - Sy_md)) >> 4);
  Sc = Sc_md + ((sh * (Sc_dk - Sc_md)) >> 4);

  num_y = 0; den_y = 0;
  num_i = 0; num_q = 0; den_c = 0;

  for (int ph = 0; ph < 3; ph++) begin
   int rr, c_yh;
   rr = (ph == 0) ? r_top : ((ph == 1) ? r : r_bot);
   c_yh = ((use_iir ? iir_y[r][iclamp(cx - 1, 0, 796)] : ref_y[r][iclamp(cx - 1, 0, 796)]) +
           2 * c_y +
           (use_iir ? iir_y[r][iclamp(cx + 1, 0, 796)] : ref_y[r][iclamp(cx + 1, 0, 796)]) + 2) >>> 2;
   for (int k = 0; k < 5; k++) begin
    int wx, sp, sp_c, xy, xc, dy, ady, rw0_y, wy_v;
    int cy_n, dyc, di, dq, cd, wys, wcs, rw0_c, wc_v;
    int ny_val, ni_val, nq_val;
    case (k)
     0, 4: wx = 1;
     1, 3: wx = 3;
     default: wx = 4;
    endcase
    sp = (ph == 1) ? (wx * 2) : wx;
    sp_c = (k == 0 || k == 4) ? 3 : 4;
    xy = iclamp(cx + (k - 2), 0, 796);
    xc = iclamp(cx + (k - 2) * 4, 0, 796);
    ny_val = use_iir ? iir_y[rr][xy] : ref_y[rr][xy];
    ni_val = use_iir ? iir_i[rr][xc] : ref_i[rr][xc];
    nq_val = use_iir ? iir_q[rr][xc] : ref_q[rr][xc];

    dy = ny_val - c_y;
    begin
     // PQ Pack 10 (#7): Bit-exact 3-Row 3x2/3x3 Overlap Patch-Distance Mini-NLM reference
     int dx, pd_v, h1, h2, ht, hm, hb, d_m1, d_0, d_p1;
     int xm1, x0, xp1, nm1, n0, np1;
     dx = k - 2;
     xm1 = iclamp(cx - 1, 0, 796); x0 = cx; xp1 = iclamp(cx + 1, 0, 796);
     nm1 = iclamp(cx + dx - 1, 0, 796); n0 = iclamp(cx + dx, 0, 796); np1 = iclamp(cx + dx + 1, 0, 796);
     if (ph == 0) begin
      d_m1 = iclamp(iabs((use_iir ? iir_y[r_top][nm1] : ref_y[r_top][nm1]) - (use_iir ? iir_y[r][xm1] : ref_y[r][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r_top][n0]  : ref_y[r_top][n0])  - (use_iir ? iir_y[r][x0]  : ref_y[r][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r_top][np1] : ref_y[r_top][np1]) - (use_iir ? iir_y[r][xp1] : ref_y[r][xp1])), 0, 255);
      h1 = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      d_m1 = iclamp(iabs((use_iir ? iir_y[r][nm1] : ref_y[r][nm1]) - (use_iir ? iir_y[r_bot][xm1] : ref_y[r_bot][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r][n0]  : ref_y[r][n0])  - (use_iir ? iir_y[r_bot][x0]  : ref_y[r_bot][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r][np1] : ref_y[r][np1]) - (use_iir ? iir_y[r_bot][xp1] : ref_y[r_bot][xp1])), 0, 255);
      h2 = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      pd_v = (h1 + h2 + 1) >> 1;
     end else if (ph == 2) begin
      d_m1 = iclamp(iabs((use_iir ? iir_y[r_bot][nm1] : ref_y[r_bot][nm1]) - (use_iir ? iir_y[r][xm1] : ref_y[r][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r_bot][n0]  : ref_y[r_bot][n0])  - (use_iir ? iir_y[r][x0]  : ref_y[r][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r_bot][np1] : ref_y[r_bot][np1]) - (use_iir ? iir_y[r][xp1] : ref_y[r][xp1])), 0, 255);
      h1 = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      d_m1 = iclamp(iabs((use_iir ? iir_y[r][nm1] : ref_y[r][nm1]) - (use_iir ? iir_y[r_top][xm1] : ref_y[r_top][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r][n0]  : ref_y[r][n0])  - (use_iir ? iir_y[r_top][x0]  : ref_y[r_top][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r][np1] : ref_y[r][np1]) - (use_iir ? iir_y[r_top][xp1] : ref_y[r_top][xp1])), 0, 255);
      h2 = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      pd_v = (h1 + h2 + 1) >> 1;
     end else if (k == 2) begin
      pd_v = 0;
     end else begin
      d_m1 = iclamp(iabs((use_iir ? iir_y[r_top][nm1] : ref_y[r_top][nm1]) - (use_iir ? iir_y[r_top][xm1] : ref_y[r_top][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r_top][n0]  : ref_y[r_top][n0])  - (use_iir ? iir_y[r_top][x0]  : ref_y[r_top][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r_top][np1] : ref_y[r_top][np1]) - (use_iir ? iir_y[r_top][xp1] : ref_y[r_top][xp1])), 0, 255);
      ht = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      d_m1 = iclamp(iabs((use_iir ? iir_y[r][nm1] : ref_y[r][nm1]) - (use_iir ? iir_y[r][xm1] : ref_y[r][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r][n0]  : ref_y[r][n0])  - (use_iir ? iir_y[r][x0]  : ref_y[r][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r][np1] : ref_y[r][np1]) - (use_iir ? iir_y[r][xp1] : ref_y[r][xp1])), 0, 255);
      hm = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      d_m1 = iclamp(iabs((use_iir ? iir_y[r_bot][nm1] : ref_y[r_bot][nm1]) - (use_iir ? iir_y[r_bot][xm1] : ref_y[r_bot][xm1])), 0, 255);
      d_0  = iclamp(iabs((use_iir ? iir_y[r_bot][n0]  : ref_y[r_bot][n0])  - (use_iir ? iir_y[r_bot][x0]  : ref_y[r_bot][x0])),  0, 255);
      d_p1 = iclamp(iabs((use_iir ? iir_y[r_bot][np1] : ref_y[r_bot][np1]) - (use_iir ? iir_y[r_bot][xp1] : ref_y[r_bot][xp1])), 0, 255);
      hb = (d_m1 + 2 * d_0 + d_p1 + 2) >> 2;
      pd_v = (ht + 2 * hm + hb + 2) >> 2;
     end
     ady = pd_v;
    end
    rw0_y = (iabs(dy) >= Ty) ? 0 : iclamp((Ty - ady) >>> rsh_y, 0, 16);
    if (ph == 1 && k == 2) wy_v = 0;
    else wy_v = ref_lg[rr][xy] ? (sp * rw0_y) : 0;
    num_y += wy_v * dy;
    den_y += wy_v;

    if (k == 0)
     cy_n = ((use_iir ? iir_y[rr][iclamp(cx - 8, 0, 796)] : ref_y[rr][iclamp(cx - 8, 0, 796)]) +
             (use_iir ? iir_y[rr][iclamp(cx - 7, 0, 796)] : ref_y[rr][iclamp(cx - 7, 0, 796)]) + 1) >>> 1;
    else if (k == 4)
     cy_n = ((use_iir ? iir_y[rr][iclamp(cx + 7, 0, 796)] : ref_y[rr][iclamp(cx + 7, 0, 796)]) +
             (use_iir ? iir_y[rr][iclamp(cx + 8, 0, 796)] : ref_y[rr][iclamp(cx + 8, 0, 796)]) + 1) >>> 1;
    else
     cy_n = ((use_iir ? iir_y[rr][iclamp(cx + (k - 2) * 4 - 1, 0, 796)] : ref_y[rr][iclamp(cx + (k - 2) * 4 - 1, 0, 796)]) +
             2 * (use_iir ? iir_y[rr][iclamp(cx + (k - 2) * 4, 0, 796)] : ref_y[rr][iclamp(cx + (k - 2) * 4, 0, 796)]) +
             (use_iir ? iir_y[rr][iclamp(cx + (k - 2) * 4 + 1, 0, 796)] : ref_y[rr][iclamp(cx + (k - 2) * 4 + 1, 0, 796)]) + 2) >>> 2;

    dyc = iabs(cy_n - c_yh);
    di  = ni_val - c_i;
    dq  = nq_val - c_q;
    cd  = iabs(di) + iabs(dq);
    wys = iclamp((Tyc - dyc) >>> 3, 0, 16);
    wcs = iclamp((Tc - cd) >>> rsh_c, 0, 16);
    rw0_c = (wys < wcs) ? wys : wcs;
    if (ph == 1 && k == 2) wc_v = 0;
    else wc_v = (ref_lg[rr][xc] && ref_cg[rr][xc]) ? (sp_c * rw0_c) : 0;
    num_i += wc_v * di;
    num_q += wc_v * dq;
    den_c += wc_v;
   end
  end

  begin
   int tot_dy_s, tot_dc_s, ry_eff, rc_eff;
   tot_dy_s = 128 + ((den_y * Sy + 8) >> 4);
   tot_dc_s = 64 + ((den_c * Sc + 8) >> 4);
   ry_eff = recip_ref(tot_dy_s) * Sy;
   rc_eff = recip_ref(tot_dc_s) * Sc;
   yf = (ym != 0 && c_lg) ? iclamp(c_y + ((num_y * ry_eff + 524288) >>> 20), -2048, 2047) : c_y;
   if_ = (cm != 0 && c_cg) ? iclamp(c_i + ((num_i * rc_eff + 524288) >>> 20), -2048, 2047) : c_i;
   qf = (cm != 0 && c_cg) ? iclamp(c_q + ((num_q * rc_eff + 524288) >>> 20), -2048, 2047) : c_q;
   if (cm >= 2 && c_lg && c_cg) begin
    int cm_v, ud4, cs4, uc4, att4, keep5;
    cm_v = iabs(if_) + iabs(qf);
    if (yf < 224 && cm_v < 56) begin
     ud4 = iclamp((224 - yf) >>> 3, 0, 16);
     cs4 = iclamp((56 - cm_v) >>> 1, 0, 16);
     uc4 = (ud4 * cs4 + 8) >> 4;
     att4 = (cm == 3) ? ((uc4 >> 1) + (uc4 >> 3)) : (uc4 >> 1);
     keep5 = 16 - att4;
     if_ = (if_ * keep5 + 8) >>> 4;
     qf  = (qf  * keep5 + 8) >>> 4;
    end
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
  expected_pixel = {R8[7:0], G8[7:0], B8[7:0]};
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

 function automatic int dehalo_one_side_ref(
  input int yn [0:12], input bit right_side, input int dm
 );
  int b1, b2, b3, bm2, p1, p2, p3, p4, p5, p6;
  int hi3, lo3, bg, bg_max, pk_near, pk_far, peak;
  int rim_step, bg_spread, opp_step, near_step, deficit;
  int w_rim, w_flat, w_opp, w_near, w_depth, str5, cap_q4;
  int rim_pos, ratio_lim, w1, w2, w3, w4, w_eff, def_c;
  if (dm == 0) return 0;
  b1  = right_side ? yn[9]  : yn[3];
  b2  = right_side ? yn[10] : yn[2];
  b3  = right_side ? yn[11] : yn[1];
  bm2 = right_side ? yn[8]  : yn[4];
  p1  = right_side ? yn[5]  : yn[7];
  p2  = right_side ? yn[4]  : yn[8];
  p3  = right_side ? yn[3]  : yn[9];
  p4  = right_side ? yn[2]  : yn[10];
  p5  = right_side ? yn[1]  : yn[11];
  p6  = right_side ? yn[0]  : yn[12];
  hi3 = (b1 > b2) ? b1 : b2; if (b3 > hi3) hi3 = b3;
  lo3 = (b1 < b2) ? b1 : b2; if (b3 < lo3) lo3 = b3;
  bg  = b1 + b2 + b3 - hi3 - lo3;
  bg_max = (bm2 > hi3) ? bm2 : hi3;
  pk_near = (p1 > p2) ? p1 : p2; if (p3 > pk_near) pk_near = p3;
  pk_far  = (p4 > p5) ? p4 : p5; if (p6 > pk_far) pk_far = p6;
  peak = (pk_near > pk_far) ? pk_near : pk_far;
  rim_step  = peak - bg;
  bg_spread = hi3 - lo3;
  opp_step  = bg_max - bg;
  near_step = pk_near - yn[6];
  deficit   = bg - yn[6];
  w_rim  = iclamp((rim_step - 224) >>> 4, 0, 16);
  w_flat = iclamp((192 - bg_spread) >>> 3, 0, 16);
  w_opp  = iclamp((160 - opp_step) >>> 3, 0, 16);
  w_near = iclamp((near_step - 32) >>> 3, 0, 16);
  rim_pos = (rim_step > 0) ? rim_step : 0;
  ratio_lim = (rim_pos * 3) >>> 3;
  w_depth = iclamp((ratio_lim + 128 - deficit) >>> 3, 0, 16);
  if (dm == 1) begin str5 = 9; cap_q4 = 192; end
  else if (dm == 2) begin str5 = 13; cap_q4 = 256; end
  else begin str5 = 15; cap_q4 = 320; end
  w1 = (w_rim * w_flat + 8) >> 4;
  w2 = (w_opp * w_near + 8) >> 4;
  w3 = (w1 * w2 + 8) >> 4;
  w4 = (w3 * w_depth + 8) >> 4;
  w_eff = (w4 * str5 + 8) >> 4;
  def_c = iclamp(deficit, 0, cap_q4);
  return (def_c * w_eff + 8) >> 4;
 endfunction

 function automatic logic [23:0] expected_pixel_dh(
  input int nrows, input int r, input int x,
  input int ym, input int cm, input int dm, input bit s75, input int slot_num
 );
  // Compute filtered Y for window x-6..x+6 when dm != 0 (fast-path when dm == 0)
  int yn [0:12];
  int lift_l, lift_r, lift;
  int cx, r_top, r_bot, c_y, c_i, c_q;
  bit c_lg, c_cg;
  int y_lp, sh, Ty_dk, Ty_md, rsh_y, Sy_dk, Sy_md;
  int Tc_dk, Tc_md, Tyc, rsh_c, Sc_dk, Sc_md;
  int Ty, Tc, Sy, Sc;
  int num_y, den_y, num_i, num_q, den_c;
  int yf, if_, qf;
  int cY, cRI, cRQ, cGI, cGQ, cBI, cBQ;
  int R8, G8, B8;
  if (dm == 0) return expected_pixel(nrows, r, x, ym, cm, s75, slot_num);
  // First get center pixel's post-DNR (yf, if_, qf) by calling helper logic; since we test dm with ym=0 or ym=2:
  cx = (x > 796) ? 796 : x;
  c_lg = ref_lg[r][cx];
  c_cg = ref_cg[r][cx];
  if (!c_lg) return 24'd0;
  // For simplicity in testbench when dm != 0, ym==0 (pure De-Halo) gives yf = ref_y directly!
  for (int k = 0; k < 13; k++) begin
   int tx = iclamp(x + k - 6, 0, 799);
   int tcx = (tx > 796) ? 796 : tx;
   yn[k] = ref_lg[r][tcx] ? ref_y[r][tcx] : ref_y[r][cx];
  end
  lift_l = dehalo_one_side_ref(yn, 1'b0, dm);
  lift_r = dehalo_one_side_ref(yn, 1'b1, dm);
  lift = (lift_l > lift_r) ? lift_l : lift_r;
  yf = iclamp(ref_y[r][cx] + lift, -2048, 2047);
  if_ = ref_i[r][cx];
  qf  = ref_q[r][cx];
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
  // Explicit 0-LSB bleed check against Bypass!
  for (int r = 0; r < 5; r++)
   for (int x = 0; x < 800; x++)
    if (got_rgb[r][x] !== expected_pixel(5, r, x, 0, 0, setup_75, 256 + r))
     $fatal(1, "SMPTE bleed detected at r=%0d x=%0d: med=%06x off=%06x",
            r, x, got_rgb[r][x], expected_pixel(5, r, x, 0, 0, setup_75, 256 + r));
  $display("PASS: SMPTE 75%% color bars 0-LSB bleed & 0%% ringing verified");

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
