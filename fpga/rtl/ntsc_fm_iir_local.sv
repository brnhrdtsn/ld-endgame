// Isolated 320-sample core / 96-sample guards, three in-place 512x28 banks.
// One 256x25 synchronous history retains 192 overlapping input samples.
// Outputs are provisional until whole-block reverse completion. Cold reset only.
module ntsc_fm_iir_local #(
 parameter bit PAL_MODE = 1'b0
)(
 input wire clk,reset,
 input wire epoch_valid,output wire epoch_ready,
 input wire capture_valid,input wire signed [23:0] capture_data,input wire capture_good,
 output logic out_valid,input wire out_ready,output wire signed [27:0] out_data,
 output wire out_good,
 output logic fault,output wire [8:0] history_level,
 input wire wideband=1'b0,
 output logic wideband_applied
);
 localparam logic [9:0] CORE=10'd320,N=10'd512;
 localparam integer GUARD=96;
 typedef enum logic[2:0]{FREE,FILL,FULL,REVERSE,READY,OUTPUT} bank_state;
 bank_state state[0:2];
 logic [2:0] good, bank_wb;
 logic [1:0] fs,rs,os;
 logic fa,ra,oa,armed;
 logic [7:0] wp,bp;
 logic [8:0] used;
 logic [9:0] fi,ri,oi;
 logic fv,rv;
 logic [24:0] raw_q;
 logic rl;
 wire fsready,rsready,fready,rready;
 wire fov,rov,fdv,rdv,fdg,rdg,ffault,rfault;
 wire signed [27:0] fdata,rdata;
 wire [8:0] foffset,roffset;
 wire capture_bad=capture_valid&&(!armed||used==9'd256);
 wire capture_take=!reset&&!fault&&!capture_bad&&capture_valid&&armed;
 wire available=fi<CORE ? used!=0 : used>9'(fi-CORE);
 wire ffetch=!reset&&!fault&&!capture_bad&&fa&&fi<N&&available&&(!fv||fready);
 wire retire=ffetch&&fi<CORE;
 wire rfetch=!reset&&!fault&&ra&&ri<N&&(!rv||rready);
 wire ofetch=!reset&&oa&&oi<CORE&&(!out_valid||out_ready);
 wire fstart=!reset&&!fault&&!fa&&armed&&used!=0&&state[fs]==FREE;
 wire rstart=!reset&&!fault&&!ra&&state[rs]==FULL;
 wire fstart_fire=fstart&&fsready;
 wire rstart_fire=rstart&&rsready;
 wire [7:0] raw_addr=bp+fi[7:0];
 wire [8:0] reverse_addr=9'd511-ri[8:0];
 wire [8:0] output_addr=9'(GUARD)+oi[8:0];
 (* ramstyle="M20K,no_rw_check" *) logic [24:0] history[0:255];
 wire signed [27:0] q[0:2];
 for(genvar k=0;k<3;k++)begin:banks
  (* ramstyle="M20K,no_rw_check" *) logic signed [27:0] mem[0:511];
  logic signed [27:0] read_q;
  wire wr=(fov&&fs==2'(k))||(rov&&rs==2'(k));
  wire [8:0] wa=(fov&&fs==2'(k))?foffset:roffset;
  wire signed [27:0] wd=(fov&&fs==2'(k))?fdata:rdata;
  wire rd=(rfetch&&rs==2'(k))||(ofetch&&os==2'(k));
  wire [8:0] ad=(rfetch&&rs==2'(k))?reverse_addr:output_addr;
  always_ff @(posedge clk)begin
   if(!reset&&wr)mem[wa]<=wd;
   if(rd)read_q<=mem[ad];
  end
  assign q[k]=read_q;
 end
 assign epoch_ready=!reset&&!armed&&!fault;
 assign history_level=used;assign out_data=q[os];assign out_good=good[os];
 ntsc_fm_iir_block_pass #(.PAL_MODE(PAL_MODE)) forward_pass(
  .clk(clk),.reset(reset),.start_valid(fstart),.start_ready(fsready),.start_good(1'b1),.start_wideband(wideband),
  .in_valid(fv),.in_ready(fready),.in_sample({{4{raw_q[23]}},raw_q[23:0]}),.in_good(raw_q[24]),.in_last(fi==N),
  .out_valid(fov),.out_ready(1'b1),.out_sample(fdata),.out_offset(foffset),
  .done_valid(fdv),.done_ready(1'b1),.done_good(fdg),.fault(ffault));
 ntsc_fm_iir_block_pass #(.REVERSE(1),.PAL_MODE(PAL_MODE)) reverse_pass(
  .clk(clk),.reset(reset),.start_valid(rstart),.start_ready(rsready),.start_good(good[rs]),.start_wideband(bank_wb[rs]),
  .in_valid(rv),.in_ready(rready),.in_sample(q[rs]),.in_good(1'b1),.in_last(rl),
  .out_valid(rov),.out_ready(1'b1),.out_sample(rdata),.out_offset(roffset),
  .done_valid(rdv),.done_ready(1'b1),.done_good(rdg),.fault(rfault));
 function automatic [1:0] next_slot(input [1:0] s);next_slot=s==2?2'd0:s+1'b1;endfunction
 always_ff @(posedge clk)begin
  if(capture_take)history[wp]<={capture_good,capture_data};
  if(ffetch)raw_q<=history[raw_addr];
  if(reset)begin
   for(int k=0;k<3;k++)state[k]<=FREE;
   good<=0;bank_wb<=3'd0;wideband_applied<=1'b0;fs<=0;rs<=0;os<=0;fa<=0;ra<=0;oa<=0;armed<=0;
   wp<=0;bp<=0;used<=0;
   fi<=0;ri<=0;oi<=0;fv<=0;rv<=0;rl<=0;out_valid<=0;fault<=0;
  end else begin
   if(epoch_valid&&epoch_ready)armed<=1;
   if(capture_bad||ffault||rfault)fault<=1;
   if(capture_take)wp<=wp+1'b1;
   case({capture_take,retire})
    2'b10:used<=used+1'b1;
    2'b01:used<=used-1'b1;
    default:begin end
   endcase
   if(fstart_fire)begin fa<=1;state[fs]<=FILL;bank_wb[fs]<=wideband;wideband_applied<=wideband;fi<=0;end
   else if(!fa&&!ra&&!oa)wideband_applied<=wideband;
   if(fv&&fready)fv<=0;
   if(ffetch)begin fv<=1;fi<=fi+1'b1;end
   if(fdv)begin
    state[fs]<=FULL;good[fs]<=fdg;fa<=0;fs<=next_slot(fs);
    bp<=bp+8'(CORE);
   end
   if(rstart_fire)begin ra<=1;state[rs]<=REVERSE;ri<=0;end
   if(rv&&rready)rv<=0;
   if(rfetch)begin rv<=1;ri<=ri+1'b1;rl<=ri==N-10'd1;end
   if(rdv)begin state[rs]<=READY;good[rs]<=rdg;ra<=0;rs<=next_slot(rs);end
   if(!oa&&state[os]==READY)begin state[os]<=OUTPUT;oa<=1;oi<=0;end
   if(out_valid&&out_ready)begin
    out_valid<=0;
    if(oi==CORE)begin
     state[os]<=FREE;os<=next_slot(os);oi<=0;
     if(state[next_slot(os)]==READY)begin oa<=1;state[next_slot(os)]<=OUTPUT;end
     else oa<=0;
    end
   end
   if(ofetch)begin out_valid<=1;oi<=oi+1'b1;end
  end
 end
 // Invariants also protect the no-read-during-write-check RAM inference.
 // synthesis translate_off
 always @(negedge clk)if(!reset)begin
  assert(!(fa&&ra)||fs!=rs)else $fatal(1,"forward/reverse bank collision");
  assert(!(fa&&oa)||fs!=os)else $fatal(1,"forward/output bank collision");
  assert(!(ra&&oa)||rs!=os)else $fatal(1,"reverse/output bank collision");
  assert(!(rov&&rfetch)||roffset>reverse_addr)else $fatal(1,"in-place unread overwrite");
  assert(!(capture_take&&ffetch)||wp!=raw_addr)else $fatal(1,"history RAM collision");
  if(fdv)assert(fi==N&&!fv)else $fatal(1,"forward completion");
  if(rdv)assert(ri==N&&!rv)else $fatal(1,"reverse completion");
 end
 // synthesis translate_on
endmodule
