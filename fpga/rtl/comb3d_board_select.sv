// Two reference candidates per accepted clock, four clocks per output sample.
// The caller supplies three-sample rolling absolute-difference sums in Q9.
// Candidate order: left/right, up/down, previous/next field, previous/next frame.
module comb3d_board_select(
 input logic clk,reset,in_valid,input wire enable=1'b1,output logic in_ready,
 input logic [1:0] in_group,
 input wire [24:0] in_y_sum[0:1],in_c_sum[0:1],
 input logic [1:0] in_reference_ok,in_single_ok,
 input wire signed [20:0] in_band[0:1],
 // Group zero carries the centre payload and pair confidence metrics.
 input logic signed [23:0] in_original,
 input logic signed [20:0] in_centre_band,in_previous_band,in_next_band,
 input logic signed [21:0] in_spatial,
 input logic [23:0] in_motion,in_agreement,
 input logic in_pair_ok,in_good,
 input logic [31:0] in_tag,
 output logic out_valid,input logic out_ready,
 output logic signed [25:0] out_y,
 output logic signed [24:0] out_c,
 output logic out_good,
 output logic [31:0] out_tag,
 output logic [2:0] out_choice,
 output logic [10:0] out_alpha,
 output logic out_used_1s_t2,
 output logic [73:0] out_decision,
 output logic protocol_error
);
 function automatic logic signed [18:0] sat19(input logic signed [21:0] v);
  if (v > 22'sd262143) return 19'sd262143;
  if (v < -22'sd262144) return -19'sd262144;
  return v[18:0];
 endfunction
 wire advance=enable&&(!out_valid||out_ready);
 assign in_ready=!reset&&advance;
 wire accept=in_valid&&in_ready;
 logic [1:0] input_valid;
 wire take=input_valid[1];
 logic [24:0] y1[0:1],c1[0:1];
 logic signed [20:0] band1[0:1],band2[0:1];
 logic [1:0] in_group_1,in_group_2;
 logic [1:0] in_reference_ok_1,in_reference_ok_2;
 logic [1:0] in_single_ok_1,in_single_ok_2;
 logic signed [23:0] in_original_1,in_original_2;
 logic signed [20:0] in_centre_band_1,in_centre_band_2;
 logic signed [20:0] in_previous_band_1,in_previous_band_2;
 logic signed [20:0] in_next_band_1,in_next_band_2;
 logic signed [21:0] in_spatial_1,in_spatial_2;
 logic [11:0] in_motion_1,in_motion_2;
 logic [11:0] in_agreement_1,in_agreement_2;
 logic  in_pair_ok_1,in_pair_ok_2;
 logic  in_good_1,in_good_2;
 logic [31:0] in_tag_1,in_tag_2;
 logic signed [36:0] best_score,score[0:1],winner_score;
 (* multstyle="dsp" *) wire signed [36:0] score_y0 = 37'({1'b0, y1[0]}) * 37'sd700;
 (* multstyle="dsp" *) wire signed [36:0] score_y1 = 37'({1'b0, y1[1]}) * 37'sd700;
 (* multstyle="dsp" *) wire signed [36:0] score_c0 = 37'({1'b0, c1[0]}) * 37'sd147;
 (* multstyle="dsp" *) wire signed [36:0] score_c1 = 37'({1'b0, c1[1]}) * 37'sd147;
 wire signed [36:0] score_y[0:1] = '{score_y0, score_y1};
 wire signed [36:0] score_c[0:1] = '{score_c0, score_c1};
 always_ff @(posedge clk)begin
  if(reset)input_valid<=0;
  else if(advance)begin
   input_valid<={input_valid[0],accept};
   if(accept)begin
    in_group_1<=in_group;
    in_reference_ok_1<=in_reference_ok;
    in_single_ok_1<=in_single_ok;
    in_original_1<=in_original;
    in_centre_band_1<=in_centre_band;
    in_previous_band_1<=in_previous_band;
    in_next_band_1<=in_next_band;
    in_spatial_1<=in_spatial;
    in_motion_1<=in_motion>=2048?12'd2048:12'(in_motion);
    in_agreement_1<=in_agreement>=3072?12'd3072:12'(in_agreement);
    in_pair_ok_1<=in_pair_ok;
    in_good_1<=in_good;
    in_tag_1<=in_tag;
    for(int j=0;j<2;j++)begin y1[j]<=in_y_sum[j];c1[j]<=in_c_sum[j];band1[j]<=in_band[j];end
   end
   if(input_valid[0])begin
    in_group_2<=in_group_1;
    in_reference_ok_2<=in_reference_ok_1;
    in_single_ok_2<=in_single_ok_1;
    in_original_2<=in_original_1;
    in_centre_band_2<=in_centre_band_1;
    in_previous_band_2<=in_previous_band_1;
    in_next_band_2<=in_next_band_1;
    in_spatial_2<=in_spatial_1;
    in_motion_2<=in_motion_1;
    in_agreement_2<=in_agreement_1;
    in_pair_ok_2<=in_pair_ok_1;
    in_good_2<=in_good_1;
    in_tag_2<=in_tag_1;
    for(int j=0;j<2;j++)begin
     band2[j]<=band1[j];
     score[j]<=in_reference_ok_1[j]?score_y[j]+score_c[j]-37'({1'b0,in_group_1})*37'sd1986000:37'sd993000000;
    end
   end
  end
 end
 logic [1:0] expected_group;
 logic [2:0] best_index,winner_index;
 logic signed [20:0] best_band,winner_band;
 logic best_single,winner_single;
 logic signed [23:0] original;
 logic signed [20:0] centre,previous,next;
 logic signed [21:0] spatial;
 logic [11:0] motion,agreement;
 logic pair_ok,good;
 logic [31:0] tag;
 always_comb begin
  winner_score=in_group_2==0?37'sh0fffffffff:best_score;
  winner_index=in_group_2==0?3'd0:best_index;
  winner_band=in_group_2==0?21'sd0:best_band;
  winner_single=in_group_2==0?1'b0:best_single;
  for(int j=0;j<2;j++)if(score[j]<winner_score)begin
   winner_score=score[j];winner_index={in_group_2,1'b0}+3'(j);
   winner_band=band2[j];winner_single=in_single_ok_2[j];
  end
 end
 wire [11:0] mw_diff = (motion <= 12'd512) ? 12'd1536 : (motion >= 12'd2048) ? 12'd0 : (12'd2048 - motion);
 (* multstyle="dsp" *) wire [26:0] mw_prod = 27'(mw_diff) * 27'd21845;
 wire [10:0] mw_next = (motion <= 12'd512) ? 11'd1024 : (motion >= 12'd2048) ? 11'd0 : 11'((mw_prod + 27'd16384) >> 15);
 function automatic logic [10:0] agreement_weight(input logic [11:0] value);
  if(value<=1024)return 11'd1024;
  if(value>=3072)return 0;
  return 11'((13'd3072-13'(value)+13'd1)>>1);
 endfunction
 logic [2:0] pv;
 logic signed [23:0] originals[0:2];
 logic signed [21:0] fallback[0:2],temporal[0:2];
 logic [31:0] tags[0:2];logic [2:0] choices[0:2];logic goods[0:2];logic used_1s_t2[0:2];
 wire signed [20:0] centre_raw = 21'(original >>> 3); // Q12 -> Q9 raw sample matching t+/-2 raw payloads
 logic [10:0] mw,aw,alpha1,alpha2;
 (* multstyle="dsp" *) wire [21:0] alpha_mul = mw * aw;
 logic [21:0] alpha_product;
 wire signed [22:0] blend_delta=23'(temporal[1])-23'(fallback[1]);
 (* multstyle="dsp" *) wire signed [34:0] blend_mul = blend_delta * $signed({1'b0,alpha1});
 logic signed [34:0] blend_product;
 logic signed [22:0] result2;
 logic pair_enable;
 always_ff @(posedge clk)begin
  if(reset)begin
   expected_group<=0;pv<=0;out_valid<=0;out_y<=0;out_c<=0;
   out_tag<=0;out_good<=0;out_choice<=0;out_alpha<=0;out_used_1s_t2<=0;protocol_error<=0;
  end else if(advance)begin
   pv<={pv[1:0],1'b0};out_valid<=pv[2];protocol_error<=0;
   if(take)begin
    if(in_group_2!=expected_group)begin protocol_error<=1;expected_group<=0;end
    else begin
     expected_group<=in_group_2+2'd1;
     best_score<=winner_score;best_index<=winner_index;best_band<=winner_band;best_single<=winner_single;
     if(in_group_2==0)begin
      original<=in_original_2;centre<=in_centre_band_2;previous<=in_previous_band_2;next<=in_next_band_2;
      spatial<=in_spatial_2;motion<=in_motion_2;agreement<=in_agreement_2;
      pair_ok<=in_pair_ok_2;good<=in_good_2;tag<=in_tag_2;
     end
     if(in_group_2==3)begin
      pv[0]<=1;originals[0]<=original;tags[0]<=tag;choices[0]<=winner_index;goods[0]<=good;
      // Same-parity t+/-2 (winner_index >= 6) uses raw Q9 samples (eliminates 25% horizontal BPF edge leak);
      // opposite-parity t+/-1 (4,5) and horizontal Left/Right (0,1) keep BPF bands; Up/Down (2,3) keep spatial.
      fallback[0]<=(winner_index>=3'd6&&winner_single)?22'((23'(centre_raw)-23'(winner_band)+23'sd1)>>>1):
                   ((winner_index>=3'd4||winner_index<3'd2)&&winner_single)?22'((23'(centre)-23'(winner_band)+23'sd1)>>>1):spatial;
      temporal[0]<=22'((24'(centre_raw)*24'sd2-24'(previous)-24'(next)+24'sd2)>>>2);
      used_1s_t2[0]<=(winner_index>=3'd6)&&winner_single;
      mw<=mw_next;aw<=agreement_weight(agreement);pair_enable<=pair_ok&&winner_index>=4;
     end
    end
   end
   for(int j=1;j<3;j++)if(pv[j-1])begin
    originals[j]<=originals[j-1];tags[j]<=tags[j-1];choices[j]<=choices[j-1];goods[j]<=goods[j-1];
    used_1s_t2[j]<=used_1s_t2[j-1];
    fallback[j]<=fallback[j-1];temporal[j]<=temporal[j-1];
   end
   if(pv[0])begin
    alpha_product=alpha_mul+22'd512;
    alpha1<=pair_enable?11'(alpha_product>>10):11'd0;
   end
   if(pv[1])begin
    blend_product=blend_mul+35'sd512;
    result2<=23'(fallback[1])+23'(blend_product>>>10);alpha2<=alpha1;
   end
   if(pv[2])begin
    out_c<=25'(result2)<<<3;out_y<=26'(originals[2])-(26'(result2)<<<3);
    out_decision<={originals[2],sat19(fallback[2]),sat19(temporal[2]),alpha2,goods[2]};
    out_tag<=tags[2];out_good<=goods[2];out_choice<=choices[2];out_alpha<=alpha2;out_used_1s_t2<=used_1s_t2[2];
   end
  end
 end
endmodule
