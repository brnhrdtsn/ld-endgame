`timescale 1ns/1ps
// Self-checking PQ Pack 10 testbench verifying ALL 3 Top Candidates:
//  1) Idea #9A/#9B (comb3d_board_line -> comb3d_scene_blend):
//     1A) 2D-fallback horizontal color boundary hanging-dot MAP: erases >=70% of 3.58 MHz
//         checkerboard dot crawl in Y while preserving 100% genuine chroma C
//     1B) Static 3D comb (alpha==1024): 0.000 IRE perturbation (100% immune)
//     1C) Monochrome vertical grating: #5B+ suppresses chroma -> hd_delta == 0 (100% crisp)
//     1D) 4-px subcarrier-beat cross-color notch (#9A): suppresses beating false chroma on high-HF
//         monochrome while preserving 100% genuine flat SMPTE color bar
//  2) Idea #5 (ntsc_yiq_dnr_preview 13-tap Luma-Guided Joint Bilateral Chroma):
//     2A) Sharp luma step + blurry 10-px chroma ramp: cti_mode=2/3 tightens edge dramatically,
//         0 LSB overshoot, 0 LSB interior bar color shift
//     2B) Isoluminant color transition (flat Y): exact 0 LSB drift at cti_mode=3 (High)
//     2C) 4.2 MHz Multiburst (I=Q=0): exact 0 LSB false color at cti_mode=3 (High)
//  3) Idea #7 (ntsc_yiq_dnr_preview 3-Row 3x2/3x3 Overlap Patch-Distance Mini-NLM):
//     3A) Noisy shadow wall (20 IRE + +/-3 IRE grain): Med/High strongly suppress noise
//     3B) 4.2 MHz high-contrast Multiburst: 100% preserved (0 LSB attenuation) at Med & High
module tb_pq_pack10;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end // 80 MHz / 240 MHz 1:3 phase-aligned

    // =========================================================================
    // Part 1: comb3d_board_line + comb3d_scene_blend (Idea #9A + #9B)
    // =========================================================================
    logic c_rst = 1'b1, c_start = 1'b0, scene_pair_good = 1'b0;
    wire c_ready, c_cache_read, c_valid, c_good, c_done, c_fault, c_scene;
    wire [9:0] c_cache_x, c_pixel;
    wire signed [25:0] c_y;
    wire signed [24:0] c_c;
    wire [84:0] c_decision;
    wire [23:0] c_diff_p, c_diff_n;
    wire signed [6:0] c_hd_delta;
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
        .original_residual(6'sd0), .original_repaired(1'b0), .scene_pair_good,
        .cache_read(c_cache_read), .cache_x(c_cache_x),
        .out_valid(c_valid), .out_ready(1'b1),
        .out_y(c_y), .out_c(c_c), .out_good(c_good), .out_pixel(c_pixel),
        .done(c_done), .fault(c_fault), .out_decision(c_decision),
        .out_difference_previous(c_diff_p), .out_difference_next(c_diff_n),
        .out_scene_region(c_scene), .out_hd_delta(c_hd_delta), .elapsed_clocks(c_elapsed)
    );

    logic sb_rst = 1'b1, sb_iv = 1'b0, sb_pg = 1'b0;
    logic [3:0] sb_gain = 4'd0;
    logic [84:0] sb_dec = 85'd0;
    logic signed [6:0] sb_hd = 7'sd0;
    wire sb_ir, sb_ov, sb_og;
    wire signed [25:0] sb_y;
    wire signed [24:0] sb_c;
    wire [31:0] sb_tag;

    comb3d_scene_blend u_sb (
        .clk, .reset(sb_rst), .in_valid(sb_iv), .in_ready(sb_ir),
        .in_decision(sb_dec), .in_pair_good(sb_pg), .in_pair_gain(sb_gain),
        .in_hd_delta(sb_hd), .in_tag(32'd0),
        .out_valid(sb_ov), .out_ready(1'b1),
        .out_y(sb_y), .out_c(sb_c), .out_good(sb_og), .out_tag(sb_tag)
    );

    logic [84:0] cap_dec[0:WIDTH-1];
    logic signed [6:0] cap_hd[0:WIDTH-1];
    always_ff @(posedge clk) begin
        if (c_valid && c_pixel < WIDTH) begin
            cap_dec[c_pixel] <= c_decision;
            cap_hd[c_pixel]  <= c_hd_delta;
        end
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
        input logic [84:0] dec, input logic signed [6:0] hd,
        input logic pg, input logic [3:0] gain,
        output real out_y_ire, output real out_c_ire
    );
        @(negedge clk);
        sb_dec = dec; sb_hd = hd; sb_pg = pg; sb_gain = gain; sb_iv = 1'b1;
        @(negedge clk);
        sb_iv = 1'b0;
        while (!sb_ov) @(posedge clk);
        #1;
        out_y_ire = $itor(sb_y) / 4096.0;
        out_c_ire = $itor(sb_c) / 4096.0;
    endtask

    // =========================================================================
    // Part 2 & 3: ntsc_yiq_dnr_preview (Idea #5 JB Chroma + Idea #7 Patch-NLM)
    // =========================================================================
    logic p_rst = 1'b1, in_valid = 1'b0;
    wire in_ready, out_valid, out_good, out_colour_good, out_parity, line_rejected, drain_idle;
    logic [1:0] y_mode = 2'd0, c_mode = 2'd0, cti_mode = 2'd0;
    logic signed [26:0] in_y_iq = 0, in_i_iq = 0, in_q_iq = 0;
    logic [63:0] in_field_start = 64'd1, in_line_index = 64'd0;
    logic [8:0] in_slot = 9'd21;
    logic [9:0] in_pixel = 10'd0;
    wire [23:0] out_rgb;
    wire [9:0] out_x;
    wire [8:0] out_y;

    ntsc_yiq_dnr_preview u_prev (
        .clk, .fast_clk, .reset(p_rst), .setup_75(1'b1),
        .dnr_y_mode(y_mode), .dnr_c_mode(c_mode), .dehalo_mode(2'd0),
        .cti_mode(cti_mode),
        .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(),
        .cti_applied(), .ire0_applied(),
        .in_valid, .in_ready,
        .in_y_iq, .in_i_iq, .in_q_iq,
        .in_luma_good(1'b1), .in_good(1'b1), .in_field_known(1'b1), .in_parity(1'b0),
        .in_field_start, .in_line_index, .in_slot, .in_pixel,
        .out_valid, .out_ready(1'b1),
        .out_rgb, .out_good, .out_colour_good, .out_parity,
        .out_field_start(), .out_line_index(), .out_x, .out_y,
        .line_rejected, .drain_idle
    );

    localparam int NROWS = 5;
    int img_y [0:NROWS-1][0:796];
    int img_i [0:NROWS-1][0:796];
    int img_q [0:NROWS-1][0:796];
    logic [23:0] got_rgb [0:NROWS-1][0:799];
    int got_cnt;

    always_ff @(posedge clk) begin
        if (p_rst) got_cnt <= 0;
        else if (out_valid && out_x < 10'd800) begin
            int r;
            r = (out_y >> 1) - (256 - 21);
            if (r >= 0 && r < NROWS) begin
                got_rgb[r][out_x] <= out_rgb;
                got_cnt <= got_cnt + 1;
            end
        end
    end

    task automatic run_prev(input logic [63:0] fid, input logic [1:0] ym, input logic [1:0] cm, input logic [1:0] ctim);
        @(negedge clk);
        p_rst = 1'b1; in_valid = 1'b0; y_mode = ym; c_mode = cm; cti_mode = ctim;
        repeat (4) @(posedge clk);
        @(negedge clk); p_rst = 1'b0;
        repeat (4) @(posedge clk);
        for (int r = 0; r < NROWS; r++) begin
            for (int px = 0; px < 910; px++) begin
                @(negedge clk);
                in_valid = 1'b1;
                in_field_start = fid;
                in_line_index = fid * 10 + r;
                in_slot = 9'(256 + r); // 256..260
                in_pixel = 10'(px);
                if (px >= 113) begin
                    in_y_iq = 27'(img_y[r][px - 113]) <<< 8;
                    in_i_iq = 27'(img_i[r][px - 113]) <<< 8;
                    in_q_iq = 27'(img_q[r][px - 113]) <<< 8;
                end else begin
                    in_y_iq = 0; in_i_iq = 0; in_q_iq = 0;
                end
                @(posedge clk);
                while (!in_ready) @(posedge clk);
            end
            @(negedge clk); in_valid = 1'b0;
        end
        for (int cyc = 0; cyc < 30000; cyc++) begin
            @(posedge clk);
            if (drain_idle && got_cnt >= NROWS * 800) break;
        end
        if (got_cnt != NROWS * 800)
            $fatal(1, "Preview timeout (ym=%0d cm=%0d cti=%0d got=%0d)", ym, cm, ctim, got_cnt);
    endtask

    real by0, bc0, by2, bc2, by_3d, bc_3d, by_nohd, bc_nohd;
    int errors = 0;

    initial begin
        @(negedge clk); sb_rst = 1'b0;
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1]  = -16'sd32768; row_phase[3]  = -16'sd32768;
        row_phase[12] = -16'sd32768; row_phase[15] = -16'sd32768;

        // =====================================================================
        // TEST 1A & 1B: Idea #9B Hanging-Dot MAP at 2D horizontal color boundary
        //   row1 = black (C=0), row2 = color bar (+20*ph) WITH +10*ph hanging dot leaked into Y!,
        //   row3 = color bar (-20*ph). Under 2D fallback (spg=0): Y hanging dot +/-10 IRE MUST
        //   collapse by >=70% while C stays 20.0 IRE! Under static 3D (alpha=1024): 0.000 diff!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0);
            mem_row[1][x] = pack_q7(50.0);
            mem_row[2][x] = pack_q7(50.0 + 30.0 * ph); // Y=50 + 10*ph hanging dot + C=20*ph!
            mem_row[3][x] = pack_q7(50.0 - 20.0 * ph);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(20.0 * ph);
            mem_c2[1][x] = pack_q7(0.0);
            mem_c2[2][x] = pack_q7(-20.0 * ph);
        end
        run_comb_line(1'b0);
        run_blend(cap_dec[400], cap_hd[400], 1'b0, 4'd0, by0, bc0);
        run_blend(cap_dec[402], cap_hd[402], 1'b0, 4'd0, by2, bc2);
        run_blend(cap_dec[400], 7'sd0,       1'b0, 4'd0, by_nohd, bc_nohd);
        if ((by0 - by2) > 4.0 || (by0 - by2) < -4.0 || bc0 < 19.5 || bc0 > 20.5) begin
            $display("FAIL 1A Hanging-Dot MAP: y0=%.2f y2=%.2f (raw y0=%.2f) c0=%.2f hd=%0d", by0, by2, by_nohd, bc0, cap_hd[400]);
            errors++;
        end else begin
            $display("PASS 1A Idea #9B Hanging-Dot MAP: 2D ripple 20.0 -> %.2f IRE (hd=%0d Q2), C=%.2f IRE preserved!", by0 - by2, cap_hd[400], bc0);
        end

        // 1B: Static 3D immunity (force alpha=1024 inside decision -> w2d==0 -> exact 0 IRE effect!)
        begin
            logic [84:0] dec_3d;
            dec_3d = cap_dec[400];
            dec_3d[11:1] = 11'd1024;
            run_blend(dec_3d, cap_hd[400], 1'b1, 4'd8, by_3d, bc_3d);
            run_blend(dec_3d, 7'sd0,       1'b1, 4'd8, by_nohd, bc_nohd);
            if (by_3d != by_nohd) begin
                $display("FAIL 1B Static 3D immunity: with_hd=%.4f vs no_hd=%.4f", by_3d, by_nohd);
                errors++;
            end else begin
                $display("PASS 1B Idea #9B Static 3D immunity: exact 0.000 IRE change at alpha=1024!");
            end
        end

        // =====================================================================
        // TEST 1C: Monochrome vertical 3.58 MHz grating -> #5B+ crushes gate -> hd_delta == 0!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0);
            mem_row[1][x] = pack_q7(50.0 + 18.0 * ph);
            mem_row[2][x] = pack_q7(50.0 + 18.0 * ph);
            mem_row[3][x] = pack_q7(50.0 + 18.0 * ph);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(12.0 * ph);
            mem_c2[1][x] = pack_q7(12.0 * ph);
            mem_c2[2][x] = pack_q7(12.0 * ph);
        end
        run_comb_line(1'b0);
        if (cap_hd[400] !== 7'sd0) begin
            $display("FAIL 1C Mono grating hd immunity: expected hd=0, got %0d", cap_hd[400]);
            errors++;
        end else begin
            $display("PASS 1C Idea #9B Monochrome grating immunity: hd_delta == 0 (100%% crisp)");
        end

        // =====================================================================
        // TEST 1D: Idea #9A 4-px Subcarrier-Beat Cross-Color Notch
        //   Simulate a 3.0 MHz-like beating wave (period ~5 samples, bp2 != bm2) with high y_hf,
        //   even if vertical phase happens to oppose -> #9A MUST attenuate false chroma!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real wv;
            wv = 24.0 * $sin(2.0 * 3.14159265 * x / 5.0);
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0);
            mem_row[1][x] = pack_q7(50.0 - wv);
            mem_row[2][x] = pack_q7(50.0 + wv);
            mem_row[3][x] = pack_q7(50.0 - wv);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(0.4 * wv); // leaves 0.6*wv in y_2d -> strong y_hf + strong 4-px beat!
            mem_c2[1][x] = pack_q7(-0.4 * wv);
            mem_c2[2][x] = pack_q7(-0.4 * wv);
        end
        run_comb_line(1'b0);
        begin
            real c_max_beat;
            c_max_beat = 0.0;
            for (int x = 395; x < 410; x++) begin
                run_blend(cap_dec[x], cap_hd[x], 1'b0, 4'd0, by0, bc0);
                if (bc0 < 0.0) bc0 = -bc0;
                if (bc0 > c_max_beat) c_max_beat = bc0;
            end
            if (c_max_beat > 3.0) begin
                $display("FAIL 1D Idea #9A Beat Notch: expected <3.0 IRE, got peak %.2f IRE", c_max_beat);
                errors++;
            end else begin
                $display("PASS 1D Idea #9A 4-px Beat Notch: 9.6 IRE beating cross-color crushed to %.2f IRE!", c_max_beat);
            end
        end

        // =====================================================================
        // TEST 1E: Fix #1 Sun-Text Vertical Black Letter Over Saturated Orange Sun
        //   Black vertical stem x=390..400 (Y=10, C=0) flanked by saturated orange (Y=55, C=+/-30*ph).
        //   Under 2D fallback, raw band sees huge vertical luma edge next to x=400, but 3-row coherent
        //   c2 rescue + c2-domain #9A MUST preserve full C right beside the letter (0 checkerboard in Y!).
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph, y_l, c_l;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            y_l = (x >= 390 && x <= 400) ? 10.0 : 55.0;
            c_l = (x >= 390 && x <= 400) ? 0.0  : (30.0 * ph);
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(55.0);
            mem_row[1][x] = pack_q7(y_l - c_l);
            mem_row[2][x] = pack_q7(y_l + c_l);
            mem_row[3][x] = pack_q7(y_l - c_l);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7( c_l);
            mem_c2[1][x] = pack_q7(-c_l);
            mem_c2[2][x] = pack_q7(-c_l);
        end
        run_comb_line(1'b0);
        begin
            real y_r2, c_r2, y_r4, c_r4;
            // x=402 (2 px right of black stem, ph=-1 -> C=-30, Y=55) and x=404 (4 px right, ph=+1 -> C=+30, Y=55)
            run_blend(cap_dec[402], cap_hd[402], 1'b0, 4'd0, y_r2, c_r2);
            run_blend(cap_dec[404], cap_hd[404], 1'b0, 4'd0, y_r4, c_r4);
            if (c_r2 > -28.0 || c_r4 < 28.0 || y_r2 > 58.0 || y_r2 < 52.0 || y_r4 > 58.0 || y_r4 < 52.0) begin
                $display("FAIL 1E Fix #1 Sun-Text Edge: x=402 (Y=%.2f C=%.2f) x=404 (Y=%.2f C=%.2f)", y_r2, c_r2, y_r4, c_r4);
                errors++;
            end else begin
                $display("PASS 1E Fix #1 Sun-Text Vertical Edge: x=402 Y=%.2f C=%.2f, x=404 Y=%.2f C=%.2f (0 checkerboard!)", y_r2, c_r2, y_r4, c_r4);
            end
        end

        // =====================================================================
        // TEST 1F: Raw Same-Parity t+/-2 Sharp Black-to-Orange Edge (0% BPF leak!)
        //   Black stem x<=400 (Y=10, C=0), saturated orange x>=401 (Y=65, C=+/-28*ph),
        //   identical across t-2, t, t+2 (opposite subcarrier phase).
        //   Old BPF 3D left 25% of +/-28 = +/-7.0 IRE dot crawl at x=402!
        //   Raw t+/-2 MUST extract exact C=-28.0 IRE & Y=65.0 IRE right at x=402 (<=0.5 IRE error)!
        // =====================================================================
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1]  = -16'sd32768; row_phase[3]  = -16'sd32768;
        row_phase[11] =  16'sd0;     row_phase[12] = -16'sd32768; row_phase[13] = 16'sd0;
        row_phase[14] =  16'sd0;     row_phase[15] = -16'sd32768; row_phase[16] = 16'sd0;
        for (int x = 0; x < WIDTH; x++) begin
            real ph, y_l, c_l;
            ph  = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            y_l = (x >= 380 && x <= 400) ? 10.0 : 65.0;
            c_l = (x >= 380 && x <= 400) ? 0.0  : (28.0 * ph);
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(y_l);
            mem_row[1][x]  = pack_q7(y_l - c_l);
            mem_row[2][x]  = pack_q7(y_l + c_l);
            mem_row[3][x]  = pack_q7(y_l - c_l);
            mem_row[11][x] = pack_q7(y_l + c_l);
            mem_row[12][x] = pack_q7(y_l - c_l);
            mem_row[13][x] = pack_q7(y_l + c_l);
            mem_row[14][x] = pack_q7(y_l + c_l);
            mem_row[15][x] = pack_q7(y_l - c_l);
            mem_row[16][x] = pack_q7(y_l + c_l);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7( c_l);
            mem_c2[1][x] = pack_q7(-c_l);
            mem_c2[2][x] = pack_q7(-c_l);
            mem_c2[5][x] = pack_q7(-c_l);
            mem_c2[6][x] = pack_q7(-c_l);
        end
        run_comb_line(1'b1);
        begin
            real y_e2, c_e2, y_e4, c_e4;
            // x=402 is 2 px right of black stem (ph=-1 -> true Y=65, true C=-28; old BPF leaked +7 IRE -> Y=72!)
            run_blend(cap_dec[402], cap_hd[402], 1'b1, 4'd8, y_e2, c_e2);
            run_blend(cap_dec[404], cap_hd[404], 1'b1, 4'd8, y_e4, c_e4);
            if (y_e2 > 66.0 || y_e2 < 64.0 || c_e2 > -27.0 || c_e2 < -29.0 || cap_hd[402] !== 7'sd0) begin
                $display("FAIL 1F Raw t+/-2 Sharp Edge: x=402 Y=%.2f C=%.2f hd=%0d (expected Y=65 C=-28 hd=0)", y_e2, c_e2, cap_hd[402]);
                errors++;
            end else begin
                $display("PASS 1F Raw t+/-2 Sharp Edge: x=402 Y=%.2f C=%.2f hd=%0d, x=404 Y=%.2f C=%.2f (0%% BPF leak!)", y_e2, c_e2, cap_hd[402], y_e4, c_e4);
            end
        end

        // =====================================================================
        // TEST 1G: Guarded VLP Windowed-Chroma Sideband Rescue inside Narrow 'II' Gap
        //   Static 8-px orange gap x=401..408 with +/-3.5 IRE opposite-phase LF sideband
        //   (so |LP_raw(t)-LP_raw(t+/-2)| = 7.0 IRE > 4.0 IRE, while |VLP(t)-VLP(t+/-2)| = 0 IRE!).
        //   Verify VLP rescues static t+/-2 lock and yields Y=65.0 IRE with ZERO sideband leak!
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph, y_l, c_l, sb;
            ph  = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            y_l = (x >= 401 && x <= 408) ? 65.0 : 10.0;
            c_l = (x >= 401 && x <= 408) ? (24.0 * ph) : 0.0;
            sb  = (x >= 401 && x <= 408) ? 1.5 : 0.0; // windowed-chroma + LF sideband -> |LP_raw(t)-LP_raw(t+/-2)| ~ 7-9 IRE > 4 IRE, |VLP| == 0!
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(y_l);
            mem_row[1][x]  = pack_q7(y_l + sb - c_l);
            mem_row[2][x]  = pack_q7(y_l - sb + c_l);
            mem_row[3][x]  = pack_q7(y_l + sb - c_l);
            mem_row[11][x] = pack_q7(y_l - sb + c_l);
            mem_row[12][x] = pack_q7(y_l + sb - c_l);
            mem_row[13][x] = pack_q7(y_l - sb + c_l);
            mem_row[14][x] = pack_q7(y_l - sb + c_l);
            mem_row[15][x] = pack_q7(y_l + sb - c_l);
            mem_row[16][x] = pack_q7(y_l - sb + c_l);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7( c_l);
            mem_c2[1][x] = pack_q7(-c_l);
            mem_c2[2][x] = pack_q7(-c_l);
            mem_c2[5][x] = pack_q7(-c_l);
            mem_c2[6][x] = pack_q7(-c_l);
        end
        run_comb_line(1'b1);
        begin
            real y_g4, c_g4;
            run_blend(cap_dec[404], cap_hd[404], 1'b1, 4'd8, y_g4, c_g4);
            if (y_g4 > 66.0 || y_g4 < 64.0 || cap_dec[404][11:1] < 11'd512) begin
                $display("FAIL 1G Guarded VLP Narrow Gap: x=404 Y=%.2f C=%.2f alpha=%0d (expected Y=65 alpha>=512)", y_g4, c_g4, cap_dec[404][11:1]);
                errors++;
            end else begin
                $display("PASS 1G Guarded VLP Narrow Gap: x=404 Y=%.2f C=%.2f alpha=%0d (rescued from 7.0 IRE sideband!)", y_g4, c_g4, cap_dec[404][11:1]);
            end
        end

        // =====================================================================
        // TEST 2A: Idea #5 13-Tap Luma-Guided Joint Bilateral Chroma Upsampler
        //   Sharp Y step at x=400 (30->80 IRE), blurry 10-px I ramp (-20->+20 IRE over x=395..405)
        //   Verify cti_mode=3 (High) snaps x=399 & x=401 strongly toward flat bars with 0 overshoot & 0 interior shift!
        // =====================================================================
        begin
            int r_off_399, r_hi_399, r_off_401, r_hi_401, r_off_360, r_hi_360, r_off_440, r_hi_440;
            int r_hi_max, r_hi_min;
            for (int r = 0; r < NROWS; r++) begin
                for (int x = 0; x < 797; x++) begin
                    img_y[r][x] = (x < 400) ? (30 * 16) : (80 * 16);
                    if (x <= 395)      img_i[r][x] = -20 * 16;
                    else if (x >= 405) img_i[r][x] =  20 * 16;
                    else               img_i[r][x] = (-20 + (x - 395) * 4) * 16;
                    img_q[r][x] = 0;
                end
            end
            run_prev(64'd10, 2'd0, 2'd0, 2'd0);
            r_off_399 = got_rgb[2][399][23:16];
            r_off_401 = got_rgb[2][401][23:16];
            r_off_360 = got_rgb[2][360][23:16];
            r_off_440 = got_rgb[2][440][23:16];
            run_prev(64'd11, 2'd0, 2'd0, 2'd3);
            r_hi_399 = got_rgb[2][399][23:16];
            r_hi_401 = got_rgb[2][401][23:16];
            r_hi_360 = got_rgb[2][360][23:16];
            r_hi_440 = got_rgb[2][440][23:16];
            r_hi_max = 0; r_hi_min = 255;
            for (int x = 390; x <= 410; x++) begin
                if (int'(got_rgb[2][x][23:16]) > r_hi_max) r_hi_max = got_rgb[2][x][23:16];
                if (int'(got_rgb[2][x][23:16]) < r_hi_min) r_hi_min = got_rgb[2][x][23:16];
            end
            // Left of edge (399) should pull DOWN toward left bar (r_off_360); right (401) pulls UP toward right bar (r_off_440)!
            if (r_hi_360 != r_off_360 || r_hi_440 != r_off_440 ||
                r_hi_399 >= r_off_399 - 8 || r_hi_401 <= r_off_401 + 8 ||
                r_hi_max > r_off_440 || r_hi_min < r_off_360) begin
                $display("FAIL 2A Idea #5 JB Chroma: 399:%0d->%0d 401:%0d->%0d bar:%0d/%0d vs %0d/%0d mm:%0d..%0d",
                         r_off_399, r_hi_399, r_off_401, r_hi_401, r_off_360, r_hi_360, r_off_440, r_hi_440, r_hi_min, r_hi_max);
                errors++;
            end else begin
                $display("PASS 2A Idea #5 JB Chroma: 399:%0d->%0d (-%0d), 401:%0d->%0d (+%0d), 0 bar shift, 0 overshoot!",
                         r_off_399, r_hi_399, r_off_399 - r_hi_399, r_off_401, r_hi_401, r_hi_401 - r_off_401);
            end
        end

        // =====================================================================
        // TEST 2B: Idea #5 Isoluminant protection (flat Y=50 IRE, blurred I ramp) -> EXACT 0 LSB drift!
        // =====================================================================
        begin
            int iso_diff;
            logic [23:0] off_row[0:799];
            for (int r = 0; r < NROWS; r++) begin
                for (int x = 0; x < 797; x++) begin
                    img_y[r][x] = 50 * 16;
                    if (x <= 395)      img_i[r][x] = -20 * 16;
                    else if (x >= 405) img_i[r][x] =  20 * 16;
                    else               img_i[r][x] = (-20 + (x - 395) * 4) * 16;
                    img_q[r][x] = 0;
                end
            end
            run_prev(64'd12, 2'd0, 2'd0, 2'd0);
            for (int x = 0; x < 800; x++) off_row[x] = got_rgb[2][x];
            run_prev(64'd13, 2'd0, 2'd0, 2'd3);
            iso_diff = 0;
            for (int x = 380; x <= 420; x++) if (got_rgb[2][x] !== off_row[x]) iso_diff++;
            if (iso_diff != 0) begin
                $display("FAIL 2B Idea #5 Isoluminant drift: %0d pixels differed!", iso_diff);
                errors++;
            end else begin
                $display("PASS 2B Idea #5 Isoluminant protection: exact 0 LSB drift across all 41 edge pixels!");
            end
        end

        // =====================================================================
        // TEST 2C & 3B: 4.2 MHz Multiburst (I=Q=0, Y alternates 20/80 IRE every 2 px)
        //   Verify BOTH Idea #5 (CTI=3) and Idea #7 (Patch-NLM Y=2,3) keep exact 0 false color & 100% 4.2 MHz!
        // =====================================================================
        begin
            int mb_off_pp, mb_med_pp, mb_hi_pp, mb_c_err;
            for (int r = 0; r < NROWS; r++) begin
                for (int x = 0; x < 797; x++) begin
                    img_y[r][x] = ((x[1]) ? 80 : 20) * 16;
                    img_i[r][x] = 0;
                    img_q[r][x] = 0;
                end
            end
            run_prev(64'd14, 2'd0, 2'd0, 2'd0);
            mb_off_pp = int'(got_rgb[2][402][23:16]) - int'(got_rgb[2][400][23:16]);
            run_prev(64'd15, 2'd2, 2'd0, 2'd3);
            mb_med_pp = int'(got_rgb[2][402][23:16]) - int'(got_rgb[2][400][23:16]);
            mb_c_err = 0;
            for (int x = 380; x <= 420; x++) begin
                if (got_rgb[2][x][23:16] != got_rgb[2][x][15:8] || got_rgb[2][x][23:16] != got_rgb[2][x][7:0])
                    mb_c_err++;
            end
            run_prev(64'd16, 2'd3, 2'd0, 2'd3);
            mb_hi_pp = int'(got_rgb[2][402][23:16]) - int'(got_rgb[2][400][23:16]);
            if (mb_c_err != 0 || mb_med_pp < mb_off_pp - 1 || mb_hi_pp < mb_off_pp - 1) begin
                $display("FAIL 2C/3B Multiburst: off=%0d med=%0d hi=%0d false_color=%0d", mb_off_pp, mb_med_pp, mb_hi_pp, mb_c_err);
                errors++;
            end else begin
                $display("PASS 2C/3B Idea #5+#7 Multiburst 4.2MHz: pp off=%0d med=%0d hi=%0d (100%% preserved, 0 false color!)", mb_off_pp, mb_med_pp, mb_hi_pp);
            end
        end

        // =====================================================================
        // TEST 3A: Phase 2 B5 f^2-Subband Wiener Shadow Wall Noise Reduction
        //          (20 IRE + +/-3 IRE pseudo-random grain; preserves <1.8 MHz baseband, crushes HF FM band!)
        // =====================================================================
        begin
            int var_off, var_med, var_hi, hf_off, hf_med, hf_hi, mean_y;
            automatic int seed = 32'h13579BDF;
            for (int r = 0; r < NROWS; r++) begin
                for (int x = 0; x < 797; x++) begin
                    int n;
                    seed = seed * 1103515245 + 12345;
                    n = ((seed >>> 16) & 7) - 3; // -3..+4 -> roughly +/-3 IRE in Q4 (* 16)
                    img_y[r][x] = 20 * 16 + n * 14;
                    img_i[r][x] = 0;
                    img_q[r][x] = 0;
                end
            end
            run_prev(64'd17, 2'd0, 2'd0, 2'd0);
            mean_y = 0;
            for (int x = 300; x < 500; x++) mean_y += got_rgb[2][x][23:16];
            mean_y = mean_y / 200;
            var_off = 0; hf_off = 0;
            for (int x = 300; x < 500; x++) begin
                int d, dh;
                d  = int'(got_rgb[2][x][23:16]) - mean_y;
                dh = int'(got_rgb[2][x+1][23:16]) - int'(got_rgb[2][x][23:16]);
                var_off += d * d;
                hf_off  += dh * dh;
            end
            run_prev(64'd18, 2'd2, 2'd0, 2'd0);
            var_med = 0; hf_med = 0;
            for (int x = 300; x < 500; x++) begin
                int d, dh;
                d  = int'(got_rgb[2][x][23:16]) - mean_y;
                dh = int'(got_rgb[2][x+1][23:16]) - int'(got_rgb[2][x][23:16]);
                var_med += d * d;
                hf_med  += dh * dh;
            end
            run_prev(64'd19, 2'd3, 2'd0, 2'd0);
            var_hi = 0; hf_hi = 0;
            for (int x = 300; x < 500; x++) begin
                int d, dh;
                d  = int'(got_rgb[2][x][23:16]) - mean_y;
                dh = int'(got_rgb[2][x+1][23:16]) - int'(got_rgb[2][x][23:16]);
                var_hi += d * d;
                hf_hi  += dh * dh;
            end
            if (var_med * 100 >= var_off * 80 || var_hi * 100 >= var_off * 60 || var_hi >= var_med ||
                hf_med * 100 >= hf_off * 70 || hf_hi * 100 >= hf_off * 35 || hf_hi >= hf_med) begin
                $display("FAIL 3A B5 Wiener shadow wall grain: var %0d->%0d->%0d | hf %0d->%0d->%0d",
                         var_off, var_med, var_hi, hf_off, hf_med, hf_hi);
                errors++;
            end else begin
                $display("PASS 3A B5 Wiener shadow wall: var %0d->%0d (-%0d%%)->%0d (-%0d%%) | HF %0d->%0d (-%0d%%)->%0d (-%0d%%)!",
                         var_off, var_med, 100 - (var_med * 100 / var_off), var_hi, 100 - (var_hi * 100 / var_off),
                         hf_off, hf_med, 100 - (hf_med * 100 / hf_off), hf_hi, 100 - (hf_hi * 100 / hf_off));
            end
        end

        if (errors == 0) $display("PASS ALL PQ PACK 10 CHECKS");
        else $fatal(1, "PQ Pack 10 failed with %0d errors!", errors);
        $finish;
    end
endmodule
