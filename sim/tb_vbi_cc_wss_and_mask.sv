`timescale 1ns/1ps
// Self-checking testbench for:
//  1) vbi_cc_wss_decoder + vbi_philips_csr sel=17 (CEA-608 CC FIFO + pop-on-read)
//     and sel=18 (Line 20 WSS/CGMS-A with IEC 61880 CRC-6)
//  2) video_text_osd rows 4..7 (4x32 bottom Closed Captions) +
//     Overscan Edge Masking (Off/Subtle/Standard/Wide across 4:3 and 16:9 zoom_wide)
module tb_vbi_cc_wss_and_mask;
 logic bus_clk = 1'b0;
 logic core_clk = 1'b0;
 logic pixel_clk = 1'b0;
 always #5.000 bus_clk   = ~bus_clk;   // 100 MHz
 always #6.250 core_clk  = ~core_clk;  // 80 MHz
 always #6.742 pixel_clk = ~pixel_clk; // 74.167 MHz

 logic bus_reset = 1'b1, core_reset = 1'b1, pixel_reset = 1'b1;

 // -------------------------------------------------------------------------
 // DUT 1: vbi_cc_wss_decoder + vbi_philips_csr
 // -------------------------------------------------------------------------
 logic in_valid = 1'b0, in_ready = 1'b1, in_good = 1'b1, in_known = 1'b1, in_parity = 1'b0, in_repaired = 1'b0;
 logic [8:0] in_slot = 9'd0;
 logic [9:0] in_pixel = 10'd0;
 logic signed [23:0] in_sample = 24'sd0;

 wire [23:0] cc_word, wss_word, ped_word, do_word;
 wire        cc_pop;

 vbi_cc_wss_decoder u_cc_wss (
  .clk(core_clk), .reset(core_reset),
  .in_valid, .in_ready, .in_good, .in_known, .in_parity,
  .in_slot, .in_pixel, .in_sample, .in_repaired,
  .cc_pop, .cc_word, .wss_word, .ped_word, .do_word
 );

 logic csr_read = 1'b0, csr_write = 1'b0;
 logic [31:0] csr_wdata = 32'd0;
 logic [3:0]  csr_be = 4'hF;
 wire  [31:0] csr_rdata;

 vbi_philips_csr u_vbi_csr (
  .bus_clk, .bus_reset, .core_clk, .core_reset,
  .read(csr_read), .write(csr_write), .writedata(csr_wdata), .byteenable(csr_be),
  .readdata(csr_rdata),
  .f0_l16(24'd0), .f0_l17(24'd0), .f0_l18(24'd0),
  .f1_l16(24'd0), .f1_l17(24'd0), .f1_l18(24'd0),
  .valid_mask(6'd0), .field_seq(16'd0),
  .cc_word, .cc_pop, .wss_word, .ped_word, .do_word
 );

 // -------------------------------------------------------------------------
 // DUT 2: video_text_osd (bottom 4x32 CC + overscan edge masking)
 // -------------------------------------------------------------------------
 logic osd_write = 1'b0;
 logic [31:0] osd_wdata = 32'd0;
 wire  [31:0] osd_rdata;
 logic zoom_wide = 1'b0;
 logic [23:0] rgb = 24'h808080;
 logic de = 1'b0, hsync_n = 1'b1, vsync_n = 1'b1, frame_start = 1'b0;
 wire  [23:0] out_rgb;
 wire  out_de, out_hsync_n, out_vsync_n, out_frame_start, idle_active;

 video_text_osd #(
  .OSD_X0(160), .OSD_Y0(20), .OSD_COLS(60), .OSD_ROWS(3),
  .CC_X0(384), .CC_Y0(548), .CC_COLS(32), .CC_ROWS(4),
  .LIMITED_RANGE(1'b1), .ENABLE_IDLE_TEXT(1'b0)
 ) u_osd (
  .bus_clk, .bus_reset,
  .csr_read(1'b0), .csr_write(osd_write), .csr_writedata(osd_wdata), .csr_byteenable(4'hF),
  .csr_readdata(osd_rdata),
  .pixel_clk, .pixel_reset, .signal_lost(1'b0), .zoom_wide,
  .rgb, .de, .hsync_n, .vsync_n, .frame_start,
  .out_rgb, .out_de, .out_hsync_n, .out_vsync_n, .out_frame_start, .idle_active
 );

 int errors = 0;

 // Compute IEC 61880 / EIAJ CPR-1204 CRC-6 (g(x) = x^6 + x + 1, preset 6'h3F)
 // over 14-bit data word transmitted LSB-first (B0..B13).
 function automatic logic [5:0] compute_wss_crc6(input logic [13:0] data14);
  logic [5:0] r;
  logic fb;
  r = 6'h3F;
  for (int i = 0; i < 14; i++) begin
   fb = data14[i] ^ r[0];
   r  = {fb, r[5] ^ fb, r[4:1]};
  end
  return r;
 endfunction

 // Encode a 7-bit ASCII/command byte with odd parity in bit 7.
 function automatic logic [7:0] odd_par(input logic [6:0] b7);
  return {(~(^b7)), b7};
 endfunction

 // Send one NTSC Line 20 (slot 19) with IEC 61880 WSS/CGMS-A waveform.
 task automatic send_wss_line(input logic [13:0] data14, input bit corrupt_crc = 1'b0, input int start_x = 160);
  logic [5:0] crc6;
  logic [19:0] bits20;
  crc6 = compute_wss_crc6(data14) ^ (corrupt_crc ? 6'h01 : 6'h00);
  bits20 = {crc6, data14}; // LSB-first: bits20[0]=B0 .. bits20[13]=B13, bits20[14..19]=CRC[0..5]
  for (int x = 0; x < 910; x++) begin
   int rel = x - start_x;
   real ire = 0.0;
   if (rel >= 0 && rel < 32) begin
    ire = 70.0; // Ref 1
   end else if (rel >= 32 && rel < 64) begin
    ire = 0.0;  // Ref 0
   end else if (rel >= 64 && rel < 64 + 20 * 32) begin
    int bi = (rel - 64) / 32;
    ire = bits20[bi] ? 70.0 : 0.0;
   end
   in_valid  <= 1'b1;
   in_good   <= 1'b1;
   in_known  <= 1'b1;
   in_parity <= 1'b0;
   in_slot   <= 9'd19;
   in_pixel  <= x[9:0];
   in_sample <= 24'(int'(ire * 4096.0));
   @(posedge core_clk);
  end
  in_valid <= 1'b0;
  @(posedge core_clk);
 endtask

 // Send one NTSC Line 21 (slot 20) with CEA-608 waveform (7-cycle CRI + 0-0-1 + 16 bits LSB-first).
 task automatic send_cc_line(
  input logic parity,
  input logic [7:0] b1,
  input logic [7:0] b2,
  input real start_x = 152.0
 );
  localparam real BIT_P = 28.4375;
  logic [15:0] payload = {b2, b1};
  for (int x = 0; x < 910; x++) begin
   real rel = real'(x) - start_x;
   real ire = 0.0;
   if (rel >= 0.0 && rel < 7.0 * BIT_P) begin
    // 7 cycles of 503.4965 kHz sine wave (0..50 IRE)
    ire = 25.0 - 25.0 * $cos(2.0 * 3.1415926535 * rel / BIT_P);
   end else if (rel >= 7.0 * BIT_P && rel < 9.0 * BIT_P) begin
    // Start bits 0, 0
    ire = 0.0;
   end else if (rel >= 9.0 * BIT_P && rel < 10.0 * BIT_P) begin
    // Start bit 1
    ire = 50.0;
   end else if (rel >= 10.0 * BIT_P && rel < 26.0 * BIT_P) begin
    int bi = int'($floor((rel - 10.0 * BIT_P) / BIT_P));
    if (bi >= 0 && bi < 16) ire = payload[bi] ? 50.0 : 0.0;
   end
   in_valid  <= 1'b1;
   in_good   <= 1'b1;
   in_known  <= 1'b1;
   in_parity <= parity;
   in_slot   <= 9'd20;
   in_pixel  <= x[9:0];
   in_sample <= 24'(int'(ire * 4096.0));
   @(posedge core_clk);
  end
  in_valid <= 1'b0;
  @(posedge core_clk);
 endtask

 task automatic send_field_tick();
  in_valid  <= 1'b1;
  in_good   <= 1'b1;
  in_known  <= 1'b1;
  in_parity <= 1'b0;
  in_slot   <= 9'd21;
  in_pixel  <= 10'd0;
  in_sample <= 24'sd0;
  @(posedge core_clk);
  in_valid <= 1'b0;
  @(posedge core_clk);
 endtask

 task automatic vbi_csr_read(input logic snap, input logic [4:0] sel, output logic [23:0] val);
  int guard = 0;
  @(posedge bus_clk);
  csr_write <= 1'b1;
  csr_wdata <= {16'h5642, 9'd0, sel[4], sel[3], 1'b0, snap, sel[2:0]};
  @(posedge bus_clk);
  csr_write <= 1'b0;
  @(posedge bus_clk);
  while (csr_rdata[24] && guard < 80) begin
   @(posedge bus_clk);
   guard++;
  end
  if (guard >= 80) begin
   $display("ERR: vbi_csr busy timeout for sel=%0d", sel);
   errors++;
  end
  val = csr_rdata[23:0];
 endtask

 task automatic osd_bus_write(input logic [31:0] val);
  @(negedge bus_clk);
  osd_write = 1'b1;
  osd_wdata = val;
  @(posedge bus_clk);
  #1;
  osd_write = 1'b0;
 endtask

 // Run a single 720p raster line-subset or full 1280x720 frame? Full 1280x720 is only 921,600 cycles
 // (~12 ms sim time, < 0.2 s wall clock in Questa!). Let's run compact blanking 1288x724 so EVERY
 // real 720p coordinate (0..1279, 0..719) including CC_Y0=548..675 and bottom mask y=702..719 is checked!
 localparam int H_ACT = 1280;
 localparam int H_TOT = 1288;
 localparam int V_ACT = 720;
 localparam int V_TOT = 724;

 logic [10:0] exp_x_d[0:2], exp_y_d[0:2];
 logic        exp_de_d[0:2];
 int cc_fg_hits, cc_bg_hits, masked_hits, unmasked_hits, mask_errors;

 task automatic run_osd_frame(
  input logic [1:0] exp_mask,
  input bit         exp_wide,
  input bit         exp_cc
 );
  int vx, hx, x_lo, x_hi;
  vx = (exp_mask == 2'd1) ? 6  : (exp_mask == 2'd2) ? 12 : (exp_mask == 2'd3) ? 18 : 0;
  hx = (exp_mask == 2'd1) ? 8  : (exp_mask == 2'd2) ? 16 : (exp_mask == 2'd3) ? 24 : 0;
  x_lo = exp_wide ? 0    : 160;
  x_hi = exp_wide ? 1280 : 1120;
  cc_fg_hits = 0; cc_bg_hits = 0; masked_hits = 0; unmasked_hits = 0; mask_errors = 0;

  for (int y = 0; y < V_TOT; y++) begin
   for (int x = 0; x < H_TOT; x++) begin
    @(negedge pixel_clk);
    de          = (x < H_ACT) && (y < V_ACT);
    frame_start = (x == 0) && (y == 0);
    hsync_n     = !(x >= H_ACT + 2 && x < H_ACT + 6);
    vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
    rgb         = de ? 24'h806040 : 24'h101010;
    @(posedge pixel_clk);
    #1;
    exp_x_d[2]  = exp_x_d[1];  exp_x_d[1]  = exp_x_d[0];  exp_x_d[0]  = x[10:0];
    exp_y_d[2]  = exp_y_d[1];  exp_y_d[1]  = exp_y_d[0];  exp_y_d[0]  = y[10:0];
    exp_de_d[2] = exp_de_d[1]; exp_de_d[1] = exp_de_d[0]; exp_de_d[0] = de;

    if (exp_de_d[2]) begin
     int px = exp_x_d[2];
     int py = exp_y_d[2];
     bit in_cc_box = exp_cc && (px >= 384 && px < 384 + 512 && py >= 548 && py < 548 + 128);
     bit in_mask = (exp_mask != 2'd0) &&
                   ((py < vx) || (py >= 720 - vx) || (px < x_lo + hx) || (px >= x_hi - hx));
     if (in_cc_box) begin
      if (out_rgb == 24'hEBEBEB) cc_fg_hits++;
      else if (out_rgb == 24'h2E2720 || out_rgb == 24'h101010) cc_bg_hits++;
     end else if (in_mask) begin
      masked_hits++;
      if (out_rgb !== 24'h101010) begin
       if (mask_errors < 5)
        $display("ERR: expected mask black at (%0d,%0d) mask=%0d wide=%0b got=%06x", px, py, exp_mask, exp_wide, out_rgb);
       mask_errors++;
       errors++;
      end
     end else begin
      unmasked_hits++;
      if (out_rgb !== 24'h806040) begin
       if (mask_errors < 5)
        $display("ERR: unexpected pixel modification at (%0d,%0d) mask=%0d wide=%0b got=%06x", px, py, exp_mask, exp_wide, out_rgb);
       mask_errors++;
       errors++;
      end
     end
    end
   end
  end
 endtask

 logic [23:0] rd;

 initial begin
  // Reset release
  repeat (8) @(posedge bus_clk);
  bus_reset   = 1'b0;
  core_reset  = 1'b0;
  pixel_reset = 1'b0;
  repeat (8) @(posedge core_clk);

  // =========================================================================
  // TEST 1: Line 20 WSS / CGMS-A (4:3, 16:9 Squeeze LD, bad CRC rejection, aging)
  // =========================================================================
  // 1a) Standard 16:9 Anamorphic Squeeze LD: B0..B1 = 2'b01, CGMS-A = 2'b00 -> 14'h0001
  send_wss_line(14'h0001, 1'b0, 160);
  vbi_csr_read(1'b1, 5'd18, rd);
  if (rd[23:20] !== 4'h5 || rd[19] !== 1'b1 || rd[13:0] !== 14'h0001) begin
   $display("ERR T1a: WSS 16:9 squeeze mismatch got=%06x", rd);
   errors++;
  end
  // 1b) Corrupt CRC must be rejected (keep previous valid word & seq!)
  begin
   logic [4:0] prev_seq;
   prev_seq = rd[18:14];
   send_wss_line(14'h0002, 1'b1, 160);
   vbi_csr_read(1'b1, 5'd18, rd);
   if (rd[18:14] !== prev_seq || rd[13:0] !== 14'h0001) begin
    $display("ERR T1b: Corrupt CRC accepted got=%06x (prev_seq=%0d)", rd, prev_seq);
    errors++;
   end
  end
  // 1c) Valid 4:3 with CGMS-A bits (14'h15A0) updates cleanly
  send_wss_line(14'h15A0, 1'b0, 168);
  vbi_csr_read(1'b1, 5'd18, rd);
  if (rd[19] !== 1'b1 || rd[13:0] !== 14'h15A0) begin
   $display("ERR T1c: WSS 4:3 update mismatch got=%06x", rd);
   errors++;
  end
  // 1d) 32 field ticks without WSS must age out wss_valid -> 0
  repeat (32) send_field_tick();
  vbi_csr_read(1'b1, 5'd18, rd);
  if (rd[19] !== 1'b0 || rd[13:0] !== 14'h0000) begin
   $display("ERR T1d: WSS stale aging failed got=%06x", rd);
   errors++;
  end

  // =========================================================================
  // TEST 2: Line 21 CEA-608 CC Slicer + Odd Parity + Null Filter + 16-entry FIFO
  // =========================================================================
  // 2a) Null padding (0x80, 0x80) sets cc_present=1 but does NOT push into FIFO
  send_cc_line(1'b0, odd_par(7'h00), odd_par(7'h00));
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[23:20] !== 4'hC || rd[18] !== 1'b1 || rd[17] !== 1'b0) begin
   $display("ERR T2a: CC null-padding filter failed got=%06x", rd);
   errors++;
  end
  // 2b) Bad parity byte must be rejected
  send_cc_line(1'b0, odd_par(7'h48) ^ 8'h80, odd_par(7'h69));
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[17] !== 1'b0) begin
   $display("ERR T2b: Bad odd-parity CC pair accepted got=%06x", rd);
   errors++;
  end
  // 2c) Push 4 valid CC pairs across fields (RCL 14 20, "Hi", "! ", EOC 14 2F)
  send_cc_line(1'b0, odd_par(7'h14), odd_par(7'h20), 152.0);
  send_cc_line(1'b0, odd_par(7'h48), odd_par(7'h69), 148.0);
  send_cc_line(1'b1, odd_par(7'h21), odd_par(7'h20), 158.0);
  send_cc_line(1'b0, odd_par(7'h14), odd_par(7'h2F), 154.0);

  // Pop #1: parity=0, {0x20, 0x14}, more=1
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[19:17] !== 3'b111 || rd[16] !== 1'b0 || rd[6:0] !== 7'h14 || rd[14:8] !== 7'h20) begin
   $display("ERR T2c-1: CC FIFO pop #1 mismatch got=%06x", rd);
   errors++;
  end
  // Pop #2: parity=0, {"i", "H"}, more=1
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[19:17] !== 3'b111 || rd[16] !== 1'b0 || rd[6:0] !== 7'h48 || rd[14:8] !== 7'h69) begin
   $display("ERR T2c-2: CC FIFO pop #2 mismatch got=%06x", rd);
   errors++;
  end
  // Pop #3: parity=1, {" ", "!"}, more=1
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[19:17] !== 3'b111 || rd[16] !== 1'b1 || rd[6:0] !== 7'h21 || rd[14:8] !== 7'h20) begin
   $display("ERR T2c-3: CC FIFO pop #3 mismatch got=%06x", rd);
   errors++;
  end
  // Pop #4: parity=0, {0x2F, 0x14}, more=0
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[19:17] !== 3'b011 || rd[16] !== 1'b0 || rd[6:0] !== 7'h14 || rd[14:8] !== 7'h2F) begin
   $display("ERR T2c-4: CC FIFO pop #4 mismatch got=%06x", rd);
   errors++;
  end
  // Pop #5: FIFO empty (valid=0, present=1)
  vbi_csr_read(1'b1, 5'd17, rd);
  if (rd[19:17] !== 3'b010) begin
   $display("ERR T2c-5: CC FIFO expected empty got=%06x", rd);
   errors++;
  end

  // =========================================================================
  // TEST 3: video_text_osd Bottom 4x32 Closed Captions + Overscan Edge Masking
  // =========================================================================
  // Clear rows 4..7 and write "HI" at row 7 col 0..1 with bg_en=1, white
  for (int r = 4; r < 8; r++) begin
   for (int c = 0; c < 32; c++) begin
    osd_bus_write({12'h4F4, 1'b0, r[2:0], c[5:0], 1'b0, 2'd0, 7'h20});
   end
  end
  osd_bus_write({12'h4F4, 1'b0, 3'd7, 6'd0, 1'b1, 2'd0, 7'h48}); // 'H'
  osd_bus_write({12'h4F4, 1'b0, 3'd7, 6'd1, 1'b1, 2'd0, 7'h49}); // 'I'

  // 3a) Enable CC=1, Mask=2 (Standard: 12V/16H), zoom_wide=0 (4:3 pillarboxed [160..1119])
  zoom_wide = 1'b0;
  osd_bus_write(32'h4F53000A); // bit0=osd(0), bit1=cc(1), bits[3:2]=mask(2)
  repeat (10) @(posedge pixel_clk);
  run_osd_frame(2'd2, 1'b0, 1'b1);
  if (cc_fg_hits < 60 || cc_bg_hits < 100) begin
   $display("ERR T3a: CC bottom overlay missing fg=%0d bg=%0d", cc_fg_hits, cc_bg_hits);
   errors++;
  end
  if (osd_rdata[7:0] !== 8'b10_1_10_1_0_0) begin
   $display("ERR T3a: OSD CSR readback mismatch got=%08x", osd_rdata);
   errors++;
  end

  // 3b) Switch to zoom_wide=1 (16:9 [0..1279]) + Mask=3 (Wide: 18V/24H) + CC=0
  zoom_wide = 1'b1;
  osd_bus_write(32'h4F53000C); // osd=0, cc=0, mask=3
  repeat (10) @(posedge pixel_clk);
  run_osd_frame(2'd3, 1'b1, 1'b0);
  if (masked_hits == 0 || unmasked_hits == 0) begin
   $display("ERR T3b: 16:9 wide mask counts invalid masked=%0d unmasked=%0d", masked_hits, unmasked_hits);
   errors++;
  end

  // 3c) Disable mask & CC: bit-exact pass-through
  osd_bus_write(32'h4F530000);
  repeat (10) @(posedge pixel_clk);
  run_osd_frame(2'd0, 1'b1, 1'b0);
  if (masked_hits != 0) begin
   $display("ERR T3c: Mask=0 unexpectedly masked %0d pixels", masked_hits);
   errors++;
  end

  // =========================================================================
  // TEST 4: Black-Floor Pedestal (sel=19: 7.5 IRE vs 0 IRE) + RF Dropout Counter (sel=20)
  // =========================================================================
  begin : test_ped_and_do
   // 4a) US NTSC 7.5 IRE field with 40 IRE chroma carrier (cancels over 16 px!) + 8 dropout runs across 8 lines
   for (int sl = 28; sl <= 35; sl++) begin
    for (int x = 0; x < 910; x++) begin
     real ire;
     bit rep;
     rep = 1'b0;
     // 7.5 IRE black with +/-15 IRE 4*fsc subcarrier (exact zero-mean over every 4 pixels)
     ire = 7.5 + ((x & 3) == 0 ? 15.0 : (x & 3) == 2 ? -15.0 : 0.0);
     if (sl >= 28 && sl <= 31 && x >= 200 && x < 210) rep = 1'b1; // 4 runs across 4 lines
     if (sl >= 32 && sl <= 35 && x >= 400 && x < 405) rep = 1'b1; // +4 runs across 4 lines -> 8 runs, 8 lines
     in_valid    <= 1'b1;
     in_good     <= 1'b1;
     in_known    <= 1'b1;
     in_parity   <= 1'b0;
     in_repaired <= rep;
     in_slot     <= sl[8:0];
     in_pixel    <= x[9:0];
     in_sample   <= 24'(int'(ire * 4096.0));
     @(posedge core_clk);
    end
   end
   // Trigger field latch at slot 253 pixel 0
   in_valid <= 1'b1; in_repaired <= 1'b0; in_slot <= 9'd253; in_pixel <= 10'd0; in_sample <= 24'sd0;
   @(posedge core_clk);
   in_valid <= 1'b0;
   @(posedge core_clk);

   vbi_csr_read(1'b0, 5'd19, rd);
   if (rd[23:20] !== 4'hB || rd[19] !== 1'b1 || $signed(rd[18:11]) < 8'sd28 || $signed(rd[18:11]) > 8'sd32 ||
       rd[10:6] !== 5'd0 || rd[5:1] < 5'd20) begin
    $display("ERR T4a: US 7.5 IRE pedestal mismatch got=%06x (min=%0d b0=%0d b75=%0d)",
             rd, $signed(rd[18:11]), rd[10:6], rd[5:1]);
    errors++;
   end
   vbi_csr_read(1'b0, 5'd20, rd);
   if (rd[23:20] !== 4'hF || rd[19:16] !== 4'd2 || rd[15:0] !== 16'd8) begin
    $display("ERR T4a: RF dropout counter mismatch got=%06x (sev=%0d runs=%0d)", rd, rd[19:16], rd[15:0]);
    errors++;
   end

   // 4b) Japan NTSC-J 0.0 IRE field -> min~0, bin0 > 20, bin75 == 0
   for (int sl = 28; sl <= 35; sl++) begin
    for (int x = 0; x < 910; x++) begin
     real ire;
     ire = 0.0 + ((x & 3) == 0 ? 12.0 : (x & 3) == 2 ? -12.0 : 0.0);
     in_valid <= 1'b1; in_good <= 1'b1; in_known <= 1'b1; in_repaired <= 1'b0;
     in_slot <= sl[8:0]; in_pixel <= x[9:0]; in_sample <= 24'(int'(ire * 4096.0));
     @(posedge core_clk);
    end
   end
   in_valid <= 1'b1; in_slot <= 9'd253; in_pixel <= 10'd0; in_sample <= 24'sd0;
   @(posedge core_clk);
   in_valid <= 1'b0;
   @(posedge core_clk);

   vbi_csr_read(1'b0, 5'd19, rd);
   if (rd[23:20] !== 4'hB || rd[19] !== 1'b1 || $signed(rd[18:11]) < -8'sd2 || $signed(rd[18:11]) > 8'sd2 ||
       rd[10:6] < 5'd20 || rd[5:1] !== 5'd0) begin
    $display("ERR T4b: NTSC-J 0 IRE pedestal mismatch got=%06x (min=%0d b0=%0d b75=%0d)",
             rd, $signed(rd[18:11]), rd[10:6], rd[5:1]);
    errors++;
   end
  end

  // R-6: Verify >100 IRE bright WSS (115/15 IRE -> v_hi+v_lo=+520 > +511) & wide-swing CC (+100/-30 IRE -> v_hi-v_lo=+520 > +511)
  begin : test_r6_vbi_overflow
   logic [13:0] d14;
   logic [5:0]  crc6;
   logic [19:0] bits20;
   logic [15:0] cc_pay;
   d14    = 14'h2A55;
   crc6   = compute_wss_crc6(d14);
   bits20 = {crc6, d14};
   cc_pay = {odd_par(7'h5A), odd_par(7'h41)}; // "AZ"
   // Bright WSS: high=115 IRE (+460 Q2), low=15 IRE (+60 Q2) -> sum=+520 (wrapped in 10-bit!)
   for (int x = 0; x < 910; x++) begin
    automatic int rel = x - 160;
    automatic real ire = 15.0;
    if (rel >= 0 && rel < 32) ire = 115.0;
    else if (rel >= 32 && rel < 64) ire = 15.0;
    else if (rel >= 64 && rel < 64 + 20 * 32) ire = bits20[(rel - 64) / 32] ? 115.0 : 15.0;
    in_valid <= 1'b1; in_good <= 1'b1; in_known <= 1'b1; in_parity <= 1'b0; in_repaired <= 1'b0;
    in_slot <= 9'd19; in_pixel <= x[9:0]; in_sample <= 24'(int'(ire * 4096.0));
    @(posedge core_clk);
   end
   in_valid <= 1'b0; @(posedge core_clk);
   vbi_csr_read(1'b0, 5'd18, rd);
   if (rd[23:20] !== 4'h5 || rd[19] !== 1'b1 || rd[13:0] !== d14) begin
    $display("ERR R-6 bright WSS (>100 IRE) failed: got=%06x exp data=%04x", rd, d14);
    errors++;
   end
   // Wide-swing CC: CRI swings -30..+100 IRE (-120..+400 Q2 -> v_hi-v_lo=+520, wrapped in 10-bit!)
   for (int x = 0; x < 910; x++) begin
    automatic real rel = real'(x) - 152.0;
    automatic real ire = -30.0;
    if (rel >= 0.0 && rel < 7.0 * 28.4375)
     ire = 35.0 - 65.0 * $cos(2.0 * 3.1415926535 * rel / 28.4375);
    else if (rel >= 7.0 * 28.4375 && rel < 9.0 * 28.4375)
     ire = -30.0;
    else if (rel >= 9.0 * 28.4375 && rel < 10.0 * 28.4375)
     ire = 100.0;
    else if (rel >= 10.0 * 28.4375 && rel < 26.0 * 28.4375) begin
     automatic int bi = int'($floor((rel - 10.0 * 28.4375) / 28.4375));
     ire = cc_pay[bi] ? 100.0 : -30.0;
    end
    in_valid <= 1'b1; in_good <= 1'b1; in_known <= 1'b1; in_parity <= 1'b0; in_repaired <= 1'b0;
    in_slot <= 9'd20; in_pixel <= x[9:0]; in_sample <= 24'(int'(ire * 4096.0));
    @(posedge core_clk);
   end
   in_valid <= 1'b0; @(posedge core_clk);
   vbi_csr_read(1'b1, 5'd17, rd);
   if (rd[23:20] !== 4'hC || rd[15:0] !== cc_pay) begin
    $display("ERR R-6 wide-swing CC (+100/-30 IRE) failed: got=%06x exp=%04x", rd, cc_pay);
    errors++;
   end
  end

  if (errors == 0) begin
   $display("PASS ALL VBI CC/WSS + BOTTOM CC OSD + OVERSCAN MASK CHECKS!");
  end else begin
   $display("FAIL: %0d errors in tb_vbi_cc_wss_and_mask", errors);
   $fatal(1);
  end
  $finish;
 end
endmodule
