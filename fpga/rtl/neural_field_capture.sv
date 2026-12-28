// Nonblocking capture ingress: insufficient space drops the whole field.
// Input pixel coordinates must be sequential within each included row.
module neural_field_capture #(parameter integer WIDTH=752,ROWS=240,PX_BITS=8,
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8
)(
 input logic clk,reset,enabled,free_valid,input logic [3:0] free_bank,
 input logic start_valid,input logic [63:0] start_field,input logic start_parity,
 input logic pixel_valid,input logic [9:0] pixel_x,input logic [8:0] pixel_row,
 input logic [1+3*PX_BITS:0] pixel_data,input logic end_valid,
 output logic line_valid,input logic line_ready,output logic [3:0] line_bank,
 output logic [ROW_W-1:0] line_row,output logic write_valid,input logic write_ready,
 output logic [1+3*PX_BITS:0] write_data,output logic abort_line,
 output logic seal_valid,input logic seal_ready,seal_done,seal_good,output logic seal_ack,
 output logic commit_valid,input logic commit_ready,
 output logic [3:0] commit_bank,output logic [ROWS-1:0] commit_rows,
 output logic [63:0] commit_field,output logic commit_parity,
 output logic busy,output logic [31:0] fields_dropped
);
 typedef enum logic [1:0] {IDLE,CAPTURE,FENCE,DRAIN} state_t;
 state_t state;logic bad,collecting;logic [9:0] next_x;logic [8:0] row;
 // Rows arrive in strictly increasing scanline order (0..ROWS-1): monotonic counters
 // replace 240-bit commit_rows FF+mux+decoder (-160 ALMs) while preserving exact &commit_rows!
 logic [8:0] next_min_row, rows_seen;
 assign commit_rows = {ROWS{(rows_seen == 9'(ROWS))}};
 logic held;logic [1+3*PX_BITS:0] held_data;
 wire coords=pixel_row<ROWS&&pixel_x<WIDTH;
 wire begin_row=state==CAPTURE&&!bad&&pixel_valid&&coords&&pixel_x==0&&!collecting&&(pixel_row>=next_min_row);
 assign line_valid=begin_row&&line_ready;
 assign line_bank=commit_bank;assign line_row=pixel_row[ROW_W-1:0];
 assign write_valid=held;assign write_data=held_data;
 wire ordered=coords&&((begin_row&&line_ready)||(collecting&&pixel_row==row&&pixel_x==next_x));
 assign abort_line=(state==CAPTURE&&collecting&&((pixel_valid&&!ordered)||end_valid));
 assign seal_valid=state==FENCE;
 assign seal_ack=state==DRAIN&&seal_done;
 assign commit_valid=state==DRAIN&&seal_done&&seal_good&&!bad&&(rows_seen!=9'd0);
 assign busy=state!=IDLE;
 wire rejected_start=start_valid&&!(state==IDLE&&enabled&&free_valid);
 wire rejected_commit=state==DRAIN&&seal_done&&(!commit_valid||!commit_ready);
 wire [32:0] drop_sum={1'b0,fields_dropped}+33'(rejected_start)+33'(rejected_commit);
 always_ff @(posedge clk) begin
  if(reset) begin
   state<=IDLE;bad<=0;collecting<=0;next_x<=0;row<=0;held<=0;held_data<=0;
   commit_bank<=0;next_min_row<=0;rows_seen<=0;commit_field<=0;commit_parity<=0;fields_dropped<=0;
  end else begin
   held<=0;
   if(rejected_start||rejected_commit) fields_dropped<=drop_sum[32]?32'hffffffff:drop_sum[31:0];
   if(start_valid) begin
    if(state==IDLE&&enabled&&free_valid) begin
     state<=CAPTURE;commit_bank<=free_bank;next_min_row<=0;rows_seen<=0;commit_field<=start_field;
     commit_parity<=start_parity;bad<=0;collecting<=0;
    end
   end
   if(state==CAPTURE) begin
    if(held&&!write_ready) bad<=1;
    if(pixel_valid&&!bad) begin
     if(!ordered) begin bad<=1;collecting<=0;end
     else begin
      held<=1;held_data<=pixel_data;row<=pixel_row;next_x<=pixel_x+10'd1;
      collecting<=pixel_x!=WIDTH-1;
      if(pixel_x==WIDTH-1) begin next_min_row<=pixel_row+9'd1; rows_seen<=rows_seen+9'd1; end
     end
    end
    if(end_valid) begin state<=FENCE;if(collecting) bad<=1;collecting<=0;end
   end
   if(state==FENCE&&seal_ready) state<=DRAIN;
   if(state==DRAIN&&seal_done) begin
    state<=IDLE;
   end
  end
 end
endmodule
