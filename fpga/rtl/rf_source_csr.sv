// Optional word31 on the existing ACT1/PCM1 aperture. No HPS IP regeneration.
// ASR1 read signature 0xADC1, writes 0xADC10000|mode. Unused legacy word31
// returns zero, so software must discover this capability before writing it.
// Each nonzero owner must pass through acknowledged OFF. Thus every crossing
// changes at most one of the two independently synchronized request bits.
module rf_source_csr(
 input wire bus_clk,bus_reset,core_clk,core_reset,
 input wire read,write,input wire [31:0] writedata,input wire [3:0] byteenable,
 output wire [31:0] readdata,
 output wire [1:0] requested,input wire [1:0] selected,
 input wire busy,fault
);
 logic [1:0] request;
 logic invalid;logic [4:0] settle;
 wire [1:0] selected_sync;wire busy_sync,fault_sync;
 logic core_busy,core_fault;
 always_ff @(posedge core_clk)begin core_busy<=busy||core_reset;core_fault<=fault;end
 for(genvar i=0;i<2;i++)begin: bits_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) req(.clk(core_clk),.async_in(request[i]),.sync_out(requested[i]));
  ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) ack(.clk(bus_clk),.async_in(selected[i]),.sync_out(selected_sync[i]));
 end
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(1)) bc(.clk(bus_clk),.async_in(core_busy),.sync_out(busy_sync));
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) fc(.clk(bus_clk),.async_in(core_fault),.sync_out(fault_sync));
 wire pending=settle!=0||busy_sync||selected_sync!=request;
 assign readdata={16'hADC1,8'd0,invalid,fault_sync,pending,1'b0,selected_sync,request};
 wire command=write&&!read&&byteenable==15&&writedata[31:2]==30'(32'hADC10000>>2)&&writedata[1:0]!=3;
 always_ff @(posedge bus_clk)begin
  if(bus_reset)begin request<=0;invalid<=0;settle<=16;end
  else begin
   if(settle!=0)settle<=settle-1'b1;
   if(write)begin
    // OFF remains available after a decoder overrun or an interrupted command.
    if(!command||(writedata[1:0]!=0&&(pending||request!=0)))invalid<=1;
    else begin request<=writedata[1:0];settle<=16;invalid<=0;end
   end
  end
 end
endmodule
