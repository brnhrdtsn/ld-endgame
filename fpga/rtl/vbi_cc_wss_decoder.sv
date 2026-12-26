// NTSC Line 20 (IEC 61880 / EIAJ CPR-1204 WSS & CGMS-A) and
// Line 21 (CEA-608 Closed Captions) hardware VBI slicer.
// Taps comb3d_board_frontend TBC output (Q12 IRE, 910 samples/line @ 4*fsc).
// Uses compact 10-bit Q2 IRE (0.25 IRE LSB, -128..+127.75 IRE) and shares the
// 8-sample boxcar accumulator & slice threshold between mutually exclusive
// Line 20 (slot 19) and Line 21 (slot 20) to stay ~150 ALMs, 1 M20K, 0 DSPs.
module vbi_cc_wss_decoder (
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

 wire is_wss_line = in_known && (in_slot == 9'd19);
 wire is_cc_line  = in_known && (in_slot == 9'd20);

 wire signed [9:0] v_avg = v_acc[12:3];
 wire v_bit_val = (v_avg >= v_thr);
 wire w_crc_fb  = v_bit_val ^ w_crc[0];
 wire [5:0] w_crc_next = {w_crc_fb, w_crc[5] ^ w_crc_fb, w_crc[4:1]};

 wire signed [9:0] edge_hi = (st == S_C_STRT) ? (v_thr + 10'sd16) :
                             (st == S_C_CRI)  ? CC_CRI_HI : WSS_EDGE_HI;
 wire signed [9:0] edge_lo = (st == S_C_STRT) ? (v_thr - 10'sd16) :
                             (st == S_C_CRI)  ? CC_CRI_LO : WSS_EDGE_LO;
 wire next_slice = !in_good ? v_slice :
                   (smp_q2 >= edge_hi) ? 1'b1 :
                   (smp_q2 <= edge_lo) ? 1'b0 : v_slice;

 // 16-entry circular CC FIFO in 1 M20K with zero-latency registered head_word
 (* ramstyle = "M20K, no_rw_check" *) logic [16:0] cc_fifo [0:15];
 logic [3:0]  f_wr, f_rd;
 logic [4:0]  f_cnt;
 logic [16:0] f_head, f_ram_q, f_byp_d;
 logic        f_byp_v;

 wire do_pop      = cc_pop && (f_cnt != 5'd0);
 wire do_push     = c_push_req;
 wire do_overflow = do_push && !do_pop && (f_cnt == 5'd16);
 wire [3:0] f_rd_addr = (do_pop || do_overflow) ? (f_rd + 4'd2) : (f_rd + 4'd1);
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
   w_valid_r <= 1'b0; w_data_r <= 14'd0; w_seq_r <= 5'd0; w_age_r <= 6'd0;
   c_cri_edges <= 4'd0; c_gap_run <= 6'd0; c_phase_q4 <= 12'd0;
   c_parity_r <= 1'b0; c_pres_age <= 6'd0; c_push_data <= 17'd0;
   blk_cnt <= 4'd0; blk_ok <= 1'b0; blk_sum <= 14'sd0;
   ped_min1 <= 8'sd127; ped_min2 <= 8'sd127; ped_min_r <= 8'sd127;
   bin0_acc <= 8'd0; bin75_acc <= 8'd0; bin0_r <= 5'd0; bin75_r <= 5'd0;
   ped_valid_r <= 1'b0; ped_age_r <= 6'd0;
   prev_rep <= 1'b0; line_had_do <= 1'b0; field_latched <= 1'b0; do_lines_acc <= 6'd0;
   do_sev_r <= 4'd0; do_runs_r <= 16'd0;
   f_wr <= 4'd0; f_rd <= 4'd0; f_cnt <= 5'd0; f_head <= 17'd0;
   f_byp_v <= 1'b0; f_byp_d <= 17'd0;
  end else begin
   // --- CC FIFO management ---
   f_byp_v <= do_push && (f_wr == f_rd_addr);
   f_byp_d <= c_push_data;
   if (do_push && do_pop) begin
    f_wr <= f_wr + 4'd1;
    f_rd <= f_rd + 4'd1;
    f_head <= (f_cnt == 5'd1) ? c_push_data : f_next_word;
   end else if (do_push) begin
    f_wr <= f_wr + 4'd1;
    if (f_cnt == 5'd0) begin
     f_head <= c_push_data;
     f_cnt  <= 5'd1;
    end else if (f_cnt == 5'd16) begin
     f_rd   <= f_rd + 4'd1;
     f_head <= f_next_word;
    end else begin
     f_cnt <= f_cnt + 5'd1;
    end
   end else if (do_pop) begin
    f_rd  <= f_rd + 4'd1;
    f_cnt <= f_cnt - 5'd1;
    if (f_cnt > 5'd1) f_head <= f_next_word;
   end

   if (accepted) begin
    // Field boundary aging on slot 21 pixel 0
    if (in_known && in_slot == 9'd21 && in_pixel == 10'd0) begin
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
     end else if (in_known && in_slot >= 9'd253 && !field_latched) begin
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
    end else if (in_known && in_slot >= 9'd21 && in_slot <= 9'd260 && in_pixel >= 10'd134 && in_pixel < 10'd894) begin
     prev_rep <= in_repaired;
     if (in_repaired && !prev_rep) do_runs_r <= do_runs_r + 16'd1;
     if (in_repaired && !line_had_do) begin
      line_had_do <= 1'b1;
      if (do_lines_acc != 6'd63) do_lines_acc <= do_lines_acc + 6'd1;
     end
     // 16-pixel chroma-cancelled blocks across interior picture (lines 28..252, pixels 180..835)
     if (in_slot >= 9'd28 && in_slot <= 9'd252 && in_pixel >= 10'd180 && in_pixel <= 10'd835) begin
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
     v_slice     <= 1'b0;
     v_acc       <= 13'sd0;
     v_hi        <= -10'sd256;
     v_lo        <= 10'sd511;
     v_sub       <= 5'd0;
     v_bit_idx   <= 5'd0;
     w_crc       <= 6'h3F;
     v_sr        <= 16'd0;
     c_cri_edges <= 4'd0;
     c_gap_run   <= 6'd0;
     c_phase_q4  <= 12'd0;
     c_parity_r  <= in_parity;
     st          <= is_wss_line ? S_W_WAIT : is_cc_line ? S_C_CRI : S_IDLE;
    end else if (st != S_IDLE) begin
     v_slice <= next_slice;
     case (st)
      S_W_WAIT: begin
       if (!is_wss_line || in_pixel > 10'd220) begin
        st <= S_IDLE;
       end else if (in_pixel >= 10'd130 && !v_slice && next_slice) begin
        v_sub <= 5'd1;
        v_acc <= 13'sd0;
        st    <= S_W_REF1;
       end
      end

      S_W_REF1: begin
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

      S_W_REF0: begin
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

      S_W_BITS: begin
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

      S_C_CRI: begin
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

      default: st <= S_IDLE;
     endcase
    end
   end
  end
 end

 // sel=17 (0xC): {4'hC, more, cc_present, fifo_valid, field_parity, byte2[7:0], byte1[7:0]}
 assign cc_word  = {4'hC, (f_cnt > 5'd1), (c_pres_age != 6'd0), (f_cnt != 5'd0),
                    (f_cnt != 5'd0) ? f_head : 17'd0};
 // sel=18 (0x5): {4'h5, wss_valid, wss_seq[4:0], wss_data[13:0]}
 assign wss_word = {4'h5, w_valid_r, w_seq_r, w_data_r};
 // sel=19 (0xB): {4'hB, ped_valid, ped_min_q2[7:0], bin0_cnt[4:0], bin75_cnt[4:0], 1'b0(avi_wide filled in top)}
 assign ped_word = {4'hB, ped_valid_r, ped_min_r, bin0_r, bin75_r, 1'b0};
 // sel=20 (0xF): {4'hF, do_field_sev[3:0], do_runs[15:0]}
 assign do_word  = {4'hF, do_sev_r, do_runs_r};
endmodule
