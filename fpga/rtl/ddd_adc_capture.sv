// 80 MHz core -> continuous 40 MHz forwarded ADC clock.
// Delayed capture of the previous ADC word; include board buffer delays.
// Physical input/output delay constraints are REQUIRED.
// No ready input: a live converter cannot be backpressured.
module ddd_adc_capture #(
    parameter integer WARMUP_SAMPLES = 8
) (
    input logic clk80, reset, enable,
    input logic [9:0] adc_data,
    output logic adc_clock,
    output logic sample_valid,
    output logic [9:0] sample_data,
    output logic [63:0] sample_index
);
    localparam integer W = $clog2(WARMUP_SAMPLES + 1);
    logic [W-1:0] warmup;
    logic [63:0] next_index;
    logic clock_divider = 1'b0;
    assign adc_clock = clock_divider;
    // A stream reset/disable must never stop or distort the ADC clock.
    always_ff @(posedge clk80) clock_divider <= ~clock_divider;
    always_ff @(negedge clk80) begin
        sample_valid <= 1'b0;
        if (reset) begin
            warmup <= '0;
            next_index <= '0;
            sample_index <= '0;
            sample_data <= '0;
        end else if (adc_clock) begin
            if (warmup != W'(WARMUP_SAMPLES)) warmup <= warmup + 1'b1;
            else begin
                // Index counts every eligible conversion, even while disabled.
                next_index <= next_index + 1'b1;
                if (enable) begin
                    sample_valid <= 1'b1;
                    sample_data <= adc_data;
                    sample_index <= next_index;
                end
            end
        end
    end
endmodule

