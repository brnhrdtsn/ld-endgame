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
module bwdif_component #(parameter int PX_BITS = 8, parameter bit FAST_PIPE = 1'b0) (
 input wire clk, reset, in_valid, out_ready,
 output wire in_ready,
 input wire [18*PX_BITS-1:0] taps,
 input wire [1:0] mode,
 output logic out_valid,
 output logic [PX_BITS-1:0] pixel
);
 localparam int VAL_W = PX_BITS + 4;
 localparam int ACC_W = PX_BITS + 18;
 typedef logic signed [VAL_W-1:0] value_t;
 localparam value_t MAX_VAL = (value_t'(1) <<< PX_BITS) - value_t'(1);
 function automatic value_t larger(input value_t a,b);
  return a>b?a:b;
 endfunction
 function automatic value_t smaller(input value_t a,b);
  return a<b?a:b;
 endfunction
 function automatic value_t distance(input value_t a,b);
  return a>b?a-b:b-a;
 endfunction
 wire value_t t[0:17];
 for(genvar i=0;i<18;i++) assign t[i]=$signed({{(VAL_W-PX_BITS){1'b0}},taps[PX_BITS*i+:PX_BITS]});
 wire advance=!out_valid||out_ready;
 value_t near_sum,far_sum,center_sum,inner_sum,outer_sum;
 value_t c,e,mean_before,mean_after,temporal_limit;
 logic [1:0] kind;
 logic high_filter;
 wire take=in_ready&&in_valid;
 wire value_t neighbors=t[0]+t[1];
 wire value_t center_pair=t[10]+t[15];
 wire value_t zero_diff=distance(t[10],t[15]);
 wire value_t prior_diff=(distance(t[4],t[0])+distance(t[5],t[1]))>>>1;
 wire value_t later_diff=(distance(t[6],t[0])+distance(t[7],t[1]))>>>1;
 always_ff @(posedge clk) if(take)begin
  near_sum<=neighbors;far_sum<=t[2]+t[3];
  center_sum<=center_pair;inner_sum<=t[9]+t[14]+t[11]+t[16];
  outer_sum<=t[8]+t[13]+t[12]+t[17];
  c<=t[0];e<=t[1];mean_before<=(t[9]+t[14]+value_t'(1))>>>1;mean_after<=(t[11]+t[16]+value_t'(1))>>>1;
  temporal_limit<=larger(zero_diff>>>1,larger(prior_diff,later_diff));
  high_filter<=mode==0&&distance(t[0],t[1])>zero_diff;
  kind<=mode;
 end

 typedef logic signed [ACC_W-1:0] accum_t;
 wire value_t center=(center_sum+value_t'(1))>>>1;
 wire value_t dc=center-c,de=center-e,b=mean_before-c,f=mean_after-e;
 wire value_t spatial_limit=larger(smaller(dc,smaller(de,larger(b,f))),
                                   -larger(dc,larger(de,smaller(b,f))));

 generate
  if (FAST_PIPE) begin : gen_fast
   // Pipelined 1-component/clock (2-DSP) mode with identical 5-cycle latency and
   // bit-exact output to gen_slow, providing 2x BWDIF throughput for 928x288 PAL 50i.
   logic s1_v, s2_v, s3_v, s4_v;
   assign in_ready = !reset && advance;
   wire signed [17:0] lo_ca = high_filter ? 18'sd4309 : 18'sd5077;
   wire signed [17:0] lo_cb = high_filter ? -18'sd213 : -18'sd981;
   wire [63:0] products_hi, products_lo;
   rf_native_mac pair_hi(.clk,.ena({2'b00,advance}),.accumulate(1'b0),.ax(18'sd5570),.ay(18'(center_sum)),
                         .az(18'd0),.bx(-18'sd3801),.by(18'(inner_sum)),.bz(18'd0),.resulta(products_hi));
   rf_native_mac pair_lo(.clk,.ena({2'b00,advance}),.accumulate(1'b0),.ax(lo_ca),.ay(18'(near_sum)),
                         .az(18'd0),.bx(lo_cb),.by(18'(far_sum)),.bz(18'd0),.resulta(products_lo));
   accum_t outer_term, high_sum, lo_prod_d, interpolated;
   value_t d, limit1, lo2, hi2, lo3, hi3, edge1, edge2, c_d1, e_d1;
   logic edge_mode1, edge_mode2, high_filter_d1;
   logic [1:0] kind_d1;
   always_ff @(posedge clk) if(advance) begin
    if(s1_v) begin
     d<=center;
     limit1<=temporal_limit!=0&&kind<2?larger(temporal_limit,spatial_limit):temporal_limit;
     edge1<=(near_sum+value_t'(1))>>>1;edge_mode1<=kind==1||kind==2;
     outer_term<=(accum_t'(outer_sum)<<<10)-(accum_t'(outer_sum)<<<3);
     high_filter_d1<=high_filter;kind_d1<=kind;c_d1<=c;e_d1<=e;
    end
    if(s2_v) begin
     high_sum<=high_filter_d1?(accum_t'(products_hi)+outer_term+accum_t'(2))>>>2:accum_t'(0);
     lo_prod_d<=accum_t'(products_lo);
     lo2<=kind_d1==3?smaller(c_d1,e_d1):larger(value_t'(0),d-limit1);
     hi2<=kind_d1==3?larger(c_d1,e_d1):smaller(MAX_VAL,d+limit1);
     edge2<=edge1;edge_mode2<=edge_mode1;
    end
    if(s3_v) begin
     interpolated<=edge_mode2?accum_t'(edge2):(lo_prod_d+high_sum+accum_t'(4096))>>>13;
     lo3<=lo2;hi3<=hi2;
    end
    if(s4_v) begin
     if(interpolated<accum_t'(lo3))pixel<=lo3[PX_BITS-1:0];
     else if(interpolated>accum_t'(hi3))pixel<=hi3[PX_BITS-1:0];
     else pixel<=interpolated[PX_BITS-1:0];
    end
   end
   always_ff @(posedge clk)begin
    if(reset)begin s1_v<=0;s2_v<=0;s3_v<=0;s4_v<=0;out_valid<=0;end
    else if(advance)begin
     s1_v<=take;s2_v<=s1_v;s3_v<=s2_v;s4_v<=s3_v;out_valid<=s4_v;
    end
   end
  end else begin : gen_slow
   logic first_issue,second_issue,first_result,second_result,clip_valid;
   assign in_ready=!reset&&advance&&!first_issue;
   // The first issue computes two high-frequency terms. 1016*S is
   // (S<<10)-(S<<3). The second issue uses the same signed sum-of-two DSP.
   wire signed [17:0] coeff_a=second_issue?(high_filter?18'sd4309:18'sd5077):18'sd5570;
   wire signed [17:0] coeff_b=second_issue?(high_filter?-18'sd213:-18'sd981):-18'sd3801;
   wire signed [17:0] arg_a=second_issue?18'(near_sum):18'(center_sum);
   wire signed [17:0] arg_b=second_issue?18'(far_sum):18'(inner_sum);
   wire [63:0] products;
   rf_native_mac pair(.clk,.ena({2'b00,advance}),.accumulate(1'b0),.ax(coeff_a),.ay(arg_a),
                      .az(18'd0),.bx(coeff_b),.by(arg_b),.bz(18'd0),.resulta(products));
   accum_t outer_term,high_sum,interpolated;
   value_t d,limit1,lo2,hi2,lo3,hi3,edge1,edge2;
   logic edge_mode1,edge_mode2;
   always_ff @(posedge clk) if(advance) begin
    if(first_issue) begin
     d<=center;
     limit1<=temporal_limit!=0&&kind<2?larger(temporal_limit,spatial_limit):temporal_limit;
     edge1<=(near_sum+value_t'(1))>>>1;edge_mode1<=kind==1||kind==2;
     outer_term<=(accum_t'(outer_sum)<<<10)-(accum_t'(outer_sum)<<<3);
    end
    if(first_result) begin
     high_sum<=high_filter?(accum_t'(products)+outer_term+accum_t'(2))>>>2:accum_t'(0);
     lo2<=kind==3?smaller(c,e):larger(value_t'(0),d-limit1);
     hi2<=kind==3?larger(c,e):smaller(MAX_VAL,d+limit1);
     edge2<=edge1;edge_mode2<=edge_mode1;
    end
    if(second_result) begin
     interpolated<=edge_mode2?accum_t'(edge2):(accum_t'(products)+high_sum+accum_t'(4096))>>>13;
     lo3<=lo2;hi3<=hi2;
    end
    if(clip_valid) begin
     if(interpolated<accum_t'(lo3))pixel<=lo3[PX_BITS-1:0];
     else if(interpolated>accum_t'(hi3))pixel<=hi3[PX_BITS-1:0];
     else pixel<=interpolated[PX_BITS-1:0];
    end
   end
   always_ff @(posedge clk)begin
    if(reset)begin first_issue<=0;second_issue<=0;first_result<=0;second_result<=0;clip_valid<=0;out_valid<=0;end
    else if(advance)begin
     first_issue<=take;second_issue<=first_issue;first_result<=first_issue;
     second_result<=second_issue;clip_valid<=second_result;out_valid<=clip_valid;
    end
   end
  end
 endgenerate
endmodule
