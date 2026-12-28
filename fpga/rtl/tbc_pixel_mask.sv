// A sample is pinned only when another extreme is within two positions.
// At input x we know the complete 29-wide neighborhood of output x-16.
module tbc_pixel_mask #(
    parameter bit PAL_MODE = 1'b0
)(
    input wire clk,reset,write_pixel,input wire [9:0] x,
    input wire signed [23:0] sample,output wire mask_write,output wire [9:0] mask_x,
    output wire damaged
);
    localparam logic [9:0] X_LO      = PAL_MODE ? 10'd55   : 10'd129;
    localparam logic [9:0] X_HI      = PAL_MODE ? 10'd1003 : 10'd893;
    localparam logic [9:0] MASK_X_LO = PAL_MODE ? 10'd71   : 10'd145;
    localparam logic [9:0] MASK_X_HI = PAL_MODE ? 10'd1018 : 10'd908;
    localparam logic signed [23:0] EXT_LO = PAL_MODE ? -24'sd245760 : -24'sd184320; // -60 IRE PAL / -45 IRE NTSC
    localparam logic signed [23:0] EXT_HI = PAL_MODE ?  24'sd675840 :  24'sd593920; // +165 IRE PAL / +145 IRE NTSC
    logic [3:0] extreme_history;
    logic [27:0] seed_history;
    wire extreme=x>=X_LO && x<X_HI && (sample < EXT_LO || sample > EXT_HI);
    wire seed=extreme_history[1] && (extreme || extreme_history[0] || |extreme_history[3:2]);
    assign mask_x=x-10'd16;
    assign mask_write=write_pixel && x>=MASK_X_LO && x<=MASK_X_HI;
    assign damaged=seed || |seed_history;
    always_ff @(posedge clk) begin
        if(reset || (write_pixel && x==0)) begin extreme_history<=0;seed_history<=0;end
        else if(write_pixel) begin
            extreme_history<={extreme_history[2:0],extreme};
            seed_history<={seed_history[26:0],seed};
        end
    end
endmodule
