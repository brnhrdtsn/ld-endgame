`timescale 1ns/1ps
module tb_hps_pcm_ingress #(parameter real CORE_HALF=6.25);
 logic clk=0,core_clk=0,core_run=1;always #5 clk=~clk;always #(CORE_HALF) if(core_run)core_clk=~core_clk;
 logic aclr=1,bridge_reset=0,csr_read=0,csr_write=0;
 logic [3:0] csr_address=0,csr_byteenable=15;logic [31:0] csr_writedata=0;
 wire [31:0] csr_readdata;wire csr_waitrequest,fault,ready,active,pcm_valid;
 logic pcm_ready=0,consume=0;wire [63:0] pcm_epoch,pcm_frame;wire signed [15:0] pcm_left,pcm_right;wire [1:0] pcm_good;
 hps_pcm_ingress dut(.*);
 integer received=0,checks=0,seed=32'h456789ab;logic [63:0] expected_epoch=0,expected_frame=0;
 logic held=0;logic [161:0] held_word;
 always @(negedge core_clk)pcm_ready=consume&&($urandom(seed)%4!=0);
 always @(posedge core_clk)begin
  if(!dut.core_reset)begin
   if(held&&!dut.poison_sync&&{pcm_epoch,pcm_frame,pcm_good,pcm_right,pcm_left}!==held_word)$fatal(1,"backpressure changed output");
   if(pcm_valid&&pcm_ready)begin
    if(pcm_epoch!==expected_epoch||pcm_frame!==expected_frame||pcm_left!==16'(expected_frame)||pcm_right!==~16'(expected_frame)||pcm_good!==2'(expected_frame))
     $fatal(1,"PCM mismatch got epoch%0d frame%0d data%h/%h good%0d expected%0d/%0d",pcm_epoch,pcm_frame,pcm_left,pcm_right,pcm_good,expected_epoch,expected_frame);
    expected_frame=expected_frame+1;received++;checks++;
   end
  end
  held=pcm_valid&&!pcm_ready&&!dut.core_reset;held_word={pcm_epoch,pcm_frame,pcm_good,pcm_right,pcm_left};
 end
 task wr(input integer a,input logic [31:0] d);
  @(negedge clk);csr_address=4'(a);csr_writedata=d;csr_write=1;
  @(posedge clk);while(csr_waitrequest)@(posedge clk);
  @(negedge clk);csr_write=0;
 endtask
 task cold;
  @(negedge clk);aclr=1;consume=0;csr_write=0;bridge_reset=0;core_run=1;held=0;
  repeat(6)@(negedge clk);aclr=0;
  wait(ready);repeat(3)@(negedge clk);received=0;
 endtask
 task start(input logic [63:0] e,input logic [63:0] f);
  expected_epoch=e;expected_frame=f;
  wr(2,e[31:0]);wr(3,e[63:32]);wr(4,f[31:0]);wr(5,f[63:32]);wr(0,1);
  if(fault||!active)$fatal(1,"start failed");
 endtask
 task header(input logic [63:0] e,input logic [63:0] f,input integer seq,n);
  wr(6,e[31:0]);wr(6,e[63:32]);wr(6,f[31:0]);wr(6,f[63:32]);wr(6,32'(seq));wr(6,32'(n));wr(6,0);wr(6,0);
 endtask
 task block_send(input logic [63:0] e,input logic [63:0] f,input integer seq,n);
  header(e,f,seq,n);
  for(integer k=0;k<n;k++)begin wr(7,{~16'(f+k),16'(f+k)});wr(8,32'((f+k)&3));end
  wr(0,4);if(fault)$fatal(1,"commit failed seq%0d",seq);
 endtask
 task drained(input integer n);
  wait(received==n);repeat(12)@(negedge clk);
  if(fault||!dut.all_free)$fatal(1,"drain failed");
 endtask
 task poisoned;
  repeat(12)@(negedge clk);if(!fault||pcm_valid)$fatal(1,"fault did not quarantine");
 endtask
 initial begin
  cold();start(64'h100000002,64'h8000000000001000);consume=1;
  for(integer b=0;b<8;b++)block_send(64'h100000002,64'h8000000000001000+256*b,b,256);
  block_send(64'h100000002,64'h8000000000001800,8,7);drained(2055);wr(0,2);wait(!active);
  // New epoch, nonzero frame, bank ownership continues across restart.
  start(64'h100000003,900);block_send(64'h100000003,900,0,1);drained(2056);wr(0,2);wait(!active);
  // Both banks full: header writes stall but STOP must still drain.
  cold();start(2,0);block_send(2,0,0,256);block_send(2,256,1,256);
  @(negedge clk);csr_address=6;csr_write=1;#1;if(!csr_waitrequest)$fatal(1,"owned bank not protected");
  @(negedge clk);csr_write=0;wr(0,2);repeat(8)@(negedge clk);if(!active)$fatal(1,"early stop ack");
  @(negedge core_clk);core_run=0;repeat(20)@(negedge clk);if(!active)$fatal(1,"stopped clock acknowledged");
  core_run=1;consume=1;drained(512);wait(!active);
  // Partial bank can be aborted without publishing, then filled afresh.
  start(3,80);header(3,80,0,2);wr(7,0);wr(0,8);block_send(3,80,0,2);drained(514);
  wr(0,2);wait(!active);wr(0,1);poisoned(); // stale epoch restart
  cold();start(1,0);header(1,0,0,1);wr(7,0);wr(0,4);poisoned(); // half record
  cold();start(1,0);header(2,0,0,1);wr(7,32'hffff0000);wr(8,0);wr(0,4);poisoned(); // wrong epoch
  cold();start(1,0);header(1,1,0,1);wr(7,0);wr(8,0);wr(0,4);poisoned(); // frame gap
  cold();start(1,0);header(1,0,1,1);wr(7,0);wr(8,0);wr(0,4);poisoned(); // sequence gap
  cold();start(1,0);header(1,0,0,1);wr(7,0);wr(8,4);poisoned(); // invalid flags
  cold();start(1,0);header(1,0,0,0);poisoned(); // zero count
  cold();start(1,0);header(1,0,0,257);poisoned(); // oversize
  cold();start(1,0);header(1,0,0,2);wr(7,0);wr(8,0);wr(0,4);poisoned(); // short block
  cold();start(1,0);header(1,0,0,1);wr(6,1);poisoned(); // excess header
  cold();start(1,64'hffffffffffffffff);header(1,64'hffffffffffffffff,0,1);wr(7,0);wr(8,0);wr(0,4);poisoned(); // frame wrap
  cold();start(1,0);block_send(1,0,0,1);header(1,1,0,1);wr(7,0);wr(8,0);wr(0,4);poisoned(); // duplicate sequence
  cold();start(1,0);wr(8,0);poisoned(); // second half first
  cold();start(1,0);csr_byteenable=3;wr(7,0);csr_byteenable=15;poisoned();
  cold();start(1,0);header(1,0,0,1);wr(7,0);wr(0,2);wait(!active);if(fault||pcm_valid)$fatal(1,"partial stop");
  start(2,0);consume=1;block_send(2,0,0,1);drained(1);
  // Bridge loss quarantines a held output until coordinated cold reset.
  cold();start(1,0);block_send(1,0,0,1);wait(pcm_valid);bridge_reset=1;poisoned();
  cold();start(4,40);consume=1;block_send(4,40,0,3);drained(3);
  // Cold reset while destination clock is stopped cannot advertise readiness.
  @(negedge core_clk);core_run=0;aclr=1;repeat(8)@(negedge clk);aclr=0;
  repeat(20)@(negedge clk);if(ready||pcm_valid)$fatal(1,"stopped-core reset ready");
  core_run=1;wait(ready);
  $display("PASS HPS_PCM_INGRESS checked=%0d ownership/stalls/restart/faults",checks);$finish;
 end
 initial begin #10000000;$fatal(1,"timeout");end
endmodule
