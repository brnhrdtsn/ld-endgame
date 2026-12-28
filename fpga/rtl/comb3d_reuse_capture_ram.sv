// 2 x 1024 full-precision samples + flags, two samples per writer fetch.
// PAL_PACK8=0 (NTSC): 47-bit sample+C2 -> 94-bit read pair (5 M20Ks).
// PAL_PACK8=1 (PAL):  27-bit sample+flags only (no C2!) -> 54-bit read pair (3 M20Ks).
module comb3d_reuse_capture_ram #(
 parameter bit PAL_PACK8 = 1'b0,
 localparam int DW = PAL_PACK8 ? 27 : 47
)(
 input wire clk,write,input wire [10:0] write_address,input wire [DW-1:0] data,
 input wire read,input wire [9:0] read_address,output wire [2*DW-1:0] q
);
 altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
 .ram_block_type("M20K"),.width_a(DW),.widthad_a(11),.numwords_a(2048),
 .width_b(2*DW),.widthad_b(10),.numwords_b(1024),.width_byteena_a(1),
 .address_reg_b("CLOCK0"),.outdata_reg_b("UNREGISTERED"),
 .read_during_write_mode_mixed_ports("DONT_CARE"),.lpm_type("altsyncram")) ram(
 .clock0(clk),.clock1(),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
 .aclr0(1'b0),.aclr1(1'b0),.address_a(write_address),.address_b(read_address),
 .addressstall_a(1'b0),.addressstall_b(!read),.byteena_a(1'b1),.byteena_b(1'b1),
 .data_a(data),.data_b({2*DW{1'b0}}),.wren_a(write),.wren_b(1'b0),.rden_a(1'b1),.rden_b(1'b1),
 .q_a(),.q_b(q),.eccstatus());
endmodule
