// A field result compares previous and next, and publishes their center.
// Finish the group decision during the gap between DDR metric jobs.
module ivtc_relative_cadence #(
    parameter integer WIDTH=768,
    parameter bit     PAL_MODE=1'b0
)(
    input wire clk, reset, field_valid, history_valid, metric_valid, moving_field,
    input wire comb_bad = 1'b0,
    input wire [4:0] previous_peak = 5'd0,
    input wire [4:0] next_peak = 5'd0,
    input wire [9:0] score,
    output wire ready,
    output logic locked, use_next, film_emit,
    output logic [2:0] phase
);
    localparam [2:0] NONE=5;
    // 32 rows * WIDTH/4 cells (2x SNR), score stored in units of 128.
    localparam integer MIN_MARGIN=(WIDTH+31)/32;
    typedef enum logic [1:0] {COLLECT, COMPARE, VOTE, APPLY} state_t;
    state_t state;
    assign ready = PAL_MODE ? 1'b1 : (state == COLLECT);

    generate
    if (PAL_MODE) begin : gen_pal_22_cadence
        // PAL 2:2 (25p -> 50p) progressive film detector:
        // On 2:2 film (A0, A1, B0, B1), center weaves cleanly with one adjacent field
        // and combs against the other on moving frames, strictly alternating every field.
        // Emits a woven progressive frame on every 50 Hz field (25p repeated 2x at 50p)
        // and falls back instantly on 50i video combing or 1-field edit cuts.
        logic       pal_slot, pal_locked, pal_par;
        logic [2:0] pal_agree, pal_contrary;
        logic [3:0] pal_invalid_run;

        wire favor_prev = !comb_bad && (previous_peak <= 5'd2) &&
                          ((next_peak == 5'd31) || (next_peak >= previous_peak + 5'd6));
        wire favor_next = !comb_bad && (next_peak <= 5'd2) &&
                          ((previous_peak == 5'd31) || (previous_peak >= next_peak + 5'd6));
        wire has_asym   = metric_valid && (favor_prev ^ favor_next);
        wire obs_par    = favor_next ? pal_slot : ~pal_slot;
        wire exp_next   = (pal_slot == pal_par);
        wire partner_bad_now = metric_valid && (exp_next ? (next_peak == 5'd31) : (previous_peak == 5'd31));

        always_ff @(posedge clk) begin
            film_emit <= 1'b0;
            if (reset || (field_valid && (!history_valid || (!metric_valid && pal_invalid_run >= 4'd10)))) begin
                pal_slot        <= 1'b0;
                pal_locked      <= 1'b0;
                pal_par         <= 1'b0;
                pal_agree       <= 3'd0;
                pal_contrary    <= 3'd0;
                pal_invalid_run <= 4'd0;
                locked          <= 1'b0;
                use_next        <= 1'b0;
                phase           <= 3'd0;
            end else if (field_valid) begin
                pal_slot <= ~pal_slot;
                pal_invalid_run <= metric_valid ? 4'd0 : (pal_invalid_run == 4'd15 ? 4'd15 : pal_invalid_run + 4'd1);
                if (pal_locked) begin
                    if (metric_valid && comb_bad) begin
                        locked    <= 1'b0;
                        film_emit <= 1'b0;
                        use_next  <= exp_next;
                        phase     <= 3'd0;
                        if (pal_contrary >= 3'd1) begin
                            pal_locked   <= 1'b0;
                            pal_agree    <= 3'd0;
                            pal_contrary <= 3'd0;
                        end else begin
                            pal_contrary <= pal_contrary + 3'd1;
                        end
                    end else if (has_asym && (obs_par != pal_par)) begin
                        if (pal_contrary >= 3'd1) begin
                            // Confirmed 1-field PAL edit cadence shift: re-phase cleanly on 2nd field
                            pal_par      <= obs_par;
                            pal_contrary <= 3'd0;
                            locked       <= 1'b1;
                            use_next     <= favor_next;
                            film_emit    <= 1'b1;
                            phase        <= {2'd0, ~favor_next};
                        end else begin
                            // Suppress weave on the transition field so no combed frame ever flashes
                            pal_contrary <= 3'd1;
                            locked       <= 1'b0;
                            use_next     <= exp_next;
                            film_emit    <= 1'b0;
                            phase        <= 3'd0;
                        end
                    end else begin
                        if (has_asym) pal_contrary <= 3'd0;
                        locked    <= !partner_bad_now;
                        use_next  <= exp_next;
                        film_emit <= !partner_bad_now;
                        phase     <= {2'd0, ~exp_next};
                    end
                end else begin
                    locked    <= 1'b0;
                    use_next  <= 1'b0;
                    film_emit <= 1'b0;
                    phase     <= 3'd0;
                    if (metric_valid && comb_bad) begin
                        pal_agree <= 3'd0;
                    end else if (has_asym) begin
                        if (pal_agree == 3'd0 || obs_par != pal_par) begin
                            pal_par   <= obs_par;
                            pal_agree <= 3'd1;
                        end else if (pal_agree >= 3'd3) begin
                            pal_locked   <= 1'b1;
                            pal_contrary <= 3'd0;
                            locked       <= 1'b1;
                            use_next     <= favor_next;
                            film_emit    <= 1'b1;
                            phase        <= {2'd0, ~favor_next};
                        end else begin
                            pal_agree <= pal_agree + 3'd1;
                        end
                    end
                end
            end
        end
    end else begin : gen_ntsc_32_cadence
    logic [2:0] slot, winner, active, vote;
    logic [2:0] prior0, prior1, prior2;
    logic [9:0] best, second;
    logic [4:0] moving;
    logic [3:0] contrary;
    // Tolerate isolated 1-3 field laser-rot dropout bursts while locked (reset only after 10 consecutive invalid triples).
    logic [3:0] invalid_run;
    logic group_invalid, group_comb;
    logic saved_lock, strong_vote;
    logic [2:0] saved_phase;
    wire [9:0] separation = second - best;
    wire [12:0] five_separations = {1'b0,separation,2'b0} + {3'd0,separation};
    // Ratio-aware convincing gate catches quiet dialogue & 2.35:1 letterboxed scenes while staying noise-immune.
    wire convincing = (separation >= 10'(MIN_MARGIN) && five_separations >= {3'd0,best}) ||
                      (separation >= 10'd12 && {1'b0,second} >= ({best,1'b0} + 11'd8));
    wire strong_convincing = (separation >= 10'(MIN_MARGIN << 1)) && ({2'd0,best,2'd0} <= {4'd0,second});
    wire matches_two = ((vote==prior0)&&(vote==prior1)) ||
                       ((vote==prior0)&&(vote==prior2)) ||
                       ((vote==prior1)&&(vote==prior2));
    logic [2:0] majority;
    wire [2:0] current_phase = slot>=active ? slot-active : 3'(4'd5+slot-active);
    always_ff @(posedge clk) begin
        film_emit <= 0;
        if (reset || (field_valid && ready &&
            (!history_valid || (!metric_valid && invalid_run>=4'd10)))) begin
            state <= COLLECT;
            active <= NONE;
            slot <= 0;
            contrary <= 0;
            invalid_run <= 0;
            group_invalid <= 0;
            group_comb <= 0;
            strong_vote <= 0;
            prior0 <= NONE; prior1 <= NONE; prior2 <= NONE;
            locked <= 0; use_next <= 0; phase <= 0; saved_phase <= 0; saved_lock <= 0;
        end else case (state)
            COLLECT: if (field_valid) begin
                invalid_run <= metric_valid ? 4'd0 : (invalid_run==4'd15 ? 4'd15 : invalid_run+4'd1);
                group_invalid <= !metric_valid || (slot!=0 && group_invalid);
                group_comb <= comb_bad || (slot!=0 && group_comb);
                locked <= saved_lock;
                phase <= saved_lock ? saved_phase : 0;
                use_next <= saved_lock && (saved_phase==1 || saved_phase==3);
                film_emit <= saved_lock && (saved_phase==1 || saved_phase==3);
                saved_lock <= active!=NONE;
                saved_phase <= current_phase;
                moving[slot] <= moving_field;
                if (slot==0 || score<best) begin
                    winner <= slot;
                    second <= slot==0 ? 10'h3ff : best;
                    best <= score;
                end else if (score<second) second <= score;
                if (slot==4) begin slot <= 0; state <= COMPARE; end
                else slot <= slot+1'b1;
            end
            COMPARE: begin
                vote <= convincing ? winner : NONE;
                strong_vote <= strong_convincing;
                state <= VOTE;
            end
            VOTE: begin
                // Fast 2-group lock/relock on strong (>=4:1) cadence; 3-group majority otherwise.
                majority <= (vote!=NONE && (matches_two || (strong_vote && vote==prior0))) ? vote :
                            (prior0==prior1 && prior1==prior2 ? prior0 : NONE);
                state <= APPLY;
            end
            APPLY: begin
                state <= COLLECT;
                // A group containing unknown scores cannot support a phase change.
                prior2 <= prior1; prior1 <= prior0; prior0 <= group_invalid ? NONE : vote;
                if (group_invalid) contrary <= 0;
                else if (majority!=NONE && majority!=active) begin
                    active <= majority;
                    contrary <= 0;
                end else if (active==NONE || vote==active || !moving[active]) contrary <= 0;
                else if (vote!=NONE) begin
                    // Convincing contrary cadence phase on a moving field: unlock in 3 groups (0.25s)
                    // on film->60i breaks while tolerating 1-group glitches and preserving 3-group edits.
                    if (contrary >= 4'd8) begin
                        active <= NONE; contrary <= 0;
                        prior0 <= NONE; prior1 <= NONE; prior2 <= NONE;
                    end else contrary <= contrary + 4'd4;
                end else if (group_comb) begin
                    // True 60i combing detected on a moving field with no 2:3 repeat: unlock in 2 groups (0.17s)!
                    if (contrary >= 4'd6) begin
                        active <= NONE; contrary <= 0;
                        prior0 <= NONE; prior1 <= NONE; prior2 <= NONE;
                    end else contrary <= contrary + 4'd6;
                end else if (contrary==12) begin
                    active <= NONE; contrary <= 0;
                    prior0 <= NONE; prior1 <= NONE; prior2 <= NONE;
                end else contrary <= contrary+1'b1;
            end
        endcase
    end
    end
    endgenerate
endmodule
