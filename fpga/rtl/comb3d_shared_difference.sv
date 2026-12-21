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
 input logic signed [20:0] b_stage6 = 21'sd0,
 output wire [4:0] stage6_addr,
 output logic out_valid,input logic out_ready,
 output logic signed [21:0] out_c,
 output logic [31:0] out_tag
);
 function automatic logic [21:0] mag(input logic signed [21:0] v);
  return v[21] ? 22'(-v):22'(v);
 endfunction
 function automatic logic use_fallback(input logic signed [20:0] a,bv);
  logic [21:0] ma,mbv,difference,total;
  ma=mag(22'(a));
  mbv=mag(22'(bv));
  difference=mag($signed(ma)-$signed(mbv));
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
 // For denom >= 5, reciprocal fits in 20 bits (<= 0x0ccccd), shrinking 2048x24 (3 M20Ks)
 // to 2048x20 (2 M20Ks) with an exact small-denom mux for denom in 0..4 and 2048.
 (* ramstyle="M20K" *) logic [19:0] reciprocal[0:2047];
 initial begin : init_recip
  logic [23:0] tmp_recip[0:2047];
  $readmemh(RECIP_FILE,tmp_recip);
  for(int i=0;i<2048;i++) reciprocal[i]=tmp_recip[i][19:0];
 end
 wire advance=enable&&(!out_valid||out_ready);
 assign in_ready=!reset&&advance;
 logic [6:0] valid;
 // Reuse band_delay in comb3d_board_preprocess for b (eliminating bs[0:6]), and store
 // {p, n, tag[31:30], tag[11:0]} (56 bits = 3 MLABs) across stages 0..4 (-427 FFs).
 logic [2:0] fifo_wp, fifo_rp;
 wire [4:0] ring_rd_addr[0:0];
 wire [55:0] ring_q[0:0];
 assign ring_rd_addr[0] = {2'b00, fifo_rp};
 comb3d_ring #(.WIDTH(56)) pn_tag_delay(
  .clk,
  .write_enable(advance && in_valid && !reset),
  .write_address({2'b00, fifo_wp}),
  .write_data({p, n, in_tag[31:30], in_tag[11:0]}),
  .read_address(ring_rd_addr),
  .read_data(ring_q)
 );
 logic signed [20:0] p5, n5, p6, n6;
 logic [13:0] tag5_act, tag6_act;
 assign stage6_addr = tag6_act[4:0];
 logic [10:0] wp1, wn1;
 wire [11:0] denom = {1'b0, wp1} + {1'b0, wn1};
 logic [19:0] recip_rom_q;
 logic [2:0] recip_small_q;
 logic [22:0] recip2;
 always_comb begin
  case(recip_small_q)
   3'd1: recip2=23'h400000;
   3'd2: recip2=23'h200000;
   3'd3: recip2=23'h155555;
   3'd4: recip2=23'h100000;
   3'd5: recip2=23'h000000;
   3'd6: recip2=23'h000800;
   default: recip2={3'b000,recip_rom_q};
  endcase
 end
 logic [10:0] wp2;
 logic [33:0] ratio_product;
 logic [12:0] ratio3;
 logic zero2,zero3,zero4;
 wire signed [21:0] blend_delta=22'(n5)-22'(p5);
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
  recip_rom_q<=reciprocal[denom[10:0]];
  if(denom[11]) recip_small_q<=3'd6;
  else if(denom[10:0]<=11'd4) recip_small_q<=(denom[2:0]==3'd0)?3'd5:denom[2:0];
  else recip_small_q<=3'd0;
 end

 wire signed [22:0] b_minus_n = 23'(b_stage6) - 23'(n6);
 wire signed [22:0] b_minus_p = 23'(b_stage6) - 23'(p6);

 always_ff @(posedge clk)begin
  if(reset)begin
   valid<=0;out_valid<=0;out_c<=0;out_tag<=0;
   fifo_wp<=3'd0;fifo_rp<=3'd0;
  end
  else if(advance)begin
   valid<={valid[5:0],in_valid};out_valid<=valid[6];
   if(in_valid) fifo_wp<=fifo_wp+3'd1;
   if(valid[2])begin wp1<=saved_wpa[id2];wn1<=saved_wna[id2];end
   if(valid[3])begin wp2<=wp1;zero2<=(wp1==11'd0)&&(wn1==11'd0);end
   if(valid[4])begin
    {p5,n5,tag5_act}<=ring_q[0];
    fifo_rp<=fifo_rp+3'd1;
    ratio_product=wp2*recip2+34'd512;
    ratio3<=(ratio_product>>10)>4096?13'd4096:13'(ratio_product>>10);zero3<=zero2;
   end
   if(valid[5])begin
    {p6,n6,tag6_act}<={p5,n5,tag5_act};
    blend_product=blend_delta*$signed({1'b0,ratio3})+36'sd2048;
    blend4<=23'(blend_product>>>12);zero4<=zero3;
   end
   if(valid[6])begin
    out_tag<={tag6_act[13:12],18'd0,tag6_act[11:0]};
    if(!tag6_act[13])out_c<=22'(b_stage6);
    else if(!zero4)out_c<=22'((b_minus_n+blend4+23'sd1)>>>1);
    else if(use_fallback(p6,n6))
     out_c<=22'((b_minus_n+b_minus_p+23'sd2)>>>2);
    else out_c<=0;
   end
  end
 end
endmodule
