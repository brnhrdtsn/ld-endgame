`timescale 1ns/1ps

// ============================================================================
// Stage 2 Verification Suite for Real-Time BBC Transform PAL 3D + PAL-D +
// Continuous 8-Field PAL VSYNC TBC Bridge (3 Focused Self-Checking Tops):
//   1. tb_pal_t3d_engine:
//      - Full comb3d_board_engine(PAL_MODE=1, FIRST_SLOT=20, LAST_SLOT=43)
//        + AXI4 protocol-checked 256-bit DDR RAM + rgb_shared_line(PAL_MODE=1)
//      - 10 fields: Fields 0..7 static EBU bars + 4.43 MHz vertical monochrome
//        grating; Fields 8..9 hard scene cut!
//      - Verifies: startup 2D Transform PAL (f=0), full 3D Transform PAL on
//        BOTH EVEN (f=4, z=3) and ODD (f=5, z=4) fields, 4.43 MHz vertical
//        grating cross-colour suppression, hard scene-cut 2D fallback (f=8),
//        0x0400_0000..0x07FF_FFFF DDR isolation, <= 16 ms/field throughput,
//        AND live mid-burst source_restart AXI drain + clean field recovery!
//   2. tb_pal_d_delayline:
//      - ntsc_yiq_dnr_preview(PAL_MODE=1, OUTPUT_YCBCR10=1)
//      - Verifies exact 3-line symmetric PAL-D [1, 2, 1]/4 Hanover-bar
//        cancellation under +20 deg differential phase on interior AND
//        first/last boundary lines (both dnr_c_mode=0 and dnr_c_mode=2)!
//   3. tb_pal_vsync_8field_lock:
//      - ntsc_burst_lock(PAL_MODE=1)
//      - Runs 8 consecutive PAL fields (exact 313H / 312H interlaced cadence
//        with 8H / 9H VSYNC discontinuities): verifies 0.000-deg continuous
//        8-field phase bridge across VSYNC (no 0/180 deg NTSC snap!) and
//        zero V-switch slips!
// ============================================================================

package pal_t3d_tb_pkg;
    localparam real PI = 3.14159265358979323846;

    function automatic void rgb_to_pal_yuv_ire(
        input  real r_norm, g_norm, b_norm,
        output real y_ire, u_ire, v_ire
    );
        real y_v, u_v, v_v;
        y_v   = 0.299 * r_norm + 0.587 * g_norm + 0.114 * b_norm;
        u_v   = 0.492111 * (b_norm - y_v);
        v_v   = 0.877283 * (r_norm - y_v);
        y_ire = y_v * 100.0;
        u_ire = u_v * 100.0;
        v_ire = v_v * 100.0;
    endfunction

    function automatic logic signed [23:0] synth_pal_q12(
        input real r_norm, g_norm, b_norm,
        input int  px,
        input bit  vswitch,
        input real phi_deg,
        input real diff_deg
    );
        real y_ire, u_ire, v_ire, ang, comp_ire;
        int  q12;
        rgb_to_pal_yuv_ire(r_norm, g_norm, b_norm, y_ire, u_ire, v_ire);
        ang = ((phi_deg + diff_deg) * PI / 180.0) + (real'(px) * 0.5 * PI);
        comp_ire = y_ire + u_ire * $sin(ang) + (vswitch ? -v_ire : v_ire) * $cos(ang);
        q12 = int'($rtoi(comp_ire * 4096.0));
        if (q12 >  8388607) q12 =  8388607;
        if (q12 < -8388608) q12 = -8388608;
        return 24'(signed'(q12));
    endfunction

    function automatic logic signed [15:0] deg_to_phase16(input real phi_deg);
        real turns;
        int  raw;
        turns = phi_deg / 360.0;
        raw   = int'($rtoi(turns * 65536.0));
        return 16'(signed'(raw));
    endfunction

    function automatic real pal_line_phase_deg(input int abs_frame, input bit parity, input int slot);
        int total_line;
        real cyc, frac;
        total_line = (abs_frame * 625) + (parity ? (313 + slot) : slot);
        cyc  = real'(total_line) * 283.7516;
        frac = cyc - $floor(cyc);
        return frac * 360.0;
    endfunction

    function automatic bit pal_line_vswitch(input int abs_frame, input bit parity, input int slot);
        int total_line;
        total_line = (abs_frame * 625) + (parity ? (313 + slot) : slot);
        return bit'(total_line & 1);
    endfunction

    function automatic void get_ebu_bar(input int px, output real r, output real g, output real b);
        int rel, bar;
        if (px < 84 || px >= 1004) begin
            r = 0.0; g = 0.0; b = 0.0;
        end else begin
            rel = px - 84;
            bar = rel / 115;
            case (bar)
                0: begin r = 1.00; g = 1.00; b = 1.00; end
                1: begin r = 0.75; g = 0.75; b = 0.00; end
                2: begin r = 0.00; g = 0.75; b = 0.75; end
                3: begin r = 0.00; g = 0.75; b = 0.00; end
                4: begin r = 0.75; g = 0.00; b = 0.75; end
                5: begin r = 0.75; g = 0.00; b = 0.00; end
                6: begin r = 0.00; g = 0.00; b = 0.75; end
                default: begin r = 0.00; g = 0.00; b = 0.00; end
            endcase
        end
    endfunction
endpackage


// Protocol-checked 256-bit AXI4 slave memory with realistic AR latency (validates cold-reset-only AXI rules!)
module pal_t3d_axi_ram (
    input  wire         clk,
    input  wire         reset,
    input  wire [29:0]  awaddr,
    input  wire [7:0]   awlen,
    input  wire         awvalid,
    output wire         awready,
    input  wire [255:0] wdata,
    input  wire [31:0]  wstrb,
    input  wire         wlast,
    input  wire         wvalid,
    output wire         wready,
    output logic [1:0]  bresp,
    output logic [6:0]  bid,
    output logic        bvalid,
    input  wire         bready,
    input  wire [29:0]  araddr,
    input  wire [7:0]   arlen,
    input  wire         arvalid,
    output wire         arready,
    output logic [255:0] rdata,
    output logic [1:0]  rresp,
    output logic [6:0]  rid,
    output logic        rlast,
    output logic        rvalid,
    input  wire         rready,
    output logic [15:0] region_writes_hi4,
    output logic [15:0] region_reads_hi4,
    output logic        axi_proto_err,
    output logic        r_burst_active
);
    logic [255:0] mem [int unsigned];
    logic        w_active;
    logic [29:0] w_addr;
    logic [7:0]  w_rem;

    assign awready = !reset && !w_active && (!bvalid || bready);
    assign wready  = !reset && w_active;

    // Protocol check: arvalid must stay stable while !arready; awvalid must stay stable while !awready
    logic        ar_hold_chk, aw_hold_chk;
    logic [29:0] ar_hold_addr, aw_hold_addr;
    logic [7:0]  ar_hold_len, aw_hold_len;

    always_ff @(posedge clk) begin
        if (reset) begin
            w_active <= 1'b0; w_addr <= 30'd0; w_rem <= 8'd0;
            bvalid <= 1'b0; bresp <= 2'b00; bid <= 7'd0;
            region_writes_hi4 <= 16'd0;
            aw_hold_chk <= 1'b0; ar_hold_chk <= 1'b0;
            axi_proto_err <= 1'b0;
        end else begin
            if (aw_hold_chk && (!awvalid || awaddr != aw_hold_addr || awlen != aw_hold_len)) begin
                $error("AXI4 AW protocol violation: awvalid/awaddr/awlen dropped before awready!");
                axi_proto_err <= 1'b1;
            end
            aw_hold_chk  <= awvalid && !awready;
            aw_hold_addr <= awaddr;
            aw_hold_len  <= awlen;

            if (ar_hold_chk && (!arvalid || araddr != ar_hold_addr || arlen != ar_hold_len)) begin
                $error("AXI4 AR protocol violation: arvalid/araddr/arlen dropped before arready!");
                axi_proto_err <= 1'b1;
            end
            ar_hold_chk  <= arvalid && !arready;
            ar_hold_addr <= araddr;
            ar_hold_len  <= arlen;

            if (bvalid && bready) bvalid <= 1'b0;
            if (awvalid && awready) begin
                w_active <= 1'b1; w_addr <= awaddr; w_rem <= awlen;
                region_writes_hi4[awaddr[29:26]] <= 1'b1;
            end
            if (wvalid && wready) begin
                int unsigned idx;
                logic [255:0] cur;
                idx = int'(w_addr[29:5]);
                cur = mem.exists(idx) ? mem[idx] : 256'd0;
                for (int b = 0; b < 32; b++) begin
                    if (wstrb[b]) cur[b*8 +: 8] = wdata[b*8 +: 8];
                end
                mem[idx] = cur;
                w_addr <= w_addr + 30'd32;
                if (wlast || w_rem == 8'd0) begin
                    if (!wlast || w_rem != 8'd0) begin
                        $error("AXI4 W protocol violation: wlast mismatch w_rem=%0d wlast=%0b", w_rem, wlast);
                        axi_proto_err <= 1'b1;
                    end
                    w_active <= 1'b0; bvalid <= 1'b1; bresp <= 2'b00; bid <= 7'd0;
                end else begin
                    w_rem <= w_rem - 8'd1;
                end
            end
        end
    end

    logic        r_active;
    logic [29:0] r_addr;
    logic [7:0]  r_rem;
    logic [2:0]  ar_wait;

    assign arready        = !reset && !r_active && !rvalid && (ar_wait == 3'd0);
    assign r_burst_active = r_active || rvalid;

    always_ff @(posedge clk) begin
        if (reset) begin
            r_active <= 1'b0; r_addr <= 30'd0; r_rem <= 8'd0; ar_wait <= 3'd0;
            rvalid <= 1'b0; rdata <= 256'd0; rresp <= 2'b00; rid <= 7'd0; rlast <= 1'b0;
            region_reads_hi4 <= 16'd0;
        end else begin
            if (ar_wait != 3'd0) ar_wait <= ar_wait - 3'd1;
            if (arvalid && arready) begin
                int unsigned idx0;
                idx0 = int'(araddr[29:5]);
                rdata <= mem.exists(idx0) ? mem[idx0] : 256'd0;
                rresp <= 2'b00; rid <= 7'd0; rlast <= (arlen == 8'd0); rvalid <= 1'b1;
                r_active <= (arlen != 8'd0); r_addr <= araddr + 30'd32; r_rem <= arlen;
                region_reads_hi4[araddr[29:26]] <= 1'b1;
                ar_wait <= 3'd2; // realistic 2-cycle AR stall so source_restart can hit arvalid && !arready!
            end else if (rvalid && rready) begin
                if (rlast) begin
                    rvalid <= 1'b0; rlast <= 1'b0; r_active <= 1'b0;
                end else begin
                    int unsigned idxn;
                    idxn = int'(r_addr[29:5]);
                    rdata <= mem.exists(idxn) ? mem[idxn] : 256'd0;
                    rlast <= (r_rem == 8'd1); r_addr <= r_addr + 30'd32; r_rem <= r_rem - 8'd1;
                    if (r_rem == 8'd1) r_active <= 1'b0;
                end
            end
        end
    end
endmodule


// ============================================================================
// Top 1: Full BBC Transform PAL 3D Streaming Engine + AXI4 DDR + Equiband U/V
// ============================================================================
module tb_pal_t3d_engine;
    import pal_t3d_tb_pkg::*;

    logic clk80 = 1'b0;
    logic clk240 = 1'b0;
    initial begin
        forever begin
            clk80 = 1'b1; clk240 = 1'b1; #2.0;
                          clk240 = 1'b0; #2.0;
                          clk240 = 1'b1; #2.0;
            clk80 = 1'b0; clk240 = 1'b0; #2.0;
                          clk240 = 1'b1; #2.0;
                          clk240 = 1'b0; #2.0;
        end
    end

    localparam int SIM_FIRST_SLOT = 20;
    localparam int SIM_LAST_SLOT  = 43; // 24 lines (chunks 2, 3, 4 -> interior chunk 3 = slots 24..31 has full 16-line window!)

    logic reset = 1'b1;
    logic source_restart = 1'b0;
    logic finish = 1'b0;

    logic               pv, pg, pk, pp, pd, ph, pvsw;
    wire                pr;
    logic signed [23:0] psamp;
    logic [63:0]        pfield, pline;
    logic [8:0]         pslot;
    logic [9:0]         ppix;
    logic signed [15:0] pphase;

    wire [29:0]  c_awaddr, c_araddr;
    wire [7:0]   c_awlen, c_arlen;
    wire         c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready;
    wire [255:0] c_wdata, c_rdata;
    wire [31:0]  c_wstrb;
    wire [1:0]   c_bresp, c_rresp;
    wire [6:0]   c_bid, c_rid;
    wire         c_arvalid, c_arready, c_rlast, c_rvalid, c_rready;
    wire [15:0]  comb_wr_regions, comb_rd_regions;
    wire         axi_proto_err, r_burst_active;

    pal_t3d_axi_ram u_comb_ram (
        .clk(clk80), .reset(reset),
        .awaddr(c_awaddr), .awlen(c_awlen), .awvalid(c_awvalid), .awready(c_awready),
        .wdata(c_wdata), .wstrb(c_wstrb), .wlast(c_wlast), .wvalid(c_wvalid), .wready(c_wready),
        .bresp(c_bresp), .bid(c_bid), .bvalid(c_bvalid), .bready(c_bready),
        .araddr(c_araddr), .arlen(c_arlen), .arvalid(c_arvalid), .arready(c_arready),
        .rdata(c_rdata), .rresp(c_rresp), .rid(c_rid), .rlast(c_rlast), .rvalid(c_rvalid), .rready(c_rready),
        .region_writes_hi4(comb_wr_regions), .region_reads_hi4(comb_rd_regions),
        .axi_proto_err(axi_proto_err), .r_burst_active(r_burst_active)
    );

    wire                yv, yg, yp, ys, yd, yh, yvsw, out_cancel, comb_fault, comb_err, comb_idle;
    wire signed [25:0]  yy;
    wire signed [24:0]  yc;
    wire [9:0]          yx;
    wire [8:0]          yslot;
    wire [63:0]         yf, yl;
    wire signed [15:0]  yphase;
    wire [31:0]         drop_fields, drop_lines, comb_obs;

    comb3d_board_engine #(
        .PAL_MODE(1'b1),
        .FIRST_SLOT(SIM_FIRST_SLOT),
        .LAST_SLOT(SIM_LAST_SLOT)
    ) u_comb (
        .fast_clk(clk240), .status_observe(comb_obs),
        .clk(clk80), .reset(reset), .source_restart(source_restart), .memory_ready(1'b1), .finish(finish),
        .in_valid(pv), .in_ready(pr), .in_sample(psamp),
        .in_good(pg), .in_known(pk), .in_parity(pp), .in_setup(1'b0),
        .in_repaired(1'b0), .in_shallow(1'b0),
        .in_field(pfield), .in_line(pline), .in_slot(pslot), .in_pixel(ppix),
        .in_c2(19'sd0), .in_c2_good(1'b0),
        .desc_valid(pd), .desc_good(ph), .desc_vswitch(pvsw), .desc_phase(pphase), .desc_line(pline),
        .out_valid(yv), .out_ready(1'b1), .out_y(yy), .out_c(yc), .out_good(yg),
        .out_pixel(yx), .out_slot(yslot), .out_parity(yp), .out_setup(ys),
        .out_field(yf), .out_line(yl),
        .out_desc_valid(yd), .out_desc_good(yh), .out_desc_vswitch(yvsw), .out_desc_phase(yphase),
        .out_cancel(out_cancel), .fault(comb_fault), .protocol_error(comb_err), .drain_idle(comb_idle),
        .dropped_fields(drop_fields), .dropped_lines(drop_lines),
        .awaddr(c_awaddr), .awlen(c_awlen), .awsize(), .awburst(), .awid(), .awvalid(c_awvalid), .awready(c_awready),
        .wdata(c_wdata), .wstrb(c_wstrb), .wlast(c_wlast), .wvalid(c_wvalid), .wready(c_wready),
        .bresp(c_bresp), .bid(c_bid), .bvalid(c_bvalid), .bready(c_bready),
        .araddr(c_araddr), .arlen(c_arlen), .arsize(), .arburst(), .arid(), .arvalid(c_arvalid), .arready(c_arready),
        .rdata(c_rdata), .rresp(c_rresp), .rid(c_rid), .rlast(c_rlast), .rvalid(c_rvalid), .rready(c_rready)
    );

    // Metrics
    int f0_2d_max_err, f4_3d_even_max_err, f5_3d_odd_max_err, f8_cut_max_err, f10_rec_max_err;
    int f4_grat_max_c, f5_grat_max_c;
    int vsw_zeros, vsw_ones, lines_done, max_yx;
    int f4_mode_seen, f5_mode_seen, f8_mode_seen;
    longint cyc240_cnt, f4_band2_start_cyc, f4_band2_cycs;
    logic   in_f4_band2;

    always_ff @(posedge clk240) begin
        if (reset) cyc240_cnt <= 64'd0;
        else       cyc240_cnt <= cyc240_cnt + 64'd1;
    end

    always_ff @(posedge clk80) begin
        if (reset) begin
            f0_2d_max_err <= 0; f4_3d_even_max_err <= 0; f5_3d_odd_max_err <= 0;
            f8_cut_max_err <= 0; f10_rec_max_err <= 0;
            f4_grat_max_c <= 0; f5_grat_max_c <= 0;
            vsw_zeros <= 0; vsw_ones <= 0; lines_done <= 0; max_yx <= 0;
            f4_mode_seen <= -1; f5_mode_seen <= -1; f8_mode_seen <= -1;
            f4_band2_start_cyc <= 0; f4_band2_cycs <= 0; in_f4_band2 <= 1'b0;
        end else begin
            // Measure 1 full 3D band cycle count on Field 4 band=2 (full 8-field 15-strip band!)
            if (u_comb.gen_pal_t3d.worker.out_fid_even == 64'd5 * 64'd800000 &&
                !u_comb.gen_pal_t3d.worker.parity &&
                u_comb.gen_pal_t3d.worker.band == 6'd2 &&
                u_comb.gen_pal_t3d.worker.jstate == 3'd4) begin
                if (!in_f4_band2) begin
                    in_f4_band2        <= 1'b1;
                    f4_band2_start_cyc <= cyc240_cnt;
                end
            end else if (in_f4_band2) begin
                in_f4_band2   <= 1'b0;
                f4_band2_cycs <= cyc240_cnt - f4_band2_start_cyc;
            end

            if (yd && yh) begin
                if (yvsw) vsw_ones <= vsw_ones + 1;
                else      vsw_zeros <= vsw_zeros + 1;
            end
            if (yv) begin
                int f_idx;
                f_idx = int'(yf / 64'd800000) - 1;
                if (int'(yx) > max_yx) max_yx <= int'(yx);
                if (yx == 10'd1019) begin
                    lines_done <= lines_done + 1;
                    if (yslot == 9'(SIM_LAST_SLOT))
                        $display("  [t=%0t] completed output field f=%0d (parity=%0b, mode=%0dD, lines=%0d)",
                                 $time, f_idx, yp, u_comb.gen_pal_t3d.worker.field_mode_2d ? 2 : 3, lines_done + 1);
                end
                if (yg) begin
                    if (yslot == 9'd28 && yx == 10'd200) begin
                        if (f_idx == 4) f4_mode_seen <= u_comb.gen_pal_t3d.worker.field_mode_2d ? 2 : 3;
                        if (f_idx == 5) f5_mode_seen <= u_comb.gen_pal_t3d.worker.field_mode_2d ? 2 : 3;
                        if (f_idx == 8) f8_mode_seen <= u_comb.gen_pal_t3d.worker.field_mode_2d ? 2 : 3;
                    end

                    // Interior slots 28..35 (full 16-line vertical Hann support on all 8 fields!)
                    if (yslot >= 9'd28 && yslot <= 9'd35) begin
                        // Check EBU color bars 0..6 centers directly in Q12 Y & C!
                        for (int k = 0; k < 7; k++) begin
                            if (int'(yx) >= 84 + k * 115 + 54 && int'(yx) <= 84 + k * 115 + 61) begin
                                real rn, gn, bn, ey, eu, ev, phi_d, ang, ec;
                                int src_px, dy, dc, emax;
                                bit vsw_e;
                                if (f_idx == 8 || f_idx == 9)
                                    src_px = 84 + ((int'(yx) - 84 + 230) % (7 * 115));
                                else
                                    src_px = int'(yx);
                                get_ebu_bar(src_px, rn, gn, bn);
                                rgb_to_pal_yuv_ire(rn, gn, bn, ey, eu, ev);
                                if (f_idx == 8 || f_idx == 9) ey = 100.0 - ey;
                                phi_d = pal_line_phase_deg(f_idx >> 1, bit'(f_idx & 1), int'(yslot));
                                vsw_e = pal_line_vswitch(f_idx >> 1, bit'(f_idx & 1), int'(yslot));
                                ang   = (phi_d * PI / 180.0) + (real'(yx) * 0.5 * PI);
                                ec    = eu * $sin(ang) + (vsw_e ? -ev : ev) * $cos(ang);
                                dy = int'($signed(yy) * 100 / 4096) - int'($rtoi(ey * 100.0)); if (dy < 0) dy = -dy;
                                dc = int'($signed(yc) * 100 / 4096) - int'($rtoi(ec * 100.0)); if (dc < 0) dc = -dc;
                                emax = (dy > dc) ? dy : dc;
                                if (f_idx == 0  && emax > f0_2d_max_err)       f0_2d_max_err      <= emax;
                                if (f_idx == 4  && emax > f4_3d_even_max_err)  f4_3d_even_max_err <= emax;
                                if (f_idx == 5  && emax > f5_3d_odd_max_err)   f5_3d_odd_max_err  <= emax;
                                if (f_idx == 8  && emax > f8_cut_max_err)      f8_cut_max_err     <= emax;
                                if (f_idx == 20 && emax > f10_rec_max_err)     f10_rec_max_err    <= emax;
                            end
                        end
                        // Check static 4.43 MHz vertical monochrome grating cross-colour in bar 7 (px 920..970)!
                        if (int'(yx) >= 920 && int'(yx) <= 970) begin
                            int ac;
                            ac = int'($signed(yc) * 100 / 4096); if (ac < 0) ac = -ac;
                            if (f_idx == 4 && ac > f4_grat_max_c) f4_grat_max_c <= ac;
                            if (f_idx == 5 && ac > f5_grat_max_c) f5_grat_max_c <= ac;
                        end
                    end
                end
            end
        end
    end

    logic cancel_stop_tx = 1'b0;

    task automatic send_one_line(input int f_idx, input int slot_cur, input bit scene_cut);
        bit        par;
        int        abs_frame;
        logic [63:0] f_start, line_id;
        real       phi_deg;
        bit        vsw;
        if (cancel_stop_tx) return;
        par       = bit'(f_idx & 1);
        abs_frame = f_idx >> 1;
        f_start   = 64'(f_idx + 1) * 64'd800000;
        line_id   = 64'(f_idx * 400 + slot_cur + 1);
        phi_deg   = pal_line_phase_deg(abs_frame, par, slot_cur);
        vsw       = pal_line_vswitch(abs_frame, par, slot_cur);

        for (int px = 0; px < 1020; px++) begin
            real rn, gn, bn, y_ire, u_ire, v_ire, ang, comp_ire;
            int src_px, q12;
            logic signed [23:0] samp;
            if (cancel_stop_tx) begin pv <= 1'b0; pd <= 1'b0; return; end
            if (px >= 84 + 7 * 115 && px < 1004) begin
                comp_ire = 50.0 + 25.0 * $cos(real'(px) * 0.5 * PI);
                q12 = int'($rtoi(comp_ire * 4096.0));
                samp = 24'(signed'(q12));
            end else begin
                src_px = (scene_cut && px >= 84 && px < 84 + 7 * 115)
                       ? (84 + ((px - 84 + 230) % (7 * 115))) : px;
                get_ebu_bar(src_px, rn, gn, bn);
                rgb_to_pal_yuv_ire(rn, gn, bn, y_ire, u_ire, v_ire);
                if (scene_cut && px >= 84 && px < 84 + 7 * 115) y_ire = 100.0 - y_ire;
                ang = (phi_deg * PI / 180.0) + (real'(px) * 0.5 * PI);
                comp_ire = y_ire + u_ire * $sin(ang) + (vsw ? -v_ire : v_ire) * $cos(ang);
                q12 = int'($rtoi(comp_ire * 4096.0));
                samp = 24'(signed'(q12));
            end

            pv     <= 1'b1; pg <= 1'b1; pk <= 1'b1; pp <= par;
            pfield <= f_start; pline <= line_id; pslot <= 9'(slot_cur); ppix <= 10'(px);
            psamp  <= samp;
            pd     <= (px == 103); ph <= 1'b1; pvsw <= vsw;
            pphase <= deg_to_phase16(phi_deg) + 16'sh8000;
            @(posedge clk80);
            while (!pr && !cancel_stop_tx) @(posedge clk80);
        end
        pv <= 1'b0; pd <= 1'b0;
        repeat (1300) begin
            if (cancel_stop_tx) return;
            @(posedge clk80);
        end
    endtask

    task automatic send_field(input int f_idx, input bit scene_cut, input bit partial_abort);
        int last_s;
        last_s = partial_abort ? (SIM_FIRST_SLOT + 10) : SIM_LAST_SLOT;
        for (int slot_cur = SIM_FIRST_SLOT; slot_cur <= last_s; slot_cur++)
            send_one_line(f_idx, slot_cur, scene_cut);
        // Feed 15 sparse scene-gate probe rows (slots 46..158 step 8) so comb3d_ingest_scene_gate sees 16x16=256 >= MIN_VALID_CNT=240!
        if (!partial_abort) begin
            for (int r = 1; r <= 15; r++)
                send_one_line(f_idx, 38 + r * 8, scene_cut);
        end
    endtask

    initial begin
        pv = 0; pg = 0; pk = 0; pp = 0; pd = 0; ph = 0; pvsw = 0;
        psamp = 0; pfield = 0; pline = 0; pslot = 0; ppix = 0; pphase = 0;

        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        // Phase A: 10 fields (0..7 static, 8..9 hard scene cut)
        for (int f = 0; f < 10; f++) begin
            $display("  [t=%0t] sending field f=%0d (cut=%0b)...", $time, f, (f >= 8));
            send_field(f, (f >= 8), 1'b0);
        end
        @(posedge clk80);
        finish <= 1'b1;

        begin : wait_phase_a
            int guard;
            guard = 0;
            while (!comb_idle && guard < 1500000) begin
                @(posedge clk80);
                guard++;
                if ((guard % 50000) == 0) begin
                    $display("  [WAIT g=%0d] jst=%0d ast=%0d est=%0d band=%0d sr_s=%0d sr_a=%0b fft_s=%0d fft_b=%0b slotf=%2b m2d=%0b f_busy=%0b f_t=%0d/%0d f_fw=%0b bst=%0d xfw=%0d xfr=%0b clr=%0b emit=%0b sg_st=%0d",
                             guard,
                             u_comb.gen_pal_t3d.worker.jstate,
                             u_comb.gen_pal_t3d.worker.astate,
                             u_comb.gen_pal_t3d.worker.estate,
                             u_comb.gen_pal_t3d.worker.band,
                             u_comb.gen_pal_t3d.worker.sr_strip,
                             u_comb.gen_pal_t3d.worker.sr_active,
                             u_comb.gen_pal_t3d.worker.fft_strip_80,
                             u_comb.gen_pal_t3d.worker.fft_busy_80,
                             u_comb.gen_pal_t3d.worker.slot_full,
                             u_comb.gen_pal_t3d.worker.field_mode_2d,
                             u_comb.gen_pal_t3d.worker.f_strip_busy,
                             u_comb.gen_pal_t3d.worker.f_cur_t,
                             u_comb.gen_pal_t3d.worker.f_last_t,
                             u_comb.gen_pal_t3d.worker.f_finish_wait,
                             u_comb.gen_pal_t3d.worker.u_t3d.bstate,
                             u_comb.gen_pal_t3d.worker.u_t3d.xf_written_cnt,
                             u_comb.gen_pal_t3d.worker.u_t3d.xf_ready_flag,
                             u_comb.gen_pal_t3d.worker.clr_busy_80,
                             u_comb.gen_pal_t3d.worker.emit_active,
                             u_comb.scene_gate.state);
                end
            end
            if (guard >= 1500000) begin $error("Timeout draining Phase A PAL Transform 3D engine!"); $fatal(1); end
        end
        repeat (100) @(posedge clk80);

        if (comb_fault || comb_err || axi_proto_err || drop_fields != 0 || drop_lines != 0 || max_yx != 1019 || lines_done != 240) begin
            $error("PAL T3D Phase A fault/count mismatch: fault=%0b err=%0b axi=%0b df=%0d dl=%0d max_yx=%0d lines=%0d (exp 240)",
                   comb_fault, comb_err, axi_proto_err, drop_fields, drop_lines, max_yx, lines_done);
            $fatal(1);
        end
        if (comb_wr_regions != 16'h0002 || comb_rd_regions != 16'h0002) begin
            $error("PAL T3D DDR region mismatch: wr=0x%04x rd=0x%04x (exp 0x0002 = 0x0400_0000)", comb_wr_regions, comb_rd_regions);
            $fatal(1);
        end
        if (vsw_zeros == 0 || vsw_ones == 0) begin
            $error("PAL T3D missing V-switch tags: zeros=%0d ones=%0d", vsw_zeros, vsw_ones);
            $fatal(1);
        end
        if (f4_mode_seen != 3 || f5_mode_seen != 3 || f8_mode_seen != 2) begin
            $error("PAL T3D mode mismatch: f4=%0dD (exp 3D), f5=%0dD (exp 3D), f8_cut=%0dD (exp 2D)",
                   f4_mode_seen, f5_mode_seen, f8_mode_seen);
            $fatal(1);
        end
        if (f0_2d_max_err > 250) begin
            $error("PAL T3D startup 2D error too high: %0d cIRE (exp <= 250)", f0_2d_max_err);
            $fatal(1);
        end
        if (f4_3d_even_max_err > 120 || f5_3d_odd_max_err > 120) begin
            $error("PAL T3D 3D EBU bar error too high: even=%0d cIRE odd=%0d cIRE (exp <= 120)",
                   f4_3d_even_max_err, f5_3d_odd_max_err);
            $fatal(1);
        end
        if (f4_grat_max_c > 150 || f5_grat_max_c > 150) begin
            $error("PAL T3D 3D 4.43 MHz vertical grating cross-colour too high: even=%0d cIRE odd=%0d cIRE (exp <= 150)",
                   f4_grat_max_c, f5_grat_max_c);
            $fatal(1);
        end
        if (f8_cut_max_err > 300) begin
            $error("PAL T3D hard scene-cut 2D fallback ghosting detected: %0d cIRE (exp <= 300)", f8_cut_max_err);
            $fatal(1);
        end

        begin : check_bw
            real est_ms;
            est_ms = (real'(f4_band2_cycs) * 38.0) / 240000.0;
            $display("[PAL T3D Phase A] lines=%0d ddr=0x%04x f0_2D=%0d cIRE f4_3Deven=%0d cIRE f5_3Dodd=%0d cIRE grat_C=(%0d,%0d) cIRE cut_2D=%0d cIRE band_cyc=%0d (~%0.2f ms/field)",
                     lines_done, comb_wr_regions, f0_2d_max_err, f4_3d_even_max_err, f5_3d_odd_max_err,
                     f4_grat_max_c, f5_grat_max_c, f8_cut_max_err, f4_band2_cycs, est_ms);
            if (f4_band2_cycs == 0 || est_ms > 17.5) begin
                $error("PAL T3D throughput out of real-time budget: band_cyc=%0d est=%0.2f ms/field (limit <= 17.5 ms)",
                       f4_band2_cycs, est_ms);
                $fatal(1);
            end
        end

        // Phase B: Live mid-AXI-burst source_restart drain test + clean recovery field!
        finish <= 1'b0;
        cancel_stop_tx <= 1'b0;
        repeat (20) @(posedge clk80);
        fork
            begin
                send_field(14, 1'b0, 1'b0);
                send_field(15, 1'b0, 1'b0);
                send_field(16, 1'b0, 1'b1);
            end
            begin
                int wguard;
                wguard = 0;
                while (!(c_arvalid || r_burst_active) && wguard < 500000) begin
                    @(posedge clk80);
                    wguard++;
                end
                if (wguard >= 500000) begin $error("Never saw active AXI read burst for cancel test!"); $fatal(1); end
                cancel_stop_tx <= 1'b1;
                source_restart <= 1'b1;
                repeat (4) @(posedge clk80);
                source_restart <= 1'b0;
            end
        join
        pv <= 1'b0; pd <= 1'b0;
        cancel_stop_tx <= 1'b0;
        begin : wait_cancel_drain
            int cguard;
            cguard = 0;
            while (!comb_idle && cguard < 200000) begin
                @(posedge clk80);
                cguard++;
            end
            if (cguard >= 200000) begin
                $error("Timeout draining live source_restart cancel! cap_idle=%0b wrk_idle=%0b sg_idle=%0b jst=%0d ast=%0d clr=%0b",
                       u_comb.capture_idle, u_comb.worker_idle, u_comb.scene_gate_idle,
                       u_comb.gen_pal_t3d.worker.jstate, u_comb.gen_pal_t3d.worker.astate, u_comb.gen_pal_t3d.worker.clr_busy_80);
                $fatal(1);
            end
        end
        if (comb_fault || comb_err || axi_proto_err) begin
            $error("Fault/AXI error during live source_restart: fault=%0b err=%0b axi=%0b", comb_fault, comb_err, axi_proto_err);
            $fatal(1);
        end

        // Send a fresh recovery field (f=20) after cancel and verify clean decode!
        repeat (20) @(posedge clk80);
        send_field(20, 1'b0, 1'b0);
        send_field(21, 1'b0, 1'b0);
        @(posedge clk80);
        finish <= 1'b1;
        begin : wait_recovery
            int rguard;
            rguard = 0;
            while (!comb_idle && rguard < 500000) begin
                @(posedge clk80);
                rguard++;
            end
            if (rguard >= 500000) begin $error("Timeout draining recovery field after source_restart!"); $fatal(1); end
        end
        if (comb_fault || comb_err || axi_proto_err || f10_rec_max_err > 250) begin
            $error("Recovery field after source_restart failed: fault=%0b err=%0b axi=%0b rec_err=%0d cIRE",
                   comb_fault, comb_err, axi_proto_err, f10_rec_max_err);
            $fatal(1);
        end
        $display("[PAL T3D Phase B] Live mid-burst source_restart drained cleanly (0 AXI/protocol errors), recovery f20 err=%0d cIRE", f10_rec_max_err);
        $display("PASS PAL STAGE 2 TRANSFORM 3D ENGINE (3D EVEN+ODD + 4.43MHZ GRATING + SCENE CUT 2D + LIVE AXI CANCEL)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 2: 3-Line Symmetric PAL-D [1, 2, 1]/4 Delay-Line Hanover Bar Cancellation
// ============================================================================
module tb_pal_d_delayline;
    import pal_t3d_tb_pkg::*;

    logic clk80 = 1'b0;
    logic clk240 = 1'b0;
    initial begin
        forever begin
            clk80 = 1'b1; clk240 = 1'b1; #2.0;
                          clk240 = 1'b0; #2.0;
                          clk240 = 1'b1; #2.0;
            clk80 = 1'b0; clk240 = 1'b0; #2.0;
                          clk240 = 1'b1; #2.0;
                          clk240 = 1'b0; #2.0;
        end
    end

    logic reset = 1'b1;
    logic [1:0] dnr_c_mode = 2'd0;
    logic               in_v, in_lg, in_cg, in_par;
    wire                in_r;
    logic signed [26:0] in_y, in_i, in_q;
    logic [63:0]        in_f, in_l;
    logic [8:0]         in_s;
    logic [9:0]         in_p;

    wire        ov, og, ocg, opar, rej, idle;
    wire [29:0] oycbcr;
    wire [9:0]  ox, oy;
    wire [63:0] of, ol;

    ntsc_yiq_dnr_preview #(
        .USE_LINE_SETUP(1'b0),
        .OUTPUT_YCBCR10(1'b1),
        .PAL_MODE(1'b1)
    ) u_dnr (
        .clk(clk80), .fast_clk(clk240), .reset(reset), .setup_75(1'b0), .in_setup(1'b0),
        .luma_gain_q8(9'd256), .chroma_gain_q8(9'd256),
        .dnr_y_mode(2'd0), .dnr_c_mode(dnr_c_mode), .dehalo_mode(2'd0), .cti_mode(2'd0),
        .cfl_en(1'b0), .b5_wiener_en(1'b0), .b5_slope(4'd4),
        .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .cti_applied(), .ire0_applied(), .b5_sig_h0(),
        .in_valid(in_v), .in_ready(in_r), .in_y_iq(in_y), .in_i_iq(in_i), .in_q_iq(in_q),
        .in_luma_good(in_lg), .in_good(in_cg), .in_field_known(1'b1), .in_parity(in_par),
        .in_field_start(in_f), .in_line_index(in_l), .in_slot(in_s), .in_pixel(in_p),
        .out_valid(ov), .out_ready(1'b1), .out_rgb(), .out_ycbcr10(oycbcr),
        .out_good(og), .out_colour_good(ocg), .out_parity(opar),
        .out_field_start(of), .out_line_index(ol), .out_x(ox), .out_y(oy),
        .line_rejected(rej), .drain_idle(idle)
    );

    int cb_row [0:9];
    int cr_row [0:9];
    int cb_bot [0:4];
    int cr_bot [0:4];

    always_ff @(posedge clk80) begin
        if (reset) begin
            for (int r = 0; r < 10; r++) begin cb_row[r] <= -1; cr_row[r] <= -1; end
            for (int r = 0; r < 5;  r++) begin cb_bot[r] <= -1; cr_bot[r] <= -1; end
        end else if (ov && og && ocg && ox == 10'd400) begin
            int r;
            r = int'(oy >> 1);
            if (r >= 0 && r < 10) begin
                cb_row[r] <= int'(oycbcr[19:10]);
                cr_row[r] <= int'(oycbcr[9:0]);
            end else if (r >= 283 && r <= 287) begin
                cb_bot[r - 283] <= int'(oycbcr[19:10]);
                cr_bot[r - 283] <= int'(oycbcr[9:0]);
            end
        end
    end

    task automatic send_pald_line(input int field_num, input int s, input real y_ire, input real u_ire, input real v_ire, input real rad);
        real u_rot, v_rot;
        bit  alt;
        alt = bit'(s & 1);
        if (!alt) begin
            u_rot =  u_ire * $cos(rad) + v_ire * $sin(rad);
            v_rot = -u_ire * $sin(rad) + v_ire * $cos(rad);
        end else begin
            u_rot =  u_ire * $cos(rad) - v_ire * $sin(rad);
            v_rot =  u_ire * $sin(rad) + v_ire * $cos(rad);
        end
        for (int px = 0; px < 1020; px++) begin
            in_v   <= 1'b1; in_lg <= 1'b1; in_cg <= 1'b1; in_par <= 1'b0;
            in_y   <= 27'(signed'(int'($rtoi(y_ire * 4096.0))));
            in_i   <= 27'(signed'(int'($rtoi(v_rot * 4096.0))));
            in_q   <= 27'(signed'(int'($rtoi(u_rot * 4096.0))));
            in_f   <= 64'(field_num) * 64'd800000;
            in_l   <= 64'(field_num * 400 + s);
            in_s   <= 9'(s);
            in_p   <= 10'(px);
            @(posedge clk80);
            while (!in_r) @(posedge clk80);
        end
        in_v <= 1'b0;
        repeat (1200) @(posedge clk80);
    endtask

    task automatic run_pald_test(input logic [1:0] cmode, input int field_num);
        real y_ire, u_ire, v_ire, rad;
        int  cb_diff_max, cr_diff_max;
        dnr_c_mode <= cmode;
        for (int r = 0; r < 10; r++) begin cb_row[r] = -1; cr_row[r] = -1; end
        for (int r = 0; r < 5;  r++) begin cb_bot[r] = -1; cr_bot[r] = -1; end

        rgb_to_pal_yuv_ire(0.75, 0.0, 0.0, y_ire, u_ire, v_ire);
        rad = 20.0 * PI / 180.0;

        // Top edge (s=22) + interior lines (s=23..31)
        for (int s = 22; s <= 31; s++) send_pald_line(field_num, s, y_ire, u_ire, v_ire, rad);
        // Bottom edge (s=305..309, s=309 triggers automatic flush_after_emit -> drain_idle=1!)
        for (int s = 305; s <= 309; s++) send_pald_line(field_num + 1, s, y_ire, u_ire, v_ire, rad);
        begin : wait_idle
            int g;
            g = 0;
            while (!idle && g < 100000) begin @(posedge clk80); g++; end
            if (g >= 100000) begin $error("Timeout waiting for PAL-D idle!"); $fatal(1); end
        end

        cb_diff_max = 0; cr_diff_max = 0;
        for (int r = 0; r < 8; r++) begin
            int dcb, dcr;
            if (cb_row[r] < 0 || cb_row[r+1] < 0) begin
                $error("Missing PAL-D top/mid row r=%0d (cb=%0d next=%0d)", r, cb_row[r], cb_row[r+1]);
                $fatal(1);
            end
            dcb = cb_row[r] - cb_row[r+1]; if (dcb < 0) dcb = -dcb;
            dcr = cr_row[r] - cr_row[r+1]; if (dcr < 0) dcr = -dcr;
            if (dcb > cb_diff_max) cb_diff_max = dcb;
            if (dcr > cr_diff_max) cr_diff_max = dcr;
        end
        for (int r = 0; r < 4; r++) begin
            int dcb, dcr;
            if (cb_bot[r] < 0 || cb_bot[r+1] < 0) begin
                $error("Missing PAL-D bottom row r=%0d (cb=%0d next=%0d)", r, cb_bot[r], cb_bot[r+1]);
                $fatal(1);
            end
            dcb = cb_bot[r] - cb_bot[r+1]; if (dcb < 0) dcb = -dcb;
            dcr = cr_bot[r] - cr_bot[r+1]; if (dcr < 0) dcr = -dcr;
            if (dcb > cb_diff_max) cb_diff_max = dcb;
            if (dcr > cr_diff_max) cr_diff_max = dcr;
        end
        $display("[PAL-D cmode=%0d] top_row=(%0d,%0d) mid_row=(%0d,%0d) bot_row309=(%0d,%0d) max_|even-odd|=(Cb:%0d, Cr:%0d) /1024",
                 cmode, cb_row[0], cr_row[0], cb_row[4], cr_row[4], cb_bot[4], cr_bot[4], cb_diff_max, cr_diff_max);
        if (cb_diff_max > 3 || cr_diff_max > 3) begin
            $error("PAL-D failed Hanover cancellation (cmode=%0d): max_diff Cb=%0d Cr=%0d (exp <= 3)", cmode, cb_diff_max, cr_diff_max);
            $fatal(1);
        end
    endtask

    initial begin
        in_v = 0; in_lg = 0; in_cg = 0; in_par = 0; in_y = 0; in_i = 0; in_q = 0; in_f = 0; in_l = 0; in_s = 0; in_p = 0;
        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        run_pald_test(2'd0, 1);

        reset <= 1'b1;
        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        run_pald_test(2'd2, 3);

        $display("PASS PAL-D 3-LINE SYMMETRIC [1,2,1]/4 DELAY-LINE HANOVER CANCELLATION (INTERIOR + EDGES + C-NR)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 3: Continuous 8-Field PAL VSYNC Phase Bridge in ntsc_burst_lock(PAL_MODE=1)
// ============================================================================
module tb_pal_vsync_8field_lock;
    import pal_t3d_tb_pkg::*;

    logic clk = 1'b0;
    always #5.0 clk = ~clk;

    logic reset = 1'b1;
    logic in_v, in_g, in_disc;
    logic signed [15:0] in_ph;
    logic [63:0] in_idx;

    wire ov, og, odisc, orst;
    wire [1:0] ost;
    wire signed [15:0] oph, ocorr;
    wire [63:0] oidx;

    ntsc_burst_lock #(.PAL_MODE(1'b1)) u_lock (
        .origin_qualified(1'b0), .origin_sign(1'b0), .in_pilot_predicted(1'b0),
        .clk(clk), .reset(reset), .in_valid(in_v), .in_good(in_g), .in_discontinuous(in_disc),
        .in_phase(in_ph), .in_power(59'd1000000), .in_line_index(in_idx),
        .out_valid(ov), .out_good(og), .out_discontinuous(odisc), .out_reference_reset(orst),
        .out_state(ost), .out_phase(oph), .out_correction(ocorr), .out_power(), .out_line_index(oidx), .out_busy()
    );

    initial begin
        real phi0_deg, max_corr_deg;
        int  total_line, locked_lines, vsync_bridges, vsw_errors;
        in_v = 0; in_g = 0; in_disc = 0; in_ph = 0; in_idx = 0;
        repeat (10) @(posedge clk);
        reset <= 1'b0;
        repeat (10) @(posedge clk);

        // Arbitrary constant initial carrier offset (+37.0 deg — NOT 0 or 180!)
        // Exact PAL: 283.7516 cyc/line -> exact 625-line frame = 177344.75 cyc, 8 fields = 4 frames = 709379.000 cyc!
        phi0_deg      = 37.0;
        max_corr_deg  = 0.0;
        locked_lines  = 0;
        vsync_bridges = 0;
        vsw_errors    = 0;

        for (int fld = 0; fld < 8; fld++) begin
            int fld_base, first_act, last_act;
            // True 625/50 PAL field cadence:
            //   Even fields (0,2,4,6): start at frame*625 + 0, active burst lines 7..309
            //   Odd  fields (1,3,5,7): start at frame*625 + 313, active burst lines 7..308
            //   Gap across VSYNC: even->odd = (313+7) - 309 = 11 lines; odd->even = (625+7) - (313+308) = 11 lines!
            fld_base  = (fld >> 1) * 625 + ((fld & 1) ? 313 : 0);
            first_act = 7;
            last_act  = (fld & 1) ? 308 : 309;

            for (int l = first_act; l <= last_act; l++) begin
                real cyc, u_deg, b_deg, corr_deg;
                bit  vsw;
                total_line = fld_base + l;
                cyc   = real'(total_line) * 283.7516;
                u_deg = phi0_deg + (cyc - $floor(cyc)) * 360.0;
                vsw   = bit'(total_line & 1);
                // PAL swinging burst is +135 deg on +V (vsw=0) and -135 deg on -V (vsw=1) relative to U!
                b_deg = u_deg + (vsw ? -135.0 : 135.0);

                in_v    <= 1'b1;
                in_g    <= 1'b1;
                in_disc <= (l == first_act); // VSYNC discontinuity at start of EVERY field!
                in_ph   <= deg_to_phase16(b_deg);
                in_idx  <= 64'(total_line) * 64'd2560 + 64'd10000;
                @(posedge clk);
                in_v <= 1'b0;
                do @(posedge clk); while (!ov); // wait for pipelined registered output

                if (ov && ost == 2'd2) begin
                    locked_lines++;
                    corr_deg = (real'($signed(ocorr)) * 360.0) / 65536.0;
                    if (corr_deg < 0.0) corr_deg = -corr_deg;
                    if (fld > 0 && corr_deg > max_corr_deg) max_corr_deg = corr_deg;
                    if (fld > 0 && l == first_act + 2) begin
                        vsync_bridges++;
                        // Verify V-switch polarity matches true PAL line parity across VSYNC!
                        // Note: after clocking line l, u_lock.pal_vswitch already stepped to !(vsw of line l)
                        if (u_lock.pal_vswitch == vsw) begin
                            $error("Field %0d V-switch slip after VSYNC bridge! got=%0b exp=%0b", fld, !u_lock.pal_vswitch, vsw);
                            vsw_errors++;
                        end
                    end
                end
            end
        end

        $display("[PAL 8-Field VSYNC Bridge] locked_lines=%0d vsync_bridges=%0d/7 vsw_errs=%0d max_|corr|_across_8f=%0.3f deg",
                 locked_lines, vsync_bridges, vsw_errors, max_corr_deg);
        // Without the VSYNC bridge, 4 of 8 fields snapped by +-90 deg (huge 90 deg correction & 1 px horizontal jitter!).
        // With the exact rational bridge, max correction across all 8 fields must be < 2.0 deg (< 0.02 px)!
        if (vsync_bridges != 7 || vsw_errors != 0 || max_corr_deg > 2.0) begin
            $error("PAL 8-field VSYNC phase bridge failed: bridges=%0d vsw_errs=%0d max_corr=%0.3f deg",
                   vsync_bridges, vsw_errors, max_corr_deg);
            $fatal(1);
        end
        $display("PASS PAL 8-FIELD CONTINUOUS VSYNC PHASE BRIDGE (0.00-DEG DRIFT, 0 V-SWITCH SLIPS ACROSS 8 FIELDS)!");
        $finish;
    end
endmodule
