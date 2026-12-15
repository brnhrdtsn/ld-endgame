`timescale 1ns/1ps
// Transport integration only: fixture positions are nominal, not corrected media time.
module tb_hps_pcm_presentation #(parameter real CORE_HALF=6.25);
 logic clk=0,core_clk=0;always #5 clk=~clk;always #(CORE_HALF) core_clk=~core_clk;
 logic aclr=1,bridge_reset=0,csr_read=0,csr_write=0;
 logic [3:0] csr_address=0,csr_byteenable=15;logic [31:0] csr_writedata=0;
 wire [31:0] csr_readdata;wire csr_waitrequest,fault,ready,active,pcm_valid,pcm_ready;
 wire [63:0] pcm_epoch,pcm_frame;wire signed [15:0] pcm_left,pcm_right;wire [1:0] pcm_good;
 hps_pcm_ingress ingress(.*);
 logic reset=1,restart=0,video_valid=0,play_request=0;
 logic [63:0] restart_epoch=0,restart_frame=0;
 wire queue_fault,playing,out_valid;wire signed [15:0] out_left,out_right;
 wire [1:0] out_good;wire [63:0] out_frame,out_epoch;wire [6:0] level;
 wire [31:0] underruns,overflows,sequence_errors,stale_inputs;
 audio_presentation #(.DEPTH(64),.PREFILL(8)) queue(
  .clk(core_clk),.reset,.restart,.restart_epoch,.restart_frame,
  .in_valid(pcm_valid&&pcm_ready),.in_ready(pcm_ready),.in_accepted(),
  .in_epoch(pcm_epoch),.in_frame(pcm_frame),.in_left(pcm_left),.in_right(pcm_right),.in_good(pcm_good),
  .video_valid,.video_good(1'b1),.video_epoch(restart_epoch),.video_field(64'd0),.video_frame(restart_frame),
  .play_request,.out_valid,.out_left,.out_right,.out_good,.out_frame,.out_epoch,
  .active(),.playing,.fault(queue_fault),.epoch(),.cursor(),.level,.av_skew(),
  .underruns,.overflows,.sequence_errors,.stale_inputs,.stale_video(),.invalid_pcm(),.start_misses(),.video_repeats(),.video_drops());
 logic [33:0] fixture[0:12256];
 integer checks=0,stalls=0,received=0,base=0,count=0;logic silence=0;
 always @(posedge core_clk) if(!reset&&pcm_valid&&!pcm_ready)stalls++;
 always @(negedge core_clk) if(out_valid)begin
  if(out_epoch!==restart_epoch||out_frame!==restart_frame+64'(received))$fatal(1,"output provenance");
  if(silence)begin
   if(out_good!==0||out_left!==0||out_right!==0)$fatal(1,"underrun not silent");
  end else begin
   if(received>=count||out_good!==fixture[base+received][33:32]||
    out_left!==(fixture[base+received][32]?fixture[base+received][15:0]:16'd0)||
    out_right!==(fixture[base+received][33]?fixture[base+received][31:16]:16'd0))$fatal(1,"PCM mismatch %0d",received);
   checks++;
  end
  received++;
 end
 task wr(input integer a,input logic [31:0] d);
  @(negedge clk);csr_address=4'(a);csr_writedata=d;csr_write=1;
  @(posedge clk);while(csr_waitrequest)@(posedge clk);
  @(negedge clk);csr_write=0;
 endtask
 task send_block(input integer offset,n,seq);
  logic [63:0] f;
  f=restart_frame+64'(offset);
  wr(6,restart_epoch[31:0]);wr(6,restart_epoch[63:32]);wr(6,f[31:0]);wr(6,f[63:32]);
  wr(6,32'(seq));wr(6,32'(n));wr(6,0);wr(6,0);
  for(integer k=0;k<n;k++)begin wr(7,fixture[base+offset+k][31:0]);wr(8,{30'd0,fixture[base+offset+k][33:32]});end
  wr(0,4);if(fault)$fatal(1,"mailbox fault");
 endtask
 task request_one;
  @(posedge core_clk);#1;play_request=1;
  @(posedge core_clk);#1;play_request=0;
  repeat(78)@(posedge core_clk);
 endtask
 task run_epoch(input logic [63:0] e,f,input integer b,n);
  base=b;count=n;received=0;silence=0;
  @(negedge core_clk);restart_epoch=e;restart_frame=f;restart=1;
  @(negedge core_clk);restart=0;
  wr(2,e[31:0]);wr(3,e[63:32]);wr(4,f[31:0]);wr(5,f[63:32]);wr(0,1);
  fork
   begin
    for(integer off=0;off<n;off+=256)send_block(off,n-off>256?256:n-off,off/256);
    wr(0,2);wait(!active);
   end
   begin
    wait(level==64&&pcm_valid&&!pcm_ready);repeat(100)@(negedge core_clk);
    if(queue_fault||overflows||sequence_errors)$fatal(1,"held valid overflowed queue");
    video_valid=1;@(negedge core_clk);video_valid=0;wait(playing);
    for(integer k=0;k<n;k++)request_one();
   end
  join
  if(received!=n||fault||queue_fault||level!=0||underruns||overflows||sequence_errors||stale_inputs)$fatal(1,"epoch failed");
  silence=1;request_one();if(underruns!=1||received!=n+1)$fatal(1,"underrun count");
 endtask
 initial begin
  $readmemh("pcm.hex",fixture);
  repeat(10)@(negedge clk);aclr=0;wait(ready);
  @(negedge core_clk);reset=0;
  run_epoch(64'h100000004,64'h100000000,0,12000);
  run_epoch(64'h100000005,64'h200000000,12000,257);
  if(stalls==0||checks!=12257)$fatal(1,"coverage");
  $display("PASS HPS_PCM_PRESENTATION checked=%0d stalls=%0d epochs=2 underruns=2",checks,stalls);$finish;
 end
 initial begin #50000000;$fatal(1,"timeout");end
endmodule
