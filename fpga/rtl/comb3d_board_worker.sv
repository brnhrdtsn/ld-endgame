// Twelve rows: three current + four temporal, with one prefetch slot per role.
module comb3d_board_worker #(
 parameter integer FIRST_SLOT=11,LAST_SLOT=260,
 parameter bit PAL_MODE=1'b0,
 localparam integer BANK_BITS = PAL_MODE ? 4 : 3,
 localparam integer REF_CNT   = PAL_MODE ? 8 : 6
)(
 output wire [7:0] status_observe,
 input logic fast_clk,
 input logic clk,reset,memory_ready,
 input wire job_valid,output wire job_ready,
 input wire [BANK_BITS-1:0] job_bank[0:REF_CNT-1],output wire [BANK_BITS-1:0] lookup_bank,input wire [63:0] lookup_field,input wire [31:0] lookup_sequence,job_epoch,
 input wire [1:0] job_scene_pair_good,input wire [REF_CNT-1:0] job_reference_valid,input wire job_cancel,
 input wire [3:0] job_scene_gain_even=4'd8,input wire [3:0] job_scene_gain_odd=4'd8,
 input wire [1:0] job_dup_prev=2'b00,input wire [1:0] job_dup_next=2'b00,
 input wire [1:0] doc_mode=2'd1,
 output wire [23:0] doc_temp_word,output wire [23:0] doc_spat_word,
 output logic job_done,output wire idle,fault,
 output wire out_valid,input wire out_ready,
 output wire signed [25:0] out_y,output wire signed [24:0] out_c,
 output wire out_good,output wire [9:0] out_pixel,
 output wire [8:0] out_slot,output wire out_parity,out_setup,
 output wire [63:0] out_field,out_line,
 output wire [84:0] out_decision,output wire [23:0] out_difference_previous,out_difference_next,
 output wire out_scene_region,
 output wire signed [6:0] out_hd_delta,
 output wire out_scene_good,output wire [3:0] out_scene_gain,
 output wire desc_valid,desc_good,output wire desc_vswitch,output wire signed [15:0] desc_phase,
 output wire [29:0] araddr,output wire [7:0] arlen,
 output wire [2:0] arsize,output wire [1:0] arburst,output wire [6:0] arid,
 output wire arvalid,input wire arready,
 input wire [255:0] rdata,input wire [1:0] rresp,input wire [6:0] rid,
 input wire rlast,rvalid,output wire rready
);
 typedef enum logic [2:0] {IDLE,INITIAL_ROWS,START_LINE,RUN_LINE,CANCEL_JOB,READ_EVEN,READ_ODD} state_t;
 state_t state;
 // Fetch both centre field IDs at startup. Row fetches subsequently
 // share the single synchronous descriptor port with no wide job mux.
 logic [63:0] centre_even,centre_odd;
 logic [1:0] scenes,dup_prev_r,dup_next_r;
 logic [3:0] scene_gains[0:1];
 localparam integer SLOT_MAX   = PAL_MODE ? 312 : 263;
 localparam logic [9:0] ACT_Y_LO = PAL_MODE ? 10'd44  : 10'd40;
 localparam logic [9:0] ACT_Y_HI = PAL_MODE ? 10'd620 : 10'd525;
 logic lookup_loaded;
 logic parity;logic [REF_CNT-1:0] references;logic [8:0] row;
 logic [1:0] heads[0:4];
 logic loading,waiting,load_mode,prefetch_complete,line_finished;
 logic [4:0] load_index;
 logic [4:0] target_slot;
 integer target_row,group_id,field_number;
 logic [11:0] slot_good,slot_phase_good,slot_vswitch,slot_setup,slot_y_in_active;
 logic signed [15:0] slot_phase[0:11];logic [63:0] slot_line[0:3];
 wire fetch_valid,fetch_ready,fetch_done,fetch_good;
 wire signed [15:0] fetch_phase;wire fetch_phase_good,fetch_vswitch,fetch_parity,fetch_setup;wire [63:0] fetch_line;
 wire reader_fault,reader_idle;
 wire fetched_identity_good=references[field_number]&&fetch_done&&fetch_good&&fetch_parity==1'(field_number);
 wire cache_write;wire [4:0] write_slot;wire [8:0] write_address;wire [79:0] write_data;wire [15:0] residual_data;
 wire cache_read,donor_read;wire [1:0] cache_micro;wire [9:0] cache_x;wire [39:0] cache_q[0:11];wire [7:0] original_res_word;
 wire signed [5:0] original_residual=$signed(original_res_word[5:0]);
 wire original_repaired=original_res_word[6];
 wire original_shallow=original_res_word[7];
 wire [19:0] row_data[0:16];wire [16:0] row_valid,row_phase_good,row_vswitch;wire signed [15:0] row_phase[0:16];
 logic [4:0] map[0:16];
 wire [2:0] donor_read_slot=(cache_micro==2'd0)?map[6][2:0]:(cache_micro==2'd1)?map[9][2:0]:(cache_micro==2'd2)?map[12][2:0]:map[15][2:0];
 wire [2:0] res_read_slot=(cache_micro==2'd1)?map[1][2:0]:(cache_micro==2'd2)?map[3][2:0]:map[2][2:0];
 wire [1:0] donor_flag_word;
 logic df_m1_r,df_p1_r,df_m2_r,up_rep_r,dn_rep_r;
 wire [3:0] donor_repaired={donor_flag_word[0],df_m2_r,df_p1_r,df_m1_r};
 wire [1:0] vert_repaired={dn_rep_r,up_rep_r};
 logic [1:0] doc_mode_r;
 logic [19:0] doc_temp_px,doc_spat_px;
 wire line_doc_temp_hit,line_doc_spat_hit;
 assign doc_temp_word={4'hC,doc_mode_r,doc_mode,doc_temp_px[19:4]};
 assign doc_spat_word={4'h9,4'd0,doc_spat_px[19:4]};
 wire line_ready,line_done,line_fault;wire [31:0] elapsed_clocks;
 // In PAL_MODE, swapping 1 & 2 yields exact delta_k = -312 for t-1 (group 1) and +312 for t+1 (group 2):
 // 312 * 283.7516 = 88530.4992 turns (180 +- 0.288 deg) with SAME V-switch ((-1)^312 = +1)!
 function automatic integer centre_row(input integer group_number);
  case(group_number)
   1:return PAL_MODE ? (int'(row)+(parity?1:0)) : (int'(row)-(parity?0:1));
   2:return PAL_MODE ? (int'(row)-(parity?0:1)) : (int'(row)+(parity?1:0));
   default:return int'(row);
  endcase
 endfunction
 always_comb begin
  for(int i=0;i<17;i++)map[i]=0;
  for(int i=0;i<3;i++)map[i+1]=5'(2'(heads[0]+2'(i)));
  for(int g=1;g<5;g++)map[3+g*3]=5'(4+(g-1)*2+int'(heads[g][0]));
  if(!load_mode)begin
   group_id=load_index<3?0:1+int'(load_index)-3;
   target_slot=load_index<3?load_index:5'(4+(group_id-1)*2);
   target_row=centre_row(group_id)+(group_id==0?int'(load_index)-1:0);
  end else begin
   group_id=int'(load_index);
   target_slot=group_id==0?5'(2'(heads[0]+2'd3)):5'(4+(group_id-1)*2+int'(!heads[group_id][0]));
   target_row=centre_row(group_id)+(group_id==0?2:1);
  end
  case(group_id)
   0:field_number=2+int'(parity);
   1:field_number=PAL_MODE ? (parity ? 2 : 7) : (1+int'(parity));
   2:field_number=PAL_MODE ? (parity ? 6 : 3) : (3+int'(parity));
   3:field_number=int'(parity);
   default:field_number=4+int'(parity);
  endcase
 end
 assign lookup_bank=state==IDLE?job_bank[2]:state==READ_EVEN?job_bank[3]:job_bank[field_number];
 always_ff @(posedge clk)begin
  if(state==READ_EVEN)centre_even<=lookup_field;
  if(state==READ_ODD)centre_odd<=lookup_field;
 end
 assign fetch_valid=lookup_loaded&&loading&&!waiting&&!job_cancel&&target_row>=0&&target_row<SLOT_MAX&&references[field_number];
 wire load_finished=loading&&((!waiting&&(target_row<0||target_row>=SLOT_MAX||!references[field_number]))||(waiting&&fetch_done));
 assign job_ready=state==IDLE&&!reset&&memory_ready&&!fault;
 assign idle=state==IDLE&&reader_idle&&line_ready;
 assign fault=reader_fault||line_fault;
 comb3d_reuse_reader #(
  .WIDTH(PAL_MODE ? 1020 : 910),
  .BANK_BITS(BANK_BITS),
  .BASE(PAL_MODE ? 30'h04000000 : 30'h02000000)
 ) reader(.clk,.reset,.memory_ready,.fetch_valid,.fetch_ready,
  .fetch_bank(job_bank[field_number]),.fetch_row(9'(target_row)),.fetch_slot(target_slot),
  .fetch_field(lookup_field),.fetch_generation({job_epoch,lookup_sequence}),
  .fetch_done,.fetch_good,.fetch_ack(fetch_done),.fetch_phase,.fetch_phase_good,.fetch_vswitch,.fetch_parity,.fetch_setup,.fetch_line,
  .cache_valid(cache_write),.cache_slot(write_slot),.cache_address(write_address),.cache_data(write_data),.cache_residual(residual_data),
  .fault(reader_fault),.idle(reader_idle),.*);
 comb3d_reuse_cache cache(.clk,.write(cache_write),.write_slot,.write_address,.write_data,.read(cache_read),.read_address(cache_x),.q(cache_q));
 comb3d_residual_cache residual(.clk,.write(cache_write&&write_slot<4),.write_slot(write_slot[2:0]),.write_address,
  .write_data(residual_data),.read(donor_read),.read_slot(res_read_slot),.read_address(cache_x),.q(original_res_word));
 comb3d_donor_flags_cache donor_flags(.clk,.write(cache_write&&write_slot>=5'd4&&write_slot<5'd12),.write_slot(write_slot[2:0]),.write_address,
  .write_data({residual_data[15:14],residual_data[7:6]}),.read(donor_read),.read_slot(donor_read_slot),.read_address(cache_x),.q(donor_flag_word));
 wire [19:0] cached_c2[0:6];
 localparam integer CENTRE[0:6]='{2,1,3,6,9,12,15};
 for(genvar i=0;i<17;i++)begin: mapped_rows
  assign row_data[i]=cache_q[map[i]][19:0];assign row_valid[i]=slot_good[map[i]];
  assign row_phase[i]=slot_phase[map[i]];assign row_vswitch[i]=slot_vswitch[map[i]];
  assign row_phase_good[i]=slot_phase_good[map[i]]&&slot_good[map[i]]&&slot_y_in_active[map[i]];
 end
 for(genvar i=0;i<7;i++)assign cached_c2[i]={cache_q[map[CENTRE[i]]][39]&&slot_good[map[CENTRE[i]]],cache_q[map[CENTRE[i]]][38:20]};
 comb3d_board_line #(
  .WIDTH(PAL_MODE ? 1020 : 910),
  .ACTIVE_START(PAL_MODE ? 60 : 134),
  .ACTIVE_END(PAL_MODE ? 1012 : 894),
  .PAL_MODE(PAL_MODE)
 ) line_engine(.fast_clk,.clk,.reset(reset||job_cancel),.start(state==START_LINE&&line_ready&&!job_cancel),.ready(line_ready),
  .cached_c2,.row_data,.row_valid,.row_phase_good,.row_vswitch,.row_phase,.original_residual,.original_repaired,.original_shallow,.donor_repaired,.vert_repaired,.doc_mode(doc_mode_r),.scene_pair_good(scenes[parity]),
  .dup_prev(dup_prev_r[parity]),.dup_next(dup_next_r[parity]),
  .out_decision,.out_difference_previous,.out_difference_next,.out_scene_region,.out_hd_delta,.out_doc_temp_hit(line_doc_temp_hit),.out_doc_spat_hit(line_doc_spat_hit),
  .cache_read,.donor_read,.cache_micro,.cache_x,.out_valid,.out_ready,.out_y,.out_c,.out_good,.out_pixel,.done(line_done),.fault(line_fault),.elapsed_clocks);
 assign out_slot=row;assign out_parity=parity;assign out_field=parity?centre_odd:centre_even;
 assign out_scene_good=scenes[parity];assign out_scene_gain=scene_gains[parity];
 assign out_line=slot_good[map[2]]?slot_line[2'(map[2])]:(out_field^{55'h40000000000000,row});
 assign out_setup=slot_setup[map[2]];
 assign desc_valid=out_valid&&out_ready&&out_pixel==103;
 assign desc_good=slot_good[map[2]]&&slot_phase_good[map[2]];
 assign desc_vswitch=slot_vswitch[map[2]];
 assign desc_phase=slot_phase[map[2]];
 wire [9:0] target_y = {9'(target_row), 1'(field_number)};
 always_ff @(posedge clk)begin
  if(reset)begin
   lookup_loaded<=0;state<=IDLE;references<=0;parity<=0;row<=9'(FIRST_SLOT);loading<=0;waiting<=0;load_mode<=0;load_index<=0;
   prefetch_complete<=0;line_finished<=0;slot_good<=0;slot_phase_good<=0;slot_vswitch<=0;slot_setup<=0;slot_y_in_active<=0;scenes<=0;dup_prev_r<=2'b00;dup_next_r<=2'b00;scene_gains[0]<=4'd0;scene_gains[1]<=4'd0;job_done<=0;
   for(int j=0;j<5;j++)heads[j]<=0;
   for(int j=0;j<12;j++)slot_phase[j]<=0;
   for(int j=0;j<4;j++)slot_line[j]<=0;
   df_m1_r<=1'b0;df_p1_r<=1'b0;df_m2_r<=1'b0;up_rep_r<=1'b0;dn_rep_r<=1'b0;
   doc_mode_r<=2'd1;doc_temp_px<=20'd0;doc_spat_px<=20'd0;
  end else begin
   job_done<=0;
   if(out_valid&&out_ready)begin
    if(line_doc_temp_hit)doc_temp_px<=doc_temp_px+20'd1;
    if(line_doc_spat_hit)doc_spat_px<=doc_spat_px+20'd1;
   end
   if(donor_read)begin
    if(cache_micro==2'd1)df_m1_r<=donor_flag_word[0];
    if(cache_micro==2'd2)begin df_p1_r<=donor_flag_word[0];up_rep_r<=original_res_word[6];end
    if(cache_micro==2'd3)begin df_m2_r<=donor_flag_word[0];dn_rep_r<=original_res_word[6];end
   end
   lookup_loaded<=loading&&!load_finished;
   if(fetch_valid&&fetch_ready)begin waiting<=1;slot_good[target_slot]<=0;end
   if(load_finished)begin
    waiting<=0;
    slot_good[target_slot]<=fetched_identity_good;
    slot_phase_good[target_slot]<=fetched_identity_good&&fetch_phase_good;
    slot_vswitch[target_slot]<=fetch_done&&fetch_vswitch;
    slot_setup[target_slot]<=fetch_done&&fetch_setup;
    slot_phase[target_slot]<=fetch_done?fetch_phase:16'sd0;
    slot_y_in_active[target_slot]<=(target_y>=ACT_Y_LO)&&(target_y<ACT_Y_HI);
    if(target_slot<4)slot_line[target_slot[1:0]]<=fetch_done?fetch_line:64'd0;
    if((!load_mode&&load_index==6)||(load_mode&&load_index==4))begin
     loading<=0;
     if(load_mode)prefetch_complete<=1;else state<=START_LINE;
    end else load_index<=load_index+5'd1;
   end
   case(state)
    IDLE:if(job_valid&&job_ready)begin
     scenes<=job_scene_pair_good;dup_prev_r<=job_dup_prev;dup_next_r<=job_dup_next;scene_gains[0]<=job_scene_gain_even;scene_gains[1]<=job_scene_gain_odd;references<=job_reference_valid;parity<=!job_reference_valid[2];row<=9'(FIRST_SLOT);slot_good<=0;slot_phase_good<=0;slot_y_in_active<=0;
     for(int j=0;j<5;j++)heads[j]<=0;
     loading<=0;waiting<=0;load_mode<=0;load_index<=0;state<=READ_EVEN;
    end
    READ_EVEN:state<=READ_ODD;
    READ_ODD:begin loading<=1;load_mode<=0;load_index<=0;state<=INITIAL_ROWS;end
    START_LINE:if(line_ready)begin
     doc_mode_r<=doc_mode;
     state<=RUN_LINE;line_finished<=0;prefetch_complete<=row==LAST_SLOT;
     if(row<LAST_SLOT)begin loading<=1;load_mode<=1;load_index<=0;end
    end
    RUN_LINE:begin
     if(line_done)line_finished<=1;
     if((line_finished||line_done)&&prefetch_complete&&!loading&&!waiting)begin
      if(row<LAST_SLOT)begin
       row<=row+9'd1;heads[0]<=heads[0]+2'd1;
       for(int j=1;j<5;j++)heads[j]<={1'b0,!heads[j][0]};
       state<=START_LINE;
      end else if(!parity&&references[3])begin
       parity<=1;row<=9'(FIRST_SLOT);slot_good<=0;slot_phase_good<=0;slot_y_in_active<=0;
       for(int j=0;j<5;j++)heads[j]<=0;
       loading<=1;load_mode<=0;load_index<=0;state<=INITIAL_ROWS;
      end else begin state<=IDLE;job_done<=1;end
     end
    end
    CANCEL_JOB:if(reader_idle&&(!waiting||fetch_done))begin state<=IDLE;waiting<=0;job_done<=1;end
    default:begin end
   endcase
   if(job_cancel&&state!=IDLE)begin
    loading<=0;state<=CANCEL_JOB;
    if(reader_idle&&(!waiting||fetch_done))begin state<=IDLE;waiting<=0;job_done<=1;end
   end
  end
 end
assign status_observe={reader_fault,line_fault,loading,waiting,job_cancel,state};
endmodule
