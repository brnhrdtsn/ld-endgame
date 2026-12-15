// Isolated continuous export candidate, not board-bound.
// Source faults drain the DMA; software must reject the entire affected session.
// Same-clock capture/transport/control/DMA integration. No HPS, DDR or CDC IP.
module rf_recording_indexed_dma #(parameter integer TRANSPORT_DEPTH=2048, ALIGN_STOP=1) (
    input logic clk, reset, sample_valid, input logic [9:0] sample_data,
    input wire source_ok,source_fault,input wire [63:0] sample_index,
    output wire origin_valid,output wire [63:0] origin,
    output wire index_fault,output wire [1:0] index_fault_code,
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
    input logic bvalid, output wire bready
);
    wire finish;
    wire cmd_valid,cmd_ready,completion_valid,completion_ready,fault;
    wire [31:0] cmd_address,cmd_words,cmd_tag,completion_tag,completion_words;
    wire [1:0] completion_error;
    wire tv,tr; wire [63:0] tw;
    rf_indexed_frontend #(.TRANSPORT_DEPTH(TRANSPORT_DEPTH),.ALIGN_STOP(ALIGN_STOP)) frontend(.*);
    rf_dma_writer writer(.*,.in_valid(tv),.in_ready(tr),.in_word(tw));
endmodule

// Isolated continuous export candidate, not board-bound.
// Source faults drain the DMA; software must reject the entire affected session.
// Same-clock capture/transport/control/DMA integration. No HPS, DDR or CDC IP.
module rf_indexed_frontend #(parameter integer TRANSPORT_DEPTH=2048, ALIGN_STOP=1) (
    input logic clk, reset, sample_valid, input logic [9:0] sample_data,
    input wire source_ok,source_fault,input wire [63:0] sample_index,
    output wire origin_valid,output wire [63:0] origin,
    output wire index_fault,output wire [1:0] index_fault_code,
    input logic [6:0] csr_address, input logic csr_read, csr_write,
    input logic [31:0] csr_writedata, input logic [3:0] csr_byteenable,
    output wire [31:0] csr_readdata, output wire csr_waitrequest, irq,
    output wire capturing, active, session_done,
    output wire [63:0] samples_seen,samples_dropped,
    output wire cmd_valid, input wire cmd_ready,
    output wire [31:0] cmd_address,cmd_words,cmd_tag,
    input wire completion_valid, output wire completion_ready,
    input wire [31:0] completion_tag,completion_words,
    input wire [1:0] completion_error, input wire fault,
    output wire tv, input wire tr, output wire [63:0] tw, output wire finish
);
    wire capture_start,capture_stop,capture_ready,capture_done;
    wire [63:0] session_id;
    wire pv,pr;
    wire [63:0] pw;
    wire [31:0] control_read;
    wire control_wait,control_irq;
    logic snapshot_error;
    logic [31:0] snap_flags,snap_sequence;
    logic [63:0] snap_session,snap_origin,snap_seen,snap_dropped;
    wire extension=csr_address>=64;
    wire aligned_stop=capture_stop&&(!ALIGN_STOP||samples_seen[1:0]==0);
    rf_dma_control control(.*,.csr_address(csr_address[5:0]),
        .csr_read(csr_read&&!extension),.csr_write(csr_write&&!extension),
        .csr_readdata(control_read),.csr_waitrequest(control_wait),
        .irq(control_irq),.stream_empty(!tv));
    assign csr_waitrequest=control_wait;
    assign irq=control_irq||snapshot_error;
    wire [31:0] live_flags={28'd0,!active&&!cmd_valid&&!completion_valid&&cmd_ready,
                            fault,index_fault,origin_valid};
    assign csr_readdata=!extension ? (control_read|((csr_address==24&&snapshot_error)?32'd32:32'd0)):
        csr_address==64?32'h31454352:csr_address==68?32'h00010000:
        csr_address==76?snap_flags:csr_address==80?snap_session[31:0]:
        csr_address==84?snap_session[63:32]:csr_address==88?snap_origin[31:0]:
        csr_address==92?snap_origin[63:32]:csr_address==96?snap_seen[31:0]:
        csr_address==100?snap_seen[63:32]:csr_address==104?snap_dropped[31:0]:
        csr_address==108?snap_dropped[63:32]:csr_address==112?{30'd0,index_fault_code}:
        csr_address==116?{31'd0,snapshot_error}:csr_address==120?snap_sequence:
        csr_address==124?live_flags:32'd0;
    always_ff @(posedge clk)begin
        if(reset)begin
            snap_flags<=0;snap_sequence<=0;snap_session<=0;snap_origin<=0;
            snap_seen<=0;snap_dropped<=0;snapshot_error<=0;
        end else if(csr_write&&extension)begin
            if(csr_read||csr_address!=72||csr_byteenable!=15||csr_writedata!=1)
                snapshot_error<=1;
            else begin
                snap_flags<=live_flags;snap_sequence<=snap_sequence+1'b1;
                snap_session<=session_id;snap_origin<=origin;
                snap_seen<=samples_seen;snap_dropped<=samples_dropped;
            end
        end
    end
    wire guarded_valid;
    rf_capture_index_guard guard(.clk,.reset,.start(capture_start),.enable(capturing),
        .source_ok,.source_fault,.sample_valid,.sample_index,
        .accepted_valid(guarded_valid),.origin_valid,.origin,
        .fault(index_fault),.fault_code(index_fault_code));
    rf_pipeline pipeline(.clk(clk),.reset(reset),.start(capture_start),.stop(aligned_stop||index_fault),
        .session_id(session_id),.sample_valid(guarded_valid),.sample_data(sample_data),
        .start_ready(capture_ready),.capturing(capturing),.done(capture_done),.busy(),
        .out_valid(pv),.out_ready(pr),.out_word(pw),.samples_seen(samples_seen),
        .samples_dropped(samples_dropped),.samples_accepted(),.samples_sent(),
        .occupancy(),.high_water(),.loss_sticky(),.index_wrapped(),.stats_saturated());
    rf_transport_fifo #(.DEPTH(TRANSPORT_DEPTH)) transport(
        .clk(clk),.reset(reset),.in_valid(pv),.in_ready(pr),.in_word(pw),
        .out_valid(tv),.out_ready(tr),.out_word(tw),.occupancy(),.high_water());
endmodule
