`timescale 1ns/1ps
// ============================================================================
// v1.6.0 End-to-End Spatial ELA DOC, Multi-Line Rot, doc_mode (0/1/2), and
// Temporal/Spatial Rescue Telemetry Suite (BOTH PAL & NTSC comb3d_board_engine):
//   1. tb_pal_v160_doc:
//      - Real PAL comb3d_board_engine(PAL_MODE=1, PAL_COMB_MODE=2) + AXI RAM +
//        rgb_shared_line(PAL_MODE=1), compact 12-row frame (slots 20..31)
//      - Tests on moving scene (t-4 != t+4 -> temporal motion veto w_t=0):
//        (A) +45 deg (/) diagonal luma edge dropout -> PAL 3-dir ELA < 2.0 IRE
//        (B) -45 deg (\) diagonal luma edge dropout -> PAL 3-dir ELA < 2.0 IRE
//        (C) Saturated 75% Red bar dropout (0 IRE)  -> PAL ELA Y + exact phase (U,V)!
//        (D) Multi-line rot (y-1 AND y rotted, y+1 clean) -> ignores rot y-1, rescues y+1!
//        (E) Heavy Rot (doc_mode=2) rescues moving shallow spark vs Normal (doc_mode=1)
//        (F) Off (doc_mode=0) bypasses DOC cleanly, 0 counter delta, 0-LSB clean invariance
//        (G) doc_temp_word (0xC) & doc_spat_word (0x9) headers & live rescue increments!
//   2. tb_ntsc_v160_worker_doc:
//      - Real NTSC comb3d_board_engine(PAL_MODE=0) + AXI RAM + time-multiplexed
//        comb3d_residual_cache vert_repaired = {dn_rep_r, up_rep_r}
//      - Verifies moving +45 deg ELA, DDR multi-line rot single-clean-neighbor fallback
//        (proving up_rep_r/dn_rep_r micro-slot alignment!), Off(0)/Normal(1)/Heavy(2),
//        and doc_temp_word (0xC) / doc_spat_word (0x9) rescue counters!
// ============================================================================

module tb_pal_v160_doc;
    import pal_t3d_tb_pkg::*;
    function automatic real rabs(input real x);
        return (x < 0.0) ? -x : x;
    endfunction

    logic clk80 = 1'b0, clk240 = 1'b0;
    always #6.25 clk80 = ~clk80;
    always @(posedge clk80 or negedge clk80) begin
        clk240 = 1'b1; #2.083; clk240 = 1'b0; #2.083;
        clk240 = 1'b1; #2.083; clk240 = 1'b0;
    end

    logic reset, source_restart, finish;
    logic in_valid, in_ready, in_good, in_known, in_parity, in_setup, in_repaired, in_shallow;
    logic signed [23:0] in_sample;
    logic [63:0] in_field, in_line;
    logic [8:0]  in_slot;
    logic [9:0]  in_pixel;
    logic desc_valid, desc_good, desc_vswitch;
    logic signed [15:0] desc_phase;
    logic [63:0] desc_line;
    logic [1:0]  doc_mode;
    wire  [23:0] doc_temp_word, doc_spat_word;

    logic out_valid, out_ready, out_good, out_parity, out_setup;
    logic signed [25:0] out_y;
    logic signed [24:0] out_c;
    logic [9:0]  out_pixel;
    logic [8:0]  out_slot;
    logic [63:0] out_field, out_line;
    logic out_desc_valid, out_desc_good, out_desc_vswitch;
    logic signed [15:0] out_desc_phase;
    logic out_cancel, fault, protocol_error, drain_idle;
    logic [31:0] dropped_fields, dropped_lines;

    logic [29:0] awaddr, araddr;
    logic [7:0]  awlen, arlen;
    logic [2:0]  awsize, arsize;
    logic [1:0]  awburst, arburst;
    logic [6:0]  awid, arid, bid, rid;
    logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready;
    logic        arvalid, arready, rlast, rvalid, rready;
    logic [255:0] wdata, rdata;
    logic [31:0] wstrb;
    logic [1:0]  bresp, rresp;
    logic [15:0] region_writes_hi4, region_reads_hi4;
    logic        axi_proto_err, r_burst_active;

    pal_t3d_axi_ram u_ram (
        .clk(clk80), .reset,
        .awaddr, .awlen, .awvalid, .awready,
        .wdata, .wstrb, .wlast, .wvalid, .wready,
        .bresp, .bid, .bvalid, .bready,
        .araddr, .arlen, .arvalid, .arready,
        .rdata, .rresp, .rid, .rlast, .rvalid, .rready,
        .region_writes_hi4, .region_reads_hi4, .axi_proto_err, .r_burst_active
    );

    comb3d_board_engine #(
        .PAL_MODE(1'b1),
        .PAL_COMB_MODE(2),
        .FIRST_SLOT(20),
        .LAST_SLOT(31)
    ) dut (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .source_restart, .memory_ready(1'b1), .finish,
        .doc_mode, .doc_temp_word, .doc_spat_word,
        .in_valid, .in_ready, .in_sample, .in_good, .in_known, .in_parity, .in_setup,
        .in_repaired, .in_shallow,
        .in_field, .in_line, .in_slot, .in_pixel,
        .in_c2(19'sd0), .in_c2_good(1'b0),
        .desc_valid, .desc_good, .desc_vswitch, .desc_phase, .desc_line,
        .out_valid, .out_ready, .out_y, .out_c, .out_good,
        .out_pixel, .out_slot, .out_parity, .out_setup, .out_field, .out_line,
        .out_desc_valid, .out_desc_good, .out_desc_vswitch, .out_desc_phase,
        .out_cancel, .fault, .protocol_error, .drain_idle, .dropped_fields, .dropped_lines,
        .awaddr, .awlen, .awsize, .awburst, .awid, .awvalid, .awready,
        .wdata, .wstrb, .wlast, .wvalid, .wready, .bresp, .bid, .bvalid, .bready,
        .araddr, .arlen, .arsize, .arburst, .arid, .arvalid, .arready,
        .rdata, .rresp, .rid, .rlast, .rvalid, .rready
    );

    logic rgb_valid, rgb_good, rgb_luma, rgb_fk, rgb_par, rgb_proto_err, rgb_idle;
    logic signed [26:0] rgb_y, rgb_v, rgb_u;
    logic [9:0]  rgb_px;
    logic [8:0]  rgb_slot;
    logic [63:0] rgb_fid;

    rgb_shared_line #(.SKIP_RGB_MATRIX(1'b1), .PAL_MODE(1'b1)) u_rgb (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .cancel(out_cancel), .setup_75(out_setup), .asym_iq_en(1'b0),
        .in_valid(out_valid), .in_ready(out_ready),
        .in_y(out_y), .in_c(out_c), .in_good(out_good), .in_field_known(1'b1), .in_parity(out_parity),
        .in_index(64'd0), .in_line_index(out_line), .in_field_start(out_field),
        .in_phase(8'd0), .in_pixel(out_pixel), .in_slot(out_slot),
        .desc_valid(out_desc_valid), .desc_good(out_desc_good), .desc_vswitch(out_desc_vswitch),
        .desc_phase(out_desc_phase), .desc_line(out_line),
        .out_valid(rgb_valid), .out_ready(1'b1),
        .out_r(), .out_g(), .out_b(),
        .out_y_iq(rgb_y), .out_i_iq(rgb_v), .out_q_iq(rgb_u),
        .out_good(rgb_good), .out_luma_good(rgb_luma), .out_field_known(rgb_fk), .out_parity(rgb_par),
        .out_index(), .out_line_index(), .out_field_start(rgb_fid),
        .out_phase(), .out_pixel(rgb_px), .out_slot(rgb_slot), .out_setup(),
        .protocol_error(rgb_proto_err), .drain_idle(rgb_idle)
    );

    real diag_p_y, diag_m_y, mrot_y_sum, sh_y_sum;
    int  mrot_cnt, sh_cnt;
    real red_y_sum, red_u_sum, red_v_sum;
    int  red_cnt;
    logic signed [25:0] clean_y_rec[0:15];
    logic signed [24:0] clean_c_rec[0:15];

    always @(posedge clk80) begin
        if (!reset) begin
            if (out_valid && out_ready) begin
                int fno;
                fno = int'(out_field / 64'd800000) - 1;
                if (fno == 0 && out_slot == 9'd26) begin
                    if (out_pixel == 10'd220) diag_p_y = real'($signed(out_y)) / 4096.0;
                    if (out_pixel == 10'd360) diag_m_y = real'($signed(out_y)) / 4096.0;
                    if (out_pixel >= 10'd680 && out_pixel <= 10'd740) begin
                        mrot_y_sum = mrot_y_sum + (real'($signed(out_y)) / 4096.0);
                        mrot_cnt   = mrot_cnt + 1;
                    end
                    if (out_pixel >= 10'd820 && out_pixel <= 10'd880) begin
                        sh_y_sum = sh_y_sum + (real'($signed(out_y)) / 4096.0);
                        sh_cnt   = sh_cnt + 1;
                    end
                    if (out_pixel >= 10'd120 && out_pixel < 10'd136) begin
                        clean_y_rec[out_pixel - 10'd120] = out_y;
                        clean_c_rec[out_pixel - 10'd120] = out_c;
                    end
                end
            end
            if (rgb_valid) begin
                int fno;
                fno = int'(rgb_fid / 64'd800000) - 1;
                if (fno == 0 && rgb_slot == 9'd26 && rgb_px >= 10'd500 && rgb_px <= 10'd580) begin
                    red_y_sum = red_y_sum + (real'($signed(rgb_y)) / 4096.0);
                    red_u_sum = red_u_sum + (real'($signed(rgb_u)) / 4096.0);
                    red_v_sum = red_v_sum + (real'($signed(rgb_v)) / 4096.0);
                    red_cnt   = red_cnt + 1;
                end
            end
        end
    end

    // Send 1 field (moving / single-field: no temporal donors -> guaranteed w_t == 0!)
    task automatic run_single_pal_field(input logic [1:0] mode_in);
        bit vsw;
        real phi_deg;
        logic signed [15:0] ph16;
        @(negedge clk80);
        reset = 1'b1; source_restart = 1'b0; finish = 1'b0; doc_mode = mode_in;
        in_valid = 1'b0; desc_valid = 1'b0;
        diag_p_y = 0; diag_m_y = 0;
        mrot_y_sum = 0; mrot_cnt = 0;
        sh_y_sum = 0; sh_cnt = 0;
        red_y_sum = 0; red_u_sum = 0; red_v_sum = 0; red_cnt = 0;
        repeat (10) @(posedge clk80);
        reset = 1'b0;
        repeat (6) @(posedge clk80);

        for (int slot = 19; slot <= 32; slot++) begin
            vsw     = pal_line_vswitch(0, 1'b0, slot);
            phi_deg = pal_line_phase_deg(0, 1'b0, slot);
            ph16    = deg_to_phase16(phi_deg + 180.0);
            for (int px = 0; px < 1020; px++) begin
                logic signed [23:0] samp;
                bit rep_f, sh_f;
                rep_f = 1'b0; sh_f = 1'b0;
                if (px >= 100 && px < 160) begin
                    // Clean reference zone (55 IRE neutral + color): 0-LSB invariance check!
                    samp = synth_pal_q12(0.55, 0.55, 0.55, px, vsw, phi_deg, 0.0);
                end else if (px >= 180 && px < 260) begin
                    // Zone A: +45 deg (/) edge centered at (slot=26, px=220):
                    // slot 25: 80 IRE for px>=221; slot 26: 80 IRE for px>=220; slot 27: 80 IRE for px>=219
                    real lv;
                    lv = (px >= (220 - (slot - 26))) ? 0.80 : 0.20;
                    if (slot == 26 && px >= 216 && px <= 224) begin lv = 0.0; rep_f = 1'b1; end
                    samp = synth_pal_q12(lv, lv, lv, px, vsw, phi_deg, 0.0);
                end else if (px >= 320 && px < 400) begin
                    // Zone B: -45 deg (\) edge centered at (slot=26, px=360):
                    // slot 25: 80 IRE for px<=359; slot 26: 80 IRE for px<=360; slot 27: 80 IRE for px<=361
                    real lv;
                    lv = (px <= (360 + (slot - 26))) ? 0.80 : 0.20;
                    if (slot == 26 && px >= 356 && px <= 364) begin lv = 0.0; rep_f = 1'b1; end
                    samp = synth_pal_q12(lv, lv, lv, px, vsw, phi_deg, 0.0);
                end else if (px >= 460 && px < 620) begin
                    // Zone C: Moving saturated 75% Red bar w/ single-line deep dropout at slot=26!
                    if (slot == 26 && px >= 480 && px < 600) begin
                        samp = 24'sd0; rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.75, 0.0, 0.0, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 660 && px < 760) begin
                    // Zone D: Multi-line rot! BOTH slot 25 (y-1) AND slot 26 (y) destroyed (5 IRE, rep=1),
                    // while slot 27 (y+1) is clean 70 IRE -> slot 26 MUST ignore rot y-1 and rescue 70.0 IRE!
                    if ((slot == 25 || slot == 26) && px >= 670 && px < 750) begin
                        samp = synth_pal_q12(0.05, 0.05, 0.05, px, vsw, phi_deg, 0.0); rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.70, 0.70, 0.70, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 800 && px < 900) begin
                    // Zone E: Moving shallow-fade +30 IRE spark on slot=26 (in_shallow=1, in_repaired=0)
                    // Normal (1) keeps 80 IRE; Heavy Rot (2) rescues via ELA to 50 IRE!
                    if (slot == 26 && px >= 810 && px < 890) begin
                        samp = synth_pal_q12(0.80, 0.80, 0.80, px, vsw, phi_deg, 0.0); sh_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.50, 0.50, 0.50, px, vsw, phi_deg, 0.0);
                    end
                end else begin
                    samp = 24'sd0;
                end
                @(negedge clk80);
                in_valid <= 1'b1; in_sample <= samp; in_good <= 1'b1; in_known <= 1'b1;
                in_parity <= 1'b0; in_setup <= 1'b0; in_repaired <= rep_f; in_shallow <= sh_f;
                in_field <= 64'd800000; in_line <= 64'd800000 + {55'd0, 9'(slot)};
                in_slot <= 9'(slot); in_pixel <= 10'(px);
                desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= vsw; desc_phase <= ph16;
                desc_line  <= 64'd800000 + {55'd0, 9'(slot)};
                @(posedge clk80);
                while (!in_ready) @(posedge clk80);
            end
            @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
            repeat (700) @(posedge clk80);
        end
        // Seal field
        for (int px = 0; px < 1020; px++) begin
            @(negedge clk80);
            in_valid <= 1'b1; in_sample <= 24'sd0; in_good <= 1'b1; in_known <= 1'b1;
            in_parity <= 1'b0; in_setup <= 1'b0; in_repaired <= 1'b0; in_shallow <= 1'b0;
            in_field <= 64'd800000; in_line <= 64'd800310; in_slot <= 9'd310; in_pixel <= 10'(px);
            desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= 16'sd0; desc_line <= 64'd800310;
            @(posedge clk80);
            while (!in_ready) @(posedge clk80);
        end
        @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0; finish = 1'b1;
        begin
            int w;
            w = 0;
            while ((!drain_idle || !rgb_idle) && w < 800000) begin @(posedge clk80); w++; end
            if (!drain_idle || !rgb_idle) $fatal(1, "FAIL PAL_V160_DOC: drain timeout!");
        end
        repeat (8) @(posedge clk80);
    endtask

    logic signed [25:0] ref_clean_y[0:15];
    logic signed [24:0] ref_clean_c[0:15];
    real mrot_y, sh_y, red_y, red_u, red_v, red_cerr;

    initial begin
        // --- 1. Mode 1 (Normal) ---
        run_single_pal_field(2'd1);
        mrot_y = mrot_y_sum / real'(mrot_cnt);
        sh_y   = sh_y_sum   / real'(sh_cnt);
        red_y  = red_y_sum  / real'(red_cnt);
        red_u  = red_u_sum  / real'(red_cnt);
        red_v  = red_v_sum  / real'(red_cnt);
        red_cerr = $sqrt((red_u - (-11.036))*(red_u - (-11.036)) + (red_v - 46.123)*(red_v - 46.123));
        $display("[PAL v1.6.0 Normal] +45d=%.2f (exp 80) -45d=%.2f (exp 80) Red=(Y=%.2f U=%.2f V=%.2f cerr=%.2f) MRot=%.2f (exp 70) Sh=%.2f (exp 80) tw=%06x sw=%06x",
                 diag_p_y, diag_m_y, red_y, red_u, red_v, red_cerr, mrot_y, sh_y, doc_temp_word, doc_spat_word);
        if (rabs(diag_p_y - 80.0) > 2.0) $fatal(1, "FAIL PAL +45d ELA: %.2f", diag_p_y);
        if (rabs(diag_m_y - 80.0) > 2.0) $fatal(1, "FAIL PAL -45d ELA: %.2f", diag_m_y);
        if (rabs(red_y - 22.425) > 2.0 || red_cerr > 3.0) $fatal(1, "FAIL PAL ELA 75%% Red phase/chroma: Y=%.2f cerr=%.2f", red_y, red_cerr);
        if (rabs(mrot_y - 70.0) > 1.5) $fatal(1, "FAIL PAL multi-line rot single-clean fallback: %.2f", mrot_y);
        if (sh_y < 75.0) $fatal(1, "FAIL PAL Normal mode altered moving shallow spark: %.2f", sh_y);
        if (doc_temp_word[23:16] !== 8'hC5 || doc_spat_word[23:20] !== 4'h9 || doc_spat_word[15:0] == 16'd0)
            $fatal(1, "FAIL PAL DOC telemetry words: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);
        for (int i = 0; i < 16; i++) begin ref_clean_y[i] = clean_y_rec[i]; ref_clean_c[i] = clean_c_rec[i]; end

        // --- 2. Mode 2 (Heavy Rot) ---
        run_single_pal_field(2'd2);
        sh_y = sh_y_sum / real'(sh_cnt);
        $display("[PAL v1.6.0 Heavy ] Moving shallow spark=%.2f (exp 50.0) tw=%06x sw=%06x", sh_y, doc_temp_word, doc_spat_word);
        if (rabs(sh_y - 50.0) > 1.5) $fatal(1, "FAIL PAL Heavy Rot moving shallow spark: %.2f", sh_y);
        if (doc_temp_word[23:16] !== 8'hCA || doc_spat_word[15:0] == 16'd0)
            $fatal(1, "FAIL PAL Heavy Rot telemetry: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);
        for (int i = 0; i < 16; i++)
            if (clean_y_rec[i] !== ref_clean_y[i] || clean_c_rec[i] !== ref_clean_c[i])
                $fatal(1, "FAIL PAL Heavy Rot clean 0-LSB mismatch at i=%0d", i);

        // --- 3. Mode 0 (Off) ---
        run_single_pal_field(2'd0);
        mrot_y = mrot_y_sum / real'(mrot_cnt);
        $display("[PAL v1.6.0 Off   ] +45d=%.2f (exp 0) MRot=%.2f (exp 5) tw=%06x sw=%06x", diag_p_y, mrot_y, doc_temp_word, doc_spat_word);
        if (rabs(diag_p_y) > 1.5 || rabs(mrot_y - 5.0) > 1.5)
            $fatal(1, "FAIL PAL Off mode did not bypass DOC: diag=%.2f mrot=%.2f", diag_p_y, mrot_y);
        if (doc_temp_word !== 24'hC0_0000 || doc_spat_word !== 24'h90_0000)
            $fatal(1, "FAIL PAL Off mode counters non-zero: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);
        for (int i = 0; i < 16; i++)
            if (clean_y_rec[i] !== ref_clean_y[i] || clean_c_rec[i] !== ref_clean_c[i])
                $fatal(1, "FAIL PAL Off clean 0-LSB mismatch at i=%0d", i);

        if (fault || protocol_error || axi_proto_err || rgb_proto_err || dropped_fields != 0 || dropped_lines != 0)
            $fatal(1, "FAIL PAL_V160_DOC: fault=%0b proto=%0b axi=%0b rgb=%0b df=%0d dl=%0d",
                   fault, protocol_error, axi_proto_err, rgb_proto_err, dropped_fields, dropped_lines);
        $display("PASS PAL_V160_DOC (PAL +-45 DEG ELA + EXACT COLOR PHASE + MULTI-LINE ROT + DOC_MODE 0/1/2 + 0-LSB CLEAN + COUNTERS)!");
        $finish;
    end
endmodule


module tb_ntsc_v160_worker_doc;
    function automatic real rabs(input real x);
        return (x < 0.0) ? -x : x;
    endfunction

    logic clk80 = 1'b0, clk240 = 1'b0;
    always begin
        #2.083 clk240 = ~clk240;
        #2.083 clk240 = ~clk240;
        #2.084 clk240 = ~clk240; clk80 = ~clk80;
    end

    logic reset, source_restart, finish;
    logic in_valid, in_ready, in_good, in_known, in_parity, in_setup, in_repaired, in_shallow;
    logic signed [23:0] in_sample;
    logic signed [18:0] in_c2;
    logic in_c2_good;
    logic [63:0] in_field, in_line;
    logic [8:0]  in_slot;
    logic [9:0]  in_pixel;
    logic desc_valid, desc_good, desc_vswitch;
    logic signed [15:0] desc_phase;
    logic [63:0] desc_line;
    logic [1:0]  doc_mode;
    wire  [23:0] doc_temp_word, doc_spat_word;

    logic out_valid, out_good, out_parity, out_setup;
    logic signed [25:0] out_y;
    logic signed [24:0] out_c;
    logic [9:0]  out_pixel;
    logic [8:0]  out_slot;
    logic [63:0] out_field, out_line;
    logic out_desc_valid, out_desc_good, out_desc_vswitch;
    logic signed [15:0] out_desc_phase;
    logic out_cancel, fault, protocol_error, drain_idle;
    logic [31:0] dropped_fields, dropped_lines;

    logic [29:0] awaddr, araddr;
    logic [7:0]  awlen, arlen;
    logic [2:0]  awsize, arsize;
    logic [1:0]  awburst, arburst;
    logic [6:0]  awid, arid, bid, rid;
    logic        awvalid, awready, wlast, wvalid, wready, bvalid, bready;
    logic        arvalid, arready, rlast, rvalid, rready;
    logic [255:0] wdata, rdata;
    logic [31:0] wstrb;
    logic [1:0]  bresp, rresp;
    logic [15:0] region_writes_hi4, region_reads_hi4;
    logic        axi_proto_err, r_burst_active;

    pal_t3d_axi_ram u_ram (
        .clk(clk80), .reset,
        .awaddr, .awlen, .awvalid, .awready,
        .wdata, .wstrb, .wlast, .wvalid, .wready,
        .bresp, .bid, .bvalid, .bready,
        .araddr, .arlen, .arvalid, .arready,
        .rdata, .rresp, .rid, .rlast, .rvalid, .rready,
        .region_writes_hi4, .region_reads_hi4, .axi_proto_err, .r_burst_active
    );

    comb3d_board_engine #(
        .PAL_MODE(1'b0),
        .FIRST_SLOT(20),
        .LAST_SLOT(29)
    ) dut (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .source_restart, .memory_ready(1'b1), .finish,
        .doc_mode, .doc_temp_word, .doc_spat_word,
        .in_valid, .in_ready, .in_sample, .in_good, .in_known, .in_parity, .in_setup,
        .in_repaired, .in_shallow,
        .in_field, .in_line, .in_slot, .in_pixel,
        .in_c2, .in_c2_good,
        .desc_valid, .desc_good, .desc_vswitch, .desc_phase, .desc_line,
        .out_valid, .out_ready(1'b1), .out_y, .out_c, .out_good,
        .out_pixel, .out_slot, .out_parity, .out_setup, .out_field, .out_line,
        .out_desc_valid, .out_desc_good, .out_desc_vswitch, .out_desc_phase,
        .out_cancel, .fault, .protocol_error, .drain_idle, .dropped_fields, .dropped_lines,
        .awaddr, .awlen, .awsize, .awburst, .awid, .awvalid, .awready,
        .wdata, .wstrb, .wlast, .wvalid, .wready, .bresp, .bid, .bvalid, .bready,
        .araddr, .arlen, .arsize, .arburst, .arid, .arvalid, .arready,
        .rdata, .rresp, .rid, .rlast, .rvalid, .rready
    );

    real diag_y, mrot_single_y_sum, mrot_dual_y_sum, sh_y_sum;
    int  mrot_single_cnt, mrot_dual_cnt, sh_cnt;

    always @(posedge clk80) begin
        if (!reset && out_valid && out_slot == 9'd25) begin
            if (out_pixel == 10'd260) diag_y = real'($signed(out_y)) / 4096.0;
            if (out_pixel >= 10'd420 && out_pixel <= 10'd480) begin
                mrot_single_y_sum = mrot_single_y_sum + (real'($signed(out_y)) / 4096.0);
                mrot_single_cnt   = mrot_single_cnt + 1;
            end
            if (out_pixel >= 10'd580 && out_pixel <= 10'd640) begin
                mrot_dual_y_sum = mrot_dual_y_sum + (real'($signed(out_y)) / 4096.0);
                mrot_dual_cnt   = mrot_dual_cnt + 1;
            end
            if (out_pixel >= 10'd720 && out_pixel <= 10'd780) begin
                sh_y_sum = sh_y_sum + (real'($signed(out_y)) / 4096.0);
                sh_cnt   = sh_cnt + 1;
            end
        end
    end

    task automatic run_single_ntsc_field(input logic [1:0] mode_in);
        @(negedge clk80);
        reset = 1'b1; source_restart = 1'b0; finish = 1'b0; doc_mode = mode_in;
        in_valid = 1'b0; desc_valid = 1'b0;
        diag_y = 0; mrot_single_y_sum = 0; mrot_single_cnt = 0;
        mrot_dual_y_sum = 0; mrot_dual_cnt = 0; sh_y_sum = 0; sh_cnt = 0;
        repeat (10) @(posedge clk80);
        reset = 1'b0;
        repeat (6) @(posedge clk80);

        for (int slot = 19; slot <= 30; slot++) begin
            bit opp;
            logic signed [15:0] ph16;
            opp  = bit'(slot & 1);
            ph16 = opp ? -16'sd32768 : 16'sd0;
            for (int px = 0; px < 910; px++) begin
                real y_v;
                int  q12;
                bit  rep_f, sh_f;
                y_v = 50.0; rep_f = 1'b0; sh_f = 1'b0;
                if (px >= 220 && px < 300) begin
                    // +45 deg (/) diagonal edge centered at (slot=25, px=260)
                    y_v = (px >= (260 - (slot - 25))) ? 80.0 : 20.0;
                    if (slot == 25 && px >= 254 && px <= 266) begin y_v = 0.0; rep_f = 1'b1; end
                end else if (px >= 400 && px < 500) begin
                    // Multi-line rot #1: slot=24 (y-1) AND slot=25 (y) rotted (5 IRE, rep=1), slot=26 (y+1) clean 70 IRE!
                    // Exercises DDR comb3d_residual_cache time-multiplexed up_rep_r!
                    if ((slot == 24 || slot == 25) && px >= 410 && px <= 490) begin
                        y_v = 5.0; rep_f = 1'b1;
                    end else begin
                        y_v = 70.0;
                    end
                end else if (px >= 560 && px < 660) begin
                    // Multi-line rot #2: ALL THREE slots 24, 25, 26 rotted (rep=1):
                    // y-1=5, y=18, y+1=5 -> MUST gate ELA OFF via up_rep_r & dn_rep_r and preserve y=18 (not copy 5)!
                    if (slot == 24 || slot == 26) begin y_v = 5.0; rep_f = 1'b1; end
                    else if (slot == 25)          begin y_v = 18.0; rep_f = 1'b1; end
                    else                          begin y_v = 60.0; end
                end else if (px >= 700 && px < 800) begin
                    // Moving shallow spark (+25 IRE) on slot 25: Normal keeps 75 IRE, Heavy Rot rescues to 50 IRE!
                    if (slot == 25 && px >= 710 && px <= 790) begin y_v = 75.0; sh_f = 1'b1; end
                    else y_v = 50.0;
                end
                q12 = int'($rtoi(y_v * 4096.0));
                @(negedge clk80);
                in_valid <= 1'b1; in_sample <= 24'(signed'(q12)); in_c2 <= 19'sd0; in_c2_good <= 1'b1;
                in_good <= 1'b1; in_known <= 1'b1; in_parity <= 1'b0; in_setup <= 1'b0;
                in_repaired <= rep_f; in_shallow <= sh_f;
                in_field <= 64'd600000; in_line <= 64'd600000 + {55'd0, 9'(slot)};
                in_slot <= 9'(slot); in_pixel <= 10'(px);
                desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= ph16;
                desc_line  <= 64'd600000 + {55'd0, 9'(slot)};
                @(posedge clk80);
                while (!in_ready) @(posedge clk80);
            end
            @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
            repeat (600) @(posedge clk80);
        end
        for (int px = 0; px < 910; px++) begin
            @(negedge clk80);
            in_valid <= 1'b1; in_sample <= 24'sd0; in_c2 <= 19'sd0; in_c2_good <= 1'b1;
            in_good <= 1'b1; in_known <= 1'b1; in_parity <= 1'b0; in_setup <= 1'b0;
            in_repaired <= 1'b0; in_shallow <= 1'b0;
            in_field <= 64'd600000; in_line <= 64'd600261; in_slot <= 9'd261; in_pixel <= 10'(px);
            desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= 16'sd0; desc_line <= 64'd600261;
            @(posedge clk80);
            while (!in_ready) @(posedge clk80);
        end
        @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0; finish = 1'b1;
        begin
            int w;
            w = 0;
            while (!drain_idle && w < 800000) begin @(posedge clk80); w++; end
            if (!drain_idle) $fatal(1, "FAIL NTSC_V160_WORKER_DOC: drain timeout!");
        end
        repeat (8) @(posedge clk80);
    endtask

    real ms_y, md_y, sh_y;

    initial begin
        run_single_ntsc_field(2'd1);
        ms_y = mrot_single_y_sum / real'(mrot_single_cnt);
        md_y = mrot_dual_y_sum   / real'(mrot_dual_cnt);
        sh_y = sh_y_sum          / real'(sh_cnt);
        $display("[NTSC v1.6.0 Normal] +45d=%.2f (exp 80) SingleClean=%.2f (exp 70) DualRot=%.2f (exp 18) Sh=%.2f (exp 75) tw=%06x sw=%06x",
                 diag_y, ms_y, md_y, sh_y, doc_temp_word, doc_spat_word);
        if (rabs(diag_y - 80.0) > 1.5) $fatal(1, "FAIL NTSC worker +45d ELA: %.2f", diag_y);
        if (rabs(ms_y - 70.0) > 1.0)   $fatal(1, "FAIL NTSC worker DDR vert_repaired single-clean fallback: %.2f", ms_y);
        if (rabs(md_y - 18.0) > 1.0)   $fatal(1, "FAIL NTSC worker DDR vert_repaired dual-rot gate: %.2f", md_y);
        if (sh_y < 70.0)               $fatal(1, "FAIL NTSC worker Normal altered moving shallow: %.2f", sh_y);
        if (doc_temp_word[23:16] !== 8'hC5 || doc_spat_word[23:20] !== 4'h9 || doc_spat_word[15:0] == 16'd0)
            $fatal(1, "FAIL NTSC worker telemetry: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);

        run_single_ntsc_field(2'd2);
        sh_y = sh_y_sum / real'(sh_cnt);
        $display("[NTSC v1.6.0 Heavy ] Moving shallow spark=%.2f (exp 50.0) tw=%06x sw=%06x", sh_y, doc_temp_word, doc_spat_word);
        if (rabs(sh_y - 50.0) > 1.0) $fatal(1, "FAIL NTSC worker Heavy Rot shallow spark: %.2f", sh_y);
        if (doc_temp_word[23:16] !== 8'hCA || doc_spat_word[15:0] == 16'd0)
            $fatal(1, "FAIL NTSC worker Heavy Rot telemetry: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);

        run_single_ntsc_field(2'd0);
        ms_y = mrot_single_y_sum / real'(mrot_single_cnt);
        $display("[NTSC v1.6.0 Off   ] +45d=%.2f (exp 0) SingleClean=%.2f (exp 5) tw=%06x sw=%06x", diag_y, ms_y, doc_temp_word, doc_spat_word);
        if (rabs(diag_y) > 1.0 || rabs(ms_y - 5.0) > 1.0)
            $fatal(1, "FAIL NTSC worker Off bypass: diag=%.2f ms=%.2f", diag_y, ms_y);
        if (doc_temp_word !== 24'hC0_0000 || doc_spat_word !== 24'h90_0000)
            $fatal(1, "FAIL NTSC worker Off counters non-zero: tw=%06x sw=%06x", doc_temp_word, doc_spat_word);

        if (fault || protocol_error || axi_proto_err || dropped_fields != 0 || dropped_lines != 0)
            $fatal(1, "FAIL NTSC_V160_WORKER_DOC: fault=%0b proto=%0b axi=%0b df=%0d dl=%0d",
                   fault, protocol_error, axi_proto_err, dropped_fields, dropped_lines);
        $display("PASS NTSC_V160_WORKER_DOC (DDR RESIDUAL_CACHE VERT_REPAIRED + ELA + DOC_MODE 0/1/2 + COUNTERS)!");
        $finish;
    end
endmodule
