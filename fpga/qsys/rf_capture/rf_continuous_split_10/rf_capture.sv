// Single-clock, non-backpressurable sample input and ready/valid output.
// Every offered sample gets an index, including drops. No data filtering/packing.
// Reset is synchronous and starts a new capture session, discarding queued data.
module rf_capture #(
    parameter integer FIFO_DEPTH = 1024,
    parameter integer INDEX_WIDTH = 64,
    parameter integer STATS_WIDTH = 64
) (
    input logic clk, input logic reset,
    input logic sample_valid, input logic [9:0] sample_data,
    output wire out_valid, input logic out_ready,
    output wire [9:0] out_sample,
    output wire [INDEX_WIDTH-1:0] out_index,
    output logic [$clog2(FIFO_DEPTH+1)-1:0] occupancy,
    output logic [$clog2(FIFO_DEPTH+1)-1:0] high_water,
    output logic [STATS_WIDTH-1:0] samples_seen, samples_accepted,
    output logic [STATS_WIDTH-1:0] samples_dropped, samples_sent,
    output logic loss_sticky, index_wrapped, stats_saturated
);
    localparam integer PTR_WIDTH = FIFO_DEPTH <= 1 ? 1 : $clog2(FIFO_DEPTH);
    localparam integer RECORD_WIDTH = INDEX_WIDTH + 10;
    localparam integer USED_WIDTH = $clog2(FIFO_DEPTH+1);
    logic [RECORD_WIDTH-1:0] memory [0:FIFO_DEPTH-1];
    wire [RECORD_WIDTH-1:0] head;
    logic [RECORD_WIDTH-1:0] ram_head, forwarded_head;
    logic forward_head;
    logic [PTR_WIDTH-1:0] rd_ptr, wr_ptr;
    logic [INDEX_WIDTH-1:0] next_index;
    wire pop = out_valid && out_ready;
    wire push = !reset && sample_valid && ((occupancy < FIFO_DEPTH) || pop);
    wire drop_sample = !reset && sample_valid && !push;
    wire [PTR_WIDTH-1:0] rd_next = pop
        ? ((rd_ptr == PTR_WIDTH'(FIFO_DEPTH-1)) ? '0 : rd_ptr + 1'b1) : rd_ptr;
    wire [RECORD_WIDTH-1:0] incoming = {next_index, sample_data};
    assign out_valid = !reset && occupancy != 0;
    assign {out_index, out_sample} = head;

    // Synchronous memory read with explicit same-address forwarding. In
    // particular, DEPTH=1 supports simultaneous dequeue/enqueue without loss.
    // No reset on storage: only validity/pointers reset. Data when !valid is unspecified.
    always_ff @(posedge clk) begin
        if (push) memory[wr_ptr] <= incoming;
        ram_head <= memory[rd_next];
        forward_head <= push && wr_ptr == rd_next;
        if (push) forwarded_head <= incoming;
    end
    // Keep the RAM read register separate from bypass data for block-RAM inference.
    assign head = forward_head ? forwarded_head : ram_head;

    function automatic [STATS_WIDTH-1:0] increment_saturating(
        input [STATS_WIDTH-1:0] value
    );
        increment_saturating = (&value) ? value : value + 1'b1;
    endfunction

    // All other event counts are bounded by samples_seen. The first
    // overflowing offered sample also marks statistics saturation.
    if (INDEX_WIDTH == STATS_WIDTH) begin : shared_seen_counter
        assign samples_seen = index_wrapped ? '1 : next_index;
    end else begin : separate_seen_counter
        always_ff @(posedge clk)
            if (reset) samples_seen <= '0;
            else if (sample_valid) samples_seen <= increment_saturating(samples_seen);
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            rd_ptr <= '0;
            wr_ptr <= '0;
            next_index <= '0;
            occupancy <= '0;
            high_water <= '0;

            samples_accepted <= '0;
            samples_dropped <= '0;
            samples_sent <= '0;
            loss_sticky <= 1'b0;
            index_wrapped <= 1'b0;
            stats_saturated <= 1'b0;
        end else begin
            if (sample_valid) begin
                next_index <= next_index + 1'b1;
                if (&next_index) index_wrapped <= 1'b1;

                if (&samples_seen) stats_saturated <= 1'b1;
            end
            if (push) begin
                wr_ptr <= wr_ptr == PTR_WIDTH'(FIFO_DEPTH-1) ? '0 : wr_ptr + 1'b1;
                samples_accepted <= increment_saturating(samples_accepted);

            end
            if (pop) begin
                rd_ptr <= rd_next;
                samples_sent <= increment_saturating(samples_sent);

            end
            if (drop_sample) begin
                samples_dropped <= increment_saturating(samples_dropped);
                loss_sticky <= 1'b1;

            end
            case ({push, pop})
                2'b10: begin
                    occupancy <= occupancy + 1'b1;
                    if (occupancy + USED_WIDTH'(1) > high_water)
                        high_water <= occupancy + 1'b1;
                end
                2'b01: occupancy <= occupancy - 1'b1;
                default: ;
            endcase
        end
    end
endmodule
