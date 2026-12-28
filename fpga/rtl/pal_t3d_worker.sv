`timescale 1ns/1ps
// Streaming real-time BBC Transform PAL 3D (16x32x8) + automatic 2D (16x16) fallback worker.
// Replaces comb3d_board_worker + comb3d_scene_blend in PAL_MODE=1 with:
//   - 8-row x 8-beat (32-beat AXI4 burst) tiled LPDDR4 reader w/ full provenance verification
//   - Ping-pong strip input buffer (2048x96 = 10 M20Ks) + 4-bank seam column buffer (512x96 = 3 M20Ks)
//   - 240 MHz pal_t3d_fft_core (PACE2_OUT=1, 766 clks/tile overlapped = 14.4 ms/field)
//   - 3-bank rotating 8-line OLA chroma RAM (3 x 1024x120 = 18 M20Ks, 15-bit signed Q4 chroma)
//   - 1-line full-precision Q12 raw original buffer (128x200 = 5 M20Ks)
//   - Cold-reset-only AXI rule: job_cancel cleanly drains any in-flight AXI read burst before job_done.
module pal_t3d_worker #(
 parameter integer FIRST_SLOT = 20,
 parameter integer LAST_SLOT  = 309,
 parameter integer WIDTH      = 1020,
 parameter integer BANK_BITS  = 4,
 parameter integer REF_CNT    = 8,
 parameter logic [29:0] BASE  = 30'h04000000,
 parameter logic [10:0] T_SQ_Q10 = 11'd164 // 0.40^2 * 1024 = 164 (exact ld-chroma-decoder default)
)(
 output wire [7:0]            status_observe,
 input  logic                 fast_clk,
 input  logic                 clk, reset, memory_ready,
 input  wire                  job_valid,
 output wire                  job_ready,
 input  wire [BANK_BITS-1:0]  job_bank [0:REF_CNT-1],
 output wire [BANK_BITS-1:0]  lookup_bank,
 input  wire [63:0]           lookup_field,
 input  wire [31:0]           lookup_sequence,
 input  wire [31:0]           job_epoch,
 input  wire [REF_CNT-1:0]    job_reference_valid,
 input  wire [1:0]            job_3d_ok,
 input  wire                  job_cancel,
 output logic                 job_done,
 output wire                  job_odd_active,
 output wire                  idle,
 output logic                 fault,
 // Downstream stream directly to rgb_shared_line (matches comb3d_board_engine output contract 100%)
 output logic                 out_valid,
 input  wire                  out_ready,
 output logic signed [25:0]   out_y,
 output logic signed [24:0]   out_c,
 output logic                 out_good,
 output logic [9:0]           out_pixel,
 output logic [8:0]           out_slot,
 output logic                 out_parity,
 output logic                 out_setup,
 output logic [63:0]          out_field,
 output logic [63:0]          out_line,
 output wire                  out_desc_valid,
 output logic                 out_desc_good,
 output logic                 out_desc_vswitch,
 output logic signed [15:0]   out_desc_phase,
 // AXI4 Read Master (80 MHz clk, 256-bit data, 32-beat/8-beat bursts)
 output logic [29:0]          araddr,
 output logic [7:0]           arlen,
 output wire  [2:0]           arsize,
 output wire  [1:0]           arburst,
 output wire  [6:0]           arid,
 output logic                 arvalid,
 input  wire                  arready,
 input  wire  [255:0]         rdata,
 input  wire  [1:0]           rresp,
 input  wire  [6:0]           rid,
 input  wire                  rlast,
 input  wire                  rvalid,
 output wire                  rready
);
 localparam logic [8:0] PAL_ACTIVE_FIRST = 9'd22;
 localparam logic [8:0] PAL_DDR_MAX_ROW  = 9'd310; // CLOSE_SLOT=310 (rows 0..310 written to DDR)
 localparam logic [5:0] LAST_BAND        = 6'(LAST_SLOT / 8) - 6'd1; // 37 for LAST_SLOT=309 (top chunks 1..38)

 assign arsize  = 3'd5;
 assign arburst = 2'b01;
 assign arid    = 7'd0;

 // Helper: convert 24-bit Q12 IRE sample -> 12-bit signed Q4 centered at +32.0 IRE (-512 in Q4).
 // Range [-96.0 .. +159.9] IRE: zero clipping from -43 IRE sync to +133.3 IRE 100% yellow bars!
 function automatic logic signed [11:0] q12_to_q4c(input logic signed [23:0] s, input logic ok);
  logic signed [23:0] q4c;
  if (!ok) return 12'sd0;
  q4c = ((s + 24'sd128) >>> 8) - 24'sd512;
  if (q4c > 24'sd2047)       return  12'sd2047;
  else if (q4c < -24'sd2048) return -12'sd2048;
  else                       return q4c[11:0];
 endfunction

 function automatic logic signed [14:0] sat15_16(input logic signed [15:0] v);
  if (v > 16'sd16383)       return  15'sd16383;
  else if (v < -16'sd16384) return -15'sd16384;
  else                      return v[14:0];
 endfunction

 // ===========================================================================
 // 1. Job / Field / Band State & Cached Field/Row Metadata (80 MHz clk)
 // ===========================================================================
 typedef enum logic [2:0] {
  J_IDLE        = 3'd0,
  J_LOOKUP      = 3'd1,
  J_FIELD_INIT  = 3'd2,
  J_BAND_HDR    = 3'd3,
  J_BAND_RUN    = 3'd4,
  J_FIELD_DRAIN = 3'd5,
  J_CANCEL      = 3'd6
 } jstate_t;
 jstate_t jstate;

 logic [REF_CNT-1:0]   j_refs;
 logic [BANK_BITS-1:0] j_banks [0:REF_CNT-1];
 logic [1:0]           j_3d_ok;
 logic [31:0]          j_epoch;
 logic [3:0]           lk_cnt;
 logic [63:0]          out_fid_even, out_fid_odd;
 logic [63:0]          hdr_fid_r;
 logic [31:0]          hdr_fseq_r;
 logic                 hdr_meta_cap;

 logic        parity; // 0 = even (z_out=3), 1 = odd (z_out=4)
 logic        field_mode_2d;
 logic [5:0]  band;   // 0..37
 logic [1:0]  bank_emit, bank_top, bank_bot;

 wire [2:0]  z_out     = parity ? 3'd4 : 3'd3;
 wire [63:0] cur_out_fid = parity ? out_fid_odd : out_fid_even;
 wire [5:0]  top_chunk = band + 6'd1; // 1..38
 wire [5:0]  bot_chunk = band + 6'd2; // 2..39

 assign job_odd_active = parity;
 assign lookup_bank    = (jstate == J_LOOKUP && lk_cnt < 4'd8) ? j_banks[lk_cnt[2:0]] : j_banks[0];

 // Provenance masks per band: hdr_top_ok[z][r] (rows of top_chunk), hdr_bot_ok[z][r] (rows of bot_chunk)
 logic [7:0] hdr_top_ok [0:7];
 logic [7:0] hdr_bot_ok [0:7];

 // Compact M20K metadata storage (3 M20Ks replaces 2,688 FFs + 1,800 ALUTs of f_id/f_seq/zt/zb/em arrays!):
 //   addr 0..7   ({2'b00, z}):        meta_ram64 = f_id[z],      meta_ram32 = f_seq[z]
 //   addr 8..31  ({bank+1, row[2:0]}): meta_ram64 = line[63:0],   meta_ram32 = {12'd0, good, pgood, vsw, setup, phase[15:0]}
 (* ramstyle = "M20K, no_rw_check" *) logic [63:0] meta_ram64 [0:31];
 (* ramstyle = "M20K, no_rw_check" *) logic [31:0] meta_ram32 [0:31];
 logic        meta_we;
 logic [4:0]  meta_wa, meta_ra;
 logic [63:0] meta_wd64, meta_q64;
 logic [31:0] meta_wd32, meta_q32;
 always_ff @(posedge clk) begin
  if (meta_we) begin
   meta_ram64[meta_wa] <= meta_wd64;
   meta_ram32[meta_wa] <= meta_wd32;
  end
  meta_q64 <= meta_ram64[meta_ra];
  meta_q32 <= meta_ram32[meta_ra];
 end

 // Single active emitter row metadata (latched once per emitted line from meta_ram!)
 logic               em_cur_good, em_cur_pgood, em_cur_vsw, em_cur_setup;
 logic signed [15:0] em_cur_phase;
 logic [63:0]        em_cur_line;

 // Header fetcher sub-state inside J_BAND_HDR
 logic       hdr_need_top, hdr_need_bot, hdr_fetching_bot;
 logic [2:0] hdr_z;
 logic       hdr_req_pend, hdr_done;

 // Ping-pong strip reader (strips 1..15) inside J_BAND_RUN
 logic [1:0] slot_full; // bit 0 = pp0 ready for FFT, bit 1 = pp1 ready for FFT
 logic [3:0] sr_strip;  // 1..15 (16 = done)
 logic       sr_pp;
 logic [2:0] sr_z;
 logic       sr_is_bot; // 0 = top_chunk (y 0..7), 1 = bot_chunk (y 8..15)
 logic       sr_half;   // 0 = rows 0..3, 1 = rows 4..7 (32-beat burst!)
 logic       sr_active;

 // 80 MHz side tracker for 240 MHz FFT strip execution (strips 1..15; 16 = done)
 logic [4:0] fft_strip_80;
 logic       fft_pp_80;
 logic       fft_busy_80;
 logic       fft_go_tog_80, fft_done_tog_80;
 logic [3:0] fft_go_strip_80;
 logic       fft_go_pp_80, fft_go_odd_80, fft_go_m2d_80;
 logic [5:0] fft_go_band_80;
 logic [1:0] fft_go_btop_80, fft_go_bbot_80;

 // 80 MHz -> 240 MHz OLA bank_bot clear handshake
 logic       clr_busy_80;
 logic       clr_go_tog_80, clr_done_tog_80;
 logic [1:0] clr_bank_80;

 // 80 MHz -> 240 MHz in_buf / seam_buf write transfer (1 beat per clk80 = 3 fast_clk, 0 backpressure!)
 logic        ib80_tog;
 logic [10:0] ib80_addr;
 logic [95:0] ib80_data;
 logic        ib80_seam_we;
 logic [8:0]  ib80_seam_addr;

 // 80 MHz Line Emitter (concurrent with J_BAND_RUN + J_FIELD_DRAIN)
 typedef enum logic [2:0] {
  E_IDLE      = 3'd0,
  E_NEXT_ROW  = 3'd1,
  E_WAIT_META = 3'd2,
  E_FETCH     = 3'd3,
  E_LOAD_W    = 3'd4,
  E_WAIT_OLA  = 3'd5,
  E_STREAM    = 3'd6
 } estate_t;
 estate_t estate;

 logic        emit_active;
 logic [5:0]  emit_chunk;
 logic [1:0]  emit_bank_r;
 logic [2:0]  emit_r;
 logic [9:0]  emit_x;
 logic        orig_fetch_req, orig_fetch_done;
 logic [3:0]  orig_strip; // 0..15

 // Full-line 128 x 200-bit raw original line RAM (5 M20Ks, single-clock 80 MHz clk!)
 (* ramstyle = "M20K, no_rw_check" *) logic [199:0] orig_line_buf [0:127];
 logic        orig_we;
 logic [6:0]  orig_wa, orig_ra;
 logic [199:0] orig_wd, orig_q, orig_word_r;
 always_ff @(posedge clk) begin
  if (orig_we) orig_line_buf[orig_wa] <= orig_wd;
  orig_q <= orig_line_buf[orig_ra];
 end

 // 80 MHz <-> 240 MHz OLA emitter word read handshake (1 read every 8 pixels = 24 fast_clk!)
 logic         em_rd_tog_80, em_rd_ack_80;
 logic [1:0]   em_rd_bank_80;
 logic [9:0]   em_rd_addr_80;
 logic [119:0] em_ola_word_240; // written by 240 MHz before toggling ack, read by 80 MHz after ack!
 logic [119:0] em_ola_word_r;

 // ===========================================================================
 // 2. AXI4 Read Master & Zero-Fill Engine (80 MHz clk, 1 burst at a time)
 // ===========================================================================
 typedef enum logic [2:0] {
  A_IDLE  = 3'd0,
  A_AR    = 3'd1,
  A_R     = 3'd2,
  A_DRAIN = 3'd3,
  A_ZERO  = 3'd4
 } astate_t;
 astate_t astate;

 typedef enum logic [1:0] {
  AT_HDR   = 2'd0,
  AT_ORIG  = 2'd1,
  AT_STRIP = 2'd2
 } atype_t;
 atype_t axi_type;

 logic [5:0]  axi_beat, axi_len;
 logic [2:0]  axi_z;
 logic [5:0]  axi_chunk;
 logic [3:0]  axi_strip;
 logic        axi_pp, axi_is_bot, axi_half;
 logic [2:0]  axi_orig_r;

 wire axi_busy = (astate != A_IDLE);
 assign rready = (astate == A_R) || (astate == A_DRAIN);

 // Check if current strip half-chunk has ANY valid row in hdr_ok
 wire [3:0] sr_cur_ok4 = sr_is_bot
  ? (sr_half ? hdr_bot_ok[sr_z][7:4] : hdr_bot_ok[sr_z][3:0])
  : (sr_half ? hdr_top_ok[sr_z][7:4] : hdr_top_ok[sr_z][3:0]);
 wire sr_want_burst = (jstate == J_BAND_RUN) && sr_active && !slot_full[sr_pp] && !job_cancel && !fault;
 wire hdr_want_burst = (jstate == J_BAND_HDR) && hdr_req_pend && !job_cancel && !fault;
 wire orig_want_burst = emit_active && orig_fetch_req && !orig_fetch_done && !job_cancel && !fault;

 // Unpack incoming 256-bit AXI R beat -> 8 x 25-bit raw (for orig) and 8 x 12-bit Q4c (for strip)
 logic [199:0] rdata_orig_200;
 logic [95:0]  rdata_q4c_96;
 wire  [2:0]   r_row_in_chunk = {axi_half, axi_beat[4:3]};
 wire          r_strip_row_ok = axi_is_bot ? hdr_bot_ok[axi_z][r_row_in_chunk] : hdr_top_ok[axi_z][r_row_in_chunk];
 always_comb begin
  for (int k = 0; k < 8; k++) begin
   logic [31:0] w32;
   w32 = rdata[32*k +: 32];
   rdata_orig_200[25*k +: 25] = {w32[24], w32[23:0]};
   rdata_q4c_96[12*k +: 12]   = q12_to_q4c($signed(w32[23:0]), w32[24] && r_strip_row_ok);
  end
 end

 assign orig_we = (astate == A_R) && (axi_type == AT_ORIG) && rvalid && rready && !job_cancel && !fault;
 assign orig_wa = {axi_strip, axi_beat[2:0]};
 assign orig_wd = rdata_orig_200;
 assign orig_ra = emit_x[9:3];

 // Provenance verification for AT_HDR beats (beat[2:0] = row inside chunk 0..7)
 wire [8:0] hdr_exp_row = {axi_chunk, axi_beat[2:0]};
 wire       hdr_beat_ok = (hdr_exp_row <= PAL_DDR_MAX_ROW) &&
                          (rdata[255:224] == 32'h43335231) &&
                          (rdata[63:0]    == hdr_fid_r) &&
                          (rdata[191:128] == {j_epoch, hdr_fseq_r}) &&
                          (rdata[216:208] == hdr_exp_row) &&
                          (rdata[218]     == 1'b1) &&
                          (rdata[217]     == ~axi_z[0]);

 // Shared M20K metadata write/read port mux (disjoint writers, priority AT_HDR > E_NEXT_ROW on read!)
 wire hdr_start_fire = (astate == A_IDLE) && !orig_want_burst && hdr_want_burst;
 wire hdr_row_wr     = (astate == A_R) && (axi_type == AT_HDR) && rvalid && rready &&
                       !job_cancel && !fault && (axi_z == z_out);
 wire lk_row_wr      = (jstate == J_LOOKUP) && !job_cancel && (lk_cnt >= 4'd1) && (lk_cnt <= 4'd8);
 wire [1:0] hdr_wr_bank = axi_is_bot ? bank_bot : bank_top;
 always_comb begin
  meta_we   = 1'b0;
  meta_wa   = 5'd0;
  meta_wd64 = 64'd0;
  meta_wd32 = 32'd0;
  if (lk_row_wr) begin
   meta_we   = 1'b1;
   meta_wa   = {2'b00, 3'(lk_cnt - 4'd1)};
   meta_wd64 = lookup_field;
   meta_wd32 = lookup_sequence;
  end else if (hdr_row_wr) begin
   meta_we   = 1'b1;
   meta_wa   = {hdr_wr_bank + 2'd1, axi_beat[2:0]};
   meta_wd64 = rdata[127:64];
   meta_wd32 = {12'd0, hdr_beat_ok, hdr_beat_ok && rdata[219], rdata[221], rdata[220], rdata[207:192]};
  end
  meta_ra = hdr_start_fire ? {2'b00, hdr_z} : {emit_bank_r + 2'd1, emit_r};
 end

 // ===========================================================================
 // 3. 240 MHz (fast_clk) Storage + pal_t3d_fft_core + OLA RMW Engine
 // ===========================================================================
 logic reset_f, cancel_f;
 always_ff @(posedge fast_clk) begin
  reset_f  <= reset;
  cancel_f <= reset || job_cancel;
 end

 // Single-clock 240 MHz Ping-Pong Input RAM (2048 x 96 = 10 M20Ks) & 4-Bank Seam RAM (512 x 96 = 3 M20Ks)
 (* ramstyle = "M20K, no_rw_check" *) logic [95:0] in_buf   [0:2047];
 (* ramstyle = "M20K, no_rw_check" *) logic [95:0] seam_buf [0:511];
 logic [95:0] in_buf_q, seam_buf_q;
 logic        rd_use_seam_d;

 // 3-Bank Rotating 8-Line OLA Chroma RAM (3 x 1024 x 120 = 18 M20Ks, 8 x 15-bit signed Q4 pixels/word)
 (* ramstyle = "M20K, no_rw_check" *) logic [119:0] ola_b0 [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [119:0] ola_b1 [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [119:0] ola_b2 [0:1023];
 logic [119:0] ola_q0, ola_q1, ola_q2;

 // FFT core instance (PACE2_OUT=1 -> 1 output line every 2 clocks -> 0-collision 2-cycle OLA RMW!)
 logic               core_start, core_preload;
 logic               core_ready, core_xbuf_free, core_out_valid, core_done;
 logic               core_in_rd_en, core_in_rd_half;
 logic [2:0]         core_in_rd_z;
 logic [3:0]         core_in_rd_y;
 wire  [95:0]        core_in_rd_data = rd_use_seam_d ? seam_buf_q : in_buf_q;
 logic [3:0]         core_out_y;
 logic signed [13:0] core_out_px [0:15];

 logic               f_strip_busy, f_preloaded, f_finish_wait;
 logic [3:0]         f_strip;
 logic               f_pp, f_odd, f_m2d;
 logic [5:0]         f_band;
 logic [1:0]         f_btop, f_bbot;
 logic [2:0]         f_cur_t, f_xrd_t, f_last_t;

 pal_t3d_fft_core #(.PACE2_OUT(1'b1)) u_t3d (
  .clk(fast_clk), .reset(cancel_f),
  .start(core_start), .out_odd(f_odd), .mode_2d(f_m2d), .t_sq_q10(T_SQ_Q10), .ready(core_ready),
  .xbuf_free(core_xbuf_free), .preload_start(core_preload), .preload_odd(f_odd), .preload_mode_2d(f_m2d),
  .in_rd_en(core_in_rd_en), .in_rd_z(core_in_rd_z), .in_rd_y(core_in_rd_y), .in_rd_half(core_in_rd_half),
  .in_rd_data(core_in_rd_data),
  .out_valid(core_out_valid), .out_y(core_out_y), .out_px(core_out_px), .done(core_done)
 );

 // 240 MHz input buffer write & read wiring
 logic ib240_tog;
 wire  ib240_we = !reset_f && (ib80_tog != ib240_tog);

 wire       use_seam_now = (f_strip >= 4'd2) && (f_xrd_t == 3'd0) && !core_in_rd_half;
 wire [2:0] in_rd_b8     = (f_strip == 4'd1)
                         ? (f_xrd_t + {2'd0, core_in_rd_half})
                         : ((f_xrd_t == 3'd0) ? 3'd0 : (f_xrd_t - 3'd1 + {2'd0, core_in_rd_half}));
 wire [10:0] in_rd_addr  = {f_pp, core_in_rd_z, core_in_rd_y, in_rd_b8};
 wire [1:0]  prev_s_mod4 = f_strip[1:0] - 2'd1;
 wire [8:0]  seam_rd_addr = {prev_s_mod4, core_in_rd_z, core_in_rd_y};

 // 240 MHz OLA clear + RMW + emitter read state
 logic        clr_go_tog_240, clr_done_tog_240, clr_act_240;
 logic [1:0]  clr_bank_240;
 logic [9:0]  clr_addr_240;

 logic        fft_go_tog_240, fft_done_tog_240;
 logic        em_rd_tog_240, em_rd_ack_240, em_rd_d1;
 logic [1:0]  em_rd_bank_240;

 // 2-stage pipelined RMW + registered write stage (breaks M20K->add/sat->M20K into M20K->add/sat->FF + FF->M20K!)
 logic               rmw1_v, rmw2_v, wr_v;
 logic [1:0]         rmw1_b, rmw2_b, wr_b;
 logic [9:0]         rmw1_a0, rmw1_a1, rmw2_a1, wr_a;
 logic [119:0]       wr_d;
 logic signed [13:0] rmw1_lo [0:7], rmw1_hi [0:7], rmw2_hi [0:7];

 wire [6:0] f_tile_wx   = (f_strip == 4'd1) ? (7'd8 + {4'd0, f_cur_t}) : (({f_strip, 3'd0} - 7'd1) + {4'd0, f_cur_t});
 wire       out_skip_b0 = (f_band == 6'd0) && !core_out_y[3];
 wire       out_skip_b37 = (f_band == LAST_BAND) && core_out_y[3];
 wire       out_ola_en  = core_out_valid && !out_skip_b0 && !out_skip_b37;
 wire [1:0] out_tgt_b   = core_out_y[3] ? f_bbot : f_btop;

 // Combinational OLA read/write mux per bank (all 3 roles are strictly disjoint!)
 logic [2:0]   ola_we, ola_re;
 logic [9:0]   ola_wa [0:2], ola_ra [0:2];
 logic [119:0] ola_wd [0:2];

 function automatic logic [119:0] pick_ola(input logic [1:0] b, input logic [119:0] q0, q1, q2);
  case (b)
   2'd0: return q0;
   2'd1: return q1;
   default: return q2;
  endcase
 endfunction

 always_comb begin
  ola_we = 3'b000;
  ola_re = 3'b000;
  for (int b = 0; b < 3; b++) begin
   ola_wa[b] = 10'd0;
   ola_ra[b] = 10'd0;
   ola_wd[b] = 120'd0;
  end

  // Bank clear (only active during J_BAND_HDR, never overlaps RMW!) or registered OLA RMW write (FF -> M20K!)
  if (clr_act_240) begin
   ola_we[clr_bank_240] = 1'b1;
   ola_wa[clr_bank_240] = clr_addr_240;
   ola_wd[clr_bank_240] = 120'd0;
  end else if (wr_v) begin
   ola_we[wr_b] = 1'b1;
   ola_wa[wr_b] = wr_a;
   ola_wd[wr_b] = wr_d;
  end
  // RMW reads (out_ola_en on even cycle, rmw1_v on odd cycle -> never coincide, and always y_rd != y_wr!)
  if (out_ola_en) begin
   ola_re[out_tgt_b] = 1'b1;
   ola_ra[out_tgt_b] = {core_out_y[2:0], f_tile_wx};
  end else if (rmw1_v) begin
   ola_re[rmw1_b] = 1'b1;
   ola_ra[rmw1_b] = rmw1_a1;
  end
  // Emitter read on 3rd disjoint bank (em_rd_bank_80 != f_btop and != f_bbot!)
  if (!reset_f && (em_rd_tog_80 != em_rd_tog_240)) begin
   ola_re[em_rd_bank_80] = 1'b1;
   ola_ra[em_rd_bank_80] = em_rd_addr_80;
  end
 end

 always_ff @(posedge fast_clk) begin
  if (ib240_we) begin
   in_buf[ib80_addr] <= ib80_data;
   if (ib80_seam_we) seam_buf[ib80_seam_addr] <= ib80_data;
  end
  if (core_in_rd_en) begin
   in_buf_q      <= in_buf[in_rd_addr];
   seam_buf_q    <= seam_buf[seam_rd_addr];
   rd_use_seam_d <= use_seam_now;
  end

  if (ola_we[0]) ola_b0[ola_wa[0]] <= ola_wd[0];
  if (ola_we[1]) ola_b1[ola_wa[1]] <= ola_wd[1];
  if (ola_we[2]) ola_b2[ola_wa[2]] <= ola_wd[2];
  if (ola_re[0]) ola_q0 <= ola_b0[ola_ra[0]];
  if (ola_re[1]) ola_q1 <= ola_b1[ola_ra[1]];
  if (ola_re[2]) ola_q2 <= ola_b2[ola_ra[2]];
 end

 // 240 MHz Control FSM (strip tile loop, overlapped preload, OLA RMW & bank clear, emitter read)
 always_ff @(posedge fast_clk) begin
  if (reset_f) begin
   ib240_tog <= 1'b0;
   clr_go_tog_240 <= 1'b0; clr_done_tog_240 <= 1'b0; clr_act_240 <= 1'b0;
   clr_bank_240 <= 2'd0; clr_addr_240 <= 10'd0;
   fft_go_tog_240 <= 1'b0; fft_done_tog_240 <= 1'b0;
   f_strip_busy <= 1'b0; f_preloaded <= 1'b0; f_finish_wait <= 1'b0;
   f_strip <= 4'd1; f_pp <= 1'b0; f_odd <= 1'b0; f_m2d <= 1'b0;
   f_band <= 6'd0; f_btop <= 2'd1; f_bbot <= 2'd2;
   f_cur_t <= 3'd0; f_xrd_t <= 3'd0; f_last_t <= 3'd6;
   core_start <= 1'b0; core_preload <= 1'b0;
   rmw1_v <= 1'b0; rmw2_v <= 1'b0; wr_v <= 1'b0; wr_b <= 2'd0; wr_a <= 10'd0; wr_d <= 120'd0;
   em_rd_tog_240 <= 1'b0; em_rd_ack_240 <= 1'b0; em_rd_d1 <= 1'b0;
   em_rd_bank_240 <= 2'd0; em_ola_word_240 <= 120'd0;
  end else begin
   core_start   <= 1'b0;
   core_preload <= 1'b0;
   if (ib80_tog != ib240_tog) ib240_tog <= ib80_tog;

   // Emitter read (1 cycle after ola_re -> latch ola_q -> toggle ack!)
   em_rd_d1 <= 1'b0;
   if (em_rd_tog_80 != em_rd_tog_240) begin
    em_rd_tog_240  <= em_rd_tog_80;
    em_rd_bank_240 <= em_rd_bank_80;
    em_rd_d1       <= 1'b1;
   end
   if (em_rd_d1) begin
    em_ola_word_240 <= pick_ola(em_rd_bank_240, ola_q0, ola_q1, ola_q2);
    em_rd_ack_240   <= em_rd_tog_240;
   end

   // Bank clear
   if (clr_act_240) begin
    if (clr_addr_240 == 10'd1023) begin
     clr_act_240      <= 1'b0;
     clr_done_tog_240 <= clr_go_tog_240;
    end else begin
     clr_addr_240 <= clr_addr_240 + 10'd1;
    end
   end else if (clr_go_tog_80 != clr_go_tog_240) begin
    clr_go_tog_240 <= clr_go_tog_80;
    clr_bank_240   <= clr_bank_80;
    clr_addr_240   <= 10'd0;
    clr_act_240    <= 1'b1;
   end

   // RMW pipeline (cleared on cancel_f)
   if (cancel_f) begin
    rmw1_v <= 1'b0; rmw2_v <= 1'b0; wr_v <= 1'b0;
    f_strip_busy <= 1'b0; f_preloaded <= 1'b0; f_finish_wait <= 1'b0;
    if (fft_go_tog_80 != fft_go_tog_240) fft_go_tog_240 <= fft_go_tog_80;
    fft_done_tog_240 <= fft_go_tog_80;
   end else begin
    rmw1_v <= out_ola_en;
    if (out_ola_en) begin
     rmw1_b  <= out_tgt_b;
     rmw1_a0 <= {core_out_y[2:0], f_tile_wx};
     rmw1_a1 <= {core_out_y[2:0], f_tile_wx + 7'd1};
     for (int k = 0; k < 8; k++) begin
      rmw1_lo[k] <= core_out_px[k];
      rmw1_hi[k] <= core_out_px[k + 8];
     end
    end
    rmw2_v <= rmw1_v;
    if (rmw1_v) begin
     rmw2_b  <= rmw1_b;
     rmw2_a1 <= rmw1_a1;
     for (int k = 0; k < 8; k++) rmw2_hi[k] <= rmw1_hi[k];
    end
    // Registered OLA write stage (shares 1 pick_ola + 8 sat15_16 adders: M20K -> add/sat -> FF -> M20K!)
    wr_v <= rmw1_v || rmw2_v;
    if (rmw1_v || rmw2_v) begin
     logic [119:0] old_w, new_w;
     old_w = pick_ola(rmw1_v ? rmw1_b : rmw2_b, ola_q0, ola_q1, ola_q2);
     for (int k = 0; k < 8; k++) begin
      new_w[15*k +: 15] = sat15_16(16'($signed(old_w[15*k +: 15])) + 16'(rmw1_v ? rmw1_lo[k] : rmw2_hi[k]));
     end
     wr_b <= rmw1_v ? rmw1_b  : rmw2_b;
     wr_a <= rmw1_v ? rmw1_a0 : rmw2_a1;
     wr_d <= new_w;
    end

    // Strip FFT runner (7 tiles on strip 1, 8 tiles on strips 2..15, w/ overlapped X-FFT preload!)
    if (!f_strip_busy) begin
     if (fft_go_tog_80 != fft_go_tog_240) begin
      fft_go_tog_240 <= fft_go_tog_80;
      f_strip_busy   <= 1'b1;
      f_preloaded    <= 1'b0;
      f_finish_wait  <= 1'b0;
      f_strip        <= fft_go_strip_80;
      f_pp           <= fft_go_pp_80;
      f_odd          <= fft_go_odd_80;
      f_m2d          <= fft_go_m2d_80;
      f_band         <= fft_go_band_80;
      f_btop         <= fft_go_btop_80;
      f_bbot         <= fft_go_bbot_80;
      f_cur_t        <= 3'd0;
      f_xrd_t        <= 3'd0;
      f_last_t       <= (fft_go_strip_80 == 4'd1) ? 3'd6 : 3'd7;
     end
    end else if (f_finish_wait) begin
     // Wait until final tile's rmw1_v, rmw2_v & wr_v commit into ola_b before toggling fft_done_tog_240!
     if (!rmw1_v && !rmw2_v && !wr_v) begin
      f_finish_wait    <= 1'b0;
      f_strip_busy     <= 1'b0;
      fft_done_tog_240 <= fft_go_tog_240;
     end
    end else begin
     // Launch current tile once core is ready & previous tile's RMW has drained
     if (core_ready && !core_start && !rmw1_v && !rmw2_v && !wr_v && !core_done) begin
      core_start  <= 1'b1;
      f_preloaded <= 1'b0;
     end
     // Overlap next tile's X-FFT as soon as X_buf is free (3D mode)!
     if (core_xbuf_free && !f_preloaded && !core_preload && (f_cur_t < f_last_t)) begin
      f_xrd_t      <= f_cur_t + 3'd1;
      core_preload <= 1'b1;
      f_preloaded  <= 1'b1;
     end
     // Advance tile index once core finishes; on last tile, wait for final RMW drain!
     if (core_done) begin
      if (f_cur_t == f_last_t) begin
       f_finish_wait <= 1'b1;
      end else begin
       f_cur_t <= f_cur_t + 3'd1;
       if (!f_preloaded) f_xrd_t <= f_cur_t + 3'd1;
      end
     end
    end
   end
  end
 end

 // ===========================================================================
 // 4. Status Outputs & Downstream Desc Pulse
 // ===========================================================================
 assign job_ready      = (jstate == J_IDLE) && !reset && memory_ready && !fault && !axi_busy;
 assign idle           = (jstate == J_IDLE) && !axi_busy && !arvalid && !out_valid;
 assign out_desc_valid = out_valid && out_ready && (out_pixel == 10'd103);
 assign status_observe = {fault, emit_active, axi_busy, field_mode_2d, job_cancel, jstate};

 // ===========================================================================
 // 5. Main 80 MHz Sequential Control (Job/Band + AXI Master + Line Emitter)
 // ===========================================================================
 always_ff @(posedge clk) begin
  if (reset) begin
   jstate <= J_IDLE; job_done <= 1'b0; fault <= 1'b0;
   j_refs <= '0; j_3d_ok <= 2'b00; j_epoch <= 32'd0; lk_cnt <= 4'd0;
   out_fid_even <= 64'd0; out_fid_odd <= 64'd0;
   hdr_fid_r <= 64'd0; hdr_fseq_r <= 32'd0; hdr_meta_cap <= 1'b0;
   for (int z = 0; z < 8; z++) begin
    j_banks[z] <= '0;
    hdr_top_ok[z] <= 8'd0; hdr_bot_ok[z] <= 8'd0;
   end
   parity <= 1'b0; field_mode_2d <= 1'b1; band <= 6'd0;
   bank_emit <= 2'd0; bank_top <= 2'd1; bank_bot <= 2'd2;
   em_cur_good <= 1'b0; em_cur_pgood <= 1'b0; em_cur_vsw <= 1'b0; em_cur_setup <= 1'b0;
   em_cur_phase <= 16'sd0; em_cur_line <= 64'd0;
   hdr_need_top <= 1'b0; hdr_need_bot <= 1'b0; hdr_fetching_bot <= 1'b0;
   hdr_z <= 3'd0; hdr_req_pend <= 1'b0; hdr_done <= 1'b0;
   slot_full <= 2'b00; sr_strip <= 4'd1; sr_pp <= 1'b0; sr_z <= 3'd0;
   sr_is_bot <= 1'b0; sr_half <= 1'b0; sr_active <= 1'b0;
   fft_strip_80 <= 5'd1; fft_pp_80 <= 1'b0; fft_busy_80 <= 1'b0;
   fft_go_tog_80 <= 1'b0; fft_done_tog_80 <= 1'b0;
   fft_go_strip_80 <= 4'd1; fft_go_pp_80 <= 1'b0; fft_go_odd_80 <= 1'b0; fft_go_m2d_80 <= 1'b1;
   fft_go_band_80 <= 6'd0; fft_go_btop_80 <= 2'd1; fft_go_bbot_80 <= 2'd2;
   clr_busy_80 <= 1'b0; clr_go_tog_80 <= 1'b0; clr_done_tog_80 <= 1'b0; clr_bank_80 <= 2'd2;
   ib80_tog <= 1'b0; ib80_addr <= 11'd0; ib80_data <= 96'd0;
   ib80_seam_we <= 1'b0; ib80_seam_addr <= 9'd0;

   astate <= A_IDLE; axi_type <= AT_HDR; araddr <= 30'd0; arlen <= 8'd0; arvalid <= 1'b0;
   axi_beat <= 6'd0; axi_len <= 6'd0; axi_z <= 3'd0; axi_chunk <= 6'd0; axi_strip <= 4'd0;
   axi_pp <= 1'b0; axi_is_bot <= 1'b0; axi_half <= 1'b0; axi_orig_r <= 3'd0;

   estate <= E_IDLE; emit_active <= 1'b0; emit_chunk <= 6'd0; emit_bank_r <= 2'd0;
   emit_r <= 3'd0; emit_x <= 10'd0; orig_fetch_req <= 1'b0; orig_fetch_done <= 1'b0; orig_strip <= 4'd0;
   em_rd_tog_80 <= 1'b0; em_rd_ack_80 <= 1'b0; em_rd_bank_80 <= 2'd0; em_rd_addr_80 <= 10'd0;
   em_ola_word_r <= 120'd0; orig_word_r <= 200'd0;

   out_valid <= 1'b0; out_y <= 26'sd0; out_c <= 25'sd0; out_good <= 1'b0;
   out_pixel <= 10'd0; out_slot <= 9'd0; out_parity <= 1'b0; out_setup <= 1'b0;
   out_field <= 64'd0; out_line <= 64'd0;
   out_desc_good <= 1'b0; out_desc_vswitch <= 1'b0; out_desc_phase <= 16'sd0;
  end else begin
   job_done <= 1'b0;
   hdr_meta_cap <= hdr_start_fire;
   if (hdr_meta_cap) begin
    hdr_fid_r  <= meta_q64;
    hdr_fseq_r <= meta_q32;
   end
   if (!memory_ready && !idle) fault <= 1'b1;
   if (arvalid && arready) arvalid <= 1'b0;

   // Sync 240 MHz clear-done & fft-done toggles
   if (clr_done_tog_240 != clr_done_tog_80) begin
    clr_done_tog_80 <= clr_done_tog_240;
    clr_busy_80     <= 1'b0;
   end
   if (fft_done_tog_240 != fft_done_tog_80) begin
    fft_done_tog_80 <= fft_done_tog_240;
    if (fft_busy_80) begin
     fft_busy_80          <= 1'b0;
     slot_full[fft_pp_80] <= 1'b0;
     fft_pp_80            <= !fft_pp_80;
     fft_strip_80         <= fft_strip_80 + 5'd1;
    end
   end

   // -------------------------------------------------------------------------
   // 5A. AXI4 Read Master & Zero-Fill FSM (ALWAYS runs to clean drain even on job_cancel!)
   // -------------------------------------------------------------------------
   case (astate)
    A_IDLE: begin
     if (orig_want_burst) begin
      axi_type   <= AT_ORIG;
      axi_chunk  <= emit_chunk;
      axi_strip  <= orig_strip;
      axi_orig_r <= emit_r;
      axi_beat   <= 6'd0;
      axi_len    <= 6'd7;
      araddr     <= BASE + {4'd0, 4'(j_banks[z_out]), 1'b0, emit_chunk, orig_strip, emit_r, 3'd0, 5'd0};
      arlen      <= 8'd7;
      arvalid    <= 1'b1;
      astate     <= A_AR;
     end else if (hdr_want_burst) begin
      logic [5:0] hc;
      hc = hdr_fetching_bot ? bot_chunk : top_chunk;
      axi_type  <= AT_HDR;
      axi_z     <= hdr_z;
      axi_chunk <= hc;
      axi_is_bot <= hdr_fetching_bot;
      axi_beat  <= 6'd0;
      axi_len   <= 6'd7;
      araddr    <= BASE + {4'd0, 4'(j_banks[hdr_z]), 1'b1, 7'd0, hc, 3'd0, 5'd0};
      arlen     <= 8'd7;
      arvalid   <= 1'b1;
      astate    <= A_AR;
     end else if (sr_want_burst) begin
      axi_type   <= AT_STRIP;
      axi_pp     <= sr_pp;
      axi_z      <= sr_z;
      axi_chunk  <= sr_is_bot ? bot_chunk : top_chunk;
      axi_strip  <= sr_strip;
      axi_is_bot <= sr_is_bot;
      axi_half   <= sr_half;
      axi_beat   <= 6'd0;
      axi_len    <= 6'd31;
      if (sr_cur_ok4 == 4'b0000) begin
       // All 4 rows absent/out-of-range (e.g. bot_chunk=39 or dropped rows) -> zero-fill locally, 0 DDR!
       astate <= A_ZERO;
      end else begin
       araddr  <= BASE + {4'd0, 4'(j_banks[sr_z]), 1'b0, (sr_is_bot ? bot_chunk : top_chunk), sr_strip, sr_half, 2'd0, 3'd0, 5'd0};
       arlen   <= 8'd31;
       arvalid <= 1'b1;
       astate  <= A_AR;
      end
     end
    end

    A_AR: begin
     if (arvalid && arready) begin
      astate <= job_cancel ? A_DRAIN : A_R;
     end
    end

    A_R: begin
     if (rvalid && rready) begin
      if (rid != 7'd0 || rresp != 2'b00 || (rlast != (axi_beat == axi_len))) begin
       fault <= 1'b1;
      end
      if (!job_cancel && !fault) begin
       case (axi_type)
        AT_HDR: begin
         if (axi_is_bot) hdr_bot_ok[axi_z][axi_beat[2:0]] <= hdr_beat_ok;
         else            hdr_top_ok[axi_z][axi_beat[2:0]] <= hdr_beat_ok;
        end
        AT_STRIP: begin
         logic [3:0] y4;
         y4 = {axi_is_bot, axi_half, axi_beat[4:3]};
         ib80_addr      <= {axi_pp, axi_z, y4, axi_beat[2:0]};
         ib80_data      <= rdata_q4c_96;
         ib80_seam_we   <= (axi_beat[2:0] == 3'd7);
         ib80_seam_addr <= {axi_strip[1:0], axi_z, y4};
         ib80_tog       <= ~ib80_tog;
        end
        default: ; // AT_ORIG writes orig_line_buf directly via orig_we!
       endcase
      end

      if (rlast) begin
       astate <= A_IDLE;
       if (!job_cancel && !fault) begin
        case (axi_type)
         AT_HDR: begin
          if (field_mode_2d || hdr_z == 3'd7) begin
           if (!hdr_fetching_bot && hdr_need_bot) begin
            hdr_fetching_bot <= 1'b1;
            hdr_z            <= field_mode_2d ? z_out : 3'd0;
           end else begin
            hdr_req_pend <= 1'b0;
            hdr_done     <= 1'b1;
           end
          end else begin
           hdr_z <= hdr_z + 3'd1;
          end
         end
         AT_ORIG: begin
          if (orig_strip == 4'd15) begin
           orig_fetch_done <= 1'b1;
          end else begin
           orig_strip <= orig_strip + 4'd1;
          end
         end
         AT_STRIP: begin
          // Advance (half -> is_bot -> z -> strip)
          if (!sr_half) begin
           sr_half <= 1'b1;
          end else begin
           sr_half <= 1'b0;
           if (!sr_is_bot) begin
            sr_is_bot <= 1'b1;
           end else begin
            sr_is_bot <= 1'b0;
            if (field_mode_2d || sr_z == 3'd7) begin
             // Completed entire strip into sr_pp!
             slot_full[sr_pp] <= 1'b1;
             sr_pp            <= !sr_pp;
             sr_z             <= field_mode_2d ? z_out : 3'd0;
             if (sr_strip == 4'd15) sr_active <= 1'b0;
             else                   sr_strip  <= sr_strip + 4'd1;
            end else begin
             sr_z <= sr_z + 3'd1;
            end
           end
          end
         end
         default: ;
        endcase
       end
      end else if (axi_beat == axi_len) begin
       astate <= A_DRAIN;
      end else begin
       axi_beat <= axi_beat + 6'd1;
      end
     end
    end

    A_DRAIN: begin
     if (rvalid && rready && rlast) astate <= A_IDLE;
    end

    A_ZERO: begin
     if (job_cancel || fault) begin
      astate <= A_IDLE;
     end else begin
      logic [3:0] y4;
      y4 = {axi_is_bot, axi_half, axi_beat[4:3]};
      ib80_addr      <= {axi_pp, axi_z, y4, axi_beat[2:0]};
      ib80_data      <= 96'd0;
      ib80_seam_we   <= (axi_beat[2:0] == 3'd7);
      ib80_seam_addr <= {axi_strip[1:0], axi_z, y4};
      ib80_tog       <= ~ib80_tog;
      if (axi_beat == 6'd31) begin
       astate <= A_IDLE;
       if (!sr_half) begin
        sr_half <= 1'b1;
       end else begin
        sr_half <= 1'b0;
        if (!sr_is_bot) begin
         sr_is_bot <= 1'b1;
        end else begin
         sr_is_bot <= 1'b0;
         if (field_mode_2d || sr_z == 3'd7) begin
          slot_full[sr_pp] <= 1'b1;
          sr_pp            <= !sr_pp;
          sr_z             <= field_mode_2d ? z_out : 3'd0;
          if (sr_strip == 4'd15) sr_active <= 1'b0;
          else                   sr_strip  <= sr_strip + 4'd1;
         end else begin
          sr_z <= sr_z + 3'd1;
         end
        end
       end
      end else begin
       axi_beat <= axi_beat + 6'd1;
      end
     end
    end

    default: astate <= A_IDLE;
   endcase

   // -------------------------------------------------------------------------
   // 5B. 80 MHz Line Emitter (concurrently streams emit_chunk slots 20..309)
   // -------------------------------------------------------------------------
   if (out_valid && out_ready) out_valid <= 1'b0;
   if (job_cancel) begin
    emit_active    <= 1'b0;
    estate         <= E_IDLE;
    orig_fetch_req <= 1'b0;
    out_valid      <= 1'b0;
   end else if (emit_active) begin
    case (estate)
     E_NEXT_ROW: begin
      logic [8:0] cur_slot;
      cur_slot = {emit_chunk, emit_r};
      if (cur_slot < 9'(FIRST_SLOT)) begin
       if (emit_r == 3'd7) begin emit_active <= 1'b0; estate <= E_IDLE; end
       else emit_r <= emit_r + 3'd1;
      end else if (cur_slot > 9'(LAST_SLOT)) begin
       emit_active <= 1'b0; estate <= E_IDLE;
      end else if (!hdr_start_fire) begin
       // meta_ra = {emit_bank_r+1, emit_r} was driven this cycle -> meta_q64/q32 ready at E_WAIT_META!
       emit_x <= 10'd0;
       estate <= E_WAIT_META;
      end
     end

     E_WAIT_META: begin
      em_cur_line  <= meta_q64;
      em_cur_good  <= meta_q32[19];
      em_cur_pgood <= meta_q32[18];
      em_cur_vsw   <= meta_q32[17];
      em_cur_setup <= meta_q32[16];
      em_cur_phase <= $signed(meta_q32[15:0]);
      if (meta_q32[19]) begin
       orig_fetch_req  <= 1'b1;
       orig_fetch_done <= 1'b0;
       orig_strip      <= 4'd0;
       estate          <= E_FETCH;
      end else begin
       estate <= E_STREAM;
      end
     end

     E_FETCH: begin
      if (orig_fetch_done) begin
       orig_fetch_req <= 1'b0;
       estate         <= E_LOAD_W;
      end
     end

     E_LOAD_W: begin
      // orig_ra = emit_x[9:3] was driven; orig_q ready next cycle! Also request OLA word from 240 MHz!
      em_rd_bank_80 <= emit_bank_r;
      em_rd_addr_80 <= {emit_r, emit_x[9:3]};
      em_rd_tog_80  <= ~em_rd_tog_80;
      estate        <= E_WAIT_OLA;
     end

     E_WAIT_OLA: begin
      orig_word_r <= orig_q;
      if (em_rd_ack_240 == em_rd_tog_80) begin
       em_rd_ack_80  <= em_rd_ack_240;
       em_ola_word_r <= em_ola_word_240;
       estate        <= E_STREAM;
      end
     end

     E_STREAM: begin
      if (!out_valid || out_ready) begin
       logic [8:0]         cur_slot;
       logic [24:0]        opx;
       logic               px_g, in_tpal;
       logic signed [23:0] samp_q12;
       logic signed [14:0] c_q4;
       logic signed [24:0] c_q12;
       logic signed [25:0] y_q12;
       cur_slot = {emit_chunk, emit_r};
       opx      = orig_word_r[25*emit_x[2:0] +: 25];
       px_g     = em_cur_good && opx[24];
       samp_q12 = $signed(opx[23:0]);
       c_q4     = $signed(em_ola_word_r[15*emit_x[2:0] +: 15]);
       in_tpal  = px_g && (cur_slot >= PAL_ACTIVE_FIRST) && (emit_x >= 10'd72) && (emit_x <= 10'd1015);
       c_q12    = in_tpal ? (25'(c_q4) <<< 8) : 25'sd0;
       y_q12    = px_g    ? (26'(samp_q12) - 26'(c_q12)) : 26'sd0;

       out_valid        <= 1'b1;
       out_y            <= y_q12;
       out_c            <= c_q12;
       out_good         <= px_g;
       out_pixel        <= emit_x;
       out_slot         <= cur_slot;
       out_parity       <= parity;
       out_setup        <= em_cur_setup;
       out_field        <= cur_out_fid;
       out_line         <= em_cur_good ? em_cur_line : (cur_out_fid ^ {55'h40000000000000, cur_slot});
       out_desc_good    <= em_cur_good && em_cur_pgood;
       out_desc_vswitch <= em_cur_vsw;
       out_desc_phase   <= em_cur_phase;

       if (emit_x == 10'(WIDTH - 1)) begin
        if (emit_r == 3'd7 || cur_slot == 9'(LAST_SLOT)) begin
         emit_active <= 1'b0;
         estate      <= E_IDLE;
        end else begin
         emit_r <= emit_r + 3'd1;
         estate <= E_NEXT_ROW;
        end
       end else begin
        emit_x <= emit_x + 10'd1;
        if (em_cur_good && (emit_x[2:0] == 3'd7)) begin
         // Load next 8-pixel word (emit_x+1 is at [9:3] next cycle -> E_LOAD_W reads it cleanly!)
         estate <= E_LOAD_W;
        end
       end
      end
     end

     default: estate <= E_IDLE;
    endcase
   end

   // -------------------------------------------------------------------------
   // 5C. Job / Field / Band Coordinator FSM
   // -------------------------------------------------------------------------
   if (job_cancel && jstate != J_IDLE) begin
    jstate       <= J_CANCEL;
    hdr_req_pend <= 1'b0;
    sr_active    <= 1'b0;
    fft_busy_80  <= 1'b0;
    if (!axi_busy && !arvalid && !clr_busy_80 &&
        (fft_done_tog_240 == fft_go_tog_80) && (fft_done_tog_80 == fft_go_tog_80) &&
        (em_rd_ack_240 == em_rd_tog_80)) begin
     jstate   <= J_IDLE;
     job_done <= 1'b1;
    end
   end else begin
    case (jstate)
     J_IDLE: begin
      if (job_valid && job_ready) begin
       j_refs  <= job_reference_valid;
       j_3d_ok <= job_3d_ok;
       j_epoch <= job_epoch;
       for (int z = 0; z < 8; z++) j_banks[z] <= job_bank[z];
       lk_cnt <= 4'd0;
       if (job_reference_valid[3] || job_reference_valid[4]) begin
        parity <= !job_reference_valid[3];
        jstate <= J_LOOKUP;
       end else begin
        job_done <= 1'b1;
       end
      end
     end

     J_LOOKUP: begin
      // meta_ram64/32 writes f_id[lk_cnt-1], f_seq[lk_cnt-1] via lk_row_wr!
      if (lk_cnt == 4'd4) out_fid_even <= lookup_field;
      if (lk_cnt == 4'd5) out_fid_odd  <= lookup_field;
      if (lk_cnt == 4'd8) begin
       jstate <= J_FIELD_INIT;
      end else begin
       lk_cnt <= lk_cnt + 4'd1;
      end
     end

     J_FIELD_INIT: begin
      field_mode_2d <= (j_refs != 8'hFF) || !j_3d_ok[parity];
      band          <= 6'd0;
      bank_emit     <= 2'd0;
      bank_top      <= 2'd1;
      bank_bot      <= 2'd2;
      emit_active   <= 1'b0;
      for (int z = 0; z < 8; z++) begin
       hdr_top_ok[z] <= 8'd0;
       hdr_bot_ok[z] <= 8'd0;
      end
      // Launch Band 0 headers (both top_chunk=1 and bot_chunk=2) + clear bank_bot=2
      hdr_need_top     <= 1'b1;
      hdr_need_bot     <= 1'b1;
      hdr_fetching_bot <= 1'b0;
      hdr_z            <= ((j_refs != 8'hFF) || !j_3d_ok[parity]) ? z_out : 3'd0;
      hdr_req_pend     <= 1'b1;
      hdr_done         <= 1'b0;
      clr_bank_80      <= 2'd2;
      clr_go_tog_80    <= ~clr_go_tog_80;
      clr_busy_80      <= 1'b1;
      jstate           <= J_BAND_HDR;
     end

     J_BAND_HDR: begin
      if (hdr_done && !clr_busy_80) begin
       // Start ping-pong strip reader & FFT runner for strips 1..15!
       slot_full    <= 2'b00;
       sr_strip     <= 4'd1;
       sr_pp        <= 1'b0;
       sr_z         <= field_mode_2d ? z_out : 3'd0;
       sr_is_bot    <= 1'b0;
       sr_half      <= 1'b0;
       sr_active    <= 1'b1;
       fft_strip_80 <= 5'd1;
       fft_pp_80    <= 1'b0;
       fft_busy_80  <= 1'b0;
       jstate       <= J_BAND_RUN;
      end
     end

     J_BAND_RUN: begin
      // Launch 240 MHz FFT on next filled ping-pong slot!
      if (!fft_busy_80 && (fft_strip_80 <= 5'd15) && slot_full[fft_pp_80]) begin
       fft_busy_80     <= 1'b1;
       fft_go_strip_80 <= fft_strip_80[3:0];
       fft_go_pp_80    <= fft_pp_80;
       fft_go_odd_80   <= parity;
       fft_go_m2d_80   <= field_mode_2d;
       fft_go_band_80  <= band;
       fft_go_btop_80  <= bank_top;
       fft_go_bbot_80  <= bank_bot;
       fft_go_tog_80   <= ~fft_go_tog_80;
      end

      // Band complete once all 15 strips finished FFT AND any previous band's emitter finished!
      if ((fft_strip_80 == 5'd16) && !fft_busy_80 && !sr_active && !emit_active) begin
       // Rotate OLA banks
       if (band >= 6'd1) begin
        // top_chunk (= band+1) is now 100% complete -> emit it! (metadata stays in meta_ram[bank_top+1] -> zero copy!)
        bank_emit   <= bank_top;
        bank_top    <= bank_bot;
        bank_bot    <= bank_emit;
        emit_active <= 1'b1;
        emit_chunk  <= top_chunk;
        emit_bank_r <= bank_top;
        emit_r      <= 3'd0;
        estate      <= E_NEXT_ROW;
       end else begin
        // Band 0: chunk 1 discarded, chunk 2 moves to bank_top
        bank_top <= bank_bot;
        bank_bot <= bank_top;
       end

       if (band == LAST_BAND) begin
        jstate <= J_FIELD_DRAIN;
       end else begin
        logic [5:0] nxt_band;
        logic [1:0] nxt_bot_bank;
        nxt_band     = band + 6'd1;
        nxt_bot_bank = (band >= 6'd1) ? bank_emit : bank_top;
        band         <= nxt_band;
        // Shift bot headers -> top headers (0 redundant DDR header reads; row metadata rotates automatically by bank ID!)
        for (int z = 0; z < 8; z++) begin
         hdr_top_ok[z] <= hdr_bot_ok[z];
         hdr_bot_ok[z] <= 8'd0;
        end
        // Fetch next bot_chunk headers (unless nxt_band == LAST_BAND where bot_chunk = 39 >= 312!)
        hdr_need_top     <= 1'b0;
        hdr_need_bot     <= (nxt_band < LAST_BAND);
        hdr_fetching_bot <= 1'b1;
        hdr_z            <= field_mode_2d ? z_out : 3'd0;
        hdr_req_pend     <= (nxt_band < LAST_BAND);
        hdr_done         <= (nxt_band == LAST_BAND);
        // Clear next band's bank_bot (except Band 37 where bottom half is discarded)
        if (nxt_band < LAST_BAND) begin
         clr_bank_80   <= nxt_bot_bank;
         clr_go_tog_80 <= ~clr_go_tog_80;
         clr_busy_80   <= 1'b1;
        end
        jstate <= J_BAND_HDR;
       end
      end
     end

     J_FIELD_DRAIN: begin
      if (!emit_active && !out_valid) begin
       if (!parity && j_refs[4]) begin
        parity <= 1'b1;
        jstate <= J_FIELD_INIT;
       end else begin
        job_done <= 1'b1;
        jstate   <= J_IDLE;
       end
      end
     end

     J_CANCEL: begin
      if (!axi_busy && !arvalid && !clr_busy_80 &&
          (fft_done_tog_240 == fft_go_tog_80) && (fft_done_tog_80 == fft_go_tog_80) &&
          (em_rd_ack_240 == em_rd_tog_80)) begin
       jstate   <= J_IDLE;
       job_done <= 1'b1;
      end
     end

     default: jstate <= J_IDLE;
    endcase
   end
  end
 end
endmodule
