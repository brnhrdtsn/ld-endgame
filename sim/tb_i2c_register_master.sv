`timescale 1ns/1ps
module tb_i2c_register_master;
 reg clk=0,reset=1,start=0,read_cmd=0;reg [6:0] address=7'h39;
 reg [7:0] reg_address=8'h20,write_data=8'ha5;
 always #10 clk=~clk;
 tri1 scl,sda;wire irq_n,scl_low,sda_low,busy,done;wire [1:0] error;wire [7:0] read_data;
 assign scl=scl_low?1'b0:1'bz;assign sda=sda_low?1'b0:1'bz;
 i2c_register_master dut(.clk,.reset,.start,.read_cmd,.address,.reg_address,.write_data,
  .scl_in(scl),.sda_in(sda),.scl_low,.sda_low,.busy,.done,.error,.read_data);
 adv7513_model sink(.*);
 integer cases=0;
 task automatic command(input bit rd,input [1:0] expected);
  @(negedge clk);read_cmd=rd;start=1;@(negedge clk);start=0;
  fork
   begin wait(done);end
   begin repeat(260000) @(posedge clk);$fatal(1,"command hung");end
  join_any
  disable fork;
  #1;if(error!==expected || busy || scl_low || sda_low) $fatal(1,"bus case %d error=%d",cases,error);
  cases++;@(negedge clk);
 endtask
 initial begin
  repeat(5) @(negedge clk);reset=0;
  command(0,0);if(sink.registers[8'h20]!==8'ha5) $fatal(1,"write payload");
  command(1,0);if(read_data!==8'ha5 || sink.master_nacks!=1) $fatal(1,"read payload/NACK");
  for(integer i=1;i<=3;i++)begin sink.nack_at=sink.received+i;command(0,1);end
  for(integer i=1;i<=3;i++)begin sink.nack_at=sink.received+i;command(1,1);end
  sink.nack_at=-1;
  fork
   command(1,0);
   begin @(negedge scl);sink.stretch=1;#20000;sink.stretch=0;end
  join
  if(read_data!==8'ha5) $fatal(1,"stretch changed read");
  sink.stretch=1;command(1,2);sink.stretch=0;
  sink.stuck_sda=1;command(0,2);sink.stuck_sda=0;
  #10000;command(1,0);
  @(negedge clk);start=1;@(negedge clk);start=0;wait(busy);#20000;reset=1;#1;
  if(busy || scl_low || sda_low) $fatal(1,"reset release");
  repeat(5) @(negedge clk);reset=0;command(1,0);
  $display("PASS: I2C %0d commands at production divider, read/write, NACK positions, stretch, stuck SCL/SDA, reset and recovery",cases);$finish;
 end
 initial begin #25000000;$fatal(1,"test timeout");end
endmodule
