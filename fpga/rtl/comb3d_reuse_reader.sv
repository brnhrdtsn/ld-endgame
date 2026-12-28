// Thirty-two-beat history reads amortize bridge/arbiter turnaround.
// The same eight-word FIFO consumes one beat every two core clocks. RREADY
// uses actual FIFO credit; normal backpressure is bounded by that consumption.
// Cold reset and malformed-burst draining retain the existing contract.
module comb3d_reuse_reader #(
 parameter integer WIDTH=910,
 parameter integer BANK_BITS=3,
 parameter logic [29:0] BASE=30'h02000000
)(
 input logic clk,reset,memory_ready,
 input logic fetch_valid,output logic fetch_ready,
 input logic [BANK_BITS-1:0] fetch_bank,input logic [8:0] fetch_row,input logic [4:0] fetch_slot,
 input logic [63:0] fetch_field,fetch_generation,
 output logic fetch_done,fetch_good,input logic fetch_ack,
 output logic signed [15:0] fetch_phase,output logic fetch_phase_good,fetch_vswitch,fetch_parity,fetch_setup,
 output logic [63:0] fetch_line,
 output wire cache_valid,output wire [4:0] cache_slot,
 output wire [8:0] cache_address,output logic [79:0] cache_data,
 output logic [15:0] cache_residual,
 output logic fault,output wire idle,
 output logic [29:0] araddr,output logic [7:0] arlen,
 output wire [2:0] arsize,output wire [1:0] arburst,output wire [6:0] arid,
 output logic arvalid,input logic arready,
 input logic [255:0] rdata,input logic [1:0] rresp,input logic [6:0] rid,
 input logic rlast,rvalid,output wire rready
);
 localparam integer TOTAL_BEATS=(WIDTH+3)/4+1;
 typedef enum logic [2:0] {R_IDLE,R_ADDR,R_DATA,R_DRAIN,R_WAIT} state_t;
 state_t state;
 // 8x188 synchronous M20K show-ahead FIFO (5 M20Ks vs 7 M20Ks: Beat 0 header & [63:47] pad validated at push!).
 (* ramstyle="M20K, no_rw_check" *) logic [187:0] fifo[0:7];
 logic [187:0] word;
 logic head_valid;
 logic [2:0] wp,rp;logic [3:0] used;
 logic [5:0] count,received;
 logic [7:0] offset,decoded;
 logic pair;
 logic [4:0] slot;
 logic [8:0] row;
 logic [63:0] field_id,generation;
 logic bad,header_good;
 wire push_any=state==R_DATA&&rvalid&&rready&&received<count;
 wire push_hdr=push_any&&offset==8'd0&&received==6'd0;
 wire push=push_any&&!push_hdr;
 wire pop=head_valid&&(pair==1'b1);
 wire [2:0] next_rp=pop?(rp+3'd1):rp;
 wire [3:0] next_used=used+{3'd0,push}-{3'd0,pop};
 wire [46:0] a=word[94*pair+:47],b=word[94*pair+47+:47];
 wire [10:0] in_beat_px=11'((int'(offset)+int'(received)-1)*4);
 wire malformed_push=push&&(
  ((in_beat_px      <WIDTH)?(|rdata[63:47])   :(|rdata[63:0]))   ||
  ((in_beat_px+11'd1<WIDTH)?(|rdata[127:111]) :(|rdata[127:64])) ||
  ((in_beat_px+11'd2<WIDTH)?(|rdata[191:175]) :(|rdata[191:128]))||
  ((in_beat_px+11'd3<WIDTH)?(|rdata[255:239]) :(|rdata[255:192])));
 wire [187:0] push_packed={rdata[238:192],rdata[174:128],rdata[110:64],rdata[46:0]};
 function automatic logic signed [18:0] quantize(input logic signed [23:0] raw);
  logic signed [24:0] q;
  q=(25'(raw)+25'sd16)>>>5;
  if(q>262143)return 19'sd262143;
  return 19'(q);
 endfunction
 wire signed [18:0] qa=quantize(a[23:0]),qb=quantize(b[23:0]);
 always_comb begin
  cache_data={b[44]&&header_good&&!bad&&!fault,b[43:25],b[24]&&header_good&&!bad&&!fault,qb,
              a[44]&&header_good&&!bad&&!fault,a[43:25],a[24]&&header_good&&!bad&&!fault,qa};
  cache_residual={b[46]&&header_good&&!bad&&!fault,b[45]&&header_good&&!bad&&!fault,6'($signed(b[23:0])-(24'(qb)<<<5)),
                  a[46]&&header_good&&!bad&&!fault,a[45]&&header_good&&!bad&&!fault,6'($signed(a[23:0])-(24'(qa)<<<5))};
 end
 assign cache_valid=head_valid&&decoded!=0;
 assign cache_slot=slot;assign cache_address=9'((decoded-1)*2+pair);
 assign fetch_ready=!reset&&memory_ready&&!fault&&state==R_IDLE&&!fetch_done;
 assign idle=state==R_IDLE&&used==0&&!arvalid;
 assign arsize=3'd5;assign arburst=2'b01;assign arid=0;
 assign rready=(state==R_DATA&&(used<8||pop))||state==R_DRAIN;
 always_ff @(posedge clk)begin
  if(push)fifo[wp]<=push_packed;
  word<=fifo[next_rp];
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=R_IDLE;wp<=0;rp<=0;used<=0;head_valid<=0;count<=0;received<=0;offset<=0;decoded<=0;pair<=0;
   slot<=0;row<=0;field_id<=0;generation<=0;bad<=0;header_good<=0;fault<=0;
   fetch_done<=0;fetch_good<=0;fetch_phase<=0;fetch_phase_good<=0;fetch_vswitch<=0;fetch_parity<=0;fetch_setup<=0;fetch_line<=0;
   araddr<=0;arlen<=0;arvalid<=0;
  end else begin
   if(!memory_ready&&!idle)fault<=1;
   if(fetch_done&&fetch_ack)fetch_done<=0;
   if(arvalid&&arready)arvalid<=0;
   if(push)wp<=wp+3'd1;
   if(pop)begin rp<=rp+3'd1;decoded<=decoded+8'd1;pair<=0;end
   else if(head_valid)pair<=pair+1'b1;
   used<=next_used;
   head_valid<=(next_used!=0)&&!(push&&(next_rp==wp));
   if(push&&used==8&&!pop)begin fault<=1;bad<=1;end
   if(push_hdr)begin
    decoded<=8'd1;
    header_good<=rdata[255:224]==32'h43335231&&rdata[63:0]==field_id&&rdata[191:128]==generation&&rdata[216:208]==row&&rdata[218];
    if(rdata[255:224]!=32'h43335231||rdata[63:0]!=field_id||rdata[191:128]!=generation||rdata[216:208]!=row||!rdata[218])bad<=1;
    fetch_phase<=rdata[207:192];fetch_phase_good<=rdata[219];fetch_vswitch<=rdata[221];fetch_parity<=rdata[217];fetch_setup<=rdata[220];fetch_line<=rdata[127:64];
   end
   if(malformed_push)bad<=1;
   case(state)
    R_IDLE:if(fetch_valid&&fetch_ready)begin
     slot<=fetch_slot;row<=fetch_row;field_id<=fetch_field;generation<=fetch_generation;
     offset<=0;decoded<=0;pair<=0;bad<=0;header_good<=0;wp<=0;rp<=0;used<=0;head_valid<=0;
     count<=6'(TOTAL_BEATS>32?32:TOTAL_BEATS);received<=0;
     araddr<=BASE+(30'({fetch_bank,fetch_row})<<13);arlen<=8'((TOTAL_BEATS>32?32:TOTAL_BEATS)-1);arvalid<=1;state<=R_ADDR;
    end
    R_ADDR:if(arvalid&&arready)state<=R_DATA;
    R_DATA:if(rvalid&&rready)begin
     if(rid!=0||rresp!=0||rlast!=(received==count-1))begin fault<=1;bad<=1;end
     received<=received+6'd1;
     if(rlast)state<=R_WAIT;
     else if(received==count-1)state<=R_DRAIN;
    end
    R_DRAIN:if(rvalid&&rlast)state<=R_WAIT;
    R_WAIT:if(used==0)begin
     if(bad||fault||offset+count==TOTAL_BEATS)begin
      fetch_done<=1;fetch_good<=!bad&&!fault&&header_good&&memory_ready;state<=R_IDLE;
     end else begin
      offset<=offset+8'(count);received<=0;
      count<=6'((TOTAL_BEATS-offset-count)>32?32:(TOTAL_BEATS-offset-count));
      araddr<=araddr+30'(count)*30'd32;arlen<=8'(((TOTAL_BEATS-offset-count)>32?32:(TOTAL_BEATS-offset-count))-1);arvalid<=1;state<=R_ADDR;
     end
    end
    default:state<=R_IDLE;
   endcase
  end
 end
endmodule
