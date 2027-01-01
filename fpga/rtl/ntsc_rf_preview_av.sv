// Simulation/synthesis top only: RF codes to backpressured RGB888 preview.
module ntsc_rf_preview_av #(parameter COEFFICIENT_FILE="coefficients.bin",
 parameter HILBERT_FILE="fm_hilbert.bin", LOWPASS_FILE="fm_lowpass.bin",
 parameter RF_FILTER_FILE="rf_bandpass.bin",parameter bit RF_FILTER=0,
 parameter bit FM_REPAIR=0, ENABLE_DNR=0, OUTPUT_YCBCR10=0, PAL_MODE=1'b0,
 parameter integer PAL_COMB_MODE=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210,
 localparam int OUT_Y_W = PAL_MODE ? 10 : 9)(
 input wire sync_fast_clk,
 output wire [47:0] status_observe,
 input wire finish,
 input logic clk,reset,setup_75,
 input logic [1:0] mode,
 input logic [1:0] dnr_y_mode=2'd0,dnr_c_mode=2'd0,dehalo_mode=2'd0,cti_mode=2'd0,
 input logic rf_mtf_mode=1'b0,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 input logic [8:0]  p2_ctrl_bus=9'd0, // {b5_slope[3:0], b5_wiener_en, cfl_en, asym_iq_en, yc_align_en, rfsic_en}
 output logic [1:0] dnr_y_applied,dnr_c_applied,dehalo_applied,cti_applied,
 output logic rf_mtf_applied,
 output wire [137:0] rf_eq_tel_bus,
 output wire [47:0] p2_tel_bus,       // {p2_sel15_rfsic[23:0], p2_sel14_status[23:0]}
 output logic ire0_applied,
 input logic in_valid, output logic in_ready,
 input logic in_good, input logic [9:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid, input logic out_ready,
 output logic [23:0] out_rgb,
 output logic [29:0] out_ycbcr10,
 output logic out_good,out_colour_good,out_parity,
 output logic [63:0] out_field_start,out_line_index,
 output logic [9:0] out_x, output logic [OUT_Y_W-1:0] out_y,
 output logic line_rejected,line_dropped,meta_aborted,protocol_error,
 // {discontinuity, fault, rejected intervals[31:0], repaired intervals[31:0]}.
 output wire [65:0] fm_repair_diagnostic,
 output logic [31:0] dropped_intervals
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
 output wire [23:0] doc_spat_word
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
wire d_decoder,d_align,d_p4,d_preview;
 wire rfsic_active_w;
 wire [23:0] rfsic_status_w;
 wire p2_rfsic_en    = p2_ctrl_bus[0];
 wire p2_yc_align_en = p2_ctrl_bus[1];
 wire p2_asym_iq_en  = p2_ctrl_bus[2];
 wire p2_cfl_en      = p2_ctrl_bus[3];
 wire p2_b5_en       = p2_ctrl_bus[4];
 wire [3:0] p2_b5_slope = p2_ctrl_bus[8:5];

 logic rgb_valid,rgb_ready,rgb_good,rgb_luma,rgb_known,rgb_parity,rgb_setup;
 logic signed [39:0] r,g,b;
 logic signed [26:0] y_iq,i_iq,q_iq;
 logic [63:0] field_id,line_id;
 logic [9:0] pixel; logic [8:0] slot;
 wire [17:0] agc_gain_bus;
 ntsc_rf_rgb_av #(.COEFFICIENT_FILE(COEFFICIENT_FILE),.HILBERT_FILE(HILBERT_FILE),.LOWPASS_FILE(LOWPASS_FILE),.RF_FILTER_FILE(RF_FILTER_FILE),.RF_FILTER(RF_FILTER),.RF_POWER_MIN(RF_POWER_MIN),.FM_REPAIR(FM_REPAIR),.SKIP_RGB_MATRIX(ENABLE_DNR),.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE)) decoder(.sync_fast_clk,.status_observe,.core_cold_reset,.source_restart,.memory_ready,.comb_awaddr(comb_awaddr),.comb_awlen(comb_awlen),.comb_awsize(comb_awsize),.comb_awburst(comb_awburst),.comb_awid(comb_awid),.comb_awvalid(comb_awvalid),.comb_awready(comb_awready),.comb_wdata(comb_wdata),.comb_wstrb(comb_wstrb),.comb_wlast(comb_wlast),.comb_wvalid(comb_wvalid),.comb_wready(comb_wready),.comb_bresp(comb_bresp),.comb_bid(comb_bid),.comb_bvalid(comb_bvalid),.comb_bready(comb_bready),.comb_araddr(comb_araddr),.comb_arlen(comb_arlen),.comb_arsize(comb_arsize),.comb_arburst(comb_arburst),.comb_arid(comb_arid),.comb_arvalid(comb_arvalid),.comb_arready(comb_arready),.comb_rdata(comb_rdata),.comb_rresp(comb_rresp),.comb_rid(comb_rid),.comb_rlast(comb_rlast),.comb_rvalid(comb_rvalid),.comb_rready(comb_rready),.finish,.drain_idle(d_decoder),.audio_sync_bus,.vbi_bus,.agc_gain_bus,.cc_pop,.cc_word,.wss_word,.ped_word,.do_word,.doc_mode,.doc_temp_word,.doc_spat_word,
  .clk,.reset,.setup_75,.mode,.rf_mtf_mode,.rf_mtf_applied,.rf_eq_ctrl_bus,.rfsic_en(p2_rfsic_en),.asym_iq_en(p2_asym_iq_en),.rf_eq_tel_bus,.rfsic_active(rfsic_active_w),.rfsic_status(rfsic_status_w),.in_valid,.in_ready,.in_good,.in_sample,.in_index,
  .out_valid(rgb_valid),.out_ready(rgb_ready),.out_r(r),.out_g(g),.out_b(b),
  .out_y_iq(y_iq),.out_i_iq(i_iq),.out_q_iq(q_iq),
  .out_good(rgb_good),.out_luma_good(rgb_luma),.out_field_known(rgb_known),.out_parity(rgb_parity),
  .out_field_start(field_id),.out_line_index(line_id),.out_pixel(pixel),.out_slot(slot),.out_setup(rgb_setup),
  .out_cancel(),.out_index(),.out_phase(),.line_dropped,.meta_aborted,.protocol_error,.dropped_intervals,.fm_repair_diagnostic);
 generate if (ENABLE_DNR) begin: dnr_preview
  wire al_valid, al_ready, al_good, al_luma, al_known, al_parity, al_setup;
  wire signed [26:0] al_y, al_i, al_q;
  wire [63:0] al_field_id, al_line_id;
  wire [9:0] al_pixel; wire [8:0] al_slot;
  wire p4_valid, p4_ready, p4_good, p4_luma, p4_known, p4_parity, p4_setup;
  wire signed [26:0] p4_y, p4_i, p4_q;
  wire [63:0] p4_field_id, p4_line_id;
  wire [9:0] p4_pixel; wire [8:0] p4_slot;
  wire signed [5:0] yc_shift_q3_w;
  wire yc_locked_w;
  wire [7:0] b5_sig_h0_w;
  yc_auto_align #(.PAL_MODE(PAL_MODE)) yc_align (
   .clk, .reset, .yc_align_en(p2_yc_align_en),
   .in_valid(rgb_valid), .in_ready(rgb_ready),
   .in_y_iq(y_iq), .in_i_iq(i_iq), .in_q_iq(q_iq),
   .in_luma_good(rgb_luma), .in_good(rgb_good), .in_field_known(rgb_known), .in_parity(rgb_parity), .in_setup(rgb_setup),
   .in_field_start(field_id), .in_line_index(line_id), .in_slot(slot), .in_pixel(pixel),
   .out_valid(al_valid), .out_ready(al_ready),
   .out_y_iq(al_y), .out_i_iq(al_i), .out_q_iq(al_q),
   .out_luma_good(al_luma), .out_good(al_good), .out_field_known(al_known), .out_parity(al_parity), .out_setup(al_setup),
   .out_field_start(al_field_id), .out_line_index(al_line_id), .out_slot(al_slot), .out_pixel(al_pixel),
   .yc_shift_q3(yc_shift_q3_w), .yc_locked(yc_locked_w), .drain_idle(d_align)
  );
  if (PAL_MODE) begin : gen_pal_p4_notch
   pal_uv_p4_notch u_pal_p4 (
    .clk, .reset,
    .in_valid(al_valid), .in_ready(al_ready),
    .in_y_iq(al_y), .in_i_iq(al_i), .in_q_iq(al_q),
    .in_luma_good(al_luma), .in_good(al_good), .in_field_known(al_known), .in_parity(al_parity), .in_setup(al_setup),
    .in_field_start(al_field_id), .in_line_index(al_line_id), .in_slot(al_slot), .in_pixel(al_pixel),
    .out_valid(p4_valid), .out_ready(p4_ready),
    .out_y_iq(p4_y), .out_i_iq(p4_i), .out_q_iq(p4_q),
    .out_luma_good(p4_luma), .out_good(p4_good), .out_field_known(p4_known), .out_parity(p4_parity), .out_setup(p4_setup),
    .out_field_start(p4_field_id), .out_line_index(p4_line_id), .out_slot(p4_slot), .out_pixel(p4_pixel),
    .drain_idle(d_p4)
   );
  end else begin : gen_ntsc_p4_bypass
   assign p4_valid = al_valid; assign al_ready = p4_ready;
   assign p4_y = al_y; assign p4_i = al_i; assign p4_q = al_q;
   assign p4_luma = al_luma; assign p4_good = al_good; assign p4_known = al_known; assign p4_parity = al_parity; assign p4_setup = al_setup;
   assign p4_field_id = al_field_id; assign p4_line_id = al_line_id; assign p4_slot = al_slot; assign p4_pixel = al_pixel;
   assign d_p4 = 1'b1;
  end
  assign p2_tel_bus = {
   rfsic_status_w,
   4'h2, rfsic_active_w, p2_b5_en, p2_cfl_en, p2_asym_iq_en, p2_yc_align_en, yc_locked_w, yc_shift_q3_w, b5_sig_h0_w
  };
  ntsc_yiq_dnr_preview #(.USE_LINE_SETUP(1),.OUTPUT_YCBCR10(OUTPUT_YCBCR10),.PAL_MODE(PAL_MODE)) preview(.drain_idle(d_preview),.clk,.fast_clk(sync_fast_clk),.reset,.setup_75,.in_setup(p4_setup),
   .luma_gain_q8(agc_gain_bus[17:9]),.chroma_gain_q8(agc_gain_bus[8:0]),
   .dnr_y_mode,.dnr_c_mode,.dehalo_mode,.cti_mode,.cfl_en(p2_cfl_en),.b5_wiener_en(p2_b5_en),.b5_slope(p2_b5_slope),.b5_sig_h0(b5_sig_h0_w),
   .dnr_y_applied,.dnr_c_applied,.dehalo_applied,.cti_applied,.ire0_applied,
   .in_valid(p4_valid),.in_ready(p4_ready),
   .in_y_iq(p4_y),.in_i_iq(p4_i),.in_q_iq(p4_q),
   .in_good(p4_good),.in_luma_good(p4_luma),
   .in_field_known(p4_known),.in_parity(p4_parity),.in_field_start(p4_field_id),.in_line_index(p4_line_id),
   .in_pixel(p4_pixel),.in_slot(p4_slot),.out_valid,.out_ready,.out_rgb,.out_ycbcr10,.out_good,.out_colour_good,
   .out_parity,.out_field_start,.out_line_index,.out_x,.out_y,.line_rejected);
 end else begin: direct_preview
  assign d_align = 1'b1;
  assign d_p4 = 1'b1;
  assign p2_tel_bus = {rfsic_status_w, 4'h2, rfsic_active_w, 19'd0};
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
assign drain_idle=d_decoder&&d_align&&d_p4&&d_preview;
endmodule
