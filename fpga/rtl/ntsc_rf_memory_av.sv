// Isolated complete RF-to-AXI-field-store/raster pipeline. Physical PHY/HDMI external.

module ntsc_rf_memory_av #(parameter bit NATIVE_SD=0,BOB=0,RESTARTABLE=0,parameter integer STALE_FRAMES=3,

 parameter bit FM_REPAIR=0, ENABLE_DNR=0, DIRECT_480=0, PAL_MODE=0,
 parameter integer PAL_COMB_MODE=0,

 parameter logic [36:0] RF_POWER_MIN=37'd6028210)(
 input wire sync_fast_clk,

 input logic clk,pixel_clk,mem_clk,reset,ctrl_ready,

 input wire decoder_restart=1'b0,

 input logic setup_75,input logic [1:0] mode,
 input logic [1:0] dnr_y_mode=2'd0,dnr_c_mode=2'd0,dehalo_mode=2'd0,cti_mode=2'd0,
 input logic rf_mtf_mode=1'b0,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 input logic [8:0] p2_ctrl_bus=9'd0,
 output logic [1:0] dnr_y_applied,dnr_c_applied,dehalo_applied,cti_applied,
 output logic rf_mtf_applied,
 output wire [137:0] rf_eq_tel_bus,
 output wire [47:0] p2_tel_bus,
 output logic ire0_applied,

 input logic in_valid,output logic in_ready,input logic in_good,

 input logic [9:0] in_sample,input logic [63:0] in_index,

 output logic line_rejected,line_dropped,meta_aborted,protocol_error,

 // {discontinuity, fault, rejected intervals[31:0], repaired intervals[31:0]}.

 output wire [65:0] fm_repair_diagnostic,

 output logic [31:0] dropped_intervals,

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

,

 output wire [141:0] audio_sync_bus,
 output wire [165:0] vbi_bus,
 input  wire        cc_pop = 1'b0,
 output wire [23:0] cc_word,
 output wire [23:0] wss_word,
 output wire [23:0] ped_word,
 output wire [23:0] do_word,
 input  logic [1:0] doc_mode = 2'd1,
 output wire [23:0] doc_temp_word,
 output wire [23:0] doc_spat_word,

 input wire rf_eof,output logic audio_video_done

, output wire drain_idle,
 input wire deint_clear = 1'b0,
 output wire [23:0] deint_status,
 input wire [8:0] zoom_ctrl = 9'd60,
 output wire [8:0] zoom_applied,
 output wire scan_480i_pixel,
 output wire sd_576_pixel

);

logic input_ended;wire d_decoder,d_ingest,d_memory_path;



 wire cr;

 ipm_cdc_async_rst decoder_reset(.clk(clk),.arst_in(reset||(RESTARTABLE&&decoder_restart)),.srst_out(cr));

wire [29:0] comb_awaddr;

wire [7:0] comb_awlen;

wire [2:0] comb_awsize;

wire [1:0] comb_awburst;

wire [6:0] comb_awid;

wire comb_awvalid;

wire comb_awready;

wire [255:0] comb_wdata;

wire [31:0] comb_wstrb;

wire comb_wlast;

wire comb_wvalid;

wire comb_wready;

wire [1:0] comb_bresp;

wire [6:0] comb_bid;

wire comb_bvalid;

wire comb_bready;

wire [29:0] comb_araddr;

wire [7:0] comb_arlen;

wire [2:0] comb_arsize;

wire [1:0] comb_arburst;

wire [6:0] comb_arid;

wire comb_arvalid;

wire comb_arready;

wire [255:0] comb_rdata;

wire [1:0] comb_rresp;

wire [6:0] comb_rid;

wire comb_rlast;

wire comb_rvalid;

wire comb_rready;

 wire comb_cold_reset,comb_restart,comb_memory_ready;

 ipm_cdc_async_rst comb_reset(.clk(clk),.arst_in(reset),.srst_out(comb_cold_reset));

 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) comb_source_sync(.clk(clk),.async_in(cr),.sync_out(comb_restart));

 wire [47:0] status_observe;wire [127:0] memory_video_observe;

 localparam integer DDR_PX_BITS = ENABLE_DNR ? 10 : 8;
 localparam integer DDR_PX_W    = 3 * DDR_PX_BITS;
 localparam integer DDR_WORD_W  = 2 + DDR_PX_W;
 localparam integer PREVIEW_Y_W = PAL_MODE ? 10 : 9;

 wire pv,pr,pg,pc,pp;wire [23:0] rgb;wire [29:0] ycbcr10;wire [63:0] field_id;

 wire [9:0] x;wire [PREVIEW_Y_W-1:0] y;

 ntsc_rf_preview_av #(.RF_FILTER(1),.RF_POWER_MIN(RF_POWER_MIN),.FM_REPAIR(FM_REPAIR),.ENABLE_DNR(ENABLE_DNR),.OUTPUT_YCBCR10(ENABLE_DNR),.PAL_MODE(PAL_MODE),.PAL_COMB_MODE(PAL_COMB_MODE)) decoder(.sync_fast_clk,.status_observe,.core_cold_reset(comb_cold_reset),.source_restart(comb_restart),.memory_ready(comb_memory_ready),.comb_awaddr(comb_awaddr),.comb_awlen(comb_awlen),.comb_awsize(comb_awsize),.comb_awburst(comb_awburst),.comb_awid(comb_awid),.comb_awvalid(comb_awvalid),.comb_awready(comb_awready),.comb_wdata(comb_wdata),.comb_wstrb(comb_wstrb),.comb_wlast(comb_wlast),.comb_wvalid(comb_wvalid),.comb_wready(comb_wready),.comb_bresp(comb_bresp),.comb_bid(comb_bid),.comb_bvalid(comb_bvalid),.comb_bready(comb_bready),.comb_araddr(comb_araddr),.comb_arlen(comb_arlen),.comb_arsize(comb_arsize),.comb_arburst(comb_arburst),.comb_arid(comb_arid),.comb_arvalid(comb_arvalid),.comb_arready(comb_arready),.comb_rdata(comb_rdata),.comb_rresp(comb_rresp),.comb_rid(comb_rid),.comb_rlast(comb_rlast),.comb_rvalid(comb_rvalid),.comb_rready(comb_rready),.finish(input_ended),.drain_idle(d_decoder),.audio_sync_bus,.vbi_bus,.cc_pop,.cc_word,.wss_word,.ped_word,.do_word,.doc_mode,.doc_temp_word,.doc_spat_word,.clk,.reset(cr),.setup_75,.mode,.dnr_y_mode,.dnr_c_mode,.dehalo_mode,.cti_mode,.rf_mtf_mode,.rf_eq_ctrl_bus,.p2_ctrl_bus,.dnr_y_applied,.dnr_c_applied,.dehalo_applied,.cti_applied,.rf_mtf_applied,.rf_eq_tel_bus,.p2_tel_bus,.ire0_applied,

  .in_valid,.in_ready,.in_good,.in_sample,.in_index,

  .out_valid(pv),.out_ready(pr),.out_rgb(rgb),.out_ycbcr10(ycbcr10),.out_good(pg),.out_colour_good(pc),

  .out_parity(pp),.out_field_start(field_id),.out_line_index(),.out_x(x),.out_y(y),

  .line_rejected,.line_dropped,.meta_aborted,.protocol_error,.dropped_intervals,.fm_repair_diagnostic);

 wire start_valid,start_parity,pixel_valid,end_valid,ingest_end;

 // Finish any partial capture through its normal fence; never reset live video AXI.

 assign end_valid=ingest_end||(RESTARTABLE&&comb_restart);

 wire [63:0] start_field;wire [9:0] pixel_x;wire [8:0] pixel_row;

 wire [DDR_PX_W-1:0] pixel_rgb;wire pixel_good,pixel_colour_good;

 wire [DDR_WORD_W-1:0] pixel_data={pixel_good,pixel_colour_good,pixel_rgb};

 // Never stall RF for external-memory service: the scheduler drops whole fields

 // when capture cannot keep up. Preserve the absolute RF field timestamp.

 wire [29:0] ingest_pix_pad = ENABLE_DNR ? ycbcr10 : {6'd0, rgb};

 ntsc_preview_field_ingest #(.PX_W(DDR_PX_W),.PAL_MODE(PAL_MODE)) ingest(.drain_idle(d_ingest),.clk,.reset(cr),.in_valid(pv),.in_ready(pr),

  .in_rgb(ingest_pix_pad[DDR_PX_W-1:0]),.in_good(pg),.in_colour_good(pc),.in_parity(pp),.in_field(field_id),.in_x(x),.in_y(y),

  .start_valid,.start_ready(1'b1),.start_field,.start_parity,

  .pixel_valid,.pixel_ready(1'b1),.pixel_rgb,.pixel_good,.pixel_colour_good,.pixel_x,.pixel_row,.end_valid(ingest_end));

 video_memory_emif #(.WIDTH(PAL_MODE?928:800),.ROWS(PAL_MODE?288:240),.BOB(BOB),.PX_BITS(DDR_PX_BITS),.YCBCR10(ENABLE_DNR),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE),.H_ACTIVE(NATIVE_SD?720:640),.H_FRONT(NATIVE_SD?16:16),

  .H_SYNC(NATIVE_SD?62:96),.H_BACK(NATIVE_SD?60:48),

  .V_FRONT(NATIVE_SD?9:10),.V_SYNC(NATIVE_SD?6:2),.V_BACK(NATIVE_SD?30:33),.STALE_FRAMES(STALE_FRAMES)) memory_path(.rf_taken(in_valid && in_ready),.rf_index(in_index[31:0]),.video_core_diagnostic(memory_video_observe),.comb_memory_ready,.comb_awaddr(comb_awaddr),.comb_awlen(comb_awlen),.comb_awsize(comb_awsize),.comb_awburst(comb_awburst),.comb_awid(comb_awid),.comb_awvalid(comb_awvalid),.comb_awready(comb_awready),.comb_wdata(comb_wdata),.comb_wstrb(comb_wstrb),.comb_wlast(comb_wlast),.comb_wvalid(comb_wvalid),.comb_wready(comb_wready),.comb_bresp(comb_bresp),.comb_bid(comb_bid),.comb_bvalid(comb_bvalid),.comb_bready(comb_bready),.comb_araddr(comb_araddr),.comb_arlen(comb_arlen),.comb_arsize(comb_arsize),.comb_arburst(comb_arburst),.comb_arid(comb_arid),.comb_arvalid(comb_arvalid),.comb_arready(comb_arready),.comb_rdata(comb_rdata),.comb_rresp(comb_rresp),.comb_rid(comb_rid),.comb_rlast(comb_rlast),.comb_rvalid(comb_rvalid),.comb_rready(comb_rready),.source_restart(RESTARTABLE&&cr),.drain_idle(d_memory_path),.*);

assign drain_idle=d_decoder&&d_ingest&&d_memory_path&&!fault;



 always_ff @(posedge clk or posedge cr)begin

  if(cr)begin input_ended<=0;audio_video_done<=0;end

  else begin

   if(rf_eof)input_ended<=1;

   if(input_ended&&drain_idle)audio_video_done<=1;

  end

 end

assign video_core_diagnostic=memory_video_observe;

endmodule

