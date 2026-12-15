// Exact field winner-region statistic. Input is accepted first-pass output.
// No division: outputs a smooth 9-level gain (0..8 = 0..100%) tapering linearly
// from mean(difference)=4096 (2.0 IRE, gain=8) to 6144 (3.0 IRE, gain=0) so slow
// pans transition smoothly between 3D and 2D comb instead of snapping on/off.
module comb3d_scene_gate(
 input wire clk,reset,cancel,start,
 input wire sample_valid,sample_region,sample_supported,sample_last,
 input wire [23:0] difference_previous,difference_next,
 output logic result_valid,output logic pair_good,
 output logic [3:0] pair_gain,
 output logic [17:0] region_count,output logic [41:0] sum_previous,sum_next,
 output logic fault
);
 logic active;
 logic [10:0] bad_count;
 wire take=sample_valid&&(active||start)&&!cancel;
 wire region=take&&sample_region&&sample_supported;
 wire [10:0] bad_next=(start?11'd0:bad_count)+((!sample_supported&&bad_count<11'd1024)?11'd1:11'd0);
 wire [18:0] count_next=(start?19'd0:{1'b0,region_count})+19'(region);
 wire [42:0] previous_next=(start?43'd0:{1'b0,sum_previous})+(region?43'(difference_previous):43'd0);
 wire [42:0] next_next=(start?43'd0:{1'b0,sum_next})+(region?43'(difference_next):43'd0);
 wire [42:0] max_sum = (previous_next >= next_next) ? previous_next : next_next;
 // 8 equal steps of 256*count from 4096*count (gain=8) to 5888*count (gain=1), >5888 -> gain=0.
 // Exact ceiling division by 256 reduces 8x 43-bit parallel adders/comparators to 3x 22-bit steps.
 wire [34:0] max_hi   = max_sum[42:8] + {34'd0, |max_sum[7:0]};
 wire [34:0] base_hi  = {12'd0, count_next, 4'd0};
 wire [34:0] max_lim  = base_hi + {13'd0, count_next, 3'd0} - {16'd0, count_next}; // 23 * count_next
 logic [3:0] computed_gain;
 always_comb begin
  if (max_hi <= base_hi) begin
   computed_gain = 4'd8;
  end else if (max_hi > max_lim) begin
   computed_gain = 4'd0;
  end else begin
   logic [21:0] r0, r1, r2, c1, c2, c4;
   logic [2:0] q;
   c1 = {3'd0, count_next};
   c2 = {2'd0, count_next, 1'b0};
   c4 = {1'd0, count_next, 2'b0};
   r0 = 22'(max_hi - base_hi);
   if (r0 > c4) begin q[2] = 1'b1; r1 = r0 - c4; end else begin q[2] = 1'b0; r1 = r0; end
   if (r1 > c2) begin q[1] = 1'b1; r2 = r1 - c2; end else begin q[1] = 1'b0; r2 = r1; end
   q[0] = (r2 > c1);
   computed_gain = 4'd7 - {1'b0, q};
  end
 end
 wire stats_ok = !fault&&(bad_next<11'd1024)&&!count_next[18]&&!previous_next[42]&&!next_next[42];
 always_ff @(posedge clk)begin
  result_valid<=0;
  if(reset)begin
   active<=0;bad_count<=0;pair_good<=0;pair_gain<=0;region_count<=0;sum_previous<=0;sum_next<=0;fault<=0;
  end else if(cancel)begin active<=0;bad_count<=0;pair_good<=0;pair_gain<=0;end
  else begin
   if(start)begin
    if(active)fault<=1;
    active<=1;bad_count<=0;region_count<=0;sum_previous<=0;sum_next<=0;
   end
   if(sample_valid&&!active&&!start)fault<=1;
   if(take)begin
    region_count<=count_next[17:0];sum_previous<=previous_next[41:0];sum_next<=next_next[41:0];
    bad_count<=bad_next;
    if(count_next[18]||previous_next[42]||next_next[42])fault<=1;
    if(sample_last)begin
     active<=0;result_valid<=1;
     pair_gain<=stats_ok ? computed_gain : 4'd0;
     pair_good<=stats_ok && (computed_gain != 4'd0);
    end
   end
  end
 end
endmodule
