// One sample per enabled clock. Each signed 28-bit value is exactly
// 2 * signed(value[27:1]) + value[0]. The high parts fit the 27x27 DSPs.
module ntsc_fm_iir_section #(
    parameter signed [18:0] B0=19'sd26495, A1=19'sd37127, A2=-19'sd62218,
    parameter bit MIDDLE_RESIDUAL=1,
    parameter signed [18:0] B0_WB=19'sd12871, A1_WB=-19'sd100524, A2_WB=19'sd20936,
    parameter bit MIDDLE_RESIDUAL_WB=0
)(
    input wire clk, reset, en, in_valid, in_bad,
    input wire wideband = 1'b0,
    input wire signed [27:0] in_sample,
    output logic out_valid, out_bad,
    output logic signed [27:0] out_sample
);
    localparam logic signed [26:0] B_STD = 27'(B0);
    localparam logic signed [26:0] MIDDLE_STD = 2*B_STD + 27'({1'b0,MIDDLE_RESIDUAL});
    localparam logic signed [26:0] FB1_STD = -27'(A1), FB2_STD = -27'(A2);

    localparam logic signed [26:0] B_WB = 27'(B0_WB);
    localparam logic signed [26:0] MIDDLE_WB = 2*B_WB + 27'({1'b0,MIDDLE_RESIDUAL_WB});
    localparam logic signed [26:0] FB1_WB = -27'(A1_WB), FB2_WB = -27'(A2_WB);

    wire signed [26:0] B         = wideband ? B_WB      : B_STD;
    wire signed [26:0] MIDDLE    = wideband ? MIDDLE_WB : MIDDLE_STD;
    wire signed [26:0] FEEDBACK1 = wideband ? FB1_WB    : FB1_STD;
    wire signed [26:0] FEEDBACK2 = wideband ? FB2_WB    : FB2_STD;

    logic signed [27:0] x1, x2, y2;
    logic [2:0] x_low;
    logic pending, pending_bad;
    wire accept = en && !reset && in_valid;
    // Include the round-to-nearest bias once, before the final arithmetic shift.
    // Separate constant ROMs per mode selected by wideband keep zero runtime multipliers.
    wire signed [26:0] adj_std[32], adj_wb[32];
    for (genvar n=0; n<32; n++) begin: remainder_table
        assign adj_std[n] = 27'sd65536 + ((n&16) ? B_STD : 0) +
            ((n&8) ? MIDDLE_STD : 0) + ((n&4) ? B_STD : 0) +
            ((n&2) ? FB1_STD : 0) + ((n&1) ? FB2_STD : 0);
        assign adj_wb[n] = 27'sd65536 + ((n&16) ? B_WB : 0) +
            ((n&8) ? MIDDLE_WB : 0) + ((n&4) ? B_WB : 0) +
            ((n&2) ? FB1_WB : 0) + ((n&1) ? FB2_WB : 0);
    end
    wire [4:0] rem_idx = {x_low, out_sample[0], y2[0]};
    wire signed [26:0] adj_sel = wideband ? adj_wb[rem_idx] : adj_std[rem_idx];
    wire signed [26:0] operand[5], coefficient[5];
    assign operand[0]=x2[27:1], operand[1]=x1[27:1], operand[2]=in_sample[27:1];
    assign coefficient[0]=2*B, coefficient[1]=2*MIDDLE, coefficient[2]=2*B;
    assign operand[3]=y2[27:1], coefficient[3]=2*FEEDBACK2;
    assign operand[4]=out_sample[27:1], coefficient[4]=2*FEEDBACK1;

    wire [63:0] chain[6], full_sum;
    assign chain[0]=0;
    for (genvar k=0; k<5; k++) begin: terms
        wire [63:0] result;
        // The feedforward sum is stored in the third DSP's output register.
        // On reset its contents are discarded by the same valid bit as in the release.
        tennm_mac #(.operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27),
            .signed_max("true"), .signed_may("true"), .result_a_width(64),
            .chain_inout_width(64), .use_chainadder(k==0 ? "false" : "true"),
            .output_clken(k==2 ? "0" : "no_reg")) mac(
            .clk(clk), .clr(2'b00), .ena({2'b0,accept}), .ax(operand[k]), .ay(coefficient[k]),
            .chainin(chain[k]), .chainout(chain[k+1]), .resulta(result));
        if (k==4) assign full_sum=result;
    end

    wire signed [49:0] acc = $signed(full_sum[49:0]) + 50'(adj_sel);
    wire signed [32:0] rounded = acc[49:17];
    wire overflow = rounded[32:27] != {6{rounded[27]}};
    wire signed [27:0] result = overflow ?
        (rounded[32] ? 28'sh8000000 : 28'sh7ffffff) : rounded[27:0];
    always_ff @(posedge clk) begin
        if (reset) begin
            x1<=0; x2<=0; y2<=0; out_sample<=0;
            pending<=0; pending_bad<=0; out_valid<=0; out_bad<=0;
        end else if (en) begin
            pending<=in_valid;
            out_valid<=pending;
            if (in_valid) begin
                x2<=x1; x1<=in_sample; x_low<={in_sample[0],x1[0],x2[0]};
                pending_bad<=in_bad;
            end
            if (pending) begin
                y2<=out_sample;
                out_sample<=result;
                out_bad<=pending_bad || overflow;
            end
        end
    end
endmodule
