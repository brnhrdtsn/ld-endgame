`timescale 1ns/1ps
// Connected six-term guard/reconstruction. Speculative patches commit atomically.
// One accepted input per clock is safe; repair service is sized for 40MSPS/80MHz.
module fm_repair_guarded #(
 parameter bit OUTPUT_QUALIFICATION=0,
 parameter integer HISTORY_BITS=13, DELAY_SAMPLES=4096,
 parameter MEMORY_FILE="guard_coefficients0.hex",MEMORY1_FILE="guard_coefficients1.hex",MEMORY2_FILE="guard_coefficients2.hex"
)(
 input wire clk,reset,finish,
 input wire in_valid,output wire in_ready,input wire signed[23:0] in_sample,
 input wire in_good,in_supported,in_active,input wire[36:0] in_power,input wire[63:0] in_index,
 output logic out_valid,input wire out_ready,output logic signed[23:0] out_sample,
 output logic out_good,out_original_good,out_repaired,output logic[63:0] out_index,
 output logic bypassed,output wire candidate_dropped,
 input wire qualification_allowed,
 output wire qualification_check,output wire[63:0] qualification_first,output wire[6:0] qualification_length,
 output wire drained
);
 localparam integer DEPTH=1<<HISTORY_BITS;
 initial if(DELAY_SAMPLES<512||DEPTH<DELAY_SAMPLES+512)$fatal(1,"Unsafe history/delay configuration");
 typedef enum logic[2:0] {IDLE,WAIT_SUPPORT,START,CAP_READ,CAP_LATCH,CAP_SEND,WAIT_RESULT,PATCHED} state_t;
 state_t state;
 wire advance=!out_valid||out_ready;
 logic terminal,have_index;logic[63:0] latest,read_index;
 logic[HISTORY_BITS:0] count;
 wire index_break=have_index&&(latest==64'hffffffffffffffff||in_index!=latest+64'd1);
 assign in_ready=advance&&!terminal&&!finish&&!reset;
 wire accepted=in_valid&&in_ready;
 wire stream_break=accepted&&index_break;
 wire flush=reset||stream_break;
 wire issue_read=advance&&!flush&&((terminal&&count!=0)||(accepted&&count==DELAY_SAMPLES));
 (* ramstyle="M20K" *) logic[26:0] history_ram[0:DEPTH-1];
 (* ramstyle="M20K" *) logic signed[23:0] patch_ram[0:127];
 logic[26:0] history_q,capture_q;logic signed[23:0] patch_q;
 logic pending,pending_patch;logic[63:0] pending_index;
 logic committed,abort_job,patch_fault;logic[6:0] prediction_count;
 logic[63:0] job_first;logic[6:0] job_length;
 logic[8:0] offset;logic[HISTORY_BITS-1:0] capture_address;
 wire[HISTORY_BITS-1:0] patch_distance=read_index[HISTORY_BITS-1:0]-job_first[HISTORY_BITS-1:0];
wire patch_hit=committed&&patch_distance<job_length;
 logic patch_permitted;
 assign qualification_first=job_first;
 assign qualification_length=job_length;
 assign qualification_check=OUTPUT_QUALIFICATION&&issue_read&&patch_hit&&patch_distance==0;
 wire qualified_patch=!OUTPUT_QUALIFICATION || (patch_distance==0?qualification_allowed:patch_permitted);
 // Decide once before the first RAM read. A later qualification change cannot
 // enable/disable half of a patch. Ingress active flags remain additional guards.
 always_ff @(posedge clk)begin
  if(flush)patch_permitted<=0;
  else if(qualification_check)patch_permitted<=qualification_allowed;
 end
 // Accepted candidates are strictly ahead of read_index and no later than
 // latest. Until the first output sample is due, their age is <DELAY_SAMPLES,
 // hence <DEPTH. Modular offsets are exact in this bounded live interval.
 wire[HISTORY_BITS-1:0] support_age=latest[HISTORY_BITS-1:0]-job_first[HISTORY_BITS-1:0];
 wire[HISTORY_BITS-1:0] support_needed=HISTORY_BITS'(job_length)+HISTORY_BITS'(95);
 wire deadline=read_index[HISTORY_BITS-1:0]==job_first[HISTORY_BITS-1:0];
 wire support_pixel=offset<80||offset>={2'd0,job_length}+9'd112;
 wire capture_bad=!capture_q[24]||!capture_q[26]||(support_pixel&&!capture_q[25]);
 wire guard_ready,guard_in_ready,guard_result_valid,guard_accepted;
 wire[3:0] guard_reason;wire[31:0] guard_cycles;
 wire prediction_valid;wire signed[23:0] prediction_sample;wire[6:0] prediction_offset;
 wire guard_reset=flush||abort_job||(finish&&state!=PATCHED);
 // Output reads take priority. A blocked pending output owns history_q;
 // capture must not overwrite it until the output pipeline advances.
 wire capture_read=state==CAP_READ&&!guard_reset&&!issue_read&&(!pending||advance);
 wire history_read=issue_read||capture_read;
 wire[HISTORY_BITS-1:0] history_address=issue_read?read_index[HISTORY_BITS-1:0]:capture_address;
 wire capture_transfer=state==CAP_SEND&&(!support_pixel||guard_in_ready)&&!capture_bad;
 fm_repair_guard #(.MEMORY_FILE(MEMORY_FILE),.MEMORY1_FILE(MEMORY1_FILE),.MEMORY2_FILE(MEMORY2_FILE)) guard_engine(
  .clk,.reset(guard_reset),.job_valid(state==START&&!guard_reset),.job_ready(guard_ready),.job_length,
  .in_valid(capture_transfer&&support_pixel&&!guard_reset),.in_ready(guard_in_ready),.in_good(capture_q[25]),.in_sample($signed(capture_q[23:0])),
  .out_valid(guard_result_valid),.out_ready(1'b1),.accepted(guard_accepted),.reason(guard_reason),.service_cycles(guard_cycles),
  .prediction_valid,.prediction_sample,.prediction_offset);
 wire dv,dr,dreject,ddiscontinuity;wire[63:0] df;wire[6:0] dl;
 wire[HISTORY_BITS:0] candidate_support_end={1'b0,df[HISTORY_BITS-1:0]}+(HISTORY_BITS+1)'(dl)+(HISTORY_BITS+1)'(95);
 wire candidate_overflow=(&df[63:HISTORY_BITS])&&candidate_support_end[HISTORY_BITS];
 assign dr=state==IDLE&&!terminal&&!finish&&!flush;
 // The owner already checks full 64-bit continuity and flushes on a break.
 fm_repair_detect #(.CHECK_INDEX(1'b0)) detector(.clk,.reset(flush||finish||terminal),.in_valid(accepted&&!stream_break),.in_good,.in_supported,.in_power,.in_index,
  .out_valid(dv),.out_ready(dr),.out_first(df),.out_length(dl),.rejected(dreject),.dropped(candidate_dropped),.discontinuity(ddiscontinuity));
 always_ff @(posedge clk)begin
  if(accepted&&!stream_break)begin
   history_ram[in_index[HISTORY_BITS-1:0]]<={in_active,in_good,in_supported,in_sample};
  end
  if(issue_read)begin
   patch_q<=patch_ram[patch_distance[6:0]];
  end
  if(history_read)history_q<=history_ram[history_address];
  if(state==CAP_LATCH&&!guard_reset)capture_q<=history_q;
  if(prediction_valid&&!guard_reset&&state==WAIT_RESULT)patch_ram[prediction_offset]<=prediction_sample;
 end
 always_ff @(posedge clk)begin
  if(flush)begin
   terminal<=0;have_index<=0;latest<=0;read_index<=0;count<=0;
   pending<=0;pending_patch<=0;pending_index<=0;out_valid<=0;
   out_sample<=0;out_good<=0;out_original_good<=0;out_repaired<=0;out_index<=0;
  end else begin
   if(finish)terminal<=1;
   if(accepted)begin
    latest<=in_index;have_index<=1;
    if(!have_index)read_index<=in_index;
   end
   case({accepted,issue_read})
    2'b10:count<=count+1'b1;
    2'b01:count<=count-1'b1;
    default:;
   endcase
   if(advance)begin
    out_valid<=pending;pending<=issue_read;
    if(pending)begin
     out_sample<=pending_patch?patch_q:$signed(history_q[23:0]);
     out_good<=history_q[24];out_original_good<=history_q[25];out_repaired<=pending_patch;out_index<=pending_index;
    end
    if(issue_read)begin
     pending_index<=read_index;pending_patch<=patch_hit&&qualified_patch;read_index<=read_index+64'd1;
    end
   end
  end
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=IDLE;committed<=0;abort_job<=0;patch_fault<=0;prediction_count<=0;
   job_first<=0;job_length<=0;offset<=0;capture_address<=0;bypassed<=0;
  end else begin
   abort_job<=0;bypassed<=0;
   if(stream_break)begin state<=IDLE;committed<=0;abort_job<=1;patch_fault<=0;prediction_count<=0;end
   else if(finish&&state!=PATCHED)begin
    if(state!=IDLE)bypassed<=1;
    state<=IDLE;abort_job<=1;prediction_count<=0;
   end else if(state!=IDLE&&state!=PATCHED&&deadline)begin
    state<=IDLE;abort_job<=1;bypassed<=1;prediction_count<=0;
   end else begin
    if(prediction_valid&&!guard_reset)begin
     if(state!=WAIT_RESULT||prediction_offset!=prediction_count||prediction_count>=job_length)patch_fault<=1;
     else prediction_count<=prediction_count+1'b1;
    end
    case(state)
     IDLE:if(dv&&dr)begin
      if(df<96||df<=read_index||candidate_overflow)bypassed<=1;
      else begin
       job_first<=df;job_length<=dl;prediction_count<=0;patch_fault<=0;
       state<=WAIT_SUPPORT;
      end
     end
     WAIT_SUPPORT:begin
      if(have_index&&support_age>=support_needed)state<=START;
     end
     START:if(guard_ready)begin
      capture_address<=job_first[HISTORY_BITS-1:0]-HISTORY_BITS'(96);offset<=0;state<=CAP_READ;
     end
     CAP_READ:if(capture_read)state<=CAP_LATCH;
     CAP_LATCH:state<=CAP_SEND;
     CAP_SEND:begin
      if(capture_bad)begin state<=IDLE;abort_job<=1;bypassed<=1;end
      else if(capture_transfer)begin
       if(offset=={2'd0,job_length}+9'd191)state<=WAIT_RESULT;
       else begin offset<=offset+1'b1;capture_address<=capture_address+1'b1;state<=CAP_READ;end
      end
     end
     WAIT_RESULT:if(guard_result_valid)begin
      if(!guard_accepted||patch_fault||prediction_count!=job_length)begin state<=IDLE;abort_job<=1;bypassed<=1;end
      else begin committed<=1;state<=PATCHED;end
     end
     PATCHED:begin
      if(qualification_check&&!qualification_allowed)bypassed<=1;
      if(issue_read&&patch_hit&&patch_distance==job_length-1'b1)begin committed<=0;state<=IDLE;end
     end
     default:;
    endcase
   end
  end
 end
 assign drained=terminal&&count==0&&!pending&&!out_valid&&state==IDLE;
endmodule
