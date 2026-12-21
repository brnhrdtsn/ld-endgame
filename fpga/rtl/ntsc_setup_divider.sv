// Shared once-per-line unsigned restoring divider.
// Merges 36-bit shifting dividend into quotient shift register (-36 FFs, bit-exact).
module ntsc_setup_divider(input logic clk,reset,start,
    input logic [35:0] numerator, input logic [23:0] denominator,
    output logic done, output logic [35:0] quotient, output logic [23:0] remainder);
    logic busy;
    logic [23:0] divisor;
    logic [5:0] count;
    wire [24:0] trial = {remainder, quotient[35]};
    wire take = trial >= {1'b0, divisor};
    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            busy <= 1'b0; divisor <= 24'd1; count <= 6'd0; quotient <= 36'd0; remainder <= 24'd0;
        end else if (start && !busy) begin
            busy <= 1'b1; divisor <= denominator; quotient <= numerator; remainder <= 24'd0; count <= 6'd36;
        end else if (busy) begin
            quotient <= {quotient[34:0], take};
            remainder <= 24'(take ? (trial - {1'b0, divisor}) : trial);
            count <= count - 6'd1;
            if (count == 6'd1) begin busy <= 1'b0; done <= 1'b1; end
        end
    end
endmodule
