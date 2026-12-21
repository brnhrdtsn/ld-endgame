// Experimental synchronous-RAM burst buffer; two clocks per 64-bit lane.
// Write-only AXI4 manager for the DE25 GHRD's 256-bit F2SDRAM boundary.
// One capacity descriptor and one burst outstanding. finish closes a short tail.
// Tie finish low for exact-length operation. Same clock throughout.
// reset must reset/quiesce the interconnect too if a transaction is outstanding.
module rf_dma_writer (
    input logic clk, reset,
    input logic cmd_valid, output wire cmd_ready,
    input logic [31:0] cmd_address, cmd_words, cmd_tag,
    input logic in_valid, input logic [63:0] in_word, output wire in_ready,
    input logic finish,
    output wire completion_valid, input logic completion_ready,
    output logic [31:0] completion_tag, completion_words,
    output logic [1:0] completion_error, output logic fault,
    output wire [31:0] awaddr, output wire [7:0] awlen,
    output wire [2:0] awsize, output wire [1:0] awburst,
    output wire [4:0] awid, output wire [3:0] awcache, awqos,
    output wire [2:0] awprot, output wire awlock,
    output wire [7:0] awuser, wuser,
    output wire awvalid, input logic awready,
    output logic [255:0] wdata, output logic [31:0] wstrb,
    output wire wlast, wvalid, input logic wready,
    input logic [4:0] bid, input logic [1:0] bresp,
    input logic bvalid, output wire bready
);
    typedef enum logic [2:0] {IDLE,PREPARE,FILL,SEND,RESPONSE,COMPLETE,HALTED} state_t;
    state_t state;
    // 128x32 synchronous burst buffer (1 M20K instead of 64x64 = 2 M20Ks); 2-clk FILL @ 100 MHz (400 MB/s).
    (* ramstyle = "M20K, no_rw_check" *) logic [31:0] buffer_words[0:127];
    logic [31:0] read_data;
    logic [3:0] rd_idx;
    logic fill_hi,beat_ready;
    logic [255:0] beat_data;
    logic [31:0] beat_strobe;
    logic [31:0] address,remaining;
    logic [6:0] target,loaded;
    logic [4:0] beat,beats;
    logic aw_pending;
    always_ff @(posedge clk) begin
        if(!reset && state==FILL && in_valid)
            buffer_words[{loaded[5:0],fill_hi}]<=fill_hi?in_word[63:32]:in_word[31:0];
        read_data<=buffer_words[{beat[3:0],rd_idx[2:0]}];
    end
    wire [9:0] page_words=(13'd4096-{1'b0,address[11:0]})>>3;
    wire [35:0] descriptor_end={4'b0,cmd_address}+({4'b0,cmd_words}<<3);
    assign cmd_ready=!reset && state==IDLE;
    assign in_ready=!reset && state==FILL && (fill_hi || (finish && !in_valid));
    assign completion_valid=!reset && state==COMPLETE;
    assign awaddr=address;
    assign awlen=8'(beats-1'b1);
    assign awsize=3'd5; // Full 32-byte transfers, including strobe-masked final beat.
    assign awburst=2'b01; assign awid=0;
    assign awcache=0; assign awqos=0; assign awprot=3'b010;
    assign awlock=0; assign awuser=0; assign wuser=0;
    assign awvalid=!reset && state==SEND && aw_pending;
    assign wvalid=!reset && state==SEND && beat<beats && beat_ready;
    assign wlast=beat==beats-1'b1;
    assign bready=!reset && state==RESPONSE;
    assign wdata=beat_data;
    assign wstrb=beat_strobe;
    always_ff @(posedge clk) begin
        if(reset) begin
            state<=IDLE; address<=0; remaining<=0; target<=0; loaded<=0;
            beat<=0; beats<=0; aw_pending<=0; fault<=0;
            completion_tag<=0; completion_words<=0; completion_error<=0;
            rd_idx<=0;fill_hi<=0;beat_ready<=0;beat_data<=0;beat_strobe<=0;
        end else case(state)
            IDLE: if(cmd_valid) begin
                completion_tag<=cmd_tag; completion_words<=0; completion_error<=0;
                address<=cmd_address; remaining<=cmd_words;
                // Reserve rounded-up 32-byte memory extent. Alignment makes the
                // 4 GiB limit safe even for a final partially strobed beat.
                if(cmd_address[4:0]!=0 || cmd_words==0 || descriptor_end>36'h100000000) begin
                    completion_error<=1; fault<=1; state<=COMPLETE;
                end else state<=PREPARE;
            end
            PREPARE: begin
                if(remaining<64 && remaining<page_words) target<=7'(remaining);
                else if(page_words<64) target<=7'(page_words);
                else target<=64;
                loaded<=0; fill_hi<=0; state<=FILL;
            end
            FILL: if(in_valid) begin
                if(!fill_hi) fill_hi<=1;
                else begin
                    fill_hi<=0;
                    if(loaded+1'b1==target) begin
                        beats<=5'((target+7'd3)>>2); beat<=0; aw_pending<=1; state<=SEND;
                        rd_idx<=0;beat_ready<=0;beat_data<=0;beat_strobe<=0;
                    end else loaded<=loaded+1'b1;
                end
            end else if(finish) begin
                // finish means upstream END has drained: no more input will arrive.
                // Complete an empty tail without issuing a zero-length AXI burst.
                fill_hi<=0;
                if(loaded==0) state<=COMPLETE;
                else begin
                    target<=loaded; remaining<=32'(loaded);
                    beats<=5'((loaded+7'd3)>>2); beat<=0; aw_pending<=1; state<=SEND;
                    rd_idx<=0;beat_ready<=0;beat_data<=0;beat_strobe<=0;
                end
            end
            SEND: begin
                // AW and W advance independently: never wait for AWREADY to assert WVALID.
                if(awvalid && awready) aw_pending<=0;
                if(!beat_ready && beat<beats)begin
                    if(rd_idx!=4'd0)begin
                        automatic logic [2:0] prev_dw=3'(rd_idx-4'd1);
                        if(({2'b0,beat[3:0],2'b0}+8'(prev_dw[2:1]))<8'(target))begin
                            beat_data[prev_dw*32+:32]<=read_data;
                            beat_strobe[prev_dw[2:1]*8+:8]<=8'hff;
                        end
                    end
                    if(rd_idx==4'd8)beat_ready<=1;
                    else rd_idx<=rd_idx+4'd1;
                end
                if(wvalid && wready)begin
                    beat<=beat+1'b1;rd_idx<=0;beat_ready<=0;
                    beat_data<=0;beat_strobe<=0;
                end
                if((!aw_pending || awready) && (beat==beats || (wvalid && wready && wlast)))
                    state<=RESPONSE;
            end
            RESPONSE: if(bvalid) begin
                if(bresp!=0 || bid!=0) begin
                    completion_error<=2; fault<=1; state<=COMPLETE;
                end else begin
                    completion_words<=completion_words+32'(target);
                    if(remaining==target) state<=COMPLETE;
                    else begin
                        remaining<=remaining-32'(target);
                        address<=address+(32'(target)<<3); state<=PREPARE;
                    end
                end
            end
            COMPLETE: if(completion_ready) state<=fault?HALTED:IDLE;
            HALTED: ; // No retry: failed burst can have partially modified memory.
            default: state<=HALTED;
        endcase
    end
endmodule
