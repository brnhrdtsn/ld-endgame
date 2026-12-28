// Capture raw rows without source backpressure, then compute spatial C2 once.
// Six pages share capture, dropout repair and the original C2 raster. Source restart
// discards these local pages; it never resets downstream AXI transactions.
module comb3d_board_preprocess #(
 parameter integer WIDTH=910,ACTIVE_START=134,ACTIVE_END=894,FIRST_LINE=40,LAST_LINE=525,DESCRIPTOR_TIMEOUT=8191,
 parameter bit PAL_MODE=1'b0
)(
 input wire fast_clk,clk,reset,source_restart,finish,abort_capture,
 input wire meta_valid,meta_known,meta_parity,
 input wire [63:0] meta_line,meta_field,input wire [8:0] meta_slot,
 input wire in_valid,input wire signed [23:0] in_sample,
 input wire rf_mask_q, input wire rf_shallow_q=1'b0, input wire in_good,in_known,in_parity,in_setup,
 input wire [63:0] in_field,in_line,input wire [8:0] in_slot,input wire [9:0] in_pixel,
 input wire sync_tip_valid=1'b0,input wire sync_tip_good=1'b0,input wire [3:0] sync_tip_idx=4'd0,input wire signed [23:0] sync_tip_sample=24'sd0,
 input wire desc_valid,desc_good,input wire desc_vswitch=1'b0,input wire signed [15:0] desc_phase,input wire [63:0] desc_line,
 output wire out_valid,input wire out_ready,output wire signed [23:0] out_sample,
 output wire out_good,out_repaired,out_shallow,out_known,out_parity,out_setup,
 output wire [63:0] out_field,out_line,output wire [8:0] out_slot,output wire [9:0] out_pixel,
 output wire signed [18:0] out_c2,output wire out_c2_good,
 output wire out_desc_valid,out_desc_good,output wire out_desc_vswitch,output wire signed [15:0] out_desc_phase,
 output wire out_finish,output wire idle,output logic [31:0] dropped_lines,
 output wire [8:0] out_luma_gain_q8
);
 localparam logic [9:0] X_GUARD_LO  = PAL_MODE ? 10'd55   : 10'd129;
 localparam logic [9:0] X_GUARD_HI  = PAL_MODE ? 10'd1003 : 10'd893;
 localparam logic [9:0] X_BRIGHT_LO = PAL_MODE ? 10'd80   : 10'd152;
 localparam logic [9:0] X_BRIGHT_HI = PAL_MODE ? 10'd992  : 10'd872;
 localparam logic [9:0] X_LEVEL_HI  = PAL_MODE ? 10'd1019 : 10'd901;
 localparam logic [8:0] SLOT_ACT_LO = PAL_MODE ? 9'd22    : 9'd21;
 localparam logic [8:0] SLOT_ACT_HI = PAL_MODE ? 9'd309   : 9'd260;
 localparam logic [8:0] SLOT_MAX    = PAL_MODE ? 9'd312   : 9'd263;
 // Register the pixel stream; once-per-line meta/desc payloads latch directly into m_*/d_* (-220 FFs).
 logic q_finish, q_abort_capture, q_meta_valid, q_in_valid, q_in_good, q_in_setup, q_desc_valid;
 logic [63:0] q_in_line;
 logic signed [23:0] q_in_sample;
 logic [9:0] q_in_pixel;
 always_ff @(posedge clk) begin
  q_finish <= finish && !reset && !source_restart;
  q_abort_capture <= abort_capture && !reset && !source_restart;
  q_meta_valid <= meta_valid && !reset && !source_restart;
  q_in_valid <= in_valid && !reset && !source_restart;
  q_in_good <= in_good;
  q_in_setup <= in_setup;
  q_desc_valid <= desc_valid && !reset && !source_restart;
  q_in_line <= in_line;
  q_in_sample <= in_sample;
  q_in_pixel <= in_pixel;
 end
 logic [5:0] occupied,complete,phase_good,phase_seen,meta_seen,known,locked;
 logic [12:0] age[0:5];
 logic signed [15:0] output_phase;logic output_phase_good,output_vswitch;
 logic [2:0] wp,rp,cap_page;
 logic cap,busy,feeding,micro,flush;
 logic [9:0] expected_x;logic [11:0] column;
 logic [2:0] field_key[0:5];logic [8:0] slots[0:5];
 logic [5:0] parities,setups,vswitches;
 logic signed [15:0] phases[0:5];
 logic [5:0] later_completed;
 wire restart=reset||source_restart;
 function automatic logic [2:0] following(input logic [2:0] page);
  return page==5?3'd0:page+3'd1;
 endfunction
 function automatic logic [2:0] preceding(input logic [2:0] page);
  return page==0?3'd5:page-3'd1;
 endfunction
 wire [2:0] prev_page=preceding(rp),next_page=following(rp);
 typedef enum logic [2:0] {WAIT_ROW,FIND_DONORS,MASK_READ,RAW_READ,APPLY_REPAIR} repair_state_t;
 repair_state_t repair_state;
 logic [2:0] repair_page;
 logic [5:0] repaired,dirty;
 logic [9:0] repair_x;
 wire start_row=q_in_valid&&q_in_pixel==0&&!restart&&!q_abort_capture;
 wire accept_row=start_row&&!cap&&!occupied[wp];
 wire selected_cap=cap||accept_row;
 wire [2:0] write_page=cap?cap_page:wp;
 wire ordered=q_in_pixel==(accept_row?10'd0:expected_x)&&q_in_pixel<WIDTH;
 wire write_sample=q_in_valid&&selected_cap&&ordered&&!restart&&!q_abort_capture;
 wire rf_bad = rf_mask_q && q_in_pixel >= X_GUARD_LO && q_in_pixel < X_GUARD_HI;
 wire rf_shallow_px = rf_shallow_q && !rf_bad && q_in_pixel >= X_GUARD_LO && q_in_pixel < X_GUARD_HI;
 wire shallow_q;
 logic [5:0] contains_picture;
 logic [1:0] bright_count;
 wire bright_probe = write_sample && !rf_bad && q_in_good &&
     q_in_pixel >= X_BRIGHT_LO && q_in_pixel < X_BRIGHT_HI && q_in_pixel[2:0] == 0 &&
     $signed(q_in_sample) > 24'sd98304;
 always_ff @(posedge clk) begin
     if (accept_row) begin
         contains_picture[wp] <= 0;
         bright_count <= 0;
     end else if (bright_probe) begin
         if (&bright_count) contains_picture[write_page] <= 1;
         else bright_count <= bright_count + 1'b1;
     end
 end
 wire advance=!out_valid||out_ready;
 wire current_closed=complete[rp]&&((meta_seen[rp]&&phase_seen[rp])||age[rp]>=DESCRIPTOR_TIMEOUT||flush);
 wire next_closed=complete[next_page]&&((meta_seen[next_page]&&phase_seen[next_page])||age[next_page]>=DESCRIPTOR_TIMEOUT||flush);
 wire next_available=next_closed&&repaired[next_page];
 wire no_next=!complete[next_page]&&(flush||(later_completed[rp]&&!occupied[next_page]));
 wire scan_idle;
 wire advance_row=!busy&&repair_state==WAIT_ROW&&scan_idle&&current_closed&&repaired[rp]&&(next_available||no_next)&&!restart;
 wire launch=advance_row&&meta_seen[rp]&&known[rp];
 wire skip_row=advance_row&&!(meta_seen[rp]&&known[rp]);
 logic [1:0] pal_tag_wait;
 logic       pal_rd_v, pal_out_v;
 logic [9:0] pal_rd_col, pal_out_px;
 logic [26:0] pal_out_word;
 wire cache_read=PAL_MODE ? (busy&&feeding&&advance&&(pal_tag_wait==2'd0)&&column<WIDTH)
                          : (busy&&feeding&&advance&&!micro&&column<WIDTH);
 // Pack 4 consecutive horizontal pixels per 4-bit word (2048x4 = 1 single M20K instead of 4 M20Ks!).
 logic [2:0] shallow_nib;
 logic [1:0] shallow_col_q;
 wire [3:0] shallow_word_q;
 wire shallow_wr_en = write_sample && (q_in_pixel[1:0] == 2'd3 || q_in_pixel == WIDTH - 1);
 wire [3:0] shallow_wr_data = {
  (q_in_pixel[1:0] == 2'd3) ? rf_shallow_px : 1'b0,
  (q_in_pixel[1:0] == 2'd2) ? rf_shallow_px : shallow_nib[2],
  (q_in_pixel[1:0] == 2'd1) ? rf_shallow_px : shallow_nib[1],
  (q_in_pixel[1:0] == 2'd0) ? rf_shallow_px : shallow_nib[0]
 };
 always_ff @(posedge clk) begin
  if (write_sample) begin
   if (q_in_pixel[1:0] == 2'd0) shallow_nib <= {2'b00, rf_shallow_px};
   else if (q_in_pixel[1:0] == 2'd1) shallow_nib[1] <= rf_shallow_px;
   else if (q_in_pixel[1:0] == 2'd2) shallow_nib[2] <= rf_shallow_px;
  end
  if (cache_read) shallow_col_q <= column[1:0];
 end
 altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
  .ram_block_type("M20K"),.width_a(4),.widthad_a(11),.numwords_a(2048),
  .width_b(4),.widthad_b(11),.numwords_b(2048),.width_byteena_a(1),
  .address_reg_b("CLOCK0"),.outdata_reg_b("UNREGISTERED"),
  .read_during_write_mode_mixed_ports("DONT_CARE"),.lpm_type("altsyncram")) shallow_pages(
  .clock0(clk),.clock1(),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
  .aclr0(1'b0),.aclr1(1'b0),.address_a({write_page,q_in_pixel[9:2]}),.address_b({rp,column[9:2]}),
  .addressstall_a(1'b0),.addressstall_b(!cache_read),.byteena_a(1'b1),.byteena_b(1'b1),
  .data_a(shallow_wr_data),.data_b(4'd0),.wren_a(shallow_wr_en),.wren_b(1'b0),
  .rden_a(1'b1),.rden_b(1'b1),.q_a(),.q_b(shallow_word_q),.eccstatus());
 assign shallow_q = shallow_word_q[shallow_col_q];
 wire [26:0] raw_q[0:5];
 wire mask_write,mask_data;wire [9:0] mask_x;
 tbc_pixel_mask #(.PAL_MODE(PAL_MODE)) mask_filter(.clk,.reset(restart),.write_pixel(write_sample),.x(q_in_pixel),
   .sample(q_in_sample),.mask_write,.mask_x,.damaged(mask_data));
 // Bit 25 holds the completed horizontal mask for x-16. One read at x+16
 // supplies it without a second mask RAM. Bit 26 excludes a repaired donor.
 wire [2:0] next_repair=following(repair_page),future_page=following(next_repair);
 wire future_metadata=complete[future_page]&&(meta_seen[future_page]||age[future_page]>=DESCRIPTOR_TIMEOUT)
   &&complete[next_repair]&&(meta_seen[next_repair]||age[next_repair]>=DESCRIPTOR_TIMEOUT);
 wire begin_repair=!busy&&!advance_row&&repair_state==WAIT_ROW&&!restart&&complete[repair_page]&&
   !repaired[repair_page]&&(meta_seen[repair_page]||age[repair_page]>=DESCRIPTOR_TIMEOUT||flush)&&
   (future_metadata||flush);
 wire needs_repair=dirty[repair_page]&&known[repair_page]&&slots[repair_page]>=SLOT_ACT_LO&&slots[repair_page]<=SLOT_ACT_HI;
 logic [1:0] same_picture, donor_pic; logic [2:0] donor[0:1];logic [1:0] donor_valid;
 logic [2:0] mask_bits;
 // Row identity is inspected once per damaged row. One descriptor read and
 // comparator suffice for all six pages; the results are held through the scan.
 logic [2:0] scan_page;
 logic [2:0] wanted_field;
 logic wanted_parity;
 logic [9:0] wanted_above,wanted_below;
 wire same_identity=occupied[scan_page]&&meta_seen[scan_page]&&known[scan_page]&&
    field_key[scan_page]==wanted_field&&parities[scan_page]==wanted_parity;
 wire [2:0] prev_repair=preceding(repair_page);
 always_ff @(posedge clk)begin
  if(begin_repair&&needs_repair)begin
   scan_page<=0;donor_valid<=0;donor_pic<=0;wanted_field<=field_key[repair_page];wanted_parity<=parities[repair_page];
   wanted_above<={1'b0,slots[repair_page]}-10'd2;wanted_below<={1'b0,slots[repair_page]}+10'd2;
  end else if(repair_state==FIND_DONORS)begin
   if(same_identity && slots[scan_page]>=SLOT_ACT_LO && slots[scan_page]<=SLOT_ACT_HI)begin
    if((scan_page==prev_repair || scan_page==preceding(prev_repair)) && slots[scan_page]==wanted_above)
     begin donor[0]<=scan_page;same_picture[0]<=contains_picture[scan_page]==contains_picture[repair_page];donor_pic[0]<=contains_picture[scan_page];donor_valid[0]<=1;end
    if((scan_page==next_repair || scan_page==future_page) && slots[scan_page]==wanted_below)
     begin donor[1]<=scan_page;same_picture[1]<=contains_picture[scan_page]==contains_picture[repair_page];donor_pic[1]<=contains_picture[scan_page];donor_valid[1]<=1;end
   end
   scan_page<=scan_page+3'd1;
  end
 end
 // The repair pass and the spatial comb own the read port at different
 // times. Select three physical words once and feed both consumers.
 wire repairing = repair_state!=WAIT_ROW;
 wire [2:0] selected_page[0:2];
 assign selected_page[0]=repairing?donor[0]:prev_page;
 assign selected_page[1]=repairing?repair_page:rp;
 assign selected_page[2]=repairing?donor[1]:next_page;
 wire [26:0] selected_word[0:2];
 for(genvar lane=0;lane<3;lane++)begin: read_lane
  assign selected_word[lane]=raw_q[selected_page[lane]];
 end
 wire [26:0] above_raw_now=selected_word[0],centre_raw=selected_word[1],below_raw_now=selected_word[2];
 // In PAL_MODE, slot+-2 has 180-deg opposite chroma (+V same V-switch). Delaying above/below
 // by 2 sequential repair_x samples (180 deg @ 4*fsc) restores 0.00-deg in-phase composite donors!
 logic [26:0] above_d1, above_d2, below_d1, below_d2;
 logic [1:0]  pal_donor_m1, pal_donor_m2;
 logic [1:0]  pal_donor_warm;
 wire [26:0]  above_raw = (PAL_MODE && pal_donor_warm == 2'd2) ? above_d2 : (PAL_MODE ? 27'd0 : above_raw_now);
 wire [26:0]  below_raw = (PAL_MODE && pal_donor_warm == 2'd2) ? below_d2 : (PAL_MODE ? 27'd0 : below_raw_now);
 // RF mask is registered alongside q_in_pixel by the synchronous mask RAM.

 // A black border is a valid video donor for the legacy invalid-pixel
 // path. For RF-only concealment restrict each vertical donor to the same
 // side of any letterbox border as the center, while still allowing a single
 // surviving same-picture vertical donor or horizontal 4*fsc donor on top/bottom
 // active rows and letterbox edges.
 wire rf_only = !mask_bits[0] && centre_raw[24] && centre_raw[26];
 // If both slot-2 and slot+2 donors contain picture, repair_page cannot be a top/bottom
 // letterbox border (its bright pixels were simply hidden by rf_bad on a dark scene).
 wire both_donors_pic = donor_valid[0] && donor_valid[1] && donor_pic[0] && donor_pic[1];
 wire above_pic_ok = same_picture[0] || both_donors_pic;
 wire below_pic_ok = same_picture[1] || both_donors_pic;
 wire above_ok=donor_valid[0]&&!mask_bits[1]&&!above_raw[26]&&above_raw[24]&&(!rf_only||above_pic_ok);
 wire below_ok=donor_valid[1]&&!mask_bits[2]&&!below_raw[26]&&below_raw[24]&&(!rf_only||below_pic_ok);
 // Multi-line radial scratch fallback: slot-2 (donor[0]) was already repaired two lines
 // earlier from an in-phase (2H = 0 deg) ancestor, so when both clean vertical donors are
 // damaged, reuse repaired above_raw rather than leaving pixels >32 px unrepaired.
 wire above_rep_ok=!above_ok&&!below_ok&&donor_valid[0]&&above_raw[24]&&(!rf_only||above_pic_ok);
 wire above_use=above_ok||above_rep_ok;
 wire [24:0] fixed_sample;
 // 4-phase (4*fsc) horizontal donor cache for top-of-field multi-line scratches where
 // even repaired slot-2 donor is unavailable. Bounded to 8 subcarrier cycles (32 px).
 (* ramstyle="logic" *) logic [24:0] h_donor[0:3] = '{default: '0};
 logic [3:0] h_donor_valid;
 logic [3:0] h_donor_age[0:3];
 wire [1:0] h_phase = repair_x[1:0];
 wire h_ok = h_donor_valid[h_phase] && (h_donor_age[h_phase] < 4'd8);
 wire centre_bad = mask_bits[0] || (centre_raw[26] && (above_use || below_ok || h_ok));
 tbc_pixel_repair pixel(.enable(1'b1),.centre(centre_raw[24:0]),.above(above_raw[24:0]),.below(below_raw[24:0]),
   .centre_mask(centre_bad),.above_mask(1'b0),.below_mask(1'b0),
   .above_present(above_use),.below_present(below_ok),
   .left(h_donor[h_phase]),.left_present(h_ok),.result(fixed_sample));
 wire writeback=repair_state==APPLY_REPAIR&&!write_sample&&!restart&&(centre_bad||!centre_raw[24])&&(above_use||below_ok||h_ok);
 wire repair_read=repair_state==MASK_READ||repair_state==RAW_READ;
 wire [9:0] read_x=repair_state==MASK_READ?repair_x+10'd16:repair_read?repair_x:column[9:0];
 // All six pages read the same column. Each write belongs to one page.
 // Keep the low 18 bits in a dedicated M20K and pair the two upper
 // nine-bit slices in independently writable nine-bit lanes.
 wire [26:0] page_data = writeback ? {1'b1,centre_raw[25],fixed_sample}
                                   : {rf_bad,mask_write&&mask_data,q_in_good,q_in_sample};
 wire [9:0] page_address = writeback ? repair_x : q_in_pixel;
 wire [2:0] page_select = writeback ? repair_page : write_page;
 wire [5:0] page_enable;
 for(genvar p=0;p<6;p++)begin: raw_pages
  assign page_enable[p]=(writeback||write_sample)&&page_select==p;
  tbc_page_ram lo(
   .clk,.wr_addr(page_address),.rd_addr(read_x),.rd_en(cache_read||repair_read),
   .lane_en({2{page_enable[p]}}),.data(page_data[17:0]),.q(raw_q[p][17:0]));
 end
 for(genvar pair=0;pair<3;pair++)begin: upper_pages
  wire [17:0] upper;
  tbc_page_ram #(.SHARED(1)) hi(
   .clk,.wr_addr(page_address),.rd_addr(read_x),.rd_en(cache_read||repair_read),
   .lane_en(page_enable[2*pair+:2]),.data({2{page_data[26:18]}}),.q(upper));
  assign raw_q[2*pair][26:18]=upper[8:0];
  assign raw_q[2*pair+1][26:18]=upper[17:9];
 end
 always_ff @(posedge clk)begin
  if(restart)begin
   repaired<=0;dirty<=0;repair_page<=0;repair_state<=WAIT_ROW;repair_x<=0;mask_bits<=0;
   h_donor_valid<=4'd0;for(int k=0;k<4;k++) h_donor_age[k]<=4'd0;
  end
  else begin
   if(accept_row)begin dirty[wp]<=0;repaired[wp]<=0;end
   if((mask_write&&mask_data)||(write_sample&&q_in_pixel>=X_GUARD_LO&&q_in_pixel<X_GUARD_HI&&(rf_bad||!q_in_good)))dirty[write_page]<=1;
   case(repair_state)
    WAIT_ROW: if(begin_repair)begin
     h_donor_valid<=4'd0;
     pal_donor_warm<=2'd0;
     for(int k=0;k<4;k++) h_donor_age[k]<=4'd0;
     if(needs_repair)begin repair_x<=X_GUARD_LO;repair_state<=FIND_DONORS;end
     else begin repaired[repair_page]<=1;repair_page<=next_repair;end
    end
    FIND_DONORS:if(scan_page==5)repair_state<=MASK_READ;
    MASK_READ:repair_state<=RAW_READ;
    RAW_READ:begin
     if(PAL_MODE)begin
      mask_bits<={(pal_donor_warm==2'd2)?pal_donor_m2[1]:1'b1,(pal_donor_warm==2'd2)?pal_donor_m2[0]:1'b1,centre_raw[25]};
      pal_donor_m1<={below_raw_now[25],above_raw_now[25]};
      pal_donor_m2<=pal_donor_m1;
     end else begin
      mask_bits<={below_raw_now[25],above_raw_now[25],centre_raw[25]};
     end
     repair_state<=APPLY_REPAIR;
    end
    APPLY_REPAIR:if(!write_sample)begin
     if(PAL_MODE)begin
      above_d1<=above_raw_now; above_d2<=above_d1;
      below_d1<=below_raw_now; below_d2<=below_d1;
      if(pal_donor_warm<2'd2) pal_donor_warm<=pal_donor_warm+2'd1;
     end
     if(!(centre_bad||!centre_raw[24]))begin
      h_donor[h_phase]<=centre_raw[24:0];
      h_donor_valid[h_phase]<=1'b1;
      h_donor_age[h_phase]<=4'd0;
     end else if(above_use||below_ok)begin
      h_donor[h_phase]<=fixed_sample;
      h_donor_valid[h_phase]<=1'b1;
      h_donor_age[h_phase]<=4'd0;
     end else if(h_donor_valid[h_phase]&&h_donor_age[h_phase]<4'd8)begin
      h_donor_age[h_phase]<=h_donor_age[h_phase]+4'd1;
     end
     if(repair_x==X_GUARD_HI-10'd1)begin repaired[repair_page]<=1;repair_page<=next_repair;repair_state<=WAIT_ROW;end
     else begin repair_x<=repair_x+10'd1;repair_state<=MASK_READ;end
    end
   endcase
  end
 end
 // synthesis translate_off
 always @(posedge clk)if(writeback&&write_sample&&write_page==repair_page)$fatal(1,"DOC page ownership");
 // synthesis translate_on
 function automatic logic signed [18:0] quantize(input logic signed [23:0] raw);
  logic signed [24:0] value;value=(25'(raw)+25'sd16)>>>5;
  return value>262143?19'sd262143:19'(value);
 endfunction
 function automatic logic signed [18:0] c_quantize(input logic signed [21:0] c);
  logic signed [22:0] value;value=(23'(c)+23'sd2)>>>2;
  if(value>262143)return 19'sd262143;
  if(value< -262144)return -19'sd262144;
  return 19'(value);
 endfunction
 function automatic logic opposite(input logic signed [15:0] a,b);
  logic signed [15:0] d;d=b-a-16'sh8000;return d>=-1024&&d<=1024;
 endfunction
 // PAL adjacent intra-field line step: unwrapped U-axis phase advances by -89.424 deg (-16279) per line and V-switch toggles.
 function automatic logic pal_adj_ok(input logic signed [15:0] p_up, p_dn, input logic v_up, v_dn);
  logic signed [15:0] d;
  d = p_dn - p_up - (-16'sd16279);
  return (v_up != v_dn) && (d >= -16'sd1280) && (d <= 16'sd1280);
 endfunction
 function automatic logic signed [15:0] pal_cordic_ang(input logic [3:0] k);
  case(k)
   4'd0: return 16'sd8192; 4'd1: return 16'sd4836; 4'd2: return 16'sd2555; 4'd3: return 16'sd1297;
   4'd4: return 16'sd651;  4'd5: return 16'sd326;  4'd6: return 16'sd163;  4'd7: return 16'sd81;
   4'd8: return 16'sd41;   4'd9: return 16'sd20;   4'd10:return 16'sd10;   4'd11:return 16'sd5;
   4'd12:return 16'sd3;    default:return 16'sd1;
  endcase
 endfunction
 function automatic logic signed [17:0] clamp18_b(input logic signed [21:0] v);
  if (v > 22'sd131071)  return 18'sd131071;
  if (v < -22'sd131072) return -18'sd131072;
  return v[17:0];
 endfunction
 logic previous_good,next_good,prev_phase_ok,next_phase_ok;
 logic signed [18:0] history[0:2][0:3] = '{default: '{default: '0}};
 logic [3:0] history_good[0:2];
 logic [3:0] history_clean[0:1];
 logic signed [20:0] bands[0:2] = '{default: '0}, left_bands[0:2] = '{default: '0}, left2_bands[0:2] = '{default: '0};
 logic [2:0] bands_good,left_good,left2_good;
 logic [1:0] bands_clean,left_clean,left2_clean;
 logic signed [20:0] band_now[0:2];logic [2:0] good_now,band_good_now;
 logic [1:0] clean_now,band_clean_now;
 logic signed [18:0] sample_now[0:2];
 wire [2:0] pages[0:2]='{prev_page,rp,next_page};
 wire [2:0] page_good={next_good,1'b1,previous_good};
 wire update=busy&&feeding&&advance&&micro;
 wire pal_m_step=busy&&feeding&&advance&&!micro;
 logic vector_valid,left_vv;logic signed [11:0] vector_x,left_vx;
 always_comb begin
  for(int r=0;r<3;r++)begin
   sample_now[r]=column<WIDTH&&page_good[r]?quantize(selected_word[r][23:0]):19'sd0;
   good_now[r]=column<WIDTH&&page_good[r]&&selected_word[r][24];
   band_now[r]=21'(history[r][1])*21'sd2-21'(history[r][3])-21'(sample_now[r]);
   if($signed(column)-2<ACTIVE_START||$signed(column)-2>=ACTIVE_END||
      {slots[pages[r]],parities[pages[r]]}<FIRST_LINE||{slots[pages[r]],parities[pages[r]]}>=LAST_LINE)band_now[r]=0;
   band_good_now[r]=good_now[r]&&(&history_good[r]);
  end
  clean_now[0]=column<WIDTH&&previous_good&&!selected_word[0][26];
  clean_now[1]=column<WIDTH&&next_good&&!selected_word[2][26];
  band_clean_now[0]=clean_now[0]&&(&history_clean[0]);
  band_clean_now[1]=clean_now[1]&&(&history_clean[1]);
 end
 wire [2:0] level_page;
 wire signed [9:0] level_offset;
 tbc_line_level #(.PAL_MODE(PAL_MODE)) level(.clk,.reset(restart),.capture(write_sample),.sample_good(q_in_good),
    .write_page,.x(q_in_pixel),.sample(q_in_sample),
    .sync_tip_valid,.sync_tip_good,.sync_tip_idx,.sync_tip_sample,
    .launch,.output_page(rp),
    .output_slot(slots[rp]),.output_field(field_key[rp]),.probe_page(level_page),
    .probe_complete((level_page==prev_page ? occupied[prev_page] : complete[level_page])&&meta_seen[level_page]&&known[level_page]),
    .probe_slot(slots[level_page]),.probe_field(field_key[level_page]),.correction(level_offset),
    .luma_gain_q8(out_luma_gain_q8));
 wire signed [19:0] active_level = $signed(centre_raw[23:5]) - 20'(level_offset);
 wire [23:0] adjusted = active_level > 262143 ? 24'h7fffff :
     active_level < -262144 ? 24'h800000 : {active_level[18:0],centre_raw[4:0]};
 generate if (PAL_MODE) begin : gen_pal_direct
  // PAL Transform 3D does not use spatial C2; bypass comb3d_shared_difference, PAL conjugate bandpass,
  // band_delay, and original_mem (~1,000 ALMs, 2 M20Ks, 5 DSPs recovered!). Stream level-adjusted raw pixels at 1 px/clk.
  assign out_valid    = pal_out_v && !restart;
  assign out_sample   = pal_out_word[23:0];
  assign out_good     = pal_out_word[24];
  assign out_repaired = pal_out_word[25];
  assign out_shallow  = pal_out_word[26];
  assign out_known    = 1'b1;
  assign out_c2       = 19'sd0;
  assign out_c2_good  = 1'b0;
  assign out_pixel    = pal_out_px;
  always_ff @(posedge clk) begin
   if (restart) begin
    pal_tag_wait <= 2'd0; pal_rd_v <= 1'b0; pal_out_v <= 1'b0;
    pal_rd_col <= 10'd0; pal_out_px <= 10'd0; pal_out_word <= 27'd0;
   end else if (launch) begin
    pal_tag_wait <= 2'd2; pal_rd_v <= 1'b0; pal_out_v <= 1'b0;
   end else if (busy && advance) begin
    if (pal_tag_wait != 2'd0) begin
     pal_tag_wait <= pal_tag_wait - 2'd1;
    end else begin
     pal_rd_v   <= feeding && (column < WIDTH);
     pal_rd_col <= column[9:0];
     pal_out_v  <= pal_rd_v;
     if (pal_rd_v) begin
      pal_out_px   <= pal_rd_col;
      pal_out_word <= {shallow_q && !centre_raw[26], centre_raw[26], centre_raw[24],
                       (pal_rd_col >= X_GUARD_LO && pal_rd_col < X_LEVEL_HI) ? adjusted : centre_raw[23:0]};
     end
    end
   end
  end
 end else begin : gen_ntsc_spatial
  wire spatial_out_valid,spatial_ready;wire signed [21:0] spatial_c;wire [31:0] spatial_tag;
  wire prev_band_ok  = prev_phase_ok && bands_good[0] && left_good[0];
  wire next_band_ok  = next_phase_ok && bands_good[2] && left_good[2];
  wire prev_clean_ok = prev_band_ok  && bands_clean[0] && left_clean[0];
  wire next_clean_ok = next_band_ok  && bands_clean[1] && left_clean[1];
  wire use_prev      = prev_clean_ok || (prev_band_ok && !next_clean_ok);
  wire use_next      = next_clean_ok || (next_band_ok && !prev_clean_ok);
  wire signed [20:0] comb_p  = use_prev ? bands[0]      : bands[2];
  wire signed [20:0] comb_n  = use_next ? bands[2]      : bands[0];
  wire signed [20:0] comb_pl = use_prev ? left_bands[0] : left_bands[2];
  wire signed [20:0] comb_nl = use_next ? left_bands[2] : left_bands[0];
  wire spatial_ok = bands_good[1] && left_good[1] && (prev_band_ok || next_band_ok);
  wire [31:0] tag_in={spatial_ok,bands_good[1],18'd0,vector_x};
  wire [4:0] stage6_addr_bus[0:0];
  wire [20:0] fallback[0:0];
  comb3d_shared_difference spatial(.fast_clk,.clk,.reset(restart||launch),.enable(advance),
   .in_valid(busy&&feeding&&!micro&&vector_valid&&vector_x>=0&&vector_x<WIDTH),.in_ready(spatial_ready),
   .b(bands[1]),.p(comb_p),.n(comb_n),.bl(left_bands[1]),.pl(comb_pl),.nl(comb_nl),
   .in_tag(tag_in),.b_stage6($signed(fallback[0])),.stage6_addr(stage6_addr_bus[0]),
   .out_valid(spatial_out_valid),.out_ready(advance),.out_c(spatial_c),.out_tag(spatial_tag));
  wire [26:0] original_q;
  (* ramstyle="M20K, no_rw_check" *) logic [26:0] original_mem [0:31];
  logic [26:0] original_q_r;
  assign original_q = original_q_r;
  logic level_write;
  logic [4:0] level_address;
  logic [26:0] level_word;
  always_ff @(posedge clk) begin
     level_write <= update && column<WIDTH && !restart;
     level_address <= column[4:0];
     level_word <= {shallow_q && !centre_raw[26],centre_raw[26],centre_raw[24],column>=X_GUARD_LO && column<X_LEVEL_HI ? adjusted : centre_raw[23:0]};
  end
  always @(posedge clk) begin
     if (level_write) original_mem[level_address] <= level_word;
     if (advance)     original_q_r <= original_mem[stage6_addr_bus[0]];
  end
  comb3d_ring #(.WIDTH(21)) band_delay(.clk,.write_enable(update),.write_address(5'(column-2)),
   .write_data(band_now[1]),.read_address(stage6_addr_bus),.read_data(fallback));
  assign out_valid=spatial_out_valid&&!restart;
  assign out_sample=original_q[23:0];assign out_good=original_q[24];assign out_repaired=original_q[25];assign out_shallow=original_q[26];assign out_known=1'b1;
  assign out_c2=({slots[rp],parities[rp]}<FIRST_LINE||{slots[rp],parities[rp]}>=LAST_LINE)?19'sd0:
   c_quantize(spatial_c);
  assign out_c2_good=spatial_tag[30];assign out_pixel=spatial_tag[9:0];
 end endgenerate
 // Single 80 MHz 16x64 M20K + sequential tag/field scanner (frees 32 MLAB ALMs / 4 LABs!):
 //   addr 0..5:  page_line[0..5]
 //   addr 8..15: field_val[0..7]
 typedef enum logic [2:0] {S_IDLE, S_META_LINE, S_META_FIELD, S_META_COMMIT, S_DESC_LINE, S_LAUNCH_LINE, S_LAUNCH_FIELD} scan_state_t;
 scan_state_t scan_st;
 logic [2:0] scan_idx;
 logic tag_rwait;
 logic m_pend, d_pend;
 logic [63:0] m_line, m_field, d_line;
 logic [8:0] m_slot;
 logic m_parity, m_known, d_good, d_vswitch;
 logic signed [15:0] d_phase;
 logic [5:0] m_hit;
 logic [7:0] field_init, referenced;
 logic f_hit_valid;
 logic [2:0] f_hit_key;
 logic [63:0] out_line_r, out_field_r;
 assign scan_idle = (scan_st == S_IDLE) && !m_pend && !d_pend && !q_meta_valid && !q_desc_valid;
 always_comb begin
  referenced = 8'd0;
  for (int p = 0; p < 6; p++) referenced[field_key[p]] = 1'b1;
  if (repair_state == FIND_DONORS) referenced[wanted_field] = 1'b1;
  if (busy) referenced[field_key[rp]] = 1'b1;
 end
 function automatic logic [2:0] first_free_key(input logic [7:0] mask);
  for (int i = 0; i < 8; i++) if (mask[i]) return 3'(i);
  return 3'd0;
 endfunction
 wire [5:0] m_hit_elig;
 for (genvar p = 0; p < 6; p++) begin: meta_elig
  assign m_hit_elig[p] = m_hit[p] && occupied[p] && !locked[p] && (!complete[p] || age[p] < DESCRIPTOR_TIMEOUT);
 end
 wire [2:0] alloc_key = f_hit_valid ? f_hit_key : first_free_key(~referenced);
 wire field_alloc_we = (scan_st == S_META_COMMIT) && !accept_row && !f_hit_valid && (|m_hit_elig) && !restart;
 wire tag_we = (accept_row || field_alloc_we) && !restart;
 wire [4:0] tag_wr_addr = accept_row ? {2'b00, wp} : {2'b01, alloc_key};
 wire [63:0] tag_wr_data = accept_row ? q_in_line : m_field;
 logic [4:0] tag_rd_addr;
 (* ramstyle="M20K, no_rw_check" *) logic [63:0] tag_mem [0:31];
 logic [63:0] tag_q;
 wire [63:0] scan_cmp_target = (scan_st == S_DESC_LINE) ? d_line
                             : (scan_st == S_META_FIELD) ? m_field : m_line;
 wire tag_eq_target = (tag_q == scan_cmp_target);
 always_comb begin
  case (scan_st)
   S_META_LINE, S_DESC_LINE: tag_rd_addr = {2'b00, scan_idx};
   S_META_FIELD:             tag_rd_addr = {2'b01, scan_idx};
   S_LAUNCH_LINE:            tag_rd_addr = {2'b01, field_key[rp]};
   S_LAUNCH_FIELD:           tag_rd_addr = {2'b01, field_key[rp]};
   default:                  tag_rd_addr = {2'b00, rp};
  endcase
 end
 always @(posedge clk) begin
  if (tag_we) tag_mem[tag_wr_addr] <= tag_wr_data;
  tag_q <= tag_mem[tag_rd_addr];
 end
 assign out_line = out_line_r;
 assign out_field = out_field_r;
 assign out_slot=slots[rp];
 assign out_parity=parities[rp];assign out_setup=setups[rp];
 assign out_desc_valid=out_valid&&out_ready&&out_pixel==103;
 assign out_desc_good=output_phase_good;assign out_desc_vswitch=output_vswitch;assign out_desc_phase=output_phase;
 wire pages_idle=!busy&&!cap&&complete==0&&scan_idle;
 assign idle=pages_idle&&!q_in_valid&&!in_valid;
 assign out_finish=flush&&idle&&!q_in_valid;
 always_ff @(posedge clk)begin
  if(restart)begin
   occupied<=0;complete<=0;phase_good<=0;phase_seen<=0;meta_seen<=0;known<=0;locked<=0;output_phase<=0;output_phase_good<=0;output_vswitch<=0;vswitches<=0;
   for(int p=0;p<6;p++)begin age[p]<=0;field_key[p]<=0;end
   wp<=0;rp<=0;cap_page<=0;cap<=0;
   busy<=0;feeding<=0;micro<=0;column<=0;flush<=0;expected_x<=0;
   later_completed<=0;dropped_lines<=0;vector_valid<=0;vector_x<=0;left_vv<=0;left_vx<=0;
   previous_good<=0;next_good<=0;prev_phase_ok<=0;next_phase_ok<=0;bands_good<=0;left_good<=0;left2_good<=0;bands_clean<=0;left_clean<=0;left2_clean<=0;
   for(int r=0;r<3;r++)history_good[r]<=0;
   for(int r=0;r<2;r++)history_clean[r]<=0;
   scan_st<=S_IDLE;scan_idx<=0;tag_rwait<=0;m_pend<=0;d_pend<=0;m_hit<=0;field_init<=0;f_hit_valid<=0;f_hit_key<=0;
   out_line_r<=0;out_field_r<=0;
  end else begin
   for(int p=0;p<6;p++)if(complete[p]&&age[p]<DESCRIPTOR_TIMEOUT)age[p]<=age[p]+13'd1;
   if(meta_valid && !restart)begin
    m_line<=meta_line;m_field<=meta_field;m_slot<=meta_slot;m_parity<=meta_parity;m_known<=meta_known;
   end
   if(desc_valid && !restart)begin
    d_line<=desc_line;d_phase<=desc_phase;d_good<=desc_good;d_vswitch<=desc_vswitch;
   end
   if(q_meta_valid) m_pend<=1'b1;
   if(q_desc_valid) d_pend<=1'b1;
   if(q_abort_capture&&cap)begin cap<=0;occupied[cap_page]<=0;complete[cap_page]<=0;
    if(dropped_lines!=32'hffffffff)dropped_lines<=dropped_lines+1;
   end
   if(q_finish&&!q_in_valid)begin
    flush<=1;
    if(cap)begin cap<=0;occupied[cap_page]<=0;complete[cap_page]<=0;
     if(dropped_lines!=32'hffffffff)dropped_lines<=dropped_lines+1;
    end
   end
   if(start_row)begin
    flush<=0;
    if(!accept_row)begin if(dropped_lines!=32'hffffffff)dropped_lines<=dropped_lines+1;end
   end
   if(accept_row)begin
    occupied[wp]<=1;complete[wp]<=0;phase_good[wp]<=0;phases[wp]<=0;phase_seen[wp]<=0;meta_seen[wp]<=0;known[wp]<=0;locked[wp]<=0;age[wp]<=0;
    field_key[wp]<=0;slots[wp]<=0;
    parities[wp]<=0;vswitches[wp]<=0;setups[wp]<=q_in_setup;later_completed[wp]<=0;
    cap<=1;cap_page<=wp;expected_x<=0;
   end
   if(q_in_valid&&q_in_pixel==WIDTH-1)for(int p=0;p<6;p++)
    if(occupied[p]&&!(selected_cap&&ordered&&write_page==p))later_completed[p]<=1;
   if(q_in_valid&&selected_cap&&!q_abort_capture)begin
    if(!ordered)begin cap<=0;occupied[write_page]<=0;complete[write_page]<=0;
     if(dropped_lines!=32'hffffffff)dropped_lines<=dropped_lines+1;
    end else begin
     expected_x<=q_in_pixel+10'd1;
     if(q_in_pixel==WIDTH-1)begin complete[write_page]<=1;cap<=0;wp<=following(wp);end
    end
   end
   // Sequential 80 MHz synchronous M20K descriptor/field-key scanner and launch output-tag latch.
   case (scan_st)
    S_IDLE: begin
     if (launch) begin
      scan_st <= S_LAUNCH_LINE;
     end else if (m_pend) begin
      m_hit <= 6'd0;
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
      scan_st <= S_META_LINE;
     end else if (d_pend) begin
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
      scan_st <= S_DESC_LINE;
     end
    end
    S_LAUNCH_LINE: begin
     out_line_r <= tag_q;
     scan_st <= S_LAUNCH_FIELD;
    end
    S_LAUNCH_FIELD: begin
     out_field_r <= tag_q;
     scan_st <= S_IDLE;
    end
    S_META_LINE: begin
     if (accept_row) begin
      m_hit <= 6'd0;
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
     end else if (tag_rwait) begin
      tag_rwait <= 1'b0;
     end else begin
      if (occupied[scan_idx] && tag_eq_target)
       m_hit[scan_idx] <= 1'b1;
      if (scan_idx == 3'd5) begin
       if ((|m_hit) || (occupied[5] && tag_eq_target)) begin
        f_hit_valid <= 1'b0;
        f_hit_key <= 3'd0;
        scan_idx <= 3'd0;
        tag_rwait <= 1'b1;
        scan_st <= S_META_FIELD;
       end else begin
        if (!q_meta_valid) m_pend <= 1'b0;
        scan_st <= S_IDLE;
       end
      end else begin
       scan_idx <= scan_idx + 3'd1;
       tag_rwait <= 1'b1;
      end
     end
    end
    S_META_FIELD: begin
     if (accept_row) begin
      m_hit <= 6'd0;
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
      scan_st <= S_META_LINE;
     end else if (tag_rwait) begin
      tag_rwait <= 1'b0;
     end else begin
      if (field_init[scan_idx] && tag_eq_target) begin
       f_hit_valid <= 1'b1;
       f_hit_key <= scan_idx;
      end
      if (scan_idx == 3'd7) scan_st <= S_META_COMMIT;
      else begin scan_idx <= scan_idx + 3'd1; tag_rwait <= 1'b1; end
     end
    end
    S_META_COMMIT: begin
     if (accept_row) begin
      m_hit <= 6'd0;
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
      scan_st <= S_META_LINE;
     end else begin
      if (!f_hit_valid && (|m_hit_elig)) field_init[alloc_key] <= 1'b1;
      for (int p = 0; p < 6; p++) begin
       if (m_hit_elig[p]) begin
        field_key[p] <= alloc_key;
        slots[p] <= m_slot;
        parities[p] <= m_parity;
        known[p] <= m_known && m_slot < SLOT_MAX;
        meta_seen[p] <= 1'b1;
       end
      end
      if (!q_meta_valid) m_pend <= 1'b0;
      scan_st <= S_IDLE;
     end
    end
    S_DESC_LINE: begin
     if (accept_row) begin
      scan_idx <= 3'd0;
      tag_rwait <= 1'b1;
     end else if (tag_rwait) begin
      tag_rwait <= 1'b0;
     end else begin
      if (occupied[scan_idx] && tag_eq_target && !locked[scan_idx] && (!complete[scan_idx] || age[scan_idx] < DESCRIPTOR_TIMEOUT)) begin
       phases[scan_idx] <= d_phase;
       vswitches[scan_idx] <= d_vswitch;
       phase_good[scan_idx] <= d_good;
       phase_seen[scan_idx] <= 1'b1;
      end
      if (scan_idx == 3'd5) begin
       if (!q_desc_valid) d_pend <= 1'b0;
       scan_st <= S_IDLE;
      end else begin
       scan_idx <= scan_idx + 3'd1;
       tag_rwait <= 1'b1;
      end
     end
    end
    default: scan_st <= S_IDLE;
   endcase
   if(skip_row)begin
    complete[rp]<=0;occupied[prev_page]<=0;known[rp]<=0;rp<=next_page;
    if(dropped_lines!=32'hffffffff)dropped_lines<=dropped_lines+1;
   end
   if(launch)begin
    logic prev_adj_w, next_adj_w;
    prev_adj_w = occupied[prev_page]&&meta_seen[prev_page]&&known[prev_page]&&field_key[prev_page]==field_key[rp]&&parities[prev_page]==parities[rp]&&{1'b0,slots[prev_page]}+10'd1=={1'b0,slots[rp]};
    next_adj_w = complete[next_page]&&meta_seen[next_page]&&known[next_page]&&field_key[next_page]==field_key[rp]&&parities[next_page]==parities[rp]&&{1'b0,slots[rp]}+10'd1=={1'b0,slots[next_page]};
    for(int p=0;p<6;p++)if(complete[p]&&(p==rp||p==prev_page||p==next_page))locked[p]<=1;
    output_phase<=phases[rp];output_vswitch<=vswitches[rp];output_phase_good<=phase_good[rp]&&phase_seen[rp];
    busy<=1;feeding<=1;micro<=0;column<=0;vector_valid<=0;left_vv<=0;bands_good<=0;left_good<=0;left2_good<=0;bands_clean<=0;left_clean<=0;left2_clean<=0;
    previous_good<=prev_adj_w;
    next_good<=next_adj_w;
    prev_phase_ok<=prev_adj_w&&phase_seen[rp]&&phase_seen[prev_page]&&phase_good[rp]&&phase_good[prev_page]&&
                   (PAL_MODE ? pal_adj_ok(phases[prev_page], phases[rp], vswitches[prev_page], vswitches[rp])
                             : opposite(phases[rp],phases[prev_page]));
    next_phase_ok<=next_adj_w&&phase_seen[rp]&&phase_seen[next_page]&&phase_good[rp]&&phase_good[next_page]&&
                   (PAL_MODE ? pal_adj_ok(phases[rp], phases[next_page], vswitches[rp], vswitches[next_page])
                             : opposite(phases[rp],phases[next_page]));
    for(int r=0;r<3;r++)begin
     history_good[r]<=0;
     if(ACTIVE_START<2)begin for(int j=0;j<4;j++)history[r][j]<=0;bands[r]<=0;left_bands[r]<=0;left2_bands[r]<=0;end
    end
    for(int r=0;r<2;r++)history_clean[r]<=0;
   end else if(busy&&advance)begin
    if(feeding)begin
     if(PAL_MODE)begin
      if(pal_tag_wait==2'd0)begin
       if(column==WIDTH-1) feeding<=0;
       else column<=column+12'd1;
      end
     end else begin
      micro<=!micro;
      if(update)begin
       column<=column+12'd1;vector_valid<=1;vector_x<=12'(column)-12'sd2;
       if(column==WIDTH+2)feeding<=0;
       bands_good<=band_good_now;left_good<=bands_good;
       bands_clean<=band_clean_now;left_clean<=bands_clean;
       for(int r=0;r<3;r++)begin
        left_bands[r]<=bands[r];bands[r]<=band_now[r];
        for(int j=3;j>0;j--)history[r][j]<=history[r][j-1];history[r][0]<=sample_now[r];
        history_good[r]<={history_good[r][2:0],good_now[r]};
       end
       history_clean[0]<={history_clean[0][2:0],clean_now[0]};
       history_clean[1]<={history_clean[1][2:0],clean_now[1]};
      end
     end
    end
    if(out_valid&&out_ready&&out_pixel==WIDTH-1)begin
     busy<=0;feeding<=0;complete[rp]<=0;occupied[prev_page]<=0;rp<=next_page;
    end
   end
   if(flush&&pages_idle&&!start_row)occupied<=0;
  end
 end
endmodule

module tbc_page_ram #(parameter bit SHARED=0)(
 input wire clk, rd_en, input wire [9:0] wr_addr,rd_addr,
 input wire [1:0] lane_en,input wire [17:0] data,output wire [17:0] q
);
 altsyncram #(.operation_mode("DUAL_PORT"),.intended_device_family("Agilex 5"),
  .ram_block_type("M20K"),.width_a(18),.widthad_a(10),.numwords_a(1024),
  .width_b(18),.widthad_b(10),.numwords_b(1024),.width_byteena_a(2),.byte_size(9),
  .address_reg_b("CLOCK0"),.outdata_reg_b("UNREGISTERED"),
  .read_during_write_mode_mixed_ports(SHARED?"OLD_DATA":"DONT_CARE"),.lpm_type("altsyncram")) ram(
  .clock0(clk),.clock1(),.clocken0(1'b1),.clocken1(1'b1),.clocken2(1'b1),.clocken3(1'b1),
  .aclr0(1'b0),.aclr1(1'b0),.address_a(wr_addr),.address_b(rd_addr),
  .addressstall_a(1'b0),.addressstall_b(!rd_en),.byteena_a(lane_en),.byteena_b(1'b1),
  .data_a(data),.data_b(18'b0),.wren_a(|lane_en),.wren_b(1'b0),
  .rden_a(1'b1),.rden_b(1'b1),.q_a(),.q_b(q),.eccstatus());
endmodule
