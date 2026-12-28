// Accept one sealed six-field window, publish two progressive field pictures
// after AXI write acknowledgement, and retain all source pins until handoff.
module bwdif_pair #(parameter integer WIDTH=800,ROWS=240,PX_BITS=8)(
 input wire clk,reset,cancel,memory_ready,job_valid,output wire job_ready,
 input wire [23:0] banks,input wire parity,single,bypass_filter,single_filter,filter_second,input wire [63:0] first_time,second_time,
 output logic done,good,output wire fault,
 output wire picture_valid,input wire picture_ready,output wire [3:0] picture_bank,
 output wire picture_parity,output wire [63:0] picture_time,
 output wire [29:0] araddr,output wire [7:0] arlen,output wire arvalid,input wire arready,
 input wire [255:0] rdata,input wire [1:0] rresp,input wire [6:0] rid,input wire rvalid,rlast,
 output wire rready,
 output wire [29:0] awaddr,output wire [7:0] awlen,output wire awvalid,input wire awready,
 output wire [255:0] wdata,output wire wvalid,wlast,input wire wready,
 input wire [1:0] bresp,input wire [6:0] bid,input wire bvalid,output wire bready
);
 logic active,killed,read_finished,write_finished,second,one_picture;
 logic [7:0] centers;
 logic [63:0] times[2];
 logic first_parity;
 wire reader_ready,read_done,read_good,read_fault,write_done,write_good,write_fault;
 wire bad_read=read_done&&!read_good,bad_write=write_done&&!write_good;
 wire stopping=cancel||!memory_ready||killed||fault||bad_read||bad_write;
 assign fault=read_fault||write_fault;
 assign job_ready=!active&&!done&&reader_ready&&!stopping;
 wire accept=job_valid&&job_ready;
 wire start=accept&&!bypass_filter;
 wire filter_one=single||single_filter;
 wire [23:0] filter_banks=filter_second?{4'd0,banks[23:4]}:banks;
 localparam integer PIX_W = 2 + 3*PX_BITS;
 localparam integer ROW_W = (ROWS > 256) ? 9 : 8;
 wire row_valid,row_ready,tile_valid,tile_ready;
 wire [2:0] tile_plane;wire [ROW_W-1:0] tile_row;wire [6:0] tile_xbeat;wire [3:0] tile_offset;
 wire [8*PIX_W-1:0] tile_pixels;
 bwdif_field_reader #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS)) reader(.clk,.reset,.cancel(stopping),
  .memory_ready,.job_valid(start),.job_ready(reader_ready),.banks(filter_banks),.single(filter_one),.done(read_done),.good(read_good),
  .fault(read_fault),.done_ready(1'b1),.row_valid,.row_ready,.tile_valid,.tile_ready,.tile_plane,
  .tile_row,.tile_xbeat,.tile_offset,.tile_pixels,.araddr,.arlen,.arvalid,.arready,
  .rdata,.rresp,.rid,.rvalid,.rlast,.rready);
 wire valid,ready,next_picture;wire [PIX_W-1:0] pixel;wire [ROW_W-1:0] row_index;wire [9:0] x;
 bwdif_stripe #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS)) stripe(.clk,.reset(reset||stopping),.start,
  .pair_parity(parity^filter_second),.single(filter_one),.row_valid,.row_ready,.tile_valid,.tile_ready,.tile_plane,.tile_row,
  .tile_xbeat,.tile_offset,.tile_pixels,.out_valid(valid),.out_ready(ready),.out_pixel(pixel),
  .out_second(next_picture),.out_row(row_index),.out_x(x),.complete());
 bwdif_missing_writer #(.WIDTH(WIDTH),.ROWS(ROWS),.PX_BITS(PX_BITS)) writer(.clk,.reset,.cancel(stopping),.memory_ready,
  .start,.single(filter_one),.left_bank(filter_banks[11:8]),.right_bank(banks[15:12]),.valid,.ready,.second(next_picture),
  .row_index,.x,.pixel,.done(write_done),.good(write_good),.fault(write_fault),.done_ready(1'b1),
  .awaddr,.awlen,.awvalid,.awready,.wdata,.wvalid,.wlast,.wready,.bresp,.bid,.bvalid,.bready);
 assign picture_valid=active&&read_finished&&write_finished&&!stopping;
 assign picture_bank=second?centers[7:4]:centers[3:0];
 assign picture_time=times[second];
 assign picture_parity=first_parity^second;
 always_ff @(posedge clk)begin
  if(reset)begin active<=0;done<=0;good<=0;killed<=0;end
  else begin
   done<=0;
   if(!active)killed<=0;
   if(accept)begin
    active<=1;read_finished<=bypass_filter;write_finished<=bypass_filter;second<=0;one_picture<=single;
    centers<=banks[15:8];times[0]<=first_time;times[1]<=second_time;first_parity<=parity;
   end
   if(read_done)read_finished<=1;
   if(write_done)write_finished<=1;
   if(active&&stopping)begin
    killed<=1;
    if(read_finished&&write_finished)begin active<=0;done<=1;good<=0;end
   end else if(picture_valid&&picture_ready)begin
    second<=1;
    if(second||one_picture)begin active<=0;done<=1;good<=1;end
   end
  end
 end
endmodule
