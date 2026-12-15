`timescale 1ns/1ps
module fm_repair_mac(input wire clk,reset,clear,enable,
 input wire signed[26:0] a,b,output wire signed[63:0] q);
`ifdef VERILATOR
 // Cycle-exact portable model; checked against the vendor primitive separately.
 logic signed[63:0] accumulator;
 always_ff @(posedge clk)begin
  if(reset||clear)accumulator<=0;
  else if(enable)accumulator<=accumulator+64'($signed(a)*$signed(b));
 end
 assign q=accumulator;
`else
 tennm_mac #(.operation_mode("m27x27"),.ax_width(27),.ay_scan_in_width(27),.result_a_width(64),
 .signed_max("true"),.signed_may("true"),.output_clken("0")) native_mac(
 .clk(clk),.ax((reset||clear)?27'sd0:a),.ay(b),
 .ena({2'b00,reset||clear||enable}),.accumulate(!(reset||clear)),.resulta(q),
 .clr(2'b00),.loadconst(),.negate(),.sub(),.dfxlfsrena(),.dfxmisrena(),
 .disable_chainout(),.disable_scanin(),.chainin(),.scanin(),
 .az(),.bx(),.by(),.bz(),.cx(),.cy(),.dx(),.dy(),.ex(),.ey(),.fx(),.fy(),
 .coefsela(),.coefselb(),.chainout(),.resultb(),.scanout());
`endif
endmodule
