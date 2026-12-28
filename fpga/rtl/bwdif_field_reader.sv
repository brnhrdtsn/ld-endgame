// Walk sealed raw fields in vertical stripes. Loading each row once lets
// the stencil reuse its vertical neighbours in on-chip storage. Address and
// response ownership stay live across cancellation until RLAST.
module bwdif_field_reader #(parameter integer WIDTH=800, ROWS=240, PLANES=6, PX_BITS=8,
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8
)(
 input wire clk,reset,memory_ready,cancel,
 input wire job_valid,output wire job_ready,input wire [PLANES*4-1:0] banks,input wire single,
 output logic done,good,fault,input wire done_ready,
 output wire row_valid,input wire row_ready,output wire tile_valid,input wire tile_ready,
 output wire [2:0] tile_plane,output wire [ROW_W-1:0] tile_row,
 output wire [6:0] tile_xbeat,output wire [3:0] tile_offset,
 output wire [8*(2+3*PX_BITS)-1:0] tile_pixels,
 output wire [29:0] araddr,output wire [7:0] arlen,output wire arvalid,input wire arready,
 input wire [255:0] rdata,input wire [1:0] rresp,input wire [6:0] rid,
 input wire rvalid,rlast,output wire rready
);
 typedef enum logic [1:0] {IDLE,RESERVE,ADDR,DATA} state_t;
 state_t state;
 logic [PLANES*4-1:0] bank_ids;
 logic [2:0] plane;
 logic [ROW_W-1:0] row_index;
 logic [6:0] first_beat;
 logic [3:0] offset;
 logic abandoned,one_picture;
 wire last_plane=plane==(one_picture?3'd4:3'(PLANES-1));
 localparam integer BEATS=WIDTH/8;
 localparam bit     PAL_MAP = (ROWS > 256) || (WIDTH > 800);
 // synthesis translate_off
 initial if(WIDTH<8||WIDTH>1024||WIDTH%8||ROWS<1||ROWS>512||PLANES<5||PLANES>6)$fatal(1,"invalid field geometry");
 // synthesis translate_on
 wire last_stripe=int'(first_beat)+16>=BEATS;
 wire [3:0] last=last_stripe?4'(BEATS-1)-first_beat[3:0]:4'd15;
 wire stopping=abandoned||cancel||!memory_ready||fault;
 assign job_ready=state==IDLE&&!done&&!reset&&!stopping;
 assign row_valid=state==RESERVE&&!stopping;
 assign arvalid=state==ADDR;
 assign araddr = PAL_MAP ? {4'h2,bank_ids[plane*4+:4],9'(row_index),1'b0,first_beat,5'd0}
                         : {6'd0,bank_ids[plane*4+:4],8'(row_index),first_beat,5'd0};
 assign arlen={4'd0,last};
 wire invalid_response=rid!=0||rresp!=0||rlast!=(offset==last);
 assign tile_valid=state==DATA&&rvalid&&!stopping&&!invalid_response;
 assign rready=state==DATA&&(stopping||invalid_response||tile_ready);
 assign tile_plane=plane;
 assign tile_row=row_index;
 assign tile_xbeat=first_beat;
 assign tile_offset=offset;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 for(genvar lane=0;lane<8;lane++)
  assign tile_pixels[lane*PIX_W+:PIX_W]=rdata[lane*32+:PIX_W];
 always_ff @(posedge clk)begin
  if(reset)begin state<=IDLE;done<=0;good<=0;fault<=0;abandoned<=0;end
  else begin
   if(done&&done_ready)done<=0;
   if(state!=IDLE&&(cancel||!memory_ready))abandoned<=1;
   case(state)
    IDLE:begin
     abandoned<=0;
     if(job_valid&&job_ready)begin
      bank_ids<=banks;one_picture<=single;plane<=0;row_index<=0;first_beat<=0;offset<=0;state<=RESERVE;
     end
    end
    RESERVE:if(stopping)begin good<=0;done<=1;state<=IDLE;end
            else if(row_ready)state<=ADDR;
    ADDR:if(arready)state<=DATA;
    DATA:if(rvalid&&rready)begin
     if(invalid_response)abandoned<=1;
     if(rid!=0||rlast!=(offset==last))fault<=1;
     if(rlast)begin
      offset<=0;
      if(stopping||invalid_response||(last_plane&&int'(row_index)==ROWS-1&&last_stripe))begin
       good<=!stopping&&!invalid_response;done<=1;state<=IDLE;
      end else begin
       state<=ADDR;
       if(!last_plane)plane<=plane+1'b1;
       else begin
        state<=RESERVE;plane<=0;
        if(int'(row_index)==ROWS-1)begin row_index<=0;first_beat<=first_beat+7'd16;end
        else row_index<=row_index+1'b1;
       end
      end
     end else offset<=offset+1'b1;
    end
    default:state<=IDLE;
   endcase
  end
 end
endmodule
