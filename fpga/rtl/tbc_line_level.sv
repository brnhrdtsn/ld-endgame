module tbc_line_level #(
    parameter bit PAL_MODE = 1'b0
) (
    input wire clk, reset, capture, sample_good,
    input wire [2:0] write_page, output_page,
    input wire [9:0] x,
    input wire signed [23:0] sample,
    input wire sync_tip_valid = 1'b0,
    input wire sync_tip_good = 1'b0,
    input wire [3:0] sync_tip_idx = 4'd0,
    input wire signed [23:0] sync_tip_sample = 24'sd0,
    input wire launch,
    input wire [8:0] output_slot, probe_slot,
    input wire [2:0] output_field, probe_field,
    input wire probe_complete,
    output logic [2:0] probe_page,
    output logic signed [9:0] correction,
    output logic [8:0] luma_gain_q8
);
    localparam logic [8:0] FIRST_ACT_SLOT = PAL_MODE ? 9'd22  : 9'd21;
    localparam logic [8:0] LAST_ACT_SLOT  = PAL_MODE ? 9'd309 : 9'd260;
    localparam logic [9:0] PORCH_START    = PAL_MODE ? 10'd44 : 10'd116;
    localparam logic [9:0] PORCH_END      = PAL_MODE ? 10'd59 : 10'd131;

    // All stored levels use 1/128 IRE. Sample only the flat sync tip and
    // post-burst porch. One accumulator serves both disjoint windows.
    wire sync_window = !PAL_MODE && (x >= 10'd16 && x < 10'd64);
    wire porch_window = (x >= PORCH_START && x <= PORCH_END);
    wire first_sample = (!PAL_MODE && x == 10'd16) || (x == PORCH_START);
    logic signed [24:0] accumulator;
    wire signed [24:0] total = (first_sample ? 25'sd0 : accumulator) + 25'($signed(sample[23:5]));
    logic window_good;
    logic signed [11:0] sync_triple;
    logic sync_good;
    wire signed [21:0] triple = 22'((total + 25'sd245760) >>> 4);
    wire signed [20:0] porch = 21'(total >>> 4);
    // In PAL_MODE, MAIN starts at MAIN_OFFSET=100 (past HSYNC), so 16 calibrated HSYNC-tip
    // samples arrive on sync_tip_valid right before pixel 0 (-300/700 * 100 = -42.857 IRE -> +87771 offset).
    logic signed [24:0] pal_sync_acc;
    logic               pal_sync_wgood, pal_sync_ok;
    logic signed [10:0] pal_sync_mean_r;
    wire signed [24:0]  pal_sync_tot = ((sync_tip_idx == 4'd0) ? 25'sd0 : pal_sync_acc) + 25'($signed(sync_tip_sample[23:5]));
    wire signed [21:0]  pal_sync_m22 = 22'((pal_sync_tot + 25'sd87779) >>> 4);

    // Approximate 1/3 over the accepted +/-15 IRE range (1365 = sum_{k=0..5} 4^k).
    // 6-cycle serial base-4 shift-add between x==63 and x==131 replaces 5 parallel 25b adders,
    // and MLAB inference on levels[0:5] replaces 138 FFs + 23b 6:1 mux (-95 ALMs).
    logic signed [24:0] norm_acc = 25'sd0;
    logic [2:0] norm_cnt = 3'd0;
    wire signed [10:0] sync_mean = PAL_MODE ? pal_sync_mean_r : (norm_acc[22:12] + $signed({10'd0, norm_acc[11]}));
    wire               eff_sync_good = PAL_MODE ? pal_sync_ok : sync_good;
    (* ramstyle = "M20K, no_rw_check" *) logic [22:0] levels[0:5] = '{default: '0};
    always_ff @(posedge clk) begin
        if (reset) begin
            norm_cnt <= 3'd0;
            pal_sync_ok <= 1'b0;
            pal_sync_wgood <= 1'b0;
            pal_sync_mean_r <= 11'sd0;
        end else begin
            if (PAL_MODE && sync_tip_valid) begin
                pal_sync_acc   <= pal_sync_tot;
                pal_sync_wgood <= ((sync_tip_idx == 4'd0) || pal_sync_wgood) && sync_tip_good;
                if (sync_tip_idx == 4'd15) begin
                    pal_sync_mean_r <= pal_sync_m22[10:0];
                    pal_sync_ok     <= ((sync_tip_idx == 4'd0) || pal_sync_wgood) && sync_tip_good &&
                                       (pal_sync_m22 > -22'sd640) && (pal_sync_m22 < 22'sd640);
                end
            end
            if (!PAL_MODE && capture && x == 10'd63) begin
                norm_acc <= 25'($signed(triple[11:0]));
                norm_cnt <= 3'd5;
            end else if (norm_cnt != 3'd0) begin
                norm_acc <= (norm_acc <<< 2) + 25'(sync_triple);
                norm_cnt <= norm_cnt - 3'd1;
            end
        end
        if (capture && (sync_window || porch_window)) begin
            accumulator <= total;
            window_good <= (first_sample || window_good) && sample_good;
            if (!PAL_MODE && x == 10'd63) begin
                sync_triple <= triple[11:0];
                sync_good <= window_good && sample_good && triple > -1920 && triple < 1920;
            end
            if (x == PORCH_END)
                levels[write_page] <= {eff_sync_good && window_good && sample_good &&
                                       porch > -640 && porch < 640, sync_mean, porch[10:0]};
        end
    end

    function automatic logic [2:0] following(input logic [2:0] p);
        return p == 5 ? 3'd0 : p + 1'b1;
    endfunction
    function automatic logic [2:0] preceding(input logic [2:0] p);
        return p == 0 ? 3'd5 : p - 1'b1;
    endfunction
    function automatic logic signed [9:0] limit_reference(input logic signed [11:0] d);
        if (d > 256) return 10'sd256;
        if (d < -256) return -10'sd256;
        return d[9:0];
    endfunction
    function automatic logic signed [7:0] limit_picture(input logic signed [15:0] d);
        if (d > 96) return 8'sd96;
        if (d < -96) return -8'sd96;
        return d[7:0];
    endfunction
    // Slow bounded 0-IRE black clamp on the field-averaged back porch (1/128 IRE;
    // +/-320 = +/-2.50 IRE). Prevents steady black-pedestal drift across a disc side
    // without introducing line-to-line noise (averaged over >=200 lines & 1/8 field IIR).
    function automatic logic signed [9:0] limit_dc(input logic signed [10:0] d);
        if (d > 11'sd320) return 10'sd320;
        if (d < -11'sd320) return -10'sd320;
        return d[9:0];
    endfunction

    // Visit the three row descriptors during the output row's horizontal
    // blanking. The existing repair store already owns the lookahead pages.
    typedef enum logic [3:0] {IDLE, FETCH, DIFFERENCE, WEIGHT, COMBINE,
        FINALIZE, DIV_START, DIV_STEP, STORE_MEAN} state_t;
    state_t state;
    logic [1:0] index;
    logic [8:0] wanted_slot;
    logic [2:0] field_id;
    logic row_good, all_good, field_open, have_baseline, finished_field;
    logic [2:0] miss_fields;
    logic [8:0] last_slot;
    logic [8:0] count;
    logic signed [10:0] sync_ref, porch_ref, row_sync, row_porch;
    logic signed [19:0] sync_sum, porch_sum;
    logic signed [9:0] ds, dp;
    logic signed [13:0] weighted;
    logic signed [15:0] blend;
    wire is_boundary = output_slot == FIRST_ACT_SLOT || output_slot == LAST_ACT_SLOT;
    // Centered [y-1, y, y+1] with [1, 2, 1]/4 for interior lines 22..259,
    // and symmetric 2-line [1, 1]/2 for boundary lines 21 and 260.
    // index 0 always visits output_slot (y) so the field mean sums all rows 21..260.
    wire signed [15:0] contribution = (index == 2'd0 && !is_boundary) ?
        (16'(weighted) <<< 1) : 16'(weighted);
    wire signed [15:0] blended = blend + contribution;
    wire signed [15:0] rounded = is_boundary ?
        (blended + 16'sd8) >>> 4 : (blended + 16'sd16) >>> 5;
    wire signed [9:0] ac_corr = all_good && have_baseline ? 10'(limit_picture(rounded)) : 10'sd0;
    wire signed [9:0] dc_corr = have_baseline ? limit_dc(porch_ref) : 10'sd0;

    // One bit-serial divider calculates both field means during the last
    // row. It is idle throughout the rest of the field.
    logic porch_pass, negative;
    logic [19:0] quotient;
    logic [8:0] remainder;
    logic [4:0] bits_left;
    wire signed [19:0] numerator = porch_pass ? porch_sum : sync_sum;
    wire [9:0] dividend = {remainder,quotient[19]};
    wire take_bit = dividend >= {1'b0,count};
    wire signed [11:0] mean = negative ? -12'(quotient[10:0]) : 12'(quotient[10:0]);
    wire signed [11:0] old_mean = porch_pass ? 12'(porch_ref) : 12'(sync_ref);
    wire signed [11:0] new_mean = have_baseline ?
        old_mean + ((mean-old_mean+12'sd4) >>> 3) : mean;
    wire signed [11:0] span_err_raw = new_mean - 12'(sync_ref);
    wire signed [11:0] span_err_eff = PAL_MODE ? (span_err_raw - (span_err_raw >>> 4)) : span_err_raw;
    // Field-averaged sync-span AGC LUT: err = porch_ref - sync_ref (1/128 IRE,
    // nominal 0 = 40.00 IRE sync-to-blanking span). Maps err in [-512..+511]
    // ([36.0..44.0 IRE]) to Q8 gain round(256 * 5120 / (5120 + err)) in [233..284].
    function automatic logic [8:0] luma_gain_lut(input logic signed [11:0] err);
        logic signed [11:0] shifted;
        logic [5:0] idx;
        shifted = (err + 12'sd520) >>> 4;
        if (shifted <= 12'sd0) idx = 6'd0;
        else if (shifted >= 12'sd63) idx = 6'd63;
        else idx = shifted[5:0];
        case (idx)
            6'd0:  luma_gain_lut = 9'd284; 6'd1:  luma_gain_lut = 9'd283;
            6'd2:  luma_gain_lut = 9'd282; 6'd3:  luma_gain_lut = 9'd282;
            6'd4:  luma_gain_lut = 9'd281; 6'd5:  luma_gain_lut = 9'd280;
            6'd6:  luma_gain_lut = 9'd279; 6'd7:  luma_gain_lut = 9'd278;
            6'd8:  luma_gain_lut = 9'd277; 6'd9:  luma_gain_lut = 9'd276;
            6'd10: luma_gain_lut = 9'd275; 6'd11: luma_gain_lut = 9'd274;
            6'd12: luma_gain_lut = 9'd273; 6'd13: luma_gain_lut = 9'd272;
            6'd14: luma_gain_lut = 9'd271; 6'd15: luma_gain_lut = 9'd270;
            6'd16: luma_gain_lut = 9'd269; 6'd17: luma_gain_lut = 9'd269;
            6'd18: luma_gain_lut = 9'd268; 6'd19: luma_gain_lut = 9'd267;
            6'd20: luma_gain_lut = 9'd266; 6'd21: luma_gain_lut = 9'd265;
            6'd22: luma_gain_lut = 9'd264; 6'd23: luma_gain_lut = 9'd263;
            6'd24: luma_gain_lut = 9'd263; 6'd25: luma_gain_lut = 9'd262;
            6'd26: luma_gain_lut = 9'd261; 6'd27: luma_gain_lut = 9'd260;
            6'd28: luma_gain_lut = 9'd259; 6'd29: luma_gain_lut = 9'd258;
            6'd30: luma_gain_lut = 9'd258; 6'd31: luma_gain_lut = 9'd257;
            6'd32: luma_gain_lut = 9'd256; 6'd33: luma_gain_lut = 9'd255;
            6'd34: luma_gain_lut = 9'd254; 6'd35: luma_gain_lut = 9'd254;
            6'd36: luma_gain_lut = 9'd253; 6'd37: luma_gain_lut = 9'd252;
            6'd38: luma_gain_lut = 9'd251; 6'd39: luma_gain_lut = 9'd251;
            6'd40: luma_gain_lut = 9'd250; 6'd41: luma_gain_lut = 9'd249;
            6'd42: luma_gain_lut = 9'd248; 6'd43: luma_gain_lut = 9'd247;
            6'd44: luma_gain_lut = 9'd247; 6'd45: luma_gain_lut = 9'd246;
            6'd46: luma_gain_lut = 9'd245; 6'd47: luma_gain_lut = 9'd245;
            6'd48: luma_gain_lut = 9'd244; 6'd49: luma_gain_lut = 9'd243;
            6'd50: luma_gain_lut = 9'd242; 6'd51: luma_gain_lut = 9'd242;
            6'd52: luma_gain_lut = 9'd241; 6'd53: luma_gain_lut = 9'd240;
            6'd54: luma_gain_lut = 9'd240; 6'd55: luma_gain_lut = 9'd239;
            6'd56: luma_gain_lut = 9'd238; 6'd57: luma_gain_lut = 9'd237;
            6'd58: luma_gain_lut = 9'd237; 6'd59: luma_gain_lut = 9'd236;
            6'd60: luma_gain_lut = 9'd235; 6'd61: luma_gain_lut = 9'd235;
            6'd62: luma_gain_lut = 9'd234; default: luma_gain_lut = 9'd233;
        endcase
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            correction <= 0;
            luma_gain_q8 <= 9'd256;
            have_baseline <= 0;
            field_open <= 0;
            finished_field <= 0;
            miss_fields <= 3'd0;
        end else case (state)
            IDLE: if (launch) begin
                correction <= 0;
                if (output_slot >= FIRST_ACT_SLOT && output_slot <= LAST_ACT_SLOT &&
                    (output_slot == FIRST_ACT_SLOT || !field_open || output_field != field_id || output_slot <= last_slot)) begin
                    field_open <= 1;
                    if (!finished_field) begin
                        if (miss_fields >= 3'd3) begin
                            have_baseline <= 0;
                            luma_gain_q8 <= 9'd256;
                        end else begin
                            miss_fields <= miss_fields + 3'd1;
                        end
                    end
                    finished_field <= 0;
                    field_id <= output_field;
                    count <= 0;
                    sync_sum <= 0;
                    porch_sum <= 0;
                    index <= 0;
                    all_good <= 1;
                    blend <= 0;
                    wanted_slot <= output_slot;
                    last_slot <= output_slot;
                    probe_page <= output_page;
                    state <= FETCH;
                end else if (field_open && output_field == field_id &&
                    output_slot > last_slot && output_slot <= LAST_ACT_SLOT) begin
                    index <= 0;
                    all_good <= 1;
                    blend <= 0;
                    wanted_slot <= output_slot;
                    last_slot <= output_slot;
                    probe_page <= output_page;
                    state <= FETCH;
                end else if (field_open) begin
                    field_open <= 0;
                end
            end
            FETCH: begin
                {row_good,row_sync,row_porch} <= levels[probe_page];
                all_good <= all_good && probe_complete && probe_field == field_id && probe_slot == wanted_slot;
                state <= DIFFERENCE;
            end
            DIFFERENCE: begin
                ds <= limit_reference(12'(row_sync)-12'(sync_ref));
                dp <= limit_reference(12'(row_porch)-12'(porch_ref));
                all_good <= all_good && row_good;
                if (index == 0 && row_good && all_good) begin
                    count <= count + 1'b1;
                    sync_sum <= sync_sum + 20'(row_sync);
                    porch_sum <= porch_sum + 20'(row_porch);
                end
                state <= WEIGHT;
            end
            WEIGHT: begin
                weighted <= (14'(ds) <<< 3) - 14'(ds) + 14'(dp);
                state <= COMBINE;
            end
            COMBINE: begin
                if (index == 2'd2 || (index == 2'd1 && is_boundary)) begin
                    correction <= ac_corr + dc_corr;
                    if (output_slot == LAST_ACT_SLOT) begin
                        field_open <= 0;
                        state <= FINALIZE;
                    end else begin
                        state <= IDLE;
                    end
                end else begin
                    blend <= blended;
                    if (index == 2'd0) begin
                        if (output_slot == FIRST_ACT_SLOT) begin
                            probe_page <= following(output_page);
                            wanted_slot <= output_slot + 9'd1;
                        end else begin
                            probe_page <= preceding(output_page);
                            wanted_slot <= output_slot - 9'd1;
                        end
                    end else begin
                        probe_page <= following(output_page);
                        wanted_slot <= output_slot + 9'd1;
                    end
                    index <= index + 2'd1;
                    state <= FETCH;
                end
            end
            FINALIZE: begin
                porch_pass <= 0;
                if (count >= 200) state <= DIV_START;
                else begin
                    if (miss_fields >= 3'd3) begin
                        have_baseline <= 0;
                        luma_gain_q8 <= 9'd256;
                    end else begin
                        miss_fields <= miss_fields + 3'd1;
                    end
                    finished_field <= 1;
                    state <= IDLE;
                end
            end
            DIV_START: begin
                negative <= numerator[19];
                quotient <= numerator[19] ? -numerator : numerator;
                bits_left <= 20;
                remainder <= 0;
                state <= DIV_STEP;
            end
            DIV_STEP: begin
                remainder <= take_bit ? 9'(dividend-{1'b0,count}) : dividend[8:0];
                quotient <= {quotient[18:0],take_bit};
                bits_left <= bits_left - 1'b1;
                if (bits_left == 1) state <= STORE_MEAN;
            end
            STORE_MEAN: if (porch_pass) begin
                porch_ref <= new_mean[10:0];
                luma_gain_q8 <= luma_gain_lut(span_err_eff);
                have_baseline <= 1;
                finished_field <= 1;
                miss_fields <= 3'd0;
                state <= IDLE;
            end else begin
                sync_ref <= new_mean[10:0];
                porch_pass <= 1;
                state <= DIV_START;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
