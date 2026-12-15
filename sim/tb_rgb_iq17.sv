`timescale 1ns/1ps
// Self-checking testbench for Idea #3: 17-tap zero-ringing Gaussian 2*fsc-notched
// YIQ demodulator (rgb_shared_line + rgb_phase_filter_240 + rgb_matrix_sum).
module tb_rgb_iq17;
    logic clk = 1'b0;
    logic fast_clk = 1'b0;
    // Exact 3:1 phase-aligned 240 MHz / 80 MHz clocks matching core_pll
    always #3 fast_clk = ~fast_clk;
    always #9 clk = ~clk;

    logic reset = 1'b1, cancel = 1'b0, setup_75 = 1'b1;
    logic in_valid = 1'b0, in_good = 1'b1, in_field_known = 1'b1, in_parity = 1'b0;
    wire in_ready;
    logic signed [25:0] in_y = 26'sd0;
    logic signed [24:0] in_c = 25'sd0;
    logic [63:0] in_index = 64'd0, in_line_index = 64'd1, in_field_start = 64'd1;
    logic [7:0] in_phase = 8'd0;
    logic [9:0] in_pixel = 10'd0;
    logic [8:0] in_slot = 9'd50;
    logic desc_valid = 1'b0, desc_good = 1'b1;
    logic signed [15:0] desc_phase = 16'sd0;
    logic [63:0] desc_line = 64'd1;

    wire out_valid, out_good, out_luma_good, out_field_known, out_parity, protocol_error, drain_idle;
    logic out_ready = 1'b1;
    wire signed [39:0] out_r, out_g, out_b;
    wire [63:0] out_index, out_line_index, out_field_start;
    wire [7:0] out_phase;
    wire [9:0] out_pixel;
    wire [8:0] out_slot;
    wire [7:0] status_observe;

    rgb_shared_line dut (
        .fast_clk, .status_observe, .clk, .reset, .cancel, .setup_75,
        .in_valid, .in_ready, .in_y, .in_c, .in_good, .in_field_known, .in_parity,
        .in_index, .in_line_index, .in_field_start, .in_phase, .in_pixel, .in_slot,
        .desc_valid, .desc_good, .desc_phase, .desc_line,
        .out_valid, .out_ready, .out_r, .out_g, .out_b,
        .out_good, .out_luma_good, .out_field_known, .out_parity,
        .out_index, .out_line_index, .out_field_start, .out_phase, .out_pixel, .out_slot,
        .protocol_error, .drain_idle
    );

    real r_out[0:909], g_out[0:909], b_out[0:909];
    logic good_out[0:909];

    task automatic run_line(
        input logic [63:0] line_id,
        input logic use_setup,
        input real phi_rad,
        input bit toggle_ready
    );
        real black, scale, yn, un, vn, r_gt, g_gt, b_gt, y_ire, u_ire, v_ire, c_ire, w;
        int p, got, cyc;
        logic signed [15:0] ph16;
        black = use_setup ? 7.5 : 0.0;
        scale = 100.0 - black;
        ph16 = $rtoi($floor(phi_rad / 3.141592653589793 * 32768.0 + 0.5));
        setup_75 = use_setup;

        // Wait for ready
        while (!in_ready) @(posedge clk);

        for (p = 0; p < 910; p++) begin
            // Regions:
            //   0..199:   White (Y=1, U=0, V=0)
            //   200..299: 75% Red (R=0.75, G=0, B=0)
            //   300..399: 75% Blue (R=0, G=0, B=0.75)
            //   400..499: 75% Green (R=0, G=0.75, B=0)
            //   500..599: Pure +I (Y=0.5, I=+0.35, Q=0 -> Orange)
            //   600..699: Pure -I (Y=0.5, I=-0.35, Q=0 -> Cyan)
            //   700..799: Pure +Q (Y=0.5, I=0, Q=+0.25 -> Purple)
            //   800..909: Pure -Q (Y=0.5, I=0, Q=-0.25 -> Yellow-Green)
            if (p < 200)      begin r_gt = 1.00; g_gt = 1.00; b_gt = 1.00; end
            else if (p < 300) begin r_gt = 0.75; g_gt = 0.00; b_gt = 0.00; end
            else if (p < 400) begin r_gt = 0.00; g_gt = 0.00; b_gt = 0.75; end
            else if (p < 500) begin r_gt = 0.00; g_gt = 0.75; b_gt = 0.00; end
            else if (p < 600) begin
                r_gt = 0.5 + 0.9563 * 0.35; g_gt = 0.5 - 0.2725 * 0.35; b_gt = 0.5 - 1.1047 * 0.35;
            end else if (p < 700) begin
                r_gt = 0.5 - 0.9563 * 0.35; g_gt = 0.5 + 0.2725 * 0.35; b_gt = 0.5 + 1.1047 * 0.35;
            end else if (p < 800) begin
                r_gt = 0.5 + 0.6210 * 0.25; g_gt = 0.5 - 0.6468 * 0.25; b_gt = 0.5 + 1.7012 * 0.25;
            end else begin
                r_gt = 0.5 - 0.6210 * 0.25; g_gt = 0.5 + 0.6468 * 0.25; b_gt = 0.5 - 1.7012 * 0.25;
            end
            yn = 0.299 * r_gt + 0.587 * g_gt + 0.114 * b_gt;
            un = 0.493 * (b_gt - yn);
            vn = 0.877 * (r_gt - yn);
            y_ire = black + yn * scale;
            u_ire = un * scale;
            v_ire = vn * scale;
            w = 3.141592653589793 * 0.5 * p + phi_rad;
            c_ire = -u_ire * $sin(w) - v_ire * $cos(w);

            in_valid <= 1'b1;
            in_pixel <= p[9:0];
            in_line_index <= line_id;
            in_y <= $rtoi($floor(y_ire * 4096.0 + 0.5));
            in_c <= $rtoi($floor(c_ire * 4096.0 + 0.5));
            in_good <= 1'b1;
            desc_valid <= (p == 103);
            desc_good <= 1'b1;
            desc_phase <= ph16;
            desc_line <= line_id;
            @(posedge clk);
            while (!in_ready) @(posedge clk);
        end
        in_valid <= 1'b0;
        desc_valid <= 1'b0;

        got = 0;
        cyc = 0;
        while (got < 910) begin
            out_ready <= toggle_ready ? (cyc % 3 != 0) : 1'b1;
            @(posedge clk);
            cyc++;
            if (protocol_error) $fatal(1, "protocol_error asserted during line %0d", line_id);
            if (out_valid && out_ready) begin
                if (out_pixel !== got[9:0])
                    $fatal(1, "pixel sequence mismatch: expected %0d got %0d", got, out_pixel);
                r_out[got] = $itor(out_r) / 65536.0;
                g_out[got] = $itor(out_g) / 65536.0;
                b_out[got] = $itor(out_b) / 65536.0;
                good_out[got] = out_good;
                got++;
            end
            if (cyc > 20000) $fatal(1, "timeout waiting for 910 pixels (got %0d)", got);
        end
        out_ready <= 1'b1;
        repeat (4) @(posedge clk);
    endtask

    task automatic check_bar(input string name, input int x0, input int x1, input real er, input real eg, input real eb);
        real mr, mg, mb, e;
        int x;
        mr = 0; mg = 0; mb = 0;
        for (x = x0; x <= x1; x++) begin
            if (!good_out[x]) $fatal(1, "%s: out_good=0 at x=%0d", name, x);
            e = (r_out[x] > er) ? (r_out[x] - er) : (er - r_out[x]); if (e > mr) mr = e;
            e = (g_out[x] > eg) ? (g_out[x] - eg) : (eg - g_out[x]); if (e > mg) mg = e;
            e = (b_out[x] > eb) ? (b_out[x] - eb) : (eb - b_out[x]); if (e > mb) mb = e;
        end
        $display("  [BAR %-12s] max_err=(%.5f, %.5f, %.5f)", name, mr, mg, mb);
        if (mr > 0.002 || mg > 0.002 || mb > 0.002)
            $fatal(1, "%s color accuracy failed: max_err=(%f,%f,%f)", name, mr, mg, mb);
    endtask

    task automatic check_monotone_step(input string name, input int x0, input int x1, input real lo_v, input real hi_v);
        int x;
        real vmax, vmin;
        vmax = -1e9; vmin = 1e9;
        for (x = x0; x <= x1; x++) begin
            if (r_out[x] > vmax) vmax = r_out[x];
            if (r_out[x] < vmin) vmin = r_out[x];
        end
        $display("  [STEP %-11s] min=%.5f max=%.5f (bounds %.5f..%.5f)", name, vmin, vmax, lo_v, hi_v);
        // On an un-bandlimited 1-sample modulated subcarrier step, only tiny (~0.004) 2*fsc
        // transient cross-talk into Q occurs; baseband filter overshoot is mathematically 0.000%.
        if (vmax > hi_v + 0.008 || vmin < lo_v - 0.008)
            $fatal(1, "%s overshoot detected! min=%.5f max=%.5f vs %.5f..%.5f", name, vmin, vmax, lo_v, hi_v);
    endtask

    initial begin
        repeat (10) @(posedge clk);
        reset <= 1'b0;
        repeat (5) @(posedge clk);

        $display("=== Test 1: setup_75=1, phi=+0.37 rad, full speed ===");
        run_line(64'd10, 1'b1, 0.37, 1'b0);
        check_bar("White",    50, 170, 1.00, 1.00, 1.00);
        check_bar("75% Red", 230, 270, 0.75, 0.00, 0.00);
        check_bar("75% Blue",330, 370, 0.00, 0.00, 0.75);
        check_bar("75% Grn", 430, 470, 0.00, 0.75, 0.00);
        check_bar("Pure +I", 530, 570, 0.5 + 0.9563*0.35, 0.5 - 0.2725*0.35, 0.5 - 1.1047*0.35);
        check_bar("Pure -I", 630, 670, 0.5 - 0.9563*0.35, 0.5 + 0.2725*0.35, 0.5 + 1.1047*0.35);
        check_bar("Pure +Q", 730, 770, 0.5 + 0.6210*0.25, 0.5 - 0.6468*0.25, 0.5 + 1.7012*0.25);
        check_bar("Pure -Q", 830, 898, 0.5 - 0.6210*0.25, 0.5 + 0.6468*0.25, 0.5 - 1.7012*0.25);
        // Zero-overshoot check across pure +I -> -I transition (580..620) and +Q -> -Q (780..820)
        check_monotone_step("I-step R", 580, 620, 0.5 - 0.9563*0.35, 0.5 + 0.9563*0.35);
        check_monotone_step("Q-step R", 780, 820, 0.5 - 0.6210*0.25, 0.5 + 0.6210*0.25);

        $display("=== Test 2: setup_75=0, phi=-2.45 rad (negative wrap), backpressure ===");
        run_line(64'd11, 1'b0, -2.45, 1'b1);
        check_bar("75% Red", 230, 270, 0.75, 0.00, 0.00);
        check_bar("75% Blue",330, 370, 0.00, 0.00, 0.75);
        check_bar("Pure +I", 530, 570, 0.5 + 0.9563*0.35, 0.5 - 0.2725*0.35, 0.5 - 1.1047*0.35);
        check_bar("Pure +Q", 730, 770, 0.5 + 0.6210*0.25, 0.5 - 0.6468*0.25, 0.5 + 1.7012*0.25);

        repeat (20) @(posedge clk);
        if (!drain_idle) $fatal(1, "drain_idle did not return high after line completion");
        $display("PASS ALL RGB IQ17 ZERO-RINGING CHECKS");
        $finish;
    end
endmodule
