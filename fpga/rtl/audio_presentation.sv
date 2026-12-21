// Bounded, single-core-clock presentation queue for already time-corrected PCM.
// Input is an irrevocable frame pulse, not a ready/valid producer: full => fault.
// Display events and play_request MUST already be transferred into clk safely.
// No audio TBC, clock crossing, clock-drift servo, or I2S serializer is inside.
module audio_presentation #(
 parameter integer DEPTH=4096, PREFILL=256, AW=$clog2(DEPTH)
)(
 input logic clk,reset,
 input logic restart,input logic [63:0] restart_epoch,restart_frame,
 input logic in_valid,input logic [63:0] in_epoch,in_frame,
 input logic signed [15:0] in_left,in_right,input logic [1:0] in_good,
 output wire in_ready,in_accepted,
 input logic video_valid,video_good,input logic [63:0] video_epoch,video_field,video_frame,
 input logic play_request,
 output logic out_valid,output logic signed [15:0] out_left,out_right,
 output logic [1:0] out_good,output logic [63:0] out_frame,out_epoch,
 output logic active,playing,fault,output logic [63:0] epoch,cursor,
 output logic [AW:0] level,output logic signed [64:0] av_skew,
 output logic [31:0] underruns,overflows,sequence_errors,stale_inputs,stale_video,
 output logic [31:0] invalid_pcm,start_misses,video_repeats,video_drops
);
 // synthesis translate_off
 initial if(DEPTH<4 || (1<<AW)!=DEPTH || PREFILL<1 || PREFILL>DEPTH)
  $fatal(1,"Unsupported audio presentation capacity");
 // synthesis translate_on
 (* ramstyle="M20K, no_rw_check" *) logic [33:0] memory[0:DEPTH-1];
 logic [33:0] read_data;
 logic [AW-1:0] write_pointer,read_pointer;
 logic [63:0] next_input,last_field,last_video_frame;
 logic have_video,pending,pending_read;
 logic [63:0] pending_frame;
 // Epoch changes only on reset/restart, which flush pending output.
 assign out_epoch=epoch;
 wire restart_ok=restart && (!active || restart_epoch>epoch);
 wire bad_restart=restart && !restart_ok;
 wire match_input=in_valid && active && in_epoch==epoch && !fault && !restart;
 wire cursor_ahead=(|underruns[31:AW+1]) || (underruns[AW:0]>level);
 wire bad_sequence=match_input && (in_frame!=next_input ||
   (playing && cursor_ahead) || (&in_frame));
 wire overflow=match_input && !bad_sequence && level==DEPTH;
 wire match_video=video_valid && video_good && active && video_epoch==epoch && !fault && !restart;
 wire [64:0] field_diff={1'b0,video_field}-{1'b0,last_field};
 wire [64:0] vframe_diff={1'b0,video_frame}-{1'b0,last_video_frame};
 wire field_lt=field_diff[64];
 wire field_eq=(field_diff==65'd0);
 wire field_gt_plus1=!field_lt && (|field_diff[63:1]);
 wire backwards_video=match_video && have_video &&
   (field_lt || vframe_diff[64] || (field_eq && vframe_diff!=65'd0));
 wire cursor_wrap=playing && play_request && (&cursor);
 wire fatal_now=bad_restart || bad_sequence || overflow || backwards_video || cursor_wrap;
 assign in_ready=active && !fault && !reset && !restart && level<DEPTH;
 assign in_accepted=match_input && in_ready && !fatal_now;
 wire pop=playing && play_request && level!=0 && !fault && !fatal_now && !reset && !restart;
 // Invariant: next_input == head_frame + level, without 64-bit wrap.
 // Share one 65-bit subtractor between pre-arm remaining (!playing) and av_skew (playing).
 wire [64:0] ref_diff={1'b0,playing ? cursor : next_input}-{1'b0,video_frame};
 wire [AW:0] skip_frames=level-ref_diff[AW:0];
 wire arm=match_video && !playing && !fatal_now &&
   !(|ref_diff[64:AW+1]) && ref_diff[AW:0]<=level && ref_diff[AW:0]>=(AW+1)'(PREFILL);
 function automatic [31:0] increment(input logic [31:0] n);
  return (&n)?n:n+1'b1;
 endfunction
 function automatic [31:0] add_drops(input logic [31:0] n,input logic [63:0] fdiff);
  logic [32:0] sum;
  if(|fdiff[63:32]) return 32'hffffffff;
  sum={1'b0,n}+{1'b0,fdiff[31:0]-32'd1};
  return sum[32]?32'hffffffff:sum[31:0];
 endfunction

 // Registered reads and no full-FIFO simultaneous pop/push avoid same-address
 // mixed-port collisions. Restart invalidates addresses, never clears RAM.
 always_ff @(posedge clk) begin
  if(in_accepted) memory[write_pointer]<={in_good,in_right,in_left};
  if(pop) read_data<=memory[read_pointer];
 end
 always_ff @(posedge clk) begin
  out_valid<=0;
  if(reset) begin
   active<=0;playing<=0;fault<=0;epoch<=0;cursor<=0;level<=0;
   next_input<=0;write_pointer<=0;read_pointer<=0;
   have_video<=0;last_field<=0;last_video_frame<=0;av_skew<=0;
   pending<=0;pending_read<=0;pending_frame<=0;
   out_left<=0;out_right<=0;out_good<=0;out_frame<=0;
   underruns<=0;overflows<=0;sequence_errors<=0;stale_inputs<=0;stale_video<=0;
   invalid_pcm<=0;start_misses<=0;video_repeats<=0;video_drops<=0;
  end else if(restart_ok) begin
   active<=1;playing<=0;fault<=0;epoch<=restart_epoch;cursor<=restart_frame;level<=0;
   next_input<=restart_frame;write_pointer<=0;read_pointer<=0;
   have_video<=0;last_field<=0;last_video_frame<=0;av_skew<=0;
   pending<=0;pending_read<=0;pending_frame<=0;
   out_left<=0;out_right<=0;out_good<=0;out_frame<=restart_frame;
   underruns<=0;overflows<=0;sequence_errors<=0;stale_inputs<=0;stale_video<=0;
   invalid_pcm<=0;start_misses<=0;video_repeats<=0;video_drops<=0;
  end else begin
   if(fatal_now) fault<=1;
   if(overflow) overflows<=increment(overflows);
   if(bad_sequence || bad_restart || backwards_video || cursor_wrap)
    sequence_errors<=increment(sequence_errors);
   if(in_valid && (!active || in_epoch!=epoch)) stale_inputs<=increment(stale_inputs);
   if(video_valid && (!active || video_epoch!=epoch)) stale_video<=increment(stale_video);

   pending<=play_request;pending_read<=pop;
   pending_frame<=cursor;
   if(pending) begin
    out_valid<=1;out_frame<=pending_frame;
    out_good<=pending_read && !fault && !fatal_now?read_data[33:32]:2'b00;
    out_left<=pending_read && !fault && !fatal_now && read_data[32]?read_data[15:0]:16'd0;
    out_right<=pending_read && !fault && !fatal_now && read_data[33]?read_data[31:16]:16'd0;
    if(pending_read && !fault && !fatal_now && read_data[33:32]!=2'b11)
     invalid_pcm<=increment(invalid_pcm);
   end

   if(in_accepted) begin write_pointer<=write_pointer+1'b1;next_input<=in_frame+1'b1;end
   if(pop) begin read_pointer<=read_pointer+1'b1;end
   if(playing && play_request && !cursor_wrap) cursor<=cursor+1'b1;
   if(playing && play_request && !fault && !fatal_now && !pop)
    underruns<=increment(underruns);
   case({in_accepted,pop})
    2'b10:level<=level+1'b1;
    2'b01:level<=level-1'b1;
    default:begin end
   endcase
   if(match_video && !backwards_video) begin
    have_video<=1;last_field<=video_field;last_video_frame<=video_frame;
    if(playing) av_skew<=$signed(ref_diff);
    if(have_video) begin
     if(field_eq) video_repeats<=increment(video_repeats);
     else if(field_gt_plus1) video_drops<=add_drops(video_drops,field_diff[63:0]);
    end
    if(!playing && !arm) start_misses<=increment(start_misses);
   end
   if(arm) begin
    playing<=1;cursor<=video_frame;av_skew<=0;
    read_pointer<=read_pointer+AW'(skip_frames);
    level<=ref_diff[AW:0]+(AW+1)'(in_accepted);
   end
  end
 end
endmodule
