// Isolated RF-to-DMA-word composition; no physical HPS/AXI/CDC binding.
module efm_rf_transport #(parameter integer DEPTH=1024,parameter COEFF_FILE="efm_equalizer.hex")(
 input logic fast_clk,clk,reset,stream_break,in_valid,in_good,input logic [9:0] in_sample,
 input logic [63:0] source_start,input logic out_ready,
 output wire out_valid,output wire [63:0] out_word,output wire front_fault,
 output wire [31:0] dropped_count,output wire loss_sticky,
 output wire [$clog2(DEPTH+1)-1:0] occupancy,high_water,output wire idle);
 wire front_idle,transport_idle;
 assign idle=front_idle&&transport_idle&&!in_valid;
 wire ev,eb;wire [3:0] et;wire [1:0] frac;wire [63:0] source;
 logic [63:0] cursor;
 always_ff @(posedge clk)if(reset)cursor<=source_start;else if(in_valid)cursor<=cursor+1'b1;
 efm_rf_front #(.COEFF_FILE(COEFF_FILE)) front(.fast_clk,.clk,.reset,.stream_break,.in_valid,.in_good,.in_sample,.source_start,
  .out_valid(ev),.out_t(et),.out_source_end(source),.out_fraction(frac),.out_break(eb),.fault(front_fault),
  .filtered_valid(),.filtered_sample(),.idle(front_idle));
 efm_event_transport #(.DEPTH(DEPTH)) transport(.clk,.reset,.in_valid(ev),.in_break(eb),.in_fault(front_fault),
  .in_t(et),.in_fraction(frac),.in_source_end(source),.source_now(reset?source_start:cursor),
  .out_valid,.out_ready,.out_word,.dropped_count,.loss_sticky,.occupancy,.high_water,.idle(transport_idle));
endmodule
