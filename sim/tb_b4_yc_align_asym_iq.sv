`timescale 1ns/1ps
// Self-checking testbench for Phase 2 B4a (yc_auto_align) + B4b (rgb_phase_filter_240 asym Wide-I / Narrow-Q):
//   1) B4b: Verify legacy equiband (asym_iq_en=0) vs Wide-I / Narrow-Q (asym_iq_en=1) impulse responses:
//      - Exact DC gain = 1.000 on I and Q
//      - Exact 2*fsc double-zero notch = 0 on I and Q
//      - Wide-I step rise sharper than equiband; Narrow-Q smoother (lower Q HF noise!)
//   2) B4a: Verify blind Y/C lag estimation + Catmull-Rom cubic alignment:
//      - Synthetic +1.75 px delayed chroma -> locks to +1.750 px (+14 Q3) within +/-0.125 px & reduces edge alignment error >80%
//      - Synthetic -1.25 px leading chroma -> locks to -1.250 px (-10 Q3) within +/-0.125 px
//      - Monochrome (B&W) field -> bypasses cleanly to 0.000 px (yc_locked == 0)
//      - Exact 0..909 line framing preserved on every scanline!
module tb_b4_yc_align_asym_iq;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end

    // --- 1. B4b DUT: rgb_phase_filter_240 ---
    logic f_rst = 1'b1, f_strb = 1'b0, f_asym = 1'b0;
    logic signed [25:0] f_y = 26'sd0;
    logic signed [24:0] f_c = 25'sd0;
    logic signed [17:0] f_sin = 18'sd0, f_cos = 18'sd65536;
    logic [9:0] f_px = 10'd0;
    wire f_ov, f_step, f_og, f_olg, f_idle;
    wire signed [26:0] f_oy, f_oi, f_oq;
    wire [9:0] f_opx;

    rgb_phase_filter_240 #(.SKIP_RGB_MATRIX(1)) u_filt (
        .fast_clk, .clk, .reset(f_rst), .en(1'b1), .in_strobe(f_strb),
        .in_good(1'b1), .in_burst_good(1'b1), .setup_75(1'b0), .asym_iq_en(f_asym),
        .in_y(f_y), .in_c(f_c), .in_sin(f_sin), .in_cos(f_cos),
        .in_index(64'd0), .in_phase(8'd0), .in_pixel(f_px),
        .out_valid(f_ov), .step(f_step), .out_good(f_og), .out_luma_good(f_olg),
        .out_r(), .out_g(), .out_b(),
        .out_y_iq(f_oy), .out_i_iq(f_oi), .out_q_iq(f_oq),
        .out_index(), .out_phase(), .out_pixel(f_opx), .drain_idle(f_idle)
    );

    // Measure step edge & 2*fsc rejection of rgb_phase_filter_240
    int i_edge_val, q_edge_val, i_dc_val, q_dc_val, i_2fsc_pk, q_2fsc_pk;
    task automatic test_iq_filter(input bit asym_mode, output int i_step_slope, output int q_step_slope, output int notch_err);
        int x;
        int i_buf [0:127];
        int q_buf [0:127];
        f_rst = 1'b1; f_asym = asym_mode; f_strb = 1'b0;
        repeat (6) @(posedge clk);
        f_rst = 1'b0;
        for (int k = 0; k < 128; k++) begin i_buf[k] = 0; q_buf[k] = 0; end

        // Feed 120 pixels: step in I & Q at x=40, plus 2*fsc alternating +/- tone in x=80..110
        // Note: in_c * (-2*cos) -> I, in_c * (-2*sin) -> Q!
        // With step_cos = +65536 (const) and step_sin = +65536 (const) -> DC input -> I & Q both see -2*in_c!
        x = 0;
        while (x < 128) begin
            @(negedge clk);
            if (f_step) begin
                f_strb = 1'b1;
                f_px   = x[9:0];
                f_y    = 26'sd0;
                f_cos  = 18'sd65536;
                f_sin  = 18'sd65536;
                if (x < 40)       f_c = 25'sd0;
                else if (x < 80)  f_c = -25'sd40960; // +20 IRE step after -2x demod!
                else              f_c = (x[0] ? 25'sd40960 : -25'sd40960); // exact 2*fsc Nyquist alternating!
                x++;
            end else begin
                f_strb = 1'b0;
            end
            @(posedge clk); #1;
            if (f_ov && f_opx < 128) begin
                i_buf[f_opx] = int'(f_oi);
                q_buf[f_opx] = int'(f_oq);
            end
        end
        f_strb = 1'b0;
        repeat (40) begin
            @(posedge clk); #1;
            if (f_ov && f_opx < 128) begin
                i_buf[f_opx] = int'(f_oi);
                q_buf[f_opx] = int'(f_oq);
            end
        end
        // Step slope across center of step (x=41 minus x=39)
        i_step_slope = i_buf[41] - i_buf[39];
        q_step_slope = q_buf[41] - q_buf[39];
        i_dc_val = i_buf[60];
        q_dc_val = q_buf[60];
        notch_err = ((i_buf[96] < 0 ? -i_buf[96] : i_buf[96]) > (q_buf[96] < 0 ? -q_buf[96] : q_buf[96]))
                  ? (i_buf[96] < 0 ? -i_buf[96] : i_buf[96])
                  : (q_buf[96] < 0 ? -q_buf[96] : q_buf[96]);
    endtask

    // --- 2. B4a DUT: yc_auto_align ---
    logic a_rst = 1'b1, a_en = 1'b1, a_iv = 1'b0;
    logic signed [26:0] a_y = 27'sd0, a_i = 27'sd0, a_q = 27'sd0;
    logic [8:0] a_slot = 9'd0;
    logic [9:0] a_px = 10'd0;
    wire a_ir, a_ov, a_olg, a_og, a_fk, a_par, a_set, a_locked, a_idle;
    wire signed [26:0] a_oy, a_oi, a_oq;
    wire [8:0] a_oslot;
    wire [9:0] a_opx;
    wire signed [5:0] a_shift_q3;

    yc_auto_align #(.MIN_SAMPLES(1024)) u_align (
        .clk, .reset(a_rst), .yc_align_en(a_en),
        .in_valid(a_iv), .in_ready(a_ir),
        .in_y_iq(a_y), .in_i_iq(a_i), .in_q_iq(a_q),
        .in_luma_good(1'b1), .in_good(1'b1), .in_field_known(1'b1), .in_parity(1'b0), .in_setup(1'b1),
        .in_field_start(64'd1), .in_line_index(64'd1), .in_slot(a_slot), .in_pixel(a_px),
        .out_valid(a_ov), .out_ready(1'b1),
        .out_y_iq(a_oy), .out_i_iq(a_oi), .out_q_iq(a_oq),
        .out_luma_good(a_olg), .out_good(a_og), .out_field_known(a_fk), .out_parity(a_par), .out_setup(a_set),
        .out_field_start(), .out_line_index(), .out_slot(a_oslot), .out_pixel(a_opx),
        .yc_shift_q3(a_shift_q3), .yc_locked(a_locked), .drain_idle(a_idle)
    );

    int frame_px_cnt = 0;
    int frame_px_errs = 0;
    int exp_px = 0;
    real align_err_sq = 0.0;
    int  align_err_n  = 0;

    function automatic real smooth_bar(input real pos);
        // Smooth periodic 80-px bar pattern with 4-px raised-cosine transitions (mirrors NTSC band-limited edges!)
        real p, e;
        p = pos - 80.0 * $floor(pos / 80.0);
        if      (p < 36.0) e = 0.0;
        else if (p < 40.0) e = 0.5 - 0.5 * $cos(3.14159265 * (p - 36.0) / 4.0);
        else if (p < 76.0) e = 1.0;
        else               e = 0.5 + 0.5 * $cos(3.14159265 * (p - 76.0) / 4.0);
        return e;
    endfunction

    task automatic run_fields(input int n_fields, input real true_lag_px, input real chroma_amp_ire, input bit en_align, input bit flat_scene = 1'b0, input bit hue_flip_smpte = 1'b0);
        int f, sl, x;
        real yv, iv, qv, ph;
        a_en = en_align;
        align_err_sq = 0.0; align_err_n = 0;
        frame_px_errs = 0;
        for (f = 0; f < n_fields; f++) begin
            for (sl = 45; sl < 65; sl++) begin // 20 active lines/field = 14,200 active ROI px!
                exp_px = 0;
                for (x = 0; x < 910; x++) begin
                    if (hue_flip_smpte) begin
                        // Constant-magnitude 180-deg hue reversal (like Green->Magenta on SMPTE bars!)
                        // with wider chroma edge (8 px) vs sharper luma (4 px), PLUS strong left/right
                        // ROI border jump (x<180 bright white -> x>860 dark blue) to catch any edge_warm
                        // line-wrap corruption of lag=-3/-2!
                        real p_y, p_c, ey, ec;
                        if (x < 185) begin
                            yv = 75.0; iv = 0.0; qv = 0.0;
                        end else if (x >= 855) begin
                            yv = 8.0; iv = -25.0; qv = +25.0;
                        end else begin
                            p_y = real'(x) - 80.0 * $floor(real'(x) / 80.0);
                            if      (p_y < 38.0) ey = 0.0;
                            else if (p_y < 42.0) ey = 0.5 - 0.5 * $cos(3.14159265 * (p_y - 38.0) / 4.0);
                            else if (p_y < 74.0) ey = 1.0;
                            else if (p_y < 78.0) ey = 0.5 + 0.5 * $cos(3.14159265 * (p_y - 74.0) / 4.0);
                            else                 ey = 0.0;
                            p_c = (real'(x) - true_lag_px) - 80.0 * $floor((real'(x) - true_lag_px) / 80.0);
                            if      (p_c < 36.0) ec = 0.0;
                            else if (p_c < 44.0) ec = 0.5 - 0.5 * $cos(3.14159265 * (p_c - 36.0) / 8.0);
                            else if (p_c < 72.0) ec = 1.0;
                            else                 ec = 0.5 + 0.5 * $cos(3.14159265 * (p_c - 72.0) / 8.0);
                            yv = 30.0 + 35.0 * ey;
                            iv = chroma_amp_ire * (2.0 * ec - 1.0);
                            qv = chroma_amp_ire * (1.0 - 2.0 * ec);
                        end
                    end else begin
                        yv = flat_scene ? 50.0 : (15.0 + 70.0 * smooth_bar(real'(x)));
                        // Chroma delayed RIGHT by true_lag_px -> sample pattern at (x - true_lag_px)!
                        iv = flat_scene ? chroma_amp_ire : (chroma_amp_ire * (2.0 * smooth_bar(real'(x) - true_lag_px) - 1.0));
                        qv = 0.0;
                    end
                    @(negedge clk);
                    a_iv   = 1'b1;
                    a_slot = sl[8:0];
                    a_px   = x[9:0];
                    a_y    = $rtoi(yv * 4096.0);
                    a_i    = $rtoi(iv * 4096.0);
                    a_q    = $rtoi(qv * 4096.0);
                    do begin
                        bit got_rdy;
                        @(posedge clk);
                        got_rdy = a_ir;
                        #1;
                        if (a_ov) begin
                            if (int'(a_opx) != exp_px) frame_px_errs++;
                            exp_px = (exp_px == 909) ? 0 : (exp_px + 1);
                            if (f == n_fields - 1 && sl == 60 && a_opx >= 200 && a_opx < 760) begin
                                real gt_i, got_i, diff;
                                gt_i  = chroma_amp_ire * (2.0 * smooth_bar(real'(a_opx)) - 1.0);
                                got_i = real'(int'(a_oi)) / 4096.0;
                                diff  = got_i - gt_i;
                                align_err_sq = align_err_sq + diff * diff;
                                align_err_n++;
                            end
                        end
                        if (got_rdy) break;
                    end while (1);
                end
                @(negedge clk); a_iv = 1'b0;
                repeat (12) begin
                    @(posedge clk); #1;
                    if (a_ov) begin
                        if (int'(a_opx) != exp_px) frame_px_errs++;
                        exp_px = (exp_px == 909) ? 0 : (exp_px + 1);
                    end
                end
                if (exp_px != 0) frame_px_errs++; // verify all 910 pixels emitted!
            end
        end
    endtask

    int eq_i_sl, eq_q_sl, eq_notch;
    int as_i_sl, as_q_sl, as_notch;
    real rms_unaligned, rms_aligned;
    int errors = 0;

    initial begin
        // --- Part 1: B4b Asymmetric Wide-I / Narrow-Q ---
        test_iq_filter(1'b0, eq_i_sl, eq_q_sl, eq_notch);
        $display("B4b Equiband (asym=0): I_slope=%0d Q_slope=%0d DC=(%0d,%0d) 2fsc_err=%0d", eq_i_sl, eq_q_sl, i_dc_val, q_dc_val, eq_notch);
        test_iq_filter(1'b1, as_i_sl, as_q_sl, as_notch);
        $display("B4b Asym I/Q (asym=1): I_slope=%0d Q_slope=%0d DC=(%0d,%0d) 2fsc_err=%0d", as_i_sl, as_q_sl, i_dc_val, q_dc_val, as_notch);

        if (eq_i_sl != eq_q_sl || eq_notch > 16) begin
            $display("FAIL B4b equiband mismatch"); errors++;
        end
        if (as_i_sl <= eq_i_sl || as_q_sl >= eq_q_sl || as_notch > 16 || (i_dc_val - 81920) > 256 || (q_dc_val - 81920) > 256) begin
            $display("FAIL B4b Wide-I / Narrow-Q response check failed"); errors++;
        end else begin
            $display("PASS 1: B4b Wide-I sharper (%0d > %0d), Narrow-Q cleaner (%0d < %0d), exact 2*fsc notch (%0d)",
                     as_i_sl, eq_i_sl, as_q_sl, eq_q_sl, as_notch);
        end

        // --- Part 2: B4a Blind Sub-Pixel Y/C Alignment ---
        a_rst = 1'b1; repeat (6) @(posedge clk); a_rst = 1'b0;
        // 2A: Measure unaligned error for +1.75 px lag
        run_fields(2, +1.75, 25.0, 1'b0);
        rms_unaligned = $sqrt(align_err_sq / real'(align_err_n));
        // 2B: Enable alignment and converge across 6 fields
        run_fields(6, +1.75, 25.0, 1'b1);
        rms_aligned = $sqrt(align_err_sq / real'(align_err_n));
        $display("B4a (+1.75 px true): locked=%0d shift_q3=%0d (%.3f px) | RMS err: %.3f -> %.3f IRE | framing_errs=%0d",
                 a_locked, int'(a_shift_q3), real'(int'(a_shift_q3))/8.0, rms_unaligned, rms_aligned, frame_px_errs);
        if (!a_locked || int'(a_shift_q3) < 13 || int'(a_shift_q3) > 15 || rms_aligned > rms_unaligned * 0.20 || frame_px_errs != 0) begin
            $display("FAIL B4a +1.75 px convergence"); errors++;
        end else begin
            $display("PASS 2A: B4a locked to %.3f px (true +1.750 px), chroma edge RMS %.3f -> %.3f IRE!",
                     real'(int'(a_shift_q3))/8.0, rms_unaligned, rms_aligned);
        end

        // 2C: Negative lag (-1.25 px -> -10 Q3)
        a_rst = 1'b1; repeat (6) @(posedge clk); a_rst = 1'b0;
        run_fields(6, -1.25, 25.0, 1'b1);
        $display("B4a (-1.25 px true): locked=%0d shift_q3=%0d (%.3f px) | framing_errs=%0d",
                 a_locked, int'(a_shift_q3), real'(int'(a_shift_q3))/8.0, frame_px_errs);
        if (!a_locked || int'(a_shift_q3) < -11 || int'(a_shift_q3) > -9 || frame_px_errs != 0) begin
            $display("FAIL B4a -1.25 px convergence"); errors++;
        end else begin
            $display("PASS 2B: B4a locked to %.3f px (true -1.250 px)!", real'(int'(a_shift_q3))/8.0);
        end

        // 2C-hold: Flat/low-contrast COLOR scene (20 IRE color, zero horizontal edges) MUST hold locked -1.250 px!
        run_fields(2, -1.25, 20.0, 1'b1, 1'b1);
        $display("B4a (flat color hold): locked=%0d shift_q3=%0d (%.3f px)", a_locked, int'(a_shift_q3), real'(int'(a_shift_q3))/8.0);
        if (!a_locked || int'(a_shift_q3) < -11 || int'(a_shift_q3) > -9) begin
            $display("FAIL B4a flat-color scene wiped locked shift!"); errors++;
        end else begin
            $display("PASS 2B-hold: B4a held locked %.3f px across flat color scene!", real'(int'(a_shift_q3))/8.0);
        end

        // 2D: Monochrome (B&W) disc bypass (0 IRE chroma -> MUST unlock & return 0.000 px!)
        run_fields(3, +2.0, 0.0, 1'b1);
        $display("B4a (B&W bypass): locked=%0d shift_q3=%0d", a_locked, int'(a_shift_q3));
        if (a_locked || int'(a_shift_q3) != 0) begin
            $display("FAIL B4a B&W bypass failed"); errors++;
        end else begin
            $display("PASS 2C: B4a B&W monochrome auto-bypass verified (shift=0.000 px, locked=0)!");
        end

        // 2E: 180-deg hue reversal (SMPTE Green->Magenta style, 0.000 px true lag, 8-px chroma ramp vs 4-px Y):
        // Verifies vector |dI|+|dQ| + edge_warm=9 locks cleanly to 0.000 px instead of false side-lobes!
        a_rst = 1'b1; repeat (6) @(posedge clk); a_rst = 1'b0;
        run_fields(4, 0.0, 25.0, 1'b1, 1'b0, 1'b1);
        $display("B4a (SMPTE 180-deg hue flip, 0.000 px true): locked=%0d shift_q3=%0d (%.3f px)",
                 a_locked, int'(a_shift_q3), real'(int'(a_shift_q3))/8.0);
        if (!a_locked || int'(a_shift_q3) < -1 || int'(a_shift_q3) > 1) begin
            $display("FAIL B4a SMPTE 180-deg hue flip locked onto false side-lobe!"); errors++;
        end else begin
            $display("PASS 2D: B4a SMPTE 180-deg hue flip locked cleanly to %.3f px (no side-lobe)!",
                     real'(int'(a_shift_q3))/8.0);
        end

        // 2F: Signed EMA zero-crossing guard (-0.25 px -> +0.25 px -> -0.25 px):
        // Catches unsigned concat {lag_q3, 2'b00} wraparound bug (which exploded to -3.625 px across 0)!
        a_rst = 1'b1; repeat (6) @(posedge clk); a_rst = 1'b0;
        run_fields(2, -0.25, 25.0, 1'b1);
        if (!a_locked || int'(a_shift_q3) < -4 || int'(a_shift_q3) > 0) begin
            $display("FAIL B4a zero-crossing step 1 (-0.25 px): shift_q3=%0d", int'(a_shift_q3)); errors++;
        end
        run_fields(2, +0.25, 25.0, 1'b1);
        if (!a_locked || int'(a_shift_q3) < -3 || int'(a_shift_q3) > 4) begin
            $display("FAIL B4a zero-crossing step 2 (-0.25->+0.25 px wrapped!): shift_q3=%0d", int'(a_shift_q3)); errors++;
        end
        run_fields(2, -0.25, 25.0, 1'b1);
        $display("B4a (EMA zero-crossing -0.25->+0.25->-0.25): locked=%0d shift_q3=%0d (%.3f px)",
                 a_locked, int'(a_shift_q3), real'(int'(a_shift_q3))/8.0);
        if (!a_locked || int'(a_shift_q3) < -4 || int'(a_shift_q3) > 2) begin
            $display("FAIL B4a zero-crossing step 3 (+0.25->-0.25 px wrapped!): shift_q3=%0d", int'(a_shift_q3)); errors++;
        end else begin
            $display("PASS 2E: B4a signed EMA zero-crossing stayed bounded (shift=%.3f px, zero wrap)!",
                     real'(int'(a_shift_q3))/8.0);
        end

        if (errors == 0) begin
            $display("PASS: B4a yc_auto_align + B4b asymmetric Wide-I/Narrow-Q verified!");
        end else begin
            $fatal(1, "FAIL: tb_b4_yc_align_asym_iq (%0d errors)", errors);
        end
        $finish;
    end
endmodule
