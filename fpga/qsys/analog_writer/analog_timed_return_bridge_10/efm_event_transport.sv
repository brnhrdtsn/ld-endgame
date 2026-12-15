// Non-backpressurable EFM events -> bounded same-clock64-bit DMA stream.
// Two little-endian words per128-bit record; reset aborts partial records.
module efm_event_transport #(parameter integer DEPTH=1024)(
 input logic clk,reset,in_valid,in_break,in_fault,
 input logic [3:0] in_t,input logic [1:0] in_fraction,
 input logic [63:0] in_source_end,source_now,
 output wire out_valid,input logic out_ready,output wire [63:0] out_word,
 output logic [31:0] dropped_count,output logic loss_sticky,
 output wire [$clog2(DEPTH+1)-1:0] occupancy,high_water,output wire idle);
 localparam logic [7:0] DATA=8'h01,RESET=8'h02,BREAK=8'h04,FAULT=8'h08,
   OVERFLOW=8'h10,BAD=8'h20,LOSS=8'h40;
 logic [31:0] sequence_number;
 logic [15:0] epoch;
 logic [7:0] pending,causes,flags;
 logic [63:0] pending_source;
 logic previous_break,previous_fault,upper;
 logic [127:0] record_in;
 wire [127:0] record_out;
 wire ready,available,write_record,read_record;
 logic drop_event,marker;
 logic [15:0] record_epoch;
 always_comb begin
  causes=0;
  if(in_break&&(!previous_break||in_valid))causes=causes|BREAK;
  if(in_fault&&(!previous_fault||in_valid))causes=causes|FAULT;
  if(in_valid&&(in_t<3||in_t>11))causes=causes|BAD;
  if(in_valid&&pending==0&&causes==0&&!ready)causes=causes|OVERFLOW;
  drop_event=in_valid&&(pending!=0||causes!=0);
  if(drop_event)causes=causes|LOSS;
  flags=pending|causes;marker=flags!=0;
  record_epoch=epoch+16'((pending==0)&&(causes!=0));
  if(marker)record_in={pending!=0?pending_source:source_now,
    sequence_number+32'(in_valid),record_epoch,flags,8'h40};
  else record_in={in_source_end,sequence_number,epoch,DATA,2'b01,in_fraction,in_t};
 end
 assign idle=!reset&&pending==0&&!available&&!upper&&!in_valid&&!in_break&&!in_fault;
 assign write_record=!reset&&(marker||in_valid);
 assign read_record=out_ready&&upper;
 assign out_valid=available;
 assign out_word=upper?record_out[127:64]:record_out[63:0];
 rf_transport_fifo #(.DEPTH(DEPTH),.WIDTH(128)) fifo(
  .clk,.reset,.in_valid(write_record),.in_word(record_in),.in_ready(ready),
  .out_valid(available),.out_word(record_out),.out_ready(read_record),.occupancy,.high_water);
 always_ff @(posedge clk)begin
  if(reset)begin
   sequence_number<=0;epoch<=0;pending<=RESET;pending_source<=source_now;
   previous_break<=0;previous_fault<=0;upper<=0;dropped_count<=0;loss_sticky<=0;
  end else begin
   previous_break<=in_break;previous_fault<=in_fault;
   if(out_valid&&out_ready)upper<=!upper;
   if(in_valid)sequence_number<=sequence_number+1'b1;
   if(pending==0&&causes!=0)begin epoch<=record_epoch;pending_source<=source_now;end
   if(marker)pending<=ready?8'd0:flags;
   if(drop_event)begin
    loss_sticky<=1;
    if(dropped_count!=32'hffffffff)dropped_count<=dropped_count+1'b1;
   end
  end
 end
endmodule
