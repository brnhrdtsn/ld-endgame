// Direct 27.000000 MHz standard-definition output raster for the direct480 FPGA core.
// Supports VBLANK-atomic runtime switching between:
//   - 720x480p59.94 (CEA-861D VIC 2/3, 858x525, 1x PR): 2:3 IVTC + 3-field BWDIF v7, 1:1 vertical
//   - 1440x480i59.94 (CEA-861D VIC 6/7, 1716x525, 2x PR): 1:1 native interlaced field passthrough
// and runtime switching between:
//   - Rec.601 13.5 MHz horizontal resampling (exact 35:33 33-phase Q12 Lanczos-2 + anti-ringing)
//   - 1:1 Raw 4fsc (centered 720 samples x=40..759, zero horizontal resampling)
// Active video starts at (h=0, v=0) [and (h=0, v=263) on 480i Bottom fields] so audio_video_events.sv
// locks A/V lip-sync across every 59.94 Hz frame/field with zero modifications.
module direct480_raster #(
 parameter bit BOB=0,
 parameter integer WIDTH=800,ROWS=240,STALE_FRAMES=18,
 parameter bit LIMITED_RANGE=1'b1,
 parameter integer PX_BITS=10,
 parameter bit YCBCR10=1'b1
)(
 input logic pixel_clk,reset,film_request,
 output wire film_mode,
 input logic [79:0] command,input logic command_valid,output wire command_take,
 output logic [17:0] event_data,output logic event_valid,input logic event_ready,
 output logic cache_read,output logic [1:0] cache_slot,output logic [9:0] cache_x,
 input logic cache_valid,input logic [2*(2+3*PX_BITS)-1:0] cache_data,
 output logic [23:0] out_rgb,output logic out_de,out_hsync_n,out_vsync_n,out_good,out_colour_good,
 output logic out_frame_start,out_parity,output logic [63:0] out_field,
 output logic [10:0] out_x,out_y,
 output logic [2:0] video_pixel_flags,
 output logic [31:0] row_underflows,frames_repeated,
 output logic signal_lost,event_overflow,
 input  logic [8:0] zoom_ctrl = 9'd0,
 output logic [8:0] zoom_applied,
 output logic scan_480i_out
);
 localparam integer VT = 525;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam logic [9:0] ADOPT_TOP_V = 10'd521; // 4 blank lines before v=0 (Top field / 480p frame)
 localparam logic [9:0] ADOPT_BOT_V = 10'd259; // 4 blank lines before v=263 (480i Bottom field)
 // synthesis translate_off
 initial if(WIDTH!=800||ROWS!=240)$fatal(1,"direct480_raster requires 800x240 storage");
 // synthesis translate_on

 logic scan_480i_f, raw_4fsc_f, raster_parity;
 assign film_mode = !scan_480i_f;
 assign command_take = !reset;
 assign scan_480i_out = scan_480i_f;

 logic [11:0] h;
 logic [9:0]  v;
 logic pending,have_field,active,visible,parity,weave;
 logic [7:0] pending_epoch,epoch,grant_epoch[0:3];
 logic [31:0] age;
 logic [63:0] pending_field,field_id;
 logic pending_parity,pending_weave;
 logic [7:0] grant_row[0:3];
 logic [3:0] grant_present,grant_good;

 // In-band mode state from zoom_ctrl carried on grant command[19:11]:
 //   zoom_mode[1:0]:   0 = 4:3 (VIC 2/6), 2 = 16:9 Anamorphic Squeeze (VIC 3/7)
 //   zoom_vstart[0]:   scan_480i (0 = 720x480p, 1 = 1440x480i)
 //   zoom_vstart[1]:   raw_4fsc  (0 = Rec.601 13.5 MHz 35:33, 1 = 1:1 Raw 4fsc center 720)
 // Synchronize the 3 independent idle-mode bits across clk -> pixel_clk so idle-screen
 // 480p <-> 480i and 4:3 <-> 16:9 toggles apply cleanly with 0 CDC violations.
 wire idle_wide_async = (zoom_ctrl[8:7] == 2'd2);
 wire idle_raw_async  = zoom_ctrl[1];
 wire idle_480i_async = zoom_ctrl[0];
 wire idle_wide_pix, idle_raw_pix, idle_480i_pix;
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_wide_cdc(
  .clk(pixel_clk), .async_in(idle_wide_async), .sync_out(idle_wide_pix)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_raw_cdc(
  .clk(pixel_clk), .async_in(idle_raw_async), .sync_out(idle_raw_pix)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_480i_cdc(
  .clk(pixel_clk), .async_in(idle_480i_async), .sync_out(idle_480i_pix)
 );
 logic [1:0] pending_zoom_mode, zoom_mode_f;
 logic [6:0] pending_zoom_vstart, zoom_vstart_f;
 wire        pend_scan_480i = pending_zoom_vstart[0];
 wire        pend_raw_4fsc  = pending_zoom_vstart[1];

 wire [11:0] ht_cur = scan_480i_f ? 12'd1716 : 12'd858;
 wire at_adopt_top  = (h == 12'd0) && (v == ADOPT_TOP_V);
 wire at_adopt_bot  = scan_480i_f && (h == 12'd0) && (v == ADOPT_BOT_V);
 wire at_adopt      = at_adopt_top || at_adopt_bot;
 wire adopt         = at_adopt && pending && !event_overflow;

 // Frame / field request points immediately at end of active video:
 //   480p: (h=0, v=480) requests next progressive frame
 //   480i: (h=0, v=240) requests upcoming Bottom field (next_parity=1);
 //         (h=0, v=503) requests upcoming Top field    (next_parity=0).
 wire req_top_480i = scan_480i_f && (h == 12'd0) && (v == 10'd503);
 wire req_bot_480i = scan_480i_f && (h == 12'd0) && (v == 10'd240);
 wire req_480p     = !scan_480i_f && (h == 12'd0) && (v == 10'd480);
 wire req_now      = req_480p || req_top_480i || req_bot_480i;
 wire req_is_480i  = scan_480i_f;
 wire req_next_par = req_bot_480i ? 1'b1 : 1'b0;

 // Active display geometry at Stage 0
 wire in_top_480i = (v < 10'd240);
 wire in_bot_480i = (v >= 10'd263) && (v < 10'd503);
 wire in_active_v = scan_480i_f ? (in_top_480i || in_bot_480i) : (v < 10'd480);
 wire in_pre_act  = (v >= ADOPT_TOP_V) || (scan_480i_f && (v >= ADOPT_BOT_V) && (v < 10'd263));
 wire [8:0] cur_disp_row = scan_480i_f ? (in_bot_480i ? 9'(v - 10'd263) : v[8:0]) : v[8:0];
 wire picture_0   = in_active_v && (scan_480i_f ? (h < 12'd1440) : (h < 12'd720));
 wire [9:0] read_x = picture_0 ? (scan_480i_f ? h[10:1] : h[9:0]) : 10'd0;

 // Row producer state machine (480 rows/frame in 480p; 240 rows/field in 480i)
 logic [8:0] make_idx;
 wire  [8:0] make_idx_end = scan_480i_f ? 9'd240 : 9'd480;
 wire  [7:0] make_pair    = scan_480i_f ? make_idx[7:0] : make_idx[8:1];
 wire  [1:0] make_slot    = make_pair[1:0];
 wire        make_retire  = scan_480i_f ? 1'b1 : make_idx[0];
 wire        native_line  = scan_480i_f ? (raster_parity == parity) : (make_idx[0] == parity);

 wire space = in_pre_act  ? (make_idx < 9'd4) :
              in_active_v ? (!visible || (make_idx <= (cur_disp_row + 9'd3))) :
                            1'b1;
 wire row_match = grant_present[make_slot] && (grant_epoch[make_slot] == epoch) && (grant_row[make_slot] == make_pair);

 logic [9:0] load_x, loaded_x, request_x;
 logic load_active, load_done, hfilt_done, source_good;
 logic [9:0] hx;
 logic retire_pend;
 logic [7:0] retire_row_r;
 localparam logic [1:0] IDLE = 2'd0, FILTER = 2'd1, FINISH = 2'd2;
 logic [1:0] state;

 assign cache_read = !reset && load_active;
 assign cache_slot = make_slot;
 assign cache_x    = load_x;
 always_ff @(posedge pixel_clk) if (cache_read) request_x <= load_x;

 wire [3*PX_BITS-1:0] pre_rgb;
 wire pre_de, pre_good, pre_colour;
 wire [9:0] pre_x;
 reconstructed_pixel #(.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.PIPE_STAGES(1)) reconstruction(
  .clk(pixel_clk),.reset,
  .native_line(native_line),.de(cache_valid),.valid(cache_valid && source_good),
  .x(request_x),.data(cache_data),.rgb(pre_rgb),.out_de(pre_de),.good(pre_good),
  .colour_good(pre_colour),.out_x(pre_x)
 );

 logic [9:0] base;
 logic [5:0] phase;
 logic [PIX_W-1:0] sample_q[0:3];
 logic [1:0] low_q;
 logic hvalid_q;
 wire can_filter = (state == FILTER) && (load_done || (loaded_x > (base + 10'd4)));
 wire issue      = can_filter && !reset;

 // Four interleaved source banks supply four adjacent 4fsc samples per clock (4 M20Ks).
 for (genvar b = 0; b < 4; b++) begin : source_banks
  (* ramstyle="M20K" *) logic [PIX_W-1:0] data[0:255];
  wire [9:0] first = base - 10'd1;
  always_ff @(posedge pixel_clk) begin
   if (pre_de && pre_x[1:0] == 2'(b)) data[pre_x[9:2]] <= {pre_good, pre_colour, pre_rgb};
   if (issue) sample_q[b] <= data[first[9:2] + 8'(b < first[1:0])];
  end
 end

 // 64x39 horizontal coefficient ROM (1 M20K):
 //   0..32: 33-phase 35:33 Q12 Lanczos-2 (Rec.601 13.5 MHz)
 //   33:    1:1 Raw 4fsc identity [0, 4096, 0, 0]
 (* ramstyle="M20K" *) logic [38:0] hc[0:63];
 initial begin : init_hc
  logic [51:0] tmp_hc[0:63];
  $readmemh("scale_h_480.hex", tmp_hc);
  for (int idx = 0; idx < 64; idx++)
   hc[idx] = {tmp_hc[idx][51:39], tmp_hc[idx][38:26], tmp_hc[idx][12:0]};
 end

 logic [38:0] hc_q;
 logic hc_active_q;
 wire signed [12:0] hc_c0 = $signed(hc_q[12:0]);
 wire signed [12:0] hc_c2 = $signed(hc_q[25:13]);
 wire signed [12:0] hc_c3 = $signed(hc_q[38:26]);
 wire signed [12:0] hc_c1 = hc_active_q ? (13'sd4096 - hc_c0 - hc_c2 - hc_c3) : 13'sd0;
 wire [51:0] hcoeff = {hc_c3, hc_c2, hc_c1, hc_c0};
 logic [4*PIX_W-1:0] hsamples;

 always_ff @(posedge pixel_clk) begin
  hvalid_q <= !reset && issue;
  if (issue) begin
   low_q       <= 2'(base - 1'b1);
   hc_q        <= hc[phase];
   hc_active_q <= (phase <= 6'd33);
  end
 end
 for (genvar t = 0; t < 4; t++) assign hsamples[t*PIX_W +: PIX_W] = sample_q[2'(low_q + t)];

 wire hdone_fir;
 wire [31:0] hpixel_fir;
 scale_rgb4_pairs #(.IN_BITS(PX_BITS),.OUT_BITS(10),.DITHER(1'b0)) horizontal(
  .clk(pixel_clk),.reset,.valid(hvalid_q && !raw_4fsc_f),.samples(hsamples),.coefficients(hcoeff),
  .dither_xy(4'd0),.out_valid(hdone_fir),.result(hpixel_fir)
 );

 // Bit-exact 3-stage 1:1 Raw 4fsc bypass (avoids 13-bit signed +4096 overflow & 4-tap min/max clamp!)
 wire [PIX_W-1:0] raw_tap = hsamples[PIX_W +: PIX_W];
 wire [31:0] raw_tap_10 = (PX_BITS == 10)
  ? raw_tap[31:0]
  : {raw_tap[25:24], raw_tap[23:16], 2'b00, raw_tap[15:8], 2'b00, raw_tap[7:0], 2'b00};
 logic [2:0]  raw_vp;
 logic [31:0] raw_px[0:2];
 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   raw_vp <= 3'd0;
   for (int i = 0; i < 3; i++) raw_px[i] <= 32'd0;
  end else begin
   raw_vp    <= {raw_vp[1:0], hvalid_q && raw_4fsc_f};
   raw_px[0] <= raw_tap_10;
   raw_px[1] <= raw_px[0];
   raw_px[2] <= raw_px[1];
  end
 end
 wire        hdone  = raw_4fsc_f ? raw_vp[2]  : hdone_fir;
 wire [31:0] hpixel = raw_4fsc_f ? raw_px[2]  : hpixel_fir;

 logic [9:0] hx_pipe[0:3];
 always_ff @(posedge pixel_clk) begin
  hx_pipe[0] <= hx;
  for (int i = 1; i < 4; i++) hx_pipe[i] <= hx_pipe[i-1];
 end

 // Non-overlapping 4-row x 720x32 filtered ring buffer:
 //   data_lo: 4 x 512 x 32 = 2048x32 (4 M20Ks) for x = 0..511
 //   data_hi: 4 x 256 x 32 = 1024x32 (2 M20Ks) for x = 512..719
 // Total = 6 M20Ks (-9 M20Ks vs 720p's 15-M20K vertical tap buffer), 0 vertical DSPs (-6 DSPs).
 (* ramstyle="M20K, no_rw_check" *) logic [31:0] row_data_lo[0:2047];
 (* ramstyle="M20K, no_rw_check" *) logic [31:0] row_data_hi[0:1023];
 logic [31:0] rq_lo, rq_hi;
 logic        rq_sel;
 logic [8:0]  row_tag[0:3];
 logic [3:0]  row_valid;

 wire [1:0] wr_bank = make_idx[1:0];
 wire [1:0] rd_bank = cur_disp_row[1:0];
 wire       row_available = row_valid[rd_bank] && (row_tag[rd_bank] == cur_disp_row);

 always_ff @(posedge pixel_clk) begin
  if (hdone) begin
   if (!hx_pipe[3][9]) row_data_lo[{wr_bank, hx_pipe[3][8:0]}] <= hpixel;
   else                row_data_hi[{wr_bank, hx_pipe[3][7:0]}] <= hpixel;
  end
  rq_lo  <= row_data_lo[{rd_bank, read_x[8:0]}];
  rq_hi  <= row_data_hi[{rd_bank, read_x[7:0]}];
  rq_sel <= read_x[9];
 end

 wire [31:0] row_pixel_s1 = rq_sel ? rq_hi : rq_lo;
 logic       vvalid_s1;
 logic [3:0] vdither_s1;
 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   vvalid_s1  <= 1'b0;
   vdither_s1 <= 4'd0;
  end else begin
   vvalid_s1  <= picture_0 && active && visible && row_available && !event_overflow;
   vdither_s1 <= scan_480i_f ? {cur_disp_row[0], raster_parity, read_x[1:0]}
                             : {cur_disp_row[1:0], read_x[1:0]};
  end
 end

 wire vdone;
 wire [25:0] vpixel;
 generate
  if (YCBCR10) begin : gen_ycbcr10_out
   wire y2r_good, y2r_cgood;
   wire [23:0] y2r_rgb;
   ycbcr10_to_rgb8_dither #(.LIMITED_RANGE(LIMITED_RANGE),.DITHER(1'b1)) y2r_dither(
    .clk(pixel_clk),.reset,.in_valid(vvalid_s1),
    .in_good(row_pixel_s1[31]),.in_cgood(row_pixel_s1[30]),
    .in_y10(row_pixel_s1[29:20]),.in_cr10(row_pixel_s1[19:10]),.in_cb10(row_pixel_s1[9:0]),
    .dither_xy(vdither_s1),.out_valid(vdone),.out_good(y2r_good),.out_cgood(y2r_cgood),.out_rgb(y2r_rgb)
   );
   assign vpixel = {y2r_good, y2r_cgood, y2r_rgb};
  end else begin : gen_rgb8_out
   // 2-stage Q2 RGB10 -> RGB8 limited/full-range conversion matching ycbcr10_to_rgb8_dither latency (2 clks).
   logic s2_v, s2_g, s2_cg;
   logic [29:0] s2_rgb10;
   logic s3_v, s3_g, s3_cg;
   logic [23:0] s3_rgb8;
   always_ff @(posedge pixel_clk) begin
    if (reset) begin
     s2_v <= 1'b0; s2_g <= 1'b0; s2_cg <= 1'b0; s2_rgb10 <= 30'd0;
     s3_v <= 1'b0; s3_g <= 1'b0; s3_cg <= 1'b0; s3_rgb8  <= 24'd0;
    end else begin
     s2_v <= vvalid_s1; s2_g <= row_pixel_s1[31]; s2_cg <= row_pixel_s1[30]; s2_rgb10 <= row_pixel_s1[29:0];
     s3_v <= s2_v; s3_g <= s2_g; s3_cg <= s2_cg;
     for (int c = 0; c < 3; c++) begin
      logic [9:0] q2;
      logic [8:0] r8;
      q2 = s2_rgb10[c*10 +: 10];
      r8 = ({1'b0, q2} + 11'd2) >> 2;
      if (LIMITED_RANGE)
       s3_rgb8[c*8 +: 8] <= 8'd16 + 8'(((r8 > 9'd255 ? 16'd255 : 16'(r8)) * 16'd219 + 16'd128) / 16'd255);
      else
       s3_rgb8[c*8 +: 8] <= (r8 > 9'd255) ? 8'd255 : r8[7:0];
     end
    end
   end
   assign vdone  = s3_v;
   assign vpixel = {s3_g, s3_cg, s3_rgb8};
  end
 endgenerate

 // CEA-861D Stage-0 sync & coordinate generation (Active-LOW -HSync, -VSync for VIC 2/3 & VIC 6/7):
 //   480p (858x525):  DE h=0..719, v=0..479; HS LOW h=736..797 (62); VS LOW 6.0 lines from (v=489, h=736).
 //   480i (1716x525): DE h=0..1439, Top v=0..239 / Bot v=263..502; HS LOW h=1478..1601 (124);
 //                    Bot VS LOW 3.0 lines from half-line (v=244, h=620);
 //                    Top VS LOW 3.0 lines from full-line (v=506, h=1478).
 wire hs_low_480p = (h >= 12'd736) && (h < 12'd798);
 wire vs_low_480p = (v == 10'd489 && h >= 12'd736) || (v > 10'd489 && v < 10'd495) || (v == 10'd495 && h < 12'd736);

 wire hs_low_480i  = (h >= 12'd1478) && (h < 12'd1602);
 wire vs_bot_480i  = (v == 10'd244 && h >= 12'd620)  || (v == 10'd245) || (v == 10'd246) || (v == 10'd247 && h < 12'd620);
 wire vs_top_480i  = (v == 10'd506 && h >= 12'd1478) || (v == 10'd507) || (v == 10'd508) || (v == 10'd509 && h < 12'd1478);

 wire de_0     = picture_0;
 wire hsync_n0 = scan_480i_f ? !hs_low_480i : !hs_low_480p;
 wire vsync_n0 = scan_480i_f ? !(vs_bot_480i || vs_top_480i) : !vs_low_480p;
 wire fstart_0 = (h == 12'd0) && ((v == 10'd0) || (scan_480i_f && (v == 10'd263)));
 wire parity_0 = scan_480i_f ? raster_parity : parity;
 wire [10:0] x_0 = picture_0 ? h[10:0] : 11'd0;
 wire [10:0] y_0 = picture_0 ? {2'b00, cur_disp_row} : 11'd0;

 // 3-stage output metadata pipeline matching M20K read (1 clk) + ycbcr10_to_rgb8_dither (2 clks).
 localparam integer META_DEPTH = 3;
 logic        de_p   [0:META_DEPTH-1];
 logic        hs_p   [0:META_DEPTH-1];
 logic        vs_p   [0:META_DEPTH-1];
 logic        fs_p   [0:META_DEPTH-1];
 logic        par_p  [0:META_DEPTH-1];
 logic [10:0] x_p    [0:META_DEPTH-1];
 logic [10:0] y_p    [0:META_DEPTH-1];
 logic [META_DEPTH-1:0] field_hold_pipe;
 logic [63:0] prev_field_id;

 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   for (int i = 0; i < META_DEPTH; i++) begin
    de_p[i] <= 1'b0; hs_p[i] <= 1'b1; vs_p[i] <= 1'b1; fs_p[i] <= 1'b0;
    par_p[i] <= 1'b0; x_p[i] <= 11'd0; y_p[i] <= 11'd0;
   end
   field_hold_pipe <= '0;
   prev_field_id   <= 64'd0;
  end else begin
   de_p[0]  <= de_0;  hs_p[0]  <= hsync_n0; vs_p[0] <= vsync_n0; fs_p[0] <= fstart_0;
   par_p[0] <= parity_0; x_p[0] <= x_0; y_p[0] <= y_0;
   for (int i = 1; i < META_DEPTH; i++) begin
    de_p[i]  <= de_p[i-1];  hs_p[i] <= hs_p[i-1]; vs_p[i] <= vs_p[i-1]; fs_p[i] <= fs_p[i-1];
    par_p[i] <= par_p[i-1]; x_p[i]  <= x_p[i-1];  y_p[i]  <= y_p[i-1];
   end
   if (adopt) begin
    prev_field_id   <= field_id;
    field_hold_pipe <= {META_DEPTH{1'b1}};
   end else begin
    field_hold_pipe <= {field_hold_pipe[META_DEPTH-2:0], 1'b0};
   end
  end
 end

 assign out_de          = de_p[META_DEPTH-1];
 assign out_hsync_n     = hs_p[META_DEPTH-1];
 assign out_vsync_n     = vs_p[META_DEPTH-1];
 assign out_frame_start = fs_p[META_DEPTH-1];
 assign out_parity      = par_p[META_DEPTH-1];
 assign out_field       = field_hold_pipe[META_DEPTH-1] ? prev_field_id : field_id;
 assign out_x           = x_p[META_DEPTH-1];
 assign out_y           = y_p[META_DEPTH-1];
 assign out_good        = out_de && vdone && vpixel[25];
 assign out_colour_good = out_de && vdone && vpixel[25] && vpixel[24];
 assign out_rgb         = (out_de && vdone && vpixel[25]) ? vpixel[23:0]
                                                          : (LIMITED_RANGE ? 24'h101010 : 24'd0);

 localparam logic [9:0] HX_LAST = 10'd719;
 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   h <= 12'd0; v <= 10'd0;
   pending <= 1'b0; have_field <= 1'b0; active <= 1'b0; visible <= 1'b0;
   pending_zoom_mode <= 2'd0; pending_zoom_vstart <= 7'd0;
   zoom_mode_f <= 2'd0; zoom_vstart_f <= 7'd0; zoom_applied <= 9'd0;
   scan_480i_f <= 1'b0; raw_4fsc_f <= 1'b0; raster_parity <= 1'b0;
   parity <= 1'b0; weave <= 1'b0; epoch <= 8'd0; field_id <= 64'd0; age <= STALE_FRAMES;
   pending_epoch <= 8'd0; pending_field <= 64'd0; pending_parity <= 1'b0; pending_weave <= 1'b0;
   grant_present <= 4'd0; grant_good <= 4'd0; row_valid <= 4'd0;
   state <= IDLE; make_idx <= 9'd480;
   load_x <= 10'd0; loaded_x <= 10'd0; load_active <= 1'b0; load_done <= 1'b0; hfilt_done <= 1'b0;
   hx <= 10'd0; base <= 10'd18; phase <= 6'd6; source_good <= 1'b0;
   retire_pend <= 1'b0; retire_row_r <= 8'd0;
   event_valid <= 1'b0; event_data <= 18'd0; event_overflow <= 1'b0;
   row_underflows <= 32'd0; frames_repeated <= 32'd0; signal_lost <= 1'b1; video_pixel_flags <= 3'd0;
   for (int s = 0; s < 4; s++) begin
    grant_epoch[s] <= 8'd0; grant_row[s] <= 8'd0; row_tag[s] <= 9'd0;
   end
  end else begin
   event_valid <= 1'b0;
   if (event_valid && !event_ready) event_overflow <= 1'b1;
   if (command_valid) begin
    if (command[79]) begin
     pending <= 1'b1; pending_epoch <= command[78:71]; pending_field <= command[70:7];
     pending_parity <= command[6]; pending_weave <= command[5];
    end else begin
     grant_present[command[2:1]] <= 1'b1;
     grant_good[command[2:1]]    <= command[0];
     grant_epoch[command[2:1]]   <= command[78:71];
     grant_row[command[2:1]]     <= command[10:3];
     pending_zoom_mode           <= (command[19:18] <= 2'd2) ? command[19:18] : 2'd0;
     pending_zoom_vstart         <= (command[17:11] <= 7'd120) ? command[17:11] : 7'd0;
    end
   end

   if (h == ht_cur - 12'd1) begin
    h <= 12'd0;
    v <= (v == 10'(VT - 1)) ? 10'd0 : (v + 10'd1);
   end else begin
    h <= h + 12'd1;
   end

   // Maintain raster_parity even while idle/signal_lost so request events stay strict 0->1->0->1
   if (at_adopt_top) raster_parity <= 1'b0;
   else if (at_adopt_bot) raster_parity <= 1'b1;

   if (req_now) begin
    event_valid <= 1'b1;
    event_data  <= {2'b00, 6'd0, req_is_480i, req_next_par, 8'd0};
   end

   if ((h == 12'd0) && in_active_v && active && visible && !row_available) begin
    if (row_underflows != 32'hffffffff) row_underflows <= row_underflows + 32'd1;
    video_pixel_flags[0] <= 1'b1;
   end
   if (cache_read && !cache_valid && load_x != 10'd0) video_pixel_flags[1] <= 1'b1;
   if (vdone && !vpixel[25]) video_pixel_flags[2] <= 1'b1;

   if (load_active) begin
    if (load_x == 10'd799) load_active <= 1'b0;
    else                   load_x <= load_x + 10'd1;
   end
   if (pre_de) begin
    loaded_x <= pre_x + 10'd1;
    if (pre_x == 10'd799) load_done <= 1'b1;
   end
   if (hdone && (hx_pipe[3] == HX_LAST)) hfilt_done <= 1'b1;

   if (at_adopt) begin
    if (adopt) begin
     logic next_scan_480i;
     // Switch 480p <-> 480i cleanly ONLY on full 525-line frame boundaries (ADOPT_TOP_V).
     next_scan_480i = at_adopt_top ? pend_scan_480i : scan_480i_f;
     scan_480i_f    <= next_scan_480i;
     raw_4fsc_f     <= pend_raw_4fsc;
     zoom_mode_f    <= pending_zoom_mode;
     zoom_vstart_f  <= {pending_zoom_vstart[6:1], next_scan_480i};
     zoom_applied   <= {pending_zoom_mode, pending_zoom_vstart[6:1], next_scan_480i};
     active         <= 1'b1;
     visible        <= (!have_field || pending_field != field_id || (age + 1 < STALE_FRAMES));
     signal_lost    <= !(!have_field || pending_field != field_id || (age + 1 < STALE_FRAMES));
     row_valid      <= 4'd0;
     state          <= IDLE;
     load_active    <= 1'b0;
     load_done      <= 1'b0;
     hfilt_done     <= 1'b0;
     loaded_x       <= 10'd0;
     retire_pend    <= 1'b0;
     pending        <= 1'b0;
     epoch          <= pending_epoch;
     field_id       <= pending_field;
     parity         <= pending_parity;
     weave          <= pending_weave;
     have_field     <= 1'b1;
     if (!have_field || pending_field != field_id) begin
      age <= 32'd0;
     end else begin
      if (age < STALE_FRAMES) age <= age + 32'd1;
      if (frames_repeated != 32'hffffffff) frames_repeated <= frames_repeated + 32'd1;
     end
     make_idx    <= 9'd0;
     event_valid <= 1'b1;
     event_data  <= {2'b01, pending_epoch, 8'd0};
    end else if (!active || make_idx >= make_idx_end) begin
     // Allow scan_480i_f to update on idle frame boundary even before first RF field arrives!
     if (at_adopt_top) begin
      scan_480i_f   <= idle_480i_pix;
      raw_4fsc_f    <= idle_raw_pix;
      zoom_mode_f   <= idle_wide_pix ? 2'd2 : 2'd0;
      zoom_vstart_f <= {5'd0, idle_raw_pix, idle_480i_pix};
      zoom_applied  <= {idle_wide_pix ? 2'd2 : 2'd0, 5'd0, idle_raw_pix, idle_480i_pix};
     end
     active      <= 1'b0;
     visible     <= 1'b0;
     signal_lost <= 1'b1;
     row_valid   <= 4'd0;
     make_idx    <= (at_adopt_top ? idle_480i_pix : scan_480i_f) ? 9'd240 : 9'd480;
     state       <= IDLE;
     load_active <= 1'b0;
     load_done   <= 1'b0;
     hfilt_done  <= 1'b0;
     loaded_x    <= 10'd0;
     retire_pend <= 1'b0;
    end else begin
     // Keep active=1 while tail rows finish retiring so neural_memory_output never deadlocks.
     visible <= 1'b0;
    end
   end else begin
    if (retire_pend && !req_now && event_ready) begin
     event_valid  <= 1'b1;
     event_data   <= {2'b10, epoch, retire_row_r};
     retire_pend  <= 1'b0;
    end
    case (state)
     IDLE: if (active && (make_idx < make_idx_end) && row_match && !event_overflow && !retire_pend && space) begin
      state       <= FILTER;
      load_active <= 1'b1;
      load_done   <= 1'b0;
      hfilt_done  <= 1'b0;
      load_x      <= 10'd0;
      loaded_x    <= 10'd0;
      hx          <= 10'd0;
      base        <= raw_4fsc_f ? 10'd40 : 10'd18;
      phase       <= raw_4fsc_f ? 6'd33  : 6'd6;
      source_good <= grant_good[make_slot];
     end
     FILTER: if (can_filter) begin
      if (hx == HX_LAST) begin
       state <= FINISH;
      end else begin
       hx <= hx + 10'd1;
       if (raw_4fsc_f) begin
        base <= base + 10'd1;
       end else if (phase >= 6'd31) begin
        phase <= phase - 6'd31;
        base  <= base + 10'd2;
       end else begin
        phase <= phase + 6'd2;
        base  <= base + 10'd1;
       end
      end
     end
     FINISH: if ((hfilt_done || (hdone && (hx_pipe[3] == HX_LAST))) && load_done) begin
      hfilt_done <= 1'b0;
      row_tag[wr_bank]   <= make_idx;
      row_valid[wr_bank] <= 1'b1;
      if (make_retire) begin
       if (!req_now && event_ready && !retire_pend) begin
        event_valid <= 1'b1;
        event_data  <= {2'b10, epoch, make_pair};
       end else begin
        retire_pend  <= 1'b1;
        retire_row_r <= make_pair;
       end
      end
      make_idx <= make_idx + 9'd1;
      state    <= IDLE;
     end
     default: state <= IDLE;
    endcase
   end
  end
 end
endmodule
