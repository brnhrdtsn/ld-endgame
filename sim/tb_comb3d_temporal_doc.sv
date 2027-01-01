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
    logic [3:0] mem_drep[0:WIDTH-1];
    logic [1:0] mem_vrep[0:WIDTH-1];

    logic [19:0] row_data[0:16];
    logic [19:0] cached_c2[0:6];
    logic signed [5:0] original_residual;
    logic original_repaired;
    logic original_shallow;
    logic [3:0] donor_repaired;
    logic [1:0] vert_repaired;
    logic [1:0] doc_mode = 2'd1;
    logic dup_prev = 1'b0, dup_next = 1'b0;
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
            donor_repaired    <= mem_drep[cache_x];
            vert_repaired     <= mem_vrep[cache_x];
        end
    end

    wire blend_ready, blend_valid, blend_good;
    wire line_doc_temp_hit, line_doc_spat_hit;
    wire signed [25:0] blend_y;
    wire signed [24:0] blend_c;
    wire [31:0] blend_tag;
    logic blend_pair_good = 1'b1;

    comb3d_board_line dut (
        .fast_clk,
        .clk, .reset, .start, .ready,
        .row_data, .cached_c2, .row_valid, .row_phase_good, .row_phase,
        .original_residual, .original_repaired, .original_shallow, .donor_repaired,
        .vert_repaired, .doc_mode, .scene_pair_good,
        .dup_prev, .dup_next,
        .cache_read, .donor_read(), .cache_micro(), .cache_x,
        .out_valid(line_valid), .out_ready(blend_ready),
        .out_y(line_y), .out_c(line_c), .out_good(line_good), .out_pixel(line_pixel),
        .done, .fault, .out_decision, .out_difference_previous, .out_difference_next,
        .out_scene_region, .out_hd_delta(),
        .out_doc_temp_hit(line_doc_temp_hit), .out_doc_spat_hit(line_doc_spat_hit),
        .elapsed_clocks
    );

    comb3d_scene_blend blend (
        .clk, .reset, .in_valid(line_valid), .in_ready(blend_ready),
        .in_decision(out_decision), .in_pair_good(blend_pair_good),
        .in_tag({22'd0, line_pixel}),
        .out_valid(blend_valid), .out_ready(1'b1),
        .out_y(blend_y), .out_c(blend_c), .out_good(blend_good), .out_tag(blend_tag)
    );

    real out_y_ire[0:WIDTH-1], out_c_ire[0:WIDTH-1];
    logic signed [25:0] out_y_raw[0:WIDTH-1];
    logic signed [24:0] out_c_raw[0:WIDTH-1];
    bit out_temp_hit[0:WIDTH-1], out_spat_hit[0:WIDTH-1];
    int temp_hit_cnt, spat_hit_cnt;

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
        real ph_c, c_mod_c, c_mod_p, c_mod_n, y_m1, y_p1;
        dup_prev = 1'b0; dup_next = 1'b0;
        for (r = 0; r < 17; r++) row_phase[r] = 16'sd0;
        // Centre=2 (phase 0), prev=12 (phase 180 if opp_prev), next=15 (phase 180 if opp_next)
        row_phase[12] = opp_prev ? -16'sd32768 : 16'sd0;
        row_phase[15] = opp_next ? -16'sd32768 : 16'sd0;
        // Spatial neighbors y-1 (row 1) and y+1 (row 3) opposite phase
        row_phase[1] = -16'sd32768;
        row_phase[3] = -16'sd32768;
        // Adjacent fields t-1 (row 6) and t+1 (row 9) follow linear motion trajectory (y_prev+y_curr)/2 & (y_curr+y_next)/2
        y_m1 = 0.5 * (y_prev + y_curr);
        y_p1 = 0.5 * (y_curr + y_next);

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
            mem_row[6][x]  = pack_q7(y_m1);
            mem_row[9][x]  = pack_q7(y_p1);
            mem_row[12][x] = pack_q7(y_prev + c_mod_p);
            mem_row[15][x] = pack_q7(y_next + c_mod_n);

            for (s = 0; s < 7; s++) mem_c2[s][x] = pack_q7(0.0);
            mem_c2[0][x] = pack_q7(c_mod_c);
            mem_c2[1][x] = pack_q7(-c_mod_c);
            mem_c2[2][x] = pack_q7(-c_mod_c);
            mem_c2[5][x] = pack_q7(c_mod_p);
            mem_c2[6][x] = pack_q7(c_mod_n);

            mem_res[x]  = 6'sd0;
            mem_rep[x]  = 1'b0;
            mem_sh[x]   = 1'b0;
            mem_drep[x] = 4'b0000;
            mem_vrep[x] = 2'b00;
        end
    endtask

    task automatic run_one_line(input bit pair_good_flag);
        int got, cyc;
        blend_pair_good = pair_good_flag;
        temp_hit_cnt = 0; spat_hit_cnt = 0;
        for (int i = 0; i < WIDTH; i++) begin out_temp_hit[i] = 1'b0; out_spat_hit[i] = 1'b0; end
        while (!ready) @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;

        got = 0; cyc = 0;
        while (got < WIDTH) begin
            @(posedge clk);
            cyc++;
            if (fault) $fatal(1, "comb3d_board_line fault!");
            if (line_valid && blend_ready) begin
                out_temp_hit[line_pixel] = line_doc_temp_hit;
                out_spat_hit[line_pixel] = line_doc_spat_hit;
                if (line_doc_temp_hit) temp_hit_cnt++;
                if (line_doc_spat_hit) spat_hit_cnt++;
            end
            if (blend_valid) begin
                int px;
                px = blend_tag[9:0];
                out_y_ire[px] = $itor(blend_y) / 4096.0;
                out_c_ire[px] = $itor(blend_c) / 4096.0;
                out_y_raw[px] = blend_y;
                out_c_raw[px] = blend_c;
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
        //         cur corrupted to 48 IRE -> Spatial ELA rescues to true 50.0 IRE
        //         when y+/-1 clean, and backs off to 48.0 IRE under multi-line rot!)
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
        err_y = (out_y_ire[312] > 50.0) ? (out_y_ire[312] - 50.0) : (50.0 - out_y_ire[312]);
        if (err_y > 0.5 || !out_spat_hit[312] || out_temp_hit[312])
            $fatal(1, "Test 2 moving Spatial ELA DOC failed! Y=%.2f (exp 50.0) spat=%0b temp=%0b",
                   out_y_ire[312], out_spat_hit[312], out_temp_hit[312]);
        for (x = 300; x <= 320; x++) mem_vrep[x] = 2'b11; // both y-1 and y+1 also rotted
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 48.0) ? (out_y_ire[312] - 48.0) : (48.0 - out_y_ire[312]);
        if (err_y > 0.5 || out_spat_hit[312])
            $fatal(1, "Test 2 multi-line rot backoff failed! Y=%.2f (exp 48.0) spat=%0b",
                   out_y_ire[312], out_spat_hit[312]);
        $display("[PASS] Test 2: Moving scene Spatial ELA restored Y=50.00 IRE (zero ghosting) & multi-line rot backed off cleanly (48.00 IRE)");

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

        // =====================================================================
        // TEST 10 (N1): Donor quarantine on CLEAN cur pixel!
        //         Static scene Y=70, C=15. t-2 has a huge dropout at x=300..324
        //         (corrupted to Y=10, C=0, donor_repaired[2]=1). Clean cur MUST NOT
        //         inherit any dropout ghost echo from t-2!
        // =====================================================================
        clear_rows(70.0, 15.0, 70.0, 15.0, 70.0, 15.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) begin
            mem_row[12][x] = pack_q7(10.0);
            mem_c2[5][x]   = pack_q7(0.0);
            mem_drep[x]    = 4'b0100; // t-2 repaired!
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 70.0) ? (out_y_ire[312] - 70.0) : (70.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 15.0) ? (out_c_ire[312] - 15.0) : (15.0 - out_c_ire[312]);
        if (err_y > 0.5 || err_c > 0.5)
            $fatal(1, "Test 10 donor quarantine on clean cur failed! Y=%.2f (exp 70), C=%.2f (exp 15)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 10 (N1): Donor quarantine blocked t-2 dropout ghost echo on clean cur (Y=%.2f, C=%.2f)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 11 (N1): Donor quarantine on DOUBLE-DROPOUT!
        //         cur is repaired (bad spatial 20 IRE) AND t-2 is ALSO repaired (bad 5 IRE,
        //         donor_repaired[2]=1), while t+2 is clean (70 IRE, C=15) and dup_next=1.
        //         MUST block corrupted t-2 and rescue cur cleanly to Y=70, C=15!
        // =====================================================================
        clear_rows(70.0, 15.0, 5.0, 0.0, 70.0, 15.0, 1'b1, 1'b1);
        dup_next = 1'b1;
        for (x = 300; x <= 324; x++) begin
            mem_row[2][x]  = pack_q7(20.0);
            mem_c2[0][x]   = pack_q7(0.0);
            mem_rep[x]     = 1'b1;
            mem_drep[x]    = 4'b0100; // t-2 also repaired!
        end
        run_one_line(1'b1);
        err_y = (out_y_ire[312] > 70.0) ? (out_y_ire[312] - 70.0) : (70.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 15.0) ? (out_c_ire[312] - 15.0) : (15.0 - out_c_ire[312]);
        if (err_y > 0.5 || err_c > 0.5)
            $fatal(1, "Test 11 double-dropout quarantine failed! Y=%.2f (exp 70), C=%.2f (exp 15)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 11 (N1): Double-dropout quarantined corrupted t-2 and restored clean Y=%.2f, C=%.2f",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 12 (N2): Exact 2:3 film dup-twin DOC right at left active edge (x=140..156)!
        //         Moving 24p scene: t-2==cur==75 IRE (C=20), t+2==15 IRE (C=0), dup_prev=1.
        //         Dropout starts at x=140 (before 1-sided EMA can ever lock!).
        //         MUST restore exact Y=75.0 IRE, C=20.0 IRE with zero ghosting!
        // =====================================================================
        clear_rows(75.0, 20.0, 75.0, 20.0, 15.0, 0.0, 1'b1, 1'b1);
        dup_prev = 1'b1;
        for (x = 140; x <= 160; x++) begin
            mem_row[2][x] = pack_q7(25.0);
            mem_c2[0][x]  = pack_q7(0.0);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b0);
        err_y = (out_y_ire[148] > 75.0) ? (out_y_ire[148] - 75.0) : (75.0 - out_y_ire[148]);
        err_c = (out_c_ire[148] > 20.0) ? (out_c_ire[148] - 20.0) : (20.0 - out_c_ire[148]);
        if (err_y > 0.5 || err_c > 0.5)
            $fatal(1, "Test 12 N2 dup-twin moving film DOC failed! Y=%.2f (exp 75), C=%.2f (exp 20)", out_y_ire[148], out_c_ire[148]);
        $display("[PASS] Test 12 (N2): Exact 2:3 dup-twin restored moving-film dropout at x=148 (Y=%.2f, C=%.2f)",
                 out_y_ire[148], out_c_ire[148]);

        // =====================================================================
        // TEST 13 (N2): Exact 2:3 dup-twin shallow-fade click rescue on moving film!
        //         Moving 24p: dup_prev=1, t-2==cur==40 IRE (y-1/y+1==40), t+2==80 IRE.
        //         Shallow fade at x=150 injects +30 IRE spark (70 IRE) -> MUST heal to 40 IRE!
        // =====================================================================
        clear_rows(40.0, 0.0, 40.0, 0.0, 80.0, 0.0, 1'b1, 1'b1);
        dup_prev = 1'b1;
        mem_row[2][150] = pack_q7(70.0);
        mem_sh[150]     = 1'b1;
        run_one_line(1'b0);
        err_y = (out_y_ire[150] > 40.0) ? (out_y_ire[150] - 40.0) : (40.0 - out_y_ire[150]);
        if (err_y > 0.5)
            $fatal(1, "Test 13 N2 dup-twin shallow click failed! Y=%.2f (exp 40)", out_y_ire[150]);
        $display("[PASS] Test 13 (N2): Exact 2:3 dup-twin healed moving-film shallow click (70 -> %.2f IRE)", out_y_ire[150]);

        // =====================================================================
        // TEST 14 (N3): Co-sited t+-1 backup DOC on sandwiched 24p middle field B_o!
        //         t-2=15 IRE (frame A), t+2=85 IRE (frame C), dup_prev=dup_next=0,
        //         BUT t-1=55 IRE (C=-14 opp) and t+1=55 IRE (C=-14 opp) are BOTH frame B!
        //         Deep multi-line scratch at x=300..324 has bad spatial 20 IRE, C=0.
        //         N3 MUST restore exact Y=55.0 IRE, C=14.0 IRE!
        // =====================================================================
        clear_rows(55.0, 14.0, 15.0, 0.0, 85.0, 0.0, 1'b1, 1'b1);
        row_phase[6] = -16'sd32768; // t-1 opposite phase
        row_phase[9] = -16'sd32768; // t+1 opposite phase
        for (x = 0; x < WIDTH; x++) begin
            real ph_c;
            ph_c = (x % 4 == 0) ? 1.0 : (x % 4 == 2) ? -1.0 : 0.0;
            mem_row[6][x] = pack_q7(55.0 - 14.0 * ph_c);
            mem_row[9][x] = pack_q7(55.0 - 14.0 * ph_c);
            mem_c2[3][x]  = pack_q7(-14.0 * ph_c);
            mem_c2[4][x]  = pack_q7(-14.0 * ph_c);
        end
        for (x = 300; x <= 324; x++) begin
            mem_row[2][x] = pack_q7(20.0);
            mem_c2[0][x]  = pack_q7(0.0);
            mem_rep[x]    = 1'b1;
        end
        run_one_line(1'b0);
        err_y = (out_y_ire[312] > 55.0) ? (out_y_ire[312] - 55.0) : (55.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 14.0) ? (out_c_ire[312] - 14.0) : (14.0 - out_c_ire[312]);
        if (err_y > 0.5 || err_c > 0.5)
            $fatal(1, "Test 14 N3 co-sited t+-1 backup DOC failed! Y=%.2f (exp 55), C=%.2f (exp 14)", out_y_ire[312], out_c_ire[312]);
        $display("[PASS] Test 14 (N3): Co-sited t+-1 rescued 24p sandwiched-field scratch (Y=%.2f, C=%.2f)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 15 (v1.6.0 ELA): Moving +45 deg & -45 deg diagonal edges + vertical bias!
        //         t-2=10 IRE, t+2=90 IRE -> motion-vetoed (wy=0).
        //         +45 deg (/) edge at x=310: up=80 for x>=311, dn=80 for x>=309 -> true y(310)=80!
        //         Vertical avg would give 50 IRE (30 IRE stair-step!); ELA MUST give 80.0 IRE!
        //         -45 deg (\) edge at x=510: up=80 for x<=509, dn=80 for x<=511 -> true y(510)=80!
        //         Flat+1.5 IRE tilt at x=710: +2 IRE vertical bias MUST prefer 0-deg vertical!
        // =====================================================================
        clear_rows(20.0, 0.0, 10.0, 0.0, 90.0, 0.0, 1'b1, 1'b1);
        for (x = 280; x <= 340; x++) begin
            mem_row[1][x] = pack_q7((x >= 311) ? 80.0 : 20.0);
            mem_row[2][x] = pack_q7((x >= 310) ? 80.0 : 20.0);
            mem_row[3][x] = pack_q7((x >= 309) ? 80.0 : 20.0);
        end
        for (x = 480; x <= 540; x++) begin
            mem_row[1][x] = pack_q7((x <= 509) ? 80.0 : 20.0);
            mem_row[2][x] = pack_q7((x <= 510) ? 80.0 : 20.0);
            mem_row[3][x] = pack_q7((x <= 511) ? 80.0 : 20.0);
        end
        // Vertical bias test at x=710: up(709..711) = [50.0, 50.0, 51.5], dn(709..711) = [51.5, 51.5, 50.0]
        // d0 = |50.0 - 51.5| = 1.5 IRE (< 2.0 IRE bias!), dp = |51.5 - 51.5| = 0.0 IRE -> vertical avg 50.75 wins!
        for (x = 690; x <= 730; x++) begin
            mem_row[1][x] = pack_q7((x >= 711) ? 51.5 : 50.0);
            mem_row[2][x] = pack_q7(50.75);
            mem_row[3][x] = pack_q7((x >= 711) ? 50.0 : 51.5);
        end
        for (x = 306; x <= 314; x++) begin mem_row[2][x] = pack_q7(0.0); mem_rep[x] = 1'b1; end
        for (x = 506; x <= 514; x++) begin mem_row[2][x] = pack_q7(0.0); mem_rep[x] = 1'b1; end
        for (x = 708; x <= 712; x++) begin mem_row[2][x] = pack_q7(0.0); mem_rep[x] = 1'b1; end
        run_one_line(1'b0);
        err_y = (out_y_ire[310] > 80.0) ? (out_y_ire[310] - 80.0) : (80.0 - out_y_ire[310]);
        if (err_y > 1.0 || !out_spat_hit[310])
            $fatal(1, "Test 15 +45 deg ELA failed at x=310: Y=%.2f (exp 80.0, vert would be 50) spat=%0b", out_y_ire[310], out_spat_hit[310]);
        err_y = (out_y_ire[510] > 80.0) ? (out_y_ire[510] - 80.0) : (80.0 - out_y_ire[510]);
        if (err_y > 1.0 || !out_spat_hit[510])
            $fatal(1, "Test 15 -45 deg ELA failed at x=510: Y=%.2f (exp 80.0, vert would be 50) spat=%0b", out_y_ire[510], out_spat_hit[510]);
        err_y = (out_y_ire[710] > 50.75) ? (out_y_ire[710] - 50.75) : (50.75 - out_y_ire[710]);
        if (err_y > 0.25)
            $fatal(1, "Test 15 +2 IRE vertical bias failed at x=710: Y=%.2f (exp 50.75, diag would be 51.50)", out_y_ire[710]);
        $display("[PASS] Test 15 (v1.6.0 ELA): Moving +45 deg Y=%.2f, -45 deg Y=%.2f, +2 IRE bias Y=%.2f (spat_hits=%0d)",
                 out_y_ire[310], out_y_ire[510], out_y_ire[710], spat_hit_cnt);

        // =====================================================================
        // TEST 16 (v1.6.0 Multi-line rot): Single-clean-neighbor fallback!
        //         Moving scene (wy=0), y-1 corrupted to 5 IRE WITH vert_repaired[0]=1,
        //         y+1 clean at 72 IRE (vert_repaired[1]=0), cur corrupted to 10 IRE -> MUST rescue 72.0 IRE!
        // =====================================================================
        clear_rows(72.0, 12.0, 15.0, 0.0, 90.0, 0.0, 1'b1, 1'b1);
        for (x = 300; x <= 324; x++) begin
            mem_row[1][x] = pack_q7(5.0);
            mem_c2[1][x]  = pack_q7(0.0);
            mem_row[2][x] = pack_q7(10.0);
            mem_c2[0][x]  = pack_q7(0.0);
            mem_rep[x]    = 1'b1;
            mem_vrep[x]   = 2'b01; // y-1 is rotted, y+1 is clean!
        end
        run_one_line(1'b0);
        err_y = (out_y_ire[312] > 72.0) ? (out_y_ire[312] - 72.0) : (72.0 - out_y_ire[312]);
        err_c = (out_c_ire[312] > 12.0) ? (out_c_ire[312] - 12.0) : (12.0 - out_c_ire[312]);
        if (err_y > 0.5 || err_c > 0.5 || !out_spat_hit[312])
            $fatal(1, "Test 16 single-clean-neighbor fallback failed: Y=%.2f (exp 72), C=%.2f (exp 12), spat=%0b",
                   out_y_ire[312], out_c_ire[312], out_spat_hit[312]);
        $display("[PASS] Test 16 (v1.6.0 Multi-line rot): Ignored rot y-1 and rescued clean y+1 (Y=%.2f, C=%.2f)",
                 out_y_ire[312], out_c_ire[312]);

        // =====================================================================
        // TEST 17 (v1.6.0 doc_mode): 0-LSB clean invariance + Off(0) bypass + Heavy Rot(2) shallow ELA!
        // =====================================================================
        begin
            logic signed [25:0] ref_y_m0[0:WIDTH-1];
            logic signed [24:0] ref_c_m0[0:WIDTH-1];
            // 17A: Clean pixels (no dropouts) MUST be 0-LSB bit-exact across doc_mode = 0, 1, 2!
            clear_rows(63.25, 18.5, 63.25, 18.5, 63.25, 18.5, 1'b1, 1'b1);
            doc_mode = 2'd0; run_one_line(1'b1);
            if (temp_hit_cnt != 0 || spat_hit_cnt != 0)
                $fatal(1, "Test 17A clean hits non-zero in Off mode: t=%0d s=%0d", temp_hit_cnt, spat_hit_cnt);
            for (x = 0; x < WIDTH; x++) begin ref_y_m0[x] = out_y_raw[x]; ref_c_m0[x] = out_c_raw[x]; end
            doc_mode = 2'd1; run_one_line(1'b1);
            if (temp_hit_cnt != 0 || spat_hit_cnt != 0)
                $fatal(1, "Test 17A clean hits non-zero in Normal mode: t=%0d s=%0d", temp_hit_cnt, spat_hit_cnt);
            for (x = 0; x < WIDTH; x++)
                if (out_y_raw[x] !== ref_y_m0[x] || out_c_raw[x] !== ref_c_m0[x])
                    $fatal(1, "Test 17A clean 0-LSB mismatch Normal vs Off at x=%0d", x);
            doc_mode = 2'd2; run_one_line(1'b1);
            if (temp_hit_cnt != 0 || spat_hit_cnt != 0)
                $fatal(1, "Test 17A clean hits non-zero in Heavy Rot mode: t=%0d s=%0d", temp_hit_cnt, spat_hit_cnt);
            for (x = 0; x < WIDTH; x++)
                if (out_y_raw[x] !== ref_y_m0[x] || out_c_raw[x] !== ref_c_m0[x])
                    $fatal(1, "Test 17A clean 0-LSB mismatch Heavy Rot vs Off at x=%0d", x);

            // 17B: doc_mode=0 (Off) completely bypasses static & spatial DOC!
            clear_rows(70.0, 15.0, 70.0, 15.0, 70.0, 15.0, 1'b1, 1'b1);
            for (x = 300; x <= 324; x++) begin mem_row[2][x] = pack_q7(20.0); mem_c2[0][x] = pack_q7(0.0); mem_rep[x] = 1'b1; end
            doc_mode = 2'd0; run_one_line(1'b1);
            err_y = (out_y_ire[312] > 20.0) ? (out_y_ire[312] - 20.0) : (20.0 - out_y_ire[312]);
            if (err_y > 0.5 || temp_hit_cnt != 0 || spat_hit_cnt != 0)
                $fatal(1, "Test 17B Off mode did not bypass DOC! Y=%.2f t=%0d s=%0d", out_y_ire[312], temp_hit_cnt, spat_hit_cnt);

            // 17C: Moving shallow spark (+25 IRE excursion on wy==0): Normal leaves untouched, Heavy Rot rescues via ELA!
            clear_rows(50.0, 0.0, 15.0, 0.0, 88.0, 0.0, 1'b1, 1'b1);
            for (x = 300; x <= 320; x++) begin mem_row[2][x] = pack_q7(75.0); mem_sh[x] = 1'b1; end
            doc_mode = 2'd1; run_one_line(1'b0);
            if (out_y_ire[310] < 70.0 || out_spat_hit[310])
                $fatal(1, "Test 17C Normal mode unexpectedly altered moving shallow pixel: Y=%.2f spat=%0b", out_y_ire[310], out_spat_hit[310]);
            doc_mode = 2'd2; run_one_line(1'b0);
            err_y = (out_y_ire[310] > 50.0) ? (out_y_ire[310] - 50.0) : (50.0 - out_y_ire[310]);
            if (err_y > 0.5 || !out_spat_hit[310])
                $fatal(1, "Test 17C Heavy Rot failed to ELA-rescue moving shallow spark: Y=%.2f spat=%0b", out_y_ire[310], out_spat_hit[310]);
            doc_mode = 2'd1;
            $display("[PASS] Test 17 (v1.6.0 doc_mode): 0-LSB clean invariance (0/1/2), Off bypass (Y=20.00), Heavy Rot moving shallow spark (75 -> %.2f IRE, spat_hits=%0d)",
                     out_y_ire[310], spat_hit_cnt);
        end

        $display("PASS ALL COMB3D TEMPORAL DOC CHECKS");
        $finish;
    end
endmodule
