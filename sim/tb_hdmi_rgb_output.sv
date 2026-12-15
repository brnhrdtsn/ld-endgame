`timescale 1ns/1ps
module tb_hdmi_rgb_output;
 logic pixel_clk=0,running=1;always begin #18.518519;if(running)pixel_clk=~pixel_clk;end
 logic reset=1,ready=0;logic [23:0] rgb=0;logic de=0,hsync_n=1,vsync_n=1,frame_start=0;
 wire [23:0] hdmi_rgb;wire hdmi_de,hdmi_hsync_n,hdmi_vsync_n;
 hdmi_rgb_output dut(.*);
 integer checked=0;
 task automatic tick;@(posedge pixel_clk);#1;endtask
 task automatic blank;
  if(hdmi_de||hdmi_rgb||!hdmi_hsync_n||!hdmi_vsync_n) $fatal(1,"Output not safely blanked");
 endtask
 initial begin
  tick();reset=0;ready=1;de=1;rgb=24'hffffff;
  repeat(8) begin tick();blank();end
  @(negedge pixel_clk);frame_start=1;tick();
  if(!hdmi_de||hdmi_rgb!==24'hebebeb) $fatal(1,"First pixel lost");
  @(negedge pixel_clk);frame_start=0;
  for(integer x=0;x<256;x++) begin
   rgb={8'(x),8'(255-x),8'(x^85)};
   hsync_n=x[0];vsync_n=x[1];tick();
   if(hdmi_rgb!=={8'(16+(x*219+127)/255),8'(16+((255-x)*219+127)/255),8'(16+((x^85)*219+127)/255)}||
      !hdmi_de||hdmi_hsync_n!==hsync_n||hdmi_vsync_n!==vsync_n) $fatal(1,"Range/timing mismatch %0d",x);
   checked++;@(negedge pixel_clk);
  end
  de=0;hsync_n=0;vsync_n=0;tick();
  if(hdmi_rgb||hdmi_de||hdmi_hsync_n||hdmi_vsync_n) $fatal(1,"Blanking/sync mismatch");
  // Disconnect with stopped pixel clock must blank asynchronously.
  @(negedge pixel_clk);running=0;ready=0;#100;blank();
  ready=1;#100;blank();running=1;
  de=1;hsync_n=1;vsync_n=1;rgb=24'h000000;
  repeat(8) begin tick();blank();end
  @(negedge pixel_clk);frame_start=1;tick();
  if(!hdmi_de||hdmi_rgb!==24'h101010) $fatal(1,"Reconnect black/first pixel mismatch");
  @(negedge pixel_clk);frame_start=0;reset=1;#1;blank();
  $display("PASS: HDMI output all 256 levels per channel, aligned timing, frame gating and stopped-clock recovery");$finish;
 end
 initial begin #100000;$fatal(1,"Timeout");end
endmodule
