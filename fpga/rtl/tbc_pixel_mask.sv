// A sample is pinned only when another extreme is within two positions.
// At input x we know the complete 29-wide neighborhood of output x-16.
module tbc_pixel_mask(input wire clk,reset,write_pixel,input wire [9:0] x,
    input wire signed [23:0] sample,output wire mask_write,output wire [9:0] mask_x,
    output wire damaged);
    logic [3:0] extreme_history;
    logic [27:0] seed_history;
    wire extreme=x>=129 && x<893 && (sample < -24'sd184320 || sample > 24'sd593920);
    wire seed=extreme_history[1] && (extreme || extreme_history[0] || |extreme_history[3:2]);
    assign mask_x=x-10'd16;
    assign mask_write=write_pixel && x>=145 && x<=908;
    assign damaged=seed || |seed_history;
    always_ff @(posedge clk) begin
        if(reset || (write_pixel && x==0)) begin extreme_history<=0;seed_history<=0;end
        else if(write_pixel) begin
            extreme_history<={extreme_history[2:0],extreme};
            seed_history<={seed_history[26:0],seed};
        end
    end
endmodule
