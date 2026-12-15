// Finite RF session with explicit CIC/equalizer/DPLL/event-FIFO drain evidence.
// Bad RF samples retain the existing EFM discontinuity-marker behavior.
module efm_rf_finite(
 input wire fast_clk,clk,reset,active,rf_valid,rf_good,rf_last,rf_break,input wire [9:0] rf_sample,
 input wire [63:0] source_start,output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output logic fault,finished,output wire empty
);
 logic rf_ended,previous_rf,protocol_fault;logic [63:0] cursor;
 wire pipeline_idle,front_fault,word_valid;wire [31:0] dropped;wire loss;
 wire accept=active&&!protocol_fault&&!rf_ended&&rf_valid;
 always_ff @(posedge clk)begin
  if(reset)begin rf_ended<=0;previous_rf<=0;protocol_fault<=0;cursor<=source_start;end
  else if(active)begin
   previous_rf<=rf_valid;
   if((rf_last&&!rf_valid)||(rf_valid&&(previous_rf||rf_ended))||(accept&&cursor==64'hffffffffffffffff&&!rf_last))protocol_fault<=1;
   if(accept)begin cursor<=cursor+1'b1;if(rf_last)rf_ended<=1;end
  end
 end
 efm_rf_transport #(.DEPTH(512)) transport(.fast_clk,.clk,.reset,.stream_break(rf_break&&active),.in_valid(accept),.in_good(rf_good),.in_sample(rf_sample),.source_start,
  .out_ready(out_ready&&active&&!protocol_fault),.out_valid(word_valid),.out_word,.front_fault,
  .dropped_count(dropped),.loss_sticky(loss),.occupancy(),.high_water(),.idle(pipeline_idle));
 wire fault_now=protocol_fault||front_fault;
 // Both exported status bits cross into the CSR clock domain. Register the
 // complete expressions first; no combinational cone before their synchronizers.
 always_ff @(posedge clk or posedge reset)begin
  if(reset)begin fault<=0;finished<=0;end
  else begin
   fault<=fault_now;
   // EOF remains a fact after STOP deasserts active. The packet/timing drain
   // barrier may stay closed until the next coordinated session reset.
   if(active&&rf_ended&&pipeline_idle&&!fault_now)finished<=1;
  end
 end
 assign out_valid=word_valid&&active&&!fault_now;
 assign empty=1'b0; // Even a very short session emits its initial EFM RESET marker.
endmodule
