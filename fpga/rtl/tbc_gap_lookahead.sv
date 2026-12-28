// The scout and the TBC see the same sync events, LOOKAHEAD_CLOCKS apart.
// Only the coordinate generator consumes the interpolated edge.
module tbc_gap_lookahead #(parameter integer LOOKAHEAD_CLOCKS = 6144, parameter bit PAL_MODE = 1'b0) (
    input wire clk, reset,
    input wire scout_edge, scout_weak, scout_measured, scout_locked, scout_active, scout_break,
    input wire [1:0] scout_missed,
    input wire [8:0] pulse_width, input wire head_pop, input wire [71:0] scout_position,
    input wire tbc_break, edge_valid, edge_good, edge_locked,
    input wire [1:0] edge_missed,
    input wire [71:0] edge_position,
    output wire repaired_valid, repaired_good, repaired_locked,
    output wire [1:0] repaired_missed,
    output wire [71:0] repaired_position,
    output wire insert_edge, accept_trailing, covered, ignore_duplicate, restore_lock
);
    localparam integer COUNT_BITS = $clog2(2 * LOOKAHEAD_CLOCKS + 1);
    localparam logic [COUNT_BITS:0] DELAY = (COUNT_BITS+1)'(LOOKAHEAD_CLOCKS);
    logic trusted, have_prior;
    logic [71:0] last_position, midpoint, trailing_position;
    logic [COUNT_BITS-1:0] age, countdown;
    logic pending_insert, pending_trailing;
    logic weak_seen, valid_span;
    logic [COUNT_BITS-1:0] chain_age;
    logic [1:0] relock_budget;

    wire [71:0] delta = scout_position - last_position;
    // H qualification window in Q8 RF samples (2542 +/- 120 NTSC, 2560 +/- 120 PAL).
    localparam logic [71:0] SINGLE_MIN = PAL_MODE ? 72'(2440*256) : 72'(2422*256);
    localparam logic [71:0] SINGLE_MAX = PAL_MODE ? 72'(2680*256) : 72'(2662*256);
    localparam logic [71:0] DOUBLE_MIN = PAL_MODE ? 72'(4880*256) : 72'(4844*256);
    localparam logic [71:0] DOUBLE_MAX = PAL_MODE ? 72'(5360*256) : 72'(5324*256);
    wire single_period = delta >= SINGLE_MIN && delta <= SINGLE_MAX;
    wire double_period = delta >= DOUBLE_MIN && delta <= DOUBLE_MAX;
    // A second H immediately after a measured H can reset the raw lock
    // detector. Discard that one duplicate on the video path. Bridge only
    // its two re-acquisition intervals, each with a measured on-time edge.
    assign ignore_duplicate = scout_edge && !scout_break && trusted && scout_active &&
        scout_measured && !scout_locked && relock_budget==0 &&
        delta!=0 && delta<512*256;
    assign restore_lock = scout_edge && !scout_break && scout_active && scout_measured &&
        !scout_locked && relock_budget!=0 && scout_missed==0 && single_period;
    wire good = scout_measured && (scout_locked || restore_lock) && scout_active;
    wire [COUNT_BITS:0] elapsed = {1'b0, age} + 1'b1;
    wire [COUNT_BITS:0] half_ceil = (elapsed + 1'b1) >> 1;
    // A confirmed gap must arrive before the midpoint is due on the TBC timeline.
    // It must also arrive after the delayed leading edge, so no queue is needed.
    wire can_schedule = trusted && good && (scout_missed == 1 || (weak_seen && scout_missed == 0)) && double_period &&
        scout_position > last_position && elapsed > DELAY &&
        half_ceil < DELAY && !pending_insert && !pending_trailing;

    // At the delayed event, the last measured H must be newer than that
    // event and the continuous chain of measured intervals must predate it.
    assign covered=valid_span && chain_age==COUNT_BITS'(LOOKAHEAD_CLOCKS) &&
                   age<COUNT_BITS'(LOOKAHEAD_CLOCKS);
    assign insert_edge = pending_insert && countdown == 0 && !tbc_break && !edge_valid && !reset;
    assign accept_trailing = pending_trailing && !pending_insert && edge_valid &&
        edge_good && edge_locked && edge_position == trailing_position &&
        !tbc_break && !reset;
    assign repaired_valid = edge_valid || insert_edge;
    assign repaired_good = edge_good || insert_edge;
    assign repaired_locked = edge_locked || insert_edge;
    assign repaired_missed = (insert_edge || accept_trailing) ? 2'd0 : edge_missed;
    wire correct_head;
    wire [71:0] corrected_position;
    tbc_late_sync late(.clk,.reset,.scout_edge,
        .scout_break(scout_break || scout_weak || ignore_duplicate),
        .qualified_h(scout_measured && scout_locked && scout_active && scout_missed==0),
        .pulse_width,.single_period,.interval_q8(delta[19:0]),.previous_h(last_position),
        .head_position(edge_position),.head_pop,.tbc_break,.correct_head,.corrected_position);
    assign repaired_position = insert_edge ? midpoint :
        (correct_head && edge_valid && edge_good && edge_locked && edge_missed==0 ?
         corrected_position : edge_position);

    always_ff @(posedge clk) begin
        if (reset) begin
            age <= 0;
            chain_age <= 0;
            weak_seen <= 0;
            relock_budget <= 0;
            valid_span <= 0;
            have_prior <= 0;
            trusted <= 0;
            pending_insert <= 0;
            pending_trailing <= 0;
            countdown <= 0;
            last_position <= 0;
            midpoint <= 0;
            trailing_position <= 0;
        end else begin
            if (!(&age)) age <= age + 1'b1;
            if (have_prior && chain_age<COUNT_BITS'(LOOKAHEAD_CLOCKS)) chain_age<=chain_age+1'b1;
            if (scout_weak) weak_seen<=1;
            if (pending_insert) begin
                if (countdown != 0) countdown <= countdown - 1'b1;
                else pending_insert <= 0;
            end
            if (tbc_break || edge_valid) begin
                pending_insert <= 0;
                pending_trailing <= 0;
            end
            if (scout_break) begin
                have_prior <= 0;
                trusted <= 0;
                weak_seen <= 0;
                valid_span <= 0;
                chain_age <= 0;
                relock_budget <= 0;
            end else if (ignore_duplicate) begin
                relock_budget<=2;
            end else if (scout_edge) begin
                if(restore_lock) relock_budget<=relock_budget-1'b1;
                else relock_budget<=0;
                weak_seen<=0;
                valid_span<=can_schedule || (have_prior && good && scout_missed==0 && single_period);
                if (!(can_schedule || (have_prior && good && scout_missed==0 && single_period))) chain_age<=0;
                age <= 0;
                last_position <= scout_position;
                // Rearm only on consecutive, measured, ordinary H events.
                have_prior <= good;
                trusted <= have_prior && good && scout_missed == 0 && single_period;
                if (can_schedule && !tbc_break && !edge_valid) begin
                    midpoint <= last_position + (delta >> 1);
                    trailing_position <= scout_position;
                    countdown <= COUNT_BITS'(DELAY - half_ceil - 1'b1);
                    pending_insert <= 1;
                    pending_trailing <= 1;
                end
            end
        end
    end
endmodule
