// EXPERIMENT ONLY: continuity-selected phase branch; not production qualified.
// Signed phase is 65536 units/turn. States 0 unlocked,1 acquiring,2 measured,3 holdover.
// Retain reference through weak burst loss, but never across unknown line gaps.
module ntsc_burst_lock (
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
    output logic [63:0] out_line_index
);
    logic have_reference,locked,flip,pending_new;
    logic [1:0] missing,count;
    logic signed [15:0] reference,anchor,previous,last;
    logic signed [17:0] total,updated_total;
    logic signed [15:0] normalized,previous_delta,anchor_delta,new_reference;
    wire [17:0] abs_total = updated_total[17] ? 18'(-updated_total) : 18'(updated_total);
    (* multstyle = "dsp" *) wire [35:0] div3_prod = abs_total * 18'd174763;
    wire signed [15:0] div3_quot = updated_total[17] ? -16'(div3_prod[34:19]) : 16'(div3_prod[34:19]);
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
    always_comb begin
        normalized=in_phase-((flip && !in_discontinuous)?16'sh8000:16'sd0);
        previous_delta=normalized-previous;
        anchor_delta=normalized-anchor;
        // Burst-confidence expiry requires revalidation, not a new geometry origin.
        // Only reset or an explicit line discontinuity invalidates that origin.
        need_new=!have_reference || in_discontinuous;
        trusted_delta=normalized-trusted_phase;
        proposed_correction={{2{last[15]}},last}-{{2{trusted_delta[15]}},trusted_delta};
        // Circular phase difference selects the nearby branch from the last
        // accepted measurement. Never silently wrap the signed correction port.
        range_ok=trusted_delta>=-16384 && trusted_delta<=16384 &&
                 proposed_correction>=-32767 && proposed_correction<=32767;
        // Closed-loop predicted pilot: pilot window is already centered on the
        // locked subcarrier anchor, so normalized-reference is the direct residual.
        pred_locked = in_pilot_predicted && locked && !need_new;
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
        use_alternate = origin_qualified && near_tie && nearest_correction[15] != origin_sign;
        geometry_reference=nearest_reference ^ {use_alternate,15'b0};
        geometry_delta=normalized-geometry_reference;
    end
    always_ff @(posedge clk) begin
        out_valid<=0; out_reference_reset<=0;
        if(reset) begin
            have_reference<=0; locked<=0; flip<=0; pending_new<=0;
            trusted_phase<=0; rejected_age<=0; missing<=0; count<=0; reference<=0; anchor<=0; previous<=0; last<=0; total<=0;
            out_good<=0; out_discontinuous<=0; out_state<=0; out_phase<=0;
            out_correction<=0; out_power<=0; out_line_index<=0;
        end else if(in_valid) begin
            out_valid<=1; out_good<=in_good; out_discontinuous<=in_discontinuous;
            out_phase<=in_phase; out_power<=in_power; out_line_index<=in_line_index;
            flip<=in_discontinuous?1'b1:!flip;
            out_correction<=0;
            if(rejected_age<15) rejected_age<=rejected_age+1'b1;
            if(in_discontinuous) begin have_reference<=0; locked<=0; count<=0; missing<=0; end
            if(!in_good) begin
                count<=0;
                if(in_discontinuous) missing<=1;
                else if(missing!=3) missing<=missing+2'd1;
                if(locked && !in_discontinuous && missing<2) begin
                    out_state<=3;
                    out_correction<=pred_locked ? 16'sd0 : last;
                end else begin out_state<=0; locked<=0; end
            end else begin
                missing<=0;
                if(locked && rejected_age<12 && !need_new && eff_range_ok && eff_prev_ok && !in_discontinuous) begin
                    previous<=normalized;
                    last<=16'(eff_proposed); out_correction<=16'(eff_proposed); trusted_phase<=normalized; rejected_age<=0; out_state<=2;
                end else if(count==0 || in_discontinuous || need_new!=pending_new
                        || previous_delta>8192 || previous_delta< -8192) begin
                    locked<=0; anchor<=normalized; previous<=normalized; total<=0;
                    count<=1; pending_new<=need_new; out_state<=1;
                end else begin
                    total<=updated_total; previous<=normalized;
                    if(count==1) begin count<=2; out_state<=1; end
                    else begin
                        count<=0; locked<=1; have_reference<=1; out_state<=2;
                        if(need_new) begin
                            
                            if((geometry_delta>=-16384 && geometry_delta<=16384) ||
                                (origin_qualified && near_tie && geometry_delta>=-20480 && geometry_delta<=20480)) begin
                                reference<=geometry_reference; out_reference_reset<=1; last<=geometry_reference-normalized; out_correction<=geometry_reference-normalized; trusted_phase<=normalized; rejected_age<=0;
                            end else begin have_reference<=0; locked<=0; out_state<=0; out_correction<=0; end
                        end else if(range_ok) begin last<=16'(proposed_correction); out_correction<=16'(proposed_correction); trusted_phase<=normalized; rejected_age<=0; end
                        else begin locked<=0; out_state<=0; out_correction<=0; end
                    end
                end
            end
        end
    end
endmodule
