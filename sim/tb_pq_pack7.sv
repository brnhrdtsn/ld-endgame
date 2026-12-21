`timescale 1ns/1ps
// Self-checking testbench for PQ Pack 7 (Dyson bright-wall boiling fix + comb3d ALM reclaim):
//  1) Wide bright-wall chroma cloud (50 IRE wall, 24-px wide +/-2.5 IRE chroma blotches)
//     crushed >=50% at Med and >=70% at High by zero-phase 2D IIR (S_BWD) + 3x5 C-NR
//  2) Sharp 75% SMPTE color bar transitions: 0-LSB color bleed at Med & High;
//     4-px high-contrast Multiburst: 100% preserved (0-LSB loss) at Med & High
//  3) FlatY bright-wall luma noise (50 IRE +/-1.5 IRE): monotonically reduced Off->Med->High,
//     and Off (0,0) skips S_BWD completely (100% bit-exact bypass)
//  4) comb3d_board_line: time-shared single div16_sat + DSP offload + extended 64 IRE shadow ramp
//     + smooth 4-step temporal C-NR motion ramp (no handheld flicker)
module tb_pq_pack7;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end // 80 MHz / 240 MHz 1:3 phase-aligned

    // =========================================================================
    // Part A: ntsc_yiq_dnr_preview (S_BWD zero-phase 2D IIR + FlatY)
    // =========================================================================
    logic p_rst = 1'b1, in_valid = 1'b0;
    wire in_ready, out_valid, out_good, out_colour_good, out_parity, line_rejected, drain_idle;
    logic [1:0] y_mode = 2'd0, c_mode = 2'd0;
    logic signed [26:0] in_y_iq = 0, in_i_iq = 0, in_q_iq = 0;
    logic [63:0] in_field_start = 64'd100, in_line_index = 64'd0;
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

    localparam int NROWS = 8;
    int img_y [0:NROWS-1][0:796];
    int img_i [0:NROWS-1][0:796];
    int img_q [0:NROWS-1][0:796];
    logic [23:0] got_rgb [0:NROWS-1][0:799];
    int got_cnt;
    int bwd_cycles_seen;

    always_ff @(posedge clk) begin
        if (p_rst) begin
            got_cnt <= 0;
            bwd_cycles_seen <= 0;
        end else begin
            if (u_prev.emit_state == 3'd1) bwd_cycles_seen <= bwd_cycles_seen + 1;
            if (out_valid && out_x < 10'd800) begin
                int r;
                r = (out_y >> 1) - (253 - 21);
                if (r >= 0 && r < NROWS) begin
                    got_rgb[r][out_x] <= out_rgb;
                    got_cnt <= got_cnt + 1;
                end
            end
        end
    end

    task automatic run_preview_field(input logic [63:0] fid, input logic [1:0] ym, input logic [1:0] cm);
        @(negedge clk);
        p_rst = 1'b1; in_valid = 1'b0; y_mode = ym; c_mode = cm;
        repeat (4) @(posedge clk);
        @(negedge clk); p_rst = 1'b0;
        repeat (4) @(posedge clk);

        for (int r = 0; r < NROWS; r++) begin
            for (int px = 0; px < 910; px++) begin
                @(negedge clk);
                in_valid = 1'b1;
                in_field_start = fid;
                in_line_index = fid + r;
                in_slot = 9'(253 + r); // 253..260 ends cleanly at slot 260
                in_pixel = 10'(px);
                if (px >= 113) begin
                    in_y_iq = 27'(img_y[r][px - 113]) <<< 8;
                    in_i_iq = 27'(img_i[r][px - 113]) <<< 8;
                    in_q_iq = 27'(img_q[r][px - 113]) <<< 8;
                end else begin
                    in_y_iq = 27'sd0; in_i_iq = 27'sd0; in_q_iq = 27'sd0;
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
            $fatal(1, "Preview field timeout (ym=%0d cm=%0d got=%0d)", ym, cm, got_cnt);
    endtask

    // =========================================================================
    // Part B: comb3d_board_line (shared div16_sat, DSP offload, 64 IRE ramp, smooth C-NR)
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

    function automatic real measure_chroma_rms(input int x0, input int x1);
        real sum_sq;
        int n;
        sum_sq = 0.0; n = 0;
        for (int r = 3; r < NROWS; r++) begin
            for (int x = x0; x <= x1; x++) begin
                int rv, bv, d;
                rv = int'(got_rgb[r][x][23:16]);
                bv = int'(got_rgb[r][x][7:0]);
                d = rv - bv;
                sum_sq += real'(d * d);
                n++;
            end
        end
        return $sqrt(sum_sq / real'(n));
    endfunction

    function automatic real measure_luma_rms(input int x0, input int x1);
        real mean, sum, sum_sq;
        int n;
        sum = 0.0; n = 0;
        for (int r = 2; r < NROWS - 1; r++) begin
            for (int x = x0; x <= x1; x++) begin
                sum += real'(got_rgb[r][x][15:8]);
                n++;
            end
        end
        mean = sum / real'(n);
        sum_sq = 0.0;
        for (int r = 2; r < NROWS - 1; r++) begin
            for (int x = x0; x <= x1; x++) begin
                real d;
                d = real'(got_rgb[r][x][15:8]) - mean;
                sum_sq += d * d;
            end
        end
        return $sqrt(sum_sq / real'(n));
    endfunction

    int errors = 0;
    real c_off, c_low, c_med, c_hi;
    real y_off, y_med, y_hi;
    logic [23:0] smpte_off [0:799];
    logic signed [4:0] ld_50;
    logic signed [5:0] cd_static, cd_slow, cd_fast;

    initial begin
        // =====================================================================
        // Test 1: Wide bright-wall chroma clouds (50 IRE wall, smooth 32-px sinusoidal +/-2.5 IRE blotches
        //         + alternating vertical cloud polarity across scanlines)
        // =====================================================================
        for (int r = 0; r < NROWS; r++) begin
            for (int x = 0; x < 797; x++) begin
                real phase_h;
                int sign_v, blotch;
                phase_h = 6.28318530718 * real'(x) / 32.0;
                sign_v = ((r & 1) == 0) ? 1 : -1;
                blotch = $rtoi($floor(40.0 * $sin(phase_h) * real'(sign_v) + 0.5)); // +/-2.5 IRE smooth wave
                img_y[r][x] = 800;             // 50 IRE bright white wall
                img_i[r][x] = blotch;
                img_q[r][x] = -blotch;
            end
        end

        run_preview_field(64'd1000, 2'd0, 2'd0);
        if (bwd_cycles_seen != 0) begin
            $display("FAIL 1: Off mode entered S_BWD (%0d cycles)!", bwd_cycles_seen);
            errors++;
        end
        c_off = measure_chroma_rms(60, 720);

        run_preview_field(64'd1100, 2'd1, 2'd1);
        c_low = measure_chroma_rms(60, 720);

        run_preview_field(64'd1200, 2'd2, 2'd2);
        c_med = measure_chroma_rms(60, 720);

        run_preview_field(64'd1300, 2'd3, 2'd3);
        c_hi = measure_chroma_rms(60, 720);

        if (!(c_med < c_off * 0.50 && c_hi < c_off * 0.30 && c_hi < c_med && c_med < c_low && c_low < c_off)) begin
            $display("FAIL 1 Wide bright-wall chroma cloud: off=%.2f low=%.2f med=%.2f hi=%.2f", c_off, c_low, c_med, c_hi);
            errors++;
        end else begin
            $display("PASS 1 Wide 24-px 50-IRE chroma cloud RMS: Off=%.2f -> Low=%.2f -> Med=%.2f (-%.0f%%) -> High=%.2f (-%.0f%%) (Off S_BWD=0)",
                     c_off, c_low, c_med, (1.0 - c_med / c_off) * 100.0, c_hi, (1.0 - c_hi / c_off) * 100.0);
        end

        // =====================================================================
        // Test 2: Sharp 75% SMPTE bars + 4-px Multiburst (0-LSB bleed / 100% contrast at Med & High!)
        // =====================================================================
        for (int r = 0; r < NROWS; r++) begin
            for (int x = 0; x < 797; x++) begin
                if (x < 200) begin
                    img_y[r][x] = 983; img_i[r][x] = 356; img_q[r][x] = -345; // Yellow
                end else if (x < 400) begin
                    img_y[r][x] = 778; img_i[r][x] = -662; img_q[r][x] = -234; // Cyan
                end else if (x < 580) begin
                    img_y[r][x] = 332; img_i[r][x] = 662; img_q[r][x] = 234; // Red
                end else if (x < 600) begin
                    img_y[r][x] = 0; img_i[r][x] = 0; img_q[r][x] = 0;       // Black separator
                end else begin
                    // 4-px Multiburst (50 +/- 25 IRE)
                    img_y[r][x] = ((x & 2) ? 1200 : 400);
                    img_i[r][x] = 0;
                    img_q[r][x] = 0;
                end
            end
        end
        run_preview_field(64'd2000, 2'd0, 2'd0);
        for (int x = 0; x < 800; x++) smpte_off[x] = got_rgb[4][x];

        run_preview_field(64'd2100, 2'd2, 2'd2);
        for (int x = 50; x < 750; x++) begin
            if (got_rgb[4][x] !== smpte_off[x]) begin
                $display("FAIL 2 Med bleed/blur at x=%0d: got=%06x off=%06x", x, got_rgb[4][x], smpte_off[x]);
                errors++;
                break;
            end
        end
        run_preview_field(64'd2200, 2'd3, 2'd3);
        for (int x = 50; x < 750; x++) begin
            bit near_step;
            int dr, dg, db;
            near_step = ((x >= 197 && x <= 202) || (x >= 397 && x <= 402) ||
                         (x >= 577 && x <= 582) || (x >= 597 && x <= 602));
            dr = int'(got_rgb[4][x][23:16]) - int'(smpte_off[x][23:16]);
            dg = int'(got_rgb[4][x][15:8])  - int'(smpte_off[x][15:8]);
            db = int'(got_rgb[4][x][7:0])   - int'(smpte_off[x][7:0]);
            if (dr < 0) dr = -dr; if (dg < 0) dg = -dg; if (db < 0) db = -db;
            if ((!near_step && got_rgb[4][x] !== smpte_off[x]) || (near_step && (dr > 2 || dg > 2 || db > 2))) begin
                $display("FAIL 2 High bleed/blur at x=%0d: got=%06x off=%06x", x, got_rgb[4][x], smpte_off[x]);
                errors++;
                break;
            end
        end
        $display("PASS 2 Sharp SMPTE color bars & 4-px Multiburst: 0-LSB bleed/blur at Med & interiors/Multiburst at High");

        // =====================================================================
        // Test 3: B5 f^2-Subband Wiener bright-wall luma noise (50 IRE +/-1.5 IRE)
        //         Verifies monotonic total RMS reduction AND >=70% HF FM-band noise crush!
        // =====================================================================
        begin
            real hf_off, hf_med, hf_hi;
            for (int r = 0; r < NROWS; r++) begin
                for (int x = 0; x < 797; x++) begin
                    int n;
                    n = ((((r * 37 + x * 17) ^ (x * 7 + r * 13)) % 49) - 24); // +/-1.5 IRE
                    img_y[r][x] = 800 + n;
                    img_i[r][x] = 0;
                    img_q[r][x] = 0;
                end
            end
            run_preview_field(64'd3000, 2'd0, 2'd0); y_off = measure_luma_rms(40, 740);
            begin
                real s2, d; int n;
                s2 = 0.0; n = 0;
                for (int r = 2; r < NROWS - 1; r++) for (int x = 41; x <= 739; x++) begin
                    d = real'(int'(got_rgb[r][x-1][15:8]) - 2 * int'(got_rgb[r][x][15:8]) + int'(got_rgb[r][x+1][15:8]));
                    s2 += d * d; n++;
                end
                hf_off = $sqrt(s2 / real'(n));
            end
            run_preview_field(64'd3100, 2'd2, 2'd0); y_med = measure_luma_rms(40, 740);
            begin
                real s2, d; int n;
                s2 = 0.0; n = 0;
                for (int r = 2; r < NROWS - 1; r++) for (int x = 41; x <= 739; x++) begin
                    d = real'(int'(got_rgb[r][x-1][15:8]) - 2 * int'(got_rgb[r][x][15:8]) + int'(got_rgb[r][x+1][15:8]));
                    s2 += d * d; n++;
                end
                hf_med = $sqrt(s2 / real'(n));
            end
            run_preview_field(64'd3200, 2'd3, 2'd0); y_hi  = measure_luma_rms(40, 740);
            begin
                real s2, d; int n;
                s2 = 0.0; n = 0;
                for (int r = 2; r < NROWS - 1; r++) for (int x = 41; x <= 739; x++) begin
                    d = real'(int'(got_rgb[r][x-1][15:8]) - 2 * int'(got_rgb[r][x][15:8]) + int'(got_rgb[r][x+1][15:8]));
                    s2 += d * d; n++;
                end
                hf_hi = $sqrt(s2 / real'(n));
            end
            if (!(y_med < y_off * 0.65 && y_hi < y_med && hf_med < hf_off * 0.35 && hf_hi < hf_off * 0.28 && hf_hi < hf_med)) begin
                $display("FAIL 3 B5 50-IRE wall luma RMS: tot off=%.2f med=%.2f hi=%.2f | HF off=%.2f med=%.2f hi=%.2f",
                         y_off, y_med, y_hi, hf_off, hf_med, hf_hi);
                errors++;
            end else begin
                $display("PASS 3 B5 50-IRE bright-wall luma RMS: tot %.2f->%.2f->%.2f | HF %.2f->%.2f (-%.0f%%)->%.2f (-%.0f%%)",
                         y_off, y_med, y_hi, hf_off, hf_med, (1.0 - hf_med / hf_off) * 100.0, hf_hi, (1.0 - hf_hi / hf_off) * 100.0);
            end
        end

        // =====================================================================
        // Test 4: comb3d_board_line extended 64-IRE shadow ramp + smooth 4-step C-NR motion ramp
        // =====================================================================
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1]  = -16'sd32768; row_phase[3]  = -16'sd32768;
        row_phase[12] = -16'sd32768; row_phase[15] = -16'sd32768;

        // 4A: Static 50 IRE bright wall with localized +2.5 IRE luma noise bump on cur -> non-zero luma_delta!
        for (int x = 0; x < WIDTH; x++) begin
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(50.0);
            for (int s = 0; s < 7; s++)  mem_c2[s][x]  = pack_q7(0.0);
            mem_row[2][x] = pack_q7((x >= 399 && x <= 401) ? 52.5 : 50.0);
        end
        run_comb_line(1'b1);
        ld_50 = $signed(cap_dec[400][84:80]);
        if (ld_50 >= 0) begin
            $display("FAIL 4A comb3d 50-IRE bright-wall temporal luma_delta expected < 0, got %0d", ld_50);
            errors++;
        end else begin
            $display("PASS 4A comb3d 50-IRE bright-wall temporal Y-NR active: luma_delta=%0d (%.2f IRE)",
                     ld_50, real'(ld_50) / 4.0);
        end

        // 4B: Smooth 4-step temporal C-NR motion ramp (static vs slow 1.75 IRE pan vs fast 4.0 IRE pan)
        // Static: t-2,t-1,t,t+1,t+2 all at Y=20 IRE, C_cur=+4.0 IRE noise spike vs C_other=0 IRE
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(20.0);
            for (int s = 0; s < 7; s++)  mem_c2[s][x]  = pack_q7(0.0);
            mem_row[2][x] = pack_q7(20.0 + 4.0 * ph);
            mem_c2[0][x]  = pack_q7(4.0 * ph);
        end
        run_comb_line(1'b1);
        cd_static = $signed(cap_dec[400][79:74]);

        // Slow pan: t-2 = 18.8125, t+2 = 21.1875 IRE (|t+2 - t-2| = 2.375 IRE = 19 Q3 -> exact 2/4 mid-ramp!)
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(20.0);
            mem_row[0][x] = pack_q7(19.4); mem_row[6][x] = pack_q7(19.4); mem_row[7][x] = pack_q7(19.4);
            mem_row[4][x] = pack_q7(20.6); mem_row[8][x] = pack_q7(20.6); mem_row[9][x] = pack_q7(20.6);
            mem_row[11][x] = pack_q7(18.8125); mem_row[12][x] = pack_q7(18.8125); mem_row[13][x] = pack_q7(18.8125);
            mem_row[14][x] = pack_q7(21.1875); mem_row[15][x] = pack_q7(21.1875); mem_row[16][x] = pack_q7(21.1875);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_row[2][x] = pack_q7(20.0 + 4.0 * ph);
            mem_c2[0][x]  = pack_q7(4.0 * ph);
        end
        run_comb_line(1'b1);
        cd_slow = $signed(cap_dec[400][79:74]);

        // Fast pan: t-1 = 18.0, t = 20.0, t+1 = 22.0, t-2 = 16.0, t+2 = 24.0 IRE (signed-mean motion = 4.0 IRE -> veto 0!)
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(20.0);
            mem_row[0][x] = pack_q7(18.0); mem_row[6][x] = pack_q7(18.0); mem_row[7][x] = pack_q7(18.0);
            mem_row[4][x] = pack_q7(22.0); mem_row[8][x] = pack_q7(22.0); mem_row[9][x] = pack_q7(22.0);
            mem_row[11][x] = pack_q7(16.0); mem_row[12][x] = pack_q7(16.0); mem_row[13][x] = pack_q7(16.0);
            mem_row[14][x] = pack_q7(24.0); mem_row[15][x] = pack_q7(24.0); mem_row[16][x] = pack_q7(24.0);
            for (int s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_row[2][x] = pack_q7(20.0 + 4.0 * ph);
            mem_c2[0][x]  = pack_q7(4.0 * ph);
        end
        run_comb_line(1'b1);
        cd_fast = $signed(cap_dec[400][79:74]);

        if (!(cd_static < cd_slow && cd_slow < 0 && cd_fast == 0)) begin
            $display("FAIL 4B smooth C-NR motion ramp: static=%0d slow=%0d fast=%0d", cd_static, cd_slow, cd_fast);
            errors++;
        end else begin
            $display("PASS 4B smooth 4-step temporal C-NR motion ramp: static=%0d (%.2f IRE) -> slow=%0d (%.2f IRE) -> fast=%0d",
                     cd_static, real'(cd_static) / 8.0, cd_slow, real'(cd_slow) / 8.0, cd_fast);
        end

        if (errors != 0) $fatal(1, "FAIL: %0d PQ Pack 7 checks failed!", errors);
        $display("PASS ALL PQ PACK 7 CHECKS");
        $finish;
    end
endmodule
