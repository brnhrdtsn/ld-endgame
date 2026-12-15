// LDS byte stream: four MSB-first 10-bit samples per five bytes.
// One descriptor comprises words*20 bytes, padded to a 128-bit ingress beat.
// Output remains sixteen zero-extended samples per 256-bit memory word.
module rf_lds_unpack(
 input wire clk,reset,clear,
 input wire begin_chunk,input wire [31:0] words,
 input wire in_valid,output wire in_ready,input wire [127:0] in_data,
 output logic out_valid,input wire out_ready,output wire [255:0] out_data,
 output wire idle
);
 logic [2:0] phase;
 logic [127:0] carry;
 logic [159:0] packed_word;
 logic [31:0] remaining;
 assign idle=remaining==0&&!out_valid;
 assign in_ready=remaining!=0&&(!out_valid||out_ready)&&!reset&&!clear;
 for(genvar g=0;g<4;g++) begin: group_unpack
  wire [39:0] bits_msb;
  for(genvar b=0;b<5;b++) begin: bytes_msb
   assign bits_msb[39-b*8-:8]=packed_word[g*40+b*8+:8];
  end
  for(genvar s=0;s<4;s++) begin: samples
   assign out_data[(g*4+s)*16+:16]={6'd0,bits_msb[39-s*10-:10]};
  end
 end
 always_ff @(posedge clk) begin
  if(reset||clear) begin phase<=0;carry<=0;packed_word<=0;remaining<=0;out_valid<=0;end
  else begin
   if(out_valid&&out_ready) out_valid<=0;
   if(begin_chunk) begin phase<=0;carry<=0;remaining<=words;end
   if(in_valid&&in_ready) begin
    case(phase)
     0:begin carry<=in_data;phase<=1;end
     1:begin packed_word<={in_data[31:0],carry};carry<={32'd0,in_data[127:32]};phase<=2;end
     2:begin packed_word<={in_data[63:0],carry[95:0]};carry<={64'd0,in_data[127:64]};phase<=3;end
     3:begin packed_word<={in_data[95:0],carry[63:0]};carry<={96'd0,in_data[127:96]};phase<=4;end
     4:begin packed_word<={in_data,carry[31:0]};carry<=0;phase<=0;end
     default:phase<=0;
    endcase
    if(phase!=0) begin
     out_valid<=1;remaining<=remaining-1'b1;
     if(remaining==1) begin phase<=0;carry<=0;end
    end
   end
  end
 end
endmodule
