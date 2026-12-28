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
 parameter integer BURST_BATCH = 256,
 parameter bit PAL_MODE = 1'b0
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

 // Single shared 512x28 M20K:
 //   [0..200]:   DFT ROM ({4'd0, sin12, cos12} for 3 tones x 67 samples)
 //   [256..322]: 67-sample burst capture buffer ({i14, q14})
 // Burst writes (st==F_IDLE) never overlap with DFT reads (st==F_DFT_R/I) -> 1 M20K instead of 2!
 (* ramstyle = "M20K,no_rw_check" *) logic [27:0] shared_mem [0:511];
 initial $readmemh(DFT_ROM_FILE, shared_mem);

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

 logic signed [24:0] lag_r, lag_x;
 logic               lag_v, lag_g;
 logic signed [13:0] lag_i, lag_q;

 wire signed [19:0] lag_rs = lag_r[24:5];
 wire signed [19:0] lag_xs = lag_x[24:5];
 // Coarse HSYNC check:
 //   NTSC (< 7.85 MHz): 8*X < 23*R
 //   PAL  (< 6.885 MHz, separating 6.76 MHz sync tip from 7.10 MHz blanking/burst): 8*X < 15*R
 wire signed [24:0] x8     = {{2{lag_xs[19]}}, lag_xs, 3'd0};
 wire signed [24:0] r23    = PAL_MODE ? ((25'(lag_rs) <<< 4) - 25'(lag_rs))
                                      : ((25'(lag_rs) <<< 4) + (25'(lag_rs) <<< 3) - 25'(lag_rs));
 wire signed [20:0] rpx    = 21'(lag_rs) + 21'(lag_xs);
 wire               is_sync_c = lag_g && (lag_rs > 20'sd0) && (lag_xs > 20'sd0) && (x8 < r23) && (rpx > 21'sd2);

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
  F_DFT_R = 3'd1, // Compute Jr[tone] = sum(si*cos - sq*sin), 67 samples x 2 clks
  F_DFT_I = 3'd2, // Compute Ji[tone] = sum(si*sin + sq*cos), 67 samples x 2 clks
  F_NORM  = 3'd3, // Barrel-shift normalize (J_m1, J_0, J_p1) by MSB of |J_0|
  F_BISP  = 3'd4  // 11-cycle sequential bispectrum + in-flight batch accumulation on same 1 DSP
 } fsm_t;
 fsm_t st;

 logic [1:0] tone;      // 0: 4.52 MHz, 1: 8.10 MHz, 2: 11.68 MHz
 logic [6:0] k_idx;     // 0..67
 logic       dft_sub;   // 0: read buf[k_idx], 1: read rom[tone, k_idx]
 logic [3:0] bstep;

 logic [27:0] buf_q, mem_q;
 logic        pipe_v, pipe_first;

 wire [7:0] tone_base   = (tone == 2'd0) ? 8'd0 : (tone == 2'd1) ? 8'd67 : 8'd134;
 wire [6:0] rd_buf_addr = (k_idx < 7'(N_WIN)) ? k_idx : 7'd0;
 wire [7:0] rd_rom_addr = tone_base + {1'b0, rd_buf_addr};
 wire [8:0] mem_raddr   = dft_sub ? {1'b0, rd_rom_addr} : {2'b10, rd_buf_addr};

 always_ff @(posedge clk) begin
  if (cap_wr_en) shared_mem[{2'b10, cap_wr_addr}] <= {lag_i, lag_q};
  mem_q <= shared_mem[mem_raddr];
  if ((st == F_DFT_R || st == F_DFT_I) && dft_sub && (k_idx < 7'(N_WIN))) buf_q <= mem_q;
 end

 wire signed [13:0] b_i = $signed(buf_q[27:14]);
 wire signed [13:0] b_q = $signed(buf_q[13:0]);
 wire signed [11:0] r_c = $signed(mem_q[11:0]);
 wire signed [11:0] r_s = $signed(mem_q[23:12]);

 // Raw DFT results as a 6-stage sequential shift ring {Jr0, Ji0, Jr1, Ji1, Jr2, Ji2} (1 shared CE!)
 logic signed [32:0] j_ring [0:5];
 wire signed [10:0] jr0 = j_ring[0][10:0], ji0 = j_ring[1][10:0];
 wire signed [10:0] jr1 = j_ring[2][10:0], ji1 = j_ring[3][10:0];
 wire signed [10:0] jr2 = j_ring[4][10:0], ji2 = j_ring[5][10:0];
 logic signed [17:0] q1r, q1i, q2r, q2i;
 logic [21:0]        pm1_cur;
 logic               norm_first;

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

 // Factored sign negation & shared Jr/Ji indexing -> eliminates duplicate 18-bit negators & wide muxes!
 always_comb begin
  logic signed [17:0] ax_u, bx_u;
  logic neg_a, neg_b;
  mac_en  = 1'b0;
  mac_acc = 1'b0;
  ax_u    = 18'sd0; mac_ay = 18'sd0;
  bx_u    = 18'sd0; mac_by = 18'sd0;
  neg_a   = 1'b0;   neg_b  = 1'b0;
  if ((st == F_DFT_R || st == F_DFT_I) && pipe_v) begin
   mac_en  = 1'b1;
   mac_acc = !pipe_first;
   ax_u    = 18'(b_i);
   bx_u    = 18'(b_q);
   mac_ay  = (st == F_DFT_R) ? 18'(r_c) : 18'(r_s);
   mac_by  = (st == F_DFT_R) ? 18'(r_s) : 18'(r_c);
   neg_b   = (st == F_DFT_R);
  end else if (st == F_BISP) begin
   mac_en = (bstep <= 4'd9 && bstep != 4'd7);
   case (bstep)
    4'd0: begin ax_u = 18'(jr0); mac_ay = 18'(jr0); bx_u = 18'(ji0); mac_by = 18'(ji0); end
    4'd1: begin ax_u = 18'(jr1); mac_ay = 18'(jr1); bx_u = 18'(ji1); mac_by = 18'(ji1); end
    4'd2: begin ax_u = 18'(jr2); mac_ay = 18'(jr2); bx_u = 18'(ji2); mac_by = 18'(ji2); end
    4'd3: begin ax_u = 18'(jr2); mac_ay = 18'(jr0); bx_u = 18'(ji2); mac_by = 18'(ji0); neg_b = 1'b1; end
    4'd4: begin ax_u = 18'(jr2); mac_ay = 18'(ji0); bx_u = 18'(ji2); mac_by = 18'(jr0); end
    4'd5: begin ax_u = 18'(jr1); mac_ay = 18'(jr1); bx_u = 18'(ji1); mac_by = 18'(ji1); neg_b = 1'b1; end
    4'd6: begin ax_u = 18'(jr1); mac_ay = 18'(ji1); bx_u = 18'(jr1); mac_by = 18'(ji1); end
    4'd8: begin ax_u = q1r;      mac_ay = q2r;      bx_u = q1i;      mac_by = q2i;      neg_a = 1'b1; neg_b = 1'b1; end
    4'd9: begin ax_u = q1i;      mac_ay = q2r;      bx_u = q1r;      mac_by = q2i;      neg_a = 1'b1; end
    default: ;
   endcase
  end
  mac_ax = neg_a ? -ax_u : ax_u;
  mac_bx = neg_b ? -bx_u : bx_u;
 end

 // Zero-barrel-shifter in-place normalization flags: shift j_ring right 1 bit/cycle until |J_0| in [256..511]
 wire j0_small_c = (j_ring[2][32:8] == {25{j_ring[2][32]}}) && (j_ring[3][32:8] == {25{j_ring[3][32]}});
 wire j0_big_c   = (j_ring[2][32:9] != {24{j_ring[2][32]}}) || (j_ring[3][32:9] != {24{j_ring[3][32]}});
 wire dft_done_c = (st == F_DFT_R || st == F_DFT_I) && (k_idx == 7'(N_WIN)) && dft_sub;
 wire norm_shr_c = (st == F_NORM) && !(norm_first && j0_small_c) && j0_big_c;

 // Shared single 28-bit rounding adder across all 6 bispectrum products (+64 / +256 / +32)
 wire signed [27:0] mac_rnd   = $signed(mac_out[27:0])
                              + ((bstep <= 4'd5) ? 28'sd64 : (bstep <= 4'd7) ? 28'sd256 : 28'sd32);
 wire signed [19:0] bisp_q_c  = 20'(mac_rnd >>> 6);
 wire               burst_ok_c = (pm1_cur >= (mac_out[21:0] >> 9));

 // Batch accumulators (ONE shared 25-bit saturating adder driven in-flight during F_BISP!)
 logic [8:0]         acc_cnt;
 logic [23:0]        acc_p_m1, acc_p_0, acc_p_p1;
 logic signed [23:0] acc_b_re, acc_b_im;

 // Reset-free datapath registers (eliminates !reset CE fanout from ~450 FFs!)
 always_ff @(posedge clk) begin
  if (in_valid) begin
   lag_r  <= (cur_id * prev_i) + (cur_qd * prev_q);
   lag_x  <= (cur_qd * prev_i) - (cur_id * prev_q);
   lag_i  <= cur_i;
   lag_q  <= cur_q;
   prev_i <= cur_id;
   prev_q <= cur_qd;
  end

  if (dft_done_c || norm_shr_c) begin
   for (int t = 0; t < 5; t++) begin
    j_ring[t] <= dft_done_c ? j_ring[t + 1] : (j_ring[t] >>> 1);
   end
   j_ring[5] <= dft_done_c ? 33'($signed(mac_out[32:0])) : (j_ring[5] >>> 1);
  end

  if (st == F_BISP) begin
   case (bstep)
    4'd1: pm1_cur <= mac_out[21:0];
    4'd4: q1r     <= 18'(mac_rnd >>> 7);
    4'd5: q1i     <= 18'(mac_rnd >>> 7);
    4'd6: q2r     <= 18'(mac_rnd >>> 9);
    4'd7: q2i     <= 18'(mac_rnd >>> 9);
    default: ;
   endcase
  end
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   prev_valid <= 1'b0;
   lag_v <= 1'b0; lag_g <= 1'b0;
   sync_run <= 9'd0; sync_gap <= 3'd0; cooldown <= 12'd0;
   cap_active <= 1'b0; cap_good_all <= 1'b0; cap_t <= 7'd0; buf_ready <= 1'b0;
   st <= F_IDLE; tone <= 2'd0; k_idx <= 7'd0; dft_sub <= 1'b0; bstep <= 4'd0;
   norm_first <= 1'b0;
   pipe_v <= 1'b0; pipe_first <= 1'b0;
   acc_cnt <= 9'd0; acc_p_m1 <= 24'd0; acc_p_0 <= 24'd0; acc_p_p1 <= 24'd0;
   acc_b_re <= 24'sd0; acc_b_im <= 24'sd0;
   snap_seq <= 16'd0; snap_p_m1 <= 24'd0; snap_p_0 <= 24'd0; snap_p_p1 <= 24'd0;
   snap_b_re <= 24'sd0; snap_b_im <= 24'sd0;
  end else begin
   // --- Stage 1: Coarse 1-lag control ---
   lag_v <= in_valid && prev_valid;
   if (in_valid) begin
    lag_g      <= in_good;
    prev_valid <= 1'b1;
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
      cap_active   <= 1'b1;
      cap_good_all <= 1'b1;
      cap_t        <= 7'd1;
      cooldown     <= 12'd2000;
      sync_run     <= 9'd0;
      sync_gap     <= 3'd0;
     end else if (sync_run != 9'd0 && sync_gap < 3'd3) begin
      sync_gap <= sync_gap + 3'd1;
      if (sync_run < 9'd511) sync_run <= sync_run + 9'd1;
     end else begin
      sync_run <= 9'd0;
      sync_gap <= 3'd0;
     end
    end
   end

   // --- Stage 3: Sequential 1-DSP 3-Tone DFT & In-Flight Bispectrum FSM ---
   case (st)
    F_IDLE: begin
     pipe_v  <= 1'b0;
     dft_sub <= 1'b0;
     if (buf_ready) begin
      st    <= F_DFT_R;
      tone  <= 2'd0;
      k_idx <= 7'd0;
     end
    end

    F_DFT_R, F_DFT_I: begin
     if (!dft_sub) begin
      dft_sub <= 1'b1;
      pipe_v  <= 1'b0;
     end else begin
      dft_sub <= 1'b0;
      if (k_idx < 7'(N_WIN)) begin
       pipe_v     <= 1'b1;
       pipe_first <= (k_idx == 7'd0);
       k_idx      <= k_idx + 7'd1;
      end else begin
       pipe_v <= 1'b0;
       k_idx  <= 7'd0;
       if (st == F_DFT_R) begin
        st <= F_DFT_I;
       end else if (tone == 2'd2) begin
        norm_first <= 1'b1;
        st         <= F_NORM;
       end else begin
        tone <= tone + 2'd1;
        st   <= F_DFT_R;
       end
      end
     end
    end

    F_NORM: begin
     norm_first <= 1'b0;
     if (norm_first && j0_small_c) begin
      st <= F_IDLE;
     end else if (!j0_big_c) begin
      bstep <= 4'd0;
      st    <= F_BISP;
     end
    end

    F_BISP: begin
     logic signed [24:0] add_a, add_b, add_s;
     logic [23:0]        ua_r;
     logic signed [23:0] sa_r;
     logic               last_batch;
     last_batch = (acc_cnt == 9'(BURST_BATCH - 1));
     case (bstep)
      4'd2:    begin add_a = {1'b0, acc_p_0};  add_b = {7'd0, mac_out[21:4]}; end
      4'd3:    begin add_a = {1'b0, acc_p_p1}; add_b = {5'd0, mac_out[21:2]}; end
      4'd4:    begin add_a = {1'b0, acc_p_m1}; add_b = {5'd0, pm1_cur[21:2]}; end
      4'd9:    begin add_a = 25'(acc_b_re);    add_b = 25'(bisp_q_c);         end
      default: begin add_a = 25'(acc_b_im);    add_b = 25'(bisp_q_c);         end
     endcase
     add_s = add_a + add_b;
     ua_r  = add_s[24] ? 24'hffffff : add_s[23:0];
     sa_r  = (add_s > 25'sd8388607) ? 24'sd8388607 : ((add_s < -25'sd8388608) ? -24'sd8388608 : add_s[23:0]);

     if (bstep == 4'd2 && !burst_ok_c) begin
      st <= F_IDLE;
     end else begin
      case (bstep)
       4'd2: acc_p_0  <= ua_r;
       4'd3: acc_p_p1 <= ua_r;
       4'd4: acc_p_m1 <= ua_r;
       4'd9: acc_b_re <= sa_r;
       4'd10: begin
        if (last_batch) begin
         // Atomic 1-cycle snapshot of all 5 words + snap_seq (0 extra staging FFs!)
         snap_p_0  <= acc_p_0;
         snap_p_p1 <= acc_p_p1;
         snap_p_m1 <= acc_p_m1;
         snap_b_re <= acc_b_re;
         snap_b_im <= sa_r;
         snap_seq  <= snap_seq + 16'd1;
         acc_p_0   <= 24'd0;
         acc_p_p1  <= 24'd0;
         acc_p_m1  <= 24'd0;
         acc_b_re  <= 24'sd0;
         acc_b_im  <= 24'sd0;
         acc_cnt   <= 9'd0;
        end else begin
         acc_b_im <= sa_r;
         acc_cnt  <= acc_cnt + 9'd1;
        end
       end
       default: ;
      endcase
      if (bstep == 4'd10) st <= F_IDLE;
      else                bstep <= bstep + 4'd1;
     end
    end

    default: st <= F_IDLE;
   endcase
  end
 end
endmodule
