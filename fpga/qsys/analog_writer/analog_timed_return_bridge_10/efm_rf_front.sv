// Isolated feasibility prototype. 40 MSPS input on an 80 MHz core clock.
// Four-stage CIC decimation by four; modulo integrators are intentional.
module efm_cic4(input logic clk,reset,in_valid,input logic [9:0] in_sample,
 input logic [63:0] in_index,output logic out_valid,output logic signed [15:0] out_sample,
 output logic [63:0] out_index);
 logic signed [19:0] a,b,c,d,z0,z1,z2,z3;
 logic signed [19:0] na,nb,nc,nd,c0,c1,c2,c3;
 logic [1:0] phase;
 always_comb begin
  na=a+($signed({1'b0,in_sample})-20'sd512); nb=b+na; nc=c+nb; nd=d+nc;
  c0=nd-z0;c1=c0-z1;c2=c1-z2;c3=c2-z3;
 end
 always_ff @(posedge clk) begin
  out_valid<=0;
  if(reset)begin a<=0;b<=0;c<=0;d<=0;z0<=0;z1<=0;z2<=0;z3<=0;phase<=0;out_sample<=0;out_index<=0;end
  else if(in_valid)begin
   a<=na;b<=nb;c<=nc;d<=nd;phase<=phase+1'b1;
   if(phase==3)begin z0<=nd;z1<=c0;z2<=c1;z3<=c2;out_valid<=1;out_sample<=16'(($signed(c3)+20'sd8)>>>4);out_index<=in_index;end
  end
 end
endmodule

// General, asymmetric 65-tap equalizer: eleven shared MAC lanes, six steps.
// Input every eight clocks. Seven clocks/job; coefficients Q17, output Q4 ADC.
module efm_equalizer #(parameter COEFF_FILE="efm_equalizer.hex")(
 input logic clk,reset,in_valid,input logic signed [15:0] in_sample,input logic [63:0] in_index,
 output logic out_valid,overrun,output logic signed [15:0] out_sample,output logic [63:0] out_index,output wire idle);
 logic [2:0] step;logic busy,finish;logic [63:0] job_index;
 // Row r holds the eleven most recent samples whose sequence number is r modulo six.
 // On acceptance the old head row supplies delays 6..60. The other five
 // rows supply delays p, p+6, ... on phase p. No history duplication is needed.
 logic [2:0] head, job_head, read_pointer;
 logic [5:0] initialized;
 logic row_valid;
 logic signed [15:0] input_hold;
 logic [175:0] row_data;
 (* ramstyle="MLAB, no_rw_check" *) logic [175:0] history [0:5];
 wire accepting = in_valid && !busy && !finish;
 wire [2:0] read_address = accepting ? head : read_pointer;
 wire [175:0] old_row = row_valid ? row_data : 176'd0;
 assign idle=!reset&&!busy&&!finish&&!in_valid&&!out_valid&&!overrun;

 function automatic logic [2:0] previous_row(input logic [2:0] address);
  return address == 0 ? 3'd5 : address - 3'd1;
 endfunction

 always_ff @(posedge clk) begin
  row_data <= history[read_address];
  if (!reset && busy && step == 0)
   history[job_head] <= {old_row[159:0], input_hold};
 end
 always_ff @(posedge clk) begin
  if (reset) begin
   head <= 0;
   job_head <= 0;
   read_pointer <= 0;
   initialized <= 0;
   row_valid <= 0;
   input_hold <= 0;
  end else begin
   row_valid <= initialized[read_address];
   if (accepting) begin
    job_head <= head;
    head <= head == 5 ? 3'd0 : head + 3'd1;
    read_pointer <= previous_row(head);
    input_hold <= in_sample;
   end else if (busy) begin
    read_pointer <= previous_row(read_pointer);
    if (step == 0) initialized[job_head] <= 1'b1;
   end
  end
 end
 logic signed [17:0] coeff[0:64];
 logic signed [39:0] accum[0:10],total,rounded;
 logic signed [15:0] sample_lane[0:10];logic signed [17:0] tap_lane[0:10];
 // A signed16 x signed18 product needs exactly34 bits. Keep it explicit so
 // accumulator expression sizing cannot obscure the native DSP operation.
 wire signed [33:0] product[0:10];
 for(genvar lane=0;lane<11;lane++)begin: native_products
  (* multstyle="dsp" *) wire signed [33:0] native_product;
  assign native_product=sample_lane[lane]*tap_lane[lane];
  assign product[lane]=native_product;
 end
 // On phase zero lane ten handles the direct sample. All other products
 // use their fixed 16-bit slice on every phase, including phase zero.
 for(genvar lane=0;lane<11;lane++)begin: fixed_lane_select
  localparam int FIRST = lane == 10 ? 0 : 6*(lane+1);
  localparam int BASE = 6*lane;
  localparam int LAST = lane == 10 ? 0 : BASE+5;
  assign sample_lane[lane] = (lane == 10 && step == 0) ?
                              input_hold : $signed(old_row[16*lane +: 16]);
  always_comb begin
   case(step)
    0: tap_lane[lane]=coeff[FIRST];
    1: tap_lane[lane]=coeff[BASE+1];
    2: tap_lane[lane]=coeff[BASE+2];
    3: tap_lane[lane]=coeff[BASE+3];
    4: tap_lane[lane]=coeff[BASE+4];
    5: tap_lane[lane]=lane == 10 ? 18'sd0 : coeff[LAST];
    default: tap_lane[lane]=0;
   endcase
  end
 end
 initial $readmemh(COEFF_FILE,coeff);
 always_comb begin
  total=0;
  for(integer k=0;k<11;k++)begin
   total=total+accum[k];
  end
  rounded=(total+40'sd65536)>>>17;
 end
 always_ff @(posedge clk)begin
  out_valid<=0;
  if(reset)begin
   step<=0;busy<=0;finish<=0;overrun<=0;out_sample<=0;job_index<=0;out_index<=0;
   for(integer k=0;k<11;k++)accum[k]<=0;
  end else begin
   if(busy)begin
    for(integer k=0;k<11;k++)accum[k]<=accum[k]+$signed(product[k]);
    if(step==5)begin busy<=0;finish<=1;end else step<=step+1'b1;
   end
   if(finish)begin finish<=0;out_valid<=!overrun;out_sample<=16'(rounded);out_index<=job_index;
    if(rounded!=$signed(16'(rounded)))overrun<=1;
   end
   if(in_valid)begin
    if(busy||finish)overrun<=1;
    else begin
     for(integer k=0;k<11;k++)accum[k]<=0;
     step<=0;busy<=1;job_index<=in_index;
    end
   end
  end
 end
endmodule


module efm_rf_front #(parameter COEFF_FILE="efm_equalizer.hex")(
 input logic fast_clk,clk,reset,stream_break,in_valid,in_good,input logic [9:0] in_sample,
 input logic [63:0] source_start,
 output logic out_valid,output logic [3:0] out_t,output logic [63:0] out_source_end,
 output logic [1:0] out_fraction,output logic out_break,fault,
 output logic filtered_valid,output logic signed [15:0] filtered_sample,output wire idle);
 logic [63:0] index,cic_index,filtered_index;logic cic_valid,eq_fault,pll_fault,pll_break;
 logic signed [15:0] cic_sample;
 wire equalizer_idle,pll_idle;
 assign idle=!reset&&!in_valid&&!cic_valid&&!filtered_valid&&!out_valid&&!out_break&&!fault&&equalizer_idle&&pll_idle;
 wire flush=reset||stream_break||(in_valid&&!in_good);
 always_ff @(posedge clk)if(reset)index<=source_start;else if(in_valid)index<=index+1'b1;
 efm_cic4 cic(.clk,.reset(flush),.in_valid(in_valid&&in_good),.in_sample,.in_index(index),
 .out_valid(cic_valid),.out_sample(cic_sample),.out_index(cic_index));
 efm_equalizer_240 #(.COEFF_FILE(COEFF_FILE)) equalizer(.fast_clk,.clk,.reset(flush),.in_valid(cic_valid),.in_sample(cic_sample),.in_index(cic_index),
 .out_valid(filtered_valid),.out_sample(filtered_sample),.out_index(filtered_index),.overrun(eq_fault),.idle(equalizer_idle));
 efm_clock_recovery pll(.clk,.reset(flush),.in_valid(filtered_valid&&!eq_fault),.in_sample(filtered_sample),.in_index(filtered_index),
 .out_valid,.out_t,.out_source_end,.out_fraction,.out_break(pll_break),.fault(pll_fault),.idle(pll_idle));
 assign fault=eq_fault||pll_fault;
 assign out_break=stream_break||(in_valid&&!in_good)||pll_break;
endmodule
