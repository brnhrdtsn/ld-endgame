// Corrected HPS PCM -> presentation -> tagged clock delivery -> I2S.
// Control/display inputs are CORE-domain events, not asynchronous HPS signals.
// Each session requires coordinated aclr across this audio return path only.
module hps_pcm_output #(parameter bit PROBE_ENABLE=0,parameter integer DEPTH=4096,PREFILL=256,AW=$clog2(DEPTH))(
 input wire [63:0] probe_cycles,output wire [258:0] probe_snapshot,
 input wire aclr,clk,core_clk,audio_clk,bridge_reset,
 input wire [3:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,output wire csr_waitrequest,
 input wire start,input wire [63:0] start_epoch,start_frame,
 input wire video_valid,video_good,input wire [63:0] video_epoch,video_field,video_frame,
 input wire mute,
 output wire sclk,lrclk,serial_data,fault,playing,mailbox_ready,mailbox_active,
 output wire [AW:0] level,output wire signed [64:0] av_skew,
 output wire [31:0] underruns,late_frames,missed_frames,
 output wire presented_valid,output wire [63:0] presented_epoch,presented_frame
);
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic mute_meta,mute_sync;
 wire core_reset,audio_reset;
 reset_sync cr(.clk(core_clk),.async_reset(aclr),.reset(core_reset));
 reset_sync ar(.clk(audio_clk),.async_reset(aclr),.reset(audio_reset));
 wire pcm_valid,pcm_ready,ingress_fault;wire [63:0] pcm_epoch,pcm_frame;
 wire signed [15:0] pcm_left,pcm_right;wire [1:0] pcm_good;
 hps_pcm_ingress ingress(.clk,.core_clk,.aclr,.bridge_reset,.csr_address,.csr_read,.csr_write,
  .csr_writedata,.csr_byteenable,.csr_readdata,.csr_waitrequest,
  .pcm_valid,.pcm_ready,.pcm_epoch,.pcm_frame,.pcm_left,.pcm_right,.pcm_good,
  .fault(ingress_fault),.ready(mailbox_ready),.active(mailbox_active));
 wire queue_fault,delivery_fault,audio_fault;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic ingress_meta,ingress_sync,audio_meta,audio_sync;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin ingress_meta<=0;ingress_sync<=0;audio_meta<=0;audio_sync<=0;end
  else begin ingress_meta<=ingress_fault;ingress_sync<=ingress_meta;audio_meta<=audio_fault;audio_sync<=audio_meta;end
 end
 logic started,control_fault;
 always_ff @(posedge core_clk)begin
  if(core_reset)begin started<=0;control_fault<=0;end
  else if(start)begin if(started)control_fault<=1;started<=1;end
 end
 assign fault=control_fault|ingress_sync|audio_sync|queue_fault|delivery_fault;
 wire accept_ready,play_request;wire signed [15:0] out_left,out_right;wire [1:0] out_good;
 assign pcm_ready=accept_ready&&!fault;
 audio_presentation #(.DEPTH(DEPTH),.PREFILL(PREFILL)) queue(
  .clk(core_clk),.reset(core_reset),.restart(start&&!started),.restart_epoch(start_epoch),.restart_frame(start_frame),
  .in_valid(pcm_valid&&pcm_ready),.in_ready(accept_ready),.in_accepted(),
  .in_epoch(pcm_epoch),.in_frame(pcm_frame),.in_left(pcm_left),.in_right(pcm_right),.in_good(pcm_good),
  .video_valid(video_valid&&!fault),.video_good,.video_epoch,.video_field,.video_frame,.play_request,
  .out_valid(presented_valid),.out_epoch(presented_epoch),.out_frame(presented_frame),.out_left,.out_right,.out_good,
  .active(),.playing,.fault(queue_fault),.epoch(),.cursor(),.level,.av_skew,.underruns,
  .overflows(),.sequence_errors(),.stale_inputs(),.stale_video(),.invalid_pcm(),.start_misses(),.video_repeats(),.video_drops());
 wire frame_tick,sample_valid;wire [23:0] sample_left,sample_right;
 wire delivery_valid,delivery_matched,delivery_muted,submitted_valid;
 wire [31:0] delivery_tag,submitted_tag;
 generate if(PROBE_ENABLE)begin: startup_probe
  wire valid,matched,muted;wire [63:0] epoch,frame,submit_cycles,delivery_cycles;
  audio_startup_stamp stamp(.clk(core_clk),.reset(core_reset),.cycles(probe_cycles),
   .submitted_valid,.submitted_tag,.submitted_epoch(presented_epoch),.submitted_frame(presented_frame),
   .delivery_valid,.delivery_matched,.delivery_muted,.delivery_tag,.pending(),
   .valid,.matched,.muted,.epoch,.frame,.submit_cycles,.delivery_cycles);
  assign probe_snapshot={valid,muted,matched,epoch,frame,submit_cycles,delivery_cycles};
 end else assign probe_snapshot=0;endgenerate
 audio_clock_delivery #(.PROBE_ENABLE(PROBE_ENABLE)) delivery(.aclr,.core_clk,.audio_clk,.core_reset,.audio_reset,
  .core_playing(playing&&!fault),.play_request,.pcm_valid(presented_valid),.pcm_left(out_left),.pcm_right(out_right),
  .pcm_good((fault||mute)?2'b00:out_good),.frame_tick,.sample_valid,.sample_left,.sample_right,
  .output_muted(mute_sync),
  .delivery_valid,.delivery_matched,.delivery_muted,.delivery_tag,.submitted_tag,.submitted_valid,
  .core_fault(delivery_fault),.audio_fault,.late_frames,.missed_frames);
 // Also mute already queued responses at the serializer boundary. A fault
 // cannot leave an old audible response pending behind the core-domain mute.
 logic mute_registered;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)mute_registered<=1;else mute_registered<=mute||fault;
 end
 always_ff @(posedge audio_clk or posedge audio_reset)begin
  if(audio_reset)begin mute_meta<=1;mute_sync<=1;end
  else begin mute_meta<=mute_registered;mute_sync<=mute_meta;end
 end
 audio_i2s serializer(.clk(audio_clk),.reset(audio_reset),.enable(1'b1),.sample_valid,
  .sample_left(mute_sync?24'd0:sample_left),.sample_right(mute_sync?24'd0:sample_right),
  .sample_ready(frame_tick),.sclk,.lrclk,.serial_data,.underruns());
endmodule
