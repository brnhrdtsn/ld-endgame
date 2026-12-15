`timescale 1ns/1ps
// Exact symmetric/antisymmetric FIR, two clocks/sample with shared DSP lanes.
// en freezes the complete pipeline, including data, support and provenance.
module ntsc_hilbert_dsp #(
 parameter integer TAPS=129, WIDTH=24, OUT_WIDTH=24, SHIFT=17,
 parameter bit ANTISYM=0, NATIVE_WIDE_DSP=0,
 parameter COEFFICIENT_FILE="fm_lowpass.bin"
)(
 input logic clk,reset,en,in_valid,in_good,
 output logic in_ready,
 input logic signed [WIDTH-1:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid,out_good,
 output logic signed [OUT_WIDTH-1:0] out_sample,
 output logic signed [WIDTH-1:0] out_center,
 output logic [63:0] out_index
, output wire drain_idle
);

 localparam integer HALF=TAPS/2, TERMS=HALF+1, LANES=(TERMS+1)/2;
 localparam integer LEVELS=$clog2(LANES), SIZE=1<<LEVELS;
 localparam integer PW=WIDTH+19, AW=PW+$clog2(TAPS)+1;
 logic signed [17:0] coefficients[0:TAPS-1];
 initial $readmemb(COEFFICIENT_FILE,coefficients);
 logic signed [WIDTH-1:0] history[0:TAPS-2];
 logic [TAPS-2:0] good_history;
 logic signed [WIDTH-1:0] window_data[0:TAPS-1];
 
 logic busy,done,pending_good,pending_present;
 logic [$clog2(TAPS):0] count;
 logic [63:0] pending_index;
 logic signed [WIDTH-1:0] pending_center;
 wire signed [63:0] accumulated[0:3];
 
 wire signed [AW-1:0] sums[0:LEVELS][0:SIZE-1];
 logic [LEVELS:0] valid_pipe,good_pipe;
 logic [63:0] indices[0:LEVELS];
 logic signed [WIDTH-1:0] centers[0:LEVELS];
 wire signed [AW-1:0] rounded=(sums[LEVELS][0]+(AW'(1)<<(SHIFT-1)))>>>SHIFT;
 wire clipped=rounded > ((AW'(1)<<(OUT_WIDTH-1))-1) || rounded < -(AW'(1)<<(OUT_WIDTH-1));
 assign in_ready=en && !busy && !reset;
 assign out_valid=valid_pipe[LEVELS] && !reset;
 assign out_good=good_pipe[LEVELS] && !clipped;
 assign out_sample=clipped ? (rounded[AW-1] ? {1'b1,{(OUT_WIDTH-1){1'b0}}} : {1'b0,{(OUT_WIDTH-1){1'b1}}}) : OUT_WIDTH'(rounded);
 assign out_index=indices[LEVELS];
 assign out_center=centers[LEVELS];
 always_comb begin
  window_data[0]=in_good?in_sample:'0;
  for(int k=1;k<TAPS;k++) window_data[k]=history[k-1];

 end
 always_ff @(posedge clk) begin
  if(reset) begin
   busy<=0;done<=0;count<=0;good_history<='0;valid_pipe<='0;good_pipe<='0;
   for(int k=0;k<TAPS-1;k++) history[k]<='0;
  end else if(en) begin
   done<=busy;
   valid_pipe[0]<=done && pending_present;good_pipe[0]<=pending_good;
   if(done) begin indices[0]<=pending_index;centers[0]<=pending_center;end
   for(int k=1;k<=LEVELS;k++) begin
    valid_pipe[k]<=valid_pipe[k-1];good_pipe[k]<=good_pipe[k-1];
    indices[k]<=indices[k-1];centers[k]<=centers[k-1];
   end
   if(busy) begin
    busy<=0;
   end else if(in_valid) begin
    busy<=1;
    history[0]<=window_data[0];
    for(int k=1;k<TAPS-1;k++) history[k]<=history[k-1];
    good_history<={good_history[TAPS-3:0],in_good};
    if(count<TAPS) count<=count+1'b1;
    pending_present<=count>=HALF && in_index>=HALF;
    pending_good<=in_good && (&good_history);
    pending_index<=in_index-64'(HALF);pending_center<=window_data[HALF];
   end
  end
 end
 // Odd coefficients are exactly zero; support and center delay still use all 63 inputs.
 // Each native block combines two nonzero lanes over the original two phases.
 // Full signed differences use native pre-subtractors; no low bits are discarded.
 if(1)begin: lane_0
  wire signed[16:0] a0=busy?history[16]:window_data[0];
  wire signed[16:0] b0=busy?history[46]:window_data[62];
  wire signed[17:0] c0=busy?coefficients[16]:coefficients[0];
  wire signed[16:0] a1=busy?history[18]:window_data[2];
  wire signed[16:0] b1=busy?history[44]:window_data[60];
  wire signed[17:0] c1=busy?coefficients[18]:coefficients[2];
  hilbert_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[0]));
 end
 if(1)begin: lane_1
  wire signed[16:0] a0=busy?history[20]:window_data[4];
  wire signed[16:0] b0=busy?history[42]:window_data[58];
  wire signed[17:0] c0=busy?coefficients[20]:coefficients[4];
  wire signed[16:0] a1=busy?history[22]:window_data[6];
  wire signed[16:0] b1=busy?history[40]:window_data[56];
  wire signed[17:0] c1=busy?coefficients[22]:coefficients[6];
  hilbert_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[1]));
 end
 if(1)begin: lane_2
  wire signed[16:0] a0=busy?history[24]:window_data[8];
  wire signed[16:0] b0=busy?history[38]:window_data[54];
  wire signed[17:0] c0=busy?coefficients[24]:coefficients[8];
  wire signed[16:0] a1=busy?history[26]:window_data[10];
  wire signed[16:0] b1=busy?history[36]:window_data[52];
  wire signed[17:0] c1=busy?coefficients[26]:coefficients[10];
  hilbert_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[2]));
 end
 if(1)begin: lane_3
  wire signed[16:0] a0=busy?history[28]:window_data[12];
  wire signed[16:0] b0=busy?history[34]:window_data[50];
  wire signed[17:0] c0=busy?coefficients[28]:coefficients[12];
  wire signed[16:0] a1=busy?history[30]:window_data[14];
  wire signed[16:0] b1=busy?history[32]:window_data[48];
  wire signed[17:0] c1=busy?coefficients[30]:coefficients[14];
  hilbert_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[3]));
 end
 if(1)begin: sum_0_0
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(accumulated[0]));
  assign sums[0][0]=AW'($signed(value));
 end
 if(1)begin: sum_0_1
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(accumulated[1]));
  assign sums[0][1]=AW'($signed(value));
 end
 if(1)begin: sum_0_2
  logic signed[32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(accumulated[2]));
  assign sums[0][2]=AW'($signed(value));
 end
 if(1)begin: sum_0_3
  logic signed[34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(accumulated[3]));
  assign sums[0][3]=AW'($signed(value));
 end
 if(1)begin: sum_1_0
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(sums[0][0]));
  assign sums[1][0]=AW'($signed(value));
 end
 if(1)begin: sum_1_1
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(sums[0][1]));
  assign sums[1][1]=AW'($signed(value));
 end
 if(1)begin: sum_1_2
  logic signed[32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(sums[0][2]));
  assign sums[1][2]=AW'($signed(value));
 end
 if(1)begin: sum_1_3
  logic signed[34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[0][3]));
  assign sums[1][3]=AW'($signed(value));
 end
 if(1)begin: sum_2_0
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(sums[1][0]));
  assign sums[2][0]=AW'($signed(value));
 end
 if(1)begin: sum_2_1
  logic signed[31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(sums[1][1]));
  assign sums[2][1]=AW'($signed(value));
 end
 if(1)begin: sum_2_2
  logic signed[32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(sums[1][2]));
  assign sums[2][2]=AW'($signed(value));
 end
 if(1)begin: sum_2_3
  logic signed[34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[1][3]));
  assign sums[2][3]=AW'($signed(value));
 end
 if(1)begin: sum_3_0
  logic signed[32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(sums[2][0]))+33'($signed(sums[2][1]));
  assign sums[3][0]=AW'($signed(value));
 end
 if(1)begin: sum_3_1
  logic signed[35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(sums[2][2]))+36'($signed(sums[2][3]));
  assign sums[3][1]=AW'($signed(value));
 end
 if(1)begin: sum_4_0
  logic signed[35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(sums[3][0]))+36'($signed(sums[3][1]));
  assign sums[4][0]=AW'($signed(value));
 end
 // synthesis translate_off
 initial begin
  if(TAPS!=63||WIDTH!=17||OUT_WIDTH!=18||SHIFT!=17||!ANTISYM)$fatal(1,"Unsupported Hilbert DSP contract");
  #1;
  if(coefficients[0]!==18'(-292))$fatal(1,"Coefficient 0");
  if(coefficients[1]!==18'(0))$fatal(1,"Coefficient 1");
  if(coefficients[2]!==18'(-332))$fatal(1,"Coefficient 2");
  if(coefficients[3]!==18'(0))$fatal(1,"Coefficient 3");
  if(coefficients[4]!==18'(-514))$fatal(1,"Coefficient 4");
  if(coefficients[5]!==18'(0))$fatal(1,"Coefficient 5");
  if(coefficients[6]!==18'(-755))$fatal(1,"Coefficient 6");
  if(coefficients[7]!==18'(0))$fatal(1,"Coefficient 7");
  if(coefficients[8]!==18'(-1068))$fatal(1,"Coefficient 8");
  if(coefficients[9]!==18'(0))$fatal(1,"Coefficient 9");
  if(coefficients[10]!==18'(-1468))$fatal(1,"Coefficient 10");
  if(coefficients[11]!==18'(0))$fatal(1,"Coefficient 11");
  if(coefficients[12]!==18'(-1975))$fatal(1,"Coefficient 12");
  if(coefficients[13]!==18'(0))$fatal(1,"Coefficient 13");
  if(coefficients[14]!==18'(-2617))$fatal(1,"Coefficient 14");
  if(coefficients[15]!==18'(0))$fatal(1,"Coefficient 15");
  if(coefficients[16]!==18'(-3433))$fatal(1,"Coefficient 16");
  if(coefficients[17]!==18'(0))$fatal(1,"Coefficient 17");
  if(coefficients[18]!==18'(-4486))$fatal(1,"Coefficient 18");
  if(coefficients[19]!==18'(0))$fatal(1,"Coefficient 19");
  if(coefficients[20]!==18'(-5885))$fatal(1,"Coefficient 20");
  if(coefficients[21]!==18'(0))$fatal(1,"Coefficient 21");
  if(coefficients[22]!==18'(-7833))$fatal(1,"Coefficient 22");
  if(coefficients[23]!==18'(0))$fatal(1,"Coefficient 23");
  if(coefficients[24]!==18'(-10771))$fatal(1,"Coefficient 24");
  if(coefficients[25]!==18'(0))$fatal(1,"Coefficient 25");
  if(coefficients[26]!==18'(-15851))$fatal(1,"Coefficient 26");
  if(coefficients[27]!==18'(0))$fatal(1,"Coefficient 27");
  if(coefficients[28]!==18'(-27305))$fatal(1,"Coefficient 28");
  if(coefficients[29]!==18'(0))$fatal(1,"Coefficient 29");
  if(coefficients[30]!==18'(-83272))$fatal(1,"Coefficient 30");
  if(coefficients[31]!==18'(0))$fatal(1,"Coefficient 31");
  if(coefficients[32]!==18'(83272))$fatal(1,"Coefficient 32");
  if(coefficients[33]!==18'(0))$fatal(1,"Coefficient 33");
  if(coefficients[34]!==18'(27305))$fatal(1,"Coefficient 34");
  if(coefficients[35]!==18'(0))$fatal(1,"Coefficient 35");
  if(coefficients[36]!==18'(15851))$fatal(1,"Coefficient 36");
  if(coefficients[37]!==18'(0))$fatal(1,"Coefficient 37");
  if(coefficients[38]!==18'(10771))$fatal(1,"Coefficient 38");
  if(coefficients[39]!==18'(0))$fatal(1,"Coefficient 39");
  if(coefficients[40]!==18'(7833))$fatal(1,"Coefficient 40");
  if(coefficients[41]!==18'(0))$fatal(1,"Coefficient 41");
  if(coefficients[42]!==18'(5885))$fatal(1,"Coefficient 42");
  if(coefficients[43]!==18'(0))$fatal(1,"Coefficient 43");
  if(coefficients[44]!==18'(4486))$fatal(1,"Coefficient 44");
  if(coefficients[45]!==18'(0))$fatal(1,"Coefficient 45");
  if(coefficients[46]!==18'(3433))$fatal(1,"Coefficient 46");
  if(coefficients[47]!==18'(0))$fatal(1,"Coefficient 47");
  if(coefficients[48]!==18'(2617))$fatal(1,"Coefficient 48");
  if(coefficients[49]!==18'(0))$fatal(1,"Coefficient 49");
  if(coefficients[50]!==18'(1975))$fatal(1,"Coefficient 50");
  if(coefficients[51]!==18'(0))$fatal(1,"Coefficient 51");
  if(coefficients[52]!==18'(1468))$fatal(1,"Coefficient 52");
  if(coefficients[53]!==18'(0))$fatal(1,"Coefficient 53");
  if(coefficients[54]!==18'(1068))$fatal(1,"Coefficient 54");
  if(coefficients[55]!==18'(0))$fatal(1,"Coefficient 55");
  if(coefficients[56]!==18'(755))$fatal(1,"Coefficient 56");
  if(coefficients[57]!==18'(0))$fatal(1,"Coefficient 57");
  if(coefficients[58]!==18'(514))$fatal(1,"Coefficient 58");
  if(coefficients[59]!==18'(0))$fatal(1,"Coefficient 59");
  if(coefficients[60]!==18'(332))$fatal(1,"Coefficient 60");
  if(coefficients[61]!==18'(0))$fatal(1,"Coefficient 61");
  if(coefficients[62]!==18'(292))$fatal(1,"Coefficient 62");
 end
 // synthesis translate_on
assign drain_idle=!busy&&!done&&!(|valid_pipe);
endmodule
