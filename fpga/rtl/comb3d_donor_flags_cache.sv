// 1-M20K donor-field dropout flag cache for all 8 rolling temporal slots (slots 4..11).
// Stores 2 bits/pixel ({shallow, repaired}) written at 2 pixels/clk on port A (4096 x 4b)
// and read at 1 pixel/clk on port B (8192 x 2b) across the 4 micro-cycles of comb3d_board_line.
// write_slot[2:0] maps slots 4..11 bijectively to banks 4,5,6,7,0,1,2,3 with zero subtractor.
module comb3d_donor_flags_cache(
 input wire clk, write, input wire [2:0] write_slot, input wire [8:0] write_address,
 input wire [3:0] write_data, input wire read, input wire [2:0] read_slot,
 input wire [9:0] read_address, output wire [1:0] q
);
 altsyncram #(.operation_mode("DUAL_PORT"), .intended_device_family("Agilex 5"),
  .ram_block_type("M20K"), .width_a(4), .widthad_a(12), .numwords_a(4096),
  .width_b(2), .widthad_b(13), .numwords_b(8192), .width_byteena_a(1),
  .address_reg_b("CLOCK0"), .outdata_reg_b("UNREGISTERED"),
  .read_during_write_mode_mixed_ports("DONT_CARE"), .lpm_type("altsyncram")) ram(
  .clock0(clk), .clock1(), .clocken0(1'b1), .clocken1(1'b1), .clocken2(1'b1), .clocken3(1'b1),
  .aclr0(1'b0), .aclr1(1'b0), .address_a({write_slot, write_address}), .address_b({read_slot, read_address}),
  .addressstall_a(1'b0), .addressstall_b(!read), .byteena_a(1'b1), .byteena_b(1'b1),
  .data_a(write_data), .data_b(2'd0), .wren_a(write), .wren_b(1'b0), .rden_a(1'b1), .rden_b(1'b1),
  .q_a(), .q_b(q), .eccstatus());
endmodule
