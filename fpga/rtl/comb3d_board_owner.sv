// Eight-bank composite history owner. AXI transport reports sealed completion;
// reset is cold reset ONLY. Source restart invalidates history without releasing
// capture/job pins until their transactions have drained.
module comb3d_board_owner #(
 parameter logic [63:0] MIN_FIELD_SAMPLES=64'd500000,
 parameter logic [63:0] MAX_FIELD_SAMPLES=64'd850000,
 parameter bit ENABLE_JTAG_PROBES=0,
 parameter bit PAL_MODE=1'b0,
 parameter integer PAL_REF_CNT=8,
 localparam integer BANKS     = PAL_MODE ? 16 : 8,
 localparam integer BANK_BITS = PAL_MODE ? 4  : 3,
 localparam integer HIST_LEN  = PAL_MODE ? PAL_REF_CNT : 6,
 localparam integer PRE_CNT   = PAL_MODE ? ((PAL_REF_CNT == 10) ? 4 : 3) : 2,
 localparam integer REF_CNT   = PAL_MODE ? PAL_REF_CNT : 6
)(
 input logic clk,reset,source_restart,finish,
 input logic capture_start,output logic capture_ready,
 input logic [63:0] capture_field,input logic capture_parity,
 output logic [BANK_BITS-1:0] capture_bank,
 output wire [63:0] capture_generation,
 input logic capture_sealed,capture_good,
 output logic job_valid,input logic job_ready,
 output logic [BANK_BITS-1:0] job_bank[0:REF_CNT-1],
 input wire [BANK_BITS-1:0] lookup_bank,
 output logic [63:0] lookup_field,output logic [31:0] lookup_sequence,
 output logic [31:0] job_epoch,output logic [REF_CNT-1:0] job_reference_valid,
 input logic job_done,job_odd_active,
 output logic job_cancel,
 output logic [31:0] dropped_fields,
 output logic busy,protocol_error
);
 logic [BANKS-1:0] pins;
 logic [3:0] history_count;
 logic [BANK_BITS-1:0] history_bank[0:HIST_LEN-1];logic [HIST_LEN-1:0] history_parity;
 logic [31:0] epoch,next_sequence,cap_sequence,cap_epoch,latest_sequence,last_job_sequence;
 logic [63:0] cap_field,last_field;
 logic cap_parity,cap_busy,job_busy,have_last,have_last_job,restart_seen;
 logic [BANK_BITS-1:0] cap_bank;
 wire restart_event=source_restart&&!restart_seen;
 wire [63:0] field_delta=capture_field-last_field;
 wire continuity=!have_last||(field_delta>=MIN_FIELD_SAMPLES&&field_delta<=MAX_FIELD_SAMPLES);
 logic [BANKS-1:0] valid; // Mask of current contiguous history, for ownership assertions.
 logic free_valid, have_clean; logic [BANK_BITS-1:0] free_bank;
 logic [BANKS-1:0] candidate_mask;
 // The worker borrows one descriptor at a time from its pinned banks. All
 // references of one job have the same epoch. Stale RAM is unreachable
 // after invalidation, so there is no reset on the synchronous memory port.
 (* ramstyle="M20K, no_rw_check" *) logic [95:0] descriptors[0:BANKS-1];
 wire publish_capture=capture_sealed&&cap_busy&&capture_good&&cap_epoch==epoch&&!source_restart;
 always_ff @(posedge clk)begin
  if(publish_capture)descriptors[cap_bank]<={cap_field,cap_sequence};
  {lookup_field,lookup_sequence}<=descriptors[lookup_bank];
 end

 // Search in the original oldest-first order. A history mutation starts
 // a fresh scan. Holding or running a job freezes admission until release.
 logic scanning,previous_finish;
 logic [3:0] centre;
 wire [3:0] first=4'(HIST_LEN)-history_count;
 wire even_valid=centre>=first&&!history_parity[centre];
 wire [3:0] next_centre=centre+4'd1;
 wire odd_valid=(centre<4'(HIST_LEN-1))&&next_centre>=first&&history_parity[next_centre];
 wire at_eof=finish&&!cap_busy;
 wire eligible_pair=(even_valid&&odd_valid)||(!even_valid&&odd_valid&&next_centre==first)||
                    (at_eof&&even_valid&&!odd_valid&&centre==4'(HIST_LEN-1));
 wire window_ready=(first==0&&centre==4'(PRE_CNT))||({1'b0,centre}<{1'b0,first}+5'(PRE_CNT))||at_eof;
 wire [31:0] first_sequence=latest_sequence-32'(HIST_LEN-1)+32'(even_valid?centre:next_centre);
 wire [31:0] candidate_last=latest_sequence-32'(HIST_LEN-1)+32'(odd_valid?next_centre:centre);
 wire candidate_valid=scanning&&eligible_pair&&window_ready&&(!have_last_job||first_sequence>last_job_sequence);
 wire invalidate_history=capture_start&&(!continuity||(capture_ready&&!have_clean));
 wire [REF_CNT-1:0] candidate_references;
 wire [BANK_BITS-1:0] reference_bank[0:REF_CNT-1];
 function automatic integer ref_offset(input integer j);
  if (!PAL_MODE) return j - 2;
  // PAL_REF_CNT=10 (N+-2 2-sided): 10 contiguous fields [c-4..c+5] (0=c-4 ev, 4=c ev, 8=c+4 ev; 1=c-3 od, 5=c+1 od, 9=c+5 od)
  // PAL_REF_CNT=8  (BBC T3D):       8 contiguous fields [c-3..c+4] (0=c-3 od, 3=c ev, 4=c+1 od, 7=c+4 ev)
  return (PAL_REF_CNT == 10) ? (j - 4) : (j - 3);
 endfunction
 for(genvar j=0;j<REF_CNT;j++)begin: references
  wire signed [5:0] idx_s = $signed({2'b00, centre}) + $signed(6'(ref_offset(j)));
  wire in_bounds = (idx_s >= $signed({2'b00, first})) && (idx_s < 6'(HIST_LEN));
  wire [3:0] idx_u = in_bounds ? idx_s[3:0] : 4'd0;
  assign candidate_references[j]=in_bounds&&(history_parity[idx_u]==((PAL_MODE && PAL_REF_CNT == 8) ? ~1'(j) : 1'(j)));
  assign reference_bank[j]=history_bank[idx_u];
 end
 wire issue=!job_valid&&!job_busy&&candidate_valid&&!source_restart&&!invalidate_history&&finish==previous_finish;
 always_ff @(posedge clk)begin
  previous_finish<=finish;
  if(reset||source_restart)begin scanning<=0;centre<=0;previous_finish<=0;end
  else if(capture_sealed||job_done||finish!=previous_finish||invalidate_history)begin scanning<=1;centre<=0;end
  else if(scanning&&!job_valid&&!job_busy)begin
   if(issue||centre==4'(HIST_LEN-1))begin scanning<=0;centre<=0;end
   else centre<=centre+4'd1;
  end
 end
 always_comb begin
  logic [BANKS-1:0] avail_all, avail_clean;
  logic [BANK_BITS-1:0] clean_bank, any_bank;
  valid=0;
  for(int j=0;j<HIST_LEN;j++)if(j>=HIST_LEN-int'(history_count))valid[history_bank[j]]=1;
  for(int i=0;i<BANKS;i++) begin
   avail_all[i]   = !pins[i] && !(cap_busy && cap_bank == BANK_BITS'(i));
   avail_clean[i] = avail_all[i] && !valid[i];
  end
  have_clean = |avail_clean;
  free_valid = |avail_all;
  clean_bank = '0;
  any_bank   = '0;
  // First reuse a bank outside both the active job and recent history (parallel encoders break valid[free_bank] critical path!).
  for(int i=BANKS-1;i>=0;i--) begin
   if(avail_clean[i]) clean_bank = BANK_BITS'(i);
   if(avail_all[i])   any_bank   = BANK_BITS'(i);
  end
  free_bank = have_clean ? clean_bank : any_bank;
  candidate_mask=0;
  for(int j=0;j<REF_CNT;j++)if(candidate_references[j])candidate_mask[reference_bank[j]]=1;
 end
 assign capture_ready=!reset&&!source_restart&&!cap_busy&&free_valid&&next_sequence!=32'hffffffff;
 assign capture_bank=cap_busy?cap_bank:free_bank;
 assign capture_generation=cap_busy?{cap_epoch,cap_sequence}:{epoch,next_sequence};
 // Include the eligible-but-not-yet-registered job in EOF drain ownership.
 assign busy=cap_busy||job_busy||job_valid||scanning||(finish!=previous_finish);
 assign job_cancel=job_busy&&job_epoch!=epoch;
 always_ff @(posedge clk)begin
  if(reset)begin
   history_count<=0;history_parity<=0;pins<=0;epoch<=0;next_sequence<=0;cap_busy<=0;job_busy<=0;job_valid<=0;
   cap_bank<=0;cap_sequence<=0;cap_epoch<=0;cap_field<=0;cap_parity<=0;latest_sequence<=0;
   have_last<=0;last_field<=0;last_job_sequence<=0;have_last_job<=0;
   dropped_fields<=0;protocol_error<=0;job_epoch<=0;job_reference_valid<=0;restart_seen<=0;
   for(int j=0;j<HIST_LEN;j++)history_bank[j]<=0;
   for(int j=0;j<REF_CNT;j++)job_bank[j]<=0;
  end else begin
   protocol_error<=0;restart_seen<=source_restart;
   if(capture_start)begin
    if(next_sequence!=32'hffffffff)next_sequence<=next_sequence+32'd1;
    have_last<=1;last_field<=capture_field;
    if(!continuity)begin history_count<=0;have_last_job<=0;end
    if(capture_ready)begin
     cap_busy<=1;cap_bank<=free_bank;cap_sequence<=next_sequence;cap_epoch<=epoch;
     cap_field<=capture_field;cap_parity<=capture_parity;
     if(!have_clean)history_count<=0;
    end else if(dropped_fields!=32'hffffffff)dropped_fields<=dropped_fields+32'd1;
   end
   if(capture_sealed)begin
    if(!cap_busy)protocol_error<=1;
    else begin
     cap_busy<=0;
     if(capture_good&&cap_epoch==epoch&&!source_restart)begin
      for(int j=0;j<HIST_LEN-1;j++)begin history_bank[j]<=history_bank[j+1];end
      history_bank[HIST_LEN-1]<=cap_bank;history_parity<={cap_parity,history_parity[HIST_LEN-1:1]};
      latest_sequence<=cap_sequence;
      if(history_count!=0&&cap_sequence==latest_sequence+1)begin
       if(history_count<4'(HIST_LEN))history_count<=history_count+4'd1;
      end else history_count<=1;
     end
    end
   end
   if(issue)begin
    job_valid<=1;job_epoch<=epoch;pins<=candidate_mask;
    last_job_sequence<=candidate_last;have_last_job<=1;job_reference_valid<=candidate_references;
    for(int j=0;j<REF_CNT;j++)job_bank[j]<=candidate_references[j]?reference_bank[j]:'0;
   end
   if(job_valid&&job_ready)begin job_valid<=0;job_busy<=1;end
   // NTSC Group 3 uses reference zero only for the even field; PAL Transform 3D uses all 8 banks for both fields!
   if(!PAL_MODE && job_busy && job_odd_active && job_reference_valid[0])
    pins[job_bank[0]] <= 1'b0;
   if(job_done)begin
    if(!job_busy)protocol_error<=1;
    else begin job_busy<=0;pins<=0;end
   end
   if(restart_event)begin
    epoch<=epoch+32'd1;history_count<=0;have_last<=0;have_last_job<=0;next_sequence<=0;
    if(!job_busy&&!(job_valid&&job_ready))begin job_valid<=0;pins<=0;end
   end
  end
 end
// Observe captures that overwrite a bank in the contiguous history.
 // The trigger mirrors the branch that clears history_count on bank reuse.
 logic [15:0] reuse_count;
 always_ff @(posedge clk) begin
  if(reset || source_restart) reuse_count <= 0;
  else if(capture_start && capture_ready && job_busy && job_odd_active &&
          job_reference_valid[0] && free_bank == job_bank[0])
   reuse_count <= reuse_count + 16'd1;
 end
 logic [15:0] eviction_count;
 logic [27:0] last_eviction_tag;
 always_ff @(posedge clk) begin
  if(reset || source_restart) begin
   eviction_count <= 0;
   last_eviction_tag <= 0;
  end else if(capture_start && capture_ready && !have_clean) begin
   eviction_count <= eviction_count + 16'd1;
   last_eviction_tag <= capture_field[27:0];
  end
 end
 generate if (ENABLE_JTAG_PROBES) begin: jtag_eviction
  altsource_probe #(.instance_id("CEVT"),.source_width(0),.probe_width(64),
   .sync_source_clk("YES")) eviction_probe(
    .source_clk(clk),.source_ena(1'b1),.source(),
    .probe({reuse_count,eviction_count,4'he,last_eviction_tag}));
 end endgenerate
endmodule
