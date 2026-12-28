module ntsc_burst_tracker #(parameter bit EARLY_WINDOW=0, parameter bit PAL_MODE=1'b0) (
    input logic origin_qualified,origin_sign,
    input logic in_pilot_predicted = 1'b0,
    input logic clk,reset,in_strobe,in_good,in_discontinuous,
    input logic signed [23:0] in_sample,
    input logic [9:0] in_pixel,
    input logic [63:0] in_line_index,
    output logic out_valid,out_good,out_discontinuous,out_reference_reset,out_overrun,
    output logic [1:0] out_state,
    output logic signed [15:0] out_phase,out_correction,
    output logic [58:0] out_power,
    output logic [63:0] out_line_index
, output wire drain_idle
);
wire d_measure, lock_busy;

    logic valid,good,gap;
    logic signed [15:0] phase;
    logic [58:0] power;
    logic [63:0] tag;
    ntsc_burst_measure #(.EARLY_WINDOW(EARLY_WINDOW),.PAL_MODE(PAL_MODE)) measure(.drain_idle(d_measure),.clk,.reset,.in_strobe,.in_good,.in_discontinuous,
        .in_sample,.in_pixel,.in_line_index,.out_supported(),.out_valid(valid),.out_good(good),
        .out_discontinuous(gap),.out_overrun,.out_phase(phase),.out_power(power),.out_line_index(tag));
    ntsc_burst_lock #(.PAL_MODE(PAL_MODE)) tracker(.origin_qualified,.origin_sign,.in_pilot_predicted,.clk,.reset,.in_valid(valid),.in_good(good),.in_discontinuous(gap),
        .in_phase(phase),.in_power(power),.in_line_index(tag),.out_valid,.out_good,
        .out_discontinuous,.out_reference_reset,.out_state,.out_phase,.out_correction,.out_power,.out_line_index,.out_busy(lock_busy));
assign drain_idle=d_measure&&!valid&&!out_valid&&!in_strobe&&!lock_busy;
endmodule
