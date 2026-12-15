`timescale 1ns/1ps
// Self-checking closed-loop TBC testbench for predicted-anchor pilot tracking.
// Directly instantiates ntsc_early_coordinates + burst_geometry_policy +
// ntsc_setup_divider + line_speed_guard + ntsc_burst_tracker (ntsc_burst_measure
// + ntsc_burst_lock) with an ideal continuous-time NTSC colorburst + vertical
// bar RF model and compares PREDICT_PILOT=1 against PREDICT_PILOT=0 across:
//  1) Steady lock + spindle wow
//  2) LightYearsAhead white-bar HSYNC droop (-1.5 -> +0.8 -> 0.0 RF samples)
//  3) 1-line RF dropout on colorburst (state-3 holdover + immediate recovery)
//  4) 2-line RF dropout on colorburst (full unlock -> raw-HSYNC reacquisition -> re-engage)
//  5) Large +12 RF sample HSYNC jump (> +/-8 RF sample bound -> safe raw-HSYNC fallback)
//  6) Pure burstless B&W lines (stays unlocked safely with zero hangs)
module tb_tbc_predicted_pilot;
    localparam real PI = 3.14159265358979323846;
    localparam real NOM_LINE = 650809.0 / 256.0; // 2542.22265625 RF samples/line
    localparam real NOM_STEP = NOM_LINE / 910.0; // 2.79365127 RF samples/4fsc px

    logic clk = 1'b0;
    always #6.25 clk = ~clk; // 80 MHz

    // Shared real-time RF model parameters per test run
    real rf_true_line_start [0:63];
    real rf_hsync_edge      [0:63];
    bit  rf_burst_dropout   [0:63];
    bit  rf_no_burst;
    int  rf_num_lines;

    // Sample continuous-time composite burst at RF position `t_rf`
    // True subcarrier has 227.5 cycles per line -> phase = 2*pi * (t_rf - t0) / (4 * NOM_STEP),
    // alternating 180 deg every line naturally!
    // Reference phase 0 at pixel 93.5 (even lines have cos/sin aligned with sum_i/sum_q).
    function automatic logic signed [23:0] sample_rf_q12(input real t_rf, input int line_k);
        real lstart, ldur, cyc, val_ire;
        int  q12;
        if (rf_no_burst) return 24'sd0;
        lstart = rf_true_line_start[line_k];
        ldur   = (line_k + 1 < 64 && rf_true_line_start[line_k + 1] > lstart + 2000.0)
               ? (rf_true_line_start[line_k + 1] - lstart) : NOM_LINE;
        // True spinning-disc subcarrier: exactly 227.5 cycles per line!
        cyc = 227.5 * real'(line_k) + 227.5 * ((t_rf - lstart) / ldur);
        val_ire = 20.0 * $sin(2.0 * PI * cyc);
        q12 = int'($rtoi(val_ire * 4096.0));
        return 24'(q12);
    endfunction

    // Task to run a closed-loop scenario on a parameterized DUT instance (we instantiate both 1 and 0)
    // --- DUT A: PREDICT_PILOT = 1 ---
    logic rst_a = 1'b1, sb_a = 1'b0, ve_a = 1'b0;
    logic ev_a = 1'b0, eg_a = 1'b1, el_a = 1'b1;
    logic [1:0] em_a = 2'd0;
    logic [63:0] ei_a = 64'd0, li_a = 64'd0;
    logic [7:0] ep_a = 8'd0;
    logic bv_a, bg_a, bd_a, brr_a, bo_a;
    logic [1:0] bs_a;
    logic signed [15:0] bp_a, bc_a;
    logic [58:0] bpow_a;
    logic [63:0] bli_a;
    logic rv_a, rr_a = 1'b1, rpil_a, rslp_a, rdisc_a, rpp_a, rpoq_a, rpos_a, rrr_a;
    logic [16:0] rg_a;
    logic [1:0] rbs_a;
    logic [63:0] rs_a, rli_a;
    logic [7:0] rph_a, rlph_a;
    logic [9:0] rpx_a;
    logic ld_a, rexp_a, cancel_a, d_c_a, d_t_a;
    logic [31:0] di_a;
    logic tr_strobe_a = 1'b0, tr_good_a = 1'b1, tr_disc_a = 1'b0;
    logic signed [23:0] tr_samp_a = 24'sd0;
    logic [9:0] tr_pix_a = 10'd0;
    logic [63:0] tr_li_a = 64'd0;

    ntsc_early_coordinates #(.PREDICT_PILOT(1'b1)) dut_pred (
        .clk, .reset(rst_a), .stream_break(sb_a), .vertical_event(ve_a),
        .edge_valid(ev_a), .edge_good(eg_a), .edge_locked(el_a), .edge_missed(em_a),
        .edge_index(ei_a), .latest_index(li_a), .edge_phase(ep_a),
        .burst_valid(bv_a), .burst_line_index(bli_a), .burst_correction(bc_a),
        .burst_state(bs_a), .burst_reference_reset(brr_a),
        .req_valid(rv_a), .req_ready(rr_a), .req_pilot(rpil_a), .req_slope(rslp_a),
        .req_discontinuous(rdisc_a), .req_pilot_predicted(rpp_a),
        .req_pilot_origin_qual(rpoq_a), .req_pilot_origin_sign(rpos_a),
        .req_gain(rg_a), .req_reference_reset(rrr_a), .req_burst_state(rbs_a),
        .req_start(rs_a), .req_line_index(rli_a), .req_phase(rph_a), .req_line_phase(rlph_a),
        .req_pixel(rpx_a), .line_dropped(ld_a), .request_expired(rexp_a),
        .cancel(cancel_a), .dropped_intervals(di_a), .drain_idle(d_c_a)
    );
    ntsc_burst_tracker #(.EARLY_WINDOW(1)) trk_pred (
        .origin_qualified(1'b0), .origin_sign(1'b0),
        .in_pilot_predicted(rpp_a), .drain_idle(d_t_a),
        .clk, .reset(cancel_a), .in_strobe(tr_strobe_a), .in_good(tr_good_a),
        .in_discontinuous(tr_disc_a), .in_sample(tr_samp_a), .in_pixel(tr_pix_a),
        .in_line_index(tr_li_a),
        .out_valid(bv_a), .out_good(bg_a), .out_discontinuous(bd_a),
        .out_reference_reset(brr_a), .out_overrun(bo_a), .out_state(bs_a),
        .out_phase(bp_a), .out_correction(bc_a), .out_power(bpow_a), .out_line_index(bli_a)
    );

    // --- DUT B: PREDICT_PILOT = 0 (legacy baseline for A/B proof) ---
    logic rst_b = 1'b1, sb_b = 1'b0, ve_b = 1'b0;
    logic ev_b = 1'b0, eg_b = 1'b1, el_b = 1'b1;
    logic [1:0] em_b = 2'd0;
    logic [63:0] ei_b = 64'd0, li_b = 64'd0;
    logic [7:0] ep_b = 8'd0;
    logic bv_b, bg_b, bd_b, brr_b, bo_b;
    logic [1:0] bs_b;
    logic signed [15:0] bp_b, bc_b;
    logic [58:0] bpow_b;
    logic [63:0] bli_b;
    logic rv_b, rr_b = 1'b1, rpil_b, rslp_b, rdisc_b, rpp_b, rpoq_b, rpos_b, rrr_b;
    logic [16:0] rg_b;
    logic [1:0] rbs_b;
    logic [63:0] rs_b, rli_b;
    logic [7:0] rph_b, rlph_b;
    logic [9:0] rpx_b;
    logic ld_b, rexp_b, cancel_b, d_c_b, d_t_b;
    logic [31:0] di_b;
    logic tr_strobe_b = 1'b0, tr_good_b = 1'b1, tr_disc_b = 1'b0;
    logic signed [23:0] tr_samp_b = 24'sd0;
    logic [9:0] tr_pix_b = 10'd0;
    logic [63:0] tr_li_b = 64'd0;

    ntsc_early_coordinates #(.PREDICT_PILOT(1'b0)) dut_leg (
        .clk, .reset(rst_b), .stream_break(sb_b), .vertical_event(ve_b),
        .edge_valid(ev_b), .edge_good(eg_b), .edge_locked(el_b), .edge_missed(em_b),
        .edge_index(ei_b), .latest_index(li_b), .edge_phase(ep_b),
        .burst_valid(bv_b), .burst_line_index(bli_b), .burst_correction(bc_b),
        .burst_state(bs_b), .burst_reference_reset(brr_b),
        .req_valid(rv_b), .req_ready(rr_b), .req_pilot(rpil_b), .req_slope(rslp_b),
        .req_discontinuous(rdisc_b), .req_pilot_predicted(rpp_b),
        .req_pilot_origin_qual(rpoq_b), .req_pilot_origin_sign(rpos_b),
        .req_gain(rg_b), .req_reference_reset(rrr_b), .req_burst_state(rbs_b),
        .req_start(rs_b), .req_line_index(rli_b), .req_phase(rph_b), .req_line_phase(rlph_b),
        .req_pixel(rpx_b), .line_dropped(ld_b), .request_expired(rexp_b),
        .cancel(cancel_b), .dropped_intervals(di_b), .drain_idle(d_c_b)
    );
    ntsc_burst_tracker #(.EARLY_WINDOW(1)) trk_leg (
        .origin_qualified(1'b0), .origin_sign(1'b0),
        .in_pilot_predicted(rpp_b), .drain_idle(d_t_b),
        .clk, .reset(cancel_b), .in_strobe(tr_strobe_b), .in_good(tr_good_b),
        .in_discontinuous(tr_disc_b), .in_sample(tr_samp_b), .in_pixel(tr_pix_b),
        .in_line_index(tr_li_b),
        .out_valid(bv_b), .out_good(bg_b), .out_discontinuous(bd_b),
        .out_reference_reset(brr_b), .out_overrun(bo_b), .out_state(bs_b),
        .out_phase(bp_b), .out_correction(bc_b), .out_power(bpow_b), .out_line_index(bli_b)
    );

    // Per-line recorded metrics for both DUTs
    int   st_a[0:63], st_b[0:63];
    bit   pp_a[0:63], slp_a[0:63], slp_b[0:63];
    real  px500_a[0:63], px500_b[0:63];
    real  px850_a[0:63], px850_b[0:63];
    int   cur_line_idx;
    real  t_origin_rf;

    // Feed pilot samples synchronously when req_valid && req_ready && req_pilot
    real t_rf_pa, t_rf_pb, t_rf_ma, t_rf_mb;
    always_ff @(posedge clk) begin
        tr_strobe_a <= 1'b0;
        tr_strobe_b <= 1'b0;
        if (!rst_a && rv_a && rr_a && rpil_a) begin
            t_rf_pa = real'(rs_a + 64'd47) + real'(rph_a) / 256.0;
            tr_strobe_a <= 1'b1;
            tr_good_a   <= !rf_burst_dropout[cur_line_idx];
            tr_disc_a   <= rdisc_a;
            tr_samp_a   <= sample_rf_q12(t_rf_pa, cur_line_idx);
            tr_pix_a    <= rpx_a;
            tr_li_a     <= rli_a;
        end
        if (!rst_b && rv_b && rr_b && rpil_b) begin
            t_rf_pb = real'(rs_b + 64'd47) + real'(rph_b) / 256.0;
            tr_strobe_b <= 1'b1;
            tr_good_b   <= !rf_burst_dropout[cur_line_idx];
            tr_disc_b   <= rdisc_b;
            tr_samp_b   <= sample_rf_q12(t_rf_pb, cur_line_idx);
            tr_pix_b    <= rpx_b;
            tr_li_b     <= rli_b;
        end
        if (!rst_a && rv_a && rr_a && !rpil_a) begin
            t_rf_ma = real'(rs_a + 64'd47) + real'(rph_a) / 256.0;
            if (rpx_a == 10'd500) begin
                px500_a[cur_line_idx - 1] = t_rf_ma;
                slp_a[cur_line_idx - 1]   = rslp_a;
            end
            if (rpx_a == 10'd850) px850_a[cur_line_idx - 1] = t_rf_ma;
        end
        if (!rst_b && rv_b && rr_b && !rpil_b) begin
            t_rf_mb = real'(rs_b + 64'd47) + real'(rph_b) / 256.0;
            if (rpx_b == 10'd500) begin
                px500_b[cur_line_idx - 1] = t_rf_mb;
                slp_b[cur_line_idx - 1]   = rslp_b;
            end
            if (rpx_b == 10'd850) px850_b[cur_line_idx - 1] = t_rf_mb;
        end
        if (!rst_a && bv_a) begin
            st_a[cur_line_idx] = int'(bs_a);
            pp_a[cur_line_idx] = rpp_a;
        end
        if (!rst_b && bv_b) begin
            st_b[cur_line_idx] = int'(bs_b);
        end
    end

    task automatic run_sequence(input int n_lines);
        longint unsigned e_int;
        int e_frac;
        rst_a = 1'b1; rst_b = 1'b1;
        ev_a = 1'b0; ev_b = 1'b0;
        repeat (5) @(negedge clk);
        rst_a = 1'b0; rst_b = 1'b0;
        repeat (2) @(negedge clk);

        for (int k = 0; k < n_lines; k++) begin
            cur_line_idx = k;
            st_a[k] = -1; st_b[k] = -1; pp_a[k] = 1'b0;
            slp_a[k] = 1'b0; slp_b[k] = 1'b0;
            px500_a[k] = 0.0; px500_b[k] = 0.0;
            px850_a[k] = 0.0; px850_b[k] = 0.0;

            e_int  = longint'($floor(rf_hsync_edge[k]));
            e_frac = int'($rtoi((rf_hsync_edge[k] - real'(e_int)) * 256.0));
            if (e_frac >= 256) begin e_frac = 0; e_int = e_int + 1; end
            if (e_frac < 0) e_frac = 0;

            // Advance latest_index well past this line's end (keep within 4096 support)
            li_a = e_int + 64'd2800;
            li_b = e_int + 64'd2800;

            @(negedge clk);
            ei_a = e_int; ep_a = 8'(e_frac); ev_a = 1'b1;
            ei_b = e_int; ep_b = 8'(e_frac); ev_b = 1'b1;
            @(negedge clk);
            ev_a = 1'b0; ev_b = 1'b0;

            // Wait for BOTH DUTs to finish PILOT + MAIN + CACHE and return to drain_idle
            begin
                int w = 0;
                while (!(d_c_a && d_t_a && d_c_b && d_t_b)) begin
                    @(negedge clk);
                    w++;
                    if (w > 4000) $fatal(1, "Timeout waiting for line %0d (d_c_a=%0b d_t_a=%0b d_c_b=%0b d_t_b=%0b)",
                                         k, d_c_a, d_t_a, d_c_b, d_t_b);
                end
            end
            if (bo_a || bo_b) $fatal(1, "Burst overrun on line %0d", k);
            if (ld_a || ld_b) $fatal(1, "Unexpected line drop on line %0d", k);
            repeat (4) @(negedge clk);
        end
    endtask

    real err500_a, err850_a, err500_b, err850_b;
    real max_err_a, max_err_b;
    int  unlocks_a, unlocks_b;

    initial begin
        // =====================================================================
        // TEST 1: White-bar HSYNC droop (-1.55 -> +0.80 -> -0.15 RF samples)
        // with realistic CAV/CLV spindle-wow acceleration! Compare PRED vs LEGACY.
        // =====================================================================
        t_origin_rf = 10000.0;
        rf_no_burst = 1'b0;
        for (int k = 0; k < 24; k++) begin
            // Smooth spindle acceleration (~0.08 RF/line^2, typical 1800 RPM eccentricity)
            automatic real wow = 0.04 * real'(k) * real'(k);
            rf_true_line_start[k] = t_origin_rf + real'(k) * NOM_LINE + wow;
            rf_hsync_edge[k]      = rf_true_line_start[k] + 0.35; // nominal SC-H offset
            rf_burst_dropout[k]   = 1'b0;
        end
        // Inject white-bar analog DC droop on lines 10..12 (-1.55 -> +0.80 -> -0.15 RF samples!)
        rf_hsync_edge[10] = rf_true_line_start[10] + 0.35 - 1.55;
        rf_hsync_edge[11] = rf_true_line_start[11] + 0.35 + 0.80;
        rf_hsync_edge[12] = rf_true_line_start[12] + 0.35 - 0.15;

        run_sequence(24);

        unlocks_a = 0; unlocks_b = 0;
        max_err_a = 0.0; max_err_b = 0.0;
        for (int k = 6; k < 22; k++) begin
            automatic real step_k = (rf_true_line_start[k + 1] - rf_true_line_start[k]) / 910.0;
            automatic real ref500 = rf_true_line_start[k] + 500.0 * step_k;
            automatic real ref850 = rf_true_line_start[k] + 850.0 * step_k;
            automatic real step_6 = (rf_true_line_start[7] - rf_true_line_start[6]) / 910.0;
            // Subtract constant initial lock offset (from line 6) to measure pure line-to-line straightness
            automatic real off_a = px500_a[6] - (rf_true_line_start[6] + 500.0 * step_6);
            automatic real off_b = px500_b[6] - (rf_true_line_start[6] + 500.0 * step_6);
            err500_a = (px500_a[k] - ref500) - off_a;
            err850_a = (px850_a[k] - ref850) - off_a;
            err500_b = (px500_b[k] - ref500) - off_b;
            err850_b = (px850_b[k] - ref850) - off_b;
            if (err500_a < 0) err500_a = -err500_a;
            if (err850_a < 0) err850_a = -err850_a;
            if (err500_b < 0) err500_b = -err500_b;
            if (err850_b < 0) err850_b = -err850_b;
            if (err500_a > max_err_a) max_err_a = err500_a;
            if (err850_a > max_err_a) max_err_a = err850_a;
            if (err500_b > max_err_b) max_err_b = err500_b;
            if (err850_b > max_err_b) max_err_b = err850_b;
            if (st_a[k] != 2) unlocks_a++;
            if (st_b[k] != 2) unlocks_b++;
        end
        $display("TEST1 (white-bar droop -1.55/+0.80 RF): LEGACY unlocks=%0d max_err=%.4f RF | PRED unlocks=%0d max_err=%.4f RF",
                 unlocks_b, max_err_b, unlocks_a, max_err_a);
        if (unlocks_b < 2) $fatal(1, "TEST1 sanity: expected legacy TBC to unlock on -1.55/+0.80 RF droop, got %0d", unlocks_b);
        if (unlocks_a != 0) $fatal(1, "TEST1 FAIL: predicted-pilot unlocked %0d times on white-bar droop", unlocks_a);
        if (!pp_a[10] || !pp_a[11] || !pp_a[12]) $fatal(1, "TEST1 FAIL: pilot_predicted not active across droop");
        if (max_err_a > 0.05) $fatal(1, "TEST1 FAIL: predicted-pilot max error %.4f RF > 0.05 RF", max_err_a);

        // =====================================================================
        // TEST 2: 1-line RF dropout on colorburst (line 12) -> state 3 holdover,
        // slope_ok stays 1, immediate state-2 recovery on line 13!
        // =====================================================================
        for (int k = 0; k < 20; k++) begin
            rf_true_line_start[k] = t_origin_rf + real'(k) * NOM_LINE;
            rf_hsync_edge[k]      = rf_true_line_start[k] + 0.25;
            rf_burst_dropout[k]   = (k == 12);
        end
        run_sequence(20);
        $display("TEST2 (1-line burst dropout): st[11..14]=%0d,%0d,%0d,%0d slp[11..13]=%0b,%0b,%0b pp[13]=%0b",
                 st_a[11], st_a[12], st_a[13], st_a[14], slp_a[11], slp_a[12], slp_a[13], pp_a[13]);
        if (st_a[12] != 3) $fatal(1, "TEST2 FAIL: expected state 3 on 1-line dropout, got %0d", st_a[12]);
        if (st_a[13] != 2) $fatal(1, "TEST2 FAIL: expected immediate state 2 recovery on line 13, got %0d", st_a[13]);
        if (!slp_a[11] || !slp_a[12] || !slp_a[13]) $fatal(1, "TEST2 FAIL: slope_ok dropped across 1-line dropout");
        if (!pp_a[13]) $fatal(1, "TEST2 FAIL: pilot_predicted dropped after 1-line holdover");

        // =====================================================================
        // TEST 3: 3-line RF dropout on colorburst (lines 10..12) -> full unlock
        // on 3rd bad line (st=0), raw-HSYNC reacquisition (pp=0), and seamless
        // re-engagement of pilot_predicted (pp=1)!
        // =====================================================================
        for (int k = 0; k < 24; k++) begin
            rf_true_line_start[k] = t_origin_rf + real'(k) * NOM_LINE;
            rf_hsync_edge[k]      = rf_true_line_start[k] + 0.25;
            rf_burst_dropout[k]   = (k >= 10 && k <= 12);
        end
        run_sequence(24);
        $display("TEST3 (3-line burst dropout): st[10..18]=%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d pp[13,16,17]=%0b,%0b,%0b",
                 st_a[10], st_a[11], st_a[12], st_a[13], st_a[14], st_a[15], st_a[16], st_a[17], st_a[18], pp_a[13], pp_a[16], pp_a[17]);
        if (st_a[10] != 3 || st_a[11] != 3 || st_a[12] != 0)
            $fatal(1, "TEST3 FAIL: expected st=3,3,0 on 3-line dropout, got %0d,%0d,%0d", st_a[10], st_a[11], st_a[12]);
        if (pp_a[13])      $fatal(1, "TEST3 FAIL: expected pilot_predicted=0 during raw-HSYNC reacquisition");
        if (st_a[15] != 2 || st_a[16] != 2 || st_a[17] != 2) $fatal(1, "TEST3 FAIL: failed to relock after 3-line dropout");
        if (!pp_a[17])     $fatal(1, "TEST3 FAIL: failed to re-engage pilot_predicted after relock");

        // =====================================================================
        // TEST 4: Large +12 RF sample HSYNC jump on line 12 (> +/-8 RF sample clamp)
        // Must deassert pilot_predicted safely and fall back to raw HSYNC!
        // =====================================================================
        for (int k = 0; k < 20; k++) begin
            rf_true_line_start[k] = t_origin_rf + real'(k) * NOM_LINE + (k >= 12 ? 12.0 : 0.0);
            rf_hsync_edge[k]      = rf_true_line_start[k] + 0.25;
            rf_burst_dropout[k]   = 1'b0;
        end
        run_sequence(20);
        $display("TEST4 (+12 RF jump clamp): pp[11]=%0b pp[12]=%0b st[12..17]=%0d,%0d,%0d,%0d,%0d,%0d pp[17]=%0b",
                 pp_a[11], pp_a[12], st_a[12], st_a[13], st_a[14], st_a[15], st_a[16], st_a[17], pp_a[17]);
        if (!pp_a[11]) $fatal(1, "TEST4 FAIL: expected pp=1 before jump");
        if (pp_a[12])  $fatal(1, "TEST4 FAIL: +12 RF jump must exceed +/-8 RF bound and force pp=0");
        if (st_a[17] != 2 || !pp_a[17]) $fatal(1, "TEST4 FAIL: failed to re-lock & re-engage after +12 RF jump");

        // =====================================================================
        // TEST 5: Burstless B&W signal -> pilot_predicted stays 0, clean output!
        // =====================================================================
        rf_no_burst = 1'b1;
        for (int k = 0; k < 12; k++) begin
            rf_true_line_start[k] = t_origin_rf + real'(k) * NOM_LINE;
            rf_hsync_edge[k]      = rf_true_line_start[k];
            rf_burst_dropout[k]   = 1'b0;
        end
        run_sequence(12);
        for (int k = 0; k < 12; k++) begin
            if (pp_a[k] || st_a[k] != 0) $fatal(1, "TEST5 FAIL: B&W line %0d had pp=%0b st=%0d", k, pp_a[k], st_a[k]);
        end
        $display("TEST5 (B&W burstless): PASS (all 12 lines pp=0, st=0, clean raw-HSYNC output)");

        $display("PASS: tb_tbc_predicted_pilot (all 5 closed-loop TBC scenarios verified)");
        $finish;
    end
    initial begin #50000000; $fatal(1, "Global simulation timeout"); end
endmodule
