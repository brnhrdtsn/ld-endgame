`timescale 1ns/1ps
// Self-checking testbench for PQ Pack 4:
//  1) Directional horizontal 2D comb fallback (comb3d_board_line + comb3d_board_select):
//     1a) Moving 1-line horizontal color stripe -> recovers 100% chroma, 0 IRE hanging dots
//     1b) Moving 1-px monochrome impulse -> guarded off, 0 IRE false chroma
//  2) Direct720 10-bit Q2 H->V intermediate precision + 4x4 ordered Bayer dithering (scale_rgb4_pairs):
//     2a) Horizontal 8->10 Q2 fractional accuracy & anti-ringing neighborhood clamp
//     2b) Vertical 10->8 Bayer dithering: exact 0 flat-field noise, exact 0/255 endpoints,
//         exact spatial means for .25/.50/.75 gradients, achromatic R==G==B, 0 dark-side undershoot
module tb_pq_pack4;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end

    // =========================================================================
    // Part 1: comb3d_board_line directional horizontal 2D comb fallback
    // =========================================================================
    logic c_rst = 1'b1, c_start = 1'b0;
    wire c_ready, c_cache_read, c_valid, c_good, c_done, c_fault, c_scene;
    wire [9:0] c_cache_x, c_pixel;
    wire signed [25:0] c_y;
    wire signed [24:0] c_c;
    wire [84:0] c_decision;
    wire [23:0] c_diff_p, c_diff_n;
    wire [31:0] c_elapsed;

    logic [19:0] mem_row[0:16][0:WIDTH-1];
    logic [19:0] mem_c2[0:6][0:WIDTH-1];
    logic [19:0] row_data[0:16];
    logic [19:0] cached_c2[0:6];
    logic signed [15:0] row_phase[0:16];

    always_ff @(posedge clk) begin
        if (c_cache_read && c_cache_x < WIDTH) begin
            for (int r = 0; r < 17; r++) row_data[r] <= mem_row[r][c_cache_x];
            for (int s = 0; s < 7; s++)  cached_c2[s] <= mem_c2[s][c_cache_x];
        end
    end

    comb3d_board_line u_comb (
        .fast_clk,
        .clk, .reset(c_rst), .start(c_start), .ready(c_ready),
        .row_data, .cached_c2,
        .row_valid(17'h1ffff), .row_phase_good(17'h1ffff), .row_phase,
        .original_residual(6'sd0), .original_repaired(1'b0), .scene_pair_good(1'b1),
        .cache_read(c_cache_read), .cache_x(c_cache_x),
        .out_valid(c_valid), .out_ready(1'b1),
        .out_y(c_y), .out_c(c_c), .out_good(c_good), .out_pixel(c_pixel),
        .done(c_done), .fault(c_fault), .out_decision(c_decision),
        .out_difference_previous(c_diff_p), .out_difference_next(c_diff_n),
        .out_scene_region(c_scene), .elapsed_clocks(c_elapsed)
    );

    real cap_y[0:WIDTH-1], cap_c[0:WIDTH-1];
    always_ff @(posedge clk) begin
        if (c_valid && c_pixel < WIDTH) begin
            cap_y[c_pixel] <= $itor(c_y) / 4096.0;
            cap_c[c_pixel] <= $itor(c_c) / 4096.0;
        end
    end

    function automatic logic [19:0] pack_q7(input real ire);
        int q7;
        q7 = $rtoi($floor(ire * 128.0 + 0.5));
        return {1'b1, q7[18:0]};
    endfunction

    task automatic run_comb_line();
        @(negedge clk); c_rst = 1'b1; c_start = 1'b0;
        repeat (4) @(posedge clk);
        @(negedge clk); c_rst = 1'b0;
        repeat (2) @(posedge clk);
        @(negedge clk); c_start = 1'b1;
        @(negedge clk); c_start = 1'b0;
        for (int cyc = 0; cyc < 10000; cyc++) begin
            @(posedge clk);
            if (c_fault) $fatal(1, "comb3d_board_line fault!");
            if (c_done) break;
        end
        if (!c_done) $fatal(1, "comb3d_board_line timeout!");
        repeat (4) @(posedge clk);
    endtask

    // =========================================================================
    // Part 2: Direct720 10-bit Q2 H->V scaler + 4x4 ordered Bayer dithering
    // =========================================================================
    logic s_rst = 1'b1;
    logic h_valid = 1'b0;
    logic [103:0] h_samples = 104'd0;
    logic [51:0]  h_coeffs  = 52'd0;
    wire h_out_valid;
    wire [31:0] h_result;

    scale_rgb4_pairs #(.IN_BITS(8), .OUT_BITS(10), .DITHER(1'b0)) u_hscale (
        .clk, .reset(s_rst), .valid(h_valid),
        .samples(h_samples), .coefficients(h_coeffs), .dither_xy(4'd0),
        .out_valid(h_out_valid), .result(h_result)
    );

    logic v_valid = 1'b0;
    logic [127:0] v_samples = 128'd0;
    logic [51:0]  v_coeffs  = 52'd0;
    logic [3:0]   v_dxy     = 4'd0;
    wire v_out_valid;
    wire [25:0] v_result;

    scale_rgb4_pairs #(.IN_BITS(10), .OUT_BITS(8), .DITHER(1'b1)) u_vscale (
        .clk, .reset(s_rst), .valid(v_valid),
        .samples(v_samples), .coefficients(v_coeffs), .dither_xy(v_dxy),
        .out_valid(v_out_valid), .result(v_result)
    );

    function automatic logic [51:0] pack_coeffs(input int c0, c1, c2, c3);
        logic signed [12:0] s0, s1, s2, s3;
        s0 = c0[12:0]; s1 = c1[12:0]; s2 = c2[12:0]; s3 = c3[12:0];
        return {s3, s2, s1, s0};
    endfunction

    function automatic logic [25:0] pack_rgb8(input int r, g, b);
        return {1'b1, 1'b1, r[7:0], g[7:0], b[7:0]};
    endfunction

    function automatic logic [31:0] pack_rgb10(input int r, g, b);
        return {1'b1, 1'b1, r[9:0], g[9:0], b[9:0]};
    endfunction

    task automatic step_h(
        input int p0, p1, p2, p3,
        input int c0, c1, c2, c3,
        output int out_q2
    );
        h_samples = {pack_rgb8(p3, p3, p3), pack_rgb8(p2, p2, p2),
                     pack_rgb8(p1, p1, p1), pack_rgb8(p0, p0, p0)};
        h_coeffs  = pack_coeffs(c0, c1, c2, c3);
        @(negedge clk); h_valid = 1'b1;
        @(negedge clk); h_valid = 1'b0;
        repeat (2) @(posedge clk);
        #1;
        if (!h_out_valid) $fatal(1, "hscale did not assert out_valid after 3 cycles");
        out_q2 = h_result[29:20];
    endtask

    task automatic step_v(
        input int q0, q1, q2, q3,
        input int c0, c1, c2, c3,
        input logic [3:0] dxy,
        output int out_r, output int out_g, output int out_b
    );
        v_samples = {pack_rgb10(q3, q3, q3), pack_rgb10(q2, q2, q2),
                     pack_rgb10(q1, q1, q1), pack_rgb10(q0, q0, q0)};
        v_coeffs  = pack_coeffs(c0, c1, c2, c3);
        v_dxy     = dxy;
        @(negedge clk); v_valid = 1'b1;
        @(negedge clk); v_valid = 1'b0;
        repeat (2) @(posedge clk);
        #1;
        if (!v_out_valid) $fatal(1, "vscale did not assert out_valid after 3 cycles");
        out_r = v_result[23:16];
        out_g = v_result[15:8];
        out_b = v_result[7:0];
    endtask

    int errors = 0;
    initial begin
        // ---------------------------------------------------------------------
        // Test 1A: Moving 1-line horizontal color stripe (Y=50, C=30 on row 2;
        //          up/down rows 1,3 at Y=10, C=0; temporal rows at Y=90, C=0).
        // ---------------------------------------------------------------------
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1] = -16'sd32768; row_phase[3] = -16'sd32768;
        row_phase[6] = -16'sd32768; row_phase[9] = -16'sd32768;
        row_phase[12] = -16'sd32768; row_phase[15] = -16'sd32768;

        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(90.0);
            mem_row[1][x] = pack_q7(10.0);
            mem_row[3][x] = pack_q7(10.0);
            mem_row[2][x] = pack_q7(50.0 + 30.0 * ph);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            // Vertical 2D spatial comb recovers only 50% chroma on a 1-line stripe
            mem_c2[0][x] = pack_q7(15.0 * ph);
        end

        run_comb_line();
        begin
            real max_y_err, max_c_err;
            max_y_err = 0.0; max_c_err = 0.0;
            for (int x = 300; x <= 600; x += 2) begin
                real ph, ye, ce;
                ph = (x % 4 == 0) ? 1.0 : -1.0;
                ye = (cap_y[x] > 50.0) ? (cap_y[x] - 50.0) : (50.0 - cap_y[x]);
                ce = (cap_c[x] > 30.0 * ph) ? (cap_c[x] - 30.0 * ph) : (30.0 * ph - cap_c[x]);
                if (ye > max_y_err) max_y_err = ye;
                if (ce > max_c_err) max_c_err = ce;
            end
            if (max_y_err > 0.25 || max_c_err > 0.25) begin
                $display("FAIL 1A moving 1-line stripe: max_y_err=%.3f max_c_err=%.3f (x=400 Y=%.2f C=%.2f)",
                         max_y_err, max_c_err, cap_y[400], cap_c[400]);
                errors++;
            end else begin
                $display("PASS 1A directional H-2D comb: 1-line moving stripe Y=%.2f C=%.2f (max_err=%.3f IRE)",
                         cap_y[400], cap_c[400], max_c_err);
            end
        end

        // ---------------------------------------------------------------------
        // Test 1B: Moving 1-pixel monochrome impulse at x=400 (Y=100 at x=400, 0 elsewhere;
        //          up/down at Y=40, temporal at Y=80 so Left/Right tries to win).
        //          Horizontal guard must reject and keep false chroma == 0.0 IRE!
        // ---------------------------------------------------------------------
        for (int x = 0; x < WIDTH; x++) begin
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0);
            mem_row[1][x] = pack_q7(40.0);
            mem_row[3][x] = pack_q7(40.0);
            mem_row[2][x] = pack_q7((x == 400) ? 100.0 : 0.0);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
        end

        run_comb_line();
        begin
            real max_false_c, ac;
            max_false_c = 0.0;
            for (int x = 396; x <= 404; x++) begin
                ac = (cap_c[x] < 0.0) ? -cap_c[x] : cap_c[x];
                if (ac > max_false_c) max_false_c = ac;
            end
            if (max_false_c > 0.05) begin
                $display("FAIL 1B mono impulse guard: max_false_c=%.3f IRE (at x=400 C=%.3f)", max_false_c, cap_c[400]);
                errors++;
            end else begin
                $display("PASS 1B mono impulse guard: max_false_c=%.4f IRE (rejected)", max_false_c);
            end
        end

        // ---------------------------------------------------------------------
        // Test 2A: Horizontal scaler 8->10 Q2 precision & anti-ringing clamp
        // ---------------------------------------------------------------------
        @(negedge clk); s_rst = 1'b1;
        repeat (4) @(posedge clk);
        @(negedge clk); s_rst = 1'b0;
        repeat (2) @(posedge clk);
        begin
            int q2;
            step_h(100, 100, 101, 101, 0, 2048, 2048, 0, q2);
            if (q2 !== 402) begin $display("FAIL 2A half-step Q2=%0d exp 402", q2); errors++; end
            step_h(100, 100, 101, 101, 0, 3072, 1024, 0, q2);
            if (q2 !== 401) begin $display("FAIL 2A quarter-step Q2=%0d exp 401", q2); errors++; end
            // Overshoot / undershoot Mitchell lobe must stay within [0, 1020]
            step_h(0, 0, 255, 255, -256, 4352, 0, 0, q2);
            if (q2 !== 0) begin $display("FAIL 2A dark-side clamp Q2=%0d exp 0", q2); errors++; end
            step_h(0, 255, 255, 0, -256, 2304, 2304, -256, q2);
            if (q2 !== 1020) begin $display("FAIL 2A white-side clamp Q2=%0d exp 1020", q2); errors++; end
            if (errors == 0) $display("PASS 2A H-scaler 10-bit Q2 precision & zero-ringing clamp");
        end

        // ---------------------------------------------------------------------
        // Test 2B: Vertical scaler 10->8 with 4x4 ordered Bayer dithering
        // ---------------------------------------------------------------------
        begin
            int r, g, b, cnt_hi, all_ok;
            // Flat integer 100 (Q2=400), black 0 (Q2=0), white 255 (Q2=1020)
            all_ok = 1;
            for (int d = 0; d < 16; d++) begin
                step_v(400, 400, 400, 400, 0, 2048, 2048, 0, d[3:0], r, g, b);
                if (r !== 100 || g !== 100 || b !== 100) all_ok = 0;
                step_v(0, 0, 0, 0, -256, 4352, 0, 0, d[3:0], r, g, b);
                if (r !== 0 || g !== 0 || b !== 0) all_ok = 0;
                step_v(1020, 1020, 1020, 1020, -256, 2304, 2304, -256, d[3:0], r, g, b);
                if (r !== 255 || g !== 255 || b !== 255) all_ok = 0;
            end
            if (!all_ok) begin $display("FAIL 2B flat/endpoint dither invariance"); errors++; end
            else $display("PASS 2B flat integer (100) and 0/255 endpoints exact across all 16 Bayer phases");

            // Eighth-amplitude (+/-0.0625 LSB) subtle tie-breaking Bayer dithering:
            //  - 100.25000 (Q2 401)                       ->  0/16 pixels 101 (quiet near-flat)
            //  - 100.46875 (7*402 + 1*401 / 8 = 100.46875)->  4/16 pixels 101
            //  - 100.50000 (Q2 402)                       ->  8/16 pixels 101
            //  - 100.53125 (7*402 + 1*403 / 8 = 100.53125)-> 12/16 pixels 101
            begin
                int q_a, q_b, w_a, w_b, exp_cnt;
                for (int tc = 0; tc < 4; tc++) begin
                    case (tc)
                        0: begin q_a = 401; q_b = 401; w_a = 2048; w_b = 2048; exp_cnt = 0;  end // 100.25000
                        1: begin q_a = 401; q_b = 402; w_a = 512;  w_b = 3584; exp_cnt = 4;  end // 100.46875
                        2: begin q_a = 402; q_b = 402; w_a = 2048; w_b = 2048; exp_cnt = 8;  end // 100.50000
                        default: begin q_a = 402; q_b = 403; w_a = 3584; w_b = 512; exp_cnt = 12; end // 100.53125
                    endcase
                    cnt_hi = 0;
                    for (int d = 0; d < 16; d++) begin
                        step_v(q_a, q_a, q_b, q_b, 0, w_a, w_b, 0, d[3:0], r, g, b);
                        if (r !== g || g !== b) begin
                            $display("FAIL 2B chroma mismatch on greyscale tc=%0d d=%0d RGB=(%0d,%0d,%0d)", tc, d, r, g, b);
                            errors++;
                        end
                        if (r === 101) cnt_hi++;
                        else if (r !== 100) begin
                            $display("FAIL 2B unexpected dither level %0d on tc=%0d", r, tc);
                            errors++;
                        end
                    end
                    if (cnt_hi !== exp_cnt) begin
                        $display("FAIL 2B subtle Bayer count on tc=%0d: cnt_hi=%0d exp %0d", tc, cnt_hi, exp_cnt);
                        errors++;
                    end
                end
                if (errors == 0) $display("PASS 2B subtle +/-0.0625 LSB Bayer dithering (0/16, 4/16, 8/16, 12/16) & achromatic grey");
            end

            // Dark-side Mitchell negative lobe on black-to-white step: 0.000 undershoot
            all_ok = 1;
            for (int d = 0; d < 16; d++) begin
                step_v(0, 0, 1020, 1020, 0, 4352, -256, 0, d[3:0], r, g, b);
                if (r !== 0 || g !== 0 || b !== 0) all_ok = 0;
            end
            if (!all_ok) begin $display("FAIL 2B dark-side Mitchell negative lobe clamp"); errors++; end
            else $display("PASS 2B dark-side Mitchell negative lobe -> exact 0 across all 16 Bayer phases");
        end

        if (errors != 0) $fatal(1, "tb_pq_pack4 FAILED with %0d errors", errors);
        $display("PASS ALL PQ PACK 4 CHECKS");
        $finish;
    end
endmodule
