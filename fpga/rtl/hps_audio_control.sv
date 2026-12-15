// Isolated 16-word audio-return control CSR. No board address assigned.
// Full-word, ordered MMIO; one command in flight. Reads never stall.
module hps_audio_control #(parameter bit ALLOW_AUDIO_FIRST=0)(
 input wire aclr,clk,core_clk,pixel_clk,audio_clk,bridge_reset,
 input wire [3:0] address,input wire read,write,input wire [31:0] writedata,input wire [3:0] byteenable,
 output logic [31:0] readdata,output wire waitrequest,
 input wire path_fault,
 output wire path_aclr,output wire session_ready,output wire fault,output wire core_fault,
 output logic start,map_valid,mute,audio_first,
 output logic [63:0] start_epoch,start_frame,map_epoch,map_rf,map_field,map_frame
);
 wire br,cr,gp,ga;
 reset_sync global_pixel(.clk(pixel_clk),.async_reset(aclr),.reset(gp));
 reset_sync global_audio(.clk(audio_clk),.async_reset(aclr),.reset(ga));reset_sync b(.clk,.async_reset(aclr),.reset(br));
 reset_sync c(.clk(core_clk),.async_reset(aclr),.reset(cr));
 typedef enum logic [2:0] {ASSERT_RESET,RELEASE_RESET,IDLE,SEND,WAIT_ACK} state_t;
 state_t state;
 logic hold_reset,pending_session,active,ever_started,protocol_fault,bridge_fault;
 logic [63:0] last_epoch;logic [31:0] completed;
 logic [31:0] staging[0:7];logic [7:0] written;
 // Staging cannot be written while SEND/WAIT_ACK owns the command.
 // Transfer eight words followed by the opcode; publish only at the opcode.
 logic [2:0] command;
 logic [3:0] send_word,receive_word;
 logic ack,ack_before;
 wire rb,rc,rp,ra;
 assign path_aclr=aclr|hold_reset;
 reset_sync pb(.clk,.async_reset(path_aclr),.reset(rb));
 reset_sync pc(.clk(core_clk),.async_reset(path_aclr),.reset(rc));
 reset_sync pp(.clk(pixel_clk),.async_reset(path_aclr),.reset(rp));
 reset_sync pa(.clk(audio_clk),.async_reset(path_aclr),.reset(ra));
 // These witnesses require a clock edge; reset assertion alone cannot ack a stopped clock.
 logic seen_b,seen_c,seen_p,seen_a;
 always_ff @(posedge clk)if(br)seen_b<=0;else seen_b<=rb;
 always_ff @(posedge core_clk)if(cr)seen_c<=0;else seen_c<=rc;
 always_ff @(posedge pixel_clk)if(gp)seen_p<=0;else seen_p<=rp;
 always_ff @(posedge audio_clk)if(ga)seen_a<=0;else seen_a<=ra;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [2:0] seen_meta,seen_sync;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic ack_meta,ack_sync,fault_meta,fault_sync,poison_meta,poison_sync;
 logic poison_registered,path_fault_registered;
 always_ff @(posedge clk)if(br)poison_registered<=0;else poison_registered<=protocol_fault|bridge_fault;
 always_ff @(posedge core_clk)if(cr)path_fault_registered<=0;else path_fault_registered<=path_fault;
 always_ff @(posedge clk or posedge br)begin
  if(br)begin seen_meta<=0;seen_sync<=0;ack_meta<=0;ack_sync<=0;fault_meta<=0;fault_sync<=0;end
  else begin seen_meta<={seen_c,seen_p,seen_a};seen_sync<=seen_meta;ack_meta<=ack;ack_sync<=ack_meta;fault_meta<=path_fault_registered;fault_sync<=fault_meta;end
 end
 always_ff @(posedge core_clk or posedge cr)begin
  if(cr)begin poison_meta<=0;poison_sync<=0;end
  else begin poison_meta<=poison_registered;poison_sync<=poison_meta;end
 end
 assign fault=protocol_fault|bridge_fault|fault_sync;
 // Core consumers must not use the bus-domain status above. Reuse the
 // registered/two-flop poison crossing and the native core path fault/reset.
 assign core_fault=poison_sync|path_fault|rc;
 assign session_ready=active&&state==IDLE&&!fault&&!br;
 assign waitrequest=write&&(state!=IDLE||br);
 wire take_write=write&&!read&&!waitrequest;
 wire [63:0] staged_epoch={staging[1],staging[0]};
 wire fifo_ready,available;wire [31:0] payload;logic [1:0] ack_pending;
 wire [31:0] send_data=send_word==8?{29'd0,command}:staging[send_word[2:0]];
 video_cdc_fifo #(.WIDTH(32)) commands(.aclr,.wrclk(clk),.rdclk(core_clk),.wrreset(br),.rdreset(cr),
  .data(send_data),.valid(state==SEND&&!bridge_fault),.ready(fifo_ready),.q(payload),.available,
  .take(!ack_pending&&!cr));
 always_comb begin
  readdata=0;
  case(address)
   0:readdata=32'h41435431; // ACT1
   1:readdata={26'd0,hold_reset,session_ready,fault,active,(state!=IDLE),1'b0};
   10:readdata={24'd0,written};
   11:readdata=completed;
   12:readdata=last_epoch[31:0];13:readdata=last_epoch[63:32];
   14:readdata={29'd0,bridge_fault,protocol_fault,fault_sync};
   default:if(address>=2&&address<=9)readdata=staging[address-2];
  endcase
 end
 always_ff @(posedge clk)begin
  if(br)begin
   state<=ASSERT_RESET;hold_reset<=1;pending_session<=0;active<=0;ever_started<=0;
   protocol_fault<=0;bridge_fault<=0;last_epoch<=0;completed<=0;written<=0;command<=0;send_word<=0;ack_before<=0;
   for(integer k=0;k<8;k++)staging[k]<=0;
  end else begin
   if(bridge_reset)bridge_fault<=1;
   case(state)
    ASSERT_RESET:if(seen_b&&(&seen_sync))begin hold_reset<=0;state<=RELEASE_RESET;end
    RELEASE_RESET:if(!seen_b&&seen_sync==0)begin
     if(pending_session)begin ack_before<=ack_sync;state<=SEND;end else state<=IDLE;
    end
    SEND:if(fifo_ready&&!bridge_fault)begin
     if(send_word==8)begin send_word<=0;state<=WAIT_ACK;end
     else send_word<=send_word+1'b1;
    end
    WAIT_ACK:if(ack_sync!=ack_before)begin
     completed<=completed+1'b1;state<=IDLE;
     if(pending_session)begin active<=1;pending_session<=0;end
    end
    IDLE:if(take_write&&!bridge_fault&&!bridge_reset)begin
     if(byteenable!=4'hf)protocol_fault<=1;
     else if(address>=2&&address<=9)begin staging[address-2]<=writedata;written[address-2]<=1;end
     else if(address!=0)protocol_fault<=1;
     else case(writedata)
      1,5:if((writedata==5&&!ALLOW_AUDIO_FIRST)||written[3:0]!=4'hf||(ever_started&&staged_epoch<=last_epoch))protocol_fault<=1;
        else begin
         command<=writedata[2:0];
         last_epoch<=staged_epoch;ever_started<=1;pending_session<=1;active<=0;protocol_fault<=0;
         written<=0;hold_reset<=1;state<=ASSERT_RESET;
        end
      2:if(!session_ready||written!=8'hff)protocol_fault<=1;
        else begin command<=3'd2;written<=0;ack_before<=ack_sync;state<=SEND;end
      3,4:if(!session_ready)protocol_fault<=1;
        else begin command<=writedata[2:0];ack_before<=ack_sync;state<=SEND;end
      default:protocol_fault<=1;
     endcase
    end
    default:;
   endcase
  end
 end
 // Start consumers sample only on start. Reuse the first two received
 // fields instead of copying another 128 bits at command publication.
 assign start_epoch=map_epoch;
 assign start_frame=map_rf;
 logic requested_mute;
 always_comb mute=requested_mute|core_fault;
 always_ff @(posedge core_clk)begin
  if(cr)begin audio_first<=0;start<=0;map_valid<=0;requested_mute<=1;ack<=0;ack_pending<=0;receive_word<=0;
   map_epoch<=0;map_rf<=0;map_field<=0;map_frame<=0;end
  else begin
   start<=0;map_valid<=0;
   if(rc)requested_mute<=1;
   if(ack_pending!=0)begin ack_pending<=ack_pending-1'b1;if(ack_pending==1)ack<=!ack;end
   else if(available)begin
    // Output map registers double as receive staging. They are meaningful
    // only on map_valid; no partial message can publish a map or start.
    if(receive_word==8)begin
     receive_word<=0;ack_pending<=3;
     case(payload[2:0])
      1,5:begin audio_first<=payload[2:0]==5;start<=1;requested_mute<=1;end
      2:map_valid<=1;
      3:requested_mute<=1;
      4:requested_mute<=0;
      default:requested_mute<=1;
     endcase
    end else begin
     receive_word<=receive_word+1'b1;
     case(receive_word[2:0])
      0:map_epoch[31:0]<=payload;1:map_epoch[63:32]<=payload;
      2:map_rf[31:0]<=payload;3:map_rf[63:32]<=payload;
      4:map_field[31:0]<=payload;5:map_field[63:32]<=payload;
      6:map_frame[31:0]<=payload;7:map_frame[63:32]<=payload;
     endcase
    end
   end
  end
 end
endmodule
