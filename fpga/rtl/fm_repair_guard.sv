`timescale 1ns/1ps
// Isolated six-term guard. 160 good supports (left80 then right80), Q12 IRE.
// Conservative input range +/-150IRE; no production stream or tag ownership here.
module fm_repair_guard #(
 parameter MEMORY_FILE="guard_coefficients0.hex",MEMORY1_FILE="guard_coefficients1.hex",MEMORY2_FILE="guard_coefficients2.hex"
)(
 input wire clk,reset,job_valid,output wire job_ready,input wire[6:0] job_length,
 input wire in_valid,output wire in_ready,input wire in_good,input wire signed[23:0] in_sample,
 output wire out_valid,input wire out_ready,output logic accepted,output logic[3:0] reason,
 // Speculative samples: owner MUST discard them unless accepted verdict arrives.
 // One-cycle pulses, always-consumed; no independent backpressure on this port.
 output wire prediction_valid,output wire signed[23:0] prediction_sample,output wire[6:0] prediction_offset,
 output logic[31:0] service_cycles
);
 localparam integer SAMPLE=0,CO=160,RG=172,DIFF=178,GLOBAL=184,U=190,ERR=193,ONE=4512,ZERO=255,BASIS=4515;
 typedef enum logic[4:0] {IDLE,LOAD,PROJECT,PNEXT,TRANS,TNEXT,ROT,RNEXT,COPY_R,DIFFER,DNEXT,COMBINE,CNEXT,
  SUPPORT,SNEXT,SQUARE,QNEXT,GLEFT,LNEXT,GRIGHT,RDIFF,GRANGE,GNEXT,SEND,DCLEAR,DRUN,DWAIT,DSTORE,SREAD} st_t;
 st_t state,ret;
 // The dot A operand and addend are always mutable data. B is read-only
 // coefficients except a square, which reuses A directly. No second RAM read.
 (* romstyle="M20K" *) logic signed[23:0] coefficients0[0:4095];
 (* romstyle="M20K" *) logic signed[23:0] coefficients1[0:2047];
 (* romstyle="M20K" *) logic signed[23:0] coefficients2[0:1023];
 logic signed[23:0] c0q,c1q,c2q;logic[1:0] coefficient_bank;
 (* ramstyle="M20K" *) logic signed[26:0] working[0:255];
 initial begin
  $readmemh(MEMORY_FILE,coefficients0);$readmemh(MEMORY1_FILE,coefficients1);$readmemh(MEMORY2_FILE,coefficients2);
 end
 logic[7:0] aa,dst,add_address;logic[12:0] bb;
 logic[7:0] remaining;logic[2:0] astep,bstep;logic[1:0] shift;
 logic signed[26:0] aq;logic signed[23:0] bq;wire signed[63:0] mq;
 logic[6:0] length,pos;logic[7:0] loaded,point;logic[3:0] component;
 logic bad;logic[40:0] allowance;logic signed[26:0] value,left_value;
 logic signed[27:0] error_value;
 logic[7:0] write_address;logic signed[26:0] write_data;logic we;
 logic signed[27:0] rounded_value;logic dot_overflow;
 wire[12:0] coordinate=13'd3936+(13'(length)-13'd1)*13'd6;
 wire[12:0] kbase=13'd480+(13'(length)-13'd1)*13'd36;
 wire[12:0] source_position=point<80?13'(point):13'(point)+13'(length)+13'd32;
 wire[40:0] side_limit=41'(length)*41'd2390818816; // (11.9375*4096)^2
 localparam logic[40:0] RESIDUAL_LIMIT=41'd1067041423360; // 160*(19.9375*4096)^2
 always_comb begin
  case(shift)
   0:rounded_value=$signed(mq[26:0]);
   1:rounded_value=$signed(mq[47:20])+28'(mq[19]);
   2:rounded_value=$signed(mq[49:22])+28'(mq[21]);
   default:rounded_value=$signed(mq[51:24])+28'(mq[23]);
  endcase
  case(shift)
   0:dot_overflow=mq[63:26]!={38{mq[26]}};
   1:dot_overflow=mq[63:47]!={17{mq[47]}};
   2:dot_overflow=mq[63:49]!={15{mq[49]}};
   default:dot_overflow=mq[63:51]!={13{mq[51]}};
  endcase
  // Reject an oversized rounded dot before the addend, so two signed27
  // operands always fit the signed28 addition and cannot wrap into acceptance.
  dot_overflow=dot_overflow||(rounded_value[27]!=rounded_value[26]);
  rounded_value=rounded_value+(add_address==8'(ZERO)?28'sd0:28'($signed(aq)));
  dot_overflow=dot_overflow||(rounded_value[27]!=rounded_value[26]);
  we=0;write_address=dst;write_data=rounded_value[26:0];
  if(state==LOAD&&in_valid)begin we=1;write_address=8'(SAMPLE)+loaded;write_data=27'($signed(in_sample));end
  else if(state==DSTORE&&ret!=QNEXT&&!dot_overflow)we=1;
  else if(state==SNEXT||state==RDIFF)begin we=1;write_address=ERR;write_data=error_value[26:0];end
 end
 wire[7:0] port_a_address=we?write_address:((state==DWAIT||state==DSTORE)?add_address:aa);
 always_ff @(posedge clk)begin
  if(we)working[port_a_address]<=write_data;
  else aq<=working[port_a_address];
  c0q<=coefficients0[bb[11:0]];c1q<=coefficients1[bb[10:0]];c2q<=coefficients2[bb[9:0]];
  coefficient_bank<=!bb[12]?2'd0:!bb[11]?2'd1:2'd2;
 end
 always_comb bq=coefficient_bank==0?c0q:coefficient_bank==1?c1q:c2q;
 fm_repair_mac mac(.clk,.reset,.clear(state==DCLEAR),.enable(state==DRUN),.a(aq),.b(ret==QNEXT?aq:27'($signed(bq))),.q(mq));
 task automatic dot(input logic[12:0] a,b,input logic[7:0] n,input logic[2:0] sa,sb,input logic[1:0] sh,
  input logic[12:0] dest,add,input st_t next_state);
  begin aa<=a[7:0];bb<=b;remaining<=n;astep<=sa;bstep<=sb;shift<=sh;dst<=dest[7:0];add_address<=add[7:0];ret<=next_state;state<=DCLEAR;end
 endtask
 task automatic refuse(input logic[3:0] why);begin accepted<=0;reason<=why;state<=SEND;end endtask
 assign prediction_valid=!reset&&state==DSTORE&&ret==RNEXT&&point==160&&!dot_overflow&&rounded_value<=28'sd614144&&rounded_value>= -28'sd614144;
 assign prediction_sample=rounded_value[23:0];assign prediction_offset=pos;
 assign job_ready=state==IDLE&&!reset;assign in_ready=state==LOAD&&!reset;assign out_valid=state==SEND&&!reset;
 always_comb begin
  error_value=28'($signed(value))-(state==RDIFF?28'($signed(left_value)):28'($signed(aq)));
 end
 always_ff @(posedge clk)begin
  if(reset)begin state<=IDLE;accepted<=0;reason<=0;length<=1;loaded<=0;bad<=0;component<=0;point<=0;pos<=0;allowance<=0;value<=0;left_value<=0;service_cycles<=0;
   aa<=0;bb<=0;dst<=0;add_address<=ZERO;remaining<=0;astep<=0;bstep<=0;shift<=0;ret<=IDLE;
  end else begin
   if(state!=IDLE&&state!=LOAD&&state!=SEND)service_cycles<=service_cycles+1'b1;
   case(state)
    IDLE:if(job_valid)begin accepted<=0;reason<=0;service_cycles<=0;
     if(job_length==0||job_length>96)refuse(1);
     else begin length<=job_length;loaded<=0;bad<=0;point<=0;state<=LOAD;end
    end
    LOAD:if(in_valid)begin
     bad<=bad||!in_good||in_sample>24'sd614400||in_sample< -24'sd614400;
     if(loaded==159)begin
      if(bad||!in_good||in_sample>24'sd614400||in_sample< -24'sd614400)refuse(2);
      else begin component<=0;state<=PROJECT;end
     end else loaded<=loaded+1'b1;
    end
    PROJECT:dot(13'(SAMPLE)+(component>=6?13'd80:13'd0),13'(component>=6?component-6:component)*13'd80,80,1,1,3,13'(CO)+13'(component),ZERO,PNEXT);
    PNEXT:if(component==11)begin component<=0;state<=TRANS;end else begin component<=component+1'b1;state<=PROJECT;end
    TRANS:dot(component==0?13'(CO+6):component==1?13'(CO+8):13'(CO+9),coordinate,2,component==0?3'd1:3'd2,1,1,13'(U)+13'(component),ZERO,TNEXT);
    TNEXT:if(component==2)begin component<=0;state<=ROT;end else begin component<=component+1'b1;state<=TRANS;end
    ROT:dot(component<2?13'(U+1):13'(CO+10),coordinate+(component[0]?13'd4:13'd2),2,1,1,2,13'(RG+2)+13'(component),ZERO,RNEXT);
    RNEXT:if(component==3)begin component<=0;state<=COPY_R;end else begin component<=component+1'b1;state<=ROT;end
    COPY_R:dot(component==0?13'(U):13'(CO+7),ONE,1,1,1,0,13'(RG)+13'(component),ZERO,DNEXT);
    DNEXT:if(component==0)begin component<=1;state<=COPY_R;end else begin component<=0;state<=DIFFER;end
    // Difference uses a one-product negation plus the corresponding right-global addend.
    DIFFER:dot(13'(CO)+13'(component),ONE+1,1,1,1,0,13'(DIFF)+13'(component),13'(RG)+13'(component),CNEXT);
    CNEXT:if(component==5)begin component<=0;state<=COMBINE;end else begin component<=component+1'b1;state<=DIFFER;end
    COMBINE:dot(DIFF,kbase+13'(component)*13'd6,6,1,1,2,13'(GLOBAL)+13'(component),13'(CO)+13'(component),GNEXT);
    GNEXT:if(component==5)begin point<=0;allowance<=RESIDUAL_LIMIT;state<=SUPPORT;end else begin component<=component+1'b1;state<=COMBINE;end
    SUPPORT:dot(GLOBAL,13'(BASIS)+(source_position+13'd112)*13'd6,6,1,1,1,ERR,ZERO,SNEXT);
    SREAD:state<=SNEXT;
    SNEXT:begin
     if(error_value>28'sd1048576||error_value< -28'sd1048576)refuse(4);
     else state<=SQUARE;
    end
    SQUARE:dot(ERR,ERR,1,1,1,0,ERR,ZERO,QNEXT);
    // Every accepted square is nonnegative and no larger than allowance.
    // Countdown is exactly equivalent to sum<=limit and cannot underflow.
    QNEXT:begin
     if(mq<0||$unsigned(mq)>64'(allowance))refuse(point==160?4'd5:4'd4);
     else begin
      allowance<=allowance-mq[40:0];
      if(point==160)state<=GRANGE;
      else if(point==159)begin point<=160;pos<=0;allowance<=side_limit;state<=GLEFT;end
      else begin point<=point+1'b1;state<=SUPPORT;end
     end
    end
    GLEFT:dot(CO,13'(BASIS)+(13'd208+13'(pos))*13'd6,6,1,1,1,ERR,ZERO,LNEXT);
    LNEXT:begin left_value<=value;state<=GRIGHT;end
    GRIGHT:dot(CO+6,13'(BASIS)+(13'd96+13'(pos)-13'(length))*13'd6,6,1,1,1,ERR,ZERO,RDIFF);
    RDIFF:if(error_value>28'sd524288||error_value< -28'sd524288)refuse(5);else state<=SQUARE;
    GRANGE:dot(GLOBAL,13'(BASIS)+(13'd208+13'(pos))*13'd6,6,1,1,1,ERR,ZERO,RNEXT);
    // RNEXT is used above for rotations; range completion is redirected below.
    DCLEAR:begin aa<=aa+8'(astep);bb<=bb+13'(bstep);state<=DRUN;end
    DRUN:begin aa<=aa+8'(astep);bb<=bb+13'(bstep);if(remaining==1)state<=DWAIT;else remaining<=remaining-1'b1;end
    DWAIT:state<=DSTORE;
    DSTORE:begin
     if(ret==QNEXT)state<=ret;
     else if(dot_overflow)refuse(3);
     else begin value<=rounded_value[26:0];state<=ret;
      if(ret==SNEXT)begin aa<=8'(SAMPLE)+point;state<=SREAD;end
      if(ret==RNEXT&&point==160)begin
       if(rounded_value>28'sd614144||rounded_value< -28'sd614144)refuse(6);
       else if(pos==length-1'b1)begin accepted<=1;reason<=0;state<=SEND;end
       else begin pos<=pos+1'b1;state<=GLEFT;end
      end
     end
    end
    SEND:if(out_ready)state<=IDLE;
    default:state<=IDLE;
   endcase
  end
 end
endmodule
