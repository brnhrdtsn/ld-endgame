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
 wire consume_beat,pkt_valid,bad_epoch;
 wire [34:0] cdc_q;
 logic [1:0] rx_idx;
 logic [63:0] rx_rf;
 logic [31:0] rx_epoch_lo;
 logic rx_parity;
 logic closing,marker_seen,late_core_event;
 // Closing crosses to a domain that can resume first: clear even if core clock stops.
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin closing<=0;marker_seen<=0;late_core_event<=0;end
  else begin
   if(close_request)closing<=1;
   if(closing&&(edge_valid||field_valid))late_core_event<=1;
   if(pkt_valid&&!bad_epoch&&cdc_q[32])marker_seen<=1;
  end
 end
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic close_meta,close_sync;
 always_ff @(posedge pixel_clk or posedge pixel_reset)begin
  if(pixel_reset)begin close_meta<=0;close_sync<=0;end
  else begin close_meta<=closing;close_sync<=close_meta;end
 end
 // Serialize 59.94 Hz 130-bit VSYNC event into 4 x 35-bit beats (1 M20K instead of 4 M20Ks, DEPTH=16 preserved).
 logic pixel_closed,tx_busy,tx_marker,tx_parity;
 logic [1:0] tx_idx;
 logic [31:0] tx_rf_hi;
 wire send_marker=close_sync&&display_idle&&!display_event&&!display_start&&!pixel_closed&&!tx_busy;
 wire pixel_start=!pixel_closed&&!tx_busy&&(display_event||send_marker);
 wire cdc_ready,cdc_available;
 logic [34:0] cdc_in;
 always_comb begin
  if(!tx_busy)     cdc_in={2'd0,1'b0,send_marker?32'd0:event_rf[31:0]};
  else if(tx_idx==2'd1) cdc_in={2'd1,tx_parity,tx_rf_hi};
  else if(tx_idx==2'd2) cdc_in={2'd2,1'b0,pixel_epoch[31:0]};
  else             cdc_in={2'd3,tx_marker,pixel_epoch[63:32]};
 end
 wire cdc_valid=tx_busy||pixel_start;
 always_ff @(posedge pixel_clk)begin
  if(pixel_reset)begin
   pixel_closed<=0;tx_busy<=0;tx_idx<=0;tx_marker<=0;tx_parity<=0;tx_rf_hi<=0;
  end else if(!tx_busy)begin
   if(pixel_start&&cdc_ready)begin
    tx_busy<=1'b1;tx_idx<=2'd1;tx_marker<=send_marker;
    tx_parity<=send_marker?1'b0:event_parity;
    tx_rf_hi<=send_marker?32'd0:event_rf[63:32];
    if(send_marker)pixel_closed<=1'b1;
   end
  end else if(cdc_ready)begin
   if(tx_idx==2'd3)begin tx_busy<=1'b0;tx_idx<=2'd0;end
   else tx_idx<=tx_idx+2'd1;
  end
 end
 logic pixel_overflow;
 always_ff @(posedge pixel_clk)begin
  if(pixel_reset)pixel_overflow<=0;
  else if(!pixel_closed&&display_event&&(tx_busy||!cdc_ready))pixel_overflow<=1;
 end
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic overflow_meta,overflow_sync;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin overflow_meta<=0;overflow_sync<=0;end
  else begin overflow_meta<=pixel_overflow;overflow_sync<=overflow_meta;end
 end
 logic startup,mismatch;wire collector_fault;
 assign fault=collector_fault||overflow_sync||mismatch||late_core_event;
 assign consume_beat=cdc_available&&!core_reset&&!startup&&!fault;
 wire seq_bad=consume_beat&&(cdc_q[34:33]!=rx_idx);
 assign pkt_valid=consume_beat&&!seq_bad&&(rx_idx==2'd3);
 assign bad_epoch=pkt_valid&&({cdc_q[31:0],rx_epoch_lo}!=core_epoch);
 always_ff @(posedge core_clk)begin
  if(core_reset)begin
   startup<=1;mismatch<=0;rx_idx<=0;rx_rf<=0;rx_epoch_lo<=0;rx_parity<=0;
  end else begin
   startup<=0;
   if(seq_bad||bad_epoch)mismatch<=1;
   else if(consume_beat)begin
    case(rx_idx)
     2'd0:begin rx_rf[31:0]<=cdc_q[31:0];rx_idx<=2'd1;end
     2'd1:begin rx_rf[63:32]<=cdc_q[31:0];rx_parity<=cdc_q[32];rx_idx<=2'd2;end
     2'd2:begin rx_epoch_lo<=cdc_q[31:0];rx_idx<=2'd3;end
     default:rx_idx<=2'd0;
    endcase
   end
  end
 end
 assign closed=marker_seen&&level==0&&!out_valid&&!fault&&!core_reset&&!startup;
 video_cdc_fifo #(.WIDTH(35)) crossing(.aclr,.wrclk(pixel_clk),.rdclk(core_clk),.wrreset(pixel_reset),.rdreset(core_reset),
  .data(cdc_in),.valid(cdc_valid),.ready(cdc_ready),.q(cdc_q),.available(cdc_available),.take(consume_beat));
 audio_timing_events #(.PROBE_ENABLE(PROBE_ENABLE),.DEPTH(DEPTH)) collector(.probe_snapshot,.probe_cycles,.clk(core_clk),.reset(core_reset),.restart(startup),.restart_epoch(core_epoch),
  .stream_break(stream_break||overflow_sync||mismatch||seq_bad||bad_epoch||late_core_event),
  .edge_valid,.edge_good,.edge_locked,.edge_rf,.edge_phase,.field_valid,.field_good,.field_rf,
  .display_valid(pkt_valid&&!bad_epoch&&!cdc_q[32]),.display_parity(rx_parity),.display_rf(rx_rf),
  .out_valid,.out_ready,.out_data,.active(),.fault(collector_fault),.level,.overflows);
endmodule
