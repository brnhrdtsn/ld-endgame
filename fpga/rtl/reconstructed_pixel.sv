// The line reader supplies the opposite field for film and the reconstructed
// missing row for BWDIF. Align its selected pixel with the scaler write port.
module reconstructed_pixel(
 input wire clk,reset,native_line,de,valid,
 input wire [9:0] x,
 input wire [85:0] data,
 output wire [23:0] rgb,
 output wire out_de,good,colour_good,
 output wire [9:0] out_x
);
 wire [25:0] native_sample=data[25:0],other_sample=data[51:26];
 wire [25:0] selected=native_line?native_sample:other_sample;
 wire pixel_good=de&&valid&&native_sample[25]&&selected[25];
 wire colour=pixel_good&&native_sample[24]&&selected[24];
 logic [36:0] pipe[0:2];
 always_ff @(posedge clk)begin
  if(reset)begin pipe[0]<='0;pipe[1]<='0;pipe[2]<='0;end
  else begin
   pipe[0]<={de,pixel_good,colour,x,pixel_good?selected[23:0]:24'd0};
   pipe[1]<=pipe[0];pipe[2]<=pipe[1];
  end
 end
 assign {out_de,good,colour_good,out_x,rgb}=pipe[2];
endmodule
