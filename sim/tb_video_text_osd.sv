`timescale 1ns/1ps
module tb_video_text_osd;
 // 100 MHz bus_clk (10.0 ns) and 74.167 MHz pixel_clk (13.483 ns)
 logic bus_clk = 1'b0, pixel_clk = 1'b0;
 always #5.000 bus_clk = ~bus_clk;
 always #6.742 pixel_clk = ~pixel_clk;

 logic bus_reset = 1'b1, pixel_reset = 1'b1;
 logic csr_read = 1'b0, csr_write = 1'b0;
 logic [31:0] csr_writedata = 32'd0;
 logic [3:0]  csr_byteenable = 4'hF;
 wire  [31:0] csr_readdata;

 logic [23:0] rgb = 24'h101010;
 logic de = 1'b0, hsync_n = 1'b1, vsync_n = 1'b1, frame_start = 1'b0;
 wire  [23:0] out_rgb;
 wire  out_de, out_hsync_n, out_vsync_n, out_frame_start, idle_active;

 video_text_osd #(
  .OSD_X0(160), .OSD_Y0(20), .OSD_COLS(60), .OSD_ROWS(4), .LIMITED_RANGE(1'b1)
 ) dut (
  .bus_clk, .bus_reset,
  .csr_read, .csr_write, .csr_writedata, .csr_byteenable, .csr_readdata,
  .pixel_clk, .pixel_reset, .signal_lost(1'b0),
  .rgb, .de, .hsync_n, .vsync_n, .frame_start,
  .out_rgb, .out_de, .out_hsync_n, .out_vsync_n, .out_frame_start, .idle_active
 );

 // Second DUT exercising ENABLE_IDLE_TEXT=1 ("ld-endgame" + "Booting..." -> Row 3 IP) + LOST_FRAMES
 logic idle_sig_lost = 1'b1;
 logic idle_csr_write = 1'b0;
 logic [31:0] idle_csr_wdata = 32'd0;
 wire [31:0] idle_csr_rd;
 wire [23:0] idle_out_rgb;
 wire idle_out_de, idle_out_hs, idle_out_vs, idle_out_fs, idle_out_active;
 video_text_osd #(
  .OSD_X0(16), .OSD_Y0(20), .OSD_COLS(4), .OSD_ROWS(1),
  .LIMITED_RANGE(1'b1), .ENABLE_IDLE_TEXT(1'b1),
  .LOST_FRAMES(3), .IDLE_X0(100), .IDLE_Y0(24),
  .IDLE_SUB_X0(40), .IDLE_SUB_Y0(60), .IDLE_SUB_COLS(14)
 ) dut_idle (
  .bus_clk, .bus_reset,
  .csr_read(1'b0), .csr_write(idle_csr_write), .csr_writedata(idle_csr_wdata), .csr_byteenable, .csr_readdata(idle_csr_rd),
  .pixel_clk, .pixel_reset, .signal_lost(idle_sig_lost),
  .rgb, .de, .hsync_n, .vsync_n, .frame_start,
  .out_rgb(idle_out_rgb), .out_de(idle_out_de), .out_hsync_n(idle_out_hs),
  .out_vsync_n(idle_out_vs), .out_frame_start(idle_out_fs), .idle_active(idle_out_active)
 );

 task automatic write_idle_cell(input logic [1:0] r, input logic [5:0] c, input logic bg, input logic [1:0] col, input logic [6:0] ch);
  begin
   @(negedge bus_clk);
   idle_csr_write = 1'b1; idle_csr_wdata = {12'h4F4, 2'd0, r, c, bg, col, ch};
   @(posedge bus_clk);
   #1;
   idle_csr_write = 1'b0;
  end
 endtask

 integer errors = 0;

 task automatic bus_write(input logic [31:0] val);
  begin
   @(negedge bus_clk);
   csr_write = 1'b1; csr_read = 1'b0; csr_byteenable = 4'hF; csr_writedata = val;
   @(posedge bus_clk);
   #1;
   csr_write = 1'b0;
  end
 endtask

 task automatic write_cell(input logic [1:0] r, input logic [5:0] c, input logic bg, input logic [1:0] col, input logic [6:0] ch);
  begin
   bus_write({12'h4F4, 2'd0, r, c, bg, col, ch});
  end
 endtask

 // Run a compact 280x96 active raster (covers OSD_X0=160..279, IDLE_Y0=24..55, IDLE_SUB_Y0=60..91)
 // with realistic blanking so all coordinates and 3-cycle latency are checked exactly.
 localparam integer H_ACT = 280;
 localparam integer H_TOT = 300;
 localparam integer V_ACT = 96;
 localparam integer V_TOT = 100;

 logic [23:0] exp_rgb_d[0:2];
 logic [3:0]  exp_flg_d[0:2];
 logic [10:0] exp_x_d[0:2], exp_y_d[0:2];
 integer fg_white_hits, fg_green_hits, fg_amber_hits, fg_cyan_hits, shadow_hits, dim_hits, trans_hits;

 task automatic run_frame(input logic [23:0] bg_rgb, input bit expect_osd, input bit enable_midframe);
  integer x, y;
  begin
   fg_white_hits = 0; fg_green_hits = 0; fg_amber_hits = 0; fg_cyan_hits = 0;
   shadow_hits = 0; dim_hits = 0; trans_hits = 0;
   for (y = 0; y < V_TOT; y++) begin
    for (x = 0; x < H_TOT; x++) begin
     @(negedge pixel_clk);
     de          = (x < H_ACT) && (y < V_ACT);
     frame_start = (x == 0) && (y == 0);
     hsync_n     = !(x >= H_ACT + 4 && x < H_ACT + 12);
     vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
     rgb         = de ? bg_rgb : 24'h101010;

     if (enable_midframe && y == 10 && x == 50) begin
      bus_write(32'h4F530001); // Enable mid-frame: MUST NOT tear current frame!
     end

     @(posedge pixel_clk);
     #1;
     // Shift reference pipeline on this clock edge: [0]=1 clk ago, [1]=2 clks ago, [2]=3 clks ago (matches 3-stage DUT!)
     exp_rgb_d[2] = exp_rgb_d[1]; exp_rgb_d[1] = exp_rgb_d[0]; exp_rgb_d[0] = rgb;
     exp_flg_d[2] = exp_flg_d[1]; exp_flg_d[1] = exp_flg_d[0]; exp_flg_d[0] = {frame_start, vsync_n, hsync_n, de};
     exp_x_d[2]   = exp_x_d[1];   exp_x_d[1]   = exp_x_d[0];   exp_x_d[0]   = x[10:0];
     exp_y_d[2]   = exp_y_d[1];   exp_y_d[1]   = exp_y_d[0];   exp_y_d[0]   = y[10:0];

     // Check 3-cycle delayed outputs against expected coordinates
     if ({out_frame_start, out_vsync_n, out_hsync_n, out_de} !== exp_flg_d[2]) begin
      $display("ERR timing flags mismatch at cur(%0d,%0d): got=%b exp=%b", x, y,
               {out_frame_start, out_vsync_n, out_hsync_n, out_de}, exp_flg_d[2]);
      errors++;
     end
     if (exp_flg_d[2][0]) begin // active pixel
      integer ox, oy;
      ox = exp_x_d[2]; oy = exp_y_d[2];
      if (!expect_osd) begin
       if (out_rgb !== exp_rgb_d[2]) begin
        if (errors < 10) $display("ERR disabled passthrough mismatch at (%0d,%0d): got=%h exp=%h", ox, oy, out_rgb, exp_rgb_d[2]);
        errors++;
       end
      end else begin
       // Outside OSD row 0 or cols 0..5 -> passthrough
       if (oy < 20 || oy >= 52 || ox < 160 || ox >= 160 + 6*16) begin
        if (out_rgb !== exp_rgb_d[2]) begin
         if (errors < 10) $display("ERR outside OSD mismatch at (%0d,%0d): got=%h exp=%h", ox, oy, out_rgb, exp_rgb_d[2]);
         errors++;
        end
       end else begin
        integer col_idx;
        col_idx = (ox - 160) / 16;
        case (col_idx)
         0: begin // 'I' green + bg_en=1
          if (out_rgb === 24'h4CE474) fg_green_hits++;
          else if (out_rgb === 24'h101010) shadow_hits++;
          else if (out_rgb === 24'h302040) dim_hits++;
          else begin $display("ERR col0 unexpected RGB %h at (%0d,%0d)", out_rgb, ox, oy); errors++; end
         end
         1: begin // ' ' space + bg_en=1 -> pure dimmed background 0x302040
          if (out_rgb === 24'h302040) dim_hits++;
          else begin $display("ERR col1 dim mismatch %h at (%0d,%0d)", out_rgb, ox, oy); errors++; end
         end
         2: begin // 'B' amber + bg_en=1
          if (out_rgb === 24'hEBC040) fg_amber_hits++;
          else if (out_rgb === 24'h101010) shadow_hits++;
          else if (out_rgb === 24'h302040) dim_hits++;
          else begin $display("ERR col2 unexpected RGB %h at (%0d,%0d)", out_rgb, ox, oy); errors++; end
         end
         3: begin // 'C' cyan + bg_en=1
          if (out_rgb === 24'h60D8EB) fg_cyan_hits++;
          else if (out_rgb === 24'h101010) shadow_hits++;
          else if (out_rgb === 24'h302040) dim_hits++;
          else begin $display("ERR col3 unexpected RGB %h at (%0d,%0d)", out_rgb, ox, oy); errors++; end
         end
         4: begin // '0' white + bg_en=1
          if (out_rgb === 24'hEBEBEB) fg_white_hits++;
          else if (out_rgb === 24'h101010) shadow_hits++;
          else if (out_rgb === 24'h302040) dim_hits++;
          else begin $display("ERR col4 unexpected RGB %h at (%0d,%0d)", out_rgb, ox, oy); errors++; end
         end
         5: begin // ' ' transparent bg_en=0 -> bit-exact passthrough!
          if (out_rgb === exp_rgb_d[2]) trans_hits++;
          else begin $display("ERR col5 transparent mismatch %h != %h at (%0d,%0d)", out_rgb, exp_rgb_d[2], ox, oy); errors++; end
         end
        endcase
       end
      end
     end
    end
   end
  end
 endtask

 initial begin
  for (int i = 0; i < 3; i++) begin
   exp_rgb_d[i] = 24'd0; exp_flg_d[i] = 4'b0110; exp_x_d[i] = 0; exp_y_d[i] = 0;
  end
  repeat (6) @(posedge bus_clk);
  bus_reset = 1'b0;
  repeat (6) @(posedge pixel_clk);
  pixel_reset = 1'b0;
  repeat (4) @(posedge pixel_clk);

  // 1. Check initial CSR signature (0x4F530000) & bad-key rejection
  if (csr_readdata !== 32'h4F530000) begin
   $display("ERR initial csr_readdata=%h exp=4F530000", csr_readdata); errors++;
  end
  bus_write(32'h12340001);
  repeat (2) @(posedge bus_clk);
  if (csr_readdata !== 32'h4F530000) begin
   $display("ERR bad magic mutated CSR: %h", csr_readdata); errors++;
  end

  // Populate character RAM across all 60 cols of row 0..3 (clear to transparent space first)
  for (int r = 0; r < 4; r++)
   for (int c = 0; c < 64; c++)
    write_cell(r[1:0], c[5:0], 1'b0, 2'd0, 7'h20);

  write_cell(2'd0, 6'd0, 1'b1, 2'd1, 7'h49); // 'I' green
  write_cell(2'd0, 6'd1, 1'b1, 2'd0, 7'h20); // ' ' translucent bar
  write_cell(2'd0, 6'd2, 1'b1, 2'd2, 7'h42); // 'B' amber
  write_cell(2'd0, 6'd3, 1'b1, 2'd3, 7'h43); // 'C' cyan
  write_cell(2'd0, 6'd4, 1'b1, 2'd0, 7'h30); // '0' white
  write_cell(2'd0, 6'd5, 1'b0, 2'd0, 7'h20); // ' ' transparent

  // 2. Frame 1: disabled, then enable mid-frame -> Frame 1 must remain 100% passthrough (no tear!)
  run_frame(24'h9050D0, 1'b0, 1'b1);
  repeat (8) @(posedge pixel_clk);

  // 3. Frame 2: OSD latched at frame_start -> verify all 4 colors, drop shadow, dim bar, transparent cell
  run_frame(24'h9050D0, 1'b1, 1'b0);
  repeat (8) @(posedge bus_clk);
  if (csr_readdata !== 32'h4F530003) begin
   $display("ERR enabled csr_readdata=%h exp=4F530003", csr_readdata); errors++;
  end
  if (fg_green_hits < 60 || fg_amber_hits < 100 || fg_cyan_hits < 80 || fg_white_hits < 100 ||
      shadow_hits < 40 || dim_hits < 512 || trans_hits != 512) begin
   $display("ERR unexpected pixel hits: G=%0d A=%0d C=%0d W=%0d SH=%0d DIM=%0d TR=%0d",
            fg_green_hits, fg_amber_hits, fg_cyan_hits, fg_white_hits, shadow_hits, dim_hits, trans_hits);
   errors++;
  end
  $display("OSD hits: G=%0d A=%0d C=%0d W=%0d SH=%0d DIM=%0d TR=%0d",
           fg_green_hits, fg_amber_hits, fg_cyan_hits, fg_white_hits, shadow_hits, dim_hits, trans_hits);

  // 4. Disable OSD, wait for CDC, verify Frame 3 returns to bit-exact passthrough & applied=0
  bus_write(32'h4F530000);
  repeat (10) @(posedge pixel_clk);
  run_frame(24'h9050D0, 1'b0, 1'b0);
  repeat (8) @(posedge bus_clk);
  if (csr_readdata !== 32'h4F530000) begin
   $display("ERR disabled csr_readdata=%h exp=4F530000", csr_readdata); errors++;
  end

  // 5. Verify ENABLE_IDLE_TEXT ("ld-endgame" + "Booting..." -> Row 3 IP subtitle):
  //    a) Cold-boot idle (hps_ready=0) -> verify all 10 chars of "ld-endgame" (white) AND "Booting..." (amber)
  begin
   integer idle_char_hits[0:9];
   integer boot_char_hits[0:9];
   integer ip_cyan_hits;
   integer idle_black_hits, idle_active_seen, idle_video_seen;
   bit exp_idle;
   for (int c = 0; c < 10; c++) begin idle_char_hits[c] = 0; boot_char_hits[c] = 0; end
   idle_black_hits = 0; idle_active_seen = 0;
   for (int y = 0; y < V_TOT; y++) begin
    for (int x = 0; x < H_TOT; x++) begin
     @(negedge pixel_clk);
     de          = (x < H_ACT) && (y < V_ACT);
     frame_start = (x == 0) && (y == 0);
     hsync_n     = !(x >= H_ACT + 4 && x < H_ACT + 12);
     vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
     rgb         = de ? 24'h9050D0 : 24'h101010;
     @(posedge pixel_clk);
     #1;
     exp_rgb_d[2] = exp_rgb_d[1]; exp_rgb_d[1] = exp_rgb_d[0]; exp_rgb_d[0] = rgb;
     exp_flg_d[2] = exp_flg_d[1]; exp_flg_d[1] = exp_flg_d[0]; exp_flg_d[0] = {frame_start, vsync_n, hsync_n, de};
     exp_x_d[2]   = exp_x_d[1];   exp_x_d[1]   = exp_x_d[0];   exp_x_d[0]   = x[10:0];
     exp_y_d[2]   = exp_y_d[1];   exp_y_d[1]   = exp_y_d[0];   exp_y_d[0]   = y[10:0];
     if (exp_flg_d[2][0]) begin
      integer ox, oy;
      ox = exp_x_d[2]; oy = exp_y_d[2];
      if (!idle_out_active) begin
       if (errors < 10) $display("ERR idle_out_active=0 during idle at (%0d,%0d)", ox, oy);
       errors++;
      end else idle_active_seen++;
      if (ox >= 100 && ox < 260 && oy >= 24 && oy < 56) begin
       if (idle_out_rgb === 24'hEBEBEB) idle_char_hits[(ox - 100) / 16]++;
       else if (idle_out_rgb === 24'h101010) idle_black_hits++;
       else begin $display("ERR idle title unexpected RGB %h at (%0d,%0d)", idle_out_rgb, ox, oy); errors++; end
      end else if (ox >= 100 && ox < 260 && oy >= 60 && oy < 92) begin
       if (idle_out_rgb === 24'hEBC040) boot_char_hits[(ox - 100) / 16]++;
       else if (idle_out_rgb === 24'h101010) idle_black_hits++;
       else begin $display("ERR idle boot unexpected RGB %h at (%0d,%0d)", idle_out_rgb, ox, oy); errors++; end
      end else begin
       if (idle_out_rgb !== 24'h101010) begin
        if (errors < 10) $display("ERR idle bg not black %h at (%0d,%0d)", idle_out_rgb, ox, oy);
        errors++;
       end else idle_black_hits++;
      end
     end else if (idle_out_rgb !== 24'd0) begin
      if (errors < 10) $display("ERR idle blanking not 0: %h", idle_out_rgb);
      errors++;
     end
    end
   end
   for (int c = 0; c < 10; c++) begin
    if (idle_char_hits[c] < 20) begin
     $display("ERR idle title char %0d too few white pixels: %0d", c, idle_char_hits[c]);
     errors++;
    end
    if (boot_char_hits[c] < 16) begin
     $display("ERR idle boot char %0d too few amber pixels: %0d", c, boot_char_hits[c]);
     errors++;
    end
   end
   $display("IDLE title hits: %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
            idle_char_hits[0], idle_char_hits[1], idle_char_hits[2], idle_char_hits[3], idle_char_hits[4],
            idle_char_hits[5], idle_char_hits[6], idle_char_hits[7], idle_char_hits[8], idle_char_hits[9]);
   $display("IDLE boot  hits: %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
            boot_char_hits[0], boot_char_hits[1], boot_char_hits[2], boot_char_hits[3], boot_char_hits[4],
            boot_char_hits[5], boot_char_hits[6], boot_char_hits[7], boot_char_hits[8], boot_char_hits[9]);

   //    b) Populate Row 3 cols 0..13 with cyan "198.51.100.42 " -> col 13 atomically latches hps_ready!
   write_idle_cell(2'd3, 6'd0,  1'b0, 2'd3, 7'h31); // '1'
   write_idle_cell(2'd3, 6'd1,  1'b0, 2'd3, 7'h39); // '9'
   write_idle_cell(2'd3, 6'd2,  1'b0, 2'd3, 7'h32); // '2'
   write_idle_cell(2'd3, 6'd3,  1'b0, 2'd3, 7'h2E); // '.'
   write_idle_cell(2'd3, 6'd4,  1'b0, 2'd3, 7'h31); // '1'
   write_idle_cell(2'd3, 6'd5,  1'b0, 2'd3, 7'h36); // '6'
   write_idle_cell(2'd3, 6'd6,  1'b0, 2'd3, 7'h38); // '8'
   write_idle_cell(2'd3, 6'd7,  1'b0, 2'd3, 7'h2E); // '.'
   write_idle_cell(2'd3, 6'd8,  1'b0, 2'd3, 7'h31); // '1'
   write_idle_cell(2'd3, 6'd9,  1'b0, 2'd3, 7'h2E); // '.'
   write_idle_cell(2'd3, 6'd10, 1'b0, 2'd3, 7'h31); // '1'
   write_idle_cell(2'd3, 6'd11, 1'b0, 2'd3, 7'h35); // '5'
   write_idle_cell(2'd3, 6'd12, 1'b0, 2'd3, 7'h30); // '0'
   write_idle_cell(2'd3, 6'd13, 1'b0, 2'd3, 7'h20); // ' ' (col 13 = IDLE_SUB_COLS-1 commits!)
   repeat (10) @(posedge pixel_clk);

   // Verify next idle frame switches from amber "Booting..." to cyan IP subtitle
   ip_cyan_hits = 0;
   for (int y = 0; y < V_TOT; y++) begin
    for (int x = 0; x < H_TOT; x++) begin
     @(negedge pixel_clk);
     de          = (x < H_ACT) && (y < V_ACT);
     frame_start = (x == 0) && (y == 0);
     hsync_n     = !(x >= H_ACT + 4 && x < H_ACT + 12);
     vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
     rgb         = de ? 24'h9050D0 : 24'h101010;
     @(posedge pixel_clk);
     #1;
     exp_rgb_d[2] = exp_rgb_d[1]; exp_rgb_d[1] = exp_rgb_d[0]; exp_rgb_d[0] = rgb;
     exp_flg_d[2] = exp_flg_d[1]; exp_flg_d[1] = exp_flg_d[0]; exp_flg_d[0] = {frame_start, vsync_n, hsync_n, de};
     exp_x_d[2]   = exp_x_d[1];   exp_x_d[1]   = exp_x_d[0];   exp_x_d[0]   = x[10:0];
     exp_y_d[2]   = exp_y_d[1];   exp_y_d[1]   = exp_y_d[0];   exp_y_d[0]   = y[10:0];
     if (exp_flg_d[2][0]) begin
      integer ox, oy;
      ox = exp_x_d[2]; oy = exp_y_d[2];
      if (ox >= 40 && ox < 264 && oy >= 60 && oy < 92) begin
       if (idle_out_rgb === 24'h60D8EB) ip_cyan_hits++;
       else if (idle_out_rgb !== 24'h101010) begin
        if (errors < 10) $display("ERR idle IP unexpected RGB %h at (%0d,%0d)", idle_out_rgb, ox, oy);
        errors++;
       end
      end
     end
    end
   end
   if (ip_cyan_hits < 600) begin
    $display("ERR idle IP cyan hits too low: %0d", ip_cyan_hits);
    errors++;
   end
   $display("IDLE IP cyan hits: %0d", ip_cyan_hits);

   //    c) Clear signal_lost -> next frame exits idle immediately & passes video through (no Row 3 leak!)
   idle_sig_lost = 1'b0;
   idle_video_seen = 0;
   for (int f = 0; f < 5; f++) begin
    if (f == 1) idle_sig_lost = 1'b1;
    exp_idle = (f >= 3);
    for (int y = 0; y < V_TOT; y++) begin
     for (int x = 0; x < H_TOT; x++) begin
      @(negedge pixel_clk);
      de          = (x < H_ACT) && (y < V_ACT);
      frame_start = (x == 0) && (y == 0);
      hsync_n     = !(x >= H_ACT + 4 && x < H_ACT + 12);
      vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
      rgb         = de ? 24'h9050D0 : 24'h101010;
      @(posedge pixel_clk);
      #1;
      exp_rgb_d[2] = exp_rgb_d[1]; exp_rgb_d[1] = exp_rgb_d[0]; exp_rgb_d[0] = rgb;
      exp_flg_d[2] = exp_flg_d[1]; exp_flg_d[1] = exp_flg_d[0]; exp_flg_d[0] = {frame_start, vsync_n, hsync_n, de};
      if (exp_flg_d[2][0] && x == 50 && y == 70) begin
       if (idle_out_active !== exp_idle) begin
        $display("ERR idle hysteresis frame %0d: got=%0b exp=%0b", f, idle_out_active, exp_idle);
        errors++;
       end
       if (!exp_idle && idle_out_rgb !== 24'h9050D0) begin
        $display("ERR active video mismatch frame %0d: got=%h", f, idle_out_rgb);
        errors++;
       end
       if (!exp_idle) idle_video_seen++;
      end
     end
    end
   end
   if (idle_video_seen != 3) begin
    $display("ERR expected 3 active frames before idle re-entry, got %0d", idle_video_seen);
    errors++;
   end

   //    d) R-15: Enable status OSD while idle_active==1 -> status OSD box (16..79, 20..51) MUST remain pure idle black!
   //       Also verify Gray-coded edge_mask_bus -> edge_mask_applied_bus for all 4 values (0, 1, 2, 3).
   begin
    integer osd_bleed_hits;
    osd_bleed_hits = 0;
    write_idle_cell(2'd0, 6'd0, 1'b1, 2'd1, 7'h49); // 'I' green + bg_en=1 at (16..31, 20..51)
    for (int m = 0; m < 4; m++) begin
     @(negedge bus_clk);
     idle_csr_write = 1'b1; idle_csr_wdata = 32'h4F530001 | (m << 2); // osd_en=1, edge_mask=m
     @(posedge bus_clk); #1;
     idle_csr_write = 1'b0;
     repeat (10) @(posedge pixel_clk);
     // Run 1 idle frame (idle_sig_lost is already 1 and idle_r==1 from step c!)
     for (int y = 0; y < V_TOT; y++) begin
      for (int x = 0; x < H_TOT; x++) begin
       @(negedge pixel_clk);
       de          = (x < H_ACT) && (y < V_ACT);
       frame_start = (x == 0) && (y == 0);
       hsync_n     = !(x >= H_ACT + 4 && x < H_ACT + 12);
       vsync_n     = !(y >= V_ACT + 1 && y < V_ACT + 3);
       rgb         = de ? 24'h9050D0 : 24'h101010;
       @(posedge pixel_clk);
       #1;
       exp_flg_d[2] = exp_flg_d[1]; exp_flg_d[1] = exp_flg_d[0]; exp_flg_d[0] = {frame_start, vsync_n, hsync_n, de};
       exp_x_d[2]   = exp_x_d[1];   exp_x_d[1]   = exp_x_d[0];   exp_x_d[0]   = x;
       exp_y_d[2]   = exp_y_d[1];   exp_y_d[1]   = exp_y_d[0];   exp_y_d[0]   = y;
       if (exp_flg_d[2][0] && exp_x_d[2] >= 16 && exp_x_d[2] < 80 && exp_y_d[2] >= 20 && exp_y_d[2] < 52) begin
        if (idle_out_rgb !== 24'h101010) osd_bleed_hits++;
       end
      end
     end
     repeat (10) @(posedge bus_clk);
     if (idle_csr_rd[7:6] !== m[1:0]) begin
      $display("ERR R-15 Gray-coded edge_mask_applied mismatch: got=%0d exp=%0d (csr=%h)",
               idle_csr_rd[7:6], m, idle_csr_rd);
      errors++;
     end
    end
    if (osd_bleed_hits != 0) begin
     $display("ERR R-15 status OSD bled onto idle screen (%0d pixels)!", osd_bleed_hits);
     errors++;
    end else begin
     $display("PASS R-15: status OSD suppressed during idle + Gray-coded edge_mask 0..3 verified!");
    end
   end
  end

  if (errors == 0) begin
   $display("PASS VIDEO_TEXT_OSD");
  end else begin
   $display("FAIL VIDEO_TEXT_OSD (%0d errors)", errors);
   $fatal(1, "video_text_osd testbench failed");
  end
  $finish;
 end
endmodule
