// Zero-DDR-roundtrip strided exact LP7 ingest scene-cut gate (4 M20Ks, 0 DSPs).
// Captures a 30x32 (960 pt/field) grid of exact 7-tap [1,2,3,4,3,2,1]/16 horizontal
// lowpass samples in 9-bit Q1 IRE + 1 valid bit for all 8 comb3d history banks.
// Intercepts owner job_valid for <=5,760 cycles (72 us) before worker starts to
// evaluate the exact 9-level (0..8) 2.0..3.0 IRE scene ramp for even & odd fields,
// excluding 2-sided local foreground motion (min(dp,dn) > 8.0 IRE) when >=50% static.
module comb3d_ingest_scene_gate #(
 parameter bit PAL_MODE = 1'b0,
 parameter integer PAL_REF_CNT = 8,
 localparam integer BANKS     = PAL_MODE ? 16 : 8,
 localparam integer BANK_BITS = PAL_MODE ? 4  : 3,
 localparam integer REF_CNT   = PAL_MODE ? PAL_REF_CNT : 6
)(
 input  logic        clk,
 input  logic        reset,
 input  logic        source_restart,
 // Streaming capture tap from comb3d_board_ingest
 input  logic        cap_new_field,
 input  logic        cap_valid,
 input  logic [BANK_BITS-1:0] cap_bank,
 input  logic [8:0]  cap_slot,
 input  logic [9:0]  cap_pixel,
 input  logic signed [23:0] cap_sample,
 input  logic        cap_good,
 // Job handshake intercept between comb3d_board_owner and comb3d_board_worker
 input  logic        in_job_valid,
 output wire         in_job_ready,
 input  wire [BANK_BITS-1:0] in_job_bank [0:REF_CNT-1],
 input  logic [REF_CNT-1:0]  in_job_reference_valid,
 input  logic        job_cancel,
 output wire         out_job_valid,
 input  logic        out_job_ready,
 output logic [1:0]  out_scene_pair_good,
 output logic [3:0]  out_scene_gain_even,
 output logic [3:0]  out_scene_gain_odd,
 output logic [1:0]  out_dup_prev,
 output logic [1:0]  out_dup_next,
 output wire         idle
);
 localparam logic [8:0] FIRST_ROW_SLOT = PAL_MODE ? 9'd38  : 9'd21;
 localparam logic [8:0] LAST_ROW_SLOT  = PAL_MODE ? 9'd270 : 9'd253;
 localparam logic [9:0] FIRST_COL_X    = PAL_MODE ? 10'd95 : 10'd141;
 localparam logic [9:0] COL_STRIDE_X   = PAL_MODE ? 10'd56 : 10'd24;
 localparam logic [4:0] LAST_COL_IDX   = PAL_MODE ? 5'd15  : 5'd31;
 localparam logic [9:0] LAST_SCAN_IDX  = PAL_MODE ? 10'd479 : 10'd959;
 localparam logic [9:0] MIN_VALID_CNT  = PAL_MODE ? 10'd240 : 10'd480;

 // 8x1024 (NTSC) or 16x512 (PAL) x 10 bits = 81,920 bits -> ALWAYS 4 M20Ks (0 extra M20Ks in PAL!).
 (* ramstyle = "M20K, no_rw_check" *) logic [9:0] lp_ram [0:8191];
 logic [BANKS-1:0] bank_seen;
 logic       clr_active, mark_row_pend;
 logic [BANK_BITS-1:0] clr_bank, mark_bank;
 logic [4:0] clr_row, mark_row;

 // ---------------------------------------------------------------------------
 // 1. Ingest-side zero-DSP shift-add LP7 sampler (30 rows x 32/16 cols)
 // ---------------------------------------------------------------------------
 wire [8:0] row_off    = cap_slot - FIRST_ROW_SLOT;
 wire       row_active = (cap_slot >= FIRST_ROW_SLOT) && (cap_slot <= LAST_ROW_SLOT) && (row_off[2:0] == 3'd0);
 wire [4:0] row_idx    = row_off[7:3];

 logic signed [13:0] sr [0:5];
 logic [5:0]         sg;
 logic [4:0]         col_idx;
 logic [9:0]         next_col_x;

 wire signed [13:0] s_q2 = cap_sample[23:10]; // Q12 -> Q2 IRE (0.25 IRE)
 wire signed [14:0] p1 = 15'(sr[5]) + 15'(s_q2);
 wire signed [14:0] p2 = 15'(sr[4]) + 15'(sr[0]);
 wire signed [14:0] p3 = 15'(sr[3]) + 15'(sr[1]);
 wire signed [17:0] sum_q6 = 18'(p1) + (18'(p2) <<< 1) + (18'(p3) <<< 1) + 18'(p3) + (18'(sr[2]) <<< 2);
 wire signed [17:0] lp_q1_full = (sum_q6 + 18'sd16) >>> 5; // divide by 16 taps * 2 -> Q1 IRE (0.5 IRE)

 logic signed [8:0] lp_q1_sat;
 always_comb begin
  if (lp_q1_full > 18'sd255)       lp_q1_sat = 9'sd255;
  else if (lp_q1_full < -18'sd256) lp_q1_sat = -9'sd256;
  else                             lp_q1_sat = lp_q1_full[8:0];
 end
 wire lp_ok = cap_good && (&sg);

 wire hit_col   = cap_valid && row_active && (cap_pixel == next_col_x);
 wire [12:0] wr_addr = PAL_MODE ? {cap_bank[3:0], row_idx, col_idx[3:0]} : {cap_bank[2:0], row_idx, col_idx};
 wire [9:0]  wr_data = {lp_ok, lp_q1_sat};

 always_ff @(posedge clk) begin
  if (reset) begin
   col_idx       <= 5'd0;
   next_col_x    <= FIRST_COL_X;
   sg            <= 6'd0;
   bank_seen     <= '0;
   clr_active    <= 1'b0;
   clr_bank      <= '0;
   clr_row       <= 5'd0;
   mark_row_pend <= 1'b0;
   mark_bank     <= '0;
   mark_row      <= 5'd0;
   for (int k = 0; k < 6; k++) sr[k] <= 14'sd0;
  end else begin
   if (mark_row_pend && !hit_col) begin
    mark_row_pend <= 1'b0;
   end
   if (cap_new_field) begin
    bank_seen[cap_bank] <= 1'b1;
    clr_active          <= 1'b1;
    clr_bank            <= cap_bank;
    clr_row             <= 5'd0;
    if (mark_bank == cap_bank) mark_row_pend <= 1'b0;
   end else if (clr_active && !hit_col && !mark_row_pend) begin
    if (clr_row == 5'd29) clr_active <= 1'b0;
    else                  clr_row    <= clr_row + 5'd1;
   end
   if (cap_valid) begin
    if (cap_pixel == 10'd0) begin
     col_idx    <= 5'd0;
     next_col_x <= FIRST_COL_X;
     sg         <= 6'd0;
    end
    if (row_active) begin
     sr[0] <= s_q2;
     for (int k = 1; k < 6; k++) sr[k] <= sr[k-1];
     sg    <= (cap_pixel == 10'd0) ? {5'd0, cap_good} : {sg[4:0], cap_good};
     if (cap_pixel == next_col_x) begin
      if (col_idx == LAST_COL_IDX) begin
       mark_row_pend <= 1'b1;
       mark_bank     <= cap_bank;
       mark_row      <= row_idx;
       next_col_x    <= 10'd1023;
      end else begin
       col_idx    <= col_idx + 5'd1;
       next_col_x <= next_col_x + COL_STRIDE_X;
      end
     end
    end
   end
  end
 end

 // ---------------------------------------------------------------------------
 // 2. Job-intercepting 9-level scene-cut evaluator (single SDP M20K read port)
 // ---------------------------------------------------------------------------
 typedef enum logic [1:0] {S_IDLE, S_SCAN, S_FINISH, S_HOLD} state_t;
 state_t state;

 logic       pass;           // 0 = even field, 1 = odd field
 logic [1:0] pass_en;
 logic [BANK_BITS-1:0] b_c [0:1], b_p [0:1], b_n [0:1];
 logic [9:0] idx;            // 0..959 (NTSC) or 0..479 (PAL)
 logic [1:0] sub;            // 0 = read center, 1 = read prev, 2 = read next
 logic       row_chk;        // 1 = read row_written flag before row's cols
 logic       issue_active;

 logic       pipe_v, pipe_last, pipe_is_chk, pipe_bank_seen;
 logic [1:0] pipe_sub;
 logic [2:0] row_ok_vec;

 wire [BANK_BITS-1:0] cur_c_bank = b_c[pass];
 wire [BANK_BITS-1:0] cur_p_bank = b_p[pass];
 wire [BANK_BITS-1:0] cur_n_bank = b_n[pass];
 wire [BANK_BITS-1:0] rd_bank    = (sub == 2'd0) ? cur_c_bank : (sub == 2'd1) ? cur_p_bank : cur_n_bank;
 wire [12:0] rd_addr   = PAL_MODE
                       ? {rd_bank[3:0], row_chk ? {4'b1111, idx[8:4]} : idx[8:0]}
                       : {rd_bank[2:0], row_chk ? {5'd30, idx[9:5]}   : idx};

 wire        lp_we = hit_col || mark_row_pend || clr_active;
 wire [12:0] lp_wa = hit_col       ? wr_addr :
                     mark_row_pend ? (PAL_MODE ? {mark_bank[3:0], 4'b1111, mark_row} : {mark_bank[2:0], 5'd30, mark_row}) :
                                     (PAL_MODE ? {clr_bank[3:0],  4'b1111, clr_row}  : {clr_bank[2:0],  5'd30, clr_row});
 wire [9:0]  lp_wd = hit_col       ? wr_data :
                     mark_row_pend ? 10'd1   :
                                     10'd0;

 logic [9:0] ram_q;
 always_ff @(posedge clk) begin
  if (lp_we) lp_ram[lp_wa] <= lp_wd;
  ram_q <= lp_ram[rd_addr];
 end

 logic               c_ok_r, p_ok_r;
 logic signed [8:0]  c_val_r, p_val_r;
 logic [9:0]         all_cnt, fg_cnt, hi_p_cnt, hi_n_cnt;
 logic [19:0]        all_sum_p, all_sum_n, fg_sum_p, fg_sum_n;

 // Combinational 9-level gain calculation in S_FINISH (exact 2.0..3.0 IRE ramp in Q3)
 // plus B1 2:3 repeat-twin detection (one side zero-motion twin while the other side moves).
 logic [3:0] computed_gain;
 logic       computed_good;
 logic       computed_dup_prev, computed_dup_next;
 always_comb begin
  logic        use_fg;
  logic [9:0]  use_cnt;
  logic [19:0] use_sp, use_sn, use_max_q1;
  logic [21:0] use_max_q3, base_q3, max_lim_q3;
  logic [21:0] sp_q3, sn_q3, twin_lo_q3, twin_move_q3;
  logic [9:0]  hi_lim;
  logic [13:0] r0, r1, r2, c1, c2, c4;
  logic [2:0]  q;
  use_fg     = ({fg_cnt, 1'b0} >= {1'b0, all_cnt});
  use_cnt    = use_fg ? fg_cnt    : all_cnt;
  use_sp     = use_fg ? fg_sum_p  : all_sum_p;
  use_sn     = use_fg ? fg_sum_n  : all_sum_n;
  use_max_q1 = (use_sp >= use_sn) ? use_sp : use_sn;
  use_max_q3 = {use_max_q1, 2'b00}; // Q1 (0.5 IRE) * 4 -> Q3 (0.125 IRE)
  base_q3    = {8'd0, use_cnt, 4'd0};                                   // 16 * count (2.000 IRE)
  max_lim_q3 = base_q3 + {9'd0, use_cnt, 3'd0} - {12'd0, use_cnt};      // 23 * count (2.875 IRE)
  c1         = {4'd0, use_cnt};
  c2         = {3'd0, use_cnt, 1'b0};
  c4         = {2'd0, use_cnt, 2'b0};
  if (all_cnt < MIN_VALID_CNT) begin
   computed_gain = 4'd0;
  end else if (use_max_q3 <= base_q3) begin
   computed_gain = 4'd8;
  end else if (use_max_q3 > max_lim_q3) begin
   computed_gain = 4'd0;
  end else begin
   r0 = 14'(use_max_q3 - base_q3);
   if (r0 > c4) begin q[2] = 1'b1; r1 = r0 - c4; end else begin q[2] = 1'b0; r1 = r0; end
   if (r1 > c2) begin q[1] = 1'b1; r2 = r1 - c2; end else begin q[1] = 1'b0; r2 = r1; end
   q[0] = (r2 > c1);
   computed_gain = 4'd7 - {1'b0, q};
  end
  // PAL Transform 3D hard scene-cut gate: allow full 3D unless global mean |LP7| jump >= 10.0 IRE
  // (20 * all_cnt in Q1) across the frame on either same-parity neighbor (c-2 / c+2).
  if (PAL_MODE) begin
   logic [19:0] pal_max_q1, pal_cut_thr;
   pal_max_q1  = (all_sum_p >= all_sum_n) ? all_sum_p : all_sum_n;
   pal_cut_thr = {6'd0, all_cnt, 4'd0} + {8'd0, all_cnt, 2'd0}; // 20 * all_cnt = 10.0 IRE in Q1
   computed_good = (all_cnt >= MIN_VALID_CNT) && (pal_max_q1 < pal_cut_thr);
  end else begin
   computed_good = (computed_gain != 4'd0);
  end

  // B1: 2:3 repeat-twin (or 1-sided scene cut): globally non-static (!computed_good),
  // strictly one side has mean |LP7| <= 1.75 IRE (14*cnt in Q3) with <= 6.25% outliers (>6 IRE)
  // while the opposite side has true scene motion >= 3.50 IRE (28*cnt in Q3).
  sp_q3        = {all_sum_p, 2'b00};
  sn_q3        = {all_sum_n, 2'b00};
  twin_lo_q3   = {8'd0, all_cnt, 4'd0} - {11'd0, all_cnt, 1'b0}; // 14 * all_cnt (1.750 IRE in Q3)
  twin_move_q3 = {twin_lo_q3[20:0], 1'b0};                        // 28 * all_cnt (3.500 IRE in Q3)
  hi_lim       = {4'd0, all_cnt[9:4]};                            // all_cnt / 16 (6.25% outlier cap)
  computed_dup_prev = (all_cnt >= MIN_VALID_CNT) && !computed_good &&
                      (sp_q3 <= twin_lo_q3) && (hi_p_cnt <= hi_lim) && (sn_q3 >= twin_move_q3);
  computed_dup_next = (all_cnt >= MIN_VALID_CNT) && !computed_good &&
                      (sn_q3 <= twin_lo_q3) && (hi_n_cnt <= hi_lim) && (sp_q3 >= twin_move_q3);
 end

 wire abort_eval = source_restart || job_cancel;
 assign out_job_valid = (state == S_HOLD) && in_job_valid && !abort_eval;
 assign in_job_ready  = (state == S_HOLD) && out_job_ready && !abort_eval;
 assign idle          = (state == S_IDLE);

 always_ff @(posedge clk) begin
  if (reset) begin
   state               <= S_IDLE;
   pass                <= 1'b0;
   pass_en             <= 2'b00;
   idx                 <= 10'd0;
   sub                 <= 2'd0;
   row_chk             <= 1'b1;
   issue_active        <= 1'b0;
   pipe_v              <= 1'b0;
   pipe_last           <= 1'b0;
   pipe_is_chk         <= 1'b0;
   pipe_bank_seen      <= 1'b0;
   pipe_sub            <= 2'd0;
   row_ok_vec          <= 3'd0;
   c_ok_r              <= 1'b0;
   p_ok_r              <= 1'b0;
   c_val_r             <= 9'sd0;
   p_val_r             <= 9'sd0;
   all_cnt             <= 10'd0;
   fg_cnt              <= 10'd0;
   hi_p_cnt            <= 10'd0;
   hi_n_cnt            <= 10'd0;
   all_sum_p           <= 20'd0;
   all_sum_n           <= 20'd0;
   fg_sum_p            <= 20'd0;
   fg_sum_n            <= 20'd0;
   out_scene_pair_good <= 2'b00;
   out_scene_gain_even <= 4'd0;
   out_scene_gain_odd  <= 4'd0;
   out_dup_prev        <= 2'b00;
   out_dup_next        <= 2'b00;
   for (int p = 0; p < 2; p++) begin
    b_c[p] <= '0; b_p[p] <= '0; b_n[p] <= '0;
   end
  end else if (abort_eval) begin
   state        <= S_IDLE;
   issue_active <= 1'b0;
   pipe_v       <= 1'b0;
  end else begin
   case (state)
    S_IDLE: begin
     pipe_v <= 1'b0;
     if (in_job_valid) begin
      logic ev_en, od_en;
      if (PAL_MODE && (PAL_REF_CNT == 10)) begin
       // PAL 2-sided N+-2 10-field window [c-4..c+5]:
       //   even center = job_bank[4] vs z+-4 neighbors [0] (c-4) & [8] (c+4)
       //   odd  center = job_bank[5] vs z+-4 neighbors [1] (c-3) & [9] (c+5)
       ev_en = in_job_reference_valid[4] && in_job_reference_valid[0] && in_job_reference_valid[8];
       od_en = in_job_reference_valid[5] && in_job_reference_valid[1] && in_job_reference_valid[9];
       b_c[0] <= in_job_bank[4]; b_p[0] <= in_job_bank[0]; b_n[0] <= in_job_bank[8];
       b_c[1] <= in_job_bank[5]; b_p[1] <= in_job_bank[1]; b_n[1] <= in_job_bank[9];
      end else if (PAL_MODE) begin
       // PAL Transform 3D contiguous 8-field window [c-3..c+4]:
       //   even center = job_bank[3] vs same-parity neighbors [1] (c-2) & [5] (c+2)
       //   odd  center = job_bank[4] vs same-parity neighbors [2] (c-1) & [6] (c+3)
       ev_en = in_job_reference_valid[3] && in_job_reference_valid[1] && in_job_reference_valid[5];
       od_en = in_job_reference_valid[4] && in_job_reference_valid[2] && in_job_reference_valid[6];
       b_c[0] <= in_job_bank[3]; b_p[0] <= in_job_bank[1]; b_n[0] <= in_job_bank[5];
       b_c[1] <= in_job_bank[4]; b_p[1] <= in_job_bank[2]; b_n[1] <= in_job_bank[6];
      end else begin
       ev_en = in_job_reference_valid[2] && in_job_reference_valid[0] && in_job_reference_valid[4];
       od_en = in_job_reference_valid[3] && in_job_reference_valid[1] && in_job_reference_valid[5];
       b_c[0] <= in_job_bank[2]; b_p[0] <= in_job_bank[0]; b_n[0] <= in_job_bank[4];
       b_c[1] <= in_job_bank[3]; b_p[1] <= in_job_bank[1]; b_n[1] <= in_job_bank[5];
      end
      pass_en <= {od_en, ev_en};
      out_scene_pair_good <= 2'b00;
      out_scene_gain_even <= 4'd0;
      out_scene_gain_odd  <= 4'd0;
      out_dup_prev        <= 2'b00;
      out_dup_next        <= 2'b00;
      all_cnt             <= 10'd0;
      fg_cnt              <= 10'd0;
      hi_p_cnt            <= 10'd0;
      hi_n_cnt            <= 10'd0;
      all_sum_p           <= 20'd0;
      all_sum_n           <= 20'd0;
      fg_sum_p            <= 20'd0;
      fg_sum_n            <= 20'd0;
      idx                 <= 10'd0;
      sub                 <= 2'd0;
      row_chk             <= 1'b1;
      if (ev_en) begin
       pass         <= 1'b0;
       issue_active <= 1'b1;
       state        <= S_SCAN;
      end else if (od_en) begin
       pass         <= 1'b1;
       issue_active <= 1'b1;
       state        <= S_SCAN;
      end else begin
       state        <= S_HOLD;
      end
     end
    end

    S_SCAN: begin
     pipe_v         <= issue_active;
     pipe_is_chk    <= row_chk;
     pipe_sub       <= sub;
     pipe_bank_seen <= bank_seen[rd_bank];
     pipe_last      <= issue_active && !row_chk && (idx == LAST_SCAN_IDX) && (sub == 2'd2);

     if (issue_active) begin
      if (sub == 2'd2) begin
       sub <= 2'd0;
       if (row_chk) begin
        row_chk <= 1'b0;
       end else if (idx == LAST_SCAN_IDX) begin
        issue_active <= 1'b0;
       end else begin
        idx <= idx + 10'd1;
        if (PAL_MODE ? (idx[3:0] == 4'd15) : (idx[4:0] == 5'd31)) row_chk <= 1'b1;
       end
      end else begin
       sub <= sub + 2'd1;
      end
     end

     if (pipe_v) begin
      if (pipe_is_chk) begin
       row_ok_vec[pipe_sub] <= ram_q[0] && pipe_bank_seen;
      end else if (pipe_sub == 2'd0) begin
       c_ok_r  <= ram_q[9] && row_ok_vec[0];
       c_val_r <= $signed(ram_q[8:0]);
      end else if (pipe_sub == 2'd1) begin
       p_ok_r  <= ram_q[9] && row_ok_vec[1];
       p_val_r <= $signed(ram_q[8:0]);
      end else begin
       logic               n_ok, ok, keep;
       logic signed [8:0]  n_val;
       logic signed [9:0]  dp_s, dn_s;
       logic [9:0]         dp, dn, min_d;
       n_ok  = ram_q[9] && row_ok_vec[2];
       n_val = $signed(ram_q[8:0]);
       ok    = c_ok_r && p_ok_r && n_ok;
       dp_s  = 10'(c_val_r) - 10'(p_val_r);
       dn_s  = 10'(c_val_r) - 10'(n_val);
       dp    = dp_s[9] ? 10'(-dp_s) : dp_s;
       dn    = dn_s[9] ? 10'(-dn_s) : dn_s;
       min_d = (dp < dn) ? dp : dn;
       keep  = ok && (min_d <= 10'd16); // <= 8.0 IRE in Q1
       if (ok) begin
        all_cnt   <= all_cnt + 10'd1;
        all_sum_p <= all_sum_p + 20'(dp);
        all_sum_n <= all_sum_n + 20'(dn);
        if (dp > 10'd12) hi_p_cnt <= hi_p_cnt + 10'd1; // > 6.0 IRE in Q1
        if (dn > 10'd12) hi_n_cnt <= hi_n_cnt + 10'd1;
       end
       if (keep) begin
        fg_cnt   <= fg_cnt + 10'd1;
        fg_sum_p <= fg_sum_p + 20'(dp);
        fg_sum_n <= fg_sum_n + 20'(dn);
       end
       if (pipe_last) state <= S_FINISH;
      end
     end
    end

    S_FINISH: begin
     pipe_v <= 1'b0;
     if (!pass) begin
      out_scene_pair_good[0] <= computed_good;
      out_scene_gain_even    <= computed_gain;
      out_dup_prev[0]        <= computed_dup_prev;
      out_dup_next[0]        <= computed_dup_next;
      if (pass_en[1]) begin
       pass         <= 1'b1;
       idx          <= 10'd0;
       sub          <= 2'd0;
       row_chk      <= 1'b1;
       issue_active <= 1'b1;
       all_cnt      <= 10'd0;
       fg_cnt       <= 10'd0;
       hi_p_cnt     <= 10'd0;
       hi_n_cnt     <= 10'd0;
       all_sum_p    <= 20'd0;
       all_sum_n    <= 20'd0;
       fg_sum_p     <= 20'd0;
       fg_sum_n     <= 20'd0;
       state        <= S_SCAN;
      end else begin
       state <= S_HOLD;
      end
     end else begin
      out_scene_pair_good[1] <= computed_good;
      out_scene_gain_odd     <= computed_gain;
      out_dup_prev[1]        <= computed_dup_prev;
      out_dup_next[1]        <= computed_dup_next;
      state                  <= S_HOLD;
     end
    end

    S_HOLD: begin
     if (!in_job_valid || out_job_ready) begin
      state <= S_IDLE;
     end
    end

    default: state <= S_IDLE;
   endcase
  end
 end
endmodule
