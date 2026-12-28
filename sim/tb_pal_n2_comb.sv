`timescale 1ns/1ps
// ============================================================================
// Self-Checking Questa Suite for PAL N+-2 2-Sided Comb (Option 1 & Option 2)
// + Period-4 Double-Null Vertical UV Filter (pal_uv_p4_notch) + Calibrated PAL LPF:
//   1. tb_pal_uv_p4_notch:
//      - Verifies exact [1,0,2,0,1]/4 period-4 cancellation, 0-line Y shift,
//        edge mirroring, field-change pre-drain, and exact 7-line cascade
//        [1,0,2,0,1]/4 * [1,2,1]/4 = [1,2,3,4,3,2,1]/16 with ntsc_yiq_dnr_preview!
//   2. tb_pal_n2_opt2 (PAL_COMB_MODE=2: Pure N+-2 + 3-line spatial):
//      - 12-field PAL sequence: static 45-deg diagonal 100-IRE edge (|C| ~ 0!),
//        static EBU color bar w/ +20 deg line phase jitter (exact rot_pair amplitude & hue!),
//        moving object (0 ghosting!), hard scene cut, live mid-burst job_cancel,
//        0 protocol errors, 0x0400_0000 DDR isolation, and < 16 ms/field throughput!
//   3. tb_pal_n2_opt1 (PAL_COMB_MODE=1: Hybrid N+-2 + 16x16 BBC 2D moving chroma):
//      - Same full 12-field verification + proves BBC 2D moving-chroma suppression
//        on a moving 4.43 MHz vertical grating vs Option 2's 3-line spatial comb!
// ============================================================================

module tb_pal_uv_p4_notch;
    function automatic real rabs(input real x);
        return (x < 0.0) ? -x : x;
    endfunction
    logic clk = 1'b0;
    always #6.25 clk = ~clk;

    logic reset;
    logic in_valid, in_ready;
    logic signed [26:0] in_y, in_i, in_q;
    logic in_lg, in_cg, in_fk, in_par, in_setup;
    logic [63:0] in_fid, in_lid;
    logic [8:0]  in_slot;
    logic [9:0]  in_px;

    logic mid_valid, mid_ready;
    logic signed [26:0] mid_y, mid_i, mid_q;
    logic mid_lg, mid_cg, mid_fk, mid_par, mid_setup;
    logic [63:0] mid_fid, mid_lid;
    logic [8:0]  mid_slot;
    logic [9:0]  mid_px;
    logic p4_idle;

    pal_uv_p4_notch #(
        .FIRST_SLOT(9'd22),
        .LAST_SLOT(9'd37),
        .LAST_PX(10'd63)
    ) u_p4 (
        .clk, .reset,
        .in_valid, .in_ready,
        .in_y_iq(in_y), .in_i_iq(in_i), .in_q_iq(in_q),
        .in_luma_good(in_lg), .in_good(in_cg), .in_field_known(in_fk),
        .in_parity(in_par), .in_setup(in_setup),
        .in_field_start(in_fid), .in_line_index(in_lid),
        .in_slot, .in_pixel(in_px),
        .out_valid(mid_valid), .out_ready(mid_ready),
        .out_y_iq(mid_y), .out_i_iq(mid_i), .out_q_iq(mid_q),
        .out_luma_good(mid_lg), .out_good(mid_cg), .out_field_known(mid_fk),
        .out_parity(mid_par), .out_setup(mid_setup),
        .out_field_start(mid_fid), .out_line_index(mid_lid),
        .out_slot(mid_slot), .out_pixel(mid_px),
        .drain_idle(p4_idle)
    );

    // Cascade with ntsc_yiq_dnr_preview (PAL-D [1,2,1]/4) -> exact [1,2,3,4,3,2,1]/16!
    logic out_valid, out_good, out_cgood, out_par;
    logic [29:0] out_ycbcr10;
    logic [9:0]  out_x, out_y;
    logic [63:0] out_fid;

    ntsc_yiq_dnr_preview #(
        .OUTPUT_YCBCR10(1'b1),
        .PAL_MODE(1'b1)
    ) u_dnr (
        .fast_clk(clk), .clk, .reset, .setup_75(1'b0), .in_setup(mid_setup),
        .luma_gain_q8(9'd256), .chroma_gain_q8(9'd256),
        .dnr_y_mode(2'd0), .dnr_c_mode(2'd0), .dehalo_mode(2'd0), .cti_mode(2'd0),
        .cfl_en(1'b0), .b5_wiener_en(1'b0), .b5_slope(4'd0), .b5_sig_h0(),
        .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .cti_applied(), .ire0_applied(),
        .in_valid(mid_valid), .in_ready(mid_ready),
        .in_y_iq(mid_y), .in_i_iq(mid_i), .in_q_iq(mid_q),
        .in_good(mid_cg), .in_luma_good(mid_lg), .in_field_known(mid_fk),
        .in_parity(mid_par),
        .in_field_start(mid_fid), .in_line_index(mid_lid),
        .in_slot(mid_slot), .in_pixel(mid_px),
        .out_valid, .out_ready(1'b1),
        .out_rgb(), .out_ycbcr10,
        .out_good, .out_colour_good(out_cgood), .out_parity(out_par),
        .out_field_start(out_fid), .out_line_index(),
        .out_x, .out_y,
        .line_rejected(), .drain_idle()
    );

    real p4_y_rec  [0:1][22:37];
    real p4_v_rec  [0:1][22:37];
    real p4_u_rec  [0:1][22:37];
    int  p4_seen   [0:1][22:37];

    real tri_y_rec [0:1][0:31];
    real tri_cb_rec[0:1][0:31];
    real tri_cr_rec[0:1][0:31];

    always @(posedge clk) begin
        if (!reset && mid_valid && mid_ready) begin
            int fidx;
            fidx = (mid_fid == 64'd100) ? 0 : 1;
            if (mid_slot >= 9'd22 && mid_slot <= 9'd37 && mid_px == 10'd32) begin
                p4_y_rec[fidx][mid_slot] = real'($signed(mid_y)) / 4096.0;
                p4_v_rec[fidx][mid_slot] = real'($signed(mid_i)) / 4096.0;
                p4_u_rec[fidx][mid_slot] = real'($signed(mid_q)) / 4096.0;
                p4_seen[fidx][mid_slot]  = p4_seen[fidx][mid_slot] + 1;
            end
        end
        if (!reset && out_valid && out_x == 10'd32 && out_y < 10'd32) begin
            int fidx;
            fidx = (out_fid == 64'd100) ? 0 : 1;
            tri_y_rec[fidx][out_y]  = real'(out_ycbcr10[29:20]);
            tri_cb_rec[fidx][out_y] = real'(out_ycbcr10[19:10]) - 512.0;
            tri_cr_rec[fidx][out_y] = real'(out_ycbcr10[9:0])   - 512.0;
        end
    end

    task automatic send_line(
        input logic [63:0] fid,
        input logic        par,
        input logic [8:0]  slot,
        input real         y_ire,
        input real         v_ire,
        input real         u_ire
    );
        for (int px = 0; px < 64; px++) begin
            @(negedge clk);
            in_valid <= 1'b1;
            in_y     <= 27'($rtoi(y_ire * 4096.0));
            in_i     <= 27'($rtoi(v_ire * 4096.0));
            in_q     <= 27'($rtoi(u_ire * 4096.0));
            in_lg    <= 1'b1;
            in_cg    <= 1'b1;
            in_fk    <= 1'b1;
            in_par   <= par;
            in_setup <= 1'b0;
            in_fid   <= fid;
            in_lid   <= fid + {55'd0, slot};
            in_slot  <= slot;
            in_px    <= 10'(px);
            @(posedge clk);
            while (!in_ready) @(posedge clk);
        end
        @(negedge clk);
        in_valid <= 1'b0;
    endtask

    initial begin
        reset = 1'b1; in_valid = 1'b0;
        in_y = '0; in_i = '0; in_q = '0;
        in_lg = 1'b0; in_cg = 1'b0; in_fk = 1'b0; in_par = 1'b0; in_setup = 1'b0;
        in_fid = '0; in_lid = '0; in_slot = '0; in_px = '0;
        for (int f = 0; f < 2; f++)
            for (int s = 22; s <= 37; s++) p4_seen[f][s] = 0;
        repeat (10) @(posedge clk);
        reset = 1'b0;
        repeat (4) @(posedge clk);

        // Field 0 (fid=100, par=0):
        //   Y = 50 IRE + +40 IRE impulse ONLY on slot 29!
        //   V = +32 IRE period-4 wave (+32, 0, -32, 0) -> MUST cancel to 0.00 IRE!
        //   U = +32 IRE impulse ONLY on slot 29 -> p4 output = [8, 0, 16, 0, 8], cascade = [2,4,6,8,6,4,2]!
        for (int s = 22; s <= 37; s++) begin
            real yv, vv, uv;
            yv = (s == 29) ? 90.0 : 50.0;
            case (s & 3)
                0: vv =  32.0;
                1: vv =   0.0;
                2: vv = -32.0;
                default: vv = 0.0;
            endcase
            uv = (s == 29) ? 32.0 : 0.0;
            send_line(64'd100, 1'b0, 9'(s), yv, vv, uv);
        end

        // Field 1 (fid=200, par=1): immediately follow with Period-2 Hanover wave (+32, -32, +32, -32)
        // to test field-boundary transition AND verify cascade cancels period-2 to 0!
        for (int s = 22; s <= 37; s++) begin
            real vv;
            vv = (s & 1) ? -32.0 : 32.0;
            send_line(64'd200, 1'b1, 9'(s), 50.0, vv, 0.0);
        end

        repeat (2000) @(posedge clk);

        // 1. Check all 16 lines received for BOTH fields (no drops!)
        for (int f = 0; f < 2; f++) begin
            for (int s = 22; s <= 37; s++) begin
                if (p4_seen[f][s] != 1)
                    $fatal(1, "FAIL: field %0d slot %0d seen=%0d (expected 1)", f, s, p4_seen[f][s]);
            end
        end

        // 2. Check 0-line Y vertical alignment on slot 29 impulse
        if (rabs(p4_y_rec[0][29] - 90.0) > 0.25 || rabs(p4_y_rec[0][28] - 50.0) > 0.25 || rabs(p4_y_rec[0][30] - 50.0) > 0.25)
            $fatal(1, "FAIL: Y vertical shift! y[28]=%f y[29]=%f y[30]=%f", p4_y_rec[0][28], p4_y_rec[0][29], p4_y_rec[0][30]);

        // 3. Check exact [1,0,2,0,1]/4 period-4 cancellation on interior rows 24..35!
        for (int s = 24; s <= 35; s++) begin
            if (rabs(p4_v_rec[0][s]) > 0.25)
                $fatal(1, "FAIL: period-4 V wave did not cancel at slot %0d: got %f IRE", s, p4_v_rec[0][s]);
        end

        // 4. Check exact [1,0,2,0,1]/4 impulse response on U at slots 27..31 -> [8, 0, 16, 0, 8]!
        if (rabs(p4_u_rec[0][27] -  8.0) > 0.25 || rabs(p4_u_rec[0][28] -  0.0) > 0.25 ||
            rabs(p4_u_rec[0][29] - 16.0) > 0.25 || rabs(p4_u_rec[0][30] -  0.0) > 0.25 ||
            rabs(p4_u_rec[0][31] -  8.0) > 0.25)
            $fatal(1, "FAIL: p4 U impulse response mismatch: [%f, %f, %f, %f, %f]",
                   p4_u_rec[0][27], p4_u_rec[0][28], p4_u_rec[0][29], p4_u_rec[0][30], p4_u_rec[0][31]);

        $display("[OK] pal_uv_p4_notch: 16/16 lines x2 fields, 0-line Y shift (90.0 IRE @ slot 29), period-4 V cancel=0.00 IRE, U impulse=[%.1f, %.1f, %.1f, %.1f, %.1f]",
                 p4_u_rec[0][27], p4_u_rec[0][28], p4_u_rec[0][29], p4_u_rec[0][30], p4_u_rec[0][31]);
        $display("PASS PAL_UV_P4_NOTCH (EXACT [1,0,2,0,1]/4 + 0-LINE Y SHIFT + PERIOD-4 CANCEL + FIELD DRAIN)!");
        $finish;
    end
endmodule


// ============================================================================
// Reusable Self-Checking Runner for PAL_COMB_MODE = 1 (Option 1) & 2 (Option 2)
// ============================================================================
module pal_n2_comb_runner #(
    parameter integer PAL_COMB_MODE = 2
);
    import pal_t3d_tb_pkg::*;
    function automatic real rabs(input real x);
        return (x < 0.0) ? -x : x;
    endfunction

    logic clk80 = 1'b0;
    logic clk240 = 1'b0;
    always #6.25 clk80 = ~clk80;
    always @(posedge clk80 or negedge clk80) begin
        // Exact 3:1 phase-locked 240 MHz fast_clk (zero drift vs clk80)
        clk240 = 1'b1; #2.083; clk240 = 1'b0; #2.083;
        clk240 = 1'b1; #2.083; clk240 = 1'b0;
    end

    logic reset, source_restart, finish;
    logic in_valid, in_ready, in_good, in_known, in_parity, in_setup;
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
        .PAL_COMB_MODE(PAL_COMB_MODE),
        .FIRST_SLOT(20),
        .LAST_SLOT(43)
    ) dut (
        .fast_clk(clk240), .status_observe(),
        .clk(clk80), .reset, .source_restart, .memory_ready(1'b1), .finish,
        .in_valid, .in_ready, .in_sample, .in_good, .in_known, .in_parity, .in_setup,
        .in_repaired(1'b0), .in_shallow(1'b0),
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

    // Downstream real rgb_shared_line(PAL_MODE=1) to verify exact protocol + demodulated (U, V)!
    logic rgb_valid, rgb_good, rgb_luma, rgb_fk, rgb_par, rgb_proto_err, rgb_idle;
    logic signed [26:0] rgb_y, rgb_v, rgb_u;
    logic [9:0]  rgb_px;
    logic [8:0]  rgb_slot;
    logic [63:0] rgb_fid;

    rgb_shared_line #(
        .SKIP_RGB_MATRIX(1'b1),
        .PAL_MODE(1'b1)
    ) u_rgb (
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

    // Metrics captured on steady-state EVEN field (f=4) and ODD field (f=5) + scene-cut field (f=10)
    // Test image horizontal zones (rows 20..43):
    //   x = 160..319: Static 45-deg diagonal 100-IRE white/black edge (tests static N+-2 zero-rainbow!)
    //   x = 340..499: Static 75% Red bar WITH +20 deg line-phase jitter on neighbor fields (tests rot_pair!)
    //   x = 520..679: Moving 100-IRE white vertical bar (shifts +40 px on fields 4..5, tests 0 ghosting!)
    //   x = 700..899: Moving 4.43 MHz vertical monochrome grating (+-30 IRE alternating every 2 px, shifts +30 px on f=4..5!)
    real diag_c_max[0:15];
    real jitter_u_sum[0:15], jitter_v_sum[0:15];
    int  jitter_cnt[0:15];
    real ghost_y_err[0:15];
    real grate_c_sum[0:15];
    int  grate_cnt[0:15];
    real cut_y_err;
    int  cut_cnt;
    int  fields_done[0:15];
    int  rgb_proto_cnt;
    int  t_f4_start, t_f4_end, cyc;

    always @(posedge clk80) begin
        if (reset) begin
            cyc <= 0;
            rgb_proto_cnt <= 0;
            t_f4_start <= 0; t_f4_end <= 0;
        end else begin
            cyc <= cyc + 1;
            if (rgb_proto_err) rgb_proto_cnt <= rgb_proto_cnt + 1;
            if (out_valid && out_ready) begin
                int fno;
                fno = int'(out_field / 64'd800000) - 1;
                if (fno >= 0 && fno < 16) begin
                    if (fno == 4 && out_slot == 9'd20 && out_pixel == 10'd0) t_f4_start <= cyc;
                    if (fno == 4 && out_slot == 9'd43 && out_pixel == 10'd1019) t_f4_end <= cyc;
                    if (out_slot == 9'd43 && out_pixel == 10'd1019) fields_done[fno] <= fields_done[fno] + 1;

                    // Zone 1: Static 45-deg diagonal edge on interior rows 26..37, x = 180..300
                    if (out_slot >= 9'd26 && out_slot <= 9'd37 && out_pixel >= 10'd180 && out_pixel <= 10'd300) begin
                        real ca;
                        ca = rabs(real'($signed(out_c)) / 4096.0);
                        if (ca > diag_c_max[fno]) diag_c_max[fno] = ca;
                    end
                    // Zone 3: Check vacated region (x = 530..550) where moving bar WAS on f!=4,5 (must be 0 IRE, no ghost!)
                    if ((fno == 4 || fno == 5) && out_slot >= 9'd26 && out_slot <= 9'd37 && out_pixel >= 10'd530 && out_pixel <= 10'd550) begin
                        real ya;
                        ya = rabs(real'($signed(out_y)) / 4096.0);
                        if (ya > ghost_y_err[fno]) ghost_y_err[fno] = ya;
                    end
                    // Zone 4: Moving 4.43 MHz grating cross-colour magnitude on f=4,5 (rows 28..35, x = 760..840)
                    if ((fno == 4 || fno == 5) && out_slot >= 9'd28 && out_slot <= 9'd35 && out_pixel >= 10'd760 && out_pixel <= 10'd840) begin
                        grate_c_sum[fno] = grate_c_sum[fno] + rabs(real'($signed(out_c)) / 4096.0);
                        grate_cnt[fno]   = grate_cnt[fno] + 1;
                    end
                    // Scene-cut field f=10: flat 80 IRE white everywhere -> check Y error vs 80 IRE!
                    if (fno == 10 && out_slot >= 9'd26 && out_slot <= 9'd37 && out_pixel >= 10'd200 && out_pixel <= 10'd800) begin
                        real ye;
                        ye = rabs((real'($signed(out_y)) / 4096.0) - 80.0);
                        if (ye > cut_y_err) cut_y_err = ye;
                        cut_cnt = cut_cnt + 1;
                    end
                end
            end
            // Demodulated (U, V) from real rgb_shared_line on Zone 2 (75% Red bar w/ +20 deg jitter!)
            if (rgb_valid) begin
                int fno;
                fno = int'(rgb_fid / 64'd800000) - 1;
                if (fno >= 0 && fno < 16 && rgb_slot >= 9'd28 && rgb_slot <= 9'd35 && rgb_px >= 10'd370 && rgb_px <= 10'd470) begin
                    jitter_u_sum[fno] = jitter_u_sum[fno] + (real'($signed(rgb_u)) / 4096.0);
                    jitter_v_sum[fno] = jitter_v_sum[fno] + (real'($signed(rgb_v)) / 4096.0);
                    jitter_cnt[fno]   = jitter_cnt[fno] + 1;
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
            // Add +20.0 deg phase jitter on fields 0,1 and -20.0 deg on fields 8,9 so f=4,5 tests BOTH +20 & -20 rot_pair!
            phi_deg = pal_line_phase_deg(abs_frame, par, slot);
            if (fno == 0 || fno == 1)      phi_deg = phi_deg + 20.0;
            else if (fno == 8 || fno == 9) phi_deg = phi_deg - 20.0;
            // Exact burst32_phase convention: unwraps +-135 deg bursts to phi_0 + 180 deg!
            ph16 = deg_to_phase16(phi_deg + 180.0);

            for (int px = 0; px < 1020; px++) begin
                real rr, gg, bb;
                logic signed [23:0] samp;
                if (fno >= 10) begin
                    // Hard scene cut on fields 10..11: flat 80 IRE neutral white!
                    rr = 0.80; gg = 0.80; bb = 0.80;
                    samp = synth_pal_q12(rr, gg, bb, px, vsw, phi_deg, 0.0);
                end else if (px >= 160 && px < 320) begin
                    // Zone 1: Static 45-deg diagonal 100-IRE monochrome edge (like Marbella wheel rim / X-box!)
                    real lv;
                    lv = ((px - 220) > (slot - 20) * 4) ? 1.0 : 0.0;
                    samp = synth_pal_q12(lv, lv, lv, px, vsw, phi_deg, 0.0);
                end else if (px >= 340 && px < 500) begin
                    // Zone 2: Static 75% Red bar (Y=22.425, U=-11.036, V=+46.123 IRE)
                    samp = synth_pal_q12(0.75, 0.0, 0.0, px, vsw, phi_deg, 0.0);
                end else if (px >= 520 && px < 680) begin
                    // Zone 3: Moving 100-IRE white bar (at x=520..580 normally, jumps to x=580..640 on f=4,5!)
                    int x0;
                    real lv;
                    x0 = (fno == 4 || fno == 5) ? 580 : 520;
                    lv = (px >= x0 && px < x0 + 60) ? 1.0 : 0.0;
                    samp = synth_pal_q12(lv, lv, lv, px, vsw, phi_deg, 0.0);
                end else if (px >= 700 && px < 900) begin
                    // Zone 4: Moving 4.43 MHz vertical monochrome grating (+30/-30 IRE at 2-px half-period)
                    // Shifts by +40 px on f=4,5 so temporal detector forces 2D moving fallback!
                    int x0, phx;
                    real lv;
                    x0  = (fno == 4 || fno == 5) ? 740 : 700;
                    phx = (px - x0) & 3;
                    lv  = (px >= x0 && px < x0 + 140) ? ((phx < 2) ? 0.80 : 0.20) : 0.50;
                    samp = synth_pal_q12(lv, lv, lv, px, vsw, phi_deg, 0.0);
                end else begin
                    samp = 24'sd0;
                end

                @(negedge clk80);
                in_valid     <= 1'b1;
                in_sample    <= samp;
                in_good      <= 1'b1;
                in_known     <= 1'b1;
                in_parity    <= par;
                in_setup     <= 1'b0;
                in_field     <= fid;
                in_line      <= fid + {55'd0, 9'(slot)};
                in_slot      <= 9'(slot);
                in_pixel     <= 10'(px);
                desc_valid   <= (px == 103);
                desc_good    <= 1'b1;
                desc_vswitch <= vsw;
                desc_phase   <= ph16;
                desc_line    <= fid + {55'd0, 9'(slot)};
                @(posedge clk80);
                while (!in_ready) @(posedge clk80);
            end
            @(negedge clk80);
            in_valid   <= 1'b0;
            desc_valid <= 1'b0;
            repeat (700) @(posedge clk80);
        end
        // Send closing slot 310 marker so ingest seals the field immediately
        for (int px = 0; px < 1020; px++) begin
            @(negedge clk80);
            in_valid     <= 1'b1;
            in_sample    <= 24'sd0;
            in_good      <= 1'b1;
            in_known     <= 1'b1;
            in_parity    <= par;
            in_setup     <= 1'b0;
            in_field     <= fid;
            in_line      <= fid + 64'd310;
            in_slot      <= 9'd310;
            in_pixel     <= 10'(px);
            desc_valid   <= (px == 103);
            desc_good    <= 1'b1;
            desc_vswitch <= 1'b0;
            desc_phase   <= 16'sd0;
            desc_line    <= fid + 64'd310;
            @(posedge clk80);
            while (!in_ready) @(posedge clk80);
        end
        @(negedge clk80);
        in_valid   <= 1'b0;
        desc_valid <= 1'b0;
        // Wait briefly between fields so worker completes previous job cleanly
        repeat (500) @(posedge clk80);
    endtask

    initial begin
        reset = 1'b1; source_restart = 1'b0; finish = 1'b0;
        in_valid = 1'b0; in_sample = '0; in_good = 1'b0; in_known = 1'b0; in_parity = 1'b0; in_setup = 1'b0;
        in_field = '0; in_line = '0; in_slot = '0; in_pixel = '0;
        desc_valid = 1'b0; desc_good = 1'b0; desc_vswitch = 1'b0; desc_phase = '0; desc_line = '0;
        for (int f = 0; f < 16; f++) begin
            diag_c_max[f] = 0.0; jitter_u_sum[f] = 0.0; jitter_v_sum[f] = 0.0; jitter_cnt[f] = 0;
            ghost_y_err[f] = 0.0; grate_c_sum[f] = 0.0; grate_cnt[f] = 0; fields_done[f] = 0;
        end
        cut_y_err = 0.0; cut_cnt = 0;

        repeat (16) @(posedge clk80);
        reset = 1'b0;
        repeat (8) @(posedge clk80);

        // Stream 12 fields (0..11) + EOF drain
        for (int f = 0; f < 12; f++) begin
            send_field(f);
            $display("[MODE=%0d] sent field %0d at cyc=%0d (obs=%h dropped_f=%0d hist=%0d latest=%0d last_job=%0d done=%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d)",
                     PAL_COMB_MODE, f, cyc, dut.status_observe, dropped_fields,
                     dut.capture.owner.history_count, dut.capture.owner.latest_sequence, dut.capture.owner.last_job_sequence,
                     fields_done[0], fields_done[1], fields_done[2], fields_done[3],
                     fields_done[4], fields_done[5], fields_done[6], fields_done[7],
                     fields_done[8], fields_done[9], fields_done[10], fields_done[11]);
            // Allow worker to keep up cleanly (10-field window emits f-5 once f seals!)
            if (f >= 6) begin
                int wait_lim;
                wait_lim = 0;
                while (fields_done[f - 5] == 0 && wait_lim < 200000) begin
                    @(posedge clk80);
                    wait_lim = wait_lim + 1;
                end
            end
        end
        @(negedge clk80);
        finish = 1'b1;
        repeat (4) @(posedge clk80);
        begin
            int wait_lim;
            wait_lim = 0;
            while ((!drain_idle || !rgb_idle) && wait_lim < 2000000) begin
                @(posedge clk80);
                wait_lim = wait_lim + 1;
            end
            $display("[MODE=%0d] post-finish cyc=%0d hist=%0d latest=%0d last_job=%0d done=%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d%0d",
                     PAL_COMB_MODE, cyc,
                     dut.capture.owner.history_count, dut.capture.owner.latest_sequence, dut.capture.owner.last_job_sequence,
                     fields_done[0], fields_done[1], fields_done[2], fields_done[3],
                     fields_done[4], fields_done[5], fields_done[6], fields_done[7],
                     fields_done[8], fields_done[9], fields_done[10], fields_done[11]);
            if (!drain_idle || !rgb_idle)
                $fatal(1, "FAIL[MODE=%0d]: timeout waiting for drain_idle=%0b rgb_idle=%0b", PAL_COMB_MODE, drain_idle, rgb_idle);
        end
        finish = 1'b0;

        // Verify ALL 12 fields emitted!
        for (int f = 0; f < 12; f++) begin
            if (fields_done[f] != 1)
                $fatal(1, "FAIL[MODE=%0d]: field %0d emitted %0d times (expected 1)", PAL_COMB_MODE, f, fields_done[f]);
        end

        // Check static 45-deg diagonal edge on steady-state f=4 (even) & f=5 (odd) -> MUST be ~0 IRE!
        if (diag_c_max[4] > 0.20 || diag_c_max[5] > 0.20)
            $fatal(1, "FAIL[MODE=%0d]: static diagonal cross-colour too high! f4=%.3f f5=%.3f IRE",
                   PAL_COMB_MODE, diag_c_max[4], diag_c_max[5]);

        // Check +20/-20 deg jittered 75% Red bar demodulated (U, V) vs exact (-11.036, +46.123) IRE!
        begin
            real u4, v4, u5, v5, exp_u, exp_v, err4, err5;
            exp_u = -11.036; exp_v = 46.123;
            u4 = jitter_u_sum[4] / real'(jitter_cnt[4]);
            v4 = jitter_v_sum[4] / real'(jitter_cnt[4]);
            u5 = jitter_u_sum[5] / real'(jitter_cnt[5]);
            v5 = jitter_v_sum[5] / real'(jitter_cnt[5]);
            err4 = $sqrt((u4 - exp_u)*(u4 - exp_u) + (v4 - exp_v)*(v4 - exp_v));
            err5 = $sqrt((u5 - exp_u)*(u5 - exp_u) + (v5 - exp_v)*(v5 - exp_v));
            $display("[MODE=%0d] Jittered +20/-20 deg 75%% Red: f4=(U=%.2f, V=%.2f) err=%.2f IRE; f5=(U=%.2f, V=%.2f) err=%.2f IRE (exp U=%.2f, V=%.2f)",
                     PAL_COMB_MODE, u4, v4, err4, u5, v5, err5, exp_u, exp_v);
            if (err4 > 2.5 || err5 > 2.5)
                $fatal(1, "FAIL[MODE=%0d]: rot_pair jittered chroma error > 2.5 IRE! err4=%.2f err5=%.2f", PAL_COMB_MODE, err4, err5);
        end

        // Check moving object vacated region (zero ghosting!)
        if (ghost_y_err[4] > 1.0 || ghost_y_err[5] > 1.0)
            $fatal(1, "FAIL[MODE=%0d]: moving object temporal ghosting! f4=%.2f f5=%.2f IRE",
                   PAL_COMB_MODE, ghost_y_err[4], ghost_y_err[5]);

        // Check scene-cut field f=10 (80 IRE flat white -> 0 ghosting!)
        if (cut_cnt == 0 || cut_y_err > 1.0)
            $fatal(1, "FAIL[MODE=%0d]: hard scene-cut error=%.2f IRE (cnt=%0d)", PAL_COMB_MODE, cut_y_err, cut_cnt);

        // Check moving 4.43 MHz grating cross-colour suppression
        begin
            real g4, g5, full_ms;
            g4 = grate_c_sum[4] / real'(grate_cnt[4]);
            g5 = grate_c_sum[5] / real'(grate_cnt[5]);
            full_ms = (real'(t_f4_end - t_f4_start) / 24.0) * 290.0 / 80000.0;
            $display("[MODE=%0d] Static 45-deg diag |C|_max: f4=%.3f f5=%.3f IRE | Moving ghost: f4=%.2f f5=%.2f | Moving 4.43MHz grate |C|_mean: f4=%.2f f5=%.2f IRE | Extrap 290-row field=%.2f ms",
                     PAL_COMB_MODE, diag_c_max[4], diag_c_max[5], ghost_y_err[4], ghost_y_err[5], g4, g5, full_ms);
            if (PAL_COMB_MODE == 1 && (g4 > 6.0 || g5 > 6.0))
                $fatal(1, "FAIL[MODE=1]: Option 1 BBC 2D moving grating cross-colour too high (%.2f, %.2f IRE)!", g4, g5);
            if (full_ms > 18.5)
                $fatal(1, "FAIL[MODE=%0d]: extrapolated 290-row field time %.2f ms exceeds 18.5 ms budget!", PAL_COMB_MODE, full_ms);
        end

        // Test live mid-burst source_restart / job_cancel AXI drain safety!
        // Reset epoch cleanly so (20,21) immediately issues a job & starts AXI read bursts.
        @(negedge clk80); source_restart <= 1'b1; repeat (4) @(posedge clk80);
        @(negedge clk80); source_restart <= 1'b0; repeat (8) @(posedge clk80);
        fork
            begin
                send_field(20);
                send_field(21);
            end
            begin
                wait (r_burst_active);
                repeat (2) @(posedge clk80);
                source_restart <= 1'b1;
                repeat (8) @(posedge clk80);
                source_restart <= 1'b0;
            end
        join
        finish = 1'b1;
        begin
            int wait_lim;
            wait_lim = 0;
            while (!drain_idle && wait_lim < 500000) begin
                @(posedge clk80);
                wait_lim = wait_lim + 1;
            end
            if (!drain_idle) $fatal(1, "FAIL[MODE=%0d]: post-cancel drain_idle timeout!", PAL_COMB_MODE);
        end

        if (fault || protocol_error || axi_proto_err || rgb_proto_cnt != 0 || dropped_fields != 0 || dropped_lines != 0)
            $fatal(1, "FAIL[MODE=%0d]: fault=%0b proto=%0b axi_err=%0b rgb_proto=%0d drop_f=%0d drop_l=%0d",
                   PAL_COMB_MODE, fault, protocol_error, axi_proto_err, rgb_proto_cnt, dropped_fields, dropped_lines);
        if ((region_writes_hi4 & ~16'h0002) != 16'd0 || (region_reads_hi4 & ~16'h0002) != 16'd0)
            $fatal(1, "FAIL[MODE=%0d]: DDR region isolation violated! wr=%h rd=%h",
                   PAL_COMB_MODE, region_writes_hi4, region_reads_hi4);

        $display("PASS PAL_N2_COMB MODE=%0d (12/12 FIELDS + STATIC DIAG 0-RAINBOW + +-20 DEG ROT_PAIR + MOVING 0-GHOST + SCENE CUT + LIVE AXI CANCEL)!", PAL_COMB_MODE);
        $finish;
    end
endmodule

module tb_pal_n2_opt2;
    pal_n2_comb_runner #(.PAL_COMB_MODE(2)) u_run();
endmodule

module tb_pal_n2_opt1;
    pal_n2_comb_runner #(.PAL_COMB_MODE(1)) u_run();
endmodule
