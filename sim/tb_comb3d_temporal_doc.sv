`timescale 1ns/1ps
// Self-checking testbench for Idea #4 (4B-causal): Temporal-first dropout concealment
// inside comb3d_board_line -> comb3d_scene_blend.
module tb_comb3d_temporal_doc;
    localparam int WIDTH = 910;
    logic clk = 1'b0, fast_clk = 1'b0;
    always begin
        #2.083 fast_clk = ~fast_clk;
        #2.083 fast_clk = ~fast_clk;
        #2.084 fast_clk = ~fast_clk; clk = ~clk;
    end

    logic reset = 1'b1, start = 1'b0;
    wire ready, cache_read, line_valid, line_good, done, fault, out_scene_region;
    wire [9:0] cache_x, line_pixel;
    wire signed [25:0] line_y;
    wire signed [24:0] line_c;
    wire [84:0] out_decision;
    wire [23:0] out_difference_previous, out_difference_next;
    wire [31:0] elapsed_clocks;

    // Backing memories for 17 rows (19-bit Q7 sample + good) and 7 cached_c2 streams
    logic [19:0] mem_row[0:16][0:WIDTH-1];
    logic [19:0] mem_c2[0:6][0:WIDTH-1];
    logic signed [5:0] mem_res[0:WIDTH-1];
    logic mem_rep[0:WIDTH-1];
    logic mem_sh[0:WIDTH-1];

    logic [19:0] row_data[0:16];
    logic [19:0] cached_c2[0:6];
    logic signed [5:0] original_residual;
    logic original_repaired;
    logic original_shallow;
    logic [16:0] row_valid = 17'h1ffff;
    logic [16:0] row_phase_good = 17'h1ffff;
    logic signed [15:0] row_phase[0:16];
    logic scene_pair_good = 1'b1;

    always_ff @(posedge clk) begin
        if (cache_read && cache_x < WIDTH) begin
            for (int r = 0; r < 17; r++) row_data[r] <= mem_row[r][cache_x];
            for (int s = 0; s < 7; s++)  cached_c2[s] <= mem_c2[s][cache_x];
            original_residual <= mem_res[cache_x];
            original_repaired <= mem_rep[cache_x];
            original_shallow  <= mem_sh[cache_x];
        end
    end

    wire blend_ready, blend_valid, blend_good;
    wire signed [25:0] blend_y;
    wire signed [24:0] blend_c;
    wire [31:0] blend_tag;
    logic blend_pair_good = 1'b1;

    comb3d_board_line dut (
        .fast_clk,
        .clk, .reset, .start, .ready,
        .row_data, .cached_c2, .row_valid, .row_phase_good, .row_phase,
        .original_residual, .original_repaired, .original_shallow, .scene_pair_good,
        .cache_read, .cache_x,
        .out_valid(line_valid), .out_ready(blend_ready),
        .out_y(line_y), .out_c(line_c), .out_good(line_good), .out_pixel(line_pixel),
        .done, .fault, .out_decision, .out_difference_previous, .out_difference_next,
        .out_scene_region, .elapsed_clocks
    );

    comb3d_scene_blend blend (
        .clk, .reset, .in_valid(line_valid), .in_ready(blend_ready),
        .in_decision(out_decision), .in_pair_good(blend_pair_good),
        .in_tag({22'd0, line_pixel}),
        .out_valid(blend_valid), .out_ready(1'b1),
        .out_y(blend_y), .out_c(blend_c), .out_good(blend_good), .out_tag(blend_tag)
    );

    real out_y_ire[0:WIDTH-1], out_c_ire[0:WIDTH-1];

    function automatic logic [19:0] pack_q7(input real ire);
        int q7;
        q7 = $rtoi($floor(ire * 128.0 + 0.5));
        return {1'b1, q7[18:0]};
    endfunction

    task automatic clear_rows(
        input real y_curr, input real c_curr,
        input real y_prev, input real c_prev,
        input real y_next, input real c_next,
        input bit opp_prev, input bit opp_next
    );
        int x, r, s;
        real ph_c, c_mod_c, c_mod_p, c_mod_n;
        for (r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        // Centre=2 (phase 0), prev=12 (phase 180 if opp_prev), next=15 (phase 180 if opp_next)
        row_phase[12] = opp_prev ? -16'sd32768 : 16'sd0;
        row_phase[15] = opp_next ? -16'sd32768 : 16'sd0;
        // Spatial neighbors y-1 (row 1) and y+1 (row 3) opposite phase
        row_phase[1] = -16'sd32768;
        row_phase[3] = -16'sd32768;

        for (x = 0; x < WIDTH; x++) begin
            // Modulate simple 4*fsc cosine chroma (+1, 0, -1, 0)
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            c_mod_c = c_curr * ph_c;
            c_mod_p = c_prev * (opp_prev ? -ph_c : ph_c);
            c_mod_n = c_next * (opp_next ? -ph_c : ph_c);

            for (r = 0; r < 17; r++) mem_row[r][x] = pack_q7(y_curr);
            mem_row[2][x]  = pack_q7(y_curr + c_mod_c);
            mem_row[1][x]  = pack_q7(y_curr - c_mod_c);
            mem_row[3][x]  = pack_q7(y_curr - c_mod_c);
            mem_row[12][x] = pack_q7(y_prev + c_mod_p);
            mem_row[15][x] = pack_q7(y_next + c_mod_n);

            for (s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(c_mod_c);
            mem_c2[1][x] = pack_q7(-c_mod_c);
            mem_c2[2][x] = pack_q7(-c_mod_c);
            mem_c2[5][x] = pack_q7(c_mod_p);
            mem_c2[6][x] = pack_q7(c_mod_n);

            mem_res[x] = 6'sd0;
            mem_rep[x] = 1'b0;
            mem_sh[x]  = 1'b0;
        end
    endtask

    task automatic run_one_line(input bit pair_good_flag);
        int got, cyc;
        blend_pair_good = pair_good_flag;
        while (!ready) @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;

        got = 0; cyc = 0;
        while (got < WIDTH) begin
            @(posedge clk);
            cyc++;
            if (fault) $fatal(1, "comb3d_board_line fault!");
            if (blend_valid) begin
                int px;
                px = blend_tag[9:0];
                out_y_ire[px] = $itor(blend_y) / 4096.0;
                out_c_ire[px] = $itor(blend_c) / 4096.0;
                got++;
            end
            if (cyc > 20000) $fatal(1, "timeout waiting for 910 pixels (got %0d)", got);
        end
        repeat (5) @(posedge clk);
    endtask

    real err_y, err_c;
    int x;

    initial begin
        repeat (5) @(posedge clk);
        reset <= 1'b0;
        repeat (5) @(posedge clk);

        // =====================================================================
        // TEST 1: Static scene dropout (t-2 == t+2 == 70 IRE, C=15 IRE;
        //         spatial y+/-2 repair corrupted x=300..330 to 20 IRE, C=4 IRE)
        // =====================================================================
        clear_rows(70.0, 15.0, 70.0, 15.0, 70.0, 15.0, 1'b1, 1'b1);
        for (x = 300; x <= 330; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(20.0 + 4.0 * ph_c);
            mem_c2[0][x]  = pack_q7(4.0 * ph_c);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b1);
        // Check interior of repaired streak (304..326): MUST recover Y=70 IRE, C=+15 IRE (x%4==0)!
        for (x = 304; x <= 326; x += 4) begin
            err_y = (out_y_ire[x] > 70.0) ? (out_y_ire[x] - 70.0) : (70.0 - out_y_ire[x]);
            err_c = (out_c_ire[x] > 15.0) ? (out_c_ire[x] - 15.0) : (15.0 - out_c_ire[x]);
            if (err_y > 0.25 || err_c > 0.25)
                $fatal(1, "Test 1 static DOC failed at x=%0d: Y=%.2f (exp 70), C=%.2f (exp 15)", x, out_y_ire[x], out_c_ire[x]);
        end
        $display("[PASS] Test 1: Static 2-sided temporal DOC restored Y=%.2f IRE, C=%.2f IRE (from bad 20/4 spatial)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 2: Moving scene dropout (t-2=20 IRE, t+2=80 IRE, t=50 IRE;
        //         spatial repair at x=300..320 is 48 IRE -> MUST fall back to spatial!)
        // =====================================================================
        clear_rows(50.0, 10.0, 20.0, 5.0, 80.0, 5.0, 1'b1, 1'b1);
        for (x = 300; x <= 320; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(48.0 + 10.0 * ph_c);
            mem_c2[0][x]  = pack_q7(10.0 * ph_c);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 48.0) ? (out_y_ire[312] - 48.0) : (48.0 - out_y_ire[312]);
        if (err_y > 0.5)
            $fatal(1, "Test 2 moving DOC ghosted! Y=%.2f (expected spatial fallback 48.0)", out_y_ire[312]);
        $display("[PASS] Test 2: Moving scene safely fell back to spatial Y=%.2f IRE (zero ghosting)", out_y_ire[312]);

        // =====================================================================
        // TEST 3: 2:3 Film-cadence 1-sided duplicate!
        //         t-2 == t == 70 IRE (C=12 IRE), t+2 moved to 25 IRE.
        //         Clean neighbors x<300 match t-2; dropout x=300..320 spatially repaired to 35 IRE.
        //         Causal EMA MUST detect t-2 duplicate and restore Y=70, C=12!
        // =====================================================================
        clear_rows(70.0, 12.0, 70.0, 12.0, 25.0, 3.0, 1'b1, 1'b1);
        for (x = 300; x <= 320; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(35.0 + 4.0 * ph_c);
            mem_c2[0][x]  = pack_q7(4.0 * ph_c);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 70.0) ? (out_y_ire[312] - 70.0) : (70.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 12.0) ? (out_c_ire[312] - 12.0) : (12.0 - out_c_ire[312]);
        if (err_y > 0.25 || err_c > 0.25)
            $fatal(1, "Test 3 1-sided film DOC failed: Y=%.2f (exp 70), C=%.2f (exp 12)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 3: 2:3 film 1-sided causal DOC restored Y=%.2f IRE, C=%.2f IRE (even while t+2 moved to 25 IRE)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 4: Non-opposite subcarrier phase (opp_p=0, opp_n=0, static Y=70):
        //         MUST restore temporal Y=70 while keeping spatial C=4 (never inverting wrong phase)!
        // =====================================================================
        clear_rows(70.0, 15.0, 70.0, 15.0, 70.0, 15.0, 1'b0, 1'b0);
        for (x = 300; x <= 320; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(20.0 + 4.0 * ph_c);
            mem_c2[0][x]  = pack_q7(4.0 * ph_c);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b0); // even with scene_pair_good=0 in blend!
        err_y = (out_y_ire[312] > 70.0) ? (out_y_ire[312] - 70.0) : (70.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 4.0)  ? (out_c_ire[312] - 4.0)  : (4.0 - out_c_ire[312]);
        if (err_y > 0.25 || err_c > 0.25)
            $fatal(1, "Test 4 non-opposite phase DOC failed: Y=%.2f (exp 70), C=%.2f (exp 4)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 4: Non-opposite phase restored luma Y=%.2f IRE while keeping safe spatial C=%.2f IRE",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 5: Shallow-fade chroma click (original_shallow=1, original_repaired=0):
        //         Static B&W scene (Y=50 IRE, C=0 IRE in t+-2), current pixel has clean Y=50 IRE
        //         but huge false 3.58 MHz chroma spike (C=40 IRE). MUST suppress chroma to ~0 IRE
        //         while keeping clean Y=50 IRE!
        // =====================================================================
        clear_rows(50.0, 0.0, 50.0, 0.0, 50.0, 0.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(50.0 + 40.0 * ph_c);
            mem_c2[0][x]  = pack_q7(40.0 * ph_c);
            mem_sh[x]     = 1'b1;
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 50.0) ? (out_y_ire[312] - 50.0) : (50.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 0.0)  ?  out_c_ire[312]         : -out_c_ire[312];
        if (err_y > 0.5 || err_c > 1.0)
            $fatal(1, "Test 5 shallow chroma-click failed: Y=%.2f (exp 50), C=%.2f (exp 0)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 5: Shallow-fade chroma click suppressed (Y=%.2f IRE, C=%.2f IRE from +40 IRE spike)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 6: Clean saturated static color with shallow flag (Y=50, C=30 in t and t+-2):
        //         MUST preserve full C=30 IRE with zero attenuation!
        // =====================================================================
        clear_rows(50.0, 30.0, 50.0, 30.0, 50.0, 30.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) mem_sh[x] = 1'b1;
        run_one_line(1'b1);
        err_c = (out_c_ire[312] > 30.0) ? (out_c_ire[312] - 30.0) : (30.0 - out_c_ire[312]);
        if (err_c > 0.5)
            $fatal(1, "Test 6 clean saturated color attenuated! C=%.2f (exp 30.0)", out_c_ire[312]);
        $display("[PASS] Test 6: Clean saturated color with shallow flag preserved intact (C=%.2f IRE)", out_c_ire[312]);

        // =====================================================================
        // TEST 7: Moving deep-dropout chroma click (mem_rep=1, w2==0 motion):
        //         t-2=20 IRE, t=48 IRE, t+2=85 IRE (all B&W C=0), dropout injects +40 IRE chroma.
        //         MUST preserve moving luma Y=48 IRE (zero ghosting) and suppress C to 0 IRE!
        // =====================================================================
        clear_rows(48.0, 0.0, 20.0, 0.0, 85.0, 0.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(48.0 + 40.0 * ph_c);
            mem_c2[0][x]  = pack_q7(40.0 * ph_c);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 48.0) ? (out_y_ire[312] - 48.0) : (48.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 0.0)  ?  out_c_ire[312]         : -out_c_ire[312];
        if (err_y > 0.5 || err_c > 1.0)
            $fatal(1, "Test 7 moving deep-dropout chroma click failed: Y=%.2f (exp 48), C=%.2f (exp 0)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 7: Moving deep-dropout chroma click suppressed (Y=%.2f IRE preserved, C=%.2f IRE)", out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 8: Moving shallow-fade chroma click on B&W (mem_sh=1, mem_rep=0, w2==0 motion):
        //         MUST preserve moving luma Y=48 IRE and suppress +40 IRE chroma spike to 0 IRE!
        // =====================================================================
        clear_rows(48.0, 0.0, 20.0, 0.0, 85.0, 0.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[2][x] = pack_q7(48.0 + 40.0 * ph_c);
            mem_c2[0][x]  = pack_q7(40.0 * ph_c);
            mem_sh[x]     = 1'b1;
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 48.0) ? (out_y_ire[312] - 48.0) : (48.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 0.0)  ?  out_c_ire[312]         : -out_c_ire[312];
        if (err_y > 0.5 || err_c > 1.0)
            $fatal(1, "Test 8 moving shallow-fade chroma click failed: Y=%.2f (exp 48), C=%.2f (exp 0)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 8: Moving shallow-fade chroma click suppressed (Y=%.2f IRE preserved, C=%.2f IRE)", out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 9: Moving saturated color with shallow flag (mem_sh=1, t-2/t/t+2 C=25 IRE):
        //         MUST preserve moving luma Y=48 IRE and full saturated C=25 IRE!
        // =====================================================================
        clear_rows(48.0, 25.0, 20.0, 25.0, 85.0, 25.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) mem_sh[x] = 1'b1;
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 48.0) ? (out_y_ire[312] - 48.0) : (48.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 25.0) ? (out_c_ire[312] - 25.0) : (25.0 - out_c_ire[312]);
        if (err_y > 0.5 || err_c > 0.5)
            $fatal(1, "Test 9 moving saturated color attenuated! Y=%.2f (exp 48), C=%.2f (exp 25)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 9: Moving saturated color with shallow flag preserved (Y=%.2f IRE, C=%.2f IRE)", out_y_ire[312], out_c_ire[312]);

        $display("PASS ALL COMB3D TEMPORAL DOC CHECKS");
        $finish;
    end
endmodule
