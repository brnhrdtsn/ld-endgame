// NTSC sync acquisition at 40 MSPS. Input is calibrated signed Q12 IRE.
// Pulse timestamps are RF interval indices, not output clock timestamps.
// See docs/ntsc-sync.md for acquisition limits and delayed field confirmation.
module ntsc_sync #(
    parameter integer SHORT_GAP_SAMPLES = 0,
    // Opt-in interior H glitch hold. Enable the same value in edge refinement.
    parameter integer H_END_HOLD = 0, parameter bit H_PREDICT=0,
    parameter integer V_END_HOLD = 0, parameter integer H_LOCKED_MAX = 240,
    parameter bit PAL_MODE = 1'b0
) (
    input logic clk,
    input logic reset,
    input logic in_strobe,
    input logic in_good,
    input logic signed [23:0] in_sample,
    input logic [63:0] in_index,
    output logic pulse_valid,
    output logic [1:0] pulse_kind,
    output logic [63:0] pulse_start,
    output logic [63:0] pulse_end,
    output logic line_locked,
    output logic [1:0] missed_lines,
    output logic field_valid,
    output logic [63:0] field_start,
    output logic field_parity,
    output wire hold_crossing,
    output logic pulse_estimated,
    output logic parity_known
);
    logic armed, low, have_index, have_h;
    logic end_pending, hold_used, vertical_pending;
    logic [63:0] pending_end = 64'd0;
    logic [11:0] pulse_count, pending_width = 12'd0;
    logic [8:0] pending_count;
    wire [11:0] pulse_age = (&pulse_count)?12'hfff:pulse_count+12'd1;
    wire [8:0] pending_age = (&pending_count)?9'h1ff:pending_count+9'd1;
    // Pulse decisions only distinguish widths up to 1200 (or the opt-in H
    // bound). Saturated counters preserve those decisions under contiguous
    // RF indices; discontinuities take the original reset path.
    wire [63:0] pending_elapsed = H_END_HOLD<=255 && V_END_HOLD<=255 ?
        {55'd0,pending_age} : in_index-pending_end;
    logic [63:0] previous_index = 64'd0, low_start = 64'd0, last_h = 64'd0, first_eq = 64'd0;
    // The sequence expires 4001 samples after its previous leading edge.
    // Accepted EQ/broad pulses finish within 1200 samples plus the short hold.
    // An invalid-data bridge starts within 1331+960 samples and ends within
    // another 256. While position is live, both differences therefore fit
    // inside one 8192-sample interval, even across a low-bit rollover.
    localparam integer TRAIN_BITS = H_END_HOLD<=255 && V_END_HOLD<=255 &&
        H_LOCKED_MAX<=2047 ? 13 : 64;
    localparam bit COMPACT_TIMING = H_END_HOLD<=255 && V_END_HOLD<=255 && H_LOCKED_MAX<=2047;
    logic [TRAIN_BITS-1:0] last_pulse;
    wire [TRAIN_BITS-1:0] train_age = in_index[TRAIN_BITS-1:0] - last_pulse;
    logic [4:0] position;
    logic [1:0] line_run;
    logic candidate_parity, candidate_known, candidate_window;
    localparam logic [11:0] H_NOM        = PAL_MODE ? 12'd2560   : 12'd2542;
    localparam logic [13:0] H_MIN        = PAL_MODE ? 14'd2440   : 14'd2422;
    localparam logic [13:0] H_MAX        = PAL_MODE ? 14'd2680   : 14'd2662;
    localparam logic [13:0] HALF_MIN     = PAL_MODE ? 14'd1220   : 14'd1211;
    localparam logic [13:0] HALF_MAX     = PAL_MODE ? 14'd1340   : 14'd1331;
    localparam logic [13:0] TH_MIN       = PAL_MODE ? 14'd3660   : 14'd3633;
    localparam logic [13:0] TH_MAX       = PAL_MODE ? 14'd4020   : 14'd3993;
    localparam integer      BROAD_MAX    = PAL_MODE ? 1240       : 1200;
    localparam logic [4:0]  V_PRE        = PAL_MODE ? 5'd5       : 5'd6;
    localparam logic [4:0]  V_BROAD_END  = PAL_MODE ? 5'd10      : 5'd12;
    localparam logic [4:0]  V_LAST_POS   = PAL_MODE ? 5'd14      : 5'd17;
    localparam logic [19:0] FD_ACT_MIN   = PAL_MODE ? 20'd56320  : 20'd50840;
    localparam logic [19:0] FD_ACT_MAX   = PAL_MODE ? 20'd780800 : 20'd635500;
    localparam logic [19:0] FD_FLD_MIN   = PAL_MODE ? 20'd740000 : 20'd600000;
    localparam logic [19:0] FD_FLD_MAX   = PAL_MODE ? 20'd860000 : 20'd735000;

    wire [64:0] fd_ext = {1'b0, low_start} - {1'b0, field_start};
    wire [63:0] field_distance = fd_ext[63:0];
    wire fd_small = !(|field_distance[63:20]);
    wire fd_active = fd_small && field_distance[19:0] >= FD_ACT_MIN && field_distance[19:0] <= FD_ACT_MAX;
    wire fd_field = !fd_ext[64] && fd_small && field_distance[19:0] >= FD_FLD_MIN && field_distance[19:0] <= FD_FLD_MAX;
    logic [11:0] trusted_period;logic have_period,previous_estimated;
    logic rescue;wire[63:0] predicted_start=last_h+{52'd0,trusted_period};
    logic [63:0] width, h_delta;
    logic [13:0] h_age;
    wire [13:0] h_age_now = (h_age >= 14'd11001) ? 14'd11001 : (h_age + 14'd1);
    wire h_over_11000 = COMPACT_TIMING ? (h_age_now > 14'd11000) : (in_index - last_h > 64'd11000);
    wire [63:0] end_index_now = end_pending ? (COMPACT_TIMING ? (in_index - {55'd0, pending_age}) : pending_end) : in_index;
    wire [TRAIN_BITS-1:0] spacing = low_start[TRAIN_BITS-1:0] - last_pulse;
    wire half_line_spacing = spacing >= TRAIN_BITS'(HALF_MIN) && spacing <= TRAIN_BITS'(HALF_MAX);
    wire full_line_spacing = spacing >= TRAIN_BITS'(H_MIN) && spacing <= TRAIN_BITS'(H_MAX);
    wire three_half_spacing = spacing >= TRAIN_BITS'(TH_MIN) && spacing <= TRAIN_BITS'(TH_MAX);
    // Exact unsigned interval rewrite. h_delta already exists for H qualification.
    // A relative start in 12..120 implies h_delta=trusted_period+distance<8192.
    wire [12:0] relative_start = h_delta[12:0]-{1'b0,trusted_period};
    wire [8:0] relative_end = {1'b0,relative_start[7:0]}+{1'b0,width[7:0]};
    // Preserve the original *ordered* endpoint comparisons even at 64-bit wrap.
    wire endpoints_wrap = (&predicted_start[63:8]) &&
        ((predicted_start[7:0]>=8'd136 && predicted_start[7:0]<=8'd243) ||
         (predicted_start[7:0]>=8'd16 && predicted_start[7:0]<=8'd115));
    wire relative_window = !(|h_delta[63:13]) && relative_start>=13'd12 && relative_start<=13'd120 &&
        relative_end>=9'd140 && relative_end<=9'd240 && !endpoints_wrap;
    logic [1:0] kind, expected;
    logic [2:0] multiple;
    logic half_phase, full_phase, three_half_phase;
    wire hold_candidate = H_END_HOLD > 0 && !hold_used && line_locked && position==0 &&
        multiple==1 && parity_known && fd_active &&
        width>=24 && width<=120;
    // One bounded interior interruption, only after an anchored pre-EQ train.
    // Require the expected field interval and alternating known parity; never
    // create a new field from a predicted timestamp or invalid input samples.
    wire expected_vertical_base = candidate_known && parity_known &&
        candidate_parity!=field_parity && candidate_window;
    wire expected_vertical = expected_vertical_base && half_line_spacing;
    wire vertical_hold_candidate = V_END_HOLD > 0 && !hold_used &&
        position>=V_PRE && position<V_BROAD_END && expected_vertical && width>=140 && width<960;
    wire [63:0] end_hold_limit=vertical_pending?64'(V_END_HOLD):64'(H_END_HOLD);
    assign hold_crossing=H_END_HOLD>0 && ((end_pending&&!vertical_pending) || (low && hold_candidate && in_sample>=-24'sd61440));
    wire finish_low = low && (end_pending ?
        (in_sample > -24'sd102400 && pending_elapsed>=end_hold_limit) :
        (in_sample >= -24'sd61440 && !(hold_candidate||vertical_hold_candidate)));

    localparam integer GAP_BITS = SHORT_GAP_SAMPLES > 0 ? $clog2(SHORT_GAP_SAMPLES+1) : 1;
    localparam integer V_BRIDGE_MAX = SHORT_GAP_SAMPLES >= 768 ? 768 : 256;
    logic [GAP_BITS-1:0] bad_run;
    logic contiguous, hold_gap;
    assign contiguous = have_index && !(&previous_index) &&
        in_index == previous_index + 64'd1;
    // H timing (and already-locked expected vertical trains) may coast over a short
    // run of invalid samples (e.g., laser-rot RF specks widened by filter support).
    // During cold acquisition (parity_known==0), vertical candidates still drop immediately.
    assign hold_gap = SHORT_GAP_SAMPLES > 0 && contiguous && line_locked &&
        bad_run < SHORT_GAP_SAMPLES &&
        ((position == 0 && !h_over_11000) || (position != 0 && expected_vertical_base));

    // One contiguous hole inside an interior broad pulse. Its leading edge,
    // end, and neighboring pulses must all be measured. Only attempt recovery
    // after acquisition and on the expected alternating field.
    logic vertical_gap_used, v_skip_used;
    // The sync FIR can cross the release threshold just before its validity
    // flag falls. Count that leading shoulder as part of the same interruption.
    wire leading_shoulder = end_pending && vertical_pending && pending_count < 16;
    wire start_vertical_gap = bad_run == 0 && !vertical_gap_used && low &&
        ((!end_pending && !hold_used) || leading_shoulder) && position >= (V_PRE + 5'd1) && position <= (V_BROAD_END - 5'd2) &&
        expected_vertical &&
        pulse_age >= 140 && pulse_age < 960;
    wire in_vertical_gap = vertical_gap_used && low && bad_run != 0;
    wire bridge_gap = SHORT_GAP_SAMPLES >= 256 && contiguous &&
        (start_vertical_gap || (in_vertical_gap && bad_run < V_BRIDGE_MAX));

    assign width = H_LOCKED_MAX<=2047 ? {52'd0,(end_pending?pending_width:pulse_age)} :
        (end_pending ? pending_end : in_index) - low_start;
    assign h_delta = low_start - last_h;

    wire h_delta_small = !(|h_delta[63:14]);
    wire [13:0] hd = h_delta[13:0];

    always_comb begin
        kind = 0;
        if (width >= 60 && width <= 120) kind = 2;
        else if (width >= 140 && width <= 240) kind = 1;
        else if (width >= 960 && width <= 64'(BROAD_MAX)) kind = 3;
        expected = (position < V_PRE || position >= V_BROAD_END) ? 2 : 3;
        multiple = 0;
        if (h_delta_small) begin
            if (hd >= H_MIN && hd <= H_MAX) multiple = 1;
            else if (hd >= (H_MIN << 1) && hd <= (H_MAX << 1)) multiple = 2;
            else if (hd >= (H_MIN * 14'd3) && hd <= (H_MAX * 14'd3)) multiple = 3;
            else if (hd >= (H_MIN << 2) && hd <= (H_MAX << 2)) multiple = 4;
        end
        half_phase = h_delta_small && hd >= HALF_MIN && hd <= HALF_MAX;
        full_phase = h_delta_small && hd >= H_MIN && hd <= H_MAX;
        three_half_phase = SHORT_GAP_SAMPLES > 0 && h_delta_small && hd >= TH_MIN && hd <= TH_MAX &&
            parity_known && field_parity && fd_field;
        rescue=H_PREDICT && parity_known && have_period && have_h && line_locked && position==0 && !previous_estimated &&
            fd_active &&
            width>=60 && width<140 && relative_window;
        // Slightly wide measured H pulses: require established active-picture
        // timing and proximity to the last trusted period. Keep measured start.
        if(H_LOCKED_MAX>240 && width>240 && width<=64'(H_LOCKED_MAX) &&
           have_h && have_period && line_locked && parity_known && position==0 &&
           !previous_estimated && !fd_ext[64] &&
           fd_active &&
           multiple==1 && (relative_start<=13'd12 || relative_start>=13'd8180))kind=1;
        if(rescue)begin kind=1;multiple=1;end
        // Widened EQ pulse (121..170 samples) due to adjacent laser-rot speck, only on expected alternating field.
        if (SHORT_GAP_SAMPLES > 0 && (kind == 0 || kind == 1) && width >= 121 && width <= 170) begin
            if (position == 0 && line_locked && parity_known && have_h && fd_field &&
                (half_phase || full_phase) && (half_phase != field_parity))
                kind = 2;
            else if (position != 0 && expected == 2 && expected_vertical)
                kind = 2;
        end
    end

    wire [1:0] expected_skip = ((position + 5'd1) < V_PRE || (position + 5'd1) >= V_BROAD_END) ? 2'd2 : 2'd3;
    wire v_early_noise = (SHORT_GAP_SAMPLES > 0) && (position != 0) && expected_vertical_base &&
        (spacing < TRAIN_BITS'(HALF_MIN)) && (kind != 3);
    wire v_missed_first_eq = (SHORT_GAP_SAMPLES > 0) && (position == (V_PRE - 5'd1)) && (kind == 2'd3) &&
        half_line_spacing && line_locked && parity_known && candidate_known && candidate_window &&
        (candidate_parity == field_parity) && !v_skip_used;
    wire v_bridged_skip = (SHORT_GAP_SAMPLES > 0) && (position != 0) && expected_vertical_base &&
        !v_skip_used && full_line_spacing && (position <= (V_LAST_POS - 5'd1)) && (kind == expected_skip);
    wire v_bridged_last_eq = (SHORT_GAP_SAMPLES > 0) && (position == V_LAST_POS) && expected_vertical_base &&
        !v_skip_used && (kind == 2'd1) &&
        ((candidate_parity ^ PAL_MODE) ? three_half_spacing : full_line_spacing);
    // Reject mid-line spurious H-width RF dropouts (< 1 line after last_h) while firmly
    // line-locked inside active picture (lines 20..250, where no half-line pulses exist).
    // Preserves last_h/line_locked so the real HSYNC at multiple==1 locks with 0 dropped lines,
    // while a genuine phase jump still unlocks on the very next line (hd >= H_MIN).
    wire h_midline_noise = (SHORT_GAP_SAMPLES > 0) && (kind == 2'd1) &&
        line_locked && parity_known && (position == 5'd0) && fd_active &&
        h_delta_small && (hd < H_MIN);

    always_ff @(posedge clk) begin
        pulse_valid <= 0;
        pulse_estimated <= 0;
        field_valid <= 0;
        missed_lines <= 0;
        if (reset || (in_strobe && ((!in_good && !hold_gap && !bridge_gap) ||
            (in_good && in_vertical_gap && in_sample > -24'sd102400) ||
            (have_index && !contiguous)))) begin
            vertical_gap_used <= 0; v_skip_used <= 0;
            bad_run <= 0;
            pulse_count<=0;pending_count<=0;
            end_pending <= 0; hold_used <= 0; vertical_pending <= 0;
            armed <= 0;
            low <= 0;
            have_index <= 0;
            have_h <= 0;
            have_period <= 1'b0;
            trusted_period <= H_NOM;
            previous_estimated <= 1'b0;
            h_age <= 0;
            last_pulse <= 0;
            position <= 0;
            line_run <= 0;
            line_locked <= 0;
            candidate_parity <= 0;
            candidate_known <= 0; candidate_window <= 0;
            pulse_kind <= 0;
            pulse_start <= 0;
            pulse_end <= 0;
            field_start <= 0;
            field_parity <= 0;
            parity_known <= 0;
        end else if (in_strobe && !in_good) begin
            end_pending <= 0;
            bad_run <= bad_run + 1'b1;
            previous_index <= in_index;
            if (have_h) h_age <= h_age_now;
            if (bridge_gap) begin
                vertical_gap_used <= 1;
                hold_used <= 1;
                pulse_count <= pulse_age;
            end else if (position != 0 && expected_vertical_base) begin
                // Coast over bounded invalid-support speck inside locked vertical train.
                pulse_count <= 0; pending_count <= 0;
                armed <= 0;
                low <= 0;
            end else begin
                pulse_count <= 0; pending_count <= 0;
                armed <= 0;
                low <= 0;
                position <= 0; v_skip_used <= 0;
                candidate_known <= 0; candidate_window <= 0;
            end
        end else if (in_strobe) begin
            if(low)pulse_count<=pulse_age;
            if(end_pending)pending_count<=pending_age;
            bad_run <= 0;
            have_index <= 1;
            previous_index <= in_index;
            if (have_h) h_age <= h_age_now;
            // Timeouts count samples, never idle fabric clocks.
            if (position != 0 && train_age > 4200) begin position <= 0; v_skip_used <= 0; end
            if (position == 0 && have_h && h_over_11000) begin
                line_locked <= 0;
                line_run <= 0;
            end
            if (low && !end_pending && (hold_candidate||vertical_hold_candidate) && in_sample >= -24'sd61440) begin
                end_pending <= 1; if (!COMPACT_TIMING) pending_end <= in_index; pending_width<=pulse_age;pending_count<=0; hold_used <= 1; vertical_pending <= vertical_hold_candidate;
            end else if (end_pending && in_sample <= -24'sd102400) begin
                end_pending <= 0; // One bounded interruption; retain original H start.
            end else if (finish_low || (!low && in_sample >= -24'sd61440)) begin
                end_pending <= 0;
                armed <= 1;
                low <= 0;
                if (low) begin
                    if (kind != 0 && !h_midline_noise) begin
                        pulse_valid <= 1;
                        pulse_kind <= kind;
                        pulse_start <= rescue?predicted_start:low_start;
                        pulse_estimated <= rescue;
                        pulse_end <= end_index_now;
                        if (kind == 1) begin
                            have_h <= 1;
                            last_h <= rescue?predicted_start:low_start;
                            h_age <= (end_pending ? ({2'b0, pending_width} + {5'b0, pending_age}) : {2'b0, pulse_age})
                                   + (rescue ? {6'b0, relative_start[7:0]} : 14'd0);
                            previous_estimated<=rescue;
                            if(!rescue&&!previous_estimated&&have_h&&line_locked&&multiple==1)begin trusted_period<=12'(h_delta);have_period<=1;end
                            if (have_h && multiple == 1) begin
                                if (line_run < 3) line_run <= line_run + 1'b1;
                                line_locked <= line_run >= 2;
                            end else if (have_h && multiple != 0 && line_locked) begin
                                missed_lines <= multiple[1:0] - 2'd1;
                            end else begin
                                line_run <= 1;
                                line_locked <= 0;
                            end
                        end
                        if (v_early_noise) begin
                            // Ignore mid-line laser-rot speck inside expected vertical train.
                        end else if (position != 0 && kind == expected && half_line_spacing) begin
                            if (position == V_LAST_POS) begin
                                field_valid <= 1;
                                field_start <= first_eq;
                                field_parity <= candidate_parity;
                                parity_known <= candidate_known;
                                position <= 0; v_skip_used <= 0;
                            end else position <= position + 1'b1;
                        end else if (v_missed_first_eq) begin
                            // Recover missed EQ #0 when broad #1 arrives after pre-EQs with matching offset parity.
                            first_eq <= first_eq - (PAL_MODE ? 64'd1280 : 64'd1271);
                            candidate_parity <= !candidate_parity;
                            v_skip_used <= 1'b1;
                            position <= V_PRE + 5'd1;
                        end else if (v_bridged_skip) begin
                            // Bridge one single EQ/broad pulse erased by a bounded sync_good==0 speck.
                            v_skip_used <= 1'b1;
                            if (position == (V_LAST_POS - 5'd1)) begin
                                field_valid <= 1;
                                field_start <= first_eq;
                                field_parity <= candidate_parity;
                                parity_known <= candidate_known;
                                position <= 0; v_skip_used <= 0;
                            end else position <= position + 5'd2;
                        end else if (v_bridged_last_eq) begin
                            // Recover missed final post-EQ (#17) when the first post-VBI H-sync lands at 1-line spacing.
                            field_valid <= 1;
                            field_start <= first_eq;
                            field_parity <= candidate_parity;
                            parity_known <= candidate_known;
                            position <= 0; v_skip_used <= 0;
                        end else if (kind == 2) begin
                            position <= 1;
                            vertical_gap_used <= 0; v_skip_used <= 0;
                            first_eq <= low_start;
                            candidate_window <= fd_field;
                            candidate_parity <= have_h && (half_phase || three_half_phase);
                            candidate_known <= have_h && line_locked && (half_phase || full_phase || three_half_phase);
                        end else begin
                            position <= 0; v_skip_used <= 0;
                        end
                        if (!v_early_noise) last_pulse <= low_start[TRAIN_BITS-1:0];
                    end else if (width >= 60) begin
                        if (!((SHORT_GAP_SAMPLES > 0) && (position != 0) && expected_vertical_base && (spacing < TRAIN_BITS'(HALF_MIN)))) begin
                            position <= 0; v_skip_used <= 0;
                        end
                    end
                end
            end else if (in_sample <= -24'sd102400 && armed) begin
                low_start <= in_index; pulse_count<=0; low <= 1; armed <= 0; hold_used <= 0;
            end
        end
    end
endmodule
