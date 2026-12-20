// One bounded pass. Memory and block ownership are external.
// Every output is PROVISIONAL until completion has been accepted with good=1.
// Invalid samples become zero; any invalid input, tag/last error or saturation
// invalidates the ENTIRE block. No claim of finite-support IIR validity.
module ntsc_fm_iir_block_pass #(
 parameter bit REVERSE=0
)(
 input wire clk,reset,
 input wire start_valid,
 output wire start_ready,
 input wire [12:0] start_count,
 input wire [31:0] start_tag,
 input wire start_good,
 input wire start_wideband=1'b0,
 input wire in_valid,
 output wire in_ready,
 input wire signed [27:0] in_sample,
 input wire in_good,in_last,
 input wire [31:0] in_tag,
 output wire out_valid,
 input wire out_ready,
 output wire signed [27:0] out_sample,
 output wire [12:0] out_offset,
 output wire [31:0] out_tag,
 output logic done_valid,
 input wire done_ready,
 output wire done_good,
 output wire [31:0] done_tag,
 output logic fault
);
 logic active,bad,wb_r;
 logic [12:0] count,received,sent;
 logic [31:0] tag;
 wire start_fire=start_valid&&start_ready;
 wire clear=reset||start_fire;
 wire [2:0] valid_pipe,bad_pipe;
 wire signed [27:0] samples[0:2];
 wire advance=!valid_pipe[2]||out_ready;
 assign start_ready=!reset&&!active&&!done_valid&&!fault;
 assign in_ready=!reset&&active&&!done_valid&&received<count&&advance;
 wire take=in_ready&&in_valid;
 wire sample_bad=!in_good||in_tag!=tag||in_last!=(received==count-1'b1);
 // The forward pass accepts only sign-extended signed24 input.
 wire range_bad=!REVERSE&&(in_sample>28'sd8388607||in_sample< -28'sd8388608);
 ntsc_fm_iir_section #(
  .B0(19'sd26495),.A1(19'sd37127),.A2(-19'sd62218),.MIDDLE_RESIDUAL(1),
  .B0_WB(19'sd12871),.A1_WB(-19'sd100524),.A2_WB(19'sd20936),.MIDDLE_RESIDUAL_WB(0)
 ) s0(.clk,.reset(clear),.en(advance),.in_valid(take),.in_bad(sample_bad||range_bad),
      .wideband(wb_r),.in_sample(in_good?in_sample:28'sd0),
      .out_valid(valid_pipe[0]),.out_bad(bad_pipe[0]),.out_sample(samples[0]));
 ntsc_fm_iir_section #(
  .B0(19'sd12828),.A1(-19'sd158242),.A2(19'sd78483),.MIDDLE_RESIDUAL(1),
  .B0_WB(19'sd14503),.A1_WB(-19'sd113276),.A2_WB(19'sd40217),.MIDDLE_RESIDUAL_WB(1)
 ) s1(.clk,.reset(clear),.en(advance),.in_valid(valid_pipe[0]),.in_bad(bad_pipe[0]),
      .wideband(wb_r),.in_sample(samples[0]),
      .out_valid(valid_pipe[1]),.out_bad(bad_pipe[1]),.out_sample(samples[1]));
 ntsc_fm_iir_section #(
  .B0(19'sd64276),.A1(19'sd71047),.A2(19'sd54985),.MIDDLE_RESIDUAL(0),
  .B0_WB(19'sd18588),.A1_WB(-19'sd145174),.A2_WB(19'sd88454),.MIDDLE_RESIDUAL_WB(0)
 ) s2(.clk,.reset(clear),.en(advance),.in_valid(valid_pipe[1]),.in_bad(bad_pipe[1]),
      .wideband(wb_r),.in_sample(samples[1]),
      .out_valid(valid_pipe[2]),.out_bad(bad_pipe[2]),.out_sample(samples[2]));
 assign out_valid=!reset&&active&&valid_pipe[2];
 assign out_sample=samples[2];
 assign out_offset=REVERSE?count-1'b1-sent:sent;
 assign out_tag=tag;
 assign done_tag=tag;
 assign done_good=!bad;
 always_ff @(posedge clk) begin
  if(reset) begin active<=0;bad<=0;wb_r<=0;count<=0;received<=0;sent<=0;tag<=0;done_valid<=0;fault<=0;end
  else begin
   if(start_fire) begin
    if(start_count==0||start_count>13'd4352) fault<=1;
    else begin active<=1;bad<=!start_good;wb_r<=start_wideband;count<=start_count;tag<=start_tag;received<=0;sent<=0;end
   end
   if(take) begin received<=received+1'b1;if(sample_bad||range_bad)bad<=1;end
   if(out_valid&&out_ready) begin
    sent<=sent+1'b1;
    if(bad_pipe[2])bad<=1;
    if(sent==count-1'b1)done_valid<=1;
   end
   if(done_valid&&done_ready)begin done_valid<=0;active<=0;end
  end
 end
endmodule
