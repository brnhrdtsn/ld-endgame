// Shared once-per-line unsigned restoring divider.
// Merges 36-bit shifting dividend into quotient shift register (-36 FFs, bit-exact).
module ntsc_setup_divider #(
    parameter integer NUM_BITS = 36,
    parameter integer DEN_BITS = 24
)(
    input logic clk,reset,start,
    input logic [NUM_BITS-1:0] numerator, input logic [DEN_BITS-1:0] denominator,
    output logic done, output logic [NUM_BITS-1:0] quotient, output logic [DEN_BITS-1:0] remainder
);
    logic busy;
    logic [DEN_BITS-1:0] divisor;
    logic [5:0] count;
    wire [DEN_BITS:0] trial = {remainder, quotient[NUM_BITS-1]};
    wire take = trial >= {1'b0, divisor};
    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            busy <= 1'b0; divisor <= DEN_BITS'(1); count <= 6'd0; quotient <= '0; remainder <= '0;
        end else if (start && !busy) begin
            busy <= 1'b1; divisor <= denominator; quotient <= numerator; remainder <= '0; count <= 6'(NUM_BITS);
        end else if (busy) begin
            quotient <= {quotient[NUM_BITS-2:0], take};
            remainder <= DEN_BITS'(take ? (trial - {1'b0, divisor}) : trial);
            count <= count - 6'd1;
            if (count == 6'd1) begin busy <= 1'b0; done <= 1'b1; end
        end
    end
endmodule
