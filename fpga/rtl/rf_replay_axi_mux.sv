// Diagnostic two-master AXI arbiter, independent read/write ownership.
// No ID rewriting; only one outstanding transaction in each direction.
// Selection is latched before VALID, so stalls cannot change a request.
// Round robin at B/RLAST completion prevents starvation. Cold reset only.
module rf_replay_axi_mux(
 input wire clk,reset,
 input wire [29:0] v_awaddr,
 input wire [7:0] v_awlen,
 input wire [2:0] v_awsize,
 input wire [1:0] v_awburst,
 input wire [6:0] v_awid,
 input wire v_awvalid,
 input wire [255:0] v_wdata,
 input wire [31:0] v_wstrb,
 input wire v_wlast,
 input wire v_wvalid,
 input wire v_bready,
 input wire [29:0] v_araddr,
 input wire [7:0] v_arlen,
 input wire [2:0] v_arsize,
 input wire [1:0] v_arburst,
 input wire [6:0] v_arid,
 input wire v_arvalid,
 input wire v_rready,
 output wire v_awready,
 output wire v_wready,
 output wire [1:0] v_bresp,
 output wire [6:0] v_bid,
 output wire v_bvalid,
 output wire v_arready,
 output wire [255:0] v_rdata,
 output wire [1:0] v_rresp,
 output wire [6:0] v_rid,
 output wire v_rlast,
 output wire v_rvalid,
 input wire [29:0] p_awaddr,
 input wire [7:0] p_awlen,
 input wire [2:0] p_awsize,
 input wire [1:0] p_awburst,
 input wire [6:0] p_awid,
 input wire p_awvalid,
 input wire [255:0] p_wdata,
 input wire [31:0] p_wstrb,
 input wire p_wlast,
 input wire p_wvalid,
 input wire p_bready,
 input wire [29:0] p_araddr,
 input wire [7:0] p_arlen,
 input wire [2:0] p_arsize,
 input wire [1:0] p_arburst,
 input wire [6:0] p_arid,
 input wire p_arvalid,
 input wire p_rready,
 output wire p_awready,
 output wire p_wready,
 output wire [1:0] p_bresp,
 output wire [6:0] p_bid,
 output wire p_bvalid,
 output wire p_arready,
 output wire [255:0] p_rdata,
 output wire [1:0] p_rresp,
 output wire [6:0] p_rid,
 output wire p_rlast,
 output wire p_rvalid,
 output wire [29:0] m_awaddr,
 output wire [7:0] m_awlen,
 output wire [2:0] m_awsize,
 output wire [1:0] m_awburst,
 output wire [6:0] m_awid,
 output wire m_awvalid,
 output wire [255:0] m_wdata,
 output wire [31:0] m_wstrb,
 output wire m_wlast,
 output wire m_wvalid,
 output wire m_bready,
 output wire [29:0] m_araddr,
 output wire [7:0] m_arlen,
 output wire [2:0] m_arsize,
 output wire [1:0] m_arburst,
 output wire [6:0] m_arid,
 output wire m_arvalid,
 output wire m_rready,
 input wire m_awready,
 input wire m_wready,
 input wire [1:0] m_bresp,
 input wire [6:0] m_bid,
 input wire m_bvalid,
 input wire m_arready,
 input wire [255:0] m_rdata,
 input wire [1:0] m_rresp,
 input wire [6:0] m_rid,
 input wire m_rlast,
 input wire m_rvalid
);
 logic wb,wo,wp,rb,ro,rp;
 logic aw_sent,w_sent,ar_sent;
 always_ff @(posedge clk) begin
  if(reset) begin wb<=0;wo<=0;wp<=0;rb<=0;ro<=0;rp<=0;aw_sent<=0;w_sent<=0;ar_sent<=0;end
  else begin
   if(!wb&&(v_awvalid||p_awvalid)) begin
    wb<=1;wo<=p_awvalid&&(!v_awvalid||wp);aw_sent<=0;w_sent<=0;
   end
   if(m_awvalid&&m_awready) aw_sent<=1;
   if(m_wvalid&&m_wready&&m_wlast) w_sent<=1;
   if(m_bvalid&&m_bready) begin wb<=0;wp<=!wo;end
   if(!rb&&(v_arvalid||p_arvalid)) begin
    rb<=1;ro<=p_arvalid&&(!v_arvalid||rp);ar_sent<=0;
   end
   if(m_arvalid&&m_arready) ar_sent<=1;
   if(m_rvalid&&m_rready&&m_rlast) begin rb<=0;rp<=!ro;end
  end
 end
 assign m_awaddr=(wo?p_awaddr:v_awaddr);
 assign m_awlen=(wo?p_awlen:v_awlen);
 assign m_awsize=(wo?p_awsize:v_awsize);
 assign m_awburst=(wo?p_awburst:v_awburst);
 assign m_awid=(wo?p_awid:v_awid);
 assign m_awvalid=(wb&&!aw_sent)&&(wo?p_awvalid:v_awvalid);
 assign m_wdata=(wo?p_wdata:v_wdata);
 assign m_wstrb=(wo?p_wstrb:v_wstrb);
 assign m_wlast=(wo?p_wlast:v_wlast);
 assign m_wvalid=(wb&&!w_sent)&&(wo?p_wvalid:v_wvalid);
 assign m_bready=(wb&&aw_sent&&w_sent)&&(wo?p_bready:v_bready);
 assign m_araddr=(ro?p_araddr:v_araddr);
 assign m_arlen=(ro?p_arlen:v_arlen);
 assign m_arsize=(ro?p_arsize:v_arsize);
 assign m_arburst=(ro?p_arburst:v_arburst);
 assign m_arid=(ro?p_arid:v_arid);
 assign m_arvalid=(rb&&!ar_sent)&&(ro?p_arvalid:v_arvalid);
 assign m_rready=(rb&&ar_sent)&&(ro?p_rready:v_rready);
 assign v_awready=(wb&&!wo&&!aw_sent)&&m_awready;
 assign v_wready=(wb&&!wo&&!w_sent)&&m_wready;
 assign v_bresp=m_bresp;
 assign v_bid=m_bid;
 assign v_bvalid=(wb&&!wo&&aw_sent&&w_sent)&&m_bvalid;
 assign v_arready=(rb&&!ro&&!ar_sent)&&m_arready;
 assign v_rdata=m_rdata;
 assign v_rresp=m_rresp;
 assign v_rid=m_rid;
 assign v_rlast=m_rlast;
 assign v_rvalid=(rb&&!ro&&ar_sent)&&m_rvalid;
 assign p_awready=(wb&&wo&&!aw_sent)&&m_awready;
 assign p_wready=(wb&&wo&&!w_sent)&&m_wready;
 assign p_bresp=m_bresp;
 assign p_bid=m_bid;
 assign p_bvalid=(wb&&wo&&aw_sent&&w_sent)&&m_bvalid;
 assign p_arready=(rb&&ro&&!ar_sent)&&m_arready;
 assign p_rdata=m_rdata;
 assign p_rresp=m_rresp;
 assign p_rid=m_rid;
 assign p_rlast=m_rlast;
 assign p_rvalid=(rb&&ro&&ar_sent)&&m_rvalid;
endmodule
