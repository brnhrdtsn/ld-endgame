// Isolated native-sample retention prototype; not board integrated.
// Source113..909 stored verbatim after RGB8 conversion. 800-word transport;
// final three words replicate sample909. Direct scaler coordinates16.261..779.102.
module ntsc_rgb_preview(
 input logic clk,reset,in_valid,output wire in_ready,
 input logic signed [39:0] in_r,in_g,in_b,
 input logic in_luma_good,in_good,in_field_known,in_parity,
 input logic [63:0] in_field_start,in_line_index,
 input logic [8:0] in_slot,input logic [9:0] in_pixel,
 output logic out_valid,input logic out_ready,
 output logic [23:0] out_rgb,output logic out_good,out_colour_good,out_parity,
 output logic [63:0] out_field_start,out_line_index,
 output logic [9:0] out_x,output logic [8:0] out_y,
 output logic line_rejected,output wire drain_idle
);
 logic collecting,emitting,parity;logic [9:0] expected_pixel,emit_x;
 logic [8:0] slot;logic [63:0] field_id,line_id;
 (* ramstyle="M20K" *) logic [25:0] memory[0:799];
 wire advance=!out_valid||out_ready;
 assign in_ready=!reset&&!emitting&&!out_valid;
 wire accepted=in_valid&&in_ready;
 wire eligible=in_field_known&&in_slot>=21&&in_slot<261;
 wire matches_line=eligible&&in_slot==slot&&in_parity==parity&&
     in_field_start==field_id&&in_line_index==line_id&&in_pixel==expected_pixel;
 function automatic [7:0] display_code(input logic signed [39:0] v);
  logic [23:0] scaled;
  if(v<=0)display_code=0;
  else if(v>=65536)display_code=255;
  else begin scaled=({8'd0,v[15:0]}<<8)-{8'd0,v[15:0]}+24'd32768;
   display_code=scaled[23:16];end
 endfunction
 wire [25:0] word_in={in_luma_good,in_good,in_luma_good?
     {display_code(in_r),display_code(in_g),display_code(in_b)}:24'd0};
 always_ff @(posedge clk)
  if(!reset&&advance&&emitting)
   {out_good,out_colour_good,out_rgb}<=memory[emit_x>796?10'd796:emit_x];
 always_ff @(posedge clk)begin
  if(accepted&&collecting&&matches_line&&in_pixel>=113)
   memory[in_pixel-10'd113]<=word_in;
  if(reset)begin
   collecting<=0;emitting<=0;out_valid<=0;line_rejected<=0;
   expected_pixel<=0;emit_x<=0;parity<=0;slot<=0;field_id<=0;line_id<=0;
   out_parity<=0;
   out_field_start<=0;out_line_index<=0;out_x<=0;out_y<=0;
  end else begin
   line_rejected<=0;
   if(advance)begin
    out_valid<=emitting;
    if(emitting)begin
     out_x<=emit_x;out_y<=9'((slot-21)*2);out_parity<=parity;
     out_field_start<=field_id;out_line_index<=line_id;
     if(emit_x==799)emitting<=0;else emit_x<=emit_x+1'b1;
    end
   end
   if(accepted)begin
    if(in_pixel==0)begin
     if(collecting)line_rejected<=1;
     collecting<=eligible;expected_pixel<=1;slot<=in_slot;parity<=in_parity;
     field_id<=in_field_start;line_id<=in_line_index;
    end else if(collecting)begin
     if(!matches_line)begin collecting<=0;line_rejected<=1;end
     else if(in_pixel==909)begin collecting<=0;emitting<=1;emit_x<=0;end
     else expected_pixel<=expected_pixel+1'b1;
    end
   end
  end
 end
 assign drain_idle=!collecting&&!emitting&&!out_valid&&!in_valid;
endmodule
