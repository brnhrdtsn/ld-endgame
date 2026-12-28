// NTSC Line 20 (IEC 61880 / EIAJ CPR-1204 WSS & CGMS-A) and
// Line 21 (CEA-608 Closed Captions) hardware VBI slicer.
// Taps comb3d_board_frontend TBC output (Q12 IRE, 910 samples/line @ 4*fsc).
// Uses compact 10-bit Q2 IRE (0.25 IRE LSB, -128..+127.75 IRE) and shares the
// 8-sample boxcar accumulator & slice threshold between mutually exclusive
// Line 20 (slot 19) and Line 21 (slot 20) to stay ~150 ALMs, 1 M20K, 0 DSPs.
module vbi_cc_wss_decoder #(
 parameter bit PAL_MODE = 1'b0
)(
 input  logic               clk,
 input  logic               reset,
 input  logic               in_valid,
 input  logic               in_ready,
 input  logic               in_good,
 input  logic               in_known,
 input  logic               in_parity,
 input  logic [8:0]         in_slot,
 input  logic [9:0]         in_pixel,
 input  logic signed [23:0] in_sample,
 input  logic               in_repaired = 1'b0,
 input  logic               cc_pop,
 output wire  [23:0]        cc_word,
 output wire  [23:0]        wss_word,
 output wire  [23:0]        ped_word,
 output wire  [23:0]        do_word
);
 wire accepted = in_valid && in_ready;
 // Q2 IRE (1 IRE = 4 counts, range -128..+127.75 IRE): compact 10-bit signed arithmetic (0 DSPs)
 wire signed [13:0] smp_q2_raw = $signed(in_sample[23:10]);
 wire signed [9:0]  smp_q2     = (smp_q2_raw > 14'sd511)  ?  10'sd511 :
                                 (smp_q2_raw < -14'sd512) ? -10'sd512 :
                                                            smp_q2_raw[9:0];

 // =========================================================================
 // Shared line slicer datapath (Line 20 slot 19 & Line 21 slot 20 never overlap)
 // =========================================================================
 localparam logic signed [9:0] WSS_EDGE_HI  = 10'sd144; // 36 IRE
 localparam logic signed [9:0] WSS_EDGE_LO  = 10'sd96;  // 24 IRE
 localparam logic signed [9:0] WSS_REF1_MIN = 10'sd160; // 40 IRE
 localparam logic signed [9:0] WSS_REF0_MAX = 10'sd72;  // 18 IRE

 localparam logic signed [9:0] CC_CRI_HI    = 10'sd120; // 30 IRE
 localparam logic signed [9:0] CC_CRI_LO    = 10'sd72;  // 18 IRE
 localparam logic signed [9:0] CC_PP_MIN    = 10'sd80;  // >= 20 IRE CRI p-p
 localparam logic [11:0]       CC_BIT_Q4    = 12'd455;  // 28.4375 * 16 EXACT
 // ITU-R BT.1119 PAL Line 23 WSS @ 17.734475 MHz:
 //   5.0 MHz chip = 3.546895 samples = 908/256 (0.0027 sample error over 137 chips!)
 //   24-chip start code = 24'h1E3C1F, followed by 14 x 6-chip biphase-L bits (0=000111, 1=111000)
 localparam logic [11:0]       PAL_CHIP_Q8   = 12'd908;
 localparam logic [11:0]       PAL_HALF_Q8   = 12'd454;
 localparam logic [23:0]       PAL_START_SC  = 24'h1E3C1F;
 // ITU-R BT.653 System B / ETS 300 706 WST Teletext @ 17.734475 MHz:
 //   6.937500 Mbit/s NRZ = 2.556321 samples/bit = 10471/4096 (0.027 sample open-loop drift over 360 bits)
 //   16-bit CRI (1010...) + 8-bit framing code 0x27 (LSB-first) -> 12'h275 lock pattern
 localparam logic [13:0]       TTX_BIT_Q12   = 14'd10471;
 localparam logic [13:0]       TTX_HALF_Q12  = 14'd5235;
 localparam logic [11:0]       TTX_SYNC_PAT  = 12'h275;
 localparam logic signed [9:0] TTX_PP_MIN    = 10'sd100; // >= 25 IRE CRI p-p
 localparam integer            FIFO_AW       = PAL_MODE ? 10 : 4;
 localparam integer            FIFO_DEPTH    = 1 << FIFO_AW;
 localparam logic [FIFO_AW:0]  FIFO_FULL     = FIFO_DEPTH[FIFO_AW:0];
 localparam logic [8:0]        AGE_SLOT      = PAL_MODE ? 9'd22  : 9'd21;
 localparam logic [8:0]        LATCH_SLOT    = PAL_MODE ? 9'd300 : 9'd253;
 localparam logic [8:0]        ACT_SLOT_LO   = PAL_MODE ? 9'd23  : 9'd21;
 localparam logic [8:0]        ACT_SLOT_HI   = PAL_MODE ? 9'd309 : 9'd260;
 localparam logic [9:0]        ACT_PX_LO     = PAL_MODE ? 10'd84 : 10'd134;
 localparam logic [9:0]        ACT_PX_HI     = PAL_MODE ? 10'd1008 : 10'd894;
 localparam logic [8:0]        PED_SLOT_LO   = PAL_MODE ? 9'd30  : 9'd28;
 localparam logic [8:0]        PED_SLOT_HI   = PAL_MODE ? 9'd300 : 9'd252;
 localparam logic [9:0]        PED_PX_LO     = PAL_MODE ? 10'd140 : 10'd180;
 localparam logic [9:0]        PED_PX_HI     = PAL_MODE ? 10'd950 : 10'd835;

 typedef enum logic [2:0] {
  S_IDLE   = 3'd0,
  S_W_WAIT = 3'd1,
  S_W_REF1 = 3'd2,
  S_W_REF0 = 3'd3,
  S_W_BITS = 3'd4,
  S_C_CRI  = 3'd5,
  S_C_STRT = 3'd6,
  S_C_DATA = 3'd7
 } slicer_state_t;

 slicer_state_t      st;
 logic               v_slice;
 logic signed [12:0] v_acc;      // 8-sample boxcar sum (Q2 IRE * 8)
 logic signed [9:0]  v_thr;      // adaptive midpoint threshold (Q2 IRE)
 logic signed [9:0]  v_hi, v_lo; // ref1 / CRI max & min (Q2 IRE)
 logic [4:0]         v_sub;      // WSS bit sub-counter (0..31)
 logic [4:0]         v_bit_idx;  // WSS 0..19 or CC 0..16 (0=start bit, 1..16=data bits)
 logic [5:0]         w_crc;
 logic [15:0]        v_sr;       // shared shift register (14b WSS or 16b CC)
 // PAL Line 23 WSS 5 MHz chip-slicer registers (unused/pruned in NTSC!)
 logic [23:0]        pal_sc_sr;
 logic [2:0]         pal_chip_sub;
 logic               pal_chip_sampled;
 logic               pal_bits_ok;
 logic signed [14:0] pal_h1_acc, pal_h2_acc;
 // PAL WST Teletext 6.9375 Mbit/s NRZ slicer registers (unused/pruned in NTSC!)
 logic signed [9:0]  smp_prev_q2;
 logic [13:0]        ttx_ph_q12;
 logic [11:0]        ttx_sync_sr;
 logic [4:0]         ttx_word_idx; // 0..20 (21 x 16-bit words = 42 bytes per packet)
 logic [3:0]         ttx_bit_sub;  // 0..15 within current 16-bit word
 logic               ttx_locked_edge;

 // ETS 300 706 Section 8.2 Hamming-8/4 validity check (accepts 0-bit and 1-bit correctable, rejects 2-bit error)
 function automatic logic ham84_ok(input logic [7:0] b);
  logic pa, pb, pc, pd;
  pa = b[0] ^ b[1] ^ b[5] ^ b[7];
  pb = b[2] ^ b[1] ^ b[3] ^ b[7];
  pc = b[4] ^ b[1] ^ b[3] ^ b[5];
  pd = ^b;
  ham84_ok = (!pd) || (pa && pb && pc);
 endfunction

 // 4-point linear interpolation between smp_prev_q2 (f=0) and smp_q2 (f=4), 0 DSPs!
 function automatic logic signed [9:0] lerp4_q2(
  input logic signed [9:0] s0,
  input logic signed [9:0] s1,
  input logic [2:0]        f3
 );
  logic signed [12:0] acc;
  case (f3)
   3'd0:    lerp4_q2 = s0;
   3'd1:    begin acc = 13'(s0) + (13'(s0) <<< 1) + 13'(s1) + 13'sd2; lerp4_q2 = acc[11:2]; end
   3'd2:    begin acc = (13'(s0) <<< 1) + (13'(s1) <<< 1) + 13'sd2;   lerp4_q2 = acc[11:2]; end
   3'd3:    begin acc = 13'(s0) + (13'(s1) <<< 1) + 13'(s1) + 13'sd2; lerp4_q2 = acc[11:2]; end
   default: lerp4_q2 = s1;
  endcase
 endfunction

 // Estimate sub-sample crossing age (Q12 samples since crossing between s0 and s1)
 function automatic logic [13:0] cross_age_q12(
  input logic signed [9:0] s0,
  input logic signed [9:0] s1,
  input logic signed [9:0] thr
 );
  logic signed [10:0] da, db;
  logic [10:0] ua, ub;
  da = 11'(thr) - 11'(s0);
  db = 11'(s1)  - 11'(thr);
  ua = da[10] ? 11'(-da) : 11'(da);
  ub = db[10] ? 11'(-db) : 11'(db);
  if (({1'b0, ua} + {ua, 1'b0}) < {1'b0, ub})      cross_age_q12 = 14'd3584; // 0.875 smp ago
  else if (ua < ub)                                cross_age_q12 = 14'd2560; // 0.625 smp ago
  else if (({1'b0, ub} + {ub, 1'b0}) < {1'b0, ua}) cross_age_q12 = 14'd512;  // 0.125 smp ago
  else                                             cross_age_q12 = 14'd1536; // 0.375 smp ago
 endfunction

 // Line 20 WSS latched outputs
 logic               w_valid_r;
 logic [13:0]        w_data_r;
 logic [4:0]         w_seq_r;
 logic [5:0]         w_age_r;

 // Line 21 CC state + FIFO
 logic [3:0]         c_cri_edges;
 logic [5:0]         c_gap_run;  // reused for CRI edge_gap in S_C_CRI and low_run in S_C_STRT
 logic [11:0]        c_phase_q4;
 logic               c_parity_r;
 logic [5:0]         c_pres_age;
 logic               c_push_req;
 logic [16:0]        c_push_data;

 // Active-picture 16-pixel chroma-cancelled black-floor pedestal estimator (for Auto 0 IRE vs 7.5 IRE)
 // and live RF dropout event counter (sel=19 ped_word, sel=20 do_word).
 logic [3:0]         blk_cnt;
 logic               blk_ok;
 logic signed [13:0] blk_sum;
 logic signed [7:0]  ped_min1, ped_min2, ped_min_r;
 logic [7:0]         bin0_acc, bin75_acc;
 logic [4:0]         bin0_r, bin75_r;
 logic               ped_valid_r;
 logic [5:0]         ped_age_r;

 logic               prev_rep, line_had_do, field_latched;
 logic [5:0]         do_lines_acc;
 logic [3:0]         do_sev_r;
 logic [15:0]        do_runs_r;

 wire is_wss_line = in_known && (PAL_MODE ? (!in_parity && in_slot == 9'd22) : (in_slot == 9'd19));
 wire is_cc_line  = in_known && (PAL_MODE ? ((in_slot >= 9'd5 && in_slot <= 9'd21) || (in_parity && in_slot == 9'd22))
                                          : (in_slot == 9'd20));

 wire signed [9:0] v_avg = v_acc[12:3];
 wire v_bit_val = (v_avg >= v_thr);
 wire w_crc_fb  = v_bit_val ^ w_crc[0];
 wire [5:0] w_crc_next = {w_crc_fb, w_crc[5] ^ w_crc_fb, w_crc[4:1]};

 wire signed [9:0] edge_hi = (PAL_MODE && st == S_W_REF1) ? (v_thr + 10'sd16) :
                             (st == S_C_STRT) ? (v_thr + 10'sd16) :
                             (st == S_C_CRI)  ? CC_CRI_HI : WSS_EDGE_HI;
 wire signed [9:0] edge_lo = (PAL_MODE && st == S_W_REF1) ? (v_thr - 10'sd16) :
                             (st == S_C_STRT) ? (v_thr - 10'sd16) :
                             (st == S_C_CRI)  ? CC_CRI_LO : WSS_EDGE_LO;
 wire next_slice = !in_good ? v_slice :
                   (smp_q2 >= edge_hi) ? 1'b1 :
                   (smp_q2 <= edge_lo) ? 1'b0 : v_slice;

 // Circular CC/Teletext FIFO in 1 M20K (16-entry in NTSC, 1024-entry = 48 WST packets in PAL)
 (* ramstyle = "M20K, no_rw_check" *) logic [16:0] cc_fifo [0:FIFO_DEPTH-1];
 logic [FIFO_AW-1:0] f_wr, f_rd;
 logic [FIFO_AW:0]   f_cnt;
 logic [16:0] f_head, f_ram_q, f_byp_d;
 logic        f_byp_v;

 wire do_pop      = cc_pop && (f_cnt != '0);
 wire do_push     = c_push_req;
 wire do_overflow = do_push && !do_pop && (f_cnt == FIFO_FULL);
 wire [FIFO_AW-1:0] f_rd_addr = (do_pop || do_overflow) ? (f_rd + FIFO_AW'(2)) : (f_rd + FIFO_AW'(1));
 wire [16:0] f_next_word = f_byp_v ? f_byp_d : f_ram_q;

 always_ff @(posedge clk) begin
  if (do_push) cc_fifo[f_wr] <= c_push_data;
  f_ram_q <= cc_fifo[f_rd_addr];
 end

 always_ff @(posedge clk) begin
  c_push_req <= 1'b0;
  if (reset) begin
   st <= S_IDLE; v_slice <= 1'b0; v_acc <= 13'sd0; v_thr <= 10'sd100;
   v_hi <= -10'sd256; v_lo <= 10'sd511;
   v_sub <= 5'd0; v_bit_idx <= 5'd0; w_crc <= 6'h3F; v_sr <= 16'd0;
   pal_sc_sr <= 24'd0; pal_chip_sub <= 3'd0; pal_chip_sampled <= 1'b0;
   pal_bits_ok <= 1'b0; pal_h1_acc <= 15'sd0; pal_h2_acc <= 15'sd0;
   smp_prev_q2 <= 10'sd0; ttx_ph_q12 <= 14'd0; ttx_sync_sr <= 12'd0;
   ttx_word_idx <= 5'd0; ttx_bit_sub <= 4'd0; ttx_locked_edge <= 1'b0;
   w_valid_r <= 1'b0; w_data_r <= 14'd0; w_seq_r <= 5'd0; w_age_r <= 6'd0;
   c_cri_edges <= 4'd0; c_gap_run <= 6'd0; c_phase_q4 <= 12'd0;
   c_parity_r <= 1'b0; c_pres_age <= 6'd0; c_push_data <= 17'd0;
   blk_cnt <= 4'd0; blk_ok <= 1'b0; blk_sum <= 14'sd0;
   ped_min1 <= 8'sd127; ped_min2 <= 8'sd127; ped_min_r <= 8'sd127;
   bin0_acc <= 8'd0; bin75_acc <= 8'd0; bin0_r <= 5'd0; bin75_r <= 5'd0;
   ped_valid_r <= 1'b0; ped_age_r <= 6'd0;
   prev_rep <= 1'b0; line_had_do <= 1'b0; field_latched <= 1'b0; do_lines_acc <= 6'd0;
   do_sev_r <= 4'd0; do_runs_r <= 16'd0;
   f_wr <= '0; f_rd <= '0; f_cnt <= '0; f_head <= 17'd0;
   f_byp_v <= 1'b0; f_byp_d <= 17'd0;
  end else begin
   // --- CC/Teletext FIFO management ---
   f_byp_v <= do_push && (f_wr == f_rd_addr);
   f_byp_d <= c_push_data;
   if (do_push && do_pop) begin
    f_wr <= f_wr + FIFO_AW'(1);
    f_rd <= f_rd + FIFO_AW'(1);
    f_head <= (f_cnt == (FIFO_AW+1)'(1)) ? c_push_data : f_next_word;
   end else if (do_push) begin
    f_wr <= f_wr + FIFO_AW'(1);
    if (f_cnt == '0) begin
     f_head <= c_push_data;
     f_cnt  <= (FIFO_AW+1)'(1);
    end else if (f_cnt == FIFO_FULL) begin
     f_rd   <= f_rd + FIFO_AW'(1);
     f_head <= f_next_word;
    end else begin
     f_cnt <= f_cnt + (FIFO_AW+1)'(1);
    end
   end else if (do_pop) begin
    f_rd  <= f_rd + FIFO_AW'(1);
    f_cnt <= f_cnt - (FIFO_AW+1)'(1);
    if (f_cnt > (FIFO_AW+1)'(1)) f_head <= f_next_word;
   end

   if (accepted) begin
    // Field boundary aging on slot 21 (NTSC) / slot 22 (PAL) pixel 0
    if (in_known && in_slot == AGE_SLOT && in_pixel == 10'd0) begin
     if (w_age_r != 6'd0) begin
      w_age_r <= w_age_r - 6'd1;
      if (w_age_r == 6'd1) begin
       w_valid_r <= 1'b0;
       w_data_r  <= 14'd0;
      end
     end
     if (c_pres_age != 6'd0) c_pres_age <= c_pres_age - 6'd1;
     if (ped_age_r != 6'd0) begin
      ped_age_r <= ped_age_r - 6'd1;
      if (ped_age_r == 6'd1) begin
       ped_valid_r <= 1'b0;
       ped_min_r   <= 8'sd127;
       bin0_r      <= 5'd0;
       bin75_r     <= 5'd0;
       do_sev_r    <= 4'd0;
      end
     end
    end

    // Active-picture RF dropout event counter & 16-pixel chroma-cancelled black-floor estimator
    if (in_pixel == 10'd0) begin
     prev_rep    <= 1'b0;
     line_had_do <= 1'b0;
     blk_cnt     <= 4'd0;
     blk_ok      <= 1'b1;
     blk_sum     <= 14'sd0;
     if (in_known && in_slot < 9'd128) begin
      field_latched <= 1'b0;
     end else if (in_known && in_slot >= LATCH_SLOT && !field_latched) begin
      field_latched <= 1'b1;
      ped_valid_r   <= 1'b1;
      ped_age_r     <= 6'd32;
      ped_min_r     <= ped_min2;
      bin0_r        <= bin0_acc[7:3];
      bin75_r       <= bin75_acc[7:3];
      do_sev_r      <= do_lines_acc[5:2];
      ped_min1      <= 8'sd127;
      ped_min2      <= 8'sd127;
      bin0_acc      <= 8'd0;
      bin75_acc     <= 8'd0;
      do_lines_acc  <= 6'd0;
     end
    end else if (in_known && in_slot >= ACT_SLOT_LO && in_slot <= ACT_SLOT_HI && in_pixel >= ACT_PX_LO && in_pixel < ACT_PX_HI) begin
     prev_rep <= in_repaired;
     if (in_repaired && !prev_rep) do_runs_r <= do_runs_r + 16'd1;
     if (in_repaired && !line_had_do) begin
      line_had_do <= 1'b1;
      if (do_lines_acc != 6'd63) do_lines_acc <= do_lines_acc + 6'd1;
     end
     // 16-pixel chroma-cancelled blocks across interior picture
     if (in_slot >= PED_SLOT_LO && in_slot <= PED_SLOT_HI && in_pixel >= PED_PX_LO && in_pixel <= PED_PX_HI) begin
      logic signed [13:0] next_sum;
      logic               next_ok;
      next_sum = (blk_cnt == 4'd0) ? 14'(smp_q2) : (blk_sum + 14'(smp_q2));
      next_ok  = (blk_cnt == 4'd0) ? (in_good && !in_repaired) : (blk_ok && in_good && !in_repaired);
      if (blk_cnt == 4'd15) begin
       blk_cnt <= 4'd0;
       blk_sum <= 14'sd0;
       blk_ok  <= 1'b1;
       if (next_ok) begin
        logic signed [9:0] avg16_q2;
        logic signed [7:0] avg16_clamped;
        avg16_q2 = next_sum[13:4];
        if (avg16_q2 >= -10'sd16) begin
         avg16_clamped = (avg16_q2 > 10'sd127) ? 8'sd127 : avg16_q2[7:0];
         if (avg16_clamped < ped_min1) begin
          ped_min2 <= ped_min1;
          ped_min1 <= avg16_clamped;
         end else if (avg16_clamped < ped_min2) begin
          ped_min2 <= avg16_clamped;
         end
        end
        if (avg16_q2 >= -10'sd8 && avg16_q2 <= 10'sd15) begin
         if (bin0_acc != 8'd255) bin0_acc <= bin0_acc + 8'd1;
        end else if (avg16_q2 >= 10'sd18 && avg16_q2 <= 10'sd42) begin
         if (bin75_acc != 8'd255) bin75_acc <= bin75_acc + 8'd1;
        end
       end
      end else begin
       blk_cnt <= blk_cnt + 4'd1;
       blk_sum <= next_sum;
       blk_ok  <= next_ok;
      end
     end
    end

    if (in_pixel == 10'd0) begin
     smp_prev_q2 <= smp_q2;
     v_slice     <= 1'b0;
     v_acc       <= 13'sd0;
     v_hi        <= -10'sd256;
     v_lo        <= 10'sd511;
     v_thr       <= 10'sd120;
     v_sub       <= 5'd0;
     v_bit_idx   <= 5'd0;
     w_crc       <= 6'h3F;
     v_sr        <= 16'd0;
     c_cri_edges <= 4'd0;
     c_gap_run   <= 6'd0;
     c_phase_q4  <= 12'd0;
     c_parity_r  <= in_parity;
     pal_sc_sr        <= 24'd0;
     pal_chip_sub     <= 3'd0;
     pal_chip_sampled <= 1'b0;
     pal_bits_ok      <= 1'b1;
     pal_h1_acc       <= 15'sd0;
     pal_h2_acc       <= 15'sd0;
     ttx_ph_q12       <= 14'd0;
     ttx_sync_sr      <= 12'd0;
     ttx_word_idx     <= 5'd0;
     ttx_bit_sub      <= 4'd0;
     ttx_locked_edge  <= 1'b0;
     st          <= is_wss_line ? S_W_WAIT : is_cc_line ? S_C_CRI : S_IDLE;
    end else if (st != S_IDLE) begin
     smp_prev_q2 <= smp_q2;
     v_slice <= next_slice;
     case (st)
      S_W_WAIT: begin
       if (PAL_MODE) begin
        // Wait for first rising edge of ITU-R BT.1119 Line 23 WSS run-in (~px 95, window 60..170)
        if (!is_wss_line || in_pixel > 10'd170) begin
         st <= S_IDLE;
        end else if (in_pixel >= 10'd60 && !v_slice && next_slice) begin
         v_hi             <= smp_q2;
         v_lo             <= 10'sd0;
         v_thr            <= 10'sd120; // 30 IRE initial slice until run-in refines midpoint
         c_phase_q4       <= 12'd256;  // 1 sample past rising edge
         pal_sc_sr        <= 24'd0;
         pal_chip_sampled <= 1'b0;
         st               <= S_W_REF1;
        end
       end else begin
        if (!is_wss_line || in_pixel > 10'd220) begin
         st <= S_IDLE;
        end else if (in_pixel >= 10'd130 && !v_slice && next_slice) begin
         v_sub <= 5'd1;
         v_acc <= 13'sd0;
         st    <= S_W_REF1;
        end
       end
      end

      S_W_REF1: begin
       if (PAL_MODE) begin
        // Edge-locked 5.0 MHz chip sampler over run-in + 24-chip start code (24'h1E3C1F)
        if (!is_wss_line || in_pixel > 10'd340) begin
         st <= S_IDLE;
        end else begin
         logic [11:0] ph_next;
         logic [23:0] sc_next;
         if (in_good && in_pixel <= 10'd210) begin
          if (smp_q2 > v_hi) v_hi <= smp_q2;
          if (smp_q2 < v_lo) v_lo <= smp_q2;
          if (in_pixel == 10'd190 && (11'(v_hi) - 11'(v_lo)) >= 11'sd120)
           v_thr <= 10'((11'(v_hi) + 11'(v_lo)) >>> 1);
         end
         sc_next = pal_sc_sr;
         ph_next = c_phase_q4 + 12'd256;
         if (next_slice != v_slice) begin
          // Complete any >half-elapsed chip on the old level before re-aligning to the new edge!
          if (!pal_chip_sampled && c_phase_q4 >= PAL_HALF_Q8) begin
           sc_next   = {pal_sc_sr[22:0], v_slice};
           pal_sc_sr <= sc_next;
          end
          c_phase_q4       <= 12'd128; // +0.5 sample past detected edge
          pal_chip_sampled <= 1'b0;
         end else begin
          if (!pal_chip_sampled && c_phase_q4 >= PAL_HALF_Q8) begin
           sc_next          = {pal_sc_sr[22:0], next_slice};
           pal_sc_sr        <= sc_next;
           pal_chip_sampled <= 1'b1;
          end
          if (ph_next >= PAL_CHIP_Q8) begin
           c_phase_q4       <= ph_next - PAL_CHIP_Q8;
           pal_chip_sampled <= 1'b0;
          end else begin
           c_phase_q4 <= ph_next;
          end
         end
         if (sc_next == PAL_START_SC && ((11'(v_hi) - 11'(v_lo)) >= 11'sd120)) begin
          pal_chip_sub <= 3'd0;
          v_bit_idx    <= 5'd0;
          v_sr         <= 16'd0;
          pal_h1_acc   <= 15'sd0;
          pal_h2_acc   <= 15'sd0;
          pal_bits_ok  <= 1'b1;
          if (next_slice != v_slice) begin
           // Edge into b0 already occurred: start b0 chip 0 immediately!
           c_phase_q4 <= 12'd128;
           st         <= S_W_BITS;
          end else if (ph_next >= PAL_CHIP_Q8) begin
           // Chip 23 already wrapped into b0 chip 0: start b0 immediately!
           c_phase_q4 <= ph_next - PAL_CHIP_Q8;
           st         <= S_W_BITS;
          end else begin
           // Finish remaining half-chip of start-code chip 23 in S_W_REF0
           c_phase_q4 <= ph_next;
           st         <= S_W_REF0;
          end
         end
        end
       end else begin
        if (v_sub >= 5'd12 && v_sub <= 5'd19) v_acc <= v_acc + 13'(smp_q2);
        if (v_sub == 5'd31) begin
         if (v_avg >= WSS_REF1_MIN) begin
          v_hi  <= v_avg;
          v_acc <= 13'sd0;
          v_sub <= 5'd0;
          st    <= S_W_REF0;
         end else begin
          st <= S_IDLE;
         end
        end else begin
         v_sub <= v_sub + 5'd1;
        end
       end
      end

      S_W_REF0: begin
       if (PAL_MODE) begin
        // Finish trailing half of start-code chip 23 before launching b0..b13 biphase-L integration
        if (c_phase_q4 + 12'd256 >= PAL_CHIP_Q8) begin
         c_phase_q4   <= c_phase_q4 + 12'd256 - PAL_CHIP_Q8;
         pal_chip_sub <= 3'd0;
         pal_h1_acc   <= 15'sd0;
         pal_h2_acc   <= 15'sd0;
         st           <= S_W_BITS;
        end else begin
         c_phase_q4 <= c_phase_q4 + 12'd256;
        end
       end else begin
        if (v_sub >= 5'd12 && v_sub <= 5'd19) v_acc <= v_acc + 13'(smp_q2);
        if (v_sub == 5'd31) begin
         if (v_avg <= WSS_REF0_MAX) begin
          v_thr     <= 10'((11'(v_hi) + 11'(v_avg)) >>> 1);
          v_acc     <= 13'sd0;
          v_sub     <= 5'd0;
          v_bit_idx <= 5'd0;
          w_crc     <= 6'h3F;
          st        <= S_W_BITS;
         end else begin
          st <= S_IDLE;
         end
        end else begin
         v_sub <= v_sub + 5'd1;
        end
       end
      end

      S_W_BITS: begin
       if (PAL_MODE) begin
        // 14 x 6-chip biphase-L data bits (b0..b13): chips 0..2 vs chips 3..5 differential correlation!
        // Skip boundary transition edges by integrating interior chips {0,1,2} vs {3,4,5} weighted by mid-chip.
        logic [11:0] ph_next;
        logic signed [14:0] h1_next, h2_next;
        h1_next = pal_h1_acc;
        h2_next = pal_h2_acc;
        if (pal_chip_sub == 3'd1 || (pal_chip_sub == 3'd0 && c_phase_q4 >= PAL_HALF_Q8) || (pal_chip_sub == 3'd2 && c_phase_q4 < PAL_HALF_Q8))
         h1_next = pal_h1_acc + 15'(smp_q2);
        else if (pal_chip_sub == 3'd4 || (pal_chip_sub == 3'd3 && c_phase_q4 >= PAL_HALF_Q8) || (pal_chip_sub == 3'd5 && c_phase_q4 < PAL_HALF_Q8))
         h2_next = pal_h2_acc + 15'(smp_q2);
        pal_h1_acc <= h1_next;
        pal_h2_acc <= h2_next;
        ph_next = c_phase_q4 + 12'd256;
        if (ph_next >= PAL_CHIP_Q8) begin
         c_phase_q4 <= ph_next - PAL_CHIP_Q8;
         if (pal_chip_sub == 3'd5) begin
          logic signed [15:0] diff_h;
          logic [15:0] abs_diff;
          logic b_dec, ok_now;
          logic [13:0] sr_next;
          diff_h   = 16'(h1_next) - 16'(h2_next);
          abs_diff = diff_h[15] ? 16'(-diff_h) : 16'(diff_h);
          b_dec    = !diff_h[15]; // 111000 (h1 > h2) = 1; 000111 (h2 > h1) = 0
          ok_now   = pal_bits_ok && (abs_diff >= 16'd320); // >= ~11 IRE average half-bit contrast over ~7 samples
          sr_next  = v_sr[13:0];
          sr_next[v_bit_idx[3:0]] = b_dec;
          v_sr[13:0]   <= sr_next;
          pal_bits_ok  <= ok_now;
          pal_chip_sub <= 3'd0;
          pal_h1_acc   <= 15'sd0;
          pal_h2_acc   <= 15'sd0;
          if (v_bit_idx == 5'd13) begin
           // ITU-R BT.1119 Group 1 odd parity check: b0 ^ b1 ^ b2 ^ b3 == 1
           if (ok_now && (^(sr_next[3:0]))) begin
            w_valid_r <= 1'b1;
            w_data_r  <= sr_next;
            w_seq_r   <= w_seq_r + 5'd1;
            w_age_r   <= 6'd32;
           end
           st <= S_IDLE;
          end else begin
           v_bit_idx <= v_bit_idx + 5'd1;
          end
         end else begin
          pal_chip_sub <= pal_chip_sub + 3'd1;
         end
        end else begin
         c_phase_q4 <= ph_next;
        end
       end else begin
        if (v_sub >= 5'd12 && v_sub <= 5'd19) v_acc <= v_acc + 13'(smp_q2);
        if (v_sub == 5'd31) begin
         w_crc <= w_crc_next;
         if (v_bit_idx < 5'd14) v_sr[v_bit_idx[3:0]] <= v_bit_val;
         v_acc <= 13'sd0;
         v_sub <= 5'd0;
         if (v_bit_idx == 5'd19) begin
          if (w_crc_next == 6'd0) begin
           w_valid_r <= 1'b1;
           w_data_r  <= v_sr[13:0];
           w_seq_r   <= w_seq_r + 5'd1;
           w_age_r   <= 6'd32;
          end
          st <= S_IDLE;
         end else begin
          v_bit_idx <= v_bit_idx + 5'd1;
         end
        end else begin
         v_sub <= v_sub + 5'd1;
        end
       end
      end

      S_C_CRI: begin
       if (PAL_MODE) begin
        // PAL WST Teletext (6.9375 Mbit/s NRZ): acquire CRI envelope, sub-sample phase, and 0x27 framing code!
        if (!is_cc_line || in_pixel > 10'd230) begin
         st <= S_IDLE;
        end else if (in_pixel >= 10'd55) begin
         logic signed [9:0] thr_cur, s_interp;
         logic signed [10:0] pp_cur;
         logic [13:0] ph_new, ph_wrap, edge_age, ph_next;
         logic [11:0] sr_next;
         logic        rising_e, falling_e, any_cross, bit_v;
         // Track CRI high/low envelope during early window (avoid letting idle blanking bias v_lo until first pulse)
         if (in_good && in_pixel <= 10'd185) begin
          if (smp_q2 > v_hi) v_hi <= smp_q2;
          if (smp_q2 < v_lo) v_lo <= smp_q2;
         end
         pp_cur  = 11'(v_hi) - 11'(v_lo);
         thr_cur = (pp_cur >= 11'(TTX_PP_MIN) && v_hi >= 10'sd100) ? 10'((11'(v_hi) + 11'(v_lo)) >>> 1) : 10'sd120;
         v_thr  <= thr_cur;

         rising_e  = (smp_prev_q2 < thr_cur)  && (smp_q2 >= thr_cur);
         falling_e = (smp_prev_q2 >= thr_cur) && (smp_q2 < thr_cur);
         any_cross = in_good && (rising_e || falling_e);

         if (c_gap_run != 6'd63) c_gap_run <= c_gap_run + 6'd1;
         if (in_good && rising_e) begin
          // Valid CRI rising period is 2 * T_bit = 5.11 samples (accept 4..7 samples)
          if (c_cri_edges == 4'd0 || (c_gap_run >= 6'd4 && c_gap_run <= 6'd7)) begin
           if (c_cri_edges != 4'd15) c_cri_edges <= c_cri_edges + 4'd1;
          end else if (c_cri_edges < 4'd5) begin
           c_cri_edges <= 4'd1;
          end
          c_gap_run <= 6'd0;
         end

         // Advance NCO and sample eye center with 4-point linear interpolation
         ph_new  = ttx_ph_q12 + 14'd4096;
         ph_wrap = (ph_new >= TTX_BIT_Q12) ? (ph_new - TTX_BIT_Q12) : ph_new;
         sr_next = ttx_sync_sr;
         if (ttx_locked_edge && (ttx_ph_q12 < TTX_HALF_Q12) && (ph_new >= TTX_HALF_Q12)) begin
          logic [13:0] frac_q12;
          logic [2:0]  f3;
          frac_q12 = TTX_HALF_Q12 - ttx_ph_q12;
          f3       = 3'((frac_q12 + 14'd512) >> 10);
          s_interp = lerp4_q2(smp_prev_q2, smp_q2, f3);
          bit_v    = (s_interp >= thr_cur);
          sr_next  = {bit_v, ttx_sync_sr[11:1]};
          ttx_sync_sr <= sr_next;
         end

         // Sub-sample zero-crossing phase lock during CRI (hard snap on first 3 edges, 50% DLL afterward)
         ph_next = ph_wrap;
         if (any_cross) begin
          edge_age = cross_age_q12(smp_prev_q2, smp_q2, thr_cur);
          if (!ttx_locked_edge || c_cri_edges <= 4'd3) begin
           ttx_locked_edge <= 1'b1;
           ph_next = edge_age;
          end else begin
           logic signed [15:0] err_s, adj_s;
           err_s = 16'($signed({2'b00, ph_wrap})) - 16'($signed({2'b00, edge_age}));
           if (err_s >  16'($signed({2'b00, TTX_HALF_Q12}))) err_s = err_s - 16'($signed({2'b00, TTX_BIT_Q12}));
           if (err_s < -16'($signed({2'b00, TTX_HALF_Q12}))) err_s = err_s + 16'($signed({2'b00, TTX_BIT_Q12}));
           adj_s = 16'($signed({2'b00, ph_wrap})) - (err_s >>> 1);
           if (adj_s < 16'sd0)                               adj_s = adj_s + 16'($signed({2'b00, TTX_BIT_Q12}));
           if (adj_s >= 16'($signed({2'b00, TTX_BIT_Q12})))  adj_s = adj_s - 16'($signed({2'b00, TTX_BIT_Q12}));
           ph_next = adj_s[13:0];
          end
         end
         ttx_ph_q12 <= ph_next;

         // Lock on exact 12-bit CRI tail + framing code (12'h275 = 0x27 preceded by 1010)
         if (c_cri_edges >= 4'd4 && pp_cur >= 11'(TTX_PP_MIN) && sr_next == TTX_SYNC_PAT) begin
          ttx_word_idx <= 5'd0;
          ttx_bit_sub  <= 4'd0;
          v_sr         <= 16'd0;
          st           <= S_C_DATA;
         end
        end
       end else begin
        if (!is_cc_line) begin
         st <= S_IDLE;
        end else begin
         if (in_good && in_pixel >= 10'd145 && in_pixel <= 10'd345) begin
          if (smp_q2 > v_hi) v_hi <= smp_q2;
          if (smp_q2 < v_lo) v_lo <= smp_q2;
         end
         if (c_gap_run != 6'd63) c_gap_run <= c_gap_run + 6'd1;
         if (in_pixel >= 10'd135 && in_pixel <= 10'd365 && !v_slice && next_slice) begin
          if (c_cri_edges == 4'd0 || (c_gap_run >= 6'd20 && c_gap_run <= 6'd38)) begin
           if (c_cri_edges != 4'd15) c_cri_edges <= c_cri_edges + 4'd1;
          end
          c_gap_run <= 6'd0;
         end
         if (in_pixel == 10'd355) begin
          if (c_cri_edges >= 4'd5 && (11'(v_hi) - 11'(v_lo)) >= 11'(CC_PP_MIN)) begin
           v_thr     <= 10'((11'(v_hi) + 11'(v_lo)) >>> 1);
           c_gap_run <= 6'd0;
           st        <= S_C_STRT;
          end else begin
           st <= S_IDLE;
          end
         end
        end
       end
      end

      S_C_STRT: begin
       if (!next_slice) begin
        if (c_gap_run != 6'd63) c_gap_run <= c_gap_run + 6'd1;
       end else if (!v_slice && next_slice) begin
        if (c_gap_run >= 6'd32 && in_pixel >= 10'd380 && in_pixel <= 10'd475) begin
         c_phase_q4 <= 12'd16;
         v_acc      <= 13'sd0;
         v_bit_idx  <= 5'd0; // 0 = verify start bit 1; 1..16 = 16 CEA-608 data bits
         st         <= S_C_DATA;
        end else begin
         c_gap_run <= 6'd0;
        end
       end
       if (in_pixel > 10'd475) st <= S_IDLE;
      end

      S_C_DATA: begin
       if (PAL_MODE) begin
        // PAL WST Teletext data: slice 42 bytes = 21 x 16-bit words (LSB-first) with gentle early-late DLL
        logic [13:0] ph_new, ph_wrap, ph_next, edge_age;
        logic        any_cross;
        ph_new  = ttx_ph_q12 + 14'd4096;
        ph_wrap = (ph_new >= TTX_BIT_Q12) ? (ph_new - TTX_BIT_Q12) : ph_new;

        if ((ttx_ph_q12 < TTX_HALF_Q12) && (ph_new >= TTX_HALF_Q12)) begin
         logic [13:0] frac_q12;
         logic [2:0]  f3;
         logic signed [9:0] s_interp;
         logic        bit_v;
         logic [15:0] next_sr;
         frac_q12 = TTX_HALF_Q12 - ttx_ph_q12;
         f3       = 3'((frac_q12 + 14'd512) >> 10);
         s_interp = lerp4_q2(smp_prev_q2, smp_q2, f3);
         bit_v    = (s_interp >= v_thr);
         next_sr  = {bit_v, v_sr[15:1]};
         v_sr    <= next_sr;
         if (ttx_bit_sub == 4'd15) begin
          ttx_bit_sub <= 4'd0;
          if (ttx_word_idx == 5'd0) begin
           // Verify ETS 300 706 Hamming-8/4 on MRAG bytes (0 or 1-bit error accepted; 2-bit rejected!)
           if (ham84_ok(next_sr[7:0]) && ham84_ok(next_sr[15:8])) begin
            c_pres_age   <= 6'd32;
            c_push_req   <= 1'b1;
            c_push_data  <= {1'b1, next_sr}; // bit 16 = 1 marks Word 0 (MRAG start-of-packet)
            ttx_word_idx <= 5'd1;
           end else begin
            st <= S_IDLE;
           end
          end else begin
           c_push_req  <= 1'b1;
           c_push_data <= {1'b0, next_sr}; // bit 16 = 0 marks payload Words 1..20
           if (ttx_word_idx == 5'd20) st <= S_IDLE;
           else                       ttx_word_idx <= ttx_word_idx + 5'd1;
          end
         end else begin
          ttx_bit_sub <= ttx_bit_sub + 4'd1;
         end
        end

        // Gentle 1/8-gain early-late DLL on clean data transitions (only near bit boundary, never near eye center)
        any_cross = in_good && (((smp_prev_q2 < v_thr) && (smp_q2 >= v_thr)) || ((smp_prev_q2 >= v_thr) && (smp_q2 < v_thr)));
        ph_next   = ph_wrap;
        if (any_cross && (ph_wrap < (TTX_HALF_Q12 - 14'd640) || ph_wrap > (TTX_HALF_Q12 + 14'd640))) begin
         logic signed [15:0] err_s, adj_s;
         edge_age = cross_age_q12(smp_prev_q2, smp_q2, v_thr);
         err_s    = 16'($signed({2'b00, ph_wrap})) - 16'($signed({2'b00, edge_age}));
         if (err_s >  16'($signed({2'b00, TTX_HALF_Q12}))) err_s = err_s - 16'($signed({2'b00, TTX_BIT_Q12}));
         if (err_s < -16'($signed({2'b00, TTX_HALF_Q12}))) err_s = err_s + 16'($signed({2'b00, TTX_BIT_Q12}));
         adj_s = 16'($signed({2'b00, ph_wrap})) - (err_s >>> 3);
         if (adj_s < 16'sd0)                               adj_s = adj_s + 16'($signed({2'b00, TTX_BIT_Q12}));
         if (adj_s >= 16'($signed({2'b00, TTX_BIT_Q12})))  adj_s = adj_s - 16'($signed({2'b00, TTX_BIT_Q12}));
         ph_next = adj_s[13:0];
        end
        ttx_ph_q12 <= ph_next;
       end else begin
        if (c_phase_q4 >= 12'd160 && c_phase_q4 < 12'd288) v_acc <= v_acc + 13'(smp_q2);
        if (c_phase_q4 + 12'd16 >= CC_BIT_Q4) begin
         c_phase_q4 <= c_phase_q4 + 12'd16 - CC_BIT_Q4;
         v_acc      <= 13'sd0;
         if (v_bit_idx == 5'd0) begin
          if (v_bit_val) v_bit_idx <= 5'd1;
          else           st        <= S_IDLE;
         end else begin
          logic [15:0] next_sr;
          next_sr = {v_bit_val, v_sr[15:1]};
          v_sr <= next_sr;
          if (v_bit_idx == 5'd16) begin
           if ((^next_sr[7:0]) && (^next_sr[15:8])) begin
            c_pres_age <= 6'd32;
            if (next_sr[6:0] != 7'd0 || next_sr[14:8] != 7'd0) begin
             c_push_req  <= 1'b1;
             c_push_data <= {c_parity_r, next_sr};
            end
           end
           st <= S_IDLE;
          end else begin
           v_bit_idx <= v_bit_idx + 5'd1;
          end
         end
        end else begin
         c_phase_q4 <= c_phase_q4 + 12'd16;
        end
       end
      end

      default: st <= S_IDLE;
     endcase
    end
   end
  end
 end

 // sel=17 (0xC): {4'hC, more, cc_present, fifo_valid, flag/parity, byte2[7:0], byte1[7:0]}
 assign cc_word  = {4'hC, (f_cnt > (FIFO_AW+1)'(1)), (c_pres_age != 6'd0), (f_cnt != '0),
                    (f_cnt != '0) ? f_head : 17'd0};
 // sel=18 (0x5): {4'h5, wss_valid, wss_seq[4:0], wss_data[13:0]}
 assign wss_word = {4'h5, w_valid_r, w_seq_r, w_data_r};
 // sel=19 (0xB): {4'hB, ped_valid, ped_min_q2[7:0], bin0_cnt[4:0], bin75_cnt[4:0], 1'b0(avi_wide filled in top)}
 assign ped_word = {4'hB, ped_valid_r, ped_min_r, bin0_r, bin75_r, 1'b0};
 // sel=20 (0xF): {4'hF, do_field_sev[3:0], do_runs[15:0]}
 assign do_word  = {4'hF, do_sev_r, do_runs_r};
endmodule
