// One pixel of latency; readiness never resets the memory/ownership pipeline.
// Full-range RGB -> VIC2 default limited range, exact nearest-integer mapping.
module hdmi_rgb_output #(parameter bit BYPASS_LIMITED=1'b0)(
 input wire pixel_clk,reset,ready,
 input wire [23:0] rgb,input wire de,hsync_n,vsync_n,frame_start,
 output logic [23:0] hdmi_rgb,output logic hdmi_de,hdmi_hsync_n,hdmi_vsync_n
);
 wire inhibit;
 ipm_cdc_async_rst output_reset(.clk(pixel_clk),.arst_in(reset||!ready),.srst_out(inhibit));
 logic enabled;
 function automatic [7:0] limited(input logic [7:0] x);
  logic [15:0] a,n;logic [16:0] q;
  begin
   a={8'd0,x}; n=(a<<8)-(a<<5)-(a<<2)-a+16'd127;
   q={1'b0,n}+17'd1+{9'd0,n[15:8]};
   limited=8'd16+q[15:8];
  end
 endfunction
 // Asynchronous assertion also blanks if pixel clock stops; release is synchronized.
 always_ff @(posedge pixel_clk or posedge inhibit) begin
  if(inhibit) begin enabled<=0;hdmi_rgb<=0;hdmi_de<=0;hdmi_hsync_n<=1;hdmi_vsync_n<=1;end
  else begin
   if(frame_start) enabled<=1;
   hdmi_de<=(enabled||frame_start)&&de;
   hdmi_hsync_n<=(enabled||frame_start)?hsync_n:1'b1;
   hdmi_vsync_n<=(enabled||frame_start)?vsync_n:1'b1;
   hdmi_rgb<=(enabled||frame_start)&&de?(BYPASS_LIMITED?rgb:{limited(rgb[23:16]),limited(rgb[15:8]),limited(rgb[7:0])}):24'd0;
  end
 end
endmodule
