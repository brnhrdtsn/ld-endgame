// Complete simulation-first field ownership / AXI / cached raster connection.

// ADC/EMIF clocks and physical controller integration remain external.

module neural_memory_output #(

 parameter bit BOB=0,

 parameter integer WIDTH=752,ROWS=240,H_ACTIVE=640,H_FRONT=16,H_SYNC=96,H_BACK=48,

 parameter integer V_FRONT=10,V_SYNC=2,V_BACK=33,STALE_FRAMES=3,
 parameter integer PX_BITS=8,
 parameter bit     YCBCR10=1'b0,
 parameter bit     DIRECT_480=1'b0,
 parameter bit     PAL_MODE=(ROWS > 240)

)(

 input logic clk,pixel_clk,reset,memory_ready,source_restart,

 input wire rf_taken, input wire [31:0] rf_index,
 input logic start_valid,input logic [63:0] start_field,input logic start_parity,

 input logic pixel_valid,input logic [9:0] pixel_x,input logic [8:0] pixel_row,

 input logic [1+3*PX_BITS:0] pixel_data,input logic end_valid,

 output logic [23:0] out_rgb,output logic out_de,out_hsync_n,out_vsync_n,out_good,out_colour_good,

 output logic out_frame_start,out_parity,output logic [63:0] out_field,output logic [10:0] out_x,out_y,



 output wire [127:0] video_core_diagnostic,

 output logic [31:0] fields_dropped,row_underflows,frames_repeated,

 output logic signal_lost,event_overflow,fault,

 output logic [29:0] awaddr,output logic [7:0] awlen,output wire [2:0] awsize,

 output wire [1:0] awburst,output wire [6:0] awid,output logic awvalid,input logic awready,

 output logic [255:0] wdata,output wire [31:0] wstrb,output logic wlast,wvalid,input logic wready,

 input logic [1:0] bresp,input logic [6:0] bid,input logic bvalid,output logic bready,

 output logic [29:0] araddr,output logic [7:0] arlen,output wire [2:0] arsize,

 output wire [1:0] arburst,output wire [6:0] arid,output logic arvalid,input logic arready,

 input logic [255:0] rdata,input logic [1:0] rresp,input logic [6:0] rid,input logic rlast,rvalid,output logic rready

, output wire drain_idle,
 input wire deint_clear = 1'b0,
 output wire [23:0] deint_status,
 input wire [8:0] zoom_ctrl = 9'd60,
 output logic [8:0] zoom_applied,
 output wire scan_480i_pixel,
 output wire sd_576_pixel

);



 // synthesis translate_off

 initial if(ROWS<4||ROWS>288||WIDTH<8||WIDTH>1024||WIDTH%8||WIDTH>2*H_ACTIVE)

  $fatal(1,"Unsupported video memory dimensions");

 // synthesis translate_on

 localparam integer ROW_W = (ROWS > 256) ? 9 : 8;

 wire cr,pr;

 ipm_cdc_async_rst core_reset(.clk(clk),.arst_in(reset),.srst_out(cr));

 ipm_cdc_async_rst raster_reset(.clk(pixel_clk),.arst_in(reset),.srst_out(pr));

 wire film_mode;

 localparam integer PIX_W = 2 + 3*PX_BITS;

 logic line_valid,line_ready,write_valid,write_ready,abort_line,seal_valid,seal_ready,seal_done,seal_good,seal_ack;

 logic [3:0] line_bank;logic [ROW_W-1:0] line_row;logic [PIX_W-1:0] write_data;

 logic commit_valid,commit_ready,capture_busy,free_valid;logic [3:0] free_bank,commit_bank;

 logic [ROWS-1:0] commit_rows;logic [63:0] commit_field;logic commit_parity;

 logic front_valid,pending_valid,candidate_valid;

 logic [3:0] front_bank,pending_bank,candidate_bank;

 logic [ROWS-1:0] front_rows,pending_rows,cycle_rows;

 logic [63:0] front_field,pending_field,cycle_field;logic front_parity,pending_parity,cycle_parity;

 logic memory_fault,scheduler_fault;



 

 // HPS restart is a held level, not a core-clock pulse. Never feed its

 // asynchronous assertion into ownership/publication data paths directly.

 wire restart_sync;

 assign commit_ready=!fault&&!pending_valid&&!restart_sync;

 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) restart_cdc(

  .clk,.async_in(source_restart),.sync_out(restart_sync));

 logic [15:0] display_pins;

 logic [3:0] front_opposite,pending_opposite,cycle_opposite;

 logic front_neural,pending_neural,cycle_neural;

 always_comb begin

  display_pins=0;

  if(front_valid)begin display_pins[front_bank]=1;if(front_neural)display_pins[front_opposite]=1;end

  if(pending_valid)begin display_pins[pending_bank]=1;if(pending_neural)display_pins[pending_opposite]=1;end

  if(candidate_valid)begin display_pins[candidate_bank]=1;if(cycle_neural)display_pins[cycle_opposite]=1;end

 end

 logic cap_commit;logic [3:0] cap_bank;logic [ROWS-1:0] cap_rows;

 logic [63:0] cap_field;logic cap_parity;

 wire neural_fault,alpha_fault,owner_busy,job_valid,job_ready,job_parity,hg2,hg3;

 wire [3:0] job_current,job_old,job_opposite,job_older,publish_opposite;

 wire publish_long; logic pending_long;
 wire publish_neural;wire [31:0] jobs_skipped;

 wire neural_done,neural_good,writer_done,writer_good,result_ready;

 wire complete_job=neural_done&&writer_done;

 wire [60:0] cadence_trace;

 wire film_request;wire [9:0] relative_score;wire [5:0] metric_repeat;wire [4:0] metric_previous,metric_next;

 wire [29:0] metric_araddr;wire [7:0] metric_arlen;wire metric_arvalid,metric_arready,metric_rvalid,metric_rready;

 wire [255:0] metric_rdata;wire [1:0] metric_rresp;wire [6:0] metric_rid;wire metric_rlast;

 // Capture and cadence use native fields throughout. The six-field BWDIF
 // window pins the temporal neighbours until both pictures leave the engine.
 wire [15:0] history_pins,queue_pins;
 wire [23:0] window_banks;
 wire window_valid,window_ready,window_parity,window_cancel,window_busy,window_gap,window_overrun;
 wire [63:0] window_time,second_time;
 wire pair_done,pair_fault,picture_valid,picture_ready,picture_parity,bypass_filter,single_filter,filter_second;
 wire [3:0] picture_bank,decision_bank;
 wire accepted_field,decision_valid,decision_film,decision_emit,decision_long,decision_next;
 wire flush_windows=restart_sync||!memory_ready||fault;
 fallback_field_history #(.PAL_MODE(PAL_MODE)) windows(.clk,.reset(cr),.flush(flush_windows),
  .film_rate(1'b0),.suppress_jobs(1'b0),.commit_valid(accepted_field),.commit_complete(&cap_rows),
  .commit_parity(cap_parity),.commit_bank(cap_bank),.commit_time(cap_field),
  .job_valid(window_valid),.job_ready(window_ready),.job_banks(window_banks),
  .job_parity(window_parity),.job_midpoint(),.job_time(window_time),.next_time(second_time),
  .done(pair_done),.discard(),.cancel(window_cancel),.overrun(window_overrun),
  .pins(history_pins),.busy(window_busy),.discontinuity(window_gap));
 wire z_pal_sd    = PAL_MODE && (zoom_ctrl[6:5] == 2'b11);
 logic z_pal_sd_r;
 always_ff @(posedge clk) if (cr) z_pal_sd_r <= 1'b0; else z_pal_sd_r <= z_pal_sd;
 wire z_scan_480i = (DIRECT_480 && zoom_ctrl[0]) || (z_pal_sd && zoom_ctrl[0]);
 bwdif_picture_queue pictures(.clk,.reset(cr),.flush(flush_windows||window_gap),
  .decision_previous(job_old),.decision_following(job_opposite),.decision_parity(job_parity),
  .decision_valid,.decision_bank,.decision_film(decision_film && !z_scan_480i),.decision_emit(z_scan_480i ? 1'b1 : decision_emit),.decision_long(decision_long && !z_scan_480i),.decision_next,
  .sealed(accepted_field),.sealed_bank(cap_bank),.sealed_time(cap_field),
  .pair_start(window_valid&&window_ready),.window_banks,.bypass_filter,.single_filter,.filter_second,
  .picture_valid,.picture_ready,.picture_parity,.picture_bank,
  .valid(commit_valid),.ready(commit_ready),.film(publish_neural),.long_frame(publish_long),
  .parity(commit_parity),.bank(commit_bank),.opposite(publish_opposite),
  .source_time(commit_field),.pins(queue_pins));
wire [29:0] pair_araddr;
wire [7:0] pair_arlen;
wire pair_arvalid;
wire pair_arready;
wire [255:0] pair_rdata;
wire [1:0] pair_rresp;
wire [6:0] pair_rid;
wire pair_rvalid;
wire pair_rlast;
wire pair_rready;
wire [29:0] cad_araddr;
wire [7:0] cad_arlen;
wire cad_arvalid;
wire cad_arready;
wire [255:0] cad_rdata;
wire [1:0] cad_rresp;
wire [6:0] cad_rid;
wire cad_rvalid;
wire cad_rlast;
wire cad_rready;
wire [29:0] fill_awaddr;
wire [7:0] fill_awlen;
wire fill_awvalid;
wire fill_awready;
wire [255:0] fill_wdata;
wire fill_wvalid;
wire fill_wlast;
wire fill_wready;
wire [1:0] fill_bresp;
wire [6:0] fill_bid;
wire fill_bvalid;
wire fill_bready;
 bwdif_pair #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS)) pair(.clk,.reset(cr),.cancel(window_cancel),
 .memory_ready,.job_valid(window_valid),.job_ready(window_ready),.banks(window_banks),.parity(window_parity),
 .single(1'b0),.bypass_filter,.single_filter,.filter_second,.first_time(window_time),.second_time(second_time),.done(pair_done),
 .good(),.fault(pair_fault),.picture_valid,.picture_ready,.picture_bank,.picture_parity,.picture_time(),.araddr(pair_araddr),.arlen(pair_arlen),.arvalid(pair_arvalid),.arready(pair_arready),.rdata(pair_rdata),.rresp(pair_rresp),.rid(pair_rid),.rvalid(pair_rvalid),.rlast(pair_rlast),.rready(pair_rready),
.awaddr(fill_awaddr),.awlen(fill_awlen),.awvalid(fill_awvalid),.awready(fill_awready),.wdata(fill_wdata),.wvalid(fill_wvalid),.wlast(fill_wlast),.wready(fill_wready),.bresp(fill_bresp),.bid(fill_bid),.bvalid(fill_bvalid),.bready(fill_bready));
neural_read_arbiter #(.PREFER_B(1)) cadence_or_fields(.clk,.reset(cr),.a_araddr(cad_araddr),.a_arlen(cad_arlen),.a_arvalid(cad_arvalid),.a_arready(cad_arready),.a_rdata(cad_rdata),.a_rresp(cad_rresp),.a_rid(cad_rid),.a_rvalid(cad_rvalid),.a_rlast(cad_rlast),.a_rready(cad_rready),.a_arsize(3'd5),.a_arburst(2'd1),.a_arid(7'd0),
.b_araddr(pair_araddr),.b_arlen(pair_arlen),.b_arvalid(pair_arvalid),.b_arready(pair_arready),.b_rdata(pair_rdata),.b_rresp(pair_rresp),.b_rid(pair_rid),.b_rvalid(pair_rvalid),.b_rlast(pair_rlast),.b_rready(pair_rready),.b_arsize(3'd5),.b_arburst(2'd1),.b_arid(7'd0),
.araddr(metric_araddr),.arlen(metric_arlen),.arvalid(metric_arvalid),.arready(metric_arready),.rdata(metric_rdata),.rresp(metric_rresp),.rid(metric_rid),.rvalid(metric_rvalid),.rlast(metric_rlast),.rready(metric_rready),.arsize(),.arburst(),.arid());
 ivtc_owner #(.WIDTH(WIDTH-32),.PAL_MODE(PAL_MODE)) ownership(.clk,.reset(cr),.memory_ready,.fault,.source_restart(restart_sync),

  .capture_start(start_valid&&!capture_busy&&memory_ready&&!fault&&free_valid),

  .display_pins(display_pins|history_pins|queue_pins),.capture_busy,.capture_bank(cap_bank),.free_valid,.free_bank,

  .commit_valid(cap_commit),.commit_complete(&cap_rows),.commit_bank(cap_bank),.commit_field(cap_field),.commit_parity(cap_parity),

  .job_valid,.job_ready,.previous_bank(job_old),.center_bank(job_current),.next_bank(job_opposite),.job_parity,

  .result_valid(neural_done),.result_good(neural_good),.relative_score,.repeat_peak(metric_repeat),.previous_peak(metric_previous),.next_peak(metric_next),.result_ready,

  

  .accepted_field,.decision_valid,.decision_bank,.decision_film,.decision_emit,.decision_long,.decision_next,.film_request,

  .cadence_trace,.busy(owner_busy),.skipped(jobs_skipped));

 assign commit_rows='1;assign front_rows='1;assign pending_rows='1;assign cycle_rows='1;

 wire field_luma_good;logic [15:0] sealed_good;
 always_ff @(posedge clk)if(seal_done&&seal_ack)sealed_good[cap_bank]<=field_luma_good;
 ivtc_metric_reader #(.WIDTH(WIDTH-32),.ROWS(ROWS)) metrics_reader(.clk,.reset(cr),.memory_ready,

  .cancel(restart_sync||scheduler_fault||memory_fault),.job_valid,.job_ready,

  .previous_bank(job_old),.center_bank(job_current),.next_bank(job_opposite),.parity(job_parity),.sealed_luma_good(sealed_good[job_old]&&sealed_good[job_current]&&sealed_good[job_opposite]),

  .done(neural_done),.done_ready(result_ready),.good(neural_good),.fault(neural_fault),

  .relative_score,.repeat_peak(metric_repeat),.previous_peak(metric_previous),.next_peak(metric_next),.job_cycles(),

  .araddr(cad_araddr),.arlen(cad_arlen),.arvalid(cad_arvalid),.arready(cad_arready),

  .rdata(cad_rdata),.rresp(cad_rresp),.rid(cad_rid),.rlast(cad_rlast),.rvalid(cad_rvalid),.rready(cad_rready));

 wire [31:0] capture_dropped;

 wire [32:0] total_dropped={1'b0,capture_dropped}+{1'b0,jobs_skipped};

 assign fields_dropped=total_dropped[32]?32'hffffffff:total_dropped[31:0];

 neural_field_capture #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS)) capture(

  .clk(clk),.reset(cr),.enabled(memory_ready&&!fault),.free_valid(free_valid),.free_bank(free_bank),

  .start_valid(start_valid),.start_field(start_field),.start_parity(start_parity),

  .pixel_valid(pixel_valid),.pixel_x(pixel_x),.pixel_row(pixel_row),.pixel_data(pixel_data),.end_valid(end_valid),

  .line_valid(line_valid),.line_ready(line_ready),.line_bank(line_bank),.line_row(line_row),

  .write_valid(write_valid),.write_ready(write_ready),.write_data(write_data),.abort_line(abort_line),

  .seal_valid(seal_valid),.seal_ready(seal_ready),.seal_done(seal_done),.seal_good(seal_good),.seal_ack(seal_ack),

  .commit_valid(cap_commit),.commit_ready(!fault),.commit_bank(cap_bank),.commit_rows(cap_rows),

  .commit_field(cap_field),.commit_parity(cap_parity),.busy(capture_busy),.fields_dropped(capture_dropped));

 // Narrow internal 8-bit epoch across 16-deep CDC FIFOs (80b commands = 2 M20Ks, 18b events = 1 M20K; -2 M20Ks, 0 SDC edits!)
 logic [79:0] tx_data,command;logic tx_valid,tx_ready,command_valid,command_take;

 logic [17:0] event_data,event_q;logic event_valid,event_ready,event_available;

 video_cdc_fifo #(.WIDTH(80)) commands(.aclr(reset),.wrclk(clk),.rdclk(pixel_clk),.wrreset(cr),.rdreset(pr),

  .data(tx_data),.valid(tx_valid),.ready(tx_ready),.q(command),.available(command_valid),.take(command_take));

 video_cdc_fifo #(.WIDTH(18)) events(.aclr(reset),.wrclk(pixel_clk),.rdclk(clk),.wrreset(pr),.rdreset(cr),

  .data(event_data),.valid(event_valid),.ready(event_ready),.q(event_q),.available(event_available),.take(!cr));

 wire [2:0] video_pixel_flags,video_flags_sync;
 // Synchronous clk-domain zoom control & windowed row-pair bounds for 3-mode Direct720 scaler.
 // When DIRECT_480=1, all row pairs are always active (no vertical letterbox crop).
 // In PAL_MODE, zoom_ctrl[6:0] encodes vstart in 2-line units (0..72 -> 0..144 lines, default 36 -> 72 lines).
 localparam logic [6:0] ZOOM_VSTART_DEF = DIRECT_480 ? 7'd0 : (PAL_MODE ? 7'd36 : 7'd60);
 localparam logic [6:0] ZOOM_VSTART_MAX = PAL_MODE ? 7'd72 : 7'd120;
 wire [1:0] z_req_mode   = z_pal_sd ? ((zoom_ctrl[8:7] == 2'd2) ? 2'd2 : 2'd0)
                                    : ((zoom_ctrl[8:7] <= 2'd2) ? zoom_ctrl[8:7] : 2'd0);
 wire [6:0] z_req_vstart = z_pal_sd ? {5'b11000, zoom_ctrl[1:0]}
                                    : ((zoom_ctrl[6:0] <= ZOOM_VSTART_MAX) ? zoom_ctrl[6:0] : ZOOM_VSTART_DEF);
 wire [9:0] z_vstart_px  = PAL_MODE ? {2'b00, z_req_vstart, 1'b0} : {3'b000, z_req_vstart};
 wire [9:0] z_need_lo    = (z_vstart_px >= 10'd2) ? (z_vstart_px - 10'd2) : 10'd0;
 wire [9:0] z_need_hi    = PAL_MODE
  ? ((z_vstart_px + 10'd433 <= 10'd575) ? (z_vstart_px + 10'd433) : 10'd575)
  : ((z_vstart_px <= 10'd118) ? (z_vstart_px + 10'd361) : 10'd479);
 wire [ROW_W-1:0] z_pair_start = (!DIRECT_480 && !z_pal_sd && z_req_mode == 2'd1) ? ROW_W'({z_need_lo[9:3], 2'b00}) : ROW_W'(0);
 wire [8:0] z_pair_end   = (!DIRECT_480 && !z_pal_sd && z_req_mode == 2'd1) ? (z_need_hi[9:1] + 9'd1) : 9'(ROWS);
 logic [1:0] cycle_zoom_mode;
 logic [6:0] cycle_zoom_vstart;
 logic [ROW_W-1:0] cycle_pair_start;
 logic [8:0] cycle_pair_end;
 logic       req_is_480i, req_next_parity;

 logic cache_read,cache_valid;logic [1:0] cache_slot;logic [9:0] cache_x;logic [2*PIX_W-1:0] cache_data;

 generate
  if (DIRECT_480) begin : gen_direct480_raster
   assign sd_576_pixel = 1'b0;
   direct480_raster #(.BOB(BOB),.WIDTH(WIDTH),.ROWS(ROWS),.STALE_FRAMES(STALE_FRAMES),.PX_BITS(PX_BITS),.YCBCR10(YCBCR10)) raster(
    .film_request,.film_mode,.video_pixel_flags,.pixel_clk(pixel_clk),.reset(pr),
    .command(command),.command_valid(command_valid),.command_take(command_take),
    .event_data(event_data),.event_valid(event_valid),.event_ready(event_ready),
    .cache_read(cache_read),.cache_slot(cache_slot),.cache_x(cache_x),.cache_valid(cache_valid),.cache_data(cache_data),
    .out_rgb(out_rgb),.out_de(out_de),.out_hsync_n(out_hsync_n),.out_vsync_n(out_vsync_n),.out_good(out_good),.out_colour_good(out_colour_good),
    .out_frame_start(out_frame_start),.out_parity(out_parity),.out_field(out_field),.out_x(out_x),.out_y(out_y),
    .row_underflows(row_underflows),.frames_repeated(frames_repeated),.signal_lost(signal_lost),.event_overflow(event_overflow),
    .zoom_ctrl(zoom_ctrl),.zoom_applied(),.scan_480i_out(scan_480i_pixel));
  end else begin : gen_direct720_raster
   neural_cached_raster #(.BOB(BOB),.WIDTH(WIDTH),.ROWS(ROWS),.H_ACTIVE(H_ACTIVE),.H_FRONT(H_FRONT),.H_SYNC(H_SYNC),.H_BACK(H_BACK),
    .V_FRONT(V_FRONT),.V_SYNC(V_SYNC),.V_BACK(V_BACK),.STALE_FRAMES(STALE_FRAMES),.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.PAL_MODE(PAL_MODE)) raster(.film_request,.film_mode,
    .video_pixel_flags,.pixel_clk(pixel_clk),.reset(pr),.command(command),.command_valid(command_valid),.command_take(command_take),
    .event_data(event_data),.event_valid(event_valid),.event_ready(event_ready),
    .cache_read(cache_read),.cache_slot(cache_slot),.cache_x(cache_x),.cache_valid(cache_valid),.cache_data(cache_data),
    .out_rgb(out_rgb),.out_de(out_de),.out_hsync_n(out_hsync_n),.out_vsync_n(out_vsync_n),.out_good(out_good),.out_colour_good(out_colour_good),
    .out_frame_start(out_frame_start),.out_parity(out_parity),.out_field(out_field),.out_x(out_x),.out_y(out_y),
    .row_underflows(row_underflows),.frames_repeated(frames_repeated),.signal_lost(signal_lost),.event_overflow(event_overflow),
    .zoom_ctrl(zoom_ctrl),.zoom_applied(),.pal_idle_sd(z_pal_sd_r),.sd_576_out(sd_576_pixel),.scan_576i_out(scan_480i_pixel));
  end
 endgenerate

 logic fetch_valid,fetch_ready,fetch_done,fetch_good,fetch_ack,release_valid,memory_idle;

 logic [1:0] fetch_slot,done_slot,release_slot;logic [ROW_W-1:0] fetch_row;logic [63:0] fetch_tag,done_tag;

 logic [3:0] cache_owned;

 wire [29:0] d_araddr;

 wire [7:0] d_arlen;

 wire [2:0] d_arsize;

 wire [1:0] d_arburst;

 wire [6:0] d_arid;

 wire [0:0] d_arvalid;

 wire [0:0] d_arready;

 wire [255:0] d_rdata;

 wire [1:0] d_rresp;

 wire [6:0] d_rid;

 wire [0:0] d_rlast;

 wire [0:0] d_rvalid;

 wire [0:0] d_rready;

 wire [29:0] d_awaddr;

 wire [7:0] d_awlen;

 wire [2:0] d_awsize;

 wire [1:0] d_awburst;

 wire [6:0] d_awid;

 wire [0:0] d_awvalid;

 wire [0:0] d_awready;

 wire [255:0] d_wdata;

 wire [31:0] d_wstrb;

 wire [0:0] d_wlast;

 wire [0:0] d_wvalid;

 wire [0:0] d_wready;

 wire [1:0] d_bresp;

 wire [6:0] d_bid;

 wire [0:0] d_bvalid;

 wire [0:0] d_bready;

 neural_memory_lines #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS),.YCBCR10(YCBCR10)) transport(

  .clk(clk),.pixel_clk(pixel_clk),.reset(cr),.pixel_reset(pr),.memory_ready(memory_ready),.quiesce(fault),

  .line_valid(line_valid),.line_ready(line_ready),.line_bank(line_bank),.line_row(line_row),

  .pixel_valid(write_valid),.pixel_ready(write_ready),.pixel_data(write_data),.abort_line(abort_line),

  .seal_valid(seal_valid),.seal_ready(seal_ready),.seal_done(seal_done),.seal_good(seal_good),.seal_ack(seal_ack),

  .save_luma(1'b1),.field_luma_good,.idle(memory_idle),.fault(memory_fault),.fetch_valid(fetch_valid),.fetch_ready(fetch_ready),

  .fetch_bank(candidate_bank),.fetch_opposite(cycle_opposite),.fetch_neural(cycle_neural),.fetch_parity(cycle_parity),

  .fetch_neighbour_good(cycle_rows[cycle_parity?(fetch_row==0?ROW_W'(0):fetch_row-ROW_W'(1)):(fetch_row==ROWS-1?fetch_row:fetch_row+ROW_W'(1))]),.fetch_slot(fetch_slot),.fetch_row(fetch_row),.fetch_tag(fetch_tag),

  .fetch_done(fetch_done),.fetch_good(fetch_good),.done_slot(done_slot),.done_tag(done_tag),.fetch_ack(fetch_ack),

  .release_valid(release_valid),.release_slot(release_slot),.cache_owned(cache_owned),

  .cache_read(cache_read),.cache_slot(cache_slot),.cache_x(cache_x),.cache_valid(cache_valid),.cache_data(cache_data),

  .awaddr(d_awaddr),.awlen(d_awlen),.awsize(d_awsize),.awburst(d_awburst),.awid(d_awid),.awvalid(d_awvalid),.awready(d_awready),

  .wdata(d_wdata),.wstrb(d_wstrb),.wlast(d_wlast),.wvalid(d_wvalid),.wready(d_wready),.bresp(d_bresp),.bid(d_bid),.bvalid(d_bvalid),.bready(d_bready),

  .araddr(d_araddr),.arlen(d_arlen),.arsize(d_arsize),.arburst(d_arburst),.arid(d_arid),.arvalid(d_arvalid),.arready(d_arready),

  .rdata(d_rdata),.rresp(d_rresp),.rid(d_rid),.rlast(d_rlast),.rvalid(d_rvalid),.rready(d_rready));

 neural_write_arbiter writes(.clk,.reset(cr),
  .a_awaddr(d_awaddr),.a_awlen(d_awlen),.a_awsize(d_awsize),.a_awburst(d_awburst),.a_awid(d_awid),
  .a_awvalid(d_awvalid[0]),.a_awready(d_awready[0]),.a_wdata(d_wdata),.a_wstrb(d_wstrb),.a_wlast(d_wlast[0]),
  .a_wvalid(d_wvalid[0]),.a_wready(d_wready[0]),.a_bresp(d_bresp),.a_bid(d_bid),.a_bvalid(d_bvalid[0]),.a_bready(d_bready[0]),
  .b_awaddr(fill_awaddr),.b_awlen(fill_awlen),.b_awsize(3'd5),.b_awburst(2'd1),.b_awid(7'd0),
  .b_awvalid(fill_awvalid),.b_awready(fill_awready),.b_wdata(fill_wdata),.b_wstrb(32'hffffffff),
  .b_wlast(fill_wlast),.b_wvalid(fill_wvalid),.b_wready(fill_wready),.b_bresp(fill_bresp),.b_bid(fill_bid),
  .b_bvalid(fill_bvalid),.b_bready(fill_bready),
  .awaddr,.awlen,.awsize,.awburst,.awid,.awvalid,.awready,.wdata,.wstrb,.wlast,.wvalid,.wready,.bresp,.bid,.bvalid,.bready);
  neural_read_arbiter reads(.clk,.reset(cr),

 .a_araddr(d_araddr),.a_arlen(d_arlen),.a_arsize(d_arsize),.a_arburst(d_arburst),.a_arid(d_arid),.a_arvalid(d_arvalid[0]),.a_arready(d_arready[0]),

 .a_rdata(d_rdata),.a_rresp(d_rresp),.a_rid(d_rid),.a_rlast(d_rlast[0]),.a_rvalid(d_rvalid[0]),.a_rready(d_rready[0]),

 .b_araddr(metric_araddr),.b_arlen(metric_arlen),.b_arsize(3'd5),.b_arburst(2'd1),.b_arid(7'd0),.b_arvalid(metric_arvalid),.b_arready(metric_arready),

 .b_rdata(metric_rdata),.b_rresp(metric_rresp),.b_rid(metric_rid),.b_rlast(metric_rlast),.b_rvalid(metric_rvalid),.b_rready(metric_rready),

 .araddr,.arlen,.arsize,.arburst,.arid,.arvalid,.arready,.rdata,.rresp,.rid,.rlast,.rvalid,.rready);

 assign fault=memory_fault||scheduler_fault||neural_fault||pair_fault||window_overrun;

 assign alpha_fault=0;assign writer_done=1;assign writer_good=1;

 localparam logic [1:0] EMPTY=0,NEED=1,WAITING=2,SENT=3;

 logic [1:0] slot_state[0:3];logic [8:0] slot_row[0:3];

 logic cycle_active,frame_requested,header_sent,adopted,fetch_active;
 wire eligible;
 wire parity_ok    = !((DIRECT_480 || z_pal_sd) && z_scan_480i && req_is_480i) || (pending_parity == req_next_parity);
 wire take_pending = pending_valid && !restart_sync && eligible && parity_ok;
 wire launch = !event_available && !fault && !cycle_active && frame_requested &&
               (take_pending || front_valid);
 ivtc_rf_age_gate #(.PAL_MODE(PAL_MODE)) age_gate(.clk,.reset(cr),.restart(restart_sync),.rf_taken,.rf_index,
     .request(event_available && event_q[17:16]==0),.launch,.take_pending,
     .pending_film(pending_neural),.pending_long,.pending_tag(pending_field[31:0]),
     .front_tag(front_field[31:0]),.eligible);


 logic [7:0] epoch;logic [8:0] retired;logic [3:0] prepared;

 logic [1:0] active_slot;logic [ROW_W-1:0] active_row;

 logic select_valid;logic [1:0] selected_slot;logic [8:0] selected_row;

 wire retiring=event_available&&event_q[17:16]==2'b10&&event_q[15:8]==epoch;

 wire [7:0] retired_row=event_q[7:0];wire [1:0] retired_slot=retired_row[1:0];

 wire slots_empty=slot_state[0]==EMPTY&&slot_state[1]==EMPTY&&slot_state[2]==EMPTY&&slot_state[3]==EMPTY;

 always_comb begin

  select_valid=0;selected_slot=0;selected_row=9'd511;

  for(integer s=0;s<4;s++)

   if(slot_state[s]==NEED&&slot_row[s]<cycle_pair_end&&!cache_owned[s]&&slot_row[s]<selected_row) begin

    select_valid=1;selected_slot=2'(s);selected_row=slot_row[s];

   end

 end

 assign fetch_valid=!cr&&!fault&&!event_available&&cycle_active&&!fetch_active&&!tx_valid&&select_valid&&cycle_rows[selected_row];

 assign fetch_slot=selected_slot;assign fetch_row=selected_row[ROW_W-1:0];assign fetch_tag={47'd0,epoch,9'(selected_row)};

 always_ff @(posedge clk) begin

  if(cr) begin

   front_opposite<=0;pending_opposite<=0;cycle_opposite<=0;front_neural<=0;pending_neural<=0;cycle_neural<=0;

   pending_long<=0;
   front_valid<=0;pending_valid<=0;candidate_valid<=0;front_bank<=0;pending_bank<=0;candidate_bank<=0;

   front_field<=0;pending_field<=0;cycle_field<=0;

   front_parity<=0;pending_parity<=0;cycle_parity<=0;tx_valid<=0;tx_data<=0;

   cycle_active<=0;frame_requested<=0;header_sent<=0;adopted<=0;fetch_active<=0;

   epoch<=0;retired<=0;prepared<=0;active_slot<=0;active_row<=0;

   fetch_ack<=0;release_valid<=0;release_slot<=0;scheduler_fault<=0;
   cycle_zoom_mode<=2'd0;cycle_zoom_vstart<=ZOOM_VSTART_DEF;cycle_pair_start<=ROW_W'(0);cycle_pair_end<=9'(ROWS);
   zoom_applied<={2'd0,ZOOM_VSTART_DEF};
   req_is_480i<=1'b0;req_next_parity<=1'b0;

   for(integer s=0;s<4;s++) begin slot_state[s]<=EMPTY;slot_row[s]<=0;end

  end else begin

   fetch_ack<=0;release_valid<=0;

   if(tx_valid&&tx_ready) tx_valid<=0;

   if(commit_valid&&commit_ready) begin

    pending_long<=publish_long;pending_opposite<=publish_opposite;pending_neural<=publish_neural;

    pending_valid<=1;pending_bank<=commit_bank;pending_field<=commit_field;pending_parity<=commit_parity;

   end

   if(event_available) begin

    if(event_q[17:16]==0) begin frame_requested<=1;req_is_480i<=event_q[9];req_next_parity<=event_q[8];end

    if(event_q[17:16]==1&&event_q[15:8]==epoch&&cycle_active) begin

     front_opposite<=cycle_opposite;front_neural<=cycle_neural;

     adopted<=1;front_valid<=1;front_bank<=candidate_bank;front_field<=cycle_field;front_parity<=cycle_parity;
     zoom_applied<={cycle_zoom_mode,cycle_zoom_vstart};

     candidate_valid<=0;

    end

    if(retiring&&cycle_active) begin

     if(retired_row!=retired[7:0]) scheduler_fault<=1;

     retired<=retired+9'd1;slot_row[retired_slot]<=retired+9'd4;

     if(slot_state[retired_slot]!=WAITING) begin

      if(cache_owned[retired_slot]) begin release_valid<=1;release_slot<=retired_slot;end

      slot_state[retired_slot]<=(retired+9'd4<cycle_pair_end)?NEED:EMPTY;

     end

    end

   end else if(!fault) begin

    if(!cycle_active&&!front_valid) zoom_applied<={z_req_mode,z_req_vstart};

    if(launch) begin

     cycle_active<=1;frame_requested<=0;epoch<=epoch+8'd1;retired<=9'(z_pair_start);prepared<=0;header_sent<=0;adopted<=0;
     cycle_zoom_mode<=z_req_mode;cycle_zoom_vstart<=z_req_vstart;
     cycle_pair_start<=z_pair_start;cycle_pair_end<=z_pair_end;

     cycle_opposite<=take_pending?pending_opposite:front_opposite;cycle_neural<=take_pending?pending_neural:front_neural;

     candidate_valid<=1;candidate_bank<=take_pending?pending_bank:front_bank;

     cycle_field<=take_pending?pending_field:front_field;

     cycle_parity<=take_pending?pending_parity:front_parity;


     if(take_pending)pending_valid<=0;

     for(integer s=0;s<4;s++) begin slot_state[s]<=NEED;slot_row[s]<=9'(z_pair_start)+9'(s);end

    end

    if(cycle_active&&adopted&&retired==cycle_pair_end&&slots_empty&&!fetch_active&&!tx_valid&&cache_owned==0) cycle_active<=0;

    if(fetch_valid&&fetch_ready) begin

     fetch_active<=1;active_slot<=fetch_slot;active_row<=fetch_row;slot_state[fetch_slot]<=WAITING;

    end

    if(!tx_valid) begin

     if(fetch_done&&fetch_active) begin

      if(done_slot!=active_slot||done_tag!={47'd0,epoch,9'(active_row)}) scheduler_fault<=1;

      fetch_ack<=1;fetch_active<=0;

      if(9'(active_row)<retired) begin

       release_valid<=1;release_slot<=active_slot;

       slot_state[active_slot]<=slot_row[active_slot]<cycle_pair_end?NEED:EMPTY;

      end else begin

       tx_valid<=1;tx_data<={1'b0,epoch,50'd0,((ROW_W>8)?active_row[ROW_W-1]:1'b0),cycle_zoom_mode,cycle_zoom_vstart,active_row[7:0],active_slot,fetch_good};

       slot_state[active_slot]<=SENT;if(9'(active_row)<9'(cycle_pair_start)+9'd4) prepared[active_slot]<=1;

      end

     end else if(cycle_active&&select_valid&&!cycle_rows[selected_row]) begin

      tx_valid<=1;tx_data<={1'b0,epoch,50'd0,((ROW_W>8)?selected_row[8]:1'b0),cycle_zoom_mode,cycle_zoom_vstart,selected_row[7:0],selected_slot,1'b0};

      slot_state[selected_slot]<=SENT;if(selected_row<9'(cycle_pair_start)+9'd4) prepared[selected_slot]<=1;

     end else if(cycle_active&&prepared==4'b1111&&!header_sent) begin

      tx_valid<=1;tx_data<={1'b1,epoch,cycle_field,cycle_parity,cycle_neural,5'd0};header_sent<=1;

     end

    end

   end

   if(restart_sync)begin
    pending_valid<=0;pending_long<=0;
   end
  end

 end

logic [15:0] diagnostic_complete,diagnostic_partial,diagnostic_bad_input;

 for(genvar i=0;i<3;i++)begin: diagnostic_flags

  ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) crossing(.clk,.async_in(video_pixel_flags[i]),.sync_out(video_flags_sync[i]));

 end

 wire signal_lost_sync;
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(1)) signal_lost_cdc(
  .clk,.async_in(signal_lost),.sync_out(signal_lost_sync));

 logic deint_seen,deint_mode_ivtc,deint_prev_film;
 logic [15:0] bwdif_fallbacks;
 always_ff @(posedge clk)begin
  if(cr)begin
   deint_seen<=1'b0;deint_mode_ivtc<=1'b0;deint_prev_film<=1'b0;bwdif_fallbacks<=16'd0;
  end else begin
   if(deint_clear)bwdif_fallbacks<=16'd0;
   if(restart_sync)begin
    deint_seen<=1'b0;deint_mode_ivtc<=1'b0;deint_prev_film<=1'b0;
   end else begin
    if(signal_lost_sync)deint_prev_film<=1'b0;
    if(commit_valid&&commit_ready)begin
     deint_seen<=1'b1;
     deint_mode_ivtc<=publish_neural;
     deint_prev_film<=publish_neural;
     if(!publish_neural&&deint_prev_film&&!deint_clear&&bwdif_fallbacks!=16'hffff)
      bwdif_fallbacks<=bwdif_fallbacks+16'd1;
    end
   end
  end
 end
 // Signature nibble 4'hD identifies sel=7 deinterlacer status (distinct from sel=6 [23:22]=2'b00).
 assign deint_status={4'hD,deint_seen&&!signal_lost_sync,deint_mode_ivtc,cadence_trace[6],film_request,bwdif_fallbacks};

 always_ff @(posedge clk)begin

  if(cr||restart_sync)begin diagnostic_complete<=0;diagnostic_partial<=0;diagnostic_bad_input<=0;end

  else begin

   if(commit_valid&&commit_ready)begin

    if(&commit_rows)begin if(diagnostic_complete!=65535)diagnostic_complete<=diagnostic_complete+16'd1;end



   end

   if(cap_commit&&!(&cap_rows)&&diagnostic_partial!=65535)diagnostic_partial<=diagnostic_partial+16'd1;

   if(pixel_valid&&pixel_x>=16&&int'(pixel_x)<(WIDTH-16)&&!pixel_data[PIX_W-1]&&diagnostic_bad_input!=65535)diagnostic_bad_input<=diagnostic_bad_input+16'd1;

  end

 end

 assign video_core_diagnostic={cadence_trace,video_flags_sync,diagnostic_complete,diagnostic_partial,diagnostic_bad_input,

  4'd0,cap_commit,(&cap_rows),commit_valid,job_valid,job_ready,owner_busy,capture_busy,neural_fault,alpha_fault,memory_fault,scheduler_fault,fault};

assign drain_idle=!window_busy&&!owner_busy&&!capture_busy&&!commit_valid&&!pending_valid&&!candidate_valid&&!start_valid&&!pixel_valid&&!end_valid&&!fault;

endmodule

