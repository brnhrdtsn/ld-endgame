// Asynchronous assertion, two-clock synchronous release. One per clock domain.
module reset_sync(input logic clk, input logic async_reset, output wire reset);
    (* async_reg = "true", preserve,
       altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] release_pipe;
    always_ff @(posedge clk or posedge async_reset) begin
        if (async_reset) release_pipe <= 2'b11;
        else release_pipe <= {release_pipe[0], 1'b0};
    end
    assign reset = release_pipe[1];
endmodule
