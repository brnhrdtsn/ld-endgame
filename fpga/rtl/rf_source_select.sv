// Core-clock source ownership. Software stops the audio consumer and drains
// or aborts RF transport before releasing a source; external AXI is never reset.
// Request encodings: 0=off,1=ADC,2=stream. ADC clock lives outside this module.
module rf_source_select #(
 parameter integer DEPTH=256,RESET_CLOCKS=16,RELEASE_CLOCKS=8,
 parameter bit SHARED_INDEX=0
)(
 input wire clk,reset,input wire [1:0] requested,
 input wire adc_valid,input wire [9:0] adc_sample,
 input wire stream_valid,input wire [9:0] stream_sample,
 input wire [63:0] stream_index,input wire stream_last,
 output wire stream_ready,
 output wire out_valid,input wire out_ready,
 output wire [9:0] out_sample,output wire [63:0] out_index,
 output wire out_last,decoder_restart,
 output logic [1:0] selected,output wire busy,fault,
 output wire [$clog2(DEPTH):0] adc_used,adc_high_water,
 output wire [63:0] sample_count
);
 localparam integer CW=$clog2(RESET_CLOCKS+RELEASE_CLOCKS+1);
 typedef enum logic [1:0] {ISOLATE,RELEASE,RUN} state_t;
 state_t state;logic [1:0] target;logic [CW-1:0] count;
 wire adc_overflow,adc_output_valid;wire [9:0] adc_output;
 wire [63:0] adc_index;
 wire legal=requested!=3;
 wire changing=!legal||requested!=target;
 wire running=state==RUN&&!changing&&!reset;
 wire index_fault;
 assign fault=adc_overflow||!legal||index_fault;
 assign busy=state!=RUN||changing;
 assign decoder_restart=reset||state==ISOLATE||changing||fault||target==0;
 wire adc_reset=reset||state!=RUN||changing||target!=1;
 rf_adc_fifo #(.DEPTH(DEPTH),.WITH_INDEX(!SHARED_INDEX)) fifo(.clk,.reset(adc_reset),
  .sample_valid(adc_valid),.sample_data(adc_sample),
  .out_valid(adc_output_valid),.out_ready(out_ready&&running&&target==1),
  .out_data(adc_output),.out_index(adc_index),.overflow(adc_overflow),
  .used(adc_used),.high_water(adc_high_water));
 assign out_valid=running&&!fault&&((target==1&&adc_output_valid)||(target==2&&stream_valid));
 assign out_sample=target==1?adc_output:stream_sample;
 if(SHARED_INDEX)begin: shared_counter
  logic [63:0] count;logic wrapped;
  assign sample_count=count;
  assign out_index=64'd39900000+count;
  assign index_fault=wrapped;
  always_ff @(posedge clk)begin
   if(reset||changing||state==ISOLATE)wrapped<=0;
   else if(out_valid&&out_ready&&(&out_index))wrapped<=1;
   if(decoder_restart)count<=0;
   else if(out_valid&&out_ready)count<=count+1'b1;
  end
 end else begin: separate_counter
  assign out_index=target==1?adc_index:stream_index;
  assign sample_count=0;assign index_fault=0;
 end
 assign out_last=running&&!fault&&target==2&&stream_valid&&stream_last;
 assign stream_ready=running&&!fault&&target==2&&out_ready;
 always_ff @(posedge clk)begin
  if(reset)begin state<=ISOLATE;target<=0;selected<=0;count<=0;end
  else if(changing)begin state<=ISOLATE;target<=legal?requested:2'd0;count<=0;end
  else case(state)
   ISOLATE:if(count==CW'(RESET_CLOCKS-1))begin state<=RELEASE;count<=0;end else count<=count+1'b1;
   RELEASE:if(count==CW'(RELEASE_CLOCKS-1))begin state<=RUN;selected<=target;count<=0;end else count<=count+1'b1;
   RUN:;
   default:state<=ISOLATE;
  endcase
 end
endmodule
