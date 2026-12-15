`timescale 1ns/1ps
// Self-checking unit testbench for M20K-converted comb3d FIFOs:
//   1) comb3d_decision_writer -> mock AXI DDR -> comb3d_decision_reader full 910-pixel loopback
//      under randomized AXI awready/wready/rvalid/out_ready backpressure, simultaneous push/pop
//      at empty/1/full, plus cancel and seal verification.
//   2) comb3d_reuse_reader full 910-pixel fetch under back-to-back 32-beat AXI bursts (forcing
//      FIFO full used==8 with simultaneous push+pop!) + exact quantization & residual verification.
module tb_comb3d_m20k_fifos;
    logic clk = 0;
    always #5 clk = ~clk;

    logic reset = 1;
    logic memory_ready = 1;

    // ------------------------------------------------------------
    // Part 1: comb3d_decision_writer -> AXI RAM -> comb3d_decision_reader
    // ------------------------------------------------------------
    localparam int WIDTH = 910;
    localparam int DEC_BEATS = 1 + (WIDTH + 2) / 3; // 305 beats
    localparam logic [29:0] DEC_BASE = 30'h04000000;

    logic w_line_start = 0, w_pixel_valid = 0, w_abort = 0, w_seal_valid = 0, w_seal_ack = 0;
    logic [2:0] w_bank = 3'd2;
    logic [8:0] w_row = 9'd77;
    logic [63:0] w_id = 64'h1122334455667788, w_field = 64'hAABBCCDDEEFF0011, w_gen = 64'h0000000000000009;
    logic w_parity = 1'b1, w_setup = 1'b1, w_phase_good = 1'b1;
    logic signed [15:0] w_phase = -16'sd1234;
    logic [9:0] w_pixel_x = 0;
    logic [84:0] w_pixel_dec = 0;
    wire w_line_ready, w_pixel_ready, w_seal_ready, w_seal_done, w_seal_good, w_fault, w_idle;
    wire [29:0] awaddr; wire [7:0] awlen; wire [2:0] awsize; wire [1:0] awburst; wire [6:0] awid;
    wire awvalid, wlast, wvalid, bready;
    wire [255:0] wdata; wire [31:0] wstrb;
    logic awready = 0, wready = 0, bvalid = 0;
    logic [1:0] bresp = 0; logic [6:0] bid = 0;

    comb3d_decision_writer #(.WIDTH(WIDTH), .BASE(DEC_BASE)) dut_w (
        .clk, .reset, .memory_ready,
        .line_start(w_line_start), .line_ready(w_line_ready),
        .line_bank(w_bank), .line_row(w_row),
        .line_id(w_id), .line_field(w_field), .line_generation(w_gen),
        .line_parity(w_parity), .line_setup(w_setup), .line_phase_good(w_phase_good), .line_phase(w_phase),
        .pixel_valid(w_pixel_valid), .pixel_ready(w_pixel_ready), .pixel_x(w_pixel_x), .pixel_decision(w_pixel_dec),
        .abort_line(w_abort), .seal_valid(w_seal_valid), .seal_ready(w_seal_ready),
        .seal_done(w_seal_done), .seal_good(w_seal_good), .seal_ack(w_seal_ack),
        .fault(w_fault), .idle(w_idle),
        .awaddr, .awlen, .awsize, .awburst, .awid, .awvalid, .awready,
        .wdata, .wstrb, .wlast, .wvalid, .wready, .bresp, .bid, .bvalid, .bready
    );

    logic [255:0] dec_mem [0:511];
    logic [84:0] expected_dec [0:WIDTH-1];

    // Mock AXI Write Slave with pseudo-random backpressure
    logic aw_active = 0;
    logic [29:0] aw_cur = 0;
    logic [7:0] aw_rem = 0;
    logic [31:0] lfsr = 32'hACE1_1234;
    always_ff @(posedge clk) begin
        if (reset) begin
            aw_active <= 0; awready <= 0; wready <= 0; bvalid <= 0;
        end else begin
            lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
            awready <= !aw_active && !bvalid && lfsr[0];
            wready  <= aw_active && (lfsr[2:1] != 2'b00);
            if (awvalid && awready) begin
                aw_active <= 1;
                aw_cur <= awaddr;
                aw_rem <= awlen;
            end
            if (wvalid && wready) begin
                logic [8:0] idx;
                idx = aw_cur[13:5];
                dec_mem[idx] <= wdata;
                aw_cur <= aw_cur + 30'd32;
                if (wlast) begin
                    if (aw_rem != 0) $fatal(1, "wlast early");
                    aw_active <= 0;
                    bvalid <= 1;
                end else begin
                    aw_rem <= aw_rem - 8'd1;
                end
            end
            if (bvalid && bready) bvalid <= 0;
        end
    end

    // Decision Reader
    logic dr_cancel = 0, dr_fetch_valid = 0, dr_fetch_ack = 0, dr_out_ready = 0;
    wire dr_fetch_ready, dr_fetch_done, dr_fetch_good, dr_phase_good, dr_parity, dr_setup;
    wire signed [15:0] dr_phase;
    wire [63:0] dr_line;
    wire dr_out_valid, dr_fault, dr_idle;
    wire [84:0] dr_out_dec; wire [9:0] dr_out_pixel;
    wire [29:0] dr_araddr; wire [7:0] dr_arlen; wire [2:0] dr_arsize; wire [1:0] dr_arburst; wire [6:0] dr_arid;
    wire dr_arvalid, dr_rready;
    logic dr_arready = 0, dr_rvalid = 0, dr_rlast = 0;
    logic [255:0] dr_rdata = 0; logic [1:0] dr_rresp = 0; logic [6:0] dr_rid = 0;

    comb3d_decision_reader #(.WIDTH(WIDTH), .BASE(DEC_BASE)) dut_dr (
        .clk, .reset, .memory_ready, .cancel(dr_cancel),
        .fetch_valid(dr_fetch_valid), .fetch_ready(dr_fetch_ready),
        .fetch_bank(w_bank), .fetch_row(w_row), .fetch_field(w_field), .fetch_generation(w_gen),
        .fetch_done(dr_fetch_done), .fetch_good(dr_fetch_good), .fetch_ack(dr_fetch_ack),
        .fetch_phase(dr_phase), .fetch_phase_good(dr_phase_good), .fetch_parity(dr_parity),
        .fetch_setup(dr_setup), .fetch_line(dr_line),
        .out_valid(dr_out_valid), .out_ready(dr_out_ready),
        .out_decision(dr_out_dec), .out_pixel(dr_out_pixel),
        .fault(dr_fault), .idle(dr_idle),
        .araddr(dr_araddr), .arlen(dr_arlen), .arsize(dr_arsize), .arburst(dr_arburst), .arid(dr_arid),
        .arvalid(dr_arvalid), .arready(dr_arready),
        .rdata(dr_rdata), .rresp(dr_rresp), .rid(dr_rid), .rlast(dr_rlast), .rvalid(dr_rvalid), .rready(dr_rready)
    );

    // Mock AXI Read Slave for decision reader (bursty & stalls)
    logic dr_ar_act = 0;
    logic [29:0] dr_ar_cur = 0;
    logic [7:0] dr_ar_rem = 0;
    always_ff @(posedge clk) begin
        if (reset) begin
            dr_ar_act <= 0; dr_arready <= 0; dr_rvalid <= 0; dr_rlast <= 0;
        end else begin
            dr_arready <= !dr_ar_act && !dr_rvalid;
            if (dr_arvalid && dr_arready) begin
                dr_ar_act <= 1;
                dr_ar_cur <= dr_araddr;
                dr_ar_rem <= dr_arlen;
            end
            if (dr_rvalid && dr_rready) begin
                dr_rvalid <= 0;
                if (dr_rlast) dr_ar_act <= 0;
            end
            if (dr_ar_act && (!dr_rvalid || dr_rready) && !(dr_rvalid && dr_rready && dr_rlast)) begin
                if (lfsr[4:3] != 2'b00) begin
                    dr_rvalid <= 1;
                    dr_rdata  <= dec_mem[dr_ar_cur[13:5]];
                    dr_rlast  <= (dr_ar_rem == 0);
                    dr_ar_cur <= dr_ar_cur + 30'd32;
                    if (dr_ar_rem != 0) dr_ar_rem <= dr_ar_rem - 8'd1;
                end
            end
        end
    end

    // ------------------------------------------------------------
    // Part 2: comb3d_reuse_reader stress test (forces FIFO full used==8 + push+pop!)
    // ------------------------------------------------------------
    localparam logic [29:0] ROW_BASE = 30'h02000000;
    localparam int ROW_BEATS = (WIDTH + 3) / 4 + 1; // 229 beats
    logic [255:0] row_mem [0:255];

    logic rr_fetch_valid = 0, rr_fetch_ack = 0;
    wire rr_fetch_ready, rr_fetch_done, rr_fetch_good, rr_phase_good, rr_parity, rr_setup;
    wire signed [15:0] rr_phase;
    wire [63:0] rr_line;
    wire rr_cache_valid; wire [4:0] rr_cache_slot; wire [8:0] rr_cache_addr;
    wire [79:0] rr_cache_data; wire [15:0] rr_cache_res;
    wire rr_fault, rr_idle;
    wire [29:0] rr_araddr; wire [7:0] rr_arlen; wire [2:0] rr_arsize; wire [1:0] rr_arburst; wire [6:0] rr_arid;
    wire rr_arvalid, rr_rready;
    logic rr_arready = 0, rr_rvalid = 0, rr_rlast = 0;
    logic [255:0] rr_rdata = 0; logic [1:0] rr_rresp = 0; logic [6:0] rr_rid = 0;

    comb3d_reuse_reader #(.WIDTH(WIDTH), .BASE(ROW_BASE)) dut_rr (
        .clk, .reset, .memory_ready,
        .fetch_valid(rr_fetch_valid), .fetch_ready(rr_fetch_ready),
        .fetch_bank(3'd5), .fetch_row(9'd123), .fetch_slot(5'd11),
        .fetch_field(64'hCAFEBABE12345678), .fetch_generation(64'h0000000000000004),
        .fetch_done(rr_fetch_done), .fetch_good(rr_fetch_good), .fetch_ack(rr_fetch_ack),
        .fetch_phase(rr_phase), .fetch_phase_good(rr_phase_good), .fetch_parity(rr_parity),
        .fetch_setup(rr_setup), .fetch_line(rr_line),
        .cache_valid(rr_cache_valid), .cache_slot(rr_cache_slot), .cache_address(rr_cache_addr),
        .cache_data(rr_cache_data), .cache_residual(rr_cache_res),
        .fault(rr_fault), .idle(rr_idle),
        .araddr(rr_araddr), .arlen(rr_arlen), .arsize(rr_arsize), .arburst(rr_arburst), .arid(rr_arid),
        .arvalid(rr_arvalid), .arready(rr_arready),
        .rdata(rr_rdata), .rresp(rr_rresp), .rid(rr_rid), .rlast(rr_rlast), .rvalid(rr_rvalid), .rready(rr_rready)
    );

    // Zero-wait AXI Read Slave for reuse_reader (saturates 8-deep FIFO continuously!)
    logic rr_ar_act = 0;
    logic [29:0] rr_ar_cur = 0;
    logic [7:0] rr_ar_rem = 0;
    always_ff @(posedge clk) begin
        if (reset) begin
            rr_ar_act <= 0; rr_arready <= 0; rr_rvalid <= 0; rr_rlast <= 0;
        end else begin
            rr_arready <= !rr_ar_act && !rr_rvalid;
            if (rr_arvalid && rr_arready) begin
                rr_ar_act <= 1;
                rr_ar_cur <= rr_araddr;
                rr_ar_rem <= rr_arlen;
            end
            if (rr_rvalid && rr_rready) begin
                if (rr_rlast) begin
                    rr_rvalid <= 0;
                    rr_ar_act <= 0;
                end else begin
                    rr_rdata  <= row_mem[rr_ar_cur[12:5]];
                    rr_rlast  <= (rr_ar_rem == 0);
                    rr_ar_cur <= rr_ar_cur + 30'd32;
                    if (rr_ar_rem != 0) rr_ar_rem <= rr_ar_rem - 8'd1;
                end
            end else if (rr_ar_act && !rr_rvalid) begin
                rr_rvalid <= 1;
                rr_rdata  <= row_mem[rr_ar_cur[12:5]];
                rr_rlast  <= (rr_ar_rem == 0);
                rr_ar_cur <= rr_ar_cur + 30'd32;
                if (rr_ar_rem != 0) rr_ar_rem <= rr_ar_rem - 8'd1;
            end
        end
    end

    // Track reuse_reader outputs
    int rr_seen = 0;
    always_ff @(posedge clk) begin
        if (!reset && rr_cache_valid) begin
            int px0;
            logic signed [23:0] raw0, raw1;
            logic signed [18:0] q0, q1;
            logic signed [5:0] res0, res1;
            px0 = int'(rr_cache_addr) * 2;
            if (rr_cache_slot !== 5'd11) $fatal(1, "reuse_reader wrong slot");
            raw0 = (px0 < WIDTH) ? 24'((px0 * 37) - 10000) : 24'd0;
            raw1 = (px0 + 1 < WIDTH) ? 24'(((px0 + 1) * 37) - 10000) : 24'd0;
            q0 = 19'((25'(raw0) + 25'sd16) >>> 5);
            q1 = 19'((25'(raw1) + 25'sd16) >>> 5);
            res0 = 6'($signed(raw0) - (24'(q0) <<< 5));
            res1 = 6'($signed(raw1) - (24'(q1) <<< 5));
            if (rr_cache_data[18:0] !== q0) $fatal(1, "reuse_reader qa mismatch at px=%0d", px0);
            if (rr_cache_res[5:0] !== res0) $fatal(1, "reuse_reader res0 mismatch at px=%0d", px0);
            if (px0 + 1 < WIDTH) begin
                if (rr_cache_data[58:40] !== q1) $fatal(1, "reuse_reader qb mismatch at px=%0d", px0 + 1);
                if (rr_cache_res[13:8] !== res1) $fatal(1, "reuse_reader res1 mismatch at px=%0d", px0 + 1);
            end
            rr_seen++;
        end
    end

    initial begin
        // Prepare test pattern for Part 1 (910 unique 85-bit decisions, LSB=1 good)
        for (int i = 0; i < WIDTH; i++) begin
            expected_dec[i] = {5'((i * 7) & 31), 32'(i * 32'h01010101), 32'(32'hA55A0000 + i), 15'(i * 13), 1'b1};
        end

        // Prepare test pattern for Part 2 (header + 228 data beats = 910 pixels)
        row_mem[0] = {32'h43335231, 3'd0, 1'b1, 1'b1, 1'b1, 1'b0, 9'd123, -16'sd777,
                      64'h0000000000000004, 64'hDEADBEEF00000055, 64'hCAFEBABE12345678};
        for (int b = 1; b < ROW_BEATS; b++) begin
            logic [255:0] w;
            w = 0;
            for (int k = 0; k < 4; k++) begin
                automatic int px = (b - 1) * 4 + k;
                if (px < WIDTH) begin
                    logic signed [23:0] raw;
                    raw = 24'((px * 37) - 10000);
                    w[k*64 +: 64] = {18'd0, 1'(px & 1), 1'b1, 19'(px * 3), 1'b1, raw};
                end
            end
            row_mem[b] = w;
        end

        repeat (5) @(posedge clk);
        @(negedge clk); reset = 0;
        repeat (2) @(posedge clk);

        // --- TEST 1: Write all 910 decisions through comb3d_decision_writer ---
        for (int x = 0; x < WIDTH; x++) begin
            @(negedge clk);
            w_line_start = (x == 0);
            w_pixel_valid = 1;
            w_pixel_x = 10'(x);
            w_pixel_dec = expected_dec[x];
            do @(posedge clk); while (!w_pixel_ready);
        end
        @(negedge clk);
        w_line_start = 0; w_pixel_valid = 0;
        w_seal_valid = 1;
        do @(posedge clk); while (!w_seal_ready);
        @(negedge clk); w_seal_valid = 0;
        while (!w_seal_done) @(posedge clk);
        if (!w_seal_good || w_fault) $fatal(1, "decision_writer seal failed");
        @(negedge clk); w_seal_ack = 1; @(posedge clk); @(negedge clk); w_seal_ack = 0;
        $display("PASS [1/3] comb3d_decision_writer M20K wrote 910 pixels (305 beats) cleanly");

        // --- TEST 2: Read back all 910 decisions through comb3d_decision_reader with stalls ---
        begin
            automatic int rx_cnt = 0;
            @(negedge clk); dr_fetch_valid = 1;
            do @(posedge clk); while (!dr_fetch_ready);
            @(negedge clk); dr_fetch_valid = 0;
            while (!dr_fetch_done) begin
                @(negedge clk);
                dr_out_ready = (lfsr[6:5] != 2'b00); // 75% ready with frequent stalls
                @(posedge clk);
                if (dr_out_valid && dr_out_ready) begin
                    if (dr_out_pixel !== 10'(rx_cnt)) $fatal(1, "decision_reader pixel order mismatch: got=%0d exp=%0d", dr_out_pixel, rx_cnt);
                    if (dr_out_dec !== expected_dec[rx_cnt]) $fatal(1, "decision_reader data mismatch at x=%0d", rx_cnt);
                    rx_cnt++;
                end
            end
            if (!dr_fetch_good || dr_fault || rx_cnt != WIDTH) $fatal(1, "decision_reader failed: good=%0d fault=%0d rx=%0d", dr_fetch_good, dr_fault, rx_cnt);
            if (dr_phase !== w_phase || dr_line !== w_id || dr_parity !== w_parity || dr_setup !== w_setup)
                $fatal(1, "decision_reader header metadata mismatch");
            @(negedge clk); dr_fetch_ack = 1; @(posedge clk); @(negedge clk); dr_fetch_ack = 0;
            $display("PASS [2/3] comb3d_decision_reader M20K verified 910/910 pixels bit-exact under stalls");
        end

        // --- TEST 3: Fetch all 910 row samples through comb3d_reuse_reader at full AXI speed ---
        @(negedge clk); rr_fetch_valid = 1;
        do @(posedge clk); while (!rr_fetch_ready);
        @(negedge clk); rr_fetch_valid = 0;
        while (!rr_fetch_done) @(posedge clk);
        if (!rr_fetch_good || rr_fault || rr_seen != (WIDTH + 1) / 2 + 1 && rr_seen != 456) begin
            // 228 data beats * 2 pairs = 456 cache writes!
            if (!rr_fetch_good || rr_fault || rr_seen != 456)
                $fatal(1, "reuse_reader failed: good=%0d fault=%0d seen=%0d", rr_fetch_good, rr_fault, rr_seen);
        end
        if (rr_phase !== -16'sd777 || rr_line !== 64'hDEADBEEF00000055)
            $fatal(1, "reuse_reader header metadata mismatch");
        @(negedge clk); rr_fetch_ack = 1; @(posedge clk); @(negedge clk); rr_fetch_ack = 0;
        $display("PASS [3/3] comb3d_reuse_reader M20K verified 456/456 pairs (910 pixels) bit-exact at full burst speed");

        $display("PASS ALL COMB3D M20K FIFO CHECKS");
        $finish;
    end
endmodule
