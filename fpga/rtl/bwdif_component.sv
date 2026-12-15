// SPDX-License-Identifier: LGPL-2.1-or-later
// Fixed-point RTL implementation of the BWDIF deinterlacing filter.
// Filter coefficients and spatial/temporal clamping follow FFmpeg's BWDIF/YADIF
// implementation (Copyright (C) 2016 Thomas Mundt, Copyright (C) 2006 Michael Niedermayer).
//
// One component of one missing scanline. RGB shares this unit in time.
// Input tap bytes, least significant first, in progressive-row coordinates:
// center field at -1,+1,-3,+3; same parity t-2 then t+2 at -1,+1;
// opposite parity t-1 then t+1 at offsets -4,-2,0,+2,+4.
// mode 0 interior, 1 edge with spatial check, 2 outer edge, 3 history-free.
module bwdif_component (
 input wire clk, reset, in_valid, out_ready,
 output wire in_ready,
 input wire [143:0] taps,
 input wire [1:0] mode,
 output logic out_valid,
 output logic [7:0] pixel
);
 typedef logic signed [10:0] value_t;
 function automatic value_t larger(input value_t a,b);
  return a>b?a:b;
 endfunction
 function automatic value_t smaller(input value_t a,b);
  return a<b?a:b;
 endfunction
 function automatic value_t distance(input value_t a,b);
  return a>b?a-b:b-a;
 endfunction
 wire signed [10:0] t[0:17];
 for(genvar i=0;i<18;i++) assign t[i]=$signed({3'b0,taps[8*i+:8]});
 wire advance=!out_valid||out_ready;
 logic first_issue,second_issue,first_result,second_result,clip_valid;
 assign in_ready=!reset&&advance&&!first_issue;
 wire take=in_ready&&in_valid;

 value_t near_sum,far_sum,center_sum,inner_sum,outer_sum;
 value_t c,e,mean_before,mean_after,temporal_limit;
 logic [1:0] kind;
 logic high_filter;
 wire [8:0] neighbors=t[0]+t[1];
 wire signed [10:0] center_pair=t[10]+t[15];
 wire signed [10:0] zero_diff=distance(t[10],t[15]);
 wire signed [10:0] prior_diff=(distance(t[4],t[0])+distance(t[5],t[1]))>>>1;
 wire signed [10:0] later_diff=(distance(t[6],t[0])+distance(t[7],t[1]))>>>1;
 always_ff @(posedge clk) if(take)begin
  near_sum<=value_t'({1'b0,neighbors});far_sum<=t[2]+t[3];
  center_sum<=center_pair;inner_sum<=t[9]+t[14]+t[11]+t[16];
  outer_sum<=t[8]+t[13]+t[12]+t[17];
  c<=t[0];e<=t[1];mean_before<=(t[9]+t[14]+11'sd1)>>>1;mean_after<=(t[11]+t[16]+11'sd1)>>>1;
  temporal_limit<=larger(zero_diff>>>1,larger(prior_diff,later_diff));
  high_filter<=mode==0&&distance(t[0],t[1])>zero_diff;
  kind<=mode;
 end

 // The first issue computes two high-frequency terms. 1016*S is
 // (S<<10)-(S<<3). The second issue uses the same signed sum-of-two DSP.
 wire signed [17:0] coeff_a=second_issue?(high_filter?18'sd4309:18'sd5077):18'sd5570;
 wire signed [17:0] coeff_b=second_issue?(high_filter?-18'sd213:-18'sd981):-18'sd3801;
 wire signed [17:0] arg_a=second_issue?18'(near_sum):18'(center_sum);
 wire signed [17:0] arg_b=second_issue?18'(far_sum):18'(inner_sum);
 wire [63:0] products;
 rf_native_mac pair(.clk,.ena({2'b00,advance}),.accumulate(1'b0),.ax(coeff_a),.ay(arg_a),
                    .az(18'd0),.bx(coeff_b),.by(arg_b),.bz(18'd0),.resulta(products));
 typedef logic signed [24:0] accum_t;
 accum_t outer_term,high_sum,interpolated;
 value_t d,limit1,lo2,hi2,lo3,hi3,edge1,edge2;
 logic edge_mode1,edge_mode2;
 wire signed [10:0] center=(center_sum+11'sd1)>>>1;
 wire signed [10:0] dc=center-c,de=center-e,b=mean_before-c,f=mean_after-e;
 wire signed [10:0] spatial_limit=larger(smaller(dc,smaller(de,larger(b,f))),
                                          -larger(dc,larger(de,smaller(b,f))));
 always_ff @(posedge clk) if(advance) begin
  if(first_issue) begin
   d<=center;
   limit1<=temporal_limit!=0&&kind<2?larger(temporal_limit,spatial_limit):temporal_limit;
   edge1<=(near_sum+11'sd1)>>>1;edge_mode1<=kind==1||kind==2;
   outer_term<=(accum_t'(outer_sum)<<<10)-(accum_t'(outer_sum)<<<3);
  end
  if(first_result) begin
   high_sum<=high_filter?(accum_t'(products)+outer_term+25'sd2)>>>2:25'sd0;
   lo2<=kind==3?smaller(c,e):larger(0,d-limit1);
   hi2<=kind==3?larger(c,e):smaller(255,d+limit1);
   edge2<=edge1;edge_mode2<=edge_mode1;
  end
  if(second_result) begin
   interpolated<=edge_mode2?accum_t'(edge2):(accum_t'(products)+high_sum+25'sd4096)>>>13;
   lo3<=lo2;hi3<=hi2;
  end
  if(clip_valid) begin
   if(interpolated<accum_t'(lo3))pixel<=lo3[7:0];
   else if(interpolated>accum_t'(hi3))pixel<=hi3[7:0];
   else pixel<=interpolated[7:0];
  end
 end
 always_ff @(posedge clk)begin
  if(reset)begin first_issue<=0;second_issue<=0;first_result<=0;second_result<=0;clip_valid<=0;out_valid<=0;end
  else if(advance)begin
   first_issue<=take;second_issue<=first_issue;first_result<=first_issue;
   second_result<=second_issue;clip_valid<=second_result;out_valid<=clip_valid;
  end
 end
endmodule
