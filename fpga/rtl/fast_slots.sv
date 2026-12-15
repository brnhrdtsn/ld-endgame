// The clocks are phase-aligned outputs of the same 1:3 PLL. Slot 0 is
// sampled on the first fast edge following each core rising edge.
module fast_slots(input wire clk, fast_clk, output wire [1:0] slot);
    logic marker = 0, seen = 0, second = 0;
    always_ff @(posedge clk) marker <= !marker;
    always_ff @(posedge fast_clk) begin
        seen <= marker;
        second <= marker != seen;
    end
    assign slot = marker != seen ? 2'd0 : second ? 2'd1 : 2'd2;
endmodule
