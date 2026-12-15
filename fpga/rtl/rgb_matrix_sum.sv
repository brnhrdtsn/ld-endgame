// One channel of the two-stage YIQ->RGB matrix. All three channels sum
// I, Q, and luma Y through a 3-DSP native chain with exact 2^19 rounding bias.
module rgb_matrix_sum(
    input wire clk, enable, setup_75,
    input wire signed [26:0] y, i_sample, q_sample,
    input wire signed [26:0] i_coeff, q_coeff,
    output wire signed [39:0] rounded
);
    localparam int TERMS = 3;
    wire [63:0] chain[0:TERMS];
    wire signed [63:0] total;
    assign chain[0] = 0;
    for (genvar k=0; k<TERMS; k++) begin: terms
        wire signed [26:0] sample, coeff;
        if (k==0) begin
            assign sample = i_sample;
            assign coeff = i_coeff;
        end else if (k==1) begin
            assign sample = q_sample;
            assign coeff = q_coeff;
        end else begin
            assign sample = y;
            assign coeff = setup_75 ? 27'sd181375 : 27'sd167772;
        end
        // The first product is registered at its output. Later terms capture
        // operands on that same edge, so all terms belong to the same pixel.
        wire [63:0] result;
        tennm_mac #(.operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27),
            .signed_max("true"), .signed_may("true"), .result_a_width(64),
            .chain_inout_width(64), .use_chainadder(k==0 ? "false" : "true"),
            .load_const_value(k==0 ? 19 : 0),
            .ax_clken(k==0 ? "no_reg" : "0"), .ay_scan_in_clken(k==0 ? "no_reg" : "0"),
            .output_clken(k==0 ? "0" : "no_reg")) mac(
            .clk(clk), .clr(2'b00), .ena({2'b00,enable}), .ax(sample), .ay(coeff),
            .loadconst(k==0), .accumulate(1'b0),
            .chainin(chain[k]), .chainout(chain[k+1]), .resulta(result));
        if (k==TERMS-1) assign total = $signed(result);
    end
    // The head includes the 2^19 bias. The largest sum of coefficient
    // magnitudes is 690296 (blue, setup_75). Even at the signed 27-bit
    // endpoints, the biased sum fits signed 47 bits, and the shifted value fits 27.
    assign rounded = 40'($signed(total[46:20]));
endmodule
