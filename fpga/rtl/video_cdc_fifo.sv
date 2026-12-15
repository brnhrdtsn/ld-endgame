// Use the installed Altera FIFO implementation for both simulation and synthesis.
// aclr is a coordinated cold reset; unilateral reset is not supported.
module video_cdc_fifo #(parameter integer WIDTH=104, parameter RAM_BLOCK_TYPE="AUTO")(
 input wire aclr,wrclk,rdclk,wrreset,rdreset,
 input wire [WIDTH-1:0] data,input wire valid,output wire ready,
 output wire [WIDTH-1:0] q,output wire available,input wire take
);
 wire full,empty;
 // aclr goes only to the vendor FIFO's asynchronous reset input. Handshake
 // logic must use resets released synchronously in its own clock domain.
 assign ready=!full&&!wrreset;assign available=!empty&&!rdreset;
 dcfifo #(.intended_device_family("Agilex 5"),.lpm_width(WIDTH),
  .ram_block_type(RAM_BLOCK_TYPE),.lpm_numwords(16),.lpm_widthu(4),.lpm_showahead("ON"),
  .overflow_checking("ON"),.underflow_checking("ON"),.use_eab("ON"),
  .rdsync_delaypipe(4),.wrsync_delaypipe(4),
  .read_aclr_synch("ON"),.write_aclr_synch("ON")) fifo(
  .aclr(aclr),.wrclk(wrclk),.rdclk(rdclk),.data(data),
  .wrreq(valid&&ready),.rdreq(take&&available),.q(q),.wrfull(full),.rdempty(empty),
  .rdfull(),.wrempty(),.rdusedw(),.wrusedw(),.eccstatus());
endmodule
