// Q12 IRE, Q16 positive gain. One elastic stage, exact tags, bounded saturation.
module speed_level #(parameter integer TAG_WIDTH=160)(
 input wire clk,reset,in_valid,output wire in_ready,input wire signed[23:0] in_sample,
 input wire[16:0] in_gain,input wire[TAG_WIDTH-1:0] in_tag,
 output logic out_valid,input wire out_ready,output logic signed[23:0] out_sample,
 output logic out_clipped,output logic[TAG_WIDTH-1:0] out_tag,output wire drain_idle);
 wire advance=!out_valid||out_ready;
 assign in_ready=advance&&!reset;
 wire[16:0] gain=in_gain>=17'd64225&&in_gain<=17'd66847 ? in_gain:17'd65536;
 wire signed[24:0] frequency=$signed(in_sample)+25'sd2732273;
 (* multstyle="dsp" *) wire signed[42:0] product=frequency*$signed({1'b0,gain});
 wire signed[43:0] rounded=($signed(product)+44'sd32768)>>>16;
 wire signed[43:0] result=rounded-44'sd2732273;
 always @(posedge clk)begin
  if(reset)begin out_valid<=0;out_sample<=0;out_clipped<=0;out_tag<=0;end
  else if(advance)begin
   out_valid<=in_valid;
   if(in_valid)begin
    out_tag<=in_tag;out_clipped<=result>8388607||result< -8388608;
    out_sample<=result>8388607?24'sh7fffff:result< -8388608?24'sh800000:24'(result);
   end
  end
 end
 assign drain_idle=!out_valid&&!in_valid;
endmodule

