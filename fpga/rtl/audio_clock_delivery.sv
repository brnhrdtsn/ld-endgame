// One-frame lookahead delivery into the 256*fs I2S clock domain.
// Both FIFO resets MUST be coordinated. core_reset/audio_reset must release
// synchronously in their respective domains after aclr. A media epoch restart
// must flush this bridge too; unilateral restart is not supported.
module audio_clock_delivery #(parameter bit PROBE_ENABLE=0)(
 input wire aclr,core_clk,audio_clk,core_reset,audio_reset,
 input wire core_playing,
 output wire play_request,
 input wire pcm_valid,input wire signed [15:0] pcm_left,pcm_right,
 input wire [1:0] pcm_good,
 // frame_tick is audio_i2s.sample_ready. Keep serializer enabled; idle is PCM0.
 input wire frame_tick,
 input wire output_muted,
 // Core-domain observation of the actual serializer capture, delayed by request CDC.
 output wire delivery_valid,delivery_matched,delivery_muted,
 output wire [31:0] delivery_tag,submitted_tag,
 output wire submitted_valid,
 output wire sample_valid,output wire [23:0] sample_left,sample_right,
 output logic core_fault,audio_fault,
 output logic [31:0] late_frames,missed_frames
);
 wire request_ready,request_available,response_ready,response_available;
 localparam REQUEST_WIDTH=PROBE_ENABLE?34:32;
 wire [REQUEST_WIDTH-1:0] request_data;
 wire [31:0] request_tag=request_data[31:0];
 wire [39:0] response;
 logic [31:0] next_tag,pending_tag;
 logic pending,started;
 wire discard,matching;
 wire take_request=request_available && !pending && !core_fault;
 assign play_request=take_request && core_playing && !core_reset;
 wire send_silence=take_request && !core_playing;
 wire send_pcm=pcm_valid && pending && !core_fault;
 wire [39:0] response_data=send_silence ? {request_tag[7:0],32'd0} :
  {pending_tag[7:0],(pcm_good[1]?pcm_right:16'd0),(pcm_good[0]?pcm_left:16'd0)};
 assign submitted_tag=pending_tag;
 assign submitted_valid=PROBE_ENABLE&&send_pcm&&response_ready;
 assign delivery_valid=PROBE_ENABLE&&take_request&&!core_reset;
 assign delivery_tag=request_tag-32'd1;
 generate if(PROBE_ENABLE)begin
  assign delivery_matched=request_data[32];
  assign delivery_muted=request_data[33];
 end else begin
  assign delivery_matched=0;assign delivery_muted=0;
 end endgenerate
 video_cdc_fifo #(.WIDTH(REQUEST_WIDTH)) requests(.aclr,.wrclk(audio_clk),.rdclk(core_clk),
  .wrreset(audio_reset),.rdreset(core_reset),.data(REQUEST_WIDTH'({output_muted,sample_valid,next_tag+32'd1})),
  .valid(frame_tick && !audio_fault),.ready(request_ready),.q(request_data),
  .available(request_available),.take(take_request));
 // In-flight tag span is bounded to <=32 frames while !audio_fault, fitting an 8-bit tag in 1 M20K (40 <= 40 bits).
 video_cdc_fifo #(.WIDTH(40)) responses(.aclr,.wrclk(core_clk),.rdclk(audio_clk),
  .wrreset(core_reset),.rdreset(audio_reset),.data(response_data),
  .valid(send_pcm || send_silence),.ready(response_ready),.q(response),
  .available(response_available),.take(discard || (frame_tick && matching)));
 wire signed [7:0] age=response[39:32]-next_tag[7:0];
 assign discard=response_available && age<0;
 assign matching=response_available && response[39:32]==next_tag[7:0];
 assign sample_valid=matching && !audio_fault && !audio_reset;
 assign sample_left=sample_valid ? {response[15:0],8'd0}:24'd0;
 assign sample_right=sample_valid ? {response[31:16],8'd0}:24'd0;
 function automatic [31:0] inc(input logic [31:0] v);
  return (&v)?v:v+1'b1;
 endfunction
 always_ff @(posedge core_clk) begin
  if(core_reset)begin pending<=0;pending_tag<=0;core_fault<=0;end
  else begin
   if(take_request && core_playing)begin pending<=1;pending_tag<=request_tag;end
   if(send_pcm)pending<=0;
   if((pcm_valid && !pending) || ((send_pcm || send_silence) && !response_ready))core_fault<=1;
  end
 end
 always_ff @(posedge audio_clk) begin
  if(audio_reset)begin next_tag<=0;started<=0;audio_fault<=0;late_frames<=0;missed_frames<=0;end
  else begin
   if(discard)late_frames<=inc(late_frames);
   if(frame_tick)begin
    next_tag<=next_tag+1'b1;started<=1;
    if(!request_ready)audio_fault<=1;
    if(started && !matching)missed_frames<=inc(missed_frames);
   end
  end
 end
endmodule
