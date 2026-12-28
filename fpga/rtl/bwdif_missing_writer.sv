// Store only synthesized rows. Raw native rows remain in their sealed banks.
// The derived row shares its native field's bank id in a separate DDR region.
module bwdif_missing_writer #(parameter integer WIDTH=800,ROWS=240,PX_BITS=8,
 parameter logic [29:0] DERIVED_BASE=30'h10000000,
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8
)(
 input wire clk,reset,cancel,memory_ready,start,single,
 input wire [3:0] left_bank,right_bank,
 input wire valid,output wire ready,input wire second,input wire [ROW_W-1:0] row_index,
 input wire [9:0] x,input wire [1+3*PX_BITS:0] pixel,
 output logic done,good,fault,input wire done_ready,
 output logic [29:0] awaddr,output logic [7:0] awlen,output logic awvalid,input wire awready,
 output wire [255:0] wdata,output wire wlast,wvalid,input wire wready,
 input wire [1:0] bresp,input wire [6:0] bid,input wire bvalid,output wire bready
);
 typedef enum logic [1:0] {IDLE,LOAD,SEND,RESP} state_t;
 state_t state;
 logic active,ended,aborted,head,tail,one_picture;
 logic [1:0] occupied;
 logic [7:0] banks;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam bit     PAL_MAP = (ROWS > 256) || (WIDTH > 800);
 // The folded BWDIF produces one pixel per six clocks. Collect the
 // synthesized scanlines directly in one 512xPIX_W M20K block. The read port
 // assembles one AXI beat while the next page is still being filled.
 (* ramstyle="M20K" *) logic [PIX_W-1:0] data_ram[512];
 logic [PIX_W-1:0] read_pixel;
 logic [3:0] load_lane;
 logic [8*PIX_W-1:0] beat_q;
 logic [ROW_W-1:0] rows[2];
 logic [2:0] stripes[2];
 logic last_page[2];
 logic plane;
 logic [3:0] offset;
 wire [3:0] final_offset=int'(stripes[head])*128+128>WIDTH?4'((WIDTH%128)/8-1):4'd15;
 assign ready=active&&!occupied[tail]&&!ended&&!cancel&&!aborted&&memory_ready&&!fault;
 wire take=ready&&valid;
 always_ff @(posedge clk)begin
  if(take)data_ram[{tail,second,x[6:0]}]<=pixel;
  if(state==LOAD)begin
   read_pixel<=data_ram[{head,plane,offset,load_lane[2:0]}];
   if(load_lane!=0)beat_q[PIX_W*3'(load_lane-1'b1)+:PIX_W]<=read_pixel;
  end
 end
 for(genvar l=0;l<8;l++)assign wdata[l*32+:32]=32'(beat_q[l*PIX_W+:PIX_W]);
 assign wvalid=state==SEND;
 assign wlast=offset==final_offset;
 assign bready=state==RESP&&!awvalid;
 wire stopping=cancel||aborted||!memory_ready||fault;
 function automatic logic [29:0] address(input logic p);
  if (PAL_MAP)
   return 30'h0C000000+{4'd0,(p?banks[7:4]:banks[3:0]),9'(rows[head]),1'b0,stripes[head],9'd0};
  else
   return DERIVED_BASE+{6'd0,(p?banks[7:4]:banks[3:0]),8'(rows[head]),stripes[head],9'd0};
 endfunction
 always_ff @(posedge clk)begin
  if(reset)begin
   active<=0;ended<=0;aborted<=0;occupied<=0;head<=0;tail<=0;
   state<=IDLE;load_lane<=0;awvalid<=0;done<=0;good<=0;fault<=0;
  end else begin
   if(done_ready)done<=0;
   if(awvalid&&awready)awvalid<=0;
   if(start)begin
    active<=1;ended<=0;aborted<=0;one_picture<=single;banks<={right_bank,left_bank};
   end
   if(active&&stopping)aborted<=1;
   if(take&&(one_picture||second)&&(x[6:0]==127||int'(x)==WIDTH-1))begin
    occupied[tail]<=1;rows[tail]<=row_index;stripes[tail]<=x[9:7];
    last_page[tail]<=int'(x)==WIDTH-1&&int'(row_index)==ROWS-1;
    if(int'(x)==WIDTH-1&&int'(row_index)==ROWS-1)ended<=1;
    tail<=!tail;
   end
   case(state)
    IDLE:begin
     if(active&&stopping)begin
      occupied<=0;tail<=0;head<=0;active<=0;done<=1;good<=0;
     end else if(occupied[head])begin
      offset<=0;plane<=0;awaddr<=address(0);awlen<={4'd0,final_offset};
      awvalid<=1;state<=LOAD;
     end
    end
    LOAD:begin
     if(load_lane==8)begin state<=SEND;load_lane<=0;end
     else load_lane<=load_lane+1'b1;
    end
    SEND:if(wready)begin
     if(wlast)state<=RESP;
     else begin offset<=offset+1'b1;state<=LOAD;end
    end
    RESP:if(bvalid&&bready)begin
     if(bid!=0)fault<=1;
     if(bresp!=0||bid!=0||stopping)begin aborted<=1;state<=IDLE;end
     else if(!plane&&!one_picture)begin
      offset<=0;plane<=1;awaddr<=address(1);awvalid<=1;state<=LOAD;
     end else begin
      occupied[head]<=0;head<=!head;state<=IDLE;
      if(last_page[head])begin active<=0;done<=1;good<=1;end
     end
    end
   endcase
  end
 end
endmodule
