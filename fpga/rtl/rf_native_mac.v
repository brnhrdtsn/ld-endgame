// SPDX-License-Identifier: GPL-3.0-or-later
// Agilex 5 tennm_mac wrapper: dual signed 18x18 pre-adder sum-of-2 MAC (registered output).
`timescale 1 ps / 1 ps
module rf_native_mac #(
 parameter SUB_B = "false"
) (
 input  wire        accumulate,
 input  wire [17:0] ax,
 input  wire [17:0] ay,
 input  wire [17:0] az,
 input  wire [17:0] bx,
 input  wire [17:0] by,
 input  wire [17:0] bz,
 input  wire        clk,
 input  wire [2:0]  ena,
 output wire [63:0] resulta
);
 tennm_mac #(
  .operation_mode("m18x18_sumof2"),
  .signed_max("true"),
  .signed_may("true"),
  .signed_mbx("true"),
  .signed_mby("true"),
  .ax_width(18),
  .bx_width(18),
  .ay_scan_in_width(18),
  .by_width(18),
  .az_width(18),
  .bz_width(18),
  .result_a_width(64),
  .operand_source_max("input"),
  .operand_source_mbx("input"),
  .operand_source_may("preadder"),
  .operand_source_mby("preadder"),
  .preadder_subtract_a(SUB_B),
  .preadder_subtract_b(SUB_B),
  .ax_clken("no_reg"),
  .bx_clken("no_reg"),
  .ay_scan_in_clken("no_reg"),
  .by_clken("no_reg"),
  .az_clken("no_reg"),
  .bz_clken("no_reg"),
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
  .bx(bx),
  .by(by),
  .bz(bz),
  .clr(2'b00),
  .clk(clk),
  .ena(ena),
  .resulta(resulta)
 );
endmodule
