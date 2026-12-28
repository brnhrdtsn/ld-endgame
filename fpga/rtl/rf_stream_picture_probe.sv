// Diagnostic only: publish a complete raster's identity, CRC and validity.
module rf_stream_picture_probe #(parameter integer WIDTH=720,HEIGHT=480,parameter bit DIRECT_480=1'b0)(
 input wire clk,reset,de,good,input wire [23:0] rgb,
 input wire [10:0] x,y,input wire [63:0] field_id,
 input wire scan_480i=1'b0,
 output logic [63:0] checked_field,output logic [31:0] frame_crc,
 output logic [29:0] frames,output logic frame_good,seen
);
 wire [10:0] width_m1  = DIRECT_480 ? (scan_480i ? 11'd1439 : 11'd719) : 11'(WIDTH - 1);
 wire [10:0] height_m1 = DIRECT_480 ? (scan_480i ? 11'd239  : 11'd479) : 11'(HEIGHT - 1);
 logic collecting,invalid;logic [63:0] field_q;
 logic [31:0] checksum;logic [10:0] next_x,next_y;
 function automatic [31:0] crc24(input [31:0] c,input [23:0] d);
  reg [31:0] t;reg [23:0] bytes;
  begin t=c;bytes={d[7:0],d[15:8],d[23:16]};
   for(integer b=0;b<24;b++)t=(t>>1)^((t[0]^bytes[b])?32'hedb88320:0);
   crc24=t;
  end
 endfunction
 wire first=x==0&&y==0;
 wire [31:0] next_crc=crc24(first?32'hffffffff:checksum,rgb);
 always_ff @(posedge clk) begin
  if(reset) begin collecting<=0;invalid<=0;field_q<=0;checksum<='1;
   next_x<=0;next_y<=0;checked_field<=0;frame_crc<=0;frames<=0;frame_good<=0;seen<=0;end
  else if(de) begin
   if(first) begin collecting<=1;invalid<=!good;field_q<=field_id;
    checksum<=next_crc;next_x<=1;next_y<=0;end
   else if(collecting) begin
    checksum<=next_crc;
    invalid<=invalid||!good||field_id!=field_q||x!=next_x||y!=next_y;
    if(next_x==width_m1) begin next_x<=0;next_y<=next_y+1'b1;end
    else next_x<=next_x+1'b1;
    if(x==width_m1&&y==height_m1) begin
     collecting<=0;checked_field<=field_q;frame_crc<=~next_crc;frames<=frames+1'b1;seen<=1;
     frame_good<=!invalid&&good&&field_id==field_q&&x==next_x&&y==next_y;
    end
   end
  end
 end
endmodule
