// A damaged H leading edge can be late even when the ordinary classifier locks.
// Use the following measured H while the middle event is still at the calendar
// FIFO head. Only the video timestamp changes; no events are generated here.
module tbc_late_sync (
    input wire clk, reset, scout_edge, scout_break, qualified_h,
    input wire [8:0] pulse_width,
    input wire single_period,
    input wire [19:0] interval_q8,
    input wire [71:0] previous_h, head_position,
    input wire head_pop, tbc_break,
    output wire correct_head, output logic [71:0] corrected_position
);
    logic normal_before, short_middle, wide_middle;
    logic [8:0] middle_width;
    logic [17:0] first_interval;
    // Both periods are inside 2422..2662 samples. Subtracting the same
    // 2048-sample bias lets their low 18 bits represent 374..614 in Q8.
    wire signed [18:0] difference = $signed({1'b0,first_interval}) -
                                     $signed({1'b0,interval_q8[17:0]});
    wire normal_width = pulse_width >= 176 && pulse_width <= 200;
    wire short_width = pulse_width >= 140 && pulse_width <= 172;
    wire plausible_lateness = difference >= 2*12*256 && difference <= 2*55*256;
    wire [9:0] reconstructed_width = {1'b0,middle_width} + {4'd0,difference[14:9]};
    wire late_match = short_middle && plausible_lateness &&
        reconstructed_width >= 177 && reconstructed_width <= 198;
    // An early leading edge also makes the pulse wider. Require that both
    // neighboring pulses were narrower and that correcting the leading edge
    // puts the middle pulse back in the normal sync-width range.
    wire [9:0] early_width = {1'b0,middle_width} -
        {4'd0,(~difference[14:9])} - 10'd1;
    wire early_match = wide_middle && difference <= -2*8*256 &&
        difference >= -2*30*256 && middle_width >= pulse_width + 9'd4 &&
        early_width >= 176 && early_width <= 198;
    wire confirmed = scout_edge && qualified_h && single_period && normal_width &&
        (late_match || early_match) && previous_h == head_position;
    logic prepare, pending;
    logic signed [14:0] offset_q8;
    assign correct_head = pending && !tbc_break && !reset;
    always_ff @(posedge clk) begin
        if (reset || scout_break) begin
            normal_before <= 0;
            short_middle <= 0;
            wide_middle <= 0;
        end else if (scout_edge) begin
            normal_before <= qualified_h && normal_width;
            short_middle <= normal_before && qualified_h && short_width && single_period;
            wide_middle <= normal_before && qualified_h && single_period &&
                pulse_width >= middle_width + 9'd4 && pulse_width <= 230;
            first_interval <= interval_q8[17:0];
            middle_width <= pulse_width;
        end
        // A pop or discontinuity invalidates the association with this FIFO
        // head. If the RF stalls past its delivery deadline, pass it through.
        if (reset || head_pop || tbc_break || scout_break) begin
            prepare <= 0;
            pending <= 0;
        end else begin
            prepare <= confirmed;
            if (confirmed) offset_q8 <= difference[15:1];
            if (prepare) begin
                corrected_position <= head_position - {{57{offset_q8[14]}},offset_q8};
                pending <= 1;
            end
        end
    end
endmodule
