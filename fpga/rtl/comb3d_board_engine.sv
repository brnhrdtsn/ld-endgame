// Connected board comb with zero-DDR-roundtrip ingest scene gate and direct
// on-the-fly comb3d_scene_blend; no physical PHY here.
module comb3d_board_engine #(
 parameter bit PAL_MODE=1'b0,
 parameter integer PAL_COMB_MODE=0, // 0=legacy BBC T3D, 1=Option 1 Hybrid N+-2+BBC2D, 2=Option 2 Pure N+-2+3L
 parameter integer FIRST_SLOT=(PAL_MODE ? 20 : 11),
 parameter integer LAST_SLOT=(PAL_MODE ? 309 : 260),
 localparam integer PAL_REF_CNT = (PAL_COMB_MODE != 0) ? 10 : 8,
 localparam integer BANK_BITS   = PAL_MODE ? 4 : 3,
 localparam integer REF_CNT     = PAL_MODE ? PAL_REF_CNT : 6
)(
 input wire fast_clk,
 output wire [31:0] status_observe,
 input wire clk,reset,source_restart,memory_ready,finish,
 input wire in_valid,output wire in_ready,input wire signed [23:0] in_sample,
 input wire in_good,in_known,in_parity,in_setup,input wire in_repaired=1'b0,input wire in_shallow=1'b0,
 input wire [63:0] in_field,in_line,input wire [8:0] in_slot,input wire [9:0] in_pixel,
 input wire signed [18:0] in_c2,input wire in_c2_good,
 input wire desc_valid,desc_good,input wire desc_vswitch=1'b0,input wire signed [15:0] desc_phase,input wire [63:0] desc_line,
 input wire [1:0] doc_mode=2'd1,
 output wire [23:0] doc_temp_word,output wire [23:0] doc_spat_word,
 output wire out_valid,input wire out_ready,output wire signed [25:0] out_y,output wire signed [24:0] out_c,
 output wire out_good,output wire [9:0] out_pixel,output wire [8:0] out_slot,
 output wire out_parity,out_setup,output wire [63:0] out_field,out_line,
 output wire out_desc_valid,out_desc_good,output wire out_desc_vswitch,output wire signed [15:0] out_desc_phase,
 output wire out_cancel,fault,protocol_error,drain_idle,output wire [31:0] dropped_fields,dropped_lines,
 output wire [29:0] awaddr,
 output wire [7:0] awlen,
 output wire [2:0] awsize,
 output wire [1:0] awburst,
 output wire [6:0] awid,
 output wire awvalid,
 input wire awready,
 output wire [255:0] wdata,
 output wire [31:0] wstrb,
 output wire wlast,
 output wire wvalid,
 input wire wready,
 input wire [1:0] bresp,
 input wire [6:0] bid,
 input wire bvalid,
 output wire bready,
 output wire [29:0] araddr,
 output wire [7:0] arlen,
 output wire [2:0] arsize,
 output wire [1:0] arburst,
 output wire [6:0] arid,
 output wire arvalid,
 input wire arready,
 input wire [255:0] rdata,
 input wire [1:0] rresp,
 input wire [6:0] rid,
 input wire rlast,
 input wire rvalid,
 output wire rready
);
 wire [7:0] observe_capture,observe_worker;
 wire owner_job_valid,owner_job_ready,worker_job_valid,worker_job_ready,job_done,job_cancel;
 wire [BANK_BITS-1:0] job_bank[0:REF_CNT-1];wire [BANK_BITS-1:0] lookup_bank;wire [63:0] lookup_field;wire [31:0] lookup_sequence;wire [31:0] job_epoch;wire [REF_CNT-1:0] job_reference_valid;
 wire capture_fault,capture_idle,worker_fault,worker_idle,scene_gate_idle;
 wire cap_scene_new_field,cap_scene_valid,cap_scene_good;
 wire [BANK_BITS-1:0] cap_scene_bank;wire [8:0] cap_scene_slot;wire [9:0] cap_scene_pixel;wire signed [23:0] cap_scene_sample;
 wire [1:0] sg_pair_good, sg_dup_prev, sg_dup_next;wire [3:0] sg_gain_even,sg_gain_odd;
 wire p_parity;

 // Capture owns AXI write (AW/W/B) exclusively; worker owns AXI read (AR/R) exclusively.
 comb3d_board_ingest #(.PAL_MODE(PAL_MODE),.PAL_REF_CNT(PAL_REF_CNT)) capture(
  .job_valid(owner_job_valid),.job_ready(owner_job_ready),
  .job_odd_active(p_parity),.status_observe(observe_capture),.fault(capture_fault),.drain_idle(capture_idle),
  .cap_scene_new_field,.cap_scene_valid,.cap_scene_bank,.cap_scene_slot,.cap_scene_pixel,.cap_scene_sample,.cap_scene_good,
  .*
 );

 comb3d_ingest_scene_gate #(.PAL_MODE(PAL_MODE),.PAL_REF_CNT(PAL_REF_CNT)) scene_gate(
  .clk,.reset,.source_restart,
  .cap_new_field(cap_scene_new_field),.cap_valid(cap_scene_valid),.cap_bank(cap_scene_bank),
  .cap_slot(cap_scene_slot),.cap_pixel(cap_scene_pixel),.cap_sample(cap_scene_sample),.cap_good(cap_scene_good),
  .in_job_valid(owner_job_valid),.in_job_ready(owner_job_ready),
  .in_job_bank(job_bank),.in_job_reference_valid(job_reference_valid),.job_cancel,
  .out_job_valid(worker_job_valid),.out_job_ready(worker_job_ready),
  .out_scene_pair_good(sg_pair_good),.out_scene_gain_even(sg_gain_even),.out_scene_gain_odd(sg_gain_odd),
  .out_dup_prev(sg_dup_prev),.out_dup_next(sg_dup_next),
  .idle(scene_gate_idle)
 );

 generate if (PAL_MODE && (PAL_COMB_MODE != 0)) begin : gen_pal_n2
  // PAL 2-sided N+-2 (z+-4) motion-gated comb:
  //   PAL_COMB_MODE == 1 (Option 1): Hybrid N+-2 temporal (static) + 16x16 BBC Transform 2D chroma (moving)
  //   PAL_COMB_MODE == 2 (Option 2): Pure N+-2 temporal (static) + 3-line PAL spatial comb (moving)
  pal_n2_comb_worker #(
   .FIRST_SLOT(FIRST_SLOT),
   .LAST_SLOT(LAST_SLOT),
   .WIDTH(1020),
   .BANK_BITS(BANK_BITS),
   .REF_CNT(REF_CNT),
   .BASE(30'h04000000),
   .HYBRID_BBC2D(PAL_COMB_MODE == 1)
  ) worker (
   .fast_clk,
   .status_observe(observe_worker),
   .clk, .reset, .memory_ready,
   .job_valid(worker_job_valid), .job_ready(worker_job_ready),
   .job_bank, .lookup_bank, .lookup_field, .lookup_sequence, .job_epoch,
   .job_reference_valid, .job_3d_ok(sg_pair_good), .job_cancel,
   .doc_mode, .doc_temp_word, .doc_spat_word,
   .job_done, .job_odd_active(p_parity),
   .idle(worker_idle), .fault(worker_fault),
   .out_valid, .out_ready, .out_y, .out_c, .out_good, .out_pixel, .out_slot,
   .out_parity, .out_setup, .out_field, .out_line,
   .out_desc_valid, .out_desc_good, .out_desc_vswitch, .out_desc_phase,
   .araddr, .arlen, .arsize, .arburst, .arid, .arvalid, .arready,
   .rdata, .rresp, .rid, .rlast, .rvalid, .rready
  );
  assign fault      = capture_fault || worker_fault;
  assign out_cancel = source_restart || fault;
  assign drain_idle = capture_idle && worker_idle && scene_gate_idle && !fault;
 end else if (PAL_MODE) begin : gen_pal_t3d
  // Real-time BBC Transform PAL 3D (16x32x8) + automatic 2D (16x16) fallback engine.
  // Bypasses comb3d_board_worker & comb3d_scene_blend completely (-6,052 ALMs, -40 M20Ks, -7 DSPs).
  pal_t3d_worker #(
   .FIRST_SLOT(FIRST_SLOT),
   .LAST_SLOT(LAST_SLOT),
   .WIDTH(1020),
   .BANK_BITS(BANK_BITS),
   .REF_CNT(REF_CNT),
   .BASE(30'h04000000)
  ) worker (
   .fast_clk,
   .status_observe(observe_worker),
   .clk, .reset, .memory_ready,
   .job_valid(worker_job_valid), .job_ready(worker_job_ready),
   .job_bank, .lookup_bank, .lookup_field, .lookup_sequence, .job_epoch,
   .job_reference_valid, .job_3d_ok(sg_pair_good), .job_cancel,
   .job_done, .job_odd_active(p_parity),
   .idle(worker_idle), .fault(worker_fault),
   .out_valid, .out_ready, .out_y, .out_c, .out_good, .out_pixel, .out_slot,
   .out_parity, .out_setup, .out_field, .out_line,
   .out_desc_valid, .out_desc_good, .out_desc_vswitch, .out_desc_phase,
   .araddr, .arlen, .arsize, .arburst, .arid, .arvalid, .arready,
   .rdata, .rresp, .rid, .rlast, .rvalid, .rready
  );
  assign fault      = capture_fault || worker_fault;
  assign out_cancel = source_restart || fault;
  assign drain_idle = capture_idle && worker_idle && scene_gate_idle && !fault;
  assign doc_temp_word = {4'hC, 2'd0, doc_mode, 16'd0};
  assign doc_spat_word = {4'h9, 20'd0};
 end else begin : gen_ntsc_comb
  wire p_valid,p_ready,p_good,p_setup,p_region,p_desc_valid,p_phase_good,p_vswitch,p_scene_good;
  wire [3:0] p_scene_gain;
  wire signed [25:0] p_y;wire signed [24:0] p_c;wire [9:0] p_pixel;wire [8:0] p_slot;
  wire [63:0] p_field,p_line;wire signed [15:0] p_phase;
  wire [84:0] p_decision;wire [23:0] p_previous,p_next;
  wire signed [6:0] p_hd_delta;

  comb3d_board_worker #(.FIRST_SLOT(FIRST_SLOT),.LAST_SLOT(LAST_SLOT),.PAL_MODE(PAL_MODE)) worker(
   .fast_clk,
   .status_observe(observe_worker),
   .job_valid(worker_job_valid),.job_ready(worker_job_ready),
   .job_scene_pair_good(sg_pair_good),.job_scene_gain_even(sg_gain_even),.job_scene_gain_odd(sg_gain_odd),
   .job_dup_prev(sg_dup_prev),.job_dup_next(sg_dup_next),
   .doc_mode,.doc_temp_word,.doc_spat_word,
   .idle(worker_idle),.fault(worker_fault),
   .out_valid(p_valid),.out_ready(p_ready),.out_y(p_y),.out_c(p_c),.out_good(p_good),
   .out_pixel(p_pixel),.out_slot(p_slot),.out_parity(p_parity),.out_setup(p_setup),.out_field(p_field),.out_line(p_line),
   .out_decision(p_decision),.out_difference_previous(p_previous),.out_difference_next(p_next),.out_scene_region(p_region),
   .out_hd_delta(p_hd_delta),
   .out_scene_good(p_scene_good),.out_scene_gain(p_scene_gain),
   .desc_valid(p_desc_valid),.desc_good(p_phase_good),.desc_vswitch(p_vswitch),.desc_phase(p_phase),
   .*
  );

  // Direct 2-stage on-the-fly scene blend (eliminates comb3d_scene_store 2 MB/field DDR round-trip!).
  wire blend_cancel = source_restart || fault;
  wire blend_reset  = reset || blend_cancel;
  wire blend_valid;
  wire [31:0] blend_tag;
  comb3d_scene_blend blend(
   .clk,.reset(blend_reset),.in_valid(p_valid),.in_ready(p_ready),
   .in_decision(p_decision),.in_pair_good(p_scene_good),.in_pair_gain(p_scene_gain),
   .in_hd_delta(p_hd_delta),
   .in_tag({22'd0,p_pixel}),
   .out_valid(blend_valid),.out_ready,.out_y,.out_c,.out_good,.out_tag(blend_tag)
  );

  // Single line-start sideband metadata latch matching comb3d_scene_blend's Stage-2 transition
  // (worker holds p_slot..p_line constant until pixel 909 retires -> saves 151 FFs vs 2-stage copy!).
  wire blend_advance = !blend_valid || out_ready;
  logic        meta1_valid, meta1_first;
  logic [8:0]  meta2_slot;
  logic        meta2_parity, meta2_setup, meta2_pgood, meta2_vswitch;
  logic signed [15:0] meta2_phase;
  logic [63:0] meta2_field, meta2_line;
  always_ff @(posedge clk) begin
   if (blend_reset) begin
    meta1_valid  <= 1'b0; meta1_first  <= 1'b0;
    meta2_slot   <= 9'd0; meta2_parity <= 1'b0; meta2_setup <= 1'b0; meta2_pgood <= 1'b0; meta2_vswitch <= 1'b0;
    meta2_phase  <= 16'sd0; meta2_field <= 64'd0; meta2_line <= 64'd0;
   end else if (blend_advance) begin
    meta1_valid <= p_valid;
    if (p_valid) meta1_first <= (p_pixel == 10'd0);
    if (meta1_valid && meta1_first) begin
     meta2_slot    <= p_slot;
     meta2_parity  <= p_parity;
     meta2_setup   <= p_setup;
     meta2_pgood   <= p_phase_good;
     meta2_vswitch <= p_vswitch;
     meta2_phase   <= p_phase;
     meta2_field   <= p_field;
     meta2_line    <= p_line;
    end
   end
  end

  assign out_valid        = blend_valid && !blend_cancel;
  assign out_pixel        = blend_tag[9:0];
  assign out_slot         = meta2_slot;
  assign out_parity       = meta2_parity;
  assign out_setup        = meta2_setup;
  assign out_field        = meta2_field;
  assign out_line         = meta2_line;
  assign out_desc_valid   = out_valid && out_ready && (out_pixel == 10'd103);
  assign out_desc_good    = meta2_pgood;
  assign out_desc_vswitch = meta2_vswitch;
  assign out_desc_phase   = meta2_phase;
  assign fault            = capture_fault || worker_fault;
  assign out_cancel       = blend_cancel;
  assign drain_idle       = capture_idle && worker_idle && scene_gate_idle && !meta1_valid && !blend_valid && !fault;
 end endgenerate
 wire [7:0] observe_store = {2'b00, sg_pair_good, sg_gain_even};
 assign status_observe = {observe_store,observe_worker,observe_capture,job_cancel,job_done,worker_job_ready,worker_job_valid,scene_gate_idle,worker_idle,capture_idle,memory_ready};
endmodule
