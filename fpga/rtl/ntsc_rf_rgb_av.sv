// Isolated ADC-code to RGB pipeline; no physical ADC pins or HDMI.
module ntsc_rf_rgb_av #(parameter bit GUARDED_REPAIR=1,parameter bit REFERENCE_POLICY=1,parameter bit BURST_RECOVERY=1,parameter bit PHASE_ONLY=1, parameter COEFFICIENT_FILE="coefficients.bin",
 parameter HILBERT_FILE="fm_hilbert.bin", LOWPASS_FILE="fm_lowpass.bin",
 parameter RF_FILTER_FILE="rf_bandpass.bin",parameter bit RF_FILTER=0,
 parameter bit FM_REPAIR=0, CANDIDATE=1, SKIP_RGB_MATRIX=0, PAL_MODE=1'b0,
 parameter integer PAL_COMB_MODE=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210)(
 input wire sync_fast_clk,
 output wire [47:0] status_observe,
 input logic finish,input logic clk,reset,setup_75,
 input logic [1:0] mode,
 input logic rf_mtf_mode=1'b0,
 output logic rf_mtf_applied,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 input logic        rfsic_en=1'b0,
 input logic        asym_iq_en=1'b0,
 output wire [137:0] rf_eq_tel_bus,
 output wire        rfsic_active,
 output wire [23:0] rfsic_status,
 input logic in_valid,output logic in_ready,
 input logic in_good,
 input logic [9:0] in_sample,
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
 // {discontinuity, fault, rejected intervals[31:0], repaired intervals[31:0]}.
 output wire [65:0] fm_repair_diagnostic,
 output logic [31:0] dropped_intervals
,
 output wire [141:0] audio_sync_bus,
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
wire repair_vertical;wire d_video,d_conditioning,d_fm;

 wire [17:0] rf_power; wire burst_rf_valid,burst_rf_good,burst_rf_supported;wire signed[23:0] burst_rf_sample;wire[63:0] burst_rf_index;
 wire fm_rep_valid; wire [4:0] fm_rep_group;
 logic fm_valid,fm_ready,fm_good;
 logic signed [23:0] fm_sample;
 logic [63:0] fm_index;
 localparam bit USE_ANALYTIC_CONJ = RF_FILTER && CANDIDATE && FM_REPAIR;
 logic rf_valid,rf_ready,rf_good;
 logic [63:0] rf_index;
 logic [(USE_ANALYTIC_CONJ ? 10 : (RF_FILTER ? 17 : 10))-1:0] rf_sample;
 if(USE_ANALYTIC_CONJ) begin: analytic_direct
  assign d_conditioning=!in_valid;assign rf_valid=in_valid;assign in_ready=rf_ready;assign rf_good=in_good;
  assign rf_sample=in_sample;assign rf_index=in_index;
 end else if(RF_FILTER) begin: conditioning
  if(CANDIDATE)begin: compact
  ntsc_rf_conditioner_candidate #(.COEFFICIENT_FILE("reference65.bin"),.TAPS(65),.PADDING(16),.SAMPLE_WIDTH(16)) filter(.drain_idle(d_conditioning),
   .clk,.reset,.in_valid,.in_ready,.in_good,.in_sample,.in_index,
   .out_valid(rf_valid),.out_ready(rf_ready),.out_good(rf_good),.out_sample(rf_sample),.out_index(rf_index));
  end else begin: original
  ntsc_rf_conditioner #(.COEFFICIENT_FILE(RF_FILTER_FILE)) filter(.drain_idle(d_conditioning),
   .clk,.reset,.in_valid,.in_ready,.in_good,.in_sample,.in_index,
   .out_valid(rf_valid),.out_ready(rf_ready),.out_good(rf_good),.out_sample(rf_sample),.out_index(rf_index));
  end
 end else begin: bypass
  assign d_conditioning=!in_valid;assign rf_valid=in_valid;assign in_ready=rf_ready;assign rf_good=in_good;
  assign rf_sample=in_sample;assign rf_index=in_index;
 end
 if(FM_REPAIR) begin: repaired
 ntsc_video_fm_repaired #(.GUARDED_REPAIR(GUARDED_REPAIR),.REFERENCE_POLICY(REFERENCE_POLICY),.ANALYTIC_CONJ(USE_ANALYTIC_CONJ),.HILBERT_FILE(HILBERT_FILE),.LOWPASS_FILE(LOWPASS_FILE),.CENTERED_Q4(RF_FILTER),.RF_POWER_MIN(RF_POWER_MIN),.PAL_MODE(PAL_MODE)) fm(.fast_clk(sync_fast_clk),.finish(finish&&d_conditioning&&!rf_valid),.repair_vertical,.audio_sync_bus,.drain_idle(d_fm),
  .clk,.reset,.core_cold_reset,.rf_mtf_mode,.rf_mtf_applied,.rf_eq_ctrl_bus,.rfsic_en,.rf_eq_tel_bus,.rfsic_active,.rfsic_status,.in_valid(rf_valid),.in_ready(rf_ready),.in_good(rf_good),.in_sample(rf_sample),.in_index(rf_index),
  .out_valid(fm_valid),.out_ready(fm_ready),.out_good(fm_good),.out_sample(fm_sample),.out_index(fm_index),
  .out_original_good(),.out_repaired(),.rf_power,.burst_rf_valid,.burst_rf_good,.burst_rf_supported,.burst_rf_sample,.burst_rf_index,
  .fm_rep_valid,.fm_rep_group,
  .repair_discontinuity(fm_repair_diagnostic[65]),.repair_fault(fm_repair_diagnostic[64]),
  .rejected_intervals(fm_repair_diagnostic[63:32]),.repaired_intervals(fm_repair_diagnostic[31:0]));
 end else begin: legacy
 assign rf_mtf_applied = 1'b0;
 assign rf_eq_tel_bus = 138'd0;
 assign rfsic_active = 1'b0;
 assign rfsic_status = 24'd0;
 ntsc_video_fm #(.HILBERT_FILE(HILBERT_FILE),.LOWPASS_FILE(LOWPASS_FILE),.CENTERED_Q4(RF_FILTER),.RF_POWER_MIN(RF_POWER_MIN)) fm(.drain_idle(d_fm),
  .clk,.reset,.in_valid(rf_valid),.in_ready(rf_ready),.in_good(rf_good),.in_sample(rf_sample),.in_index(rf_index),
  .out_valid(fm_valid),.out_ready(fm_ready),.out_good(fm_good),.out_sample(fm_sample),.out_index(fm_index));
 assign fm_repair_diagnostic=66'd0;assign rf_power=18'd0;assign burst_rf_valid=0;assign burst_rf_good=0;assign burst_rf_supported=0;assign burst_rf_sample=0;assign burst_rf_index=0;assign fm_rep_valid=0;assign fm_rep_group=5'd0;
 end
 ntsc_video_rgb_av #(.BURST_RECOVERY(BURST_RECOVERY),.PHASE_ONLY(PHASE_ONLY),.COEFFICIENT_FILE(COEFFICIENT_FILE),.CHROMA_HOLDOVER(CANDIDATE),.SKIP_RGB_MATRIX(SKIP_RGB_MATRIX),.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE)) video(.sync_fast_clk,.status_observe,.core_cold_reset,.source_restart,.memory_ready,.comb_awaddr(comb_awaddr),.comb_awlen(comb_awlen),.comb_awsize(comb_awsize),.comb_awburst(comb_awburst),.comb_awid(comb_awid),.comb_awvalid(comb_awvalid),.comb_awready(comb_awready),.comb_wdata(comb_wdata),.comb_wstrb(comb_wstrb),.comb_wlast(comb_wlast),.comb_wvalid(comb_wvalid),.comb_wready(comb_wready),.comb_bresp(comb_bresp),.comb_bid(comb_bid),.comb_bvalid(comb_bvalid),.comb_bready(comb_bready),.comb_araddr(comb_araddr),.comb_arlen(comb_arlen),.comb_arsize(comb_arsize),.comb_arburst(comb_arburst),.comb_arid(comb_arid),.comb_arvalid(comb_arvalid),.comb_arready(comb_arready),.comb_rdata(comb_rdata),.comb_rresp(comb_rresp),.comb_rid(comb_rid),.comb_rlast(comb_rlast),.comb_rvalid(comb_rvalid),.comb_rready(comb_rready),.finish(finish&&d_conditioning&&d_fm&&!fm_valid),.repair_vertical,.drain_idle(d_video),.audio_sync_bus,.vbi_bus,.agc_gain_bus,.cc_pop,.cc_word,.wss_word,.ped_word,.do_word,.doc_mode,.doc_temp_word,.doc_spat_word,.rf_power,.burst_rf_valid,.burst_rf_good,.burst_rf_supported,.burst_rf_sample,.burst_rf_index,.fm_rep_valid,.fm_rep_group,
  .clk,.reset,.setup_75,.asym_iq_en,.mode,.in_valid(fm_valid),.in_ready(fm_ready),.in_good(fm_good),.in_sample(fm_sample),.in_index(fm_index),
  .out_valid,.out_ready,.out_r,.out_g,.out_b,.out_y_iq,.out_i_iq,.out_q_iq,.out_good,.out_luma_good,.out_field_known,.out_parity,.out_cancel,
  .out_index,.out_line_index,.out_field_start,.out_phase,.out_pixel,.out_slot,.out_setup,.line_dropped,.meta_aborted,.protocol_error,.dropped_intervals);
assign drain_idle=d_conditioning&&d_fm&&d_video;
endmodule
