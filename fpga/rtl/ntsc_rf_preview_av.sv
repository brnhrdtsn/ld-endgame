// Simulation/synthesis top only: RF codes to backpressured RGB888 preview.
module ntsc_rf_preview_av #(parameter COEFFICIENT_FILE="coefficients.bin",
 parameter HILBERT_FILE="fm_hilbert.bin", LOWPASS_FILE="fm_lowpass.bin",
 parameter RF_FILTER_FILE="rf_bandpass.bin",parameter bit RF_FILTER=0,
 parameter bit FM_REPAIR=0, ENABLE_DNR=0, OUTPUT_YCBCR10=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210)(
 input wire sync_fast_clk,
 output wire [47:0] status_observe,
 input wire finish,
 input logic clk,reset,setup_75,
 input logic [1:0] mode,
 input logic [1:0] dnr_y_mode=2'd0,dnr_c_mode=2'd0,dehalo_mode=2'd0,cti_mode=2'd0,
 input logic rf_mtf_mode=1'b0,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 output logic [1:0] dnr_y_applied,dnr_c_applied,dehalo_applied,cti_applied,
 output logic rf_mtf_applied,
 output wire [137:0] rf_eq_tel_bus,
 output logic ire0_applied,
 input logic in_valid, output logic in_ready,
 input logic in_good, input logic [9:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid, input logic out_ready,
 output logic [23:0] out_rgb,
 output logic [29:0] out_ycbcr10,
 output logic out_good,out_colour_good,out_parity,
 output logic [63:0] out_field_start,out_line_index,
 output logic [9:0] out_x, output logic [8:0] out_y,
 output logic line_rejected,line_dropped,meta_aborted,protocol_error,
 // {discontinuity, fault, rejected intervals[31:0], repaired intervals[31:0]}.
 output wire [65:0] fm_repair_diagnostic,
 output logic [31:0] dropped_intervals
,
 output wire [141:0] audio_sync_bus,
 output wire [165:0] vbi_bus
, output wire drain_idle
,
input wire core_cold_reset,source_restart,memory_ready,
output wire [29:0] comb_awaddr,
output wire [7:0] comb_awlen,
output wire [2:0] comb_awsize,
output wire [1:0] comb_awburst,
output wire [6:0] comb_awid,
output wire comb_awvalid,
input wire comb_awready,
output wire [255:0] comb_wdata,
output wire [31:0] comb_wstrb,
output wire comb_wlast,
output wire comb_wvalid,
input wire comb_wready,
input wire [1:0] comb_bresp,
input wire [6:0] comb_bid,
input wire comb_bvalid,
output wire comb_bready,
output wire [29:0] comb_araddr,
output wire [7:0] comb_arlen,
output wire [2:0] comb_arsize,
output wire [1:0] comb_arburst,
output wire [6:0] comb_arid,
output wire comb_arvalid,
input wire comb_arready,
input wire [255:0] comb_rdata,
input wire [1:0] comb_rresp,
input wire [6:0] comb_rid,
input wire comb_rlast,
input wire comb_rvalid,
output wire comb_rready
);
wire d_decoder,d_preview;

 logic rgb_valid,rgb_ready,rgb_good,rgb_luma,rgb_known,rgb_parity,rgb_setup;
 logic signed [39:0] r,g,b;
 logic signed [26:0] y_iq,i_iq,q_iq;
 logic [63:0] field_id,line_id;
 logic [9:0] pixel; logic [8:0] slot;
 wire [17:0] agc_gain_bus;
 ntsc_rf_rgb_av #(.COEFFICIENT_FILE(COEFFICIENT_FILE),.HILBERT_FILE(HILBERT_FILE),.LOWPASS_FILE(LOWPASS_FILE),.RF_FILTER_FILE(RF_FILTER_FILE),.RF_FILTER(RF_FILTER),.RF_POWER_MIN(RF_POWER_MIN),.FM_REPAIR(FM_REPAIR),.SKIP_RGB_MATRIX(ENABLE_DNR)) decoder(.sync_fast_clk,.status_observe,.core_cold_reset,.source_restart,.memory_ready,.comb_awaddr(comb_awaddr),.comb_awlen(comb_awlen),.comb_awsize(comb_awsize),.comb_awburst(comb_awburst),.comb_awid(comb_awid),.comb_awvalid(comb_awvalid),.comb_awready(comb_awready),.comb_wdata(comb_wdata),.comb_wstrb(comb_wstrb),.comb_wlast(comb_wlast),.comb_wvalid(comb_wvalid),.comb_wready(comb_wready),.comb_bresp(comb_bresp),.comb_bid(comb_bid),.comb_bvalid(comb_bvalid),.comb_bready(comb_bready),.comb_araddr(comb_araddr),.comb_arlen(comb_arlen),.comb_arsize(comb_arsize),.comb_arburst(comb_arburst),.comb_arid(comb_arid),.comb_arvalid(comb_arvalid),.comb_arready(comb_arready),.comb_rdata(comb_rdata),.comb_rresp(comb_rresp),.comb_rid(comb_rid),.comb_rlast(comb_rlast),.comb_rvalid(comb_rvalid),.comb_rready(comb_rready),.finish,.drain_idle(d_decoder),.audio_sync_bus,.vbi_bus,.agc_gain_bus,
  .clk,.reset,.setup_75,.mode,.rf_mtf_mode,.rf_mtf_applied,.rf_eq_ctrl_bus,.rf_eq_tel_bus,.in_valid,.in_ready,.in_good,.in_sample,.in_index,
  .out_valid(rgb_valid),.out_ready(rgb_ready),.out_r(r),.out_g(g),.out_b(b),
  .out_y_iq(y_iq),.out_i_iq(i_iq),.out_q_iq(q_iq),
  .out_good(rgb_good),.out_luma_good(rgb_luma),.out_field_known(rgb_known),.out_parity(rgb_parity),
  .out_field_start(field_id),.out_line_index(line_id),.out_pixel(pixel),.out_slot(slot),.out_setup(rgb_setup),
  .out_cancel(),.out_index(),.out_phase(),.line_dropped,.meta_aborted,.protocol_error,.dropped_intervals,.fm_repair_diagnostic);
 generate if (ENABLE_DNR) begin: dnr_preview
  ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(1),.OUTPUT_YCBCR10(OUTPUT_YCBCR10)) preview(.drain_idle(d_preview),.clk,.fast_clk(sync_fast_clk),.reset,.setup_75,.in_setup(rgb_setup),
   .luma_gain_q8(agc_gain_bus[17:9]),.chroma_gain_q8(agc_gain_bus[8:0]),
   .dnr_y_mode,.dnr_c_mode,.dehalo_mode,.cti_mode,.dnr_y_applied,.dnr_c_applied,.dehalo_applied,.cti_applied,.ire0_applied,
   .in_valid(rgb_valid),.in_ready(rgb_ready),
   .in_y_iq(y_iq),.in_i_iq(i_iq),.in_q_iq(q_iq),
   .in_good(rgb_good),.in_luma_good(rgb_luma),
   .in_field_known(rgb_known),.in_parity(rgb_parity),.in_field_start(field_id),.in_line_index(line_id),
   .in_pixel(pixel),.in_slot(slot),.out_valid,.out_ready,.out_rgb,.out_ycbcr10,.out_good,.out_colour_good,
   .out_parity,.out_field_start,.out_line_index,.out_x,.out_y,.line_rejected);
 end else begin: direct_preview
  assign out_ycbcr10 = 30'd0;
  assign dnr_y_applied = 2'd0;
  assign dnr_c_applied = 2'd0;
  assign dehalo_applied = 2'd0;
  assign cti_applied = 2'd0;
  assign ire0_applied = ~setup_75;
  ntsc_rgb_preview preview(.drain_idle(d_preview),.clk,.reset,.in_valid(rgb_valid),.in_ready(rgb_ready),
   .in_r(r),.in_g(g),.in_b(b),.in_good(rgb_good),.in_luma_good(rgb_luma),
   .in_field_known(rgb_known),.in_parity(rgb_parity),.in_field_start(field_id),.in_line_index(line_id),
   .in_pixel(pixel),.in_slot(slot),.out_valid,.out_ready,.out_rgb,.out_good,.out_colour_good,
   .out_parity,.out_field_start,.out_line_index,.out_x,.out_y,.line_rejected);
 end endgenerate
assign drain_idle=d_decoder&&d_preview;
endmodule
