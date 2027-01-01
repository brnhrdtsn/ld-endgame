// Optional word28 (byte offset 112) & word26 (byte offset 104) on the ACT1/PCM1 aperture. No HPS IP regen.
// Word 28 signature 0x444E ("DN"):
//   Writes: 0x444E0000 | (ire0_mode << 14) | (rf_mtf_mode << 12) | (dehalo_mode[1:0] << 8) | (c_mode[1:0] << 2) | y_mode[1:0]
//   Reads:  {16'h444E, ire0_app, ire0_req, rf_mtf_app, rf_mtf_req, dehalo_app[1:0], dehalo_req[1:0],
//            c_app[1:0], y_app[1:0], c_req[1:0], y_req[1:0]}
// Word 26 signature 0x4354 ("CT") + Phase 1 RF-EQ / Wideband FM-IIR + Phase 2 control extension:
//   Writes 0x43540000 | cti_mode[1:0]  -> CTI mode (readback 0x4354000x unchanged for old .ko!)
//   Writes 0x52450000 | (commit<<2) | (fm_wb<<1) | rf_eq_en -> A1 RF-EQ & D1 5.4 MHz FM-IIR control
//   Writes 0x52500000 | (idx[2:0]<<17) | (imag<<16) | coeff_q14[15:0] -> A1 shadow tap write
//   Writes 0x50320000 | (b5_slope[3:0]<<8) | (b5_en<<4) | (cfl_en<<3) | (asym_iq<<2) | (yc_align<<1) | rfsic_en -> Phase 2 control
//   Writes 0x5A4D0000 | (zoom_mode[1:0]<<7) | zoom_vstart[6:0] -> Aspect/Zoom (0=4:3, 1=16:9 Letterbox, 2=16:9 Squeeze LD) + vshift (0..120, default 60)
//   Writes 0x444F0000 | doc_mode[1:0] -> Dropout Concealment mode (0=Off, 1=Normal [default], 2=Heavy Rot)
//   Readback of RF-EQ/FM-WB status & 256-burst telemetry is exposed via vbi_philips_csr sel=8..13;
//   Phase 2 status & telemetry (Y/C lag, B5 noise floor, RF-SIC lock/weights) via sel=14..15;
//   Zoom requested/applied status via sel=16; DOC mode & rescue telemetry via sel=22..23.
// Uses independent ipm_cdc_1clk_sync chains plus a 4-cycle stability filter in
// core_clk so multi-bit updates cross cleanly with zero CDC bus-skew glitches.
module yiq_dnr_csr #(
 parameter bit PAL_MODE = 1'b0
)(
 input wire bus_clk, bus_reset, core_clk, core_reset,
 input wire read, write,
 input wire [31:0] writedata,
 input wire [3:0] byteenable,
 output wire [31:0] readdata,
 output logic [1:0] y_requested, c_requested, dehalo_requested,
 output logic       rf_mtf_requested,
 output logic       ire0_requested,
 input wire [1:0] y_applied, c_applied,
 input wire [1:0] dehalo_applied = 2'd0,
 input wire       rf_mtf_applied = 1'b0,
 input wire       ire0_applied = 1'b0,
 input wire cti_read = 1'b0, cti_write = 1'b0,
 output wire [31:0] cti_readdata,
 output wire        cti_waitrequest,
 output logic [1:0] cti_requested,
 input wire [1:0] cti_applied = 2'd0,
 output wire [23:0] rf_eq_ctrl_bus,
 output logic [8:0] p2_ctrl_bus,
 output logic [8:0] zoom_ctrl_bus,
 output logic [1:0] doc_mode_requested
);
 logic [9:0] req_bus;
 wire [9:0] req_sync, app_sync;
 logic [9:0] app_core;

 always_ff @(posedge core_clk) begin
  if (core_reset) app_core <= 10'd0;
  else app_core <= {cti_applied, ire0_applied, rf_mtf_applied, dehalo_applied, c_applied, y_applied};
 end

 for (genvar i = 0; i < 10; i++) begin: bits_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) req_u(
   .clk(core_clk), .async_in(req_bus[i]), .sync_out(req_sync[i])
  );
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) app_u(
   .clk(bus_clk), .async_in(app_core[i]), .sync_out(app_sync[i])
  );
 end

 // Coherent 4-cycle stability filter in core_clk (50 ns) before exposing
 // updated {cti_requested, ire0_requested, rf_mtf_requested, dehalo_requested, c_requested, y_requested}.
 logic [9:0] req_prev;
 logic [1:0] stable_cnt;
 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   req_prev <= 10'd0;
   stable_cnt <= 2'd0;
   y_requested <= 2'd0;
   c_requested <= 2'd0;
   dehalo_requested <= 2'd0;
   rf_mtf_requested <= 1'b0;
   ire0_requested <= 1'b0;
   cti_requested <= 2'd0;
  end else begin
   req_prev <= req_sync;
   if (req_sync != req_prev) begin
    stable_cnt <= 2'd0;
   end else if (stable_cnt != 2'd3) begin
    stable_cnt <= stable_cnt + 2'd1;
   end else begin
    y_requested <= req_prev[1:0];
    c_requested <= req_prev[3:2];
    dehalo_requested <= req_prev[5:4];
    rf_mtf_requested <= req_prev[6];
    ire0_requested <= req_prev[7];
    cti_requested <= req_prev[9:8];
   end
  end
 end

 assign readdata = {16'h444E, app_sync[7], req_bus[7], app_sync[6], req_bus[6], app_sync[5:4], req_bus[5:4], app_sync[3:0], req_bus[3:0]};
 assign cti_readdata = {16'h4354, 12'd0, app_sync[9:8], req_bus[9:8]};
 wire valid_write = write && !read && byteenable == 4'hF &&
                    writedata[31:16] == 16'h444E &&
                    writedata[15] == 1'b0 && writedata[13] == 1'b0 &&
                    writedata[11:10] == 2'd0 && writedata[7:4] == 4'd0;
 wire valid_cti_write = cti_write && !cti_read && byteenable == 4'hF &&
                        writedata[31:16] == 16'h4354 &&
                        writedata[15:2] == 14'd0;
 wire valid_rfeq_ctrl = cti_write && !cti_read && byteenable == 4'hF &&
                        writedata[31:16] == 16'h5245 &&
                        writedata[15:3] == 13'd0;
 wire valid_rfeq_tap  = cti_write && !cti_read && byteenable == 4'hF &&
                        writedata[31:20] == 12'h525;
 wire valid_p2_write  = cti_write && !cti_read && byteenable == 4'hF &&
                        writedata[31:16] == 16'h5032 &&
                        writedata[15:12] == 4'd0 && writedata[7:5] == 3'd0;
 localparam logic [6:0] ZOOM_VSTART_MAX = PAL_MODE ? 7'd72 : 7'd120;
 // PAL Direct 576 SD modes encode cleanly in vstart 96..99 (5'b11000 + {raw_4fsc, scan_576i}) with mode 0 (4:3) or 2 (16:9).
 wire pal_sd_vstart_ok = PAL_MODE && (writedata[6:2] == 5'b11000) && (writedata[8:7] != 2'd1);
 wire valid_zoom_write = cti_write && !cti_read && byteenable == 4'hF &&
                         writedata[31:16] == 16'h5A4D &&
                         writedata[15:9] == 7'd0 && writedata[8:7] <= 2'd2 &&
                         ((writedata[6:0] <= ZOOM_VSTART_MAX) || pal_sd_vstart_ok);
 wire valid_doc_write  = cti_write && !cti_read && byteenable == 4'hF &&
                         writedata[31:16] == 16'h444F &&
                         writedata[15:2] == 14'd0 && writedata[1:0] <= 2'd2;

 // DOC mode control bus_clk -> core_clk CDC (0=Off, 1=Normal [default], 2=Heavy Rot)
 localparam logic [1:0] DOC_INIT = 2'd1;
 logic [1:0] doc_req_bus;
 wire  [1:0] doc_req_sync;
 for (genvar dm = 0; dm < 2; dm++) begin: doc_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(DOC_INIT[dm])) u_dm (
   .clk(core_clk), .async_in(doc_req_bus[dm]), .sync_out(doc_req_sync[dm])
  );
 end
 logic [1:0] doc_req_prev;
 logic [1:0] doc_stable_cnt;
 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   doc_req_prev       <= DOC_INIT;
   doc_stable_cnt     <= 2'd0;
   doc_mode_requested <= DOC_INIT;
  end else begin
   doc_req_prev <= doc_req_sync;
   if (doc_req_sync != doc_req_prev) begin
    doc_stable_cnt <= 2'd0;
   end else if (doc_stable_cnt != 2'd3) begin
    doc_stable_cnt <= doc_stable_cnt + 2'd1;
   end else begin
    doc_mode_requested <= doc_req_prev;
   end
  end
 end

 // Zoom control bus_clk -> core_clk CDC (9x ipm_cdc_1clk_sync + 4-cycle stability filter)
 // {zoom_mode[1:0], zoom_vstart[6:0]}, reset {2'd0, 7'd60} (NTSC) / {2'd0, 7'd36} (PAL)
 logic [8:0] zoom_req_bus;
 wire  [8:0] zoom_req_sync;
 localparam logic [8:0] ZOOM_INIT = PAL_MODE ? 9'd36 : 9'd60;
 for (genvar z = 0; z < 9; z++) begin: zoom_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(ZOOM_INIT[z])) u_zm (
   .clk(core_clk), .async_in(zoom_req_bus[z]), .sync_out(zoom_req_sync[z])
  );
 end
 logic [8:0] zoom_req_prev;
 logic [1:0] zoom_stable_cnt;
 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   zoom_req_prev   <= ZOOM_INIT;
   zoom_stable_cnt <= 2'd0;
   zoom_ctrl_bus   <= ZOOM_INIT;
  end else begin
   zoom_req_prev <= zoom_req_sync;
   if (zoom_req_sync != zoom_req_prev) begin
    zoom_stable_cnt <= 2'd0;
   end else if (zoom_stable_cnt != 2'd3) begin
    zoom_stable_cnt <= zoom_stable_cnt + 2'd1;
   end else begin
    zoom_ctrl_bus <= zoom_req_prev;
   end
  end
 end

 // Phase 2 control bus_clk -> core_clk CDC (9x ipm_cdc_1clk_sync + 4-cycle stability filter)
 // {b5_slope[3:0], b5_wiener_en, cfl_en, asym_iq_en, yc_align_en, rfsic_en}, reset slope=4, enables=0
 logic [8:0] p2_req_bus;
 wire  [8:0] p2_req_sync;
 for (genvar p = 0; p < 9; p++) begin: p2_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE((p == 7) ? 1 : 0)) u_p2 (
   .clk(core_clk), .async_in(p2_req_bus[p]), .sync_out(p2_req_sync[p])
  );
 end
 logic [8:0] p2_req_prev;
 logic [1:0] p2_stable_cnt;
 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   p2_req_prev   <= {4'd4, 5'd0};
   p2_stable_cnt <= 2'd0;
   p2_ctrl_bus   <= {4'd4, 5'd0};
  end else begin
   p2_req_prev <= p2_req_sync;
   if (p2_req_sync != p2_req_prev) begin
    p2_stable_cnt <= 2'd0;
   end else if (p2_stable_cnt != 2'd3) begin
    p2_stable_cnt <= p2_stable_cnt + 2'd1;
   end else begin
    p2_ctrl_bus <= p2_req_prev;
   end
  end
 end

 // Phase 1 A1/D1 bus_clk -> core_clk CDC (100% ipm_cdc_1clk_sync -> 0 High DRC!)
 logic        rfeq_en_bus, fm_wb_bus;
 logic        rfeq_commit_tog_bus = 1'b0, rfeq_commit_pend_bus, rfeq_tap_tog_bus = 1'b0, rfeq_tap_pend_bus;
 logic [19:0] rfeq_tap_word_bus; // {idx[2:0], imag, data[15:0]}

 wire        rfeq_en_sync, fm_wb_sync, commit_tog_core, tap_tog_core;
 wire [19:0] tap_word_core;

 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rfeq_en (.clk(core_clk), .async_in(rfeq_en_bus), .sync_out(rfeq_en_sync));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_fm_wb   (.clk(core_clk), .async_in(fm_wb_bus),   .sync_out(fm_wb_sync));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rfeq_cm (.clk(core_clk), .async_in(rfeq_commit_tog_bus), .sync_out(commit_tog_core));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rfeq_tp (.clk(core_clk), .async_in(rfeq_tap_tog_bus),    .sync_out(tap_tog_core));
 for (genvar t = 0; t < 20; t++) begin: rfeq_tap_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_td (.clk(core_clk), .async_in(rfeq_tap_word_bus[t]), .sync_out(tap_word_core[t]));
 end

 logic        commit_seen_core, tap_seen_core;
 logic        commit_ack_tog_core, tap_ack_tog_core;
 logic [1:0]  tap_delay_core;
 logic        tap_wr_pulse_core, tap_commit_pulse_core;
 logic [19:0] tap_word_latched_core;

 wire tap_ack_tog_bus, commit_ack_tog_bus;
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rfeq_tp_ack (.clk(bus_clk), .async_in(tap_ack_tog_core),    .sync_out(tap_ack_tog_bus));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rfeq_cm_ack (.clk(bus_clk), .async_in(commit_ack_tog_core), .sync_out(commit_ack_tog_bus));

 wire rfeq_tap_busy_bus    = rfeq_tap_pend_bus    || (rfeq_tap_tog_bus    != tap_ack_tog_bus);
 wire rfeq_commit_busy_bus = rfeq_commit_pend_bus || (rfeq_commit_tog_bus != commit_ack_tog_bus);
 assign cti_waitrequest    = cti_write && (valid_rfeq_tap || valid_rfeq_ctrl) &&
                             (rfeq_tap_busy_bus || rfeq_commit_busy_bus);

 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   commit_seen_core      <= 1'b0;
   tap_seen_core         <= 1'b0;
   commit_ack_tog_core   <= 1'b0;
   tap_ack_tog_core      <= 1'b0;
   tap_delay_core        <= 2'd0;
   tap_wr_pulse_core     <= 1'b0;
   tap_commit_pulse_core <= 1'b0;
   tap_word_latched_core <= 20'd0;
  end else begin
   tap_wr_pulse_core     <= 1'b0;
   tap_commit_pulse_core <= 1'b0;
   if (tap_delay_core != 2'd0) begin
    tap_delay_core <= tap_delay_core - 2'd1;
    if (tap_delay_core == 2'd1) begin
     tap_word_latched_core <= tap_word_core;
     tap_wr_pulse_core     <= 1'b1;
     tap_ack_tog_core      <= tap_seen_core;
    end
   end else if (tap_tog_core != tap_seen_core) begin
    tap_seen_core  <= tap_tog_core;
    tap_delay_core <= 2'd2; // 2-cycle extra settle lead before latching tap_word_core
   end
   // Wait for any in-flight tap write to settle and commit to ntsc_rf_eq7 before pulsing commit
   if ((commit_tog_core != commit_seen_core) && (tap_delay_core == 2'd0) &&
       (tap_tog_core == tap_seen_core) && !tap_wr_pulse_core) begin
    commit_seen_core      <= commit_tog_core;
    commit_ack_tog_core   <= commit_tog_core;
    tap_commit_pulse_core <= 1'b1;
   end
  end
 end

 assign rf_eq_ctrl_bus = {
  tap_commit_pulse_core,
  tap_wr_pulse_core,
  tap_word_latched_core[19:17], // idx[2:0]
  tap_word_latched_core[16],    // imag
  fm_wb_sync,                   // [17] D1 5.4 MHz wideband FM IIR
  rfeq_en_sync,                 // [16] A1 7-tap RF equalizer enable
  tap_word_latched_core[15:0]   // signed Q14 tap data
 };

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   req_bus             <= 10'd0;
   p2_req_bus          <= {4'd4, 5'd0};
   zoom_req_bus        <= ZOOM_INIT;
   doc_req_bus         <= DOC_INIT;
   rfeq_en_bus         <= 1'b0;
   fm_wb_bus           <= 1'b0;
   rfeq_commit_pend_bus <= 1'b0;
   rfeq_tap_pend_bus    <= 1'b0;
   rfeq_tap_word_bus    <= 20'd0;
  end else begin
   if (rfeq_tap_pend_bus) begin
    // Launch tap toggle 1 bus cycle after tap_word_bus settles
    rfeq_tap_tog_bus  <= ~rfeq_tap_tog_bus;
    rfeq_tap_pend_bus <= 1'b0;
   end else if (rfeq_commit_pend_bus && !rfeq_tap_busy_bus) begin
    // Launch commit toggle strictly after the preceding tap write is acknowledged by core_clk
    rfeq_commit_tog_bus  <= ~rfeq_commit_tog_bus;
    rfeq_commit_pend_bus <= 1'b0;
   end
   if (valid_write)     req_bus[7:0] <= {writedata[14], writedata[12], writedata[9:8], writedata[3:0]};
   if (valid_cti_write) req_bus[9:8] <= writedata[1:0];
   if (valid_p2_write)   p2_req_bus   <= {writedata[11:8], writedata[4:0]};
   if (valid_zoom_write) zoom_req_bus <= writedata[8:0];
   if (valid_doc_write)  doc_req_bus  <= writedata[1:0];
   if (valid_rfeq_ctrl && !cti_waitrequest) begin
    rfeq_en_bus <= writedata[0];
    fm_wb_bus   <= writedata[1];
    if (writedata[2]) rfeq_commit_pend_bus <= 1'b1;
   end
   if (valid_rfeq_tap && !cti_waitrequest) begin
    rfeq_tap_word_bus <= writedata[19:0];
    rfeq_tap_pend_bus <= 1'b1;
   end
  end
 end
endmodule
