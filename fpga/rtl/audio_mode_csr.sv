// Optional word 27 (byte offset 108) on the ACT1/PCM1 aperture. No HPS IP regen.
// Signature 0x414D ("AM"):
//   Writes: 0x414D0000 | {30'd0, non_pcm, rate_48k}
//     bit 0 (rate_48k): 0 = 44.1 kHz (11.2890625 MHz MCLK), 1 = 48 kHz (12.288136 MHz MCLK)
//     bit 1 (non_pcm):  0 = LPCM stereo (0x12=0x00, 0x73=0x01),
//                       1 = IEC 61937 Non-PCM compressed (0x12=0x80, 0x73=0x00)
//   Reads:  {16'h414D, 11'd0, adv_busy, applied[1:0], requested[1:0]}
// Uses independent ipm_cdc_1clk_sync chains plus a 4-cycle stability filter in
// ctrl_clk (50 MHz) so multi-bit updates cross cleanly with zero bus-skew glitches.
module audio_mode_csr(
 input wire bus_clk, bus_reset, ctrl_clk, ctrl_reset,
 input wire read, write,
 input wire [31:0] writedata,
 input wire [3:0] byteenable,
 output wire [31:0] readdata,
 output logic [1:0] mode_ctrl,
 input wire [1:0] mode_applied,
 input wire mode_busy
);
 logic [1:0] req_bus;
 wire [1:0] req_sync, app_sync;
 wire busy_sync;
 logic [1:0] app_ctrl;
 logic busy_ctrl;

 always_ff @(posedge ctrl_clk) begin
  if (ctrl_reset) begin
   app_ctrl <= 2'd0;
   busy_ctrl <= 1'b0;
  end else begin
   app_ctrl <= mode_applied;
   busy_ctrl <= mode_busy;
  end
 end

 for (genvar i = 0; i < 2; i++) begin: bits_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) req_u(
   .clk(ctrl_clk), .async_in(req_bus[i]), .sync_out(req_sync[i])
  );
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) app_u(
   .clk(bus_clk), .async_in(app_ctrl[i]), .sync_out(app_sync[i])
  );
 end

 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) busy_u(
  .clk(bus_clk), .async_in(busy_ctrl), .sync_out(busy_sync)
 );

 logic [1:0] req_prev;
 logic [1:0] stable_cnt;
 always_ff @(posedge ctrl_clk) begin
  if (ctrl_reset) begin
   req_prev <= 2'd0;
   stable_cnt <= 2'd0;
   mode_ctrl <= 2'd0;
  end else begin
   req_prev <= req_sync;
   if (req_sync != req_prev) begin
    stable_cnt <= 2'd0;
   end else if (stable_cnt != 2'd3) begin
    stable_cnt <= stable_cnt + 2'd1;
   end else begin
    mode_ctrl <= req_prev;
   end
  end
 end

 assign readdata = {16'h414D, 11'd0, busy_sync, app_sync, req_bus};
 wire valid_write = write && !read && byteenable == 4'hF &&
                    writedata[31:16] == 16'h414D && writedata[15:2] == 14'd0;

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   req_bus <= 2'd0;
  end else if (valid_write) begin
   req_bus <= writedata[1:0];
  end
 end
endmodule
