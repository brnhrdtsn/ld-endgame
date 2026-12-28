// Web-toggleable HPS-driven text On-Screen Display (OSD) + idle screen on 74.17 MHz pixel_clk.
// Status OSD layout: 3 rows (rows 0..2) x 60 columns of 8x16 bitmap glyphs scaled 2x2
// (16x32 px/char = 960x96 px), positioned at (OSD_X0=160, OSD_Y0=20) aligned to 4:3 inside 1280x720.
// Idle screen (when ENABLE_IDLE_TEXT=1 and signal_lost persists for LOST_FRAMES):
// blanks active video to limited-range black and displays in the top-right corner:
//   Line 1 (IDLE_X0=1088, IDLE_Y0=24):     "ld-endgame" (white)
//   Line 2 (IDLE_SUB_X0=928, IDLE_SUB_Y0=64):
//     - Before HPS populates char_ram row 3: "Booting..." (amber, right-aligned at 1088..1247)
//     - After HPS populates char_ram row 3:  char_ram row 3 cols 0..19 (e.g. "198.51.100.42:8080")
// Reuses the same M20K font ROM + char RAM (0 extra M20Ks, 0 DSPs, 0 CSR protocol changes).
//
// Resources: 2 M20Ks (1 dual-clock 256x10 char RAM + 1 1536x8 font ROM), 0 DSPs, ~110 ALMs.
// Latency: 3 pixel clocks applied equally to RGB, DE, HSYNC, VSYNC, frame_start, and idle_active.
// When disabled (and not idle), input pixels pass through bit-for-bit untouched.
//
// CSR protocol (Avalon-MM word 25 / byte offset 100, bus_clk domain):
//   Control write: writedata[31:16] == 16'h4F53 ("OS") ->
//                  osd_en_bus <= writedata[0],
//                  cc_en_bus <= writedata[1],
//                  edge_mask_bus <= writedata[3:2] (0=Off, 1=Subtle, 2=Standard, 3=Wide)
//   Cell write:    writedata[31:20] == 12'h4F4 ("O4") ->
//                  char_ram[{row[2:0], col[5:0]}] <= {bg_en, fg_color[1:0], ascii[6:0]}
//                  where addr = writedata[18:10] (rows 0..2 status OSD, row 3 idle IP,
//                  rows 4..7 bottom 4x32 CEA-608 closed captions), cell = writedata[9:0].
//                  Writing row 3, col IDLE_SUB_COLS-1 atomically latches hps_ready_bus <= 1.
//   Readback:      {16'h4F53, 8'd0, edge_mask_applied[1:0], cc_applied_bus,
//                   edge_mask_bus[1:0], cc_en_bus, osd_applied_bus, osd_en_bus}
module video_text_osd #(
 parameter integer OSD_X0 = 160,
 parameter integer OSD_Y0 = 20,
 parameter integer OSD_COLS = 60,
 parameter integer OSD_ROWS = 3,
 parameter integer CC_X0 = 384,
 parameter integer CC_Y0 = 548,
 parameter integer CC_COLS = 32,
 parameter integer CC_ROWS = 4,
 parameter bit LIMITED_RANGE = 1'b1,
 parameter bit ENABLE_IDLE_TEXT = 1'b0,
 parameter integer LOST_FRAMES = 30,
 parameter integer IDLE_X0 = 1088,
 parameter integer IDLE_Y0 = 24,
 parameter integer IDLE_SUB_X0 = 928,
 parameter integer IDLE_SUB_Y0 = 64,
 parameter integer IDLE_SUB_COLS = 20,
 parameter bit DIRECT_480 = 1'b0
)(
 input wire bus_clk, bus_reset,
 input wire csr_read, csr_write,
 input wire [31:0] csr_writedata,
 input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,

 input wire pixel_clk, pixel_reset,
 input wire signal_lost = 1'b0,
 input wire zoom_wide = 1'b0,
 input wire scan_480i = 1'b0,
 input wire field_parity = 1'b0,
 input wire sd_576 = 1'b0,
 input wire [23:0] rgb,
 input wire de, hsync_n, vsync_n, frame_start,
 output logic [23:0] out_rgb,
 output logic out_de, out_hsync_n, out_vsync_n, out_frame_start,
 output logic idle_active
);
 localparam integer OSD_W = OSD_COLS * 16;          // 960 px
 localparam integer OSD_H = OSD_ROWS * 32;          // 96 px (rows 0..2)
 localparam integer CC_W  = CC_COLS * 16;           // 512 px
 localparam integer CC_H  = CC_ROWS * 32;           // 128 px (rows 4..7)
 localparam integer IDLE_CHARS = 10;                // "ld-endgame" / "Booting..."
 localparam integer IDLE_W = IDLE_CHARS * 16;       // 160 px
 localparam integer IDLE_H = 32;                    // 32 px
 localparam integer IDLE_SUB_W = IDLE_SUB_COLS * 16; // 320 px (20 chars)
 localparam logic [8:0] READY_COMMIT_ADDR = {3'd3, 6'(IDLE_SUB_COLS - 1)};

 // -------------------------------------------------------------------------
 // 1. Bus-domain CSR (100 MHz hps_clk) + safe 1-bit CDC into/from pixel_clk
 // -------------------------------------------------------------------------
 logic osd_en_bus, cc_en_bus, hps_ready_bus;
 logic [1:0] edge_mask_bus, edge_mask_gray_bus;
 wire osd_en_pix, osd_applied_bus, cc_en_pix, cc_applied_bus, hps_ready_pix, zoom_wide_pix;
 wire [1:0] edge_mask_gray_pix, edge_mask_gray_applied_bus;
 wire [1:0] edge_mask_pix, edge_mask_applied_bus;
 logic osd_en_frame, cc_en_frame, hps_ready_frame, zoom_wide_frame, scan_480i_frame, parity_frame, sd_576_frame;
 logic [1:0] edge_mask_frame, edge_mask_gray_frame;

 wire full_write = csr_write && !csr_read && (csr_byteenable == 4'hF);
 wire ctrl_write = full_write && (csr_writedata[31:16] == 16'h4F53);
 wire cell_write = full_write && (csr_writedata[31:20] == 12'h4F4);

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   osd_en_bus <= 1'b0;
   cc_en_bus <= 1'b0;
   edge_mask_bus <= 2'd0;
   edge_mask_gray_bus <= 2'd0;
   hps_ready_bus <= 1'b0;
  end else begin
   if (ctrl_write) begin
    osd_en_bus         <= csr_writedata[0];
    cc_en_bus          <= csr_writedata[1];
    edge_mask_bus      <= csr_writedata[3:2];
    edge_mask_gray_bus <= {csr_writedata[3], csr_writedata[3] ^ csr_writedata[2]};
   end
   if (ENABLE_IDLE_TEXT && cell_write && (csr_writedata[18:10] == READY_COMMIT_ADDR))
    hps_ready_bus <= 1'b1;
  end
 end

 assign csr_readdata = {16'h4F53, 8'd0, edge_mask_applied_bus, cc_applied_bus,
                        edge_mask_bus, cc_en_bus, osd_applied_bus, osd_en_bus};

 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) en_cdc (
  .clk(pixel_clk), .async_in(osd_en_bus), .sync_out(osd_en_pix)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) app_cdc (
  .clk(bus_clk), .async_in(osd_en_frame), .sync_out(osd_applied_bus)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) cc_en_cdc (
  .clk(pixel_clk), .async_in(cc_en_bus), .sync_out(cc_en_pix)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) cc_app_cdc (
  .clk(bus_clk), .async_in(cc_en_frame), .sync_out(cc_applied_bus)
 );
 for (genvar m = 0; m < 2; m++) begin : mask_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) m_req_cdc (
   .clk(pixel_clk), .async_in(edge_mask_gray_bus[m]), .sync_out(edge_mask_gray_pix[m])
  );
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) m_app_cdc (
   .clk(bus_clk), .async_in(edge_mask_gray_frame[m]), .sync_out(edge_mask_gray_applied_bus[m])
  );
 end
 assign edge_mask_pix         = {edge_mask_gray_pix[1],         edge_mask_gray_pix[1]         ^ edge_mask_gray_pix[0]};
 assign edge_mask_applied_bus = {edge_mask_gray_applied_bus[1], edge_mask_gray_applied_bus[1] ^ edge_mask_gray_applied_bus[0]};
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) zw_cdc (
  .clk(pixel_clk), .async_in(zoom_wide), .sync_out(zoom_wide_pix)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) ready_cdc (
  .clk(pixel_clk), .async_in(hps_ready_bus), .sync_out(hps_ready_pix)
 );

 // -------------------------------------------------------------------------
 // 2. Pixel-domain active raster counter (0..1279, 0..719) & frame-locked enable/idle
 // -------------------------------------------------------------------------
 logic [10:0] cur_x, cur_y;
 logic prev_de;
 logic idle_r;
 logic [$clog2(LOST_FRAMES+1)-1:0] lost_count;
 wire [10:0] px_x = frame_start ? 11'd0 : cur_x;
 wire [10:0] px_y = frame_start ? 11'd0 : cur_y;
 wire osd_en_now    = frame_start ? osd_en_pix : osd_en_frame;
 wire cc_en_now     = frame_start ? cc_en_pix : cc_en_frame;
 wire [1:0] mask_now = frame_start ? edge_mask_pix : edge_mask_frame;
 wire wide_now      = frame_start ? zoom_wide_pix : zoom_wide_frame;
 wire sd_576_now    = DIRECT_480 ? 1'b0 : (frame_start ? sd_576 : sd_576_frame);
 wire eff_sd_now    = DIRECT_480 || sd_576_now;
 wire scan_480i_now = eff_sd_now ? (frame_start ? scan_480i : scan_480i_frame) : 1'b0;
 wire parity_now    = eff_sd_now ? (frame_start ? field_parity : parity_frame) : 1'b0;
 wire hps_ready_now = ENABLE_IDLE_TEXT ? (frame_start ? hps_ready_pix : hps_ready_frame) : 1'b0;
 wire choose_idle   = ENABLE_IDLE_TEXT ? (frame_start ?
                       (signal_lost ? (idle_r || (lost_count >= LOST_FRAMES - 1)) : 1'b0) : idle_r) : 1'b0;

 // Normalized 720x480 coordinates when DIRECT_480=1:
 //   - mask_y uses true interlaced scanline {px_y[8:0], parity_now} so overscan edge-masking
 //     crops exact even+odd lines at top/bottom.
 //   - norm_y uses field-paired {px_y[8:0], 1'b0} in 480i so BOTH Top and Bottom fields render
 //     all 16 font rows (16 lines/field = 32 frame lines, matching Pioneer LD OSDs & NTSC CEA-608
 //     with zero missing 1-px horizontal strokes and zero 30 Hz CRT interline twitter).
 localparam integer SD_OSD_X0      = 32;
 localparam integer SD_OSD_Y0      = 16;
 localparam integer SD_OSD_W       = OSD_COLS * 10;       // 600 px (10x32 field-paired glyphs)
 localparam integer SD_OSD_H       = OSD_ROWS * 32;       // 96 px (16 lines/field in 480i)
 localparam integer SD_CC_X0       = 104;
 localparam integer SD_CC_Y0       = 320;
 localparam integer SD_CC_W        = CC_COLS * 16;        // 512 px (16x32 field-paired glyphs)
 localparam integer SD_CC_H        = CC_ROWS * 32;        // 128 px (16 lines/field in 480i)
 localparam integer SD_IDLE_X0     = 588;
 localparam integer SD_IDLE_Y0     = 20;
 localparam integer SD_IDLE_W      = IDLE_CHARS * 10;     // 100 px (right edge = 688)
 localparam integer SD_IDLE_H      = 32;                  // 32 px (16 lines/field in 480i)
 localparam integer SD_IDLE_SUB_X0 = 488;
 localparam integer SD_IDLE_SUB_Y0 = 56;
 localparam integer SD_IDLE_SUB_W  = IDLE_SUB_COLS * 10;  // 200 px (right edge = 688)

 wire [10:0] norm_x = eff_sd_now ? (scan_480i_now ? {1'b0, px_x[10:1]} : px_x) : px_x;
 wire [10:0] mask_y = eff_sd_now ? (scan_480i_now ? {1'b0, px_y[8:0], parity_now} : px_y) : px_y;
 wire [10:0] norm_y = eff_sd_now ? (scan_480i_now ? {1'b0, px_y[8:0], 1'b0}       : px_y) : px_y;

 // Clean configurable overscan edge masking (applied to active picture before OSD/CC overlay):
 //   720p:    mode 1: 6 V / 8 H; mode 2: 12 V / 16 H; mode 3: 18 V / 24 H
 //   480/576: mode 1: 4 V / 6 H; mode 2:  8 V / 12 H; mode 3: 12 V / 18 H (in normalized 720x480/576)
 wire [4:0] mask_vy = eff_sd_now
                      ? ((mask_now == 2'd1) ? 5'd4 : (mask_now == 2'd2) ? 5'd8  : (mask_now == 2'd3) ? 5'd12 : 5'd0)
                      : ((mask_now == 2'd1) ? 5'd6 : (mask_now == 2'd2) ? 5'd12 : (mask_now == 2'd3) ? 5'd18 : 5'd0);
 wire [4:0] mask_hx = eff_sd_now
                      ? ((mask_now == 2'd1) ? 5'd6 : (mask_now == 2'd2) ? 5'd12 : (mask_now == 2'd3) ? 5'd18 : 5'd0)
                      : ((mask_now == 2'd1) ? 5'd8 : (mask_now == 2'd2) ? 5'd16 : (mask_now == 2'd3) ? 5'd24 : 5'd0);
 wire [10:0] pic_x_lo = eff_sd_now ? 11'd0   : (wide_now ? 11'd0    : 11'd160);
 wire [10:0] pic_x_hi = eff_sd_now ? 11'd720 : (wide_now ? 11'd1280 : 11'd1120);
 wire [10:0] pic_y_hi = DIRECT_480 ? 11'd480 : (sd_576_now ? 11'd576 : 11'd720);
 wire edge_masked_0 = (mask_now != 2'd0) && de &&
                      ((mask_y < {6'd0, mask_vy}) || (mask_y >= (pic_y_hi - {6'd0, mask_vy})) ||
                       (norm_x < (pic_x_lo + {6'd0, mask_hx})) || (norm_x >= (pic_x_hi - {6'd0, mask_hx})));

 wire [10:0] eff_osd_x0      = eff_sd_now ? 11'(SD_OSD_X0)      : 11'(OSD_X0);
 wire [10:0] eff_osd_y0      = eff_sd_now ? 11'(SD_OSD_Y0)      : 11'(OSD_Y0);
 wire [10:0] eff_osd_w       = eff_sd_now ? 11'(SD_OSD_W)       : 11'(OSD_W);
 wire [10:0] eff_osd_h       = eff_sd_now ? 11'(SD_OSD_H)       : 11'(OSD_H);
 wire [10:0] eff_cc_x0       = eff_sd_now ? 11'(SD_CC_X0)       : 11'(CC_X0);
 wire [10:0] eff_cc_y0       = DIRECT_480 ? 11'(SD_CC_Y0)       : (sd_576_now ? 11'd416 : 11'(CC_Y0));
 wire [10:0] eff_cc_w        = eff_sd_now ? 11'(SD_CC_W)        : 11'(CC_W);
 wire [10:0] eff_cc_h        = eff_sd_now ? 11'(SD_CC_H)        : 11'(CC_H);
 wire [10:0] eff_idle_x0     = eff_sd_now ? 11'(SD_IDLE_X0)     : 11'(IDLE_X0);
 wire [10:0] eff_idle_y0     = eff_sd_now ? 11'(SD_IDLE_Y0)     : 11'(IDLE_Y0);
 wire [10:0] eff_idle_w      = eff_sd_now ? 11'(SD_IDLE_W)      : 11'(IDLE_W);
 wire [10:0] eff_idle_h      = eff_sd_now ? 11'(SD_IDLE_H)      : 11'(IDLE_H);
 wire [10:0] eff_idle_sub_x0 = eff_sd_now ? 11'(SD_IDLE_SUB_X0) : 11'(IDLE_SUB_X0);
 wire [10:0] eff_idle_sub_y0 = eff_sd_now ? 11'(SD_IDLE_SUB_Y0) : 11'(IDLE_SUB_Y0);
 wire [10:0] eff_idle_sub_w  = eff_sd_now ? 11'(SD_IDLE_SUB_W)  : 11'(IDLE_SUB_W);

 wire in_osd_0 = osd_en_now && !choose_idle && de &&
                 (norm_x >= eff_osd_x0) && (norm_x < (eff_osd_x0 + eff_osd_w)) &&
                 (norm_y >= eff_osd_y0) && (norm_y < (eff_osd_y0 + eff_osd_h));
 wire in_cc_0  = cc_en_now && !choose_idle && de &&
                 (norm_x >= eff_cc_x0) && (norm_x < (eff_cc_x0 + eff_cc_w)) &&
                 (norm_y >= eff_cc_y0) && (norm_y < (eff_cc_y0 + eff_cc_h));
 wire in_box_0 = in_osd_0 || in_cc_0;
 wire [10:0] x_rel_0 = in_cc_0 ? (norm_x - eff_cc_x0) : (norm_x - eff_osd_x0);
 wire [10:0] y_rel_0 = in_cc_0 ? (norm_y - eff_cc_y0) : (norm_y - eff_osd_y0);

 wire in_idle_title_0 = choose_idle && de &&
                        (norm_x >= eff_idle_x0) && (norm_x < (eff_idle_x0 + eff_idle_w)) &&
                        (norm_y >= eff_idle_y0) && (norm_y < (eff_idle_y0 + eff_idle_h));
 wire in_idle_boot_0  = choose_idle && !hps_ready_now && de &&
                        (norm_x >= eff_idle_x0) && (norm_x < (eff_idle_x0 + eff_idle_w)) &&
                        (norm_y >= eff_idle_sub_y0) && (norm_y < (eff_idle_sub_y0 + eff_idle_h));
 wire in_idle_sub_0   = choose_idle && hps_ready_now && de &&
                        (norm_x >= eff_idle_sub_x0) && (norm_x < (eff_idle_sub_x0 + eff_idle_sub_w)) &&
                        (norm_y >= eff_idle_sub_y0) && (norm_y < (eff_idle_sub_y0 + eff_idle_h));
 wire [10:0] idle_x_rel_0     = norm_x - eff_idle_x0;
 wire [10:0] idle_y_rel_0     = norm_y - eff_idle_y0;
 wire [10:0] idle_sub_x_rel_0 = norm_x - eff_idle_sub_x0;
 wire [10:0] idle_sub_y_rel_0 = norm_y - eff_idle_sub_y0;

 // Shared exact /10 and %10 for DIRECT_480 10-px-wide cells (x in 0..599; 205/2048 exact for 0..1019, 0 DSPs):
 wire [9:0]  x10_in_0  = (in_idle_title_0 || in_idle_boot_0) ? idle_x_rel_0[9:0] :
                         (in_idle_sub_0 ? idle_sub_x_rel_0[9:0] : x_rel_0[9:0]);
 wire [17:0] x10_mul_0 = ({1'b0, x10_in_0, 7'd0}) + ({2'd0, x10_in_0, 6'd0}) +
                         ({5'd0, x10_in_0, 3'd0}) + ({6'd0, x10_in_0, 2'd0}) +
                         {8'd0, x10_in_0};
 wire [5:0]  col10_0     = x10_mul_0[16:11];
 wire [9:0]  col10_x10_0 = ({1'b0, col10_0, 3'd0}) + ({3'd0, col10_0, 1'b0});
 wire [3:0]  sub10_0     = 4'(x10_in_0 - col10_x10_0);

 function automatic logic [2:0] map10_col(input logic [3:0] s);
  case (s)
   4'd0:    return 3'd0;
   4'd1:    return 3'd1;
   4'd2:    return 3'd2;
   4'd3:    return 3'd3;
   4'd4:    return 3'd3;
   4'd5:    return 3'd4;
   4'd6:    return 3'd5;
   4'd7:    return 3'd6;
   default: return 3'd7;
  endcase
 endfunction

 wire [8:0] char_rd_addr = eff_sd_now
  ? (in_idle_sub_0 ? {3'd3, col10_0} :
     in_cc_0       ? {1'b1, y_rel_0[6:5], 1'b0, x_rel_0[8:4]} :
                     {1'b0, y_rel_0[6:5], col10_0})
  : (in_idle_sub_0 ? {3'd3, idle_sub_x_rel_0[9:4]} :
     in_cc_0       ? {1'b1, y_rel_0[6:5], 1'b0, x_rel_0[8:4]} :
                     {1'b0, y_rel_0[6:5], x_rel_0[9:4]});

 // -------------------------------------------------------------------------
 // 3. M20K #1: Dual-clock 512x10 character cell RAM (bus_clk -> pixel_clk, still 1 M20K!)
 //    Word format: [9]=bg_en, [8:7]=fg_color, [6:0]=ascii
 // -------------------------------------------------------------------------
 wire [9:0] char_q_1;
 altsyncram #(
  .operation_mode("DUAL_PORT"),
  .ram_block_type("M20K"),
  .intended_device_family("Agilex 5"),
  .width_a(10), .widthad_a(9), .numwords_a(512),
  .width_b(10), .widthad_b(9), .numwords_b(512),
  .width_byteena_a(1), .width_byteena_b(1),
  .address_reg_b("CLOCK1"),
  .outdata_reg_b("UNREGISTERED"),
  .read_during_write_mode_mixed_ports("DONT_CARE"),
  .power_up_uninitialized("TRUE")
 ) char_ram (
  .clock0(bus_clk), .clock1(pixel_clk),
  .clocken0(1'b1), .clocken1(1'b1), .clocken2(1'b1), .clocken3(1'b1),
  .aclr0(1'b0), .aclr1(1'b0),
  .address_a(csr_writedata[18:10]), .address_b(char_rd_addr),
  .addressstall_a(1'b0), .addressstall_b(1'b0),
  .data_a(csr_writedata[9:0]), .data_b(10'd0),
  .wren_a(cell_write && !bus_reset), .wren_b(1'b0),
  .rden_a(1'b1), .rden_b(1'b1),
  .byteena_a(1'b1), .byteena_b(1'b1),
  .q_a(), .q_b(char_q_1), .eccstatus()
 );

 // -------------------------------------------------------------------------
 // 4. M20K #2: 1536x8 bitmap font ROM (96 printable ASCII 0x20..0x7F x 16 rows)
 // -------------------------------------------------------------------------
 (* ramstyle = "M20K" *) logic [7:0] font_rom [0:1535];
 initial $readmemh("osd_font_8x16.hex", font_rom);

 // Stage 1/2 pipeline registers (aligned with char_q_1 and font_byte_2)
 logic [23:0] rgb_1, rgb_2;
 logic [3:0]  flags_1, flags_2; // {frame_start, vsync_n, hsync_n, de}
 logic        in_box_1, in_box_2;
 logic        idle_1, idle_2;
 logic        in_idle_title_1, in_idle_boot_1, in_idle_sub_1;
 logic        in_idle_text_2;
 logic [3:0]  idle_col_1;
 logic [3:0]  glyph_row_1;
 logic [2:0]  px_col_1, px_col_2;
 logic        shadow_ok_1, shadow_ok_2;
 logic        bg_en_2;
 logic [1:0]  fg_color_2;
 logic [7:0]  font_byte_2;

 function automatic logic [6:0] idle_title_char(input logic [3:0] idx);
  case (idx)
   4'd0:    return 7'h6C; // 'l'
   4'd1:    return 7'h64; // 'd'
   4'd2:    return 7'h2D; // '-'
   4'd3:    return 7'h65; // 'e'
   4'd4:    return 7'h6E; // 'n'
   4'd5:    return 7'h64; // 'd'
   4'd6:    return 7'h67; // 'g'
   4'd7:    return 7'h61; // 'a'
   4'd8:    return 7'h6D; // 'm'
   4'd9:    return 7'h65; // 'e'
   default: return 7'h20; // ' '
  endcase
 endfunction

 function automatic logic [6:0] idle_boot_char(input logic [3:0] idx);
  case (idx)
   4'd0:    return 7'h42; // 'B'
   4'd1:    return 7'h6F; // 'o'
   4'd2:    return 7'h6F; // 'o'
   4'd3:    return 7'h74; // 't'
   4'd4:    return 7'h69; // 'i'
   4'd5:    return 7'h6E; // 'n'
   4'd6:    return 7'h67; // 'g'
   4'd7:    return 7'h2E; // '.'
   4'd8:    return 7'h2E; // '.'
   4'd9:    return 7'h2E; // '.'
   default: return 7'h20; // ' '
  endcase
 endfunction

 wire [6:0] active_ascii_1 = (ENABLE_IDLE_TEXT && in_idle_title_1) ? idle_title_char(idle_col_1) :
                             (ENABLE_IDLE_TEXT && in_idle_boot_1)  ? idle_boot_char(idle_col_1)  :
                             char_q_1[6:0];
 wire [6:0] glyph_idx_1 = (active_ascii_1 >= 7'h20) ? (active_ascii_1 - 7'h20) : 7'd0;
 wire [10:0] font_rd_addr_1 = {glyph_idx_1, glyph_row_1};

 // Keep ROM read outside reset block so Quartus infers synchronous M20K ROM.
 always_ff @(posedge pixel_clk) begin
  font_byte_2 <= font_rom[font_rd_addr_1];
 end

 // Shift-only limited-range [16..235] 25% translucency helper (0 DSPs)
 function automatic logic [7:0] dim8(input logic [7:0] c);
  if (LIMITED_RANGE)
   return (c > 8'd16) ? (8'd16 + ((c - 8'd16) >> 2)) : 8'd16;
  else
   return c >> 2;
 endfunction

 function automatic logic [23:0] palette_rgb(input logic [1:0] idx);
  case (idx)
   2'd0: return LIMITED_RANGE ? 24'hEBEBEB : 24'hFFFFFF; // Crisp white (timecode / values)
   2'd1: return LIMITED_RANGE ? 24'h4CE474 : 24'h3CF064; // Bright green (IVTC / CX)
   2'd2: return LIMITED_RANGE ? 24'hEBC040 : 24'hFFC830; // Warm amber (BWDIF / warn)
   2'd3: return LIMITED_RANGE ? 24'h60D8EB : 24'h50E0FF; // Bright cyan (labels / audio / CH)
  endcase
 endfunction

 wire [2:0] bit_pos_2 = 3'd7 - px_col_2;
 wire fg_px_2     = font_byte_2[bit_pos_2];
 wire shadow_px_2 = shadow_ok_2 && (px_col_2 != 3'd0) && font_byte_2[bit_pos_2 + 3'd1];
 wire [23:0] bg_dim_2 = {dim8(rgb_2[23:16]), dim8(rgb_2[15:8]), dim8(rgb_2[7:0])};
 wire [23:0] shadow_rgb = LIMITED_RANGE ? 24'h101010 : 24'h000000;
 wire [23:0] base_rgb_2 = (ENABLE_IDLE_TEXT && idle_2) ? shadow_rgb : rgb_2;

 always_ff @(posedge pixel_clk) begin
  if (pixel_reset) begin
   cur_x <= 11'd0; cur_y <= 11'd0; prev_de <= 1'b0;
   osd_en_frame <= 1'b0;
   cc_en_frame <= 1'b0;
   edge_mask_frame <= 2'd0;
   edge_mask_gray_frame <= 2'd0;
   zoom_wide_frame <= 1'b0;
   scan_480i_frame <= 1'b0;
   parity_frame <= 1'b0;
   sd_576_frame <= 1'b0;
   hps_ready_frame <= 1'b0;
   idle_r <= ENABLE_IDLE_TEXT;
   lost_count <= '0;
   rgb_1 <= 24'd0; rgb_2 <= 24'd0;
   flags_1 <= 4'b0110; flags_2 <= 4'b0110;
   in_box_1 <= 1'b0; in_box_2 <= 1'b0;
   idle_1 <= ENABLE_IDLE_TEXT; idle_2 <= ENABLE_IDLE_TEXT;
   in_idle_title_1 <= 1'b0; in_idle_boot_1 <= 1'b0; in_idle_sub_1 <= 1'b0;
   in_idle_text_2 <= 1'b0;
   idle_col_1 <= 4'd0;
   glyph_row_1 <= 4'd0; px_col_1 <= 3'd0; px_col_2 <= 3'd0;
   shadow_ok_1 <= 1'b1; shadow_ok_2 <= 1'b1;
   bg_en_2 <= 1'b0; fg_color_2 <= 2'd0;
   out_rgb <= 24'd0;
   {out_frame_start, out_vsync_n, out_hsync_n, out_de} <= 4'b0110;
   idle_active <= ENABLE_IDLE_TEXT;
  end else begin
   if (frame_start) begin
    osd_en_frame         <= osd_en_pix;
    cc_en_frame          <= cc_en_pix;
    edge_mask_frame      <= edge_mask_pix;
    edge_mask_gray_frame <= {edge_mask_pix[1], edge_mask_pix[1] ^ edge_mask_pix[0]};
    zoom_wide_frame      <= zoom_wide_pix;
    scan_480i_frame      <= scan_480i;
    parity_frame         <= field_parity;
    sd_576_frame         <= sd_576;
    if (ENABLE_IDLE_TEXT) begin
     hps_ready_frame <= hps_ready_pix;
     idle_r <= choose_idle;
     if (!signal_lost) lost_count <= '0;
     else if (lost_count < LOST_FRAMES) lost_count <= lost_count + 1'b1;
    end
   end

   // Active raster coordinates (frame_start is h==0 && v==0)
   if (frame_start) begin
    cur_x <= de ? 11'd1 : 11'd0;
    cur_y <= 11'd0;
    prev_de <= de;
   end else if (de) begin
    cur_x <= cur_x + 11'd1;
    prev_de <= 1'b1;
   end else if (prev_de) begin
    cur_x <= 11'd0;
    cur_y <= cur_y + 11'd1;
    prev_de <= 1'b0;
   end

   // Stage 0 -> Stage 1 (overscan edge masking applied cleanly before OSD/CC overlay)
   rgb_1           <= edge_masked_0 ? shadow_rgb : rgb;
   flags_1         <= {frame_start, vsync_n, hsync_n, de};
   in_box_1        <= in_box_0;
   idle_1          <= choose_idle;
   in_idle_title_1 <= in_idle_title_0;
   in_idle_boot_1  <= in_idle_boot_0;
   in_idle_sub_1   <= in_idle_sub_0;
   idle_col_1      <= eff_sd_now ? col10_0[3:0] : idle_x_rel_0[7:4];
   glyph_row_1     <= in_idle_title_0 ? idle_y_rel_0[4:1] :
                      ((in_idle_boot_0 || in_idle_sub_0) ? idle_sub_y_rel_0[4:1] : y_rel_0[4:1]);
   px_col_1        <= eff_sd_now
                      ? (in_cc_0 ? x_rel_0[3:1] : map10_col(sub10_0))
                      : ((in_idle_title_0 || in_idle_boot_0) ? idle_x_rel_0[3:1] :
                         (in_idle_sub_0 ? idle_sub_x_rel_0[3:1] : x_rel_0[3:1]));
   shadow_ok_1     <= eff_sd_now
                      ? (in_cc_0 ? (x_rel_0[3:1] != 3'd0) : (sub10_0 != 4'd0 && sub10_0 != 4'd4 && sub10_0 != 4'd9))
                      : 1'b1;

   // Stage 1 -> Stage 2
   rgb_2          <= rgb_1;
   flags_2        <= flags_1;
   in_box_2       <= in_box_1;
   idle_2         <= idle_1;
   in_idle_text_2 <= in_idle_title_1 || in_idle_boot_1 || in_idle_sub_1;
   px_col_2       <= px_col_1;
   shadow_ok_2    <= shadow_ok_1;
   bg_en_2        <= (ENABLE_IDLE_TEXT && (in_idle_title_1 || in_idle_boot_1 || in_idle_sub_1)) ? 1'b0 : char_q_1[9];
   fg_color_2     <= (ENABLE_IDLE_TEXT && in_idle_title_1) ? 2'd0 :
                     (ENABLE_IDLE_TEXT && in_idle_boot_1)  ? 2'd2 :
                     char_q_1[8:7];

   // Stage 2 -> Stage 3 (registered output)
   {out_frame_start, out_vsync_n, out_hsync_n, out_de} <= flags_2;
   idle_active <= ENABLE_IDLE_TEXT ? idle_2 : 1'b0;
   if (ENABLE_IDLE_TEXT && !flags_2[0]) begin
    out_rgb <= 24'd0;
   end else if (ENABLE_IDLE_TEXT && in_idle_text_2) begin
    out_rgb <= fg_px_2 ? palette_rgb(fg_color_2) : shadow_rgb;
   end else if (!in_box_2) begin
    out_rgb <= base_rgb_2;
   end else if (fg_px_2) begin
    out_rgb <= palette_rgb(fg_color_2);
   end else if (shadow_px_2) begin
    out_rgb <= shadow_rgb;
   end else if (bg_en_2) begin
    out_rgb <= (ENABLE_IDLE_TEXT && idle_2) ? shadow_rgb : bg_dim_2;
   end else begin
    out_rgb <= base_rgb_2;
   end
  end
 end
endmodule
