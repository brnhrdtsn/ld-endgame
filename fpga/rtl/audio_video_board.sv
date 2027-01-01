module audio_video_board #(parameter integer I2C_QUARTER=125,I2C_TIMEOUT=250000,POLL_CYCLES=500000,RETRY_CYCLES=50000000,EDID_POLLS=100,PICTURE_DIAGNOSTICS=1,parameter bit ENABLE_JTAG_PROBES=0,parameter bit DIRECT_480=0,parameter bit PAL_MODE=0,parameter integer PAL_COMB_MODE=0)(
 input wire [9:0] ADC_D,
 output wire ADC_CLK,
 input wire  CLOCK2_50,
 input wire  HDMI_TX_INT,
 inout wire  HDMI_I2C_SCL,
 inout wire  HDMI_I2C_SDA,
 output wire HDMI_MCLK,HDMI_SCLK,HDMI_LRCLK,HDMI_I2S,
output wire  HDMI_TX_CLK,
 output wire  HDMI_TX_HS,
 output wire  HDMI_TX_VS,
 output wire  HDMI_TX_DE,
 output wire [23:0] HDMI_TX_D,
 output wire [0:0] LPDDR4B_CS_n,
 output wire [5:0] LPDDR4B_CA,
 output wire [0:0] LPDDR4B_CKE,
 inout wire [31:0] LPDDR4B_DQ,
 inout wire [3:0] LPDDR4B_DQS,
 inout wire [3:0] LPDDR4B_DQS_n,
 inout wire [3:0] LPDDR4B_DM,
 output wire [0:0] LPDDR4B_CK,
 output wire [0:0] LPDDR4B_CK_n,
 output wire  LPDDR4B_RESET_n,
 input wire  LPDDR4B_RZQ,
 input wire  LPDDR4B_REFCLK_p,
 input wire  CLOCK1_50,
 output wire [7:0] LED,
 input wire LPDDR4A_REFCLK_p,
 output wire LPDDR4A_CS_n,
 output wire [ 5: 0]   LPDDR4A_CA,
 output wire LPDDR4A_CK,
 output wire LPDDR4A_CKE,
 output wire LPDDR4A_CK_n,
 inout wire [ 3: 0]   LPDDR4A_DM,
 inout wire [31: 0]   LPDDR4A_DQ,
 inout wire [ 3: 0]   LPDDR4A_DQS,
 inout wire [ 3: 0]   LPDDR4A_DQS_n,
 output wire LPDDR4A_RESET_n,
 input wire LPDDR4A_RZQ,
 input wire HPS_CLK_25,
 output wire HPS_ENET_MDC,
 inout wire HPS_ENET_MDIO,
 input wire HPS_ENET_RX_CLK,
 input wire HPS_ENET_RX_CTL,
 input wire [ 3: 0]   HPS_ENET_RX_DATA,
 output wire HPS_ENET_TX_CLK,
 output wire HPS_ENET_TX_CTL,
 output wire [ 3: 0]   HPS_ENET_TX_DATA,
 inout wire HPS_GSENSOR_I2C_EN,
 inout wire HPS_GSENSOR_INT,
 inout wire HPS_I2C_SCL,
 inout wire HPS_I2C_SDA,
 inout wire HPS_KEY,
 inout wire HPS_LED,
 output wire HPS_SD_CLK,
 inout wire HPS_SD_CMD,
 inout wire [ 3: 0]   HPS_SD_DATA,
 input wire HPS_UART_RX,
 output wire HPS_UART_TX,
 input wire HPS_USB_CLK,
 inout wire [ 7: 0]   HPS_USB_DATA,
 input wire HPS_USB_DIR,
 input wire HPS_USB_NXT,
 output wire HPS_USB_STP
);
wire [127:0] audio_diagnostic;
wire [4:0] audio_csr_address;wire audio_csr_read,audio_csr_write,audio_csr_waitrequest,audio_bridge_reset;
wire [31:0] audio_csr_writedata,audio_csr_readdata;wire [3:0] audio_csr_byteenable;
wire [258:0] probe_snapshot;wire [63:0] probe_cycles;
wire [63:0] audio_observer_epoch;wire audio_observer_active,audio_observer_reset;


wire  status_ready;
wire  status_fault;
wire [3:0] status_code;
wire  clk;
wire  setup_75;
wire [1:0] mode;
wire  in_valid;
wire  in_ready;
wire  in_good;
wire [9:0] in_sample;
wire [63:0] in_index;
wire  line_rejected;
wire  line_dropped;
wire  meta_aborted;
wire  protocol_error;
wire [31:0] dropped_intervals;
wire [23:0] out_rgb;
wire  out_de;
wire  out_hsync_n;
wire  out_vsync_n;
wire  out_good;
wire  out_colour_good;
wire  out_frame_start;
wire  out_parity;
wire [63:0] out_field;
wire [10:0] out_x;
wire [10:0] out_y;
wire [31:0] fields_dropped;
wire [31:0] row_underflows;
wire [31:0] frames_repeated;
wire  signal_lost;
wire  event_overflow;
wire  fault;
wire  calibration_observed;
wire ninit_done, mem_clk, axil_clk, pll_locked, ctrl_ready, reset, mem_reset, axil_reset;
// Shared Reset Release comes from the generated HPS system.
EMIF_Qsys_iopll_0 clocks(.refclk(CLOCK1_50),.rst(ninit_done),.locked(pll_locked),.outclk_0(mem_clk),.outclk_1(axil_clk));
// Cold configuration reset only. PLL/ready loss quarantines; never flush live AXI.
assign reset=ninit_done;
ipm_cdc_async_rst #(.RST_TYPE("ACTIVE_HIGH")) mem_init(.clk(mem_clk),.arst_in(ninit_done || !pll_locked),.srst_out(mem_reset));
ipm_cdc_async_rst #(.RST_TYPE("ACTIVE_HIGH")) axil_init(.clk(axil_clk),.arst_in(ninit_done || !pll_locked),.srst_out(axil_reset));
wire [29:0] m_awaddr;
wire [7:0] m_awlen;
wire [2:0] m_awsize;
wire [1:0] m_awburst;
wire [6:0] m_awid;
wire  m_awvalid;
wire  m_awready;
wire [255:0] m_wdata;
wire [31:0] m_wstrb;
wire  m_wlast;
wire  m_wvalid;
wire m_wready;
wire [255:0] registered_wdata;wire [31:0] registered_wstrb;
wire registered_wlast,registered_wvalid,registered_wready;
axi_write_register memory_write_stage(.clk(mem_clk),.reset(mem_reset),
 .in_data(m_wdata),.in_strb(m_wstrb),.in_last(m_wlast),.in_valid(m_wvalid),.in_ready(m_wready),
 .out_data(registered_wdata),.out_strb(registered_wstrb),.out_last(registered_wlast),
 .out_valid(registered_wvalid),.out_ready(registered_wready));
wire [1:0] m_bresp;
wire [6:0] m_bid;
wire  m_bvalid;
wire  m_bready;
wire [29:0] m_araddr;
wire [7:0] m_arlen;
wire [2:0] m_arsize;
wire [1:0] m_arburst;
wire [6:0] m_arid;
wire  m_arvalid;
wire  m_arready;
wire [255:0] m_rdata;
wire [1:0] m_rresp;
wire [6:0] m_rid;
wire  m_rlast;
wire  m_rvalid;
wire  m_rready;
wire [26:0] s0_axi4lite_awaddr;
wire [2:0] s0_axi4lite_awprot;
wire  s0_axi4lite_awvalid;
wire  s0_axi4lite_awready;
wire [26:0] s0_axi4lite_araddr;
wire [2:0] s0_axi4lite_arprot;
wire  s0_axi4lite_arvalid;
wire  s0_axi4lite_arready;
wire [31:0] s0_axi4lite_wdata;
wire [3:0] s0_axi4lite_wstrb;
wire  s0_axi4lite_wvalid;
wire  s0_axi4lite_wready;
wire  s0_axi4lite_bready;
wire [1:0] s0_axi4lite_bresp;
wire  s0_axi4lite_bvalid;
wire  s0_axi4lite_rready;
wire [31:0] s0_axi4lite_rdata;
wire [1:0] s0_axi4lite_rresp;
wire  s0_axi4lite_rvalid;
EMIF_Qsys_emif_io96b_lpddr4_0 controller(.s0_axi4_clock_in(mem_clk),
.core_init_n(!mem_reset),
.s0_axi4_reset_n(ctrl_ready),
.s0_axi4_awaddr(m_awaddr),
.s0_axi4_awburst(m_awburst),
.s0_axi4_awid(m_awid),
.s0_axi4_awlen(m_awlen),
.s0_axi4_awlock('0),
.s0_axi4_awqos('0),
.s0_axi4_awsize(m_awsize),
.s0_axi4_awvalid(m_awvalid),
.s0_axi4_awuser('0),
.s0_axi4_awprot('0),
.s0_axi4_awready(m_awready),
.s0_axi4_araddr(m_araddr),
.s0_axi4_arburst(m_arburst),
.s0_axi4_arid(m_arid),
.s0_axi4_arlen(m_arlen),
.s0_axi4_arlock('0),
.s0_axi4_arqos('0),
.s0_axi4_arsize(m_arsize),
.s0_axi4_arvalid(m_arvalid),
.s0_axi4_aruser('0),
.s0_axi4_arprot('0),
.s0_axi4_arready(m_arready),
.s0_axi4_wdata(registered_wdata),
.s0_axi4_wstrb(registered_wstrb),
.s0_axi4_wlast(registered_wlast),
.s0_axi4_wvalid(registered_wvalid),
.s0_axi4_wready(registered_wready),
.s0_axi4_bready(m_bready),
.s0_axi4_bid(m_bid),
.s0_axi4_bresp(m_bresp),
.s0_axi4_bvalid(m_bvalid),
.s0_axi4_rready(m_rready),
.s0_axi4_rdata(m_rdata),
.s0_axi4_rid(m_rid),
.s0_axi4_rlast(m_rlast),
.s0_axi4_rresp(m_rresp),
.s0_axi4_rvalid(m_rvalid),
.s0_axi4lite_clock(axil_clk),
.s0_axi4lite_reset_n(!axil_reset),
.s0_axi4lite_awaddr(s0_axi4lite_awaddr),
.s0_axi4lite_awprot(s0_axi4lite_awprot),
.s0_axi4lite_awvalid(s0_axi4lite_awvalid),
.s0_axi4lite_awready(s0_axi4lite_awready),
.s0_axi4lite_araddr(s0_axi4lite_araddr),
.s0_axi4lite_arprot(s0_axi4lite_arprot),
.s0_axi4lite_arvalid(s0_axi4lite_arvalid),
.s0_axi4lite_arready(s0_axi4lite_arready),
.s0_axi4lite_wdata(s0_axi4lite_wdata),
.s0_axi4lite_wstrb(s0_axi4lite_wstrb),
.s0_axi4lite_wvalid(s0_axi4lite_wvalid),
.s0_axi4lite_wready(s0_axi4lite_wready),
.s0_axi4lite_bready(s0_axi4lite_bready),
.s0_axi4lite_bresp(s0_axi4lite_bresp),
.s0_axi4lite_bvalid(s0_axi4lite_bvalid),
.s0_axi4lite_rready(s0_axi4lite_rready),
.s0_axi4lite_rdata(s0_axi4lite_rdata),
.s0_axi4lite_rresp(s0_axi4lite_rresp),
.s0_axi4lite_rvalid(s0_axi4lite_rvalid),
.mem_0_cs(LPDDR4B_CS_n),
.mem_0_ca(LPDDR4B_CA),
.mem_0_cke(LPDDR4B_CKE),
.mem_0_dq(LPDDR4B_DQ),
.mem_0_dqs_t(LPDDR4B_DQS),
.mem_0_dqs_c(LPDDR4B_DQS_n),
.mem_0_dmi(LPDDR4B_DM),
.mem_0_ck_t(LPDDR4B_CK),
.mem_0_ck_c(LPDDR4B_CK_n),
.mem_0_reset_n(LPDDR4B_RESET_n),
.oct_rzqin_0(LPDDR4B_RZQ),
.ref_clk(LPDDR4B_REFCLK_p));
axil_driver_calibration monitor(.axil_driver_awaddr(s0_axi4lite_awaddr),
.axil_driver_awprot(s0_axi4lite_awprot),
.axil_driver_awvalid(s0_axi4lite_awvalid),
.axil_driver_awready(s0_axi4lite_awready),
.axil_driver_araddr(s0_axi4lite_araddr),
.axil_driver_arprot(s0_axi4lite_arprot),
.axil_driver_arvalid(s0_axi4lite_arvalid),
.axil_driver_arready(s0_axi4lite_arready),
.axil_driver_wdata(s0_axi4lite_wdata),
.axil_driver_wstrb(s0_axi4lite_wstrb),
.axil_driver_wvalid(s0_axi4lite_wvalid),
.axil_driver_wready(s0_axi4lite_wready),
.axil_driver_bready(s0_axi4lite_bready),
.axil_driver_bresp(s0_axi4lite_bresp),
.axil_driver_bvalid(s0_axi4lite_bvalid),
.axil_driver_rready(s0_axi4lite_rready),
.axil_driver_rdata(s0_axi4lite_rdata),
.axil_driver_rresp(s0_axi4lite_rresp),
.axil_driver_rvalid(s0_axi4lite_rvalid),
.axil_driver_clk(axil_clk),
.axil_driver_rst_n(!axil_reset),
.cal_done_rst_n(calibration_observed));
wire sync_fast_clk;
wire [1:0] dnr_y_requested,dnr_c_requested,dehalo_requested,cti_requested,dnr_y_applied,dnr_c_applied,dehalo_applied,cti_applied;
wire rf_mtf_requested,rf_mtf_applied,ire0_requested,ire0_applied;
wire [23:0] rf_eq_ctrl_bus;
wire [137:0] rf_eq_tel_bus;
wire [8:0] p2_ctrl_bus;
wire [47:0] p2_tel_bus;
wire [8:0] zoom_ctrl_bus,zoom_applied_bus;
wire [1:0] doc_mode_requested;
wire [23:0] doc_temp_word,doc_spat_word;
wire [1:0] audio_mode_req,audio_mode_applied;
wire audio_mode_busy;
wire dnr_csr_select,cti_csr_select,audio_mode_csr_select,osd_csr_select;
wire [165:0] vbi_bus;
wire [23:0] cc_word,wss_word,ped_word,do_word;
wire cc_pop;
wire [23:0] deint_status;
wire deint_clear;
wire [31:0] osd_csr_data;
wire scan_480i_pixel;
ntsc_rf_hdmi_av #(.AUDIO_SOURCE_START_RF(64'd39900000),.IDLE_LOGO(1),.REQUIRE_MONITOR_SENSE(0),.FM_REPAIR(1),.ENABLE_DNR(1),.ENABLE_OSD(1),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE),.RESTARTABLE(1),.I2C_BUS_CLEAR(1),.RF_POWER_MIN(PAL_MODE ? 37'd150000 : 37'd1507052),.EXTERNAL_RESET_RELEASE(1),.BOB(1),.STALE_FRAMES(18),.I2C_QUARTER(I2C_QUARTER),.I2C_TIMEOUT(I2C_TIMEOUT),.POLL_CYCLES(POLL_CYCLES),.RETRY_CYCLES(RETRY_CYCLES),.EDID_POLLS(EDID_POLLS)) video(.sync_fast_clk,.probe_snapshot,.probe_cycles,.audio_bus_clk(hps_clk),.audio_csr_address,.audio_csr_read(audio_csr_read&&!source_csr_select&&!dnr_csr_select&&!cti_csr_select&&!audio_mode_csr_select&&!diag_csr_select&&!vbi_csr_select&&!osd_csr_select),.audio_csr_write(audio_csr_write&&!source_csr_select&&!dnr_csr_select&&!cti_csr_select&&!audio_mode_csr_select&&!diag_csr_select&&!vbi_csr_select&&!osd_csr_select),.audio_csr_waitrequest(audio_return_wait),.audio_bridge_reset,.audio_csr_writedata,.audio_csr_readdata(audio_return_data),.audio_csr_byteenable,.osd_bus_reset(source_bus_reset),.osd_csr_read(audio_csr_read&&osd_csr_select),.osd_csr_write(audio_csr_write&&osd_csr_select),.osd_csr_writedata(audio_csr_writedata),.osd_csr_byteenable(audio_csr_byteenable),.osd_csr_readdata(osd_csr_data),.scan_480i_pixel,.audio_observer_epoch,.audio_observer_active,.audio_observer_reset,.audio_sync_bus,.vbi_bus,.cc_pop,.cc_word,.wss_word,.ped_word,.do_word,.doc_mode(doc_mode_requested),.doc_temp_word,.doc_spat_word,.deint_clear,.deint_status,.zoom_ctrl(zoom_ctrl_bus),.zoom_applied(zoom_applied_bus),.audio_pixel_clk,.audio_video_done,.audio_display_idle,.audio_display_start,.rf_eof(in_valid&&in_ready&&rf_last),.ctrl_ready(ctrl_ready && pll_locked),.dnr_y_mode(dnr_y_requested),.dnr_c_mode(dnr_c_requested),.dehalo_mode(dehalo_requested),.cti_mode(cti_requested),.rf_mtf_mode(rf_mtf_requested),.rf_eq_ctrl_bus,.p2_ctrl_bus,.audio_mode_req,.dnr_y_applied,.dnr_c_applied,.dehalo_applied,.cti_applied,.rf_mtf_applied,.rf_eq_tel_bus,.p2_tel_bus,.ire0_applied,.audio_mode_applied,.audio_mode_busy,.m_awaddr(v_awaddr),.m_awlen(v_awlen),.m_awsize(v_awsize),.m_awburst(v_awburst),.m_awid(v_awid),.m_awvalid(v_awvalid),.m_awready(v_awready),.m_wdata(v_wdata),.m_wstrb(v_wstrb),.m_wlast(v_wlast),.m_wvalid(v_wvalid),.m_wready(v_wready),.m_bresp(v_bresp),.m_bid(v_bid),.m_bvalid(v_bvalid),.m_bready(v_bready),.m_araddr(v_araddr),.m_arlen(v_arlen),.m_arsize(v_arsize),.m_arburst(v_arburst),.m_arid(v_arid),.m_arvalid(v_arvalid),.m_arready(v_arready),.m_rdata(v_rdata),.m_rresp(v_rresp),.m_rid(v_rid),.m_rlast(v_rlast),.m_rvalid(v_rvalid),.m_rready(v_rready),.*);

wire core_locked,core_reset;
wire hps_clk,hps_pll_locked,hps_cold_reset;
core_pll core_clock(.refclk(CLOCK2_50),.rst(ninit_done),.locked(core_locked),.outclk_0(clk),.outclk_1(sync_fast_clk),.outclk_2(hps_clk));
assign hps_pll_locked=core_locked;
ipm_cdc_async_rst replay_init(.clk(clk),.arst_in(reset || !core_locked),.srst_out(core_reset));

wire replay_valid,replay_ready,replay_last;
wire [9:0] replay_sample;wire [63:0] replay_index;
wire adc_valid;wire [9:0] adc_sample;wire [63:0] adc_capture_index;
// DMA ownership survives PLL/source reset. Only configuration reset clears it.
wire rf_capture_cold_reset;
reset_sync rf_capture_initial(.clk(clk),.async_reset(ninit_done),.reset(rf_capture_cold_reset));
wire source_restart,source_busy,source_fault;wire [63:0] source_sample_count;
wire [1:0] source_requested,source_selected;wire [8:0] adc_used,adc_high_water;
wire source_bus_reset;
reset_sync source_bus_init(.clk(hps_clk),.async_reset(reset||audio_bridge_reset),.reset(source_bus_reset));
ddd_adc_capture adc_capture(.clk80(clk),.reset(core_reset),.enable(1'b1),.adc_data(ADC_D),.adc_clock(ADC_CLK),
 .sample_valid(adc_valid),.sample_data(adc_sample),.sample_index(adc_capture_index));
rf_source_select #(.SHARED_INDEX(1)) source_select(.sample_count(source_sample_count),.clk,.reset(core_reset),.requested(source_requested),
 .adc_valid,.adc_sample,.stream_valid(replay_valid),.stream_sample(replay_sample),.stream_index(replay_index),
 .stream_last(replay_last),.stream_ready(replay_ready),.out_valid(in_valid),.out_ready(in_ready),
 .out_sample(in_sample),.out_index(in_index),.out_last(rf_last),.decoder_restart(source_restart),
 .selected(source_selected),.busy(source_busy),.fault(source_fault),.adc_used,.adc_high_water);
wire source_csr_select;wire diag_csr_select;wire vbi_csr_select;
assign osd_csr_select=audio_csr_address==5'd25;
assign cti_csr_select=audio_csr_address==5'd26;
assign audio_mode_csr_select=audio_csr_address==5'd27;
assign dnr_csr_select=audio_csr_address==5'd28;
assign diag_csr_select=audio_csr_address==5'd29;
assign vbi_csr_select=audio_csr_address==5'd30;
assign source_csr_select=audio_csr_address==5'd31;
wire [4:0] stream_fault_cause;
logic diag_fault_r, diag_source_fault_r;
always_ff @(posedge clk) begin
 if (core_reset) begin
  diag_fault_r <= 1'b0;
  diag_source_fault_r <= 1'b0;
 end else begin
  diag_fault_r <= fault;
  diag_source_fault_r <= source_fault;
 end
end
wire [13:0] diag_async = {replay_fault_code, replay_fault, stream_fault, diag_fault_r,
                          stream_fault_cause, diag_source_fault_r, sdram_observation};
wire [13:0] diag_sync;
for (genvar d = 0; d < 14; d++) begin: diag_cdc
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) sync_u(
  .clk(hps_clk),.async_in(diag_async[d]),.sync_out(diag_sync[d]));
end
wire [31:0] source_csr_data,dnr_csr_data,cti_csr_data,audio_mode_csr_data,vbi_csr_data,audio_return_data;wire audio_return_wait,cti_csr_wait;
wire [31:0] diag_csr_data = {16'h5244, diag_sync[13:2], loader_fault, loader_quarantine, diag_sync[1:0]};
assign audio_csr_readdata=source_csr_select?source_csr_data:dnr_csr_select?dnr_csr_data:cti_csr_select?cti_csr_data:audio_mode_csr_select?audio_mode_csr_data:diag_csr_select?diag_csr_data:vbi_csr_select?vbi_csr_data:osd_csr_select?osd_csr_data:audio_return_data;
assign audio_csr_waitrequest=cti_csr_select?cti_csr_wait:(source_csr_select||dnr_csr_select||audio_mode_csr_select||diag_csr_select||vbi_csr_select||osd_csr_select)?1'b0:audio_return_wait;
rf_source_csr source_csr(.bus_clk(hps_clk),.bus_reset(source_bus_reset),.core_clk(clk),.core_reset,
 .read(audio_csr_read&&source_csr_select),.write(audio_csr_write&&source_csr_select),
 .writedata(audio_csr_writedata),.byteenable(audio_csr_byteenable),.readdata(source_csr_data),
 .requested(source_requested),.selected(source_selected),.busy(source_busy),.fault(source_fault));
yiq_dnr_csr #(.PAL_MODE(PAL_MODE)) dnr_csr(.bus_clk(hps_clk),.bus_reset(source_bus_reset),.core_clk(clk),.core_reset,
 .read(audio_csr_read&&dnr_csr_select),.write(audio_csr_write&&dnr_csr_select),
 .writedata(audio_csr_writedata),.byteenable(audio_csr_byteenable),.readdata(dnr_csr_data),
 .y_requested(dnr_y_requested),.c_requested(dnr_c_requested),.dehalo_requested(dehalo_requested),.rf_mtf_requested(rf_mtf_requested),.ire0_requested(ire0_requested),
 .y_applied(dnr_y_applied),.c_applied(dnr_c_applied),.dehalo_applied(dehalo_applied),.rf_mtf_applied(rf_mtf_applied),.ire0_applied(ire0_applied),
 .cti_read(audio_csr_read&&cti_csr_select),.cti_write(audio_csr_write&&cti_csr_select),.cti_readdata(cti_csr_data),.cti_waitrequest(cti_csr_wait),
 .cti_requested(cti_requested),.cti_applied(cti_applied),.rf_eq_ctrl_bus(rf_eq_ctrl_bus),.p2_ctrl_bus(p2_ctrl_bus),.zoom_ctrl_bus(zoom_ctrl_bus),.doc_mode_requested(doc_mode_requested));
wire audio_mode_ctrl_reset;
reset_sync audio_mode_ctrl_init(.clk(CLOCK2_50),.async_reset(reset),.reset(audio_mode_ctrl_reset));
audio_mode_csr mode_csr(.bus_clk(hps_clk),.bus_reset(source_bus_reset),.ctrl_clk(CLOCK2_50),.ctrl_reset(audio_mode_ctrl_reset),
 .read(audio_csr_read&&audio_mode_csr_select),.write(audio_csr_write&&audio_mode_csr_select),
 .writedata(audio_csr_writedata),.byteenable(audio_csr_byteenable),.readdata(audio_mode_csr_data),
 .mode_ctrl(audio_mode_req),.mode_applied(audio_mode_applied),.mode_busy(audio_mode_busy));
vbi_philips_csr vbi_csr(.bus_clk(hps_clk),.bus_reset(source_bus_reset),.core_clk(clk),.core_reset,
 .read(audio_csr_read&&vbi_csr_select),.write(audio_csr_write&&vbi_csr_select),
 .writedata(audio_csr_writedata),.byteenable(audio_csr_byteenable),.readdata(vbi_csr_data),
 .f0_l16(vbi_bus[23:0]),.f0_l17(vbi_bus[47:24]),.f0_l18(vbi_bus[71:48]),
 .f1_l16(vbi_bus[95:72]),.f1_l17(vbi_bus[119:96]),.f1_l18(vbi_bus[143:120]),
 .valid_mask(vbi_bus[149:144]),.field_seq(vbi_bus[165:150]),
 .cc_word,.cc_pop,.wss_word,.ped_word,.do_word,
 .deint_status,.deint_clear,
 .rf_eq_tel_bus(rf_eq_tel_bus),.rf_eq_req(rf_eq_ctrl_bus[16]),.fm_wb_req(rf_eq_ctrl_bus[17]),.p2_tel_bus(p2_tel_bus),.zoom_req(zoom_ctrl_bus),.zoom_app(zoom_applied_bus),.b5_slope_req(p2_ctrl_bus[8:5]),.doc_temp_word(doc_temp_word),.doc_spat_word(doc_spat_word));

wire replay_not_ready;
ipm_cdc_async_rst replay_ready_init(.clk(mem_clk),.arst_in(ninit_done || !pll_locked || !ctrl_ready || !core_locked),.srst_out(replay_not_ready));
assign setup_75=PAL_MODE?1'b0:~ire0_requested;assign mode=2;assign in_good=1;
wire [29:0] v_awaddr;
wire [7:0] v_awlen;
wire [2:0] v_awsize;
wire [1:0] v_awburst;
wire [6:0] v_awid;
wire  v_awvalid;
wire  v_awready;
wire [255:0] v_wdata;
wire [31:0] v_wstrb;
wire  v_wlast;
wire  v_wvalid;
wire  v_wready;
wire [1:0] v_bresp;
wire [6:0] v_bid;
wire  v_bvalid;
wire  v_bready;
wire [29:0] v_araddr;
wire [7:0] v_arlen;
wire [2:0] v_arsize;
wire [1:0] v_arburst;
wire [6:0] v_arid;
wire  v_arvalid;
wire  v_arready;
wire [255:0] v_rdata;
wire [1:0] v_rresp;
wire [6:0] v_rid;
wire  v_rlast;
wire  v_rvalid;
wire  v_rready;
wire [29:0] p_awaddr;
wire [7:0] p_awlen;
wire [2:0] p_awsize;
wire [1:0] p_awburst;
wire [6:0] p_awid;
wire  p_awvalid;
wire  p_awready;
wire [255:0] p_wdata;
wire [31:0] p_wstrb;
wire  p_wlast;
wire  p_wvalid;
wire  p_wready;
wire [1:0] p_bresp;
wire [6:0] p_bid;
wire  p_bvalid;
wire  p_bready;
wire [29:0] p_araddr;
wire [7:0] p_arlen;
wire [2:0] p_arsize;
wire [1:0] p_arburst;
wire [6:0] p_arid;
wire  p_arvalid;
wire  p_arready;
wire [255:0] p_rdata;
wire [1:0] p_rresp;
wire [6:0] p_rid;
wire  p_rlast;
wire  p_rvalid;
wire  p_rready;
rf_replay_axi_mux mux(.clk(mem_clk),.reset(mem_reset),.v_awaddr(v_awaddr),.v_awlen(v_awlen),.v_awsize(v_awsize),.v_awburst(v_awburst),.v_awid(v_awid),.v_awvalid(v_awvalid),.v_awready(v_awready),.v_wdata(v_wdata),.v_wstrb(v_wstrb),.v_wlast(v_wlast),.v_wvalid(v_wvalid),.v_wready(v_wready),.v_bresp(v_bresp),.v_bid(v_bid),.v_bvalid(v_bvalid),.v_bready(v_bready),.v_araddr(v_araddr),.v_arlen(v_arlen),.v_arsize(v_arsize),.v_arburst(v_arburst),.v_arid(v_arid),.v_arvalid(v_arvalid),.v_arready(v_arready),.v_rdata(v_rdata),.v_rresp(v_rresp),.v_rid(v_rid),.v_rlast(v_rlast),.v_rvalid(v_rvalid),.v_rready(v_rready),.p_awaddr(p_awaddr),.p_awlen(p_awlen),.p_awsize(p_awsize),.p_awburst(p_awburst),.p_awid(p_awid),.p_awvalid(p_awvalid),.p_awready(p_awready),.p_wdata(p_wdata),.p_wstrb(p_wstrb),.p_wlast(p_wlast),.p_wvalid(p_wvalid),.p_wready(p_wready),.p_bresp(p_bresp),.p_bid(p_bid),.p_bvalid(p_bvalid),.p_bready(p_bready),.p_araddr(p_araddr),.p_arlen(p_arlen),.p_arsize(p_arsize),.p_arburst(p_arburst),.p_arid(p_arid),.p_arvalid(p_arvalid),.p_arready(p_arready),.p_rdata(p_rdata),.p_rresp(p_rresp),.p_rid(p_rid),.p_rlast(p_rlast),.p_rvalid(p_rvalid),.p_rready(p_rready),.m_awaddr(m_awaddr),.m_awlen(m_awlen),.m_awsize(m_awsize),.m_awburst(m_awburst),.m_awid(m_awid),.m_awvalid(m_awvalid),.m_awready(m_awready),.m_wdata(m_wdata),.m_wstrb(m_wstrb),.m_wlast(m_wlast),.m_wvalid(m_wvalid),.m_wready(m_wready),.m_bresp(m_bresp),.m_bid(m_bid),.m_bvalid(m_bvalid),.m_bready(m_bready),.m_araddr(m_araddr),.m_arlen(m_arlen),.m_arsize(m_arsize),.m_arburst(m_arburst),.m_arid(m_arid),.m_arvalid(m_arvalid),.m_arready(m_arready),.m_rdata(m_rdata),.m_rresp(m_rresp),.m_rid(m_rid),.m_rlast(m_rlast),.m_rvalid(m_rvalid),.m_rready(m_rready));
wire desc_valid,desc_ready,desc_last,data_valid,data_ready,start_valid,abort_epoch,sealed,transactions_idle;
wire [63:0] desc_sequence,sealed_sequence;
wire [31:0] desc_words;wire [255:0] data;wire [3:0] replay_fault_code;wire [31:0] rf_crc;
wire epoch_reset,epoch_reset_core,restart_safe,restart_ack,playback_reset,playback_mem_reset,playback_core_reset;
ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) epoch_reset_cdc(.clk(clk),.async_in(epoch_reset),.sync_out(epoch_reset_core));
wire [65:0] fm_repair_diagnostic;wire decoder_restart=epoch_reset_core||source_restart;wire [15:0] hdmi_diagnostic;
rf_stream_epoch_reset playback_epoch(.clk,.mem_clk,.reset(reset||mem_reset||core_reset),.epoch_reset,
 .local_reset(playback_reset),.local_mem_reset(playback_mem_reset),.local_core_reset(playback_core_reset),.restart_ack);
generate if (ENABLE_JTAG_PROBES) begin: jtag_hdmi_debug
altsource_probe #(.instance_id("HDST"),.source_width(0),.probe_width(16),.sync_source_clk("YES")) hdmi_debug(
 .source_clk(CLOCK2_50),.source_ena(1'b1),.source(),.probe(hdmi_diagnostic));
end endgenerate

wire [141:0] audio_sync_bus;wire audio_pixel_clk,audio_video_done,audio_display_idle,audio_display_start;wire rf_last;wire replay_fault,stream_fault,replay_done;wire [63:0] replay_emitted;
core_status_probe core_debug(.clk,.video_core_diagnostic,
 .audio_status(audio_diagnostic),
 .stream_status({rf_crc,replay_emitted,2'd0,replay_fault_code,stream_fault,replay_done}),
 .repair_status(fm_repair_diagnostic));
rf_stream_memory #(.EXTERNAL_SAMPLE_COUNT(1)) replay(.external_sample_count(source_sample_count),.external_sample_index(in_index),.mem_clk,.clk,.reset(playback_reset),.mem_reset(playback_mem_reset),.core_reset(playback_core_reset),.restart_safe(restart_safe),.memory_ready(!replay_not_ready),
 .desc_valid,.desc_ready,.desc_sequence,.desc_words,.desc_last,.data_valid,.data_ready,.data,
 .start_valid,.abort_epoch,.sealed,.sealed_sequence,.transactions_idle,.fault_code(replay_fault_code),.fault(replay_fault),.stream_fault,.stream_fault_cause,.done(replay_done),
 .crc(rf_crc),.emitted(replay_emitted),.rf_last(replay_last),.in_valid(replay_valid),.in_ready(replay_ready),.in_sample(replay_sample),.in_index(replay_index),
.awaddr(p_awaddr),.awlen(p_awlen),.awsize(p_awsize),.awburst(p_awburst),.awid(p_awid),.awvalid(p_awvalid),.awready(p_awready),.wdata(p_wdata),.wstrb(p_wstrb),.wlast(p_wlast),.wvalid(p_wvalid),.wready(p_wready),.bresp(p_bresp),.bid(p_bid),.bvalid(p_bvalid),.bready(p_bready),.araddr(p_araddr),.arlen(p_arlen),.arsize(p_arsize),.arburst(p_arburst),.arid(p_arid),.arvalid(p_arvalid),.arready(p_arready),.rdata(p_rdata),.rresp(p_rresp),.rid(p_rid),.rlast(p_rlast),.rvalid(p_rvalid),.rready(p_rready));
wire [127:0] video_core_diagnostic;
wire picture_pass,picture_fail;wire [31:0] picture_crc;
wire replay_pixel_clk=~HDMI_TX_CLK;wire replay_pixel_reset;
wire [29:0] picture_frames;wire picture_seen;wire [63:0] checked_field;
generate if(PICTURE_DIAGNOSTICS)begin: picture_diagnostics
ipm_cdc_async_rst picture_init(.clk(replay_pixel_clk),.arst_in(reset),.srst_out(replay_pixel_reset));
rf_stream_picture_probe #(.WIDTH(1280),.HEIGHT(720),.DIRECT_480(DIRECT_480)) picture_check(
 .clk(replay_pixel_clk),.reset(replay_pixel_reset),.de(out_de),.good(out_good),.rgb(out_rgb),
 .x(out_x),.y(out_y),.field_id(out_field),.scan_480i(scan_480i_pixel),.frame_good(picture_pass),.seen(picture_seen),
 .frame_crc(picture_crc),.frames(picture_frames),.checked_field);
assign picture_fail=picture_seen&&!picture_pass;
altsource_probe #(.instance_id("RFPX"),.source_width(0),.probe_width(128),.sync_source_clk("YES")) picture_debug(
 .source_clk(replay_pixel_clk),.source_ena(1'b1),.source(),
 .probe({checked_field,picture_crc,picture_frames,picture_pass,picture_seen}));
end else begin: no_picture_diagnostics
 // Disabled diagnostics report neither success nor failure. No playback control.
 assign replay_pixel_reset=1'b0;
 assign picture_pass=1'b0;
 assign picture_fail=1'b0;
 assign picture_crc=32'd0;
 assign picture_frames=30'd0;
 assign picture_seen=1'b0;
 assign checked_field=64'd0;
end endgenerate
logic [25:0] heartbeat;
always_ff @(posedge clk) if(core_reset) heartbeat<=0;else heartbeat<=heartbeat+1'b1;
assign LED=~{picture_fail,fault||replay_fault||stream_fault||loader_fault||loader_quarantine,picture_pass,status_fault,status_ready,ctrl_ready,calibration_observed,(heartbeat[25]^idle_observation^sdram_observation^hps_led[0])};

wire loader_fault,loader_quarantine,idle_observation,sdram_observation;
wire [2:0] hps_led;
// 100 MHz hps_clk is generated by core_clock (outclk_2) to keep total HVIO IOPLLs at 5/5.
// Preserve the epoch across PLL loss; never turn clock loss into a FIFO flush.
// Physical clock-startup/loss qualification remains a deployment requirement.
reset_sync hps_initial(.clk(hps_clk),.async_reset(ninit_done),.reset(hps_cold_reset));
qsys_top soc_inst(.audio_startup_probe_snapshot(probe_snapshot),.audio_startup_probe_cycles(probe_cycles),
 .audio_csr_address(audio_csr_address),.audio_csr_read(audio_csr_read),.audio_csr_write(audio_csr_write),
 .audio_csr_writedata(audio_csr_writedata),.audio_csr_byteenable(audio_csr_byteenable),
 .audio_csr_readdata(audio_csr_readdata),.audio_csr_waitrequest(audio_csr_waitrequest),.audio_csr_reset(audio_bridge_reset),
 .analog_observer_epoch(audio_observer_epoch),.analog_observer_active(audio_observer_active),.analog_observer_reset(audio_observer_reset),

 .clk_100_clk(hps_clk),.reset_reset_n(!hps_cold_reset),.ninit_done_ninit_done(ninit_done),
 .stream_memory_clock_clk(mem_clk),.stream_memory_reset_reset(mem_reset),
  .stream_command_desc_valid(desc_valid),
 .stream_command_desc_ready(desc_ready),
 .stream_command_desc_sequence(desc_sequence),
 .stream_command_desc_words(desc_words),
 .stream_command_desc_last(desc_last),
 .stream_command_data_valid(data_valid),
 .stream_command_data_ready(data_ready),
 .stream_command_data(data),
 .stream_command_start_valid(start_valid),
 .stream_command_abort_epoch(abort_epoch),
 .stream_command_sealed(sealed),
 .stream_command_sealed_sequence(sealed_sequence),
 .stream_command_transactions_idle(transactions_idle),
 .stream_command_memory_fault(replay_fault),
 .stream_command_memory_done(replay_done),
 .stream_command_epoch_reset(epoch_reset),.stream_command_restart_safe(restart_safe),.stream_command_restart_ack(restart_ack),
 .stream_status_fault(loader_fault),.stream_status_quarantined(loader_quarantine),
 .rf_capture_clock_clk(clk),.rf_capture_reset_reset(rf_capture_cold_reset),
 .rf_capture_samples_valid(adc_valid),.rf_capture_samples_data(adc_sample),
 .rf_capture_samples_sample_index(adc_capture_index),
 .rf_capture_samples_source_ok(!core_reset),.rf_capture_samples_source_fault(core_reset),
 .rf_capture_quarantine_read_observation(idle_observation),
 .rf_capture_quarantine_stopped(),.rf_capture_quarantine_bridge_fault(),
 .rf_capture_quarantine_recorder_reset(),
 .rf_capture_status_capturing(),.rf_capture_status_active(),.rf_capture_status_session_done(),
 .rf_capture_status_samples_seen(),.rf_capture_status_samples_dropped(),
 .audio_fast_clk(sync_fast_clk),.analog_core_clock_clk(clk),.analog_pixel_clock_clk(audio_pixel_clk),
 .analog_rf_rf_valid(in_valid&&in_ready),.analog_rf_rf_good(in_good),
 .analog_rf_rf_break(playback_core_reset||source_restart||(source_selected==2&&stream_fault)),.analog_rf_rf_sample(in_sample),
 .analog_rf_rf_last(rf_last&&in_ready),.analog_status_fault(sdram_observation),
 .analog_status_quiesced(),.analog_status_front_ready(),.analog_status_fault_code(),
 .analog_video_timing_video_done(audio_video_done),
 .analog_video_timing_edge_valid(audio_sync_bus[141]),.analog_video_timing_edge_good(audio_sync_bus[140]),.analog_video_timing_edge_locked(audio_sync_bus[139]),
 .analog_video_timing_edge_rf(audio_sync_bus[138:75]),.analog_video_timing_edge_phase(audio_sync_bus[74:67]),
 .analog_video_timing_field_valid(audio_sync_bus[66]),.analog_video_timing_field_good(audio_sync_bus[65]),.analog_video_timing_field_rf(audio_sync_bus[64:1]),
 .analog_display_timing_signal_lost(signal_lost),.analog_display_timing_display_idle(audio_display_idle),
 .analog_display_timing_display_start(audio_display_start),.analog_display_timing_hdmi_de(HDMI_TX_DE),
 .analog_display_timing_display_parity(out_parity),.analog_display_timing_display_rf(out_field),
 .f2h_irq1_in_irq(32'd0),.button_pio_external_connection_export(4'd15),
 .dipsw_pio_external_connection_export(4'd0),
 .led_pio_external_connection_in_port(hps_led),.led_pio_external_connection_out_port(hps_led),
 .hps_io_hps_osc_clk(HPS_CLK_25),
 .emif_hps_emif_mem_0_mem_cs(LPDDR4A_CS_n),
 .emif_hps_emif_mem_0_mem_ca(LPDDR4A_CA),
 .emif_hps_emif_mem_0_mem_cke(LPDDR4A_CKE),
 .emif_hps_emif_mem_0_mem_dq(LPDDR4A_DQ),
 .emif_hps_emif_mem_0_mem_dqs_t(LPDDR4A_DQS),
 .emif_hps_emif_mem_0_mem_dqs_c(LPDDR4A_DQS_n),
 .emif_hps_emif_mem_0_mem_dmi(LPDDR4A_DM),
 .emif_hps_emif_mem_ck_0_mem_ck_t(LPDDR4A_CK),
 .emif_hps_emif_mem_ck_0_mem_ck_c(LPDDR4A_CK_n),
 .emif_hps_emif_mem_reset_n_mem_reset_n(LPDDR4A_RESET_n),
 .emif_hps_emif_oct_0_oct_rzqin(LPDDR4A_RZQ),
 .emif_hps_emif_ref_clk_0_clk(LPDDR4A_REFCLK_p),
 .hps_io_emac0_tx_clk(HPS_ENET_TX_CLK),
 .hps_io_emac0_rx_clk(HPS_ENET_RX_CLK),
 .hps_io_emac0_tx_ctl(HPS_ENET_TX_CTL),
 .hps_io_emac0_rx_ctl(HPS_ENET_RX_CTL),
 .hps_io_emac0_txd0(HPS_ENET_TX_DATA[0]),
 .hps_io_emac0_txd1(HPS_ENET_TX_DATA[1]),
 .hps_io_emac0_rxd0(HPS_ENET_RX_DATA[0]),
 .hps_io_emac0_rxd1(HPS_ENET_RX_DATA[1]),
 .hps_io_emac0_txd2(HPS_ENET_TX_DATA[2]),
 .hps_io_emac0_txd3(HPS_ENET_TX_DATA[3]),
 .hps_io_emac0_rxd2(HPS_ENET_RX_DATA[2]),
 .hps_io_emac0_rxd3(HPS_ENET_RX_DATA[3]),
 .hps_io_mdio0_mdio(HPS_ENET_MDIO),
 .hps_io_mdio0_mdc(HPS_ENET_MDC),
 .hps_io_sdmmc_cclk(HPS_SD_CLK),
 .hps_io_sdmmc_cmd(HPS_SD_CMD),
 .hps_io_sdmmc_data0(HPS_SD_DATA[0]),
 .hps_io_sdmmc_data1(HPS_SD_DATA[1]),
 .hps_io_sdmmc_data2(HPS_SD_DATA[2]),
 .hps_io_sdmmc_data3(HPS_SD_DATA[3]),
 .hps_io_uart1_rx(HPS_UART_RX),
 .hps_io_uart1_tx(HPS_UART_TX),
 .hps_io_usb0_clk(HPS_USB_CLK),
 .hps_io_usb0_stp(HPS_USB_STP),
 .hps_io_usb0_dir(HPS_USB_DIR),
 .hps_io_usb0_nxt(HPS_USB_NXT),
 .hps_io_usb0_data0(HPS_USB_DATA[0]),
 .hps_io_usb0_data1(HPS_USB_DATA[1]),
 .hps_io_usb0_data2(HPS_USB_DATA[2]),
 .hps_io_usb0_data3(HPS_USB_DATA[3]),
 .hps_io_usb0_data4(HPS_USB_DATA[4]),
 .hps_io_usb0_data5(HPS_USB_DATA[5]),
 .hps_io_usb0_data6(HPS_USB_DATA[6]),
 .hps_io_usb0_data7(HPS_USB_DATA[7]),
 .hps_io_i2c1_sda(HPS_I2C_SDA),
 .hps_io_i2c1_scl(HPS_I2C_SCL),
 .hps_io_gpio28(HPS_GSENSOR_INT),
 .hps_io_gpio34(HPS_GSENSOR_I2C_EN),
 .hps_io_gpio40(HPS_KEY),
 .hps_io_gpio41(HPS_LED));

endmodule
