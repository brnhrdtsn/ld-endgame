// Pixel-domain display provenance gate for an audio epoch. A restart while
// old video remains visible must not arm audio using a reused RF field key.
// Require the raster's idle/lost state before accepting a new epoch's picture.
module audio_video_events(
 input wire pixel_clk,reset,signal_lost,display_idle,display_start,hdmi_de,
 input wire parity,input wire [63:0] field_rf,
 output wire valid,output logic out_parity,output logic [63:0] out_rf
);
 logic idle_seen,have_init_rf,start_delayed,visible_delayed;
 logic [63:0] init_rf;
 wire fresh_field_now=!signal_lost&&display_start&&!display_idle&&have_init_rf&&(field_rf!=init_rf);
 always_ff @(posedge pixel_clk or posedge reset)begin
  if(reset)begin
   idle_seen<=0;have_init_rf<=0;init_rf<=64'd0;start_delayed<=0;visible_delayed<=0;out_parity<=0;out_rf<=0;
  end else begin
   if(signal_lost)idle_seen<=1;
   else if(display_start&&!display_idle)begin
    if(!have_init_rf)begin have_init_rf<=1;init_rf<=field_rf;end
    else if(field_rf!=init_rf)idle_seen<=1;
   end
   start_delayed<=display_start;
   visible_delayed<=(idle_seen||fresh_field_now)&&!display_idle&&!signal_lost;
   out_parity<=parity;out_rf<=field_rf;
  end
 end
 assign valid=start_delayed&&hdmi_de&&visible_delayed&&!reset;
endmodule
