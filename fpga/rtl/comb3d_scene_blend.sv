// Replay the saved 85-bit decision after the field cut decision is known.
// Globally stalled two-stage arithmetic retains the selector's exact rounding.
module comb3d_scene_blend(
 input wire clk,reset,input wire in_valid,output wire in_ready,
 input wire [84:0] in_decision,input wire in_pair_good,
 input wire [3:0] in_pair_gain=4'd8,
 input wire signed [6:0] in_hd_delta=7'sd0,
 input wire [31:0] in_tag,
 output logic out_valid,input wire out_ready,
 output logic signed [25:0] out_y,output logic signed [24:0] out_c,
 output logic out_good,output logic [31:0] out_tag
);
 wire signed [23:0] original=in_decision[73:50];
 wire signed [21:0] fallback=22'($signed(in_decision[49:31])),temporal=22'($signed(in_decision[30:12]));
 wire [3:0] eff_gain = in_pair_good ? in_pair_gain : 4'd0;
 (* multstyle="dsp" *) wire [14:0] alpha_prod = 15'(in_decision[11:1]) * 15'(eff_gain);
 wire [14:0] alpha_scaled = (alpha_prod + 15'd4) >> 3;
 wire [10:0] alpha = alpha_scaled[10:0];
 (* multstyle="dsp" *) wire signed [9:0] luma_prod = $signed(in_decision[84:80]) * $signed({1'b0, eff_gain});
 (* multstyle="dsp" *) wire signed [10:0] chroma_prod = $signed(in_decision[79:74]) * $signed({1'b0, eff_gain});
 wire signed [9:0] luma_scaled = (luma_prod + 10'sd4) >>> 3;
 wire signed [10:0] chroma_scaled = (chroma_prod + 11'sd4) >>> 3;
 wire signed [22:0] delta=23'(temporal)-23'(fallback);
 wire nr_alpha_ok=(in_decision[11:1]!=11'd0);
 wire advance=!out_valid||out_ready;
 assign in_ready=advance&&!reset;
 // PQ Pack 10 (#9B): 2D-fallback hanging-dot MAP luma correction (0 on static 3D alpha==1024, full on 2D alpha==0).
 wire [10:0] w2d_rem = (alpha >= 11'd1024) ? 11'd0 : (11'd1024 - alpha);
 wire [3:0]  w2d_q3  = 4'((w2d_rem + 11'd64) >> 7);
 wire signed [11:0] hd_prod = (w2d_q3[0] ? 12'(in_hd_delta)        : 12'sd0)
                            + (w2d_q3[1] ? (12'(in_hd_delta) <<< 1) : 12'sd0)
                            + (w2d_q3[2] ? (12'(in_hd_delta) <<< 2) : 12'sd0)
                            + (w2d_q3[3] ? (12'(in_hd_delta) <<< 3) : 12'sd0)
                            + 12'sd4;
 wire signed [6:0] hd_scaled = hd_prod[9:3];
 // Apply the Q2 luma (-4.0..+3.75 IRE), Q3 5-field temporal chroma NR, and Q2 2D hanging-dot corrections.
 logic signed [4:0] luma_delta1;
 logic signed [5:0] chroma_delta1;
 logic signed [6:0] hd_delta1;
 logic valid1,good1;logic [31:0] tag1;logic signed [23:0] original1;
 logic signed [21:0] fallback1;
 (* multstyle="dsp" *) logic signed [34:0] product1;
 wire signed [22:0] result=23'(fallback1)+23'((product1+35'sd512)>>>10);
 always_ff @(posedge clk)begin
  if(reset)begin valid1<=0;out_valid<=0;out_y<=0;out_c<=0;out_good<=0;out_tag<=0;luma_delta1<=0;chroma_delta1<=0;hd_delta1<=0;end
  else if(advance)begin
   valid1<=in_valid;out_valid<=valid1;
   if(in_valid)begin
    luma_delta1<=(in_decision[0]&&nr_alpha_ok) ? luma_scaled[4:0] : 5'sd0;
    chroma_delta1<=(in_decision[0]&&nr_alpha_ok) ? chroma_scaled[5:0] : 6'sd0;
    hd_delta1<=in_decision[0] ? hd_scaled : 7'sd0;
    product1<=delta*$signed({1'b0,alpha});original1<=original;fallback1<=fallback;
    good1<=in_decision[0];tag1<=in_tag;
   end
   if(valid1)begin
    out_c<=(25'(result)<<<3)+(25'(chroma_delta1)<<<9);
    out_y<=26'(original1)-(26'(result)<<<3)+(26'(luma_delta1)<<<10)-(26'(hd_delta1)<<<10);
    out_good<=good1;out_tag<=tag1;
   end
  end
 end
endmodule
