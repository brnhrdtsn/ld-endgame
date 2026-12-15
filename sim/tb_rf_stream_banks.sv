`timescale 1ns/1ps
module tb_rf_stream_banks;
 logic clk=0;always #5 clk=~clk;
 logic reset=1,memory_ready=1,abort_epoch=0,io_error=0,sample_underrun=0;
 logic claim_valid=0,seal_valid=0,seal_last=0,write_fenced=0,start_valid=0;
 logic fetch_ready=0,retire_valid=0;
 logic [63:0] seal_sequence=0,retire_sequence=0;
 logic [31:0] seal_words=0;
 wire claim_ready,claim_bank,fetch_valid,fetch_bank,fetch_last,started,drained,fault,control_ready;
 wire [29:0] claim_address,fetch_address;wire [31:0] fetch_words;
 wire [63:0] claim_sequence,fetch_sequence,fetch_first_index;
 wire [3:0] fault_code;wire [1:0] free_banks,sealed_banks;
 rf_stream_banks #(.BANK_WORDS(8),.FIRST_INDEX(1000)) dut(.*);
 task tick; @(posedge clk);#1;endtask
 task cold;
  @(negedge clk);reset=1;claim_valid=0;seal_valid=0;start_valid=0;retire_valid=0;
  fetch_ready=0;abort_epoch=0;io_error=0;sample_underrun=0;memory_ready=1;
  tick();@(negedge clk);reset=0;tick();
 endtask
 task claim(input integer seq);
  @(negedge clk);
  if(!claim_ready||claim_sequence!=seq||claim_bank!=(seq%2)||claim_address!='h1000000+(seq%2)*256) $fatal(1,"Bad claim");
  claim_valid=1;tick();@(negedge clk);claim_valid=0;
 endtask
 task seal(input integer seq,input integer count,input bit eof);
  @(negedge clk);seal_valid=1;seal_sequence=seq;seal_words=count;seal_last=eof;write_fenced=1;
  while(!control_ready&&!fault) @(negedge clk);
  tick();@(negedge clk);seal_valid=0;tick();@(negedge clk);
 endtask
 task start;
  @(negedge clk);start_valid=1;while(!control_ready&&!fault) @(negedge clk);
  tick();@(negedge clk);start_valid=0;tick();@(negedge clk);
 endtask
 task fetch(input integer seq,input integer count,input bit eof);
  @(negedge clk);
  if(!fetch_valid||fetch_sequence!=seq||fetch_words!=count||fetch_last!=eof||
     fetch_first_index!=1000+seq*128||fetch_address!='h1000000+(seq%2)*256) $fatal(1,"Bad fetch descriptor");
  repeat(3) begin tick();if(fetch_sequence!=seq||!fetch_valid) $fatal(1,"Descriptor changed under backpressure");end
  @(negedge clk);fetch_ready=1;tick();@(negedge clk);fetch_ready=0;
 endtask
 task retire(input integer seq);
  @(negedge clk);retire_valid=1;retire_sequence=seq;
  while(!control_ready&&!fault) @(negedge clk);
  tick();@(negedge clk);retire_valid=0;tick();@(negedge clk);
 endtask
 task expect_fault(input integer code);
  tick();if(!fault||fault_code!=code||claim_ready||fetch_valid) $fatal(1,"Wrong fault %d expected%d",fault_code,code);
  @(negedge clk);abort_epoch=0;sample_underrun=0;io_error=0;memory_ready=1;seal_valid=0;retire_valid=0;start_valid=0;
  repeat(5)tick();if(!fault||claim_ready||fetch_valid) $fatal(1,"Quarantine reopened");
 endtask
 initial begin
  cold();claim(0);repeat(5)tick();if(fetch_valid) $fatal(1,"Unsealed data visible");seal(0,8,0);
  claim(1);seal(1,8,0);if(claim_ready) $fatal(1,"Overwrite full ring");start();
  // Many wraps; refill while the other bank's read remains outstanding.
  for(integer seq=0;seq<101;seq++) begin
   fetch(seq,seq==100?3:8,seq==100);
   if(seq>=1) begin claim(seq+1);seal(seq+1,seq+1==100?3:8,seq+1==100);end
   repeat(4)tick();
   if(claim_ready&&seq==0) $fatal(1,"Retired before read completion");
   retire(seq);
   // At seq99 the final bank is already sealed; do not refill after EOF.
   if(seq==99) begin fetch(100,3,1);retire(100);break;end
  end
  if(!drained||fault||claim_ready||fetch_valid) $fatal(1,"Bad EOF drain");
  cold();claim(0);seal(0,1,1);start();fetch(0,1,1);retire(0);
  if(!drained) $fatal(1,"Short EOF did not drain");
  // An invalid control pulse must reject an otherwise available fetch.
  cold();claim(0);seal(0,8,0);claim(1);seal(1,8,0);start();
  @(negedge clk);fetch_ready=1;seal_valid=1;seal_sequence=2;
  #1;if(fetch_valid||claim_ready) $fatal(1,"Handshake during rejected seal");
  expect_fault(5);
  // A valid retirement also inserts a bubble before ownership changes.
  cold();claim(0);seal(0,8,0);claim(1);seal(1,8,0);start();fetch(0,8,0);
  @(negedge clk);retire_valid=1;retire_sequence=0;claim_valid=1;
  #1;if(fetch_valid||claim_ready) $fatal(1,"Handshake during retirement");
  tick();@(negedge clk);retire_valid=0;claim_valid=0;
  #1;if(control_ready||claim_ready||fetch_valid) $fatal(1,"Handshake before control commit");
  tick();@(negedge clk);
  #1;if(!claim_ready||!fetch_valid) $fatal(1,"Ownership did not reopen after retirement");
  // Cancel a validated seal before publication on a concurrent external abort.
  cold();claim(0);@(negedge clk);seal_valid=1;seal_sequence=0;seal_words=8;seal_last=0;write_fenced=1;
  tick();if(sealed_banks!=0||control_ready) $fatal(1,"Seal published before commit");
  @(negedge clk);seal_valid=0;abort_epoch=1;expect_fault(1);
  if(sealed_banks!=0||dut.producer!=0||dut.next_index!=1000) $fatal(1,"Aborted control committed");
  // A held request during a commit is evaluated only after READY reopens.
  cold();claim(0);seal(0,8,0);claim(1);seal(1,8,0);start();fetch(0,8,0);
  @(negedge clk);retire_valid=1;retire_sequence=0;tick();
  @(negedge clk);retire_valid=0;start_valid=1;tick();
  if(fault||!control_ready) $fatal(1,"Unaccepted control was evaluated");
  expect_fault(6);
  cold();start();expect_fault(6);
  cold();claim(0);@(negedge clk);seal_valid=1;seal_sequence=0;seal_words=8;seal_last=0;write_fenced=0;expect_fault(5);
  cold();claim(0);seal(1,8,0);expect_fault(5);
  cold();claim(0);seal(0,7,0);expect_fault(5);
  cold();claim(0);seal(0,0,1);expect_fault(5);
  cold();claim(0);seal(0,9,1);expect_fault(5);
  // Inject lifetime-boundary counters without simulating 2^64 samples.
  cold();claim(0);@(negedge clk);force dut.next_index=64'hffffffffffffff80; #1;release dut.next_index;
  seal(0,8,1);expect_fault(5);
  cold();claim(0);@(negedge clk);force dut.next_index=64'hffffffffffffff70; #1;release dut.next_index;
  seal(0,8,1);tick();
  if(fault||dut.next_index!=64'hfffffffffffffff0) $fatal(1,"False index overflow");
  cold();claim(0);@(negedge clk);force dut.next_index=64'h00000000001ffff0; #1;release dut.next_index;
  seal(0,8,1);tick();
  if(fault||dut.next_index!=64'h0000000000200070) $fatal(1,"Low index carry lost");
  cold();@(negedge clk);retire_valid=1;retire_sequence=0;expect_fault(7);
  cold();claim(0);seal(0,8,0);claim(1);seal(1,8,0);start();fetch(0,8,0);
  @(negedge clk);retire_valid=1;retire_sequence=1;expect_fault(7);
  cold();claim(0);@(negedge clk);abort_epoch=1;expect_fault(1);
  cold();@(negedge clk);memory_ready=0;expect_fault(2);
  cold();@(negedge clk);io_error=1;expect_fault(3);
  cold();claim(0);seal(0,8,0);claim(1);seal(1,8,0);start();fetch(0,8,0);retire(0);fetch(1,8,0);retire(1);
  if(fetch_valid||drained||fault) $fatal(1,"Temporary empty ring is not EOF");
  @(negedge clk);sample_underrun=1;expect_fault(4);
  $display("PASS: bounded RF bank wraps, fences, ordering, backpressure, EOF and quarantine");$finish;
 end
 initial begin #1000000;$fatal(1,"timeout");end
endmodule
