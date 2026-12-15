// Wide DDR write / single pixel read. Address selection is performed inside
// the M20Ks instead of reading eight lanes into fabric registers and a mux.
module neural_cache_ram #(parameter integer BITS=26)(
 input wire clk,pixel_clk,write,input wire [8:0] write_address,
 input wire [8*BITS-1:0] write_data,
 input wire read,input wire [11:0] read_address,output wire [BITS-1:0] q
);
 altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
 .ram_block_type("M20K"),.width_a(8*BITS),.widthad_a(9),.numwords_a(512),
 .width_b(BITS),.widthad_b(12),.numwords_b(4096),.width_byteena_a(1),
 .address_reg_b("CLOCK1"),.outdata_reg_b("UNREGISTERED"),
 .read_during_write_mode_mixed_ports("DONT_CARE"),.lpm_type("altsyncram")) ram(
 .clock0(clk),.clock1(pixel_clk),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
 .aclr0(1'b0),.aclr1(1'b0),.address_a(write_address),.address_b(read_address),
 .addressstall_a(1'b0),.addressstall_b(!read),.byteena_a(1'b1),.byteena_b(1'b1),
 .data_a(write_data),.data_b({BITS{1'b0}}),.wren_a(write),.wren_b(1'b0),.rden_a(1'b1),.rden_b(1'b1),
 .q_a(),.q_b(q),.eccstatus());
endmodule
