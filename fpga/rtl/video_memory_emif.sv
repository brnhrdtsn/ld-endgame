// Complete simulation-first field ownership / AXI / cached raster connection.
// ADC/EMIF clocks and physical controller integration remain external.
module video_memory_emif #(
 parameter bit BOB=0,
 parameter integer PX_BITS=8,
 parameter bit YCBCR10=0,
 parameter bit DIRECT_480=0,
 parameter bit PAL_MODE=(ROWS > 240),
 parameter integer WIDTH=752,ROWS=240,H_ACTIVE=640,H_FRONT=16,H_SYNC=96,H_BACK=48,
 parameter integer V_FRONT=10,V_SYNC=2,V_BACK=33,STALE_FRAMES=3
)(
 input logic clk,pixel_clk,mem_clk,reset,ctrl_ready,source_restart,
 input wire rf_taken, input wire [31:0] rf_index,
 input logic start_valid,input logic [63:0] start_field,input logic start_parity,
 input logic pixel_valid,input logic [9:0] pixel_x,input logic [8:0] pixel_row,
 input logic [1+3*PX_BITS:0] pixel_data,input logic end_valid,
 output logic [23:0] out_rgb,output logic out_de,out_hsync_n,out_vsync_n,out_good,out_colour_good,
 output logic out_frame_start,out_parity,output logic [63:0] out_field,output logic [10:0] out_x,out_y,
 output wire [127:0] video_core_diagnostic,
 output logic [31:0] fields_dropped,row_underflows,frames_repeated,
 output logic signal_lost,event_overflow,fault,
 output logic [29:0] m_awaddr,output logic [7:0] m_awlen,output wire [2:0] m_awsize,
 output wire [1:0] m_awburst,output wire [6:0] m_awid,output logic m_awvalid,input logic m_awready,
 output logic [255:0] m_wdata,output wire [31:0] m_wstrb,output logic m_wlast,m_wvalid,input logic m_wready,
 input logic [1:0] m_bresp,input logic [6:0] m_bid,input logic m_bvalid,output logic m_bready,
 output logic [29:0] m_araddr,output logic [7:0] m_arlen,output wire [2:0] m_arsize,
 output wire [1:0] m_arburst,output wire [6:0] m_arid,output logic m_arvalid,input logic m_arready,
 input logic [255:0] m_rdata,input logic [1:0] m_rresp,input logic [6:0] m_rid,input logic m_rlast,m_rvalid,output logic m_rready
, output wire drain_idle
,
output wire comb_memory_ready,
input wire [29:0] comb_awaddr,
input wire [7:0] comb_awlen,
input wire [2:0] comb_awsize,
input wire [1:0] comb_awburst,
input wire [6:0] comb_awid,
input wire comb_awvalid,
output wire comb_awready,
input wire [255:0] comb_wdata,
input wire [31:0] comb_wstrb,
input wire comb_wlast,
input wire comb_wvalid,
output wire comb_wready,
output wire [1:0] comb_bresp,
output wire [6:0] comb_bid,
output wire comb_bvalid,
input wire comb_bready,
input wire [29:0] comb_araddr,
input wire [7:0] comb_arlen,
input wire [2:0] comb_arsize,
input wire [1:0] comb_arburst,
input wire [6:0] comb_arid,
input wire comb_arvalid,
output wire comb_arready,
output wire [255:0] comb_rdata,
output wire [1:0] comb_rresp,
output wire [6:0] comb_rid,
output wire comb_rlast,
output wire comb_rvalid,
input wire comb_rready,
input wire deint_clear = 1'b0,
output wire [23:0] deint_status,
input wire [8:0] zoom_ctrl = 9'd60,
output wire [8:0] zoom_applied,
output wire scan_480i_pixel,
output wire sd_576_pixel
);
wire d_video;

 wire memory_ready,bridge_fault,video_fault;
 assign fault=bridge_fault||video_fault;
 wire [29:0] awaddr;
 wire [7:0] awlen;
 wire [2:0] awsize;
 wire [1:0] awburst;
 wire [6:0] awid;
 wire awvalid;
 wire awready;
 wire [255:0] wdata;
 wire [31:0] wstrb;
 wire wlast;
 wire wvalid;
 wire wready;
 wire [1:0] bresp;
 wire [6:0] bid;
 wire bvalid;
 wire bready;
 wire [29:0] araddr;
 wire [7:0] arlen;
 wire [2:0] arsize;
 wire [1:0] arburst;
 wire [6:0] arid;
 wire arvalid;
 wire arready;
 wire [255:0] rdata;
 wire [1:0] rresp;
 wire [6:0] rid;
 wire rlast;
 wire rvalid;
 wire rready;
wire [29:0] display_awaddr;
wire [7:0] display_awlen;
wire [2:0] display_awsize;
wire [1:0] display_awburst;
wire [6:0] display_awid;
wire display_awvalid;
wire display_awready;
wire [255:0] display_wdata;
wire [31:0] display_wstrb;
wire display_wlast;
wire display_wvalid;
wire display_wready;
wire [1:0] display_bresp;
wire [6:0] display_bid;
wire display_bvalid;
wire display_bready;
wire [29:0] display_araddr;
wire [7:0] display_arlen;
wire [2:0] display_arsize;
wire [1:0] display_arburst;
wire [6:0] display_arid;
wire display_arvalid;
wire display_arready;
wire [255:0] display_rdata;
wire [1:0] display_rresp;
wire [6:0] display_rid;
wire display_rlast;
wire display_rvalid;
wire display_rready;
 assign comb_memory_ready=memory_ready;
 neural_memory_output #(.BOB(BOB),.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE),.WIDTH(WIDTH),.ROWS(ROWS),.H_ACTIVE(H_ACTIVE),.H_FRONT(H_FRONT),.H_SYNC(H_SYNC),.H_BACK(H_BACK),.V_FRONT(V_FRONT),.V_SYNC(V_SYNC),.V_BACK(V_BACK),.STALE_FRAMES(STALE_FRAMES)) video(.drain_idle(d_video),.fault(video_fault),.awaddr(display_awaddr),.awlen(display_awlen),.awsize(display_awsize),.awburst(display_awburst),.awid(display_awid),.awvalid(display_awvalid),.awready(display_awready),.wdata(display_wdata),.wstrb(display_wstrb),.wlast(display_wlast),.wvalid(display_wvalid),.wready(display_wready),.bresp(display_bresp),.bid(display_bid),.bvalid(display_bvalid),.bready(display_bready),.araddr(display_araddr),.arlen(display_arlen),.arsize(display_arsize),.arburst(display_arburst),.arid(display_arid),.arvalid(display_arvalid),.arready(display_arready),.rdata(display_rdata),.rresp(display_rresp),.rid(display_rid),.rlast(display_rlast),.rvalid(display_rvalid),.rready(display_rready),.*);
 rf_replay_axi_mux comb_mux(.clk,.reset(cr),.v_awaddr(display_awaddr),.v_awlen(display_awlen),.v_awsize(display_awsize),.v_awburst(display_awburst),.v_awid(display_awid),.v_awvalid(display_awvalid),.v_awready(display_awready),.v_wdata(display_wdata),.v_wstrb(display_wstrb),.v_wlast(display_wlast),.v_wvalid(display_wvalid),.v_wready(display_wready),.v_bresp(display_bresp),.v_bid(display_bid),.v_bvalid(display_bvalid),.v_bready(display_bready),.v_araddr(display_araddr),.v_arlen(display_arlen),.v_arsize(display_arsize),.v_arburst(display_arburst),.v_arid(display_arid),.v_arvalid(display_arvalid),.v_arready(display_arready),.v_rdata(display_rdata),.v_rresp(display_rresp),.v_rid(display_rid),.v_rlast(display_rlast),.v_rvalid(display_rvalid),.v_rready(display_rready),.p_awaddr(comb_awaddr),.p_awlen(comb_awlen),.p_awsize(comb_awsize),.p_awburst(comb_awburst),.p_awid(comb_awid),.p_awvalid(comb_awvalid),.p_awready(comb_awready),.p_wdata(comb_wdata),.p_wstrb(comb_wstrb),.p_wlast(comb_wlast),.p_wvalid(comb_wvalid),.p_wready(comb_wready),.p_bresp(comb_bresp),.p_bid(comb_bid),.p_bvalid(comb_bvalid),.p_bready(comb_bready),.p_araddr(comb_araddr),.p_arlen(comb_arlen),.p_arsize(comb_arsize),.p_arburst(comb_arburst),.p_arid(comb_arid),.p_arvalid(comb_arvalid),.p_arready(comb_arready),.p_rdata(comb_rdata),.p_rresp(comb_rresp),.p_rid(comb_rid),.p_rlast(comb_rlast),.p_rvalid(comb_rvalid),.p_rready(comb_rready),.m_awaddr(awaddr),.m_awlen(awlen),.m_awsize(awsize),.m_awburst(awburst),.m_awid(awid),.m_awvalid(awvalid),.m_awready(awready),.m_wdata(wdata),.m_wstrb(wstrb),.m_wlast(wlast),.m_wvalid(wvalid),.m_wready(wready),.m_bresp(bresp),.m_bid(bid),.m_bvalid(bvalid),.m_bready(bready),.m_araddr(araddr),.m_arlen(arlen),.m_arsize(arsize),.m_arburst(arburst),.m_arid(arid),.m_arvalid(arvalid),.m_arready(arready),.m_rdata(rdata),.m_rresp(rresp),.m_rid(rid),.m_rlast(rlast),.m_rvalid(rvalid),.m_rready(rready));
 wire cr;ipm_cdc_async_rst comb_mux_reset(.clk,.arst_in(reset),.srst_out(cr));
 video_axi_bridge bridge(.fault(bridge_fault),.s_awaddr(awaddr),.m_awaddr(m_awaddr),.s_awlen(awlen),.m_awlen(m_awlen),.s_awsize(awsize),.m_awsize(m_awsize),.s_awburst(awburst),.m_awburst(m_awburst),.s_awid(awid),.m_awid(m_awid),.s_awvalid(awvalid),.m_awvalid(m_awvalid),.s_awready(awready),.m_awready(m_awready),.s_wdata(wdata),.m_wdata(m_wdata),.s_wstrb(wstrb),.m_wstrb(m_wstrb),.s_wlast(wlast),.m_wlast(m_wlast),.s_wvalid(wvalid),.m_wvalid(m_wvalid),.s_wready(wready),.m_wready(m_wready),.s_bresp(bresp),.m_bresp(m_bresp),.s_bid(bid),.m_bid(m_bid),.s_bvalid(bvalid),.m_bvalid(m_bvalid),.s_bready(bready),.m_bready(m_bready),.s_araddr(araddr),.m_araddr(m_araddr),.s_arlen(arlen),.m_arlen(m_arlen),.s_arsize(arsize),.m_arsize(m_arsize),.s_arburst(arburst),.m_arburst(m_arburst),.s_arid(arid),.m_arid(m_arid),.s_arvalid(arvalid),.m_arvalid(m_arvalid),.s_arready(arready),.m_arready(m_arready),.s_rdata(rdata),.m_rdata(m_rdata),.s_rresp(rresp),.m_rresp(m_rresp),.s_rid(rid),.m_rid(m_rid),.s_rlast(rlast),.m_rlast(m_rlast),.s_rvalid(rvalid),.m_rvalid(m_rvalid),.s_rready(rready),.m_rready(m_rready),.*);
assign drain_idle=d_video&&!fault;
endmodule
