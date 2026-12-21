// Indexed external RF capture with the existing write-burst reset quarantine.
module rf_continuous_split #(parameter integer TRANSPORT_DEPTH=2048) (
    input logic clk, dma_clk, reset, request_n, hps_reset,
    input wire sample_valid,source_ok,source_fault,
    input wire [9:0] sample_data,input wire [63:0] sample_index,
    output wire reset_ack_n, stopped, recorder_reset, bridge_reset, dma_bridge_reset,
    output logic bridge_fault,
    output logic read_observation,
    input logic [6:0] csr_address, input logic csr_read, csr_write,
    input logic [31:0] csr_writedata, input logic [3:0] csr_byteenable,
    output wire [31:0] csr_readdata, output wire csr_waitrequest, irq,
    output wire capturing, active, session_done,
    output wire [63:0] samples_seen,samples_dropped,
    output wire [31:0] awaddr, output wire [7:0] awlen,
    output wire [2:0] awsize, output wire [1:0] awburst,
    output wire [4:0] awid, output wire [3:0] awcache, awqos,
    output wire [2:0] awprot, output wire awlock,
    output wire [7:0] awuser,wuser,
    output wire awvalid, input logic awready,
    output wire [255:0] wdata, output wire [31:0] wstrb,
    output wire wlast,wvalid, input logic wready,
    input logic [4:0] bid, input logic [1:0] bresp,
    input logic bvalid, output wire bready,
    output wire [31:0] araddr, output wire [7:0] arlen, aruser,
    output wire [2:0] arsize, arprot, output wire [1:0] arburst,
    output wire [4:0] arid, output wire [3:0] arcache, arqos,
    output wire arlock, arvalid, input wire arready,
    input wire [255:0] rdata, input wire [4:0] rid,
    input wire [1:0] rresp, input wire rlast, rvalid, output wire rready
);
    assign araddr=0, arlen=0, aruser=0, arsize=3'd5, arprot=3'd2;
    assign arburst=2'b01, arid=0, arcache=0, arqos=0, arlock=0;
    assign arvalid=1'b0, rready=1'b1;
    // No AR transactions are issued. Any RVALID is unexpected.
    wire dma_cold_reset;
    reset_sync cold_release(.clk(dma_clk),.async_reset(reset),.reset(dma_cold_reset));
    reset_sync bridge_release(.clk(clk),.async_reset(reset || hps_reset),.reset(bridge_reset));
    reset_sync dma_bridge_release(.clk(dma_clk),.async_reset(reset || hps_reset),.reset(dma_bridge_reset));
    always_ff @(posedge dma_clk)
        if (dma_cold_reset) read_observation <= 0;
        else if (rvalid) read_observation <= 1;
    logic bridge_started, bridge_lost;
    wire unexpected_reset=bridge_started && dma_bridge_reset && !bridge_lost && reset_ack_n;
    always_ff @(posedge dma_clk) begin
        if(dma_cold_reset) begin bridge_started<=0; bridge_lost<=0; bridge_fault<=0; end
        else begin
            if(!dma_bridge_reset) bridge_started<=1;
            if(bridge_started && dma_bridge_reset) bridge_lost<=1;
            if(unexpected_reset) bridge_fault<=1;
        end
    end
    wire source_awvalid, source_wvalid, source_bready, permit;
    wire guard_stopped, guard_reset;
    wire bus_live=!dma_bridge_reset && !bridge_lost;
    wire source_awready=awready && permit && bus_live;
    wire source_wready=wready && permit && bus_live;
    wire source_bvalid=bvalid && permit && bus_live;
    assign stopped=guard_stopped || bridge_lost;
    wire dma_reset = guard_reset || dma_bridge_reset || bridge_lost;
    reset_sync capture_release(.clk(clk),.async_reset(dma_reset),.reset(recorder_reset));
    wire capture_blocked;
    reset_sync csr_release(.clk(clk),.async_reset(stopped || dma_reset),.reset(capture_blocked));
    wire [31:0] core_readdata;
    wire core_waitrequest, core_irq;
    wire gated_read=csr_read && !capture_blocked;
    // Close the boot-only recovery window before either START or SUBMIT
    // reaches the dispatcher. A descriptor may be pending without AXI VALID.
    wire first_use = csr_write && !csr_read && csr_address==0 && csr_byteenable[0] &&
                     (csr_writedata[0] || csr_writedata[2]);
    logic arm_request;
    (* async_reg="true", preserve,
       altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic arm_meta, arm_sync, armed_meta, armed_sync;
    always_ff @(posedge clk) begin
        if (reset) arm_request <= 0;
        else if (first_use && !capture_blocked) arm_request <= 1;
        armed_meta <= arm_sync;
        armed_sync <= armed_meta;
    end
    always_ff @(posedge dma_clk or posedge dma_cold_reset) begin
        if (dma_cold_reset) begin arm_meta <= 0; arm_sync <= 0; end
        else begin arm_meta <= arm_request; arm_sync <= arm_meta; end
    end
    wire arm_wait = first_use && !armed_sync;
    wire gated_write=csr_write && !capture_blocked && !arm_wait;
    assign awvalid=source_awvalid && permit && bus_live;
    assign wvalid=source_wvalid && permit && bus_live;
    assign bready=source_bready && permit && bus_live;
    // Independent sticky levels from the 100 MHz DMA domain. Allow two CSR
    // clocks for a transition to settle before interpreting the cause bits.
    (* async_reg="true", preserve,
       altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] cause_meta, cause_sync;
    always_ff @(posedge clk) begin
        cause_meta <= {bridge_fault, bridge_lost, guard_stopped};
        cause_sync <= cause_meta;
    end
    // The front end always decodes its constant ID and version, even in reset.
    wire identity_word = csr_address == 7'h40 || csr_address == 7'h44;
    assign csr_readdata = csr_address == 7'h28 ? {28'd0, cause_sync, capture_blocked} :
                          (!capture_blocked || identity_word) ? core_readdata : 32'd0;
    assign csr_waitrequest=!capture_blocked && (core_waitrequest || arm_wait);
    assign irq=core_irq && !capture_blocked;
    rf_hps_quiesce guard(.clk(dma_clk),.cold_reset(dma_cold_reset),.request_n(request_n),
        .recover_unused(!arm_sync && bus_live),
        .force_stop(bridge_lost),.abort_epoch(bridge_fault || unexpected_reset),
        .source_awvalid(source_awvalid),.source_wvalid(source_wvalid),
        .awready(source_awready),.wready(source_wready),.wlast(wlast),.bvalid(source_bvalid),
        .bid(bid),
        .source_bready(source_bready),.permit(permit),.stopped(guard_stopped),
        .reset_ack_n(reset_ack_n),.recorder_reset(guard_reset));
    wire cmd_valid,cmd_ready,completion_valid,completion_ready,fault,tv,tr,finish;
    wire [31:0] cmd_address,cmd_words,cmd_tag,completion_tag,completion_words;
    wire [1:0] completion_error;
    wire [63:0] tw;
    rf_indexed_frontend #(.TRANSPORT_DEPTH(TRANSPORT_DEPTH)) frontend(.*,
        .origin_valid(),.origin(),.index_fault(),.index_fault_code(),
        .reset(recorder_reset),.csr_read(gated_read),.csr_write(gated_write),
        .csr_readdata(core_readdata),.csr_waitrequest(core_waitrequest),.irq(core_irq));

    // Each command precedes its words in this FIFO. END closes only a short
    // descriptor. A full descriptor completes from its word count alone.
    localparam [1:0] COMMAND=0, DATA=1, END_DESCRIPTOR=2;
    wire forward_ready, forward_valid, take;
    wire [65:0] head;
    logic busy, sending;
    logic [31:0] remaining, tag;
    wire ack_available;
    wire [31:0] reply_words;
    wire [1:0] reply_error;
    logic held_valid;
    logic [31:0] held_tag, held_words;
    logic [1:0] held_error;
    // Leave the second result in the existing response FIFO until the first
    // is acknowledged. Its tag stays in 'tag' while the dispatcher is busy.
    wire retire_reply=ack_available && (!held_valid || completion_ready);
    assign cmd_ready=!recorder_reset && !busy && !fault && forward_ready;
    assign tr=sending && forward_ready && !recorder_reset && !ack_available;
    wire send_command=cmd_valid && cmd_ready;
    wire send_word=tv && tr;
    wire send_end=sending && !tv && finish && forward_ready && !ack_available;
    always_ff @(posedge clk) begin
        if(recorder_reset) begin
            busy<=0; sending<=0; remaining<=0; tag<=0;
        end else if(send_command) begin
            busy<=1; sending<=cmd_words!=0; remaining<=cmd_words; tag<=cmd_tag;
        end else if(ack_available) begin
            sending<=0;
            if(retire_reply) busy<=0;
        end else if(send_word) begin
            remaining<=remaining-1'b1;
            if(remaining==1) sending<=0;
        end else if(send_end) sending<=0;
    end
    // Two-beat 16x34 CDC request FIFO (1 M20K instead of 2 M20Ks, DEPTH=16 preserved).
    wire req_fifo_ready, req_fifo_avail;
    wire [33:0] req_q;
    logic tx_hi_pend, tx_kind1;
    logic [31:0] tx_hi32;
    assign forward_ready = !tx_hi_pend && req_fifo_ready;
    wire [65:0] req_full = send_command ? {COMMAND,cmd_address,cmd_words} :
                           send_end     ? {END_DESCRIPTOR,64'd0} : {DATA,tw};
    wire req_push_lo = send_command || send_word || send_end;
    wire [33:0] req_in = tx_hi_pend ? {1'b1, tx_kind1, tx_hi32} : {1'b0, req_full[64], req_full[31:0]};
    always_ff @(posedge clk) begin
        if (recorder_reset) begin
            tx_hi_pend <= 1'b0; tx_kind1 <= 1'b0; tx_hi32 <= 32'd0;
        end else if (!tx_hi_pend && req_push_lo) begin
            tx_hi_pend <= 1'b1; tx_kind1 <= req_full[65]; tx_hi32 <= req_full[63:32];
        end else if (tx_hi_pend && req_fifo_ready) begin
            tx_hi_pend <= 1'b0;
        end
    end
    logic rx_have_lo, rx_kind0;
    logic [31:0] rx_lo32;
    wire pop_req_lo = !rx_have_lo && req_fifo_avail;
    wire pop_req_hi = rx_have_lo && req_fifo_avail && take;
    always_ff @(posedge dma_clk) begin
        if (dma_reset) begin
            rx_have_lo <= 1'b0; rx_kind0 <= 1'b0; rx_lo32 <= 32'd0;
        end else if (pop_req_lo) begin
            rx_have_lo <= 1'b1; rx_kind0 <= req_q[32]; rx_lo32 <= req_q[31:0];
        end else if (pop_req_hi) begin
            rx_have_lo <= 1'b0;
        end
    end
    assign head = {req_q[32], rx_kind0, req_q[31:0], rx_lo32};
    assign forward_valid = rx_have_lo && req_fifo_avail;
    video_cdc_fifo #(.WIDTH(34),.RAM_BLOCK_TYPE("M20K")) requests(.aclr(dma_reset),.wrclk(clk),.rdclk(dma_clk),
        .wrreset(recorder_reset),.rdreset(dma_reset),
        .data(req_in),
        .valid(tx_hi_pend || req_push_lo),.ready(req_fifo_ready),
        .q(req_q),.available(req_fifo_avail),.take(pop_req_lo || pop_req_hi));

    wire writer_cmd_ready,writer_in_ready,writer_complete,reply_ready;
    wire [31:0] writer_words;
    wire [1:0] writer_error;
    wire [1:0] kind=head[65:64];
    assign take=(kind==COMMAND && writer_cmd_ready) ||
                ((kind==DATA || kind==END_DESCRIPTOR) && writer_in_ready);
    rf_dma_writer writer(.clk(dma_clk),.reset(dma_reset),
        .cmd_valid(forward_valid && kind==COMMAND),.cmd_ready(writer_cmd_ready),
        .cmd_address(head[63:32]),.cmd_words(head[31:0]),.cmd_tag(32'd0),
        .in_valid(forward_valid && kind==DATA),.in_ready(writer_in_ready),.in_word(head[63:0]),
        .finish(forward_valid && kind==END_DESCRIPTOR),
        .completion_valid(writer_complete),.completion_ready(reply_ready),
        .completion_tag(),.completion_words(writer_words),.completion_error(writer_error),.fault(),
        .awvalid(source_awvalid),.awready(source_awready),.wvalid(source_wvalid),
        .wready(source_wready),.bvalid(source_bvalid),.bready(source_bready),.*);
    video_cdc_fifo #(.WIDTH(34),.RAM_BLOCK_TYPE("M20K")) responses(.aclr(dma_reset),.wrclk(dma_clk),.rdclk(clk),
        .wrreset(dma_reset),.rdreset(recorder_reset),
        .data({writer_error,writer_words}),.valid(writer_complete),.ready(reply_ready),
        .q({reply_error,reply_words}),.available(ack_available),.take(retire_reply));
    always_ff @(posedge clk) begin
        if(recorder_reset) held_valid<=0;
        else if(retire_reply) held_valid<=1;
        else if(completion_ready) held_valid<=0;
        if(retire_reply) begin
            held_tag<=tag;
            held_words<=reply_words;
            held_error<=reply_error;
        end
    end
    assign completion_valid=held_valid;
    assign completion_tag=held_tag;
    assign completion_words=held_words;
    assign completion_error=held_error;
    logic failed;
    always_ff @(posedge clk)
        if(recorder_reset) failed<=0;
        else if(retire_reply && reply_error!=0) failed<=1;
    assign fault=failed;
endmodule
