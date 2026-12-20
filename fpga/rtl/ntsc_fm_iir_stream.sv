// Isolated stream adapter: 96-sample support mask, exact indices and provenance.
// Preserve FIR startup index and EOF count (last source index minus 64).
module ntsc_fm_iir_stream(
 input wire clk,reset,finish,
 input wire in_valid,output wire in_ready,
 input wire signed [23:0] in_sample,input wire in_good,in_original_good,in_repaired,
 input wire [63:0] in_index,
 output logic out_valid,input wire out_ready,
 output wire signed [23:0] out_sample,
 output wire out_good,out_original_good,out_repaired,
 output wire [63:0] out_index,output wire drain_idle,output wire fault,
 input wire wideband=1'b0,
 output wire wideband_applied
);
 logic booted,have_source,finishing,complete,broken;
 logic [6:0] prefix,source_count;
 logic [8:0] source_mod,padding;
 logic [63:0] source_base,source_next,capture_seq,last_source;
 logic input_cool,output_cool;
 wire epoch_ready,engine_valid,engine_good,engine_fault;
 wire signed [27:0] engine_data;
 wire [63:0] engine_index;
 wire [8:0] history_level;
 wire engine_reset=reset||complete;
 wire room=history_level<9'd256;
 assign in_ready=!reset&&!complete&&!broken&&!engine_fault&&booted&&prefix==0&&!finishing&&!finish&&!input_cool&&room;
 wire source_take=in_valid&&in_ready;
 wire source_bad=source_take&&(in_index==64'hffffffffffffffff||(have_source&&in_index!=source_next));
 wire prefix_take=!reset&&!complete&&!broken&&booted&&prefix!=0&&room;
 wire pad_take=!reset&&!complete&&!broken&&booted&&finishing&&padding!=0&&!input_cool&&room;
 wire capture=prefix_take||pad_take||(source_take&&!source_bad);
 wire actual=source_take&&!source_bad;
 wire sample_good=actual&&in_good;
 wire sample_original=actual&&in_original_good;
 wire sample_repaired=actual&&in_repaired;
 wire signed [23:0] sample_data=sample_good?in_sample:24'sd0;
 logic [7:0] good_age,original_age,repair_age;
 wire [2:0] support={sample_repaired||repair_age<8'd192,sample_original&&original_age>=8'd192,sample_good&&good_age>=8'd192};
 (* ramstyle="M20K,no_rw_check" *) logic [2:0] metadata[0:2047];
 logic [2:0] metadata_q;
 logic qvalid,qgood;
 logic signed [27:0] data_q;
 logic [63:0] index_q;
 wire qtake=out_valid&&out_ready;
 wire engine_ready=(!qvalid||qtake)&&(!finishing||engine_index<=last_source-64'd64);
 wire pull=engine_valid&&engine_ready;
 wire clipped=data_q>28'sd8388607||data_q< -28'sd8388608;
 assign out_valid=qvalid&&!output_cool&&!reset&&!complete;
 assign out_sample=clipped?(data_q[27]?-24'sd8388608:24'sd8388607):data_q[23:0];
 assign out_index=source_base+index_q-64'd96;
 assign out_good=qgood&&metadata_q[0]&&!clipped;
 assign out_original_good=metadata_q[1];assign out_repaired=metadata_q[2];
 assign drain_idle=complete&&!out_valid;
 assign fault=broken||engine_fault;
 wire [8:0] output_mod=source_mod>=9'd64 ? source_mod-9'd64 : source_mod+9'd256;
 ntsc_fm_iir_local engine(.clk,.reset(engine_reset),.epoch_valid(!booted&&!complete),.epoch_ready,.epoch_index(64'd0),
  .capture_valid(capture),.capture_data(sample_data),.capture_good(1'b1),.capture_index(capture_seq),
  .out_valid(engine_valid),.out_ready(engine_ready),.out_data(engine_data),.out_good(engine_good),.out_index(engine_index),.fault(engine_fault),.history_level,
  .wideband,.wideband_applied);
 always_ff @(posedge clk)begin
  if(capture&&capture_seq>=96)metadata[capture_seq[10:0]-11'd96]<=support;
  if(pull)metadata_q<=metadata[engine_index[10:0]];
  if(reset)begin
   booted<=0;have_source<=0;finishing<=0;complete<=0;broken<=0;
   prefix<=96;source_count<=0;source_mod<=0;padding<=0;
   source_base<=0;source_next<=0;capture_seq<=0;last_source<=0;
   input_cool<=0;output_cool<=0;good_age<=0;original_age<=0;repair_age<=193;
   qvalid<=0;qgood<=0;data_q<=0;index_q<=0;
  end else begin
   if(!booted&&epoch_ready)booted<=1;
   input_cool<=capture&&!prefix_take;output_cool<=qtake;
   if(source_bad)broken<=1;
   if(capture)begin
    capture_seq<=capture_seq+1'b1;
    if(!sample_good)good_age<=0;else if(good_age<193)good_age<=good_age+1'b1;
    if(!sample_original)original_age<=0;else if(original_age<193)original_age<=original_age+1'b1;
    if(sample_repaired)repair_age<=0;else if(repair_age<193)repair_age<=repair_age+1'b1;
   end
   if(prefix_take)prefix<=prefix-1'b1;
   if(pad_take)padding<=padding-1'b1;
   if(actual)begin
    if(!have_source)source_base<=in_index;
    have_source<=1;source_next<=in_index+1'b1;last_source<=capture_seq;
    if(source_count<65)source_count<=source_count+1'b1;
    source_mod<=source_mod==319?9'd0:source_mod+1'b1;
   end
   if(finish&&!finishing&&!complete)begin
    finishing<=1;
    if(source_count<=64)begin complete<=1;qvalid<=0;end
    else padding<=9'd32+(output_mod==0?9'd0:9'd320-output_mod);
   end
   if(qtake)begin
    qvalid<=0;
    if(finishing&&index_q==last_source-64'd64)complete<=1;
   end
   if(pull)begin qvalid<=1;data_q<=engine_data;index_q<=engine_index;qgood<=engine_good;end
  end
 end
 // synthesis translate_off
 always @(negedge clk)if(!reset&&!complete)begin
  assert(!engine_fault)else $fatal(1,"IIR history/engine fault");
  if(pull)assert(engine_index>=96&&engine_index<=capture_seq-96)else $fatal(1,"unwritten metadata");
  if(capture&&capture_seq>=96&&engine_valid)assert(capture_seq-96-engine_index<2048)else $fatal(1,"metadata overrun");
  assert(!(capture&&capture_seq>=96&&pull)||capture_seq[10:0]-11'd96!=engine_index[10:0])else $fatal(1,"metadata collision");
 end
 // synthesis translate_on
endmodule
