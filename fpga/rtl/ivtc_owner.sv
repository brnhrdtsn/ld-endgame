// Sealed-field history, metric job ownership and bounded presentation queue.
// Only complete fields enter history/publication. A skipped/partial field breaks
// cadence evidence; it never licenses weaving across a timestamp discontinuity.
module ivtc_owner #(
 parameter integer WIDTH=768,
 parameter bit     PAL_MODE=1'b0
)(
 input wire clk,reset,memory_ready,fault,source_restart,capture_start,capture_busy,
 input wire [3:0] capture_bank,input wire [15:0] display_pins,
 output logic free_valid,output logic [3:0] free_bank,
 input wire commit_valid,commit_complete,input wire[3:0] commit_bank,
 input wire[63:0] commit_field,input wire commit_parity,
 output wire job_valid,input wire job_ready,
 output logic[3:0] previous_bank,center_bank,next_bank,output logic job_parity,
 input wire [9:0] relative_score, input wire result_valid,result_good,input wire[5:0] repeat_peak,input wire[4:0] previous_peak,next_peak,
 output wire result_ready,
 output logic film_request,
 output wire accepted_field,decision_valid,decision_film,decision_emit,decision_long,decision_next,
 output wire [3:0] decision_bank,
 output logic [60:0] cadence_trace,
 output wire busy,output logic[31:0] skipped
);
 logic stale;logic[1:0] history_count;logic[3:0] history_bank[0:1];logic[63:0] history_field;logic history_pair_adjacent;logic history_parity[0:1];
 typedef enum logic[1:0] {J_IDLE,J_PENDING,J_ACTIVE,J_DECISION} js_t;js_t js;
 logic job_history,job_stale;logic[63:0] center_field,last_processed;logic processed_valid;
 logic pending_job,pending_history,pending_parity;
 logic[3:0] pending_previous,pending_center,pending_next;
 logic[63:0] pending_field;
 wire dispatch=js==J_IDLE&&pending_job&&!source_restart&&!fault&&memory_ready;
 logic[15:0] pinned;
 wire locked,use_next,film_emit;wire[2:0] phase;
 wire cadence_event=result_valid&&result_ready;
 wire accepted=commit_valid&&!stale&&!source_restart&&!fault&&memory_ready;
 wire valid_commit=accepted&&commit_complete;
 wire history_bad=accepted&&!commit_complete;
 wire discard_result=job_stale||source_restart||fault;
 wire cadence_ready;
 wire prev_comb_bad = (previous_peak == 5'd31);
 wire next_comb_bad = (next_peak == 5'd31);
 wire both_comb_bad = prev_comb_bad && next_comb_bad;
 wire partner_comb_bad = use_next ? next_comb_bad : prev_comb_bad;
 ivtc_relative_cadence #(.WIDTH(WIDTH),.PAL_MODE(PAL_MODE)) cadence(.clk,.reset(reset||source_restart||history_bad),
  .field_valid(cadence_event),.history_valid(job_history&&!discard_result),.metric_valid(result_good),
  .ready(cadence_ready),.score(relative_score),.moving_field(repeat_peak>=48),.comb_bad(both_comb_bad),
  .previous_peak,.next_peak,
  .locked,.use_next,.film_emit,.phase);
 assign accepted_field=accepted;
 assign decision_valid=js==J_DECISION&&!discard_result;
 assign decision_bank=center_bank;
 // Instant per-frame combing guard: suppress weave -> clean BWDIF fallback on broken cadence edits/cuts!
 assign decision_film=locked && !(film_emit && partner_comb_bad);
 assign decision_emit=film_emit;
 assign decision_long=phase==3;
 assign decision_next=use_next;
 assign job_valid=js==J_PENDING&&!source_restart&&!fault;
 assign result_ready=js==J_ACTIVE&&cadence_ready;
 assign busy=js!=J_IDLE||pending_job;
 always_comb begin
  pinned=display_pins;
  if(capture_busy)pinned[capture_bank]=1;
  if(history_count>=1)pinned[history_bank[1]]=1;
  if(history_count>=2)pinned[history_bank[0]]=1;
  if(js!=J_IDLE)begin pinned[previous_bank]=1;pinned[center_bank]=1;pinned[next_bank]=1;end
  if(pending_job)begin pinned[pending_previous]=1;pinned[pending_center]=1;pinned[pending_next]=1;end
  free_valid=0;free_bank=0;
  for(integer i=0;i<16;i++)if(!pinned[i])begin free_valid=1;free_bank=4'(i);end
 end
 localparam logic [64:0] MIN_DELTA = PAL_MODE ? 65'd720000 : 65'd600000;
 localparam logic [64:0] MAX_DELTA = PAL_MODE ? 65'd880000 : 65'd735000;
 function automatic adjacent(input logic[63:0] a,b);
  logic[64:0] delta;
  begin delta={1'b0,b}-{1'b0,a};adjacent=delta>=MIN_DELTA&&delta<=MAX_DELTA;end
 endfunction
 wire commit_adjacent=adjacent(history_field,commit_field);
 logic[4:0] locked_run;
 wire [32:0] skip_sum={1'b0,skipped}+33'(valid_commit&&history_count==2&&pending_job&&!dispatch);
 always_ff @(posedge clk)begin
  if(reset)begin
   pending_job<=0;pending_history<=0;pending_parity<=0;pending_previous<=0;pending_center<=0;pending_next<=0;pending_field<=0;
   stale<=0;history_count<=0;history_field<=0;history_pair_adjacent<=0;js<=J_IDLE;previous_bank<=0;center_bank<=0;next_bank<=0;job_parity<=0;
   center_field<=0;last_processed<=0;processed_valid<=0;job_history<=0;job_stale<=0;
   film_request<=0;locked_run<=0;skipped<=0;
   for(integer i=0;i<2;i++)begin history_bank[i]<=0;history_parity[i]<=0;end
  end else begin
   skipped<=skip_sum[32]?32'hffffffff:skip_sum[31:0];
   if(capture_start)stale<=0;
   if(dispatch)begin
    pending_job<=0;js<=J_PENDING;previous_bank<=pending_previous;center_bank<=pending_center;next_bank<=pending_next;
    job_parity<=pending_parity;center_field<=pending_field;job_stale<=0;
    job_history<=pending_history&&(!processed_valid||adjacent(last_processed,pending_field));
   end
   if(valid_commit)begin
    history_bank[0]<=history_bank[1];history_parity[0]<=history_parity[1];
    history_bank[1]<=commit_bank;history_field<=commit_field;history_pair_adjacent<=commit_adjacent;history_parity[1]<=commit_parity;
    if(history_count<2)history_count<=history_count+2'd1;
    if(history_count==2&&(!pending_job||dispatch))begin
     pending_job<=1;pending_previous<=history_bank[0];pending_center<=history_bank[1];pending_next<=commit_bank;
     pending_parity<=history_parity[1];pending_field<=history_field;
     pending_history<=history_parity[0]==commit_parity&&history_parity[1]!=commit_parity
      &&history_pair_adjacent&&commit_adjacent;
    end
   end
   if(history_bad)begin history_count<=0;processed_valid<=0;end
   if(job_valid&&job_ready)js<=J_ACTIVE;
   if(cadence_event)begin js<=J_DECISION;last_processed<=center_field;processed_valid<=!discard_result;end
   if(js==J_DECISION)begin
    js<=J_IDLE;
    if(!discard_result)begin
     if(locked)begin
      if(locked_run<15)locked_run<=locked_run+5'd1;
      if(locked_run>=14)film_request<=1;
     end else begin
      // A bad match still disables weaving immediately in ivtc_cadence.
      // Keep the acquired HDMI rate until explicit source/session restart.
      locked_run<=0;
     end
    end
   end
   if(source_restart)begin
    pending_job<=0;
    history_count<=0;processed_valid<=0;stale<=1;job_stale<=1;
    film_request<=0;locked_run<=0;
    if(js==J_PENDING||js==J_DECISION)js<=J_IDLE;
   end
  end
 end

 // Observation only, sampled after the cadence decision. No trace bit controls
 // processing. Sequence increments identify missed host reads. RF low28 wraps
 // every ~6.71s and is unwrapped against the known streamed source timeline.
 logic trace_skipped;
 always_ff @(posedge clk)begin
  if(reset||source_restart)begin cadence_trace<=0;trace_skipped<=0;end
  else begin
   if(skip_sum!={1'b0,skipped})trace_skipped<=1;
   if(js==J_DECISION)begin
    cadence_trace<={cadence_trace[60:54]+7'd1,center_field[27:0],
      repeat_peak,previous_peak,next_peak,phase,locked,film_emit,
      job_history&&!discard_result,result_good,job_parity,film_request,
      trace_skipped||(skip_sum!={1'b0,skipped})};
    trace_skipped<=0;
   end
  end
 end
endmodule

