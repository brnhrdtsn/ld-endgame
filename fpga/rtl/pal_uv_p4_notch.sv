`timescale 1ns/1ps
// PAL Period-4 Double-Null Vertical Chroma Pre-Filter: [1, 0, 2, 0, 1] / 4 on baseband (I=V, Q=U).
// Placed between yc_auto_align and ntsc_yiq_dnr_preview in PAL_MODE=1.
// Cascaded with ntsc_yiq_dnr_preview's existing 3-line PAL-D [1, 2, 1] / 4 filter, yields exact:
//   [1, 0, 2, 0, 1]/4 * [1, 2, 1]/4 = [1, 2, 3, 4, 3, 2, 1] / 16  (4-line box * 4-line box)
// putting double zeros at BOTH period 2 (Hanover bars) AND period 4 (diagonal/moving PAL rainbows),
// while delaying Y + line metadata by exactly 2 lines (0-line vertical shift, 0 DSPs, 7 M20Ks).
//
// Strict 2-cycle read-then-write on active lines (40 MSPS = matches rgb_shared_line native 1 px / 2 clk rate)
// guarantees ZERO same-address read-during-write hazards on Agilex 5 M20Ks!
module pal_uv_p4_notch #(
 parameter logic [8:0] FIRST_SLOT = 9'd22,
 parameter logic [8:0] LAST_SLOT  = 9'd309,
 parameter logic [9:0] LAST_PX    = 10'd1019
)(
 input  logic               clk,
 input  logic               reset,
 input  logic               in_valid,
 output wire                in_ready,
 input  logic signed [26:0] in_y_iq,
 input  logic signed [26:0] in_i_iq,
 input  logic signed [26:0] in_q_iq,
 input  logic               in_luma_good,
 input  logic               in_good,
 input  logic               in_field_known,
 input  logic               in_parity,
 input  logic               in_setup,
 input  logic [63:0]        in_field_start,
 input  logic [63:0]        in_line_index,
 input  logic [8:0]         in_slot,
 input  logic [9:0]         in_pixel,
 output logic               out_valid,
 input  logic               out_ready,
 output logic signed [26:0] out_y_iq,
 output logic signed [26:0] out_i_iq,
 output logic signed [26:0] out_q_iq,
 output logic               out_luma_good,
 output logic               out_good,
 output logic               out_field_known,
 output logic               out_parity,
 output logic               out_setup,
 output logic [63:0]        out_field_start,
 output logic [63:0]        out_line_index,
 output logic [8:0]         out_slot,
 output logic [9:0]         out_pixel,
 output wire                drain_idle
);
 function automatic logic signed [11:0] q12_to_q4(input logic signed [26:0] v);
  logic signed [26:0] r;
  r = (v + 27'sd128) >>> 8;
  if (r > 27'sd2047)       return  12'sd2047;
  else if (r < -27'sd2048) return -12'sd2048;
  else                     return r[11:0];
 endfunction

 function automatic logic signed [9:0] q12_to_q2(input logic signed [26:0] v);
  logic signed [26:0] r;
  r = (v + 27'sd512) >>> 10;
  if (r > 27'sd511)       return  10'sd511;
  else if (r < -27'sd512) return -10'sd512;
  else                    return r[9:0];
 endfunction

 // 7 single-port-discipline M20Ks (never read & write same bank on same cycle!):
 //   4 x 1024x20 UV banks + 2 x 1024x14 Y+flags banks + 1 x 4096x1 top2 chroma-good RAM
 (* ramstyle = "M20K, no_rw_check" *) logic [19:0] uv_b0  [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [19:0] uv_b1  [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [19:0] uv_b2  [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [19:0] uv_b3  [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [13:0] y_b0   [0:1023]; // {lg, cg, Y_q4[11:0]}
 (* ramstyle = "M20K, no_rw_check" *) logic [13:0] y_b1   [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic        cg_ram [0:4095]; // {bank[1:0], px[9:0]} -> cg

 // Per-line buffered metadata for the 2 pending lines (indexed by bank[0])
 logic        m_known [0:1], m_parity [0:1], m_setup [0:1];
 logic [63:0] m_field [0:1], m_line   [0:1];
 logic [8:0]  m_slot  [0:1];

 typedef enum logic [1:0] {
  S_RUN   = 2'd0,
  S_WRITE = 2'd1, // 2nd cycle of read-then-write: commits incoming pixel & computes filtered output
  S_DRAIN = 2'd2  // Drains final 1 or 2 buffered lines at end of field / field boundary
 } state_t;
 state_t state;

 logic [2:0]  fill_cnt;
 logic [1:0]  wr_idx;
 logic [1:0]  drain_rem;
 logic [1:0]  drain_idx;
 logic [9:0]  drain_px;
 logic        have_field;
 logic [63:0] cur_field;
 logic        cur_parity;

 // Latched incoming pixel during S_RUN -> S_WRITE (1-cycle read-then-write!)
 logic [9:0]         p_px;
 logic [19:0]        p_uv;
 logic [13:0]        p_y;
 logic               p_cg;
 logic               p_known, p_parity, p_setup;
 logic [63:0]        p_field, p_line;
 logic [8:0]         p_slot;

 // Drain stage-1 pipeline registers
 logic               d1_v, d1_has_top2;
 logic [1:0]         d1_top_b, d1_mid_b;
 logic [9:0]         d1_px;
 logic               d1_known, d1_parity, d1_setup;
 logic [63:0]        d1_field, d1_line;
 logic [8:0]         d1_slot;

 // M20K synchronous read outputs
 logic [19:0] q_uv0, q_uv1, q_uv2, q_uv3;
 logic [13:0] q_y0, q_y1;
 logic        q_top_cg;

 wire in_active_slot = in_field_known && (in_slot >= FIRST_SLOT) && (in_slot <= LAST_SLOT);
 wire field_changed  = in_valid && in_active_slot && (in_pixel == 10'd0) &&
                       have_field && ((in_field_start != cur_field) || (in_parity != cur_parity));
 wire need_pre_drain = (state == S_RUN) && field_changed && (fill_cnt != 3'd0);

 wire out_stall = out_valid && !out_ready;
 wire pipe_en   = !out_stall;

 // Accept in S_RUN only when not stalling and not pausing to drain a previous field
 assign in_ready = !reset && (state == S_RUN) && !d1_v && !need_pre_drain && pipe_en;
 wire   in_fire  = in_valid && in_ready;

 wire       do_read_run   = in_fire && in_active_slot;
 wire       do_read_drain = (state == S_DRAIN) && pipe_en;
 wire       do_write      = (state == S_WRITE) && pipe_en;
 wire [9:0] rd_addr       = (state == S_DRAIN) ? drain_px : in_pixel;
 wire [1:0] rd_cg_bank    = (state == S_DRAIN) ? (drain_idx ^ 2'd2) : wr_idx;

 always_ff @(posedge clk) begin
  if (do_read_run || do_read_drain) begin
   q_uv0    <= uv_b0[rd_addr];
   q_uv1    <= uv_b1[rd_addr];
   q_uv2    <= uv_b2[rd_addr];
   q_uv3    <= uv_b3[rd_addr];
   q_y0     <= y_b0[rd_addr];
   q_y1     <= y_b1[rd_addr];
   q_top_cg <= cg_ram[{rd_cg_bank, rd_addr}];
  end
  if (do_write) begin
   case (wr_idx)
    2'd0:    uv_b0[p_px] <= p_uv;
    2'd1:    uv_b1[p_px] <= p_uv;
    2'd2:    uv_b2[p_px] <= p_uv;
    default: uv_b3[p_px] <= p_uv;
   endcase
   if (!wr_idx[0]) y_b0[p_px] <= p_y;
   else            y_b1[p_px] <= p_y;
   cg_ram[{wr_idx, p_px}] <= p_cg;
  end
 end

 function automatic logic [19:0] pick_uv(input logic [1:0] b, input logic [19:0] u0, u1, u2, u3);
  case (b)
   2'd0:    pick_uv = u0;
   2'd1:    pick_uv = u1;
   2'd2:    pick_uv = u2;
   default: pick_uv = u3;
  endcase
 endfunction

 // Combinational [1, 0, 2, 0, 1] / 4 shift-add filter (shared by S_WRITE and S_DRAIN stage 1!)
 logic [1:0]         f_top_b, f_mid_b;
 logic               f_has_top2, f_has_bot2;
 logic signed [9:0]  f_bot_i, f_bot_q;
 logic               f_bot_cg;
 logic [19:0]        uv_mid_w, uv_top_w;
 logic [13:0]        y_mid_w;
 logic signed [9:0]  mid_i, mid_q, top_i, top_q, eff_ti, eff_tq, eff_bi, eff_bq;
 logic               mid_cg, top_cg, bot_cg;
 logic signed [11:0] filt_i_q2, filt_q_q2;

 always_comb begin
  if (state == S_WRITE) begin
   f_top_b    = wr_idx;
   f_mid_b    = wr_idx ^ 2'd2;
   f_has_top2 = (fill_cnt >= 3'd4);
   f_has_bot2 = 1'b1;
   f_bot_i    = $signed(p_uv[19:10]);
   f_bot_q    = $signed(p_uv[9:0]);
   f_bot_cg   = p_cg;
  end else begin
   f_top_b    = d1_top_b;
   f_mid_b    = d1_mid_b;
   f_has_top2 = d1_has_top2;
   f_has_bot2 = 1'b0;
   f_bot_i    = 10'sd0;
   f_bot_q    = 10'sd0;
   f_bot_cg   = 1'b0;
  end

  uv_mid_w = pick_uv(f_mid_b, q_uv0, q_uv1, q_uv2, q_uv3);
  uv_top_w = pick_uv(f_top_b, q_uv0, q_uv1, q_uv2, q_uv3);
  y_mid_w  = f_mid_b[0] ? q_y1 : q_y0;

  mid_i  = $signed(uv_mid_w[19:10]);
  mid_q  = $signed(uv_mid_w[9:0]);
  mid_cg = y_mid_w[12];

  top_i  = $signed(uv_top_w[19:10]);
  top_q  = $signed(uv_top_w[9:0]);
  top_cg = f_has_top2 && q_top_cg;

  bot_cg = f_has_bot2 && f_bot_cg;

  eff_ti = top_cg ? top_i : (bot_cg ? f_bot_i : mid_i);
  eff_tq = top_cg ? top_q : (bot_cg ? f_bot_q : mid_q);
  eff_bi = bot_cg ? f_bot_i : (top_cg ? top_i : mid_i);
  eff_bq = bot_cg ? f_bot_q : (top_cg ? top_q : mid_q);

  filt_i_q2 = (12'(eff_ti) + (12'(mid_i) <<< 1) + 12'(eff_bi) + 12'sd2) >>> 2;
  filt_q_q2 = (12'(eff_tq) + (12'(mid_q) <<< 1) + 12'(eff_bq) + 12'sd2) >>> 2;
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   state      <= S_RUN;
   fill_cnt   <= 3'd0;
   wr_idx     <= 2'd0;
   drain_rem  <= 2'd0;
   drain_idx  <= 2'd0;
   drain_px   <= 10'd0;
   have_field <= 1'b0;
   cur_field  <= 64'd0;
   cur_parity <= 1'b0;
   d1_v       <= 1'b0;
   out_valid  <= 1'b0;
   out_y_iq   <= 27'sd0; out_i_iq <= 27'sd0; out_q_iq <= 27'sd0;
   out_luma_good <= 1'b0; out_good <= 1'b0; out_field_known <= 1'b0;
   out_parity <= 1'b0; out_setup <= 1'b0;
   out_field_start <= 64'd0; out_line_index <= 64'd0;
   out_slot <= 9'd0; out_pixel <= 10'd0;
   for (int b = 0; b < 2; b++) begin
    m_known[b] <= 1'b0; m_parity[b] <= 1'b0; m_setup[b] <= 1'b0;
    m_field[b] <= 64'd0; m_line[b] <= 64'd0; m_slot[b] <= 9'd0;
   end
  end else if (pipe_en) begin
   out_valid <= 1'b0;

   // Drain Stage-1 -> Output
   if (d1_v) begin
    out_valid       <= 1'b1;
    out_y_iq        <= {{7{y_mid_w[11]}}, y_mid_w[11:0], 8'd0};
    out_i_iq        <= mid_cg ? {{5{filt_i_q2[11]}}, filt_i_q2, 10'd0} : {{7{mid_i[9]}}, mid_i, 10'd0};
    out_q_iq        <= mid_cg ? {{5{filt_q_q2[11]}}, filt_q_q2, 10'd0} : {{7{mid_q[9]}}, mid_q, 10'd0};
    out_luma_good   <= y_mid_w[13];
    out_good        <= mid_cg;
    out_field_known <= d1_known;
    out_parity      <= d1_parity;
    out_setup       <= d1_setup;
    out_field_start <= d1_field;
    out_line_index  <= d1_line;
    out_slot        <= d1_slot;
    out_pixel       <= d1_px;
   end
   d1_v <= 1'b0;

   case (state)
    S_RUN: begin
     if (need_pre_drain) begin
      state     <= S_DRAIN;
      drain_rem <= (fill_cnt >= 3'd2) ? 2'd2 : 2'd1;
      drain_idx <= (fill_cnt >= 3'd2) ? (wr_idx - 2'd2) : (wr_idx - 2'd1);
      drain_px  <= 10'd0;
     end else if (in_fire) begin
      if (!in_active_slot) begin
       // Pass non-active VBI/sync slots straight through unchanged
       out_valid       <= 1'b1;
       out_y_iq        <= in_y_iq;
       out_i_iq        <= in_i_iq;
       out_q_iq        <= in_q_iq;
       out_luma_good   <= in_luma_good;
       out_good        <= in_good;
       out_field_known <= in_field_known;
       out_parity      <= in_parity;
       out_setup       <= in_setup;
       out_field_start <= in_field_start;
       out_line_index  <= in_line_index;
       out_slot        <= in_slot;
       out_pixel       <= in_pixel;
      end else begin
       // Cycle 0: M20Ks are reading old data at in_pixel; latch incoming pixel for Cycle 1 (S_WRITE)
       p_px     <= in_pixel;
       p_uv     <= {q12_to_q2(in_i_iq), q12_to_q2(in_q_iq)};
       p_y      <= {in_luma_good, in_good, q12_to_q4(in_y_iq)};
       p_cg     <= in_good;
       p_known  <= in_field_known;
       p_parity <= in_parity;
       p_setup  <= in_setup;
       p_field  <= in_field_start;
       p_line   <= in_line_index;
       p_slot   <= in_slot;
       if (in_pixel == 10'd0) begin
        have_field <= 1'b1;
        cur_field  <= in_field_start;
        cur_parity <= in_parity;
       end
       state <= S_WRITE;
      end
     end
    end

    S_WRITE: begin
     // Cycle 1: M20Ks commit p_uv/p_y/p_cg at p_px while q_uv/q_y/q_top_cg hold Cycle-0 reads!
     if (fill_cnt >= 3'd2) begin
      logic [1:0] mid_b;
      mid_b           = wr_idx ^ 2'd2;
      out_valid       <= 1'b1;
      out_y_iq        <= {{7{y_mid_w[11]}}, y_mid_w[11:0], 8'd0};
      out_i_iq        <= mid_cg ? {{5{filt_i_q2[11]}}, filt_i_q2, 10'd0} : {{7{mid_i[9]}}, mid_i, 10'd0};
      out_q_iq        <= mid_cg ? {{5{filt_q_q2[11]}}, filt_q_q2, 10'd0} : {{7{mid_q[9]}}, mid_q, 10'd0};
      out_luma_good   <= y_mid_w[13];
      out_good        <= mid_cg;
      out_field_known <= m_known[mid_b[0]];
      out_parity      <= m_parity[mid_b[0]];
      out_setup       <= m_setup[mid_b[0]];
      out_field_start <= m_field[mid_b[0]];
      out_line_index  <= m_line[mid_b[0]];
      out_slot        <= m_slot[mid_b[0]];
      out_pixel       <= p_px;
     end

     if (p_px == LAST_PX) begin
      logic [2:0] next_fill;
      m_known[wr_idx[0]]  <= p_known;
      m_parity[wr_idx[0]] <= p_parity;
      m_setup[wr_idx[0]]  <= p_setup;
      m_field[wr_idx[0]]  <= p_field;
      m_line[wr_idx[0]]   <= p_line;
      m_slot[wr_idx[0]]   <= p_slot;
      next_fill = (fill_cnt < 3'd4) ? (fill_cnt + 3'd1) : 3'd4;
      wr_idx   <= wr_idx + 2'd1;
      fill_cnt <= next_fill;
      if (p_slot == LAST_SLOT) begin
       state     <= S_DRAIN;
       drain_rem <= (next_fill >= 3'd2) ? 2'd2 : 2'd1;
       drain_idx <= (next_fill >= 3'd2) ? (wr_idx - 2'd1) : wr_idx;
       drain_px  <= 10'd0;
      end else begin
       state <= S_RUN;
      end
     end else begin
      state <= S_RUN;
     end
    end

    S_DRAIN: begin
     d1_v        <= 1'b1;
     d1_top_b    <= drain_idx ^ 2'd2;
     d1_mid_b    <= drain_idx;
     d1_has_top2 <= (fill_cnt >= 3'd4) || (fill_cnt == 3'd3 && drain_rem == 2'd1);
     d1_px       <= drain_px;
     d1_known    <= m_known[drain_idx[0]];
     d1_parity   <= m_parity[drain_idx[0]];
     d1_setup    <= m_setup[drain_idx[0]];
     d1_field    <= m_field[drain_idx[0]];
     d1_line     <= m_line[drain_idx[0]];
     d1_slot     <= m_slot[drain_idx[0]];
     if (drain_px == LAST_PX) begin
      drain_px <= 10'd0;
      if (drain_rem <= 2'd1) begin
       state      <= S_RUN;
       fill_cnt   <= 3'd0;
       wr_idx     <= 2'd0;
       have_field <= 1'b0;
      end else begin
       drain_rem <= drain_rem - 2'd1;
       drain_idx <= drain_idx + 2'd1;
      end
     end else begin
      drain_px <= drain_px + 10'd1;
     end
    end

    default: state <= S_RUN;
   endcase
  end
 end

 assign drain_idle = (state == S_RUN) && (fill_cnt == 3'd0) && !d1_v && !out_valid;
endmodule
