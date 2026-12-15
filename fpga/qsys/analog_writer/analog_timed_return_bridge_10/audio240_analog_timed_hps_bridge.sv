// Build-only physical MPFE adapter; startup/isolation still requires qualification.
module analog_timed_return_bridge #(parameter bit PROBE_ENABLE=0,parameter bit EFM_MODE=0,RUNTIME_MODE=0)(
 input wire [258:0] probe_snapshot,output wire [63:0] probe_cycles,
 output wire [63:0] observer_epoch,output wire observer_active,observer_reset,
 input wire fast_clk,clk,core_clk,pixel_clk,reset,bridge_reset,warm_request_n,replay_ack_n,
 output logic warm_ack_n,output wire replay_request_n,
 input wire rf_valid,rf_good,rf_last,rf_break,input wire [9:0] rf_sample,
 input wire video_done,edge_valid,edge_good,edge_locked,input wire [63:0] edge_rf,input wire [7:0] edge_phase,
 input wire field_valid,field_good,input wire [63:0] field_rf,
 input wire signal_lost,display_idle,display_start,hdmi_de,display_parity,input wire [63:0] display_rf,
 input wire [5:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,output wire csr_waitrequest,
 output wire fault,quiesced,front_ready,output wire [3:0] fault_code,
 output wire [31:0] araddr,output wire [7:0] arlen,aruser,
 output wire [2:0] arsize,arprot,output wire [1:0] arburst,
 output wire [4:0] arid,output wire [3:0] arcache,arqos,
 output wire arlock,arvalid,input wire arready,
 input wire [255:0] rdata,input wire [4:0] rid,input wire [1:0] rresp,
 input wire rlast,rvalid,output wire rready,
 output wire [31:0] awaddr,output wire [7:0] awlen,output wire [2:0] awsize,
 output wire [1:0] awburst,output wire [4:0] awid,
 output wire [3:0] awcache,awqos,output wire [2:0] awprot,
 output wire awlock,output wire [7:0] awuser,wuser,
 output wire awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,
 output wire wlast,wvalid,input wire wready,
 input wire [4:0] bid,input wire [1:0] bresp,input wire bvalid,output wire bready
);
 assign araddr=0;assign arlen=0;assign aruser=0;assign arsize=5;assign arprot=2;
 assign arburst=1;assign arid=0;assign arcache=0;assign arqos=0;
 assign arlock=0;assign arvalid=0;assign rready=1;
 logic read_observation;wire [31:0] writer_data;
 always_ff @(posedge clk)if(reset)read_observation<=0;
 else read_observation<=^{rdata,rid,rresp,rlast,rvalid,arready};
 assign csr_readdata=csr_address==11?{31'd0,read_observation}:writer_data;
 analog_rf_timed_hps_writer #(.PROBE_ENABLE(PROBE_ENABLE),.EFM_MODE(EFM_MODE),.RUNTIME_MODE(RUNTIME_MODE)) analog_writer(.csr_readdata(writer_data),.*);
endmodule
