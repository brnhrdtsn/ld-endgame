// One-entry elastic AXI W-channel register. AW/B remain independent.
// Reset must be the controller's coordinated cold reset, never a stream epoch
// reset: an accepted write beat cannot be withdrawn while AXI is live.
module axi_write_register(
 input wire clk,reset,
 input wire [255:0] in_data,input wire [31:0] in_strb,input wire in_last,in_valid,
 output wire in_ready,
 output logic [255:0] out_data,output logic [31:0] out_strb,
 output logic out_last,out_valid,input wire out_ready
);
 assign in_ready=!reset&&(!out_valid||out_ready);
 always_ff @(posedge clk)begin
  if(reset)out_valid<=0;
  else if(in_ready)begin
   out_valid<=in_valid;
   if(in_valid)begin out_data<=in_data;out_strb<=in_strb;out_last<=in_last;end
  end
 end
endmodule
