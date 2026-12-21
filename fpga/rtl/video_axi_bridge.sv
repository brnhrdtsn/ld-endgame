// Five independent ordered AXI channels; no burst splitting or ID rewriting.
// reset MUST also reset both endpoints. Controller loss never flushes FIFOs.
module video_axi_bridge(
 input wire clk,mem_clk,reset,ctrl_ready,
 output wire memory_ready,
 output logic fault,
 input wire [29:0] s_awaddr,
 input wire [7:0] s_awlen,
 input wire [2:0] s_awsize,
 input wire [1:0] s_awburst,
 input wire [6:0] s_awid,
 input wire s_awvalid,
 output wire s_awready,
 output wire [29:0] m_awaddr,
 output wire [7:0] m_awlen,
 output wire [2:0] m_awsize,
 output wire [1:0] m_awburst,
 output wire [6:0] m_awid,
 output wire m_awvalid,
 input wire m_awready,
 input wire [255:0] s_wdata,
 input wire [31:0] s_wstrb,
 input wire s_wlast,
 input wire s_wvalid,
 output wire s_wready,
 output wire [255:0] m_wdata,
 output wire [31:0] m_wstrb,
 output wire m_wlast,
 output wire m_wvalid,
 input wire m_wready,
 output wire [1:0] s_bresp,
 output wire [6:0] s_bid,
 output wire s_bvalid,
 input wire s_bready,
 input wire [1:0] m_bresp,
 input wire [6:0] m_bid,
 input wire m_bvalid,
 output wire m_bready,
 input wire [29:0] s_araddr,
 input wire [7:0] s_arlen,
 input wire [2:0] s_arsize,
 input wire [1:0] s_arburst,
 input wire [6:0] s_arid,
 input wire s_arvalid,
 output wire s_arready,
 output wire [29:0] m_araddr,
 output wire [7:0] m_arlen,
 output wire [2:0] m_arsize,
 output wire [1:0] m_arburst,
 output wire [6:0] m_arid,
 output wire m_arvalid,
 input wire m_arready,
 output wire [255:0] s_rdata,
 output wire [1:0] s_rresp,
 output wire [6:0] s_rid,
 output wire s_rlast,
 output wire s_rvalid,
 input wire s_rready,
 input wire [255:0] m_rdata,
 input wire [1:0] m_rresp,
 input wire [6:0] m_rid,
 input wire m_rlast,
 input wire m_rvalid,
 output wire m_rready
);
 wire cr,mr,not_ready;
 ipm_cdc_async_rst core_reset(.clk(clk),.arst_in(reset),.srst_out(cr));
 ipm_cdc_async_rst memory_reset(.clk(mem_clk),.arst_in(reset),.srst_out(mr));
 // Asynchronous assertion catches readiness loss even if the memory clock stops.
 ipm_cdc_async_rst ready_sync(.clk(clk),.arst_in(reset||!ctrl_ready),.srst_out(not_ready));
 logic seen_ready;
 always_ff @(posedge clk) begin
  if(cr) begin seen_ready<=0;fault<=0;end
  else begin
   if(!not_ready) seen_ready<=1;
   if(seen_ready&&not_ready) fault<=1;
  end
 end
 assign memory_ready=!cr&&!not_ready&&!fault;
 wire aw_space,aw_available;
 assign s_awready=aw_space;
 assign m_awvalid=aw_available;
 video_axi_channel #(.WIDTH(50)) aw_crossing(
  .aclr(reset),.wrclk(clk),.rdclk(mem_clk),.wrreset(cr),.rdreset(mr),.data({s_awaddr,s_awlen,s_awsize,s_awburst,s_awid}),
  .valid(s_awvalid&&!cr),.ready(aw_space),.q({m_awaddr,m_awlen,m_awsize,m_awburst,m_awid}),
  .available(aw_available),.take(m_awready&&!mr));
 wire w_space,w_available;
 assign s_wready=w_space;
 assign m_wvalid=w_available;
 // All video write masters drive full-word strobes; omit constant wstrb from CDC FIFO (-1 M20K).
 // synthesis translate_off
 always_ff @(posedge clk)
  if(!cr && s_wvalid && s_wstrb !== 32'hffffffff)
   $fatal(1,"video_axi_bridge requires full-word s_wstrb=32'hffffffff, got %h",s_wstrb);
 // synthesis translate_on
 assign m_wstrb=32'hffffffff;
 video_axi_channel #(.WIDTH(257)) w_crossing(
  .aclr(reset),.wrclk(clk),.rdclk(mem_clk),.wrreset(cr),.rdreset(mr),.data({s_wdata,s_wlast}),
  .valid(s_wvalid&&!cr),.ready(w_space),.q({m_wdata,m_wlast}),
  .available(w_available),.take(m_wready&&!mr));
 wire b_space,b_available;
 assign m_bready=b_space;
 assign s_bvalid=b_available;
 video_axi_channel #(.WIDTH(9)) b_crossing(
  .aclr(reset),.wrclk(mem_clk),.rdclk(clk),.wrreset(mr),.rdreset(cr),.data({m_bresp,m_bid}),
  .valid(m_bvalid&&!mr),.ready(b_space),.q({s_bresp,s_bid}),
  .available(b_available),.take(s_bready&&!cr));
 wire ar_space,ar_available;
 assign s_arready=ar_space;
 assign m_arvalid=ar_available;
 video_axi_channel #(.WIDTH(50)) ar_crossing(
  .aclr(reset),.wrclk(clk),.rdclk(mem_clk),.wrreset(cr),.rdreset(mr),.data({s_araddr,s_arlen,s_arsize,s_arburst,s_arid}),
  .valid(s_arvalid&&!cr),.ready(ar_space),.q({m_araddr,m_arlen,m_arsize,m_arburst,m_arid}),
  .available(ar_available),.take(m_arready&&!mr));
 wire r_space,r_available;
 assign m_rready=r_space;
 assign s_rvalid=r_available;
 video_axi_channel #(.WIDTH(266)) r_crossing(
  .aclr(reset),.wrclk(mem_clk),.rdclk(clk),.wrreset(mr),.rdreset(cr),.data({m_rdata,m_rresp,m_rid,m_rlast}),
  .valid(m_rvalid&&!mr),.ready(r_space),.q({s_rdata,s_rresp,s_rid,s_rlast}),
  .available(r_available),.take(s_rready&&!cr));
endmodule
