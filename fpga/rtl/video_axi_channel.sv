// Registered destination stage isolates DCFIFO show-ahead RAM from AXI outputs.
// One transfer per destination clock when both FIFO and consumer are ready.
module video_axi_channel #(parameter integer WIDTH=1)(
 input wire aclr,wrclk,rdclk,wrreset,rdreset,
 input wire [WIDTH-1:0] data,input wire valid,output wire ready,
 output logic [WIDTH-1:0] q,output wire available,input wire take
);
 wire [WIDTH-1:0] fifo_q;wire fifo_valid;
 logic held;
 wire advance=!rdreset&&(!held||take);
 assign available=held;
 video_cdc_fifo #(.WIDTH(WIDTH)) storage(.aclr(aclr),.wrclk(wrclk),.rdclk(rdclk),.wrreset(wrreset),.rdreset(rdreset),
  .data(data),.valid(valid&&!wrreset),.ready(ready),.q(fifo_q),.available(fifo_valid),.take(advance));
 always_ff @(posedge rdclk or posedge rdreset) begin
  if(rdreset) begin held<=0;q<=0;end
  else if(advance) begin
   held<=fifo_valid;
   if(fifo_valid) q<=fifo_q;
  end
 end
endmodule
