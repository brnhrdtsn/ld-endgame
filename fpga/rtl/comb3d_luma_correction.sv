// Q7 spatial luma comes from the existing three same-parity field caches.
// Their x+1 taps are already present for comb scoring. At phase 3, capture
// the numerator for the next column. All phase advances share the line stall.
// Idea #6 (6T1): smooth 5-bit motion ramp (1.0..3.0 IRE), chroma-free LP
// agreement ramp (doc_ag 1.0..3.0 IRE), and tight amplitude coring on
// |numerator| (|delta_y| 1.5..3.5 IRE) to suppress dark-wall grain/crosstalk
// while keeping static sharp edges crisp and moving edges untouched (0 extra DSPs).
module comb3d_luma_correction (
    input wire clk, reset, feeding, advance,
    input wire [1:0] micro,
    input wire signed [12:0] x,
    input wire signed [19:0] previous_y, current_y, next_y,
    input wire taps_good, active_pixel, doc_veto,
    input wire [12:0] motion, // valid plus capped Q9 motion difference
    input wire agreement_valid,
    input wire [6:0] lp_agreement, // capped Q3 lowpass |lp_p - lp_n| (doc_ag)
    input wire [4:0] read_x,
    output wire signed [4:0] correction
);
    logic signed [21:0] numerator;
    logic valid_taps;
    logic [10:0] weight;
    (* multstyle="dsp" *) logic signed [33:0] product;

    // 5-bit power-of-2 ramps (0..16, shift/subtract only):
    //   motion:       512..1536 Q9 (1.0..3.0 IRE), width 1024
    //   lp_agreement: bit [6] = valid flag, bits [5:0] = 8..24 Q3 (1.0..3.0 IRE), width 16
    //   |numerator|:  768..1792 Q7 (|delta_y| 1.5..3.5 IRE), width 1024
    wire [11:0] m_val = motion[11:0];
    wire [4:0] motion_w5 = (m_val <= 12'd512)  ? 5'd16 :
                           (m_val >= 12'd1536) ? 5'd0  :
                           5'((12'd1568 - m_val) >> 6);
    wire lp_ag_valid = lp_agreement[6];
    wire [5:0] lp_ag_val = lp_agreement[5:0];
    wire [4:0] ag_w5 = !lp_ag_valid        ? 5'd0  :
                       (lp_ag_val <= 6'd8)  ? 5'd16 :
                       (lp_ag_val >= 6'd24) ? 5'd0  :
                       5'(6'd24 - lp_ag_val);
    wire [21:0] abs_num = numerator[21] ? 22'(-numerator) : 22'(numerator);
    wire [4:0] core_w5 = (abs_num <= 22'd768)  ? 5'd16 :
                         (abs_num >= 22'd1792) ? 5'd0  :
                         5'((22'd1824 - abs_num) >> 6);
    wire [8:0] ma_prod = 9'(motion_w5) * 9'(ag_w5);
    wire [4:0] w_ma5 = 5'((ma_prod + 9'd8) >> 4);
    wire [8:0] w_tot9 = 9'(w_ma5) * 9'(core_w5);
    wire [10:0] combined_weight = {w_tot9, 2'b00}; // exact Q10 [0..1024]

    always_ff @(posedge clk) begin
        if (reset) valid_taps <= 0;
        else if (feeding && advance) begin
            case (micro)
                3: begin
                    numerator <= 22'(previous_y) + 22'(next_y) - (22'(current_y) <<< 1);
                    valid_taps <= taps_good;
                end
                0: weight <= active_pixel && !doc_veto && valid_taps && motion[12] && agreement_valid
                             ? combined_weight : 11'd0;
                1: product <= numerator * $signed({1'b0, weight});
                default: ;
            endcase
        end
    end
    // Divide by four for the temporal average, remove ten weight fraction
    // bits and convert Q7 IRE to Q3. Saturate before the narrow DDR encoding.
    wire signed [18:0] rounded = 19'((product + 34'sd32768) >>> 16);
    wire [4:0] limited = rounded > 15 ? 5'd15 : rounded < -16 ? 5'd16 : rounded[4:0];
    wire [4:0] address[0:0], q[0:0];
    assign address[0] = read_x;
    comb3d_ring #(.WIDTH(5)) completed (
        .clk, .write_enable(!reset && advance && feeding && micro == 2 && active_pixel),
        .write_address(x[4:0]), .write_data(limited), .read_address(address), .read_data(q)
    );
    assign correction = $signed(q[0]);
endmodule
