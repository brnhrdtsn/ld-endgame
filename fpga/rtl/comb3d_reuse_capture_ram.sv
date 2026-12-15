// 2 x 1024 full-precision samples + 1-bit dropout-repaired + 1-bit RF-shallow flag, two samples per writer fetch.
module comb3d_reuse_capture_ram(
 input wire clk,write,input wire [10:0] write_address,input wire [46:0] data,
 input wire read,input wire [9:0] read_address,output wire [93:0] q
);
 altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
 .ram_block_type("M20K"),.width_a(47),.widthad_a(11),.numwords_a(2048),
 .width_b(94),.widthad_b(10),.numwords_b(1024),.width_byteena_a(1),
 .address_reg_b("CLOCK0"),.outdata_reg_b("UNREGISTERED"),
 .read_during_write_mode_mixed_ports("DONT_CARE"),.lpm_type("altsyncram")) ram(
 .clock0(clk),.clock1(),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
 .aclr0(1'b0),.aclr1(1'b0),.address_a(write_address),.address_b(read_address),
 .addressstall_a(1'b0),.addressstall_b(!read),.byteena_a(1'b1),.byteena_b(1'b1),
 .data_a(data),.data_b(94'd0),.wren_a(write),.wren_b(1'b0),.rden_a(1'b1),.rden_b(1'b1),
 .q_a(),.q_b(q),.eccstatus());
endmodule
