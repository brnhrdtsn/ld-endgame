// Reserved thirty-two-beat reads. Each AR has space for the complete burst.
// Arbitrary downstream stalls never backpressure an accepted AXI read burst.
// 32x256 fits the physical depth of the baseline FIFO's thirteen MLABs;
// actual placement/resource impact still requires a complete fit.
module comb3d_decision_reader #(
 parameter integer WIDTH=910,
 parameter logic [29:0] BASE=30'h04000000
)(
 input logic clk,reset,memory_ready,cancel,
 input logic fetch_valid,output logic fetch_ready,
 input logic [2:0] fetch_bank,input logic [8:0] fetch_row,
 input logic [63:0] fetch_field,fetch_generation,
 output logic fetch_done,fetch_good,input logic fetch_ack,
 output logic signed [15:0] fetch_phase,output logic fetch_phase_good,fetch_parity,fetch_setup,
 output logic [63:0] fetch_line,
 output wire out_valid,input wire out_ready,output wire [84:0] out_decision,output wire [9:0] out_pixel,
 output logic fault,output wire idle,
 output logic [29:0] araddr,output logic [7:0] arlen,
 output wire [2:0] arsize,output wire [1:0] arburst,output wire [6:0] arid,
 output logic arvalid,input logic arready,
 input logic [255:0] rdata,input logic [1:0] rresp,input logic [6:0] rid,
 input logic rlast,rvalid,output wire rready
);
 localparam integer TOTAL_BEATS=(WIDTH+2)/3+1;
 typedef enum logic [2:0] {R_IDLE,R_ADDR,R_DATA,R_DRAIN,R_WAIT} state_t;
 state_t state;
 // 32x256 synchronous M20K show-ahead FIFO (7 M20Ks, saves 130 MLAB ALMs).
 (* ramstyle="M20K, no_rw_check" *) logic [255:0] fifo[0:31];
 logic [255:0] word;
 logic head_valid;
 logic [4:0] wp,rp;logic [5:0] used;
 logic [5:0] count,received;
 logic [8:0] offset,decoded;
 logic [1:0] lane;logic cancelled;
 logic [8:0] row;
 logic [63:0] field_id,generation;
 logic bad,header_good;
 wire push=state==R_DATA&&rvalid&&rready&&received<count;
 wire [84:0] record=word[lane*85+:85];
 wire [10:0] pixel=11'((decoded-1)*3+lane);
 wire consume=head_valid&&(decoded==0||cancelled||cancel||pixel>=WIDTH||out_ready);
 wire pop=consume&&(decoded==0||lane==2);
 wire [4:0] next_rp=pop?(rp+5'd1):rp;
 wire [5:0] next_used=used+{5'd0,push}-{5'd0,pop};
 wire malformed_sample=decoded!=0&&head_valid&&((|word[255])||(pixel>=WIDTH&&record!=0));
 assign out_valid=head_valid&&decoded!=0&&pixel<WIDTH&&!cancelled&&!cancel;
 assign out_pixel=pixel[9:0];
 assign out_decision={record[84:1],record[0]&&header_good&&!bad&&!fault};
 assign fetch_ready=!reset&&memory_ready&&!fault&&!cancel&&state==R_IDLE&&!fetch_done;
 assign idle=state==R_IDLE&&used==0&&!arvalid;
 assign arsize=3'd5;assign arburst=2'b01;assign arid=0;
 assign rready=state==R_DATA||state==R_DRAIN;
 always_ff @(posedge clk)begin
  if(push)fifo[wp]<=rdata;
  word<=fifo[next_rp];
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=R_IDLE;wp<=0;rp<=0;used<=0;head_valid<=0;count<=0;received<=0;offset<=0;decoded<=0;lane<=0;
   cancelled<=0;row<=0;field_id<=0;generation<=0;bad<=0;header_good<=0;fault<=0;
   fetch_done<=0;fetch_good<=0;fetch_phase<=0;fetch_phase_good<=0;fetch_parity<=0;fetch_setup<=0;fetch_line<=0;
   araddr<=0;arlen<=0;arvalid<=0;
  end else begin
   if(!memory_ready&&!idle)fault<=1;
   if(cancel&&state!=R_IDLE)cancelled<=1;
   if(fetch_done&&fetch_ack)fetch_done<=0;
   if(arvalid&&arready)arvalid<=0;
   if(push)wp<=wp+5'd1;
   if(pop)begin rp<=rp+5'd1;decoded<=decoded+9'd1;lane<=0;end
   else if(consume)lane<=lane+2'd1;
   used<=next_used;
   head_valid<=(next_used!=0)&&!(push&&(next_rp==wp));
   if(push&&used==32&&!pop)begin fault<=1;bad<=1;end
   if(head_valid&&decoded==0)begin
    header_good<=word[255:224]==32'h43334432&&word[63:0]==field_id&&word[191:128]==generation&&word[216:208]==row&&word[218];
    if(word[255:224]!=32'h43334432||word[63:0]!=field_id||word[191:128]!=generation||word[216:208]!=row||!word[218])bad<=1;
    fetch_phase<=word[207:192];fetch_phase_good<=word[219];fetch_parity<=word[217];fetch_setup<=word[220];fetch_line<=word[127:64];
   end
   if(malformed_sample)bad<=1;
   case(state)
    R_IDLE:if(fetch_valid&&fetch_ready)begin
     cancelled<=0;row<=fetch_row;field_id<=fetch_field;generation<=fetch_generation;
     offset<=0;decoded<=0;lane<=0;bad<=0;header_good<=0;wp<=0;rp<=0;used<=0;head_valid<=0;
     count<=6'(TOTAL_BEATS>32?32:TOTAL_BEATS);received<=0;
     araddr<=BASE+{4'd0,fetch_bank,fetch_row,14'd0};arlen<=8'((TOTAL_BEATS>32?32:TOTAL_BEATS)-1);arvalid<=1;state<=R_ADDR;
    end
    R_ADDR:if(arvalid&&arready)state<=R_DATA;
    R_DATA:if(rvalid)begin
     if(rid!=0||rresp!=0||rlast!=(received==count-1))begin fault<=1;bad<=1;end
     received<=received+6'd1;
     if(rlast)state<=R_WAIT;
     else if(received==count-1)state<=R_DRAIN;
    end
    R_DRAIN:if(rvalid&&rlast)state<=R_WAIT;
    R_WAIT:if(used==0)begin
     if(bad||fault||cancelled||cancel||offset+count==TOTAL_BEATS)begin
      fetch_done<=1;fetch_good<=!bad&&!fault&&!cancelled&&!cancel&&header_good&&memory_ready;state<=R_IDLE;
     end else begin
      offset<=offset+9'(count);received<=0;
      count<=6'((TOTAL_BEATS-offset-count)>32?32:(TOTAL_BEATS-offset-count));
      araddr<=araddr+30'(count)*30'd32;arlen<=8'(((TOTAL_BEATS-offset-count)>32?32:(TOTAL_BEATS-offset-count))-1);arvalid<=1;state<=R_ADDR;
     end
    end
    default:state<=R_IDLE;
   endcase
  end
 end
endmodule
