// Exact symmetric/antisymmetric FIR, two clocks/sample with shared DSP lanes.
// en freezes the complete pipeline, including data, support and provenance.
module ntsc_fm_fir #(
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
 logic signed [PW-1:0] first_products[0:LANES-1];
 logic signed [AW-1:0] sums[0:LEVELS][0:SIZE-1];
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
    for(int k=0;k<LANES;k++) first_products[k]<=products[k];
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
 // Preserve every bit while keeping the DSP operand in 18x18 mode.
 // x = signed_high * 2^LOW + unsigned_low; the small residual uses ALMs.
 for(genvar k=0;k<LANES;k++) begin: multiplier_lanes
  wire signed [WIDTH:0] operand=busy?second[k]:pairs[k];
  wire signed [17:0] coefficient=busy?coefficients[k+LANES]:coefficients[k];
  if(WIDTH>18 && !NATIVE_WIDE_DSP) begin: split_product
   localparam integer LOW=WIDTH+1-18;
   (* multstyle="dsp" *) logic signed [35:0] high_product;
   (* multstyle="logic" *) logic signed [LOW+18:0] low_product;
   always_ff @(posedge clk) if(en && (busy || in_valid)) begin
    high_product<=$signed(operand[WIDTH:LOW])*coefficient;
    low_product<=$signed({1'b0,operand[LOW-1:0]})*coefficient;
   end
   assign products[k]=(PW'($signed(high_product))<<<LOW)+PW'($signed(low_product));
  end else begin: native_product
   (* multstyle="dsp" *) logic signed [PW-1:0] product;
   always_ff @(posedge clk) if(en && (busy || in_valid)) product<=operand*coefficient;
   assign products[k]=product;
  end
 end
 for(genvar k=0;k<SIZE;k++) begin: inputs_sum
  if(k<LANES) begin
   always_ff @(posedge clk) if(en) sums[0][k]<=AW'($signed(first_products[k]))+AW'($signed(products[k]));
  end else begin
   always_ff @(posedge clk) if(en) sums[0][k]<='0;
  end
 end
 for(genvar level=1;level<=LEVELS;level++) begin: tree
  for(genvar k=0;k<(SIZE>>level);k++) begin: item
   always_ff @(posedge clk) if(en) sums[level][k]<=sums[level-1][2*k]+sums[level-1][2*k+1];
  end
 end
assign drain_idle=!busy&&!done&&!(|valid_pipe);
endmodule
