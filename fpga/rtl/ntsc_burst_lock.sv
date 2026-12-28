// EXPERIMENT ONLY: continuity-selected phase branch; not production qualified.
// Signed phase is 65536 units/turn. States 0 unlocked,1 acquiring,2 measured,3 holdover.
// Retain reference through weak burst loss, but never across unknown line gaps.
module ntsc_burst_lock #(
    parameter bit PAL_MODE = 1'b0
) (
    input logic origin_qualified,origin_sign,
    input logic in_pilot_predicted = 1'b0,
    input logic clk,reset,in_valid,in_good,in_discontinuous,
    input logic signed [15:0] in_phase,
    input logic [58:0] in_power,
    input logic [63:0] in_line_index,
    output logic out_valid,out_good,out_discontinuous,out_reference_reset,
    output logic [1:0] out_state,
    output logic signed [15:0] out_phase,out_correction,
    output logic [58:0] out_power,
    output logic [63:0] out_line_index,
    output logic out_busy
);
    logic have_reference,locked,flip,pending_new;
    logic pal_vswitch;
    logic [15:0] carrier_walk;
    logic [9:0]  bruch_rem;
    // PAL continuous 8-field phase bridge across VSYNC (preserves exact 283.7516 cyc/line across all 8 fields!)
    logic        pal_saved_valid, pal_saved_vsw, pal_bridge_armed;
    logic [63:0] pal_saved_idx;
    logic [15:0] pal_saved_walk;
    logic [9:0]  pal_saved_rem;
    logic signed [15:0] pal_saved_ref;
    logic [1:0] missing,count;
    logic signed [15:0] reference,anchor,previous,last;
    logic signed [17:0] total,updated_total;
    logic signed [15:0] normalized,previous_delta,anchor_delta,new_reference;
    // PAL_MODE=1: 2-stage pipeline (p1: VSYNC bridge, p2: registered DSP div3) for +6 ns @ 80 MHz!
    // PAL_MODE=0: 0 extra cycles (exact combinational NTSC path preserved).
    logic               p1_valid, p1_good, p1_disc, p1_pilot_pred, p1_orig_qual, p1_orig_sign;
    logic signed [15:0] p1_phase;
    logic [58:0]        p1_power;
    logic [63:0]        p1_line_idx;
    logic               p1_bridge_ok, p1_br_vsw;
    logic [15:0]        p1_br_walk;
    logic [9:0]         p1_br_rem;

    logic               p2_valid, p2_good, p2_disc, p2_pilot_pred, p2_orig_qual, p2_orig_sign;
    logic signed [15:0] p2_phase, p2_normalized;
    logic [58:0]        p2_power;
    logic [63:0]        p2_line_idx;
    logic               p2_bridge_ok, p2_cur_vsw;
    logic [15:0]        p2_cur_walk, p2_next_walk;
    logic [9:0]         p2_cur_rem, p2_next_rem;
    logic signed [17:0] p2_updated_total;
    (* multstyle = "dsp" *) logic [35:0] p2_div3_prod;

    assign out_busy = PAL_MODE ? (p1_valid || p2_valid) : 1'b0;

    // Active FSM inputs (stage p2 for PAL_MODE=1, direct inputs for PAL_MODE=0)
    wire               eff_valid      = PAL_MODE ? p2_valid      : in_valid;
    wire               eff_good       = PAL_MODE ? p2_good       : in_good;
    wire               eff_disc       = PAL_MODE ? p2_disc       : in_discontinuous;
    wire               eff_pilot_pred = PAL_MODE ? p2_pilot_pred : in_pilot_predicted;
    wire               eff_orig_qual  = PAL_MODE ? p2_orig_qual  : origin_qualified;
    wire               eff_orig_sign  = PAL_MODE ? p2_orig_sign  : origin_sign;
    wire signed [15:0] eff_phase      = PAL_MODE ? p2_phase      : in_phase;
    wire [58:0]        eff_power      = PAL_MODE ? p2_power      : in_power;
    wire [63:0]        eff_line_idx   = PAL_MODE ? p2_line_idx   : in_line_index;

    wire [17:0] abs_total_ntsc = updated_total[17] ? 18'(-updated_total) : 18'(updated_total);
    (* multstyle = "dsp" *) wire [35:0] div3_prod_ntsc = abs_total_ntsc * 18'd174763;
    wire [35:0]        eff_div3_prod  = PAL_MODE ? p2_div3_prod     : div3_prod_ntsc;
    wire signed [17:0] eff_upd_total  = PAL_MODE ? p2_updated_total : updated_total;
    wire signed [15:0] div3_quot      = eff_upd_total[17] ? -16'(eff_div3_prod[34:19]) : 16'(eff_div3_prod[34:19]);
    logic need_new;
    logic range_ok;
    logic signed [15:0] trusted_phase,trusted_delta;
    logic signed [17:0] proposed_correction;
    logic [3:0] rejected_age;
    logic signed [15:0] geometry_delta;
    logic signed [15:0] geometry_reference;
    logic signed [15:0] nearest_reference, nearest_correction;
    logic near_tie, use_alternate;
    logic pred_locked;
    logic signed [15:0] residual_delta;
    logic signed [17:0] eff_proposed;
    logic eff_range_ok, eff_prev_ok;
    // Stage 0 (PAL_MODE=1): Exact PAL VSYNC line-count bridge (1..25 lines @ 2560 samples/line, +-0.10 H window)
    wire [64:0]        pal_d_sub = {1'b0, in_line_index} - {1'b0, pal_saved_idx};
    wire               pal_d_rng = pal_saved_valid && !pal_d_sub[64] && (pal_d_sub[63:16] == 48'd0) &&
                                   (pal_d_sub[15:0] >= 16'd2304) && (pal_d_sub[15:0] <= 16'd64256);
    wire [16:0]        pal_d_rnd = {1'b0, pal_d_sub[15:0]} + 17'd1280;
    wire [7:0]         pal_d_k   = pal_d_rnd[16:9];
    wire [15:0]        pal_d_p   = ({8'd0, pal_d_k} << 7) + ({8'd0, pal_d_k} << 6) +
                                   ({8'd0, pal_d_k} << 3) + ({8'd0, pal_d_k} << 2) + {8'd0, pal_d_k}; // * 205
    wire [4:0]         pal_d_l   = pal_d_p[14:10];
    wire [16:0]        pal_d_exp = ({12'd0, pal_d_l} << 11) + ({12'd0, pal_d_l} << 9); // * 2560
    wire signed [17:0] pal_d_err = $signed({2'd0, pal_d_sub[15:0]}) - $signed({1'b0, pal_d_exp});
    wire               pal_bridge_ok = PAL_MODE && in_discontinuous && pal_d_rng &&
                                       (pal_d_l >= 5'd1) && (pal_d_l <= 5'd25) &&
                                       (pal_d_err >= -18'sd256) && (pal_d_err <= 18'sd256);
    logic [15:0] pal_walk_add;
    logic [9:0]  pal_rem_add;
    always_comb begin
        case (pal_d_l)
            5'd1:  begin pal_walk_add = 16'hC068; pal_rem_add = 10'd536; end
            5'd2:  begin pal_walk_add = 16'h80D1; pal_rem_add = 10'd447; end
            5'd3:  begin pal_walk_add = 16'h413A; pal_rem_add = 10'd358; end
            5'd4:  begin pal_walk_add = 16'h01A3; pal_rem_add = 10'd269; end
            5'd5:  begin pal_walk_add = 16'hC20C; pal_rem_add = 10'd180; end
            5'd6:  begin pal_walk_add = 16'h8275; pal_rem_add = 10'd91;  end
            5'd7:  begin pal_walk_add = 16'h42DE; pal_rem_add = 10'd2;   end
            5'd8:  begin pal_walk_add = 16'h0346; pal_rem_add = 10'd538; end
            5'd9:  begin pal_walk_add = 16'hC3AF; pal_rem_add = 10'd449; end
            5'd10: begin pal_walk_add = 16'h8418; pal_rem_add = 10'd360; end
            5'd11: begin pal_walk_add = 16'h4481; pal_rem_add = 10'd271; end
            5'd12: begin pal_walk_add = 16'h04EA; pal_rem_add = 10'd182; end
            5'd13: begin pal_walk_add = 16'hC553; pal_rem_add = 10'd93;  end
            5'd14: begin pal_walk_add = 16'h85BC; pal_rem_add = 10'd4;   end
            5'd15: begin pal_walk_add = 16'h4624; pal_rem_add = 10'd540; end
            5'd16: begin pal_walk_add = 16'h068D; pal_rem_add = 10'd451; end
            5'd17: begin pal_walk_add = 16'hC6F6; pal_rem_add = 10'd362; end
            5'd18: begin pal_walk_add = 16'h875F; pal_rem_add = 10'd273; end
            5'd19: begin pal_walk_add = 16'h47C8; pal_rem_add = 10'd184; end
            5'd20: begin pal_walk_add = 16'h0831; pal_rem_add = 10'd95;  end
            5'd21: begin pal_walk_add = 16'hC89A; pal_rem_add = 10'd6;   end
            5'd22: begin pal_walk_add = 16'h8902; pal_rem_add = 10'd542; end
            5'd23: begin pal_walk_add = 16'h496B; pal_rem_add = 10'd453; end
            5'd24: begin pal_walk_add = 16'h09D4; pal_rem_add = 10'd364; end
            default: begin pal_walk_add = 16'hCA3D; pal_rem_add = 10'd275; end
        endcase
    end
    wire [10:0] pal_br_rsum   = {1'b0, pal_saved_rem} + {1'b0, pal_rem_add};
    wire        pal_br_rcarry = (pal_br_rsum >= 11'd625);
    wire [9:0]  pal_br_rem    = pal_br_rcarry ? 10'(pal_br_rsum - 11'd625) : pal_br_rsum[9:0];
    wire [15:0] pal_br_walk   = pal_saved_walk + pal_walk_add + {15'd0, pal_br_rcarry};
    wire        pal_br_vsw    = pal_saved_vsw ^ pal_d_l[0];

    // Stage 1 (PAL_MODE=1): carrier walk, normalized phase, anchor_delta -> registered DSP div3!
    wire [15:0]        p1_cur_walk   = p1_disc ? (p1_bridge_ok ? p1_br_walk : 16'd0) : carrier_walk;
    wire [9:0]         p1_cur_rem    = p1_disc ? (p1_bridge_ok ? p1_br_rem  : 10'd0) : bruch_rem;
    wire               p1_cur_vsw    = p1_disc ? (p1_bridge_ok ? p1_br_vsw  : 1'b0)  : pal_vswitch;
    wire signed [15:0] p1_theta_u    = p1_phase - (p1_cur_vsw ? -16'sd24576 : 16'sd24576);
    wire signed [15:0] p1_norm       = p1_theta_u - $signed(p1_cur_walk);
    wire signed [15:0] p1_anc_delta  = p1_norm - anchor;
    wire signed [17:0] p1_upd_total  = total + {{2{p1_anc_delta[15]}}, p1_anc_delta};
    wire [17:0]        p1_abs_total  = p1_upd_total[17] ? 18'(-p1_upd_total) : 18'(p1_upd_total);
    wire [10:0]        p1_bruch_sum  = {1'b0, p1_cur_rem} + 11'd536;
    wire               p1_bruch_cry  = (p1_bruch_sum >= 11'd625);
    wire [9:0]         p1_next_rem   = p1_bruch_cry ? 10'(p1_bruch_sum - 11'd625) : p1_bruch_sum[9:0];
    wire [15:0]        p1_next_walk  = p1_cur_walk - 16'd16384 + 16'd104 + {15'd0, p1_bruch_cry};

    wire               pal_v_flip_acq = PAL_MODE && !locked && (count == 2'd1) && !eff_disc &&
                                        (need_new == pending_new) &&
                                        (previous_delta >= 16'sd24576 || previous_delta <= -16'sd24576);
    wire signed [15:0] pal_bridge_err = new_reference - pal_saved_ref;
    wire               pal_use_saved_ref = PAL_MODE && pal_bridge_armed &&
                                           (pal_bridge_err >= -16'sd8192) && (pal_bridge_err <= 16'sd8192);
    always_comb begin
        normalized = PAL_MODE ? p2_normalized
                              : (eff_phase - ((flip && !eff_disc) ? 16'sh8000 : 16'sd0));
        previous_delta=normalized-previous;
        anchor_delta=normalized-anchor;
        // Burst-confidence expiry requires revalidation, not a new geometry origin.
        // Only reset or an explicit line discontinuity invalidates that origin.
        need_new=!have_reference || eff_disc;
        trusted_delta=normalized-trusted_phase;
        proposed_correction={{2{last[15]}},last}-{{2{trusted_delta[15]}},trusted_delta};
        // Circular phase difference selects the nearby branch from the last
        // accepted measurement. Never silently wrap the signed correction port.
        range_ok=trusted_delta>=-16384 && trusted_delta<=16384 &&
                 proposed_correction>=-32767 && proposed_correction<=32767;
        // Closed-loop predicted pilot: pilot window is already centered on the
        // locked subcarrier anchor, so normalized-reference is the direct residual.
        pred_locked = eff_pilot_pred && locked && !need_new;
        residual_delta = normalized - reference;
        eff_proposed = pred_locked ? -{{2{residual_delta[15]}},residual_delta} : proposed_correction;
        eff_range_ok = pred_locked ? (residual_delta >= -16'sd16384 && residual_delta <= 16'sd16384) : range_ok;
        eff_prev_ok  = pred_locked ? (residual_delta >= -16'sd8192  && residual_delta <= 16'sd8192)
                                   : (previous_delta <= 16'sd8192   && previous_delta >= -16'sd8192);
        updated_total=total+{{2{anchor_delta[15]}},anchor_delta};
        new_reference=anchor+div3_quot;
        nearest_reference=(new_reference>=16384 || new_reference< -16384) ? 16'sh8000 : 16'sd0;
        nearest_correction=nearest_reference-new_reference;
        // Only a near-quarter-turn tie may use a recent line as a tiebreaker.
        near_tie = nearest_correction >= 16'sd12288 || nearest_correction <= -16'sd12288;
        use_alternate = eff_orig_qual && near_tie && nearest_correction[15] != eff_orig_sign;
        geometry_reference = PAL_MODE ? (pal_use_saved_ref ? pal_saved_ref : new_reference)
                                      : (nearest_reference ^ {use_alternate,15'b0});
        geometry_delta=normalized-geometry_reference;
    end
    always_ff @(posedge clk) begin
        if (PAL_MODE) p2_div3_prod <= p1_abs_total * 18'd174763;
        else          p2_div3_prod <= 36'd0;
    end
    always_ff @(posedge clk) begin
        out_valid<=0; out_reference_reset<=0;
        if(reset) begin
            p1_valid<=1'b0; p2_valid<=1'b0;
            p1_good<=1'b0; p1_disc<=1'b0; p1_pilot_pred<=1'b0; p1_orig_qual<=1'b0; p1_orig_sign<=1'b0;
            p1_phase<=16'sd0; p1_power<=59'd0; p1_line_idx<=64'd0;
            p1_bridge_ok<=1'b0; p1_br_vsw<=1'b0; p1_br_walk<=16'd0; p1_br_rem<=10'd0;
            p2_good<=1'b0; p2_disc<=1'b0; p2_pilot_pred<=1'b0; p2_orig_qual<=1'b0; p2_orig_sign<=1'b0;
            p2_phase<=16'sd0; p2_normalized<=16'sd0; p2_power<=59'd0; p2_line_idx<=64'd0;
            p2_bridge_ok<=1'b0; p2_cur_vsw<=1'b0; p2_cur_walk<=16'd0; p2_next_walk<=16'd0;
            p2_cur_rem<=10'd0; p2_next_rem<=10'd0; p2_updated_total<=18'sd0;
            have_reference<=0; locked<=0; flip<=0; pending_new<=0;
            pal_vswitch<=1'b0; carrier_walk<=16'd0; bruch_rem<=10'd0;
            pal_saved_valid<=1'b0; pal_saved_vsw<=1'b0; pal_bridge_armed<=1'b0;
            pal_saved_idx<=64'd0; pal_saved_walk<=16'd0; pal_saved_rem<=10'd0; pal_saved_ref<=16'sd0;
            trusted_phase<=0; rejected_age<=0; missing<=0; count<=0; reference<=0; anchor<=0; previous<=0; last<=0; total<=0;
            out_good<=0; out_discontinuous<=0; out_state<=0; out_phase<=0;
            out_correction<=0; out_power<=0; out_line_index<=0;
        end else begin
            if (PAL_MODE) begin
                p1_valid <= in_valid;
                if (in_valid) begin
                    p1_good       <= in_good;
                    p1_disc       <= in_discontinuous;
                    p1_pilot_pred <= in_pilot_predicted;
                    p1_orig_qual  <= origin_qualified;
                    p1_orig_sign  <= origin_sign;
                    p1_phase      <= in_phase;
                    p1_power      <= in_power;
                    p1_line_idx   <= in_line_index;
                    p1_bridge_ok  <= pal_bridge_ok;
                    p1_br_walk    <= pal_br_walk;
                    p1_br_rem     <= pal_br_rem;
                    p1_br_vsw     <= pal_br_vsw;
                end
                p2_valid <= p1_valid;
                if (p1_valid) begin
                    p2_good          <= p1_good;
                    p2_disc          <= p1_disc;
                    p2_pilot_pred    <= p1_pilot_pred;
                    p2_orig_qual     <= p1_orig_qual;
                    p2_orig_sign     <= p1_orig_sign;
                    p2_phase         <= p1_phase;
                    p2_power         <= p1_power;
                    p2_line_idx      <= p1_line_idx;
                    p2_bridge_ok     <= p1_bridge_ok;
                    p2_cur_walk      <= p1_cur_walk;
                    p2_cur_rem       <= p1_cur_rem;
                    p2_cur_vsw       <= p1_cur_vsw;
                    p2_next_walk     <= p1_next_walk;
                    p2_next_rem      <= p1_next_rem;
                    p2_normalized    <= p1_norm;
                    p2_updated_total <= p1_upd_total;
                end
            end
            if (eff_valid) begin
                out_valid<=1; out_good<=eff_good; out_discontinuous<=eff_disc;
                out_phase<=eff_phase; out_power<=eff_power; out_line_index<=eff_line_idx;
                flip<=eff_disc?1'b1:!flip;
                if (PAL_MODE) begin
                    carrier_walk <= p2_next_walk;
                    bruch_rem    <= p2_next_rem;
                    pal_vswitch  <= pal_v_flip_acq ? 1'b1 : !p2_cur_vsw;
                    if (eff_disc) pal_bridge_armed <= p2_bridge_ok;
                    else if (pal_v_flip_acq) pal_bridge_armed <= 1'b0;
                end
                out_correction<=0;
                if(rejected_age<15) rejected_age<=rejected_age+1'b1;
                if(eff_disc) begin have_reference<=0; locked<=0; count<=0; missing<=0; end
                if(!eff_good) begin
                    count<=0;
                    if(eff_disc) missing<=1;
                    else if(missing!=3) missing<=missing+2'd1;
                    if(locked && !eff_disc && missing<2) begin
                        out_state<=3;
                        out_correction<=pred_locked ? 16'sd0 : last;
                    end else begin out_state<=0; locked<=0; end
                end else begin
                    missing<=0;
                    if(locked && rejected_age<12 && !need_new && eff_range_ok && eff_prev_ok && !eff_disc) begin
                        previous<=normalized;
                        last<=16'(eff_proposed); out_correction<=16'(eff_proposed); trusted_phase<=normalized; rejected_age<=0; out_state<=2;
                        if (PAL_MODE) begin
                            pal_saved_valid <= 1'b1;
                            pal_saved_idx   <= eff_line_idx;
                            pal_saved_walk  <= p2_cur_walk;
                            pal_saved_rem   <= p2_cur_rem;
                            pal_saved_vsw   <= p2_cur_vsw;
                            pal_saved_ref   <= reference;
                        end
                    end else if (pal_v_flip_acq) begin
                        // Line 0 V-switch guess was inverted (180 deg residual on line 1): correct line 0 anchor & line 1 phase in place!
                        logic signed [15:0] anc_fix, norm_fix, dlt_fix;
                        anc_fix  = anchor - 16'sd16384;
                        norm_fix = normalized + 16'sd16384;
                        dlt_fix  = norm_fix - anc_fix;
                        anchor   <= anc_fix;
                        previous <= norm_fix;
                        total    <= {{2{dlt_fix[15]}}, dlt_fix};
                        count    <= 2'd2;
                        out_state <= 2'd1;
                    end else if(count==0 || eff_disc || need_new!=pending_new
                            || previous_delta>8192 || previous_delta< -8192) begin
                        locked<=0; anchor<=normalized; previous<=normalized; total<=0;
                        count<=1; pending_new<=need_new; out_state<=1;
                    end else begin
                        total<=eff_upd_total; previous<=normalized;
                        if(count==1) begin count<=2; out_state<=1; end
                        else begin
                            count<=0; locked<=1; have_reference<=1; out_state<=2;
                            if(need_new) begin
                                if((geometry_delta>=-16384 && geometry_delta<=16384) ||
                                    (eff_orig_qual && near_tie && geometry_delta>=-20480 && geometry_delta<=20480)) begin
                                    reference<=geometry_reference; out_reference_reset<=1; last<=geometry_reference-normalized; out_correction<=geometry_reference-normalized; trusted_phase<=normalized; rejected_age<=0;
                                    if (PAL_MODE) begin
                                        pal_saved_valid <= 1'b1;
                                        pal_saved_idx   <= eff_line_idx;
                                        pal_saved_walk  <= p2_cur_walk;
                                        pal_saved_rem   <= p2_cur_rem;
                                        pal_saved_vsw   <= p2_cur_vsw;
                                        pal_saved_ref   <= geometry_reference;
                                    end
                                end else begin have_reference<=0; locked<=0; out_state<=0; out_correction<=0; end
                            end else if(range_ok) begin last<=16'(proposed_correction); out_correction<=16'(proposed_correction); trusted_phase<=normalized; rejected_age<=0; end
                            else begin locked<=0; out_state<=0; out_correction<=0; end
                        end
                    end
                end
            end
        end
    end
endmodule
