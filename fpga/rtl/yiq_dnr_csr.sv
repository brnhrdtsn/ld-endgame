// Optional word28 (byte offset 112) & word26 (byte offset 104) on the ACT1/PCM1 aperture. No HPS IP regen.
// Word 28 signature 0x444E ("DN"):
//   Writes: 0x444E0000 | (ire0_mode << 14) | (rf_mtf_mode << 12) | (dehalo_mode[1:0] << 8) | (c_mode[1:0] << 2) | y_mode[1:0]
//   Reads:  {16'h444E, ire0_app, ire0_req, rf_mtf_app, rf_mtf_req, dehalo_app[1:0], dehalo_req[1:0],
//            c_app[1:0], y_app[1:0], c_req[1:0], y_req[1:0]}
// Word 26 signature 0x4354 ("CT"):
//   Writes: 0x43540000 | cti_mode[1:0]
//   Reads:  {16'h4354, 12'd0, cti_app[1:0], cti_req[1:0]}
// Uses independent ipm_cdc_1clk_sync chains plus a 4-cycle stability filter in
// core_clk so multi-bit updates cross cleanly with zero CDC bus-skew glitches.
module yiq_dnr_csr(
 input wire bus_clk, bus_reset, core_clk, core_reset,
 input wire read, write,
 input wire [31:0] writedata,
 input wire [3:0] byteenable,
 output wire [31:0] readdata,
 output logic [1:0] y_requested, c_requested, dehalo_requested,
 output logic       rf_mtf_requested,
 output logic       ire0_requested,
 input wire [1:0] y_applied, c_applied,
 input wire [1:0] dehalo_applied = 2'd0,
 input wire       rf_mtf_applied = 1'b0,
 input wire       ire0_applied = 1'b0,
 input wire cti_read = 1'b0, cti_write = 1'b0,
 output wire [31:0] cti_readdata,
 output logic [1:0] cti_requested,
 input wire [1:0] cti_applied = 2'd0
);
 logic [9:0] req_bus;
 wire [9:0] req_sync, app_sync;
 logic [9:0] app_core;

 always_ff @(posedge core_clk) begin
  if (core_reset) app_core <= 10'd0;
  else app_core <= {cti_applied, ire0_applied, rf_mtf_applied, dehalo_applied, c_applied, y_applied};
 end

 for (genvar i = 0; i < 10; i++) begin: bits_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) req_u(
   .clk(core_clk), .async_in(req_bus[i]), .sync_out(req_sync[i])
  );
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) app_u(
   .clk(bus_clk), .async_in(app_core[i]), .sync_out(app_sync[i])
  );
 end

 // Coherent 4-cycle stability filter in core_clk (50 ns) before exposing
 // updated {cti_requested, ire0_requested, rf_mtf_requested, dehalo_requested, c_requested, y_requested}.
 logic [9:0] req_prev;
 logic [1:0] stable_cnt;
 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   req_prev <= 10'd0;
   stable_cnt <= 2'd0;
   y_requested <= 2'd0;
   c_requested <= 2'd0;
   dehalo_requested <= 2'd0;
   rf_mtf_requested <= 1'b0;
   ire0_requested <= 1'b0;
   cti_requested <= 2'd0;
  end else begin
   req_prev <= req_sync;
   if (req_sync != req_prev) begin
    stable_cnt <= 2'd0;
   end else if (stable_cnt != 2'd3) begin
    stable_cnt <= stable_cnt + 2'd1;
   end else begin
    y_requested <= req_prev[1:0];
    c_requested <= req_prev[3:2];
    dehalo_requested <= req_prev[5:4];
    rf_mtf_requested <= req_prev[6];
    ire0_requested <= req_prev[7];
    cti_requested <= req_prev[9:8];
   end
  end
 end

 assign readdata = {16'h444E, app_sync[7], req_bus[7], app_sync[6], req_bus[6], app_sync[5:4], req_bus[5:4], app_sync[3:0], req_bus[3:0]};
 assign cti_readdata = {16'h4354, 12'd0, app_sync[9:8], req_bus[9:8]};
 wire valid_write = write && !read && byteenable == 4'hF &&
                    writedata[31:16] == 16'h444E &&
                    writedata[15] == 1'b0 && writedata[13] == 1'b0 &&
                    writedata[11:10] == 2'd0 && writedata[7:4] == 4'd0;
 wire valid_cti_write = cti_write && !cti_read && byteenable == 4'hF &&
                        writedata[31:16] == 16'h4354 &&
                        writedata[15:2] == 14'd0;

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   req_bus <= 10'd0;
  end else begin
   if (valid_write) req_bus[7:0] <= {writedata[14], writedata[12], writedata[9:8], writedata[3:0]};
   if (valid_cti_write) req_bus[9:8] <= writedata[1:0];
  end
 end
endmodule
