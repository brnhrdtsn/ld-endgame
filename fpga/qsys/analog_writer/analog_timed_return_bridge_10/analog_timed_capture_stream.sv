// Common FIR samples + actual video provenance -> one ASH1 stream in bus domain.
// All three resets/FIFOs must be flushed together; metadata is stable during run.
// close_request is core-domain, after RF tail AND last sync/field input. Pixel
// capture waits for display_idle then sends an ordered barrier. Not a timeout.
module analog_timed_capture_stream #(parameter bit PROBE_ENABLE=0,
 parameter integer TIMING_DEPTH=512,FLUSH_CYCLES=80000,parameter bit EFM_MODE=0,RUNTIME_MODE=0
)(
 input wire [258:0] probe_snapshot,output wire [63:0] probe_cycles,
 input wire source_efm,
 input wire aclr,core_clk,pixel_clk,bus_clk,core_reset,pixel_reset,bus_reset,
 input wire [63:0] session,epoch,pixel_epoch,source_origin,
 input wire source_break,close_request,
 input wire efm_valid,efm_done,input wire [63:0] efm_word,output wire efm_ready,
 input wire in_valid,in_good,in_last,input wire signed [17:0] in_sample,
 input wire edge_valid,edge_good,edge_locked,input wire [63:0] edge_rf,input wire [7:0] edge_phase,
 input wire field_valid,field_good,input wire [63:0] field_rf,
 input wire signal_lost,display_idle,display_start,hdmi_de,display_parity,input wire [63:0] display_rf,
 output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output wire core_fault,bus_fault,timing_closed,core_drained
);
 wire selected_efm=RUNTIME_MODE?source_efm:EFM_MODE;
 logic rf_ended,premature_close;
 always_ff @(posedge core_clk)begin
  if(core_reset)begin rf_ended<=0;premature_close<=0;end
  else begin
   if(selected_efm?efm_done:(in_valid&&in_last))rf_ended<=1;
   if(close_request&&!rf_ended&&!(selected_efm&&efm_done))premature_close<=1;
  end
 end
 wire timing_valid,timing_ready,timing_fault;wire [447:0] timing_data;
 audio_timing_capture_drain #(.PROBE_ENABLE(PROBE_ENABLE),.DEPTH(TIMING_DEPTH)) timing(.probe_snapshot,.probe_cycles,
  .aclr,.core_clk,.pixel_clk,.core_reset,.pixel_reset,.core_epoch(epoch),.pixel_epoch,
  .stream_break(source_break||premature_close),.close_request(close_request&&rf_ended),.closed(timing_closed),
  .edge_valid,.edge_good,.edge_locked,.edge_rf,.edge_phase,.field_valid,.field_good,.field_rf,
  .signal_lost,.display_idle,.display_start,.hdmi_de,.display_parity,.display_rf,
  .out_valid(timing_valid),.out_ready(timing_ready),.out_data(timing_data),.fault(timing_fault),.level(),.overflows());
 wire packet_fault,packet_valid,packet_ready,packet_ended;wire [3:0] packet_fault_code;wire [63:0] packet_word;
 generate if(RUNTIME_MODE)begin: selected_packet
 audio_selected_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES)) packet(
  .clk(core_clk),.reset(core_reset),.enable(1'b1),.source_efm,
  .source_break(source_break||premature_close),.timing_fault,.session,.epoch,.source_origin,
  .analog_valid(in_valid),.analog_good(in_good),.analog_last(in_last),.analog_sample(in_sample),
  .in_valid(efm_valid),.in_word(efm_word),.in_ready(efm_ready),.source_done(efm_done),
  .timing_valid,.timing_data,.timing_ready,.stream_end(timing_closed),
  .out_word(packet_word),.out_valid(packet_valid),.out_ready(packet_ready),
  .fault(packet_fault),.fault_code(packet_fault_code),.ended(packet_ended),.drained(core_drained),.occupied());
 end else if(!EFM_MODE)begin: analog_packet
 assign efm_ready=0;
 analog_timed_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES)) packet(
  .clk(core_clk),.reset(core_reset),.enable(1'b1),.source_break(source_break||premature_close),.timing_fault,
  .session,.epoch,.source_origin,.in_valid,.in_good,.in_last,.in_sample,
  .timing_valid,.timing_data,.timing_ready,.stream_end(timing_closed),
  .out_word(packet_word),.out_valid(packet_valid),.out_ready(packet_ready),
  .fault(packet_fault),.fault_code(packet_fault_code),.ended(packet_ended),.drained(core_drained),.occupied());
 end else begin: digital_packet
 efm_timed_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES)) packet(
  .clk(core_clk),.reset(core_reset),.enable(1'b1),.source_break(source_break||premature_close),.timing_fault,
  .session,.epoch,.source_origin,.in_valid(efm_valid),.in_word(efm_word),.in_ready(efm_ready),.source_done(efm_done),
  .timing_valid,.timing_data,.timing_ready,.stream_end(timing_closed),
  .out_word(packet_word),.out_valid(packet_valid),.out_ready(packet_ready),
  .fault(packet_fault),.fault_code(packet_fault_code),.ended(packet_ended),.drained(core_drained),.occupied());
 end endgenerate
 assign core_fault=packet_fault||timing_fault||premature_close;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic fault_meta,fault_sync;
 // Register the aggregate fault before it crosses domains; no combinational CDC.
 logic core_fault_registered;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)core_fault_registered<=0;
  else core_fault_registered<=core_fault;
 end
 always_ff @(posedge bus_clk or posedge bus_reset)begin
  if(bus_reset)begin fault_meta<=0;fault_sync<=0;end
  else begin fault_meta<=core_fault_registered;fault_sync<=fault_meta;end
 end
 assign bus_fault=fault_sync;
 // Two-beat 16x33 CDC transport (1 M20K instead of 2 M20Ks, DEPTH=16 preserved).
 logic tx_hi_pending;logic [31:0] tx_hi_data;
 wire fifo_in_ready,available;
 wire [32:0] fifo_q;
 assign packet_ready=!tx_hi_pending&&fifo_in_ready;
 wire fifo_in_valid=!core_fault&&(tx_hi_pending||packet_valid);
 wire [32:0] fifo_in_data=tx_hi_pending?{1'b1,tx_hi_data}:{1'b0,packet_word[31:0]};
 always_ff @(posedge core_clk)begin
  if(core_reset||core_fault)begin tx_hi_pending<=1'b0;tx_hi_data<=32'd0;end
  else if(!tx_hi_pending&&packet_valid&&fifo_in_ready)begin
   tx_hi_pending<=1'b1;tx_hi_data<=packet_word[63:32];
  end else if(tx_hi_pending&&fifo_in_ready)begin
   tx_hi_pending<=1'b0;
  end
 end
 logic rx_have_lo;logic [31:0] rx_lo;
 wire pop_lo=!rx_have_lo&&available&&!bus_fault;
 wire pop_hi=rx_have_lo&&available&&!bus_fault&&out_ready;
 always_ff @(posedge bus_clk)begin
  if(bus_reset||bus_fault)begin rx_have_lo<=1'b0;rx_lo<=32'd0;end
  else if(pop_lo)begin rx_have_lo<=1'b1;rx_lo<=fifo_q[31:0];end
  else if(pop_hi)begin rx_have_lo<=1'b0;end
 end
 video_cdc_fifo #(.WIDTH(33)) words(
  .aclr,.wrclk(core_clk),.rdclk(bus_clk),.wrreset(core_reset),.rdreset(bus_reset),
  .data(fifo_in_data),.valid(fifo_in_valid),.ready(fifo_in_ready),
  .q(fifo_q),.available,.take(pop_lo||pop_hi));
 assign out_word={fifo_q[31:0],rx_lo};
 assign out_valid=rx_have_lo&&available&&!bus_fault;
 // core_drained means the packetizer handed off all words, NOT that the bus
 // FIFO, AXI endpoint, or physical memory is drained. Final credit proves EOF.
endmodule
