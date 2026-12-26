// Credit-controlled EFM -> HPS SDRAM endpoint. Same80MHz domain; one32-byte AXI write outstanding.
// Only coordinated cold reset may clear bridge_poison or abandon outstanding bus state.
module efm_dma_endpoint #(parameter logic [31:0] IDENTIFIER=32'h45464d31)(
 input wire clk,reset,stop_request,bridge_live,
 input wire [5:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output logic [31:0] csr_readdata,output wire csr_waitrequest,
 input wire in_valid,input wire [63:0] in_word,output wire in_ready,
 output logic stream_reset,output wire quiesced,output logic fault,
 output logic [3:0] fault_code,output wire running,
 output wire [31:0] awaddr,output wire [7:0] awlen,output wire [2:0] awsize,
 output wire [1:0] awburst,output wire [4:0] awid,
 output wire [3:0] awcache,awqos,output wire [2:0] awprot,
 output wire awlock,output wire [7:0] awuser,wuser,
 output wire awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,
 output wire wlast,wvalid,input wire wready,
 input wire [4:0] bid,input wire [1:0] bresp,input wire bvalid,output wire bready
);
 localparam [2:0] IDLE=0,FILL=1,SEND=2,RESPONSE=3;
 logic [2:0] state;
 logic active,stop_pending,bridge_poison,aw_pending,w_pending;
 logic [31:0] base_stage,base,produced,released;
 logic [63:0] session_stage,session;
 logic [1:0] words;
 logic [8:0] beat;
 logic [255:0] data;
 wire csr_take=csr_write&&!csr_read;
 wire start_cmd=csr_take&&csr_address==1&&csr_writedata==1&&csr_byteenable==15;
 wire stop_cmd=csr_take&&csr_address==1&&csr_writedata==2&&csr_byteenable==15;
 wire credits=(produced-released)<64;
 wire halt=stop_pending||stop_request||stop_cmd||fault;
 assign csr_waitrequest=0;
 assign running=active&&!halt&&!bridge_poison;
 // On a CSR read, csr_take is false, so stop_cmd is necessarily false.
 // Report the equivalent state without a combinational write-data -> read-data
 // path. Actual stream control still reacts to STOP on the accepting cycle.
 wire reported_running=active&&!stop_pending&&!stop_request&&!fault&&!bridge_poison;
 assign quiesced=!active&&state==IDLE&&!bridge_poison;
 assign in_ready=state==FILL&&running&&credits;
 assign awaddr=base+{12'd0,produced[5:0],beat,5'd0};
 assign awlen=0;assign awsize=5;assign awburst=1;assign awid=0;
 assign awcache=0;assign awqos=0;assign awprot=2;assign awlock=0;assign awuser=0;assign wuser=0;
 assign awvalid=state==SEND&&aw_pending&&!bridge_poison;
 assign wvalid=state==SEND&&w_pending&&!bridge_poison;
 assign wdata=data;assign wstrb=32'hffffffff;assign wlast=1;
 assign bready=state==RESPONSE&&!bridge_poison;
 always_comb begin
  case(csr_address)
   0:csr_readdata=IDENTIFIER;
   1:csr_readdata={23'd0,bridge_poison,fault_code,fault,quiesced,reported_running,active};
   2:csr_readdata=base_stage;
   3:csr_readdata=session_stage[31:0];
   4:csr_readdata=session_stage[63:32];
   5:csr_readdata=produced;
   6:csr_readdata=released;
   7:csr_readdata=32'd16384;
   8:csr_readdata=32'd64;
   9:csr_readdata=session[31:0];
   10:csr_readdata=session[63:32];
   default:csr_readdata=0;
  endcase
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=IDLE;active<=0;stop_pending<=0;bridge_poison<=0;aw_pending<=0;w_pending<=0;
   base_stage<=0;base<=0;produced<=0;released<=0;session_stage<=0;session<=0;
   words<=0;beat<=0;data<=0;stream_reset<=0;fault<=0;fault_code<=0;
  end else begin
   stream_reset<=0;
   if(stop_request||stop_cmd)stop_pending<=1;
   if(active&&!bridge_live)begin bridge_poison<=1;stop_pending<=1;fault<=1;fault_code<=7;end
   if(csr_write)begin
    if(csr_read||csr_byteenable!=15)begin fault<=1;fault_code<=4;stop_pending<=1;end
    else case(csr_address)
     1:if(!start_cmd&&!stop_cmd)begin fault<=1;fault_code<=4;stop_pending<=1;end
     2:if(quiesced)base_stage<=csr_writedata;else begin fault<=1;fault_code<=4;stop_pending<=1;end
     3:if(quiesced)session_stage[31:0]<=csr_writedata;else begin fault<=1;fault_code<=4;stop_pending<=1;end
     4:if(quiesced)session_stage[63:32]<=csr_writedata;else begin fault<=1;fault_code<=4;stop_pending<=1;end
     6:if(active&&csr_writedata>=released&&csr_writedata<=produced)released<=csr_writedata;
       else begin fault<=1;fault_code<=4;stop_pending<=1;end
     default:begin fault<=1;fault_code<=4;stop_pending<=1;end
    endcase
   end
   if(start_cmd)begin
    if(quiesced&&bridge_live&&!stop_request&&session_stage>session&&
       base_stage[13:0]==0&&base_stage<=32'hfff00000)begin
     base<=base_stage;session<=session_stage;produced<=0;released<=0;words<=0;beat<=0;
     active<=1;stop_pending<=0;fault<=0;fault_code<=0;stream_reset<=1;state<=FILL;
    end else begin fault<=1;fault_code<=4;stop_pending<=1;end
   end else if(!bridge_poison)case(state)
    IDLE:;
    FILL:begin
     if(halt)begin state<=IDLE;active<=0;words<=0;end
     else if(in_valid&&!credits)begin fault<=1;fault_code<=1;stop_pending<=1;end
     else if(in_valid&&produced==32'hffffffff)begin fault<=1;fault_code<=6;stop_pending<=1;end
     else if(in_valid&&in_ready)begin
      data[words*64+:64]<=in_word;
      if(words==3)begin words<=0;aw_pending<=1;w_pending<=1;state<=SEND;end
      else words<=words+1'b1;
     end
    end
    SEND:begin
     if(awvalid&&awready)aw_pending<=0;
     if(wvalid&&wready)w_pending<=0;
     if((!aw_pending||awready)&&(!w_pending||wready))state<=RESPONSE;
    end
    RESPONSE:if(bvalid&&bready)begin
     if(bid!=0)begin fault<=1;fault_code<=3;stop_pending<=1;state<=IDLE;active<=0;end
     else if(bresp!=0)begin fault<=1;fault_code<=2;stop_pending<=1;state<=IDLE;active<=0;end
     else if(halt)begin state<=IDLE;active<=0;end
     else begin
      if(beat==511)begin beat<=0;produced<=produced+1'b1;end
      else beat<=beat+1'b1;
      state<=FILL;
     end
    end
    default:begin fault<=1;fault_code<=5;stop_pending<=1;end
   endcase
  end
 end
endmodule
