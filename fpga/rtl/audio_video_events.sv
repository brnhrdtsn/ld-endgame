// Pixel-domain display provenance gate for an audio epoch. A restart while
// old video remains visible must not arm audio using a reused RF field key.
// Require the raster's idle/lost state before accepting a new epoch's picture.
module audio_video_events(
 input wire pixel_clk,reset,signal_lost,display_idle,display_start,hdmi_de,
 input wire parity,input wire [63:0] field_rf,
 output wire valid,output logic out_parity,output logic [63:0] out_rf
);
 logic idle_seen,start_delayed,visible_delayed;
 always_ff @(posedge pixel_clk or posedge reset)begin
  if(reset)begin
   idle_seen<=0;start_delayed<=0;visible_delayed<=0;out_parity<=0;out_rf<=0;
  end else begin
   if(signal_lost)idle_seen<=1;
   start_delayed<=display_start;
   visible_delayed<=idle_seen&&!display_idle&&!signal_lost;
   out_parity<=parity;out_rf<=field_rf;
  end
 end
 assign valid=start_delayed&&hdmi_de&&visible_delayed&&!reset;
endmodule
