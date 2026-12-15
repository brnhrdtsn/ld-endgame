// Isolated streaming policy. Q8 line period; never estimates from picture content.
module line_speed_guard(input wire clk,reset,in_valid,in_good,input wire[19:0] in_period,
 output logic out_valid,out_measured,output logic[19:0] out_period);
 localparam logic[19:0] NOMINAL=650809,MIN_PERIOD=637793,MAX_PERIOD=663825;
 logic trusted;logic[19:0] accepted,pending;logic[1:0] count;logic[3:0] age;
 wire range_good=in_good&&in_period>=MIN_PERIOD&&in_period<=MAX_PERIOD;
 wire near_accepted=trusted&&age<8&&((in_period>=accepted)?in_period-accepted:accepted-in_period)<=20'd1024;
 wire near_pending=count!=0&&((in_period>=pending)?in_period-pending:pending-in_period)<=20'd256;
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
