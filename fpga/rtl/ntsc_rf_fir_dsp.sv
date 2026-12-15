`timescale 1ns/1ps
// Exact symmetric/antisymmetric FIR, two clocks/sample with shared DSP lanes.
// en freezes the complete pipeline, including data, support and provenance.
module ntsc_rf_fir_dsp #(
 parameter integer TAPS=129, WIDTH=24, OUT_WIDTH=24, SHIFT=17,
 // Zero-valued outer taps retain the original support and timestamp footprint.
 parameter integer PADDING=0,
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
 output logic [63:0] out_index,
 output wire drain_idle
);
 localparam integer HALF=TAPS/2, TERMS=HALF+1, LANES=(TERMS+1)/2;
 localparam integer FOOTPRINT=TAPS+2*PADDING, DELAY=FOOTPRINT/2;
 localparam integer LEVELS=$clog2(LANES), SIZE=1<<LEVELS;
 localparam integer PW=WIDTH+19, AW=PW+$clog2(TAPS)+1;
 logic signed [17:0] coefficients[0:TAPS-1];
 initial $readmemb(COEFFICIENT_FILE,coefficients);
 logic signed [WIDTH-1:0] history[0:FOOTPRINT-2];
 logic [FOOTPRINT-2:0] good_history;
 logic signed [WIDTH-1:0] window_data[0:TAPS-1];
 
 logic busy,done,pending_good,pending_present;
 logic [$clog2(FOOTPRINT):0] count;
 logic [63:0] pending_index;
 logic signed [WIDTH-1:0] pending_center;
 wire signed [63:0] accumulated[0:8];
 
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
  for(int k=0;k<TAPS;k++) begin
   if(k+PADDING==0) window_data[k]=in_good?in_sample:'0;
   else window_data[k]=history[k+PADDING-1];
  end

 end
 always_ff @(posedge clk) begin
  if(reset) begin
   busy<=0;done<=0;count<=0;good_history<='0;valid_pipe<='0;good_pipe<='0;
   for(int k=0;k<FOOTPRINT-1;k++) history[k]<='0;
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
    history[0]<=in_good?in_sample:'0;
    for(int k=1;k<FOOTPRINT-1;k++) history[k]<=history[k-1];
    good_history<={good_history[FOOTPRINT-3:0],in_good};
    if(count<FOOTPRINT) count<=count+1'b1;
    pending_present<=count>=DELAY && in_index>=DELAY;
    pending_good<=in_good && (&good_history);
    pending_index<=in_index-64'(DELAY);pending_center<=window_data[HALF];
   end
  end
 end
 // Each DSP combines two original lanes and accumulates both phases.
 // Padding stays in the history/support path: 97 inputs and 48-sample tag delay.
 // After capture, history[t+16] equals the old window_data[t].
 // Adjacent taps use the same right-hand history register on both clocks.
 if(1)begin: lane_0
  wire signed[10:0] a0=busy?history[17]:window_data[0];
  wire signed[10:0] b0=history[79];
  wire signed[17:0] c0=busy?coefficients[1]:coefficients[0];
  wire signed[10:0] a1=busy?history[19]:window_data[2];
  wire signed[10:0] b1=history[77];
  wire signed[17:0] c1=busy?coefficients[3]:coefficients[2];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[0]));
 end
 if(1)begin: lane_1
  wire signed[10:0] a0=busy?history[21]:window_data[4];
  wire signed[10:0] b0=history[75];
  wire signed[17:0] c0=busy?coefficients[5]:coefficients[4];
  wire signed[10:0] a1=busy?history[23]:window_data[6];
  wire signed[10:0] b1=history[73];
  wire signed[17:0] c1=busy?coefficients[7]:coefficients[6];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[1]));
 end
 if(1)begin: lane_2
  wire signed[10:0] a0=busy?history[25]:window_data[8];
  wire signed[10:0] b0=history[71];
  wire signed[17:0] c0=busy?coefficients[9]:coefficients[8];
  wire signed[10:0] a1=busy?history[27]:window_data[10];
  wire signed[10:0] b1=history[69];
  wire signed[17:0] c1=busy?coefficients[11]:coefficients[10];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[2]));
 end
 if(1)begin: lane_3
  wire signed[10:0] a0=busy?history[29]:window_data[12];
  wire signed[10:0] b0=history[67];
  wire signed[17:0] c0=busy?coefficients[13]:coefficients[12];
  wire signed[10:0] a1=busy?history[31]:window_data[14];
  wire signed[10:0] b1=history[65];
  wire signed[17:0] c1=busy?coefficients[15]:coefficients[14];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[3]));
 end
 if(1)begin: lane_4
  wire signed[10:0] a0=busy?history[33]:window_data[16];
  wire signed[10:0] b0=history[63];
  wire signed[17:0] c0=busy?coefficients[17]:coefficients[16];
  wire signed[10:0] a1=busy?history[35]:window_data[18];
  wire signed[10:0] b1=history[61];
  wire signed[17:0] c1=busy?coefficients[19]:coefficients[18];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[4]));
 end
 if(1)begin: lane_5
  wire signed[10:0] a0=busy?history[37]:window_data[20];
  wire signed[10:0] b0=history[59];
  wire signed[17:0] c0=busy?coefficients[21]:coefficients[20];
  wire signed[10:0] a1=busy?history[39]:window_data[22];
  wire signed[10:0] b1=history[57];
  wire signed[17:0] c1=busy?coefficients[23]:coefficients[22];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[5]));
 end
 if(1)begin: lane_6
  wire signed[10:0] a0=busy?history[41]:window_data[24];
  wire signed[10:0] b0=history[55];
  wire signed[17:0] c0=busy?coefficients[25]:coefficients[24];
  wire signed[10:0] a1=busy?history[43]:window_data[26];
  wire signed[10:0] b1=history[53];
  wire signed[17:0] c1=busy?coefficients[27]:coefficients[26];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[6]));
 end
 if(1)begin: lane_7
  wire signed[10:0] a0=busy?history[45]:window_data[28];
  wire signed[10:0] b0=history[51];
  wire signed[17:0] c0=busy?coefficients[29]:coefficients[28];
  wire signed[10:0] a1=busy?history[47]:window_data[30];
  wire signed[10:0] b1=history[49];
  wire signed[17:0] c1=busy?coefficients[31]:coefficients[30];
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[7]));
 end
 if(1)begin: lane_8
  wire signed[10:0] a0=busy?11'sd0:window_data[32];
  wire signed[10:0] b0=11'sd0;
  wire signed[17:0] c0=busy?coefficients[33]:coefficients[32];
  wire signed[10:0] a1=busy?11'sd0:11'sd0;
  wire signed[10:0] b1=11'sd0;
  wire signed[17:0] c1=busy?18'sd0:18'sd0;
  rf_native_mac mac(.clk(clk),.ena({2'b00,en&&(busy||in_valid)&&!reset}),.accumulate(busy),
   .ax(c0),.ay(18'($signed(a0))),.az(18'($signed(b0))),
   .bx(c1),.by(18'($signed(a1))),.bz(18'($signed(b1))),.resulta(accumulated[8]));
 end
 if(1)begin: sum_0_0
  logic signed[18:0] value;
  always_ff @(posedge clk)if(en)value<=19'($signed(accumulated[0]));
  assign sums[0][0]=AW'($signed(value));
 end
 if(1)begin: sum_0_1
  logic signed[19:0] value;
  always_ff @(posedge clk)if(en)value<=20'($signed(accumulated[1]));
  assign sums[0][1]=AW'($signed(value));
 end
 if(1)begin: sum_0_2
  logic signed[21:0] value;
  always_ff @(posedge clk)if(en)value<=22'($signed(accumulated[2]));
  assign sums[0][2]=AW'($signed(value));
 end
 if(1)begin: sum_0_3
  logic signed[21:0] value;
  always_ff @(posedge clk)if(en)value<=22'($signed(accumulated[3]));
  assign sums[0][3]=AW'($signed(value));
 end
 if(1)begin: sum_0_4
  logic signed[23:0] value;
  always_ff @(posedge clk)if(en)value<=24'($signed(accumulated[4]));
  assign sums[0][4]=AW'($signed(value));
 end
 if(1)begin: sum_0_5
  logic signed[23:0] value;
  always_ff @(posedge clk)if(en)value<=24'($signed(accumulated[5]));
  assign sums[0][5]=AW'($signed(value));
 end
 if(1)begin: sum_0_6
  logic signed[25:0] value;
  always_ff @(posedge clk)if(en)value<=26'($signed(accumulated[6]));
  assign sums[0][6]=AW'($signed(value));
 end
 if(1)begin: sum_0_7
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(accumulated[7]));
  assign sums[0][7]=AW'($signed(value));
 end
 if(1)begin: sum_0_8
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(accumulated[8]));
  assign sums[0][8]=AW'($signed(value));
 end
 if(1)begin: sum_0_9
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][9]=AW'($signed(value));
 end
 if(1)begin: sum_0_10
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][10]=AW'($signed(value));
 end
 if(1)begin: sum_0_11
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][11]=AW'($signed(value));
 end
 if(1)begin: sum_0_12
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][12]=AW'($signed(value));
 end
 if(1)begin: sum_0_13
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][13]=AW'($signed(value));
 end
 if(1)begin: sum_0_14
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][14]=AW'($signed(value));
 end
 if(1)begin: sum_0_15
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][15]=AW'($signed(value));
 end
 if(1)begin: sum_1_0
  logic signed[18:0] value;
  always_ff @(posedge clk)if(en)value<=19'($signed(sums[0][0]));
  assign sums[1][0]=AW'($signed(value));
 end
 if(1)begin: sum_1_1
  logic signed[19:0] value;
  always_ff @(posedge clk)if(en)value<=20'($signed(sums[0][1]));
  assign sums[1][1]=AW'($signed(value));
 end
 if(1)begin: sum_1_2
  logic signed[21:0] value;
  always_ff @(posedge clk)if(en)value<=22'($signed(sums[0][2]));
  assign sums[1][2]=AW'($signed(value));
 end
 if(1)begin: sum_1_3
  logic signed[21:0] value;
  always_ff @(posedge clk)if(en)value<=22'($signed(sums[0][3]));
  assign sums[1][3]=AW'($signed(value));
 end
 if(1)begin: sum_1_4
  logic signed[23:0] value;
  always_ff @(posedge clk)if(en)value<=24'($signed(sums[0][4]));
  assign sums[1][4]=AW'($signed(value));
 end
 if(1)begin: sum_1_5
  logic signed[23:0] value;
  always_ff @(posedge clk)if(en)value<=24'($signed(sums[0][5]));
  assign sums[1][5]=AW'($signed(value));
 end
 if(1)begin: sum_1_6
  logic signed[25:0] value;
  always_ff @(posedge clk)if(en)value<=26'($signed(sums[0][6]));
  assign sums[1][6]=AW'($signed(value));
 end
 if(1)begin: sum_1_7
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(sums[0][7]));
  assign sums[1][7]=AW'($signed(value));
 end
 if(1)begin: sum_1_8
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(sums[0][8]));
  assign sums[1][8]=AW'($signed(value));
 end
 if(1)begin: sum_1_9
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][9]));
  assign sums[1][9]=AW'($signed(value));
 end
 if(1)begin: sum_1_10
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][10]));
  assign sums[1][10]=AW'($signed(value));
 end
 if(1)begin: sum_1_11
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][11]));
  assign sums[1][11]=AW'($signed(value));
 end
 if(1)begin: sum_1_12
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][12]));
  assign sums[1][12]=AW'($signed(value));
 end
 if(1)begin: sum_1_13
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][13]));
  assign sums[1][13]=AW'($signed(value));
 end
 if(1)begin: sum_1_14
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][14]));
  assign sums[1][14]=AW'($signed(value));
 end
 if(1)begin: sum_1_15
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][15]));
  assign sums[1][15]=AW'($signed(value));
 end
 if(1)begin: sum_2_0
  logic signed[20:0] value;
  always_ff @(posedge clk)if(en)value<=21'($signed(sums[1][0]))+21'($signed(sums[1][1]));
  assign sums[2][0]=AW'($signed(value));
 end
 if(1)begin: sum_2_1
  logic signed[22:0] value;
  always_ff @(posedge clk)if(en)value<=23'($signed(sums[1][2]))+23'($signed(sums[1][3]));
  assign sums[2][1]=AW'($signed(value));
 end
 if(1)begin: sum_2_2
  logic signed[24:0] value;
  always_ff @(posedge clk)if(en)value<=25'($signed(sums[1][4]))+25'($signed(sums[1][5]));
  assign sums[2][2]=AW'($signed(value));
 end
 if(1)begin: sum_2_3
  logic signed[28:0] value;
  always_ff @(posedge clk)if(en)value<=29'($signed(sums[1][6]))+29'($signed(sums[1][7]));
  assign sums[2][3]=AW'($signed(value));
 end
 if(1)begin: sum_2_4
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(sums[1][8]))+28'($signed(sums[1][9]));
  assign sums[2][4]=AW'($signed(value));
 end
 if(1)begin: sum_2_5
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][10]))+1'($signed(sums[1][11]));
  assign sums[2][5]=AW'($signed(value));
 end
 if(1)begin: sum_2_6
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][12]))+1'($signed(sums[1][13]));
  assign sums[2][6]=AW'($signed(value));
 end
 if(1)begin: sum_2_7
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][14]))+1'($signed(sums[1][15]));
  assign sums[2][7]=AW'($signed(value));
 end
 if(1)begin: sum_3_0
  logic signed[23:0] value;
  always_ff @(posedge clk)if(en)value<=24'($signed(sums[2][0]))+24'($signed(sums[2][1]));
  assign sums[3][0]=AW'($signed(value));
 end
 if(1)begin: sum_3_1
  logic signed[28:0] value;
  always_ff @(posedge clk)if(en)value<=29'($signed(sums[2][2]))+29'($signed(sums[2][3]));
  assign sums[3][1]=AW'($signed(value));
 end
 if(1)begin: sum_3_2
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(sums[2][4]))+28'($signed(sums[2][5]));
  assign sums[3][2]=AW'($signed(value));
 end
 if(1)begin: sum_3_3
  logic signed[0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[2][6]))+1'($signed(sums[2][7]));
  assign sums[3][3]=AW'($signed(value));
 end
 if(1)begin: sum_4_0
  logic signed[28:0] value;
  always_ff @(posedge clk)if(en)value<=29'($signed(sums[3][0]))+29'($signed(sums[3][1]));
  assign sums[4][0]=AW'($signed(value));
 end
 if(1)begin: sum_4_1
  logic signed[27:0] value;
  always_ff @(posedge clk)if(en)value<=28'($signed(sums[3][2]))+28'($signed(sums[3][3]));
  assign sums[4][1]=AW'($signed(value));
 end
 if(1)begin: sum_5_0
  logic signed[28:0] value;
  always_ff @(posedge clk)if(en)value<=29'($signed(sums[4][0]))+29'($signed(sums[4][1]));
  assign sums[5][0]=AW'($signed(value));
 end
 // synthesis translate_off
 initial begin
  if(TAPS!=65||PADDING!=16||WIDTH!=11||OUT_WIDTH!=16||SHIFT!=13||ANTISYM)$fatal(1,"Unsupported RF DSP contract");
  #1;
  if(coefficients[0]!==18'(-9))$fatal(1,"Coefficient 0");
  if(coefficients[1]!==18'(-24))$fatal(1,"Coefficient 1");
  if(coefficients[2]!==18'(-30))$fatal(1,"Coefficient 2");
  if(coefficients[3]!==18'(-38))$fatal(1,"Coefficient 3");
  if(coefficients[4]!==18'(-50))$fatal(1,"Coefficient 4");
  if(coefficients[5]!==18'(-16))$fatal(1,"Coefficient 5");
  if(coefficients[6]!==18'(43))$fatal(1,"Coefficient 6");
  if(coefficients[7]!==18'(66))$fatal(1,"Coefficient 7");
  if(coefficients[8]!==18'(145))$fatal(1,"Coefficient 8");
  if(coefficients[9]!==18'(272))$fatal(1,"Coefficient 9");
  if(coefficients[10]!==18'(234))$fatal(1,"Coefficient 10");
  if(coefficients[11]!==18'(164))$fatal(1,"Coefficient 11");
  if(coefficients[12]!==18'(242))$fatal(1,"Coefficient 12");
  if(coefficients[13]!==18'(22))$fatal(1,"Coefficient 13");
  if(coefficients[14]!==18'(-398))$fatal(1,"Coefficient 14");
  if(coefficients[15]!==18'(-329))$fatal(1,"Coefficient 15");
  if(coefficients[16]!==18'(-422))$fatal(1,"Coefficient 16");
  if(coefficients[17]!==18'(-1071))$fatal(1,"Coefficient 17");
  if(coefficients[18]!==18'(-715))$fatal(1,"Coefficient 18");
  if(coefficients[19]!==18'(55))$fatal(1,"Coefficient 19");
  if(coefficients[20]!==18'(-532))$fatal(1,"Coefficient 20");
  if(coefficients[21]!==18'(-272))$fatal(1,"Coefficient 21");
  if(coefficients[22]!==18'(1893))$fatal(1,"Coefficient 22");
  if(coefficients[23]!==18'(1350))$fatal(1,"Coefficient 23");
  if(coefficients[24]!==18'(-868))$fatal(1,"Coefficient 24");
  if(coefficients[25]!==18'(2405))$fatal(1,"Coefficient 25");
  if(coefficients[26]!==18'(3032))$fatal(1,"Coefficient 26");
  if(coefficients[27]!==18'(-9684))$fatal(1,"Coefficient 27");
  if(coefficients[28]!==18'(-1952))$fatal(1,"Coefficient 28");
  if(coefficients[29]!==18'(3171))$fatal(1,"Coefficient 29");
  if(coefficients[30]!==18'(-41694))$fatal(1,"Coefficient 30");
  if(coefficients[31]!==18'(4261))$fatal(1,"Coefficient 31");
  if(coefficients[32]!==18'(82875))$fatal(1,"Coefficient 32");
  if(coefficients[33]!==18'(4261))$fatal(1,"Coefficient 33");
  if(coefficients[34]!==18'(-41694))$fatal(1,"Coefficient 34");
  if(coefficients[35]!==18'(3171))$fatal(1,"Coefficient 35");
  if(coefficients[36]!==18'(-1952))$fatal(1,"Coefficient 36");
  if(coefficients[37]!==18'(-9684))$fatal(1,"Coefficient 37");
  if(coefficients[38]!==18'(3032))$fatal(1,"Coefficient 38");
  if(coefficients[39]!==18'(2405))$fatal(1,"Coefficient 39");
  if(coefficients[40]!==18'(-868))$fatal(1,"Coefficient 40");
  if(coefficients[41]!==18'(1350))$fatal(1,"Coefficient 41");
  if(coefficients[42]!==18'(1893))$fatal(1,"Coefficient 42");
  if(coefficients[43]!==18'(-272))$fatal(1,"Coefficient 43");
  if(coefficients[44]!==18'(-532))$fatal(1,"Coefficient 44");
  if(coefficients[45]!==18'(55))$fatal(1,"Coefficient 45");
  if(coefficients[46]!==18'(-715))$fatal(1,"Coefficient 46");
  if(coefficients[47]!==18'(-1071))$fatal(1,"Coefficient 47");
  if(coefficients[48]!==18'(-422))$fatal(1,"Coefficient 48");
  if(coefficients[49]!==18'(-329))$fatal(1,"Coefficient 49");
  if(coefficients[50]!==18'(-398))$fatal(1,"Coefficient 50");
  if(coefficients[51]!==18'(22))$fatal(1,"Coefficient 51");
  if(coefficients[52]!==18'(242))$fatal(1,"Coefficient 52");
  if(coefficients[53]!==18'(164))$fatal(1,"Coefficient 53");
  if(coefficients[54]!==18'(234))$fatal(1,"Coefficient 54");
  if(coefficients[55]!==18'(272))$fatal(1,"Coefficient 55");
  if(coefficients[56]!==18'(145))$fatal(1,"Coefficient 56");
  if(coefficients[57]!==18'(66))$fatal(1,"Coefficient 57");
  if(coefficients[58]!==18'(43))$fatal(1,"Coefficient 58");
  if(coefficients[59]!==18'(-16))$fatal(1,"Coefficient 59");
  if(coefficients[60]!==18'(-50))$fatal(1,"Coefficient 60");
  if(coefficients[61]!==18'(-38))$fatal(1,"Coefficient 61");
  if(coefficients[62]!==18'(-30))$fatal(1,"Coefficient 62");
  if(coefficients[63]!==18'(-24))$fatal(1,"Coefficient 63");
  if(coefficients[64]!==18'(-9))$fatal(1,"Coefficient 64");
 end
 // synthesis translate_on
assign drain_idle=!busy&&!done&&!(|valid_pipe);
endmodule
