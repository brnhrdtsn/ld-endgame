`timescale 1ns/1ps
// Exact symmetric/antisymmetric FIR, two clocks/sample with shared DSP lanes.
// en freezes the complete pipeline, including data, support and provenance.
module ntsc_fm_lowpass_exact #(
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
 logic signed [WIDTH:0] pairs[0:2*LANES-1],second[0:LANES-1];
 logic busy,done,pending_good,pending_present;
 logic [$clog2(TAPS):0] count;
 logic [63:0] pending_index;
 logic signed [WIDTH-1:0] pending_center;
 wire signed [PW-1:0] products[0:LANES-1];
 wire signed [PW-1:0] first_products[0:LANES-1];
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
  for(int k=0;k<2*LANES;k++) begin
   pairs[k]='0;
   if(k<HALF) begin
    if(ANTISYM) pairs[k]=(WIDTH+1)'($signed(window_data[k]))-(WIDTH+1)'($signed(window_data[TAPS-1-k]));
    else pairs[k]=(WIDTH+1)'($signed(window_data[k]))+(WIDTH+1)'($signed(window_data[TAPS-1-k]));
   end else if(k==HALF && !ANTISYM) pairs[k]=(WIDTH+1)'($signed(window_data[HALF]));
  end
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
    for(int k=0;k<LANES;k++) second[k]<=pairs[k+LANES];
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
 // Exact fixed-coefficient specialization; full signed 24-bit sample contract.
 if(1)begin: lane_0
  wire signed [24:0] operand=busy?second[0]:pairs[0];
  wire signed [17:0] coefficient=busy?coefficients[33]:coefficients[0];
  (* multstyle="dsp" *) logic signed [27:0] product;
  logic signed [27:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[0]=PW'($signed(product));assign first_products[0]=PW'($signed(first));
 end
 if(1)begin: lane_1
  wire signed [24:0] operand=busy?second[1]:pairs[1];
  wire signed [17:0] coefficient=busy?coefficients[34]:coefficients[1];
  (* multstyle="dsp" *) logic signed [29:0] product;
  logic signed [29:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[1]=PW'($signed(product));assign first_products[1]=PW'($signed(first));
 end
 if(1)begin: lane_2
  wire signed [24:0] operand=busy?second[2]:pairs[2];
  wire signed [17:0] coefficient=busy?coefficients[35]:coefficients[2];
  (* multstyle="dsp" *) logic signed [30:0] product;
  logic signed [30:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[2]=PW'($signed(product));assign first_products[2]=PW'($signed(first));
 end
 if(1)begin: lane_3
  wire signed [24:0] operand=busy?second[3]:pairs[3];
  wire signed [17:0] coefficient=busy?coefficients[36]:coefficients[3];
  (* multstyle="dsp" *) logic signed [30:0] product;
  logic signed [30:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[3]=PW'($signed(product));assign first_products[3]=PW'($signed(first));
 end
 if(1)begin: lane_4
  wire signed [24:0] operand=busy?second[4]:pairs[4];
  wire signed [17:0] coefficient=busy?coefficients[37]:coefficients[4];
  (* multstyle="dsp" *) logic signed [30:0] product;
  logic signed [30:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[4]=PW'($signed(product));assign first_products[4]=PW'($signed(first));
 end
 if(1)begin: lane_5
  wire signed [24:0] operand=busy?second[5]:pairs[5];
  wire signed [17:0] coefficient=busy?coefficients[38]:coefficients[5];
  (* multstyle="dsp" *) logic signed [28:0] product;
  logic signed [28:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[5]=PW'($signed(product));assign first_products[5]=PW'($signed(first));
 end
 if(1)begin: lane_6
  wire signed [24:0] operand=busy?second[6]:pairs[6];
  wire signed [17:0] coefficient=busy?coefficients[39]:coefficients[6];
  (* multstyle="dsp" *) logic signed [31:0] product;
  logic signed [31:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[6]=PW'($signed(product));assign first_products[6]=PW'($signed(first));
 end
 if(1)begin: lane_7
  wire signed [24:0] operand=busy?second[7]:pairs[7];
  wire signed [17:0] coefficient=busy?coefficients[40]:coefficients[7];
  (* multstyle="dsp" *) logic signed [31:0] product;
  logic signed [31:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[7]=PW'($signed(product));assign first_products[7]=PW'($signed(first));
 end
 if(1)begin: lane_8
  wire signed [24:0] operand=busy?second[8]:pairs[8];
  wire signed [17:0] coefficient=busy?coefficients[41]:coefficients[8];
  (* multstyle="dsp" *) logic signed [31:0] product;
  logic signed [31:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[8]=PW'($signed(product));assign first_products[8]=PW'($signed(first));
 end
 if(1)begin: lane_9
  wire signed [24:0] operand=busy?second[9]:pairs[9];
  wire signed [17:0] coefficient=busy?coefficients[42]:coefficients[9];
  (* multstyle="dsp" *) logic signed [30:0] product;
  logic signed [30:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[9]=PW'($signed(product));assign first_products[9]=PW'($signed(first));
 end
 if(1)begin: lane_10
  wire signed [24:0] operand=busy?second[10]:pairs[10];
  wire signed [17:0] coefficient=busy?coefficients[43]:coefficients[10];
  (* multstyle="dsp" *) logic signed [31:0] product;
  logic signed [31:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[10]=PW'($signed(product));assign first_products[10]=PW'($signed(first));
 end
 if(1)begin: lane_11
  wire signed [24:0] operand=busy?second[11]:pairs[11];
  wire signed [17:0] coefficient=busy?coefficients[44]:coefficients[11];
  (* multstyle="dsp" *) logic signed [32:0] product;
  logic signed [32:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[11]=PW'($signed(product));assign first_products[11]=PW'($signed(first));
 end
 if(1)begin: lane_12
  wire signed [24:0] operand=busy?second[12]:pairs[12];
  wire signed [17:0] coefficient=busy?coefficients[45]:coefficients[12];
  (* multstyle="dsp" *) logic signed [33:0] product;
  logic signed [33:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[12]=PW'($signed(product));assign first_products[12]=PW'($signed(first));
 end
 if(1)begin: lane_13
  wire signed [24:0] operand=busy?second[13]:pairs[13];
  wire signed [17:0] coefficient=busy?coefficients[46]:coefficients[13];
  (* multstyle="dsp" *) logic signed [32:0] product;
  logic signed [32:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[13]=PW'($signed(product));assign first_products[13]=PW'($signed(first));
 end
 if(1)begin: lane_14
  wire signed [24:0] operand=busy?second[14]:pairs[14];
  wire signed [17:0] coefficient=busy?coefficients[47]:coefficients[14];
  (* multstyle="dsp" *) logic signed [30:0] product;
  logic signed [30:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[14]=PW'($signed(product));assign first_products[14]=PW'($signed(first));
 end
 if(1)begin: lane_15
  wire signed [24:0] operand=busy?second[15]:pairs[15];
  wire signed [17:0] coefficient=busy?coefficients[48]:coefficients[15];
  (* multstyle="dsp" *) logic signed [33:0] product;
  logic signed [33:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[15]=PW'($signed(product));assign first_products[15]=PW'($signed(first));
 end
 if(1)begin: lane_16
  wire signed [24:0] operand=busy?second[16]:pairs[16];
  wire signed [17:0] coefficient=busy?coefficients[49]:coefficients[16];
  (* multstyle="dsp" *) logic signed [34:0] product;
  logic signed [34:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[16]=PW'($signed(product));assign first_products[16]=PW'($signed(first));
 end
 if(1)begin: lane_17
  wire signed [24:0] operand=busy?second[17]:pairs[17];
  wire signed [17:0] coefficient=busy?coefficients[50]:coefficients[17];
  (* multstyle="dsp" *) logic signed [34:0] product;
  logic signed [34:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[17]=PW'($signed(product));assign first_products[17]=PW'($signed(first));
 end
 if(1)begin: lane_18
  wire signed [24:0] operand=busy?second[18]:pairs[18];
  wire signed [17:0] coefficient=busy?coefficients[51]:coefficients[18];
  (* multstyle="dsp" *) logic signed [32:0] product;
  logic signed [32:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[18]=PW'($signed(product));assign first_products[18]=PW'($signed(first));
 end
 if(1)begin: lane_19
  wire signed [24:0] operand=busy?second[19]:pairs[19];
  wire signed [17:0] coefficient=busy?coefficients[52]:coefficients[19];
  (* multstyle="dsp" *) logic signed [34:0] product;
  logic signed [34:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[19]=PW'($signed(product));assign first_products[19]=PW'($signed(first));
 end
 if(1)begin: lane_20
  wire signed [24:0] operand=busy?second[20]:pairs[20];
  wire signed [17:0] coefficient=busy?coefficients[53]:coefficients[20];
  (* multstyle="dsp" *) logic signed [35:0] product;
  logic signed [35:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[20]=PW'($signed(product));assign first_products[20]=PW'($signed(first));
 end
 if(1)begin: lane_21
  wire signed [24:0] operand=busy?second[21]:pairs[21];
  wire signed [17:0] coefficient=busy?coefficients[54]:coefficients[21];
  (* multstyle="dsp" *) logic signed [35:0] product;
  logic signed [35:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[21]=PW'($signed(product));assign first_products[21]=PW'($signed(first));
 end
 if(1)begin: lane_22
  wire signed [24:0] operand=busy?second[22]:pairs[22];
  wire signed [17:0] coefficient=busy?coefficients[55]:coefficients[22];
  (* multstyle="dsp" *) logic signed [35:0] product;
  logic signed [35:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[22]=PW'($signed(product));assign first_products[22]=PW'($signed(first));
 end
 if(1)begin: lane_23
  wire signed [24:0] operand=busy?second[23]:pairs[23];
  wire signed [17:0] coefficient=busy?coefficients[56]:coefficients[23];
  (* multstyle="dsp" *) logic signed [34:0] product;
  logic signed [34:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[23]=PW'($signed(product));assign first_products[23]=PW'($signed(first));
 end
 if(1)begin: lane_24
  wire signed [24:0] operand=busy?second[24]:pairs[24];
  wire signed [17:0] coefficient=busy?coefficients[57]:coefficients[24];
  (* multstyle="dsp" *) logic signed [36:0] product;
  logic signed [36:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[24]=PW'($signed(product));assign first_products[24]=PW'($signed(first));
 end
 if(1)begin: lane_25
  wire signed [24:0] operand=busy?second[25]:pairs[25];
  wire signed [17:0] coefficient=busy?coefficients[58]:coefficients[25];
  (* multstyle="dsp" *) logic signed [37:0] product;
  logic signed [37:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[25]=PW'($signed(product));assign first_products[25]=PW'($signed(first));
 end
 if(1)begin: lane_26
  wire signed [24:0] operand=busy?second[26]:pairs[26];
  wire signed [17:0] coefficient=busy?coefficients[59]:coefficients[26];
  (* multstyle="dsp" *) logic signed [37:0] product;
  logic signed [37:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[26]=PW'($signed(product));assign first_products[26]=PW'($signed(first));
 end
 if(1)begin: lane_27
  wire signed [24:0] operand=busy?second[27]:pairs[27];
  wire signed [17:0] coefficient=busy?coefficients[60]:coefficients[27];
  (* multstyle="dsp" *) logic signed [31:0] product;
  logic signed [31:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[27]=PW'($signed(product));assign first_products[27]=PW'($signed(first));
 end
 if(1)begin: lane_28
  wire signed [24:0] operand=busy?second[28]:pairs[28];
  wire signed [17:0] coefficient=busy?coefficients[61]:coefficients[28];
  (* multstyle="dsp" *) logic signed [38:0] product;
  logic signed [38:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[28]=PW'($signed(product));assign first_products[28]=PW'($signed(first));
 end
 if(1)begin: lane_29
  wire signed [24:0] operand=busy?second[29]:pairs[29];
  wire signed [17:0] coefficient=busy?coefficients[62]:coefficients[29];
  (* multstyle="dsp" *) logic signed [39:0] product;
  logic signed [39:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[29]=PW'($signed(product));assign first_products[29]=PW'($signed(first));
 end
 if(1)begin: lane_30
  wire signed [24:0] operand=busy?second[30]:pairs[30];
  wire signed [17:0] coefficient=busy?coefficients[63]:coefficients[30];
  (* multstyle="dsp" *) logic signed [39:0] product;
  logic signed [39:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[30]=PW'($signed(product));assign first_products[30]=PW'($signed(first));
 end
 if(1)begin: lane_31
  wire signed [24:0] operand=busy?second[31]:pairs[31];
  wire signed [17:0] coefficient=busy?coefficients[64]:coefficients[31];
  (* multstyle="dsp" *) logic signed [39:0] product;
  logic signed [39:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[31]=PW'($signed(product));assign first_products[31]=PW'($signed(first));
 end
 if(1)begin: lane_32
  wire signed [24:0] operand=busy?second[32]:pairs[32];
  wire signed [17:0] coefficient=busy?coefficients[65]:coefficients[32];
  (* multstyle="dsp" *) logic signed [29:0] product;
  logic signed [29:0] first;
  always_ff @(posedge clk)if(en&&(busy||in_valid))product<=operand*coefficient;
  always_ff @(posedge clk)if(!reset&&en&&busy)first<=product;
  assign products[32]=PW'($signed(product));assign first_products[32]=PW'($signed(first));
 end
 if(1)begin: sum_0_0
  logic signed [28:0] value;
  always_ff @(posedge clk)if(en)value<=29'($signed(first_products[0]))+29'($signed(products[0]));
  assign sums[0][0]=AW'($signed(value));
 end
 if(1)begin: sum_0_1
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(first_products[1]))+31'($signed(products[1]));
  assign sums[0][1]=AW'($signed(value));
 end
 if(1)begin: sum_0_2
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(first_products[2]))+32'($signed(products[2]));
  assign sums[0][2]=AW'($signed(value));
 end
 if(1)begin: sum_0_3
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(first_products[3]))+32'($signed(products[3]));
  assign sums[0][3]=AW'($signed(value));
 end
 if(1)begin: sum_0_4
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(first_products[4]))+32'($signed(products[4]));
  assign sums[0][4]=AW'($signed(value));
 end
 if(1)begin: sum_0_5
  logic signed [29:0] value;
  always_ff @(posedge clk)if(en)value<=30'($signed(first_products[5]))+30'($signed(products[5]));
  assign sums[0][5]=AW'($signed(value));
 end
 if(1)begin: sum_0_6
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(first_products[6]))+33'($signed(products[6]));
  assign sums[0][6]=AW'($signed(value));
 end
 if(1)begin: sum_0_7
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(first_products[7]))+33'($signed(products[7]));
  assign sums[0][7]=AW'($signed(value));
 end
 if(1)begin: sum_0_8
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(first_products[8]))+33'($signed(products[8]));
  assign sums[0][8]=AW'($signed(value));
 end
 if(1)begin: sum_0_9
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(first_products[9]))+32'($signed(products[9]));
  assign sums[0][9]=AW'($signed(value));
 end
 if(1)begin: sum_0_10
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(first_products[10]))+33'($signed(products[10]));
  assign sums[0][10]=AW'($signed(value));
 end
 if(1)begin: sum_0_11
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(first_products[11]))+34'($signed(products[11]));
  assign sums[0][11]=AW'($signed(value));
 end
 if(1)begin: sum_0_12
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(first_products[12]))+35'($signed(products[12]));
  assign sums[0][12]=AW'($signed(value));
 end
 if(1)begin: sum_0_13
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(first_products[13]))+34'($signed(products[13]));
  assign sums[0][13]=AW'($signed(value));
 end
 if(1)begin: sum_0_14
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(first_products[14]))+32'($signed(products[14]));
  assign sums[0][14]=AW'($signed(value));
 end
 if(1)begin: sum_0_15
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(first_products[15]))+35'($signed(products[15]));
  assign sums[0][15]=AW'($signed(value));
 end
 if(1)begin: sum_0_16
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(first_products[16]))+36'($signed(products[16]));
  assign sums[0][16]=AW'($signed(value));
 end
 if(1)begin: sum_0_17
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(first_products[17]))+36'($signed(products[17]));
  assign sums[0][17]=AW'($signed(value));
 end
 if(1)begin: sum_0_18
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(first_products[18]))+34'($signed(products[18]));
  assign sums[0][18]=AW'($signed(value));
 end
 if(1)begin: sum_0_19
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(first_products[19]))+36'($signed(products[19]));
  assign sums[0][19]=AW'($signed(value));
 end
 if(1)begin: sum_0_20
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(first_products[20]))+37'($signed(products[20]));
  assign sums[0][20]=AW'($signed(value));
 end
 if(1)begin: sum_0_21
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(first_products[21]))+37'($signed(products[21]));
  assign sums[0][21]=AW'($signed(value));
 end
 if(1)begin: sum_0_22
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(first_products[22]))+37'($signed(products[22]));
  assign sums[0][22]=AW'($signed(value));
 end
 if(1)begin: sum_0_23
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(first_products[23]))+36'($signed(products[23]));
  assign sums[0][23]=AW'($signed(value));
 end
 if(1)begin: sum_0_24
  logic signed [37:0] value;
  always_ff @(posedge clk)if(en)value<=38'($signed(first_products[24]))+38'($signed(products[24]));
  assign sums[0][24]=AW'($signed(value));
 end
 if(1)begin: sum_0_25
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(first_products[25]))+39'($signed(products[25]));
  assign sums[0][25]=AW'($signed(value));
 end
 if(1)begin: sum_0_26
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(first_products[26]))+39'($signed(products[26]));
  assign sums[0][26]=AW'($signed(value));
 end
 if(1)begin: sum_0_27
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(first_products[27]))+33'($signed(products[27]));
  assign sums[0][27]=AW'($signed(value));
 end
 if(1)begin: sum_0_28
  logic signed [39:0] value;
  always_ff @(posedge clk)if(en)value<=40'($signed(first_products[28]))+40'($signed(products[28]));
  assign sums[0][28]=AW'($signed(value));
 end
 if(1)begin: sum_0_29
  logic signed [40:0] value;
  always_ff @(posedge clk)if(en)value<=41'($signed(first_products[29]))+41'($signed(products[29]));
  assign sums[0][29]=AW'($signed(value));
 end
 if(1)begin: sum_0_30
  logic signed [40:0] value;
  always_ff @(posedge clk)if(en)value<=41'($signed(first_products[30]))+41'($signed(products[30]));
  assign sums[0][30]=AW'($signed(value));
 end
 if(1)begin: sum_0_31
  logic signed [40:0] value;
  always_ff @(posedge clk)if(en)value<=41'($signed(first_products[31]))+41'($signed(products[31]));
  assign sums[0][31]=AW'($signed(value));
 end
 if(1)begin: sum_0_32
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(first_products[32]))+31'($signed(products[32]));
  assign sums[0][32]=AW'($signed(value));
 end
 if(1)begin: sum_0_33
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][33]=AW'($signed(value));
 end
 if(1)begin: sum_0_34
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][34]=AW'($signed(value));
 end
 if(1)begin: sum_0_35
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][35]=AW'($signed(value));
 end
 if(1)begin: sum_0_36
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][36]=AW'($signed(value));
 end
 if(1)begin: sum_0_37
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][37]=AW'($signed(value));
 end
 if(1)begin: sum_0_38
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][38]=AW'($signed(value));
 end
 if(1)begin: sum_0_39
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][39]=AW'($signed(value));
 end
 if(1)begin: sum_0_40
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][40]=AW'($signed(value));
 end
 if(1)begin: sum_0_41
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][41]=AW'($signed(value));
 end
 if(1)begin: sum_0_42
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][42]=AW'($signed(value));
 end
 if(1)begin: sum_0_43
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][43]=AW'($signed(value));
 end
 if(1)begin: sum_0_44
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][44]=AW'($signed(value));
 end
 if(1)begin: sum_0_45
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][45]=AW'($signed(value));
 end
 if(1)begin: sum_0_46
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][46]=AW'($signed(value));
 end
 if(1)begin: sum_0_47
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][47]=AW'($signed(value));
 end
 if(1)begin: sum_0_48
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][48]=AW'($signed(value));
 end
 if(1)begin: sum_0_49
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][49]=AW'($signed(value));
 end
 if(1)begin: sum_0_50
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][50]=AW'($signed(value));
 end
 if(1)begin: sum_0_51
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][51]=AW'($signed(value));
 end
 if(1)begin: sum_0_52
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][52]=AW'($signed(value));
 end
 if(1)begin: sum_0_53
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][53]=AW'($signed(value));
 end
 if(1)begin: sum_0_54
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][54]=AW'($signed(value));
 end
 if(1)begin: sum_0_55
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][55]=AW'($signed(value));
 end
 if(1)begin: sum_0_56
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][56]=AW'($signed(value));
 end
 if(1)begin: sum_0_57
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][57]=AW'($signed(value));
 end
 if(1)begin: sum_0_58
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][58]=AW'($signed(value));
 end
 if(1)begin: sum_0_59
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][59]=AW'($signed(value));
 end
 if(1)begin: sum_0_60
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][60]=AW'($signed(value));
 end
 if(1)begin: sum_0_61
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][61]=AW'($signed(value));
 end
 if(1)begin: sum_0_62
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][62]=AW'($signed(value));
 end
 if(1)begin: sum_0_63
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'sd0;
  assign sums[0][63]=AW'($signed(value));
 end
 if(1)begin: sum_1_0
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[0][0]))+31'($signed(sums[0][1]));
  assign sums[1][0]=AW'($signed(value));
 end
 if(1)begin: sum_1_1
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(sums[0][2]))+33'($signed(sums[0][3]));
  assign sums[1][1]=AW'($signed(value));
 end
 if(1)begin: sum_1_2
  logic signed [31:0] value;
  always_ff @(posedge clk)if(en)value<=32'($signed(sums[0][4]))+32'($signed(sums[0][5]));
  assign sums[1][2]=AW'($signed(value));
 end
 if(1)begin: sum_1_3
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(sums[0][6]))+34'($signed(sums[0][7]));
  assign sums[1][3]=AW'($signed(value));
 end
 if(1)begin: sum_1_4
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(sums[0][8]))+34'($signed(sums[0][9]));
  assign sums[1][4]=AW'($signed(value));
 end
 if(1)begin: sum_1_5
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[0][10]))+35'($signed(sums[0][11]));
  assign sums[1][5]=AW'($signed(value));
 end
 if(1)begin: sum_1_6
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(sums[0][12]))+36'($signed(sums[0][13]));
  assign sums[1][6]=AW'($signed(value));
 end
 if(1)begin: sum_1_7
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[0][14]))+35'($signed(sums[0][15]));
  assign sums[1][7]=AW'($signed(value));
 end
 if(1)begin: sum_1_8
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(sums[0][16]))+37'($signed(sums[0][17]));
  assign sums[1][8]=AW'($signed(value));
 end
 if(1)begin: sum_1_9
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(sums[0][18]))+36'($signed(sums[0][19]));
  assign sums[1][9]=AW'($signed(value));
 end
 if(1)begin: sum_1_10
  logic signed [37:0] value;
  always_ff @(posedge clk)if(en)value<=38'($signed(sums[0][20]))+38'($signed(sums[0][21]));
  assign sums[1][10]=AW'($signed(value));
 end
 if(1)begin: sum_1_11
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(sums[0][22]))+37'($signed(sums[0][23]));
  assign sums[1][11]=AW'($signed(value));
 end
 if(1)begin: sum_1_12
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(sums[0][24]))+39'($signed(sums[0][25]));
  assign sums[1][12]=AW'($signed(value));
 end
 if(1)begin: sum_1_13
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(sums[0][26]))+39'($signed(sums[0][27]));
  assign sums[1][13]=AW'($signed(value));
 end
 if(1)begin: sum_1_14
  logic signed [40:0] value;
  always_ff @(posedge clk)if(en)value<=41'($signed(sums[0][28]))+41'($signed(sums[0][29]));
  assign sums[1][14]=AW'($signed(value));
 end
 if(1)begin: sum_1_15
  logic signed [41:0] value;
  always_ff @(posedge clk)if(en)value<=42'($signed(sums[0][30]))+42'($signed(sums[0][31]));
  assign sums[1][15]=AW'($signed(value));
 end
 if(1)begin: sum_1_16
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[0][32]))+31'($signed(sums[0][33]));
  assign sums[1][16]=AW'($signed(value));
 end
 if(1)begin: sum_1_17
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][34]))+1'($signed(sums[0][35]));
  assign sums[1][17]=AW'($signed(value));
 end
 if(1)begin: sum_1_18
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][36]))+1'($signed(sums[0][37]));
  assign sums[1][18]=AW'($signed(value));
 end
 if(1)begin: sum_1_19
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][38]))+1'($signed(sums[0][39]));
  assign sums[1][19]=AW'($signed(value));
 end
 if(1)begin: sum_1_20
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][40]))+1'($signed(sums[0][41]));
  assign sums[1][20]=AW'($signed(value));
 end
 if(1)begin: sum_1_21
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][42]))+1'($signed(sums[0][43]));
  assign sums[1][21]=AW'($signed(value));
 end
 if(1)begin: sum_1_22
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][44]))+1'($signed(sums[0][45]));
  assign sums[1][22]=AW'($signed(value));
 end
 if(1)begin: sum_1_23
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][46]))+1'($signed(sums[0][47]));
  assign sums[1][23]=AW'($signed(value));
 end
 if(1)begin: sum_1_24
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][48]))+1'($signed(sums[0][49]));
  assign sums[1][24]=AW'($signed(value));
 end
 if(1)begin: sum_1_25
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][50]))+1'($signed(sums[0][51]));
  assign sums[1][25]=AW'($signed(value));
 end
 if(1)begin: sum_1_26
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][52]))+1'($signed(sums[0][53]));
  assign sums[1][26]=AW'($signed(value));
 end
 if(1)begin: sum_1_27
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][54]))+1'($signed(sums[0][55]));
  assign sums[1][27]=AW'($signed(value));
 end
 if(1)begin: sum_1_28
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][56]))+1'($signed(sums[0][57]));
  assign sums[1][28]=AW'($signed(value));
 end
 if(1)begin: sum_1_29
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][58]))+1'($signed(sums[0][59]));
  assign sums[1][29]=AW'($signed(value));
 end
 if(1)begin: sum_1_30
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][60]))+1'($signed(sums[0][61]));
  assign sums[1][30]=AW'($signed(value));
 end
 if(1)begin: sum_1_31
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[0][62]))+1'($signed(sums[0][63]));
  assign sums[1][31]=AW'($signed(value));
 end
 if(1)begin: sum_2_0
  logic signed [32:0] value;
  always_ff @(posedge clk)if(en)value<=33'($signed(sums[1][0]))+33'($signed(sums[1][1]));
  assign sums[2][0]=AW'($signed(value));
 end
 if(1)begin: sum_2_1
  logic signed [33:0] value;
  always_ff @(posedge clk)if(en)value<=34'($signed(sums[1][2]))+34'($signed(sums[1][3]));
  assign sums[2][1]=AW'($signed(value));
 end
 if(1)begin: sum_2_2
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[1][4]))+35'($signed(sums[1][5]));
  assign sums[2][2]=AW'($signed(value));
 end
 if(1)begin: sum_2_3
  logic signed [35:0] value;
  always_ff @(posedge clk)if(en)value<=36'($signed(sums[1][6]))+36'($signed(sums[1][7]));
  assign sums[2][3]=AW'($signed(value));
 end
 if(1)begin: sum_2_4
  logic signed [37:0] value;
  always_ff @(posedge clk)if(en)value<=38'($signed(sums[1][8]))+38'($signed(sums[1][9]));
  assign sums[2][4]=AW'($signed(value));
 end
 if(1)begin: sum_2_5
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(sums[1][10]))+39'($signed(sums[1][11]));
  assign sums[2][5]=AW'($signed(value));
 end
 if(1)begin: sum_2_6
  logic signed [39:0] value;
  always_ff @(posedge clk)if(en)value<=40'($signed(sums[1][12]))+40'($signed(sums[1][13]));
  assign sums[2][6]=AW'($signed(value));
 end
 if(1)begin: sum_2_7
  logic signed [42:0] value;
  always_ff @(posedge clk)if(en)value<=43'($signed(sums[1][14]))+43'($signed(sums[1][15]));
  assign sums[2][7]=AW'($signed(value));
 end
 if(1)begin: sum_2_8
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[1][16]))+31'($signed(sums[1][17]));
  assign sums[2][8]=AW'($signed(value));
 end
 if(1)begin: sum_2_9
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][18]))+1'($signed(sums[1][19]));
  assign sums[2][9]=AW'($signed(value));
 end
 if(1)begin: sum_2_10
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][20]))+1'($signed(sums[1][21]));
  assign sums[2][10]=AW'($signed(value));
 end
 if(1)begin: sum_2_11
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][22]))+1'($signed(sums[1][23]));
  assign sums[2][11]=AW'($signed(value));
 end
 if(1)begin: sum_2_12
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][24]))+1'($signed(sums[1][25]));
  assign sums[2][12]=AW'($signed(value));
 end
 if(1)begin: sum_2_13
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][26]))+1'($signed(sums[1][27]));
  assign sums[2][13]=AW'($signed(value));
 end
 if(1)begin: sum_2_14
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][28]))+1'($signed(sums[1][29]));
  assign sums[2][14]=AW'($signed(value));
 end
 if(1)begin: sum_2_15
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[1][30]))+1'($signed(sums[1][31]));
  assign sums[2][15]=AW'($signed(value));
 end
 if(1)begin: sum_3_0
  logic signed [34:0] value;
  always_ff @(posedge clk)if(en)value<=35'($signed(sums[2][0]))+35'($signed(sums[2][1]));
  assign sums[3][0]=AW'($signed(value));
 end
 if(1)begin: sum_3_1
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(sums[2][2]))+37'($signed(sums[2][3]));
  assign sums[3][1]=AW'($signed(value));
 end
 if(1)begin: sum_3_2
  logic signed [38:0] value;
  always_ff @(posedge clk)if(en)value<=39'($signed(sums[2][4]))+39'($signed(sums[2][5]));
  assign sums[3][2]=AW'($signed(value));
 end
 if(1)begin: sum_3_3
  logic signed [42:0] value;
  always_ff @(posedge clk)if(en)value<=43'($signed(sums[2][6]))+43'($signed(sums[2][7]));
  assign sums[3][3]=AW'($signed(value));
 end
 if(1)begin: sum_3_4
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[2][8]))+31'($signed(sums[2][9]));
  assign sums[3][4]=AW'($signed(value));
 end
 if(1)begin: sum_3_5
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[2][10]))+1'($signed(sums[2][11]));
  assign sums[3][5]=AW'($signed(value));
 end
 if(1)begin: sum_3_6
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[2][12]))+1'($signed(sums[2][13]));
  assign sums[3][6]=AW'($signed(value));
 end
 if(1)begin: sum_3_7
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[2][14]))+1'($signed(sums[2][15]));
  assign sums[3][7]=AW'($signed(value));
 end
 if(1)begin: sum_4_0
  logic signed [36:0] value;
  always_ff @(posedge clk)if(en)value<=37'($signed(sums[3][0]))+37'($signed(sums[3][1]));
  assign sums[4][0]=AW'($signed(value));
 end
 if(1)begin: sum_4_1
  logic signed [42:0] value;
  always_ff @(posedge clk)if(en)value<=43'($signed(sums[3][2]))+43'($signed(sums[3][3]));
  assign sums[4][1]=AW'($signed(value));
 end
 if(1)begin: sum_4_2
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[3][4]))+31'($signed(sums[3][5]));
  assign sums[4][2]=AW'($signed(value));
 end
 if(1)begin: sum_4_3
  logic signed [0:0] value;
  always_ff @(posedge clk)if(en)value<=1'($signed(sums[3][6]))+1'($signed(sums[3][7]));
  assign sums[4][3]=AW'($signed(value));
 end
 if(1)begin: sum_5_0
  logic signed [42:0] value;
  always_ff @(posedge clk)if(en)value<=43'($signed(sums[4][0]))+43'($signed(sums[4][1]));
  assign sums[5][0]=AW'($signed(value));
 end
 if(1)begin: sum_5_1
  logic signed [30:0] value;
  always_ff @(posedge clk)if(en)value<=31'($signed(sums[4][2]))+31'($signed(sums[4][3]));
  assign sums[5][1]=AW'($signed(value));
 end
 if(1)begin: sum_6_0
  logic signed [42:0] value;
  always_ff @(posedge clk)if(en)value<=43'($signed(sums[5][0]))+43'($signed(sums[5][1]));
  assign sums[6][0]=AW'($signed(value));
 end
 // synthesis translate_off
 initial begin
  if(TAPS!=129||WIDTH!=24||OUT_WIDTH!=24||SHIFT!=17||ANTISYM||!NATIVE_WIDE_DSP)$fatal(1,"Unsupported exact lowpass contract");
  #1;
  if(coefficients[0]!==18'(0))$fatal(1,"Coefficient contract 0");
  if(coefficients[1]!==18'(0))$fatal(1,"Coefficient contract 1");
  if(coefficients[2]!==18'(0))$fatal(1,"Coefficient contract 2");
  if(coefficients[3]!==18'(0))$fatal(1,"Coefficient contract 3");
  if(coefficients[4]!==18'(0))$fatal(1,"Coefficient contract 4");
  if(coefficients[5]!==18'(0))$fatal(1,"Coefficient contract 5");
  if(coefficients[6]!==18'(0))$fatal(1,"Coefficient contract 6");
  if(coefficients[7]!==18'(0))$fatal(1,"Coefficient contract 7");
  if(coefficients[8]!==18'(0))$fatal(1,"Coefficient contract 8");
  if(coefficients[9]!==18'(0))$fatal(1,"Coefficient contract 9");
  if(coefficients[10]!==18'(0))$fatal(1,"Coefficient contract 10");
  if(coefficients[11]!==18'(0))$fatal(1,"Coefficient contract 11");
  if(coefficients[12]!==18'(-1))$fatal(1,"Coefficient contract 12");
  if(coefficients[13]!==18'(-1))$fatal(1,"Coefficient contract 13");
  if(coefficients[14]!==18'(-1))$fatal(1,"Coefficient contract 14");
  if(coefficients[15]!==18'(0))$fatal(1,"Coefficient contract 15");
  if(coefficients[16]!==18'(1))$fatal(1,"Coefficient contract 16");
  if(coefficients[17]!==18'(2))$fatal(1,"Coefficient contract 17");
  if(coefficients[18]!==18'(2))$fatal(1,"Coefficient contract 18");
  if(coefficients[19]!==18'(1))$fatal(1,"Coefficient contract 19");
  if(coefficients[20]!==18'(-1))$fatal(1,"Coefficient contract 20");
  if(coefficients[21]!==18'(-3))$fatal(1,"Coefficient contract 21");
  if(coefficients[22]!==18'(-4))$fatal(1,"Coefficient contract 22");
  if(coefficients[23]!==18'(-4))$fatal(1,"Coefficient contract 23");
  if(coefficients[24]!==18'(-1))$fatal(1,"Coefficient contract 24");
  if(coefficients[25]!==18'(4))$fatal(1,"Coefficient contract 25");
  if(coefficients[26]!==18'(8))$fatal(1,"Coefficient contract 26");
  if(coefficients[27]!==18'(10))$fatal(1,"Coefficient contract 27");
  if(coefficients[28]!==18'(6))$fatal(1,"Coefficient contract 28");
  if(coefficients[29]!==18'(-2))$fatal(1,"Coefficient contract 29");
  if(coefficients[30]!==18'(-14))$fatal(1,"Coefficient contract 30");
  if(coefficients[31]!==18'(-22))$fatal(1,"Coefficient contract 31");
  if(coefficients[32]!==18'(-21))$fatal(1,"Coefficient contract 32");
  if(coefficients[33]!==18'(-7))$fatal(1,"Coefficient contract 33");
  if(coefficients[34]!==18'(18))$fatal(1,"Coefficient contract 34");
  if(coefficients[35]!==18'(43))$fatal(1,"Coefficient contract 35");
  if(coefficients[36]!==18'(53))$fatal(1,"Coefficient contract 36");
  if(coefficients[37]!==18'(37))$fatal(1,"Coefficient contract 37");
  if(coefficients[38]!==18'(-9))$fatal(1,"Coefficient contract 38");
  if(coefficients[39]!==18'(-70))$fatal(1,"Coefficient contract 39");
  if(coefficients[40]!==18'(-118))$fatal(1,"Coefficient contract 40");
  if(coefficients[41]!==18'(-116))$fatal(1,"Coefficient contract 41");
  if(coefficients[42]!==18'(-44))$fatal(1,"Coefficient contract 42");
  if(coefficients[43]!==18'(88))$fatal(1,"Coefficient contract 43");
  if(coefficients[44]!==18'(229))$fatal(1,"Coefficient contract 44");
  if(coefficients[45]!==18'(297))$fatal(1,"Coefficient contract 45");
  if(coefficients[46]!==18'(216))$fatal(1,"Coefficient contract 46");
  if(coefficients[47]!==18'(-36))$fatal(1,"Coefficient contract 47");
  if(coefficients[48]!==18'(-388))$fatal(1,"Coefficient contract 48");
  if(coefficients[49]!==18'(-671))$fatal(1,"Coefficient contract 49");
  if(coefficients[50]!==18'(-675))$fatal(1,"Coefficient contract 50");
  if(coefficients[51]!==18'(-254))$fatal(1,"Coefficient contract 51");
  if(coefficients[52]!==18'(542))$fatal(1,"Coefficient contract 52");
  if(coefficients[53]!==18'(1405))$fatal(1,"Coefficient contract 53");
  if(coefficients[54]!==18'(1808))$fatal(1,"Coefficient contract 54");
  if(coefficients[55]!==18'(1227))$fatal(1,"Coefficient contract 55");
  if(coefficients[56]!==18'(-530))$fatal(1,"Coefficient contract 56");
  if(coefficients[57]!==18'(-2983))$fatal(1,"Coefficient contract 57");
  if(coefficients[58]!==18'(-4860))$fatal(1,"Coefficient contract 58");
  if(coefficients[59]!==18'(-4362))$fatal(1,"Coefficient contract 59");
  if(coefficients[60]!==18'(86))$fatal(1,"Coefficient contract 60");
  if(coefficients[61]!==18'(8778))$fatal(1,"Coefficient contract 61");
  if(coefficients[62]!==18'(19855))$fatal(1,"Coefficient contract 62");
  if(coefficients[63]!==18'(29409))$fatal(1,"Coefficient contract 63");
  if(coefficients[64]!==18'(33218))$fatal(1,"Coefficient contract 64");
  if(coefficients[65]!==18'(29409))$fatal(1,"Coefficient contract 65");
  if(coefficients[66]!==18'(19855))$fatal(1,"Coefficient contract 66");
  if(coefficients[67]!==18'(8778))$fatal(1,"Coefficient contract 67");
  if(coefficients[68]!==18'(86))$fatal(1,"Coefficient contract 68");
  if(coefficients[69]!==18'(-4362))$fatal(1,"Coefficient contract 69");
  if(coefficients[70]!==18'(-4860))$fatal(1,"Coefficient contract 70");
  if(coefficients[71]!==18'(-2983))$fatal(1,"Coefficient contract 71");
  if(coefficients[72]!==18'(-530))$fatal(1,"Coefficient contract 72");
  if(coefficients[73]!==18'(1227))$fatal(1,"Coefficient contract 73");
  if(coefficients[74]!==18'(1808))$fatal(1,"Coefficient contract 74");
  if(coefficients[75]!==18'(1405))$fatal(1,"Coefficient contract 75");
  if(coefficients[76]!==18'(542))$fatal(1,"Coefficient contract 76");
  if(coefficients[77]!==18'(-254))$fatal(1,"Coefficient contract 77");
  if(coefficients[78]!==18'(-675))$fatal(1,"Coefficient contract 78");
  if(coefficients[79]!==18'(-671))$fatal(1,"Coefficient contract 79");
  if(coefficients[80]!==18'(-388))$fatal(1,"Coefficient contract 80");
  if(coefficients[81]!==18'(-36))$fatal(1,"Coefficient contract 81");
  if(coefficients[82]!==18'(216))$fatal(1,"Coefficient contract 82");
  if(coefficients[83]!==18'(297))$fatal(1,"Coefficient contract 83");
  if(coefficients[84]!==18'(229))$fatal(1,"Coefficient contract 84");
  if(coefficients[85]!==18'(88))$fatal(1,"Coefficient contract 85");
  if(coefficients[86]!==18'(-44))$fatal(1,"Coefficient contract 86");
  if(coefficients[87]!==18'(-116))$fatal(1,"Coefficient contract 87");
  if(coefficients[88]!==18'(-118))$fatal(1,"Coefficient contract 88");
  if(coefficients[89]!==18'(-70))$fatal(1,"Coefficient contract 89");
  if(coefficients[90]!==18'(-9))$fatal(1,"Coefficient contract 90");
  if(coefficients[91]!==18'(37))$fatal(1,"Coefficient contract 91");
  if(coefficients[92]!==18'(53))$fatal(1,"Coefficient contract 92");
  if(coefficients[93]!==18'(43))$fatal(1,"Coefficient contract 93");
  if(coefficients[94]!==18'(18))$fatal(1,"Coefficient contract 94");
  if(coefficients[95]!==18'(-7))$fatal(1,"Coefficient contract 95");
  if(coefficients[96]!==18'(-21))$fatal(1,"Coefficient contract 96");
  if(coefficients[97]!==18'(-22))$fatal(1,"Coefficient contract 97");
  if(coefficients[98]!==18'(-14))$fatal(1,"Coefficient contract 98");
  if(coefficients[99]!==18'(-2))$fatal(1,"Coefficient contract 99");
  if(coefficients[100]!==18'(6))$fatal(1,"Coefficient contract 100");
  if(coefficients[101]!==18'(10))$fatal(1,"Coefficient contract 101");
  if(coefficients[102]!==18'(8))$fatal(1,"Coefficient contract 102");
  if(coefficients[103]!==18'(4))$fatal(1,"Coefficient contract 103");
  if(coefficients[104]!==18'(-1))$fatal(1,"Coefficient contract 104");
  if(coefficients[105]!==18'(-4))$fatal(1,"Coefficient contract 105");
  if(coefficients[106]!==18'(-4))$fatal(1,"Coefficient contract 106");
  if(coefficients[107]!==18'(-3))$fatal(1,"Coefficient contract 107");
  if(coefficients[108]!==18'(-1))$fatal(1,"Coefficient contract 108");
  if(coefficients[109]!==18'(1))$fatal(1,"Coefficient contract 109");
  if(coefficients[110]!==18'(2))$fatal(1,"Coefficient contract 110");
  if(coefficients[111]!==18'(2))$fatal(1,"Coefficient contract 111");
  if(coefficients[112]!==18'(1))$fatal(1,"Coefficient contract 112");
  if(coefficients[113]!==18'(0))$fatal(1,"Coefficient contract 113");
  if(coefficients[114]!==18'(-1))$fatal(1,"Coefficient contract 114");
  if(coefficients[115]!==18'(-1))$fatal(1,"Coefficient contract 115");
  if(coefficients[116]!==18'(-1))$fatal(1,"Coefficient contract 116");
  if(coefficients[117]!==18'(0))$fatal(1,"Coefficient contract 117");
  if(coefficients[118]!==18'(0))$fatal(1,"Coefficient contract 118");
  if(coefficients[119]!==18'(0))$fatal(1,"Coefficient contract 119");
  if(coefficients[120]!==18'(0))$fatal(1,"Coefficient contract 120");
  if(coefficients[121]!==18'(0))$fatal(1,"Coefficient contract 121");
  if(coefficients[122]!==18'(0))$fatal(1,"Coefficient contract 122");
  if(coefficients[123]!==18'(0))$fatal(1,"Coefficient contract 123");
  if(coefficients[124]!==18'(0))$fatal(1,"Coefficient contract 124");
  if(coefficients[125]!==18'(0))$fatal(1,"Coefficient contract 125");
  if(coefficients[126]!==18'(0))$fatal(1,"Coefficient contract 126");
  if(coefficients[127]!==18'(0))$fatal(1,"Coefficient contract 127");
  if(coefficients[128]!==18'(0))$fatal(1,"Coefficient contract 128");
 end
 // synthesis translate_on
assign drain_idle=!busy&&!done&&!(|valid_pipe);
endmodule
