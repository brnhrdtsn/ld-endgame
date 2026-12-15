// 32-bit Avalon-MM-style register agent: byte addresses, readLatency=0,
// waitrequestAllowance=0, no bursts. All signals synchronous to clk.
// One queued descriptor plus the writer's one held completion; no local reset CSR.
module rf_dma_control (
    input logic clk, reset,
    input logic [5:0] csr_address, input logic csr_read, csr_write,
    input logic [31:0] csr_writedata, input logic [3:0] csr_byteenable,
    output logic [31:0] csr_readdata, output wire csr_waitrequest,
    input logic capture_ready, capture_done, stream_empty,
    output logic capture_start, capture_stop, output logic [63:0] session_id,
    output wire cmd_valid, input logic cmd_ready,
    output logic [31:0] cmd_address, cmd_words, cmd_tag,
    input logic completion_valid, output wire completion_ready,
    input logic [31:0] completion_tag, completion_words,
    input logic [1:0] completion_error, input logic fault,
    output wire finish, output wire irq,
    output logic active, session_done
);
    logic [31:0] address_stage, words_stage, tag_stage;
    logic [63:0] sid_stage;
    logic pending, ended, csr_error;
    logic [31:0] mask;
    always_comb begin
        for(int b=0;b<4;b++) mask[b*8+:8]={8{csr_byteenable[b]}};
    end
    wire [31:0] action=csr_writedata & mask;
    wire write_access=csr_write && !csr_read && !reset;
    wire can_start=!active && cmd_ready && !completion_valid && capture_ready && !fault;
    assign csr_waitrequest=reset;
    assign finish=!reset && ended && stream_empty;
    assign cmd_valid=!reset && pending && active && cmd_ready && !fault && !(ended && stream_empty);
    assign completion_ready=write_access && csr_address==0 && action==8 && completion_valid;
    assign irq=!reset && (completion_valid || session_done || fault || csr_error);
    always_comb begin
        csr_readdata=0;
        if(csr_read) case(csr_address)
            6'h04: csr_readdata=address_stage;
            6'h08: csr_readdata=words_stage;
            6'h0c: csr_readdata=tag_stage;
            6'h10: csr_readdata=sid_stage[31:0];
            6'h14: csr_readdata=sid_stage[63:32];
            6'h18: csr_readdata={25'b0,can_start,csr_error,session_done,fault,completion_valid,pending,active};
            6'h1c: csr_readdata=completion_valid?completion_tag:0;
            6'h20: csr_readdata=completion_valid?completion_words:0;
            6'h24: csr_readdata=completion_valid?{30'b0,completion_error}:0;
            default: ;
        endcase
    end
    always_ff @(posedge clk) begin
        if(reset) begin
            address_stage<=0; words_stage<=0; tag_stage<=0; sid_stage<=0;
            cmd_address<=0; cmd_words<=0; cmd_tag<=0; session_id<=0;
            pending<=0; ended<=0; csr_error<=0; active<=0; session_done<=0;
            capture_start<=0; capture_stop<=0;
        end else begin
            capture_start<=0;
            if(cmd_valid && cmd_ready) pending<=0;
            if(active && capture_done) ended<=1;
            if(active && ended && stream_empty && cmd_ready && !completion_valid && !fault) begin
                active<=0; session_done<=1;
            end
            if(csr_write && csr_read) csr_error<=1;
            if(write_access) case(csr_address)
                6'h04: address_stage<=(address_stage & ~mask)|action;
                6'h08: words_stage<=(words_stage & ~mask)|action;
                6'h0c: tag_stage<=(tag_stage & ~mask)|action;
                6'h10: sid_stage[31:0]<=(sid_stage[31:0] & ~mask)|action;
                6'h14: sid_stage[63:32]<=(sid_stage[63:32] & ~mask)|action;
                0: case(action)
                    0: ;
                    1: if(can_start) begin
                        capture_start<=1; capture_stop<=0; session_id<=sid_stage;
                        active<=1; ended<=0; session_done<=0;
                    end else csr_error<=1;
                    2: if(active) capture_stop<=1; else csr_error<=1;
                    4: if(!pending && !fault) begin
                        cmd_address<=address_stage; cmd_words<=words_stage; cmd_tag<=tag_stage; pending<=1;
                    end else csr_error<=1;
                    8: if(!completion_valid) csr_error<=1;
                    16: if(!active && cmd_ready) pending<=0; else csr_error<=1;
                    32: csr_error<=0;
                    64: if(session_done) session_done<=0; else csr_error<=1;
                    default: csr_error<=1;
                endcase
                default: csr_error<=1;
            endcase
        end
    end
endmodule
