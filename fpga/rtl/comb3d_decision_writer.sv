// Backpressured intermediate decisions, three 85-bit pixels per DDR beat.
// Small MLAB beat FIFO replaces extra complete-line M20K pages. The first-pass
// worker may wait; RF capture never waits for this writer. Only cold reset
// clears AXI. Abort discards an incomplete pack and drains queued/issued beats.
module comb3d_decision_writer #(
 parameter integer WIDTH=910,
 parameter logic [29:0] BASE=30'h04000000
)(
 input wire clk,reset,memory_ready,
 input wire line_start,output wire line_ready,
 input wire [2:0] line_bank,input wire [8:0] line_row,
 input wire [63:0] line_id,line_field,line_generation,
 input wire line_parity,line_setup,line_phase_good,input wire signed [15:0] line_phase,
 input wire pixel_valid,output wire pixel_ready,input wire [9:0] pixel_x,input wire [84:0] pixel_decision,
 input wire abort_line,seal_valid,output wire seal_ready,output logic seal_done,seal_good,input wire seal_ack,
 output logic fault,output wire idle,
 output logic [29:0] awaddr,output logic [7:0] awlen,output wire [2:0] awsize,
 output wire [1:0] awburst,output wire [6:0] awid,output logic awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,output wire wlast,wvalid,input wire wready,
 input wire [1:0] bresp,input wire [6:0] bid,input wire bvalid,output wire bready
);
 localparam integer TOTAL_BEATS=1+(WIDTH+2)/3;
 // 277-bit M20K FIFO: 21-bit {bank,row,beat} + 256-bit data (7 M20Ks, saves 140 MLAB ALMs).
 (* ramstyle="M20K, no_rw_check" *) logic [276:0] fifo[0:15];
 logic [276:0] head;
 logic head_valid;
 logic [3:0] wp,rp;logic [4:0] used;
 logic cap,sealing,bad_field;logic [9:0] expected_x;
 logic [1:0] lane;logic [169:0] partial;
 logic [2:0] cap_bank;logic [8:0] cap_row,cap_beat;
 typedef enum logic [2:0] {IDLE,ADDRESS,DATA,RESPONSE,HALT} state_t;
 state_t state;logic [3:0] burst_count,beat;
 wire space=used<16;
 assign line_ready=!reset&&memory_ready&&!fault&&!cap&&!sealing&&!seal_done&&space&&!abort_line;
 wire start=line_start&&line_ready;
 assign pixel_ready=!reset&&memory_ready&&!fault&&!sealing&&!seal_done&&!abort_line&&
  ((cap&&space)||start);
 wire accept=pixel_valid&&pixel_ready;
 wire ordered=pixel_x==(start?10'd0:expected_x)&&pixel_x<WIDTH;
 wire pack=accept&&ordered&&!start&&(lane==2||pixel_x==WIDTH-1);
 wire push=start||pack;
 wire pop=wvalid&&wready;
 wire [255:0] header={32'h43334432,3'd0,line_setup,line_phase_good,1'b1,line_parity,line_row,line_phase,
  line_generation,line_id,line_field};
 logic [254:0] packed_data;
 always_comb begin
  packed_data=0;
  if(lane==0)packed_data[84:0]=pixel_decision;
  else if(lane==1)packed_data[169:0]={pixel_decision,partial[84:0]};
  else packed_data={pixel_decision,partial};
 end
 wire [20:0] push_key=start?{line_bank,line_row,9'd0}:{cap_bank,cap_row,cap_beat};
 wire [276:0] push_word=start?{push_key,header}:{push_key,1'b0,packed_data};
 wire [3:0] next_rp=pop?(rp+4'd1):rp;
 wire [4:0] next_used=used+{4'd0,push}-{4'd0,pop};
 wire [29:0] head_address=BASE+{4'd0,head[276:256],5'd0};
 wire [8:0] head_offset=head[264:256]; // Address bits 13:5 within a 16 KiB row.
 wire [9:0] row_remaining=10'(TOTAL_BEATS)-{1'b0,head_offset};
 wire [3:0] desired_count=row_remaining>8?4'd8:4'(row_remaining);
 wire [3:0] available_count=used>=desired_count?desired_count:4'(used);
 assign awsize=3'd5;assign awburst=2'b01;assign awid=0;
 assign wstrb=32'hffffffff;assign wdata=head[255:0];
 assign wvalid=state==DATA&&head_valid;assign wlast=beat==burst_count-1;assign bready=state==RESPONSE;
 assign seal_ready=!reset&&!sealing&&!seal_done;
 assign idle=!cap&&used==0&&state==IDLE&&!awvalid&&!sealing;
 always_ff @(posedge clk)begin
  if(push)fifo[wp]<=push_word;
  head<=fifo[next_rp];
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   wp<=0;rp<=0;used<=0;head_valid<=0;cap<=0;sealing<=0;bad_field<=0;expected_x<=0;lane<=0;partial<=0;
   cap_bank<=0;cap_row<=0;cap_beat<=0;
   fault<=0;state<=IDLE;burst_count<=0;beat<=0;awaddr<=0;awlen<=0;awvalid<=0;seal_done<=0;seal_good<=0;
  end else begin
   if(!memory_ready&&!idle)fault<=1;
   if(seal_done&&seal_ack)begin seal_done<=0;bad_field<=0;end
   if(push)wp<=wp+4'd1;
   if(pop)rp<=rp+4'd1;
   used<=next_used;
   head_valid<=(next_used!=0)&&!(push&&(next_rp==wp));
   if(start)begin cap<=1;expected_x<=0;lane<=0;cap_bank<=line_bank;cap_row<=line_row;cap_beat<=9'd1;end
   if(accept)begin
    if(!ordered)begin cap<=0;bad_field<=1;end
    else begin
     expected_x<=pixel_x+10'd1;
     if(start)begin partial[84:0]<=pixel_decision;lane<=1;end
     else if(pack)begin lane<=0;cap_beat<=cap_beat+9'd1;end
     else begin partial[lane*85+:85]<=pixel_decision;lane<=lane+2'd1;end
     if(pixel_x==WIDTH-1)cap<=0;
    end
   end
   if(abort_line)begin cap<=0;lane<=0;bad_field<=1;end
   if(seal_valid&&seal_ready)begin
    sealing<=1;
    if(cap&&!(accept&&ordered&&pixel_x==WIDTH-1))begin cap<=0;lane<=0;bad_field<=1;end
   end
   if(sealing&&used==0&&state==IDLE&&!awvalid)begin
    sealing<=0;seal_done<=1;seal_good<=!fault&&!bad_field;
   end
   if(awvalid&&awready)awvalid<=0;
   case(state)
    IDLE:if(head_valid&&!fault&&memory_ready&&(used>=desired_count||sealing||abort_line))begin
     burst_count<=available_count;beat<=0;awaddr<=head_address;awlen<=8'(available_count)-8'd1;awvalid<=1;state<=ADDRESS;
    end
    ADDRESS:if(awvalid&&awready)state<=DATA;
    DATA:if(pop)begin if(wlast)state<=RESPONSE;else beat<=beat+4'd1;end
    RESPONSE:if(bvalid)begin
     if(bid!=0||bresp!=0||fault||!memory_ready)begin fault<=1;state<=HALT;end
     else state<=IDLE;
    end
    HALT:state<=HALT;
    default:state<=HALT;
   endcase
  end
 end
 // synthesis translate_off
 initial if(WIDTH<3||WIDTH>910||TOTAL_BEATS>512||BASE[25:0]!=0)$fatal(1,"unsupported decision layout");
 always @(posedge clk)if(!reset)begin
  if(pop&&used==0)$fatal(1,"decision FIFO underflow");
  if(push&&!space)$fatal(1,"decision FIFO overflow");
  if(pop&&head_address!=awaddr+30'(beat)*30'd32)$fatal(1,"noncontiguous decision burst");
 end
 // synthesis translate_on
endmodule
