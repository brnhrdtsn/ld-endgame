// RFS1 CPU-side control + 128-bit Avalon-MM payload sink. Byte addresses in docs.
// Playback reset is allowed only after drain and an external safe/reset handshake.
module rf_stream_ingress #(
 parameter integer BANK_WORDS=130000,
 parameter logic [63:0] FIRST_INDEX=64'd39900000
)(
 input wire cpu_clk,mem_clk,reset,mem_reset,hps_reset,warm_request_n,
 output wire bus_reset,output logic warm_ack_n,
 input wire [3:0] address,input wire read,write,
 input wire [31:0] writedata,input wire [3:0] byteenable,
 output logic [31:0] readdata,output wire waitrequest,
 input wire [7:0] payload_address, // Entire isolated 4 KiB page aliases the FIFO.
 input wire payload_write,input wire [127:0] payload_writedata,
 input wire [15:0] payload_byteenable,output wire payload_waitrequest,
 output logic fault,quarantined,
 output wire desc_valid,input wire desc_ready,output wire [63:0] desc_sequence,
 output wire [31:0] desc_words,output wire desc_last,
 output wire data_valid,input wire data_ready,output wire [255:0] data,
 output wire start_valid,output wire abort_epoch,
 input wire sealed,input wire [63:0] sealed_sequence,
 input wire restart_safe,restart_ack,
 output logic epoch_reset,
 input wire memory_fault,transactions_idle,memory_done
);
 wire cold_reset,initial_reset,hps_held,warm_held,mem_epoch_reset;
 logic [2:0] restart_state;
 wire restart_pending=restart_state!=0;
 reset_sync initial_release(.clk(cpu_clk),.async_reset(reset),.reset(initial_reset));
 reset_sync cr(.clk(cpu_clk),.async_reset(reset||epoch_reset),.reset(cold_reset));
 reset_sync hr(.clk(cpu_clk),.async_reset(reset||hps_reset),.reset(hps_held));
 reset_sync wr(.clk(cpu_clk),.async_reset(reset||!warm_request_n),.reset(warm_held));
 assign bus_reset=hps_held;
 logic used,busy,started,closed,released;
 logic [63:0] seq_reg,ack_sequence,submitted;
 logic [31:0] words_reg,remaining;
 logic packed_mode;logic last_reg;logic [3:0] staged,byte_mask;
 logic [127:0] partial;
 logic [3:0] settle;
 wire permitted=!restart_pending&&!cold_reset&&!hps_held&&!warm_held&&!fault&&!quarantined;
 wire q_ready,q_available,q_take;
 wire [129:0] q;
 wire [3:0] lanes={|payload_byteenable[15:12],|payload_byteenable[11:8],
                          |payload_byteenable[7:4],|payload_byteenable[3:0]};
 wire lane_good=payload_byteenable=={{4{lanes[3]}},{4{lanes[2]}},{4{lanes[1]}},{4{lanes[0]}}};
 wire payload_good=busy&&remaining!=0&&lanes!=0&&lane_good&&(lanes&byte_mask)==0;
 wire completes=(lanes|byte_mask)==15;
 logic [127:0] merged;
 always_comb begin
  merged=partial;
  for(integer i=0;i<4;i++) if(lanes[i]) merged[i*32+:32]=payload_writedata[i*32+:32];
 end
 wire command=write&&address==6;
 wire submit_good=!busy&&!closed&&staged==15&&words_reg>0&&words_reg<=BANK_WORDS&&
                    (last_reg||words_reg==BANK_WORDS);
 wire command_good=(writedata==1&&submit_good)||(writedata==2&&!busy&&!started);
 assign waitrequest=permitted&&command&&byteenable==15&&command_good&&!q_ready;
 // Invalid/quarantined writes terminate rather than wedging the HPS bus.
 assign payload_waitrequest=permitted&&payload_write&&payload_good&&completes&&!q_ready;
 wire csr_take=write&&!waitrequest;
 wire payload_take=payload_write&&!payload_waitrequest;
 wire collision=write&&payload_write;
 wire enqueue_command=permitted&&csr_take&&command&&byteenable==15&&command_good&&!collision;
 wire enqueue_payload=permitted&&payload_take&&payload_good&&completes&&!collision;
 wire [129:0] entry=enqueue_command ?
   (writedata==1?{2'd0,30'd0,packed_mode,last_reg,words_reg,seq_reg}:{2'd2,128'd0}):{2'd1,merged};
 video_cdc_fifo #(.WIDTH(130)) commands(
  .aclr(reset||epoch_reset),.wrclk(cpu_clk),.rdclk(mem_clk),.wrreset(cold_reset),.rdreset(mem_epoch_reset),
  .data(entry),.valid(enqueue_command||enqueue_payload),.ready(q_ready),
  .q(q),.available(q_available),.take(q_take));
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] abort_sync;
 (* preserve *) logic abort_request;
 always_ff @(posedge cpu_clk or posedge cold_reset)
  if(cold_reset) abort_request<=0;
  else abort_request<=fault||quarantined||(restart_state==1);
 always_ff @(posedge mem_clk or posedge mem_epoch_reset)
  if(mem_epoch_reset) abort_sync<=0;else abort_sync<={abort_sync[0],abort_request};
 reset_sync mem_epoch_release(.clk(mem_clk),.async_reset(reset||mem_reset||epoch_reset),.reset(mem_epoch_reset));
 logic response_overflow;
 assign abort_epoch=abort_sync[1]||response_overflow;
 wire stopped=abort_epoch||memory_fault;
 logic half,packed_active;logic [127:0] low_half;
 wire unpack_ready,unpack_valid,unpack_idle;wire [255:0] unpack_data;
 rf_lds_unpack unpacker(.clk(mem_clk),.reset(mem_epoch_reset),.clear(stopped),
  .begin_chunk(desc_valid&&desc_ready&&q[97]),.words(desc_words),
  .in_valid(q_available&&q[129:128]==1&&packed_active&&!stopped),
  .in_ready(unpack_ready),.in_data(q[127:0]),.out_valid(unpack_valid),
  .out_ready(data_ready&&packed_active&&!stopped),.out_data(unpack_data),.idle(unpack_idle));
 assign desc_valid=q_available&&q[129:128]==0&&!stopped;
 assign desc_sequence=q[63:0];assign desc_words=q[95:64];assign desc_last=q[96];
 assign data_valid=(packed_active?unpack_valid:(q_available&&q[129:128]==1&&half))&&!stopped;
 assign data=packed_active?unpack_data:{q[127:0],low_half};
 assign start_valid=q_available&&q[129:128]==2&&!stopped;
 assign q_take=q_available&&(stopped||
  (q[129:128]==0&&desc_ready)||(q[129:128]==1&&(packed_active?unpack_ready:(!half||data_ready)))||q[129:128]==2);
 always_ff @(posedge mem_clk) begin
  if(mem_epoch_reset) begin half<=0;low_half<=0;packed_active<=0;end
  else if(stopped) begin half<=0;packed_active<=0;end
  else begin
   if(desc_valid&&desc_ready) packed_active<=q[97];
   if(q_take&&q[129:128]==1&&!packed_active) begin half<=!half;if(!half) low_half<=q[127:0];end
  end
 end
 wire ack_ready,ack_available;wire [63:0] ack_q;
 video_cdc_fifo #(.WIDTH(64)) acknowledgements(
  .aclr(reset||epoch_reset),.wrclk(mem_clk),.rdclk(cpu_clk),.wrreset(mem_epoch_reset),.rdreset(cold_reset),
  .data(sealed_sequence),.valid(sealed),.ready(ack_ready),
  .q(ack_q),.available(ack_available),.take(ack_available));
 always_ff @(posedge mem_clk)
  if(mem_epoch_reset) response_overflow<=0;else if(sealed&&!ack_ready) response_overflow<=1;
 // Register the multi-bit drain reduction before crossing into the CPU domain.
 // Restart already requires sixteen consecutive safe observations after abort.
 (* preserve *) logic drained,safe_mem,credit_mem,bad_mem;
 always_ff @(posedge mem_clk or posedge mem_epoch_reset)
  if(mem_epoch_reset) begin drained<=0;safe_mem<=0;credit_mem<=0;bad_mem<=0;end
  else begin
   drained<=transactions_idle&&!q_available&&!half&&unpack_idle;
   safe_mem<=restart_safe;credit_mem<=desc_ready;bad_mem<=memory_fault||response_overflow;
  end
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] bad_sync,drain_sync,done_sync,credit_sync;
 always_ff @(posedge cpu_clk or posedge cold_reset)
  if(cold_reset) begin bad_sync<=0;drain_sync<=0;done_sync<=0;credit_sync<=0;end
  else begin
   bad_sync<={bad_sync[0],bad_mem};
   drain_sync<={drain_sync[0],drained};done_sync<={done_sync[0],memory_done};
   credit_sync<={credit_sync[0],credit_mem};
  end
 // This controller survives playback reset. HPS reset contamination and
 // unsafe external memory faults cannot be cleared through this interface.
 logic [4:0] restart_settle;
 logic reset_contaminated;
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] safe_sync,restart_ack_sync;
 always_ff @(posedge cpu_clk or posedge initial_reset)
  if(initial_reset) begin safe_sync<=0;restart_ack_sync<=0;end
  else begin safe_sync<={safe_sync[0],safe_mem};restart_ack_sync<={restart_ack_sync[0],restart_ack};end
 always_ff @(posedge cpu_clk) begin
  if(initial_reset) begin restart_state<=0;epoch_reset<=0;restart_settle<=0;reset_contaminated<=0;end
  else begin
   if(released&&used&&(hps_held||warm_held)) reset_contaminated<=1;
   case(restart_state)
    0: if(csr_take&&address==6&&writedata==4&&byteenable==15&&!collision&&
          !hps_held&&!warm_held&&!reset_contaminated&&used&&
          (done_sync[1]||fault||quarantined)) begin restart_state<=1;restart_settle<=0;end
    1: if(drain_sync[1]&&safe_sync[1]&&!hps_held&&!warm_held&&!reset_contaminated) begin
        if(restart_settle==16) begin epoch_reset<=1;restart_state<=2;restart_settle<=0;end
        else restart_settle<=restart_settle+1'b1;
       end else restart_settle<=0;
    2: if(restart_ack_sync[1]) begin
        if(restart_settle==16) begin epoch_reset<=0;restart_state<=3;restart_settle<=0;end
        else restart_settle<=restart_settle+1'b1;
       end else restart_settle<=0;
    3: if(!restart_ack_sync[1]&&!cold_reset) begin
        if(restart_settle==16) begin restart_state<=0;restart_settle<=0;end
        else restart_settle<=restart_settle+1'b1;
       end else restart_settle<=0;
    default: restart_state<=1;
   endcase
  end
 end
 always_comb begin
  readdata=0;
  case(address)
   0:readdata=32'h52465331;
   1:readdata={23'd0,restart_pending,credit_sync[1]&&!busy,used,started,done_sync[1],permitted&&q_ready,quarantined,fault,busy};
   2:readdata=seq_reg[31:0];3:readdata=seq_reg[63:32];
   4:readdata=words_reg;5:readdata={31'd0,last_reg};
   7:readdata=BANK_WORDS;8:readdata=FIRST_INDEX[31:0];9:readdata=FIRST_INDEX[63:32];
   10:readdata=ack_sequence[31:0];11:readdata=ack_sequence[63:32];
   13:readdata=32'h4c445031; // LDP1: padded packed LDS ingress capability
   14:readdata={31'd0,packed_mode};
   12:readdata=32'h52535431; // RST1 controlled playback restart capability
  endcase
 end
 always_ff @(posedge cpu_clk) begin
  if(cold_reset) begin
   used<=0;busy<=0;started<=0;closed<=0;released<=0;fault<=0;quarantined<=0;
   seq_reg<=0;ack_sequence<=0;submitted<=0;words_reg<=0;remaining<=0;last_reg<=0;
   packed_mode<=0;staged<=0;byte_mask<=0;partial<=0;warm_ack_n<=1;settle<=0;
  end else begin
   if(!hps_held) released<=1;
   if(released&&used&&(hps_held||warm_held)) quarantined<=1;
   if(bad_sync[1]) fault<=1;
   // An unused bootstrap handshake is allowed; an active epoch must drain.
   if(warm_held&&(!used||(bad_sync[1]&&drain_sync[1]))) begin
    if(settle<8) settle<=settle+1'b1;
   end else settle<=0;
   warm_ack_n<=!(warm_held&&settle==8);
   if(ack_available) begin
    if(!busy||remaining!=0||byte_mask!=0||ack_q!=submitted) fault<=1;
    else begin busy<=0;ack_sequence<=ack_q;end
   end
   if(permitted&&csr_take && !(address==6&&writedata==4)) begin
    used<=1;
    if(byteenable!=15||collision) fault<=1;
    else case(address)
     14:if(!used&&writedata<=1) packed_mode<=writedata[0];else fault<=1;
     2:if(!busy) begin seq_reg[31:0]<=writedata;staged[0]<=1;end else fault<=1;
     3:if(!busy) begin seq_reg[63:32]<=writedata;staged[1]<=1;end else fault<=1;
     4:if(!busy) begin words_reg<=writedata;staged[2]<=1;end else fault<=1;
     5:if(!busy&&writedata<=1) begin last_reg<=writedata[0];staged[3]<=1;end else fault<=1;
     6:if(writedata==3) quarantined<=1;
       else if(!command_good) fault<=1;
       else if(writedata==1) begin
        busy<=1;submitted<=seq_reg;remaining<=packed_mode?((words_reg*5+3)>>2):words_reg*2;closed<=last_reg;staged<=0;
       end else started<=1;
     default:fault<=1;
    endcase
   end
   if(permitted&&payload_take) begin
    used<=1;
    if(!payload_good||collision) fault<=1;
    else if(completes) begin byte_mask<=0;remaining<=remaining-1'b1;end
    else begin byte_mask<=byte_mask|lanes;partial<=merged;end
   end
  end
 end
endmodule
