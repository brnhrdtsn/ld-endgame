// Full-precision Q12 capture into two complete-line pages. Never backpressures RF.
// DDR layout: 32..64 MiB, 4 MiB per field bank, 8 KiB per row.
// Beat zero is provenance/burst metadata, followed by 912 padded 64-bit raw+C2 words.
// Only cold reset may clear the AXI state; source breaks use seal/abort.
module comb3d_reuse_writer #(
 parameter integer WIDTH=910,
 parameter logic [29:0] BASE=30'h02000000
)(
 input logic clk,reset,memory_ready,
 input logic line_start,output logic line_ready,
 input logic [2:0] line_bank,input logic [8:0] line_row,
 input logic [63:0] line_id,line_field,line_generation,
 input logic line_parity,line_known,line_setup,
 input logic pixel_valid,input logic [9:0] pixel_x,
 input logic signed [23:0] pixel_sample,input logic pixel_good,input wire pixel_repaired=1'b0,input wire pixel_shallow=1'b0,
 input wire signed [18:0] pixel_c2,input wire pixel_c2_good,
 input logic desc_valid,desc_good,input logic signed [15:0] desc_phase,
 input logic [63:0] desc_line,
 input logic abort_line,
 input logic seal_valid,output logic seal_ready,seal_done,seal_good,input logic seal_ack,
 output logic [31:0] dropped_lines,
 output logic fault,idle,
 output logic [29:0] awaddr,output logic [7:0] awlen,
 output wire [2:0] awsize,output wire [1:0] awburst,output wire [6:0] awid,
 output logic awvalid,input logic awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,
 output wire wlast,wvalid,input logic wready,
 input logic [1:0] bresp,input logic [6:0] bid,input logic bvalid,output wire bready
);
 localparam integer DATA_BEATS=(WIDTH+3)/4,TOTAL_BEATS=DATA_BEATS+1;
 logic [63:0] f_field, f_generation;
 logic [2:0]  f_bank;
 logic        f_parity, f_known;
 logic [63:0] h_line_id[0:1];
 logic signed [15:0] h_phase[0:1];
 logic [8:0]  h_row[0:1];
 logic [1:0]  h_pgood, h_setup;
 logic [1:0] occupied,complete,phase_known;
 logic cap,cap_page,tail,head;
 logic [9:0] expected_x;
 logic [93:0] low_pair;
 wire [93:0] sample_pair;
 logic pair;
 logic sealing,bad_field;
 typedef enum logic [2:0] {W_IDLE,W_ADDR,W_LOAD,W_PACK,W_SEND,W_RESP,W_HALT} state_t;
 state_t state;
 logic [7:0] offset;
 logic [3:0] beat,count;
 wire field_compat=(occupied==2'b00)||(line_field==f_field&&line_generation==f_generation&&line_bank==f_bank&&line_parity==f_parity&&line_known==f_known);
 wire accept_start=line_start&&line_ready;
 wire accept_pixel=pixel_valid&&(cap||accept_start)&&!abort_line&&!fault;
 wire selected_page=cap?cap_page:tail;
 wire ordered=pixel_x==(accept_start?10'd0:expected_x)&&pixel_x<WIDTH;
 assign line_ready=!reset&&memory_ready&&!fault&&!sealing&&!seal_done&&!cap&&!occupied[tail]&&field_compat;
 assign seal_ready=!reset&&!sealing&&!seal_done;
 assign idle=!cap&&occupied==0&&state==W_IDLE&&!awvalid&&!sealing;
 assign awsize=3'd5;assign awburst=2'b01;assign awid=0;
 assign wstrb=32'hffffffff;
 assign wvalid=state==W_SEND;assign wlast=beat==count-1;
 assign bready=state==W_RESP;
 comb3d_reuse_capture_ram storage(.clk,.write(accept_pixel&&ordered),.write_address({selected_page,pixel_x}),
  .data({pixel_shallow,pixel_repaired,pixel_c2_good,pixel_c2,pixel_good,pixel_sample}),.read(state==W_LOAD&&offset+beat!=0),
  .read_address({head,9'((offset+beat-1)*2+pair)}),.q(sample_pair));
 always_ff @(posedge clk)begin
  if(state==W_PACK&&!pair)low_pair<=sample_pair;
 end
 wire [255:0] head_header={32'h43335231,3'd0,h_setup[head],h_pgood[head],f_known,f_parity,h_row[head],h_phase[head],f_generation,h_line_id[head],f_field};
 wire [7:0] data_beat_idx=offset+{4'd0,beat}-8'd1;
 wire [9:0] base_px={data_beat_idx,2'b00};
 logic [255:0] packed_wdata;
 always_comb begin
  if(offset==8'd0&&beat==4'd0)begin
   packed_wdata=head_header;
  end else begin
   packed_wdata[  0+:64]=({22'd0,base_px}+32'd0<WIDTH)?{17'd0,low_pair[ 0+:47]}:64'd0;
   packed_wdata[ 64+:64]=({22'd0,base_px}+32'd1<WIDTH)?{17'd0,low_pair[47+:47]}:64'd0;
   packed_wdata[128+:64]=({22'd0,base_px}+32'd2<WIDTH)?{17'd0,sample_pair[ 0+:47]}:64'd0;
   packed_wdata[192+:64]=({22'd0,base_px}+32'd3<WIDTH)?{17'd0,sample_pair[47+:47]}:64'd0;
  end
 end
 assign wdata=packed_wdata;
 always_ff @(posedge clk)begin
  if(reset)begin
   occupied<=0;complete<=0;phase_known<=0;cap<=0;cap_page<=0;tail<=0;head<=0;
   expected_x<=0;pair<=0;sealing<=0;seal_done<=0;seal_good<=0;bad_field<=0;
   dropped_lines<=0;fault<=0;state<=W_IDLE;offset<=0;beat<=0;count<=0;
   awaddr<=0;awlen<=0;awvalid<=0;
   f_field<=64'd0;f_generation<=64'd0;f_bank<=3'd0;f_parity<=1'b0;f_known<=1'b0;
   h_pgood<=2'b00;h_setup<=2'b00;
   for(int p=0;p<2;p++)begin h_line_id[p]<=64'd0;h_phase[p]<=16'sd0;h_row[p]<=9'd0;end
  end else begin
   if(!memory_ready&&!idle)fault<=1;
   if(seal_done&&seal_ack)begin seal_done<=0;bad_field<=0;end
   if(line_start&&!line_ready&&dropped_lines!=32'hffffffff)begin dropped_lines<=dropped_lines+1;bad_field<=1;end
   if(accept_start)begin
    cap<=1;cap_page<=tail;occupied[tail]<=1;complete[tail]<=0;phase_known[tail]<=0;
    expected_x<=0;
    if(occupied==2'b00)begin
     f_field<=line_field;f_generation<=line_generation;f_bank<=line_bank;f_parity<=line_parity;f_known<=line_known;
    end
    h_line_id[tail]<=line_id;h_row[tail]<=line_row;h_phase[tail]<=16'sd0;h_pgood[tail]<=1'b0;h_setup[tail]<=line_setup;
   end
   if(accept_pixel)begin
    if(!ordered)begin cap<=0;occupied[selected_page]<=0;bad_field<=1;end
    else begin
     expected_x<=pixel_x+10'd1;
     if(pixel_x==WIDTH-1)begin complete[selected_page]<=1;cap<=0;tail<=!selected_page;end
    end
   end
   if(desc_valid)for(int p=0;p<2;p++)if(occupied[p]&&h_line_id[p]==desc_line)begin
    h_phase[p]<=desc_phase;h_pgood[p]<=desc_good;phase_known[p]<=1;
   end
   if(abort_line&&cap)begin cap<=0;occupied[cap_page]<=0;complete[cap_page]<=0;bad_field<=1;end
   if(seal_valid&&seal_ready)begin
    sealing<=1;
    if(cap&&!(accept_pixel&&ordered&&pixel_x==WIDTH-1))begin cap<=0;occupied[cap_page]<=0;complete[cap_page]<=0;bad_field<=1;end
   end
   // A missing burst result must not deadlock the entire video stream.
   if(sealing)for(int p=0;p<2;p++)if(occupied[p]&&complete[p]&&!phase_known[p]&&!(desc_valid&&h_line_id[p]==desc_line))begin
    phase_known[p]<=1;h_pgood[p]<=0;
   end
   if(sealing&&occupied==0&&state==W_IDLE&&!awvalid)begin sealing<=0;seal_done<=1;seal_good<=!fault;end
   if(awvalid&&awready)awvalid<=0;
   case(state)
    W_IDLE:if(occupied[head]&&complete[head]&&phase_known[head]&&!fault&&memory_ready)begin
     offset<=0;beat<=0;pair<=0;count<=4'(TOTAL_BEATS>8?8:TOTAL_BEATS);
     awaddr<=BASE+{5'd0,f_bank,h_row[head],13'd0};awlen<=8'((TOTAL_BEATS>8?8:TOTAL_BEATS)-1);awvalid<=1;state<=W_ADDR;
    end else if(!occupied[head]&&occupied[!head])head<=!head;
    W_ADDR:if(awvalid&&awready)state<=W_LOAD;
    W_LOAD:state<=offset+beat==0?W_SEND:W_PACK;
    W_PACK:if(pair==1)begin pair<=0;state<=W_SEND;end else begin pair<=pair+1'b1;state<=W_LOAD;end
    W_SEND:if(wready)begin
     if(wlast)state<=W_RESP;else begin beat<=beat+1'b1;state<=W_LOAD;end
    end
    W_RESP:if(bvalid)begin
     if(bid!=0||bresp!=0||fault||!memory_ready)begin fault<=1;state<=W_HALT;end
     else if(offset+count==TOTAL_BEATS)begin
      occupied[head]<=0;complete[head]<=0;phase_known[head]<=0;head<=!head;state<=W_IDLE;
     end else begin
      offset<=offset+8'(count);beat<=0;
      count<=4'((TOTAL_BEATS-offset-count)>8?8:(TOTAL_BEATS-offset-count));
      awaddr<=awaddr+30'(count)*30'd32;
      awlen<=8'(((TOTAL_BEATS-offset-count)>8?8:(TOTAL_BEATS-offset-count))-1);awvalid<=1;state<=W_ADDR;
     end
    end
    W_HALT:state<=W_HALT;
    default:state<=W_IDLE;
   endcase
  end
 end
 // synthesis translate_off
 initial begin
  if(WIDTH<8||WIDTH>910||TOTAL_BEATS>256||BASE[23:0]!=0)$fatal(1,"unsupported comb DDR layout");
 end
 // synthesis translate_on
endmodule
