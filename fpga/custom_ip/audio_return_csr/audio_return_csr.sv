module audio_return_csr(input wire clk,reset,
 input wire [4:0] csr_address,input wire csr_read,csr_write,input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,output wire csr_waitrequest,
 output wire [4:0] out_address,output wire out_read,out_write,output wire [31:0] out_writedata,output wire [3:0] out_byteenable,
 input wire [31:0] out_readdata,input wire out_waitrequest,output wire out_reset);
 assign out_address=csr_address;assign out_read=csr_read;assign out_write=csr_write;
 assign out_writedata=csr_writedata;assign out_byteenable=csr_byteenable;
 assign csr_readdata=out_readdata;assign csr_waitrequest=out_waitrequest;assign out_reset=reset;
endmodule
