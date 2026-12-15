`timescale 1ns/1ps
module tb_video_fifo_reset;
 logic aclr=1,wrclk=0,rdclk=0,wr_run=0,rd_run=0;
 always #5 if(wr_run) wrclk=~wrclk;
 always #7 if(rd_run) rdclk=~rdclk;
 wire wrreset,rdreset;
 ipm_cdc_async_rst wr_sync(.clk(wrclk),.arst_in(aclr),.srst_out(wrreset));
 ipm_cdc_async_rst rd_sync(.clk(rdclk),.arst_in(aclr),.srst_out(rdreset));
 logic [7:0] data=0;logic valid=0,take=0;
 wire [7:0] q;wire ready,available;
 video_cdc_fifo #(.WIDTH(8)) dut(.*);
 task automatic send(input logic [7:0] value);
  @(negedge wrclk);data=value;valid=1;
  do @(posedge wrclk);while(!ready);
  @(negedge wrclk);valid=0;
 endtask
 task automatic receive(input logic [7:0] value);
  wait(available);@(negedge rdclk);
  if(q!==value) $fatal(1,"FIFO data mismatch: got %h expected %h",q,value);
  take=1;@(posedge rdclk);@(negedge rdclk);take=0;
 endtask
 initial begin
  // Release cold reset while BOTH clocks are stopped. No handshake may open.
  #23;aclr=0;#31;
  if(ready!==0||available!==0) $fatal(1,"Raw reset release opened handshake");
  wr_run=1;wait(!wrreset);send(8'h31);
  #100;if(available!==0) $fatal(1,"Stopped reader exposed data");
  rd_run=1;receive(8'h31);
  send(8'h82);wait(available);
  // Flush unread data with a stopped reader; release must wait for its clock.
  @(negedge rdclk);rd_run=0;#3;aclr=1;#2;
  if(ready!==0||available!==0) $fatal(1,"Reset assertion did not close handshake");
  #29;aclr=0;wait(!wrreset);send(8'hc4);
  #100;if(available!==0) $fatal(1,"Reader reopened before reset synchronization");
  rd_run=1;receive(8'hc4);
  repeat(12) @(posedge rdclk);
  if(available) $fatal(1,"Stale pre-reset data survived");
  $display("PASS: FIFO reset release with stopped clocks and unread-data flush");$finish;
 end
 initial begin #10000;$fatal(1,"FIFO reset timeout");end
endmodule
