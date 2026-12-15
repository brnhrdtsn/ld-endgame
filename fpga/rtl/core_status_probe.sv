// Diagnostic selection only: no source bit drives decoder or transport control.
// CDG1: source[1:0] selects page; probe = {6'h15, echoed page, 128-bit data}.
module core_status_pages(
 input wire [1:0] page,
 input wire [127:0] audio_status,
 input wire [103:0] stream_status,
 input wire [127:0] video_core_diagnostic,
 input wire [65:0] repair_status,
 output logic [135:0] probe
);
 always_comb begin
  probe={6'h15,page,128'd0};
  case(page)
   2'd0:probe[127:0]=audio_status;
   2'd1:probe[103:0]=stream_status;
   2'd2:probe[65:0]=repair_status;
   2'd3:probe[127:0]=video_core_diagnostic;
  endcase
 end
endmodule

module core_status_probe #(parameter bit ENABLE_JTAG_PROBES=0)(
 input wire clk,
 input wire [127:0] audio_status,
 input wire [103:0] stream_status,
 input wire [127:0] video_core_diagnostic,
 input wire [65:0] repair_status
);
 generate if (ENABLE_JTAG_PROBES) begin: jtag_probe
  wire [1:0] page;
  wire [135:0] probe;
  core_status_pages pages(.page,.audio_status,.stream_status,.repair_status,.video_core_diagnostic,.probe);
  altsource_probe #(.instance_id("CDG1"),.source_width(2),.probe_width(136),
   .source_initial_value("0"),.sync_source_clk("YES")) debug(
   .source_clk(clk),.source_ena(1'b1),.source(page),.probe(probe));
 end endgenerate
endmodule
