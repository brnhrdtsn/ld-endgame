`timescale 1ns/1ps
// Self-checking testbench for 3-mode Direct720 scaler & CSR CDC:
//   Mode 0: 4:3 Normal (960x720 pillarboxed, 480->720)
//   Mode 1: 16:9 Letterbox Zoom (1280x720 full width, 360->720 + vertical pan vstart=0..120)
//   Mode 2: 16:9 Squeeze LD / Anamorphic (1280x720 full width, 480->720 full vertical res)
//   CSR CDC: 0x5A4D write on yiq_dnr_csr -> vbi_philips_csr sel=16 readback + invalid reject.
module tb_letterbox_zoom_scaler;
 logic pixel_clk = 1'b0, core_clk = 1'b0, bus_clk = 1'b0;
 always #6.74 pixel_clk = ~pixel_clk; // ~74.17 MHz
 always #6.25 core_clk  = ~core_clk;  // 80 MHz
 always #5.00 bus_clk   = ~bus_clk;   // 100 MHz

 logic reset = 1'b1;
 logic [79:0] command = 80'd0;
 logic command_valid = 1'b0;
 wire command_take;
 wire [17:0] event_data;
 wire event_valid;
 logic cache_valid = 1'b0;
 logic [63:0] cache_data = 64'd0;
 wire cache_read;
 wire [1:0] cache_slot;
 wire [9:0] cache_x;
 wire [23:0] out_rgb;
 wire out_de, out_hsync_n, out_vsync_n, out_good, out_colour_good, out_frame_start, out_parity;
 wire [63:0] out_field;
 wire [10:0] out_x, out_y;
 wire [2:0] video_pixel_flags;
 wire [31:0] row_underflows, frames_repeated;
 wire signal_lost, event_overflow;
 logic [8:0] zoom_ctrl = 9'd60;
 wire [8:0] zoom_applied;

 // Use YCBCR10=1, PX_BITS=10 (production configuration!)
 neural_cached_raster #(
  .BOB(1), .WIDTH(800), .ROWS(240), .LIMITED_RANGE(1'b1), .PX_BITS(10), .YCBCR10(1'b1)
 ) dut (
  .pixel_clk, .reset, .film_request(1'b1), .film_mode(),
  .command, .command_valid, .command_take,
  .event_data, .event_valid, .event_ready(1'b1),
  .cache_read, .cache_slot, .cache_x, .cache_valid, .cache_data,
  .out_rgb, .out_de, .out_hsync_n, .out_vsync_n, .out_good, .out_colour_good,
  .out_frame_start, .out_parity, .out_field, .out_x, .out_y,
  .video_pixel_flags, .row_underflows, .frames_repeated,
  .signal_lost, .event_overflow,
  .zoom_ctrl, .zoom_applied
 );

 // Synthetic 480-row YCbCr10 source pattern:
 //   Rows   0.. 59: Top letterbox bar (Y=64, neutral chroma 512,512) -> dark (~29 RGB)
 //   Rows  60..419: Active 16:9 picture (Y=800, neutral chroma 512,512) -> bright (~187 RGB)
 //   Rows 420..479: Bottom letterbox bar EXCEPT rows 430..445 = white subtitle stripe (Y=940)!
 //   Horizontal active area x=16..780 carries pattern; margins dark.
 function automatic [31:0] src_pixel_ycbcr10(input int row480, input int x);
  logic [9:0] y10;
  if (x < 16 || x >= 780) y10 = 10'd64;
  else if (row480 >= 60 && row480 < 420) y10 = 10'd800;
  else if (row480 >= 430 && row480 < 446) y10 = 10'd940;
  else if (row480 >= 8 && row480 < 20) y10 = 10'd600; // top marker for Squeeze / 4:3 check
  else y10 = 10'd64;
  return {2'b11, y10, 10'd512, 10'd512};
 endfunction

 // Minimal DDR cache responder: grants 4 slots ahead, retires on event 2'b10, serves cache_read in 1 cycle!
 logic [7:0] slot_pair_row[0:3];
 logic [3:0] slot_busy;
 logic [7:0] next_grant_pair;
 logic [7:0] cur_epoch = 8'd0;
 logic [63:0] cur_fid = 64'd1;
 logic frame_live = 1'b0;
 int pairs_retired_this_frame = 0;

 // 1-cycle cache read responder (both even row 2*pair and odd row 2*pair+1 packed in 64b)
 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   cache_valid <= 1'b0;
   cache_data  <= 64'd0;
  end else begin
   cache_valid <= cache_read;
   if (cache_read) begin
    int p;
    p = int'(slot_pair_row[cache_slot]);
    // native_line = (make_row[0] == parity=0): even rows in low 32b, odd rows in high 32b
    cache_data <= {src_pixel_ycbcr10(2*p + 1, int'(cache_x)), src_pixel_ycbcr10(2*p, int'(cache_x))};
   end
  end
 end

 // Grant / retire scheduler mimicking neural_memory_output
 logic pending_hdr_send = 1'b0;
 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   command_valid <= 1'b0;
   command       <= 80'd0;
   slot_busy     <= 4'd0;
   next_grant_pair <= 8'd0;
   cur_epoch     <= 8'd0;
   cur_fid       <= 64'd1;
   frame_live    <= 1'b0;
   pending_hdr_send <= 1'b0;
   pairs_retired_this_frame <= 0;
  end else begin
   command_valid <= 1'b0;
   if (event_valid) begin
    case (event_data[17:16])
     2'b00: begin // Frame request at v=720
      cur_epoch        <= cur_epoch + 8'd1;
      cur_fid          <= cur_fid + 64'd1;
      pending_hdr_send <= 1'b1;
     end
     2'b01: begin // Adopted new epoch
      slot_busy        <= 4'd0;
      next_grant_pair  <= 8'd0;
      frame_live       <= 1'b1;
      pairs_retired_this_frame <= 0;
     end
     2'b10: begin // Retired row pair
      slot_busy[event_data[1:0]] <= 1'b0;
      pairs_retired_this_frame   <= pairs_retired_this_frame + 1;
     end
     default: ;
    endcase
   end
   if (pending_hdr_send) begin
    pending_hdr_send <= 1'b0;
    command_valid    <= 1'b1;
    // {hdr=1, epoch[7:0], fid[63:0], parity=0, weave=1, 5'd0}
    command          <= {1'b1, cur_epoch, cur_fid, 1'b0, 1'b1, 5'd0};
   end else if (frame_live && next_grant_pair < 8'd240) begin
    logic [1:0] sl;
    sl = next_grant_pair[1:0];
    if (!slot_busy[sl]) begin
     slot_busy[sl]     <= 1'b1;
     slot_pair_row[sl] <= next_grant_pair;
     command_valid     <= 1'b1;
     command           <= {1'b0, cur_epoch, 60'd0, next_grant_pair, sl, 1'b1};
     next_grant_pair   <= next_grant_pair + 8'd1;
    end
   end
  end
 end

 // Frame output probe metrics
 int pix_left_pillar, pix_right_pillar, pix_center_bright;
 int pix_top_marker, pix_bot_subtitle, pix_top_dark, pix_bot_dark;
 int good_de_pixels;
 logic measure_en = 1'b0;

 always_ff @(posedge pixel_clk) begin
  if (reset || !measure_en) begin
   pix_left_pillar   <= 0;
   pix_right_pillar  <= 0;
   pix_center_bright <= 0;
   pix_top_marker    <= 0;
   pix_bot_subtitle  <= 0;
   pix_top_dark      <= 0;
   pix_bot_dark      <= 0;
   good_de_pixels    <= 0;
  end else if (out_de) begin
   int g;
   g = int'(out_rgb[15:8]);
   if (out_good) good_de_pixels <= good_de_pixels + 1;
   // Left/right pillarbox zones (x=40 and x=1240 at mid-height y=360)
   if (out_y == 11'd360 && out_x >= 11'd20 && out_x < 11'd120 && g > 100) pix_left_pillar <= pix_left_pillar + 1;
   if (out_y == 11'd360 && out_x >= 11'd1160 && out_x < 11'd1260 && g > 100) pix_right_pillar <= pix_right_pillar + 1;
   // Center active area
   if (out_y == 11'd360 && out_x >= 11'd500 && out_x < 11'd780 && g > 140) pix_center_bright <= pix_center_bright + 1;
   // Top marker (rows 8..19 -> in 480->720 sits at y=14..28)
   if (out_y == 11'd20 && out_x == 11'd640) pix_top_marker <= g;
   // Top edge (y=10, x=640)
   if (out_y == 11'd10 && out_x == 11'd640 && g < 50) pix_top_dark <= pix_top_dark + 1;
   // Bottom edge (y=710, x=640)
   if (out_y == 11'd710 && out_x == 11'd640 && g < 50) pix_bot_dark <= pix_bot_dark + 1;
   // Bottom subtitle probe (y=676, x=640 -> when vstart=100, src_y = 100 + 338 = 438 -> bright white subtitle!)
   if (out_y == 11'd676 && out_x == 11'd640) pix_bot_subtitle <= g;
  end
 end

 // --- DUT 2: yiq_dnr_csr + vbi_philips_csr zoom CDC check ---
 logic bus_reset = 1'b1, core_reset = 1'b1;
 logic cti_write = 1'b0, vbi_read = 1'b0, vbi_write = 1'b0;
 logic [31:0] csr_wdata = 32'd0;
 wire [31:0] cti_rdata, vbi_rdata;
 wire [8:0] csr_zoom_ctrl;
 yiq_dnr_csr dut_csr (
  .bus_clk, .bus_reset, .core_clk, .core_reset,
  .read(1'b0), .write(1'b0), .writedata(csr_wdata), .byteenable(4'hF), .readdata(),
  .y_requested(), .c_requested(), .dehalo_requested(), .rf_mtf_requested(), .ire0_requested(),
  .y_applied(2'd0), .c_applied(2'd0), .dehalo_applied(2'd0), .rf_mtf_applied(1'b0), .ire0_applied(1'b0),
  .cti_read(1'b0), .cti_write, .cti_readdata(cti_rdata),
  .cti_requested(), .cti_applied(2'd0),
  .rf_eq_ctrl_bus(), .p2_ctrl_bus(), .zoom_ctrl_bus(csr_zoom_ctrl)
 );
 vbi_philips_csr dut_vbi (
  .bus_clk, .bus_reset, .core_clk, .core_reset,
  .read(vbi_read), .write(vbi_write), .writedata(csr_wdata), .byteenable(4'hF), .readdata(vbi_rdata),
  .f0_l16(24'd0), .f0_l17(24'd0), .f0_l18(24'd0),
  .f1_l16(24'd0), .f1_l17(24'd0), .f1_l18(24'd0),
  .valid_mask(6'd0), .field_seq(16'd0),
  .deint_status(24'd0), .deint_clear(),
  .rf_eq_tel_bus(138'd0), .rf_eq_req(1'b0), .fm_wb_req(1'b0), .p2_tel_bus(48'd0),
  .zoom_req(csr_zoom_ctrl), .zoom_app(csr_zoom_ctrl)
 );

 task automatic vbi_read_zoom(output logic [23:0] val);
  int g;
  @(negedge bus_clk);
  csr_wdata = 32'h56420040; // sel=16 (bit 6 = 1)
  vbi_write = 1'b1; vbi_read = 1'b0;
  @(posedge bus_clk);
  @(negedge bus_clk);
  vbi_write = 1'b0; vbi_read = 1'b1;
  g = 0;
  do begin @(posedge bus_clk); #1; g++; end while (vbi_rdata[31:24] !== 8'h56 && g < 100);
  if (vbi_rdata[31:24] !== 8'h56) $fatal(1, "FAIL vbi sel=16 timeout: %h", vbi_rdata);
  val = vbi_rdata[23:0];
  @(negedge bus_clk); vbi_read = 1'b0;
 endtask

 task automatic wait_frame(input logic [8:0] next_zoom);
  // Set zoom_ctrl before v=741 so it latches cleanly for the next frame
  zoom_ctrl = next_zoom;
  while (dut.v != 10'd745) @(posedge pixel_clk);
  measure_en = 1'b1;
  // Run through entire active raster (v=0..719) until v=721
  while (dut.v != 10'd721) @(posedge pixel_clk);
  #1;
  measure_en = 1'b0;
 endtask

 logic [23:0] zword;

 initial begin
  // ---------------------------------------------------------------------------
  // 1. CSR CDC test (0x5A4D write + sel=16 readback + invalid reject)
  // ---------------------------------------------------------------------------
  repeat (4) @(posedge bus_clk);
  @(negedge bus_clk); bus_reset = 1'b0;
  @(negedge core_clk); core_reset = 1'b0;
  repeat (10) @(posedge core_clk);
  if (csr_zoom_ctrl !== 9'd60) $fatal(1, "FAIL zoom reset value: %0d", csr_zoom_ctrl);
  // Write mode=1 (Letterbox), vstart=100 (+40 lines) -> {2'd1, 7'd100} = 9'h0E4
  @(negedge bus_clk); csr_wdata = 32'h5A4D_00E4; cti_write = 1'b1;
  @(posedge bus_clk); @(negedge bus_clk); cti_write = 1'b0;
  repeat (20) @(posedge core_clk);
  if (csr_zoom_ctrl !== 9'h0E4) $fatal(1, "FAIL zoom CSR write: got %h exp 0e4", csr_zoom_ctrl);
  if ((cti_rdata & 32'hfffffff0) !== 32'h43540000) $fatal(1, "FAIL CTI 0x4354 corrupted: %h", cti_rdata);
  vbi_read_zoom(zword);
  if (zword !== {4'hA, 2'd0, 9'h0E4, 9'h0E4}) $fatal(1, "FAIL VBI sel=16 readback: got %h", zword);
  // Write invalid mode=3 and invalid vstart=121 -> MUST be ignored!
  @(negedge bus_clk); csr_wdata = 32'h5A4D_01BC; cti_write = 1'b1; // mode=3, vstart=60
  @(posedge bus_clk); @(negedge bus_clk); csr_wdata = 32'h5A4D_00F9; // mode=1, vstart=121
  @(posedge bus_clk); @(negedge bus_clk); cti_write = 1'b0;
  repeat (20) @(posedge core_clk);
  if (csr_zoom_ctrl !== 9'h0E4) $fatal(1, "FAIL invalid zoom write was not rejected: %h", csr_zoom_ctrl);
  $display("PASS [1/5] Zoom CSR 0x5A4D CDC + VBI sel=16 readback + invalid reject verified!");

  // ---------------------------------------------------------------------------
  // 2. Raster tests: release reset and let frame 0 request arrive at v=720
  // ---------------------------------------------------------------------------
  repeat (4) @(posedge pixel_clk);
  @(negedge pixel_clk); reset = 1'b0;
  // Wait for first v=720 frame request to prime pending header
  while (dut.v != 10'd725) @(posedge pixel_clk);

  // TEST 2: Mode 0 (4:3 Normal, 960x720 pillarboxed)
  wait_frame({2'd0, 7'd60});
  if (zoom_applied !== {2'd0, 7'd60} || row_underflows != 0 || event_overflow)
   $fatal(1, "FAIL Mode 0 status: app=%h underflows=%0d ovf=%b", zoom_applied, row_underflows, event_overflow);
  if (pix_left_pillar != 0 || pix_right_pillar != 0 || pix_center_bright != 280)
   $fatal(1, "FAIL Mode 0 pillarbox/center: L=%0d R=%0d C=%0d", pix_left_pillar, pix_right_pillar, pix_center_bright);
  if (pix_top_marker < 110 || good_de_pixels != 1280 * 720)
   $fatal(1, "FAIL Mode 0 top_marker=%0d good_de=%0d", pix_top_marker, good_de_pixels);
  $display("PASS [2/5] Mode 0 (4:3 Normal): pillarboxed 960x720, top_marker=%0d, underflows=0, pairs=%0d",
           pix_top_marker, pairs_retired_this_frame);

  // TEST 3: Mode 1 (16:9 Letterbox Zoom, vstart=60 centered -> crops bars 0..59 & 420..479!)
  wait_frame({2'd1, 7'd60});
  if (zoom_applied !== {2'd1, 7'd60} || row_underflows != 0 || event_overflow)
   $fatal(1, "FAIL Mode 1 centered status: app=%h underflows=%0d ovf=%b", zoom_applied, row_underflows, event_overflow);
  if (pix_left_pillar != 100 || pix_right_pillar != 100 || pix_center_bright != 280)
   $fatal(1, "FAIL Mode 1 full-1280 check: L=%0d R=%0d C=%0d", pix_left_pillar, pix_right_pillar, pix_center_bright);
  if (pix_top_dark != 0 || pix_bot_dark != 0 || pix_bot_subtitle > 200)
   $fatal(1, "FAIL Mode 1 letterbox crop check: top_dark=%0d bot_dark=%0d sub=%0d", pix_top_dark, pix_bot_dark, pix_bot_subtitle);
  $display("PASS [3/5] Mode 1 (16:9 Letterbox centered): full 1280x720, bars cropped, underflows=0, pairs=%0d",
           pairs_retired_this_frame);

  // TEST 4: Mode 1 + Vertical Subtitle Pan (vstart=100 -> +40 lines down brings rows 430..445 subtitle into y=660..690!)
  wait_frame({2'd1, 7'd100});
  if (zoom_applied !== {2'd1, 7'd100} || row_underflows != 0 || event_overflow)
   $fatal(1, "FAIL Mode 1 vshift status: app=%h underflows=%0d ovf=%b", zoom_applied, row_underflows, event_overflow);
  if (pix_bot_subtitle < 195)
   $fatal(1, "FAIL Mode 1 vshift=+40 subtitle not visible at y=676: got %0d (exp >=195)", pix_bot_subtitle);
  $display("PASS [4/5] Mode 1 + Vertical Shift (+40 lines): subtitle stripe visible (RGB=%0d), underflows=0",
           pix_bot_subtitle);

  // TEST 5: Mode 2 (16:9 Squeeze LD / Anamorphic -> full 1280x720 AND full 480-row vertical height!)
  wait_frame({2'd2, 7'd60});
  if (zoom_applied !== {2'd2, 7'd60} || row_underflows != 0 || event_overflow)
   $fatal(1, "FAIL Mode 2 Squeeze status: app=%h underflows=%0d ovf=%b", zoom_applied, row_underflows, event_overflow);
  if (pix_left_pillar != 100 || pix_right_pillar != 100 || pix_top_marker < 110 || good_de_pixels != 1280 * 720)
   $fatal(1, "FAIL Mode 2 Squeeze geometry: L=%0d R=%0d top_marker=%0d good_de=%0d",
          pix_left_pillar, pix_right_pillar, pix_top_marker, good_de_pixels);
  $display("PASS [5/5] Mode 2 (16:9 Squeeze LD): full 1280x720 + full 480-line height (top_marker=%0d), underflows=0!",
           pix_top_marker);

  $display("PASS ALL 3-MODE SCALER (4:3 + 16:9 LETTERBOX + 16:9 SQUEEZE LD) + ZOOM CSR CHECKS!");
  $finish;
 end
endmodule
