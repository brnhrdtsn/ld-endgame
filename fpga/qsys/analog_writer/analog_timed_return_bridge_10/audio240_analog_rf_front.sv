// Existing exact40MSPS common FIR with one-output lookahead for arbitrary RF EOF.
module analog_rf_front(
 input wire fast_clk,clk,reset,active,rf_valid,rf_good,rf_last,rf_break,
 input wire [9:0] rf_sample,
 output wire [19:0] out_data,output wire out_valid,input wire out_ready,
 output logic fault,finished,empty
);
 logic [2:0] phase;logic pending,rf_ended,previous_rf,held;
 logic [17:0] held_sample;logic held_good;
 wire common_valid,common_good,common_overrun;wire signed [17:0] common_sample;
 wire accept=active&&!fault&&!rf_ended&&rf_valid;
 audio_fir_240 common_filter(.fast_clk,
  .clk,.reset,.in_valid(accept),.in_good(rf_good),.in_sample(11'($signed({1'b0,rf_sample,1'b0})-12'sd1023)),
  .out_valid(common_valid),.out_good(common_good),.out_sample(common_sample),.overrun(common_overrun));
 wire final_sample=rf_ended&&!pending&&!common_valid;
 assign out_valid=active&&!fault&&!finished&&held&&(common_valid||final_sample);
 assign out_data={final_sample,held_good,held_sample};
 always_ff @(posedge clk)begin
  if(reset)begin phase<=0;pending<=0;rf_ended<=0;previous_rf<=0;held<=0;held_sample<=0;held_good<=0;fault<=0;finished<=0;empty<=0;end
  else if(active&&!fault)begin
   previous_rf<=rf_valid;
   if(rf_break||(rf_last&&!rf_valid)||(rf_valid&&(previous_rf||rf_ended))||common_overrun)fault<=1;
   if(common_valid)begin
    pending<=0;
    if(held&&!out_ready)fault<=1;
    held<=1;held_sample<=common_sample;held_good<=common_good;
   end
   if(accept)begin
    if(phase==4)begin phase<=0;pending<=1;end else phase<=phase+1'b1;
    if(rf_last)rf_ended<=1;
   end
   if(final_sample&&!finished)begin
    if(!held)begin finished<=1;empty<=1;end
    else if(out_ready)begin held<=0;finished<=1;end
    else fault<=1;
   end
  end
 end
endmodule
