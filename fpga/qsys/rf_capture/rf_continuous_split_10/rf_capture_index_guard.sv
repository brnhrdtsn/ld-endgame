// Capture-side provenance guard. The source index comes from the ADC, not HPS.
// No ready output: export may fail, but cannot backpressure live playback.
// Origin/fault are session-stable sideband; a bus implementation needs an atomic
// snapshot handshake before HPS may use them. This module has no CDC or CSR.
module rf_capture_index_guard(
 input wire clk,reset,start,enable,source_ok,source_fault,sample_valid,
 input wire [63:0] sample_index,
 output wire accepted_valid,
 output logic origin_valid,output logic [63:0] origin,
 output logic fault,output logic [1:0] fault_code
);
 logic [63:0] expected;
 wire source_bad=!source_ok||source_fault;
 wire index_bad=origin_valid&&sample_index!=expected;
 wire index_wrap=&sample_index;
 assign accepted_valid=enable&&!reset&&!start&&!fault&&!source_bad&&
                       sample_valid&&!index_bad&&!index_wrap;
 always_ff @(posedge clk)begin
  if(reset||start)begin
   origin_valid<=0;origin<=0;expected<=0;fault<=0;fault_code<=0;
  end else if(enable&&!fault)begin
   if(source_bad)begin fault<=1;fault_code<=1;end
   else if(sample_valid&&(index_bad||index_wrap))begin
    fault<=1;fault_code<=index_wrap?2'd3:2'd2;
   end else if(accepted_valid)begin
    if(!origin_valid)begin origin<=sample_index;origin_valid<=1;end
    expected<=sample_index+64'd1;
   end
  end
 end
endmodule
