// Pixel-side scheduler. Cache grants/header arrive via a vendor dual-clock FIFO.
// Cache retirement/adoption/blanking events return through another FIFO.
module neural_cached_raster #(
 parameter bit BOB=0,
 parameter integer WIDTH=752,ROWS=240,H_ACTIVE=640,H_FRONT=16,H_SYNC=96,H_BACK=48,
 parameter integer V_FRONT=10,V_SYNC=2,V_BACK=33,STALE_FRAMES=3,
 parameter bit LIMITED_RANGE=1'b1,
 parameter integer PX_BITS=8,
 parameter bit YCBCR10=1'b0,
 parameter bit PAL_MODE=(ROWS > 240)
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
 input  logic [8:0] zoom_ctrl = 9'd60,
 output logic [8:0] zoom_applied,
 input  logic pal_idle_sd = 1'b0,
 output logic sd_576_out,
 output logic scan_576i_out
);
 localparam HT = PAL_MODE ? 1980 : 1650;
 localparam VT = 750;
 localparam logic [11:0] HS_LO = PAL_MODE ? 12'd1720 : 12'd1390;
 localparam logic [11:0] HS_HI = PAL_MODE ? 12'd1760 : 12'd1430;
 localparam logic [9:0]  LAST_SRC_ROW = PAL_MODE ? 10'd575 : 10'd479;
 localparam logic [9:0]  SRC_ROWS_TOT = PAL_MODE ? 10'd576 : 10'd480;
 localparam logic [6:0]  ZOOM_VSTART_DEF = PAL_MODE ? 7'd36 : 7'd60;
 localparam logic [6:0]  ZOOM_VSTART_MAX = PAL_MODE ? 7'd72 : 7'd120;
 localparam logic [9:0]  ADOPT_V     = 10'd745;
 localparam logic [9:0]  ADOPT_SD_V  = 10'd620;
 localparam logic [9:0]  ADOPT_BOT_V = 10'd308;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam integer META_DEPTH = YCBCR10 ? 6 : 4;
 // synthesis translate_off
 initial if(!((WIDTH==800&&ROWS==240)||(WIDTH==928&&ROWS==288)))$fatal(1,"direct720 requires 800x240 (NTSC) or 928x288 (PAL) storage");
 // synthesis translate_on
 logic sd_576_f, scan_576i_f, raw_4fsc_f, raster_parity;
 wire eff_sd   = PAL_MODE && sd_576_f;
 wire eff_576i = PAL_MODE && sd_576_f && scan_576i_f;
 wire eff_raw  = PAL_MODE && sd_576_f && raw_4fsc_f;
 assign film_mode     = !eff_576i;
 assign command_take  = !reset;
 assign sd_576_out    = PAL_MODE ? sd_576_f    : 1'b0;
 assign scan_576i_out = PAL_MODE ? scan_576i_f : 1'b0;

 // In PAL_MODE, synchronize the 4 registered idle-mode bits from core_clk -> pixel_clk
 // (0 combinational logic before synchronizers -> 0 CDC-50011 violations!).
 wire idle_sd_pix, idle_wide_pix, idle_raw_pix, idle_576i_pix;
 generate if (PAL_MODE) begin : gen_pal_idle_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_sd_cdc(
   .clk(pixel_clk), .async_in(pal_idle_sd), .sync_out(idle_sd_pix));
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_wide_cdc(
   .clk(pixel_clk), .async_in(zoom_ctrl[8]), .sync_out(idle_wide_pix));
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_raw_cdc(
   .clk(pixel_clk), .async_in(zoom_ctrl[1]), .sync_out(idle_raw_pix));
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) idle_576i_cdc(
   .clk(pixel_clk), .async_in(zoom_ctrl[0]), .sync_out(idle_576i_pix));
 end else begin : gen_ntsc_no_idle_cdc
  assign idle_sd_pix   = 1'b0;
  assign idle_wide_pix = 1'b0;
  assign idle_raw_pix  = 1'b0;
  assign idle_576i_pix = 1'b0;
 end endgenerate

 logic [11:0] h;logic [9:0] v;
 logic pending,have_field,active,visible,parity,weave;
 logic [7:0] pending_epoch,epoch,grant_epoch[0:3];
 logic [31:0] age;
 logic [63:0] pending_field,field_id;
 logic pending_parity,pending_weave;
 logic [8:0] grant_row[0:3];logic [3:0] grant_present,grant_good;
 // Frame-atomic aspect/zoom/resolution state carried in-band on grant commands (command[19:11]):
 //   720p (vstart 0..72): 0=4:3 normal (960x720), 1=16:9 letterbox zoom, 2=16:9 Squeeze/WSS
 //   PAL Direct 576 SD (PAL_MODE && vstart[6:5]==2'b11, i.e. 96..99):
 //     bit0 = scan_576i (0=720x576p50 VIC 17/18, 1=1440x576i50 VIC 21/22 2x PR)
 //     bit1 = raw_4fsc  (0=Rec.601 13.5 MHz 704px centered, 1=1:1 Raw 4fsc center 720px)
 //     zoom_mode = 0 (4:3) or 2 (16:9 Anamorphic)
 logic [1:0] pending_zoom_mode, zoom_mode_f;
 logic [6:0] pending_zoom_vstart, zoom_vstart_f;
 wire pend_sd_576    = PAL_MODE && (pending_zoom_vstart[6:5] == 2'b11);
 wire pend_scan_576i = pend_sd_576 && pending_zoom_vstart[0];
 wire pend_raw_4fsc  = pend_sd_576 && pending_zoom_vstart[1];
 wire wide_h = !eff_sd && (zoom_mode_f != 2'd0);
 wire crop_v = !eff_sd && (zoom_mode_f == 2'd1);

 wire [11:0] ht_cur      = eff_sd ? (eff_576i ? 12'd1728 : 12'd864) : 12'(HT);
 wire [9:0]  vt_cur      = eff_sd ? 10'd625 : 10'(VT);
 wire [9:0]  adopt_top_v = eff_sd ? ADOPT_SD_V : ADOPT_V;
 wire at_adopt_top = (h == 12'd0) && (v == adopt_top_v);
 wire at_adopt_bot = eff_576i && (h == 12'd0) && (v == ADOPT_BOT_V);
 wire at_adopt     = at_adopt_top || at_adopt_bot;
 // Adopt 5 blank lines before active video to prime four filtered rows in all modes.
 wire adopt        = at_adopt && pending && !event_overflow;

 // Frame/field request triggers immediately after active video:
 wire req_720p     = !eff_sd && (h == 12'd0) && (v == 10'd720);
 wire req_576p     = eff_sd && !eff_576i && (h == 12'd0) && (v == 10'd576);
 wire req_bot_576i = eff_576i && (h == 12'd0) && (v == 10'd288);
 wire req_top_576i = eff_576i && (h == 12'd0) && (v == 10'd601);
 wire req_now      = req_720p || req_576p || req_bot_576i || req_top_576i;

 // Active display geometry at Stage 0 for PAL Direct 576p/576i
 wire in_top_576i  = (v < 10'd288);
 wire in_bot_576i  = (v >= 10'd313) && (v < 10'd601);
 wire in_active_sd = eff_576i ? (in_top_576i || in_bot_576i) : (v < 10'd576);
 wire in_pre_sd    = (v >= ADOPT_SD_V) || (eff_576i && (v >= ADOPT_BOT_V) && (v < 10'd313));
 wire [9:0] cur_disp_row_sd = eff_576i ? (in_bot_576i ? (v - 10'd313) : v) : v;
 wire de_sd_0      = in_active_sd && (eff_576i ? (h < 12'd1440) : (h < 12'd720));
 wire [9:0] sd_x_0 = de_sd_0 ? (eff_576i ? h[10:1] : h[9:0]) : 10'd0;
 wire pic_sd_0     = de_sd_0 && (eff_raw || (sd_x_0 >= 10'd8 && sd_x_0 < 10'd712));

 logic [9:0] make_row;logic [9:0] load_x,loaded_x;logic load_active,load_done,hfilt_done;logic [10:0] hx;
 logic retire_pend;logic [7:0] retire_row_r;
 localparam IDLE=0,FILTER=1,FINISH=2;
 logic [1:0] state;logic source_good;
 logic signed [10:0] ybase;logic [2:0] yphase;
 wire signed [10:0] next_ybase = PAL_MODE
  ? (crop_v ? (ybase + ((yphase == 3'd2 || yphase == 3'd4) ? 11'sd0 : 11'sd1))
            : (ybase + ((yphase == 3'd4) ? 11'sd0 : 11'sd1)))
  : (crop_v ? (ybase + (yphase[1:0] == 2'd0 ? 11'sd1 : 11'sd0))
            : (ybase + (yphase[1:0] == 2'd2 ? 11'sd0 : 11'sd1)));
 wire pic_end = wide_h ? (h >= 12'd1280) : (h >= 12'd1120);
 wire signed [10:0] oldest_needed=(pic_end?next_ybase:ybase)-11'sd1;
 wire [9:0] z_vstart_px    = PAL_MODE ? {2'b00, zoom_vstart_f, 1'b0}       : {3'b000, zoom_vstart_f};
 wire [9:0] pend_vstart_px = PAL_MODE ? {2'b00, pending_zoom_vstart, 1'b0} : {3'b000, pending_zoom_vstart};
 wire [9:0] need_lo = crop_v ? ((z_vstart_px >= 10'd2) ? (z_vstart_px - 10'd2) : 10'd0) : 10'd0;
 wire [9:0] need_hi = crop_v
  ? (PAL_MODE ? ((z_vstart_px + 10'd433 <= 10'd575) ? (z_vstart_px + 10'd433) : 10'd575)
              : ((z_vstart_px <= 10'd118)           ? (z_vstart_px + 10'd361) : 10'd479))
  : LAST_SRC_ROW;
 wire [9:0] make_row_end = eff_576i ? 10'd288 : (eff_sd ? 10'd576 : (crop_v ? {need_hi[9:1] + 9'd1, 1'b0} : SRC_ROWS_TOT));
 wire [9:0] pend_need_lo = (!pend_sd_576 && pending_zoom_mode == 2'd1)
                           ? ((pend_vstart_px >= 10'd2) ? (pend_vstart_px - 10'd2) : 10'd0)
                           : 10'd0;
 wire [9:0] pend_row_start = (!pend_sd_576 && pending_zoom_mode == 2'd1) ? {pend_need_lo[9:3], 3'b000} : 10'd0;
 wire skip_row = crop_v && ((make_row < need_lo) || (make_row > need_hi));
 wire [10:0] prime_end = {1'b0, need_lo} + 11'd5;
 wire space_720 = !visible||(v>=10'd720&&v<ADOPT_V)||({1'b0,make_row}<prime_end)||(v<720&&$signed({1'b0,make_row})-11'sd5<oldest_needed);
 wire space_sd  = in_pre_sd ? (make_row < 10'd4) : (in_active_sd ? (!visible || (make_row <= cur_disp_row_sd + 10'd3)) : 1'b1);
 wire space     = eff_sd ? space_sd : space_720;
 wire [8:0] make_pair   = eff_576i ? make_row[8:0] : make_row[9:1];
 wire [1:0] make_slot   = make_pair[1:0];
 wire       make_retire = eff_576i ? 1'b1 : make_row[0];
 wire       native_line = eff_576i ? (raster_parity == parity) : (make_row[0] == parity);
 wire row_match = grant_present[make_slot] && (grant_epoch[make_slot] == epoch) && (grant_row[make_slot] == make_pair);
 assign cache_read=!reset&&load_active;
 assign cache_slot=make_slot;assign cache_x=load_x;
 logic [9:0] request_x;
 always_ff @(posedge pixel_clk)if(cache_read)request_x<=load_x;
 wire [3*PX_BITS-1:0] pre_rgb;wire pre_de,pre_good,pre_colour;wire [9:0] pre_x;
 reconstructed_pixel #(.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.PIPE_STAGES(1)) reconstruction(.clk(pixel_clk),.reset,
  .native_line(native_line),.de(cache_valid),.valid(cache_valid&&source_good),
  .x(request_x),.data(cache_data),.rgb(pre_rgb),.out_de(pre_de),.good(pre_good),
  .colour_good(pre_colour),.out_x(pre_x));
 // In PAL_MODE progressive (720p50 & 576p50), cache both lines of each 64-bit row pair in one
 // 928-clk pass so the odd row skips reloading (1642 clks/pair < 1728 clks/2 lines @ 27 MHz 576p50!).
 logic pair_cached_ok, use_pair_hi;
 logic [8:0] pair_cached_row;
 wire [3*PX_BITS-1:0] pre_alt_rgb;wire pre_alt_de,pre_alt_good,pre_alt_colour;
 generate if (PAL_MODE) begin : gen_pal_alt_recon
  reconstructed_pixel #(.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.PIPE_STAGES(1)) reconstruction_alt(.clk(pixel_clk),.reset,
   .native_line(!native_line),.de(cache_valid),.valid(cache_valid&&source_good),
   .x(request_x),.data(cache_data),.rgb(pre_alt_rgb),.out_de(pre_alt_de),.good(pre_alt_good),
   .colour_good(pre_alt_colour),.out_x());
 end else begin : gen_ntsc_no_alt_recon
  assign pre_alt_rgb = '0; assign pre_alt_de = 1'b0; assign pre_alt_good = 1'b0; assign pre_alt_colour = 1'b0;
 end endgenerate
 logic [9:0] base;logic [7:0] phase;
 wire  [PIX_W-1:0] sample_q[0:3];logic [1:0] low_q;logic hvalid_q;
 wire can_filter = (state == FILTER) && (load_done || (loaded_x > (base + 10'd4)));
 wire issue = can_filter && !reset;
 // Four interleaved source banks supply four adjacent samples per clock.
 for(genvar b=0;b<4;b++)begin: source_banks
  (* ramstyle="M20K" *) logic [PIX_W-1:0] data[0:255];
  wire [9:0] first=base-10'd1;
  wire [7:0] raddr=first[9:2]+8'(b<first[1:0]);
  if (PAL_MODE) begin : gen_pal_pair_bank
   (* ramstyle="M20K" *) logic [PIX_W-1:0] data_alt[0:255];
   logic [PIX_W-1:0] q_lo, q_hi;
   logic             q_sel_hi;
   always_ff @(posedge pixel_clk)begin
    if(pre_de&&pre_x[1:0]==2'(b))begin
     data[pre_x[9:2]]<={pre_good,pre_colour,pre_rgb};
     if(!eff_576i && !make_row[0]) data_alt[pre_x[9:2]]<={pre_alt_good,pre_alt_colour,pre_alt_rgb};
    end
    if(issue)begin
     q_lo     <= data[raddr];
     q_hi     <= data_alt[raddr];
     q_sel_hi <= use_pair_hi;
    end
   end
   assign sample_q[b] = q_sel_hi ? q_hi : q_lo;
  end else begin : gen_ntsc_single_bank
   logic [PIX_W-1:0] q_ntsc;
   always_ff @(posedge pixel_clk)begin
    if(pre_de&&pre_x[1:0]==2'(b))data[pre_x[9:2]]<={pre_good,pre_colour,pre_rgb};
    if(issue)q_ntsc<=data[raddr];
   end
   assign sample_q[b] = q_ntsc;
  end
 end
 // Partition of unity c0 + c1 + c2 + c3 == 4096 holds on all 44 4:3 phases (0..43)
 // and all 176 16:9 phases (64..239); packing {c3, c2, c0} into 39 bits fits both
 // tables in the same single 256x39 M20K (<= 512x40).
 (* ramstyle="M20K" *) logic [38:0] hc[0:255];
 initial begin : init_hc
  logic [51:0] tmp_hc[0:255];
  if (PAL_MODE) $readmemh("scale_h_pal720.hex",tmp_hc);
  else          $readmemh("scale_h.hex",tmp_hc);
  for(int idx=0;idx<256;idx++) begin
   hc[idx]={tmp_hc[idx][51:39],tmp_hc[idx][38:26],tmp_hc[idx][12:0]};
   // synthesis translate_off
   if (tmp_hc[idx] != 52'd0) begin
    int c0_chk, c1_chk, c2_chk, c3_chk, c1_rec;
    c0_chk = $signed(tmp_hc[idx][12:0]);
    c1_chk = $signed(tmp_hc[idx][25:13]);
    c2_chk = $signed(tmp_hc[idx][38:26]);
    c3_chk = $signed(tmp_hc[idx][51:39]);
    c1_rec = 4096 - c0_chk - c2_chk - c3_chk;
    if (c1_rec > 4095 || c1_rec < -4096 || c1_rec != c1_chk)
     $fatal(1, "scale_h signed 13-bit tap overflow at idx=%0d: [%0d,%0d,%0d,%0d] rec=%0d",
            idx, c0_chk, c1_chk, c2_chk, c3_chk, c1_rec);
   end
   // synthesis translate_on
  end
 end
 wire [7:0] hc_addr = PAL_MODE ? phase : (wide_h ? (8'd64 + phase) : phase);
 logic [38:0] hc_q;logic hc_active_q;
 wire signed [12:0] hc_c0=$signed(hc_q[12:0]);
 wire signed [12:0] hc_c2=$signed(hc_q[25:13]);
 wire signed [12:0] hc_c3=$signed(hc_q[38:26]);
 wire signed [13:0] hc_c1_ext=14'sd4096-14'(hc_c0)-14'(hc_c2)-14'(hc_c3);
 wire signed [12:0] hc_c1=hc_active_q?hc_c1_ext[12:0]:13'sd0;
 wire [51:0] hcoeff={hc_c3,hc_c2,hc_c1,hc_c0};
 logic [4*PIX_W-1:0] hsamples;
 always_ff @(posedge pixel_clk)begin
  hvalid_q<=!reset&&issue;
  if(issue)begin
   low_q<=2'(base-1'b1);
   hc_q<=hc[hc_addr];
   hc_active_q<=PAL_MODE ? (phase < 8'd254) : (wide_h ? (phase < 8'd176) : (phase < 8'd44));
  end
 end
 for(genvar t=0;t<4;t++)assign hsamples[t*PIX_W+:PIX_W]=sample_q[2'(low_q+t)];
 wire hdone_fir;wire [31:0] hpixel_fir;
 // Preserve 10-bit Q2 RGB or YCbCr10 between H and V scalers inside filtered_rows M20Ks (32 <= 40 bits).
 scale_rgb4_pairs #(.IN_BITS(PX_BITS),.OUT_BITS(10),.DITHER(1'b0)) horizontal(.clk(pixel_clk),.reset,.valid(hvalid_q && !eff_raw),.samples(hsamples),.coefficients(hcoeff),.dither_xy(4'd0),.out_valid(hdone_fir),.result(hpixel_fir));
 // Bit-exact 3-stage 1:1 Raw 4fsc bypass in PAL Direct 576 (pruned in NTSC!)
 wire [PIX_W-1:0] raw_tap = hsamples[PIX_W +: PIX_W];
 wire [31:0] raw_tap_10 = (PX_BITS == 10)
  ? raw_tap[31:0]
  : {raw_tap[25:24], raw_tap[23:16], 2'b00, raw_tap[15:8], 2'b00, raw_tap[7:0], 2'b00};
 logic [2:0]  raw_vp;
 logic [31:0] raw_px[0:2];
 always_ff @(posedge pixel_clk) begin
  if (reset || !PAL_MODE) begin
   raw_vp <= 3'd0;
   for (int i = 0; i < 3; i++) raw_px[i] <= 32'd0;
  end else begin
   raw_vp    <= {raw_vp[1:0], hvalid_q && eff_raw};
   raw_px[0] <= raw_tap_10;
   raw_px[1] <= raw_px[0];
   raw_px[2] <= raw_px[1];
  end
 end
 wire        hdone  = eff_raw ? raw_vp[2] : hdone_fir;
 wire [31:0] hpixel = eff_raw ? raw_px[2] : hpixel_fir;
 logic [10:0] hx_pipe[0:3];
 always_ff @(posedge pixel_clk)begin
  hx_pipe[0]<=hx;for(integer i=1;i<4;i++)hx_pipe[i]<=hx_pipe[i-1];
 end
 logic [9:0] row_tag[0:4];logic [4:0] row_valid;
 wire [31:0] vertical_q[0:4];logic [9:0] taps_q[0:3];
 logic [127:0] vsamples;logic [51:0] vcoeff;
 // Exact Lanczos-2 Q12 vertical phase LUT:
 //   NTSC: 3 phases for 480->720 (4:3 & Squeeze), 2 phases for 360->720 (Letterbox).
 //   PAL:  5 phases for 576->720 (4:5),           5 phases for 432->720 (3:5 Letterbox).
 function automatic [51:0] vcoeff_lut(input logic z_crop, input logic [2:0] ph);
  if (PAL_MODE) begin
   if (z_crop) begin
    case (ph)
     3'd0: vcoeff_lut = 52'hf603a785a1fd2; // frac = 0.8: [-46, 720, 3742, -320]
     3'd1: vcoeff_lut = 52'hfa71b41645ec0; // frac = 0.4: [-320, 2850, 1744, -178]
     3'd2: vcoeff_lut = 52'h0000005ffc001; // frac = 0.0: [1, 4094, 1, 0] (signed 13-bit safe)
     3'd3: vcoeff_lut = 52'hf602c88da1f4e; // frac = 0.6: [-178, 1744, 2850, -320]
     3'd4: vcoeff_lut = 52'hfe90b41d3dec0; // frac = 0.2: [-320, 3742, 720, -46]
     default: vcoeff_lut = 52'd0;
    endcase
   end else begin
    case (ph)
     3'd0: vcoeff_lut = 52'hf97be90271ff5; // frac = 0.9: [-11, 312, 4004, -209]
     3'd1: vcoeff_lut = 52'hf51344096df98; // frac = 0.7: [-104, 1206, 3344, -350]
     3'd2: vcoeff_lut = 52'hf802401201f00; // frac = 0.5: [-256, 2304, 2304, -256]
     3'd3: vcoeff_lut = 52'hfcc12d9a21ea2; // frac = 0.3: [-350, 3344, 1206, -104]
     3'd4: vcoeff_lut = 52'hffa84e1f49f2f; // frac = 0.1: [-209, 4004, 312, -11]
     default: vcoeff_lut = 52'd0;
    endcase
   end
  end else if (z_crop) begin
   case (ph[0])
    1'b0:    vcoeff_lut = 52'hf54379c775fb7; // frac = 0.75: [-73, 954, 3559, -344]
    default: vcoeff_lut = 52'hfdb8ee9bcfea8; // frac = 0.25: [-344, 3559, 954, -73]
   endcase
  end else begin
   case (ph[1:0])
    2'd0: vcoeff_lut = 52'hf6dbc1c47dfe0;
    2'd1: vcoeff_lut = 52'hf802401201f00;
    2'd2: vcoeff_lut = 52'hff008f9e0fedb;
    default: vcoeff_lut = 52'd0;
   endcase
  end
 endfunction
 function automatic [9:0] clamp_row(input logic signed [10:0] row);
  if(row<0)clamp_row=10'd0;else if(row>$signed({1'b0,LAST_SRC_ROW}))clamp_row=LAST_SRC_ROW;else clamp_row=row[9:0];
 endfunction
 // Bit-exact mod 5 for 10-bit row indices (0..1023), replacing 10 lpm_divide instances.
 function automatic [2:0] mod5_10(input logic [9:0] x);
  logic signed [4:0] s;
  logic [4:0] u;
  s = $signed({3'b0, x[1:0]}) - $signed({3'b0, x[3:2]})
    + $signed({3'b0, x[5:4]}) - $signed({3'b0, x[7:6]})
    + $signed({3'b0, x[9:8]});
  u = 5'(s + 5'sd10);
  if (u >= 5'd15)      mod5_10 = 3'(u - 5'd15);
  else if (u >= 5'd10) mod5_10 = 3'(u - 5'd10);
  else if (u >= 5'd5)  mod5_10 = 3'(u - 5'd5);
  else                 mod5_10 = u[2:0];
 endfunction
 wire picture = eff_sd ? pic_sd_0 : (wide_h ? (h < 12'd1280 && v < 10'd720) : (h >= 12'd160 && h < 12'd1120 && v < 10'd720));
 wire [10:0] read_x = eff_sd ? {1'b0, sd_x_0} : (picture ? (wide_h ? h[10:0] : 11'(h - 12'd160)) : 11'd0);
 logic rows_available;logic [9:0] taps[0:3];
 always_comb begin
  rows_available=1;
  for(integer t=0;t<4;t++)begin
   taps[t]=clamp_row(ybase+11'(t)-11'sd1);
   if(!row_valid[mod5_10(taps[t])]||row_tag[mod5_10(taps[t])]!=taps[t])rows_available=0;
  end
 end
 wire row_avail_sd = row_valid[mod5_10(cur_disp_row_sd)] && (row_tag[mod5_10(cur_disp_row_sd)] == cur_disp_row_sd);
 wire rows_ok      = eff_sd ? row_avail_sd : rows_available;
 // 1280x32 split as 1024x32 (2 M20Ks) + 256x32 (1 M20K) = 3 M20Ks/bank (+5 M20Ks total vs 960-px 4:3).
 for(genvar b=0;b<5;b++)begin: filtered_rows
  (* ramstyle="M20K" *) logic [31:0] data_lo[0:1023];
  (* ramstyle="M20K" *) logic [31:0] data_hi[0:255];
  logic [31:0] vq_lo, vq_hi;
  logic        vq_sel;
  always_ff @(posedge pixel_clk)begin
   if(hdone&&mod5_10(make_row)==b)begin
    if(!hx_pipe[3][10]) data_lo[hx_pipe[3][9:0]]<=hpixel;
    else                data_hi[hx_pipe[3][7:0]]<=hpixel;
   end
   vq_lo  <= data_lo[read_x[9:0]];
   vq_hi  <= data_hi[read_x[7:0]];
   vq_sel <= read_x[10];
  end
  assign vertical_q[b] = vq_sel ? vq_hi : vq_lo;
 end
 logic vvalid_q;
 logic [3:0] vdither_q;
 logic [2:0] sd_bank_q;
 always_ff @(posedge pixel_clk)begin
  for(integer t=0;t<4;t++)taps_q[t]<=taps[t];
  sd_bank_q<=mod5_10(cur_disp_row_sd);
  vcoeff<=vcoeff_lut(crop_v,yphase);
  vvalid_q<=!reset&&picture&&active&&visible&&rows_ok&&!event_overflow;
  vdither_q<=eff_576i ? {cur_disp_row_sd[0],raster_parity,read_x[1:0]} :
             eff_sd   ? {cur_disp_row_sd[1:0],read_x[1:0]} : {v[1:0],read_x[1:0]};
 end
 for(genvar t=0;t<4;t++)assign vsamples[t*32+:32]=vertical_q[mod5_10(taps_q[t])];
 wire vdone;wire [25:0] vpixel;
 generate
  if (YCBCR10) begin : gen_ycbcr10_out
   wire vdone10_fir;
   wire [31:0] vpixel10_fir;
   logic [3:0] vdither_p0, vdither_p1, vdither_p2;
   logic [2:0] sd_vp;
   logic [31:0] sd_vpx[0:2];
   always_ff @(posedge pixel_clk) begin
    if (reset) begin
     vdither_p0 <= 4'd0; vdither_p1 <= 4'd0; vdither_p2 <= 4'd0;
     sd_vp <= 3'd0;
     for (int i = 0; i < 3; i++) sd_vpx[i] <= 32'd0;
    end else begin
     vdither_p0 <= vdither_q; vdither_p1 <= vdither_p0; vdither_p2 <= vdither_p1;
     if (PAL_MODE) begin
      sd_vp     <= {sd_vp[1:0], vvalid_q && eff_sd};
      sd_vpx[0] <= vertical_q[sd_bank_q];
      sd_vpx[1] <= sd_vpx[0];
      sd_vpx[2] <= sd_vpx[1];
     end
    end
   end
   scale_rgb4_pairs #(.IN_BITS(10),.OUT_BITS(10),.DITHER(1'b0),.LIMITED_RANGE(1'b0)) vertical(
    .clk(pixel_clk),.reset,.valid(vvalid_q && !eff_sd),.samples(vsamples),.coefficients(vcoeff),
    .dither_xy(4'd0),.out_valid(vdone10_fir),.result(vpixel10_fir));
   wire        vdone10  = eff_sd ? sd_vp[2]  : vdone10_fir;
   wire [31:0] vpixel10 = eff_sd ? sd_vpx[2] : vpixel10_fir;
   wire y2r_good, y2r_cgood;
   wire [23:0] y2r_rgb;
   ycbcr10_to_rgb8_dither #(.LIMITED_RANGE(LIMITED_RANGE),.DITHER(1'b1)) y2r_dither(
    .clk(pixel_clk),.reset,.in_valid(vdone10),.in_good(vpixel10[31]),.in_cgood(vpixel10[30]),
    .in_y10(vpixel10[29:20]),.in_cr10(vpixel10[19:10]),.in_cb10(vpixel10[9:0]),
    .dither_xy(vdither_p2),.out_valid(vdone),.out_good(y2r_good),.out_cgood(y2r_cgood),.out_rgb(y2r_rgb));
   assign vpixel = {y2r_good, y2r_cgood, y2r_rgb};
  end else begin : gen_rgb8_out
   scale_rgb4_pairs #(.IN_BITS(10),.OUT_BITS(8),.DITHER(1'b1),.LIMITED_RANGE(LIMITED_RANGE)) vertical(
    .clk(pixel_clk),.reset,.valid(vvalid_q),.samples(vsamples),.coefficients(vcoeff),
    .dither_xy(vdither_q),.out_valid(vdone),.result(vpixel));
  end
 endgenerate
 // Stage-0 sync & coordinate signals delayed cleanly by META_DEPTH (6 clks for YCBCR10, 4 for RGB8):
 //   PAL 720p50 (VIC 19):        +HS/+VS, 1980x750, DE h<1280, v<720
 //   PAL 576p50 (VIC 17/18):     -HS/-VS,  864x625, DE h<720,  v<576, HS LOW [732..795], VS LOW 5 ln @ (581,732)
 //   PAL 1440x576i50 (VIC 21/22):-HS/-VS, 1728x625, DE h<1440, Top 0..287 / Bot 313..600,
 //                               HS LOW [1464..1589], Bot VS LOW 3 ln @ (290,600), Top VS LOW 3 ln @ (603,1464)
 wire hs_720p_0    = (h >= HS_LO) && (h < HS_HI);
 wire vs_720p_0    = (v == 10'd724 && h >= HS_LO) || (v > 10'd724 && v < 10'd729) || (v == 10'd729 && h < HS_LO);
 wire hs_low_576p  = (h >= 12'd732) && (h < 12'd796);
 wire vs_low_576p  = (v == 10'd581 && h >= 12'd732) || (v > 10'd581 && v < 10'd586) || (v == 10'd586 && h < 12'd732);
 wire hs_low_576i  = (h >= 12'd1464) && (h < 12'd1590);
 wire vs_bot_576i  = (v == 10'd290 && h >= 12'd600)  || (v == 10'd291) || (v == 10'd292) || (v == 10'd293 && h < 12'd600);
 wire vs_top_576i  = (v == 10'd603 && h >= 12'd1464) || (v == 10'd604) || (v == 10'd605) || (v == 10'd606 && h < 12'd1464);

 wire de_0     = eff_sd ? de_sd_0 : ((h < 12'd1280) && (v < 10'd720));
 wire pic_0    = picture;
 wire hs_0     = eff_sd ? (eff_576i ? !hs_low_576i : !hs_low_576p) : hs_720p_0;
 wire vs_0     = eff_sd ? (eff_576i ? !(vs_bot_576i || vs_top_576i) : !vs_low_576p) : vs_720p_0;
 wire fs_0     = (h == 12'd0) && ((v == 10'd0) || (eff_576i && (v == 10'd313)));
 wire par_0    = eff_576i ? raster_parity : parity;
 wire [10:0] x_0 = eff_sd ? (de_sd_0 ? h[10:0] : 11'd0) : h[10:0];
 wire [10:0] y_0 = eff_sd ? (de_sd_0 ? {1'b0, cur_disp_row_sd} : 11'd0) : {1'b0, v};

 logic [META_DEPTH-1:0] meta_warm, parity_pipe, field_hold_pipe;
 logic [META_DEPTH-1:0] de_pipe, pic_pipe, hs_pipe, vs_pipe, fs_pipe;
 logic [10:0] x_pipe[0:META_DEPTH-1];
 logic [10:0] y_pipe[0:META_DEPTH-1];
 logic [63:0] prev_field_id;
 wire meta_live = meta_warm[META_DEPTH-1];
 // In PAL_MODE use shift-registered Stage-0 timing (100% glitch-free across 720p <-> 576p <-> 576i!).
 // In NTSC keep exact arithmetic h_del/v_del (0 extra FFs in NTSC).
 wire [11:0] h_del = (h >= 12'(META_DEPTH)) ? (h - 12'(META_DEPTH)) : (h + 12'(HT - META_DEPTH));
 wire [9:0]  v_del = (h >= 12'(META_DEPTH)) ? v : ((v == 10'd0) ? 10'(VT - 1) : (v - 10'd1));
 wire picture_out_ntsc = meta_live && (v_del < 10'd720) && (wide_h ? (h_del < 12'd1280) : ((h_del >= 12'd160) && (h_del < 12'd1120)));
 wire picture_out = PAL_MODE ? (meta_live && pic_pipe[META_DEPTH-1]) : picture_out_ntsc;
 assign out_de          = PAL_MODE ? (meta_live && de_pipe[META_DEPTH-1]) : (meta_live && (h_del < 12'd1280) && (v_del < 10'd720));
 assign out_hsync_n     = PAL_MODE ? (meta_live && hs_pipe[META_DEPTH-1]) : (meta_live && (h_del >= HS_LO) && (h_del < HS_HI));
 assign out_vsync_n     = PAL_MODE ? (meta_live && vs_pipe[META_DEPTH-1]) : (meta_live && ((v_del == 10'd724 && h_del >= HS_LO) || (v_del > 10'd724 && v_del < 10'd729) || (v_del == 10'd729 && h_del < HS_LO)));
 assign out_frame_start = PAL_MODE ? (meta_live && fs_pipe[META_DEPTH-1]) : (meta_live && (h_del == 12'd0) && (v_del == 10'd0));
 assign out_parity      = parity_pipe[META_DEPTH-1];
 assign out_field       = meta_live ? (field_hold_pipe[META_DEPTH-1] ? prev_field_id : field_id) : 64'd0;
 assign out_x           = PAL_MODE ? (meta_live ? x_pipe[META_DEPTH-1] : 11'd0) : (meta_live ? h_del[10:0] : 11'd0);
 assign out_y           = PAL_MODE ? (meta_live ? y_pipe[META_DEPTH-1] : 11'd0) : {1'b0, meta_live ? v_del : 10'd0};
 assign out_good        = out_de && (!picture_out || (vdone && vpixel[25]));
 assign out_colour_good = out_de && (!picture_out || (vdone && vpixel[25] && vpixel[24]));
 assign out_rgb         = picture_out && vdone && vpixel[25] ? vpixel[23:0] : (LIMITED_RANGE ? 24'h101010 : 24'd0);
 always_ff @(posedge pixel_clk)begin
  if(reset)begin
   meta_warm<='0;parity_pipe<='0;field_hold_pipe<='0;prev_field_id<=64'd0;
   de_pipe<='0;pic_pipe<='0;hs_pipe<='0;vs_pipe<='0;fs_pipe<='0;
   for(int i=0;i<META_DEPTH;i++)begin x_pipe[i]<=11'd0;y_pipe[i]<=11'd0;end
  end else begin
   meta_warm<={meta_warm[META_DEPTH-2:0],1'b1};
   parity_pipe<={parity_pipe[META_DEPTH-2:0],par_0};
   if (PAL_MODE) begin
    de_pipe  <= {de_pipe[META_DEPTH-2:0],  de_0};
    pic_pipe <= {pic_pipe[META_DEPTH-2:0], pic_0};
    hs_pipe  <= {hs_pipe[META_DEPTH-2:0],  hs_0};
    vs_pipe  <= {vs_pipe[META_DEPTH-2:0],  vs_0};
    fs_pipe  <= {fs_pipe[META_DEPTH-2:0],  fs_0};
    x_pipe[0] <= x_0; y_pipe[0] <= y_0;
    for(int i=1;i<META_DEPTH;i++)begin x_pipe[i]<=x_pipe[i-1];y_pipe[i]<=y_pipe[i-1];end
   end
   if(adopt)begin
    prev_field_id<=field_id;
    field_hold_pipe<={META_DEPTH{1'b1}};
   end else begin
    field_hold_pipe<={field_hold_pipe[META_DEPTH-2:0],1'b0};
   end
  end
 end
 wire [10:0] hx_last = eff_sd ? (eff_raw ? 11'd719 : 11'd711) : (wide_h ? 11'd1279 : 11'd959);
 always_ff @(posedge pixel_clk)begin
  if(reset)begin
   h<=0;v<=0;ybase<=-11'sd1;yphase<=3'd0;pending<=0;have_field<=0;active<=0;visible<=0;
   pending_zoom_mode<=2'd0;pending_zoom_vstart<=ZOOM_VSTART_DEF;
   zoom_mode_f<=2'd0;zoom_vstart_f<=ZOOM_VSTART_DEF;zoom_applied<={2'd0,ZOOM_VSTART_DEF};
   sd_576_f<=1'b0;scan_576i_f<=1'b0;raw_4fsc_f<=1'b0;raster_parity<=1'b0;
   parity<=0;weave<=0;epoch<=0;field_id<=0;age<=STALE_FRAMES;
   pending_epoch<=0;pending_field<=0;pending_parity<=0;pending_weave<=0;
   grant_present<=0;grant_good<=0;row_valid<=0;state<=IDLE;make_row<=SRC_ROWS_TOT;
   load_x<=0;loaded_x<=0;load_active<=1'b0;load_done<=1'b0;hfilt_done<=1'b0;hx<=0;
   pair_cached_ok<=1'b0;use_pair_hi<=1'b0;pair_cached_row<=9'd0;
   base<=PAL_MODE?10'd2:10'd16;phase<=PAL_MODE?8'd166:8'd11;source_good<=0;
   retire_pend<=1'b0;retire_row_r<=8'd0;
   event_valid<=0;event_data<=0;event_overflow<=0;row_underflows<=0;frames_repeated<=0;signal_lost<=1;video_pixel_flags<=0;
   for(integer s=0;s<4;s++)begin grant_epoch[s]<=0;grant_row[s]<=9'd0;row_tag[s]<=10'd0;end
   row_tag[4]<=10'd0;
  end else begin
   event_valid<=0;
   if(event_valid&&!event_ready)event_overflow<=1;
   if(command_valid)begin
    if(command[79])begin pending<=1;pending_epoch<=command[78:71];pending_field<=command[70:7];pending_parity<=command[6];pending_weave<=command[5];end
    else begin
     grant_present[command[2:1]]<=1;grant_good[command[2:1]]<=command[0];grant_epoch[command[2:1]]<=command[78:71];
     grant_row[command[2:1]]<={PAL_MODE?command[20]:1'b0,command[10:3]};
     pending_zoom_mode<=(command[19:18]<=2'd2)?command[19:18]:2'd0;
     pending_zoom_vstart<=(PAL_MODE && command[17:16]==2'b11) ? {5'b11000, command[12:11]} :
                          ((command[17:11]<=ZOOM_VSTART_MAX) ? command[17:11] : ZOOM_VSTART_DEF);
    end
   end
   if(h==ht_cur-12'd1)begin
    h<=0;v<=(v==vt_cur-10'd1)?10'd0:(v+10'd1);
    if(v==vt_cur-10'd1)begin
     ybase<=crop_v ? ($signed({1'b0,z_vstart_px})-11'sd1) : -11'sd1;
     yphase<=3'd0;
    end else if(!eff_sd && v<720)begin
     ybase<=next_ybase;
     if (PAL_MODE) yphase <= (yphase == 3'd4) ? 3'd0 : (yphase + 3'd1);
     else          yphase <= crop_v ? (yphase == 3'd0 ? 3'd1 : 3'd0) : (yphase == 3'd2 ? 3'd0 : (yphase + 3'd1));
    end
   end else h<=h+12'd1;
   if (at_adopt_top)      raster_parity <= 1'b0;
   else if (at_adopt_bot) raster_parity <= 1'b1;
   if(req_now)begin event_valid<=1;event_data<={2'b00,6'd0,eff_576i,req_bot_576i,8'd0};end
   if((eff_sd ? (h==12'd0 && in_active_sd) : (h==(wide_h?12'd0:12'd160) && v<10'd720)) && active && visible && !rows_ok)begin
    if(row_underflows!=32'hffffffff)row_underflows<=row_underflows+1'b1;
    video_pixel_flags[0]<=1;
   end
   if(cache_read&&!cache_valid&&load_x!=0)video_pixel_flags[1]<=1;
   if(vdone&&!vpixel[25])video_pixel_flags[2]<=1;
   if(load_active)begin
    if(load_x==10'(WIDTH-1)) load_active<=1'b0;
    else                     load_x<=load_x+10'd1;
   end
   if(pre_de)begin
    loaded_x <= pre_x + 10'd1;
    if(pre_x == 10'(WIDTH-1)) begin
     load_done <= 1'b1;
     if (PAL_MODE && !eff_576i && !make_row[0]) begin
      pair_cached_ok  <= 1'b1;
      pair_cached_row <= make_pair;
     end
    end
   end
   if(hdone && (hx_pipe[3] == hx_last)) hfilt_done <= 1'b1;
   if(at_adopt)begin
    if(adopt)begin
     logic next_sd, next_576i, next_raw;
     logic [6:0] next_vs;
     // Switch 720p50 <-> 576p50 <-> 576i50 cleanly ONLY on full frame boundaries (at_adopt_top).
     next_sd   = at_adopt_top ? pend_sd_576    : eff_sd;
     next_576i = at_adopt_top ? pend_scan_576i : eff_576i;
     next_raw  = at_adopt_top ? pend_raw_4fsc  : eff_raw;
     next_vs   = next_sd ? {5'b11000, next_raw, next_576i}
                         : ((pending_zoom_vstart <= ZOOM_VSTART_MAX) ? pending_zoom_vstart : ZOOM_VSTART_DEF);
     sd_576_f      <= next_sd;
     scan_576i_f   <= next_576i;
     raw_4fsc_f    <= next_raw;
     zoom_mode_f   <= next_sd ? ((pending_zoom_mode == 2'd2) ? 2'd2 : 2'd0) : pending_zoom_mode;
     zoom_vstart_f <= next_vs;
     zoom_applied  <= {next_sd ? ((pending_zoom_mode == 2'd2) ? 2'd2 : 2'd0) : pending_zoom_mode, next_vs};
     if (PAL_MODE && (next_sd != eff_sd)) v <= next_sd ? ADOPT_SD_V : ADOPT_V;
     active<=1'b1;
     visible<=(!have_field||pending_field!=field_id||age+1<STALE_FRAMES);
     signal_lost<=!(!have_field||pending_field!=field_id||age+1<STALE_FRAMES);
     row_valid<=0;state<=IDLE;load_active<=1'b0;load_done<=1'b0;hfilt_done<=1'b0;loaded_x<=10'd0;retire_pend<=1'b0;
     pair_cached_ok<=1'b0;use_pair_hi<=1'b0;
     pending<=0;epoch<=pending_epoch;field_id<=pending_field;parity<=pending_parity;weave<=pending_weave;have_field<=1;
     if(!have_field||pending_field!=field_id)age<=0;
     else begin if(age<STALE_FRAMES)age<=age+1'b1;if(frames_repeated!=32'hffffffff)frames_repeated<=frames_repeated+1'b1;end
     make_row<=next_sd ? 10'd0 : pend_row_start;
     event_valid<=1;event_data<={2'b01,pending_epoch,8'd0};
    end else if(!active||make_row>=make_row_end)begin
     logic next_sd_i, next_576i_i, next_raw_i;
     next_sd_i   = PAL_MODE ? (at_adopt_top ? idle_sd_pix : eff_sd) : 1'b0;
     next_576i_i = PAL_MODE ? (at_adopt_top ? (idle_sd_pix && idle_576i_pix) : eff_576i) : 1'b0;
     next_raw_i  = PAL_MODE ? (at_adopt_top ? (idle_sd_pix && idle_raw_pix)  : eff_raw)  : 1'b0;
     if (PAL_MODE && at_adopt_top) begin
      sd_576_f    <= next_sd_i;
      scan_576i_f <= next_576i_i;
      raw_4fsc_f  <= next_raw_i;
      if (next_sd_i) begin
       zoom_mode_f   <= idle_wide_pix ? 2'd2 : 2'd0;
       zoom_vstart_f <= {5'b11000, next_raw_i, next_576i_i};
       zoom_applied  <= {idle_wide_pix ? 2'd2 : 2'd0, 5'b11000, next_raw_i, next_576i_i};
      end else if (eff_sd) begin
       zoom_mode_f   <= idle_wide_pix ? 2'd2 : 2'd0;
       zoom_vstart_f <= ZOOM_VSTART_DEF;
       zoom_applied  <= {idle_wide_pix ? 2'd2 : 2'd0, ZOOM_VSTART_DEF};
      end
      if (next_sd_i != eff_sd) v <= next_sd_i ? ADOPT_SD_V : ADOPT_V;
     end
     active<=1'b0;visible<=1'b0;signal_lost<=1'b1;
     row_valid<=0;
     make_row<=next_sd_i ? (next_576i_i ? 10'd288 : 10'd576) : make_row_end;
     state<=IDLE;load_active<=1'b0;load_done<=1'b0;hfilt_done<=1'b0;loaded_x<=10'd0;retire_pend<=1'b0;
     pair_cached_ok<=1'b0;use_pair_hi<=1'b0;
    end else begin
     // Keep active=1 while tail rows finish retiring so neural_memory_output never deadlocks.
     visible<=1'b0;
    end
   end else begin
    if(retire_pend&&!req_now&&event_ready)begin
     event_valid<=1'b1;event_data<={2'b10,epoch,retire_row_r};retire_pend<=1'b0;
    end
    case(state)
     IDLE:if(active&&make_row<make_row_end&&row_match&&!event_overflow&&!retire_pend)begin
      if(skip_row)begin
       if(!req_now&&event_ready)begin
        if(make_retire)begin event_valid<=1;event_data<={2'b10,epoch,make_pair[7:0]};end
        make_row<=make_row+1'b1;
       end
      end else if(space)begin
       state<=FILTER;hfilt_done<=1'b0;load_x<=10'd0;
       if (PAL_MODE && !eff_576i && make_row[0] && pair_cached_ok && (pair_cached_row == make_pair)) begin
        use_pair_hi<=1'b1;load_active<=1'b0;load_done<=1'b1;loaded_x<=10'(WIDTH);
       end else begin
        use_pair_hi<=1'b0;load_active<=1'b1;load_done<=1'b0;loaded_x<=10'd0;
       end
       hx<=(eff_sd && !eff_raw) ? 11'd8 : 11'd0;
       base <= eff_sd ? (eff_raw ? 10'd104 : 10'd1) : (PAL_MODE ? 10'd2 : 10'd16);
       phase <= eff_sd ? (eff_raw ? 8'd0 : 8'd127) : (PAL_MODE ? (wide_h ? 8'd135 : 8'd166) : (wide_h ? 8'd28 : 8'd11));
       source_good<=grant_good[make_slot];
      end
     end
     FILTER:if(can_filter)begin
      if(hx==hx_last)state<=FINISH;else begin
       hx<=hx+11'd1;
       if (eff_raw) begin
        base <= base + 10'd1;
       end else if (eff_sd) begin
        if (phase >= 8'd174) begin phase <= phase - 8'd174; base <= base + 10'd2; end
        else                 begin phase <= phase + 8'd80;  base <= base + 10'd1; end
       end else if (PAL_MODE) begin
        if(wide_h)begin
         if(phase>=8'd71)begin phase<=phase-8'd71;base<=base+10'd1;end else phase<=phase+8'd183;
        end else begin
         if(phase>=8'd10)begin phase<=phase-8'd10;base<=base+10'd1;end else phase<=phase+8'd244;
        end
       end else if(wide_h)begin
        if(phase>=8'd71)begin phase<=phase-8'd71;base<=base+10'd1;end else phase<=phase+8'd105;
       end else begin
        if(phase>=8'd9)begin phase<=phase-8'd9;base<=base+10'd1;end else phase<=phase+8'd35;
       end
      end
     end
     FINISH:if((hfilt_done || (hdone && (hx_pipe[3] == hx_last))) && load_done)begin
      hfilt_done<=1'b0;use_pair_hi<=1'b0;
      row_tag[mod5_10(make_row)]<=make_row;row_valid[mod5_10(make_row)]<=1;
      if(make_retire)begin
       pair_cached_ok<=1'b0;
       if(!req_now&&event_ready&&!retire_pend)begin
        event_valid<=1;event_data<={2'b10,epoch,make_pair[7:0]};
       end else begin
        retire_pend<=1'b1;retire_row_r<=make_pair[7:0];
       end
      end
      make_row<=make_row+1'b1;state<=IDLE;
     end
     default:state<=IDLE;
    endcase
   end
  end
 end
endmodule
