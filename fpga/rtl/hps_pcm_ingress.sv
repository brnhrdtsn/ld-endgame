// Isolated two-bank PCM mailbox. No physical HPS/HDMI binding yet.
// CSR writes are accepted when !waitrequest; full-byte writes only.
// STOP drains committed banks; protocol/bridge faults require coordinated cold reset.
module hps_pcm_ingress(
 input wire clk,core_clk,aclr,bridge_reset,
 input wire [3:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output logic [31:0] csr_readdata,output wire csr_waitrequest,
 output wire pcm_valid,input wire pcm_ready,
 output wire [63:0] pcm_epoch,pcm_frame,
 output wire signed [15:0] pcm_left,pcm_right,output wire [1:0] pcm_good,
 output wire fault,ready,active
);
 wire bus_reset,core_reset;
 reset_sync bus_release(.clk,.async_reset(aclr),.reset(bus_reset));
 reset_sync core_release(.clk(core_clk),.async_reset(aclr),.reset(core_reset));
 logic [1:0] request,ack;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] req_meta,req_sync,ack_meta,ack_sync;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic reset_meta,reset_sync_bus,poison_meta,poison_sync;
 logic poison,running,stopping,ever_started,write_bank,read_bank;
 logic [63:0] configured_epoch,configured_frame,last_epoch,expected_frame;
 logic [31:0] expected_sequence;
 logic header_mismatch;
 logic [8:0] header_frames,written;
 logic [3:0] header_words;
 logic half_record;logic [31:0] sample_hold;
 wire owned=request[write_bank]!=ack_sync[write_bank];
 wire all_free=request==ack_sync;
 wire bus_available=!bus_reset&&!reset_sync_bus;
 assign ready=bus_available&&!poison&&!stopping;
 assign active=running||stopping;
 assign fault=poison;
 // Do not stall STOP/status behind a full bank. Payload/header writes alone wait.
 wire payload_address=csr_address==6||csr_address==7||csr_address==8;
 assign csr_waitrequest=csr_write&&payload_address&&owned&&running&&!poison;
 wire write_take=csr_write&&!csr_read&&!csr_waitrequest&&!bus_reset;
 wire full_write=csr_byteenable==4'hf;
 wire command=write_take&&full_write&&csr_address==0;
 wire commit=command&&csr_writedata==4;
 wire commit_ok=running&&!stopping&&!poison&&!owned&&header_words==8&&!half_record&&
  written==header_frames&&header_frames!=0&&!header_mismatch&&
  expected_sequence!=32'hffffffff&&expected_frame<=64'hffffffffffffffff-{55'd0,header_frames};
 logic [9:0] ram_write_address,ram_read_address;
 logic [33:0] ram_write_data;wire [33:0] ram_q;logic ram_write;
 always_comb begin
  ram_write=0;ram_write_address=0;ram_write_data=0;
  if(write_take&&full_write&&running&&!stopping&&!poison&&!owned)begin
   if(csr_address==6&&header_words<8&&!half_record&&written==0)begin
    ram_write=1;ram_write_address={write_bank,9'd0}+10'(header_words);ram_write_data={2'b00,csr_writedata};
   end
   if(csr_address==8&&header_words==8&&half_record&&written<header_frames&&csr_writedata[31:2]==0)begin
    ram_write=1;ram_write_address={write_bank,9'd8}+10'(written);ram_write_data={csr_writedata[1:0],sample_hold};
   end
  end
 end
 altsyncram #(.operation_mode("DUAL_PORT"),.ram_block_type("M20K"),.intended_device_family("Agilex 5"),
  .width_a(34),.widthad_a(10),.numwords_a(1024),.width_b(34),.widthad_b(10),.numwords_b(1024),
  .width_byteena_a(1),.width_byteena_b(1),.address_reg_b("CLOCK1"),.outdata_reg_b("UNREGISTERED"),
  .read_during_write_mode_mixed_ports("DONT_CARE"),.power_up_uninitialized("TRUE")) banks(
  .clock0(clk),.clock1(core_clk),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
  .aclr0(1'b0),.aclr1(1'b0),.address_a(ram_write_address),.address_b(ram_read_address),
  .addressstall_a(1'b0),.addressstall_b(1'b0),.data_a(ram_write_data),.data_b(34'd0),
  .wren_a(ram_write),.wren_b(1'b0),.rden_a(1'b1),.rden_b(1'b1),.byteena_a(1'b1),.byteena_b(1'b1),
  .q_a(),.q_b(ram_q),.eccstatus());
 always_ff @(posedge clk or posedge bus_reset)begin
  if(bus_reset)begin ack_meta<=0;ack_sync<=0;reset_meta<=1;reset_sync_bus<=1;end
  else begin ack_meta<=ack;ack_sync<=ack_meta;reset_meta<=core_reset;reset_sync_bus<=reset_meta;end
 end
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin req_meta<=0;req_sync<=0;poison_meta<=0;poison_sync<=0;end
  else begin req_meta<=request;req_sync<=req_meta;poison_meta<=poison;poison_sync<=poison_meta;end
 end
 always_comb begin
  csr_readdata=0;
  case(csr_address)
   0:csr_readdata=32'h50434d31;
   1:csr_readdata={23'd0,half_record,owned,all_free,stopping,running,poison,ready,2'd0};
   2:csr_readdata=configured_epoch[31:0];3:csr_readdata=configured_epoch[63:32];
   4:csr_readdata=configured_frame[31:0];5:csr_readdata=configured_frame[63:32];
   9:csr_readdata=expected_sequence;
   10:csr_readdata={10'd0,header_words,header_frames,written};
   default:;
  endcase
 end
 always_ff @(posedge clk)begin
  if(bus_reset)begin
   poison<=0;running<=0;stopping<=0;ever_started<=0;write_bank<=0;request<=0;
   configured_epoch<=0;configured_frame<=0;last_epoch<=0;expected_frame<=0;expected_sequence<=0;
   header_mismatch<=0;header_frames<=0;header_words<=0;written<=0;half_record<=0;sample_hold<=0;
  end else begin
   if(bridge_reset)begin poison<=1;running<=0;end
   if(stopping&&all_free)stopping<=0;
   if(write_take&&!poison&&!bridge_reset)begin
    if(!full_write||!bus_available)poison<=1;
    else if(csr_address>=2&&csr_address<=5)begin
     if(active)poison<=1;
     else case(csr_address)
      2:configured_epoch[31:0]<=csr_writedata;3:configured_epoch[63:32]<=csr_writedata;
      4:configured_frame[31:0]<=csr_writedata;5:configured_frame[63:32]<=csr_writedata;
     endcase
    end else if(csr_address==0)begin
     case(csr_writedata)
      1:if(active||!all_free||(ever_started&&configured_epoch<=last_epoch))poison<=1;
        else begin running<=1;ever_started<=1;last_epoch<=configured_epoch;expected_frame<=configured_frame;expected_sequence<=0;header_mismatch<=0;header_words<=0;written<=0;half_record<=0;end
      2:begin running<=0;stopping<=1;header_mismatch<=0;header_words<=0;written<=0;half_record<=0;end
      4:if(!commit_ok)poison<=1;
        else begin request[write_bank]<=!request[write_bank];write_bank<=!write_bank;
         expected_frame<=expected_frame+{55'd0,header_frames};expected_sequence<=expected_sequence+1'b1;
         header_mismatch<=0;header_words<=0;written<=0;half_record<=0;end
      8:if(!running||owned)poison<=1;else begin header_mismatch<=0;header_words<=0;written<=0;half_record<=0;end
      default:poison<=1;
     endcase
    end else if(csr_address==6)begin
     if(!running||stopping||owned||header_words>=8||written!=0||half_record)poison<=1;
     else begin
      header_words<=header_words+1'b1;
      case(header_words)
       0:if(csr_writedata!=last_epoch[31:0])header_mismatch<=1;
       1:if(csr_writedata!=last_epoch[63:32])header_mismatch<=1;
       2:if(csr_writedata!=expected_frame[31:0])header_mismatch<=1;
       3:if(csr_writedata!=expected_frame[63:32])header_mismatch<=1;
       4:if(csr_writedata!=expected_sequence)header_mismatch<=1;
       5:begin header_frames<=csr_writedata[8:0];if(csr_writedata==0||csr_writedata>256)poison<=1;end
       6,7:if(csr_writedata!=0)poison<=1;
       default:poison<=1;
      endcase
     end
    end else if(csr_address==7)begin
     if(!running||stopping||owned||header_words!=8||half_record||written>=header_frames)poison<=1;
     else begin sample_hold<=csr_writedata;half_record<=1;end
    end else if(csr_address==8)begin
     if(!running||stopping||owned||header_words!=8||!half_record||written>=header_frames||csr_writedata[31:2]!=0)poison<=1;
     else begin half_record<=0;written<=written+1'b1;end
    end else poison<=1;
   end
  end
 end
 typedef enum logic [3:0] {IDLE,H0,H1,H2,H3,H4,H5,READ_SAMPLE,CAPTURE,SEND_SAMPLE} state_t;
 state_t state;
 logic [63:0] out_epoch,out_frame;
 logic [8:0] remaining,read_index;
 logic [33:0] output_data;
 assign pcm_valid=state==SEND_SAMPLE&&!core_reset&&!poison_sync;
 assign pcm_epoch=out_epoch;assign pcm_frame=out_frame;
 assign pcm_left=output_data[15:0];assign pcm_right=output_data[31:16];assign pcm_good=output_data[33:32];
 always_comb begin
  ram_read_address={read_bank,9'd0};
  case(state)
   H1:ram_read_address=ram_read_address+1;
   H2:ram_read_address=ram_read_address+2;
   H3:ram_read_address=ram_read_address+3;
   H4:ram_read_address=ram_read_address+5;
   READ_SAMPLE,CAPTURE,SEND_SAMPLE:ram_read_address=ram_read_address+10'd8+10'(read_index);
   default:;
  endcase
 end
 always_ff @(posedge core_clk)begin
  if(core_reset)begin state<=IDLE;ack<=0;read_bank<=0;out_epoch<=0;out_frame<=0;remaining<=0;read_index<=0;output_data<=0;end
  else if(!poison_sync)case(state)
   IDLE:if(req_sync[read_bank]!=ack[read_bank])state<=H0;
   H0:state<=H1;
   H1:begin out_epoch[31:0]<=ram_q[31:0];state<=H2;end
   H2:begin out_epoch[63:32]<=ram_q[31:0];state<=H3;end
   H3:begin out_frame[31:0]<=ram_q[31:0];state<=H4;end
   H4:begin out_frame[63:32]<=ram_q[31:0];state<=H5;end
   H5:begin remaining<=ram_q[8:0];read_index<=0;state<=READ_SAMPLE;end
   READ_SAMPLE:state<=CAPTURE;
   CAPTURE:begin output_data<=ram_q;state<=SEND_SAMPLE;end
   SEND_SAMPLE:if(pcm_ready)begin
    if(remaining==1)begin ack[read_bank]<=req_sync[read_bank];read_bank<=!read_bank;state<=IDLE;end
    else begin remaining<=remaining-1'b1;read_index<=read_index+1'b1;out_frame<=out_frame+1'b1;state<=READ_SAMPLE;end
   end
   default:state<=IDLE;
  endcase
 end
endmodule
