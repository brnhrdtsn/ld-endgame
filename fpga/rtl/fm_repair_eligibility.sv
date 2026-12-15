// Conservative output-time geometry gate. This does NOT authorize a repair by
// itself: the caller must also require the waveform guard and atomically latch
// this result for the complete patch before emitting its first sample.
module fm_repair_eligibility(
 input wire clk,reset,stream_break,vertical_event,
 input wire edge_valid,edge_good,edge_locked,input wire[63:0] edge_index,
 input wire field_valid,field_known,input wire[63:0] field_start,
 input wire[63:0] query_first,input wire[6:0] query_length,
 output wire allowed);
 logic have_edge,line_good,have_field;
 logic[63:0] line_start,saved_field;
 logic[11:0] last_spacing;
 wire[64:0] spacing={1'b0,edge_index}-{1'b0,line_start};
 wire adjacent=have_edge&&spacing>=65'd2422&&spacing<=65'd2662;
 // Fixed conservative interior, valid across the supported H-period range.
 // Because edge_index arrives ~890..1210 RF samples behind query_first (after
 // acausal IIR + sync lowpass), allow the active interior of either the
 // reported line OR the immediately following line using the last measured
 // adjacent line spacing (no future sync prediction required).
 wire[64:0] field_age={1'b0,line_start}-{1'b0,saved_field};
 wire[64:0] offset={1'b0,query_first}-{1'b0,line_start};
 wire[64:0] sp_ext={53'd0,last_spacing};
 wire in_curr=offset>=65'd608&&offset<=65'd2240&&offset+65'(query_length)+65'd95<=65'd2240;
 wire in_next=offset>=sp_ext+65'd608&&offset<=sp_ext+65'd2240&&offset+65'(query_length)+65'd95<=sp_ext+65'd2240;
 assign allowed=!reset&&!stream_break&&!vertical_event&&!field_valid&&!edge_valid&&
  have_field&&line_good&&query_length>=1&&query_length<=96&&
  field_age>=65'd60000&&field_age<=65'd645000&&
  line_start<=64'hffffffffffffe000&&(in_curr||in_next);
 // Entire captured [first-96,first+length+95] window lies within offsets 512..2240.
 // Underflow and high/wrapped timestamps are rejected by the 65-bit differences.
 always_ff @(posedge clk)begin
  if(reset||stream_break)begin
   have_edge<=0;line_good<=0;have_field<=0;line_start<=0;saved_field<=0;last_spacing<=12'd2542;
  end else begin
   if(field_valid)begin have_field<=field_known;saved_field<=field_start;end
   if(vertical_event||field_valid)begin have_edge<=0;line_good<=0;end
   else if(edge_valid)begin
    have_edge<=edge_good&&edge_locked;line_good<=edge_good&&edge_locked&&adjacent;
    if(edge_good&&edge_locked&&adjacent)last_spacing<=spacing[11:0];
    line_start<=edge_index;
   end
  end
 end
endmodule
