`timescale 1ns/1ps
// ============================================================================
// End-to-End v1.5.0 Motion-Gated Multi-Field DOC & Donor Quarantine Suite:
//   1. tb_pal_n2_doc (Full PAL comb3d_board_engine(PAL_MODE=1, PAL_COMB_MODE=2)
//      + LPDDR4 AXI RAM + rgb_shared_line(PAL_MODE=1)):
//      - Zone A (x=180..280, rows 28..35): Static 75% Red bar w/ +-20 deg jitter;
//        multi-line deep dropout on f=4,5 (destroyed to 0 IRE, in_repaired=1)
//        -> MUST restore Y=22.4 IRE AND demodulated (U=-11.0, V=+46.1) < 2.5 IRE!
//      - Zone B (x=340..440, rows 28..35): Static 75% Cyan bar; HUGE dropout on
//        donor field f=0,1 (0 IRE, in_repaired=1), clean f=4,5 (in_repaired=0)
//        -> Donor Quarantine MUST prevent f=0 dropout from echoing into f=4!
//      - Zone C (x=500..600, rows 28..35): Static 60 IRE white; DOUBLE dropout on
//        BOTH f=0,1 (prev_n2) AND f=4,5 (cur), clean f=8,9 (next_n2)
//        -> 1-sided DOC MUST quarantine f=0 and rescue f=4 from clean f=8!
//      - Zone D (x=660..760, rows 28..35): Moving 80 IRE white bar (jumps on f=4,5);
//        deep dropout spatially filled to 78 IRE on f=4,5 -> MUST fall back to
//        spatial (~78 IRE) with ZERO ghosting!
//      - Zone E (x=820..920, rows 28..35): Static 50 IRE monochrome; shallow-fade
//        +30 IRE RF spark at row 31 (in_shallow=1, in_repaired=0) -> MUST heal to 50 IRE!
//        And clean saturated 75% Red at x=940..980 w/ in_shallow=1 -> 0% chroma loss!
//   2. tb_ntsc_doc_e2e (Full NTSC comb3d_board_engine(PAL_MODE=0) + AXI RAM +
//      comb3d_donor_flags_cache end-to-end verification):
//      - Streams 6 NTSC fields (0..5) through real comb3d_reuse_writer -> AXI RAM
//        -> comb3d_reuse_reader -> comb3d_donor_flags_cache -> comb3d_board_worker
//        -> comb3d_board_line -> comb3d_scene_blend!
//      - Injects a huge dropout on field f=0 (t-2 for f=2) with in_repaired=1 and
//        verifies field f=2 (clean cur) blocks any ghost echo end-to-end through DDR!
// ============================================================================

module tb_pal_n2_doc;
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
        .LAST_SLOT(43)
    ) dut (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .source_restart, .memory_ready(1'b1), .finish,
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

    int  fields_done[0:15];
    real za_y_sum, za_u_sum, za_v_sum; int za_cnt;
    real zb_y_sum, zb_u_sum, zb_v_sum; int zb_cnt;
    real zc_y_sum; int zc_cnt;
    real zd_y_sum; int zd_cnt;
    real ze_y_sum, zf_v_sum; int ze_cnt, zf_cnt;

    always @(posedge clk80) begin
        if (!reset) begin
            if (out_valid && out_ready) begin
                int fno;
                fno = int'(out_field / 64'd800000) - 1;
                if (fno >= 0 && fno < 16) begin
                    if (out_slot == 9'd43 && out_pixel == 10'd1019) fields_done[fno] <= fields_done[fno] + 1;
                    if (fno == 4) begin
                        // Zone C: Double-dropout 1-sided rescue (rows 30..33, x=520..580 -> expect 60.0 IRE!)
                        if (out_slot >= 9'd30 && out_slot <= 9'd33 && out_pixel >= 10'd520 && out_pixel <= 10'd580) begin
                            zc_y_sum = zc_y_sum + (real'($signed(out_y)) / 4096.0);
                            zc_cnt   = zc_cnt + 1;
                        end
                        // Zone D: Moving dropout safe spatial fallback (rows 30..33, x=680..740 -> expect ~78.0 IRE!)
                        if (out_slot >= 9'd30 && out_slot <= 9'd33 && out_pixel >= 10'd680 && out_pixel <= 10'd740) begin
                            zd_y_sum = zd_y_sum + (real'($signed(out_y)) / 4096.0);
                            zd_cnt   = zd_cnt + 1;
                        end
                        // Zone E: Shallow-fade +30 IRE spark on row 31 (x=840..900 -> expect 50.0 IRE!)
                        if (out_slot == 9'd31 && out_pixel >= 10'd840 && out_pixel <= 10'd900) begin
                            ze_y_sum = ze_y_sum + (real'($signed(out_y)) / 4096.0);
                            ze_cnt   = ze_cnt + 1;
                        end
                    end
                end
            end
            if (rgb_valid) begin
                int fno;
                fno = int'(rgb_fid / 64'd800000) - 1;
                if (fno == 4 && rgb_slot >= 9'd30 && rgb_slot <= 9'd33) begin
                    if (rgb_px >= 10'd200 && rgb_px <= 10'd260) begin
                        za_y_sum = za_y_sum + (real'($signed(rgb_y)) / 4096.0);
                        za_u_sum = za_u_sum + (real'($signed(rgb_u)) / 4096.0);
                        za_v_sum = za_v_sum + (real'($signed(rgb_v)) / 4096.0);
                        za_cnt   = za_cnt + 1;
                    end
                    if (rgb_px >= 10'd360 && rgb_px <= 10'd420) begin
                        zb_y_sum = zb_y_sum + (real'($signed(rgb_y)) / 4096.0);
                        zb_u_sum = zb_u_sum + (real'($signed(rgb_u)) / 4096.0);
                        zb_v_sum = zb_v_sum + (real'($signed(rgb_v)) / 4096.0);
                        zb_cnt   = zb_cnt + 1;
                    end
                    if (rgb_px >= 10'd950 && rgb_px <= 10'd975) begin
                        zf_v_sum = zf_v_sum + (real'($signed(rgb_v)) / 4096.0);
                        zf_cnt   = zf_cnt + 1;
                    end
                end
            end
        end
    end

    task automatic send_field(input int fno);
        int abs_frame;
        bit par;
        logic [63:0] fid;
        abs_frame = fno / 2;
        par       = bit'(fno & 1);
        fid       = 64'(fno + 1) * 64'd800000;
        for (int slot = 18; slot <= 45; slot++) begin
            bit  vsw;
            real phi_deg;
            logic signed [15:0] ph16;
            vsw     = pal_line_vswitch(abs_frame, par, slot);
            phi_deg = pal_line_phase_deg(abs_frame, par, slot);
            if (fno == 0 || fno == 1)      phi_deg = phi_deg + 20.0;
            else if (fno == 8 || fno == 9) phi_deg = phi_deg - 20.0;
            ph16 = deg_to_phase16(phi_deg + 180.0);
            for (int px = 0; px < 1020; px++) begin
                logic signed [23:0] samp;
                bit rep_f, sh_f;
                rep_f = 1'b0; sh_f = 1'b0;
                if (px >= 160 && px < 300) begin
                    // Zone A: 75% Red bar w/ +-20 deg jitter; multi-line dropout destroyed to 0 IRE on f=4,5!
                    if ((fno == 4 || fno == 5) && slot >= 28 && slot <= 35 && px >= 180 && px < 280) begin
                        samp = 24'sd0; rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.75, 0.0, 0.0, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 320 && px < 460) begin
                    // Zone B: 75% Cyan bar; huge dropout on donor f=0,1 (in_repaired=1), clean on f=4,5!
                    if ((fno == 0 || fno == 1) && slot >= 28 && slot <= 35 && px >= 340 && px < 440) begin
                        samp = 24'sd0; rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.0, 0.75, 0.75, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 480 && px < 620) begin
                    // Zone C: Static 60 IRE white; DOUBLE dropout on f=0,1 (10 IRE) AND f=4,5 (5 IRE), clean f=8,9!
                    if ((fno == 0 || fno == 1) && slot >= 28 && slot <= 35 && px >= 500 && px < 600) begin
                        samp = synth_pal_q12(0.10, 0.10, 0.10, px, vsw, phi_deg, 0.0); rep_f = 1'b1;
                    end else if ((fno == 4 || fno == 5) && slot >= 28 && slot <= 35 && px >= 500 && px < 600) begin
                        samp = synth_pal_q12(0.05, 0.05, 0.05, px, vsw, phi_deg, 0.0); rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.60, 0.60, 0.60, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 640 && px < 780) begin
                    // Zone D: Moving scene: f=0,1 -> 10 IRE, f=8,9 -> 90 IRE, f=4,5 -> 80 IRE w/ spatial 78 IRE dropout!
                    if (fno == 0 || fno == 1)      samp = synth_pal_q12(0.10, 0.10, 0.10, px, vsw, phi_deg, 0.0);
                    else if (fno == 8 || fno == 9) samp = synth_pal_q12(0.90, 0.90, 0.90, px, vsw, phi_deg, 0.0);
                    else if ((fno == 4 || fno == 5) && slot >= 28 && slot <= 35 && px >= 660 && px < 760) begin
                        samp = synth_pal_q12(0.78, 0.78, 0.78, px, vsw, phi_deg, 0.0); rep_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.80, 0.80, 0.80, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 800 && px < 930) begin
                    // Zone E: Static 50 IRE grey; +30 IRE shallow-fade RF spark on f=4,5 row 31!
                    if ((fno == 4 || fno == 5) && slot == 31 && px >= 820 && px < 920) begin
                        samp = synth_pal_q12(0.80, 0.80, 0.80, px, vsw, phi_deg, 0.0); sh_f = 1'b1;
                    end else begin
                        samp = synth_pal_q12(0.50, 0.50, 0.50, px, vsw, phi_deg, 0.0);
                    end
                end else if (px >= 935 && px < 995) begin
                    // Zone F: Clean 75% Red bar with in_shallow=1 -> MUST preserve 100% saturation!
                    samp = synth_pal_q12(0.75, 0.0, 0.0, px, vsw, phi_deg, 0.0);
                    sh_f = (fno == 4 || fno == 5);
                end else begin
                    samp = 24'sd0;
                end
                @(negedge clk80);
                in_valid <= 1'b1; in_sample <= samp; in_good <= 1'b1; in_known <= 1'b1;
                in_parity <= par; in_setup <= 1'b0; in_repaired <= rep_f; in_shallow <= sh_f;
                in_field <= fid; in_line <= fid + {55'd0, 9'(slot)}; in_slot <= 9'(slot); in_pixel <= 10'(px);
                desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= vsw; desc_phase <= ph16;
                desc_line  <= fid + {55'd0, 9'(slot)};
                @(posedge clk80);
                while (!in_ready) @(posedge clk80);
            end
            @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
            repeat (700) @(posedge clk80);
        end
        for (int px = 0; px < 1020; px++) begin
            @(negedge clk80);
            in_valid <= 1'b1; in_sample <= 24'sd0; in_good <= 1'b1; in_known <= 1'b1;
            in_parity <= par; in_setup <= 1'b0; in_repaired <= 1'b0; in_shallow <= 1'b0;
            in_field <= fid; in_line <= fid + 64'd310; in_slot <= 9'd310; in_pixel <= 10'(px);
            desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= 16'sd0; desc_line <= fid + 64'd310;
            @(posedge clk80);
            while (!in_ready) @(posedge clk80);
        end
        @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
        repeat (500) @(posedge clk80);
    endtask

    initial begin
        reset = 1'b1; source_restart = 1'b0; finish = 1'b0;
        in_valid = 1'b0; in_sample = '0; in_good = 1'b0; in_known = 1'b0; in_parity = 1'b0; in_setup = 1'b0;
        in_repaired = 1'b0; in_shallow = 1'b0;
        in_field = '0; in_line = '0; in_slot = '0; in_pixel = '0;
        desc_valid = 1'b0; desc_good = 1'b0; desc_vswitch = 1'b0; desc_phase = '0; desc_line = '0;
        for (int f = 0; f < 16; f++) fields_done[f] = 0;
        za_y_sum = 0; za_u_sum = 0; za_v_sum = 0; za_cnt = 0;
        zb_y_sum = 0; zb_u_sum = 0; zb_v_sum = 0; zb_cnt = 0;
        zc_y_sum = 0; zc_cnt = 0; zd_y_sum = 0; zd_cnt = 0;
        ze_y_sum = 0; ze_cnt = 0; zf_v_sum = 0; zf_cnt = 0;

        repeat (16) @(posedge clk80);
        reset = 1'b0;
        repeat (8) @(posedge clk80);

        for (int f = 0; f < 10; f++) begin
            send_field(f);
            if (f >= 6) begin
                int w;
                w = 0;
                while (fields_done[f - 5] == 0 && w < 200000) begin @(posedge clk80); w++; end
            end
        end
        @(negedge clk80); finish = 1'b1;
        begin
            int w;
            w = 0;
            while ((!drain_idle || !rgb_idle) && w < 2000000) begin @(posedge clk80); w++; end
            if (!drain_idle || !rgb_idle) $fatal(1, "FAIL PAL_N2_DOC: drain timeout!");
        end

        begin
            real za_y, za_u, za_v, za_cerr, zb_y, zb_u, zb_v, zb_cerr, zc_y, zd_y, ze_y, zf_v;
            real exp_cy_y, exp_cy_u, exp_cy_v;
            rgb_to_pal_yuv_ire(0.0, 0.75, 0.75, exp_cy_y, exp_cy_u, exp_cy_v);
            za_y = za_y_sum / real'(za_cnt); za_u = za_u_sum / real'(za_cnt); za_v = za_v_sum / real'(za_cnt);
            za_cerr = $sqrt((za_u - (-11.036))*(za_u - (-11.036)) + (za_v - 46.123)*(za_v - 46.123));
            zb_y = zb_y_sum / real'(zb_cnt); zb_u = zb_u_sum / real'(zb_cnt); zb_v = zb_v_sum / real'(zb_cnt);
            zb_cerr = $sqrt((zb_u - exp_cy_u)*(zb_u - exp_cy_u) + (zb_v - exp_cy_v)*(zb_v - exp_cy_v));
            zc_y = zc_y_sum / real'(zc_cnt);
            zd_y = zd_y_sum / real'(zd_cnt);
            ze_y = ze_y_sum / real'(ze_cnt);
            zf_v = zf_v_sum / real'(zf_cnt);

            $display("[PAL DOC] Zone A (2-sided +-20 deg 75%% Red dropout): Y=%.2f (exp 22.43) U=%.2f V=%.2f cerr=%.2f IRE", za_y, za_u, za_v, za_cerr);
            $display("[PAL DOC] Zone B (Donor quarantine on clean Cyan):   Y=%.2f (exp %.2f) U=%.2f V=%.2f cerr=%.2f IRE", zb_y, exp_cy_y, zb_u, zb_v, zb_cerr);
            $display("[PAL DOC] Zone C (Double-dropout 1-sided rescue):    Y=%.2f (exp 60.00)", zc_y);
            $display("[PAL DOC] Zone D (Moving dropout spatial fallback):  Y=%.2f (exp 78.00)", zd_y);
            $display("[PAL DOC] Zone E (Shallow +30 IRE RF spark healed):  Y=%.2f (exp 50.00)", ze_y);
            $display("[PAL DOC] Zone F (Clean Red w/ shallow flag intact): V=%.2f (exp 46.12)", zf_v);

            if (rabs(za_y - 22.425) > 1.5 || za_cerr > 2.5)
                $fatal(1, "FAIL PAL DOC Zone A: Y=%.2f cerr=%.2f", za_y, za_cerr);
            if (rabs(zb_y - exp_cy_y) > 1.0 || zb_cerr > 2.5)
                $fatal(1, "FAIL PAL DOC Zone B (donor ghost echo!): Y=%.2f cerr=%.2f", zb_y, zb_cerr);
            if (rabs(zc_y - 60.0) > 1.0)
                $fatal(1, "FAIL PAL DOC Zone C (double-dropout rescue!): Y=%.2f", zc_y);
            if (rabs(zd_y - 78.0) > 1.0)
                $fatal(1, "FAIL PAL DOC Zone D (moving ghosting!): Y=%.2f", zd_y);
            if (rabs(ze_y - 50.0) > 1.0)
                $fatal(1, "FAIL PAL DOC Zone E (shallow spark not healed!): Y=%.2f", ze_y);
            if (rabs(zf_v - 46.123) > 2.5)
                $fatal(1, "FAIL PAL DOC Zone F (clean shallow color attenuated!): V=%.2f", zf_v);
        end
        if (fault || protocol_error || axi_proto_err || rgb_proto_err)
            $fatal(1, "FAIL PAL_N2_DOC: fault=%0b proto=%0b axi=%0b", fault, protocol_error, axi_proto_err);
        $display("PASS PAL_N2_DOC (2-SIDED +-20 DEG + DONOR QUARANTINE + DOUBLE-DROPOUT 1-SIDED + MOVING 0-GHOST + SHALLOW SPARK)!");
        $finish;
    end
endmodule


module tb_ntsc_doc_e2e;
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
        .LAST_SLOT(35)
    ) dut (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .source_restart, .memory_ready(1'b1), .finish,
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

    int  fields_done[0:7];
    real q_y_sum, q_c_sum; int q_cnt;
    real d_y_sum, d_c_sum; int d_cnt;
    real b_y_sum, b_c_sum; int b_cnt;

    always @(posedge clk80) begin
        if (!reset && out_valid) begin
            int fno;
            fno = int'(out_field / 64'd600000) - 1;
            if (fno >= 0 && fno < 8) begin
                if (out_slot == 9'd35 && out_pixel == 10'd909) fields_done[fno] <= fields_done[fno] + 1;
                // Field f=2 (center even field; f=0 is t-2, f=4 is t+2):
                //   x=300..360 (x%4==0): f=0 had huge 10-IRE dropout w/ in_repaired=1 -> f=2 MUST stay 70 IRE, C=+15!
                //   x=500..560 (x%4==0): f=2 has huge 10-IRE dropout w/ in_repaired=1 -> f=0 & f=4 restore 70 IRE, C=+15!
                //   x=680..740 (x%4==0): DOUBLE dropout on f=0 AND f=2 (10 IRE, in_repaired=1) -> quarantine f=0, N3 t+-1 restores 70 IRE, C=+15!
                if (fno == 2 && out_slot >= 9'd24 && out_slot <= 9'd31) begin
                    real sgn;
                    sgn = ((((fno / 2) + int'(out_slot)) & 1) != 0) ? -1.0 : 1.0;
                    if (out_pixel >= 10'd312 && out_pixel <= 10'd348 && (out_pixel[1:0] == 2'd0)) begin
                        q_y_sum = q_y_sum + (real'($signed(out_y)) / 4096.0);
                        q_c_sum = q_c_sum + sgn * (real'($signed(out_c)) / 4096.0);
                        q_cnt   = q_cnt + 1;
                    end
                    if (out_pixel >= 10'd512 && out_pixel <= 10'd548 && (out_pixel[1:0] == 2'd0)) begin
                        d_y_sum = d_y_sum + (real'($signed(out_y)) / 4096.0);
                        d_c_sum = d_c_sum + sgn * (real'($signed(out_c)) / 4096.0);
                        d_cnt   = d_cnt + 1;
                    end
                    if (out_pixel >= 10'd692 && out_pixel <= 10'd728 && (out_pixel[1:0] == 2'd0)) begin
                        b_y_sum = b_y_sum + (real'($signed(out_y)) / 4096.0);
                        b_c_sum = b_c_sum + sgn * (real'($signed(out_c)) / 4096.0);
                        b_cnt   = b_cnt + 1;
                    end
                end
            end
        end
    end

    task automatic send_ntsc_field(input int fno);
        bit par;
        logic [63:0] fid;
        par = bit'(fno & 1);
        fid = 64'(fno + 1) * 64'd600000;
        for (int slot = 19; slot <= 36; slot++) begin
            // NTSC phase flips 180 deg per line AND 180 deg per frame (fno/2)!
            bit opp;
            logic signed [15:0] ph16;
            opp  = bit'(((fno / 2) + slot) & 1);
            ph16 = opp ? -16'sd32768 : 16'sd0;
            for (int px = 0; px < 910; px++) begin
                real ph_c, c_mod, y_v, c_v;
                int  q12, q7c;
                bit  rep_f;
                ph_c  = (px % 4 == 0) ? 1.0 : (px % 4 == 2) ? -1.0 : 0.0;
                c_mod = 15.0 * (opp ? -ph_c : ph_c);
                y_v   = 70.0; c_v = c_mod; rep_f = 1'b0;
                // Donor dropout on f=0 at x=300..360 (destroyed to 10 IRE, C=0, in_repaired=1!)
                if (fno == 0 && slot >= 22 && slot <= 33 && px >= 300 && px <= 360) begin
                    y_v = 10.0; c_v = 0.0; rep_f = 1'b1;
                end
                // Center dropout on f=2 at x=500..560 (destroyed to 10 IRE, C=0, in_repaired=1!)
                if (fno == 2 && slot >= 22 && slot <= 33 && px >= 500 && px <= 560) begin
                    y_v = 10.0; c_v = 0.0; rep_f = 1'b1;
                end
                // Double dropout on BOTH f=0 (t-2) AND f=2 (cur) at x=680..740 -> quarantine f=0, rescue via N3 t+-1!
                if ((fno == 0 || fno == 2) && slot >= 22 && slot <= 33 && px >= 680 && px <= 740) begin
                    y_v = 10.0; c_v = 0.0; rep_f = 1'b1;
                end
                q12 = int'($rtoi((y_v + c_v) * 4096.0));
                q7c = int'($rtoi(c_v * 128.0));
                @(negedge clk80);
                in_valid <= 1'b1; in_sample <= 24'(signed'(q12)); in_c2 <= 19'(signed'(q7c)); in_c2_good <= 1'b1;
                in_good <= 1'b1; in_known <= 1'b1; in_parity <= par; in_setup <= 1'b0;
                in_repaired <= rep_f; in_shallow <= 1'b0;
                in_field <= fid; in_line <= fid + {55'd0, 9'(slot)}; in_slot <= 9'(slot); in_pixel <= 10'(px);
                desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= ph16;
                desc_line  <= fid + {55'd0, 9'(slot)};
                @(posedge clk80);
                while (!in_ready) @(posedge clk80);
            end
            @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
            repeat (400) @(posedge clk80);
        end
        for (int px = 0; px < 910; px++) begin
            @(negedge clk80);
            in_valid <= 1'b1; in_sample <= 24'sd0; in_c2 <= 19'sd0; in_c2_good <= 1'b1;
            in_good <= 1'b1; in_known <= 1'b1; in_parity <= par; in_setup <= 1'b0;
            in_repaired <= 1'b0; in_shallow <= 1'b0;
            in_field <= fid; in_line <= fid + 64'd261; in_slot <= 9'd261; in_pixel <= 10'(px);
            desc_valid <= (px == 103); desc_good <= 1'b1; desc_vswitch <= 1'b0; desc_phase <= 16'sd0; desc_line <= fid + 64'd261;
            @(posedge clk80);
            while (!in_ready) @(posedge clk80);
        end
        @(negedge clk80); in_valid <= 1'b0; desc_valid <= 1'b0;
        repeat (500) @(posedge clk80);
    endtask

    initial begin
        reset = 1'b1; source_restart = 1'b0; finish = 1'b0;
        in_valid = 1'b0; in_sample = '0; in_c2 = '0; in_c2_good = 1'b0;
        in_good = 1'b0; in_known = 1'b0; in_parity = 1'b0; in_setup = 1'b0;
        in_repaired = 1'b0; in_shallow = 1'b0;
        in_field = '0; in_line = '0; in_slot = '0; in_pixel = '0;
        desc_valid = 1'b0; desc_good = 1'b0; desc_vswitch = 1'b0; desc_phase = '0; desc_line = '0;
        for (int f = 0; f < 8; f++) fields_done[f] = 0;
        q_y_sum = 0; q_c_sum = 0; q_cnt = 0;
        d_y_sum = 0; d_c_sum = 0; d_cnt = 0;
        b_y_sum = 0; b_c_sum = 0; b_cnt = 0;

        repeat (16) @(posedge clk80);
        reset = 1'b0;
        repeat (8) @(posedge clk80);

        for (int f = 0; f < 6; f++) begin
            send_ntsc_field(f);
        end
        @(negedge clk80); finish = 1'b1;
        begin
            int w;
            w = 0;
            while (!drain_idle && w < 2000000) begin @(posedge clk80); w++; end
            if (!drain_idle) $fatal(1, "FAIL NTSC_DOC_E2E: drain timeout!");
        end

        begin
            real qy, qc, dy, dc, by, bc;
            if (q_cnt == 0 || d_cnt == 0 || b_cnt == 0)
                $fatal(1, "FAIL NTSC_DOC_E2E: missing f=2 pixels! q=%0d d=%0d b=%0d", q_cnt, d_cnt, b_cnt);
            qy = q_y_sum / real'(q_cnt); qc = q_c_sum / real'(q_cnt);
            dy = d_y_sum / real'(d_cnt); dc = d_c_sum / real'(d_cnt);
            by = b_y_sum / real'(b_cnt); bc = b_c_sum / real'(b_cnt);
            $display("[NTSC DOC E2E] DDR Donor Quarantine (f=0 dropout -> clean f=2):  Y=%.2f (exp 70.00), C=%.2f (exp +15.00)", qy, qc);
            $display("[NTSC DOC E2E] DDR Static 2-Sided DOC (f=2 dropout rescued):     Y=%.2f (exp 70.00), C=%.2f (exp +15.00)", dy, dc);
            $display("[NTSC DOC E2E] DDR Double-Dropout N3 t+-1 Rescue (f=0 & f=2):    Y=%.2f (exp 70.00), C=%.2f (exp +15.00)", by, bc);
            if (rabs(qy - 70.0) > 0.5 || rabs(qc - 15.0) > 0.5)
                $fatal(1, "FAIL NTSC_DOC_E2E: DDR donor quarantine failed! Y=%.2f C=%.2f", qy, qc);
            if (rabs(dy - 70.0) > 0.5 || rabs(dc - 15.0) > 0.5)
                $fatal(1, "FAIL NTSC_DOC_E2E: DDR static DOC failed! Y=%.2f C=%.2f", dy, dc);
            if (rabs(by - 70.0) > 0.5 || rabs(bc - 15.0) > 0.5)
                $fatal(1, "FAIL NTSC_DOC_E2E: DDR double-dropout N3 rescue failed! Y=%.2f C=%.2f", by, bc);
        end
        if (fault || protocol_error || axi_proto_err)
            $fatal(1, "FAIL NTSC_DOC_E2E: fault=%0b proto=%0b axi=%0b", fault, protocol_error, axi_proto_err);
        $display("PASS NTSC_DOC_E2E (DDR DONOR_FLAGS_CACHE QUARANTINE + MULTI-FIELD DOC)!");
        $finish;
    end
endmodule
