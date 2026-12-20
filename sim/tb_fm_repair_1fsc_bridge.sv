`timescale 1ns/1ps
module tb_fm_repair_1fsc_bridge;
    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic reset, finish;
    logic in_valid, in_ready;
    logic signed [23:0] in_sample;
    logic in_good, in_freq_ok, in_supported;
    logic [17:0] in_power;
    logic [63:0] in_index;

    logic out_valid, out_ready;
    logic signed [23:0] out_sample;
    logic out_good, out_original_good, out_repaired;
    logic [63:0] out_index;
    logic discontinuity;
    logic [31:0] repaired_intervals, rejected_intervals;
    logic drained;

    fm_repair_1fsc_bridge dut (
        .clk, .reset, .finish,
        .in_valid, .in_ready, .in_sample, .in_good, .in_freq_ok, .in_supported,
        .in_power, .in_index,
        .out_valid, .out_ready, .out_sample, .out_good, .out_original_good, .out_repaired,
        .out_index, .discontinuity, .repaired_intervals, .rejected_intervals, .drained
    );

    localparam real PI = 3.141592653589793;
    localparam real FSC_PERIOD = 40.0 / 3.5795454545; // 11.174603 RF samples

    function automatic logic signed [23:0] chroma_sine(input int n, input real dc_ire, input real amp_ire);
        real val;
        val = dc_ire + amp_ire * $sin(2.0 * PI * real'(n) / FSC_PERIOD);
        return $rtoi(val * 4096.0);
    endfunction

    // Output capture buffers
    logic signed [23:0] cap_sample [0:4095];
    logic               cap_rep    [0:4095];
    logic        [63:0] cap_idx    [0:4095];
    int                 cap_n;
    logic               bp_enable;
    int                 bp_lfsr;

    always_ff @(posedge clk) begin
        if (reset) begin
            cap_n <= 0;
            out_ready <= 1'b1;
            bp_lfsr <= 32'h12345679;
        end else begin
            if (bp_enable) begin
                bp_lfsr <= {bp_lfsr[30:0], bp_lfsr[31] ^ bp_lfsr[21] ^ bp_lfsr[1] ^ bp_lfsr[0]};
                out_ready <= (bp_lfsr[1:0] != 2'b00); // 75% ready with frequent stalls
            end else begin
                out_ready <= 1'b1;
            end
            if (out_valid && out_ready) begin
                if (cap_n < 4096) begin
                    cap_sample[cap_n] <= out_sample;
                    cap_rep[cap_n]    <= out_repaired;
                    cap_idx[cap_n]    <= out_index;
                    cap_n <= cap_n + 1;
                end
            end
        end
    end

    task automatic do_reset(input logic enable_bp);
        begin
            reset = 1'b1;
            finish = 1'b0;
            in_valid = 1'b0;
            in_sample = 24'sd0;
            in_good = 1'b1;
            in_freq_ok = 1'b1;
            in_supported = 1'b1;
            in_power = 18'd4000;
            in_index = 64'd0;
            bp_enable = enable_bp;
            repeat (4) @(posedge clk);
            @(negedge clk);
            reset = 1'b0;
            @(posedge clk);
        end
    endtask

    task automatic send_sample(
        input logic [63:0] idx,
        input logic signed [23:0] smp,
        input logic [17:0] pwr,
        input logic gd,
        input logic fq,
        input logic sup
    );
        begin
            @(negedge clk);
            in_valid = 1'b1;
            in_index = idx;
            in_sample = smp;
            in_power = pwr;
            in_good = gd;
            in_freq_ok = fq;
            in_supported = sup;
            @(posedge clk);
            while (!in_ready) @(posedge clk);
            @(negedge clk);
            in_valid = 1'b0;
        end
    endtask

    task automatic drain_all();
        int guard_c;
        begin
            @(negedge clk);
            in_valid = 1'b0;
            finish = 1'b1;
            guard_c = 0;
            while (!drained && guard_c < 8000) begin
                @(posedge clk);
                guard_c = guard_c + 1;
            end
            if (!drained) $fatal(1, "FAIL: drain_all timed out! cap_n=%0d", cap_n);
            @(negedge clk);
            finish = 1'b0;
            @(posedge clk);
        end
    endtask

    int n, rep_cnt;
    real err_ire, max_err;
    logic signed [23:0] ref_val;
    logic [17:0] pwr_v;
    logic signed [23:0] smp_v;

    initial begin
        // ---------------------------------------------------------------------
        // Test 1: Clean chroma + sharp 0->100 IRE step + OTF bright highlight (backpressured!)
        // ---------------------------------------------------------------------
        do_reset(1'b1);
        for (n = 0; n < 700; n = n + 1) begin
            if (n < 350) begin
                smp_v = chroma_sine(n, 40.0, 30.0);
                pwr_v = 18'd4000;
            end else if (n < 500) begin
                // Sharp step to bright 95 IRE white highlight with 52% OTF power roll-off
                smp_v = 24'sd95 * 24'sd4096;
                pwr_v = 18'd2100;
            end else begin
                smp_v = chroma_sine(n, 30.0, 25.0);
                pwr_v = 18'd4000;
            end
            send_sample(64'd100 + n, smp_v, pwr_v, 1'b1, 1'b1, 1'b1);
        end
        drain_all();
        if (cap_n != 700) $fatal(1, "FAIL T1: expected 700 outputs, got %0d", cap_n);
        for (n = 0; n < 700; n = n + 1) begin
            if (cap_idx[n] != 64'd100 + n) $fatal(1, "FAIL T1: idx mismatch at %0d: got %0d", n, cap_idx[n]);
            if (cap_rep[n]) $fatal(1, "FAIL T1: false repair trigger at n=%0d!", n);
            if (n < 350) ref_val = chroma_sine(n, 40.0, 30.0);
            else if (n < 500) ref_val = 24'sd95 * 24'sd4096;
            else ref_val = chroma_sine(n, 30.0, 25.0);
            if (cap_sample[n] !== ref_val) $fatal(1, "FAIL T1: bit-exact passthrough mismatch at n=%0d", n);
        end
        $display("PASS T1: clean passthrough + OTF highlight + backpressure (700/700 bit-exact, 0 false triggers)");

        // ---------------------------------------------------------------------
        // Test 2: 24-sample deep dropout on 3.58 MHz chroma sine (bidirectional 1-fsc)
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 800; n = n + 1) begin
            ref_val = chroma_sine(n, 45.0, 35.0);
            if (n >= 400 && n < 424) begin
                smp_v = (n & 1) ? (24'sd136 * 24'sd4096) : (-24'sd63 * 24'sd4096);
                pwr_v = 18'd200; // 5% power
                send_sample(64'(n), smp_v, pwr_v, 1'b0, 1'b0, 1'b1);
            end else begin
                send_sample(64'(n), ref_val, 18'd4000, 1'b1, 1'b1, 1'b1);
            end
        end
        drain_all();
        if (cap_n != 800) $fatal(1, "FAIL T2: expected 800 outputs, got %0d", cap_n);
        max_err = 0.0;
        rep_cnt = 0;
        for (n = 400; n < 424; n = n + 1) begin
            if (!cap_rep[n]) $fatal(1, "FAIL T2: missed dropout at n=%0d", n);
            rep_cnt = rep_cnt + 1;
            ref_val = chroma_sine(n, 45.0, 35.0);
            err_ire = real'(cap_sample[n] - ref_val) / 4096.0;
            if (err_ire < 0.0) err_ire = -err_ire;
            if (err_ire > max_err) max_err = err_ire;
        end
        if (max_err > 4.0) $fatal(1, "FAIL T2: max_err=%.2f IRE (>4.0 IRE)", max_err);
        $display("PASS T2: 24-sample deep chroma dropout bidir 1-fsc (rep=%0d, max_err=%.2f IRE)", rep_cnt, max_err);

        // ---------------------------------------------------------------------
        // Test 3: 32-sample deep dropout straddling a sharp 10->90 IRE vertical step (causal hold!)
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 800; n = n + 1) begin
            ref_val = (n < 416) ? (24'sd10 * 24'sd4096) : (24'sd90 * 24'sd4096);
            if (n >= 400 && n < 432) begin
                send_sample(64'(n), -24'sd63 * 24'sd4096, 18'd150, 1'b0, 1'b1, 1'b1);
            end else begin
                send_sample(64'(n), ref_val, 18'd4000, 1'b1, 1'b1, 1'b1);
            end
        end
        drain_all();
        // Verify smooth monotonic bidirectional 1/2/3-fsc crossfade across the 32-sample gap
        // (10 IRE -> ~55 IRE mid-gap -> 90 IRE after gap, zero overshoot outside [8..92] IRE!)
        begin
            real v_l, v_m, v_r, v_after, v_cur;
            v_l     = real'(cap_sample[401]) / 4096.0;
            v_m     = real'(cap_sample[420]) / 4096.0;
            v_r     = real'(cap_sample[430]) / 4096.0;
            v_after = real'(cap_sample[440]) / 4096.0;
            for (n = 396; n <= 436; n = n + 1) begin
                v_cur = real'(cap_sample[n]) / 4096.0;
                if (v_cur < 8.0 || v_cur > 92.0)
                    $fatal(1, "FAIL T3: bidir step overshoot at n=%0d: %.1f IRE", n, v_cur);
            end
            if (!(v_l >= 8.0 && v_l <= 30.0 && v_m >= 40.0 && v_m <= 80.0 && v_r >= 70.0 && v_r <= 92.0 && v_after >= 88.0 && v_after <= 92.0))
                $fatal(1, "FAIL T3: bidir step transition wrong: L=%.1f M=%.1f R=%.1f AFTER=%.1f IRE", v_l, v_m, v_r, v_after);
            $display("PASS T3: sharp edge bidir 1/2/3-fsc crossfade clean (L=%.1f M=%.1f R=%.1f AFTER=%.1f IRE)", v_l, v_m, v_r, v_after);
        end

        // ---------------------------------------------------------------------
        // Test 4A: Inner-CLV thin peak-white text strokes on black (FBI warning physics)
        // Must have ZERO false triggers even when optical MTF rolls power down to 25-40%!
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 800; n = n + 1) begin
            if ((n >= 360 && n < 370) || (n >= 400 && n < 408) || (n >= 440 && n < 450)) begin
                // 8-10 RF sample thin white letter stroke with pre-emphasis overshoot (140 IRE) and 28% MTF power
                smp_v = 24'sd140 * 24'sd4096;
                pwr_v = 18'd1120; // 28% of 4000 (typical inner-CLV white-on-black text stroke)
            end else begin
                smp_v = 24'sd8 * 24'sd4096; // 7.5 IRE black background
                pwr_v = 18'd4000;
            end
            send_sample(64'(n), smp_v, pwr_v, 1'b1, 1'b1, 1'b1);
        end
        drain_all();
        for (n = 0; n < 800; n = n + 1) begin
            if (cap_rep[n]) $fatal(1, "FAIL T4A: false repair trigger on inner-CLV white text at n=%0d!", n);
        end
        $display("PASS T4A: inner-CLV thin white-on-black text strokes (0/800 false triggers)");

        // ---------------------------------------------------------------------
        // Test 4B: True 3-sample -12 dB RF carrier blackout micro-click (< 2/32 power)
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 800; n = n + 1) begin
            ref_val = chroma_sine(n, 45.0, 40.0);
            pwr_v = 18'($rtoi(3200.0 - 800.0 * $sin(2.0 * PI * real'(n) / FSC_PERIOD)));
            if (n >= 410 && n <= 412) begin
                // 3-sample true RF blackout: power collapses to 4% (< 6.25% = 2/32) + +60 IRE FM glitch!
                send_sample(64'(n), ref_val + (24'sd60 * 24'sd4096), 18'd128, 1'b1, 1'b1, 1'b1);
            end else begin
                send_sample(64'(n), ref_val, pwr_v, 1'b1, 1'b1, 1'b1);
            end
        end
        drain_all();
        max_err = 0.0;
        for (n = 410; n <= 412; n = n + 1) begin
            if (!cap_rep[n]) $fatal(1, "FAIL T4B: 3-sample RF blackout missed at n=%0d!", n);
            ref_val = chroma_sine(n, 45.0, 40.0);
            err_ire = real'(cap_sample[n] - ref_val) / 4096.0;
            if (err_ire < 0.0) err_ire = -err_ire;
            if (err_ire > max_err) max_err = err_ire;
        end
        if (max_err > 5.0) $fatal(1, "FAIL T4B: micro-blackout residual %.2f IRE (>5.0)", max_err);
        $display("PASS T4B: 3-sample -12 dB RF blackout caught & repaired (max_err=%.2f IRE)", max_err);

        // ---------------------------------------------------------------------
        // Test 4C: Peak-white pre-emphasis overshoot (180 IRE @ 14.5% OTF power)
        // + single-sample 3% power dip MUST NOT false-trigger, while genuine 5%
        // dropout on white text IS still caught!
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 900; n = n + 1) begin
            if (n >= 360 && n < 370) begin
                // Thin peak-white stroke with strong pre-emphasis (180 IRE, 14.5% power)
                smp_v = 24'sd180 * 24'sd4096;
                pwr_v = 18'd580; // 14.5% of 4000
            end else if (n == 440) begin
                // Single-sample 3% RF dip while p_smooth8 remains high
                smp_v = 24'sd150 * 24'sd4096;
                pwr_v = 18'd120; // 3.0% of 4000
            end else if (n >= 520 && n < 532) begin
                // Real 12-sample 5% deep dropout during white text
                smp_v = 24'sd140 * 24'sd4096;
                pwr_v = 18'd200; // 5.0% of 4000
            end else begin
                smp_v = 24'sd8 * 24'sd4096;
                pwr_v = 18'd4000;
            end
            send_sample(64'(n), smp_v, pwr_v, 1'b1, 1'b1, 1'b1);
        end
        drain_all();
        for (n = 0; n < 500; n = n + 1) begin
            if (cap_rep[n]) $fatal(1, "FAIL T4C: false trigger on peak-white stroke / 1-sample dip at n=%0d!", n);
        end
        for (n = 522; n < 530; n = n + 1) begin
            if (!cap_rep[n]) $fatal(1, "FAIL T4C: missed genuine 5%% dropout on white text at n=%0d!", n);
        end
        $display("PASS T4C: peak-white 14.5%% OTF stroke + 1-sample dip immune; real 5%% dropout caught");

        // ---------------------------------------------------------------------
        // Test 5: Long scratch (140 RF samples > MAX_BRIDGE=64) -> caps causal
        // bridge at 64 samples so long radial scratches defer to 2D/3D DOC
        // without smearing 300+ px black/white streaks!
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 1000; n = n + 1) begin
            ref_val = chroma_sine(n, 50.0, 30.0);
            if (n >= 350 && n < 490) begin
                send_sample(64'(n), (n & 1) ? (24'sd136 * 24'sd4096) : (-24'sd63 * 24'sd4096), 18'd100, 1'b0, 1'b1, 1'b1);
            end else begin
                send_sample(64'(n), ref_val, 18'd4000, 1'b1, 1'b1, 1'b1);
            end
        end
        drain_all();
        if (cap_n != 1000) $fatal(1, "FAIL T5: expected 1000 outputs, got %0d", cap_n);
        rep_cnt = 0;
        max_err = 0.0;
        for (n = 340; n < 500; n = n + 1) begin
            if (cap_rep[n]) begin
                rep_cnt = rep_cnt + 1;
                ref_val = chroma_sine(n, 50.0, 30.0);
                err_ire = real'(cap_sample[n] - ref_val) / 4096.0;
                if (err_ire < 0.0) err_ire = -err_ire;
                if (err_ire > max_err) max_err = err_ire;
            end
        end
        if (rep_cnt != 64) $fatal(1, "FAIL T5: expected bridge capped at 64 samples, got %0d", rep_cnt);
        if (max_err > 8.0) $fatal(1, "FAIL T5: bridged prefix error %.2f IRE (>8.0)", max_err);
        if (rejected_intervals < 70) $fatal(1, "FAIL T5: expected rejected_intervals >= 70, got %0d", rejected_intervals);
        $display("PASS T5: 140-sample long scratch capped at 64 samples (max_err=%.2f IRE, rejected=%0d)", max_err, rejected_intervals);

        // ---------------------------------------------------------------------
        // Test 7 (NOTLD HSYNC protection): 30 us (1200-sample) radial scratch
        // starting in +50 IRE active video and straddling an intact -40 IRE
        // 188-sample HSYNC pulse MUST preserve 100% of HSYNC and never smear
        // -40 IRE sync tip forward into the 0 IRE back porch!
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 1800; n = n + 1) begin
            if (n >= 420 && n < 608)
                smp_v = -24'sd40 * 24'sd4096; // intact -40 IRE HSYNC (188 samples = 4.7 us)
            else if (n >= 608 && n < 700)
                smp_v = 24'sd0;               // 0 IRE back porch
            else
                smp_v = 24'sd50 * 24'sd4096;  // +50 IRE active video
            // Radial scratch starts 20 samples before HSYNC and lasts 1000 samples (25 us)!
            pwr_v = (n >= 400 && n < 1400) ? 18'd200 : 18'd4000;
            send_sample(64'(n), smp_v, pwr_v, 1'b1, 1'b1, 1'b1);
        end
        drain_all();
        if (cap_n != 1800) $fatal(1, "FAIL T7: expected 1800 outputs, got %0d", cap_n);
        for (n = 420; n < 608; n = n + 1) begin
            if (cap_rep[n] || cap_sample[n] !== (-24'sd40 * 24'sd4096))
                $fatal(1, "FAIL T7: HSYNC corrupted at n=%0d (rep=%0d, val=%.1f IRE)", n, cap_rep[n], real'(cap_sample[n])/4096.0);
        end
        for (n = 608; n < 700; n = n + 1) begin
            if (cap_rep[n] || cap_sample[n] !== 24'sd0)
                $fatal(1, "FAIL T7: sync tip smeared into back porch at n=%0d (rep=%0d, val=%.1f IRE)", n, cap_rep[n], real'(cap_sample[n])/4096.0);
        end
        $display("PASS T7: NOTLD 25us radial scratch across HSYNC preserved 188/188 HSYNC samples & 0 back-porch smear");

        // ---------------------------------------------------------------------
        // Test 6: High-gain player (10x higher RF power = 40,000) + index discontinuity recovery
        // ---------------------------------------------------------------------
        do_reset(1'b0);
        for (n = 0; n < 500; n = n + 1) begin
            ref_val = chroma_sine(n, 45.0, 30.0);
            if (n >= 320 && n < 340)
                send_sample(64'(n), -24'sd63 * 24'sd4096, 18'd2000, 1'b0, 1'b1, 1'b1); // 5% of 40,000!
            else
                send_sample(64'(n), ref_val, 18'd40000, 1'b1, 1'b1, 1'b1);
        end
        // Index jump discontinuity -> should flush cleanly and resume at 5000
        for (n = 0; n < 350; n = n + 1) begin
            send_sample(64'd5000 + n, 24'sd50 * 24'sd4096, 18'd40000, 1'b1, 1'b1, 1'b1);
        end
        drain_all();
        if (!discontinuity) $fatal(1, "FAIL T6: discontinuity flag not set on index jump!");
        // Check last 350 outputs are indices 5000..5349 and value 50 IRE
        for (n = 0; n < 350; n = n + 1) begin
            automatic int pos = cap_n - 350 + n;
            if (cap_idx[pos] != 64'd5000 + n) $fatal(1, "FAIL T6: post-jump idx mismatch at %0d: got %0d", n, cap_idx[pos]);
            if (cap_sample[pos] !== 24'sd50 * 24'sd4096) $fatal(1, "FAIL T6: post-jump sample mismatch at %0d", n);
        end
        $display("PASS T6: 10x high-gain player + discontinuity flush & recovery (total_out=%0d)", cap_n);

        $display("PASS ALL (fm_repair_1fsc_bridge)");
        $finish;
    end
endmodule
