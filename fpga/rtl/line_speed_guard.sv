// Isolated streaming policy. Q8 line period; never estimates from picture content.
module line_speed_guard #(parameter bit PAL_MODE = 1'b0)(input wire clk,reset,in_valid,in_good,input wire[19:0] in_period,
 output logic out_valid,out_measured,output logic[19:0] out_period);
 localparam logic[19:0] NOMINAL    = PAL_MODE ? 20'd655360 : 20'd650809;
 localparam logic[19:0] MIN_PERIOD = PAL_MODE ? 20'd642253 : 20'd637793;
 localparam logic[19:0] MAX_PERIOD = PAL_MODE ? 20'd668467 : 20'd663825;
 logic trusted;logic[19:0] accepted,pending;logic[1:0] count;logic[3:0] age;
 wire [20:0] rng_off  = {1'b0, in_period} - {1'b0, MIN_PERIOD};
 wire [20:0] acc_bias = {1'b0, in_period} - {1'b0, accepted} + 21'd1024;
 wire [20:0] pnd_bias = {1'b0, in_period} - {1'b0, pending}  + 21'd256;
 wire range_good = in_good && !rng_off[20] && (rng_off[19:0] <= (MAX_PERIOD - MIN_PERIOD));
 wire near_accepted = trusted && age < 8 && ((acc_bias[20:11] == 10'd0) || (acc_bias == 21'd2048));
 wire near_pending  = count != 0 && ((pnd_bias[20:9] == 12'd0) || (pnd_bias == 21'd512));
 always @(posedge clk)begin
  if(reset)begin trusted<=0;accepted<=NOMINAL;pending<=NOMINAL;count<=0;age<=0;out_valid<=0;out_measured<=0;out_period<=NOMINAL;end
  else begin
   out_valid<=in_valid;
   if(in_valid)begin
    out_measured<=0;out_period<=trusted&&age<8?accepted:NOMINAL;
    if(age<15)age<=age+1'b1;
    if(!range_good)count<=0;
    else if(near_accepted || (near_pending&&count==2))begin
     accepted<=in_period;trusted<=1;age<=0;count<=0;out_period<=in_period;out_measured<=1;
    end else begin
     pending<=in_period;count<=near_pending?count+1'b1:2'd1;
    end
   end
  end
 end
endmodule
