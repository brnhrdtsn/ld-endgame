// Causal symmetric FIR decimator. Snapshot isolates the MAC job from input writes.
// Caller must leave ceil(((TAPS+1)/2)/LANES)+1 clocks between output jobs.
module audio_folded_fir #(
 parameter integer TAPS=101,DECIM=5,LANES=8,IN_W=11,OUT_W=18,SHIFT=13,
 parameter COEFF_FILE="audio_common.hex"
)(input logic clk,reset,in_valid,in_good,
 input logic signed [IN_W-1:0] in_sample,
 output logic out_valid,out_good,overrun,
 output logic signed [OUT_W-1:0] out_sample);
 localparam integer TERMS=(TAPS+1)/2,STEPS=(TERMS+LANES-1)/LANES;
 localparam integer GW=$clog2(TAPS);
 logic signed [IN_W-1:0] history[0:TAPS-2];
 logic signed [IN_W:0] pairs[0:TERMS-1];
 logic [GW-1:0] good_run;
 logic signed [17:0] coeff[0:TAPS-1];
 localparam integer ACC_W=(IN_W+19+$clog2(STEPS)<56)?IN_W+19+$clog2(STEPS):56;
 localparam integer RAW_SUM_W=IN_W+20+$clog2(TERMS);
 localparam integer SUM_W=(RAW_SUM_W>SHIFT+2?RAW_SUM_W:SHIFT+2)<56?(RAW_SUM_W>SHIFT+2?RAW_SUM_W:SHIFT+2):56;
 logic signed [ACC_W-1:0] accum[0:LANES-1];logic signed [SUM_W-1:0] total,rounded;
 logic signed [IN_W:0] pair_value[0:LANES-1];
 logic signed [17:0] tap[0:LANES-1];
 integer phase,step;
 logic busy,finish,job_good;
 initial $readmemh(COEFF_FILE,coeff);
 always_comb begin
  total=0;
  for(integer lane=0;lane<LANES;lane++) begin
   total=total+SUM_W'(accum[lane]); pair_value[lane]=0;tap[lane]=0;
   if(step*LANES+lane<TERMS) begin
    pair_value[lane]=pairs[lane];
    tap[lane]=coeff[step*LANES+lane];
   end
  end
  rounded=(total+(SUM_W'(1)<<<(SHIFT-1)))>>>SHIFT;
 end
 always_ff @(posedge clk) begin
  out_valid<=0;
  if(reset) begin
   phase<=0;step<=0;busy<=0;finish<=0;good_run<=0;job_good<=0;
   out_good<=0;out_sample<=0;overrun<=0;
   for(integer j=0;j<TAPS-1;j++) history[j]<=0;
   for(integer j=0;j<TERMS;j++) pairs[j]<=0;
   for(integer j=0;j<LANES;j++) accum[j]<=0;
  end else begin
   if(busy) begin
    for(integer j=0;j<TERMS;j++)begin
     if(j+LANES<TERMS)pairs[j]<=pairs[j+LANES];else pairs[j]<=0;
    end
    for(integer j=0;j<LANES;j++) accum[j]<=accum[j]+pair_value[j]*tap[j];
    if(step==STEPS-1) begin busy<=0;finish<=1;end
    else step<=step+1;
   end
   if(finish) begin
    finish<=0;out_valid<=1;out_good<=job_good && rounded==$signed(OUT_W'(rounded));
    out_sample<=OUT_W'(rounded);
   end
   if(in_valid) begin
    history[0]<=in_good?in_sample:'0;
    for(integer j=1;j<TAPS-1;j++) history[j]<=history[j-1];
    if(!in_good)good_run<=0;else if(good_run<GW'(TAPS-1))good_run<=good_run+1'b1;
    if(phase==DECIM-1) begin
     phase<=0;
     if(busy || finish) overrun<=1;
     else begin
      pairs[0]<=$signed((IN_W+1)'(in_good?in_sample:IN_W'(0)))+$signed((IN_W+1)'(history[TAPS-2]));
      for(integer j=1;j<TERMS;j++)begin
       if(j==TAPS/2)pairs[j]<=$signed(history[j-1]);
       else pairs[j]<=$signed((IN_W+1)'(history[j-1]))+$signed((IN_W+1)'(history[TAPS-2-j]));
      end
      job_good<=in_good && good_run==GW'(TAPS-1);busy<=1;step<=0;
      for(integer j=0;j<LANES;j++) accum[j]<=0;
     end
    end else phase<=phase+1;
   end
  end
 end
endmodule
