// SPDX-License-Identifier: GPL-3.0-or-later
// Integer RTL port of the adaptive ld-decode / tbc-tools 2D/3D spatial comb
// (originally comb.cpp: Copyright (C) 2018 Chad Page, 2018-2019 Simon Inns,
// 2020-2021 Adam Sampson, 2021 Phillip Blucas).
// Signed Q9 input/output; six neighbouring BPF samples, Q10 weights.
// All stages hold under output backpressure. Reset discards pending tokens.
module comb3d_shared_difference #(
 parameter RECIP_FILE="comb3d_recip.hex"
)(
 input wire fast_clk,input logic clk,reset,input wire enable=1'b1,
 input logic in_valid,output logic in_ready,
 input logic signed [20:0] b,p,n,bl,pl,nl,
 input logic [31:0] in_tag,
 output logic out_valid,input logic out_ready,
 output logic signed [21:0] out_c,
 output logic [31:0] out_tag
);
 function automatic logic [21:0] mag(input logic signed [21:0] v);
  return v[21] ? 22'(-v):22'(v);
 endfunction
 function automatic logic use_fallback(input logic signed [20:0] a,bv);
  logic [21:0] difference,total;
  difference=mag($signed(mag(22'(a)))-$signed(mag(22'(bv))));
  total=mag(22'(a)+22'(bv));
  return 25'(difference)*25'd5<=25'(total);
 endfunction
 function automatic logic signed [27:0] difference(input logic signed [20:0] a,o,al,ol);
  return 28'(10*(28'(mag(22'(mag(22'(a)))-22'(mag(22'(o)))))+
                   28'(mag(22'(mag(22'(al)))-22'(mag(22'(ol)))))))-
                   28'(mag(22'(a)))-28'(mag(22'(ol)));
 endfunction
 function automatic logic [20:0] numerator(input logic signed [27:0] delta);
  if(delta<=0)return 21'd1489500;
  if(delta>=212786)return 0;
  return 21'(28'sd1489500-28'sd7*delta);
 endfunction
 function automatic logic [10:0] weight(input logic [20:0] num);
  logic [30:0] product;
  product=num*10'd721+31'd524288;
  return (product>>20)>=1024?11'd1024:11'(product>>20);
 endfunction
 (* ramstyle="M20K" *) logic [23:0] reciprocal[0:2047];
 initial $readmemh(RECIP_FILE,reciprocal);
 wire advance=enable&&(!out_valid||out_ready);
 assign in_ready=!reset&&advance;
 logic [6:0] valid;
 logic signed [20:0] bs[0:6],ps[0:6],ns[0:6];
 logic [31:0] tag[0:6];
 logic [10:0] wp1, wn1;
 wire [11:0] denom = {1'b0, wp1} + {1'b0, wn1};
 logic [22:0] recip_rom_q;
 logic recip_msb_q;
 wire [22:0] recip2=recip_msb_q?23'h000800:recip_rom_q;
 logic [10:0] wp2;
 logic [33:0] ratio_product;
 logic [12:0] ratio3;
 logic zero2,zero3,zero4;
 wire signed [21:0] blend_delta=22'(ns[5])-22'(ps[5]);
 logic signed [35:0] blend_product;
 logic signed [22:0] blend4;
 // Precompute 3:1 dominance pruning (wpa/wna), denom, and zero1 in fast_clk when n completes
 // so the 240 MHz -> 80 MHz crossing is a single 4:1 mux (<1.3 ns vs 4.167 ns budget).
// One weight pipeline issues both neighbours in consecutive fast slots.
// Up to three accepted pixels can await their weight comparison. Four
// slots retain completed pairs while the core pipeline is stalled.
wire [1:0] slot;
fast_slots schedule(.clk,.fast_clk,.slot);
logic [1:0] write_id,source_id,id1,id2;
logic [20:0] mb,mp,mn,mbl,mpl,mnl;
always_ff @(posedge clk) begin
    if(reset) begin
        write_id<=0;source_id<=0;id1<=0;id2<=0;
    end else if(advance) begin
        if(in_valid) begin
            mb<=21'(mag(22'(b))); mp<=21'(mag(22'(p))); mn<=21'(mag(22'(n)));
            mbl<=21'(mag(22'(bl))); mpl<=21'(mag(22'(pl))); mnl<=21'(mag(22'(nl)));
            source_id<=write_id;
            write_id<=write_id+2'd1;
        end
        if(valid[0]) id1<=source_id;
        if(valid[1]) id2<=id1;
    end
end

wire [20:0] mo=slot==0?mp:mn, mol=slot==0?mpl:mnl;
logic signed [21:0] delta0,delta1;
logic [21:0] abs0,abs1,offset0,offset1,offset2;
logic [22:0] total;
logic signed [27:0] score;
logic [20:0] num;
logic [30:0] scaled;
logic [2:0] destination[0:5];
logic [5:0] busy;
logic [10:0] pair_p;
logic [11:0] pair_p_x3_r;
logic [10:0] saved_wpa[0:3];
logic [10:0] saved_wna[0:3];
wire [10:0] computed  = scaled[30] ? 11'd1024 : {1'b0,scaled[29:20]};
wire [11:0] pair_n_x3 = {1'b0, computed} + {computed, 1'b0};
wire [10:0] wpa_fast  = ({1'b0, computed} > pair_p_x3_r) ? 11'd0 : pair_p;
wire [10:0] wna_fast  = ({1'b0, pair_p}   > pair_n_x3)   ? 11'd0 : computed;
always_ff @(posedge fast_clk) begin
    busy<=reset ? '0 : {busy[4:0],slot!=2};
    destination[0]<={source_id,slot!=0};
    for(int i=1;i<6;i++) destination[i]<=destination[i-1];
    delta0<=$signed({1'b0,mb})-$signed({1'b0,mo});
    delta1<=$signed({1'b0,mbl})-$signed({1'b0,mol});
    offset0<={1'b0,mb}+{1'b0,mol};
    abs0<=mag(delta0);
    abs1<=mag(delta1);
    offset1<=offset0;
    total<={1'b0,abs0}+{1'b0,abs1};
    offset2<=offset1;
    score<=28'(total)*28'sd10-28'(offset2);
    num<=numerator(score);
    scaled<=num*10'd721+31'd524288;
    // Cycle 6 (p): capture pair_p and precompute 3*pair_p; Cycle 7 (n): 3:1 dominance -> saved_wpa/saved_wna.
    // Final 11-bit denom sum (wp1+wn1) runs in the 80 MHz domain (12.5 ns budget) -> removes 3rd adder chain from 240 MHz!
    if(busy[5]) begin
        if(destination[5][0]) begin
            saved_wpa[destination[5][2:1]] <= wpa_fast;
            saved_wna[destination[5][2:1]] <= wna_fast;
        end else begin
            pair_p      <= computed;
            pair_p_x3_r <= {1'b0, computed} + {computed, 1'b0};
        end
    end
end

 // Dedicated unconditional registered ROM read so Quartus infers M20K ROM (not LUT ROM).
 always_ff @(posedge clk) if (advance) begin
  recip_rom_q<=reciprocal[denom[10:0]][22:0];
  recip_msb_q<=denom[11];
 end

 always_ff @(posedge clk)begin
  if(reset)begin valid<=0;out_valid<=0;out_c<=0;out_tag<=0;end
  else if(advance)begin
   valid<={valid[5:0],in_valid};out_valid<=valid[6];
   if(in_valid)begin
    bs[0]<=b;ps[0]<=p;ns[0]<=n;tag[0]<=in_tag;
    
   end
   for(int i=1;i<7;i++)if(valid[i-1])begin
    bs[i]<=bs[i-1];ps[i]<=ps[i-1];ns[i]<=ns[i-1];tag[i]<=tag[i-1];
   end
   if(valid[2])begin wp1<=saved_wpa[id2];wn1<=saved_wna[id2];end
   if(valid[3])begin wp2<=wp1;zero2<=(wp1==11'd0)&&(wn1==11'd0);end
   if(valid[4])begin
    ratio_product=wp2*recip2+34'd512;
    ratio3<=(ratio_product>>10)>4096?13'd4096:13'(ratio_product>>10);zero3<=zero2;
   end
   if(valid[5])begin
    blend_product=blend_delta*$signed({1'b0,ratio3})+36'sd2048;
    blend4<=23'(blend_product>>>12);zero4<=zero3;
   end
   if(valid[6])begin
    out_tag<=tag[6];
    if(!zero4)out_c<=22'((23'(bs[6])-23'(ns[6])+blend4+23'sd1)>>>1);
    else if(use_fallback(ps[6],ns[6]))
     out_c<=22'((23'(bs[6])*23'sd2-23'(ps[6])-23'(ns[6])+23'sd2)>>>2);
    else out_c<=0;
   end
  end
 end
endmodule
