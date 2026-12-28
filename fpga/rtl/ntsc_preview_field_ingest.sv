// Convert the existing line-repeat preview stream into field transactions.
// Keep even rows only: the raster reader performs line doubling at its clock.
module ntsc_preview_field_ingest #(
 parameter integer IDLE_CLOCKS=2000000,
 parameter integer PX_W=24,
 parameter bit     PAL_MODE=1'b0,
 parameter integer WIDTH = PAL_MODE ? 928 : 800,
 localparam int    IN_Y_W = PAL_MODE ? 10 : 9
)(
 input logic clk,reset,in_valid,output logic in_ready,
 input logic [PX_W-1:0] in_rgb,input logic in_good,in_colour_good,in_parity,
 input logic [63:0] in_field,input logic [9:0] in_x,input logic [IN_Y_W-1:0] in_y,
 output logic start_valid,input logic start_ready,
 output logic [63:0] start_field,output logic start_parity,
 output logic pixel_valid,input logic pixel_ready,
 output logic [PX_W-1:0] pixel_rgb,output logic pixel_good,pixel_colour_good,
 output logic [9:0] pixel_x,output logic [8:0] pixel_row,
 output logic end_valid
, output wire drain_idle
);

 typedef enum logic [1:0] {IDLE,OPEN,CLOSE} state_t;
 state_t state;logic have_last;logic [63:0] last_field;
 logic [$clog2(IDLE_CLOCKS+1)-1:0] idle;
 localparam logic [IN_Y_W-1:0] MAX_Y  = PAL_MODE ? IN_Y_W'(576) : IN_Y_W'(480);
 localparam logic [IN_Y_W-1:0] LAST_Y = PAL_MODE ? IN_Y_W'(574) : IN_Y_W'(478);
 localparam logic [9:0]        LAST_X = 10'(WIDTH - 1);
 wire relevant=!in_y[0]&&in_y<MAX_Y&&in_x<10'(WIDTH);
 wire new_field=!have_last||in_field!=last_field;
 assign start_valid=!reset&&state==IDLE&&in_valid&&relevant&&new_field;
 assign start_field=in_field;assign start_parity=in_parity;
 assign pixel_valid=!reset&&state==OPEN&&in_valid&&relevant&&!new_field;
 assign pixel_rgb=in_rgb;assign pixel_good=in_good;assign pixel_colour_good=in_colour_good;
 assign pixel_x=in_x;assign pixel_row=9'(in_y>>1);
 assign end_valid=!reset&&state==CLOSE;
 always_comb begin
  in_ready=0;
  if(!reset) begin
   if(!relevant) in_ready=1;
   else if(state==IDLE&&!new_field) in_ready=1; // Already sealed this field.
   else if(state==OPEN&&!new_field) in_ready=pixel_ready;
  end
 end
 always_ff @(posedge clk) begin
  if(reset) begin state<=IDLE;have_last<=0;last_field<=0;idle<=0;end
  else begin
   if(in_valid&&in_ready) idle<=0;
   else if(idle<IDLE_CLOCKS) idle<=idle+1'b1;
   case(state)
    IDLE: if(start_valid&&start_ready) begin state<=OPEN;last_field<=in_field;have_last<=1;idle<=0;end
    OPEN: if((in_valid&&relevant&&new_field)||idle==IDLE_CLOCKS ||
             (pixel_valid&&pixel_ready&&in_y==LAST_Y&&in_x==LAST_X)) state<=CLOSE;
    CLOSE: state<=IDLE;
    default: state<=IDLE;
   endcase
  end
 end
assign drain_idle=state==IDLE&&!in_valid&&!end_valid;
endmodule
