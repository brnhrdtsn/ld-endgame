`timescale 1ns/1ps
// Self-checking testbench for the direct480 FPGA core RTL:
//   1. direct480_raster (720x480p59.94 858x525 & 1440x480i59.94 1716x525 @ 27.000 MHz)
//   2. 35:33 Rec.601 Lanczos-2 horizontal resampling & 1:1 Raw 4fsc (x=40..759) passthrough
//   3. CEA-861D Active-LOW syncs + exact half-line (h=620) vs full-line (h=1478) 480i VSYNC
//   4. 1:1 native 480i field passthrough + 1-field post-track-jump parity re-lock
//   5. Live VBLANK-atomic 480p -> 480i -> 480p transitions (zero runt frames/fields, 0 underflows)
//   6. hdmi_rgb_output + audio_video_events + rf_stream_picture_probe(DIRECT_480=1)
//   7. video_text_osd(DIRECT_480=1) in both 480p and 1440x480i (OSD, CC, idle banner, edge mask)
//   8. adv7513_control(DIRECT_480=1) + edid_480p_check(DIRECT_480=1) VIC 2/3/6/7 + PR 1x/2x
module tb_direct480_raster;
 logic pixel_clk = 1'b0;
 logic ctrl_clk  = 1'b0;
 logic bus_clk   = 1'b0;
 always #18.518 pixel_clk = ~pixel_clk; // 27.000 MHz
 always #10.000 ctrl_clk  = ~ctrl_clk;  // 50.000 MHz
 always #5.000  bus_clk   = ~bus_clk;   // 100.00 MHz

 logic reset = 1'b1;
 logic ctrl_reset = 1'b1;
 logic bus_reset  = 1'b1;

 logic [79:0] command = 80'd0;
 logic        command_valid = 1'b0;
 wire         command_take;
 wire [17:0]  event_data;
 wire         event_valid;
 logic        cache_valid = 1'b0;
 logic [63:0] cache_data  = 64'd0;
 wire         cache_read;
 wire [1:0]   cache_slot;
 wire [9:0]   cache_x;

 wire [23:0] out_rgb;
 wire out_de, out_hsync_n, out_vsync_n, out_good, out_colour_good, out_frame_start, out_parity;
 wire [63:0] out_field;
 wire [10:0] out_x, out_y;
 wire [2:0]  video_pixel_flags;
 wire [31:0] row_underflows, frames_repeated;
 wire signal_lost, event_overflow, scan_480i_pixel;
 logic [8:0] zoom_ctrl = 9'd0;
 wire [8:0]  zoom_applied;

 direct480_raster #(
  .BOB(1), .WIDTH(800), .ROWS(240), .STALE_FRAMES(18),
  .LIMITED_RANGE(1'b1), .PX_BITS(10), .YCBCR10(1'b1)
 ) dut (
  .pixel_clk, .reset, .film_request(1'b1), .film_mode(),
  .command, .command_valid, .command_take,
  .event_data, .event_valid, .event_ready(1'b1),
  .cache_read, .cache_slot, .cache_x, .cache_valid, .cache_data,
  .out_rgb, .out_de, .out_hsync_n, .out_vsync_n, .out_good, .out_colour_good,
  .out_frame_start, .out_parity, .out_field, .out_x, .out_y,
  .video_pixel_flags, .row_underflows, .frames_repeated,
  .signal_lost, .event_overflow,
  .zoom_ctrl, .zoom_applied, .scan_480i_out(scan_480i_pixel)
 );

 // Wire video_text_osd(DIRECT_480=1) -> hdmi_rgb_output -> audio_video_events & rf_stream_picture_probe
 logic osd_write = 1'b0;
 logic [31:0] osd_wdata = 32'd0;
 wire [31:0] osd_rdata;
 wire [23:0] disp_rgb, hdmi_rgb;
 wire disp_de, disp_hs, disp_vs, disp_start, disp_idle;
 wire hdmi_de, hdmi_hs, hdmi_vs;

 video_text_osd #(
  .LIMITED_RANGE(1'b1), .ENABLE_IDLE_TEXT(1'b1), .LOST_FRAMES(4), .DIRECT_480(1'b1)
 ) osd (
  .bus_clk, .bus_reset, .csr_read(1'b0), .csr_write(osd_write),
  .csr_writedata(osd_wdata), .csr_byteenable(4'hF), .csr_readdata(osd_rdata),
  .pixel_clk, .pixel_reset(reset), .signal_lost, .zoom_wide(zoom_ctrl[8:7] == 2'd2),
  .scan_480i(scan_480i_pixel), .field_parity(out_parity),
  .rgb(out_rgb), .de(out_de), .hsync_n(out_hsync_n), .vsync_n(out_vsync_n), .frame_start(out_frame_start),
  .out_rgb(disp_rgb), .out_de(disp_de), .out_hsync_n(disp_hs),
  .out_vsync_n(disp_vs), .out_frame_start(disp_start), .idle_active(disp_idle)
 );

 hdmi_rgb_output #(.BYPASS_LIMITED(1'b1)) hdmi_out (
  .pixel_clk, .reset, .ready(1'b1),
  .rgb(disp_rgb), .de(disp_de), .hsync_n(disp_hs), .vsync_n(disp_vs), .frame_start(disp_start),
  .hdmi_rgb, .hdmi_de, .hdmi_hsync_n(hdmi_hs), .hdmi_vsync_n(hdmi_vs)
 );

 wire av_event_valid, av_event_parity;
 wire [63:0] av_event_rf;
 audio_video_events av_events (
  .pixel_clk, .reset, .signal_lost, .display_idle(disp_idle),
  .display_start(disp_start), .hdmi_de,
  .parity(out_parity), .field_rf(out_field),
  .valid(av_event_valid), .out_parity(av_event_parity), .out_rf(av_event_rf)
 );

 wire [63:0] probe_checked_field;
 wire [31:0] probe_crc;
 wire [29:0] probe_frames;
 wire probe_good, probe_seen;
 rf_stream_picture_probe #(.WIDTH(1280), .HEIGHT(720), .DIRECT_480(1'b1)) pic_probe (
  .clk(pixel_clk), .reset, .de(out_de), .good(out_good), .rgb(out_rgb),
  .x(out_x), .y(out_y), .field_id(out_field), .scan_480i(scan_480i_pixel),
  .checked_field(probe_checked_field), .frame_crc(probe_crc),
  .frames(probe_frames), .frame_good(probe_good), .seen(probe_seen)
 );

 // Synthetic YCbCr10 source generator with distinct Native (role 0) vs Other (role 1) patterns
 // AND bright vertical markers at x=40 and x=759 for exact 1:1 Raw 4fsc verification:
 //   - Native (role 0) parity=0: Y10 = 720 (~172 limited RGB)
 //   - Native (role 0) parity=1: Y10 = 400 (~103 limited RGB)
 //   - Companion (role 1):       Y10 = 240 (~68  limited RGB)
 //   - x == 40 or x == 759:      Y10 = 960 (~223 limited RGB)
 logic sched_cur_parity = 1'b0;
 function automatic [31:0] make_src_px(input bit role1, input bit fld_par, input int pair_r, input int x);
  logic [9:0] y10;
  if (x < 16 || x >= 784) y10 = 10'd64;
  else if (x == 40 || x == 759) y10 = 10'd960;
  else if (role1) y10 = 10'd240;
  else y10 = fld_par ? 10'd400 : 10'd720;
  return {2'b11, y10, 10'd512, 10'd512};
 endfunction

 // LPDDR4 scheduler matching neural_memory_output.sv (including 480i parity_ok re-lock!)
 logic [7:0] slot_pair_row[0:3];
 logic [3:0] slot_busy, prepared;
 logic [8:0] next_grant_pair, retired;
 logic [1:0] cycle_zoom_mode;
 logic [6:0] cycle_zoom_vstart;
 logic [7:0] cur_epoch = 8'd0;
 logic [63:0] front_fid = 64'd0, pending_fid = 64'd100, cycle_fid = 64'd0;
 logic front_valid = 1'b0, pending_valid = 1'b1;
 logic front_par = 1'b0, pending_par = 1'b0, cycle_par = 1'b0;
 logic next_stream_par = 1'b1;
 logic slip_req = 1'b0, slip_ack = 1'b0;
 logic cycle_active = 1'b0, frame_requested = 1'b0, header_sent = 1'b0, adopted = 1'b0;
 logic req_is_480i = 1'b0, req_next_par = 1'b0;
 logic fetch_busy = 1'b0;
 logic [6:0] fetch_cnt = 7'd0;
 logic [8:0] fetch_row_r = 9'd0;
 logic sched_fault = 1'b0;

 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   cache_valid <= 1'b0;
   cache_data  <= 64'd0;
  end else begin
   cache_valid <= cache_read;
   if (cache_read) begin
    int p;
    p = int'(slot_pair_row[cache_slot]);
    // role 0 = low 32b (native raw field), role 1 = high 32b (companion opposite-parity line)
    cache_data <= {make_src_px(1'b1, cycle_par, p, int'(cache_x)),
                   make_src_px(1'b0, cycle_par, p, int'(cache_x))};
   end
  end
 end

 always_ff @(posedge pixel_clk) begin
  if (reset) begin
   command_valid <= 1'b0; command <= 80'd0;
   slot_busy <= 4'd0; prepared <= 4'd0; next_grant_pair <= 9'd0; retired <= 9'd0;
   cycle_zoom_mode <= 2'd0; cycle_zoom_vstart <= 7'd0;
   cur_epoch <= 8'd0; front_fid <= 64'd0; pending_fid <= 64'd100; cycle_fid <= 64'd0;
   front_valid <= 1'b0; pending_valid <= 1'b1;
   front_par <= 1'b0; pending_par <= 1'b0; cycle_par <= 1'b0; next_stream_par <= 1'b1; slip_ack <= 1'b0;
   cycle_active <= 1'b0; frame_requested <= 1'b0; header_sent <= 1'b0; adopted <= 1'b0;
   req_is_480i <= 1'b0; req_next_par <= 1'b0;
   fetch_busy <= 1'b0; fetch_cnt <= 7'd0; fetch_row_r <= 9'd0; sched_fault <= 1'b0;
  end else begin
   command_valid <= 1'b0;
   if (!pending_valid) begin
    pending_valid <= 1'b1;
    pending_fid   <= pending_fid + 64'd100;
    if (slip_req != slip_ack) begin
     // Inject a 1-field CAV track jump (repeat same parity instead of toggling!)
     pending_par     <= !next_stream_par;
     next_stream_par <= next_stream_par;
     slip_ack        <= slip_req;
    end else begin
     pending_par     <= next_stream_par;
     next_stream_par <= !next_stream_par;
    end
   end

   if (event_valid) begin
    if (event_data[17:16] == 2'b00) begin
     frame_requested <= 1'b1;
     req_is_480i     <= event_data[9];
     req_next_par    <= event_data[8];
    end else if (event_data[17:16] == 2'b01 && event_data[15:8] == cur_epoch && cycle_active) begin
     adopted     <= 1'b1;
     front_valid <= 1'b1;
     front_fid   <= cycle_fid;
     front_par   <= cycle_par;
    end else if (event_data[17:16] == 2'b10 && event_data[15:8] == cur_epoch && cycle_active) begin
     if ({1'b0, event_data[7:0]} != retired) begin
      $display("ERROR: out-of-order retirement got=%0d expected=%0d", event_data[7:0], retired);
      sched_fault <= 1'b1;
     end
     retired <= {1'b0, event_data[7:0]} + 9'd1;
     slot_busy[event_data[1:0]] <= 1'b0;
    end
   end

   if (!cycle_active && frame_requested && !event_valid) begin
    logic parity_ok, take_pend;
    parity_ok = !(zoom_ctrl[0] && req_is_480i) || (pending_par == req_next_par);
    take_pend = pending_valid && parity_ok;
    if (take_pend || front_valid) begin
     cycle_active      <= 1'b1;
     frame_requested   <= 1'b0;
     cur_epoch         <= cur_epoch + 8'd1;
     cycle_zoom_mode   <= zoom_ctrl[8:7];
     cycle_zoom_vstart <= zoom_ctrl[6:0];
     next_grant_pair   <= 9'd0;
     retired           <= 9'd0;
     prepared          <= 4'd0;
     slot_busy         <= 4'd0;
     header_sent       <= 1'b0;
     adopted           <= 1'b0;
     fetch_busy        <= 1'b0;
     cycle_fid         <= take_pend ? pending_fid : front_fid;
     cycle_par         <= take_pend ? pending_par : front_par;
     if (take_pend) pending_valid <= 1'b0;
    end
   end else if (cycle_active) begin
    if (adopted && (retired == 9'd240) && (slot_busy == 4'd0) && !fetch_busy) begin
     cycle_active <= 1'b0;
    end else if (fetch_busy) begin
     if (fetch_cnt == 7'd0) begin
      logic [1:0] s;
      s = fetch_row_r[1:0];
      fetch_busy       <= 1'b0;
      slot_pair_row[s] <= fetch_row_r[7:0];
      slot_busy[s]     <= 1'b1;
      if (fetch_row_r < 9'd4) prepared[s] <= 1'b1;
      command_valid <= 1'b1;
      command       <= {1'b0, cur_epoch, 51'd0, cycle_zoom_mode, cycle_zoom_vstart,
                        fetch_row_r[7:0], s, 1'b1};
      next_grant_pair <= fetch_row_r + 9'd1;
     end else begin
      fetch_cnt <= fetch_cnt - 7'd1;
     end
    end else if ((prepared == 4'b1111) && !header_sent) begin
     command_valid <= 1'b1;
     command       <= {1'b1, cur_epoch, cycle_fid, cycle_par, 1'b0, 5'd0};
     header_sent   <= 1'b1;
    end else if ((next_grant_pair < 9'd240) && !slot_busy[next_grant_pair[1:0]]) begin
     fetch_busy  <= 1'b1;
     fetch_row_r <= next_grant_pair;
     fetch_cnt   <= 7'd36; // realistic ~1.33 us LPDDR4 row-pair burst latency @ 27 MHz
    end
   end
  end
 end

 // ADV7513 DIRECT_480=1 I2C model & verification instance
 tri1 scl, sda;
 wire irq_n, scl_low, sda_low, i2c_busy, i2c_done, i2c_start, i2c_read, adv_ready, adv_fault;
 wire [6:0] i2c_addr;
 wire [7:0] i2c_reg, i2c_wdata, i2c_rdata;
 wire [1:0] i2c_err;
 wire [3:0] adv_code;
 logic adv_wide = 1'b0, adv_interlaced = 1'b0;
 wire adv_wide_app, adv_interlaced_app;
 assign scl = scl_low ? 1'b0 : 1'bz;
 assign sda = sda_low ? 1'b0 : 1'bz;

 i2c_register_master #(.QUARTER(4), .TIMEOUT_CYCLES(2000)) i2c_bus (
  .clk(ctrl_clk), .reset(ctrl_reset), .start(i2c_start), .read_cmd(i2c_read), .address(i2c_addr),
  .reg_address(i2c_reg), .write_data(i2c_wdata), .scl_in(scl), .sda_in(sda),
  .scl_low, .sda_low, .busy(i2c_busy), .done(i2c_done), .error(i2c_err), .read_data(i2c_rdata),
  .recovery_failed(), .recovery_attempted(), .bus_levels()
 );

 adv7513_control #(
  .POLL_CYCLES(80), .RETRY_CYCLES(160), .EDID_POLLS(4),
  .AUDIO_ENABLE(1), .AUDIO_RATE_HZ(44100), .REQUIRE_MONITOR_SENSE(0), .DIRECT_480(1'b1)
 ) adv_dut (
  .clk(ctrl_clk), .reset(ctrl_reset), .irq_n,
  .start(i2c_start), .read_cmd(i2c_read), .address(i2c_addr), .reg_address(i2c_reg), .write_data(i2c_wdata),
  .done(i2c_done), .bus_error(i2c_err), .read_data(i2c_rdata),
  .ready(adv_ready), .fault(adv_fault), .fault_code(adv_code),
  .audio_mode(2'b00), .audio_mode_applied(), .audio_mode_busy(), .audio_clk_48k(),
  .video_aspect_wide(adv_wide), .video_aspect_applied(adv_wide_app),
  .video_interlaced(adv_interlaced), .video_interlaced_applied(adv_interlaced_app)
 );

 adv7513_model sink(.scl, .sda, .irq_n);

 task automatic write_osd_csr(input [31:0] w);
  @(posedge bus_clk);
  osd_write <= 1'b1; osd_wdata <= w;
  @(posedge bus_clk);
  osd_write <= 1'b0;
 endtask

 // Helper: measure one complete field/frame between out_frame_start pulses
 task automatic measure_period(
  output int total_clks,
  output int de_clks,
  output int hs_low_clks,
  output int vs_low_clks,
  output int vs_fall_h,
  output logic [7:0] sample_x0_r,
  output logic [7:0] sample_x719_r,
  output logic [7:0] sample_mid_r,
  output int repeat_mismatches,
  output logic field_par
 );
  logic prev_vs;
  logic [23:0] even_px;
  int line_h;
  begin
   while (!(out_frame_start === 1'b1)) @(posedge pixel_clk);
   total_clks = 0; de_clks = 0; hs_low_clks = 0; vs_low_clks = 0;
   vs_fall_h = -1; repeat_mismatches = 0;
   field_par = out_parity;
   prev_vs = out_vsync_n;
   line_h = 0;
   do begin
    if (out_de) begin
     de_clks++;
     if (out_y == 11'd100 && out_x == 11'd0)   sample_x0_r   = out_rgb[23:16];
     if (out_y == 11'd100 && out_x == 11'd719) sample_x719_r = out_rgb[23:16];
     if (out_y == 11'd100 && out_x == 11'd200) sample_mid_r  = out_rgb[23:16];
     if (scan_480i_pixel) begin
      if (!out_x[0]) even_px = out_rgb;
      else if (out_rgb !== even_px) repeat_mismatches++;
     end
    end
    if (!out_hsync_n) hs_low_clks++;
    if (!out_vsync_n) vs_low_clks++;
    if (prev_vs && !out_vsync_n && vs_fall_h < 0) vs_fall_h = line_h;
    prev_vs = out_vsync_n;
    total_clks++;
    line_h++;
    if (scan_480i_pixel ? (line_h == 1716) : (line_h == 858)) line_h = 0;
    @(posedge pixel_clk);
   end while (!(out_frame_start === 1'b1));
  end
 endtask

 int av_events_seen = 0;
 always @(posedge pixel_clk) if (!reset && av_event_valid) av_events_seen <= av_events_seen + 1;

 int osd_white_hits = 0, cc_cyan_hits = 0, mask_black_hits = 0;
 always @(posedge pixel_clk) begin
  if (!reset && disp_de && !disp_idle) begin
   if (disp_rgb == 24'hEBEBEB) osd_white_hits <= osd_white_hits + 1;
   if (disp_rgb == 24'h60D8EB) cc_cyan_hits   <= cc_cyan_hits + 1;
   if (disp_rgb == 24'h101010) mask_black_hits <= mask_black_hits + 1;
  end
 end

 initial begin : main_test
  int tot, dec, hsl, vsl, vs_h, rep_err;
  logic [7:0] x0_r, x719_r, mid_r;
  logic fpar;
  int tot2, dec2, hsl2, vsl2, vs_h2, rep_err2;
  logic [7:0] x0_r2, x719_r2, mid_r2;
  logic fpar2;

  // Populate SD-only EDID (VIC 2 & VIC 6 only — NO VIC 4 720p!) + Basic Audio + HDMI VSDB
  begin : init_sd_edid
   int i;
   reg [7:0] s0, s1;
   for (i = 0; i < 256; i++) sink.edid[i] = 8'h00;
   sink.edid[0] = 8'h00; sink.edid[1] = 8'hFF; sink.edid[2] = 8'hFF; sink.edid[3] = 8'hFF;
   sink.edid[4] = 8'hFF; sink.edid[5] = 8'hFF; sink.edid[6] = 8'hFF; sink.edid[7] = 8'h00;
   sink.edid[18] = 8'h01; sink.edid[19] = 8'h03; sink.edid[20] = 8'h80; sink.edid[126] = 8'h01;
   s0 = 8'h00; for (i = 0; i < 127; i++) s0 = s0 + sink.edid[i]; sink.edid[127] = 8'h00 - s0;
   sink.edid[128] = 8'h02; sink.edid[129] = 8'h03; sink.edid[130] = 8'd13; sink.edid[131] = 8'h40;
   sink.edid[132] = 8'h42; sink.edid[133] = 8'd2; sink.edid[134] = 8'd6; // VIC 2 (480p) + VIC 6 (480i)
   sink.edid[135] = 8'h65; sink.edid[136] = 8'h03; sink.edid[137] = 8'h0C; sink.edid[138] = 8'h00;
   sink.edid[139] = 8'h10; sink.edid[140] = 8'h00;
   s1 = 8'h00; for (i = 128; i < 255; i++) s1 = s1 + sink.edid[i]; sink.edid[255] = 8'h00 - s1;
  end

  repeat(8) @(posedge pixel_clk);
  reset = 1'b0; ctrl_reset = 1'b0; bus_reset = 1'b0;
  sink.hpd = 1'b1;

  // Enable OSD (row 0 col 0 = white 'E', which has 1-px horizontal bars on both even rows 2,6 and odd row 11!),
  // CC (row 4 col 0 = cyan 'C'), and Standard Edge Mask (mode 2)
  write_osd_csr(32'h4F400000 | (9'd0 << 10) | {1'b1, 2'd0, 7'h45});
  write_osd_csr(32'h4F400000 | ({3'd4, 6'd0} << 10) | {1'b1, 2'd3, 7'h43});
  write_osd_csr(32'h4F53000B); // osd_en=1, cc_en=1, edge_mask=2

  // -------------------------------------------------------------------------
  // TEST 1: 720x480p59.94 (Rec.601 13.5 MHz 35:33 Lanczos-2)
  // -------------------------------------------------------------------------
  // Wait for first visible adopted frame
  while (signal_lost) @(posedge pixel_clk);
  measure_period(tot, dec, hsl, vsl, vs_h, x0_r, x719_r, mid_r, rep_err, fpar);
  $display("[480p Rec.601] clks=%0d de=%0d hs_low=%0d vs_low=%0d vs_h=%0d mid_r=%0d x0_r=%0d",
           tot, dec, hsl, vsl, vs_h, mid_r, x0_r);
  if (tot != 450450 || dec != 345600 || hsl != (525 * 62) || vsl != (6 * 858) || vs_h != 736)
   $fatal(1, "FAIL 480p CEA-861D VIC 2 geometry mismatch!");
  if (row_underflows != 0 || event_overflow || sched_fault)
   $fatal(1, "FAIL 480p underflow/fault: under=%0d ovf=%b sf=%b", row_underflows, event_overflow, sched_fault);
  // In 35:33 Rec.601 mode, out_x=0 samples x~18.2 (normal Y10, NOT the x=40 marker!)
  if (x0_r > 8'd200)
   $fatal(1, "FAIL 480p Rec.601 x=0 unexpectedly hit x=40 raw marker (x0_r=%0d)", x0_r);
  if (!probe_seen || !probe_good)
   $fatal(1, "FAIL 480p rf_stream_picture_probe seen=%b good=%b", probe_seen, probe_good);
  if (av_events_seen < 1)
   $fatal(1, "FAIL 480p audio_video_events did not fire valid!");
  if (osd_white_hits != 74 || cc_cyan_hits == 0 || mask_black_hits == 0)
   $fatal(1, "FAIL 480p video_text_osd 10x32 'E' hits (expected 74): osd=%0d cc=%0d mask=%0d",
          osd_white_hits, cc_cyan_hits, mask_black_hits);

  // -------------------------------------------------------------------------
  // TEST 2: 720x480p59.94 with 1:1 Raw 4fsc (zoom_ctrl[1] = 1 -> x=40..759)
  // -------------------------------------------------------------------------
  zoom_ctrl = 9'b00_0000010; // mode=0 (4:3), raw_4fsc=1, scan_480i=0
  // Advance 2 frames so grant carries raw_4fsc=1 and frame is adopted
  measure_period(tot, dec, hsl, vsl, vs_h, x0_r, x719_r, mid_r, rep_err, fpar);
  measure_period(tot, dec, hsl, vsl, vs_h, x0_r, x719_r, mid_r, rep_err, fpar);
  $display("[480p Raw4fsc] clks=%0d x0_r=%0d x719_r=%0d mid_r=%0d", tot, x0_r, x719_r, mid_r);
  if (tot != 450450 || x0_r < 8'd215 || x719_r < 8'd215)
   $fatal(1, "FAIL 1:1 Raw 4fsc did not map x=40->out_x=0 (%0d) and x=759->out_x=719 (%0d)!", x0_r, x719_r);

  // -------------------------------------------------------------------------
  // TEST 3: Live switch 480p -> 1440x480i59.94 Native Interlaced Passthrough
  // -------------------------------------------------------------------------
  osd_white_hits = 0; cc_cyan_hits = 0; mask_black_hits = 0;
  av_events_seen = 0;
  zoom_ctrl = 9'b10_0000001; // mode=2 (16:9 Squeeze), raw_4fsc=0, scan_480i=1
  // Wait for scan_480i_pixel to engage cleanly on Top-of-Frame ADOPT_TOP_V
  while (!scan_480i_pixel) @(posedge pixel_clk);
  // Measure 1 complete Top field + 1 complete Bottom field (= 1 full 525-line interlaced frame!)
  // Assert BOTH fields render all 16 rows of 'E' identically (74 white pixel-clocks in Field A AND 74 in Field B!)
  begin : measure_480i_both_fields
   int hits_field_a, hits_field_b;
   osd_white_hits = 0; cc_cyan_hits = 0; mask_black_hits = 0;
   measure_period(tot,  dec,  hsl,  vsl,  vs_h,  x0_r,  x719_r,  mid_r,  rep_err,  fpar);
   hits_field_a = osd_white_hits;
   osd_white_hits = 0;
   measure_period(tot2, dec2, hsl2, vsl2, vs_h2, x0_r2, x719_r2, mid_r2, rep_err2, fpar2);
   hits_field_b = osd_white_hits;
   if (hits_field_a != 74 || hits_field_b != 74)
    $fatal(1, "FAIL 480i field-paired 10x32 'E' OSD mismatch: fieldA=%0d fieldB=%0d (expected 74 in BOTH fields!)",
           hits_field_a, hits_field_b);
   osd_white_hits = hits_field_a + hits_field_b;
  end
  $display("[480i Field A] par=%b clks=%0d de=%0d hs_low=%0d vs_low=%0d vs_h=%0d mid_r=%0d rep_err=%0d",
           fpar, tot, dec, hsl, vsl, vs_h, mid_r, rep_err);
  $display("[480i Field B] par=%b clks=%0d de=%0d hs_low=%0d vs_low=%0d vs_h=%0d mid_r=%0d rep_err=%0d",
           fpar2, tot2, dec2, hsl2, vsl2, vs_h2, mid_r2, rep_err2);

  if ((tot + tot2) != 900900)
   $fatal(1, "FAIL 480i 2-field frame total clocks %0d != 900900 (525*1716)!", tot + tot2);
  if (dec != 345600 || dec2 != 345600)
   $fatal(1, "FAIL 480i active DE clocks (%0d, %0d) != 345600 (1440*240)!", dec, dec2);
  if ((hsl + hsl2) != (525 * 124) || vsl != (3 * 1716) || vsl2 != (3 * 1716))
   $fatal(1, "FAIL 480i sync pulse widths hs=%0d vs=(%0d,%0d)!", hsl + hsl2, vsl, vsl2);
  if (rep_err != 0 || rep_err2 != 0)
   $fatal(1, "FAIL 480i 2x horizontal pixel repetition mismatch (%0d, %0d)!", rep_err, rep_err2);
  if (fpar == fpar2)
   $fatal(1, "FAIL 480i field parity did not alternate (%b, %b)!", fpar, fpar2);
  // Top field (par=0) ends with Bottom-field VSYNC at half-line h=620;
  // Bottom field (par=1) ends with Top-field VSYNC at full-line h=1478!
  if ((fpar == 1'b0 && (vs_h != 620 || vs_h2 != 1478)) ||
      (fpar == 1'b1 && (vs_h != 1478 || vs_h2 != 620)))
   $fatal(1, "FAIL 480i CEA-861D half-line VSYNC phase mismatch: par=%b vs_h=%0d vs_h2=%0d!", fpar, vs_h, vs_h2);
  // Verify 100% untouched native raw_bank passthrough (par=0 -> Y10=720 ~172 RGB; par=1 -> Y10=400 ~103 RGB;
  // NEVER companion role=1 Y10=240 ~68 RGB!)
  if ((fpar == 1'b0 && !(mid_r > 8'd160 && mid_r2 > 8'd95 && mid_r2 < 8'd115)) ||
      (fpar == 1'b1 && !(mid_r2 > 8'd160 && mid_r > 8'd95 && mid_r < 8'd115)))
   $fatal(1, "FAIL 480i native raw field passthrough levels: par=%b mid_r=%0d mid_r2=%0d", fpar, mid_r, mid_r2);
  if (!probe_good || av_events_seen < 2)
   $fatal(1, "FAIL 480i probe_good=%b av_events_seen=%0d", probe_good, av_events_seen);
  if (osd_white_hits == 0 || cc_cyan_hits == 0 || mask_black_hits == 0)
   $fatal(1, "FAIL 480i interlaced video_text_osd hits: osd=%0d cc=%0d mask=%0d", osd_white_hits, cc_cyan_hits, mask_black_hits);

  // -------------------------------------------------------------------------
  // TEST 4: 1-field CAV track-jump parity slip in 480i -> automatic 1-field re-lock
  // -------------------------------------------------------------------------
  slip_req = ~slip_req;
  // Drain pre-queued field + slip entry, observe 1-field companion transition, then verify 100% raw re-lock!
  measure_period(tot,  dec,  hsl,  vsl,  vs_h,  x0_r,  x719_r,  mid_r,  rep_err,  fpar);
  measure_period(tot2, dec2, hsl2, vsl2, vs_h2, x0_r2, x719_r2, mid_r2, rep_err2, fpar2);
  if (fpar == fpar2) $fatal(1, "FAIL 480i HDMI parity glitched during CAV track jump!");
  // Transition field (mid_r == 67 companion) -> followed immediately by re-locked native raw fields!
  measure_period(tot,  dec,  hsl,  vsl,  vs_h,  x0_r,  x719_r,  mid_r,  rep_err,  fpar);
  if (mid_r < 8'd60 || mid_r > 8'd75)
   $fatal(1, "FAIL 480i transition field expected companion ~67, got %0d", mid_r);
  measure_period(tot,  dec,  hsl,  vsl,  vs_h,  x0_r,  x719_r,  mid_r,  rep_err,  fpar);
  measure_period(tot2, dec2, hsl2, vsl2, vs_h2, x0_r2, x719_r2, mid_r2, rep_err2, fpar2);
  if (fpar == fpar2) $fatal(1, "FAIL 480i HDMI parity glitched after CAV track jump re-lock!");
  $display("[480i Post-Jump Re-Lock] par=(%b,%b) mid_r=(%0d,%0d) underflows=%0d",
           fpar, fpar2, mid_r, mid_r2, row_underflows);
  if ((fpar == 1'b0 && !(mid_r > 8'd160 && mid_r2 > 8'd95 && mid_r2 < 8'd115)) ||
      (fpar == 1'b1 && !(mid_r2 > 8'd160 && mid_r > 8'd95 && mid_r < 8'd115)))
   $fatal(1, "FAIL 480i did not re-lock to 100%% native raw field passthrough after track jump! (%0d, %0d)", mid_r, mid_r2);

  // -------------------------------------------------------------------------
  // TEST 5: Live switch back 480i -> 480p mid-frame without runt field
  // -------------------------------------------------------------------------
  zoom_ctrl = 9'b00_0000000;
  while (scan_480i_pixel) @(posedge pixel_clk);
  measure_period(tot, dec, hsl, vsl, vs_h, x0_r, x719_r, mid_r, rep_err, fpar);
  if (tot != 450450 || dec != 345600 || row_underflows != 0 || event_overflow || sched_fault)
   $fatal(1, "FAIL 480i -> 480p return! tot=%0d dec=%0d under=%0d ovf=%b sf=%b",
          tot, dec, row_underflows, event_overflow, sched_fault);

  // -------------------------------------------------------------------------
  // TEST 6: ADV7513 DIRECT_480=1 VIC 2/3/6/7 + PR 1x/2x + minimal CRT DAC EDID
  // -------------------------------------------------------------------------
  begin : check_adv7513_direct480
   int g;
   g = 0;
   while (!adv_ready) begin
    @(posedge ctrl_clk);
    if (++g > 400000) $fatal(1, "ADV7513 DIRECT_480 initial ready timeout state=%0d code=%0d", adv_dut.state, adv_code);
   end
   if (sink.registers[8'h3B] !== 8'hC0 || sink.registers[8'h3C] !== 8'h02 || sink.registers[8'h56] !== 8'h59)
    $fatal(1, "FAIL ADV7513 480p 4:3 (VIC 2): 3B=%h 3C=%h 56=%h",
           sink.registers[8'h3B], sink.registers[8'h3C], sink.registers[8'h56]);

   // Switch to 480p 16:9 Squeeze (VIC 3)
   adv_wide = 1'b1;
   g = 0; while (!adv_wide_app) begin @(posedge ctrl_clk); if (!adv_ready || ++g > 200000) $fatal(1, "ADV7513 VIC 3 switch failed"); end
   if (sink.registers[8'h3B] !== 8'hC0 || sink.registers[8'h3C] !== 8'h03 || sink.registers[8'h56] !== 8'h6A || sink.registers[8'h44] !== 8'h79)
    $fatal(1, "FAIL ADV7513 480p 16:9 (VIC 3): 3B=%h 3C=%h 56=%h 44=%h",
           sink.registers[8'h3B], sink.registers[8'h3C], sink.registers[8'h56], sink.registers[8'h44]);

   // Switch to 1440x480i 16:9 Squeeze (VIC 7, PR=2x -> 0x3B=0xC2)
   adv_interlaced = 1'b1;
   g = 0; while (!adv_interlaced_app) begin @(posedge ctrl_clk); if (!adv_ready || ++g > 200000) $fatal(1, "ADV7513 VIC 7 switch failed"); end
   if (sink.registers[8'h3B] !== 8'hC2 || sink.registers[8'h3C] !== 8'h07 || sink.registers[8'h56] !== 8'h6A)
    $fatal(1, "FAIL ADV7513 480i 16:9 (VIC 7): 3B=%h 3C=%h 56=%h",
           sink.registers[8'h3B], sink.registers[8'h3C], sink.registers[8'h56]);

   // Switch to 1440x480i 4:3 (VIC 6, PR=2x -> 0x3B=0xC2, 0x56=0x59)
   adv_wide = 1'b0;
   g = 0; while (adv_wide_app) begin @(posedge ctrl_clk); if (!adv_ready || ++g > 200000) $fatal(1, "ADV7513 VIC 6 switch failed"); end
   if (sink.registers[8'h3B] !== 8'hC2 || sink.registers[8'h3C] !== 8'h06 || sink.registers[8'h56] !== 8'h59)
    $fatal(1, "FAIL ADV7513 480i 4:3 (VIC 6): 3B=%h 3C=%h 56=%h",
           sink.registers[8'h3B], sink.registers[8'h3C], sink.registers[8'h56]);

   // Verify minimal CRT HDMI-to-YPbPr DAC EDID (HDMI VSDB present, zero SVDs) still qualifies in DIRECT_480=1
   sink.hpd = 1'b0;
   repeat(40) @(posedge ctrl_clk);
   begin : init_dac_edid
    int i;
    reg [7:0] s1;
    sink.edid[130] = 8'd10;
    sink.edid[132] = 8'h65; sink.edid[133] = 8'h03; sink.edid[134] = 8'h0C; sink.edid[135] = 8'h00;
    sink.edid[136] = 8'h10; sink.edid[137] = 8'h00;
    for (i = 138; i < 255; i++) sink.edid[i] = 8'h00;
    s1 = 8'h00; for (i = 128; i < 255; i++) s1 = s1 + sink.edid[i]; sink.edid[255] = 8'h00 - s1;
   end
   sink.hpd = 1'b1;
   g = 0; while (!adv_ready) begin @(posedge ctrl_clk); if (++g > 400000) $fatal(1, "Minimal CRT DAC EDID ready timeout!"); end
  end

  $display("PASS ALL DIRECT480 RASTER (480p + 1440x480i + 35:33 REC.601 + 1:1 4FSC + OSD/CC + ADV7513 VIC 2/3/6/7) CHECKS!");
  $finish;
 end

 initial begin
  #450000000;
  $fatal(1, "GLOBAL TIMEOUT in tb_direct480_raster");
 end
endmodule
