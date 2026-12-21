// The line reader supplies the opposite field for film and the reconstructed
// missing row for BWDIF. Align its selected pixel with the scaler write port.
module reconstructed_pixel #(
 parameter integer PX_BITS = 8,
 parameter bit     YCBCR10 = 1'b0,
 parameter integer PIPE_STAGES = 3
)(
 input wire clk,reset,native_line,de,valid,
 input wire [9:0] x,
 input wire [2*(2+3*PX_BITS)-1:0] data,
 output wire [3*PX_BITS-1:0] rgb,
 output wire out_de,good,colour_good,
 output wire [9:0] out_x
);
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam integer PAY_W = 3*PX_BITS;
 wire [PIX_W-1:0] native_sample=data[PIX_W-1:0],other_sample=data[2*PIX_W-1:PIX_W];
 wire [PIX_W-1:0] selected=native_line?native_sample:other_sample;
 wire pixel_good=de&&valid&&native_sample[PIX_W-1]&&selected[PIX_W-1];
 wire colour=pixel_good&&native_sample[PIX_W-2]&&selected[PIX_W-2];
 // Neutral black: {0,0,0} in RGB8 or {Y=0, Cr=512, Cb=512} in YCbCr10.
 wire [PAY_W-1:0] blank_px = YCBCR10
  ? {{PX_BITS{1'b0}}, 1'b1, {(PX_BITS-1){1'b0}}, 1'b1, {(PX_BITS-1){1'b0}}}
  : {PAY_W{1'b0}};
 logic [13+PAY_W-1:0] pipe[0:PIPE_STAGES-1];
 always_ff @(posedge clk)begin
  if(reset)begin
   for(int i=0;i<PIPE_STAGES;i++)pipe[i]<='0;
  end else begin
   pipe[0]<={de,pixel_good,colour,x,pixel_good?selected[PAY_W-1:0]:blank_px};
   for(int i=1;i<PIPE_STAGES;i++)pipe[i]<=pipe[i-1];
  end
 end
 assign {out_de,good,colour_good,out_x,rgb}=pipe[PIPE_STAGES-1];
endmodule
