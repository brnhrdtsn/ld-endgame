// Nonblocking qualified-line capture. Source resets invalidate ownership while
// already-issued DDR writes finish through their normal B-response fence.
module comb3d_board_ingest #(
 parameter bit PAL_MODE=1'b0,
 parameter integer PAL_REF_CNT=8,
 localparam integer BANK_BITS = PAL_MODE ? 4 : 3,
 localparam integer REF_CNT   = PAL_MODE ? PAL_REF_CNT : 6
)(
 output wire [7:0] status_observe,
 input logic clk,reset,source_restart,memory_ready,finish,
 input logic in_valid,output wire in_ready,
 input wire signed [18:0] in_c2,input wire in_c2_good,
 input logic signed [23:0] in_sample,input logic in_good,in_known,in_parity,in_setup,input wire in_repaired=1'b0,input wire in_shallow=1'b0,
 input logic [63:0] in_field,in_line,input logic [8:0] in_slot,input logic [9:0] in_pixel,
 input logic desc_valid,desc_good,input logic desc_vswitch=1'b0,input logic signed [15:0] desc_phase,input logic [63:0] desc_line,
 output wire job_valid,input wire job_ready,
 output wire [BANK_BITS-1:0] job_bank[0:REF_CNT-1],input wire [BANK_BITS-1:0] lookup_bank,output wire [63:0] lookup_field,output wire [31:0] lookup_sequence,
 output wire [31:0] job_epoch,output wire [REF_CNT-1:0] job_reference_valid,input wire job_done,job_odd_active,output wire job_cancel,
 output wire [31:0] dropped_fields,dropped_lines,
 output wire fault,protocol_error,drain_idle,
 output wire cap_scene_new_field,cap_scene_valid,output wire [BANK_BITS-1:0] cap_scene_bank,
 output wire [8:0] cap_scene_slot,output wire [9:0] cap_scene_pixel,
 output wire signed [23:0] cap_scene_sample,output wire cap_scene_good,
 output wire [29:0] awaddr,output wire [7:0] awlen,
 output wire [2:0] awsize,output wire [1:0] awburst,output wire [6:0] awid,
 output wire awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,output wire wlast,wvalid,input wire wready,
 input wire [1:0] bresp,input wire [6:0] bid,input wire bvalid,output wire bready
);
 localparam logic [8:0] SLOT_MAX   = PAL_MODE ? 9'd312 : 9'd263;
 localparam logic [8:0] CLOSE_SLOT = PAL_MODE ? 9'd310 : 9'd261;
 localparam logic [9:0] LAST_PX    = PAL_MODE ? 10'd1019 : 10'd909;
 logic seen,active,closing,seal_request,active_parity,have_slot;
 logic [63:0] seen_field,active_field;
 logic [8:0] last_slot;
 logic row_admitted;
 wire accepted=in_valid&&in_ready;
 wire boundary=in_valid&&in_known&&in_pixel==0&&active&&in_field!=active_field&&!source_restart;
 wire new_field=accepted&&in_known&&in_pixel==0&&(!seen||in_field!=seen_field)&&!source_restart;
 wire capture_ready;wire [BANK_BITS-1:0] capture_bank;wire [63:0] capture_generation;
 wire seal_ready,seal_done,seal_good,writer_idle,owner_busy;
 wire accept_field=new_field&&capture_ready&&memory_ready&&!fault;
 wire belongs=(active&&in_field==active_field&&!closing)||accept_field;
 wire ordered_slot=accept_field||!have_slot||in_slot>last_slot;
 wire line_ready;
 wire new_row=accepted&&in_pixel==0&&in_known&&belongs&&ordered_slot&&
  (accept_field||in_parity==active_parity)&&in_slot<SLOT_MAX&&!source_restart;
 wire admitted=(in_pixel==0)?(new_row&&line_ready):row_admitted;
 // The producer's raw pages absorb a short field fence. A new field cannot
 // overtake the final B response of the old field when slot261 is absent.
 assign in_ready=!reset&&!source_restart&&!closing&&!seal_request&&!seal_done&&
  (!active||in_field==active_field);
 comb3d_board_owner #(
  .MIN_FIELD_SAMPLES(PAL_MODE ? 64'd700000 : 64'd500000),
  .MAX_FIELD_SAMPLES(PAL_MODE ? 64'd900000 : 64'd850000),
  .PAL_MODE(PAL_MODE),
  .PAL_REF_CNT(PAL_REF_CNT)
 ) owner(.clk,.reset,.source_restart,.finish,.capture_start(new_field),.capture_ready,
  .capture_field(in_field),.capture_parity(in_parity),.capture_bank,.capture_generation,
  .capture_sealed(seal_done),.capture_good(seal_good),.job_valid,.job_ready,.job_bank,.lookup_bank,.lookup_field,.lookup_sequence,.job_epoch,.job_reference_valid,
  .job_done,.job_odd_active,.job_cancel,.dropped_fields,.busy(owner_busy),.protocol_error);
 comb3d_reuse_writer #(
  .WIDTH(PAL_MODE ? 1020 : 910),
  .BANK_BITS(BANK_BITS),
  .BASE(PAL_MODE ? 30'h04000000 : 30'h02000000),
  .PAL_PACK8(PAL_MODE)
 ) writer(.clk,.reset,.memory_ready,
  .line_start(new_row),.line_ready,.line_bank(capture_bank),.line_row(in_slot),
  .line_id(in_line),.line_field(in_field),.line_generation(capture_generation),
  .line_parity(in_parity),.line_known(in_known),.line_setup(in_setup),
  .pixel_valid(accepted&&belongs&&admitted&&!source_restart),.pixel_x(in_pixel),.pixel_sample(in_sample),.pixel_good(in_good),.pixel_repaired(in_repaired),.pixel_shallow(in_shallow),.pixel_c2(in_c2),.pixel_c2_good(in_c2_good),
  .desc_valid,.desc_good,.desc_vswitch,.desc_phase,.desc_line,.abort_line(source_restart),
  .seal_valid(seal_request),.seal_ready,.seal_done,.seal_good,.seal_ack(seal_done),
  .dropped_lines,.fault,.idle(writer_idle),.*);
 assign drain_idle=!active&&!owner_busy&&writer_idle&&!seal_request&&!in_valid;
 assign cap_scene_new_field=accept_field;
 assign cap_scene_valid=accepted&&belongs&&admitted&&!source_restart;
 assign cap_scene_bank=capture_bank;
 assign cap_scene_slot=in_slot;
 assign cap_scene_pixel=in_pixel;
 assign cap_scene_sample=in_sample;
 assign cap_scene_good=in_good;
 always_ff @(posedge clk)begin
  if(reset)begin
   seen<=0;active<=0;closing<=0;seal_request<=0;seen_field<=0;active_field<=0;
   active_parity<=0;have_slot<=0;last_slot<=0;row_admitted<=0;
  end else begin
   if(new_field)begin
    seen<=1;seen_field<=in_field;
    if(accept_field)begin active<=1;active_field<=in_field;active_parity<=in_parity;have_slot<=0;closing<=0;end
    else if(active&&!closing)begin seal_request<=1;closing<=1;end
   end
   if(accepted&&in_pixel==0)row_admitted<=new_row&&line_ready;
   if(new_row)begin have_slot<=1;last_slot<=in_slot;end
   if(active&&!closing&&((accepted&&belongs&&in_slot==CLOSE_SLOT&&in_pixel==LAST_PX)||boundary||
      (finish&&!in_valid)||source_restart))begin seal_request<=1;closing<=1;end
   if(seal_request&&seal_ready)seal_request<=0;
   if(seal_done)begin active<=0;closing<=0;row_admitted<=0;end
   if(source_restart)begin seen<=0;row_admitted<=0;end
  end
 end
assign status_observe={fault,1'b0,active,closing,seal_request,seal_done,capture_ready,owner_busy};
endmodule
