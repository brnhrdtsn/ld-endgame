// SPDX-License-Identifier: GPL-3.0-or-later
// Agilex 5 tennm_mac wrapper: combinational signed 27x27 pre-adder multiply-chainout.
`timescale 1 ps / 1 ps
module comb3d_native_chain #(parameter USE_CHAIN = "true") (
 input  wire [26:0] ax,
 input  wire [25:0] ay,
 input  wire [25:0] az,
 input  wire [63:0] chainin,
 output wire [63:0] chainout,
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
  .use_chainadder(USE_CHAIN),
  .chain_inout_width(64),
  .ax_clken("no_reg"),
  .ay_scan_in_clken("no_reg"),
  .az_clken("no_reg"),
  .accumulate_clken("no_reg"),
  .input_pipeline_clken("no_reg"),
  .second_pipeline_clken("no_reg"),
  .accum_pipeline_clken("no_reg"),
  .accum_2nd_pipeline_clken("no_reg"),
  .output_clken("no_reg"),
  .clear_type("none")
 ) mac_u (
  .ax(ax),
  .ay(ay),
  .az(az),
  .chainin(chainin),
  .chainout(chainout),
  .resulta(resulta)
 );
endmodule
