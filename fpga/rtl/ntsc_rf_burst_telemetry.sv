`timescale 1ns/1ps
// A1: Open-Loop Pre-EQ Color-Burst 3-Tone Bispectrum Telemetry Accumulator (40 MSPS @ 80 MHz).
// Taps raw pre-EQ analytic RF (hi_a, hq_a) straight from ntsc_rf_analytic65, detects exact
// 4.7 us HSYNC rising edges via zero-atan2 1-lag tangent check, captures 67 samples (6.000 cycles
// of f_sc) of each color burst into 1 M20K, and sequentially computes the 3-tone DFT
// (4.520455 / 8.100000 / 11.679545 MHz) + barrel-normalized phase-invariant bispectrum
// B = -J_{+1} * J_{-1} * (J_0^*)^2 using 1 shared rf_native_mac DSP (0 dividers, 100% gain-independent).
// Publishes an atomic 256-burst (~1 field) snapshot for HPS WLS equalizer calibration.
module ntsc_rf_burst_telemetry #(
 parameter DFT_ROM_FILE = "burst_dft67.hex",
 parameter integer BURST_BATCH = 256
)(
 input  logic        clk, reset,
 input  logic        in_valid, in_good,
 input  logic signed [17:0] in_i, in_q,
 output logic [15:0] snap_seq,
 output logic [23:0] snap_p_m1,
 output logic [23:0] snap_p_0,
 output logic [23:0] snap_p_p1,
 output logic signed [23:0] snap_b_re,
 output logic signed [23:0] snap_b_im
);
 localparam integer N_WIN = 67;

 // 256x24 DFT ROM ({sin12, cos12} for 3 tones x 67 samples = 201 entries) -> 1 M20K
 (* ramstyle = "M20K" *) logic [23:0] dft_rom [0:255];
 initial $readmemh(DFT_ROM_FILE, dft_rom);

 // 128x28 burst sample buffer ({i14, q14}) -> 1 M20K
 (* ramstyle = "M20K,no_rw_check" *) logic [27:0] buf_ram [0:127];

 // ---------------------------------------------------------------------------
 // 1. Coarse 1-lag HSYNC width detector (uses 2 DSPs on 12-bit RF for compact 20-bit check)
 //    Sync tip: f < 7.85 MHz -> R > 0 && X > 0 && 16*X < 46*R && (R+X) > threshold
 //    Valid NTSC HSYNC pulse: 135..235 samples (3.375..5.875 us), rejects EQ & VSYNC!
 // ---------------------------------------------------------------------------
 logic               prev_valid;
 logic signed [11:0] prev_i, prev_q;
 wire signed [11:0]  cur_id = in_i[17:6];
 wire signed [11:0]  cur_qd = in_q[17:6];
 wire signed [13:0]  cur_i  = in_i[17:4];
 wire signed [13:0]  cur_q  = in_q[17:4];

 (* multstyle = "dsp" *) logic signed [24:0] lag_r, lag_x;
 logic               lag_v, lag_g;
 logic signed [13:0] lag_i, lag_q;

 wire signed [19:0] lag_rs = lag_r[24:5];
 wire signed [19:0] lag_xs = lag_x[24:5];
 wire signed [25:0] x16    = {{2{lag_xs[19]}}, lag_xs, 4'd0};
 wire signed [25:0] r46    = (26'(lag_rs) <<< 5) + (26'(lag_rs) <<< 3) + (26'(lag_rs) <<< 2) + (26'(lag_rs) <<< 1);
 wire signed [20:0] rpx    = 21'(lag_rs) + 21'(lag_xs);
 wire               is_sync_c = lag_g && (lag_rs > 20'sd0) && (lag_xs > 20'sd0) && (x16 < r46) && (rpx > 21'sd2);

 // Glitch-tolerant HSYNC pulse width tracker (allows up to 3 isolated noise dips inside HSYNC)
 logic [8:0]  sync_run;
 logic [2:0]  sync_gap;
 logic [11:0] cooldown;
 logic        cap_active, cap_good_all;
 logic [6:0]  cap_t;       // 0..104 (captures samples 38..104 -> buf_ram[0..66])
 logic        buf_ready;   // 1-cycle pulse launching sequential DFT/bispectrum FSM

 wire cap_wr_en = lag_v && cap_active && (cap_t >= 7'd38) && (cap_t < 7'd105);
 wire [6:0] cap_wr_addr = cap_t - 7'd38;

 // ---------------------------------------------------------------------------
 // 2. Sequential 1-DSP 3-Tone DFT + Barrel-Normalized Bispectrum FSM
 //    Runs at full 80 MHz during active video (~450 clocks = 5.6 us << 50 us line!)
 // ---------------------------------------------------------------------------
 typedef enum logic [2:0] {
  F_IDLE  = 3'd0,
  F_DFT_R = 3'd1, // Compute Jr[tone] = sum(si*cos - sq*sin), 67 cycles
  F_DFT_I = 3'd2, // Compute Ji[tone] = sum(si*sin + sq*cos), 67 cycles
  F_NORM  = 3'd3, // Barrel-shift normalize (J_m1, J_0, J_p1) by MSB of |J_0|
  F_BISP  = 3'd4, // 7-cycle sequential bispectrum + powers on same 1 DSP
  F_ACC   = 3'd5  // Accumulate & publish every BURST_BATCH bursts
 } fsm_t;
 fsm_t st;

 logic [1:0] tone;      // 0: 4.52 MHz, 1: 8.10 MHz, 2: 11.68 MHz
 logic [6:0] k_idx;     // 0..67 (67 samples + 1 M20K read pipeline + 1 MAC pipeline)
 logic [7:0] rom_addr;
 logic [3:0] bstep;

 logic [27:0] buf_q;
 logic [23:0] rom_q;
 logic        pipe_v, pipe_first;

 wire [7:0] tone_base = (tone == 2'd0) ? 8'd0 : (tone == 2'd1) ? 8'd67 : 8'd134;
 wire [6:0] rd_buf_addr = (k_idx < 7'(N_WIN)) ? k_idx : 7'd0;
 wire [7:0] rd_rom_addr = tone_base + {1'b0, rd_buf_addr};

 always_ff @(posedge clk) begin
  if (cap_wr_en) buf_ram[cap_wr_addr] <= {lag_i, lag_q};
  buf_q <= buf_ram[rd_buf_addr];
  rom_q <= dft_rom[rd_rom_addr];
 end

 wire signed [13:0] b_i = $signed(buf_q[27:14]);
 wire signed [13:0] b_q = $signed(buf_q[13:0]);
 wire signed [11:0] r_c = $signed(rom_q[11:0]);
 wire signed [11:0] r_s = $signed(rom_q[23:12]);

 // Raw DFT results (33-bit signed: 67 * 8192 * 2048 < 2^31); normalized in-place during F_NORM
 logic signed [32:0] Jr [0:2], Ji [0:2];
 wire signed [10:0] jr0 = Jr[0][10:0], ji0 = Ji[0][10:0];
 wire signed [10:0] jr1 = Jr[1][10:0], ji1 = Ji[1][10:0];
 wire signed [10:0] jr2 = Jr[2][10:0], ji2 = Ji[2][10:0];
 logic signed [17:0] q1r, q1i, q2r, q2i;
 logic [21:0]        pm1_cur, p0_cur, pp1_cur;
 logic signed [19:0] br_cur, bi_cur;
 logic               burst_ok, norm_first;

 // Shared single rf_native_mac DSP: ax*ay + bx*by (with optional accumulate!)
 logic               mac_en, mac_acc;
 logic signed [17:0] mac_ax, mac_ay, mac_bx, mac_by;
 wire  signed [63:0] mac_out;

 rf_native_mac shared_mac (
  .clk(clk), .ena({2'b00, mac_en}), .accumulate(mac_acc),
  .ax(mac_ax), .ay(mac_ay), .az(18'sd0),
  .bx(mac_bx), .by(mac_by), .bz(18'sd0),
  .resulta(mac_out)
 );

 always_comb begin
  mac_en  = 1'b0;
  mac_acc = 1'b0;
  mac_ax  = 18'sd0; mac_ay = 18'sd0;
  mac_bx  = 18'sd0; mac_by = 18'sd0;
  if (st == F_DFT_R && pipe_v) begin
   mac_en  = 1'b1;
   mac_acc = !pipe_first;
   mac_ax  = 18'(b_i);  mac_ay = 18'(r_c);
   mac_bx  = -18'(b_q); mac_by = 18'(r_s); // si*cos - sq*sin
  end else if (st == F_DFT_I && pipe_v) begin
   mac_en  = 1'b1;
   mac_acc = !pipe_first;
   mac_ax  = 18'(b_i);  mac_ay = 18'(r_s);
   mac_bx  = 18'(b_q);  mac_by = 18'(r_c); // si*sin + sq*cos
  end else if (st == F_BISP) begin
   mac_en  = 1'b1;
   mac_acc = 1'b0;
   case (bstep)
    4'd0: begin mac_ax = 18'(jr0); mac_ay = 18'(jr0); mac_bx = 18'(ji0); mac_by = 18'(ji0); end // pm1
    4'd1: begin mac_ax = 18'(jr1); mac_ay = 18'(jr1); mac_bx = 18'(ji1); mac_by = 18'(ji1); end // p0
    4'd2: begin mac_ax = 18'(jr2); mac_ay = 18'(jr2); mac_bx = 18'(ji2); mac_by = 18'(ji2); end // pp1
    4'd3: begin mac_ax = 18'(jr2); mac_ay = 18'(jr0); mac_bx = -18'(ji2); mac_by = 18'(ji0); end // q1r
    4'd4: begin mac_ax = 18'(jr2); mac_ay = 18'(ji0); mac_bx = 18'(ji2); mac_by = 18'(jr0); end // q1i
    4'd5: begin mac_ax = 18'(jr1); mac_ay = 18'(jr1); mac_bx = -18'(ji1); mac_by = 18'(ji1); end // q2r
    4'd6: begin mac_ax = 18'(jr1); mac_ay = 18'(ji1); mac_bx = 18'(jr1); mac_by = 18'(ji1); end // q2i = 2*jr1*ji1
    4'd7: begin mac_en = 1'b0; end // 1-cycle settle so q2i latches before br/bi use it
    4'd8: begin mac_ax = -q1r;       mac_ay = q2r;        mac_bx = -q1i;       mac_by = q2i;        end // br = -(q1r*q2r + q1i*q2i)
    4'd9: begin mac_ax = -q1i;       mac_ay = q2r;        mac_bx = q1r;        mac_by = q2i;        end // bi = -(q1i*q2r - q1r*q2i)
    default: mac_en = 1'b0;
   endcase
  end
 end

 // Zero-barrel-shifter in-place normalization flags: shift Jr/Ji right 1 bit/cycle until |J_0| in [256..511]
 wire j0_small_c = (Jr[1][32:8] == {25{Jr[1][32]}}) && (Ji[1][32:8] == {25{Ji[1][32]}});
 wire j0_big_c   = (Jr[1][32:9] != {24{Jr[1][32]}}) || (Ji[1][32:9] != {24{Ji[1][32]}});

 // Batch accumulators
 logic [8:0]         acc_cnt;
 logic [23:0]        acc_p_m1, acc_p_0, acc_p_p1;
 logic signed [23:0] acc_b_re, acc_b_im;

 // Saturating 24-bit add helpers
 function automatic logic [23:0] uadd24(input logic [23:0] a, input logic [23:0] b);
  logic [24:0] s;
  s = {1'b0, a} + {1'b0, b};
  return s[24] ? 24'hffffff : s[23:0];
 endfunction
 function automatic logic signed [23:0] sadd24(input logic signed [23:0] a, input logic signed [23:0] b);
  logic signed [24:0] s;
  s = 25'(a) + 25'(b);
  if (s > 25'sd8388607)       return 24'sd8388607;
  else if (s < -25'sd8388608) return -24'sd8388608;
  else                        return s[23:0];
 endfunction

 always_ff @(posedge clk) begin
  if (reset) begin
   prev_valid <= 1'b0; prev_i <= 12'sd0; prev_q <= 12'sd0;
   lag_v <= 1'b0; lag_g <= 1'b0; lag_r <= 25'sd0; lag_x <= 25'sd0; lag_i <= 14'sd0; lag_q <= 14'sd0;
   sync_run <= 9'd0; sync_gap <= 3'd0; cooldown <= 12'd0;
   cap_active <= 1'b0; cap_good_all <= 1'b0; cap_t <= 7'd0; buf_ready <= 1'b0;
   st <= F_IDLE; tone <= 2'd0; k_idx <= 7'd0; bstep <= 4'd0;
   norm_first <= 1'b0;
   pipe_v <= 1'b0; pipe_first <= 1'b0;
   for (int t = 0; t < 3; t++) begin
    Jr[t] <= 33'sd0; Ji[t] <= 33'sd0;
   end
   q1r <= 18'sd0; q1i <= 18'sd0; q2r <= 18'sd0; q2i <= 18'sd0;
   pm1_cur <= 22'd0; p0_cur <= 22'd0; pp1_cur <= 22'd0;
   br_cur <= 20'sd0; bi_cur <= 20'sd0; burst_ok <= 1'b0;
   acc_cnt <= 9'd0; acc_p_m1 <= 24'd0; acc_p_0 <= 24'd0; acc_p_p1 <= 24'd0;
   acc_b_re <= 24'sd0; acc_b_im <= 24'sd0;
   snap_seq <= 16'd0; snap_p_m1 <= 24'd0; snap_p_0 <= 24'd0; snap_p_p1 <= 24'd0;
   snap_b_re <= 24'sd0; snap_b_im <= 24'sd0;
  end else begin
   // --- Stage 1: Coarse 1-lag conjugate product ---
   lag_v <= in_valid && prev_valid;
   if (in_valid) begin
    lag_r <= 25'(cur_id) * 25'(prev_i) + 25'(cur_qd) * 25'(prev_q);
    lag_x <= 25'(cur_qd) * 25'(prev_i) - 25'(cur_id) * 25'(prev_q);
    lag_g <= in_good;
    lag_i <= cur_i;
    lag_q <= cur_q;
    prev_valid <= 1'b1;
    prev_i     <= cur_id;
    prev_q     <= cur_qd;
   end

   // --- Stage 2: HSYNC rising-edge detector & 67-sample burst capture ---
   buf_ready <= 1'b0;
   if (lag_v) begin
    if (cooldown != 12'd0) cooldown <= cooldown - 12'd1;

    if (cap_active) begin
     if (cap_t >= 7'd38 && !lag_g) cap_good_all <= 1'b0;
     if (cap_t == 7'd104) begin
      cap_active <= 1'b0;
      if (cap_good_all && lag_g && st == F_IDLE) buf_ready <= 1'b1;
     end else begin
      cap_t <= cap_t + 7'd1;
     end
    end else if (is_sync_c) begin
     sync_gap <= 3'd0;
     if (sync_run < 9'd511) sync_run <= sync_run + 9'd1;
    end else begin
     if (sync_run >= 9'd135 && sync_run <= 9'd235 && cooldown == 12'd0 && st == F_IDLE) begin
      // Confirmed 4.7 us HSYNC rising edge -> begin 38-sample wait + 67-sample burst capture
      cap_active   <= 1'b1;
      cap_good_all <= 1'b1;
      cap_t        <= 7'd1;
      cooldown     <= 12'd2000;
      sync_run     <= 9'd0;
      sync_gap     <= 3'd0;
     end else if (sync_run != 9'd0 && sync_gap < 3'd3) begin
      // Allow up to 3 isolated noise samples inside HSYNC tip without resetting pulse width
      sync_gap <= sync_gap + 3'd1;
      if (sync_run < 9'd511) sync_run <= sync_run + 9'd1;
     end else begin
      sync_run <= 9'd0;
      sync_gap <= 3'd0;
     end
    end
   end

   // --- Stage 3: Sequential 1-DSP 3-Tone DFT & Bispectrum FSM ---
   case (st)
    F_IDLE: begin
     pipe_v <= 1'b0;
     if (buf_ready) begin
      st    <= F_DFT_R;
      tone  <= 2'd0;
      k_idx <= 7'd0;
     end
    end

    F_DFT_R, F_DFT_I: begin
     pipe_v     <= (k_idx < 7'(N_WIN));
     pipe_first <= (k_idx == 7'd0);
     if (k_idx == 7'(N_WIN + 1)) begin
      // MAC output holds final 67-sample sum!
      if (st == F_DFT_R) begin
       Jr[tone] <= 33'($signed(mac_out[32:0]));
       st       <= F_DFT_I;
       k_idx    <= 7'd0;
      end else begin
       Ji[tone] <= 33'($signed(mac_out[32:0]));
       k_idx    <= 7'd0;
       if (tone == 2'd2) begin
        norm_first <= 1'b1;
        st <= F_NORM;
       end else begin
        tone <= tone + 2'd1;
        st   <= F_DFT_R;
       end
      end
     end else begin
      k_idx <= k_idx + 7'd1;
     end
    end

    F_NORM: begin
     norm_first <= 1'b0;
     if (norm_first && j0_small_c) begin
      st <= F_IDLE;
     end else if (j0_big_c) begin
      for (int t = 0; t < 3; t++) begin
       Jr[t] <= Jr[t] >>> 1;
       Ji[t] <= Ji[t] >>> 1;
      end
     end else begin
      bstep <= 4'd0;
      st    <= F_BISP;
     end
    end

    F_BISP: begin
     // Capture previous bstep's 1-cycle registered MAC output
     case (bstep)
      4'd1: pm1_cur <= mac_out[21:0];
      4'd2: p0_cur  <= mac_out[21:0];
      4'd3: pp1_cur <= mac_out[21:0];
      4'd4: q1r     <= 18'(($signed(mac_out[25:0]) + 26'sd64) >>> 7);
      4'd5: q1i     <= 18'(($signed(mac_out[25:0]) + 26'sd64) >>> 7);
      4'd6: q2r     <= 18'(($signed(mac_out[25:0]) + 26'sd256) >>> 9);
      4'd7: q2i     <= 18'(($signed(mac_out[25:0]) + 26'sd256) >>> 9);
      4'd9: br_cur  <= 20'(($signed(mac_out[27:0]) + 28'sd32) >>> 6);
      4'd10: bi_cur <= 20'(($signed(mac_out[27:0]) + 28'sd32) >>> 6);
      default: ;
     endcase
     if (bstep == 4'd10) begin
      burst_ok <= (pm1_cur >= (p0_cur >> 9)); // Reject burstless B&W / VBI lines
      st       <= F_ACC;
     end else begin
      bstep <= bstep + 4'd1;
     end
    end

    F_ACC: begin
     if (burst_ok) begin
      logic [23:0] np_m1, np_0, np_p1;
      logic signed [23:0] nb_re, nb_im;
      np_m1 = uadd24(acc_p_m1, {4'd0, pm1_cur[21:2]});
      np_0  = uadd24(acc_p_0,  {6'd0, p0_cur[21:4]});
      np_p1 = uadd24(acc_p_p1, {4'd0, pp1_cur[21:2]});
      nb_re = sadd24(acc_b_re, 24'(br_cur));
      nb_im = sadd24(acc_b_im, 24'(bi_cur));
      if (acc_cnt == 9'(BURST_BATCH - 1)) begin
       snap_seq  <= snap_seq + 16'd1;
       snap_p_m1 <= np_m1;
       snap_p_0  <= np_0;
       snap_p_p1 <= np_p1;
       snap_b_re <= nb_re;
       snap_b_im <= nb_im;
       acc_cnt   <= 9'd0;
       acc_p_m1  <= 24'd0; acc_p_0 <= 24'd0; acc_p_p1 <= 24'd0;
       acc_b_re  <= 24'sd0; acc_b_im <= 24'sd0;
      end else begin
       acc_cnt   <= acc_cnt + 9'd1;
       acc_p_m1  <= np_m1; acc_p_0 <= np_0; acc_p_p1 <= np_p1;
       acc_b_re  <= nb_re; acc_b_im <= nb_im;
      end
     end
     st <= F_IDLE;
    end

    default: st <= F_IDLE;
   endcase
  end
 end
endmodule
