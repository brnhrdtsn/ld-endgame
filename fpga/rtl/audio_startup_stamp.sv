// One startup observation per coordinated audio epoch. Never backpressures audio.
// cycles MUST be the same core-domain counter used for video timing events.
// Observed delivery time includes request FIFO CDC/queue latency, not sink latency.
module audio_startup_stamp(
 input wire clk,reset,input wire [63:0] cycles,
 input wire submitted_valid,input wire [31:0] submitted_tag,
 input wire [63:0] submitted_epoch,submitted_frame,
 input wire delivery_valid,delivery_matched,delivery_muted,input wire [31:0] delivery_tag,
 output logic pending,valid,matched,muted,
 output logic [63:0] epoch,frame,submit_cycles,delivery_cycles
);
 logic [31:0] target;
 always_ff @(posedge clk)begin
  if(reset)begin
   pending<=0;valid<=0;matched<=0;muted<=0;epoch<=0;frame<=0;
   target<=0;submit_cycles<=0;delivery_cycles<=0;
  end else begin
   if(submitted_valid&&!pending&&!valid)begin
    pending<=1;target<=submitted_tag;epoch<=submitted_epoch;frame<=submitted_frame;submit_cycles<=cycles;
   end
   if(delivery_valid&&!valid&&((pending&&delivery_tag==target)||
       (!pending&&submitted_valid&&delivery_tag==submitted_tag)))begin
    pending<=0;valid<=1;matched<=delivery_matched;muted<=delivery_muted;delivery_cycles<=cycles;
   end
  end
 end
endmodule
