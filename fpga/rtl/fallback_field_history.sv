// A six-field window serves two consecutive BWDIF pictures. Four of the
// fields overlap between their stencils. Retain the single-picture option
// for comparing read service under otherwise identical traffic.
// The reader pins its active window until its completion (including AXI drain).
module fallback_field_history #(
 parameter bit PAIRED=1,
 parameter bit PAL_MODE=1'b0,
 localparam integer N=5+int'(PAIRED)
)(
 input wire clk,reset,flush,commit_valid,commit_complete,commit_parity,
 input wire film_rate,suppress_jobs,
 input wire [3:0] commit_bank,input wire [63:0] commit_time,
 output wire job_valid,input wire job_ready,
 output logic [4*N-1:0] job_banks,output logic job_parity,job_midpoint,output logic [63:0] job_time,next_time,
 input wire done,output wire discard,output wire cancel,output logic overrun,
 output logic [15:0] pins,output wire busy,discontinuity
);
 logic [4*(N-1)-1:0] history_banks;
 logic [2:0] count;
 logic prev_parity;
 logic [63:0] newest_time,previous_time,older_time;
 logic skip_field;logic [2:0] film_phase;
 logic pending,active,invalidated;
 logic [15:0] pending_pins,active_pins,history_pins;
 localparam logic [63:0] MIN_INTERVAL = PAL_MODE ? 64'd720000 : 64'd600000;
 localparam logic [63:0] MAX_INTERVAL = PAL_MODE ? 64'd880000 : 64'd735000;
 wire [63:0] interval=commit_time-newest_time;
 wire follows=commit_parity!=prev_parity&&interval>=MIN_INTERVAL&&interval<=MAX_INTERVAL;
 wire gap=commit_valid&&(!commit_complete||(count!=0&&!follows));
 assign discontinuity=gap;
 assign cancel=flush||gap||invalidated||suppress_jobs;
 assign discard=cancel;
 assign job_valid=pending&&!cancel&&!active;
 wire take=job_valid&&job_ready;
 assign busy=active||pending;
 always_comb begin
  history_pins=0;
  for(int i=0;i<N-1;i++)if(i<int'(count))history_pins[history_banks[i*4+:4]]=1;
  pins=history_pins|(pending?pending_pins:16'd0)|(active?active_pins:16'd0);
 end
 always_ff @(posedge clk)begin
  if(reset)begin count<=0;pending<=0;active<=0;invalidated<=0;overrun<=0;skip_field<=0;film_phase<=0;end
  else begin
   if(done)begin active<=0;invalidated<=0;end
   if(take)begin pending<=0;active<=1;active_pins<=pending_pins;end
   if(commit_valid&&commit_complete&&!flush)begin
    newest_time<=commit_time;previous_time<=newest_time;older_time<=previous_time;
    prev_parity<=commit_parity;history_banks<={history_banks[4*(N-2)-1:0],commit_bank};
    if(int'(count)<N-1)count<=count+1'b1;
    if(int'(count)==N-1&&follows&&!suppress_jobs)begin
     skip_field<=PAIRED&&!skip_field;
     film_phase<=film_phase==4?3'd0:film_phase+1'b1;
     if(film_rate?(film_phase==0||film_phase==2):!skip_field)begin
      if(!pending||take)begin
       pending_pins<=history_pins|(16'd1<<commit_bank);
       for(int i=0;i<N-1;i++)job_banks[i*4+:4]<=history_banks[(N-2-i)*4+:4];
       job_banks[(N-1)*4+:4]<=commit_bank;
       job_parity<=commit_parity^PAIRED;job_time<=PAIRED?older_time:previous_time;
       next_time<=previous_time;job_midpoint<=film_rate&&film_phase==2;pending<=1;
      end else overrun<=1;
     end
    end
   end
   if(gap||flush)begin
    count<=!flush&&commit_complete?1:0;pending<=0;skip_field<=0;film_phase<=0;
    if(active&&!done)invalidated<=1;
   end
   if(suppress_jobs)begin
    pending<=0;skip_field<=0;film_phase<=0;
    if(active&&!done)invalidated<=1;
   end
  end
 end
endmodule
