// 40 MSPS unsigned ADC RF -> Q12 NTSC composite, before deemphasis.
// index identifies the interval start; physical sample time is index+0.5.
module ntsc_video_fm_repaired #(parameter bit GUARDED_REPAIR=0,parameter bit REFERENCE_POLICY=0,
 parameter bit ANALYTIC_CONJ=0, parameter bit BRIDGE_1FSC=1,
 parameter HILBERT_FILE="fm_hilbert.bin", LOWPASS_FILE="fm_lowpass.bin",
 parameter bit CENTERED_Q4=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210,
 parameter integer BURST_BATCH=256,
 parameter bit PAL_MODE=1'b0
)(
 input wire finish,repair_vertical,input wire[141:0] audio_sync_bus,
 input logic fast_clk,clk,reset,in_valid,in_good,
 input logic core_cold_reset=1'b0,
 input logic rf_mtf_mode=1'b0,
 output logic rf_mtf_applied,
 input logic [23:0] rf_eq_ctrl_bus=24'd0,
 input logic        rfsic_en=1'b0,
 output wire [137:0] rf_eq_tel_bus,
 output wire        rfsic_active,
 output wire [23:0] rfsic_status,
 output logic in_ready,
 input logic [(ANALYTIC_CONJ?10:(CENTERED_Q4?17:10))-1:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid,out_good,out_original_good,out_repaired,
 output logic repair_fault,repair_discontinuity,
 output logic [31:0] repaired_intervals,rejected_intervals,
 input logic out_ready,
 output logic signed [23:0] out_sample,
 output logic [63:0] out_index
, output wire [17:0] rf_power, output wire burst_rf_valid,burst_rf_good,burst_rf_supported,output wire signed[23:0] burst_rf_sample,output wire[63:0] burst_rf_index
, output wire fm_rep_valid, output wire [4:0] fm_rep_group
, output wire drain_idle
);
wire d_hilbert,d_eq,d_phase_detector,d_repair,d_sic,d_lowpass;
wire rf_eq_applied_w, fm_wb_applied_w;
wire [15:0] tel_seq;
wire [23:0] tel_p_m1, tel_p_0, tel_p_p1;
wire signed [23:0] tel_b_re, tel_b_im;
assign rf_eq_tel_bus = {fm_wb_applied_w, rf_eq_applied_w, tel_seq, tel_p_m1, tel_p_0, tel_p_p1, tel_b_re, tel_b_im};
logic repair_engine_fault;wire iir_fault;
assign repair_fault=repair_engine_fault||iir_fault;

 logic dv,dg,ds,dfreq_ok;
 logic en;
 wire low_en=!out_valid||out_ready;wire repair_ready;
 assign en=GUARDED_REPAIR?(!dv||repair_ready):low_en;
 logic [63:0] dindex;
 logic [36:0] interval_power;
 logic signed [45:0] scaled;
 wire signed [45:0] level=(scaled+46'sd524288)>>>20;
 logic low_ready;
 logic signed [45:0] reference_scaled;
 wire signed [45:0] reference_level=(reference_scaled+46'sd524288)>>>20;

 generate if(ANALYTIC_CONJ) begin: analytic_conj
  wire hv, hg, eq_v, eq_g, cj_valid, cj_good, cj_supp;
  wire signed [17:0] hi_a, hq_a, eq_i, eq_q;
  wire [63:0] hindex, eq_index, cj_index;
  wire [23:0] cj_delta;
  wire [36:0] cj_power;

  ntsc_rf_analytic65 #(
   .I_COEFFICIENT_FILE(PAL_MODE ? "analytic65_pal_i.bin" : "analytic65_i.bin"),
   .Q_COEFFICIENT_FILE(PAL_MODE ? "analytic65_pal_q.bin" : "analytic65_q.bin"),
   .OUTER_I_COEFFICIENT_FILE(PAL_MODE ? "analytic65_pal_outer_i.bin" : "analytic65_outer_i.bin"),
   .OUTER_Q_COEFFICIENT_FILE(PAL_MODE ? "analytic65_pal_outer_q.bin" : "analytic65_outer_q.bin"),
   .SHIFT(13)
  ) analytic (
   .clk, .reset, .en, .rf_mtf_mode, .rf_mtf_applied,
   .in_valid, .in_good, .in_ready,
   .in_sample(in_sample[9:0]), .in_index,
   .out_valid(hv), .out_good(hg),
   .out_i(hi_a), .out_q(hq_a), .out_index(hindex),
   .drain_idle(d_hilbert)
  );

  // A1: Open-loop pre-EQ Color-Burst 3-Tone Bispectrum Telemetry (live ADC & RF replay!)
  ntsc_rf_burst_telemetry #(
   .DFT_ROM_FILE(PAL_MODE ? "burst_dft67_pal.hex" : "burst_dft67.hex"),
   .BURST_BATCH(BURST_BATCH),
   .PAL_MODE(PAL_MODE)
  ) burst_telemetry (
   .clk, .reset,
   .in_valid(en && hv), .in_good(hg),
   .in_i(hi_a), .in_q(hq_a),
   .snap_seq(tel_seq), .snap_p_m1(tel_p_m1), .snap_p_0(tel_p_0), .snap_p_p1(tel_p_p1),
   .snap_b_re(tel_b_re), .snap_b_im(tel_b_im)
  );

  // A1: 7-Tap Complex RF Dispersion & Bounded MTF Equalizer (identity at cold reset / !eq_enable)
  ntsc_rf_eq7 #(.USE_COLD_RESET(1'b1)) rf_eq7 (
   .clk, .reset, .cold_reset(core_cold_reset), .en,
   .eq_enable(rf_eq_ctrl_bus[16]),
   .tap_wr_en(rf_eq_ctrl_bus[22]),
   .tap_wr_idx(rf_eq_ctrl_bus[21:19]),
   .tap_wr_imag(rf_eq_ctrl_bus[18]),
   .tap_wr_data($signed(rf_eq_ctrl_bus[15:0])),
   .tap_commit(rf_eq_ctrl_bus[23]),
   .eq_applied(rf_eq_applied_w),
   .in_valid(hv), .in_good(hg), .in_ready(),
   .in_i(hi_a), .in_q(hq_a), .in_index(hindex),
   .out_valid(eq_v), .out_good(eq_g),
   .out_i(eq_i), .out_q(eq_q), .out_index(eq_index),
   .drain_idle(d_eq)
  );

  ntsc_fm_conj_phase #(
   .RF_POWER_MIN(RF_POWER_MIN),
   .INV_TABLE_FILE("fm_inv_pwl.hex"),
   .ATAN_TABLE_FILE("fm_atan_pwl.hex"),
   .ENABLE_ML_EWCD(1'b1),
   .PAL_MODE(PAL_MODE)
  ) phase_detector (
   .clk, .reset, .en,
   .in_valid(eq_v), .in_good(eq_g),
   .in_i(eq_i), .in_q(eq_q), .in_index(eq_index),
   .out_valid(cj_valid), .out_good(cj_good), .out_supported(cj_supp),
   .out_delta(cj_delta), .out_power(cj_power), .out_index(cj_index),
   .drain_idle(d_phase_detector)
  );

  // Pre-IIR FM frequency clamp ([5.5..12.0 MHz] NTSC, [3.8..14.0 MHz] PAL) prevents 100+ IRE FM-click ringing tails
  // through the acausal 6th-order IIR while preserving PAL SSB-FM instantaneous frequency troughs (up to ~13.5 MHz).
  // cj_delta[23]==1 represents negative frequency (-20..0 MHz) and must clamp to the floor, not +14 MHz white!
  localparam logic [23:0] DELTA_FLOOR = PAL_MODE ? 24'd1593836 : 24'd2306867;
  localparam logic [23:0] DELTA_CEIL  = PAL_MODE ? 24'd5872026 : 24'd5033165;
  localparam logic signed [24:0] DELTA_ZERO = PAL_MODE ? 25'sd2977956 : 25'sd3397386;
  localparam logic signed [26:0] FM_GAIN    = PAL_MODE ? 27'sd1280000 : 27'sd843294;
  wire [23:0] bounded_delta = (cj_delta[23] || cj_delta < DELTA_FLOOR) ? DELTA_FLOOR
                            : (cj_delta > DELTA_CEIL) ? DELTA_CEIL : cj_delta;
  // bounded_delta - DELTA_ZERO fits in signed 23b (23x21 = 1 native 27x27 DSP; max product 3.70e12 < 2^42).
  // Hard tennm_mac with output_clken("0") locks the 43-bit output register inside the DSP site (saves 39 fabric FFs!).
  wire signed [22:0] ref_diff = 23'($signed({1'b0, bounded_delta}) - DELTA_ZERO);
  wire [63:0] ref_mac_out;
  tennm_mac #(
   .operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27),
   .signed_max("true"), .signed_may("true"), .result_a_width(64),
   .chain_inout_width(64), .use_chainadder("false"),
   .output_clken("0"), .clear_type("none")
  ) ref_scale_mac (
   .clk(clk), .clr(2'b00), .ena({2'b00, en && cj_valid}),
   .ax(27'(ref_diff)), .ay(FM_GAIN),
   .chainin(64'd0), .chainout(), .resulta(ref_mac_out)
  );
  assign reference_scaled = 46'($signed(ref_mac_out[42:0]));
  assign scaled = reference_scaled;
  logic [17:0] cj_rf_power_r;
  assign interval_power = {7'd0, cj_rf_power_r, 12'd0};
  always_ff @(posedge clk) begin
   if (reset) begin dv <= 0; dg <= 0; ds <= 0; dfreq_ok <= 1'b1; end
   else if (en) begin
    dv <= cj_valid;
    if (cj_valid) begin
     dg <= cj_good;
     ds <= cj_supp;
     dfreq_ok <= !cj_delta[23] && (cj_delta != 24'd0);
     dindex <= cj_index;
     cj_rf_power_r <= (|cj_power[36:30]) ? 18'h3ffff : cj_power[29:12];
    end
   end
  end
 end else begin: legacy_hilbert_cordic
  assign rf_mtf_applied = 1'b0;
  assign d_eq = 1'b1;
  assign rf_eq_applied_w = 1'b0;
  assign tel_seq = 16'd0; assign tel_p_m1 = 24'd0; assign tel_p_0 = 24'd0;
  assign tel_p_p1 = 24'd0; assign tel_b_re = 24'sd0; assign tel_b_im = 24'sd0;
  logic have_input;
  logic [63:0] last_input;
  wire guarded=in_good && (!have_input || (last_input!=64'hffffffffffffffff && in_index==last_input+64'd1));
  localparam integer RF_WIDTH=CENTERED_Q4?17:11;
  wire signed [RF_WIDTH-1:0] centered=CENTERED_Q4?$signed(in_sample):RF_WIDTH'($signed({1'b0,in_sample,1'b0})-12'sd1023);
  always_ff @(posedge clk) begin
   if(reset) begin have_input<=0;last_input<=0;end
   else if(in_valid&&in_ready) begin have_input<=1;last_input<=in_index;end
  end
  logic hv,hg,pv,pg,ps;logic[36:0] phase_power,previous_power;
  logic signed [17:0] hq;
  logic signed [RF_WIDTH-1:0] hi;
  logic signed [23:0] phase;
  logic [63:0] hindex,pindex;
  if(CENTERED_Q4) begin: centered_hilbert
  hilbert_240 #(.TAPS(63),.WIDTH(RF_WIDTH),.OUT_WIDTH(18),.SHIFT(CENTERED_Q4?17:13),.ANTISYM(1),.COEFFICIENT_FILE(HILBERT_FILE)) hilbert(.fast_clk,.drain_idle(d_hilbert),
   .clk,.reset,.en,.in_valid,.in_ready,.in_good(guarded),.in_sample(centered),.in_index,
   .out_valid(hv),.out_good(hg),.out_sample(hq),.out_center(hi),.out_index(hindex));
  end else begin: raw_hilbert
  ntsc_hilbert_dsp #(.TAPS(63),.WIDTH(RF_WIDTH),.OUT_WIDTH(18),.SHIFT(CENTERED_Q4?17:13),.ANTISYM(1),.COEFFICIENT_FILE(HILBERT_FILE)) hilbert(.drain_idle(d_hilbert),
   .clk,.reset,.en,.in_valid,.in_ready,.in_good(guarded),.in_sample(centered),.in_index,
   .out_valid(hv),.out_good(hg),.out_sample(hq),.out_center(hi),.out_index(hindex));
  end
  ntsc_fm_phase #(.RF_POWER_MIN(RF_POWER_MIN)) phase_detector(.drain_idle(d_phase_detector),.clk,.reset,.en,.in_valid(hv),.in_good(hg),
   .in_i(18'($signed(hi))<<<(CENTERED_Q4?0:4)),.in_q(hq),.in_index(hindex),
   .out_power(phase_power),.out_valid(pv),.out_good(pg),.out_supported(ps),.out_phase(phase),.out_index(pindex));
  logic previous_valid,previous_good,previous_supported;
  logic signed [23:0] previous_phase;
  logic [63:0] previous_index;
  wire signed [23:0] delta=phase-previous_phase;
  wire interval_good=pg && previous_good && delta>0 && previous_index!=64'hffffffffffffffff && pindex==previous_index+64'd1;
  wire [23:0] positive_delta=$unsigned(delta);
  wire [23:0] bounded_delta=positive_delta<24'd2306867 ? 24'd2306867 : positive_delta>24'd5033165 ? 24'd5033165 : positive_delta;
  (* multstyle="dsp" *) logic signed [45:0] legacy_scaled, legacy_ref_scaled;
  assign scaled = legacy_scaled;
  assign reference_scaled = legacy_ref_scaled;
  always_ff @(posedge clk)if(en&&pv)legacy_ref_scaled<=($signed({1'b0,bounded_delta})-25'sd3397386)*21'sd843294;
  always_ff @(posedge clk) begin
   if(reset) begin previous_valid<=0;previous_good<=0;previous_supported<=0;dv<=0;dg<=0;ds<=0;dfreq_ok<=1'b1;end
   else if(en) begin
    dv<=pv && previous_valid;
    if(pv) begin
     legacy_scaled<=($signed({delta[23],delta})-25'sd3397386)*21'sd843294;
     dg<=interval_good;ds<=ps && previous_supported && previous_index!=64'hffffffffffffffff && pindex==previous_index+64'd1;dfreq_ok<=(delta>0);dindex<=pindex-64'd1;
     previous_valid<=1;previous_good<=pg;previous_supported<=ps;previous_phase<=phase;previous_index<=pindex;previous_power<=phase_power;interval_power<=previous_power;
    end
   end
  end
 end endgenerate

 logic rv,rg,ro,rr;
 logic signed [23:0] repaired_sample;
 logic [63:0] repaired_index;
 wire sic_in_ready;
 generate if(GUARDED_REPAIR && BRIDGE_1FSC)begin: live_repair
  wire finish_repair=finish&&d_hilbert&&d_eq&&d_phase_detector&&!dv;
  wire bridge_drained;
  fm_repair_1fsc_bridge #(.PAL_MODE(PAL_MODE)) repair(
   .clk,.reset,.finish(finish_repair),
   .in_valid(dv),.in_ready(repair_ready),.in_sample(24'(reference_level)),
   .in_good(dg),.in_freq_ok(dfreq_ok),.in_supported(ds),.in_power(rf_power),.in_index(dindex),
   .out_valid(rv),.out_ready(sic_in_ready),.out_sample(repaired_sample),
   .out_good(rg),.out_original_good(ro),.out_repaired(rr),.out_index(repaired_index),
   .discontinuity(repair_discontinuity),.repaired_intervals,.rejected_intervals,
   .drained(bridge_drained)
  );
  assign d_repair=bridge_drained;
  assign repair_engine_fault=1'b0;
 end else if(GUARDED_REPAIR)begin: live_repair_legacy
 wire allowed,check_geometry,bypass,dropped,drained;wire[63:0] qfirst;wire[6:0] qlength;
 wire finish_repair=finish&&d_hilbert&&d_eq&&d_phase_detector&&!dv;
 fm_repair_eligibility geometry(.clk,.reset,.stream_break(audio_sync_bus[0]),.vertical_event(repair_vertical),
  .edge_valid(audio_sync_bus[141]),.edge_good(audio_sync_bus[140]),.edge_locked(audio_sync_bus[139]),.edge_index(audio_sync_bus[138:75]),
  .field_valid(audio_sync_bus[66]),.field_known(audio_sync_bus[65]),.field_start(audio_sync_bus[64:1]),
  .query_first(qfirst),.query_length(qlength),.allowed);
 fm_repair_guarded #(.OUTPUT_QUALIFICATION(1)) repair(.clk,.reset,.finish(finish_repair),
  .in_valid(dv),.in_ready(repair_ready),.in_sample(24'(reference_level)),.in_good(dg),.in_supported(ds),.in_active(1'b1),.in_power(interval_power),.in_index(dindex),
  .out_valid(rv),.out_ready(low_ready),.out_sample(repaired_sample),.out_good(rg),.out_original_good(ro),.out_repaired(rr),.out_index(repaired_index),
  .bypassed(bypass),.candidate_dropped(dropped),.drained,
  .qualification_allowed(allowed),.qualification_check(check_geometry),.qualification_first(qfirst),.qualification_length(qlength));
 assign d_repair=drained;
 logic accepted_previous;logic[63:0] accepted_index;
 always_ff @(posedge clk)begin
  if(reset)begin repair_engine_fault<=0;repair_discontinuity<=0;repaired_intervals<=0;rejected_intervals<=0;accepted_previous<=0;accepted_index<=0;end
  else begin
   if(dv&&repair_ready)begin
    if(accepted_previous&&(accepted_index==64'hffffffffffffffff||dindex!=accepted_index+1'b1))repair_discontinuity<=1;
    accepted_previous<=1;accepted_index<=dindex;
   end
   if(rv&&low_ready&&rr&&repaired_intervals!=32'hffffffff)repaired_intervals<=repaired_intervals+1'b1;
   if((bypass||dropped)&&rejected_intervals!=32'hffffffff)rejected_intervals<=rejected_intervals+1'b1;
  end
 end
 end else begin: legacy_repair
 assign repair_ready=1'b1;
 ntsc_fm_repair #(.PASS_THROUGH(REFERENCE_POLICY)) repair(.drain_idle(d_repair),.clk,.reset,.en,.in_valid(dv),.in_good(dg),.in_supported(ds),
  .in_sample(REFERENCE_POLICY?24'(reference_level):24'(level)),.in_index(dindex),.out_valid(rv),.out_good(rg),
  .out_original_good(ro),.out_repaired(rr),.out_sample(repaired_sample),.out_index(repaired_index),
  .fault(repair_engine_fault),.discontinuity(repair_discontinuity),.repaired_intervals,.rejected_intervals);
 end endgenerate
 // A5a2: Luma-Adaptive Coherent RF Audio-Carrier Intermodulation Canceller (1 M20K).
 // NTSC-only: on PAL LaserDiscs, 0.684/1.066 MHz analog audio carriers sit inside the
 // 0.2-1.8 MHz EFM digital-audio band (tricking carrier detection on EFM discs) and
 // IEC 60857 PAL modulates a 3.75 MHz pilot burst onto HSYNC tips (corrupting sync-tip
 // LMS training to 10-16 IRE and injecting 0.45-0.85 MHz wavy noise into active video),
 // while analytic65_pal already provides >67 dB stopband rejection at 0.684/1.066 MHz.
 logic sv, sg, so, sr;
 logic signed [23:0] sic_sample;
 logic [63:0] sic_index;
 generate if (ANALYTIC_CONJ && GUARDED_REPAIR && BRIDGE_1FSC && !PAL_MODE) begin: audio_sic
  ntsc_rf_audio_sic rfsic (
   .clk, .reset, .rfsic_en,
   .rf_valid(in_valid && in_ready), .rf_good(in_good),
   .rf_sample(in_sample[9:0]), .rf_index(in_index),
   .vid_valid(rv), .vid_ready(sic_in_ready),
   .vid_sample(repaired_sample), .vid_good(rg), .vid_orig_good(ro), .vid_repaired(rr), .vid_index(repaired_index),
   .out_valid(sv), .out_ready(low_ready),
   .out_sample(sic_sample), .out_good(sg), .out_orig_good(so), .out_repaired(sr), .out_index(sic_index),
   .rfsic_active, .rfsic_status, .drain_idle(d_sic)
  );
 end else begin: no_audio_sic
  assign sv = rv; assign sg = rg; assign so = ro; assign sr = rr;
  assign sic_sample = repaired_sample; assign sic_index = repaired_index;
  assign sic_in_ready = low_ready;
  assign rfsic_active = 1'b0;
  assign rfsic_status = 24'd0;
  assign d_sic = 1'b1;
 end endgenerate

 // The accepted board uses guarded repair with a ready/valid output.
 // Retain the original FIR for the legacy clock-enable repair configuration.
 generate if(GUARDED_REPAIR)begin: acausal_lowpass
 ntsc_fm_iir_stream #(.PAL_MODE(PAL_MODE)) lowpass(.clk,.reset,.finish(finish&&d_hilbert&&d_eq&&d_phase_detector&&d_repair&&d_sic&&!dv&&!rv&&!sv),
  .in_valid(sv),.in_ready(low_ready),.in_sample(sic_sample),.in_good(sg),.in_original_good(so),.in_repaired(sr),.in_index(sic_index),
  .out_valid,.out_ready,.out_sample,.out_good,.out_original_good,.out_repaired,.out_index,.drain_idle(d_lowpass),.fault(iir_fault),
  .wideband(rf_eq_ctrl_bus[17]),.wideband_applied(fm_wb_applied_w));
 end else begin: legacy_lowpass
 assign iir_fault=1'b0;
 assign fm_wb_applied_w=1'b0;
 ntsc_fm_lowpass_exact #(.NATIVE_WIDE_DSP(1),.COEFFICIENT_FILE(LOWPASS_FILE)) lowpass(.drain_idle(d_lowpass),
  .clk,.reset,.en(low_en),.in_valid(rv),.in_ready(low_ready),.in_good(rg),.in_sample(repaired_sample),.in_index(repaired_index),
  .out_valid,.out_good,.out_sample,.out_center(),.out_index);
 // Mirror the 129-tap support and fixed eight-clock FIR pipeline latency.
 // This is diagnostic provenance; it never relabels repaired input as original.
 logic [127:0] original_history,repair_history;
 logic [8:0] original_pipe,repair_pipe;
 always_ff @(posedge clk) begin
  if(reset) begin original_history<=0;repair_history<=0;original_pipe<=0;repair_pipe<=0;end
  else if(low_en) begin
   original_pipe<={original_pipe[7:0],rv && low_ready && ro && (&original_history)};
   repair_pipe<={repair_pipe[7:0],rv && low_ready && (rr || (|repair_history))};
   if(rv && low_ready) begin
    original_history<={original_history[126:0],ro};
    repair_history<={repair_history[126:0],rr};
   end
  end
 end
 assign out_original_good=original_pipe[8];
 assign out_repaired=repair_pipe[8];
 end endgenerate
assign drain_idle=d_hilbert&&d_eq&&d_phase_detector&&d_repair&&d_sic&&d_lowpass&&!dv&&!sv&&!in_valid;
assign rf_power=ANALYTIC_CONJ ? interval_power[29:12] : ((|interval_power[36:30]) ? 18'h3ffff : interval_power[29:12]);
assign burst_rf_valid=dv&&en;assign burst_rf_good=dg;assign burst_rf_supported=ds;assign burst_rf_sample=24'(level);assign burst_rf_index=dindex;
assign fm_rep_valid=(GUARDED_REPAIR && BRIDGE_1FSC) ? (rv && sic_in_ready && rr) : 1'b0;
assign fm_rep_group=repaired_index[7:3];
endmodule
