// Use the installed Altera FIFO implementation for both simulation and synthesis.
// aclr is a coordinated cold reset; unilateral reset is not supported.
module rf_sample_fifo #(parameter integer WIDTH=321)(
 input wire aclr,wrclk,rdclk,wrreset,rdreset,
 input wire [WIDTH-1:0] data,input wire valid,output wire ready,
 output wire burst_room,
 output wire [WIDTH-1:0] q,output wire available,input wire take
);
 wire full,empty;wire [7:0] used;
 logic [1:0] recent_write;
 always_ff @(posedge wrclk or posedge wrreset)
  if(wrreset)recent_write<=0;
  else recent_write<={recent_write[0],valid&&ready};
 // Wait for the registered occupancy output after the previous burst.
 // 128-word depth fits inside the same 6 M20Ks (512x40 physical blocks) and
 // provides 44.8 us (112 words) of cushion against LPDDR4B write+read contention
 // vs 3.2 us (8 words) at 16-word depth.
 assign burst_room=!wrreset&&!full&&used<=8'd112&&recent_write==0;
 // aclr goes only to the vendor FIFO's asynchronous reset input. Handshake
 // logic must use resets released synchronously in its own clock domain.
 assign ready=!full&&!wrreset;assign available=!empty&&!rdreset;
 dcfifo #(.intended_device_family("Agilex 5"),.lpm_width(WIDTH),
  .lpm_numwords(128),.lpm_widthu(8),.add_usedw_msb_bit("ON"),.lpm_showahead("ON"),
  .overflow_checking("ON"),.underflow_checking("ON"),.use_eab("ON"),
  .rdsync_delaypipe(4),.wrsync_delaypipe(4),
  .read_aclr_synch("ON"),.write_aclr_synch("ON")) fifo(
  .aclr(aclr),.wrclk(wrclk),.rdclk(rdclk),.data(data),
  .wrreq(valid&&ready),.rdreq(take&&available),.q(q),.wrfull(full),.rdempty(empty),
  .rdfull(),.wrempty(),.rdusedw(),.wrusedw(used),.eccstatus());
endmodule
