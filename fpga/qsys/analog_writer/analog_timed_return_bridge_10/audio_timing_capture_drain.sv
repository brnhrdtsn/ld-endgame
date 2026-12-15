// Drainable video provenance capture; ordered pixel-domain EOF barrier.
// Epochs must be loaded while both domains are held in coordinated reset.
// Each new stream needs coordinated FIFO/reset flushing; no unilateral restart.
module audio_timing_capture_drain #(parameter bit PROBE_ENABLE=0,parameter integer DEPTH=512,AW=$clog2(DEPTH))(
 input wire [258:0] probe_snapshot,output wire [63:0] probe_cycles,
 input wire aclr,core_clk,pixel_clk,core_reset,pixel_reset,
 input wire [63:0] core_epoch,pixel_epoch,input wire stream_break,
 input wire close_request,output wire closed,
 input wire edge_valid,edge_good,edge_locked,input wire [63:0] edge_rf,input wire [7:0] edge_phase,
 input wire field_valid,field_good,input wire [63:0] field_rf,
 input wire signal_lost,display_idle,display_start,hdmi_de,display_parity,input wire [63:0] display_rf,
 output wire out_valid,input wire out_ready,output wire [447:0] out_data,
 output wire fault,output wire [AW:0] level,output wire [31:0] overflows
);
 wire display_event,event_parity;wire [63:0] event_rf;
 audio_video_events qualify(.pixel_clk,.reset(pixel_reset),.signal_lost,.display_idle,.display_start,.hdmi_de,
  .parity(display_parity),.field_rf(display_rf),.valid(display_event),.out_parity(event_parity),.out_rf(event_rf));
 wire consume,bad_epoch;wire [129:0] cdc_data;
 logic closing,marker_seen,late_core_event;
 // Closing crosses to a domain that can resume first: clear even if core clock stops.
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin closing<=0;marker_seen<=0;late_core_event<=0;end
  else begin
   if(close_request)closing<=1;
   if(closing&&(edge_valid||field_valid))late_core_event<=1;
   if(consume&&!bad_epoch&&cdc_data[129])marker_seen<=1;
  end
 end
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic close_meta,close_sync;
 always_ff @(posedge pixel_clk or posedge pixel_reset)begin
  if(pixel_reset)begin close_meta<=0;close_sync<=0;end
  else begin close_meta<=closing;close_sync<=close_meta;end
 end
 logic pixel_closed;
 wire send_marker=close_sync&&display_idle&&!display_event&&!display_start&&!pixel_closed;
 wire pixel_valid=!pixel_closed&&(display_event||send_marker);
 wire cdc_ready,cdc_available;
 always_ff @(posedge pixel_clk)begin
  if(pixel_reset)pixel_closed<=0;
  else if(send_marker&&cdc_ready)pixel_closed<=1;
 end
 logic pixel_overflow;
 always_ff @(posedge pixel_clk)begin
  if(pixel_reset)pixel_overflow<=0;
  else if(!pixel_closed&&display_event&&!cdc_ready)pixel_overflow<=1;
 end
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic overflow_meta,overflow_sync;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin overflow_meta<=0;overflow_sync<=0;end
  else begin overflow_meta<=pixel_overflow;overflow_sync<=overflow_meta;end
 end
 logic startup,mismatch;wire collector_fault;
 always_ff @(posedge core_clk)begin
  if(core_reset)begin startup<=1;mismatch<=0;end
  else begin
   startup<=0;
   if(cdc_available&&!startup&&cdc_data[128:65]!=core_epoch)mismatch<=1;
  end
 end
 assign bad_epoch=cdc_available&&cdc_data[128:65]!=core_epoch;
 assign fault=collector_fault||overflow_sync||mismatch||late_core_event;
 assign closed=marker_seen&&level==0&&!out_valid&&!fault&&!core_reset&&!startup;
 assign consume=cdc_available&&!core_reset&&!startup&&!fault;
 video_cdc_fifo #(.WIDTH(130)) crossing(.aclr,.wrclk(pixel_clk),.rdclk(core_clk),.wrreset(pixel_reset),.rdreset(core_reset),
  .data({send_marker,pixel_epoch,send_marker?1'b0:event_parity,send_marker?64'd0:event_rf}),.valid(pixel_valid),.ready(cdc_ready),.q(cdc_data),.available(cdc_available),.take(consume));
 audio_timing_events #(.PROBE_ENABLE(PROBE_ENABLE),.DEPTH(DEPTH)) collector(.probe_snapshot,.probe_cycles,.clk(core_clk),.reset(core_reset),.restart(startup),.restart_epoch(core_epoch),
  .stream_break(stream_break||overflow_sync||mismatch||bad_epoch||late_core_event),
  .edge_valid,.edge_good,.edge_locked,.edge_rf,.edge_phase,.field_valid,.field_good,.field_rf,
  .display_valid(consume&&!bad_epoch&&!cdc_data[129]),.display_parity(cdc_data[64]),.display_rf(cdc_data[63:0]),
  .out_valid,.out_ready,.out_data,.active(),.fault(collector_fault),.level,.overflows);
endmodule
