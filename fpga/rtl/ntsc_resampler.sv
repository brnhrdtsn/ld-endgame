// Isolated externally scheduled sample-store + FIR. No sync/burst controller yet.
module ntsc_resampler #(
    parameter COEFFICIENT_FILE = "coefficients.bin"
)(
    input logic clk, reset,
    input logic sample_valid, sample_good,
    input logic signed [23:0] sample_data,
    input logic [63:0] sample_index,
    input logic req_valid, output logic req_ready,
    input logic [63:0] req_start,
    input logic [7:0] req_phase,
    output logic out_valid, input logic out_ready,
    output logic signed [23:0] out_sample,
    output logic out_good, out_clipped,
    output logic [63:0] out_index,
    output logic [7:0] out_phase
, output wire drain_idle
);
wire d_store,d_mac;

    logic valid, ready, good;
    logic [191:0] samples;
    logic [1:0] group_number;
    logic [7:0] phase;
    logic [63:0] index;
    ntsc_sample_store store(.drain_idle(d_store),.clk, .reset, .sample_valid, .sample_good, .sample_data,
        .sample_index, .req_valid, .req_ready, .req_start, .req_phase,
        .out_valid(valid), .out_ready(ready), .out_samples(samples), .out_good(good),
        .out_group(group_number), .out_phase(phase), .out_index(index));
    ntsc_resampler_mac #(.COEFFICIENT_FILE(COEFFICIENT_FILE)) mac(.drain_idle(d_mac),.clk, .reset,
        .in_valid(valid), .in_ready(ready), .in_samples(samples), .in_good(good),
        .in_group(group_number), .in_phase(phase), .in_index(index),
        .out_valid, .out_ready, .out_sample, .out_good, .out_clipped, .out_index, .out_phase);
assign drain_idle=d_store&&d_mac;
endmodule
