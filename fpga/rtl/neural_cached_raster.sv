// Pixel-side scheduler. Cache grants/header arrive via a vendor dual-clock FIFO.
// Cache retirement/adoption/blanking events return through another FIFO.
module neural_cached_raster #(
 parameter bit BOB=0,
 parameter integer WIDTH=752,ROWS=240,H_ACTIVE=640,H_FRONT=16,H_SYNC=96,H_BACK=48,
 parameter integer V_FRONT=10,V_SYNC=2,V_BACK=33,STALE_FRAMES=3,
 parameter bit LIMITED_RANGE=1'b1,
 parameter integer PX_BITS=8,
 parameter bit YCBCR10=1'b0
)(
 input logic pixel_clk,reset,film_request,
 output wire film_mode,
 input logic [103:0] command,input logic command_valid,output wire command_take,
 output logic [42:0] event_data,output logic event_valid,input logic event_ready,
 output logic cache_read,output logic [1:0] cache_slot,output logic [9:0] cache_x,
 input logic cache_valid,input logic [2*(2+3*PX_BITS)-1:0] cache_data,
 output logic [23:0] out_rgb,output logic out_de,out_hsync_n,out_vsync_n,out_good,out_colour_good,
 output logic out_frame_start,out_parity,output logic [63:0] out_field,
 output logic [10:0] out_x,out_y,
 output logic [2:0] video_pixel_flags,
 output logic [31:0] row_underflows,frames_repeated,
 output logic signal_lost,event_overflow
);
 localparam HT=1650,VT=750;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam integer META_DEPTH = YCBCR10 ? 6 : 4;
 // synthesis translate_off
 initial if(WIDTH!=800||ROWS!=240)$fatal(1,"direct720 requires 800x240 storage");
 // synthesis translate_on
 assign film_mode=1'b1;assign command_take=!reset;
 logic [11:0] h;logic [9:0] v;
 logic pending,have_field,active,visible,parity,weave;
 logic [31:0] pending_epoch,epoch,age,grant_epoch[0:3];
 logic [63:0] pending_field,field_id;
 logic pending_parity,pending_weave;
 logic [7:0] grant_row[0:3];logic [3:0] grant_present,grant_good;
 // Adopt three blank lines before active video to prime four filtered rows.
 wire adopt=h==0&&v==747&&pending&&!event_overflow;
 logic [8:0] make_row;logic [9:0] load_x,hx;
 localparam IDLE=0,LOAD=1,DRAIN=2,FILTER=3,FINISH=4;
 logic [2:0] state;logic source_good;
 logic signed [9:0] ybase;logic [1:0] yphase;
 wire signed [9:0] next_ybase=ybase+(yphase==2?10'sd0:10'sd1);
 wire signed [10:0] oldest_needed=(h>=1120?11'(next_ybase):11'(ybase))-11'sd1;
 wire space=make_row<5||(v<720&&$signed({2'b0,make_row})-11'sd5<oldest_needed);
 wire row_match=grant_present[make_row[2:1]]&&grant_epoch[make_row[2:1]]==epoch&&grant_row[make_row[2:1]]==make_row[8:1];
 assign cache_read=!reset&&state==LOAD;
 assign cache_slot=make_row[2:1];assign cache_x=load_x;
 logic [9:0] request_x;
 always_ff @(posedge pixel_clk)if(cache_read)request_x<=load_x;
 wire [3*PX_BITS-1:0] pre_rgb;wire pre_de,pre_good,pre_colour;wire [9:0] pre_x;
 reconstructed_pixel #(.PX_BITS(PX_BITS),.YCBCR10(YCBCR10),.PIPE_STAGES(1)) reconstruction(.clk(pixel_clk),.reset,
  .native_line(make_row[0]==parity),.de(cache_valid),.valid(cache_valid&&source_good),
  .x(request_x),.data(cache_data),.rgb(pre_rgb),.out_de(pre_de),.good(pre_good),
  .colour_good(pre_colour),.out_x(pre_x));
 logic [9:0] base;logic [5:0] phase;
 logic [PIX_W-1:0] sample_q[0:3];logic [1:0] low_q;logic hvalid_q;
 wire issue=state==FILTER&&!reset;
 // Four interleaved source banks supply four adjacent samples per clock.
 for(genvar b=0;b<4;b++)begin: source_banks
  (* ramstyle="M20K" *) logic [PIX_W-1:0] data[0:255];
  wire [9:0] first=base-10'd1;
  always_ff @(posedge pixel_clk)begin
   if(pre_de&&pre_x[1:0]==2'(b))data[pre_x[9:2]]<={pre_good,pre_colour,pre_rgb};
   if(issue)sample_q[b]<=data[first[9:2]+8'(b<first[1:0])];
  end
 end
 // Partition of unity c0 + c1 + c2 + c3 == 4096 holds on all 44 active phases (0..43);
 // packing {c3, c2, c0} into 39 bits fits hc in 1 M20K (<=40 bits) instead of 2 M20Ks.
 (* ramstyle="M20K" *) logic [38:0] hc[0:63];
 initial begin : init_hc
  logic [51:0] tmp_hc[0:63];
  $readmemh("scale_h.hex",tmp_hc);
  for(int idx=0;idx<64;idx++)
   hc[idx]={tmp_hc[idx][51:39],tmp_hc[idx][38:26],tmp_hc[idx][12:0]};
 end
 logic [38:0] hc_q;logic hc_active_q;
 wire signed [12:0] hc_c0=$signed(hc_q[12:0]);
 wire signed [12:0] hc_c2=$signed(hc_q[25:13]);
 wire signed [12:0] hc_c3=$signed(hc_q[38:26]);
 wire signed [12:0] hc_c1=hc_active_q?(13'sd4096-hc_c0-hc_c2-hc_c3):13'sd0;
 wire [51:0] hcoeff={hc_c3,hc_c2,hc_c1,hc_c0};
 logic [4*PIX_W-1:0] hsamples;
 always_ff @(posedge pixel_clk)begin
  hvalid_q<=!reset&&issue;
  if(issue)begin low_q<=2'(base-1'b1);hc_q<=hc[phase];hc_active_q<=(phase<6'd44);end
 end
 for(genvar t=0;t<4;t++)assign hsamples[t*PIX_W+:PIX_W]=sample_q[2'(low_q+t)];
 wire hdone;wire [31:0] hpixel;
 // Preserve 10-bit Q2 RGB or YCbCr10 between H and V scalers inside the same 10 filtered_rows M20Ks (32 <= 40 bits).
 scale_rgb4_pairs #(.IN_BITS(PX_BITS),.OUT_BITS(10),.DITHER(1'b0)) horizontal(.clk(pixel_clk),.reset,.valid(hvalid_q),.samples(hsamples),.coefficients(hcoeff),.dither_xy(4'd0),.out_valid(hdone),.result(hpixel));
 logic [9:0] hx_pipe[0:3];
 always_ff @(posedge pixel_clk)begin
  hx_pipe[0]<=hx;for(integer i=1;i<4;i++)hx_pipe[i]<=hx_pipe[i-1];
 end
 logic [8:0] row_tag[0:4];logic [4:0] row_valid;
 logic [31:0] vertical_q[0:4];logic [8:0] taps_q[0:3];
 logic [127:0] vsamples;logic [51:0] vcoeff;
 // Exact Lanczos-2 Q12 vertical phase ROM (fpga/data/scale_v.hex); 3 constants as LUT frees 2 M20Ks.
 function automatic [51:0] vcoeff_lut(input logic [1:0] ph);
  case (ph)
   2'd0: vcoeff_lut = 52'hf6dbc1c47dfe0;
   2'd1: vcoeff_lut = 52'hf802401201f00;
   2'd2: vcoeff_lut = 52'hff008f9e0fedb;
   default: vcoeff_lut = 52'd0;
  endcase
 endfunction
 function automatic [8:0] clamp_row(input logic signed [10:0] row);
  if(row<0)clamp_row=0;else if(row>479)clamp_row=479;else clamp_row=row[8:0];
 endfunction
 // Bit-exact mod 5 for 9-bit row indices (0..479), replacing 10 lpm_divide instances.
 function automatic [2:0] mod5_9(input logic [8:0] x);
  logic signed [4:0] s;
  logic [4:0] u;
  s = $signed({3'b0, x[1:0]}) - $signed({3'b0, x[3:2]})
    + $signed({3'b0, x[5:4]}) - $signed({3'b0, x[7:6]})
    + $signed({4'b0, x[8]});
  u = 5'(s + 5'sd10);
  if (u >= 5'd15)      mod5_9 = 3'(u - 5'd15);
  else if (u >= 5'd10) mod5_9 = 3'(u - 5'd10);
  else if (u >= 5'd5)  mod5_9 = 3'(u - 5'd5);
  else                 mod5_9 = u[2:0];
 endfunction
 wire picture=h>=160&&h<1120&&v<720;
 wire [9:0] read_x=picture?10'(h-160):10'd0;
 logic rows_available;logic [8:0] taps[0:3];
 always_comb begin
  rows_available=1;
  for(integer t=0;t<4;t++)begin
   taps[t]=clamp_row(11'(ybase)+11'(t)-11'sd1);
   if(!row_valid[mod5_9(taps[t])]||row_tag[mod5_9(taps[t])]!=taps[t])rows_available=0;
  end
 end
 for(genvar b=0;b<5;b++)begin: filtered_rows
  (* ramstyle="M20K" *) logic [31:0] data[0:1023];
  always_ff @(posedge pixel_clk)begin
   if(hdone&&mod5_9(make_row)==b)data[hx_pipe[3]]<=hpixel;
   vertical_q[b]<=data[read_x];
  end
 end
 logic vvalid_q;
 logic [3:0] vdither_q;
 always_ff @(posedge pixel_clk)begin
  for(integer t=0;t<4;t++)taps_q[t]<=taps[t];
  vcoeff<=vcoeff_lut(yphase);vvalid_q<=!reset&&picture&&active&&visible&&rows_available&&!event_overflow;
  vdither_q<={v[1:0],read_x[1:0]};
 end
 for(genvar t=0;t<4;t++)assign vsamples[t*32+:32]=vertical_q[mod5_9(taps_q[t])];
 wire vdone;wire [25:0] vpixel;
 generate
  if (YCBCR10) begin : gen_ycbcr10_out
   wire vdone10;
   wire [31:0] vpixel10;
   logic [3:0] vdither_p0, vdither_p1, vdither_p2;
   always_ff @(posedge pixel_clk) begin
    if (reset) begin vdither_p0 <= 4'd0; vdither_p1 <= 4'd0; vdither_p2 <= 4'd0; end
    else begin vdither_p0 <= vdither_q; vdither_p1 <= vdither_p0; vdither_p2 <= vdither_p1; end
   end
   scale_rgb4_pairs #(.IN_BITS(10),.OUT_BITS(10),.DITHER(1'b0),.LIMITED_RANGE(1'b0)) vertical(
    .clk(pixel_clk),.reset,.valid(vvalid_q),.samples(vsamples),.coefficients(vcoeff),
    .dither_xy(4'd0),.out_valid(vdone10),.result(vpixel10));
   wire y2r_good, y2r_cgood;
   wire [23:0] y2r_rgb;
   ycbcr10_to_rgb8_dither #(.LIMITED_RANGE(LIMITED_RANGE),.DITHER(1'b1)) y2r_dither(
    .clk(pixel_clk),.reset,.in_valid(vdone10),.in_good(vpixel10[31]),.in_cgood(vpixel10[30]),
    .in_y10(vpixel10[29:20]),.in_cr10(vpixel10[19:10]),.in_cb10(vpixel10[9:0]),
    .dither_xy(vdither_p2),.out_valid(vdone),.out_good(y2r_good),.out_cgood(y2r_cgood),.out_rgb(y2r_rgb));
   assign vpixel = {y2r_good, y2r_cgood, y2r_rgb};
  end else begin : gen_rgb8_out
   scale_rgb4_pairs #(.IN_BITS(10),.OUT_BITS(8),.DITHER(1'b1),.LIMITED_RANGE(LIMITED_RANGE)) vertical(
    .clk(pixel_clk),.reset,.valid(vvalid_q),.samples(vsamples),.coefficients(vcoeff),
    .dither_xy(vdither_q),.out_valid(vdone),.result(vpixel));
  end
 endgenerate
 // Cycle-exact delayed raster coordinates & held field metadata replace 6x92b meta[] shift register.
 logic [META_DEPTH-1:0] meta_warm,parity_pipe,field_hold_pipe;
 logic [63:0] prev_field_id;
 wire meta_live=meta_warm[META_DEPTH-1];
 wire [11:0] h_del=(h>=12'(META_DEPTH))?(h-12'(META_DEPTH)):(h+12'(HT-META_DEPTH));
 wire [9:0]  v_del=(h>=12'(META_DEPTH))?v:((v==10'd0)?10'(VT-1):(v-10'd1));
 wire picture_out=meta_live&&(h_del>=12'd160)&&(h_del<12'd1120)&&(v_del<10'd720);
 assign out_de=meta_live&&(h_del<12'd1280)&&(v_del<10'd720);
 assign out_hsync_n=meta_live&&(h_del>=12'd1390)&&(h_del<12'd1430);
 assign out_vsync_n=meta_live&&((v_del==10'd724&&h_del>=12'd1390)||(v_del>10'd724&&v_del<10'd729)||(v_del==10'd729&&h_del<12'd1390));
 assign out_frame_start=meta_live&&(h_del==12'd0)&&(v_del==10'd0);
 assign out_parity=parity_pipe[META_DEPTH-1];
 assign out_field=meta_live?(field_hold_pipe[META_DEPTH-1]?prev_field_id:field_id):64'd0;
 assign out_x=meta_live?h_del[10:0]:11'd0;
 assign out_y={1'b0,meta_live?v_del:10'd0};
 assign out_good=out_de&&(!picture_out||(vdone&&vpixel[25]));
 assign out_colour_good=out_de&&(!picture_out||(vdone&&vpixel[25]&&vpixel[24]));
 assign out_rgb=picture_out&&vdone&&vpixel[25]?vpixel[23:0]:(LIMITED_RANGE?24'h101010:24'd0);
 always_ff @(posedge pixel_clk)begin
  if(reset)begin
   meta_warm<='0;parity_pipe<='0;field_hold_pipe<='0;prev_field_id<=64'd0;
  end else begin
   meta_warm<={meta_warm[META_DEPTH-2:0],1'b1};
   parity_pipe<={parity_pipe[META_DEPTH-2:0],parity};
   if(h==0&&v==747&&adopt)begin
    prev_field_id<=field_id;
    field_hold_pipe<={META_DEPTH{1'b1}};
   end else begin
    field_hold_pipe<={field_hold_pipe[META_DEPTH-2:0],1'b0};
   end
  end
 end
 always_ff @(posedge pixel_clk)begin
  if(reset)begin
   h<=0;v<=0;ybase<=-1;yphase<=0;pending<=0;have_field<=0;active<=0;visible<=0;
   parity<=0;weave<=0;epoch<=0;field_id<=0;age<=STALE_FRAMES;
   pending_epoch<=0;pending_field<=0;pending_parity<=0;pending_weave<=0;
   grant_present<=0;grant_good<=0;row_valid<=0;state<=IDLE;make_row<=480;
   load_x<=0;hx<=0;base<=16;phase<=11;source_good<=0;
   event_valid<=0;event_data<=0;event_overflow<=0;row_underflows<=0;frames_repeated<=0;signal_lost<=1;video_pixel_flags<=0;
   for(integer s=0;s<4;s++)begin grant_epoch[s]<=0;grant_row[s]<=0;row_tag[s]<=0;end
  end else begin
   event_valid<=0;
   if(event_valid&&!event_ready)event_overflow<=1;
   if(command_valid)begin
    if(command[103])begin pending<=1;pending_epoch<=command[102:71];pending_field<=command[70:7];pending_parity<=command[6];pending_weave<=command[5];end
    else begin grant_present[command[2:1]]<=1;grant_good[command[2:1]]<=command[0];grant_epoch[command[2:1]]<=command[102:71];grant_row[command[2:1]]<=command[10:3];end
   end
   if(h==HT-1)begin
    h<=0;v<=v==VT-1?10'd0:v+1'b1;
    if(v==VT-1)begin ybase<=-1;yphase<=0;end
    else if(v<720)begin ybase<=next_ybase;yphase<=yphase==2?2'd0:yphase+1'b1;end
   end else h<=h+1'b1;
   if(h==0&&v==720)begin event_valid<=1;event_data<={2'b00,32'd0,8'd0,1'b0};end
   if(h==160&&v<720&&active&&visible&&!rows_available)begin
    if(row_underflows!=32'hffffffff)row_underflows<=row_underflows+1'b1;
    video_pixel_flags[0]<=1;
   end
   if(cache_read&&!cache_valid&&load_x!=0)video_pixel_flags[1]<=1;
   if(vdone&&!vpixel[25])video_pixel_flags[2]<=1;
   if(h==0&&v==747)begin
    active<=adopt;visible<=adopt&&(!have_field||pending_field!=field_id||age+1<STALE_FRAMES);
    signal_lost<=!(adopt&&(!have_field||pending_field!=field_id||age+1<STALE_FRAMES));
    row_valid<=0;make_row<=480;state<=IDLE;
    if(adopt)begin
     pending<=0;epoch<=pending_epoch;field_id<=pending_field;parity<=pending_parity;weave<=pending_weave;have_field<=1;
     if(!have_field||pending_field!=field_id)age<=0;
     else begin if(age<STALE_FRAMES)age<=age+1'b1;if(frames_repeated!=32'hffffffff)frames_repeated<=frames_repeated+1'b1;end
     make_row<=0;event_valid<=1;event_data<={2'b01,pending_epoch,8'd0,1'b0};
    end
   end else case(state)
    IDLE:if(active&&make_row<480&&space&&row_match&&!event_overflow)begin
     state<=LOAD;load_x<=0;source_good<=grant_good[make_row[2:1]];
    end
    LOAD:if(load_x==799)state<=DRAIN;else load_x<=load_x+1'b1;
    DRAIN:if(pre_de&&pre_x==799)begin state<=FILTER;hx<=0;base<=16;phase<=11;end
    FILTER:begin
     if(hx==959)state<=FINISH;else begin
      hx<=hx+1'b1;if(phase>=9)begin phase<=phase-6'd9;base<=base+1'b1;end else phase<=phase+6'd35;
     end
    end
    FINISH:if(hdone&&hx_pipe[3]==959)begin
     row_tag[mod5_9(make_row)]<=make_row;row_valid[mod5_9(make_row)]<=1;
     if(make_row[0])begin event_valid<=1;event_data<={2'b10,epoch,make_row[8:1],1'b0};end
     make_row<=make_row+1'b1;state<=IDLE;
    end
    default:state<=IDLE;
   endcase
  end
 end
endmodule
