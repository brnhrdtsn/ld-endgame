// Prepublished HPS field maps matched to actual qualified pixel-domain events.
// Map/start inputs are core-domain. Physical CSR transport is a separate binding.
module hps_audio_field_map #(
 parameter integer OFFSET_EVEN=65,OFFSET_ODD=66
)(
 input wire aclr,core_clk,pixel_clk,
 input wire start,input wire [63:0] start_epoch,
 input wire map_valid,input wire [63:0] map_epoch,map_rf,map_field,map_frame,
 input wire display_valid,input wire [63:0] display_epoch,display_rf,input wire display_parity,
 output logic video_valid,output logic [63:0] video_epoch,video_field,video_frame,
 output wire fault,output logic [31:0] misses,stale_displays,
 output wire map_ready
);
 localparam logic [63:0] MAX_OFFSET=64'(OFFSET_ODD>OFFSET_EVEN?OFFSET_ODD:OFFSET_EVEN);
 // synthesis translate_off
 initial if(OFFSET_EVEN<0||OFFSET_ODD<0)$fatal(1,"negative display offset");
 // synthesis translate_on
 wire core_reset,pixel_reset;
 reset_sync cr(.clk(core_clk),.async_reset(aclr),.reset(core_reset));
 reset_sync pr(.clk(pixel_clk),.async_reset(aclr),.reset(pixel_reset));
 logic active,local_fault;logic [63:0] epoch,next_field,last_rf,last_frame;
 wire available,display_ready;wire [128:0] event_data;
 video_cdc_fifo #(.WIDTH(129)) events(.aclr,.wrclk(pixel_clk),.rdclk(core_clk),
  .wrreset(pixel_reset),.rdreset(core_reset),.data({display_epoch,display_rf,display_parity}),
  .valid(display_valid),.ready(display_ready),.q(event_data),.available,.take(!core_reset));
 logic overflow;
 always_ff @(posedge pixel_clk or posedge pixel_reset)begin
  if(pixel_reset)overflow<=0;else if(display_valid&&!display_ready)overflow<=1;
 end
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic overflow_meta,overflow_sync;
 always_ff @(posedge core_clk or posedge core_reset)begin
  if(core_reset)begin overflow_meta<=0;overflow_sync<=0;end
  else begin overflow_meta<=overflow;overflow_sync<=overflow_meta;end
 end
 assign fault=local_fault|overflow_sync;
 assign map_ready=active&&!core_reset&&!fault&&!start;
 wire [63:0] event_epoch=event_data[128:65],event_rf=event_data[64:1];
 wire bad_map=map_valid&&(!map_ready||map_epoch!=epoch||map_field!=next_field||map_field==64'hffffffffffffffff||
  (next_field!=0&&(map_rf<=last_rf||map_frame<last_frame))||map_frame>64'hffffffffffffffff-MAX_OFFSET);
 // Preserve eight logically visible maps, with older physical versions retained.
 // At most 16 queued events, each serviced in <=12 clocks, can precede a read.
 // Maps arrive at most once/core clock: 512 slots prevent overwrite during lookup.
 (* ramstyle="M20K" *) logic [127:0] history[0:511];
 (* ramstyle="M20K" *) logic [128:0] pending[0:15];
 logic [3:0] wp,rp;
 logic [4:0] level;
 typedef enum logic [1:0] {IDLE,LOAD,SCAN} lookup_state_t;
 lookup_state_t state;
 logic [128:0] query;
 logic [3:0] issue_slot,query_count;
 logic read_valid,read_last,found;
 logic [2:0] read_slot;
 logic [127:0] record;
 wire pop=state==IDLE && level!=0 && !core_reset && !fault;
 wire push=available&&active&&!start&&!fault&&!bad_map&&event_epoch==epoch;
 wire space=level<16||pop;
 wire issue=state==SCAN && issue_slot<query_count && !fault;
 wire [63:0] query_rf=query[128:65],query_limit=query[64:1];
 wire [63:0] base_field=query_limit>=8?query_limit-64'd8:64'd0;
 wire [63:0] selected_field=base_field+64'(read_slot);
 wire [8:0] read_address=base_field[8:0]+9'(issue_slot);
 wire hit=record[127:64]==query_rf;
 wire [63:0] query_offset=query[0]?64'(OFFSET_ODD):64'(OFFSET_EVEN);
 always_ff @(posedge core_clk) begin
  if(!core_reset&&map_valid&&map_ready&&!bad_map)
   history[next_field[8:0]]<={map_rf,map_frame};
  if(issue)record<=history[read_address];
  if(push&&space)pending[wp]<={event_rf,next_field,event_data[0]};
  if(pop)query<=pending[rp];
 end
 function automatic [31:0] inc(input logic [31:0] x);return (&x)?x:x+1'b1;endfunction
 always_ff @(posedge core_clk)begin
  if(core_reset)begin
   active<=0;local_fault<=0;epoch<=0;next_field<=0;last_rf<=0;last_frame<=0;wp<=0;rp<=0;level<=0;state<=IDLE;issue_slot<=0;query_count<=0;read_valid<=0;read_last<=0;read_slot<=0;found<=0;
   video_valid<=0;video_epoch<=0;video_field<=0;video_frame<=0;misses<=0;stale_displays<=0;
  end else begin
   video_valid<=0;
   if(start)begin
    if(active||map_valid)local_fault<=1;
    else begin active<=1;epoch<=start_epoch;end
   end
   if(bad_map)local_fault<=1;
   if(map_valid&&map_ready&&!bad_map)begin
    // RAM publication uses the pre-increment field ordinal as its address.
    next_field<=next_field+1'b1;last_rf<=map_rf;last_frame<=map_frame;
   end
   // Snapshot the logical map endpoint at the SAME receipt edge as the old
   // parallel lookup. A simultaneous publication and all later writes are excluded.
   if(push)begin
    if(!space)local_fault<=1;
    else wp<=wp+1'b1;
   end
   if(pop)rp<=rp+1'b1;
   case({push&&space,pop})
    2'b10:level<=level+1'b1;
    2'b01:level<=level-1'b1;
    default:;
   endcase
   if(available&&active&&!start&&!fault&&!bad_map&&event_epoch!=epoch)
    stale_displays<=inc(stale_displays);
   read_valid<=issue;
   if(issue)begin
    read_slot<=issue_slot[2:0];read_last<=issue_slot+1'b1==query_count;
    issue_slot<=issue_slot+1'b1;
   end
   if(!fault&&!bad_map&&!start&&!(push&&!space))begin
    case(state)
     IDLE:if(pop)state<=LOAD;
     LOAD:begin
      found<=0;issue_slot<=0;
      query_count<=query_limit>=8?4'd8:4'(query_limit);
      if(query_limit==0)begin misses<=inc(misses);state<=IDLE;end
      else state<=SCAN;
     end
     SCAN:if(read_valid)begin
      if(hit)begin
       found<=1;video_epoch<=epoch;video_field<=selected_field;
       video_frame<=record[63:0]+query_offset;
      end
      if(read_last)begin
       video_valid<=found||hit;
       if(!found&&!hit)misses<=inc(misses);
       state<=IDLE;
      end
     end
     default:state<=IDLE;
    endcase
   end
  end
 end
 // synthesis translate_off
 always @(posedge core_clk)if(!core_reset&&issue)begin
  if(next_field<base_field+64'(issue_slot)||next_field-(base_field+64'(issue_slot))>=512)
   $fatal(1,"field-map history overwritten before lookup");
 end
 // synthesis translate_on
endmodule
