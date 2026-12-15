// SPDX-License-Identifier: GPL-3.0-or-later
// Agilex 5 tennm_mac wrapper: signed 27x27 pre-adder MAC (registered output).
`timescale 1 ps / 1 ps
module sync_native_mac (
 input  wire        accumulate,
 input  wire [26:0] ax,
 input  wire [25:0] ay,
 input  wire [25:0] az,
 input  wire        clk,
 input  wire [2:0]  ena,
 output wire [63:0] resulta
);
 tennm_mac #(
  .operation_mode("m27x27"),
  .signed_max("true"),
  .signed_may("true"),
  .ax_width(27),
  .ay_scan_in_width(26),
  .az_width(26),
  .result_a_width(64),
  .operand_source_max("input"),
  .operand_source_may("preadder"),
  .preadder_subtract_a("false"),
  .ax_clken("no_reg"),
  .ay_scan_in_clken("no_reg"),
  .az_clken("no_reg"),
  .accumulate_clken("no_reg"),
  .input_pipeline_clken("no_reg"),
  .second_pipeline_clken("no_reg"),
  .accum_pipeline_clken("no_reg"),
  .accum_2nd_pipeline_clken("no_reg"),
  .output_clken("0"),
  .clear_type("none")
 ) mac_u (
  .accumulate(accumulate),
  .ax(ax),
  .ay(ay),
  .az(az),
  .clr(2'b00),
  .clk(clk),
  .ena(ena),
  .resulta(resulta)
 );
endmodule
