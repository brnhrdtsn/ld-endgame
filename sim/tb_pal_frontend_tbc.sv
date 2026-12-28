`timescale 1ns/1ps
// Stage 1 PAL 40 MSPS RF Front-End + Rational 1135.0064-Sample Early-Pilot TBC + Swinging-Burst V-Switch
// Four fast, self-checking tops (<35 DSPs each so Questa Starter Edition runs without its 10k-stmt throttle):
//   1. tb_pal_rf_analytic_bridge : 40 MSPS PAL RF -> 65-tap PAL analytic Hilbert -> 67-sample PAL burst
//                                  bispectrum telemetry -> conj FM -> PAL FM scale -> 1-fsc RF dropout bridge
//   2. tb_pal_iir_deemph         : 30-DSP PAL 5.6 MHz zero-phase IIR -> PAL 100/400 ns video_deemphasis
//   3. tb_pal_sync_2field        : 2 full 625/50 interlaced PAL fields -> ntsc_sync + ntsc_line_metadata
//                                  (verifies 288 Top + 288 Bottom active rows + 3+3 Philips VBI slots)
//   4. tb_pal_tbc_vswitch        : VSYNC + active PAL EBU colour-bar lines w/ wow/flutter -> full
//                                  ntsc_video_early_tagged_av(coefficients_pal.bin, PAL_MODE=1) ->
//                                  burst32_phase(PAL_MODE=1) -> tbc_line_level(PAL_MODE=1)

package pal_stage1_pkg;
    localparam real FS_HZ      = 40000000.0;
    localparam real H_SAMPLES  = 2560.0;
    localparam real FSC_PAL    = 4433618.75;
    localparam real TWO_PI     = 6.283185307179586;
    localparam real SYNC_PAL   = -42.857142857;
    localparam real BURST_COMP = 21.428571429 / 1.41421356237; // +-135 deg components
    // Exact inverse of video_deemphasis(PAL=1):
    //   y[n] = (35592*x[n] - 27646*x[n-1] + 123126*y[n-1]) / 131072
    //   => x[n] = (131072*y[n] - 123126*y[n-1] + 27646*x[n-1]) / 35592  (DC gain = 7946/7946 = 1.000000!)
    localparam real PRE_B0     =  131072.0 / 35592.0;
    localparam real PRE_B1     = -123126.0 / 35592.0;
    localparam real PRE_A1     =   27646.0 / 35592.0;

    function automatic real smooth_box(input real t_us, input real t0_us, input real t1_us, input real tr_us);
        real u0, u1;
        if (t_us <= t0_us - 0.5*tr_us || t_us >= t1_us + 0.5*tr_us) return 0.0;
        if (t_us < t0_us + 0.5*tr_us)
            u0 = 0.5 * (1.0 - $cos(3.141592653589793 * (t_us - (t0_us - 0.5*tr_us)) / tr_us));
        else
            u0 = 1.0;
        if (t_us > t1_us - 0.5*tr_us)
            u1 = 0.5 * (1.0 + $cos(3.141592653589793 * (t_us - (t1_us - 0.5*tr_us)) / tr_us));
        else
            u1 = 1.0;
        return u0 * u1;
    endfunction
endpackage

// =============================================================================
// TOP 1: 40 MSPS PAL RF -> Analytic65 -> Burst Telemetry -> Conj FM -> 1-fsc Bridge
// =============================================================================
module tb_pal_rf_analytic_bridge;
    import pal_stage1_pkg::*;

    localparam int RF_LINES   = 12;
    localparam int RF_SAMPLES = RF_LINES * 2560;

    logic clk = 1'b0;
    always #6.25 clk = ~clk;

    logic        reset = 1'b1;
    logic        rf_valid = 1'b0;
    logic        rf_good  = 1'b1;
    wire         rf_ready;
    logic [9:0]  rf_sample = 10'd512;
    logic [63:0] rf_index  = 64'd0;

    wire               hv, hg, d_hilbert, rf_mtf_applied;
    wire signed [17:0] hi_a, hq_a;
    wire        [63:0] hindex;

    ntsc_rf_analytic65 #(
        .I_COEFFICIENT_FILE("analytic65_pal_i.bin"),
        .Q_COEFFICIENT_FILE("analytic65_pal_q.bin"),
        .OUTER_I_COEFFICIENT_FILE("analytic65_pal_outer_i.bin"),
        .OUTER_Q_COEFFICIENT_FILE("analytic65_pal_outer_q.bin"),
        .SHIFT(13)
    ) u_analytic (
        .clk(clk), .reset(reset), .en(1'b1),
        .rf_mtf_mode(1'b0), .rf_mtf_applied(rf_mtf_applied),
        .in_valid(rf_valid), .in_good(rf_good), .in_ready(rf_ready),
        .in_sample(rf_sample), .in_index(rf_index),
        .out_valid(hv), .out_good(hg),
        .out_i(hi_a), .out_q(hq_a), .out_index(hindex),
        .drain_idle(d_hilbert)
    );

    wire [15:0] tel_seq;
    wire [23:0] tel_p_m1, tel_p_0, tel_p_p1;
    wire signed [23:0] tel_b_re, tel_b_im;

    ntsc_rf_burst_telemetry #(
        .DFT_ROM_FILE("burst_dft67_pal.hex"),
        .BURST_BATCH(8),
        .PAL_MODE(1'b1)
    ) u_tel (
        .clk(clk), .reset(reset),
        .in_valid(hv), .in_good(hg),
        .in_i(hi_a), .in_q(hq_a),
        .snap_seq(tel_seq), .snap_p_m1(tel_p_m1), .snap_p_0(tel_p_0), .snap_p_p1(tel_p_p1),
        .snap_b_re(tel_b_re), .snap_b_im(tel_b_im)
    );

    wire        cj_valid, cj_good, cj_supp, d_conj;
    wire [23:0] cj_delta;
    wire [36:0] cj_power;
    wire [63:0] cj_index;

    ntsc_fm_conj_phase #(
        .RF_POWER_MIN(37'd6028210),
        .INV_TABLE_FILE("fm_inv_pwl.hex"),
        .ATAN_TABLE_FILE("fm_atan_pwl.hex"),
        .ENABLE_ML_EWCD(1'b1),
        .PAL_MODE(1'b1)
    ) u_conj (
        .clk(clk), .reset(reset), .en(1'b1),
        .in_valid(hv), .in_good(hg),
        .in_i(hi_a), .in_q(hq_a), .in_index(hindex),
        .out_valid(cj_valid), .out_good(cj_good), .out_supported(cj_supp),
        .out_delta(cj_delta), .out_power(cj_power), .out_index(cj_index),
        .drain_idle(d_conj)
    );

    wire [23:0] bounded_delta = (cj_delta[23] || cj_delta < 24'd1593836) ? 24'd1593836
                              : (cj_delta > 24'd5033165) ? 24'd5033165 : cj_delta;
    wire signed [21:0] ref_diff = 22'($signed({1'b0, bounded_delta}) - 25'sd2977956);
    wire signed [48:0] scaled   = 49'(ref_diff) * 49'sd1280000;
    wire signed [28:0] level    = 29'((scaled + 49'sd524288) >>> 20);
    wire signed [23:0] fm_q12   = (level > 29'sd8388607) ? 24'sd8388607
                                : (level < -29'sd8388608) ? -24'sd8388608 : level[23:0];
    wire               freq_ok  = !cj_delta[23] && (cj_delta != 24'd0);
    wire [17:0]        rf_pwr18 = (|cj_power[36:30]) ? 18'h3ffff : cj_power[29:12];

    wire               br_ready, br_valid, br_good, br_orig, br_rep, br_disc, br_drain;
    wire signed [23:0] br_sample;
    wire        [63:0] br_index;
    wire        [31:0] repaired_intervals, rejected_intervals;

    fm_repair_1fsc_bridge #(
        .PAL_MODE(1'b1)
    ) u_bridge (
        .clk(clk), .reset(reset), .finish(1'b0),
        .in_valid(cj_valid), .in_ready(br_ready),
        .in_sample(fm_q12),
        .in_good(cj_good), .in_freq_ok(freq_ok), .in_supported(cj_supp),
        .in_power(rf_pwr18), .in_index(cj_index),
        .out_valid(br_valid), .out_ready(1'b1),
        .out_sample(br_sample),
        .out_good(br_good), .out_original_good(br_orig), .out_repaired(br_rep),
        .out_index(br_index),
        .discontinuity(br_disc),
        .repaired_intervals(repaired_intervals),
        .rejected_intervals(rejected_intervals),
        .drained(br_drain)
    );

    // Standalone PAL ML-EWCD checker: verifies 3-sample pit at 5.20 MHz (PAL sync undershoot,
    // below NTSC's 5.8 MHz guard) bridges cleanly via PAL 7.50 MHz carrier unwrap.
    logic               ew_valid = 1'b0, ew_good = 1'b1;
    logic signed [17:0] ew_i = 18'sd0, ew_q = 18'sd0;
    logic [63:0]        ew_idx = 64'd0;
    wire                ew_ov, ew_og, ew_os, ew_idle;
    wire [23:0]         ew_delta;
    wire [36:0]         ew_pwr;
    wire [63:0]         ew_oidx;
    ntsc_fm_conj_phase #(
        .RF_POWER_MIN(37'd150000),
        .INV_TABLE_FILE("fm_inv_pwl.hex"),
        .ATAN_TABLE_FILE("fm_atan_pwl.hex"),
        .ENABLE_ML_EWCD(1'b1),
        .PAL_MODE(1'b1)
    ) u_pal_ewcd (
        .clk(clk), .reset(reset), .en(1'b1),
        .in_valid(ew_valid), .in_good(ew_good),
        .in_i(ew_i), .in_q(ew_q), .in_index(ew_idx),
        .out_valid(ew_ov), .out_good(ew_og), .out_supported(ew_os),
        .out_delta(ew_delta), .out_power(ew_pwr), .out_index(ew_oidx),
        .drain_idle(ew_idle)
    );
    int ew_pit_good = 0;
    real ew_pit_max_err = 0.0;
    int ew_ssb_checked = 0, ew_ssb_bad = 0, ew_ssb_false_br = 0;
    always_ff @(posedge clk) begin
        if (!reset && ew_ov) begin
            if (ew_oidx >= 64'd59 && ew_oidx <= 64'd63) begin
                real f_mhz, f_err;
                f_mhz = (real'(ew_delta) / 16777216.0) * 40.0;
                f_err = (f_mhz > 5.20) ? (f_mhz - 5.20) : (5.20 - f_mhz);
                if (!ew_og)
                    $fatal(1, "PAL ML-EWCD pit idx=%0d unexpectedly bad (delta=%0d f=%0.3f MHz)", ew_oidx, ew_delta, f_mhz);
                if (f_err > ew_pit_max_err) ew_pit_max_err = f_err;
                ew_pit_good <= ew_pit_good + 1;
            end else if (ew_oidx >= 64'd250 && ew_oidx < 64'd390) begin
                ew_ssb_checked <= ew_ssb_checked + 1;
                if (!ew_og) ew_ssb_bad <= ew_ssb_bad + 1;
                if (u_pal_ewcd.s6_lag > 3'd1) ew_ssb_false_br <= ew_ssb_false_br + 1;
            end
        end
    end

    integer fd;
    int dumped_cnt = 0;
    always_ff @(posedge clk) begin
        if (!reset && br_valid) begin
            $fdisplay(fd, "%01x %01x %01x %06x", br_good, br_orig, br_rep, br_sample[23:0]);
            dumped_cnt <= dumped_cnt + 1;
        end
    end

    initial begin
        real rf_phase, aud_l_ph, aud_r_ph, pre_x1, pre_y1;
        real local_us, v_sw, theta, y_val, u_val, v_val, sync_w, burst_w, comp, emp, freq_hz, amp, rf_f;
        int  line_i, bar_i, code_i;
        static real ebu_y[0:7] = '{100.0, 66.45, 52.58, 44.03, 30.98, 22.43,  8.55, 0.0};
        static real ebu_u[0:7] = '{  0.0,-32.70,  8.57,-21.67, 21.67, -8.57, 32.70, 0.0};
        static real ebu_v[0:7] = '{  0.0,  7.50,-46.13,-38.62, 38.62, 46.13, -7.50, 0.0};

        fd = $fopen("pal_fm_stage1.hex", "w");
        if (fd == 0) $fatal(1, "Failed to open pal_fm_stage1.hex for writing");

        rf_phase = 0.37; aud_l_ph = 0.11; aud_r_ph = 0.83;
        pre_x1 = 0.0; pre_y1 = 0.0;

        repeat (16) @(posedge clk);
        reset <= 1'b0;
        repeat (8) @(posedge clk);

        for (int n = 0; n < RF_SAMPLES; n++) begin
            line_i   = n / 2560;
            local_us = real'(n % 2560) * 0.025;

            sync_w = smooth_box(local_us, 0.0, 4.70, 0.12);
            y_val  = SYNC_PAL * sync_w;
            u_val  = 0.0; v_val = 0.0;

            if (local_us >= 10.50 && local_us < 62.50) begin
                real act_env;
                act_env = smooth_box(local_us, 10.50, 62.50, 0.15);
                bar_i = int'($floor((local_us - 10.50) / 52.00 * 8.0));
                if (bar_i < 0) bar_i = 0;
                if (bar_i > 7) bar_i = 7;
                y_val = y_val + act_env * ebu_y[bar_i];
                u_val = act_env * ebu_u[bar_i];
                v_val = act_env * ebu_v[bar_i];
            end

            v_sw    = ((line_i % 2) == 0) ? 1.0 : -1.0;
            burst_w = smooth_box(local_us, 5.60, 7.85, 0.20);
            theta   = TWO_PI * FSC_PAL * (real'(n) / FS_HZ);
            comp    = y_val
                    + burst_w * (-BURST_COMP * $sin(theta) + v_sw * BURST_COMP * $cos(theta))
                    + (u_val * $sin(theta) + v_sw * v_val * $cos(theta));

            emp    = PRE_B0 * comp + PRE_B1 * pre_x1 + PRE_A1 * pre_y1;
            pre_x1 = comp;
            pre_y1 = emp;

            freq_hz = 7100000.0 + 8000.0 * emp;
            if (freq_hz < 4000000.0)  freq_hz = 4000000.0;
            if (freq_hz > 11800000.0) freq_hz = 11800000.0;

            // 48-sample (1.20 us) deep RF dropout on line 6 mid-line (longer than 65-tap filter half-span
            // so post-Hilbert carrier envelope drops >14 dB and triggers fm_repair_1fsc_bridge(PAL_MODE=1)!)
            if (line_i == 6 && local_us >= 30.0 && local_us < 31.20)
                amp = 0.005;
            else
                amp = 0.74;

            rf_f = 511.5
                 + 511.5 * amp * $cos(rf_phase)
                 + 32.0 * $cos(aud_l_ph)
                 + 32.0 * $cos(aud_r_ph);
            rf_phase = rf_phase + TWO_PI * freq_hz / FS_HZ;
            aud_l_ph = aud_l_ph + TWO_PI * 683593.75 / FS_HZ;
            aud_r_ph = aud_r_ph + TWO_PI * 1066406.25 / FS_HZ;

            code_i = int'($floor(rf_f + 0.5));
            if (code_i < 0)    code_i = 0;
            if (code_i > 1023) code_i = 1023;

            rf_valid  <= 1'b1;
            rf_good   <= 1'b1;
            rf_sample <= code_i[9:0];
            rf_index  <= 64'(n);
            @(posedge clk);
            while (!rf_ready) @(posedge clk);
            rf_valid <= 1'b0;
            @(posedge clk);
        end

        repeat (1500) @(posedge clk);
        $fclose(fd);

        $display("[PAL Stage1 Top 1 RF+Bridge] dumped=%0d repaired=%0d tel_seq=%0d tel_p_m1=%0d tel_p_0=%0d tel_p_p1=%0d",
                 dumped_cnt, repaired_intervals, tel_seq, tel_p_m1, tel_p_0, tel_p_p1);

        if (dumped_cnt < RF_SAMPLES - 128)
            $fatal(1, "Expected >= %0d demodulated PAL FM samples, got %0d", RF_SAMPLES - 128, dumped_cnt);
        if (repaired_intervals == 32'd0)
            $fatal(1, "Expected fm_repair_1fsc_bridge(PAL_MODE=1) to repair 20-sample RF dropout!");
        if (tel_seq < 16'd1 || tel_p_0 == 24'd0)
            $fatal(1, "Expected ntsc_rf_burst_telemetry(PAL_MODE=1) snapshot (seq=%0d p0=%0d)", tel_seq, tel_p_0);

        // Verify PAL ML-EWCD bridges a 3-sample pit at 5.20 MHz (below NTSC 5.8 MHz guard!)
        // and recovers 5.20 MHz cleanly without phase-wrap slip or false band rejection.
        begin
            real p_ph, amp_s;
            p_ph = 0.25;
            for (int k = 0; k < 100; k++) begin
                // 3-sample carrier collapse at k=60,61,62 (-30 dB pit)
                amp_s = (k >= 60 && k <= 62) ? 200.0 : 12000.0;
                ew_valid <= 1'b1;
                ew_good  <= 1'b1;
                ew_i     <= 18'(int'($floor(amp_s * $cos(p_ph) + 0.5)));
                ew_q     <= 18'(int'($floor(amp_s * $sin(p_ph) + 0.5)));
                ew_idx   <= 64'(k);
                p_ph = p_ph + TWO_PI * 5200000.0 / FS_HZ;
                @(posedge clk);
                ew_valid <= 1'b0;
                @(posedge clk);
            end
            repeat (32) @(posedge clk);
            $display("[PAL ML-EWCD 5.20 MHz 3-sample pit] bridged_ok=%0d/5 max_err=%0.4f MHz", ew_pit_good, ew_pit_max_err);
            if (ew_pit_good != 5 || ew_pit_max_err > 0.02)
                $fatal(1, "PAL ML-EWCD 5.20 MHz pit check failed: ok=%0d max_err=%0.4f MHz", ew_pit_good, ew_pit_max_err);

            // Verify low-gain (med_p ~ 9.7M) PAL 3.91 MHz SSB-FM multiburst (-11 dB envelope troughs,
            // ~13.5 MHz trough freq) produces ZERO false ML-EWCD triggers and ZERO bad samples!
            reset <= 1'b1;
            repeat (6) @(posedge clk);
            reset <= 1'b0;
            repeat (4) @(posedge clk);
            for (int k = 0; k < 400; k++) begin
                real pc, pl, re_v, im_v, a_lsb;
                pc = TWO_PI * 7500000.0 * real'(k) / FS_HZ;
                pl = TWO_PI * 3590000.0 * real'(k) / FS_HZ;
                a_lsb = (k >= 200) ? 0.62 : 0.0; // warm ewcd_typ_p on flat carrier, then 3.91 MHz SSB grating
                re_v = 3120.0 * ($cos(pc) + a_lsb * $cos(pl));
                im_v = 3120.0 * ($sin(pc) + a_lsb * $sin(pl));
                ew_valid <= 1'b1;
                ew_good  <= 1'b1;
                ew_i     <= 18'(int'($floor(re_v + 0.5)));
                ew_q     <= 18'(int'($floor(im_v + 0.5)));
                ew_idx   <= 64'(k);
                @(posedge clk);
                ew_valid <= 1'b0;
                @(posedge clk);
            end
            repeat (32) @(posedge clk);
            $display("[PAL SSB-FM 3.91 MHz -11 dB trough immunity] checked=%0d bad=%0d false_br=%0d",
                     ew_ssb_checked, ew_ssb_bad, ew_ssb_false_br);
            if (ew_ssb_checked < 120 || ew_ssb_bad != 0 || ew_ssb_false_br != 0)
                $fatal(1, "PAL SSB-FM trough immunity failed: checked=%0d bad=%0d false_br=%0d",
                       ew_ssb_checked, ew_ssb_bad, ew_ssb_false_br);
        end

        $display("PASS PAL STAGE 1 TOP 1 (RF ANALYTIC65 + BURST TELEMETRY + CONJ FM + 1-FSC BRIDGE)!");
        $finish;
    end
endmodule

// =============================================================================
// TOP 2: 30-DSP PAL Zero-Phase 5.6 MHz IIR Stream + PAL Video De-Emphasis
// =============================================================================
module tb_pal_iir_deemph;
    logic clk = 1'b0;
    always #6.25 clk = ~clk;

    logic               reset = 1'b1;
    logic               finish = 1'b0;
    logic               in_valid = 1'b0, in_good = 1'b1, in_orig = 1'b1, in_rep = 1'b0;
    wire                in_ready;
    logic signed [23:0] in_sample = 24'sd0;
    logic        [63:0] in_index  = 64'd0;

    wire                iir_valid, iir_good, iir_orig, iir_rep, drain_idle, fault, wb_applied, deemp_ready;
    wire signed  [23:0] iir_sample;
    wire         [63:0] iir_index;

    ntsc_fm_iir_stream #(
        .PAL_MODE(1'b1)
    ) u_iir (
        .clk(clk), .reset(reset), .finish(finish),
        .in_valid(in_valid), .in_ready(in_ready),
        .in_sample(in_sample), .in_good(in_good),
        .in_original_good(in_orig), .in_repaired(in_rep),
        .in_index(in_index),
        .out_valid(iir_valid), .out_ready(deemp_ready),
        .out_sample(iir_sample), .out_good(iir_good),
        .out_original_good(iir_orig), .out_repaired(iir_rep),
        .out_index(iir_index),
        .drain_idle(drain_idle), .fault(fault),
        .wideband(1'b0), .wideband_applied(wb_applied)
    );

    wire                out_valid, out_good, out_clipped, d_deemp;
    wire signed  [23:0] out_sample;
    wire         [63:0] out_index;

    video_deemphasis #(
        .PAL(1'b1)
    ) u_deemp (
        .clk(clk), .reset(reset),
        .in_valid(iir_valid), .in_ready(deemp_ready),
        .in_good(iir_good), .in_sample(iir_sample), .in_index(iir_index),
        .out_valid(out_valid), .out_good(out_good),
        .out_sample(out_sample), .out_index(out_index),
        .out_clipped(out_clipped), .drain_idle(d_deemp)
    );

    longint signed sync_sum = 0;  int sync_cnt = 0;
    longint signed porch_sum = 0; int porch_cnt = 0;
    longint signed white_sum = 0; int white_cnt = 0;
    int out_cnt = 0;

    always_ff @(posedge clk) begin
        if (!reset) begin
            if (fault) $fatal(1, "Unexpected ntsc_fm_iir_stream(PAL_MODE=1) fault!");
            if (out_valid && out_good) begin
                int line_i, pos_i;
                out_cnt <= out_cnt + 1;
                line_i = int'(out_index / 64'd2560);
                pos_i  = int'(out_index % 64'd2560);
                if (line_i >= 2 && line_i <= 9 && line_i != 6) begin
                    if (pos_i >= 60 && pos_i <= 145) begin
                        sync_sum <= sync_sum + 64'(out_sample);
                        sync_cnt <= sync_cnt + 1;
                    end
                    if (pos_i >= 355 && pos_i <= 400) begin
                        porch_sum <= porch_sum + 64'(out_sample);
                        porch_cnt <= porch_cnt + 1;
                    end
                    if (pos_i >= 500 && pos_i <= 660) begin
                        white_sum <= white_sum + 64'(out_sample);
                        white_cnt <= white_cnt + 1;
                    end
                end
            end
        end
    end

    initial begin
        integer fd, rc;
        logic g_b, o_b, r_b;
        logic [23:0] s_b;
        int idx;
        real sync_ire, porch_ire, white_ire;

        fd = $fopen("pal_fm_stage1.hex", "r");
        if (fd == 0) $fatal(1, "Failed to open pal_fm_stage1.hex for reading");

        repeat (16) @(posedge clk);
        reset <= 1'b0;
        repeat (8) @(posedge clk);

        idx = 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%x %x %x %x\n", g_b, o_b, r_b, s_b);
            if (rc == 4) begin
                in_valid  <= 1'b1;
                in_good   <= g_b;
                in_orig   <= o_b;
                in_rep    <= r_b;
                in_sample <= $signed(s_b);
                in_index  <= 64'(idx);
                @(posedge clk);
                while (!in_ready) @(posedge clk);
                in_valid <= 1'b0;
                idx++;
            end
        end
        $fclose(fd);

        finish <= 1'b1;
        repeat (25000) @(posedge clk);

        sync_ire  = (sync_cnt  > 0) ? (real'(sync_sum)  / (real'(sync_cnt)  * 4096.0)) : 0.0;
        porch_ire = (porch_cnt > 0) ? (real'(porch_sum) / (real'(porch_cnt) * 4096.0)) : 99.0;
        white_ire = (white_cnt > 0) ? (real'(white_sum) / (real'(white_cnt) * 4096.0)) : 0.0;

        $display("[PAL Stage1 Top 2 IIR+DeEmph] out_cnt=%0d sync=%0.2f porch=%0.2f white=%0.2f",
                 out_cnt, sync_ire, porch_ire, white_ire);

        if (out_cnt < 27000)
            $fatal(1, "Expected >= 27000 de-emphasized PAL samples, got %0d", out_cnt);
        if (sync_ire < -44.8 || sync_ire > -40.8)
            $fatal(1, "PAL sync tip out of [-44.8..-40.8] range: %0.2f", sync_ire);
        if (porch_ire < -1.8 || porch_ire > 1.8)
            $fatal(1, "PAL 0-IRE back porch out of [-1.8..+1.8] range: %0.2f", porch_ire);
        if (white_ire < 97.5 || white_ire > 102.5)
            $fatal(1, "PAL 100%% white bar out of [97.5..102.5] range: %0.2f", white_ire);

        $display("PASS PAL STAGE 1 TOP 2 (30-DSP PAL 5.6 MHZ IIR + PAL VIDEO DE-EMPHASIS)!");
        $finish;
    end
endmodule

// =============================================================================
// TOP 3: Full 2-Field 625/50 Interlaced PAL Sync + ITU Field Parity + 288+288 Rows
//        (0 tennm_mac DSPs -> runs 1.67M samples in ~2 seconds!)
// =============================================================================
module tb_pal_sync_2field;
    import pal_stage1_pkg::*;

    logic clk = 1'b0;
    always #6.25 clk = ~clk;

    logic               reset = 1'b1;
    logic               in_valid = 1'b0, in_good = 1'b1;
    logic signed [23:0] in_sample = 24'sd0;
    logic        [63:0] in_index  = 64'd0;

    wire        p_valid, l_locked, f_valid, f_parity, p_known, h_cross, p_est;
    wire [1:0]  p_kind, m_lines;
    wire [63:0] p_start, p_end, f_start;

    ntsc_sync #(.PAL_MODE(1'b1)) u_sync (
        .clk(clk), .reset(reset),
        .in_strobe(in_valid), .in_good(in_good),
        .in_sample(in_sample), .in_index(in_index),
        .pulse_valid(p_valid), .pulse_kind(p_kind),
        .pulse_start(p_start), .pulse_end(p_end),
        .line_locked(l_locked), .missed_lines(m_lines),
        .field_valid(f_valid), .field_start(f_start),
        .field_parity(f_parity), .hold_crossing(h_cross),
        .pulse_estimated(p_est), .parity_known(p_known)
    );

    wire        m_valid, m_known, m_good, m_pair, m_parity, m_aborted;
    wire [63:0] m_fstart, m_lindex;
    wire [8:0]  m_slot;

    // Emit 1020 sequential pixels (0..1019) per HSYNC pulse (p_kind == 2'd0 is HSYNC in ntsc_sync!)
    logic        px_active = 1'b0;
    logic [9:0]  px_num    = 10'd0;
    logic [63:0] px_line   = 64'd0;

    ntsc_line_metadata #(.PAL_MODE(1'b1)) u_meta (
        .clk(clk), .reset(reset),
        .field_valid(f_valid), .field_start(f_start),
        .field_parity(f_parity), .parity_known(p_known),
        .in_strobe(px_active), .in_good(1'b1), .in_discontinuous(1'b0),
        .in_reference_reset(1'b0), .in_cancel(1'b0), .in_slope(1'b1),
        .in_burst_state(2'd2), .in_pixel(px_num), .in_line_index(px_line),
        .meta_valid(m_valid), .meta_field_known(m_known),
        .meta_line_good(m_good), .meta_pair_allowed(m_pair),
        .meta_parity(m_parity), .meta_aborted(m_aborted),
        .meta_field_start(m_fstart), .meta_line_index(m_lindex),
        .meta_slot(m_slot)
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            px_active <= 1'b0;
            px_num    <= 10'd0;
        end else if (p_valid && p_kind == 2'd1) begin
            px_active <= 1'b1;
            px_num    <= 10'd0;
            px_line   <= p_start;
        end else if (px_active) begin
            if (px_num == 10'd1019) begin
                px_active <= 1'b0;
                px_num    <= 10'd0;
            end else begin
                px_num <= px_num + 10'd1;
            end
        end
    end

    int f0_active_rows = 0, f1_active_rows = 0, f0_vbi_rows = 0, f1_vbi_rows = 0, fields_seen = 0;
    always_ff @(posedge clk) begin
        if (!reset) begin
            if (f_valid && p_known) fields_seen <= fields_seen + 1;
            if (m_valid && m_known && m_good) begin
                if (m_slot >= 9'd15 && m_slot <= 9'd17) begin
                    if (!m_parity) f0_vbi_rows <= f0_vbi_rows + 1;
                    else           f1_vbi_rows <= f1_vbi_rows + 1;
                end
                if (m_slot >= 9'd22 && m_slot <= 9'd309) begin
                    if (!m_parity) f0_active_rows <= f0_active_rows + 1;
                    else           f1_active_rows <= f1_active_rows + 1;
                end
            end
        end
    end

    initial begin
        localparam int PRE_HALF      = 33;
        localparam int NUM_FIELDS    = 2;
        localparam int TOTAL_HALF    = PRE_HALF + 625 * NUM_FIELDS + 20;
        localparam int TOTAL_SAMPLES = TOTAL_HALF * 1280;
        real coord, local_us;
        int  half_i, line_i, f_idx, rel_half, comp_q12;
        real sync_w, y_val;

        repeat (16) @(posedge clk);
        reset <= 1'b0;
        repeat (4) @(posedge clk);

        for (int n = 0; n < TOTAL_SAMPLES; n++) begin
            coord    = real'(n);
            half_i   = n / 1280;
            line_i   = n / 2560;
            local_us = real'(n % 2560) * 0.025;

            if (half_i < PRE_HALF) begin
                f_idx = -1; rel_half = -1;
            end else begin
                f_idx    = (half_i - PRE_HALF) / 625;
                rel_half = (half_i - PRE_HALF) % 625;
            end

            if (f_idx >= 0 && f_idx < NUM_FIELDS && rel_half >= 0 && rel_half < 15) begin
                real half_us;
                half_us = real'(n % 1280) * 0.025;
                if (rel_half < 5 || rel_half >= 10)
                    sync_w = smooth_box(half_us, 0.0, 2.35, 0.12);
                else
                    sync_w = smooth_box(half_us, 0.0, 27.30, 0.12);
                y_val = SYNC_PAL * sync_w;
            end else begin
                sync_w = smooth_box(local_us, 0.0, 4.70, 0.12);
                y_val  = SYNC_PAL * sync_w;
            end

            comp_q12 = int'($floor(y_val * 4096.0 + 0.5));
            in_valid  <= 1'b1;
            in_good   <= 1'b1;
            in_sample <= 24'(comp_q12);
            in_index  <= 64'(n);
            @(posedge clk);
            in_valid  <= 1'b0;
            // ntsc_sync accepts filtered samples; 1 sample/clk is valid for ntsc_sync directly
        end
        repeat (512) @(posedge clk);

        $display("[PAL Stage1 Top 3 2-Field Sync] fields=%0d f0_rows=%0d f1_rows=%0d f0_vbi=%0d f1_vbi=%0d",
                 fields_seen, f0_active_rows, f1_active_rows, f0_vbi_rows, f1_vbi_rows);

        if (fields_seen < 2)
            $fatal(1, "Expected >= 2 locked PAL fields, got %0d", fields_seen);
        if (f0_active_rows != 288)
            $fatal(1, "Expected 288 active rows in Top Field 0, got %0d", f0_active_rows);
        if (f1_active_rows != 288)
            $fatal(1, "Expected 288 active rows in Bottom Field 1, got %0d", f1_active_rows);
        if (f0_vbi_rows != 3 || f1_vbi_rows != 3)
            $fatal(1, "Expected 3+3 Philips VBI slots (15..17), got %0d/%0d", f0_vbi_rows, f1_vbi_rows);

        $display("PASS PAL STAGE 1 TOP 3 (2-FIELD 625/50 INTERLACED SYNC + ITU FIELD PARITY)!");
        $finish;
    end
endmodule

// =============================================================================
// TOP 4: Closed-Loop Rational 1020-px PAL TBC + Swinging-Burst V-Switch + Line Level
// =============================================================================
module tb_pal_tbc_vswitch;
    import pal_stage1_pkg::*;

    logic clk = 1'b0;
    logic fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end

    logic               reset = 1'b1;
    logic               fm_valid = 1'b0;
    logic               fm_good  = 1'b1;
    wire                fm_ready;
    logic signed [23:0] fm_sample = 24'sd0;
    logic        [63:0] fm_index  = 64'd0;

    wire               tbc_valid, tbc_good, tbc_clipped, tbc_disc, tbc_burst_locked;
    wire               tbc_ref_reset, tbc_slope, tbc_cancel, req_expired;
    wire        [1:0]  tbc_burst_state;
    wire signed [23:0] tbc_sample;
    wire        [63:0] tbc_index, tbc_line_index;
    wire        [7:0]  tbc_phase, tbc_line_phase;
    wire        [9:0]  tbc_pixel;
    wire               burst_valid, burst_good, burst_disc, burst_ref_reset, burst_overrun;
    wire        [1:0]  burst_state;
    wire signed [15:0] burst_phase, burst_correction;
    wire        [58:0] burst_power;
    wire        [63:0] burst_line_index;
    wire               field_valid, field_parity, parity_known, line_dropped, sync_tip_valid, tbc_drain;
    wire        [63:0] field_start;
    wire        [31:0] dropped_intervals;
    wire               meta_valid, meta_field_known, meta_line_good, meta_pair_allowed, meta_parity, meta_aborted;
    wire        [63:0] meta_field_start, meta_line_index;
    wire        [8:0]  meta_slot;
    wire               repair_vertical;
    wire       [141:0] audio_sync_bus;

    ntsc_video_early_tagged_av #(
        .COEFFICIENT_FILE("coefficients_pal.bin"),
        .PAL_MODE(1'b1)
    ) u_tbc (
        .sync_fast_clk(fast_clk),
        .clk(clk),
        .reset(reset),
        .in_valid(fm_valid),
        .in_ready(fm_ready),
        .in_good(fm_good),
        .in_sample(fm_sample),
        .in_index(fm_index),
        .out_valid(tbc_valid),
        .out_ready(1'b1),
        .out_sample(tbc_sample),
        .out_good(tbc_good),
        .out_clipped(tbc_clipped),
        .out_index(tbc_index),
        .out_phase(tbc_phase),
        .out_pixel(tbc_pixel),
        .out_line_index(tbc_line_index),
        .out_line_phase(tbc_line_phase),
        .out_discontinuous(tbc_disc),
        .out_burst_locked(tbc_burst_locked),
        .out_burst_state(tbc_burst_state),
        .out_reference_reset(tbc_ref_reset),
        .out_slope(tbc_slope),
        .out_cancel(tbc_cancel),
        .request_expired(req_expired),
        .burst_valid(burst_valid),
        .burst_good(burst_good),
        .burst_discontinuous(burst_disc),
        .burst_reference_reset(burst_ref_reset),
        .burst_overrun(burst_overrun),
        .burst_state(burst_state),
        .burst_phase(burst_phase),
        .burst_correction(burst_correction),
        .burst_power(burst_power),
        .burst_line_index(burst_line_index),
        .field_valid(field_valid),
        .field_start(field_start),
        .field_parity(field_parity),
        .parity_known(parity_known),
        .line_dropped(line_dropped),
        .dropped_intervals(dropped_intervals),
        .meta_valid(meta_valid),
        .meta_field_known(meta_field_known),
        .meta_line_good(meta_line_good),
        .meta_pair_allowed(meta_pair_allowed),
        .meta_parity(meta_parity),
        .meta_aborted(meta_aborted),
        .meta_field_start(meta_field_start),
        .meta_line_index(meta_line_index),
        .meta_slot(meta_slot),
        .repair_vertical(repair_vertical),
        .audio_sync_bus(audio_sync_bus),
        .sync_tip_valid(sync_tip_valid),
        .drain_idle(tbc_drain)
    );

    wire               b32_valid, b32_good, b32_strong, b32_vswitch;
    wire signed [15:0] b32_phase;
    wire        [7:0]  b32_amp;
    wire        [63:0] b32_line;

    burst32_phase #(.PAL_MODE(1'b1)) u_b32 (
        .clk(clk),
        .reset(reset),
        .cancel(tbc_cancel),
        .sample_valid(tbc_valid),
        .sample_good(tbc_good),
        .sample_rf_bad_q(1'b0),
        .line_gap(tbc_disc),
        .sample_data(tbc_sample),
        .pixel(tbc_pixel),
        .sample_line(tbc_line_index),
        .meta_valid(meta_valid),
        .meta_good(meta_line_good),
        .meta_known(meta_field_known),
        .meta_parity(meta_parity),
        .meta_slot(meta_slot),
        .meta_line(meta_line_index),
        .out_valid(b32_valid),
        .out_good(b32_good),
        .out_strong(b32_strong),
        .out_vswitch(b32_vswitch),
        .out_phase(b32_phase),
        .out_amp(b32_amp),
        .out_line(b32_line)
    );

    logic [2:0]  ll_wr_page = 3'd0;
    logic [8:0]  ll_page_slot [0:5];
    logic [2:0]  ll_page_fld  [0:5];
    logic [5:0]  ll_page_ok   = 6'd0;
    logic        ll_launch    = 1'b0;
    logic [2:0]  ll_out_page  = 3'd0;
    wire  [2:0]  ll_probe_page;
    wire signed [9:0] ll_correction;
    wire  [8:0]  ll_luma_gain_q8;

    tbc_line_level #(.PAL_MODE(1'b1)) u_ll (
        .clk(clk),
        .reset(reset),
        .capture(tbc_valid),
        .sample_good(tbc_good),
        .write_page(ll_wr_page),
        .output_page(ll_out_page),
        .x(tbc_pixel),
        .sample(tbc_sample),
        .sync_tip_valid(sync_tip_valid),
        .sync_tip_good(tbc_good),
        .sync_tip_idx(tbc_pixel[3:0]),
        .sync_tip_sample(tbc_sample),
        .launch(ll_launch),
        .output_slot(ll_page_slot[ll_out_page]),
        .probe_slot(ll_page_slot[ll_probe_page]),
        .output_field(ll_page_fld[ll_out_page]),
        .probe_field(ll_page_fld[ll_probe_page]),
        .probe_complete(ll_page_ok[ll_probe_page]),
        .probe_page(ll_probe_page),
        .correction(ll_correction),
        .luma_gain_q8(ll_luma_gain_q8)
    );

    logic [2:0] ll_fill_cnt = 3'd0;
    always_ff @(posedge clk) begin
        ll_launch <= 1'b0;
        if (reset) begin
            ll_wr_page  <= 3'd0;
            ll_out_page <= 3'd0;
            ll_page_ok  <= 6'd0;
            ll_fill_cnt <= 3'd0;
        end else if (meta_valid) begin
            ll_page_slot[ll_wr_page] <= meta_slot;
            ll_page_fld[ll_wr_page]  <= {2'b00, meta_parity};
            ll_page_ok[ll_wr_page]   <= meta_field_known && meta_line_good;
            ll_wr_page <= (ll_wr_page == 3'd5) ? 3'd0 : (ll_wr_page + 3'd1);
            if (ll_fill_cnt < 3'd3) begin
                ll_fill_cnt <= ll_fill_cnt + 3'd1;
            end else begin
                ll_launch <= 1'b1;
                if (ll_fill_cnt == 3'd4)
                    ll_out_page <= (ll_out_page == 3'd5) ? 3'd0 : (ll_out_page + 3'd1);
                else
                    ll_fill_cnt <= 3'd4;
            end
        end
    end

    int sync_tip_pulses = 0, px_in_cur_line = 0, lines_1020_cnt = 0;
    int active_rows = 0, b32_strong_cnt = 0, b32_vswitch_toggles = 0, b32_phase_checked = 0;
    logic prev_b32_valid = 1'b0, prev_b32_v = 1'b0, prev_b32_parity = 1'b0;
    logic [8:0] prev_b32_slot = 9'd0;
    logic signed [15:0] prev_b32_phase = 16'sd0;

    longint signed white_sum = 0; int white_cnt = 0;
    longint signed black_sum = 0; int black_cnt = 0;
    logic [8:0] last_meta_slot = 9'd0;
    logic       last_meta_known = 1'b0, last_meta_parity = 1'b0;
    longint signed line_white_acc = 0; int line_white_n = 0;
    longint signed line_porch_acc = 0; int line_porch_n = 0;

    always_ff @(posedge clk) begin
        if (!reset) begin
            if (burst_overrun) $fatal(1, "Unexpected ntsc_burst_measure overrun!");
            if (sync_tip_valid) sync_tip_pulses <= sync_tip_pulses + 1;

            if (tbc_valid) begin
                if (tbc_pixel == 10'd0) begin
                    px_in_cur_line <= 1;
                    line_white_acc <= 0; line_white_n <= 0;
                    line_porch_acc <= 0; line_porch_n <= 0;
                end else begin
                    if (tbc_pixel != 10'(px_in_cur_line))
                        $fatal(1, "Non-sequential PAL TBC pixel %0d (expected %0d)", tbc_pixel, px_in_cur_line);
                    px_in_cur_line <= px_in_cur_line + 1;
                end
                if (tbc_pixel == 10'd1019) lines_1020_cnt <= lines_1020_cnt + 1;
                if (tbc_pixel > 10'd1019) $fatal(1, "PAL TBC pixel exceeded 1019: %0d", tbc_pixel);

                if (tbc_good && tbc_pixel >= 10'd44 && tbc_pixel <= 10'd59) begin
                    line_porch_acc <= line_porch_acc + 64'(tbc_sample);
                    line_porch_n   <= line_porch_n + 1;
                end
                if (tbc_good && tbc_pixel >= 10'd110 && tbc_pixel <= 10'd170) begin
                    line_white_acc <= line_white_acc + 64'(tbc_sample);
                    line_white_n   <= line_white_n + 1;
                end
            end

            if (meta_valid) begin
                last_meta_slot   <= meta_slot;
                last_meta_known  <= meta_field_known;
                last_meta_parity <= meta_parity;
                if (meta_field_known && meta_line_good && meta_slot >= 9'd22 && meta_slot <= 9'd309) begin
                    active_rows <= active_rows + 1;
                    if (meta_slot >= 9'd25) begin
                        white_sum <= white_sum + line_white_acc;
                        white_cnt <= white_cnt + line_white_n;
                        black_sum <= black_sum + line_porch_acc;
                        black_cnt <= black_cnt + line_porch_n;
                    end
                end
            end

            if (b32_valid && last_meta_known && last_meta_slot >= 9'd22 && last_meta_slot <= 9'd309) begin
                if (b32_good && b32_strong) begin
                    b32_strong_cnt <= b32_strong_cnt + 1;
                    if (b32_amp < 8'd118 || b32_amp > 8'd144)
                        $fatal(1, "PAL burst32_phase amplitude %0d out of expected [118..144] at slot=%0d", b32_amp, last_meta_slot);
                    if (prev_b32_valid && prev_b32_parity == last_meta_parity && (last_meta_slot == prev_b32_slot + 9'd1)) begin
                        logic signed [15:0] dph, exp_err;
                        if (b32_vswitch == prev_b32_v)
                            $fatal(1, "PAL V-switch failed to toggle between consecutive slots %0d and %0d!", prev_b32_slot, last_meta_slot);
                        b32_vswitch_toggles <= b32_vswitch_toggles + 1;
                        dph     = b32_phase - prev_b32_phase;
                        exp_err = dph - (-16'sd16279);
                        if (exp_err < -16'sd650 || exp_err > 16'sd650)
                            $fatal(1, "PAL TBC unwrapped burst phase step error too large: dph=%0d err=%0d at slot=%0d", dph, exp_err, last_meta_slot);
                        b32_phase_checked <= b32_phase_checked + 1;
                    end
                    prev_b32_valid  <= 1'b1;
                    prev_b32_v      <= b32_vswitch;
                    prev_b32_slot   <= last_meta_slot;
                    prev_b32_parity <= last_meta_parity;
                    prev_b32_phase  <= b32_phase;
                end
            end
        end
    end

    initial begin
        // 17 pre-VSYNC half-lines + 15 VSYNC half-lines + 34 post-VSYNC half-lines + 30 active half-lines (15 active slots 22..36!)
        localparam int PRE_HALF      = 17;
        localparam int TOTAL_HALF    = PRE_HALF + 80; // 97 half-lines = 124,160 samples
        localparam int TOTAL_SAMPLES = TOTAL_HALF * 1280;

        real coord, jitter_samp, local_us, fld_local, slot_off, pre_x1, pre_y1;
        int  line_i, half_i, rel_half, slot_i, bar_i, emp_q12;
        real v_sw, theta, y_val, u_val, v_val, sync_w, burst_w, comp, emp;
        real white_ire, black_ire;

        static real ebu_y[0:7] = '{100.0, 66.45, 52.58, 44.03, 30.98, 22.43,  8.55, 0.0};
        static real ebu_u[0:7] = '{  0.0,-32.70,  8.57,-21.67, 21.67, -8.57, 32.70, 0.0};
        static real ebu_v[0:7] = '{  0.0,  7.50,-46.13,-38.62, 38.62, 46.13, -7.50, 0.0};

        pre_x1 = 0.0; pre_y1 = 0.0;
        repeat (20) @(posedge clk);
        reset <= 1'b0;
        repeat (8) @(posedge clk);

        for (int n = 0; n < TOTAL_SAMPLES; n++) begin
            jitter_samp = 1.6 * $sin(TWO_PI * real'(n) / (32.0 * H_SAMPLES));
            coord       = real'(n) + jitter_samp;
            if (coord < 0.0) coord = 0.0;

            half_i   = int'($floor(coord / 1280.0));
            line_i   = int'($floor(coord / H_SAMPLES));
            local_us = (coord - real'(line_i) * H_SAMPLES) * 0.025;

            if (half_i < PRE_HALF) begin
                rel_half = -1; slot_i = -1;
            end else begin
                rel_half  = half_i - PRE_HALF;
                fld_local = coord - (real'(PRE_HALF) * 1280.0);
                slot_off  = 2.5 * H_SAMPLES; // Field 0 (Top)
                slot_i    = int'($floor((fld_local - slot_off) / H_SAMPLES));
            end

            y_val = 0.0; u_val = 0.0; v_val = 0.0;
            if (rel_half >= 0 && rel_half < 15) begin
                real half_us;
                half_us = (coord - real'(half_i) * 1280.0) * 0.025;
                if (rel_half < 5 || rel_half >= 10)
                    sync_w = smooth_box(half_us, 0.0, 2.35, 0.12);
                else
                    sync_w = smooth_box(half_us, 0.0, 27.30, 0.12);
                y_val = SYNC_PAL * sync_w;
            end else begin
                sync_w = smooth_box(local_us, 0.0, 4.70, 0.12);
                y_val  = SYNC_PAL * sync_w;
            end

            if (slot_i >= 22 && slot_i <= 309 && local_us >= 10.50 && local_us < 62.50) begin
                real act_env;
                act_env = smooth_box(local_us, 10.50, 62.50, 0.15);
                bar_i = int'($floor((local_us - 10.50) / 52.00 * 8.0));
                if (bar_i < 0) bar_i = 0;
                if (bar_i > 7) bar_i = 7;
                y_val = y_val + act_env * ebu_y[bar_i];
                u_val = act_env * ebu_u[bar_i];
                v_val = act_env * ebu_v[bar_i];
            end

            v_sw = ((line_i % 2) == 0) ? 1.0 : -1.0;
            if (rel_half < 0 || slot_i >= 5)
                burst_w = smooth_box(local_us, 5.60, 7.85, 0.20);
            else
                burst_w = 0.0;

            theta = TWO_PI * FSC_PAL * (coord / FS_HZ);
            comp  = y_val
                  + burst_w * (-BURST_COMP * $sin(theta) + v_sw * BURST_COMP * $cos(theta))
                  + (u_val * $sin(theta) + v_sw * v_val * $cos(theta));

            // Pre-emphasize because u_tbc contains video_deemphasis(PAL=1)!
            emp    = PRE_B0 * comp + PRE_B1 * pre_x1 + PRE_A1 * pre_y1;
            pre_x1 = comp;
            pre_y1 = emp;

            emp_q12 = int'($floor(emp * 4096.0 + 0.5));
            if (emp_q12 >  8388607) emp_q12 =  8388607;
            if (emp_q12 < -8388608) emp_q12 = -8388608;

            fm_valid  <= 1'b1;
            fm_good   <= 1'b1;
            fm_sample <= 24'(emp_q12);
            fm_index  <= 64'(n);
            @(posedge clk);
            while (!fm_ready) @(posedge clk);
            fm_valid <= 1'b0;
        end

        repeat (16000) @(posedge clk);

        white_ire = (white_cnt > 0) ? (real'(white_sum) / (real'(white_cnt) * 4096.0)) : 0.0;
        black_ire = (black_cnt > 0) ? (real'(black_sum) / (real'(black_cnt) * 4096.0)) : 99.0;

        $display("[PAL Stage1 Top 4 TBC+VSwitch] lines_1020=%0d active_rows=%0d b32_strong=%0d vsw_tog=%0d white=%0.2f black=%0.2f luma_gain_q8=%0d",
                 lines_1020_cnt, active_rows, b32_strong_cnt, b32_vswitch_toggles,
                 white_ire, black_ire, ll_luma_gain_q8);

        if (active_rows < 14)
            $fatal(1, "Expected >= 14 active PAL TBC rows, got %0d", active_rows);
        // Trailing partial line may emit its 16 pre-MAIN sync_tip_valid pulses before stimulus ends.
        if (sync_tip_pulses < lines_1020_cnt * 16 || sync_tip_pulses > (lines_1020_cnt + 1) * 16 || (sync_tip_pulses % 16) != 0)
            $fatal(1, "Expected 16 sync_tip_valid pulses/line (%0d..%0d), got %0d",
                   lines_1020_cnt * 16, (lines_1020_cnt + 1) * 16, sync_tip_pulses);
        if (b32_strong_cnt < 12 || b32_vswitch_toggles < 10 || b32_phase_checked < 10)
            $fatal(1, "Insufficient PAL swinging-burst locks/toggles: strong=%0d toggles=%0d", b32_strong_cnt, b32_vswitch_toggles);
        if (white_ire < 98.0 || white_ire > 102.0)
            $fatal(1, "PAL TBC 100%% white bar out of [98.0..102.0] range: %0.2f", white_ire);
        if (black_ire < -1.2 || black_ire > 1.2)
            $fatal(1, "PAL TBC 0-IRE porch out of [-1.2..+1.2] range: %0.2f", black_ire);
        if (ll_luma_gain_q8 < 9'd250 || ll_luma_gain_q8 > 9'd262)
            $fatal(1, "PAL tbc_line_level luma_gain_q8 out of [250..262] range: %0d", ll_luma_gain_q8);

        $display("PASS ALL PAL STAGE 1 FRONT-END + RATIONAL 1020-PX TBC + SWINGING-BURST V-SWITCH CHECKS!");
        $finish;
    end
endmodule
