// One descriptor per completed BWDIF field, or per emitted film frame.
// Bank pins cover both native fields of a weave and the native/derived pair
// of a fallback picture until the downstream pending register takes ownership.
module bwdif_picture_queue (
 input wire clk,reset,flush,decision_valid,
 input wire [3:0] decision_bank,decision_previous,decision_following,
 input wire decision_parity,
 input wire decision_film,decision_emit,decision_long,decision_next,
 input wire sealed,input wire [3:0] sealed_bank,input wire [63:0] sealed_time,
 input wire pair_start,input wire [23:0] window_banks,output wire bypass_filter,single_filter,filter_second,
 input wire picture_valid,output wire picture_ready,input wire picture_parity,
 input wire [3:0] picture_bank,
 output wire valid,input wire ready,output wire film,long_frame,parity,
 output wire [3:0] bank,opposite,output wire [63:0] source_time,
 output logic [15:0] pins
);
 typedef struct packed {logic film,emit_picture,long_frame,next_field;} decision_t;
 (* ramstyle="logic" *) decision_t decisions[16];
 decision_t pair_decision[2];
 logic [15:0] classified;
 always_ff @(posedge clk)begin
  if(decision_valid)decisions[decision_bank]<={decision_film,decision_emit,decision_long,decision_next};
  if(reset||flush)classified<='0;
  else begin
   if(sealed)classified[sealed_bank]<=0;
   if(decision_valid)classified[decision_bank]<=1;
  end
 end
 decision_t choice[2];
 for(genvar i=0;i<2;i++)begin: classify
  wire [3:0] center=window_banks[8+4*i+:4];
  always_comb choice[i]=classified[center]?decisions[center]:'0;
 end
 assign bypass_filter=choice[0].film&&choice[1].film;
 assign single_filter=choice[0].film^choice[1].film;
 assign filter_second=choice[0].film&&!choice[1].film;
 logic second;
 logic [3:0] pair_opposite[2];
 always_ff @(posedge clk)begin
  if(pair_start)begin
   second<=0;
   for(int i=0;i<2;i++)begin
    pair_decision[i]<=choice[i];
    pair_opposite[i]<=choice[i].next_field?window_banks[12+4*i+:4]:window_banks[4+4*i+:4];
   end
  end else if(picture_valid&&picture_ready)second<=1;
 end
 decision_t selected;
 assign selected=pair_decision[second];
 // A film decision may have retired this field before its BWDIF window.
 // Clearing on seal makes retirement specific to this use of the bank.
 logic [15:0] retired;
 wire emit_picture=!retired[picture_bank]&&(!selected.film||selected.emit_picture);
 typedef struct packed {logic film,long_frame,parity;logic [3:0] bank,opposite;} descriptor_t;
 descriptor_t queue[4];
 logic [1:0] head,tail;
 logic [2:0] count;
 logic [3:0] occupied;
 assign valid=!flush&&count!=0;
 wire pop=valid&&ready;
 assign picture_ready=!flush&&(!emit_picture||count<4||pop);
 wire pair_take=picture_valid&&picture_ready;
 wire pair_push=pair_take&&emit_picture;
 // The decision's previous bank is the immediately preceding native field.
 // If it is still outstanding, preserve display order through the pair path.
 // Give an arriving pair the write port. A deferred decision is retained in
 // decisions[] and can still be emitted when its six-field window completes.
 wire early=!flush&&decision_valid&&decision_film&&!retired[decision_bank]&&
            retired[decision_previous]&&!picture_valid&&(!decision_emit||count<4||pop);
 wire early_push=early&&decision_emit;
 wire push=pair_push||early_push;
 descriptor_t incoming;
 always_comb begin
  if(early_push)
   incoming={1'b1,decision_long,decision_parity,decision_bank,
             decision_next?decision_following:decision_previous};
  else
   incoming={selected.film,selected.film&&selected.long_frame,picture_parity,picture_bank,
             selected.film?pair_opposite[second]:picture_bank};
 end
 always_ff @(posedge clk)begin
  if(reset||flush)retired<='0;
  else begin
   if(pair_take)retired[picture_bank]<=1;
   if(early)retired[decision_bank]<=1;
   if(sealed)retired[sealed_bank]<=0;
  end
 end
 assign {film,long_frame,parity,bank,opposite}=queue[head];
 // Prefetch the next head's timestamp on the same edge as its descriptor.
 // Seals write a different (unpinned) bank than any publishable picture.
 (* ramstyle="M20K, no_rw_check" *) logic [63:0] tags[16];
 logic [63:0] head_time;
 wire next_is_input=push&&(count==0||(count==1&&pop));
 wire [1:0] next_head=head+2'(pop);
 wire [3:0] fetch_tag=next_is_input?incoming.bank:queue[next_head].bank;
 always_ff @(posedge clk)begin
  if(sealed)tags[sealed_bank]<=sealed_time;
  head_time<=tags[fetch_tag];
 end
 assign source_time=head_time;
 always_comb begin
  pins=0;
  for(int i=0;i<4;i++)if(occupied[i])begin
   pins[queue[i].bank]=1;
   if(queue[i].film)pins[queue[i].opposite]=1;
  end
 end
 always_ff @(posedge clk)begin
  if(reset||flush)begin head<=0;tail<=0;count<=0;occupied<=0;end
  else begin
   count<=count+3'(push)-3'(pop);
   if(pop)begin head<=head+1'b1;occupied[head]<=0;end
   if(push)begin queue[tail]<=incoming;tail<=tail+1'b1;occupied[tail]<=1;end
  end
 end
endmodule
