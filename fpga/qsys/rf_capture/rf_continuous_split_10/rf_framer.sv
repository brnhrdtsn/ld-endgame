// Prototype LDRF v1, 64-bit ready/valid, least-significant byte first.
// Two banks overlap collection and transmission. No Ethernet/DMA/CDC.
module rf_framer #(parameter integer BLOCK_SAMPLES=512) (
    input logic clk, reset, start, input logic [63:0] session_id,
    output wire start_ready, input logic stop,
    input logic in_valid, output wire in_ready,
    input logic [9:0] in_sample, input logic [63:0] in_index,
    input logic [63:0] samples_seen, samples_dropped,
    input logic index_wrapped, stats_saturated,
    output wire out_valid, input logic out_ready, output logic [63:0] out_word,
    output logic done
);
    typedef enum logic [1:0] {WAIT_BANK,HEADER,PAYLOAD,TRAILER} state_t;
    state_t state;
    localparam integer ROWS=(BLOCK_SAMPLES+3)/4;
    localparam integer ADDRESS_WIDTH=$clog2(2*ROWS);
    wire [9:0] payload_lane[0:3];
    logic [1:0] full, ending;
    logic wr_bank, rd_bank, running, stopping, end_queued;
    localparam integer COUNT_WIDTH=$clog2(BLOCK_SAMPLES+1);
    logic [COUNT_WIDTH-1:0] count, payload_pos;
    logic [COUNT_WIDTH-1:0] bank_count[0:1];
    logic [63:0] bank_index[0:1], final_dropped;
    logic [1:0] final_flags;
    logic [63:0] session, sequence_number, first_index;
    logic [2:0] header_pos;
    logic [31:0] crc;
    wire contiguous = count==0 || in_index==first_index+64'(count);
    assign start_ready=!reset && !running;
    assign in_ready=!reset && running && !end_queued && !full[wr_bank] &&
                    count<BLOCK_SAMPLES && contiguous;
    // Each 64-bit output word has four 16-bit CRC steps. The final
    // step waits for acceptance. The payload RAM advances on that same edge.
    logic [1:0] crc_step;
    wire body_word = state==HEADER || state==PAYLOAD;
    assign out_valid=!reset && (state==TRAILER || (body_word && crc_step==3));
    wire transfer=out_valid && out_ready;

    // Pack 4 sequential 10-bit samples into one 256x40 M20K (1 M20K instead of 4!).
    // Prefetch the next row on a payload handshake, hold the current row on stalls.
    wire [ADDRESS_WIDTH-1:0] read_address=ADDRESS_WIDTH'(
        (rd_bank ? ROWS : 0) + ((state==PAYLOAD)
            ? ((transfer && payload_pos+4<bank_count[rd_bank])
                ? (payload_pos+4)/4 : payload_pos/4) : 0));
    wire [ADDRESS_WIDTH-1:0] write_address=ADDRESS_WIDTH'((wr_bank ? ROWS : 0)+count/4);
    wire closing_partial = running && !end_queued && !full[wr_bank] &&
        ((count!=0 && in_valid && !contiguous) || (count!=0 && !in_valid && (stopping || stop))) &&
        (count[1:0] != 2'd0);
    logic [29:0] lane_buf;
    (* ramstyle="M20K, no_rw_check" *) logic [39:0] memory[0:2*ROWS-1];
    logic [39:0] read_word;
    always_ff @(posedge clk) begin
        if(in_valid && in_ready) begin
            if(count[1:0]==2'd0)      lane_buf[9:0]   <= in_sample;
            else if(count[1:0]==2'd1) lane_buf[19:10] <= in_sample;
            else if(count[1:0]==2'd2) lane_buf[29:20] <= in_sample;
            else                      memory[write_address] <= {in_sample, lane_buf};
        end else if(closing_partial) begin
            memory[write_address] <= {10'd0, lane_buf};
        end
        read_word <= memory[read_address];
    end
    for(genvar lane=0;lane<4;lane++) begin : lanes
        assign payload_lane[lane]=read_word[lane*10+:10];
    end

    function automatic [31:0] crc_halfword(input [31:0] prior,input [15:0] word_value);
        logic [31:0] value;
        value=prior;
        for(int b=0;b<2;b++) begin
            value=value ^ {24'b0,word_value[b*8+:8]};
            for(int i=0;i<8;i++) value=value[0] ? (value>>1)^32'hedb88320 : value>>1;
        end
        return value;
    endfunction

    always_comb begin
        out_word=0;
        case(state)
            HEADER: case(header_pos)
                0: out_word=ending[rd_bank] ? 64'h4c44524600010002 : 64'h4c44524600010001;
                1: out_word=session;
                2: out_word=sequence_number;
                3: out_word=bank_index[rd_bank];
                4: out_word=ending[rd_bank] ? final_dropped : 64'(bank_count[rd_bank]);
                5: out_word=ending[rd_bank] ? {62'b0,final_flags} : 0;
                default: out_word=0;
            endcase
            PAYLOAD: for(int lane=0;lane<4;lane++)
                if(payload_pos+lane<bank_count[rd_bank])
                    out_word[lane*16+:16]={6'b0,payload_lane[lane]};
            TRAILER: out_word={32'b0,~crc};
            default: out_word=0;
        endcase
    end

    always_ff @(posedge clk) begin
        if(reset) begin
            state<=WAIT_BANK; full<=0; ending<=0;
            wr_bank<=0; rd_bank<=0; running<=0; stopping<=0; end_queued<=0;
            count<=0; payload_pos<=0; header_pos<=0; session<=0;
            sequence_number<=0; first_index<=0; crc<=32'hffffffff; done<=0;
            for(int b=0;b<2;b++) begin
                bank_count[b]<=0; bank_index[b]<=0; 
            end
        end else begin
            done<=0;
            if(start && start_ready) begin
                session<=session_id; sequence_number<=0; running<=1;
                stopping<=stop; end_queued<=0; count<=0; wr_bank<=0; rd_bank<=0;
            end
            if(stop && running) stopping<=1;
            if(running && !end_queued && !full[wr_bank]) begin
                if(count==BLOCK_SAMPLES || (count!=0 && in_valid && !contiguous) ||
                   (count!=0 && !in_valid && (stopping || stop))) begin
                    full[wr_bank]<=1; ending[wr_bank]<=0;
                    bank_index[wr_bank]<=first_index; bank_count[wr_bank]<=count;
                    
                    wr_bank<=~wr_bank; count<=0;
                end else if(in_valid && in_ready) begin
                    if(count==0) first_index<=in_index;
                    count<=count+1;
                end else if(count==0 && !in_valid && (stopping || stop)) begin
                    full[wr_bank]<=1; ending[wr_bank]<=1;
                    bank_index[wr_bank]<=samples_seen; final_dropped<=samples_dropped;
                    bank_count[wr_bank]<=0;
                    final_flags<={stats_saturated,index_wrapped};
                    end_queued<=1;
                end
            end
            if(body_word && (crc_step!=3 || transfer)) begin
                crc<=crc_halfword(crc,out_word[crc_step*16+:16]);
                crc_step<=crc_step+1'b1;
            end
            case(state)
                WAIT_BANK: if(full[rd_bank]) begin
                    crc_step<=0; header_pos<=0; crc<=32'hffffffff; state<=HEADER;
                end
                HEADER: if(transfer) begin
                    if(header_pos==5) begin
                        payload_pos<=0; state<=ending[rd_bank] ? TRAILER : PAYLOAD;
                    end else header_pos<=header_pos+1'b1;
                end
                PAYLOAD: if(transfer) begin
                    if(payload_pos+4>=bank_count[rd_bank]) state<=TRAILER;
                    else payload_pos<=payload_pos+4;
                end
                TRAILER: if(transfer) begin
                    full[rd_bank]<=0; rd_bank<=~rd_bank;
                    sequence_number<=sequence_number+1'b1; state<=WAIT_BANK;
                    if(ending[rd_bank]) begin running<=0; done<=1; end
                end
                default: state<=WAIT_BANK;
            endcase
        end
    end
endmodule
