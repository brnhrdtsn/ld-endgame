// Streaming RF transport using two bounded B-memory banks. No HPS RAM access.
// Descriptor/data ports are already in mem_clk; bridge ingress CDC is external.
module rf_stream_memory #(
 parameter integer BANK_WORDS=130000,
 parameter bit EXTERNAL_SAMPLE_COUNT=0,
 parameter logic [29:0] BASE=30'h01000000,
 parameter logic [63:0] FIRST_INDEX=64'd39900000
)(
 input wire [63:0] external_sample_count=64'd0,external_sample_index=64'd0,
 input wire mem_clk,clk,reset,mem_reset,core_reset,memory_ready,abort_epoch,
 input wire desc_valid,output wire desc_ready,input wire [63:0] desc_sequence,
 input wire [31:0] desc_words,input wire desc_last,
 input wire data_valid,output wire data_ready,input wire [255:0] data,
 input wire start_valid,output logic sealed,output logic [63:0] sealed_sequence,
 output wire fault,output wire [3:0] fault_code,output wire transactions_idle,
 output wire restart_safe,
 output wire rf_last,output wire in_valid,input wire in_ready,output wire [9:0] in_sample,
 output wire [63:0] in_index,output logic [63:0] emitted,
 output logic done,stream_fault,output wire [31:0] crc,
 output logic [4:0] stream_fault_cause,
 output logic [29:0] awaddr,output logic [7:0] awlen,
 output wire [2:0] awsize,output wire [1:0] awburst,output wire [6:0] awid,
 output logic awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,
 output wire wlast,output logic wvalid,input wire wready,
 input wire [1:0] bresp,input wire [6:0] bid,input wire bvalid,output wire bready,
 output logic [29:0] araddr,output logic [7:0] arlen,
 output wire [2:0] arsize,output wire [1:0] arburst,output wire [6:0] arid,
 output logic arvalid,input wire arready,
 input wire [255:0] rdata,input wire [1:0] rresp,input wire [6:0] rid,
 input wire rlast,rvalid,output wire rready
);
 logic [63:0] emitted_local;
 assign emitted=EXTERNAL_SAMPLE_COUNT?external_sample_count:emitted_local;
 logic io_error;
 assign restart_safe=memory_ready&&!io_error&&(!fault||fault_code==1||fault_code==4);
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] stream_bad;
 always_ff @(posedge mem_clk or posedge mem_reset)
  if(mem_reset) stream_bad<=0;else stream_bad<={stream_bad[0],stream_fault};
 wire claim_ready,claim_bank,fetch_valid,fetch_bank,fetch_last,started,drained;
 wire [29:0] claim_address,fetch_address;
 wire [63:0] claim_sequence,fetch_sequence,fetch_first_index;
 wire [31:0] fetch_words;
 wire [1:0] free_banks,sealed_banks;
 logic seal_valid,seal_ack_wait,seal_ack_pending,retire_valid,start_pending;
 wire control_ready;
 logic [63:0] seal_sequence,retire_sequence;
 logic [31:0] seal_words;logic seal_last;
 logic desc_pending;
 wire stop_new=fault||io_error||abort_epoch||!memory_ready||stream_bad[1];
 wire descriptor_good=seal_sequence==claim_sequence && seal_words>0 &&
  seal_words<=BANK_WORDS && (seal_last||seal_words==BANK_WORDS);
 wire desc_take=desc_valid&&desc_ready;
 wire claim_valid=desc_pending&&descriptor_good&&!stop_new;
 logic writing,waiting_b,read_active,reading;
 wire fetch_ready=!read_active&&!arvalid&&!reading;
 assign desc_ready=claim_ready&&!desc_pending&&!writing&&!waiting_b&&!seal_valid&&!seal_ack_wait&&!seal_ack_pending;
 rf_stream_banks #(.BANK_WORDS(BANK_WORDS),.BASE(BASE),.FIRST_INDEX(FIRST_INDEX)) banks(
  .clk(mem_clk),.reset(mem_reset),.memory_ready,.abort_epoch,.io_error,
  .sample_underrun(stream_bad[1]),.claim_valid,.claim_ready,.claim_bank,.claim_address,.claim_sequence,
  .seal_valid,.seal_sequence,.seal_words,.seal_last,.write_fenced(1'b1),.start_valid(start_pending),.control_ready,
  .fetch_valid,.fetch_ready,.fetch_bank,.fetch_address,.fetch_words,.fetch_last,
  .fetch_sequence,.fetch_first_index,.retire_valid,.retire_sequence,
  .started,.drained,.fault,.fault_code,.free_banks,.sealed_banks);
 function automatic [4:0] burst_size(input [16:0] remaining,input [29:0] address);
  logic [4:0] count,boundary;
  begin
   count=remaining>17'd16 ? 5'd16 : remaining[4:0];
   // Only the final 16 words of a 4 KiB page can shorten a <=16 beat burst.
   boundary=5'd16-{1'b0,address[8:5]};
   burst_size=(address[11:9]==3'b111&&count>boundary)?boundary:count;
  end
 endfunction
 function automatic [4:0] read_burst_size(input [16:0] remaining,input [29:0] address);
  logic [4:0] size;
  begin size=burst_size(remaining,address);read_burst_size=size>8?5'd8:size;end
 endfunction
 assign awsize=5;assign awburst=1;assign awid=0;assign wstrb='1;
 assign arsize=5;assign arburst=1;assign arid=0;
 // Synchronous 64x64 fill-then-drain burst RAM (2 M20Ks instead of 16x256 = 7 M20Ks, 0 async-read bypass FFs).
 (* ramstyle = "M20K, no_rw_check" *) logic [63:0] buffer[0:63];
 logic [63:0] buf_q;
 logic [191:0] wdata_lo;
 logic [4:0] gathered,write_beats,write_lane;
 logic [1:0] wr_sub,rd_step;
 logic write_plan,send_w;
 logic [16:0] write_remaining;logic [29:0] write_address;
 wire fill_active=writing&&write_plan&&!waiting_b&&!awvalid&&!send_w&&gathered<write_beats&&!stop_new;
 assign data_ready=fill_active&&(wr_sub==2'd3);
 wire launch_w=writing&&write_plan&&!waiting_b&&!awvalid&&!send_w&&!wvalid&&gathered==write_beats&&!stop_new;
 wire buf_we=fill_active&&data_valid;
 wire buf_re=launch_w||(send_w&&(!wvalid||(wready&&!wlast)));
 wire [5:0] buf_raddr=launch_w?6'd0:(wvalid?{4'(write_lane[3:0]+4'd1),2'd0}:{write_lane[3:0],rd_step});
 always_ff @(posedge mem_clk) begin
  if(buf_we) buffer[{gathered[3:0],wr_sub}]<=data[64*wr_sub+:64];
  if(buf_re) buf_q<=buffer[buf_raddr];
 end
 assign wdata={buf_q,wdata_lo};
 assign wlast=write_lane==write_beats-1;
 assign bready=waiting_b&&!awvalid&&!send_w;
 logic [16:0] read_remaining;logic [29:0] read_address;
 logic [63:0] read_sequence,read_index;logic read_last;
 logic [4:0] read_beats,read_lane;
 wire fifo_ready,fifo_available,fifo_take,burst_room;
 // Pre-check the 6 zero-padding bits per lane and read_index[3:0] alignment on mem_clk
 // so the CDC FIFO packs into 237 bits (<=240 = 6 M20Ks instead of 321 bits = 9+ M20Ks).
 wire [236:0] fifo_q;
 logic [159:0] fifo_in_samples;
 logic [15:0] fifo_in_pad_good;
 always_comb begin
  for(integer i=0;i<16;i++)begin
   fifo_in_samples[i*10+:10]=rdata[i*16+:10];
   fifo_in_pad_good[i]=(rdata[i*16+10+:6]==6'd0)&&(read_index[3:0]==FIRST_INDEX[3:0]);
  end
 end
 wire response_good=rresp==0&&rid==0&&rlast==(read_lane==read_beats-1);
 wire fifo_valid=rvalid&&reading&&response_good&&!stop_new;
 wire final_word=read_last&&read_remaining==1;
 assign rready=reading&&(stop_new||fifo_ready);
 rf_sample_fifo #(.WIDTH(237)) samples(.burst_room,
  .aclr(reset),.wrclk(mem_clk),.rdclk(clk),.wrreset(mem_reset),.rdreset(core_reset),
  .data({final_word,read_index[63:4],fifo_in_pad_good,fifo_in_samples}),.valid(fifo_valid),.ready(fifo_ready),
  .q(fifo_q),.available(fifo_available),.take(fifo_take));
 logic armed;logic [4:0] prefetched;
 assign transactions_idle=!awvalid&&!send_w&&!waiting_b&&!arvalid&&!reading;
 always_ff @(posedge mem_clk) begin
  if(mem_reset) begin
   io_error<=0;sealed<=0;sealed_sequence<=0;seal_valid<=0;seal_ack_wait<=0;seal_ack_pending<=0;seal_sequence<=0;seal_words<=0;seal_last<=0;start_pending<=0;
   desc_pending<=0;writing<=0;write_plan<=0;waiting_b<=0;gathered<=0;write_beats<=0;write_lane<=0;
   wr_sub<=0;rd_step<=0;send_w<=0;wdata_lo<=0;
   write_remaining<=0;write_address<=0;awaddr<=0;awlen<=0;awvalid<=0;wvalid<=0;
   read_active<=0;reading<=0;read_remaining<=0;read_address<=0;
   read_sequence<=0;read_index<=0;read_last<=0;read_beats<=0;read_lane<=0;
   araddr<=0;arlen<=0;arvalid<=0;retire_valid<=0;retire_sequence<=0;
   armed<=0;prefetched<=0;
  end else begin
   if(control_ready) begin seal_valid<=0;retire_valid<=0;start_pending<=0;end
   seal_ack_wait<=seal_valid&&control_ready;seal_ack_pending<=seal_ack_wait;sealed<=0;
   if(start_valid) begin
    start_pending<=1;
    if(start_pending&&!control_ready) io_error<=1;
   end
   // Observe the bank controller's accepted seal before acknowledging software.
   if(seal_ack_pending&&!stop_new) begin sealed<=1;sealed_sequence<=seal_sequence;end
   // Speculatively capture while idle; only desc_take makes the data valid.
   // Keep the FIFO's command-type decode off this wide register enable.
   if(desc_ready) begin
    seal_sequence<=desc_sequence;seal_words<=desc_words;seal_last<=desc_last;
   end
   if(desc_take) desc_pending<=1;
   if(desc_pending&&!stop_new) begin
    if(!descriptor_good) io_error<=1;
    else if(claim_ready) begin
     desc_pending<=0;writing<=1;write_remaining<=17'(seal_words);write_address<=claim_address;
     write_plan<=0;gathered<=0;wr_sub<=0;
    end
   end
   if(stop_new) begin desc_pending<=0;seal_valid<=0;retire_valid<=0;start_pending<=0;wr_sub<=0;end
   if(writing&&!write_plan&&!stop_new) begin
    write_beats<=burst_size(write_remaining,write_address);write_plan<=1;wr_sub<=0;
   end
   if(fill_active&&data_valid) begin
    if(wr_sub==2'd3) begin wr_sub<=2'd0;gathered<=gathered+1'b1;end
    else wr_sub<=wr_sub+2'd1;
   end
   if(launch_w) begin
    awaddr<=write_address;awlen<=8'(write_beats)-1'b1;awvalid<=1;
    send_w<=1;write_lane<=0;rd_step<=2'd1;wvalid<=0;waiting_b<=1;
   end
   // An admitted AXI transaction is never withdrawn on abort/error.
   if(awvalid&&awready) awvalid<=0;
   if(send_w&&!wvalid) begin
    case(rd_step)
     2'd1: begin wdata_lo[63:0]<=buf_q;rd_step<=2'd2;end
     2'd2: begin wdata_lo[127:64]<=buf_q;rd_step<=2'd3;end
     default: begin wdata_lo[191:128]<=buf_q;wvalid<=1;end
    endcase
   end else if(wvalid&&wready) begin
    wvalid<=0;
    if(wlast) send_w<=0;
    else begin write_lane<=write_lane+1'b1;rd_step<=2'd1;end
   end
   if(bvalid&&bready) begin
    waiting_b<=0;gathered<=0;write_plan<=0;wr_sub<=0;
    if(bresp!=0||bid!=0) io_error<=1;
    else if(!stop_new) begin
     if(write_remaining==write_beats) begin writing<=0;seal_valid<=1;end
     else begin
      write_remaining<=write_remaining-write_beats;write_address<=write_address+30'(write_beats)*32;
     end
    end
   end
   if(stop_new&&!waiting_b&&!awvalid&&!send_w) writing<=0;
   if(fetch_valid&&fetch_ready) begin
    read_active<=1;read_remaining<=17'(fetch_words);read_address<=fetch_address;
    read_sequence<=fetch_sequence;read_index<=fetch_first_index;read_last<=fetch_last;
   end
   if(read_active&&!arvalid&&!reading&&!stop_new&&burst_room) begin
    read_beats<=read_burst_size(read_remaining,read_address);read_lane<=0;
    araddr<=read_address;arlen<=8'(read_burst_size(read_remaining,read_address))-1'b1;arvalid<=1;
   end
   if(arvalid&&arready) begin arvalid<=0;reading<=1;end
   if(rvalid&&rready) begin
    if(!response_good) io_error<=1;
    if(rlast) reading<=0;else read_lane<=read_lane+1'b1;
    if(response_good&&!stop_new) begin
     read_remaining<=read_remaining-1'b1;read_address<=read_address+32;read_index<=read_index+16;
     if(prefetched<16) prefetched<=prefetched+1'b1;
     if(prefetched==15||final_word) armed<=1;
     if(read_remaining==1) begin read_active<=0;retire_valid<=1;retire_sequence<=read_sequence;end
    end
   end
   if(stop_new&&!arvalid&&!reading) read_active<=0;
  end
 end
 // Register the combined fault level before crossing into the sample domain.
 logic memory_bad;
 always_ff @(posedge mem_clk or posedge mem_reset)
  if(mem_reset) memory_bad<=0;
  else memory_bad<=fault||io_error||abort_epoch;
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] arm_sync,bad_sync;
 always_ff @(posedge clk or posedge core_reset)
  if(core_reset) begin arm_sync<=0;bad_sync<=0;end
  else begin arm_sync<={arm_sync[0],armed};bad_sync<={bad_sync[0],memory_bad};end
 logic active,phase,have_word,word_last;logic [3:0] lane;
 // Preserve the padding-zero predicate per sample instead of storing6 bits.
 // A bad lane is rejected at exactly the same point in the RF stream.
 logic [159:0] word_samples;logic [15:0] word_padding_good;
 logic [63:0] word_index;logic [31:0] checksum;
 wire index_good;
 if(FIRST_INDEX[3:0]==0)begin: aligned_indices
  // Every admitted word begins on a16-sample boundary. The sequential sample
  // counter's low4 bits equal lane, so an unaligned word_index must fail;
  // the remaining comparison needs no64-bit carry chain.
  assign index_good=word_index=={in_index[63:4],4'd0}&&in_index[3:0]==lane;
 end else begin: general_indices
  assign index_good=word_index+64'(lane)==in_index;
 end
 wire sample_good=word_padding_good[lane]&&index_good;
 assign fifo_take=active&&!phase&&!have_word&&fifo_available&&!stream_fault&&!bad_sync[1];
 assign in_valid=active&&phase&&have_word&&sample_good&&!stream_fault&&!bad_sync[1];
 assign rf_last=in_valid&&word_last&&lane==15;
 assign in_sample=word_samples[lane*10+:10];
 assign in_index=EXTERNAL_SAMPLE_COUNT?external_sample_index:FIRST_INDEX+emitted;
 assign crc=~checksum;
 function automatic [31:0] crc16(input [31:0] c,input [15:0] d);
  reg [31:0] t;begin t=c;for(integer b=0;b<16;b++)t=(t>>1)^((t[0]^d[b])?32'hedb88320:0);crc16=t;end
 endfunction
 always_ff @(posedge clk) begin
  if(core_reset) begin
   active<=0;phase<=0;have_word<=0;word_last<=0;lane<=0;word_samples<=0;word_padding_good<='1;word_index<=0;
   emitted_local<=0;done<=0;stream_fault<=0;stream_fault_cause<=5'd0;checksum<='1;
  end else begin
   if(bad_sync[1]) begin
    if(!stream_fault) stream_fault_cause <= 5'b00001;
    stream_fault<=1;
   end
   if(arm_sync[1]&&!active&&!done&&!stream_fault) begin active<=1;phase<=0;end
   if(active&&!stream_fault&&!bad_sync[1]) begin
    phase<=!phase;
    if(fifo_take) begin
     word_samples<=fifo_q[159:0];
     word_padding_good<=fifo_q[175:160];
     word_index<={fifo_q[235:176],FIRST_INDEX[3:0]};word_last<=fifo_q[236];have_word<=1;lane<=0;
    end
    if(phase) begin
     if(!have_word||!in_ready||!sample_good) begin
      stream_fault<=1;
      stream_fault_cause<={!index_good,!word_padding_good[lane],!in_ready,!have_word,1'b0};
     end else begin
      checksum<=crc16(checksum,{6'd0,in_sample});emitted_local<=emitted+1'b1;
      if(lane==15) begin
       have_word<=0;if(word_last) begin done<=1;active<=0;end
      end else lane<=lane+1'b1;
     end
    end
   end
  end
 end
endmodule
