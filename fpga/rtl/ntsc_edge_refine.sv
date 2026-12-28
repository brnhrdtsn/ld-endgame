// Fractional -20 IRE crossing, matched retrospectively to a qualified H pulse.
// Eight restoring-division cycles; nearest Q8 position, ties upward.
module ntsc_edge_refine #(parameter bit SYNC_HOLD=0, parameter bit PAL_MODE=1'b0) (
    input wire hold_crossing, pulse_estimated,
    input logic clk, reset,
    input logic in_strobe, in_good,
    input logic signed [23:0] in_sample,
    input logic [63:0] in_index,
    input logic pulse_valid,
    input logic [1:0] pulse_kind,
    input logic [63:0] pulse_start,
    input logic line_locked,
    input logic [1:0] missed_lines,
    output logic edge_valid, edge_good, edge_locked,
    output logic [1:0] edge_missed,
    output logic [63:0] edge_index,
    output logic [7:0] edge_phase,
    output logic stream_break
, output wire drain_idle
);

    logic have_previous, have_cross, have_older, dividing, result_ready;
    logic signed [23:0] previous_sample;
    logic [63:0] previous_index, cross_index;
    logic [3:0] since_cross, older_gap;
    logic refined_carry;
    logic [7:0] refined_phase, quotient, next_quotient;
    logic [24:0] remainder_value, denominator, next_remainder;
    logic [25:0] doubled;
    logic [8:0] rounded;
    logic [3:0] bits_left;
    logic qualified;
    wire use_estimate=SYNC_HOLD && pulse_estimated;
    logic[71:0] trusted_edge;logic[19:0] trusted_step;logic[1:0] measured_run;
    wire[71:0] estimate=trusted_edge+{52'd0,trusted_step};
    wire[63:0] refined_index=cross_index+{63'd0,refined_carry};
    wire[63:0] cmp_index=use_estimate?estimate[71:8]:cross_index;
    wire[64:0] ps_diff={1'b0,pulse_start}+65'd1-{1'b0,cmp_index};
    wire ps_in_window=((|pulse_start[63:4]) || pulse_start[3:0]>=4'd12) && !(&pulse_start)
        && !ps_diff[64] && !(|ps_diff[63:4]) && ps_diff[3:0]<=4'd13;
    wire estimate_good=SYNC_HOLD && pulse_estimated && measured_run==2 && ps_in_window;
    localparam logic signed [23:0] CROSS_NEG = PAL_MODE ? -24'sd87040 : -24'sd81920;
    localparam logic [24:0]        CROSS_POS = PAL_MODE ? 25'd87040   : 25'd81920;
    localparam logic [19:0]        ED_MIN    = PAL_MODE ? 20'd624640  : 20'd620032;
    localparam logic [19:0]        ED_MAX    = PAL_MODE ? 20'd686080  : 20'd681472;
    wire[71:0] measured_edge={refined_index,refined_phase};
    wire[71:0] edge_delta=measured_edge-trusted_edge;
    wire edge_delta_ok=!(|edge_delta[71:20]) && edge_delta[19:0]>=ED_MIN && edge_delta[19:0]<=ED_MAX;
    // Mirror the sync detector's hysteresis. Once a pulse reaches -25 IRE,
    // preserve its leading crossing until it ends at -15 IRE. Interior ringing
    // must not replace that crossing; ambiguity before pulse entry still fails
    // the existing older-cross/window qualification.
    logic pulse_armed, pulse_low;
    assign stream_break = in_strobe && (!in_good || (have_previous &&
        ((&previous_index) || in_index != previous_index+64'd1)));
    always_comb begin
        doubled = {remainder_value,1'b0};
        next_quotient = {quotient[6:0],doubled >= {1'b0,denominator}};
        next_remainder = doubled >= {1'b0,denominator} ? 25'(doubled-denominator) : doubled[24:0];
        rounded = {1'b0,next_quotient} + 9'({next_remainder,1'b0} >= {1'b0,denominator});
        qualified = result_ready && have_cross && ps_in_window
            && (!have_older || ({1'b0,ps_diff[3:0]} + {1'b0,older_gap} > 5'd13));
    end
    always_ff @(posedge clk) begin
        edge_valid <= 0;
        if (reset || stream_break) begin
            trusted_edge<=0;trusted_step<=0;measured_run<=0;
            have_previous <= 0; have_cross <= 0; have_older <= 0;
            dividing <= 0; result_ready <= 0;
            pulse_armed <= 0; pulse_low <= 0;
            previous_sample <= 0; previous_index <= 0;
            cross_index <= 0; since_cross <= 0; older_gap <= 0; refined_carry <= 0;
            refined_phase <= 0; quotient <= 0; remainder_value <= 0;
            denominator <= 1; bits_left <= 0;
            edge_good <= 0; edge_locked <= 0; edge_missed <= 0;
            edge_index <= 0; edge_phase <= 0;
        end else begin
            if (dividing) begin
                quotient <= next_quotient;
                remainder_value <= next_remainder;
                bits_left <= bits_left-4'd1;
                if (bits_left == 1) begin
                    dividing <= 0; result_ready <= 1;
                    refined_carry <= rounded[8];
                    refined_phase <= rounded[7:0];
                end
            end
            if (in_strobe) begin
                have_previous <= 1;
                previous_sample <= in_sample;
                previous_index <= in_index;
                if(SYNC_HOLD && hold_crossing) begin
                    // Preserve original leading crossing during the sync classifier's bounded hold.
                end else if (in_sample >= -24'sd61440) begin
                    pulse_armed <= 1; pulse_low <= 0;
                end else if (in_sample <= -24'sd102400 && pulse_armed) begin
                    pulse_armed <= 0; pulse_low <= 1;
                end
                if (!pulse_low && have_previous && previous_sample >= CROSS_NEG && in_sample < CROSS_NEG) begin
                    older_gap <= since_cross; since_cross <= 4'd1; have_older <= have_cross;
                    cross_index <= previous_index; have_cross <= 1;
                    remainder_value <= {previous_sample[23],previous_sample} + CROSS_POS;
                    denominator <= {previous_sample[23],previous_sample} - {in_sample[23],in_sample};
                    quotient <= 0; bits_left <= 8; dividing <= 1; result_ready <= 0;
                end else if (have_cross && since_cross != 4'd15) begin
                    since_cross <= since_cross + 4'd1;
                end
            end
            if (pulse_valid && pulse_kind == 1) begin
                edge_valid <= 1; edge_good <= use_estimate?estimate_good:qualified;
                if(use_estimate)begin measured_run<=0;end
                else if(qualified&&line_locked)begin
                    trusted_edge<=measured_edge;
                    if(measured_run!=0&&edge_delta_ok)begin trusted_step<=edge_delta[19:0];measured_run<=2;end
                    else measured_run<=1;
                end else measured_run<=0;
                edge_locked <= line_locked; edge_missed <= missed_lines;
                edge_index <= use_estimate ? estimate[71:8] : qualified ? refined_index : pulse_start;
                edge_phase <= use_estimate ? estimate[7:0] : qualified ? refined_phase : 8'd0;
            end
        end
    end
assign drain_idle=!dividing&&!edge_valid&&!in_strobe&&!pulse_valid;
endmodule
