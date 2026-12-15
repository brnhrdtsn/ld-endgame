// The calendar determines delivery time. Each payload is stored only on its
// event, with a synchronous prefetch of the next FIFO head on retirement.
module tbc_event_history #(parameter WIDTH=25, DEPTH=3072, STYLE="M20K") (
    input wire clk,reset,push,pop,input wire [WIDTH-1:0] data,
    output logic [WIDTH-1:0] head
);
    localparam W=$clog2(DEPTH);
    logic [W-1:0] wp,rp;
    wire [W-1:0] next_r=rp==DEPTH-1?'0:rp+1'b1;
    (* ramstyle=STYLE *) logic [WIDTH-1:0] mem[0:DEPTH-1];
    always_ff @(posedge clk) begin
        if(push) mem[wp]<=data;
        head<=mem[pop?next_r:rp];
        if(reset) begin wp<=0;rp<=0;end
        else begin
            if(push) wp<=wp==DEPTH-1?'0:wp+1'b1;
            if(pop) rp<=next_r;
        end
    end
    // synthesis translate_off
    integer count;
    always_ff @(posedge clk) begin
        if(reset) count<=0;
        else begin
            if(pop && count==0 || push && !pop && count==DEPTH) $fatal(1,"TBC event capacity");
            count<=count+int'(push)-int'(pop);
        end
    end
    // synthesis translate_on
endmodule
