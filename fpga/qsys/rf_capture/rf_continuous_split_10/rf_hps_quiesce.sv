// Single-outstanding, write-only AXI burst guard for rf_dma_writer.
// Never withdraw a burst after exposing either VALID to the downstream bus.
// After first use a reset request permanently quarantines this epoch.
module rf_hps_quiesce (
    input logic clk, cold_reset, request_n, force_stop, abort_epoch, recover_unused,
    input logic source_awvalid, source_wvalid,
    input logic awready, wready, wlast, bvalid, source_bready,
    input logic [4:0] bid,
    output logic permit, stopped, reset_ack_n,
    output wire recorder_reset
);
    (* async_reg = "true", preserve,
       altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic request_meta, request_sync;
    logic aw_seen, last_seen, protocol_fault;
    logic [3:0] reset_settle;
    assign recorder_reset = cold_reset || (stopped && !permit);
    // Keep reset out of the synchronizer data path. cold_reset is coordinated
    // configuration reset, with synchronous release in this clock domain.
    always_ff @(posedge clk or posedge cold_reset) begin
        if(cold_reset) begin request_meta<=1; request_sync<=1; end
        else begin request_meta<=request_n; request_sync<=request_meta; end
    end
    always_ff @(posedge clk) begin
        if(cold_reset) begin
            permit<=0; stopped<=0; reset_ack_n<=1;
            aw_seen<=0; last_seen<=0; protocol_fault<=0;
            reset_settle<=0;
        end else begin
            if(!request_sync || force_stop) stopped<=1;
            else if(recover_unused && !permit && !protocol_fault && !abort_epoch)
                stopped<=0;
            if(!permit) begin
                aw_seen<=0; last_seen<=0;
                if(!stopped && !force_stop && !abort_epoch && request_sync && (source_awvalid || source_wvalid))
                    permit<=1;
            end else begin
                if(source_awvalid && awready) aw_seen<=1;
                if(source_wvalid && wready && wlast) last_seen<=1;
                if(bvalid && source_bready) begin
                    if(bid==0 && (aw_seen || (source_awvalid && awready)) &&
                       (last_seen || (source_wvalid && wready && wlast)))
                        permit<=0;
                    else protocol_fault<=1;
                end
            end
            // Settle the local recorder reset. Firmware separately fences and
            // drains the HPS interconnect before asserting bridge reset.
            // No timeout can turn an uncompleted write into a safe reset.
            if(stopped && !permit && !protocol_fault && !request_sync) begin
                if(reset_settle==8) reset_ack_n<=0;
                else reset_settle<=reset_settle+1'b1;
            end else begin
                reset_settle<=0;
                reset_ack_n<=1;
            end
            // Forced bridge reset is not completion. Retain outstanding-write
            // evidence and never acknowledge this damaged epoch.
            if(abort_epoch) begin
                stopped<=1;
                protocol_fault<=1;
                reset_ack_n<=1;
            end
        end
    end
endmodule
