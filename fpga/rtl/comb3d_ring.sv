// Explicit asynchronous-read MLAB. Each read port has its own physical copy.
// Reads show the new value after a write; consumers may sample the previous
// value at the write edge, but must not require old-data read-after-write.
module comb3d_ring #(parameter integer WIDTH=20,PORTS=1)(
 input wire clk,write_enable,input wire [4:0] write_address,
 input wire [WIDTH-1:0] write_data,
 input wire [4:0] read_address[0:PORTS-1],
 output wire [WIDTH-1:0] read_data[0:PORTS-1]
);
 for(genvar p=0;p<PORTS;p++)begin: port_copy
  altdpram #(.width(WIDTH),.widthad(5),.numwords(32),
   .intended_device_family("Agilex 5"),.ram_block_type("MLAB"),
   .indata_reg("INCLOCK"),.wraddress_reg("INCLOCK"),.wrcontrol_reg("INCLOCK"),
   .rdaddress_reg("UNREGISTERED"),.rdcontrol_reg("UNREGISTERED"),
   .outdata_reg("UNREGISTERED"),.read_during_write_mode_mixed_ports("DONT_CARE"),
   .indata_aclr("OFF"),.wraddress_aclr("OFF"),.wrcontrol_aclr("OFF"),
   .rdaddress_aclr("OFF"),.rdcontrol_aclr("OFF"),.outdata_aclr("OFF")) ram(
   .inclock(clk),.inclocken(1'b1),.wren(write_enable),.wraddress(write_address),.data(write_data),
   .rdaddress(read_address[p]),.rden(1'b1),.q(read_data[p]),
   .outclock(1'b0),.outclocken(1'b1),.aclr(1'b0),.sclr(1'b0),
   .wraddressstall(1'b0),.rdaddressstall(1'b0),.byteena(1'b1));
 end
endmodule
