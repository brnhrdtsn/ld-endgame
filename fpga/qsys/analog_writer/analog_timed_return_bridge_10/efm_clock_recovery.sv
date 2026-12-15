// Q20 event DPLL, 4-bit fractional zero crossing. Max 64 clock ticks/edge.
// NRZI transition polarity is irrelevant. Explicit gaps/faults are not hidden.
module efm_clock_recovery(input logic clk,reset,in_valid,input logic signed [15:0] in_sample,
 input logic [63:0] in_index,output logic out_valid,output logic [3:0] out_t,
 output logic [63:0] out_source_end,output logic [1:0] out_fraction,output logic out_break,fault,output wire idle);
 localparam signed [31:0] NOMINAL=2426248,MIN_PERIOD=2183623,MAX_PERIOD=2668872;
 typedef enum logic [1:0] {IDLE,DIVIDE,TICKS} state_t;state_t state;
 logic signed [15:0] previous;
 logic [15:0] gap,edge_gap;
 logic [16:0] remainder,denominator;logic [17:0] twice;
 logic [3:0] fraction,last_fraction,fraction_next;logic [1:0] divstep;
 logic signed [31:0] reference_time,interval,period,phase,next_time,error,phase_next,period_next,adjustment;
 logic signed [3:0] hysteresis,next_hysteresis;
 logic [3:0] ticks;logic [6:0] iterations;
 (* ramstyle = "MLAB" *) logic [16:0] queue_num[0:3],queue_den[0:3];
 (* ramstyle = "M20K" *) logic [79:0] queue_gs[0:3];
 logic [1:0] read_ptr,write_ptr;logic [2:0] queued;
 wire push=in_valid&&(previous[15]!=in_sample[15]);wire pop=state==IDLE&&queued!=0;
 logic [63:0] edge_source;logic [3:0] edge_fraction;
 assign idle=!reset&&!fault&&state==IDLE&&queued==0&&!in_valid&&!out_valid&&!out_break;
 wire crossing=previous[15]!=in_sample[15];
 logic signed [16:0] difference;
 logic [31:0] magnitude;
 always_comb begin
  difference=$signed({in_sample[15],in_sample})-$signed({previous[15],previous});
  twice={1'b0,remainder}<<1;
  fraction_next={fraction[2:0],twice>={1'b0,denominator}};
  next_time=reference_time+period+phase;
  error=interval-(next_time-(period>>>1));
  magnitude=error<0?32'(-error):32'(error);
  phase_next=$signed((magnitude*32'd5)>>10);if(error<0)phase_next=-phase_next;
  next_hysteresis=0;
  if(error<0)next_hysteresis=hysteresis<0?(hysteresis>-3?hysteresis-1'b1:-4'sd3):-4'sd1;
  else if(error>0)next_hysteresis=hysteresis>0?(hysteresis<3?hysteresis+1'b1:4'sd3):4'sd1;
  adjustment=$signed(magnitude>>13);if(adjustment>242)adjustment=242;if(error<0)adjustment=-adjustment;
  period_next=period;
  if(next_hysteresis>1 || next_hysteresis< -1)period_next=period+adjustment;
  if(period_next<MIN_PERIOD)period_next=MIN_PERIOD;if(period_next>MAX_PERIOD)period_next=MAX_PERIOD;
 end
 always_ff @(posedge clk)begin
  out_valid<=0;out_break<=0;
  if(reset)begin
   state<=IDLE;read_ptr<=0;write_ptr<=0;queued<=0;previous<=0;gap<=0;remainder<=0;denominator<=1;fraction<=0;last_fraction<=0;divstep<=0;
   reference_time<=0;interval<=0;period<=NOMINAL;phase<=0;hysteresis<=0;ticks<=1;iterations<=0;
   edge_fraction<=0;out_source_end<=0;out_fraction<=0;out_t<=0;fault<=0;
  end else if(!fault)begin
   if(in_valid)begin
    previous<=in_sample;if(gap!=65535)gap<=gap+1'b1;
    if(gap==129)out_break<=1;
    if(crossing)gap<=1;
   end
   case({push,pop})
    2'b10:if(queued<4)queued<=queued+1'b1;
    2'b01:queued<=queued-1'b1;
    default:;
   endcase
   if(push)begin
    if(queued==4&&!pop)begin fault<=1;out_break<=1;end
    else begin
     queue_gs[write_ptr]<={gap,in_index-64'd4};
     queue_num[write_ptr]<=previous<0?17'(-$signed({previous[15],previous})):17'(previous);
     queue_den[write_ptr]<=difference<0?17'(-difference):17'(difference);
     write_ptr<=write_ptr+1'b1;
    end
   end
   if(pop)begin
    {edge_gap,edge_source}<=queue_gs[read_ptr];
    remainder<=queue_num[read_ptr];denominator<=queue_den[read_ptr];
    read_ptr<=read_ptr+1'b1;fraction<=0;divstep<=0;state<=DIVIDE;
   end
   if(state==DIVIDE)begin
    remainder<=twice>={1'b0,denominator}?17'(twice-denominator):17'(twice);
    fraction<=fraction_next;
    if(divstep==3)begin
     last_fraction<=fraction_next;edge_fraction<=fraction_next;iterations<=0;
     if(edge_gap>128)begin reference_time<=0;period<=NOMINAL;phase<=0;ticks<=1;hysteresis<=0;state<=IDLE;out_break<=1;end
     else begin interval<=$signed((32'(edge_gap)*16+32'(fraction_next)-32'(last_fraction))<<16);state<=TICKS;end
    end else divstep<=divstep+1'b1;
   end
   if(state==TICKS)begin
    if(interval>=reference_time)begin
     if(iterations==64)begin fault<=1;out_break<=1;state<=IDLE;end
     else begin
      iterations<=iterations+1'b1;reference_time<=next_time;
      if((interval>next_time||ticks<3)&&ticks<11)begin phase<=0;ticks<=ticks+1'b1;end
      else begin
       out_valid<=1;out_t<=ticks;out_source_end<=edge_source+64'(edge_fraction[3:2]);out_fraction<=edge_fraction[1:0];
       ticks<=1;phase<=phase_next;hysteresis<=next_hysteresis;period<=period_next;
      end
     end
    end else begin reference_time<=reference_time-interval;state<=IDLE;end
   end
  end
 end
endmodule
