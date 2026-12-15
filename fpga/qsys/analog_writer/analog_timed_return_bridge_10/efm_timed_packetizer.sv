// EFM two-word records -> shared 16KiB audio/timing packet engine.
// source_done is asserted only after producer quiescence and its last word transfer.
// stream_end comes later, after the timing producer's ordered display drain barrier.
module efm_timed_packetizer #(parameter integer FLUSH_CYCLES=80000)(
 input wire clk,reset,enable,source_break,timing_fault,
 input wire [63:0] session,epoch,source_origin,
 input wire in_valid,input wire [63:0] in_word,output wire in_ready,input wire source_done,
 input wire timing_valid,input wire [447:0] timing_data,output wire timing_ready,
 input wire stream_end,output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output wire fault,output wire [3:0] fault_code,output wire ended,drained,output wire [1:0] occupied
);
 logic half,record_valid,partial_fault,source_closed;logic [63:0] low;logic [127:0] record_data;
 wire record_ready,packet_fault;wire [3:0] packet_code;
 assign in_ready=enable&&!reset&&!fault&&!source_done&&!record_valid;
 always_ff @(posedge clk)begin
  if(reset)begin source_closed<=0;half<=0;record_valid<=0;partial_fault<=0;low<=0;record_data<=0;end
  else if(enable)begin
   if(record_valid&&record_ready)record_valid<=0;
   if(source_done&&(half||in_valid))partial_fault<=1;
   if(stream_end&&!source_done)partial_fault<=1;
   // A complete last record may still be waiting for packet-bank capacity.
   // Observe its acceptance before passing the final timing barrier onward.
   if(source_done&&!record_valid&&!half)source_closed<=1;
   if(in_valid&&in_ready)begin
    half<=!half;
    if(!half)low<=in_word;
    else begin record_data<={in_word,low};record_valid<=1;end
   end
  end
 end
 assign fault=packet_fault||partial_fault;
 assign fault_code=partial_fault?4'd12:packet_code;
 audio_timed_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES),.EFM_MODE(1)) packet(
  .source_efm(1'b1),.clk,.reset,.enable,.source_break(source_break||partial_fault),.timing_fault,.session,.epoch,.source_origin,
  .in_valid(1'b0),.in_good(1'b0),.in_last(1'b0),.in_sample(18'sd0),
  .efm_valid(record_valid),.efm_record(record_data),.efm_ready(record_ready),
  .efm_end(source_done&&!record_valid&&!half),.timing_valid,.timing_data,.timing_ready,.stream_end(stream_end&&source_closed),
  .out_word,.out_valid,.out_ready,.fault(packet_fault),.fault_code(packet_code),.ended,.drained,.occupied);
endmodule

// Between-session selection; caller holds source_efm stable through the stream.
module audio_selected_packetizer #(parameter integer FLUSH_CYCLES=80000)(
 input wire clk,reset,enable,source_break,timing_fault,source_efm,
 input wire analog_valid,analog_good,analog_last,input wire signed [17:0] analog_sample,
 input wire [63:0] session,epoch,source_origin,
 input wire in_valid,input wire [63:0] in_word,output wire in_ready,input wire source_done,
 input wire timing_valid,input wire [447:0] timing_data,output wire timing_ready,
 input wire stream_end,output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output wire fault,output wire [3:0] fault_code,output wire ended,drained,output wire [1:0] occupied
);
 logic half,record_valid,partial_fault,source_closed;logic [63:0] low;logic [127:0] record_data;
 wire record_ready,packet_fault;wire [3:0] packet_code;
 assign in_ready=source_efm&&enable&&!reset&&!fault&&!source_done&&!record_valid;
 always_ff @(posedge clk)begin
  if(reset||!source_efm)begin source_closed<=0;half<=0;record_valid<=0;partial_fault<=0;low<=0;record_data<=0;end
  else if(enable)begin
   if(record_valid&&record_ready)record_valid<=0;
   if(source_done&&(half||in_valid))partial_fault<=1;
   if(stream_end&&!source_done)partial_fault<=1;
   // A complete last record may still be waiting for packet-bank capacity.
   // Observe its acceptance before passing the final timing barrier onward.
   if(source_done&&!record_valid&&!half)source_closed<=1;
   if(in_valid&&in_ready)begin
    half<=!half;
    if(!half)low<=in_word;
    else begin record_data<={in_word,low};record_valid<=1;end
   end
  end
 end
 assign fault=packet_fault||partial_fault;
 assign fault_code=partial_fault?4'd12:packet_code;
 audio_timed_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES),.RUNTIME_MODE(1)) packet(
  .source_efm,.clk,.reset,.enable,.source_break(source_break||partial_fault),.timing_fault,.session,.epoch,.source_origin,
  .in_valid(analog_valid),.in_good(analog_good),.in_last(analog_last),.in_sample(analog_sample),
  .efm_valid(record_valid&&source_efm),.efm_record(record_data),.efm_ready(record_ready),
  .efm_end(source_done&&!record_valid&&!half),.timing_valid,.timing_data,.timing_ready,.stream_end(stream_end&&(!source_efm||source_closed)),
  .out_word,.out_valid,.out_ready,.fault(packet_fault),.fault_code(packet_code),.ended,.drained,.occupied);
endmodule
