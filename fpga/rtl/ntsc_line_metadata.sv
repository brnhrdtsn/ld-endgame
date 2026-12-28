// Completed-line descriptors for a future line-buffered comb stage.
// Conservative field slots; unknown identity stays unknown until a new field.
module ntsc_line_metadata #(
    parameter bit PAL_MODE = 1'b0
) (
    input logic clk,reset,field_valid,field_parity,parity_known,
    input logic [63:0] field_start,
    input logic in_strobe,in_good,in_discontinuous,in_reference_reset,in_cancel,in_slope,
    input logic [1:0] in_burst_state,
    input logic [9:0] in_pixel,
    input logic [63:0] in_line_index,
    output logic meta_valid,meta_field_known,meta_line_good,meta_pair_allowed,meta_parity,meta_aborted,
    output logic [63:0] meta_field_start,meta_line_index,
    output logic [8:0] meta_slot
);
    logic have_new,have_old,new_parity,new_known,old_parity,old_known;
    logic [63:0] new_start,old_start;
    logic selected,selected_parity,selected_known;
    logic [63:0] selected_start;
    logic line_selected,previous_selected,line_consistent;
    logic active,line_good,line_known,line_parity,line_gap,line_restart;
    logic [1:0] line_state;
    logic [63:0] line_index,line_field;
    logic [8:0] line_slot;
    logic [9:0] expected_pixel;
    logic have_previous,previous_known,previous_good,previous_measured,line_slope,previous_slope;
    logic [63:0] previous_index,previous_field;
    logic [8:0] previous_slot;
    logic mapping_known;
    logic [8:0] mapping_slot;
    logic use_prev_delta;
    logic [64:0] delta_sub;
    logic [16:0] anchor_numerator;
    logic [8:0] anchor_slot;
    logic [11:0] anchor_rem;
    logic anchor_window;
    (* multstyle="dsp" *) logic [34:0] anchor_product;
    logic [3:0] steps;
    logic [9:0] advanced_slot;
    logic current_consistent,finished_good;

    localparam logic [9:0]  LAST_PIXEL = PAL_MODE ? 10'd1019 : 10'd909;
    localparam integer      STEP_MIN   = PAL_MODE ? 2440     : 2422;
    localparam integer      STEP_MAX   = PAL_MODE ? 2680     : 2662;
    localparam logic [9:0]  MAX_SLOT   = PAL_MODE ? 10'd311  : 10'd261;
    wire spatial_parity = PAL_MODE ? !selected_parity : selected_parity;

    // meta_line_index and meta_field_start update on the exact same LAST_PIXEL
    // edge as previous_index and previous_field; share the 128 register bits.
    assign meta_line_index = previous_index;
    assign meta_field_start = previous_field;

    always_comb begin
        selected=0; selected_start=0; selected_parity=0; selected_known=0;
        if(have_old && old_start<=in_line_index) begin
            selected=1; selected_start=old_start; selected_parity=old_parity; selected_known=old_known;
        end
        if(have_new && new_start<=in_line_index) begin
            selected=1; selected_start=new_start; selected_parity=new_parity; selected_known=new_known;
        end
        // Same-clock field confirmation is visible to a new line.
        if(field_valid && field_start<=in_line_index) begin
            selected=1; selected_start=field_start; selected_parity=field_parity; selected_known=parity_known;
        end
        // Share one 65-bit subtractor between the previous-line step path and the
        // field-anchor path; narrow all window comparisons to 15/12 bits.
        use_prev_delta = have_previous && previous_known && previous_field==selected_start;
        delta_sub = {1'b0, in_line_index} - {1'b0, use_prev_delta ? previous_index : selected_start};

        mapping_known=0; mapping_slot=0; steps=0; advanced_slot=0;
        anchor_numerator=0; anchor_slot=0; anchor_product=0; anchor_rem=0; anchor_window=0;
        if(selected) begin
            if(use_prev_delta) begin
                if(!delta_sub[64] && delta_sub[63:15]==49'd0) begin
                    for(int m=1;m<=8;m++)
                        if(delta_sub[14:0]>=15'(STEP_MIN*m) && delta_sub[14:0]<=15'(STEP_MAX*m)) steps=4'(m);
                end
                advanced_slot={1'b0,previous_slot}+{6'd0,steps};
                mapping_slot=steps==0 ? 9'd0 : advanced_slot>511 ? 9'd511 : advanced_slot[8:0];
                mapping_known=selected_known && steps!=0 && advanced_slot<=MAX_SLOT;
            end else if(!have_previous || !previous_selected || previous_field!=selected_start) begin
                if (PAL_MODE) begin
                    // ITU-R BT.1700 625/50 PAL alignment (2560 == 5 << 9, 5120 == 20 << 8, 6400 == 25 << 8):
                    //   selected_parity==1 (ITU Field 1 / Top, spatial_parity==0): HSYNC(slot) = first_eq + (slot + 2.5)*2560
                    //   selected_parity==0 (ITU Field 2 / Bot, spatial_parity==1): HSYNC(slot) = first_eq + (slot + 3.0)*2560
                    // Exact 0-DSP shift-and-div5 replacement for floor(n / 2560) and n % 2560 across all 16-bit delta_sub.
                    logic [7:0] pal_diff8;
                    logic [6:0] pal_hi7;
                    logic [14:0] pal_prod15;
                    logic [4:0] pal_q5;
                    logic [2:0] pal_r5;
                    pal_diff8     = (delta_sub[15:8] >= 8'd25)
                                  ? (delta_sub[15:8] - (selected_parity ? 8'd20 : 8'd25))
                                  : 8'd0;
                    pal_hi7       = pal_diff8[7:1];
                    pal_prod15    = ({1'b0, pal_hi7, 7'd0} + {2'b0, pal_hi7, 6'd0})
                                  + ({5'd0, pal_hi7, 3'd0} + {6'd0, pal_hi7, 2'd0} + {8'd0, pal_hi7});
                    pal_q5        = pal_prod15[14:10];
                    pal_r5        = 3'(pal_hi7 - ({pal_q5, 2'b00} + {2'b00, pal_q5}));
                    anchor_slot   = {4'd0, pal_q5};
                    anchor_rem    = {pal_r5, pal_diff8[0], delta_sub[7:0]};
                    anchor_window = !delta_sub[64] && (delta_sub[15:8] >= 8'd25) &&
                                    (anchor_slot >= 9'd4) && (anchor_slot <= 9'd18) &&
                                    (anchor_rem >= 12'd640) && (anchor_rem <= 12'd1920);
                    mapping_slot  = (delta_sub[64] || delta_sub[63:16] != 48'd0 || delta_sub[15:8] < 8'd25 || delta_sub[15:0] > 16'd55680) ? 9'd511 : anchor_slot;
                    mapping_known = selected_known && !delta_sub[64] && (delta_sub[63:16] == 48'd0 && delta_sub[15:0] <= 16'd55680) && anchor_window;
                end else begin
                    anchor_numerator={1'b0,delta_sub[15:0]}+(selected_parity?17'd0:17'd1271);
                    // Exact floor(n/2542) for every unsigned 17-bit n.
                    anchor_product=anchor_numerator*18'd211201;
                    anchor_slot=9'(anchor_product>>29);
                    anchor_rem=12'(anchor_numerator - (17'(anchor_slot[4:0]) * 17'd2542));
                    anchor_window=(anchor_slot<=9'd16) && (anchor_rem>=12'd635) && (anchor_rem<=12'd1907);
                    mapping_slot=(delta_sub[63:16]!=48'd0 || delta_sub[15:0]>16'd43863) ? 9'd511 : anchor_slot;
                    mapping_known=selected_known && (delta_sub[63:16]==48'd0 && delta_sub[15:0]<=16'd43863) && anchor_window;
                end
            end
        end
        current_consistent=in_pixel==expected_pixel && in_line_index==line_index
            && in_burst_state==line_state && in_discontinuous==line_gap && in_reference_reset==line_restart && in_slope==line_slope;
        finished_good=line_good && in_good && current_consistent;
    end
    always_ff @(posedge clk) begin
        meta_valid<=0; meta_aborted<=0;
        if(reset) begin
            have_new<=0; have_old<=0; new_start<=0; old_start<=0;
            new_parity<=0; old_parity<=0; new_known<=0; old_known<=0;
            line_selected<=0; previous_selected<=0; line_consistent<=0;
            active<=0; line_good<=0; line_known<=0; line_parity<=0; line_gap<=0; line_restart<=0;
            line_state<=0; line_index<=0; line_field<=0; line_slot<=0; expected_pixel<=0;
            have_previous<=0; previous_known<=0; previous_good<=0; previous_measured<=0;
            line_slope<=0; previous_slope<=0;
            previous_index<=0; previous_field<=0; previous_slot<=0;
            meta_field_known<=0; meta_line_good<=0; meta_pair_allowed<=0; meta_parity<=0;
            meta_slot<=0;
        end else begin
            if(field_valid) begin
                have_old<=have_new; old_start<=new_start; old_parity<=new_parity; old_known<=new_known;
                have_new<=1; new_start<=field_start; new_parity<=field_parity; new_known<=parity_known;
            end
            // Preserve retrospective field history and slot mapping on cancellation.
            // An incomplete line is aborted; neither it nor the previous line may pair.
            if(in_cancel) begin
                meta_aborted<=active; active<=0; previous_good<=0; previous_measured<=0; previous_slope<=0;
            end else if(in_strobe) begin
                if(in_pixel==0) begin
                    if(active) begin meta_aborted<=1; previous_good<=0; end
                    line_selected<=selected; line_consistent<=1;
                    active<=1; line_good<=in_good; line_known<=mapping_known;
                    line_slope<=in_slope;
                    line_index<=in_line_index; line_field<=selected_start; line_slot<=mapping_slot;
                    line_parity<=spatial_parity; line_gap<=in_discontinuous;
                    line_restart<=in_reference_reset; line_state<=in_burst_state; expected_pixel<=1;
                end else if(active) begin
                    line_consistent<=line_consistent && current_consistent;
                    line_good<=finished_good; expected_pixel<=in_pixel+10'd1;
                    if(in_pixel==LAST_PIXEL) begin
                        active<=0; meta_valid<=1;
                        meta_slot<=line_slot; meta_parity<=line_parity;
                        meta_field_known<=line_known && line_consistent && current_consistent; meta_line_good<=finished_good;
                        meta_pair_allowed<=line_known && finished_good && line_state==2 && !line_gap && !line_restart
                            && have_previous && previous_known && previous_good && previous_measured && line_slope && previous_slope
                            && previous_field==line_field && {1'b0,line_slot}=={1'b0,previous_slot}+10'd1;
                        have_previous<=1; previous_selected<=line_selected; previous_known<=line_known && line_consistent && current_consistent; previous_good<=finished_good;
                        previous_measured<=line_state==2; previous_index<=line_index;
                        previous_slope<=line_slope;
                        previous_field<=line_field; previous_slot<=line_slot;
                    end
                end else begin meta_aborted<=1; previous_good<=0; end
            end
        end
    end
endmodule
