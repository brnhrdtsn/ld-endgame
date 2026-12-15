// Bounded two-bank ownership for continuous RF replay, memory-clock domain.
// Data movement is external. Seal requires the writer's real B-response fence;
// retire requires all reads complete and copied into the ordered output FIFO.
// No warm reset/recovery. Fault freezes ownership until coordinated cold reset.
module rf_stream_banks #(
 parameter integer BANK_WORDS=130000,
 parameter logic [29:0] BASE=30'h01000000,
 parameter logic [63:0] FIRST_INDEX=64'd39900000
)(
 input wire clk,reset,memory_ready,abort_epoch,io_error,sample_underrun,
 input wire claim_valid,output wire claim_ready,
 output wire claim_bank,output wire [29:0] claim_address,
 output wire [63:0] claim_sequence,
 input wire seal_valid,input wire [63:0] seal_sequence,
 input wire [31:0] seal_words,input wire seal_last,write_fenced,
 input wire start_valid,
 output wire fetch_valid,input wire fetch_ready,
 output wire fetch_bank,output wire [29:0] fetch_address,
 output wire [31:0] fetch_words,output wire fetch_last,
 output wire [63:0] fetch_sequence,fetch_first_index,
 input wire retire_valid,input wire [63:0] retire_sequence,
 output wire control_ready,
 output logic started,drained,fault,output logic [3:0] fault_code,
 output wire [1:0] free_banks,sealed_banks
);
 localparam logic [2:0] FREE=0,FILLING=1,SEALED=2,READING=3;
 logic [2:0] state[0:1];
 logic [31:0] words[0:1];logic last[0:1];
 logic [63:0] first_index[0:1];
 logic [63:0] producer,consumer,next_index;
 logic filling,reading,closed,seen_memory;
 logic [3:0] violation;
 logic seal_commit,start_commit,retire_commit;
 wire control_pending=seal_commit||start_commit||retire_commit;
 logic [31:0] captured_words;logic captured_last;
 logic [63:0] captured_first,captured_end;
 wire external_error=abort_epoch||(seen_memory&&!memory_ready)||io_error||sample_underrun;
 assign control_ready=!reset&&!fault&&!control_pending&&!external_error;
 // No ownership handshake during a control pulse. This preserves rejection
 // atomicity without routing the wide seal validation tree through READY.
 // Protocol errors latch fault on this edge; external faults stop immediately.
 wire permitted=!reset&&!fault&&!control_pending&&memory_ready&&!abort_epoch&&!io_error&&!sample_underrun&&
                !seal_valid&&!start_valid&&!retire_valid;
 assign claim_bank=producer[0];assign claim_sequence=producer;
 assign claim_address=BASE+(producer[0]?30'(BANK_WORDS*32):30'd0);
 assign claim_ready=permitted&&!closed&&!filling&&state[producer[0]]==FREE;
 assign fetch_bank=consumer[0];assign fetch_sequence=consumer;
 assign fetch_address=BASE+(consumer[0]?30'(BANK_WORDS*32):30'd0);
 assign fetch_valid=permitted&&started&&!drained&&!reading&&state[consumer[0]]==SEALED;
 assign fetch_words=words[consumer[0]];assign fetch_last=last[consumer[0]];
 assign fetch_first_index=first_index[consumer[0]];
 assign free_banks={state[1]==FREE,state[0]==FREE};
 assign sealed_banks={state[1]==SEALED,state[0]==SEALED};
 wire primed=(state[0]==SEALED&&state[1]==SEALED)||
             (state[0]==SEALED&&last[0]);
 wire [64:0] index_end={1'b0,next_index}+({33'd0,seal_words}<<4);
 // Valid chunks contain at most 130000 words (2080000 samples). Detect
 // overflow with the low 21-bit addition and an upper-bit reduction, rather
 // than putting a 65-bit carry chain in every ownership register's enable.
 // Larger seal_words are rejected independently by the geometry check.
 wire [21:0] index_low_end={1'b0,next_index[20:0]}+{1'b0,seal_words[16:0],4'b0};
 wire index_overflow=(&next_index[63:21])&&index_low_end[21];
 wire memory_lost=seen_memory&&!memory_ready;
 wire seal_bad=seal_valid&&control_ready&&(!filling||seal_sequence!=producer||!write_fenced||
       seal_words==0||seal_words>BANK_WORDS||(!seal_last&&seal_words!=BANK_WORDS)||
       index_overflow||producer==64'hffffffffffffffff);
 wire start_bad=start_valid&&control_ready&&(started||!primed);
 wire retire_bad=retire_valid&&control_ready&&(!reading||retire_sequence!=consumer||consumer==64'hffffffffffffffff);
 // Do not encode and then decode a priority fault code in the state enables.
 wire any_error=abort_epoch||memory_lost||io_error||sample_underrun||seal_bad||start_bad||retire_bad;
 always_comb begin
  violation=0;
  if(abort_epoch) violation=1;
  else if(memory_lost) violation=2;
  else if(io_error) violation=3;
  else if(sample_underrun) violation=4;
  else if(seal_bad) violation=5;
  else if(start_bad) violation=6;
  else if(retire_bad) violation=7;
 end
 always_ff @(posedge clk) begin
  if(reset) begin
   state[0]<=FREE;state[1]<=FREE;words[0]<=0;words[1]<=0;last[0]<=0;last[1]<=0;
   first_index[0]<=0;first_index[1]<=0;producer<=0;consumer<=0;next_index<=FIRST_INDEX;
   filling<=0;reading<=0;closed<=0;seen_memory<=0;
   started<=0;drained<=0;fault<=0;fault_code<=0;
   seal_commit<=0;start_commit<=0;retire_commit<=0;
   captured_words<=0;captured_last<=0;captured_first<=0;captured_end<=0;
  end else if(!fault) begin
   if(memory_ready) seen_memory<=1;
   // Requests are held until control_ready. Validation latches fault on the
   // acceptance edge; valid ownership updates commit on the following edge.
   seal_commit<=control_ready&&seal_valid;
   start_commit<=control_ready&&start_valid;
   retire_commit<=control_ready&&retire_valid;
   if(control_ready&&seal_valid) begin
    captured_words<=seal_words;captured_first<=next_index;
    captured_last<=seal_last;captured_end<=index_end[63:0];
   end
   if(any_error) begin fault<=1;fault_code<=violation;end
   // Incoming validation cannot gate a pending commit: control_ready is low
   // for that entire cycle. External faults still cancel it immediately.
   if(!external_error) begin
    if(claim_valid&&claim_ready) begin state[producer[0]]<=FILLING;filling<=1;end
    if(seal_commit) begin
     state[producer[0]]<=SEALED;
     words[producer[0]]<=captured_words;first_index[producer[0]]<=captured_first;
     last[producer[0]]<=captured_last;
     filling<=0;producer<=producer+1'b1;next_index<=captured_end;
     if(captured_last) closed<=1;
    end
    if(start_commit) started<=1;
    if(fetch_valid&&fetch_ready) begin state[consumer[0]]<=READING;reading<=1;end
    if(retire_commit) begin
     state[consumer[0]]<=FREE;reading<=0;consumer<=consumer+1'b1;
     if(last[consumer[0]]) drained<=1;
    end
   end
  end
 end
 initial begin
  if(BANK_WORDS<1 || BANK_WORDS>130000 || BASE[4:0]!=0 ||
     (64'(BASE)+64'(BANK_WORDS)*64)>64'h40000000)
   $fatal(1,"Invalid bounded RF bank geometry");
 end
endmodule
