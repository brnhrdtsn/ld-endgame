// Core-domain timestamp collector. Pixel display events MUST cross safely before this port.
// No HPS bus/driver binding yet. Cold reset or strictly newer coordinated epoch flushes FIFO.
module audio_timing_events #(parameter bit PROBE_ENABLE=0,parameter integer DEPTH=512,AW=$clog2(DEPTH))(
 input wire [258:0] probe_snapshot,output wire [63:0] probe_cycles,
 input wire clk,reset,restart,input wire [63:0] restart_epoch,input wire stream_break,
 input wire edge_valid,edge_good,edge_locked,input wire [63:0] edge_rf,input wire [7:0] edge_phase,
 input wire field_valid,field_good,input wire [63:0] field_rf,
 input wire display_valid,display_parity,input wire [63:0] display_rf,
 output wire out_valid,input wire out_ready,output wire [447:0] out_data,
 output logic active,fault,output logic [AW:0] level,output logic [31:0] overflows
);
 // synthesis translate_off
 initial if(DEPTH<4||(1<<AW)!=DEPTH)$fatal(1,"timing FIFO depth");
 // synthesis translate_on
 // Single-cycle 512x274 M20K FIFO (-1 M20K, -320 FFs by serving ram_q directly without held copy).
 // Preserves full PROBE_ENABLE=1 flags[17:0] (video flags[15:0] + startup stamp 0x80 + flags[17:16]);
 // only permanently-zero flags[63:18] (46 bits) are omitted from RAM and restored on read.
 (* ramstyle="M20K, no_rw_check" *) logic [273:0] memory[0:DEPTH-1];
 logic [273:0] ram_q;
 logic [AW-1:0] wp,rp;logic state;
 logic [63:0] epoch,cycles,sequence_number;logic ever_started;
 wire newer=restart&&(!ever_started||restart_epoch>epoch);
 wire stale=restart&&!newer;
 wire video_event=edge_valid||field_valid||display_valid;
 logic probe_sent;
 // Diagnostics wait for free space; they must never cause transport overflow.
 wire probe_event=level<DEPTH&&PROBE_ENABLE&&!probe_sent&&probe_snapshot[258]&&probe_snapshot[255:192]==epoch&&
  probe_snapshot[127:64]<=probe_snapshot[63:0]&&probe_snapshot[63:0]<=cycles&&!video_event;
 wire event_present=video_event||probe_event;
 assign probe_cycles=cycles;
 wire overflow=active&&!fault&&!restart&&!reset&&event_present&&level==DEPTH;
 wire fatal_now=stream_break||stale||overflow||cycles==64'hffffffffffffffff||sequence_number==64'hffffffffffffffff;
 wire push=active&&!fault&&!restart&&!reset&&!fatal_now&&event_present;
 wire take=out_valid&&out_ready;
 wire fetch=active&&!fault&&!restart&&!reset&&!fatal_now&&!state&&level!=0;
 wire [17:0] flags18={2'b00,(edge_valid?edge_phase:8'd0),1'b0,
  display_valid&&display_parity,field_valid&&field_good,edge_valid&&edge_locked,
  edge_valid&&edge_good,display_valid,field_valid,edge_valid};
 wire [273:0] record_data=probe_event ? {probe_snapshot[191:128],probe_snapshot[63:0],probe_snapshot[127:64],
  probe_snapshot[257:256],16'h0080,cycles} : {display_valid?display_rf:64'd0,field_valid?field_rf:64'd0,
  edge_valid?edge_rf:64'd0,flags18,cycles};
 assign out_valid=active&&!fault&&!reset&&!restart&&!fatal_now&&state;
 assign out_data={ram_q[273:82],46'd0,ram_q[81:0],sequence_number,epoch};
 always @(posedge clk)begin
  if(push)memory[wp]<=record_data;
  if(fetch)ram_q<=memory[rp];
 end
 always_ff @(posedge clk)begin
  if(reset)begin
   probe_sent<=0;active<=0;fault<=0;ever_started<=0;epoch<=0;cycles<=0;sequence_number<=0;
   wp<=0;rp<=0;level<=0;state<=0;overflows<=0;
  end else if(newer)begin
   probe_sent<=0;active<=1;fault<=0;ever_started<=1;epoch<=restart_epoch;cycles<=0;sequence_number<=0;
   wp<=0;rp<=0;level<=0;state<=0;overflows<=0;
  end else begin
   if(active&&!fault)begin
    if(fatal_now)fault<=1;else cycles<=cycles+1'b1;
    if(overflow)overflows<=(&overflows)?overflows:overflows+1'b1;
    if(push)begin wp<=wp+1'b1;if(probe_event)probe_sent<=1;end
    if(take)begin rp<=rp+1'b1;sequence_number<=sequence_number+1'b1;end
    case({push,take})2'b10:level<=level+1'b1;2'b01:level<=level-1'b1;default:;endcase
    if(!fatal_now)begin
     if(!state)begin
      if(fetch)state<=1'b1;
     end else if(take)begin
      state<=1'b0;
     end
    end
   end else if(stale)fault<=1;
  end
 end
endmodule
