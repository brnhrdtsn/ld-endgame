// 40 MSPS deemphasis. Static format: PAL=0 NTSC, PAL=1 PAL.
// Samples: signed 24-bit, 12 fractional bits (IRE). Coefficients: signed
// 18-bit, 17 fractional bits. See docs/fpga-deemphasis.md for stream contract.
module video_deemphasis #(
    parameter bit PAL = 1'b0
) (
    input  logic clk,
    input  logic reset,
    input  logic in_valid,
    output logic in_ready,
    input  logic in_good,
    input  logic signed [23:0] in_sample,
    input  logic [63:0] in_index,
    output logic out_valid,
    output logic out_good,
    output logic signed [23:0] out_sample,
    output logic [63:0] out_index,
    output logic out_clipped
, output wire drain_idle
);

    localparam logic signed [17:0] B0 = PAL ? 18'sd35592 : 18'sd52086;
    localparam logic signed [17:0] B1 = PAL ? -18'sd27646 : -18'sd42226;
    localparam logic signed [17:0] C  = PAL ? 18'sd123126 : 18'sd121212;
    localparam logic [7:0] SETTLE = PAL ? 8'd221 : 8'd177;
    logic busy, pending_good;
    logic [63:0] pending_index;
    logic signed [23:0] x_previous, y_previous;
    (* multstyle = "dsp" *) logic signed [41:0] product0, product1, product2;
    logic signed [43:0] accumulator, rounded;
    logic signed [23:0] next_sample;
    logic clipped;
    logic [7:0] settling;

    assign in_ready = !busy && !reset;
    always_comb begin
        accumulator = {{2{product0[41]}}, product0}
                    + {{2{product1[41]}}, product1}
                    + {{2{product2[41]}}, product2};
        // Nearest integer, ties toward positive infinity, including negatives.
        rounded = (accumulator + 44'sd65536) >>> 17;
        clipped = 1'b0;
        if (rounded > 44'sd8388607) begin
            next_sample = 24'sh7fffff;
            clipped = 1'b1;
        end else if (rounded < -44'sd8388608) begin
            next_sample = 24'sh800000;
            clipped = 1'b1;
        end else next_sample = rounded[23:0];
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            busy <= 0;
            pending_good <= 0;
            pending_index <= 0;
            x_previous <= 0;
            y_previous <= 0;
            product0 <= 0;
            product1 <= 0;
            product2 <= 0;
            settling <= SETTLE;
            out_valid <= 0;
            out_good <= 0;
            out_sample <= 0;
            out_index <= 0;
            out_clipped <= 0;
        end else begin
            out_valid <= 0;
            out_good <= 0;
            out_clipped <= 0;
            if (busy) begin
                busy <= 0;
                out_valid <= 1;
                out_index <= pending_index;
                if (pending_good) begin
                    y_previous <= next_sample;
                    out_sample <= next_sample;
                    out_clipped <= clipped;
                    out_good <= (settling == 0) && !clipped;
                    if (settling != 0) settling <= settling - 1'b1;
                end else begin
                    x_previous <= 0;
                    y_previous <= 0;
                    settling <= SETTLE;
                    out_sample <= 0;
                end
            end else if (in_valid) begin
                busy <= 1;
                pending_good <= in_good;
                pending_index <= in_index;
                product0 <= in_sample * B0;
                product1 <= x_previous * B1;
                product2 <= y_previous * C;
                x_previous <= in_sample;
            end
        end
    end
assign drain_idle=!busy&&!out_valid&&!in_valid;
endmodule
