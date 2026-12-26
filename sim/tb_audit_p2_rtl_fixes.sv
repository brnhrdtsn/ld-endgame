`timescale 1ns/1ps
// Self-checking regression testbench for Phase 2 RTL audit fixes:
//   R-1: neural_cached_raster FINISH vs h==0 && v==720 frame_request collision & !event_ready drop
//   R-2: neural_cached_raster tail-row retirement during v=720..744 blanking (space gate)
//   R-12: efm_clock_recovery simultaneous push && pop at queued==4 (8-entry M20K avoids RW collision)
//   R-13: audio_video_events fresh field_rf release without signal_lost blackout
//   R-14: efm_dma_endpoint unexpected bid!=0 fault transitions cleanly to IDLE / quiesced==1
module tb_audit_p2_rtl_fixes;
 int errors = 0;

 // =========================================================================
 // 1. R-1 & R-2: neural_cached_raster
 // =========================================================================
 logic pclk = 1'b0, preset = 1'b1;
 always #6.742 pclk = ~pclk;

 logic [79:0] r_cmd = 80'd0;
 logic        r_cmd_valid = 1'b0;
 wire         r_cmd_take;
 wire  [17:0] r_evt_data;
 wire         r_evt_valid;
 logic        r_evt_ready = 1'b1;
 wire         r_cache_read;
 wire  [1:0]  r_cache_slot;
 wire  [9:0]  r_cache_x;
 logic        r_cache_valid = 1'b0;
 logic [2*(2+3*8)-1:0] r_cache_data = '0;
 wire  [23:0] r_rgb;
 wire         r_de, r_hs, r_vs, r_good, r_cgood, r_fs, r_par, r_siglost, r_ovf;
 wire  [63:0] r_field;
 wire  [10:0] r_x, r_y;
 wire  [2:0]  r_flags;
 wire  [31:0] r_under, r_rep;
 wire  [8:0]  r_zoom_app;

 neural_cached_raster #(
  .WIDTH(800), .ROWS(240), .PX_BITS(8), .YCBCR10(1'b0)
 ) u_raster (
  .pixel_clk(pclk), .reset(preset), .film_request(1'b0), .film_mode(),
  .command(r_cmd), .command_valid(r_cmd_valid), .command_take(r_cmd_take),
  .event_data(r_evt_data), .event_valid(r_evt_valid), .event_ready(r_evt_ready),
  .cache_read(r_cache_read), .cache_slot(r_cache_slot), .cache_x(r_cache_x),
  .cache_valid(r_cache_valid), .cache_data(r_cache_data),
  .out_rgb(r_rgb), .out_de(r_de), .out_hsync_n(r_hs), .out_vsync_n(r_vs),
  .out_good(r_good), .out_colour_good(r_cgood), .out_frame_start(r_fs),
  .out_parity(r_par), .out_field(r_field), .out_x(r_x), .out_y(r_y),
  .video_pixel_flags(r_flags), .row_underflows(r_under), .frames_repeated(r_rep),
  .signal_lost(r_siglost), .event_overflow(r_ovf),
  .zoom_ctrl(9'd60), .zoom_applied(r_zoom_app)
 );

 always_ff @(posedge pclk) begin
  if (preset) begin
   r_cache_valid <= 1'b0;
   r_cache_data  <= '0;
  end else begin
   r_cache_valid <= r_cache_read;
   r_cache_data  <= {2'b11, 24'h808080, 2'b11, 24'h808080};
  end
 end

 // =========================================================================
 // 2. R-12: efm_clock_recovery
 // =========================================================================
 logic clk80 = 1'b0;
 always #6.25 clk80 = ~clk80;

 logic efm_rst = 1'b1, efm_in_valid = 1'b0;
 logic signed [15:0] efm_in_sample = 16'sd0;
 logic [63:0] efm_in_index = 64'd0;
 wire efm_out_valid, efm_out_break, efm_fault, efm_idle;
 wire [3:0] efm_out_t;
 wire [63:0] efm_out_src_end;
 wire [1:0] efm_out_frac;

 efm_clock_recovery u_efm_cr (
  .clk(clk80), .reset(efm_rst), .in_valid(efm_in_valid), .in_sample(efm_in_sample),
  .in_index(efm_in_index), .out_valid(efm_out_valid), .out_t(efm_out_t),
  .out_source_end(efm_out_src_end), .out_fraction(efm_out_frac),
  .out_break(efm_out_break), .fault(efm_fault), .idle(efm_idle)
 );

 // =========================================================================
 // 3. R-13: audio_video_events
 // =========================================================================
 logic ave_rst = 1'b1, ave_sig_lost = 1'b0, ave_disp_idle = 1'b0, ave_disp_start = 1'b0, ave_de = 1'b0, ave_par = 1'b0;
 logic [63:0] ave_field_rf = 64'd0;
 wire ave_valid, ave_out_par;
 wire [63:0] ave_out_rf;

 audio_video_events u_ave (
  .pixel_clk(pclk), .reset(ave_rst), .signal_lost(ave_sig_lost), .display_idle(ave_disp_idle),
  .display_start(ave_disp_start), .hdmi_de(ave_de), .parity(ave_par), .field_rf(ave_field_rf),
  .valid(ave_valid), .out_parity(ave_out_par), .out_rf(ave_out_rf)
 );

 // =========================================================================
 // 4. R-14: efm_dma_endpoint
 // =========================================================================
 logic dma_rst = 1'b1, dma_stop = 1'b0, dma_live = 1'b1;
 logic [5:0] dma_addr = 6'd0;
 logic dma_rd = 1'b0, dma_wr = 1'b0;
 logic [31:0] dma_wdata = 32'd0;
 logic [3:0] dma_be = 4'hF;
 wire [31:0] dma_rdata;
 wire dma_waitreq, dma_in_ready, dma_sreset, dma_quiesced, dma_fault, dma_running;
 wire [3:0] dma_fcode;
 logic dma_in_valid = 1'b0;
 logic [63:0] dma_in_word = 64'd0;
 wire [31:0] dma_awaddr; wire [7:0] dma_awlen, dma_awuser, dma_wuser;
 wire [2:0] dma_awsize, dma_awprot; wire [1:0] dma_awburst; wire [4:0] dma_awid;
 wire [3:0] dma_awcache, dma_awqos; wire dma_awlock, dma_awvalid, dma_wlast, dma_wvalid, dma_bready;
 wire [255:0] dma_axi_wdata; wire [31:0] dma_wstrb;
 logic dma_awready = 1'b1, dma_wready = 1'b1, dma_bvalid = 1'b0;
 logic [4:0] dma_bid = 5'd0;
 logic [1:0] dma_bresp = 2'd0;

 efm_dma_endpoint u_dma (
  .clk(clk80), .reset(dma_rst), .stop_request(dma_stop), .bridge_live(dma_live),
  .csr_address(dma_addr), .csr_read(dma_rd), .csr_write(dma_wr),
  .csr_writedata(dma_wdata), .csr_byteenable(dma_be),
  .csr_readdata(dma_rdata), .csr_waitrequest(dma_waitreq),
  .in_valid(dma_in_valid), .in_word(dma_in_word), .in_ready(dma_in_ready),
  .stream_reset(dma_sreset), .quiesced(dma_quiesced), .fault(dma_fault),
  .fault_code(dma_fcode), .running(dma_running),
  .awaddr(dma_awaddr), .awlen(dma_awlen), .awsize(dma_awsize), .awburst(dma_awburst),
  .awid(dma_awid), .awcache(dma_awcache), .awqos(dma_awqos), .awprot(dma_awprot),
  .awlock(dma_awlock), .awuser(dma_awuser), .wuser(dma_wuser),
  .awvalid(dma_awvalid), .awready(dma_awready),
  .wdata(dma_axi_wdata), .wstrb(dma_wstrb), .wlast(dma_wlast), .wvalid(dma_wvalid), .wready(dma_wready),
  .bid(dma_bid), .bresp(dma_bresp), .bvalid(dma_bvalid), .bready(dma_bready)
 );

 initial begin
  // =======================================================================
  // Test R-13: audio_video_events fresh field_rf release without signal_lost
  // =======================================================================
  begin
   ave_rst = 1'b1; ave_sig_lost = 1'b0; ave_disp_idle = 1'b0;
   ave_disp_start = 1'b0; ave_de = 1'b1; ave_par = 1'b0; ave_field_rf = 64'h1000;
   repeat (4) @(posedge pclk);
   @(negedge pclk); ave_rst = 1'b0;
   // First display_start with stale field 0x1000: must NOT arm audio yet
   @(negedge pclk); ave_disp_start = 1'b1; ave_field_rf = 64'h1000;
   @(posedge pclk); #1;
   if (ave_valid !== 1'b0) begin $display("FAIL R-13: armed on initial stale field 0x1000"); errors++; end
   @(negedge pclk); ave_disp_start = 1'b0;
   @(posedge pclk); #1;
   if (ave_valid !== 1'b0) begin $display("FAIL R-13: valid asserted after initial stale field"); errors++; end
   // Repeated stale field 0x1000: still must NOT arm
   @(negedge pclk); ave_disp_start = 1'b1; ave_field_rf = 64'h1000;
   @(posedge pclk);
   @(negedge pclk); ave_disp_start = 1'b0;
   @(posedge pclk); #1;
   if (ave_valid !== 1'b0) begin $display("FAIL R-13: valid asserted on repeated stale field"); errors++; end
   // Fresh field 0x2000 arrives (still signal_lost=0): MUST arm and assert valid on the very first fresh field!
   @(negedge pclk); ave_disp_start = 1'b1; ave_field_rf = 64'h2000; ave_par = 1'b1;
   @(posedge pclk); #1;
   if (ave_valid !== 1'b1 || ave_out_rf !== 64'h2000 || ave_out_par !== 1'b1) begin
    $display("FAIL R-13: failed to release on fresh field_rf without signal_lost (valid=%b rf=%h)", ave_valid, ave_out_rf);
    errors++;
   end else begin
    $display("PASS R-13: audio_video_events gated stale field and released cleanly on fresh field_rf");
   end
   @(negedge pclk); ave_disp_start = 1'b0;
  end

  // =======================================================================
  // Test R-14: efm_dma_endpoint bid!=0 fault transitions to IDLE/quiesced
  // =======================================================================
  begin
   dma_rst = 1'b1;
   repeat (4) @(posedge clk80);
   @(negedge clk80); dma_rst = 1'b0;
   // Program base address (reg 2), monotonic session (reg 3 = 1), and start (reg 1 = 1)
   @(negedge clk80); dma_wr = 1'b1; dma_addr = 6'd2; dma_wdata = 32'h1000_0000; @(posedge clk80);
   @(negedge clk80); dma_wr = 1'b1; dma_addr = 6'd3; dma_wdata = 32'd1;         @(posedge clk80);
   @(negedge clk80); dma_wr = 1'b1; dma_addr = 6'd1; dma_wdata = 32'd1;         @(posedge clk80);
   @(negedge clk80); dma_wr = 1'b0;
   // Feed 4 64-bit words (1 32-byte beat)
   for (int w = 0; w < 4; w++) begin
    @(negedge clk80); dma_in_valid = 1'b1; dma_in_word = 64'hCAFE_0000 + w;
    @(posedge clk80);
   end
   @(negedge clk80); dma_in_valid = 1'b0;
   // Wait until RESPONSE (bready == 1)
   for (int g = 0; g < 20 && !dma_bready; g++) @(posedge clk80);
   if (!dma_bready) begin $display("FAIL R-14: DMA never reached RESPONSE state"); errors++; end
   // Return unexpected bid != 0
   @(negedge clk80); dma_bvalid = 1'b1; dma_bid = 5'd3; dma_bresp = 2'b00;
   @(posedge clk80);
   @(negedge clk80); dma_bvalid = 1'b0;
   @(posedge clk80); #1;
   if (!dma_fault || dma_fcode !== 4'd3 || !dma_quiesced) begin
    $display("FAIL R-14: bid!=0 left DMA wedged (fault=%b fcode=%0d quiesced=%b)", dma_fault, dma_fcode, dma_quiesced);
    errors++;
   end else begin
    $display("PASS R-14: efm_dma_endpoint bid!=0 fault cleanly returned to IDLE/quiesced=1");
   end
  end

  // =======================================================================
  // Test R-12: efm_clock_recovery simultaneous push && pop at queued==4
  // =======================================================================
  begin
   automatic int saw_sim_push_pop = 0;
   automatic int rw_addr_coll = 0;
   efm_rst = 1'b1; efm_in_valid = 1'b0; efm_in_sample = 16'sd1000; efm_in_index = 64'd0;
   repeat (4) @(posedge clk80);
   @(negedge clk80); efm_rst = 1'b0;
   // Establish positive previous sample
   @(negedge clk80); efm_in_valid = 1'b1; efm_in_sample = 16'sd1000; efm_in_index = 64'd10;
   @(posedge clk80);
   // Crossing #1 (starts DIVIDE immediately on next cycle via pop, so queue stays busy for 5 cycles)
   // Follow immediately with 4 back-to-back crossings while state!=IDLE to fill queued==4,
   // then inject Crossing #5 on the exact cycle state returns to IDLE && queued==4!
   for (int n = 1; n <= 35; n++) begin
    @(negedge clk80);
    efm_in_valid = 1'b1;
    efm_in_index = 64'd10 + 64'(n);
    if (n <= 5 || (u_efm_cr.state == u_efm_cr.IDLE && u_efm_cr.queued == 3'd4)) begin
     efm_in_sample = -efm_in_sample;
    end
    #1;
    // Observe active simultaneous push && pop at queued==4 BEFORE the posedge consumes pop!
    if (u_efm_cr.push && u_efm_cr.pop && u_efm_cr.queued == 3'd4) begin
     saw_sim_push_pop++;
     if (u_efm_cr.write_ptr === u_efm_cr.read_ptr) rw_addr_coll++;
    end
    @(posedge clk80);
   end
   @(negedge clk80); efm_in_valid = 1'b0;
   repeat (60) @(posedge clk80);
   if (efm_fault || saw_sim_push_pop == 0 || rw_addr_coll != 0) begin
    $display("FAIL R-12: efm_clock_recovery sim_push_pop=%0d rw_coll=%0d fault=%b",
             saw_sim_push_pop, rw_addr_coll, efm_fault);
    errors++;
   end else begin
    $display("PASS R-12: efm_clock_recovery simultaneous push&&pop at queued==4 (%0d hits, 0 RW collisions, fault=0)",
             saw_sim_push_pop);
   end
  end

  // =======================================================================
  // Test R-1 & R-2: neural_cached_raster FINISH vs frame_request & v=720..744 space
  // =======================================================================
  begin
   automatic int saw_frame_req_720 = 0;
   automatic int saw_retire_after_720 = 0;
   automatic int saw_tail_retire_in_vblank = 0;
   preset = 1'b1; r_evt_ready = 1'b1; r_cmd_valid = 1'b0;
   repeat (4) @(posedge pclk);
   @(negedge pclk); preset = 1'b0;

   // Force exact R-1 scenario: active=1, state=FINISH with hdone/hx_pipe[3]==959/load_done all ready,
   // make_row=1 (make_row[0]=1 -> retires row 0), h==0, v==720, AND event_ready==1 ->
   // frame_request (2'b00) MUST emit on h==0,v==720, and pending retire (2'b10, row 0) MUST emit
   // on the next event_ready cycle without drop or overwrite!
   force u_raster.h           = 12'd0;
   force u_raster.v           = 10'd720;
   force u_raster.active      = 1'b1;
   force u_raster.visible     = 1'b1;
   force u_raster.epoch       = 8'h5A;
   force u_raster.make_row    = 9'd1;
   force u_raster.state       = 2'd2; // FINISH
   force u_raster.retire_pend = 1'b0;
   force u_raster.hdone       = 1'b1;
   force u_raster.hx_pipe[3]  = 11'd959;
   force u_raster.load_done   = 1'b1;
   @(negedge pclk);
   release u_raster.h;
   release u_raster.v;
   release u_raster.active;
   release u_raster.visible;
   release u_raster.epoch;
   release u_raster.make_row;
   release u_raster.state;
   release u_raster.retire_pend;
   // Keep hdone/hx_pipe[3]/load_done forced through the colliding posedge so FINISH executes on (0,720)!
   @(posedge pclk); #1;
   release u_raster.hdone;
   release u_raster.hx_pipe[3];
   release u_raster.load_done;
   if (r_evt_valid && r_evt_data[17:16] == 2'b00) saw_frame_req_720 = 1;
   else begin $display("FAIL R-1: frame_request clobbered on h==0,v==720! valid=%b data=%h", r_evt_valid, r_evt_data); errors++; end

   // Hold event_ready=0 for 2 cycles to also test !event_ready backpressure on retire_pend!
   @(negedge pclk); r_evt_ready = 1'b0;
   repeat (2) @(posedge pclk);
   @(negedge pclk); r_evt_ready = 1'b1;
   for (int c = 0; c < 6; c++) begin
    @(posedge pclk); #1;
    if (r_evt_valid && r_evt_data[17:16] == 2'b10 && r_evt_data[15:8] == 8'h5A && r_evt_data[7:0] == 8'd0)
     saw_retire_after_720 = 1;
   end
   if (!saw_retire_after_720) begin
    $display("FAIL R-1: deferred retire event was lost after h==0,v==720 + !event_ready!");
    errors++;
   end else if (saw_frame_req_720) begin
    $display("PASS R-1: neural_cached_raster preserved frame_request at (0,720) AND delivered deferred retire under backpressure");
   end

   // Test R-2: verify space==1 during v=722 (v>=720 && v<745) with visible=1, make_row=478 so tail row loads & retires!
   @(negedge pclk); preset = 1'b1;
   repeat (2) @(posedge pclk);
   @(negedge pclk); preset = 1'b0;
   force u_raster.h               = 12'd10;
   force u_raster.v               = 10'd722;
   force u_raster.active          = 1'b1;
   force u_raster.visible         = 1'b1;
   force u_raster.epoch           = 8'h3C;
   force u_raster.make_row        = 9'd478;
   force u_raster.state           = 2'd0; // IDLE
   force u_raster.grant_present   = 4'b1111;
   force u_raster.grant_epoch[3]  = 8'h3C;
   force u_raster.grant_row[3]    = 8'd239; // make_row[8:1] = 239
   force u_raster.grant_good[3]   = 1'b1;
   @(posedge pclk); #1;
   if (u_raster.space !== 1'b1) begin
    $display("FAIL R-2: space==0 during v=722 blanking (tail row 478 deadlocked!)");
    errors++;
   end
   release u_raster.h;
   release u_raster.v;
   release u_raster.active;
   release u_raster.visible;
   release u_raster.epoch;
   release u_raster.make_row;
   release u_raster.state;
   release u_raster.grant_present;
   release u_raster.grant_epoch[3];
   release u_raster.grant_row[3];
   release u_raster.grant_good[3];
   // Run up to 2500 cycles so row 478 and row 479 filter and retire row 239 during v=722..724!
   for (int c = 0; c < 2500; c++) begin
    @(posedge pclk); #1;
    if (r_evt_valid && r_evt_data[17:16] == 2'b10 && r_evt_data[15:8] == 8'h3C && r_evt_data[7:0] == 8'd239) begin
     saw_tail_retire_in_vblank = 1;
     break;
    end
   end
   if (!saw_tail_retire_in_vblank) begin
    $display("FAIL R-2: tail row 239 did not retire during v=720..744 blanking!");
    errors++;
   end else begin
    $display("PASS R-2: neural_cached_raster space==1 in v=720..744 retired tail row 239 cleanly");
   end
  end

  if (errors != 0) $fatal(1, "FAIL tb_audit_p2_rtl_fixes (%0d errors)", errors);
  $display("PASS ALL AUDIT PHASE 2 RTL FIXES (R-1, R-2, R-12, R-13, R-14)!");
  $finish;
 end
endmodule
