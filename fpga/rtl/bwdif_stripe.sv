// Reconstruct the missing RGB rows of two adjacent fields with one DSP.
// One ring per temporal plane, shared by both pictures. Each ring reads one
// vertical offset per clock. Its write port unpacks two RGB pixels per clock.
module bwdif_stripe #(parameter integer WIDTH=800,ROWS=240,PX_BITS=8,
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8
)(
 input wire clk,reset,start,pair_parity,single,
 input wire row_valid,output wire row_ready,input wire tile_valid,output wire tile_ready,
 input wire [2:0] tile_plane,input wire [ROW_W-1:0] tile_row,
 input wire [6:0] tile_xbeat,input wire [3:0] tile_offset,input wire [8*(2+3*PX_BITS)-1:0] tile_pixels,
 output wire out_valid,input wire out_ready,output wire [1+3*PX_BITS:0] out_pixel,
 output logic out_second,output logic [ROW_W-1:0] out_row,output logic [9:0] out_x,
 output logic complete
);
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam bit FAST_5CLK = (WIDTH > 800);
 logic active,parity,one_picture;
 logic [6:0] stripe;
 logic [ROW_W-1:0] available,compute_row;
 logic [6:0] col;
 logic second;
 wire [7:0] columns=(WIDTH-int'(stripe)*8>=128)?8'd128:8'(WIDTH-int'(stripe)*8);
 wire last_col=8'(col)+8'd1==columns;
 logic held;
 logic [1:0] chunk;
 logic [8*PIX_W-1:0] held_pixels;
 logic [2:0] wr_plane,wr_ring;
 logic [3:0] wr_beat;
 logic finish_row;
 assign row_ready=active&&tile_xbeat==stripe&&int'(tile_row)<int'(compute_row)+6;
 // Accept DDR responses at bus speed. Holding RREADY low for the four
 // unpack clocks also holds the comb reader behind this AXI burst.
 logic [5:0] write_ptr,read_ptr;
 (* ramstyle="M20K, no_rw_check" *) logic [8*PIX_W+10:0] ingress[32];
 assign tile_ready=active&&write_ptr-read_ptr!=6'd32;
 wire take_beat=tile_valid&&tile_ready;
 wire unpack=write_ptr!=read_ptr&&(!held||chunk==3);
 always_ff @(posedge clk)if(take_beat)
  ingress[write_ptr[4:0]]<={tile_plane==(one_picture?4:5)&&tile_offset==4'((columns>>3)-1'b1),
                            tile_plane,tile_row[2:0],tile_offset,tile_pixels};
 always_ff @(posedge clk)begin
  if(reset||start)begin held<=0;chunk<=0;write_ptr<=0;read_ptr<=0;end
  else begin
   if(take_beat)write_ptr<=write_ptr+1'b1;
   if(held)begin chunk<=chunk+1'b1;if(chunk==3)held<=0;end
   if(unpack)begin
    held<=1;chunk<=0;read_ptr<=read_ptr+1'b1;
    {finish_row,wr_plane,wr_ring,wr_beat,held_pixels}<=ingress[read_ptr[4:0]];
   end
  end
 end
 // A word holds two adjacent pixels. Only six small mixed-width rings are
 // needed, and the six planes share the same read address.
 logic [8:0] rd_addr;logic rd_odd;wire advance;
 wire [PIX_W-1:0] sample_q[6];
 wire [2*PIX_W-1:0] packed_write=held_pixels[2*PIX_W*chunk+:2*PIX_W];
 for(genvar f=0;f<6;f++)begin: store
  (* ramstyle="M20K" *) logic [2*PIX_W-1:0] ring_mem[0:511];
  logic [2*PIX_W-1:0] q;
  always_ff @(posedge clk)begin
   if(held&&wr_plane==3'(f))ring_mem[{wr_ring,wr_beat,chunk}]<=packed_write;
   if(advance)q<=ring_mem[rd_addr];
  end
  assign sample_q[f]=rd_odd?q[2*PIX_W-1:PIX_W]:q[PIX_W-1:0];
 end
 // A five-clock gather for the next pixel overlaps the DSP service of the
 // previous one. Register only the 18 words the stencil uses.
 // In FAST_5CLK mode (PAL 928x288), bwdif_component runs at 1 component/clock
 // (FAST_PIPE=1), eliminating the idle 6th cycle for 5 clocks/pixel (33.4 ms / 40 ms)
 // with zero extra tap storage.
 logic [2:0] phase;
 logic gather,gather_second,gather_parity;
 logic [1:0] gather_mode;
 logic [2:0] response_phase;
 logic response,have_taps;
 logic [PIX_W-1:0] gathered[18];
 logic [2*PX_BITS-1:0] issued[18];
 logic [1:0] issue_mode;
 logic [1:0] issue_flags;
 logic       issue_near_2tap;
 wire spatial_parity=parity^second;
 wire signed [10:0] read_row=$signed({2'b0,9'(compute_row)})+$signed({8'd0,phase})-11'sd2;
 wire [2:0] ring_row=read_row<0?3'd0:read_row>=ROWS?3'(ROWS-1):read_row[2:0];
 assign rd_addr={ring_row,col[6:1]};
 wire rows_ready=available==ROWS||int'(available)>int'(compute_row)+2;
 // A stalled writer freezes the DSP, its tags, the RAM read response, and
 // both tap sets together. The independent load port may finish its window.
 logic [1:0] output_channel;
 wire component_valid,component_ready;
 logic [PX_BITS-1:0] blue,green;
 wire [PX_BITS-1:0] component;
 wire retire_component=output_channel!=2||out_ready;
 assign advance=!component_valid||retire_component;
 wire [PIX_W-1:0] incoming[5];
 for(genvar f=0;f<5;f++)begin: pick_planes
  assign incoming[f]=gather_second?sample_q[f+1]:sample_q[f];
 end
 wire [ROW_W:0] y={compute_row,!spatial_parity};
 wire edge_line=y<4||int'(y)+5>2*ROWS;
 wire [1:0] mode_now=!edge_line?0:(y<2||int'(y)+3>2*ROWS?2:1);
 // Gate temporal BWDIF mode on the 3-field inner core (t at -1/+1, t-1 & t+1 at -2/0/+2)
 // instead of all 25 taps (t+/-2, row+/-4) to keep isolated dropouts from forcing wide spatial fallback.
 wire [1:0] core_flags=gathered[0][PIX_W-1:PIX_W-2]&gathered[1][PIX_W-1:PIX_W-2]&
                       gathered[9][PIX_W-1:PIX_W-2]&gathered[10][PIX_W-1:PIX_W-2]&gathered[11][PIX_W-1:PIX_W-2]&
                       gathered[14][PIX_W-1:PIX_W-2]&gathered[15][PIX_W-1:PIX_W-2]&gathered[16][PIX_W-1:PIX_W-2];
 wire [1:0] near_flags=gathered[0][PIX_W-1:PIX_W-2]&gathered[1][PIX_W-1:PIX_W-2];
 wire [1:0] spatial_flags=near_flags&gathered[2][PIX_W-1:PIX_W-2]
                          &(gather_parity?gathered[3][PIX_W-1:PIX_W-2]:incoming[2][PIX_W-1:PIX_W-2]);
 // When outer spatial tap t[2]/t[3] is missing (e.g., bottom active row above blank row 287),
 // fall back to exact 2-tap vertical midpoint by mirroring t[0]->t[2], t[1]->t[3] (5077-981 = 4096).
 wire       use_near_2tap=!core_flags[1]&&!spatial_flags[1]&&near_flags[1];
 wire       p0_near_2tap =FAST_5CLK?use_near_2tap:issue_near_2tap;
 wire [1:0] p0_mode=core_flags[1]?gather_mode:2'd3;
 wire [1:0] p0_flags=core_flags[1]?core_flags:(spatial_flags[1]?spatial_flags:near_flags);
 wire [18*PX_BITS-1:0] component_taps;
 for(genvar t=0;t<18;t++)begin: mux_taps
  wire [PX_BITS-1:0] p0_tap =
      (FAST_5CLK && t == 12) ? incoming[1][PX_BITS-1:0] :
      (FAST_5CLK && t == 17) ? incoming[3][PX_BITS-1:0] :
      (t == 2 && p0_near_2tap) ? gathered[0][PX_BITS-1:0] :
      (t == 3 && p0_near_2tap) ? gathered[1][PX_BITS-1:0] :
      (FAST_5CLK && t == 3 && !gather_parity) ? incoming[2][PX_BITS-1:0] :
      gathered[t][PX_BITS-1:0];
  assign component_taps[PX_BITS*t+:PX_BITS]=(phase==3'd0)?p0_tap:issued[t][PX_BITS-1:0];
 end
 wire math_in_valid = FAST_5CLK
     ? (advance && ((phase==3'd0) ? response : (have_taps && (phase==3'd1 || phase==3'd2))))
     : (have_taps && !phase[0] && advance);
 wire [1:0] math_mode = (FAST_5CLK && phase==3'd0) ? p0_mode : issue_mode;
 bwdif_component #(.PX_BITS(PX_BITS),.FAST_PIPE(FAST_5CLK)) math(.clk,.reset(reset||start),.in_valid(math_in_valid),
  .out_ready(retire_component),.in_ready(component_ready),.mode(math_mode),
  .taps(component_taps),.out_valid(component_valid),.pixel(component));
 logic [1:0] tag0,tag1,tag2,tag3,tag4;
 always_ff @(posedge clk)if(advance)begin
  tag0<=(FAST_5CLK && phase==3'd0)?p0_flags:issue_flags;tag1<=tag0;tag2<=tag1;tag3<=tag2;tag4<=tag3;
 end
 assign out_valid=component_valid&&output_channel==2;
 assign out_pixel={tag4,component,green,blue};
 logic [6:0] out_stripe;
 logic [6:0] out_col;
 wire [7:0] out_columns=WIDTH-int'(out_stripe)*8>=128?8'd128:8'(WIDTH-int'(out_stripe)*8);
 assign out_x={out_stripe,3'd0}+10'(out_col);
 always_ff @(posedge clk)begin
  if(reset||start)begin
   output_channel<=0;out_stripe<=0;out_row<=0;out_col<=0;out_second<=0;complete<=0;
  end else begin
   complete<=0;
   if(component_valid&&retire_component)begin
    if(output_channel==0)blue<=component;
    if(output_channel==1)green<=component;
    if(output_channel==2)begin
     output_channel<=0;
     out_second<=!one_picture&&!out_second;
     if(out_second||one_picture)begin
      if(8'(out_col)+1'b1==out_columns)begin
       out_col<=0;
       if(int'(out_row)==ROWS-1)begin
        out_row<=0;out_stripe<=out_stripe+7'd16;
        if(int'(out_stripe)+16>=WIDTH/8)complete<=1;
       end else out_row<=out_row+1'b1;
      end else out_col<=out_col+1'b1;
     end
    end else output_channel<=output_channel+1'b1;
   end
  end
 end
 always_ff @(posedge clk)begin
  if(reset||start)begin
   active<=start&&!reset;parity<=pair_parity;one_picture<=single;stripe<=0;compute_row<=0;col<=0;second<=0;
   phase<=0;response<=0;gather<=0;have_taps<=0;available<=0;issue_near_2tap<=0;
  end else begin
   if(held&&chunk==3&&finish_row)available<=available+1'b1;
   if(advance)begin
    rd_odd<=col[0];response_phase<=phase;
    response<=phase<5&&(phase==0?active&&rows_ready:gather);
    if(phase==0)begin
     gather<=active&&rows_ready;gather_second<=second;gather_parity<=spatial_parity;
     gather_mode<=mode_now;
    end
    if(response&&!(FAST_5CLK&&phase==3'd0))begin
     gathered[8+response_phase]<=incoming[1];gathered[13+response_phase]<=incoming[3];
     if(response_phase==(gather_parity?1:2))begin
      gathered[0]<=incoming[2];gathered[4]<=incoming[0];gathered[6]<=incoming[4];
     end
     if(response_phase==(gather_parity?2:3))begin
      gathered[1]<=incoming[2];gathered[5]<=incoming[0];gathered[7]<=incoming[4];
     end
     if(response_phase==(gather_parity?0:1))gathered[2]<=incoming[2];
     if(response_phase==(gather_parity?3:4))gathered[3]<=incoming[2];
    end
    if((!FAST_5CLK && phase==3'd2) || (FAST_5CLK && phase==3'd1))begin
     for(int t=0;t<18;t++)issued[t][PX_BITS-1:0]<=issued[t][2*PX_BITS-1:PX_BITS];
    end
    if((!FAST_5CLK && phase==3'd5) || (FAST_5CLK && phase==3'd0))begin
     have_taps<=FAST_5CLK?response:gather;
     // Channel 0 is consumed directly at phase 0 before response overwrites any tap.
     for(int t=0;t<18;t++)issued[t]<=gathered[t][3*PX_BITS-1:PX_BITS];
     // The last RAM response is concurrent with this transfer.
     issued[12]<=incoming[1][3*PX_BITS-1:PX_BITS];issued[17]<=incoming[3][3*PX_BITS-1:PX_BITS];
     if(use_near_2tap)begin
      issued[2]<=gathered[0][3*PX_BITS-1:PX_BITS];
      issued[3]<=gathered[1][3*PX_BITS-1:PX_BITS];
     end else if(!gather_parity)begin
      issued[3]<=incoming[2][3*PX_BITS-1:PX_BITS];
     end
     issue_near_2tap<=use_near_2tap;
     issue_mode<=p0_mode;
     issue_flags<=p0_flags;
    end
    if((!FAST_5CLK && phase==3'd5) || (FAST_5CLK && phase==3'd4))begin
     phase<=0;
     if(gather)begin
      second<=!one_picture&&!second;
      if(second||one_picture)begin
       if(last_col)begin
        col<=0;
        if(int'(compute_row)==ROWS-1)begin
         compute_row<=0;available<=0;stripe<=stripe+7'd16;
         if(int'(stripe)+16>=WIDTH/8)active<=0;
        end else compute_row<=compute_row+1'b1;
       end else col<=col+1'b1;
      end
     end
    end else phase<=phase+1'b1;
   end
  end
 end
endmodule
