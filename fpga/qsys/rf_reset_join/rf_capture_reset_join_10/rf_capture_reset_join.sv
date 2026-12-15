// Both DMA paths must acknowledge before HPS may reset their shared bridge.
// A missing/stopped-clock participant never becomes a successful timeout.
module rf_capture_reset_join(
    input wire clk, reset, request_n, audio_ack_n, capture_ack_n,
    (* preserve *) output logic ack_n,
    output wire audio_request_n, capture_request_n
);
    (* async_reg="true", preserve,
       altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] ack_meta, ack_sync;
    (* async_reg="true", preserve,
       altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic request_meta, request_sync;
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            ack_meta <= 2'b11;
            ack_sync <= 2'b11;
            request_meta <= 1'b1;
            request_sync <= 1'b1;
        end else begin
            ack_meta <= {capture_ack_n, audio_ack_n};
            ack_sync <= ack_meta;
            request_meta <= request_n;
            request_sync <= request_meta;
        end
    end
    // Drive the hard asynchronous HPS input directly from a single register.
    always_ff @(posedge clk or posedge reset) begin
        if (reset)
            ack_n <= 1'b1;
        else
            ack_n <= request_sync || (|ack_sync);
    end
    assign audio_request_n=request_n;
    assign capture_request_n=request_n;
endmodule
