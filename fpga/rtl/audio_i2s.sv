// Same-domain PCM -> standard I2S, 24 significant bits in 32-bit slots.
// clk is 256*fs (12.288 MHz for 48 kHz). Do not feed an arbitrary core clock.
// Data/LR change on falling SCLK, one bit before the channel MSB.
module audio_i2s(
 input logic clk, reset, enable, sample_valid,
 input logic signed [23:0] sample_left, sample_right,
 output logic sample_ready,
 output wire sclk,
 output logic lrclk, serial_data,
 output logic [31:0] underruns
);
 logic [1:0] divider;
 logic [5:0] bit_index;
 logic [23:0] left_hold,right_hold;
 assign sclk=divider[1];
 // Capture the stereo word one master cycle before the first falling bit edge.
 assign sample_ready=!reset && enable && divider==2 && bit_index==63;
 always_ff @(posedge clk or posedge reset) begin
  if(reset) begin
   divider<=0;left_hold<=0;right_hold<=0;underruns<=0;
  end else begin
   divider<=divider+1'b1;
   if(divider==2 && bit_index==63) begin
     left_hold<=enable && sample_valid ? sample_left : 24'd0;
     right_hold<=enable && sample_valid ? sample_right : 24'd0;
     if(enable && !sample_valid && underruns!=32'hffffffff) underruns<=underruns+1'b1;
   end
  end
 end
 // Related generated clock, constrained at the divider Q and forwarded port.
 // The serializer only captures holding registers after their master-cycle lead.
 always_ff @(negedge sclk or posedge reset) begin
  if(reset) begin bit_index<=63;lrclk<=0;serial_data<=0;end
  else begin
   bit_index<=bit_index+1'b1;
   if(bit_index==63) begin lrclk<=0;serial_data<=0;end
   else if(bit_index==31) begin lrclk<=1;serial_data<=0;end
   else if(bit_index<24) serial_data<=left_hold[23-bit_index];
   else if(bit_index>=32 && bit_index<56) serial_data<=right_hold[55-bit_index];
   else serial_data<=0;
  end
 end
endmodule
