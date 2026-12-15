// The scout observes the original classifier LOOKAHEAD clocks before the TBC.
// Confirm an isolated active-picture EQ with measured H edges on both sides.
module isolated_eq(
    input wire clk, reset, scout_edge, scout_good, scout_locked, scout_active,
    input wire [1:0] scout_missed,
    input wire [63:0] scout_index,
    input wire scout_break, scout_eq,
    input wire [63:0] scout_pulse_start,
    input wire delayed_eq, delayed_fault,
    input wire [63:0] delayed_start,
    output wire gap_break, suppress_eq
);
    isolated_eq_tags #(.TAG_BITS(64),.CHECK_DEADLINE(0)) guard(
        .scout_tag(scout_pulse_start),.delayed_tag(delayed_start),.*);
endmodule

// The offline interface above matches timestamps. The board already has a
// fixed-delay calendar, so it can name an occurrence by its calendar slot.
module isolated_eq_tags #(parameter TAG_BITS=64, CHECK_DEADLINE=1) (
    input wire clk, reset, scout_edge, scout_good, scout_locked, scout_active,
    input wire [1:0] scout_missed,
    input wire [63:0] scout_index,
    input wire scout_break, scout_eq,
    input wire [63:0] scout_pulse_start,
    input wire delayed_eq, delayed_fault,
    input wire [TAG_BITS-1:0] scout_tag, delayed_tag,
    output wire gap_break, suppress_eq
);
    logic previous_h, pending;
    logic [63:0] previous_index, pending_start;
    logic [TAG_BITS-1:0] newest_tag, older_tag, pending_tag;
    logic pending_expired;
    wire due = CHECK_DEADLINE && delayed_eq && delayed_tag == pending_tag;
    logic newest_valid, older_valid;
    wire reliable_h = scout_good && scout_locked && scout_active;
    wire [63:0] span = scout_index - previous_index;
    wire correct_period = (scout_missed == 0 && span >= 2422 && span <= 2662) ||
                          (scout_missed == 1 && span >= 4844 && span <= 5324);
    wire begin_check = scout_eq && scout_break && previous_h && !pending &&
                       scout_pulse_start > previous_index && !scout_edge;
    wire confirmed = pending && scout_edge && reliable_h && !scout_break &&
                     correct_period && scout_index > pending_start;
    // A second EQ, a broad pulse, an invalid sample or unreliable following H
    // breaks the gap interpolator's trust. Raw field detection is independent.
    assign gap_break = (scout_break && !begin_check) ||
                       (pending && scout_edge && !confirmed);
    assign suppress_eq = delayed_eq && !delayed_fault && !reset &&
        ((newest_valid && delayed_tag == newest_tag) ||
         (older_valid && delayed_tag == older_tag));

    always_ff @(posedge clk) begin
        if (reset) begin
            previous_h <= 0;
            pending <= 0;
            previous_index <= 0;
            pending_start <= 0;
            pending_tag <= 0;
            pending_expired <= 0;
            newest_valid <= 0;
            older_valid <= 0;
            newest_tag <= 0;
            older_tag <= 0;
        end else begin
            // Consume tags once. A break on the delayed timeline invalidates
            // older confirmations; precise tags also distinguish adjacent lines.
            if (delayed_fault || (delayed_eq && delayed_tag == newest_tag)) newest_valid <= 0;
            if (delayed_fault || (delayed_eq && delayed_tag == older_tag)) older_valid <= 0;
            if (due) pending_expired <= 1;
            if (scout_break) begin
                pending <= begin_check;
                previous_h <= 0;
                if (begin_check) begin
                    pending_start <= scout_pulse_start;
                    pending_tag <= scout_tag;
                    pending_expired <= 0;
                end
            end else if (scout_edge) begin
                pending <= 0;
                previous_h <= reliable_h && scout_missed == 0;
                previous_index <= scout_index;
                if (confirmed && !(CHECK_DEADLINE && (pending_expired || due))) begin
                    older_valid <= newest_valid && !delayed_fault &&
                                   !(delayed_eq && delayed_tag == newest_tag);
                    older_tag <= newest_tag;
                    newest_valid <= 1;
                    newest_tag <= pending_tag;
                end
            end
        end
    end
endmodule
