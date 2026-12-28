// Isolated grid-hook candidate: bounded coherent timing through burst reacquisition.
// Early-burst controller with shared setup divider and bounded-offset pixel coordinates.
module ntsc_early_coordinates #(
    parameter integer WATCHDOG_CLOCKS=8192,
    parameter bit PREDICT_PILOT=1'b1,
    parameter bit PAL_MODE=1'b0
) (
    input logic clk, reset, stream_break, vertical_event,
    input logic edge_valid, edge_good, edge_locked,
    input logic [1:0] edge_missed,
    input logic [63:0] edge_index, latest_index,
    input logic [7:0] edge_phase,
    input logic burst_valid,
    input logic [63:0] burst_line_index,
    input logic signed [15:0] burst_correction,
    input logic [1:0] burst_state,
    input logic burst_reference_reset,
    output logic req_valid, input logic req_ready,
    output logic req_pilot, req_slope, req_discontinuous,
    output logic req_sync_tip,
    output logic req_pilot_predicted,
    output logic req_pilot_origin_qual, req_pilot_origin_sign,
    output logic [16:0] req_gain,
    output logic req_reference_reset,
    output logic [1:0] req_burst_state,
    output logic [63:0] req_start, req_line_index,
    output logic [7:0] req_phase, req_line_phase,
    output logic [9:0] req_pixel,
    output logic line_dropped, request_expired, cancel,
    output logic [31:0] dropped_intervals
, output wire drain_idle
);
    localparam integer WD_BITS  = $clog2(WATCHDOG_CLOCKS + 1);
    localparam integer NUM_BITS = PAL_MODE ? 40 : 36;
    localparam integer DEN_BITS = PAL_MODE ? 25 : 24;
    localparam integer REM_BITS = PAL_MODE ? 22 : 12;
    localparam integer OFF_BITS = PAL_MODE ? 41 : 34;

    localparam logic [9:0]  PILOT_START_PX = PAL_MODE ? 10'd8       : 10'd84;
    localparam logic [9:0]  PILOT_MID0_PX  = PAL_MODE ? 10'd17      : 10'd93;
    localparam logic [9:0]  PILOT_MID1_PX  = PAL_MODE ? 10'd18      : 10'd94;
    localparam logic [9:0]  PILOT_LAST_PX  = PAL_MODE ? 10'd27      : 10'd103;
    localparam logic [9:0]  MAIN_LAST_PX   = PAL_MODE ? 10'd1019    : 10'd909;
    localparam logic [19:0] DUR_NOM        = PAL_MODE ? 20'd655360  : 20'd650809;
    localparam logic [11:0] DUR_MIN_INT    = PAL_MODE ? 12'd2440    : 12'd2422;
    localparam logic [11:0] DUR_MAX_INT    = PAL_MODE ? 12'd2680    : 12'd2662;
    localparam logic [20:0] SPAN_MIN       = PAL_MODE ? 21'd1249280 : 21'd1240064;
    localparam logic [20:0] SPAN_MAX       = PAL_MODE ? 21'd1372160 : 21'd1362944;

    typedef enum logic [4:0] {IDLE,PP_PRE,PP_CALC,PP_CHECK,PS_START,PS_WAIT,PO_START,PO_WAIT,PILOT,FEEDBACK,
        SH_START,SH_WAIT,ANCHOR,SELECT_MAP,SS_START,SS_WAIT,SO_START,SO_WAIT,SYNC_TIP,MAIN,CACHE,GAIN_GUARD,GAIN_START,GAIN_WAIT,TIMING} state_t;
    state_t state;
    logic cached,continuous,poisoned,negative;
    // Keep full 72-bit Q8 line anchors only for base and old_base; compute
    // per-pixel positions, pilot93, and anchors as bounded offsets from them.
    logic [71:0] base,old_base;
    logic signed [21:0] pos_off, main_pos_off;
    logic [17:0] pilot93_off;
    logic [18:0] raw_anchor_local;
    logic [20:0] anchor_local,old_anchor_local;
    logic [19:0] duration,old_duration,pilot_step,old_step,step_size;
    // Max |duration * geometry_correction / 14909440| <= 2305, fits signed [12:0].
    logic signed [12:0] shift,old_shift;
    logic signed [36:0] product;
    logic [1:0] quality,old_quality;
    logic origin,old_origin,gap,old_gap;
    logic [WD_BITS-1:0] watchdog;
    logic [REM_BITS-1:0] pilot_remainder,old_remainder,remainder_step,error_term,main_error_term,denom;
    logic [REM_BITS:0] error_sum;
    logic [20:0] span;
    logic signed [OFF_BITS-1:0] offset_numerator;
    logic adjacent,slope_ok,div_start,div_done;
    // Geometry confidence is separate from colour confidence. Predict only
    // state-1 (good-burst reacquisition) or state-3 (1-line dropout holdover),
    // for <=3 lines and <=8 RF samples from the existing sync/held-phase anchor.
    // Never learn a period from a predicted endpoint; two adjacent measured
    // endpoints re-arm/update prediction.
    logic timing_good,old_timing_good,have_period;
    logic [1:0] timing_age;
    logic [20:0] timing_period;
    // Closed-loop predicted-anchor pilot state (bounded +/-8 RF samples from raw HSYNC).
    logic pilot_cand, pilot_predicted, old_pilot_pred, use_affine_q;
    logic pilot_origin_qual, pilot_origin_sign;
    logic [21:0] old_anchor_plus_period;
    logic signed [22:0] pred_anchor_signed;
    logic signed [OFF_BITS-1:0] pilot_base_num, pilot84_num;
    assign req_pilot_predicted = pilot_predicted;
    assign req_pilot_origin_qual = pilot_origin_qual;
    assign req_pilot_origin_sign = pilot_origin_sign;

    // Single 65-bit edge-index difference feeds both adjacency check and 20-bit Q8 duration.
    wire [64:0] edge_idx_diff = {1'b0, edge_index} - {1'b0, old_base[71:8]};
    assign adjacent = cached && !edge_idx_diff[64] && (edge_idx_diff[63:12] == 52'd0) &&
        (edge_idx_diff[11:0] >= DUR_MIN_INT) && (edge_idx_diff[11:0] <= DUR_MAX_INT);
    wire [19:0] new_dur = adjacent ? ({edge_idx_diff[11:0], edge_phase} - {12'd0, old_base[7:0]}) : DUR_NOM;

    // When continuous, base - old_base == duration exactly, so:
    // anchor - old_anchor == 2*duration + anchor_local - old_anchor_local.
    wire signed [21:0] span_signed = $signed({1'b0, duration, 1'b0}) +
        $signed({1'b0, anchor_local}) - $signed({1'b0, old_anchor_local});
    wire [20:0] span_local = span_signed[20:0];
    wire span_in_range = !span_signed[21] && span_local >= SPAN_MIN && span_local <= SPAN_MAX;
    wire predict_quality = PREDICT_PILOT ? (quality == 2'd1 || quality == 2'd3) : (quality == 2'd1);
    wire [21:0] period_bias = {1'b0, span_local} - {1'b0, timing_period} + 22'd4096;
    wire can_predict = continuous && !origin && old_timing_good && have_period && predict_quality && timing_age<3 &&
        span_in_range && ((period_bias[21:13] == 9'd0) || (period_bias == 22'd8192));
    wire gain_valid,gain_measured;wire[19:0] gain_period;
    line_speed_guard #(.PAL_MODE(PAL_MODE)) guard(.clk,.reset(cancel),.in_valid(state==SELECT_MAP&&continuous&&!poisoned),
      .in_good(continuous&&!poisoned),.in_period(duration),.out_valid(gain_valid),.out_measured(gain_measured),.out_period(gain_period));
    logic [NUM_BITS-1:0] div_numerator,div_quotient;
    logic [DEN_BITS-1:0] div_denominator,div_remainder;
    assign slope_ok = continuous && old_timing_good && timing_good && !origin && span_in_range;
    wire use_affine = slope_ok || (PREDICT_PILOT && old_pilot_pred);
    wire [20:0] map_span = slope_ok ? span_local : timing_period;
    // Share the single affine-offset multiplier between PP_CALC and SELECT_MAP (0 extra DSPs).
    wire signed [22:0] aff_a = (state == PP_CALC) ? pred_anchor_signed : $signed({2'b0, old_anchor_local});
    wire [20:0]        aff_b = (state == PP_CALC) ? timing_period      : map_span;
    wire signed [OFF_BITS-1:0] aff_diff = PAL_MODE
        ? (($signed({{(OFF_BITS-23){aff_a[22]}}, aff_a}) * $signed(OFF_BITS'(41'sd1418758))) -
           ($signed({{(OFF_BITS-21){1'b0}}, aff_b})      * $signed(OFF_BITS'(41'sd146875))))
        : (($signed({{(OFF_BITS-23){aff_a[22]}}, aff_a}) * $signed(OFF_BITS'(34'sd1820))) -
           ($signed({{(OFF_BITS-21){1'b0}}, aff_b})      * $signed(OFF_BITS'(34'sd187))));
    wire signed [OFF_BITS-1:0] tp_pilot_off = PAL_MODE
        ? ($signed({{(OFF_BITS-21){1'b0}}, timing_period}) * $signed(OFF_BITS'(41'sd135000)))
        : ($signed({6'd0, timing_period, 7'd0}) + $signed({8'd0, timing_period, 5'd0}) + $signed({10'd0, timing_period, 3'd0}));
    assign error_sum={1'b0,error_term}+{1'b0,remainder_step};
    assign div_start=state==PS_START || state==PO_START || state==SH_START || state==SS_START || state==SO_START || state==GAIN_START;
    localparam integer MAG_BITS = PAL_MODE ? 41 : 37;
    wire signed [MAG_BITS-1:0] mag_prod = PAL_MODE ? $signed({{4{product[36]}}, product}) : product;
    wire signed [MAG_BITS-1:0] mag_off  = PAL_MODE ? offset_numerator : $signed({{3{offset_numerator[33]}}, offset_numerator});
    wire signed [MAG_BITS-1:0] mag_in   = (state == SH_START) ? mag_prod : mag_off;
    wire [NUM_BITS-1:0] mag_abs = NUM_BITS'(mag_in[MAG_BITS-1] ? -mag_in : mag_in);
    always_comb begin
        div_numerator = '0;
        div_denominator = PAL_MODE ? DEN_BITS'(709379) : DEN_BITS'(910);
        if (PAL_MODE) begin
            case (state)
                GAIN_START: begin div_numerator = NUM_BITS'({gain_period, 16'd0}) + NUM_BITS'(327680); div_denominator = DEN_BITS'(655360); end
                PS_START: begin
                    if (pilot_predicted) begin div_numerator = NUM_BITS'(timing_period) * NUM_BITS'(1250); div_denominator = DEN_BITS'(2837516); end
                    else                 begin div_numerator = NUM_BITS'(duration)      * NUM_BITS'(625);  div_denominator = DEN_BITS'(709379);  end
                end
                PO_START: begin
                    if (pilot_predicted) begin div_numerator = NUM_BITS'(pilot84_num[NUM_BITS-1:0]); div_denominator = DEN_BITS'(2837516); end
                    else                 begin div_numerator = NUM_BITS'(duration) * NUM_BITS'(67500) + NUM_BITS'(354689); div_denominator = DEN_BITS'(709379); end
                end
                SH_START: begin
                    div_numerator   = mag_abs + NUM_BITS'(9297973);
                    div_denominator = DEN_BITS'(18595946);
                end
                SS_START: begin div_numerator = NUM_BITS'(span) * NUM_BITS'(1250); div_denominator = DEN_BITS'(2837516); end
                SO_START: begin
                    div_numerator   = mag_abs;
                    div_denominator = use_affine_q ? DEN_BITS'(2837516) : DEN_BITS'(709379);
                end
                default: ;
            endcase
        end else begin
            case(state)
                GAIN_START: begin div_numerator={gain_period,16'd0}+36'd325404;div_denominator=650809;end
                PS_START: begin
                    if(pilot_predicted) begin div_numerator={14'd0,timing_period,1'b0}; div_denominator=3640; end
                    else begin div_numerator={16'd0,duration}; div_denominator=910; end
                end
                PO_START: begin
                    if(pilot_predicted) begin div_numerator={2'd0,pilot84_num[33:0]}; div_denominator=3640; end
                    else begin div_numerator=36'(duration)*84+455; div_denominator=910; end
                end
                SH_START: begin
                    div_numerator=mag_abs+36'd7454720;
                    div_denominator=14909440;
                end
                SS_START: begin div_numerator={14'd0,span,1'b0}; div_denominator=3640; end
                SO_START: begin
                    div_numerator=mag_abs;
                    div_denominator=3640;
                end
                default: ;
            endcase
        end
    end
    wire geometry_valid,geometry_origin;
    wire [1:0] geometry_state;
    wire signed [15:0] geometry_correction;
    burst_geometry_policy geometry(.clk,.reset(cancel),
      .in_valid(burst_valid && state==FEEDBACK && burst_line_index==base[71:8]),
      .in_discontinuous(gap),.in_reference_reset(burst_reference_reset),
      .in_pilot_predicted(pilot_predicted),
      .in_line(64'd0),.in_state(burst_state),.in_correction(burst_correction),
      .out_valid(geometry_valid),.out_reference_reset(geometry_origin),
      .out_line(),.out_state(geometry_state),.out_correction(geometry_correction));
    ntsc_setup_divider #(.NUM_BITS(NUM_BITS),.DEN_BITS(DEN_BITS)) divider(.clk,.reset(cancel),.start(div_start),.numerator(div_numerator),
        .denominator(div_denominator),.done(div_done),.quotient(div_quotient),.remainder(div_remainder));

    // Reconstruct absolute sample position at the output from {req_line_index, req_line_phase} + pos_off.
    wire [8:0] phase_sum = {1'b0, req_line_phase} + {1'b0, pos_off[7:0]};
    wire signed [14:0] sample_off = $signed({pos_off[21], pos_off[21:8]}) + $signed({14'd0, phase_sum[8]});
    wire [63:0] pos_int = req_line_index + {{49{sample_off[14]}}, sample_off};
    wire [64:0] lead_diff = {1'b0, latest_index} - {1'b0, pos_int};
    assign req_start = pos_int - 64'd47;
    assign req_phase = phase_sum[7:0];
    assign req_valid = (state==PILOT || state==SYNC_TIP || state==MAIN) && !lead_diff[64] &&
        (|lead_diff[63:6] || lead_diff[5:0] >= 6'd48) && !cancel;
    assign cancel = reset || stream_break || vertical_event || watchdog>=WD_BITS'(WATCHDOG_CLOCKS);
    always_ff @(posedge clk) begin
        line_dropped<=0; request_expired<=0;
        if(reset) begin
            state<=IDLE; cached<=0; continuous<=0; poisoned<=0; negative<=0;
            duration<=DUR_NOM; old_duration<=DUR_NOM;
            quality<=0; old_quality<=0; origin<=0; old_origin<=0; gap<=1; old_gap<=1;
            timing_good<=0;old_timing_good<=0;have_period<=0;timing_age<=0;timing_period<=0;
            pilot_cand<=0; pilot_predicted<=0; old_pilot_pred<=0; use_affine_q<=0;
            pilot_origin_qual<=0; pilot_origin_sign<=0;
            denom<=PAL_MODE ? REM_BITS'(709379) : REM_BITS'(910);
            watchdog<=0; req_gain<=65536; req_pixel<=0; req_pilot<=0; req_sync_tip<=0; req_slope<=0;
            req_discontinuous<=1; req_reference_reset<=0; req_burst_state<=0; dropped_intervals<=0;
        end else if(cancel) begin
            if(state!=IDLE || cached) begin
                line_dropped<=1;
                if(dropped_intervals!=32'hffffffff) dropped_intervals<=dropped_intervals+1;
            end
            state<=IDLE; cached<=0; continuous<=0; poisoned<=0; watchdog<=0; req_sync_tip<=0;
            timing_good<=0;old_timing_good<=0;have_period<=0;timing_age<=0;timing_period<=0;
            pilot_cand<=0; pilot_predicted<=0; old_pilot_pred<=0; use_affine_q<=0;
            pilot_origin_qual<=0; pilot_origin_sign<=0;
        end else begin
            if(state!=IDLE || cached) watchdog<=watchdog+1'b1;
            case(state)
                IDLE: if(edge_valid && edge_good && edge_locked && edge_missed==0 &&
                         edge_index>=54 && edge_index<64'hfffffffffffff000) begin
                    base<={edge_index,edge_phase};
                    duration<=new_dur;
                    continuous<=adjacent; gap<=!adjacent; poisoned<=0; shift<=0;
                    pilot_cand <= PREDICT_PILOT && adjacent && old_timing_good && have_period &&
                                  (old_quality == 2'd2 || old_quality == 2'd3);
                    pilot_predicted <= 1'b0;
                    if (!PAL_MODE) pred_anchor_signed <= $signed({1'b0, old_anchor_plus_period}) - $signed({2'b0, new_dur, 1'b0});
                    req_pixel<=PILOT_START_PX; req_pilot<=1; req_sync_tip<=0; req_gain<=65536; req_slope<=0;
                    req_line_index<=edge_index; req_line_phase<=edge_phase;
                    req_discontinuous<=!adjacent; req_reference_reset<=0; req_burst_state<=0;
                    state<=PREDICT_PILOT ? (PAL_MODE ? PP_PRE : PP_CALC) : PS_START; watchdog<=0;
                    if(cached && !adjacent) begin
                        line_dropped<=1;
                        if(dropped_intervals!=32'hffffffff) dropped_intervals<=dropped_intervals+1;
                    end
                end else if(edge_valid) begin
                    cached<=0; line_dropped<=1;
                    if(dropped_intervals!=32'hffffffff) dropped_intervals<=dropped_intervals+1;
                end
                PP_PRE: begin
                    pred_anchor_signed <= $signed({1'b0, old_anchor_plus_period}) - $signed({2'b0, duration, 1'b0});
                    state <= PP_CALC;
                end
                PP_CALC: begin
                    pilot_base_num <= aff_diff;
                    state <= PP_CHECK;
                end
                PP_CHECK: begin
                    localparam logic signed [OFF_BITS-1:0] PP_ROUND = PAL_MODE ? OFF_BITS'(41'sd1418758)    : OFF_BITS'(34'sd1820);
                    localparam logic signed [OFF_BITS-1:0] PP_MAX   = PAL_MODE ? OFF_BITS'(41'sd5811232768) : OFF_BITS'(34'sd7454720);
                    localparam logic signed [OFF_BITS-1:0] PP_QUAL  = PAL_MODE ? OFF_BITS'(41'sd1452808192) : OFF_BITS'(34'sd1301618);
                    pilot84_num <= pilot_base_num + tp_pilot_off + PP_ROUND;
                    pilot_predicted <= pilot_cand && !pred_anchor_signed[22] &&
                                       (pilot_base_num >= -PP_MAX) && (pilot_base_num <= PP_MAX);
                    pilot_origin_sign <= pilot_base_num[OFF_BITS-1];
                    pilot_origin_qual <= (pilot_base_num > PP_QUAL) || (pilot_base_num < -PP_QUAL);
                    state <= PS_START;
                end
                PS_START: state<=PS_WAIT;
                PS_WAIT: if(div_done) begin
                    pilot_step<=20'(div_quotient); pilot_remainder<=REM_BITS'(div_remainder);
                    step_size<=20'(div_quotient); remainder_step<=REM_BITS'(div_remainder);
                    denom<=PAL_MODE ? (pilot_predicted ? REM_BITS'(2837516) : REM_BITS'(709379))
                                    : (pilot_predicted ? REM_BITS'(3640)    : REM_BITS'(910));
                    state<=PO_START;
                end
                PO_START: state<=PO_WAIT;
                PO_WAIT: if(div_done) begin
                    pos_off<=22'(div_quotient[20:0]); error_term<=REM_BITS'(div_remainder); state<=PILOT;
                end
                PILOT: if(req_valid && req_ready) begin
                    if(req_pixel==PILOT_MID0_PX) pilot93_off<=pos_off[17:0];
                    if(req_pixel==PILOT_MID1_PX) raw_anchor_local<={1'b0,pilot93_off}+{1'b0,pos_off[17:0]};
                    if(req_pixel==PILOT_LAST_PX) state<=FEEDBACK;
                    else req_pixel<=req_pixel+10'd1;
                end
                FEEDBACK: if(geometry_valid) begin
                    product<=$signed({1'b0, pilot_predicted ? timing_period[20:1] : duration})*$signed(geometry_correction);
                    quality<=geometry_state; origin<=geometry_origin; state<=SH_START;
                end
                SH_START: begin negative<=product<0; state<=SH_WAIT; end
                SH_WAIT: if(div_done) begin
                    shift<=negative ? -$signed({1'b0,div_quotient[11:0]}) : $signed({1'b0,div_quotient[11:0]}); state<=ANCHOR;
                end
                ANCHOR: begin
                    anchor_local<=21'($signed({2'b0,raw_anchor_local})+$signed({{7{shift[12]}},shift,1'b0}));
                    state<=TIMING;
                end
                TIMING: begin
                    timing_good<=quality==2;
                    if(!continuous || origin || poisoned) begin
                        have_period<=0;timing_age<=0;
                    end else if(quality==2) begin
                        timing_age<=0;
                        if(old_quality==2 && span_in_range) begin
                            have_period<=1;
                            if(PREDICT_PILOT && have_period)
                                timing_period<=21'(({1'b0,timing_period}+{1'b0,span_local}+22'd1)>>1);
                            else
                                timing_period<=span_local;
                        end else if(!PREDICT_PILOT || !old_timing_good || !have_period || !span_in_range) begin
                            have_period<=0;
                        end
                    end else if(can_predict) begin
                        anchor_local<=21'($signed({1'b0,old_anchor_local})+$signed({1'b0,timing_period})-$signed({1'b0,duration,1'b0}));
                        timing_good<=1;
                        timing_age<=timing_age+1'b1;
                    end else begin
                        have_period<=0;timing_age<=0;
                    end
                    state<=SELECT_MAP;
                end
                SELECT_MAP: begin
                    req_pixel<=0; req_pilot<=0; req_sync_tip<=0; req_slope<=slope_ok; use_affine_q<=use_affine;
                    req_line_index<=old_base[71:8]; req_line_phase<=old_base[7:0];
                    req_burst_state<=old_quality; req_reference_reset<=old_origin; req_discontinuous<=old_gap;
                    span<=map_span;
                    if (PAL_MODE)
                        offset_numerator <= aff_diff + ($signed({{(OFF_BITS-21){1'b0}}, map_span}) * $signed(OFF_BITS'(41'sd125000))) + $signed(OFF_BITS'(41'sd1418758));
                    else
                        offset_numerator <= aff_diff + $signed(OFF_BITS'(34'sd1820));
                    if(!continuous || poisoned) state<=CACHE;
                    else state<=GAIN_GUARD;
                end
                GAIN_GUARD: if(gain_valid)state<=GAIN_START;
                GAIN_START: state<=GAIN_WAIT;
                GAIN_WAIT: if(div_done)begin
                    req_gain<=17'(div_quotient);
                    if(use_affine_q) state<=SS_START;
                    else if (PAL_MODE) begin
                        step_size<=old_step;
                        remainder_step<=old_remainder;
                        denom<=REM_BITS'(709379);
                        offset_numerator <= ($signed({{(OFF_BITS-13){old_shift[12]}}, old_shift}) * $signed(OFF_BITS'(41'sd709379)))
                                          + ($signed({{(OFF_BITS-20){1'b0}}, old_duration})       * $signed(OFF_BITS'(41'sd62500)))
                                          + $signed(OFF_BITS'(41'sd354689));
                        state<=SO_START;
                    end else begin
                        pos_off<=22'($signed(old_shift)); step_size<=old_step;
                        remainder_step<=old_remainder; error_term<=REM_BITS'(455); denom<=REM_BITS'(910); state<=MAIN;
                    end
                end
                SS_START: state<=SS_WAIT;
                SS_WAIT: if(div_done) begin
                    step_size<=20'(div_quotient); remainder_step<=REM_BITS'(div_remainder);
                    denom<=PAL_MODE ? REM_BITS'(2837516) : REM_BITS'(3640); state<=SO_START;
                end
                SO_START: begin negative<=offset_numerator<0; state<=SO_WAIT; end
                SO_WAIT: if(div_done) begin
                    localparam logic [REM_BITS-1:0] AFF_DEN = PAL_MODE ? REM_BITS'(2837516) : REM_BITS'(3640);
                    logic [REM_BITS-1:0] so_den;
                    logic signed [21:0]  so_pos;
                    logic [REM_BITS-1:0] so_err;
                    so_den = (PAL_MODE && !use_affine_q) ? REM_BITS'(709379) : AFF_DEN;
                    so_pos = negative ? -22'(div_quotient[20:0])-(div_remainder!=0 ? 22'sd1 : 22'sd0) : 22'(div_quotient[20:0]);
                    so_err = negative && div_remainder!=0 ? (so_den - REM_BITS'(div_remainder)) : REM_BITS'(div_remainder);
                    if (PAL_MODE) begin
                        main_pos_off    <= so_pos;
                        main_error_term <= so_err;
                        pos_off         <= 22'sd12288 + 22'($signed(old_shift));
                        req_pixel       <= 10'd0;
                        req_pilot       <= 1'b1;
                        req_sync_tip    <= 1'b1;
                        state           <= SYNC_TIP;
                    end else begin
                        pos_off    <= so_pos;
                        error_term <= so_err;
                        state      <= MAIN;
                    end
                end
                SYNC_TIP: if (req_valid && req_ready) begin
                    if (req_pixel == 10'd15) begin
                        pos_off      <= main_pos_off;
                        error_term   <= main_error_term;
                        req_pixel    <= 10'd0;
                        req_pilot    <= 1'b0;
                        req_sync_tip <= 1'b0;
                        state        <= MAIN;
                    end else begin
                        req_pixel <= req_pixel + 10'd1;
                    end
                end
                MAIN: if(req_valid && req_ready) begin
                    if(req_pixel==MAIN_LAST_PX) state<=CACHE;
                    else req_pixel<=req_pixel+10'd1;
                end
                CACHE: begin
                    old_base<=base; old_duration<=duration; old_shift<=shift; old_anchor_local<=anchor_local;
                    old_anchor_plus_period <= {1'b0, anchor_local} + {1'b0, timing_period};
                    old_pilot_pred <= pilot_predicted;
                    old_step<=pilot_step; old_remainder<=pilot_remainder;
                    old_quality<=quality; old_origin<=origin; old_gap<=gap; cached<=!poisoned; state<=IDLE;
                    old_timing_good<=timing_good;
                end
                default: state<=IDLE;
            endcase
            if(req_valid && req_ready) begin
                if (PAL_MODE && state == SYNC_TIP) begin
                    if (req_pixel != 10'd15) pos_off <= pos_off + 22'sd1024;
                end else begin
                    pos_off<=pos_off+22'(step_size)+(error_sum>={1'b0,denom} ? 22'sd1 : 22'sd0);
                    error_term<=REM_BITS'(error_sum>={1'b0,denom} ? error_sum-{1'b0,denom} : error_sum);
                end
                if(lead_diff[63:0] >= 64'd4049 && lead_diff[63:0] <= 64'hffffffffffffffd0) request_expired<=1;
            end
            if(edge_valid && state!=IDLE) begin
                poisoned<=1; cached<=0; line_dropped<=1;
                if(dropped_intervals!=32'hffffffff) dropped_intervals<=dropped_intervals+1;
            end
        end
    end
assign drain_idle=(state==IDLE||state==CACHE)&&!req_valid&&!edge_valid;
endmodule
