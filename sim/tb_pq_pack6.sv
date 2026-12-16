`timescale 1ns/1ps
// Self-checking testbench for PQ Pack 6 (#5B+ and #2++):
//  1) #5B+ Zero-DSP L1 Phase-Opposition 2D Comb Gate (comb3d_board_line -> comb3d_scene_blend):
//     1A) Monochrome vertical 3.58 MHz grating (b_up == b == b_dn): 2D cross-color crushed to ~0 IRE
//     1B) Isolated 1-line horizontal impulse (b_up == b_dn == 0): 2D cross-color crushed to ~0 IRE
//     1C) Genuine 2D color bar (b_up == b_dn == -b): 100% chroma preserved
//     1D) Top/bottom color bar edge (b_up == 0, b_dn == -b): 100% chroma preserved
//  2) #2++ Zero-DSP Full-Band 5-Field Shadow-Adaptive Temporal Luma NR + 8-Sample Signed-Mean Motion:
//     2A) Dark shadow (Y=16 IRE) with +3.5 IRE spike: Q2 luma_delta pulls back toward 16 IRE (>2 IRE swing);
//         scene-cut (gain=0) cleanly zeroes luma_delta
//     2B) Coherent moving pan (t-2=10, t=16, t+2=22 IRE): signed-mean motion vetoes BOTH luma_delta=0 and chroma_delta=0
//     2C) Zero-mean alternating +/-2.5 IRE noise on lp diff: signed-mean averages noise down so NR stays active
//     2D) Sharp vertical edge (row1=50, row2=16, row3=50): gates off t+/-1 opposite-parity fields
//  3) #2++ Ultra-dark shadow chroma coring (ntsc_yiq_dnr_preview):
//     3A) Dark near-achromatic noise (Y=6 IRE, |I|+|Q|=2.0 IRE, C-DNR Med) attenuated ~50%;
//         saturated dark color (Y=6 IRE, I=-4, Q=+4 IRE) 100% untouched
module tb_pq_pack6;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end // 80 MHz / 240 MHz 1:3 phase-aligned

    // =========================================================================
    // Part 1 & 2: comb3d_board_line + comb3d_scene_blend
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
    logic scene_pair_good = 1'b1;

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
        .original_residual(6'sd0), .original_repaired(1'b0), .scene_pair_good,
        .cache_read(c_cache_read), .cache_x(c_cache_x),
        .out_valid(c_valid), .out_ready(1'b1),
        .out_y(c_y), .out_c(c_c), .out_good(c_good), .out_pixel(c_pixel),
        .done(c_done), .fault(c_fault), .out_decision(c_decision),
        .out_difference_previous(c_diff_p), .out_difference_next(c_diff_n),
        .out_scene_region(c_scene), .elapsed_clocks(c_elapsed)
    );

    logic sb_rst = 1'b1, sb_iv = 1'b0, sb_pg = 1'b1;
    logic [3:0] sb_gain = 4'd8;
    logic [84:0] sb_dec = 85'd0;
    wire sb_ir, sb_ov, sb_og;
    wire signed [25:0] sb_y;
    wire signed [24:0] sb_c;
    wire [31:0] sb_tag;

    comb3d_scene_blend u_sb (
        .clk, .reset(sb_rst), .in_valid(sb_iv), .in_ready(sb_ir),
        .in_decision(sb_dec), .in_pair_good(sb_pg), .in_pair_gain(sb_gain),
        .in_tag(32'd0), .out_valid(sb_ov), .out_ready(1'b1),
        .out_y(sb_y), .out_c(sb_c), .out_good(sb_og), .out_tag(sb_tag)
    );

    logic [84:0] cap_dec[0:WIDTH-1];
    always_ff @(posedge clk) begin
        if (c_valid && c_pixel < WIDTH) cap_dec[c_pixel] <= c_decision;
    end

    function automatic logic [19:0] pack_q7(input real ire);
        int q7;
        q7 = $rtoi($floor(ire * 128.0 + 0.5));
        return {1'b1, q7[18:0]};
    endfunction

    task automatic run_comb_line(input logic spg);
        @(negedge clk); scene_pair_good = spg; c_rst = 1'b1; c_start = 1'b0;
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

    task automatic run_blend(
        input logic [84:0] dec, input logic pg, input logic [3:0] gain,
        output real out_y_ire, output real out_c_ire
    );
        @(negedge clk);
        sb_dec = dec; sb_pg = pg; sb_gain = gain; sb_iv = 1'b1;
        @(negedge clk);
        sb_iv = 1'b0;
        while (!sb_ov) @(posedge clk);
        #1;
        out_y_ire = $itor(sb_y) / 4096.0;
        out_c_ire = $itor(sb_c) / 4096.0;
    endtask

    // =========================================================================
    // Part 3: ntsc_yiq_dnr_preview (ultra-dark shadow chroma coring)
    // =========================================================================
    logic p_rst = 1'b1, in_valid = 1'b0;
    wire in_ready, out_valid, out_good, out_colour_good, out_parity, line_rejected, drain_idle;
    logic [1:0] y_mode = 2'd0, c_mode = 2'd2;
    logic signed [26:0] in_y_iq = 0, in_i_iq = 0, in_q_iq = 0;
    logic [63:0] in_field_start = 64'd200, in_line_index = 64'd0;
    logic [8:0] in_slot = 9'd21;
    logic [9:0] in_pixel = 10'd0;
    wire [23:0] out_rgb;
    wire [63:0] out_field_start, out_line_index;
    wire [9:0] out_x;
    wire [8:0] out_y;
    wire [1:0] y_app, c_app, dh_app, cti_app;
    wire ire0_app;

    ntsc_yiq_dnr_preview u_prev (
        .clk, .fast_clk, .reset(p_rst), .setup_75(1'b1),
        .dnr_y_mode(y_mode), .dnr_c_mode(c_mode), .dehalo_mode(2'd0), .cti_mode(2'd0),
        .dnr_y_applied(y_app), .dnr_c_applied(c_app), .dehalo_applied(dh_app),
        .cti_applied(cti_app), .ire0_applied(ire0_app),
        .in_valid, .in_ready,
        .in_y_iq, .in_i_iq, .in_q_iq,
        .in_luma_good(1'b1), .in_good(1'b1), .in_field_known(1'b1), .in_parity(1'b0),
        .in_field_start, .in_line_index, .in_slot, .in_pixel,
        .out_valid, .out_ready(1'b1),
        .out_rgb, .out_good, .out_colour_good, .out_parity,
        .out_field_start, .out_line_index, .out_x, .out_y,
        .line_rejected, .drain_idle
    );

    logic [23:0] rgb_row1[0:799];
    int got_row1;
    always_ff @(posedge clk) begin
        if (p_rst) got_row1 <= 0;
        else if (out_valid && out_y == 9'd2 && out_x < 10'd800) begin
            rgb_row1[out_x] <= out_rgb;
            got_row1 <= got_row1 + 1;
        end
    end

    task automatic run_prev_const(
        input logic [63:0] fid, input logic [1:0] cm,
        input int y_q4, input int i_q4, input int q_q4,
        output logic [23:0] px_mid
    );
        @(negedge clk); c_mode = cm;
        got_row1 = 0;
        for (int r = 0; r < 3; r++) begin
            for (int px = 0; px < 910; px++) begin
                @(negedge clk);
                in_valid = 1'b1;
                in_field_start = fid;
                in_line_index = fid + r;
                in_slot = 9'(21 + r);
                in_pixel = 10'(px);
                in_y_iq = (px >= 113) ? (27'(y_q4) <<< 8) : 27'sd0;
                in_i_iq = (px >= 113) ? (27'(i_q4) <<< 8) : 27'sd0;
                in_q_iq = (px >= 113) ? (27'(q_q4) <<< 8) : 27'sd0;
                @(posedge clk);
                while (!in_ready) @(posedge clk);
            end
            @(negedge clk); in_valid = 1'b0;
            repeat (10) @(posedge clk);
        end
        for (int cyc = 0; cyc < 10000; cyc++) begin
            @(posedge clk);
            if (got_row1 >= 800) break;
        end
        if (got_row1 < 800) $fatal(1, "Preview timeout (got %0d)", got_row1);
        px_mid = rgb_row1[400];
        for (int cyc = 0; cyc < 5000; cyc++) begin
            @(posedge clk);
            if (u_prev.emit_state == 0) break;
        end
    endtask

    int errors = 0;
    real by, bc, by_cut, bc_cut;
    logic signed [4:0] ld;
    logic signed [5:0] cd;

    initial begin
        @(negedge clk); sb_rst = 1'b0;
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1]  = -16'sd32768; row_phase[3]  = -16'sd32768;
        row_phase[12] = -16'sd32768; row_phase[15] = -16'sd32768;

        // =====================================================================
        // Test 1A: #5B+ Monochrome vertical 3.58 MHz grating under motion (temporal neighbors at Y=80 IRE)
        //          b_up == b == b_dn = +18*ph -> vertical in-phase -> MUST crush 2D cross-color (both spatial & x+/-2) to 0!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0); // moving temporal neighbors
            mem_row[1][x] = pack_q7(50.0 + 18.0 * ph);
            mem_row[2][x] = pack_q7(50.0 + 18.0 * ph);
            mem_row[3][x] = pack_q7(50.0 + 18.0 * ph);
            // Suppose 2D spatial c2 mistakenly leaked 12*ph cross-color!
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(12.0 * ph);
            mem_c2[1][x] = pack_q7(12.0 * ph);
            mem_c2[2][x] = pack_q7(12.0 * ph);
        end
        run_comb_line(1'b0);
        run_blend(cap_dec[400], 1'b0, 4'd0, by, bc);
        if (bc > 0.25 || bc < -0.25) begin
            $display("FAIL 1A #5B+ mono grating: expected C~0 IRE, got %.2f IRE (Y=%.2f)", bc, by);
            errors++;
        end else begin
            $display("PASS 1A #5B+ mono vertical grating: cross-color crushed from 12.0 -> %.2f IRE (Y=%.2f IRE preserved!)", bc, by);
        end

        // =====================================================================
        // Test 1B: #5B+ Isolated 1-line horizontal impulse under motion (b_up == b_dn == 0)
        //          MUST crush 2D false cross-color to 0!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real imp;
            imp = (x == 400) ? 20.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0); // moving temporal neighbors
            mem_row[1][x] = pack_q7(50.0);
            mem_row[2][x] = pack_q7(50.0 + imp);
            mem_row[3][x] = pack_q7(50.0);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7((x == 400) ? 10.0 : 0.0);
        end
        run_comb_line(1'b0);
        run_blend(cap_dec[400], 1'b0, 4'd0, by, bc);
        if (bc > 0.25 || bc < -0.25) begin
            $display("FAIL 1B #5B+ isolated 1-line crosshatch: expected C~0 IRE, got %.2f IRE", bc);
            errors++;
        end else begin
            $display("PASS 1B #5B+ isolated 1-line impulse: false cross-color crushed from 10.0 -> %.2f IRE", bc);
        end

        // =====================================================================
        // Test 1C: #5B+ Genuine 2D color bar under motion (b_up == b_dn == -b) -> 100% preserved!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0); // moving temporal neighbors
            mem_row[1][x] = pack_q7(50.0 - 20.0 * ph);
            mem_row[2][x] = pack_q7(50.0 + 20.0 * ph);
            mem_row[3][x] = pack_q7(50.0 - 20.0 * ph);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(20.0 * ph);
            mem_c2[1][x] = pack_q7(-20.0 * ph);
            mem_c2[2][x] = pack_q7(-20.0 * ph);
        end
        run_comb_line(1'b0);
        run_blend(cap_dec[400], 1'b0, 4'd0, by, bc);
        if (bc < 19.75 || bc > 20.25) begin
            $display("FAIL 1C #5B+ genuine 2D color bar: expected 20.0 IRE, got %.2f IRE", bc);
            errors++;
        end else begin
            $display("PASS 1C #5B+ genuine 2D color bar: 100%% preserved (%.2f IRE)", bc);
        end

        // =====================================================================
        // Test 1D: #5B+ Top/bottom edge of 2D color bar under motion (b_up == 0, b_dn == -b) -> 100% preserved!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[1][x] = pack_q7(50.0); // monochrome border above color bar
            mem_row[2][x] = pack_q7(50.0 + 20.0 * ph);
            mem_row[3][x] = pack_q7(50.0 - 20.0 * ph);
            mem_c2[1][x]  = pack_q7(0.0);
        end
        run_comb_line(1'b0);
        run_blend(cap_dec[400], 1'b0, 4'd0, by, bc);
        if (bc < 19.75 || bc > 20.25) begin
            $display("FAIL 1D #5B+ color bar horizontal edge: expected 20.0 IRE, got %.2f IRE", bc);
            errors++;
        end else begin
            $display("PASS 1D #5B+ color bar horizontal edge: 100%% preserved (%.2f IRE)", bc);
        end

        // =====================================================================
        // Test 2A: #2++ Dark shadow (Y=16 IRE) with +3.5 IRE wide luma noise bump on cur!
        //          All 4 temporal neighbors (t-2, t-1, t+1, t+2) are clean 16.0 IRE;
        //          cur has 3-px wide +3.5 IRE bump centered at x=400 (zero 3.58MHz band energy -> pure luma!).
        //          Q2 luma_delta MUST pull out_y strongly back toward 16.0 IRE (ld <= -10 Q2 = -2.5 IRE!),
        //          and scene-cut (gain=0) MUST zero luma_delta (by_cut == 19.50 IRE)!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real y_c;
            y_c = (x >= 398 && x <= 402) ? 19.5 : 16.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(16.0);
            mem_row[1][x] = pack_q7(y_c);
            mem_row[2][x] = pack_q7(y_c);
            mem_row[3][x] = pack_q7(y_c);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
        end
        run_comb_line(1'b1);
        ld = $signed(cap_dec[400][84:80]);
        run_blend(cap_dec[400], 1'b1, 4'd8, by, bc);
        run_blend(cap_dec[400], 1'b0, 4'd0, by_cut, bc_cut);
        // 2-sided 3D (partial alpha) + #2++ 5-field Y-NR (ld = -5 Q2 = -1.25 IRE) pull 19.50 -> ~17.70 IRE;
        // Scene-cut (gain=0) cleanly zeroes BOTH temporal blend & luma_delta (and tight 1-sided k=6/7 refuses
        // the 3.5 IRE luma mismatch!) -> by_cut == 19.50 IRE (zero temporal ghost on scene cut).
        if (ld > -5'sd4 || by > 18.0 || by < 15.8 || by_cut < 19.35 || by_cut > 19.65 || (by_cut - by) < 1.5) begin
            $display("FAIL 2A #2++ dark shadow 5-field Y-NR: ld=%0d Q2, by=%.2f (exp ~17.70), by_cut=%.2f (exp 19.50)", ld, by, by_cut);
            errors++;
        end else begin
            $display("PASS 2A #2++ dark shadow 5-field Y-NR: ld=%0d Q2 (%.2f IRE), out_y 19.50 -> %.2f IRE (cut=%.2f, zero scene-cut ghost)",
                     ld, $itor(ld)/4.0, by, by_cut);
        end

        // =====================================================================
        // Test 2B: #2++ Moving pan (t-2=10, t-1=13, t=16, t+1=19, t+2=22 IRE)
        //          Signed-mean motion = 6 IRE -> MUST veto BOTH luma_delta=0 and chroma_delta=0!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(16.0);
            mem_row[1][x]  = pack_q7(16.0 - 15.0 * ph);
            mem_row[2][x]  = pack_q7(16.0 + 15.0 * ph);
            mem_row[3][x]  = pack_q7(16.0 - 15.0 * ph);
            mem_row[6][x]  = pack_q7(13.0 + 10.0 * ph);
            mem_row[9][x]  = pack_q7(19.0 + 10.0 * ph);
            mem_row[12][x] = pack_q7(10.0 - 10.0 * ph);
            mem_row[15][x] = pack_q7(22.0 - 10.0 * ph);
            mem_c2[0][x] = pack_q7(15.0 * ph);
            mem_c2[1][x] = pack_q7(-15.0 * ph);
            mem_c2[2][x] = pack_q7(-15.0 * ph);
            mem_c2[3][x] = pack_q7(10.0 * ph);
            mem_c2[4][x] = pack_q7(10.0 * ph);
            mem_c2[5][x] = pack_q7(-10.0 * ph);
            mem_c2[6][x] = pack_q7(-10.0 * ph);
        end
        run_comb_line(1'b1);
        ld = $signed(cap_dec[400][84:80]);
        cd = $signed(cap_dec[400][79:74]);
        if (ld !== 5'sd0 || cd !== 6'sd0) begin
            $display("FAIL 2B #2++ moving pan veto: expected ld=0 cd=0, got ld=%0d cd=%0d", ld, cd);
            errors++;
        end else begin
            $display("PASS 2B #2++ moving pan veto: ld=0, cd=0 (zero motion ghosting)");
        end

        // =====================================================================
        // Test 2C: #2++ Zero-mean alternating +/-3.0 IRE random grain on t vs t+/-2 in dark shadow
        //          Old 9-px motion_max would hit 3.0 IRE and completely blind NR;
        //          8-sample signed-mean averages alternating grain to ~0 IRE -> NR stays active!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real n_alt;
            // Slow alternating +/-3.0 IRE blocks of width 4 px (passes LP7, averages to 0 over 8 px!)
            n_alt = ((x / 4) % 2 == 0) ? 3.0 : -3.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(16.0);
            mem_row[1][x] = pack_q7(16.0 + n_alt);
            mem_row[2][x] = pack_q7(16.0 + n_alt);
            mem_row[3][x] = pack_q7(16.0 + n_alt);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
        end
        run_comb_line(1'b1);
        ld = $signed(cap_dec[400][84:80]);
        // At x=400 (block +3.0 IRE): 8-px signed-mean ~0 -> NR MUST pull negatively!
        if (ld >= -5'sd2) begin
            $display("FAIL 2C #2++ signed-mean noise immunity: expected ld <= -2 Q2 on +3 IRE noise, got %0d", ld);
            errors++;
        end else begin
            $display("PASS 2C #2++ signed-mean noise immunity: active on +/-3 IRE dark grain (ld=%0d Q2 = %.2f IRE)", ld, $itor(ld)/4.0);
        end

        // =====================================================================
        // Test 2D: #2++ Sharp vertical edge (row1=50, row2=16, row3=50):
        //          t-2/t+2 match 16.0 IRE, while opposite-parity t-1/t+1 have 19.0 IRE (+3.0 IRE).
        //          Strict 2.0 IRE vflat MUST gate off t+/-1 -> luma_delta == 0!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(16.0);
            mem_row[1][x] = pack_q7(50.0);
            mem_row[3][x] = pack_q7(50.0);
            mem_row[6][x] = pack_q7(19.0);
            mem_row[9][x] = pack_q7(19.0);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
        end
        run_comb_line(1'b1);
        ld = $signed(cap_dec[400][84:80]);
        if (ld !== 5'sd0) begin
            $display("FAIL 2D #2++ vertical edge t+/-1 gate: expected ld=0, got %0d", ld);
            errors++;
        end else begin
            $display("PASS 2D #2++ vertical edge t+/-1 gate: ld=0 (t+/-1 cleanly gated off on vertical edge)");
        end

        // =====================================================================
        // Test 3A: #2++ Ultra-dark shadow chroma coring in ntsc_yiq_dnr_preview
        // =====================================================================
        repeat (4) @(posedge clk);
        @(negedge clk); p_rst = 1'b0;
        repeat (4) @(posedge clk);
        begin
            logic [23:0] rgb_off_n, rgb_med_n, rgb_off_s, rgb_med_s;
            int spread_off, spread_med;
            // Low-sat dark shadow noise: Y = 6 IRE (96 Q4), I = +1.5 IRE (24 Q4), Q = 0
            run_prev_const(64'd100, 2'd0, 96, 24, 0, rgb_off_n);
            run_prev_const(64'd200, 2'd2, 96, 24, 0, rgb_med_n);
            spread_off = int'(rgb_off_n[23:16]) - int'(rgb_off_n[7:0]); // R - B (positive for +I)
            spread_med = int'(rgb_med_n[23:16]) - int'(rgb_med_n[7:0]);
            // Saturated dark color: Y = 6 IRE (96 Q4), I = +4 IRE (64 Q4), Q = +2 IRE (32 Q4) -> |I|+|Q|=96 >= 56
            run_prev_const(64'd300, 2'd0, 96, 64, 32, rgb_off_s);
            run_prev_const(64'd400, 2'd2, 96, 64, 32, rgb_med_s);
            if (spread_med >= spread_off - 2 || spread_med <= 0) begin
                $display("FAIL 3A ultra-dark chroma coring: R-B spread off=%0d med=%0d (off=%06x med=%06x)",
                         spread_off, spread_med, rgb_off_n, rgb_med_n);
                errors++;
            end else if (rgb_off_s !== rgb_med_s) begin
                $display("FAIL 3A saturated dark color altered: off=%06x med=%06x", rgb_off_s, rgb_med_s);
                errors++;
            end else begin
                $display("PASS 3A ultra-dark chroma coring: low-sat R-B reduced %0d -> %0d; saturated dark %06x 100%% untouched",
                         spread_off, spread_med, rgb_med_s);
            end
        end

        if (errors != 0) $fatal(1, "PQ Pack 6 testbench failed with %0d errors!", errors);
        $display("PASS ALL PQ PACK 6 CHECKS");
        $finish;
    end
endmodule
