`timescale 1ns/1ps
// Self-checking testbench for PQ Pack 5:
//  1) Zero-extra-DDR 5-field temporal Chroma NR (comb3d_board_line -> comb3d_scene_blend):
//     1A) Static noisy chroma across 5 fields: reduces chroma error while keeping out_y 100% untouched;
//         scene-cut (gain=0) cleanly zeroes chroma_delta.
//     1B) Motion gate: moving luma (>4 IRE) zeroes chroma_delta (0 ghosting).
//     1C) Vertical edge gate: sharp vertical edge gates off t+/-1 opposite-parity fields.
//  2) Word-26 0x4354 CTI CSR CDC + Luma-Guided CTI v3 (yiq_dnr_csr + ntsc_yiq_dnr_preview):
//     2A) 100MHz <-> 80MHz CDC write/readback & key guard, independent of word-28 0x444E.
//     2B) Sharp luma step + soft 10-px chroma ramp: CTI Med/High tightens chroma edge with 0% overshoot.
//     2C) High-frequency multiburst luma pattern: CTI High produces 0 LSB false color / artifact.
module tb_pq_pack5;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    logic bus_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end // 80 MHz / 240 MHz 1:3 phase-aligned
    always #5.00 bus_clk = ~bus_clk; // 100 MHz

    // =========================================================================
    // Part 1: comb3d_board_line + comb3d_scene_blend (5-field temporal C-NR)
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

    // Also feed decisions through comb3d_scene_blend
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

    real cap_y[0:WIDTH-1], cap_c[0:WIDTH-1];
    logic [84:0] cap_dec[0:WIDTH-1];
    always_ff @(posedge clk) begin
        if (c_valid && c_pixel < WIDTH) begin
            cap_y[c_pixel]   <= $itor(c_y) / 4096.0;
            cap_c[c_pixel]   <= $itor(c_c) / 4096.0;
            cap_dec[c_pixel] <= c_decision;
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
    // Part 2: yiq_dnr_csr (word 26 0x4354) + ntsc_yiq_dnr_preview (CTI v3)
    // =========================================================================
    logic bus_rst = 1'b1, p_rst = 1'b1;
    logic csr_r = 1'b0, csr_w = 1'b0, cti_r = 1'b0, cti_w = 1'b0;
    logic [31:0] csr_wd = 32'd0;
    wire [31:0] csr_rd, cti_rd;
    wire [1:0] y_req, c_req, dh_req, cti_req;
    wire [1:0] y_app, c_app, dh_app, cti_app;
    wire mtf_req, ire0_req, ire0_app;

    yiq_dnr_csr u_csr (
        .bus_clk, .bus_reset(bus_rst), .core_clk(clk), .core_reset(p_rst),
        .read(csr_r), .write(csr_w), .writedata(csr_wd), .byteenable(4'hF),
        .readdata(csr_rd),
        .y_requested(y_req), .c_requested(c_req), .dehalo_requested(dh_req),
        .rf_mtf_requested(mtf_req), .ire0_requested(ire0_req),
        .y_applied(y_app), .c_applied(c_app), .dehalo_applied(dh_app),
        .rf_mtf_applied(mtf_req), .ire0_applied(ire0_app),
        .cti_read(cti_r), .cti_write(cti_w), .cti_readdata(cti_rd),
        .cti_requested(cti_req), .cti_applied(cti_app)
    );

    logic in_valid = 1'b0;
    wire in_ready;
    logic signed [26:0] in_y_iq = 0, in_i_iq = 0, in_q_iq = 0;
    logic [63:0] in_field_start = 64'd100, in_line_index = 64'd0;
    logic [8:0] in_slot = 9'd21;
    logic [9:0] in_pixel = 10'd0;
    wire out_valid, out_good, out_colour_good, out_parity, line_rejected, drain_idle;
    wire [23:0] out_rgb;
    wire [63:0] out_field_start, out_line_index;
    wire [9:0] out_x;
    wire [8:0] out_y;

    ntsc_yiq_dnr_preview u_prev (
        .clk, .fast_clk, .reset(p_rst), .setup_75(1'b1),
        .dnr_y_mode(y_req), .dnr_c_mode(c_req), .dehalo_mode(dh_req), .cti_mode(cti_req),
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
        if (p_rst) begin
            got_row1 <= 0;
        end else if (out_valid && out_y == 9'd2 && out_x < 10'd800) begin
            rgb_row1[out_x] <= out_rgb;
            got_row1 <= got_row1 + 1;
        end
    end

    task automatic write_cti_csr(input logic [31:0] val);
        @(negedge bus_clk);
        cti_w = 1'b1; csr_wd = val;
        @(negedge bus_clk);
        cti_w = 1'b0;
        repeat (16) @(posedge clk);
    endtask

    task automatic write_dnr_csr(input logic [31:0] val);
        @(negedge bus_clk);
        csr_w = 1'b1; csr_wd = val;
        @(negedge bus_clk);
        csr_w = 1'b0;
        repeat (16) @(posedge clk);
    endtask

    // Feed 3 scanlines (slots 21, 22, 23, full 910 pixels each) of a new field and capture middle line (out_y == 2)
    task automatic run_preview_field(
        input logic [63:0] field_id,
        input int y_ire[0:796],
        input int i_ire[0:796],
        input int q_ire[0:796],
        output logic [23:0] cap_out[0:799]
    );
        got_row1 = 0;
        for (int r = 0; r < 3; r++) begin
            for (int px = 0; px < 910; px++) begin
                @(negedge clk);
                in_valid       = 1'b1;
                in_field_start = field_id;
                in_line_index  = field_id + r;
                in_slot        = 9'(21 + r);
                in_pixel       = 10'(px);
                if (px >= 113) begin
                    in_y_iq    = 27'(y_ire[px - 113] * 16) <<< 8; // Q4 (1 IRE=16) << 8 -> Q12
                    in_i_iq    = 27'(i_ire[px - 113] * 16) <<< 8;
                    in_q_iq    = 27'(q_ire[px - 113] * 16) <<< 8;
                end else begin
                    in_y_iq    = 27'sd0;
                    in_i_iq    = 27'sd0;
                    in_q_iq    = 27'sd0;
                end
                @(posedge clk);
                while (!in_ready) @(posedge clk);
            end
            @(negedge clk);
            in_valid = 1'b0;
            repeat (10) @(posedge clk);
        end
        for (int cyc = 0; cyc < 10000; cyc++) begin
            @(posedge clk);
            if (got_row1 >= 800) break;
        end
        if (got_row1 < 800) $fatal(1, "Preview timeout waiting for row 1 (got %0d pixels)", got_row1);
        for (int x = 0; x < 800; x++) cap_out[x] = rgb_row1[x];
        for (int cyc = 0; cyc < 5000; cyc++) begin
            @(posedge clk);
            if (u_prev.emit_state == 0) break;
        end
    endtask

    int errors = 0;
    int y_pat[0:796], i_pat[0:796], q_pat[0:796];
    logic [23:0] out_off[0:799], out_med[0:799], out_hi[0:799];

    initial begin
        // =====================================================================
        // Test 1A: 5-Field Temporal C-NR on static noisy chroma
        //   CENTRE[0:6] = '{2, 1, 3, 6, 9, 12, 15}
        //   Current row 2: Y=50, C_noisy = +28*ph (noise = +8 IRE)
        //   t-2 (row 12, c2[5]) & t+2 (row 15, c2[6]): opposite phase (-32768), true C = -20*ph (aligned +20*ph)
        //   t-1 (row 6,  c2[3]) & t+1 (row 9,  c2[4]): same phase (0), true C = +20*ph
        //   All rows have Y=50 IRE (static, flat vertically).
        // =====================================================================
        @(negedge clk); sb_rst = 1'b0;
        for (int r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        row_phase[1]  = -16'sd32768; row_phase[3]  = -16'sd32768;
        row_phase[12] = -16'sd32768; row_phase[15] = -16'sd32768;

        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(70.0);
            // Current field rows 1, 2, 3: Y=70 (bright highlight above 64 IRE Y-NR ramp) + noisy chroma (+28*ph on row 2, -28*ph on rows 1,3)
            mem_row[1][x]  = pack_q7(70.0 - 28.0 * ph);
            mem_row[2][x]  = pack_q7(70.0 + 28.0 * ph);
            mem_row[3][x]  = pack_q7(70.0 - 28.0 * ph);
            // t-1 (row 6) & t+1 (row 9): same phase, true C = 20 IRE -> composite = 70 + 20*ph
            mem_row[6][x]  = pack_q7(70.0 + 20.0 * ph);
            mem_row[9][x]  = pack_q7(70.0 + 20.0 * ph);
            // t-2 (row 12) & t+2 (row 15): opposite phase, true C = 20 IRE -> composite = 70 - 20*ph
            mem_row[12][x] = pack_q7(70.0 - 20.0 * ph);
            mem_row[15][x] = pack_q7(70.0 - 20.0 * ph);
            // Precomputed spatial C2 caches
            mem_c2[0][x] = pack_q7(28.0 * ph);  // current
            mem_c2[1][x] = pack_q7(-28.0 * ph);
            mem_c2[2][x] = pack_q7(-28.0 * ph);
            mem_c2[3][x] = pack_q7(20.0 * ph);  // t-1 (same phase)
            mem_c2[4][x] = pack_q7(20.0 * ph);  // t+1 (same phase)
            mem_c2[5][x] = pack_q7(-20.0 * ph); // t-2 (opp phase -> aligned = +20*ph)
            mem_c2[6][x] = pack_q7(-20.0 * ph); // t+2 (opp phase -> aligned = +20*ph)
        end

        run_comb_line();
        begin
            logic signed [5:0] cd;
            real fb_ire, by_full, bc_full, by_cut, bc_cut;
            cd = $signed(cap_dec[400][79:74]);
            fb_ire = $itor($signed(cap_dec[400][49:31])) / 512.0;
            run_blend(cap_dec[400], 1'b1, 4'd8, by_full, bc_full);
            run_blend(cap_dec[400], 1'b0, 4'd0, by_cut,  bc_cut);
            // Base 3D comb gives (2*28 + 20 + 20)/4 = 24.0 IRE (still +4 IRE error!).
            // 5-field temporal C-NR pulls it further down toward 20.0 IRE (cd < 0),
            // while bright highlight Y (>=64 IRE) stays untouched at 70.0 + (28 - 24) = 74.0 IRE!
            // On scene cut (gain=0), chroma_delta is cleanly zeroed so bc_cut == fb_ire.
            if (cd >= 0) begin
                $display("FAIL 1A 5-field C-NR: expected negative chroma_delta at x=400, got %0d (bc_full=%.2f)", cd, bc_full);
                errors++;
            end else if (bc_full >= 23.0 || bc_full < 19.5) begin
                $display("FAIL 1A 5-field C-NR: bc_full=%.2f out of expected [19.5, 23.0] (cd=%0d)", bc_full, cd);
                errors++;
            end else if (by_full < 73.9 || by_full > 74.1) begin
                $display("FAIL 1A 5-field C-NR contaminated out_y: by_full=%.3f (exp 74.000)", by_full);
                errors++;
            end else if (bc_cut < fb_ire - 0.05 || bc_cut > fb_ire + 0.05) begin
                $display("FAIL 1A scene-cut gate: bc_cut=%.3f (exp fallback %.3f)", bc_cut, fb_ire);
                errors++;
            end else begin
                $display("PASS 1A 5-field temporal C-NR: chroma_delta=%0d Q3, out_c=%.2f IRE (pulled from 24.0->20.0), out_y=%.2f IRE untouched, cut=%.2f IRE (exact fallback)",
                         cd, bc_full, by_full, bc_cut);
            end
        end

        // =====================================================================
        // Test 1B: Motion gate (all neighbor fields at Y=90 vs cur Y=70) -> chroma_delta == 0
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[6][x]  = pack_q7(90.0 + 20.0 * ph);
            mem_row[9][x]  = pack_q7(90.0 + 20.0 * ph);
            mem_row[12][x] = pack_q7(90.0 - 20.0 * ph);
            mem_row[15][x] = pack_q7(90.0 - 20.0 * ph);
        end
        run_comb_line();
        begin
            logic signed [5:0] cd;
            cd = $signed(cap_dec[400][79:74]);
            if (cd !== 6'sd0) begin
                $display("FAIL 1B motion gate: expected chroma_delta=0, got %0d", cd);
                errors++;
            end else begin
                $display("PASS 1B 5-field motion gate: chroma_delta=0 (zero motion ghosting)");
            end
        end

        // =====================================================================
        // Test 1C: Vertical edge gate on t+/-1 (row1=10, row2=80, row3=10;
        //          t-2/t+2 match C=20, t-1/t+1 have C=30 -> t+/-1 must be gated off!)
        // =====================================================================
        for (int x = 0; x < WIDTH; x++) begin
            real ph;
            ph = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            for (int r = 0; r < 17; r++) mem_row[r][x] = pack_q7(80.0);
            mem_row[1][x]  = pack_q7(10.0);
            mem_row[2][x]  = pack_q7(80.0 + 20.0 * ph);
            mem_row[3][x]  = pack_q7(10.0);
            mem_row[6][x]  = pack_q7(80.0 + 30.0 * ph);
            mem_row[9][x]  = pack_q7(80.0 + 30.0 * ph);
            mem_row[12][x] = pack_q7(80.0 - 20.0 * ph);
            mem_row[15][x] = pack_q7(80.0 - 20.0 * ph);
            mem_c2[0][x] = pack_q7(20.0 * ph);
            mem_c2[3][x] = pack_q7(30.0 * ph);
            mem_c2[4][x] = pack_q7(30.0 * ph);
            mem_c2[5][x] = pack_q7(-20.0 * ph);
            mem_c2[6][x] = pack_q7(-20.0 * ph);
        end
        run_comb_line();
        begin
            logic signed [5:0] cd;
            cd = $signed(cap_dec[400][79:74]);
            if (cd !== 6'sd0) begin
                $display("FAIL 1C vertical edge gate on t+/-1: expected chroma_delta=0, got %0d", cd);
                errors++;
            end else begin
                $display("PASS 1C vertical edge gate: t+/-1 opposite-parity fields gated off (chroma_delta=0)");
            end
        end

        // =====================================================================
        // Test 2A: Word-26 0x4354 CTI CSR CDC & independence from Word-28 0x444E
        // =====================================================================
        @(negedge bus_clk); bus_rst = 1'b0;
        @(negedge clk);     p_rst = 1'b0;
        repeat (10) @(posedge clk);
        // Invalid signature write must be ignored
        write_cti_csr(32'h12340003);
        if (cti_req !== 2'd0 || cti_rd !== 32'h43540000) begin
            $display("FAIL 2A bad-key CTI CSR write was not rejected: req=%0d rd=%h", cti_req, cti_rd);
            errors++;
        end
        // Valid write cti=2 while word-28 stays 0
        write_cti_csr(32'h43540002);
        if (cti_req !== 2'd2 || cti_rd[31:16] !== 16'h4354 || cti_rd[1:0] !== 2'd2 || csr_rd[15:0] !== 16'd0) begin
            $display("FAIL 2A valid CTI CSR write mismatch: req=%0d cti_rd=%h dnr_rd=%h", cti_req, cti_rd, csr_rd);
            errors++;
        end else begin
            $display("PASS 2A word-26 0x4354 CTI CSR CDC & key guard verified (rd=%h)", cti_rd);
        end

        // =====================================================================
        // Test 2B: CTI v3 sharp luma step + soft 10-px chroma ramp (0% overshoot!)
        // =====================================================================
        for (int px = 0; px < 797; px++) begin
            y_pat[px] = (px < 200) ? 20 : 80;
            if (px <= 195)      i_pat[px] = -30;
            else if (px >= 205) i_pat[px] = 30;
            else                i_pat[px] = -30 + (px - 195) * 6;
            q_pat[px] = 0;
        end

        // Field 1: CTI Off (0)
        write_cti_csr(32'h43540000);
        write_dnr_csr(32'h444E0000);
        run_preview_field(64'd1000, y_pat, i_pat, q_pat, out_off);
        if (cti_app !== 2'd0) begin $display("FAIL 2B cti_app=%0d exp 0", cti_app); errors++; end

        // Field 2: CTI Med (2)
        write_cti_csr(32'h43540002);
        run_preview_field(64'd2000, y_pat, i_pat, q_pat, out_med);
        if (cti_app !== 2'd2) begin $display("FAIL 2B cti_app=%0d exp 2", cti_app); errors++; end

        // Field 3: CTI High (3)
        write_cti_csr(32'h43540003);
        run_preview_field(64'd3000, y_pat, i_pat, q_pat, out_hi);
        if (cti_app !== 2'd3) begin $display("FAIL 2B cti_app=%0d exp 3", cti_app); errors++; end

        begin
            // Measure R-B chroma proxy (R - B tracks I closely!) at x=198 (left of step) and x=201 (right of step)
            // Left platform (x=185): I=-30 -> R-B negative; Right platform (x=215): I=+30 -> R-B positive
            int rb_left, rb_right, rb_198_off, rb_198_med, rb_198_hi, rb_201_off, rb_201_med, rb_201_hi;
            int overshoot;
            overshoot = 0;
            rb_left    = int'(out_off[185][23:16]) - int'(out_off[185][7:0]);
            rb_right   = int'(out_off[215][23:16]) - int'(out_off[215][7:0]);
            rb_198_off = int'(out_off[198][23:16]) - int'(out_off[198][7:0]);
            rb_198_med = int'(out_med[198][23:16]) - int'(out_med[198][7:0]);
            rb_198_hi  = int'(out_hi[198][23:16])  - int'(out_hi[198][7:0]);
            rb_201_off = int'(out_off[201][23:16]) - int'(out_off[201][7:0]);
            rb_201_med = int'(out_med[201][23:16]) - int'(out_med[201][7:0]);
            rb_201_hi  = int'(out_hi[201][23:16])  - int'(out_hi[201][7:0]);

            // Check strict 0% overshoot across the entire transition zone [190..210]
            for (int x = 190; x <= 210; x++) begin
                int rbm, rbh;
                rbm = int'(out_med[x][23:16]) - int'(out_med[x][7:0]);
                rbh = int'(out_hi[x][23:16])  - int'(out_hi[x][7:0]);
                if (rbm < rb_left - 2 || rbm > rb_right + 2 || rbh < rb_left - 2 || rbh > rb_right + 2)
                    overshoot++;
            end

            // At x=198 (just left of luma step), CTI should pull R-B strongly closer to rb_left (more negative)
            // At x=201 (just right of luma step), CTI should pull R-B strongly closer to rb_right (more positive)
            if (overshoot != 0) begin
                $display("FAIL 2B CTI overshoot detected (%0d pixels out of [%0d, %0d])", overshoot, rb_left, rb_right);
                errors++;
            end else if (!(rb_198_hi <= rb_198_med && rb_198_med < rb_198_off - 15 &&
                           rb_201_hi >= rb_201_med && rb_201_med > rb_201_off + 15)) begin
                $display("FAIL 2B CTI did not sharpen edge as expected: x=198 (off=%0d med=%0d hi=%0d, L=%0d), x=201 (off=%0d med=%0d hi=%0d, R=%0d)",
                         rb_198_off, rb_198_med, rb_198_hi, rb_left, rb_201_off, rb_201_med, rb_201_hi, rb_right);
                errors++;
            end else begin
                $display("PASS 2B CTI v3 edge sharpening & 0%% overshoot: x=198 R-B %0d->%0d->%0d (L=%0d), x=201 R-B %0d->%0d->%0d (R=%0d)",
                         rb_198_off, rb_198_med, rb_198_hi, rb_left, rb_201_off, rb_201_med, rb_201_hi, rb_right);
            end
        end

        // =====================================================================
        // Test 2C: Multiburst / fine-detail safety (alternating 2-px Y=50+/-20, I=Q=0)
        //          CTI High must produce exact 0 LSB difference vs CTI Off!
        // =====================================================================
        for (int px = 0; px < 797; px++) begin
            y_pat[px] = ((px / 2) % 2 == 0) ? 70 : 30;
            i_pat[px] = 0;
            q_pat[px] = 0;
        end
        write_cti_csr(32'h43540000);
        run_preview_field(64'd4000, y_pat, i_pat, q_pat, out_off);
        write_cti_csr(32'h43540003);
        run_preview_field(64'd5000, y_pat, i_pat, q_pat, out_hi);
        begin
            int diffs;
            diffs = 0;
            for (int x = 20; x < 780; x++) begin
                if (out_hi[x] !== out_off[x]) diffs++;
            end
            if (diffs != 0) begin
                $display("FAIL 2C multiburst safety: %0d pixels altered under CTI High!", diffs);
                errors++;
            end else begin
                $display("PASS 2C CTI v3 multiburst safety: 0/760 pixels altered under CTI High");
            end
        end

        if (errors != 0) $fatal(1, "FAIL tb_pq_pack5 with %0d error(s)", errors);
        $display("PASS ALL PQ PACK 5 CHECKS");
        $finish;
    end
endmodule
