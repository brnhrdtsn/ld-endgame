// Completed-line metadata on the cancellation-aware early TBC.
module ntsc_video_early_tagged_av #(
    parameter COEFFICIENT_FILE = "coefficients.bin",
    parameter bit PAL_MODE = 1'b0
)(
 input wire sync_fast_clk,
    input logic clk, reset,
    input logic in_valid, output logic in_ready,
    input logic in_good,
    input logic signed [23:0] in_sample,
    input logic [63:0] in_index,
    output logic out_valid, input logic out_ready,
    output logic signed [23:0] out_sample,
    output logic out_good, out_clipped,
    output logic [63:0] out_index,
    output logic [7:0] out_phase,
    output logic [9:0] out_pixel,
    output logic [63:0] out_line_index,
    output logic [7:0] out_line_phase,
    output logic out_discontinuous, out_burst_locked,
    output logic [1:0] out_burst_state,
    output logic out_reference_reset,
    output logic out_slope, out_cancel, request_expired,
    output logic burst_valid, burst_good, burst_discontinuous, burst_reference_reset, burst_overrun,
    output logic [1:0] burst_state,
    output logic signed [15:0] burst_phase, burst_correction,
    output logic [58:0] burst_power,
    output logic [63:0] burst_line_index,
    output logic field_valid,
    output logic [63:0] field_start,
    output logic field_parity, parity_known,
    output logic line_dropped,
    output logic [31:0] dropped_intervals,
    output logic meta_valid,meta_field_known,meta_line_good,meta_pair_allowed,meta_parity,meta_aborted,
    output logic [63:0] meta_field_start,meta_line_index,
    output logic [8:0] meta_slot
,
 output wire repair_vertical,output wire [141:0] audio_sync_bus
, output wire sync_tip_valid
, output wire drain_idle
);
wire d_video;

    ntsc_video_early_av #(.COEFFICIENT_FILE(COEFFICIENT_FILE),.PAL_MODE(PAL_MODE)) video(.sync_fast_clk,.drain_idle(d_video),.repair_vertical,.audio_sync_bus,.sync_tip_valid,.*);
    ntsc_line_metadata #(.PAL_MODE(PAL_MODE)) metadata(.clk,.reset,.field_valid,.field_parity,.parity_known,.field_start,
        .in_cancel(out_cancel),.in_slope(out_slope),
        .in_strobe(out_valid && out_ready),.in_good(out_good),.in_discontinuous(out_discontinuous),
        .in_reference_reset(out_reference_reset),.in_burst_state(out_burst_state),.in_pixel(out_pixel),
        .in_line_index(out_line_index),.meta_valid,.meta_field_known,.meta_line_good,.meta_pair_allowed,
        .meta_parity,.meta_aborted,.meta_field_start,.meta_line_index,.meta_slot);
assign drain_idle=d_video&&!meta_valid;
endmodule
