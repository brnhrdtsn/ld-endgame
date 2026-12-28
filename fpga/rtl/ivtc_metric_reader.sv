// Read each packed luma row on a stride-4 grid (rows 2, 6, 10, ..., 238), which
// covers all 32 ivtc_relative_score rows (58..182 step 4) bit-exactly while
// bounding static/low-motion 60i DDR traffic to 60 rows (4x reduction vs 240).
// On sparse stride-16 comb-check rows (26..218 step 16), also reads center[r],
// prev[r_adj], and next[r_adj] into unused depth of the existing 256-bit M20K
// row buffers (0 extra M20Ks) to measure true per-frame center-vs-partner
// weave combing -> previous_peak / next_peak (31 = strong combing detected).
// Keep 256-bit M20K row buffers so rready stays asserted continuously during
// RECEIVE; stalling rready mid-burst locks the shared LPDDR4B read arbiters
// and starves 60i BWDIF.
module ivtc_metric_reader #(parameter integer WIDTH=720, ROWS=240)(
 input wire clk,reset,memory_ready,cancel,job_valid,output wire job_ready,
 input wire [3:0] previous_bank,center_bank,next_bank,input wire parity,sealed_luma_good,
 output logic done,input wire done_ready,output logic good,fault,
 output wire [9:0] relative_score,output logic [5:0] repeat_peak,
 output logic [4:0] previous_peak,next_peak,output logic [31:0] job_cycles,
 output logic [29:0] araddr,output logic [7:0] arlen,output wire arvalid,input wire arready,
 input wire [255:0] rdata,input wire [1:0] rresp,input wire [6:0] rid,
 input wire rlast,rvalid,output wire rready
);
 localparam integer LUMA_BYTE_OFFSET=(WIDTH+32)*4;
 localparam integer ROW_BEATS=(15+WIDTH+2+31)/32;
 localparam integer TILES=WIDTH/16;
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8;
 localparam bit     PAL_MAP = (ROWS > 256) || (WIDTH > 768);
 localparam logic [ROW_W-1:0] COMB_HI = (ROWS > 256) ? ROW_W'(266) : ROW_W'(218);
 typedef enum logic [2:0] {IDLE,ISSUE,ADDRESS,RECEIVE,SCAN,FINISH_ROW} state_t;
 state_t state;
 logic [3:0] banks[3];
 logic job_parity_r;
 logic [2:0] read_step;
 logic upper,aborted,all_good;
 logic [ROW_W-1:0] row_index;
 logic [3:0] beat;
 logic [9:0] column,delayed_column;
 logic [2:0] scan_sub,delayed_sub;
 logic sample_valid;
 wire [9:0] position=column+10'd15;
 logic [4:0] lane;
 wire [7:0] luma_q;
 logic [7:0] luma_p0;
 wire stop=aborted||cancel||!memory_ready||fault;
 assign arvalid=state==ADDRESS;
 assign rready=state==RECEIVE;
 wire take=rvalid&&rready;
 wire malformed=rid!=0||rresp!=0||rlast!=(beat==arlen[3:0]);
 assign job_ready=state==IDLE&&!done&&!reset&&!cancel&&memory_ready&&!fault;
 wire start=job_valid&&job_ready;

 // Sparse stride-16 comb-check rows (26..COMB_HI step 16, strictly inside [1..ROWS-2])
 wire comb_row = (row_index >= ROW_W'(26)) && (row_index <= COMB_HI) &&
                 (row_index[3:0] == 4'd10) && (int'(row_index) + 1 < ROWS);
 wire [ROW_W-1:0] r_adj = job_parity_r ? (row_index + ROW_W'(1)) : (row_index - ROW_W'(1));
 wire [2:0] max_read_step = comb_row ? 3'd6 : 3'd1;

 // Map read_step (0..6) -> (bank 0..2, row); stored directly in unified words[{read_step, upper, beat}]
 // Slots 5 & 6 hold same-field vertical neighbors center[r-1] & center[r+1] (0 extra M20Ks, 7/8 slots used!)
 logic [3:0] issue_bank;
 logic [ROW_W-1:0] issue_row;
 always_comb begin
  case (read_step)
   3'd0: begin issue_bank=banks[0]; issue_row=row_index;            end // prev[r]
   3'd1: begin issue_bank=banks[1]; issue_row=row_index;            end // next[r]
   3'd2: begin issue_bank=banks[2]; issue_row=row_index;            end // center[r]
   3'd3: begin issue_bank=banks[0]; issue_row=r_adj;                end // prev[r_adj]
   3'd4: begin issue_bank=banks[1]; issue_row=r_adj;                end // next[r_adj]
   3'd5: begin issue_bank=banks[2]; issue_row=row_index - ROW_W'(1); end // center[r-1]
   default: begin issue_bank=banks[2]; issue_row=row_index + ROW_W'(1); end // center[r+1]
  endcase
 end

 // Single unified 256-bit M20K row cache (7 slots x 32 beats = 224 words <= 256 -> 7 M20Ks, 0 extra!):
 //   slot 0: prev[r], slot 1: next[r], slot 2: center[r], slot 3: prev[r_adj], slot 4: next[r_adj],
 //   slot 5: center[r-1], slot 6: center[r+1]
 // rready stays asserted continuously during RECEIVE; SCAN reads slots sequentially (2 or 7 cycles/px).
 (* ramstyle="M20K, no_rw_check" *) logic [255:0] words[256];
 logic [255:0] q0;
 always_ff @(posedge clk) begin
  if (take && !stop && !malformed) words[{read_step, upper, beat}] <= rdata;
  if (state == SCAN) q0 <= words[{scan_sub, position[9:5]}];
 end
 assign luma_q = q0[8*lane+:8];
 always_ff @(posedge clk)begin
  sample_valid<=!reset&&!stop&&state==SCAN;
  if(state==SCAN)begin lane<=position[4:0];delayed_column<=column;delayed_sub<=scan_sub;end
  if(sample_valid && delayed_sub==3'd0) luma_p0 <= luma_q;
 end
 wire base_valid = sample_valid && (delayed_sub == 3'd1);
 wire [9:0] score_x=delayed_column-10'd1;
 ivtc_relative_score #(.ROW_W(ROW_W)) score(.clk,.start(reset||start),
  .accepted(base_valid&&delayed_column>=1&&int'(delayed_column)<=WIDTH),
  .column({5'd0,score_x[2:0]}+8'd1),.columns(8'd8),.row_index,
  .previous_rgb({3{luma_p0}}),.next_rgb({3{luma_q}}),.score(relative_score));

 logic [7:0] left_y[2],center_y[2];
 wire [7:0] smoothed[2];
 wire [7:0] luma_pair[2] = '{luma_p0, luma_q};
 for(genvar p=0;p<2;p++)begin: smooth
  always_ff @(posedge clk)if(base_valid)begin left_y[p]<=center_y[p];center_y[p]<=luma_pair[p];end
  assign smoothed[p]=8'(({2'd0,left_y[p]}+{1'b0,center_y[p],1'b0}+{2'd0,luma_pair[p]}+10'd2)>>2);
 end
 wire signed [8:0] delta=$signed({1'b0,smoothed[0]})-$signed({1'b0,smoothed[1]});
 wire [9:0] tile_x=delayed_column-10'd2;
 wire [5:0] tile=tile_x[9:4];
 (* ramstyle="M20K, no_rw_check" *) logic [5:0] tile_sums[0:63];
 logic [5:0] tile_sum_q,running_sum,peak;
 wire [5:0] seed=tile_x[3:0]!=0?running_sum:(row_index[3:0]==4'd2 ? 6'd0 : tile_sum_q);
 wire [5:0] sum=seed+((seed<6'd48&&(delta>8||delta< -8))?6'd4:6'd0);
 always_ff @(posedge clk)begin
  if(base_valid&&delayed_column>=2&&tile_x[3:0]==15)tile_sums[tile]<=sum;
  tile_sum_q<=tile_sums[tile];
 end
 always_ff @(posedge clk)begin
  if(reset||start)peak<=0;
  else if(base_valid&&delayed_column>=2)begin
   running_sum<=sum;
   if(tile_x[3:0]==15&&sum>peak)peak<=sum;
  end
 end

 // PQ Pack 8 / Endless Summer II fix: Per-frame sparse center-vs-partner combing check on comb_row (0 extra M20Ks, 0 DSPs).
 // Signed 4-px comb excess cancels alternating +,-,+,- 3.58 MHz dot-crawl/texture while preserving true horizontal combing bars.
 // Subtracting intra-field 1-line vertical peak 2*min(|c[r]-c[r-1]|, |c[r]-c[r+1]|) eliminates false fallbacks on sparkling
 // 1-line progressive ocean ripples while leaving multi-line moving objects, edit cuts, and 60i scrolling credits untouched.
 function automatic logic signed [9:0] comb_excess_signed(input logic [7:0] c, p0, p1, input logic [8:0] intra_pen);
  logic signed [10:0] d_mid, d_span;
  logic [10:0] abs_mid, abs_span, pen_tot, mag;
  logic [8:0] mag_clamped;
  d_mid  = ($signed({3'd0, c}) <<< 1) - $signed({3'd0, p0}) - $signed({3'd0, p1});
  d_span = $signed({3'd0, p0}) - $signed({3'd0, p1});
  abs_mid  = d_mid[10]  ? 11'(-d_mid)  : 11'(d_mid);
  abs_span = d_span[10] ? 11'(-d_span) : 11'(d_span);
  pen_tot  = abs_span + {2'd0, intra_pen};
  if (abs_mid > pen_tot) begin
   mag = abs_mid - pen_tot;
   mag_clamped = (mag >= 11'd511) ? 9'd511 : mag[8:0];
   comb_excess_signed = d_mid[10] ? -$signed({1'b0, mag_clamped}) : $signed({1'b0, mag_clamped});
  end else begin
   comb_excess_signed = 10'sd0;
  end
 endfunction

 logic [7:0] c_n0, c_cur, c_p1, c_n1, c_up;
 logic       en_pend, en_box_moving;
 logic [4:0] en_x;
 logic [7:0] en_c_cur, en_c_n0, en_c_n1;
 logic [8:0] en_intra_pen;
 logic signed [11:0] cell_sum_p, cell_sum_n;
 logic signed [10:0] mot_sum_0, mot_sum_1;
 logic [3:0] blk_cnt_p, blk_cnt_n, rows_hit_p, rows_hit_n, rows_sym;
 logic [7:0] row_cnt_p, row_cnt_n;
 logic row_hit_p, row_hit_n;
 logic [11:0] tot_cnt_p, tot_cnt_n;
 wire [9:0] comb_x = delayed_column - 10'd1;
 wire comb_px_active = sample_valid && comb_row && (delayed_column >= 10'd1) && (int'(delayed_column) <= WIDTH);
 wire row_sym_cur = row_hit_p && row_hit_n &&
                    (row_cnt_p >= 8'd12) && (row_cnt_n >= 8'd12) &&
                    ({1'b0, row_cnt_p} < {row_cnt_n, 1'b0}) &&
                    ({1'b0, row_cnt_n} < {row_cnt_p, 1'b0});
 // Single time-shared comb_excess_signed unit (ep at delayed_sub==6, en on the next clock via en_pend -> -180 ALUTs!).
 wire signed [8:0] du_s_w = $signed({1'b0, c_cur}) - $signed({1'b0, c_up});
 wire signed [8:0] dd_s_w = $signed({1'b0, c_cur}) - $signed({1'b0, luma_q});
 wire [7:0] du_a_w = du_s_w[8] ? 8'(-du_s_w) : du_s_w[7:0];
 wire [7:0] dd_a_w = dd_s_w[8] ? 8'(-dd_s_w) : dd_s_w[7:0];
 wire [8:0] intra_pen_w = {(du_a_w < dd_a_w) ? du_a_w : dd_a_w, 1'b0};
 wire signed [9:0] comb_e_shared = comb_excess_signed(
  en_pend ? en_c_cur     : c_cur,
  en_pend ? en_c_n0      : luma_p0,
  en_pend ? en_c_n1      : c_p1,
  en_pend ? en_intra_pen : intra_pen_w
 );
 always_ff @(posedge clk) begin
  if (reset || start) begin
   en_pend <= 1'b0; en_box_moving <= 1'b0;
   cell_sum_p <= 0; cell_sum_n <= 0;
   mot_sum_0 <= 0; mot_sum_1 <= 0;
   blk_cnt_p <= 0; blk_cnt_n <= 0;
   row_cnt_p <= 0; row_cnt_n <= 0;
   row_hit_p <= 0; row_hit_n <= 0;
   rows_hit_p <= 0; rows_hit_n <= 0; rows_sym <= 0;
   tot_cnt_p <= 0; tot_cnt_n <= 0;
  end else begin
   en_pend <= 1'b0;
   if (en_pend) begin
    logic signed [11:0] sn_next;
    logic [11:0] an;
    logic hit_n;
    logic [3:0] bn_next;
    sn_next = (en_x[1:0] == 2'd0) ? {{2{comb_e_shared[9]}}, comb_e_shared} : (cell_sum_n + {{2{comb_e_shared[9]}}, comb_e_shared});
    cell_sum_n <= sn_next;
    if (en_x[1:0] == 2'd3) begin
     an = sn_next[11] ? 12'(-sn_next) : 12'(sn_next);
     hit_n = en_box_moving && (an > 12'd128);
     bn_next = (en_x[4:2] == 3'd0) ? {3'd0, hit_n} : (blk_cnt_n + {3'd0, hit_n});
     blk_cnt_n <= bn_next;
     if (bn_next >= 4'd4) row_hit_n <= 1'b1;
     if (hit_n && row_cnt_n != 8'd255) row_cnt_n <= row_cnt_n + 8'd1;
     if (hit_n && tot_cnt_n != 12'd4095) tot_cnt_n <= tot_cnt_n + 12'd1;
    end
   end
   if (comb_px_active) begin
    if (delayed_sub == 3'd1) begin
     c_n0  <= luma_q;
    end else if (delayed_sub == 3'd2) begin
     c_cur <= luma_q;
    end else if (delayed_sub == 3'd3) begin
     c_p1  <= luma_q;
    end else if (delayed_sub == 3'd4) begin
     c_n1  <= luma_q;
    end else if (delayed_sub == 3'd5) begin
     c_up  <= luma_q;
    end else if (delayed_sub == 3'd6) begin
     logic signed [11:0] sp_next;
     logic [11:0] ap;
     logic [10:0] am0, am1;
     logic signed [8:0] dm0, dm1;
     logic signed [10:0] m0_next, m1_next;
     logic box_moving, hit_p;
     logic [3:0] bp_next;
     sp_next = (comb_x[1:0] == 2'd0) ? {{2{comb_e_shared[9]}}, comb_e_shared} : (cell_sum_p + {{2{comb_e_shared[9]}}, comb_e_shared});
     dm0 = $signed({1'b0, luma_p0}) - $signed({1'b0, c_n0});
     dm1 = $signed({1'b0, c_p1})    - $signed({1'b0, c_n1});
     m0_next = (comb_x[1:0] == 2'd0) ? {{2{dm0[8]}}, dm0} : (mot_sum_0 + {{2{dm0[8]}}, dm0});
     m1_next = (comb_x[1:0] == 2'd0) ? {{2{dm1[8]}}, dm1} : (mot_sum_1 + {{2{dm1[8]}}, dm1});
     cell_sum_p <= sp_next;
     mot_sum_0  <= m0_next;
     mot_sum_1  <= m1_next;
     am0 = m0_next[10] ? 11'(-m0_next) : 11'(m0_next);
     am1 = m1_next[10] ? 11'(-m1_next) : 11'(m1_next);
     box_moving = (am0 >= 11'd64) || (am1 >= 11'd64);
     en_pend       <= 1'b1;
     en_x          <= comb_x[4:0];
     en_c_cur      <= c_cur;
     en_c_n0       <= c_n0;
     en_c_n1       <= c_n1;
     en_intra_pen  <= intra_pen_w;
     en_box_moving <= box_moving;
     if (comb_x[1:0] == 2'd3) begin
      ap    = sp_next[11] ? 12'(-sp_next) : 12'(sp_next);
      hit_p = box_moving && (ap > 12'd128);
      bp_next = (comb_x[4:2] == 3'd0) ? {3'd0, hit_p} : (blk_cnt_p + {3'd0, hit_p});
      blk_cnt_p <= bp_next;
      if (bp_next >= 4'd4) row_hit_p <= 1'b1;
      if (hit_p && row_cnt_p != 8'd255) row_cnt_p <= row_cnt_p + 8'd1;
      if (hit_p && tot_cnt_p != 12'd4095) tot_cnt_p <= tot_cnt_p + 12'd1;
     end
    end
   end else if (state == FINISH_ROW && !sample_valid && !en_pend && comb_row) begin
    if (row_hit_p   && rows_hit_p != 4'd15) rows_hit_p <= rows_hit_p + 4'd1;
    if (row_hit_n   && rows_hit_n != 4'd15) rows_hit_n <= rows_hit_n + 4'd1;
    if (row_sym_cur && rows_sym   != 4'd15) rows_sym   <= rows_sym   + 4'd1;
    row_hit_p <= 1'b0;
    row_hit_n <= 1'b0;
    row_cnt_p <= 8'd0;
    row_cnt_n <= 8'd0;
   end
  end
 end

 // Even when peak==48 (high-motion field), always visit all stride-16 comb_rows (26, 42, ..., COMB_HI)
 // plus the central relative_score band (58..182) so 60i/50i lower-third credits/subtitles are never missed.
 logic [ROW_W-1:0] next_row;
 always_comb begin
  if (peak == 6'd48) begin
   if      (row_index < ROW_W'(26)  && 27  < ROWS) next_row = ROW_W'(26);
   else if (row_index < ROW_W'(42)  && 43  < ROWS) next_row = ROW_W'(42);
   else if (row_index < ROW_W'(58)  && 58  < ROWS) next_row = ROW_W'(58);
   else if (row_index < ROW_W'(186))               next_row = row_index + ROW_W'(4);
   else if (row_index < ROW_W'(202) && 203 < ROWS) next_row = ROW_W'(202);
   else if (row_index < ROW_W'(218) && 219 < ROWS) next_row = ROW_W'(218);
   else if (ROWS > 256 && int'(row_index) < 234 && 235 < ROWS) next_row = ROW_W'(234);
   else if (ROWS > 256 && int'(row_index) < 250 && 251 < ROWS) next_row = ROW_W'(250);
   else if (ROWS > 256 && int'(row_index) < 266 && 267 < ROWS) next_row = ROW_W'(266);
   else                                            next_row = row_index + ROW_W'(4);
  end else begin
   next_row = row_index + ROW_W'(4);
  end
 end
 // Two-path combing detector:
 //  Path 1 (edit cuts / 60i): (>=3 stride-16 rows with >=32 boxes) or >=40 boxes, with 2:1 partner-asymmetry guard
 //         (protects progressive moving ocean/ripples/panning film and crisp architectural edges).
 //  Path 2 (60i credits/overlays over moving film): >=2 rows with per-row 2:1 symmetric combing (>=12 boxes each).
 wire [3:0] rows_hit_p_eff = (rows_hit_p == 4'd15) ? 4'd15 : (rows_hit_p + {3'd0, row_hit_p});
 wire [3:0] rows_hit_n_eff = (rows_hit_n == 4'd15) ? 4'd15 : (rows_hit_n + {3'd0, row_hit_n});
 wire [3:0] rows_sym_eff   = (rows_sym   == 4'd15) ? 4'd15 : (rows_sym   + {3'd0, row_sym_cur});
 wire comb_raw_p   = ((rows_hit_p_eff >= 4'd3) && (tot_cnt_p >= 12'd32)) || (tot_cnt_p >= 12'd40);
 wire comb_raw_n   = ((rows_hit_n_eff >= 4'd3) && (tot_cnt_n >= 12'd32)) || (tot_cnt_n >= 12'd40);
 wire comb_sym_60i = (rows_sym_eff   >= 4'd2);
 wire comb_bad_p   = (comb_raw_p && ({1'b0, tot_cnt_n} < {tot_cnt_p, 1'b0})) || comb_sym_60i;
 wire comb_bad_n   = (comb_raw_n && ({1'b0, tot_cnt_p} < {tot_cnt_n, 1'b0})) || comb_sym_60i;
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=IDLE;done<=0;good<=0;fault<=0;aborted<=0;job_cycles<=0;repeat_peak<=0;
   previous_peak<=0;next_peak<=0;araddr<=0;arlen<=0;read_step<=0;scan_sub<=0;job_parity_r<=0;
  end else begin
   if(done_ready)done<=0;
   if(state!=IDLE)begin
    job_cycles<=job_cycles+1'b1;
    if(cancel||!memory_ready||(take&&malformed))aborted<=1;
    if(!memory_ready||(take&&malformed))fault<=1;
   end
   case(state)
    IDLE:if(start)begin
     banks[0]<=previous_bank;banks[1]<=next_bank;banks[2]<=center_bank;job_parity_r<=parity;
     all_good<=sealed_luma_good;
     aborted<=0;job_cycles<=0;row_index<=ROW_W'(2);read_step<=0;upper<=0;scan_sub<=0;state<=ISSUE;
    end
    ISSUE:if(stop)begin good<=0;done<=1;state<=IDLE;end
          else begin
           araddr<=(PAL_MAP ? {4'h2,issue_bank,9'(issue_row),13'd0}
                            : {6'd0,issue_bank,8'(issue_row),12'd0})
                  +30'(LUMA_BYTE_OFFSET)+(upper?30'd512:30'd0);
           arlen<=upper?8'(ROW_BEATS-17):8'((ROW_BEATS>16?16:ROW_BEATS)-1);
           beat<=0;state<=ADDRESS;
          end
    ADDRESS:if(arready)state<=RECEIVE;
    RECEIVE:if(take)begin
     beat<=beat+1'b1;
     if(rlast)begin
      if(stop||malformed)begin good<=0;done<=1;state<=IDLE;end
      else if(ROW_BEATS>16&&!upper)begin upper<=1;state<=ISSUE;end
      else if(read_step<max_read_step)begin upper<=0;read_step<=read_step+3'd1;state<=ISSUE;end
      else begin column<=0;scan_sub<=0;state<=SCAN;end
     end
    end
    SCAN:if(stop)state<=FINISH_ROW;
         else if(scan_sub==max_read_step)begin
          scan_sub<=3'd0;
          if(int'(column)==WIDTH+1)state<=FINISH_ROW;else column<=column+1'b1;
         end else scan_sub<=scan_sub+3'd1;
    FINISH_ROW:if(!sample_valid && !en_pend)begin
     if(stop||(int'(row_index)+4>=ROWS)||(peak==6'd48&&row_index>=COMB_HI))begin
      good<=all_good&&!stop;repeat_peak<=peak;
      previous_peak<=comb_bad_p ? 5'd31 : ((tot_cnt_p >= 12'd30) ? 5'd30 : tot_cnt_p[4:0]);
      next_peak    <=comb_bad_n ? 5'd31 : ((tot_cnt_n >= 12'd30) ? 5'd30 : tot_cnt_n[4:0]);
      done<=1;state<=IDLE;
     end else begin
      row_index<=next_row;
      upper<=0;read_step<=0;state<=ISSUE;
     end
    end
    default:state<=IDLE;
   endcase
  end
 end
endmodule
