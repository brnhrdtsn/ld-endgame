// Additive two-window endpoint; physical PD address/clock/reset binding pending.
// Word addresses 0..15: ACT1 control, 16..31: existing PCM1 mailbox.
module hps_audio_return #(parameter bit PROBE_ENABLE=0,parameter integer DEPTH=4096,PREFILL=256,AW=$clog2(DEPTH),
 parameter bit AUDIO_FIRST=0,
 parameter bit ENABLE_FIELD_MAP=1,
 parameter integer AUDIO_SAMPLE_RATE=48000,
 DISPLAY_OFFSET_EVEN=(AUDIO_SAMPLE_RATE==44100?60:65),
 DISPLAY_OFFSET_ODD=(AUDIO_SAMPLE_RATE==44100?61:66))(
 input wire [63:0] probe_cycles,output wire [258:0] probe_snapshot,
 input wire aclr,clk,core_clk,pixel_clk,audio_clk,bridge_reset,
 input wire [4:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,output wire csr_waitrequest,
 input wire display_valid,input wire [63:0] display_epoch,display_rf,input wire display_parity,
 output wire sclk,lrclk,serial_data,fault,playing,session_ready,
 output wire [AW:0] level,output wire [31:0] underruns,misses,stale_displays,
 output wire presented_valid,output wire [63:0] presented_epoch,presented_frame
);
 // Rate selects presentation units only; caller MUST provide matching physical
 // audio clock and HDMI profile. Offsets remain provisional, not lip-sync calibration.
 // synthesis translate_off
 initial if(AUDIO_SAMPLE_RATE!=48000&&AUDIO_SAMPLE_RATE!=44100)$fatal(1,"unsupported audio rate");
 // synthesis translate_on
 wire audio_first;wire path_aclr,start,map_valid,mute,control_fault,core_fault,output_fault,map_fault;
 wire [63:0] start_epoch,start_frame,map_epoch,map_rf,map_field,map_frame;
 wire video_valid;wire [63:0] video_epoch,video_field,video_frame;
 wire [31:0] control_data,pcm_data;wire control_wait,pcm_wait;
 assign fault=control_fault;
 // No PCM write may slip into a resetting/new session. Software must serialize
 // control and payload writes, poll completion, and then configure PCM1.
 wire pcm_enable=session_ready;
 assign csr_readdata=csr_address==5'd15 ? ((AUDIO_FIRST?32'h41530000:32'h41520000)|32'(AUDIO_SAMPLE_RATE)) : (csr_address[4]?pcm_data:control_data);
 assign csr_waitrequest=csr_address[4]?(csr_write&&!pcm_enable&&!fault)||pcm_wait:control_wait;
 hps_audio_control #(.ALLOW_AUDIO_FIRST(AUDIO_FIRST)) control(.aclr,.clk,.core_clk,.pixel_clk,.audio_clk,.bridge_reset,
  .address(csr_address[3:0]),.read(csr_read&&!csr_address[4]),.write(csr_write&&!csr_address[4]),
  .writedata(csr_writedata),.byteenable(csr_byteenable),.readdata(control_data),.waitrequest(control_wait),
  .path_fault(output_fault|map_fault),.path_aclr,.session_ready,.fault(control_fault),.core_fault,
  .start,.audio_first,.start_epoch,.start_frame,.map_valid,.map_epoch,.map_rf,.map_field,.map_frame,.mute);
 generate if(ENABLE_FIELD_MAP)begin: gen_maps
  hps_audio_field_map #(.OFFSET_EVEN(DISPLAY_OFFSET_EVEN),.OFFSET_ODD(DISPLAY_OFFSET_ODD)) maps(.aclr(path_aclr),.core_clk,.pixel_clk,.start,.start_epoch,
   .map_valid,.map_epoch,.map_rf,.map_field,.map_frame,
   .display_valid,.display_epoch,.display_rf,.display_parity,.video_valid,.video_epoch,.video_field,.video_frame,
   .fault(map_fault),.misses,.stale_displays,.map_ready());
 end else begin: no_maps
  assign video_valid=1'b0;
  assign video_epoch=64'd0;
  assign video_field=64'd0;
  assign video_frame=64'd0;
  assign map_fault=1'b0;
  assign misses=32'd0;
  assign stale_displays=32'd0;
 end endgenerate
 // Explicit diagnostic image: start audio after prefill, independently of video.
 wire first_reset;reset_sync first_reset_sync(.clk(core_clk),.async_reset(path_aclr),.reset(first_reset));
 logic first_armed;logic [63:0] first_epoch,first_frame;
 wire first_go=first_armed&&(level>=PREFILL)&&!core_fault;
 always_ff @(posedge core_clk)begin
  if(first_reset)begin first_armed<=0;first_epoch<=0;first_frame<=0;end
  else if(start)begin first_armed<=1;first_epoch<=start_epoch;first_frame<=start_frame;end
  else if(first_go)first_armed<=0;
 end
 hps_pcm_output #(.PROBE_ENABLE(PROBE_ENABLE),.DEPTH(DEPTH),.PREFILL(PREFILL)) output_path(.probe_cycles,.probe_snapshot,.aclr(path_aclr),.clk,.core_clk,.audio_clk,.bridge_reset,
  .csr_address(csr_address[3:0]),.csr_read(csr_read&&csr_address[4]),.csr_write(csr_write&&csr_address[4]&&pcm_enable),
  .csr_writedata,.csr_byteenable,.csr_readdata(pcm_data),.csr_waitrequest(pcm_wait),
  .start,.start_epoch,.start_frame,.video_valid(audio_first?first_go:video_valid),.video_good(1'b1),
  .video_epoch(audio_first?first_epoch:video_epoch),.video_field(audio_first?64'd0:video_field),.video_frame(audio_first?first_frame:video_frame),.mute,
  .sclk,.lrclk,.serial_data,.fault(output_fault),.playing,.mailbox_ready(),.mailbox_active(),
  .level,.av_skew(),.underruns,.late_frames(),.missed_frames(),.presented_valid,.presented_epoch,.presented_frame);
endmodule
