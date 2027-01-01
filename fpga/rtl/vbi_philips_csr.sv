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
 input  wire         fm_wb_req = 1'b0,
 input  wire [47:0]  p2_tel_bus = 48'd0,
 input  wire [8:0]   zoom_req = 9'd60,
 input  wire [8:0]   zoom_app = 9'd60,
 input  wire [23:0]  cc_word  = 24'd0,
 output logic        cc_pop,
 input  wire [23:0]  wss_word = 24'd0,
 input  wire [23:0]  ped_word = 24'd0,
 input  wire [23:0]  do_word  = 24'd0,
 input  wire [3:0]   b5_slope_req = 4'd4,
 input  wire [23:0]  doc_temp_word = 24'd0,
 input  wire [23:0]  doc_spat_word = 24'd0
);
 logic [4:0] sel_bus;
 logic       snap_bus, clr_bus;
 logic       req_pending_bus, req_tog_bus = 1'b0;
 wire  [4:0] sel_core;
 wire        snap_core, clr_core, req_tog_core, ack_tog_bus;
 logic       ack_tog_core, req_seen_core;
 logic [2:0] ack_delay;
 logic       resample_deint_core;

 logic [23:0] out_word_core;
 wire  [23:0] out_word_bus;

 for (genvar i = 0; i < 5; i++) begin: sel_cdc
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

 // Core domain: mutex-serialized VBI (sel 0..6) & RF telemetry (sel 8..13) share one 7x24 snapshot bank
 // and a single readback mux (-144 FFs, -140 LUTs).
 logic [23:0] snap_buf [0:6];
 wire [23:0] rf_live_w0 = {rf_eq_tel_bus[135:120], 4'hE, rf_eq_tel_bus[137], fm_wb_req, rf_eq_tel_bus[136], rf_eq_req};
 wire [23:0] bank_live [0:6];
 assign bank_live[0] = sel_core[3] ? rf_live_w0            : f0_l16;
 assign bank_live[1] = sel_core[3] ? rf_eq_tel_bus[119:96] : f0_l17;
 assign bank_live[2] = sel_core[3] ? rf_eq_tel_bus[95:72]  : f0_l18;
 assign bank_live[3] = sel_core[3] ? rf_eq_tel_bus[71:48]  : f1_l16;
 assign bank_live[4] = sel_core[3] ? rf_eq_tel_bus[47:24]  : f1_l17;
 assign bank_live[5] = sel_core[3] ? rf_eq_tel_bus[23:0]   : f1_l18;
 assign bank_live[6] = {2'd0, valid_mask, field_seq};

 logic [23:0] word_sel;
 always_comb begin
  if (sel_core == 5'd7)       word_sel = deint_status;
  else if (sel_core == 5'd14) word_sel = p2_tel_bus[23:0];
  else if (sel_core == 5'd15) word_sel = p2_tel_bus[47:24];
  else if (sel_core == 5'd16) word_sel = {4'hA, 2'd0, zoom_app, zoom_req};
  else if (sel_core == 5'd17) word_sel = cc_word;
  else if (sel_core == 5'd18) word_sel = wss_word;
  else if (sel_core == 5'd19) word_sel = ped_word;
  else if (sel_core == 5'd20) word_sel = do_word;
  else if (sel_core == 5'd21) word_sel = {4'h6, 16'd0, b5_slope_req};
  else if (sel_core == 5'd22) word_sel = doc_temp_word;
  else if (sel_core == 5'd23) word_sel = doc_spat_word;
  else                        word_sel = snap_core ? bank_live[sel_core[2:0]] : snap_buf[sel_core[2:0]];
 end

 always_ff @(posedge core_clk) begin
  if (core_reset) begin
   req_seen_core       <= 1'b0;
   ack_tog_core        <= 1'b0;
   ack_delay           <= 3'd0;
   out_word_core       <= 24'd0;
   deint_clear         <= 1'b0;
   cc_pop              <= 1'b0;
   resample_deint_core <= 1'b0;
   for (int i = 0; i < 7; i++) snap_buf[i] <= 24'd0;
  end else begin
   deint_clear <= 1'b0;
   cc_pop      <= 1'b0;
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
    if (snap_core && !sel_core[4] && (!sel_core[3] || sel_core <= 5'd13)) begin
     for (int i = 0; i < 6; i++) snap_buf[i] <= bank_live[i];
     if (!sel_core[3]) snap_buf[6] <= bank_live[6];
    end
    out_word_core <= word_sel;
    if (sel_core == 5'd17 && snap_core && cc_word[17]) cc_pop <= 1'b1;
    if (clr_core) begin
     deint_clear         <= 1'b1;
     resample_deint_core <= (sel_core == 5'd7);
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
                    writedata[31:16] == 16'h5642 && writedata[15:7] == 9'd0;

 always_ff @(posedge bus_clk) begin
  if (bus_reset) begin
   sel_bus         <= 5'd6;
   snap_bus        <= 1'b0;
   clr_bus         <= 1'b0;
   req_pending_bus <= 1'b0;
  end else begin
   if (req_pending_bus) begin
    // Launch req_tog one cycle after sel_bus/snap_bus/clr_bus settle
    req_tog_bus     <= ~req_tog_bus;
    req_pending_bus <= 1'b0;
   end else if (valid_write && !busy) begin
    sel_bus         <= {writedata[6], writedata[5], writedata[2:0]};
    snap_bus        <= writedata[3];
    clr_bus         <= writedata[4];
    req_pending_bus <= 1'b1;
   end
  end
 end

 assign readdata = {7'b0101011, busy, out_word_bus};
endmodule
