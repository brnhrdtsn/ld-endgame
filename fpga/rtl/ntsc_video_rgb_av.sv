module ntsc_video_rgb_av #(parameter bit BURST_RECOVERY=0,parameter bit PHASE_ONLY=0, parameter COEFFICIENT_FILE="coefficients.bin", parameter bit CHROMA_HOLDOVER=0, parameter bit SKIP_RGB_MATRIX=0, parameter bit PAL_MODE=1'b0, parameter integer PAL_COMB_MODE=0)(
 input wire sync_fast_clk,
 output wire [47:0] status_observe,
 input wire [17:0] rf_power, input wire burst_rf_valid,burst_rf_good,burst_rf_supported,input wire signed[23:0] burst_rf_sample,input wire[63:0] burst_rf_index,
 input wire fm_rep_valid=1'b0, input wire [4:0] fm_rep_group=5'd0,
 input logic clk,reset,setup_75,
 input logic asym_iq_en=1'b0,
 input logic [1:0] mode,
 input logic in_valid,output logic in_ready,
 input logic in_good,
 input logic signed [23:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid,input logic out_ready,
 output logic signed [39:0] out_r,out_g,out_b,
 output logic signed [26:0] out_y_iq,out_i_iq,out_q_iq,
 output logic out_good,out_luma_good,out_field_known,out_parity,out_cancel,
 output logic [63:0] out_index,out_line_index,out_field_start,
 output logic [7:0] out_phase,
 output logic [9:0] out_pixel,
 output logic [8:0] out_slot,
 output wire out_setup,
 output logic line_dropped,meta_aborted,protocol_error,
 output logic [31:0] dropped_intervals
,
 output wire repair_vertical,output wire [141:0] audio_sync_bus,
 output wire [165:0] vbi_bus,
 output wire [17:0] agc_gain_bus,
 input  wire        cc_pop = 1'b0,
 output wire [23:0] cc_word,
 output wire [23:0] wss_word,
 output wire [23:0] ped_word,
 output wire [23:0] do_word,
 input  logic [1:0] doc_mode = 2'd1,
 output wire [23:0] doc_temp_word,
 output wire [23:0] doc_spat_word
, output wire drain_idle
, input wire finish,core_cold_reset,source_restart,memory_ready,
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
 wire [31:0] observe_engine;wire [7:0] observe_rgb;
 wire pv,pr,pg,p_repaired,p_shallow,pk,pp,ps,pd,ph,pvsw,pfinish,front_idle,front_fault;
 wire signed [23:0] sample;wire signed [18:0] c2;wire c2_good;
 wire [63:0] pf,pl;wire [8:0] slot;wire [9:0] pixel;wire signed [15:0] phase;
 wire [31:0] producer_drops;
 comb3d_board_frontend #(.COEFFICIENT_FILE(COEFFICIENT_FILE),.PAL_MODE(PAL_MODE)) frontend(.sync_fast_clk,.clk,.reset,.finish,.setup_75,
  .rf_power,.burst_rf_valid,.burst_rf_good,.burst_rf_supported,.burst_rf_sample,.burst_rf_index,.fm_rep_valid,.fm_rep_group,
  .in_valid,.in_ready,.in_good,.in_sample,.in_index,
  .out_valid(pv),.out_ready(pr),.out_sample(sample),.out_good(pg),.out_repaired(p_repaired),.out_shallow(p_shallow),.out_known(pk),.out_parity(pp),.out_setup(ps),
  .out_field(pf),.out_line(pl),.out_slot(slot),.out_pixel(pixel),.out_c2(c2),.out_c2_good(c2_good),
  .out_desc_valid(pd),.out_desc_good(ph),.out_desc_vswitch(pvsw),.out_desc_phase(phase),.out_finish(pfinish),.drain_idle(front_idle),
  .protocol_error(front_fault),.line_dropped,.meta_aborted,.dropped_intervals,.dropped_lines(producer_drops),.repair_vertical,.audio_sync_bus,.vbi_bus,.agc_gain_bus,.cc_pop,.cc_word,.wss_word,.ped_word,.do_word);
 wire yv,yr,yg,yp,ys,yd,yh,yvsw,comb_fault,comb_error,comb_idle;
 wire signed [25:0] yy;wire signed [24:0] yc;
 wire [9:0] yx;wire [8:0] yslot;wire [63:0] yf,yl;wire signed [15:0] yphase;
 wire [31:0] comb_drops,field_drops;
 comb3d_board_engine #(.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE)) comb(.fast_clk(sync_fast_clk),.status_observe(observe_engine),.clk,.reset(core_cold_reset),.source_restart,.memory_ready,.finish(pfinish),
  .in_valid(pv),.in_ready(pr),.in_sample(sample),.in_good(pg),.in_repaired(p_repaired),.in_shallow(p_shallow),.in_known(pk),.in_parity(pp),.in_setup(ps),
  .in_field(pf),.in_line(pl),.in_slot(slot),.in_pixel(pixel),.in_c2(c2),.in_c2_good(c2_good),
  .desc_valid(pd),.desc_good(ph),.desc_vswitch(pvsw),.desc_phase(phase),.desc_line(pl),.doc_mode,.doc_temp_word,.doc_spat_word,
  .out_valid(yv),.out_ready(yr),.out_y(yy),.out_c(yc),.out_good(yg),.out_pixel(yx),.out_slot(yslot),
  .out_parity(yp),.out_setup(ys),.out_field(yf),.out_line(yl),.out_desc_valid(yd),.out_desc_good(yh),.out_desc_vswitch(yvsw),.out_desc_phase(yphase),
  .out_cancel,.fault(comb_fault),.protocol_error(comb_error),.drain_idle(comb_idle),.dropped_fields(field_drops),.dropped_lines(comb_drops),
 .awaddr(comb_awaddr),.awlen(comb_awlen),.awsize(comb_awsize),.awburst(comb_awburst),.awid(comb_awid),.awvalid(comb_awvalid),.awready(comb_awready),.wdata(comb_wdata),.wstrb(comb_wstrb),.wlast(comb_wlast),.wvalid(comb_wvalid),.wready(comb_wready),.bresp(comb_bresp),.bid(comb_bid),.bvalid(comb_bvalid),.bready(comb_bready),.araddr(comb_araddr),.arlen(comb_arlen),.arsize(comb_arsize),.arburst(comb_arburst),.arid(comb_arid),.arvalid(comb_arvalid),.arready(comb_arready),.rdata(comb_rdata),.rresp(comb_rresp),.rid(comb_rid),.rlast(comb_rlast),.rvalid(comb_rvalid),.rready(comb_rready));
 wire rgb_idle,rgb_error;
 // DDR replay can feed one sample/clock. Its backpressure permits the existing
 // RGB line RAM to serve as the sole completed-line staging buffer.
 rgb_shared_line #(.SKIP_RGB_MATRIX(SKIP_RGB_MATRIX),.PAL_MODE(PAL_MODE)) rgb(.fast_clk(sync_fast_clk),.status_observe(observe_rgb),.clk,.reset(core_cold_reset),.cancel(out_cancel),.setup_75(ys),.asym_iq_en,
  .in_valid(yv),.in_ready(yr),.in_y(yy),.in_c(yc),.in_good(yg),.in_field_known(1'b1),.in_parity(yp),
  .in_index(64'd0),.in_phase(8'd0),.in_line_index(yl),.in_field_start(yf),.in_pixel(yx),.in_slot(yslot),
  .desc_valid(yd),.desc_good(yh),.desc_vswitch(yvsw),.desc_phase(yphase),.desc_line(yl),
  .out_valid,.out_ready,.out_r,.out_g,.out_b,.out_y_iq,.out_i_iq,.out_q_iq,.out_good,.out_luma_good,.out_field_known,.out_parity,
  .out_index,.out_phase,.out_line_index,.out_field_start,.out_pixel,.out_slot,.out_setup,.protocol_error(rgb_error),.drain_idle(rgb_idle));
 assign protocol_error=front_fault||comb_error||comb_fault||rgb_error;
 assign drain_idle=front_idle&&comb_idle&&rgb_idle;
assign status_observe={observe_rgb,observe_engine,2'b0,comb_fault,1'b0,rgb_idle,comb_idle,front_idle,source_restart};
endmodule
