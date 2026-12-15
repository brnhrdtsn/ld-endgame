// Single-clock, byte-preserving transport boundary. Reset aborts buffered output.
// Both ends transfer on valid && ready; no packet interpretation or clock crossing.
module rf_transport_fifo #(parameter integer DEPTH=2048, parameter integer WIDTH=64) (
    input logic clk, reset,
    input logic in_valid, input logic [WIDTH-1:0] in_word, output wire in_ready,
    output wire out_valid, output wire [WIDTH-1:0] out_word, input logic out_ready,
    output logic [$clog2(DEPTH+1)-1:0] occupancy, high_water
);
    localparam integer PW=DEPTH<=1?1:$clog2(DEPTH);
    localparam integer CW=$clog2(DEPTH+1);
    logic [WIDTH-1:0] memory[0:DEPTH-1];
    logic [WIDTH-1:0] ram_head, bypass_word;
    logic bypass;
    logic [PW-1:0] rd_ptr, wr_ptr;
    wire pop=out_valid && out_ready;
    wire push=in_valid && in_ready;
    wire [PW-1:0] rd_next=pop?((rd_ptr==PW'(DEPTH-1))?'0:rd_ptr+1'b1):rd_ptr;
    assign out_valid=!reset && occupancy!=0;
    assign in_ready=!reset && (occupancy<DEPTH || pop);
    assign out_word=bypass?bypass_word:ram_head;
    // Registered RAM read plus explicit forwarding handles depth-one replacement.
    always_ff @(posedge clk) begin
        if(push) memory[wr_ptr]<=in_word;
        ram_head<=memory[rd_next];
        bypass<=push && wr_ptr==rd_next;
        if(push) bypass_word<=in_word;
    end
    always_ff @(posedge clk) begin
        if(reset) begin rd_ptr<=0; wr_ptr<=0; occupancy<=0; high_water<=0; end
        else begin
            if(push) wr_ptr<=wr_ptr==PW'(DEPTH-1)?'0:wr_ptr+1'b1;
            if(pop) rd_ptr<=rd_next;
            case({push,pop})
                2'b10: begin
                    occupancy<=occupancy+1'b1;
                    if(occupancy+CW'(1)>high_water) high_water<=occupancy+1'b1;
                end
                2'b01: occupancy<=occupancy-1'b1;
                default: ;
            endcase
        end
    end
endmodule
