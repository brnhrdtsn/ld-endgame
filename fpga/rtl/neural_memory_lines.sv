// LPDDR4B-facing line transport. All control/AXI ports use clk.
// cache_* read port uses pixel_clk; caller must transfer ownership across CDC.
// reset/pixel_reset are locally synchronous releases of a coordinated cold
// reset of this block AND its AXI subordinate. They are not runtime flushes.
module neural_memory_lines #(
 parameter integer WIDTH=752,ROWS=240,PX_BITS=8,
 parameter bit     YCBCR10=1'b0,
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8
)(
 input logic clk,pixel_clk,reset,pixel_reset,memory_ready,quiesce,
 input wire save_luma,input logic line_valid,output logic line_ready,
 input logic [3:0] line_bank,input logic [ROW_W-1:0] line_row,
 input logic pixel_valid,output logic pixel_ready,input logic [1+3*PX_BITS:0] pixel_data,
 input logic abort_line,
 input logic seal_valid,output logic seal_ready,
 output logic seal_done,seal_good,input logic seal_ack,
 output logic idle,fault,output logic field_luma_good,
 input logic fetch_valid,output logic fetch_ready,
 input logic [3:0] fetch_bank,fetch_opposite,
 input logic fetch_neural,fetch_parity,fetch_neighbour_good,
 input logic [1:0] fetch_slot,input logic [ROW_W-1:0] fetch_row,
 input logic [63:0] fetch_tag,
 output logic fetch_done,fetch_good,output logic [1:0] done_slot,
 output logic [63:0] done_tag,input logic fetch_ack,
 input logic release_valid,input logic [1:0] release_slot,
 output logic [3:0] cache_owned,
 input logic cache_read,input logic [1:0] cache_slot,input logic [9:0] cache_x,
 output logic cache_valid,output logic [2*(2+3*PX_BITS)-1:0] cache_data,
 output logic [29:0] awaddr,output logic [7:0] awlen,
 output wire [2:0] awsize,output wire [1:0] awburst,output wire [6:0] awid,
 output logic awvalid,input logic awready,
 output logic [255:0] wdata,output wire [31:0] wstrb,
 output logic wlast,wvalid,input logic wready,
 input logic [1:0] bresp,input logic [6:0] bid,input logic bvalid,output logic bready,
 output logic [29:0] araddr,output logic [7:0] arlen,
 output wire [2:0] arsize,output wire [1:0] arburst,output wire [6:0] arid,
 output logic arvalid,input logic arready,
 input logic [255:0] rdata,input logic [1:0] rresp,input logic [6:0] rid,
 input logic rlast,rvalid,output logic rready
);
 localparam integer BEATS=WIDTH/8;
 localparam integer PIX_W=2+3*PX_BITS;
 localparam bit     PAL_MAP = (ROWS > 256) || (WIDTH > 800);
 localparam integer CAP_BEAT_W = (WIDTH > 800) ? 8 : 7;
 localparam integer CAP_ADDR_W = (WIDTH > 800) ? 10 : 9;
 localparam integer CAP_DEPTH  = (WIDTH > 800) ? 1024 : 512;
 assign awsize=5;assign arsize=5;assign awburst=1;assign arburst=1;
 assign awid=0;assign arid=0;assign wstrb='1;
 // synthesis translate_off
 initial if(WIDTH<8||WIDTH>1024||WIDTH%8) $fatal(1,"WIDTH must be 8..1024 and divisible by eight");
 // synthesis translate_on
 // BE-3a: Half-beat 2-line ping-pong capture_ram (4 x 512x32 = 4 M20Ks NTSC; 4 x 1024x32 PAL).
 logic [1:0] queued;
 logic head,tail;logic collecting;
 logic [9:0] capture_x;
 logic [29:0] row_address[0:1];
 logic sealing,write_bad;
 typedef enum logic [2:0] {W_IDLE,W_LOAD0,W_LOAD1,W_SEND,W_RESP,W_HALT} ws_t;
 ws_t ws;
 logic [CAP_BEAT_W-1:0] write_offset,write_beat;
 logic [4:0] write_count;
 logic [31:0] lane_q[0:3];
 logic [127:0] write_lo;
 typedef enum logic [1:0] {R_IDLE,R_ADDR,R_DATA,R_DRAIN} rs_t;
 rs_t rs;
 logic [1:0] read_slot;logic [63:0] read_tag;
 logic [6:0] read_offset,read_beat;logic [4:0] read_count;
 logic read_bad;
 logic [1:0] role;logic [3:0] raw_bank,opposite_bank;logic neural,neighbour_good;
 logic [ROW_W-1:0] row,neighbour_row;
 wire [6:0] role_beats=7'(BEATS);
 function automatic [29:0] raw_row_address(input logic [3:0] b, input logic [ROW_W-1:0] rw);
  if (PAL_MAP) raw_row_address = {4'h2, b, 9'(rw), 13'd0};
  else         raw_row_address = {6'd0, b, 8'(rw), 12'd0};
 endfunction
 function automatic [29:0] base_address(input logic[1:0] r);
  case(r)
   0:base_address=raw_row_address(raw_bank,row);
   1:base_address=PAL_MAP ? {(neural?4'h2:4'h3),opposite_bank,9'(row),13'd0}
                          : {(neural?6'd0:6'h10),opposite_bank,8'(row),12'd0};
   2:base_address=raw_row_address(opposite_bank,row);
   3:base_address=30'h0800000+{8'd0,raw_bank,18'd0}+{12'd0,row[7:2],12'd0};
  endcase
 endfunction
 wire capture_accept=pixel_valid&&pixel_ready;
 // Tolerate up to 256 bad pixels per field (~0.14% of active area) across active interior rows
 // (excluding top/bottom 2 overscan/half-line blanking rows such as PAL line 623 / row 287) so
 // inactive edge blanking or isolated RF dropouts never falsely veto NTSC/PAL IVTC cadence lock.
 logic [8:0] field_bad_pixels;
 logic       capture_row_active;
 assign field_luma_good = (field_bad_pixels <= 9'd256);
 always_ff @(posedge clk)begin
  if(reset||(seal_done&&seal_ack))field_bad_pixels<=9'd0;
  else if(capture_accept&&capture_row_active&&capture_x>=16&&int'(capture_x)<WIDTH-16&&!pixel_data[PIX_W-1]&&field_bad_pixels<=9'd256)
   field_bad_pixels<=field_bad_pixels+9'd1;
 end
 // 800 raw pixel/flag words occupy 3200 bytes. Append 800 luma bytes
 // in the existing row and existing capture RAM. A different lane can
 // accept a packed four-pixel word while the native pixel is written.
 wire [CAP_BEAT_W-1:0] capture_beats=save_luma?CAP_BEAT_W'(BEATS+WIDTH/32):CAP_BEAT_W'(BEATS);
 wire [7:0] capture_y=YCBCR10
  ? pixel_data[3*PX_BITS-1 -: 8]
  : 8'(({2'd0,pixel_data[23:16]}+{1'b0,pixel_data[15:8],1'b0}+
        {2'd0,pixel_data[7:0]}+10'd2)>>2);
 logic [23:0] recent_luma;
 logic [31:0] luma_word;
 logic [CAP_ADDR_W-1:0] luma_address;
 logic [1:0] luma_lane;
 logic pending_luma;
 wire emit_luma=pending_luma&&(!capture_accept||luma_lane!=capture_x[1:0]);
 always_ff @(posedge clk)begin
  if(reset)pending_luma<=0;
  else begin
   if(emit_luma)pending_luma<=0;
   if(save_luma&&capture_accept)begin
    recent_luma<={capture_y,recent_luma[23:8]};
    if(&capture_x[1:0])begin
     pending_luma<=1;luma_word<={capture_y,recent_luma};
     luma_address<={tail,(CAP_BEAT_W'(BEATS)+CAP_BEAT_W'(capture_x[9:5])),capture_x[4]};
     luma_lane<=capture_x[3:2];
    end
   end
  end
 end
 wire [CAP_ADDR_W-1:0] capture_address = (WIDTH > 800) ? {tail,1'b0,capture_x[9:2]} : {tail,capture_x[9:2]};
 wire [CAP_ADDR_W-1:0] write_address   = {head,(write_offset+write_beat),(ws==W_LOAD1)};
 wire [8:0] display_address={read_slot,read_offset+read_beat};
 wire [8:0] pixel_address={cache_slot,cache_x[9:3]};
 // Four narrow 512x32 (NTSC) / 1024x32 (PAL) RAM lanes: each 256-bit AXI beat reads low 128b on W_LOAD0 then high 128b on W_LOAD1.
 wire capture_read_en=(ws==W_LOAD0)||(ws==W_LOAD1);
 for(genvar lane=0;lane<4;lane++) begin: ram_lanes
  (* ramstyle="M20K, no_rw_check" *) logic [31:0] memory[0:CAP_DEPTH-1];
  wire write_rgb=capture_accept&&capture_x[1:0]==2'(lane);
  wire write_y=emit_luma&&luma_lane==2'(lane);
  wire [CAP_ADDR_W-1:0] lane_address=write_y?luma_address:capture_address;
  wire [31:0] lane_data=write_y?luma_word:32'(pixel_data);
  always_ff @(posedge clk) begin
   if(write_rgb||write_y) memory[lane_address]<=lane_data;
   if(capture_read_en) lane_q[lane]<=memory[write_address];
  end
 end
 always_ff @(posedge clk) begin
  if(ws==W_LOAD1) write_lo<={lane_q[3],lane_q[2],lane_q[1],lane_q[0]};
 end
 wire display_write=rs==R_DATA&&rvalid&&rready&&read_beat<read_count;
 wire [8*PIX_W-1:0] raw_pixels;
 for(genvar lane=0;lane<8;lane++)assign raw_pixels[lane*PIX_W+:PIX_W]=rdata[lane*32+:PIX_W];
 for(genvar plane=0;plane<2;plane++)begin: display_planes
  neural_cache_ram #(.BITS(PIX_W)) storage(.clk,.pixel_clk,
   .write(display_write&&role==2'(plane)),.write_address(display_address),
   .write_data(raw_pixels),
   .read(cache_read),.read_address({cache_slot,cache_x}),.q(cache_data[plane*PIX_W+:PIX_W]));
 end
 always_ff @(posedge pixel_clk)cache_valid<=!pixel_reset&&cache_read;
 assign line_ready=!reset&&memory_ready&&!quiesce&&!fault&&!seal_valid&&!sealing&&!seal_done&&!collecting&&!queued[tail];
 assign pixel_ready=!reset&&collecting&&!abort_line;
 assign seal_ready=!reset&&!collecting&&!sealing&&!seal_done;
 assign wdata={lane_q[3],lane_q[2],lane_q[1],lane_q[0],write_lo};assign wvalid=ws==W_SEND;
 assign wlast=write_beat==write_count-1;
 assign bready=ws==W_RESP&&!awvalid;
 wire write_response=bvalid&&bready;
 wire read_bad_now=rresp!=0||rid!=0||(rlast!=(read_beat==read_count-1));
 assign idle=!collecting&&queued==0&&ws==W_IDLE&&rs==R_IDLE&&!awvalid&&!arvalid;
 always_ff @(posedge clk) begin
  if(reset) begin
   head<=0;tail<=0;queued<=0;collecting<=0;capture_x<=0;capture_row_active<=1'b0;
   sealing<=0;seal_done<=0;seal_good<=0;write_bad<=0;
   ws<=W_IDLE;awvalid<=0;awaddr<=0;awlen<=0;
   write_offset<=0;write_beat<=0;write_count<=0;
  end else begin
   if(awvalid&&awready) awvalid<=0;
   if(seal_done&&seal_ack) begin seal_done<=0;write_bad<=0;end
   if(line_valid&&line_ready) begin
    collecting<=1;capture_x<=0;
    capture_row_active<=(line_row>=ROW_W'(2))&&(int'(line_row)<(ROWS-2));
    row_address[tail]<=raw_row_address(line_bank,line_row);
   end
   if(abort_line&&collecting) begin collecting<=0;write_bad<=1;end
   if(capture_accept) begin
    if(capture_x==WIDTH-1) begin queued[tail]<=1;tail<=!tail;collecting<=0;end
    else capture_x<=capture_x+10'd1;
   end
   if(seal_valid&&seal_ready) sealing<=1;
   if(sealing&&queued==0&&ws==W_IDLE) begin
    sealing<=0;seal_done<=1;seal_good<=!write_bad&&!fault;
   end
   case(ws)
    W_IDLE: if(queued[head]&&!fault&&memory_ready) begin
     write_offset<=0;write_beat<=0;write_count<=5'(capture_beats>16?16:capture_beats);
     awaddr<=row_address[head];awlen<=8'((capture_beats>16?16:capture_beats)-1);awvalid<=1;ws<=W_LOAD0;
    end
    W_LOAD0: ws<=W_LOAD1;
    W_LOAD1: ws<=W_SEND;
    W_SEND: if(wready) begin
     if(wlast) ws<=W_RESP;
     else begin write_beat<=write_beat+CAP_BEAT_W'(1);ws<=W_LOAD0;end
    end
    W_RESP: if(write_response) begin
     if(bresp!=0||bid!=0) write_bad<=1;
     if(bid!=0||fault||!memory_ready) begin write_bad<=1;ws<=W_HALT;end
     else if(write_offset+CAP_BEAT_W'(write_count)==capture_beats) begin queued[head]<=0;head<=!head;ws<=W_IDLE;end
     else begin
      write_offset<=write_offset+CAP_BEAT_W'(write_count);write_beat<=0;
      write_count<=5'((capture_beats-write_offset-write_count)>16?16:(capture_beats-write_offset-write_count));
      awaddr<=awaddr+30'(write_count*32);
      awlen<=8'(((capture_beats-write_offset-write_count)>16?16:(capture_beats-write_offset-write_count))-1);
      awvalid<=1;ws<=W_LOAD0;
     end
    end
    W_HALT: ws<=W_HALT;
    default: ws<=W_IDLE;
   endcase
  end
 end
 assign fetch_ready=!reset&&memory_ready&&!quiesce&&!fault&&rs==R_IDLE&&!fetch_done&&!cache_owned[fetch_slot];
 assign rready=rs==R_DATA||rs==R_DRAIN;
 always_ff @(posedge clk) begin
  if(reset) begin
   role<=0;raw_bank<=0;opposite_bank<=0;neural<=0;neighbour_good<=0;row<=0;neighbour_row<=0;
   rs<=R_IDLE;arvalid<=0;araddr<=0;arlen<=0;read_slot<=0;read_tag<=0;
   read_offset<=0;read_beat<=0;read_count<=0;read_bad<=0;
   cache_owned<=0;fetch_done<=0;fetch_good<=0;done_slot<=0;done_tag<=0;fault<=0;
  end else begin
   // Loss of calibration latches quarantine; exposed transactions still drain.
   if(!memory_ready&&(!idle||cache_owned!=0)) fault<=1;
   // Protocol corruption cannot establish that all subordinate traffic drained.
   // Report the bad completion, but forbid new work until coordinated reset.
   if(write_response&&bid!=0) fault<=1;
   if(rs==R_DATA&&rvalid&&(rid!=0||rlast!=(read_beat==read_count-1))) fault<=1;
   if(fetch_done&&fetch_ack) fetch_done<=0;
   // The caller may release only after completion and pixel-side release acknowledgement.
   if(release_valid&&!(rs!=R_IDLE&&release_slot==read_slot)) cache_owned[release_slot]<=0;
   case(rs)
    R_IDLE: if(fetch_valid&&fetch_ready) begin
     role<=0;raw_bank<=fetch_bank;opposite_bank<=fetch_opposite;neural<=fetch_neural;
     row<=fetch_row;neighbour_good<=fetch_neighbour_good;
     neighbour_row<=fetch_parity?(fetch_row==0?ROW_W'(0):fetch_row-ROW_W'(1)):(fetch_row==ROWS-1?fetch_row:fetch_row+ROW_W'(1));
     read_slot<=fetch_slot;read_tag<=fetch_tag;cache_owned[fetch_slot]<=1;
     read_bad<=0;read_offset<=0;read_beat<=0;read_count<=5'(BEATS>16?16:BEATS);
     araddr<=raw_row_address(fetch_bank,fetch_row);arlen<=8'((BEATS>16?16:BEATS)-1);
     arvalid<=1;rs<=R_ADDR;
    end
    R_ADDR: if(arready) begin arvalid<=0;rs<=R_DATA;end
    R_DATA: if(rvalid) begin
     if(read_bad_now) read_bad<=1;
     if(rlast) begin
      if(read_bad||read_bad_now||fault||!memory_ready||(read_offset+read_count==role_beats&&(role==1))) begin
       fetch_done<=1;fetch_good<=!read_bad&&!read_bad_now&&!fault&&memory_ready;
       done_slot<=read_slot;done_tag<=read_tag;rs<=R_IDLE;
      end else if(read_offset+read_count==role_beats) begin
       role<=role+2'd1;read_offset<=0;read_beat<=0;
       read_count<=5'((role==2?(WIDTH-32)/8:BEATS)>16?16:(role==2?(WIDTH-32)/8:BEATS));
       araddr<=base_address(role+2'd1);
       arlen<=8'(((role==2?(WIDTH-32)/8:BEATS)>16?16:(role==2?(WIDTH-32)/8:BEATS))-1);
       arvalid<=1;rs<=R_ADDR;
      end else begin
       read_offset<=read_offset+7'(read_count);read_beat<=0;
       read_count<=5'((role_beats-read_offset-read_count)>16?16:(role_beats-read_offset-read_count));
       araddr<=araddr+30'(read_count*32);
       arlen<=8'(((role_beats-read_offset-read_count)>16?16:(role_beats-read_offset-read_count))-1);
       arvalid<=1;rs<=R_ADDR;
      end
     end else if(read_beat==read_count-1) begin
      // Malformed long burst: drain through RLAST, never overwrite another slot.
      read_bad<=1;rs<=R_DRAIN;
     end else read_beat<=read_beat+7'd1;
    end
    R_DRAIN: if(rvalid&&rlast) begin
     fetch_done<=1;fetch_good<=0;done_slot<=read_slot;done_tag<=read_tag;rs<=R_IDLE;
    end
    default: rs<=R_IDLE;
   endcase
  end
 end
endmodule
