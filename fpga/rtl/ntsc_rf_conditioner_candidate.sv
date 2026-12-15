// Default 97-tap symmetric RF isolation FIR, 40 MSPS at an 80 MHz core clock.
// Output retains four fractional bits and two guard bits over centered ADC.
module ntsc_rf_conditioner_candidate #(
 parameter COEFFICIENT_FILE="rf_bandpass.bin",
 parameter integer TAPS=97, PADDING=0, SAMPLE_WIDTH=17
)(
 input logic clk,reset,in_valid,in_good,
 output logic in_ready,
 input logic [9:0] in_sample,input logic [63:0] in_index,
 output logic out_valid,out_good,input logic out_ready,
 output logic signed [16:0] out_sample,output logic [63:0] out_index, output wire drain_idle
);
 wire d_fir;
 assign drain_idle=d_fir&&!in_valid;
 logic have_input;logic [63:0] last_input;
 wire guarded=in_good && (!have_input || (last_input!=64'hffffffffffffffff && in_index==last_input+64'd1));
 wire signed [10:0] centered=11'($signed({1'b0,in_sample,1'b0})-12'sd1023);
 wire en=!out_valid || out_ready;
 always_ff @(posedge clk) begin
  if(reset) begin have_input<=0;last_input<=0;end
  else if(in_valid&&in_ready) begin have_input<=1;last_input<=in_index;end
 end
 wire signed [SAMPLE_WIDTH-1:0] filtered;
 assign out_sample=17'(filtered);
 ntsc_rf_fir_dsp #(.TAPS(TAPS),.PADDING(PADDING),.WIDTH(11),.OUT_WIDTH(SAMPLE_WIDTH),.SHIFT(13),.COEFFICIENT_FILE(COEFFICIENT_FILE)) fir(
  .clk,.reset,.en,.in_valid,.in_ready,.in_good(guarded),.in_sample(centered),.in_index,
  .out_valid,.out_good,.out_sample(filtered),.out_center(),.out_index,.drain_idle(d_fir));
endmodule
