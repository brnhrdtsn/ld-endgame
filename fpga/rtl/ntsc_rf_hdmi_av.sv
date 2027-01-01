// Isolated RF -> AXI field store -> native-SD HDMI with transmitter control.
// Core/AXI clocks and memory PHY remain external. ADC input remains simulated.
module ntsc_rf_hdmi_av #(
 parameter logic [63:0] AUDIO_SOURCE_START_RF=0,
 parameter bit EXTERNAL_RESET_RELEASE=0,BOB=0,RESTARTABLE=0,I2C_BUS_CLEAR=0,
 parameter bit REQUIRE_MONITOR_SENSE=1,IDLE_LOGO=0,
 parameter integer STALE_FRAMES=3,
 parameter bit FM_REPAIR=0, ENABLE_DNR=0, ENABLE_OSD=0, DIRECT_480=0, PAL_MODE=0,
 parameter integer PAL_COMB_MODE=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210,
 parameter integer I2C_QUARTER=125,I2C_TIMEOUT=250000,
 parameter integer POLL_CYCLES=500000,RETRY_CYCLES=50000000,EDID_POLLS=100
)(
 input wire sync_fast_clk,
 input wire CLOCK2_50,HDMI_TX_INT,
 inout wire HDMI_I2C_SCL,HDMI_I2C_SDA,
 output wire HDMI_TX_CLK,HDMI_TX_HS,HDMI_TX_VS,HDMI_TX_DE,
 output wire [23:0] HDMI_TX_D,
 output wire HDMI_MCLK,HDMI_SCLK,HDMI_LRCLK,HDMI_I2S,
 input wire audio_bus_clk,audio_bridge_reset,
 input wire [4:0] audio_csr_address,input wire audio_csr_read,audio_csr_write,
 input wire [31:0] audio_csr_writedata,input wire [3:0] audio_csr_byteenable,
 output wire [31:0] audio_csr_readdata,output wire audio_csr_waitrequest,
 input wire [63:0] probe_cycles,output wire [258:0] probe_snapshot,
 input wire [63:0] audio_observer_epoch,input wire audio_observer_active,audio_observer_reset,
 output wire [127:0] audio_diagnostic,
 output wire status_ready,status_fault,output wire [3:0] status_code,
 input wire decoder_restart=1'b0,
 output wire [15:0] hdmi_diagnostic,
 input logic clk,mem_clk,reset,ctrl_ready,
 input logic setup_75,input logic [1:0] mode,
 input logic [1:0] dnr_y_mode=2'd0,dnr_c_mode=2'd0,dehalo_mode=2'd0,cti_mode=2'd0,
 input logic rf_mtf_mode=1'b0,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 input logic [8:0] p2_ctrl_bus=9'd0,
 input logic [1:0] audio_mode_req=2'd0,
 output logic [1:0] dnr_y_applied,dnr_c_applied,dehalo_applied,cti_applied,
 output logic rf_mtf_applied,
 output wire [137:0] rf_eq_tel_bus,
 output wire [47:0] p2_tel_bus,
 output logic ire0_applied,
 output logic [1:0] audio_mode_applied,
 output logic audio_mode_busy,
 input logic in_valid,output logic in_ready,input logic in_good,
 input logic [9:0] in_sample,input logic [63:0] in_index,
 output logic line_rejected,line_dropped,meta_aborted,protocol_error,
 // {discontinuity, fault, rejected intervals[31:0], repaired intervals[31:0]}.
 output wire [65:0] fm_repair_diagnostic,
 output logic [31:0] dropped_intervals,
 output logic [23:0] out_rgb,output logic out_de,out_hsync_n,out_vsync_n,out_good,out_colour_good,
 output logic out_frame_start,out_parity,output logic [63:0] out_field,output logic [10:0] out_x,out_y,
 output wire [127:0] video_core_diagnostic,
 output logic [31:0] fields_dropped,row_underflows,frames_repeated,
 output logic signal_lost,event_overflow,fault,
 output logic [29:0] m_awaddr,output logic [7:0] m_awlen,output wire [2:0] m_awsize,
 output wire [1:0] m_awburst,output wire [6:0] m_awid,output logic m_awvalid,input logic m_awready,
 output logic [255:0] m_wdata,output wire [31:0] m_wstrb,output logic m_wlast,m_wvalid,input logic m_wready,
 input logic [1:0] m_bresp,input logic [6:0] m_bid,input logic m_bvalid,output logic m_bready,
 output logic [29:0] m_araddr,output logic [7:0] m_arlen,output wire [2:0] m_arsize,
 output wire [1:0] m_arburst,output wire [6:0] m_arid,output logic m_arvalid,input logic m_arready,
 input logic [255:0] m_rdata,input logic [1:0] m_rresp,input logic [6:0] m_rid,input logic m_rlast,m_rvalid,output logic m_rready

,
 output wire [141:0] audio_sync_bus,
 output wire [165:0] vbi_bus,
 input  wire        cc_pop = 1'b0,
 output wire [23:0] cc_word,
 output wire [23:0] wss_word,
 output wire [23:0] ped_word,
 output wire [23:0] do_word,
 input  logic [1:0] doc_mode = 2'd1,
 output wire [23:0] doc_temp_word,
 output wire [23:0] doc_spat_word,
 input wire rf_eof,output wire audio_pixel_clk,audio_video_done,audio_display_idle,audio_display_start,
 input wire deint_clear = 1'b0,
 output wire [23:0] deint_status,
 input wire [8:0] zoom_ctrl = 9'd60,
 output wire [8:0] zoom_applied,
 input wire osd_bus_reset = 1'b0,
 input wire osd_csr_read = 1'b0, osd_csr_write = 1'b0,
 input wire [31:0] osd_csr_writedata = 32'd0,
 input wire [3:0] osd_csr_byteenable = 4'd0,
 output wire [31:0] osd_csr_readdata,
 output wire scan_480i_pixel
);
 wire cold_reset,ninit_done,pixel_clk,locked,pixel_reset,control_reset;
 wire sd_576_pixel;
 // A composed board top supplies the shared configuration reset through reset.
 generate if(EXTERNAL_RESET_RELEASE) begin: external_release
  assign ninit_done=1'b0;
 end else begin: local_release
  reset_release release_ip(.ninit_done(ninit_done));
 end endgenerate
 assign cold_reset=reset||ninit_done;
 generate if (DIRECT_480) begin : gen_pixel_27m
  pixel_pll_27m pixel_clock(.refclk(CLOCK2_50),.rst(cold_reset),.locked(locked),.outclk_0(pixel_clk));
 end else if (PAL_MODE) begin : gen_pixel_pal_dual
  wire pixel_clk_74m25, pixel_clk_27m;
  pixel_pll_pal_dual pixel_clock(.refclk(CLOCK2_50),.rst(cold_reset),.locked(locked),.outclk_0(pixel_clk_74m25),.outclk_1(pixel_clk_27m));
  audio_clk_mux pixel_mux(.inclk0x(pixel_clk_74m25),.inclk1x(pixel_clk_27m),.clkselect(sd_576_pixel),.outclk(pixel_clk));
 end else begin : gen_pixel_74m
  pixel_pll pixel_clock(.refclk(CLOCK2_50),.rst(cold_reset),.locked(locked),.outclk_0(pixel_clk));
 end endgenerate
 ipm_cdc_async_rst pixel_init(.clk(pixel_clk),.arst_in(cold_reset || !locked),.srst_out(pixel_reset));
 ipm_cdc_async_rst control_init(.clk(CLOCK2_50),.arst_in(cold_reset || !locked),.srst_out(control_reset));
 wire scl_low,sda_low,start,read_cmd,done,bus_busy,clear_attempted,clear_failed;
 wire [1:0] bus_levels;
 logic clear_seen,clear_failed_seen;
 always_ff @(posedge CLOCK2_50 or posedge control_reset)
  if(control_reset) begin clear_seen<=0;clear_failed_seen<=0;end
  else begin clear_seen<=clear_seen||clear_attempted;clear_failed_seen<=clear_failed_seen||clear_failed;end
 assign hdmi_diagnostic={cold_reset,locked,control_reset,bus_levels,clear_seen,clear_failed_seen,bus_busy,status_code,fan_fault,fan_valid,status_fault,status_ready};wire [1:0] bus_error;
 wire [6:0] address;wire [7:0] reg_address,write_data,read_data;
 wire h_start,h_read,h_done;wire[6:0] h_address;wire[7:0] h_reg,h_data,h_result;wire[1:0] h_error;
 wire f_request,f_read,f_accept,f_done,fan_configured,fan_valid,fan_fault;
 wire[7:0] f_reg,f_data,f_result;wire[1:0] f_error;
 i2c_command_share share(.clk(CLOCK2_50),.reset(control_reset),
  .h_start,.h_read,.h_address,.h_reg,.h_data,.h_done,.h_error,.h_result,
  .f_request,.f_read,.f_reg,.f_data,.f_accept,.f_done,.f_error,.f_result,
  .start,.read_cmd,.address,.reg_address,.write_data,.busy(bus_busy),.done,.error(bus_error),.read_data);
 amc6821_fan fan(.clk(CLOCK2_50),.reset(control_reset),.request(f_request),.read_cmd(f_read),
  .reg_address(f_reg),.write_data(f_data),.accept(f_accept),.done(f_done),.error(f_error),.read_data(f_result),
  .configured(fan_configured),.temperature_valid(fan_valid),.fault(fan_fault),
  .fpga_temperature(),.board_temperature(),.measured_tach(),.target_tach());
 assign HDMI_I2C_SCL=scl_low?1'b0:1'bz;
 assign HDMI_I2C_SDA=sda_low?1'b0:1'bz;
 i2c_register_master #(.QUARTER(I2C_QUARTER),.TIMEOUT_CYCLES(I2C_TIMEOUT),.BUS_CLEAR(I2C_BUS_CLEAR)) bus(
  .clk(CLOCK2_50),.reset(control_reset),.start,.read_cmd,.address,.reg_address,.write_data,
  .scl_in(HDMI_I2C_SCL),.sda_in(HDMI_I2C_SDA),.scl_low,.sda_low,.busy(bus_busy),.bus_levels,.recovery_attempted(clear_attempted),.recovery_failed(clear_failed),.done,.error(bus_error),.read_data);
 wire zoom_wide_ctrl, avi_wide_applied, avi_wide_core;
 wire scan_480i_ctrl, sd_576_ctrl;
 wire [23:0] ped_word_pipe;
 logic zoom_wide_r = 1'b0;
 always_ff @(posedge clk) zoom_wide_r <= (zoom_applied[8:7] != 2'd0);
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) avi_wide_req_cdc(
  .clk(CLOCK2_50),.async_in(zoom_wide_r),.sync_out(zoom_wide_ctrl));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) avi_480i_req_cdc(
  .clk(CLOCK2_50),.async_in(scan_480i_pixel),.sync_out(scan_480i_ctrl));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) avi_sd576_req_cdc(
  .clk(CLOCK2_50),.async_in(sd_576_pixel),.sync_out(sd_576_ctrl));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) avi_wide_app_cdc(
  .clk(clk),.async_in(avi_wide_applied),.sync_out(avi_wide_core));
 assign ped_word = {ped_word_pipe[23:1], avi_wide_core};
 wire audio_clk_sel_48k;
 adv7513_control #(.POLL_CYCLES(POLL_CYCLES),.RETRY_CYCLES(RETRY_CYCLES),.EDID_POLLS(EDID_POLLS),
  .REQUIRE_MONITOR_SENSE(REQUIRE_MONITOR_SENSE),.AUDIO_ENABLE(1),.AUDIO_RATE_HZ(44100),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE)) control(
  .clk(CLOCK2_50),.reset(control_reset),.irq_n(HDMI_TX_INT),.start(h_start),.read_cmd(h_read),.address(h_address),.reg_address(h_reg),.write_data(h_data),
  .done(h_done),.bus_error(h_error),.read_data(h_result),.ready(status_ready),.fault(status_fault),.fault_code(status_code),
  .audio_mode(audio_mode_req),.audio_mode_applied,.audio_mode_busy,.audio_clk_48k(audio_clk_sel_48k),
  .video_aspect_wide(zoom_wide_ctrl),.video_aspect_applied(avi_wide_applied),
  .video_interlaced(scan_480i_ctrl),.video_interlaced_applied(),
  .video_sd(sd_576_ctrl),.video_sd_applied());
 // Pixel PLL loss is not a safe reason to flush outstanding AXI transactions.
 // Quarantine the memory path via readiness; coordinated cold reset recovers.
 ntsc_rf_memory_av #(.NATIVE_SD(1),.RESTARTABLE(RESTARTABLE),.BOB(BOB),.STALE_FRAMES(STALE_FRAMES),.RF_POWER_MIN(RF_POWER_MIN),.FM_REPAIR(FM_REPAIR),.ENABLE_DNR(ENABLE_DNR),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE)) pipeline(.sync_fast_clk,.drain_idle(),.audio_sync_bus,.vbi_bus,.ped_word(ped_word_pipe),.rf_eof,.audio_video_done,.reset(cold_reset),.ctrl_ready(ctrl_ready&&locked),.scan_480i_pixel,.sd_576_pixel,.*);
 assign HDMI_TX_CLK=~pixel_clk;
 wire [23:0] display_rgb;
 wire display_idle,display_de,display_hs,display_vs,display_start;
 generate if(ENABLE_OSD) begin: osd_overlay
  video_text_osd #(.LIMITED_RANGE(1'b1),.ENABLE_IDLE_TEXT(IDLE_LOGO),.DIRECT_480(DIRECT_480)) osd(
   .bus_clk(audio_bus_clk),.bus_reset(osd_bus_reset),
   .csr_read(osd_csr_read),.csr_write(osd_csr_write),
   .csr_writedata(osd_csr_writedata),.csr_byteenable(osd_csr_byteenable),
   .csr_readdata(osd_csr_readdata),
   .pixel_clk,.pixel_reset,.signal_lost,.zoom_wide(zoom_wide_r),
   .scan_480i(scan_480i_pixel),.field_parity(out_parity),.sd_576(sd_576_pixel),
   .rgb(out_rgb),.de(out_de),.hsync_n(out_hsync_n),.vsync_n(out_vsync_n),.frame_start(out_frame_start),
   .out_rgb(display_rgb),.out_de(display_de),.out_hsync_n(display_hs),
   .out_vsync_n(display_vs),.out_frame_start(display_start),.idle_active(display_idle));
 end else begin: no_osd_overlay
  assign osd_csr_readdata=32'd0;
  assign display_idle=1'b0;
  assign display_rgb=out_rgb;
  assign {display_de,display_hs,display_vs,display_start}={out_de,out_hsync_n,out_vsync_n,out_frame_start};
 end endgenerate
 hdmi_rgb_output #(.BYPASS_LIMITED(1'b1)) output_stage(.pixel_clk,.reset(pixel_reset),.ready(status_ready),
  .rgb(display_rgb),.de(display_de),.hsync_n(display_hs),.vsync_n(display_vs),.frame_start(display_start),
  .hdmi_rgb(HDMI_TX_D),.hdmi_de(HDMI_TX_DE),.hdmi_hsync_n(HDMI_TX_HS),.hdmi_vsync_n(HDMI_TX_VS));

 wire audio_clk_44k,audio_locked_44k,audio_clk_48k,audio_locked_48k,audio_clk,audio_locked,audio_reset;
 audio_pll audio_clock(.refclk(CLOCK2_50),.rst(cold_reset),.locked(audio_locked_44k),.outclk_0(audio_clk_44k));
 audio_pll_48k audio_clock_48k(.refclk(CLOCK2_50),.rst(cold_reset),.locked(audio_locked_48k),.outclk_0(audio_clk_48k));
 audio_clk_mux audio_mux(.inclk0x(audio_clk_44k),.inclk1x(audio_clk_48k),.clkselect(audio_clk_sel_48k),.outclk(audio_clk));
 assign audio_locked=audio_locked_44k&&audio_locked_48k;
 reset_sync audio_init(.clk(audio_clk),.async_reset(cold_reset||!audio_locked),.reset(audio_reset));
 assign HDMI_MCLK=audio_clk;
 // Startup waits for bridge enable and audio PLL; later losses poison, never silently reset.
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic locked_meta,locked_sync;
 wire return_bus_reset;
 reset_sync return_bus_init(.clk(audio_bus_clk),.async_reset(cold_reset),.reset(return_bus_reset));
 logic return_started,clock_fault;
 always_ff @(posedge audio_bus_clk or posedge return_bus_reset)begin
  if(return_bus_reset)begin locked_meta<=0;locked_sync<=0;return_started<=0;clock_fault<=0;end
  else begin locked_meta<=audio_locked;locked_sync<=locked_meta;
   if(!audio_bridge_reset&&locked_sync)return_started<=1;
   if(return_started&&!locked_sync)clock_fault<=1;
  end
 end
 wire return_display,return_parity;wire [63:0] return_rf;
 audio_video_events return_qualify(.pixel_clk,.reset(audio_observer_reset),.signal_lost,
  .display_idle(audio_display_idle||!audio_observer_active),.display_start(display_start&&audio_observer_active),
  .hdmi_de(HDMI_TX_DE&&audio_observer_active),.parity(out_parity),.field_rf(out_field),
  .valid(return_display),.out_parity(return_parity),.out_rf(return_rf));
 wire return_fault,return_playing,return_ready,return_presented;wire [12:0] return_level;
 wire [31:0] return_underruns,return_misses,return_stale;wire [63:0] return_epoch,return_frame;
 hps_audio_return #(.PROBE_ENABLE(1),.AUDIO_SAMPLE_RATE(44100),.AUDIO_FIRST(1),.ENABLE_FIELD_MAP(0)) audio_return(.probe_snapshot,.probe_cycles,.aclr(cold_reset||!return_started),.clk(audio_bus_clk),.core_clk(clk),.pixel_clk,.audio_clk,
  .bridge_reset(audio_bridge_reset||clock_fault),.csr_address(audio_csr_address),.csr_read(audio_csr_read),.csr_write(audio_csr_write),
  .csr_writedata(audio_csr_writedata),.csr_byteenable(audio_csr_byteenable),.csr_readdata(audio_csr_readdata),.csr_waitrequest(audio_csr_waitrequest),
  .display_valid(return_display),.display_epoch(audio_observer_epoch),.display_rf(return_rf),.display_parity(return_parity),
  .sclk(HDMI_SCLK),.lrclk(HDMI_LRCLK),.serial_data(HDMI_I2S),.fault(return_fault),.playing(return_playing),.session_ready(return_ready),
  .level(return_level),.underruns(return_underruns),.misses(return_misses),.stale_displays(return_stale),
  .presented_valid(return_presented),.presented_epoch(return_epoch),.presented_frame(return_frame));
 // Core-domain diagnostics only; bus-ready is read via ACT1, not this probe.
 assign audio_diagnostic={return_frame,return_underruns,return_level,16'd0,return_presented,return_playing,1'b0};
assign audio_pixel_clk=pixel_clk;
assign audio_display_idle=display_idle&&signal_lost;
assign audio_display_start=display_start;
endmodule
