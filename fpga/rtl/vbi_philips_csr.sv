// Optional word30 (byte offset 120) on the ACT1/PCM1 aperture. No HPS IP regen.
// 100% ipm_cdc_1clk_sync CDC (zero raw async transfers -> 0 High DRC).
//
// Write 0x56420000 | (clr_deint << 4) | (snap << 3) | sel[2:0]:
//   snap=1: atomically freeze all 6 VBI words + {2'b0, valid_mask[5:0], field_seq[15:0]}
//           and return word `sel`.
//   snap=0: return word `sel` from the previously frozen atomic snapshot (sel 0..6),
//           or live `deint_status` (sel 7).
//   clr_deint=1: emit a 1-cycle `deint_clear` pulse in `core_clk` before sampling `deint_status`.
//   sel 0..2: f0_l16, f0_l17, f0_l18
//   sel 3..5: f1_l16, f1_l17, f1_l18
//   sel 6   : {2'd0, valid_mask[5:0], field_seq[15:0]}
//   sel 7   : deint_status ({4'hD, active, mode_ivtc, cadence_locked, film_request, fallbacks[15:0]})
//
// Read:
//   [31:24] = 8'h56 when idle/valid, 8'h57 while CDC transfer in flight (~100 ns)
//   [23:0]  = selected 24-bit word (valid when [31:24] == 8'h56)
module vbi_philips_csr (
 input  wire        bus_clk,
 input  wire        bus_reset,
 input  wire        core_clk,
 input  wire        core_reset,
 input  wire        read,
 input  wire        write,
 input  wire [31:0] writedata,
 input  wire [3:0]  byteenable,
 output wire [31:0] readdata,
 input  wire [23:0] f0_l16, f0_l17, f0_l18,
 input  wire [23:0] f1_l16, f1_l17, f1_l18,
 input  wire [5:0]  valid_mask,
 input  wire [15:0] field_seq,
 input  wire [23:0] deint_status = 24'd0,
 output logic       deint_clear,
 input  wire [137:0] rf_eq_tel_bus = 138'd0,
 input  wire         rf_eq_req = 1'b0,
 input  wire         fm_wb_req = 1'b0
);
 logic [3:0] sel_bus;
 logic       snap_bus, clr_bus;
 logic       req_pending_bus, req_tog_bus;
 wire  [3:0] sel_core;
 wire        snap_core, clr_core, req_tog_core, ack_tog_bus;
 logic       ack_tog_core, req_seen_core;
 logic [2:0] ack_delay;
 logic       resample_deint_core;

 logic [23:0] out_word_core;
 wire  [23:0] out_word_bus;

 for (genvar i = 0; i < 4; i++) begin: sel_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_sel (
   .clk(core_clk), .async_in(sel_bus[i]), .sync_out(sel_core[i])
  );
 end
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_snap (
  .clk(core_clk), .async_in(snap_bus), .sync_out(snap_core)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_clr (
  .clk(core_clk), .async_in(clr_bus), .sync_out(clr_core)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_req (
  .clk(core_clk), .async_in(req_tog_bus), .sync_out(req_tog_core)
 );
 ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_ack (
  .clk(bus_clk), .async_in(ack_tog_core), .sync_out(ack_tog_bus)
 );
 for (genvar b = 0; b < 24; b++) begin: data_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_dat (
   .clk(bus_clk), .async_in(out_word_core[b]), .sync_out(out_word_bus[b])
  );
 end

 // Core domain: freeze snapshot on snap_core=1, present selected word, then toggle ack
 logic [23:0] snap_w  [0:6];
 logic [23:0] snap_rf [0:5];
 wire [23:0] rf_live_w0 = {rf_eq_tel_bus[135:120], 4'hE, rf_eq_tel_bus[137], fm_wb_req, rf_eq_tel_bus[136], rf_eq_req};
 logic [23:0] live_sel, snap_sel;
 always_comb begin
  case (sel_core)
   4'd0:    live_sel = f0_l16;
   4'd1:    live_sel = f0_l17;
   4'd2:    live_sel = f0_l18;
   4'd3:    live_sel = f1_l16;
   4'd4:    live_sel = f1_l17;
   4'd5:    live_sel = f1_l18;
   4'd6:    live_sel = {2'd0, valid_mask, field_seq};
   4'd7:    live_sel = deint_status;
   4'd8:    live_sel = rf_live_w0;
   4'd9:    live_sel = rf_eq_tel_bus[119:96];  // snap_p_m1
   4'd10:   live_sel = rf_eq_tel_bus[95:72];   // snap_p_0
   4'd11:   live_sel = rf_eq_tel_bus[71:48];   // snap_p_p1
   4'd12:   live_sel = rf_eq_tel_bus[47:24];   // snap_b_re
   4'd13:   live_sel = rf_eq_tel_bus[23:0];    // snap_b_im
   default: live_sel = 24'd0;
  endcase
  case (sel_core)
   4'd0:    snap_sel = snap_w[0];
   4'd1:    snap_sel = snap_w[1];
   4'd2:    snap_sel = snap_w[2];
   4'd3:    snap_sel = snap_w[3];
   4'd4:    snap_sel = snap_w[4];
   4'd5:    snap_sel = snap_w[5];
   4'd6:    snap_sel = snap_w[6];
   4'd7:    snap_sel = deint_status;
   4'd8:    snap_sel = snap_rf[0];
   4'd9:    snap_sel = snap_rf[1];
   4'd10:   snap_sel = snap_rf[2];
   4'd11:   snap_sel = snap_rf[3];
   4'd12:   snap_sel = snap_rf[4];
   4'd13:   snap_sel = snap_rf[5];
   default: snap_sel = 24'd0;
  endcase
 end

 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   req_seen_core       <= 1'b0;
   ack_tog_core        <= 1'b0;
   ack_delay           <= 3'd0;
   out_word_core       <= 24'd0;
   deint_clear         <= 1'b0;
   resample_deint_core <= 1'b0;
   for (int i = 0; i < 7; i++) snap_w[i]  <= 24'd0;
   for (int i = 0; i < 6; i++) snap_rf[i] <= 24'd0;
  end else begin
   deint_clear <= 1'b0;
   if (ack_delay != 3'd0) begin
    ack_delay <= ack_delay - 3'd1;
    // After 1-cycle deint_clear takes effect on the target register, capture the cleared status
    // with 3 full core cycles remaining before ack_tog_core toggles.
    if (resample_deint_core && ack_delay == 3'd4) begin
     out_word_core       <= deint_status;
     resample_deint_core <= 1'b0;
    end
    if (ack_delay == 3'd1) ack_tog_core <= req_seen_core;
   end else if (req_tog_core != req_seen_core) begin
    if (snap_core) begin
     if (!sel_core[3]) begin
      snap_w[0] <= f0_l16;
      snap_w[1] <= f0_l17;
      snap_w[2] <= f0_l18;
      snap_w[3] <= f1_l16;
      snap_w[4] <= f1_l17;
      snap_w[5] <= f1_l18;
      snap_w[6] <= {2'd0, valid_mask, field_seq};
     end else begin
      snap_rf[0] <= rf_live_w0;
      snap_rf[1] <= rf_eq_tel_bus[119:96];
      snap_rf[2] <= rf_eq_tel_bus[95:72];
      snap_rf[3] <= rf_eq_tel_bus[71:48];
      snap_rf[4] <= rf_eq_tel_bus[47:24];
      snap_rf[5] <= rf_eq_tel_bus[23:0];
     end
     out_word_core <= live_sel;
    end else begin
     out_word_core <= snap_sel;
    end
    if (clr_core) begin
     deint_clear         <= 1'b1;
     resample_deint_core <= (sel_core == 4'd7);
     ack_delay           <= 3'd5; // 1 cyc pulse + 1 cyc target update + 3 cyc CDC data lead
    end else begin
     resample_deint_core <= 1'b0;
     ack_delay           <= 3'd3; // Wait 3 core cycles so out_word_core leads ack_tog_core into bus_clk CDC
    end
    req_seen_core <= req_tog_core;
   end
  end
 end

 wire busy = req_pending_bus || (req_tog_bus != ack_tog_bus);
 wire valid_write = write && !read && byteenable == 4'hF &&
                    writedata[31:16] == 16'h5642 && writedata[15:6] == 10'd0;

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   sel_bus         <= 4'd6;
   snap_bus        <= 1'b0;
   clr_bus         <= 1'b0;
   req_pending_bus <= 1'b0;
   req_tog_bus     <= 1'b0;
  end else begin
   if (req_pending_bus) begin
    // Launch req_tog one cycle after sel_bus/snap_bus/clr_bus settle
    req_tog_bus     <= ~req_tog_bus;
    req_pending_bus <= 1'b0;
   end else if (valid_write && !busy) begin
    sel_bus         <= {writedata[5], writedata[2:0]};
    snap_bus        <= writedata[3];
    clr_bus         <= writedata[4];
    req_pending_bus <= 1'b1;
   end
  end
 end

 assign readdata = {7'b0101011, busy, out_word_bus};
endmodule
