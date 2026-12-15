`timescale 1ns/1ps
module tb_rf_stream_picture_probe;
 logic clk=0;always #5 clk=~clk;
 logic reset=1,de=0,good=1;logic [23:0] rgb=24'h123456;
 logic [10:0] x=0,y=0;logic [63:0] field_id=0;
 wire [63:0] checked_field;wire [31:0] frame_crc;wire [29:0] frames;wire frame_good,seen;
 rf_stream_picture_probe #(.WIDTH(4),.HEIGHT(3)) dut(.*);
 task frame(input [63:0] id,input integer damage);
  for(integer row=0;row<3;row++)for(integer col=0;col<4;col++)begin
   @(negedge clk);de=1;x=11'(col);y=11'(row);field_id=id;good=1;
   if(row==1&&col==2)begin
    if(damage==1)good=0;if(damage==2)field_id=id+1;if(damage==3)x=0;
   end
  end
  @(negedge clk);de=0;
 endtask
 initial begin
  repeat(3)@(negedge clk);reset=0;
  frame(64'h100000123,0);
  if(!seen||!frame_good||frames!=1||checked_field!=64'h100000123||frame_crc!=32'habf13c70) $fatal(1,"Clean frame diagnostic");
  for(integer damage=1;damage<=3;damage++)begin frame(64'(damage+10),damage);if(frame_good)$fatal(1,"Damage hidden");end
  frame(64'd999,0);if(!frame_good||checked_field!=999||frames!=5)$fatal(1,"Recovery");
  $display("PASS: full raster CRC, provenance, invalid/missing pixels and recovery");$finish;
 end
 initial begin #10000;$fatal(1,"Timeout");end
endmodule
