// One M20K-sized 1024x20 row: two-pixel fill, one-pixel sample read.
// The scheduler prohibits writing any slot while a processing job pins it.
module comb3d_reuse_cache #(
 parameter integer SLOTS=12
)(
 input wire clk,write,input wire [4:0] write_slot,input wire [8:0] write_address,
 input wire [79:0] write_data,
 input wire read,input wire [9:0] read_address,
 output wire [39:0] q[0:SLOTS-1]
);
 for(genvar slot=0;slot<SLOTS;slot++)begin: rows
  altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
   .ram_block_type("M20K"),.width_a(80),.widthad_a(9),.numwords_a(512),
   .width_b(40),.widthad_b(10),.numwords_b(1024),.width_byteena_a(1),
   .address_reg_b("CLOCK0"),.outdata_reg_b("UNREGISTERED"),
   .read_during_write_mode_mixed_ports("DONT_CARE"),.lpm_type("altsyncram")) ram(
   .clock0(clk),.clock1(),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
   .aclr0(1'b0),.aclr1(1'b0),.address_a(write_address),.address_b(read_address),
   .addressstall_a(1'b0),.addressstall_b(!read),.byteena_a(1'b1),.byteena_b(1'b1),
   .data_a(write_data),.data_b(40'd0),.wren_a(write&&write_slot==slot),.wren_b(1'b0),.rden_a(1'b1),.rden_b(1'b1),
   .q_a(),.q_b(q[slot]),.eccstatus());
 end
endmodule
