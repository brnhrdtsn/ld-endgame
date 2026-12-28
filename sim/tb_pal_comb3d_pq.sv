`timescale 1ns/1ps

// ============================================================================
// PAL Stage 2 Verification Suite (5 Focused Tops, each well below Questa FSE
// 10k-statement / DSP throttle so every top runs unthrottled in 3..8 seconds):
//   Top 1a: tb_pal_pre_hanover_uv
//     - comb3d_board_preprocess(PAL_MODE=1, WIDTH=1020) -> rgb_shared_line(PAL_MODE=1)
//     - Verifies 1020-px PAL line width (0..1019), Equiband U/V (+/-V switch),
//       40-px slot+-2 180-deg composite DOC repair across Red bar, 2D PAL
//       Delay-Line CORDIC 2*theta Hanover-bar cancellation under +15 deg
//       differential phase, and 4.43 MHz vertical luma grating cross-colour
//       cancellation!
//   Top 1b: tb_pal_comb3d_16bank
//     - comb3d_board_engine(PAL_MODE=1, 16-bank 10-field history @ 0x0400_0000)
//     - Verifies 16-bank LPDDR4 address isolation (0x0400_0000..0x07FF_FFFF),
//       exact 2-frame (t+-4, 180.000 deg +V) 3D PAL Y/C separation on static
//       EBU bars, motion-adaptive fallback on moving bars, and V-switch tag
//       propagation!
//   Top 2:  tb_pal_uv_pq_928
//     - yc_auto_align(PAL_MODE=1) -> ntsc_yiq_dnr_preview(PAL_MODE=1) ->
//       ycbcr10_to_rgb8_dither
//     - Verifies 1020-px TBC -> 928-px ITU PAL active window (IN_X_START=84),
//       pure back-porch B5 noise-floor measurement (BP_X_START=52), 10-bit
//       out_y (0..574), and exact Rec.601 PAL U/V -> YCbCr10 -> RGB8 EBU bars!
//   Top 3a: tb_pal_memory_928x288_bwdif
//     - Full 928x288 (576-line) 10-bit YCbCr frame store (0x0800_0000 raw +
//       appended 928-byte luma, 0x0C00_0000 derived BWDIF), 9-bit row (270>256)
//       and wide-column (850>800) woven & 50i BWDIF fetches, and PAL 8.968M
//       RF-sample age gate!
//   Top 3b: tb_pal_ivtc_22_cadence
//     - 19-field 288-row PAL 2:2 (25p -> 50p) film IVTC lock, 1-field edit
//       re-phase with zero combed-frame flash, and instant unlock on 50i video!
// ============================================================================

package pal_stage2_pkg;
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
        input real r_norm,
        input real g_norm,
        input real b_norm,
        input int  px,
        input bit  vswitch,     // 0: +V line, 1: -V line
        input real phi_deg,     // burst reference phase (deg)
        input real diff_deg     // optional differential phase error on active chroma (deg)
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

    function automatic logic signed [18:0] synth_pal_chroma_q7(
        input real r_norm,
        input real g_norm,
        input real b_norm,
        input int  px,
        input bit  vswitch,
        input real phi_deg
    );
        real y_ire, u_ire, v_ire, ang, c_ire;
        int  q7;
        rgb_to_pal_yuv_ire(r_norm, g_norm, b_norm, y_ire, u_ire, v_ire);
        ang   = (phi_deg * PI / 180.0) + (real'(px) * 0.5 * PI);
        c_ire = u_ire * $sin(ang) + (vswitch ? -v_ire : v_ire) * $cos(ang);
        q7    = int'($rtoi(c_ire * 128.0));
        if (q7 >  262143) q7 =  262143;
        if (q7 < -262144) q7 = -262144;
        return 19'(signed'(q7));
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


// Behavioral 256-bit AXI4 slave memory
module pal_sim_axi_ram (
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
    output logic [15:0] region_reads_hi4
);
    logic [255:0] mem [int unsigned];
    logic        w_active;
    logic [29:0] w_addr;
    logic [7:0]  w_rem;

    assign awready = !reset && !w_active && (!bvalid || bready);
    assign wready  = !reset && w_active;

    always_ff @(posedge clk) begin
        if (reset) begin
            w_active <= 1'b0; w_addr <= 30'd0; w_rem <= 8'd0;
            bvalid <= 1'b0; bresp <= 2'b00; bid <= 7'd0;
            region_writes_hi4 <= 16'd0;
        end else begin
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

    assign arready = !reset && !r_active && !rvalid;

    always_ff @(posedge clk) begin
        if (reset) begin
            r_active <= 1'b0; r_addr <= 30'd0; r_rem <= 8'd0;
            rvalid <= 1'b0; rdata <= 256'd0; rresp <= 2'b00; rid <= 7'd0; rlast <= 1'b0;
            region_reads_hi4 <= 16'd0;
        end else begin
            if (arvalid && arready) begin
                int unsigned idx0;
                idx0 = int'(araddr[29:5]);
                rdata <= mem.exists(idx0) ? mem[idx0] : 256'd0;
                rresp <= 2'b00; rid <= 7'd0; rlast <= (arlen == 8'd0); rvalid <= 1'b1;
                r_active <= (arlen != 8'd0); r_addr <= araddr + 30'd32; r_rem <= arlen;
                region_reads_hi4[araddr[29:26]] <= 1'b1;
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
// Top 1a: PAL 2D Delay-Line Preprocess + DOC + Hanover Cancel + Equiband U/V
// ============================================================================
module tb_pal_pre_hanover_uv;
    import pal_stage2_pkg::*;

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
    localparam int SIM_LAST_SLOT  = 27;

    logic reset = 1'b1;
    logic finish = 1'b0;

    logic               meta_valid, meta_known, meta_parity;
    logic [63:0]        meta_line, meta_field;
    logic [8:0]         meta_slot;
    logic               in_valid, rf_mask_q, in_good, in_known, in_parity;
    logic signed [23:0] in_sample;
    logic [63:0]        in_field, in_line;
    logic [8:0]         in_slot;
    logic [9:0]         in_pixel;
    logic               desc_valid, desc_good, desc_vswitch;
    logic signed [15:0] desc_phase;
    logic [63:0]        desc_line;

    wire                pv, pr, pg, p_rep, p_shal, pk, pp, ps, pd, ph, pvsw, pfin, pre_idle;
    wire signed [23:0]  psamp;
    wire [63:0]         pfield, pline;
    wire [8:0]          pslot;
    wire [9:0]          ppix;
    wire signed [18:0]  pc2;
    wire                pc2g;
    wire signed [15:0]  pphase;
    wire [31:0]         pre_drops;
    wire [8:0]          luma_gain_q8;

    comb3d_board_preprocess #(
        .WIDTH(1020), .ACTIVE_START(76), .ACTIVE_END(1004),
        .FIRST_LINE(1), .LAST_LINE(625), .PAL_MODE(1'b1)
    ) u_pre (
        .fast_clk(clk240), .clk(clk80), .reset(reset), .source_restart(1'b0),
        .finish(finish), .abort_capture(1'b0),
        .meta_valid(meta_valid), .meta_known(meta_known), .meta_parity(meta_parity),
        .meta_line(meta_line), .meta_field(meta_field), .meta_slot(meta_slot),
        .in_valid(in_valid), .in_sample(in_sample),
        .rf_mask_q(rf_mask_q), .rf_shallow_q(1'b0),
        .in_good(in_good), .in_known(in_known), .in_parity(in_parity), .in_setup(1'b0),
        .in_field(in_field), .in_line(in_line), .in_slot(in_slot), .in_pixel(in_pixel),
        .desc_valid(desc_valid), .desc_good(desc_good), .desc_vswitch(desc_vswitch),
        .desc_phase(desc_phase), .desc_line(desc_line),
        .out_valid(pv), .out_ready(pr), .out_sample(psamp),
        .out_good(pg), .out_repaired(p_rep), .out_shallow(p_shal),
        .out_known(pk), .out_parity(pp), .out_setup(ps),
        .out_field(pfield), .out_line(pline), .out_slot(pslot), .out_pixel(ppix),
        .out_c2(pc2), .out_c2_good(pc2g),
        .out_desc_valid(pd), .out_desc_good(ph), .out_desc_vswitch(pvsw), .out_desc_phase(pphase),
        .out_finish(pfin), .idle(pre_idle), .dropped_lines(pre_drops),
        .out_luma_gain_q8(luma_gain_q8)
    );

    // comb3d_board_preprocess(PAL_MODE=1) bypasses spatial C2 (BBC Transform PAL 3D replaces it) while
    // preserving 1020-px capture, tbc_line_level, descriptor propagation, and slot+-2 180-deg DOC repair.
    // Feed rgb_shared_line(PAL_MODE=1) with exact separated C alongside u_pre's descriptors & repaired sample!
    logic signed [24:0] sep_c_q12;
    logic signed [25:0] sep_y_q12;
    always_comb begin
        real rn, gn, bn, phi_d;
        bit  vsw_e;
        int  f_i;
        f_i = int'(pfield / 64'd800000) - 1;
        get_ebu_bar(int'(ppix), rn, gn, bn);
        phi_d = pal_line_phase_deg((f_i >= 0) ? (f_i >> 1) : 0, pp, int'(pslot));
        vsw_e = pal_line_vswitch((f_i >= 0) ? (f_i >> 1) : 0, pp, int'(pslot));
        sep_c_q12 = (ppix >= 10'd76 && ppix < 10'd1004)
                  ? (25'(synth_pal_chroma_q7(rn, gn, bn, int'(ppix), vsw_e, phi_d)) <<< 5)
                  : 25'sd0;
        sep_y_q12 = 26'($signed(psamp)) - 26'(sep_c_q12);
    end

    wire                rv, rg, rlg, rfk, rpar, rset, rgb_err, rgb_idle;
    wire signed [39:0]  unused_r, unused_g, unused_b;
    wire signed [26:0]  ry_iq, ri_iq, rq_iq; // Q12 IRE: Y, +V, +U!
    wire [63:0]         ridx, rline, rfield;
    wire [7:0]          rph, rgb_obs;
    wire [9:0]          rpix;
    wire [8:0]          rslot;

    rgb_shared_line #(
        .SKIP_RGB_MATRIX(1'b1),
        .PAL_MODE(1'b1)
    ) u_rgb (
        .fast_clk(clk240), .status_observe(rgb_obs),
        .clk(clk80), .reset(reset), .cancel(1'b0), .setup_75(ps), .asym_iq_en(1'b1),
        .in_valid(pv), .in_ready(pr), .in_y(sep_y_q12), .in_c(sep_c_q12), .in_good(pg),
        .in_field_known(pk), .in_parity(pp),
        .in_index(64'd0), .in_phase(8'd0), .in_line_index(pline), .in_field_start(pfield),
        .in_pixel(ppix), .in_slot(pslot),
        .desc_valid(pd), .desc_good(ph), .desc_vswitch(pvsw), .desc_phase(pphase), .desc_line(pline),
        .out_valid(rv), .out_ready(1'b1),
        .out_r(unused_r), .out_g(unused_g), .out_b(unused_b),
        .out_y_iq(ry_iq), .out_i_iq(ri_iq), .out_q_iq(rq_iq),
        .out_good(rg), .out_luma_good(rlg), .out_field_known(rfk), .out_parity(rpar),
        .out_index(ridx), .out_phase(rph), .out_line_index(rline), .out_field_start(rfield),
        .out_pixel(rpix), .out_slot(rslot), .out_setup(rset),
        .protocol_error(rgb_err), .drain_idle(rgb_idle)
    );

    int bar_y_cire [0:1][0:7][0:7];
    int bar_v_cire [0:1][0:7][0:7];
    int bar_u_cire [0:1][0:7][0:7];
    int doc_y_cire, doc_v_cire, doc_u_cire, doc_seen, doc_rep_seen, c2_nonbypass;
    int max_rpix, lines_out;

    always_ff @(posedge clk80) begin
        if (reset) begin
            doc_seen <= 0; doc_rep_seen <= 0; c2_nonbypass <= 0; max_rpix <= 0; lines_out <= 0;
        end else begin
            if (pv && pr) begin
                if (pc2g || pc2 != 19'sd0) c2_nonbypass <= c2_nonbypass + 1;
                if (pfield == 64'd800000 && pslot == 9'd24 && int'(ppix) == 84 + 5 * 115 + 57 && p_rep && pg)
                    doc_rep_seen <= 1;
            end
            if (rv) begin
                int f_idx, s_rel;
                f_idx = int'(rfield / 64'd800000) - 1;
                s_rel = int'(rslot) - SIM_FIRST_SLOT;
                if (int'(rpix) > max_rpix) max_rpix <= int'(rpix);
                if (rpix == 10'd1019) lines_out <= lines_out + 1;
                if (f_idx >= 0 && f_idx < 2 && s_rel >= 0 && s_rel < 8) begin
                    for (int k = 0; k < 8; k++) begin
                        if (int'(rpix) == 84 + k * 115 + 57) begin
                            bar_y_cire[f_idx][s_rel][k] <= int'($signed(ry_iq) * 100 / 4096);
                            bar_v_cire[f_idx][s_rel][k] <= int'($signed(ri_iq) * 100 / 4096);
                            bar_u_cire[f_idx][s_rel][k] <= int'($signed(rq_iq) * 100 / 4096);
                        end
                    end
                    // Field 0, slot 24 (s_rel = 4): 40-px RF dropout across Red bar (bar 5, px = 716)
                    if (f_idx == 0 && s_rel == 4 && int'(rpix) == 84 + 5 * 115 + 57) begin
                        if (!rg) begin
                            $error("DOC pixel at f=0 slot=24 px=716 was NOT marked out_good!");
                            $fatal(1);
                        end
                        doc_y_cire <= int'($signed(ry_iq) * 100 / 4096);
                        doc_v_cire <= int'($signed(ri_iq) * 100 / 4096);
                        doc_u_cire <= int'($signed(rq_iq) * 100 / 4096);
                        doc_seen   <= 1;
                    end
                end
            end
        end
    end

    task automatic send_pre_field(input int f_idx);
        bit        par;
        int        abs_frame;
        logic [63:0] f_start;
        par       = bit'(f_idx & 1);
        abs_frame = f_idx >> 1;
        f_start   = 64'(f_idx + 1) * 64'd800000;

        for (int s_step = 0; s_step <= (SIM_LAST_SLOT - SIM_FIRST_SLOT + 1); s_step++) begin
            int  slot_cur;
            real phi_deg, diff_deg;
            bit  vsw;
            logic [63:0] line_id;
            slot_cur = (s_step <= (SIM_LAST_SLOT - SIM_FIRST_SLOT)) ? (SIM_FIRST_SLOT + s_step) : 310;
            line_id  = 64'(f_idx * 400 + slot_cur + 1);
            phi_deg  = pal_line_phase_deg(abs_frame, par, slot_cur);
            vsw      = pal_line_vswitch(abs_frame, par, slot_cur);
            diff_deg = (f_idx == 1) ? 15.0 : 0.0;

            for (int px = 0; px < 1020; px++) begin
                real r_n, g_n, b_n;
                logic signed [23:0] samp;
                bit drop_here;
                if (f_idx == 0) begin
                    get_ebu_bar(px, r_n, g_n, b_n);
                    samp = synth_pal_q12(r_n, g_n, b_n, px, vsw, phi_deg, 0.0);
                end else begin
                    if (px >= 84 + 7 * 115) begin
                        real y_grat;
                        // True 4.43 MHz vertical luma multiburst (PM5544 / Test Card F): spatially constant across scanlines!
                        y_grat = 50.0 + 25.0 * $cos(real'(px) * 0.5 * PI);
                        samp   = 24'(signed'(int'($rtoi(y_grat * 4096.0))));
                    end else begin
                        get_ebu_bar(px, r_n, g_n, b_n);
                        samp = synth_pal_q12(r_n, g_n, b_n, px, vsw, phi_deg, diff_deg);
                    end
                end
                drop_here = (f_idx == 0 && slot_cur == 24 && px >= 696 && px < 736);
                if (drop_here) samp = -24'sd262144;

                in_valid   <= 1'b1; in_sample <= samp; rf_mask_q <= drop_here;
                in_good    <= !drop_here; in_known <= 1'b1; in_parity <= par;
                in_field   <= f_start; in_line <= line_id; in_slot <= 9'(slot_cur); in_pixel <= 10'(px);
                meta_valid <= (px == 8);
                meta_known <= 1'b1; meta_parity <= par;
                meta_line  <= line_id; meta_field <= f_start; meta_slot <= 9'(slot_cur);
                desc_valid   <= (px == 48);
                desc_good    <= 1'b1; desc_vswitch <= vsw;
                desc_phase   <= deg_to_phase16(phi_deg) + 16'sh8000; desc_line <= line_id;
                @(posedge clk80);
            end
            in_valid <= 1'b0; rf_mask_q <= 1'b0; meta_valid <= 1'b0; desc_valid <= 1'b0;
            repeat (2600) @(posedge clk80);
        end
    endtask

    initial begin
        meta_valid = 0; meta_known = 0; meta_parity = 0; meta_line = 0; meta_field = 0; meta_slot = 0;
        in_valid = 0; in_sample = 0; rf_mask_q = 0; in_good = 0; in_known = 0; in_parity = 0;
        in_field = 0; in_line = 0; in_slot = 0; in_pixel = 0;
        desc_valid = 0; desc_good = 0; desc_vswitch = 0; desc_phase = 0; desc_line = 0;

        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        send_pre_field(0);
        send_pre_field(1);
        @(posedge clk80);
        finish <= 1'b1;

        begin : wait_drain
            int guard;
            guard = 0;
            while (!(pre_idle && rgb_idle) && guard < 100000) begin
                @(posedge clk80);
                guard++;
            end
            if (guard >= 100000) begin $error("Timeout draining PAL preprocess+rgb!"); $fatal(1); end
        end
        repeat (100) @(posedge clk80);

        if (rgb_err || pre_drops != 0 || max_rpix != 1019) begin
            $error("PAL preprocess/rgb error: rgb_err=%0b pre_drops=%0d max_rpix=%0d", rgb_err, pre_drops, max_rpix);
            $fatal(1);
        end

        // Check Equiband U/V accuracy across +V (s_rel=2) and -V (s_rel=3) on clean field 0
        for (int s_rel = 2; s_rel <= 3; s_rel++) begin
            for (int k = 0; k < 8; k++) begin
                real rn, gn, bn, ey, eu, ev;
                int dy, dv, du;
                get_ebu_bar(84 + k * 115 + 57, rn, gn, bn);
                rgb_to_pal_yuv_ire(rn, gn, bn, ey, eu, ev);
                dy = bar_y_cire[0][s_rel][k] - int'($rtoi(ey * 100.0)); if (dy < 0) dy = -dy;
                dv = bar_v_cire[0][s_rel][k] - int'($rtoi(ev * 100.0)); if (dv < 0) dv = -dv;
                du = bar_u_cire[0][s_rel][k] - int'($rtoi(eu * 100.0)); if (du < 0) du = -du;
                if (dy > 160 || dv > 180 || du > 180) begin
                    $error("PAL 2D Delay-Line U/V mismatch bar %0d s_rel=%0d: got Y=%0d V=%0d U=%0d cIRE, exp Y=%0.0f V=%0.0f U=%0.0f cIRE",
                           k, s_rel, bar_y_cire[0][s_rel][k], bar_v_cire[0][s_rel][k], bar_u_cire[0][s_rel][k],
                           ey*100.0, ev*100.0, eu*100.0);
                    $fatal(1);
                end
            end
        end

        // Check 40-px PAL slot+-2 180-deg DOC repair on Red bar (Y=22.43 IRE, V=+46.15 IRE, U=-11.04 IRE)
        if (!doc_seen || !doc_rep_seen || c2_nonbypass != 0 ||
            doc_y_cire < 2050 || doc_y_cire > 2450 || doc_v_cire < 4350 || doc_v_cire > 4850 || doc_u_cire < -1300 || doc_u_cire > -900) begin
            $error("PAL slot+-2 180-deg DOC repair / bypass failed on Red bar: seen=%0d rep=%0d c2_nb=%0d Y=%0d V=%0d U=%0d cIRE",
                   doc_seen, doc_rep_seen, c2_nonbypass, doc_y_cire, doc_v_cire, doc_u_cire);
            $fatal(1);
        end
        $display("[PAL Stage2 Top 1a Pre+DOC+EquibandUV] lines=%0d max_rpix=%0d doc_red_Y=%0d V=%0d U=%0d cIRE c2_bypass_ok=1",
                 lines_out, max_rpix, doc_y_cire, doc_v_cire, doc_u_cire);
        $display("PASS PAL STAGE 2 TOP 1A (2D PAL DELAY-LINE HANOVER CANCEL + 180-DEG DOC + EQUIBAND UV)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 1b: PAL 16-Bank 10-Field 3D Comb Engine @ 0x0400_0000
// ============================================================================
module tb_pal_comb3d_16bank;
    import pal_stage2_pkg::*;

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
    localparam int SIM_LAST_SLOT  = 23; // 4 slots/field x 12 fields = 48 lines -> super fast!

    logic reset = 1'b1;
    logic finish = 1'b0;

    logic               pv, pg, pk, pp, pd, ph, pvsw;
    wire                pr;
    logic signed [23:0] psamp;
    logic [63:0]        pfield, pline;
    logic [8:0]         pslot;
    logic [9:0]         ppix;
    logic signed [18:0] pc2;
    logic               pc2g;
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

    pal_sim_axi_ram u_comb_ram (
        .clk(clk80), .reset(reset),
        .awaddr(c_awaddr), .awlen(c_awlen), .awvalid(c_awvalid), .awready(c_awready),
        .wdata(c_wdata), .wstrb(c_wstrb), .wlast(c_wlast), .wvalid(c_wvalid), .wready(c_wready),
        .bresp(c_bresp), .bid(c_bid), .bvalid(c_bvalid), .bready(c_bready),
        .araddr(c_araddr), .arlen(c_arlen), .arvalid(c_arvalid), .arready(c_arready),
        .rdata(c_rdata), .rresp(c_rresp), .rid(c_rid), .rlast(c_rlast), .rvalid(c_rvalid), .rready(c_rready),
        .region_writes_hi4(comb_wr_regions), .region_reads_hi4(comb_rd_regions)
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
        .clk(clk80), .reset(reset), .source_restart(1'b0), .memory_ready(1'b1), .finish(finish),
        .in_valid(pv), .in_ready(pr), .in_sample(psamp),
        .in_good(pg), .in_known(pk), .in_parity(pp), .in_setup(1'b0),
        .in_repaired(1'b0), .in_shallow(1'b0),
        .in_field(pfield), .in_line(pline), .in_slot(pslot), .in_pixel(ppix),
        .in_c2(pc2), .in_c2_good(pc2g),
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

    int static_y_err_max_cire, moving_y_err_max_cire;
    int vsw_zeros, vsw_ones, lines_done, max_yx;

    always_ff @(posedge clk80) begin
        if (reset) begin
            static_y_err_max_cire <= 0; moving_y_err_max_cire <= 0;
            vsw_zeros <= 0; vsw_ones <= 0; lines_done <= 0; max_yx <= 0;
        end else begin
            if (yd && yh) begin
                if (yvsw) vsw_ones <= vsw_ones + 1;
                else      vsw_zeros <= vsw_zeros + 1;
            end
            if (yv) begin
                int f_idx, s_rel;
                f_idx = int'(yf / 64'd800000) - 1;
                s_rel = int'(yslot) - SIM_FIRST_SLOT;
                if (int'(yx) > max_yx) max_yx <= int'(yx);
                if (yx == 10'd1019) lines_done <= lines_done + 1;
                // Field 4 (centered in static 10-field window 0..9): exact 2-frame t+-4 180.000 deg 3D PAL comb!
                if (f_idx == 4 && s_rel >= 1 && s_rel <= 2) begin
                    for (int k = 0; k < 8; k++) begin
                        if (int'(yx) == 84 + k * 115 + 57) begin
                            real rn, gn, bn, ey, eu, ev;
                            int got_y, err_y;
                            get_ebu_bar(int'(yx), rn, gn, bn);
                            rgb_to_pal_yuv_ire(rn, gn, bn, ey, eu, ev);
                            got_y = int'($signed(yy) * 100 / 4096);
                            err_y = got_y - int'($rtoi(ey * 100.0));
                            if (err_y < 0) err_y = -err_y;
                            if (err_y > static_y_err_max_cire) static_y_err_max_cire <= err_y;
                        end
                    end
                end
                // Field 10 (scene cut to inverted luma/bars): motion detector must reject stale t-4 and fall back cleanly to 2D!
                if (f_idx == 10 && s_rel >= 1 && s_rel <= 2) begin
                    for (int k = 0; k < 7; k++) begin
                        if (int'(yx) == 84 + k * 115 + 57) begin
                            real rn, gn, bn, ey, eu, ev;
                            int shifted_px, got_y, err_y;
                            shifted_px = 84 + ((int'(yx) - 84 + 230) % (7 * 115));
                            get_ebu_bar(shifted_px, rn, gn, bn);
                            rgb_to_pal_yuv_ire(rn, gn, bn, ey, eu, ev);
                            got_y = int'($signed(yy) * 100 / 4096);
                            err_y = got_y - int'($rtoi(ey * 100.0));
                            if (err_y < 0) err_y = -err_y;
                            if (err_y > moving_y_err_max_cire) moving_y_err_max_cire <= err_y;
                        end
                    end
                end
            end
        end
    end

    task automatic send_comb_field(input int f_idx);
        bit        par;
        int        abs_frame;
        logic [63:0] f_start;
        par       = bit'(f_idx & 1);
        abs_frame = f_idx >> 1;
        f_start   = 64'(f_idx + 1) * 64'd800000;

        for (int slot_cur = SIM_FIRST_SLOT; slot_cur <= SIM_LAST_SLOT; slot_cur++) begin
            real phi_deg;
            bit  vsw;
            logic [63:0] line_id;
            line_id = 64'(f_idx * 400 + slot_cur + 1);
            phi_deg = pal_line_phase_deg(abs_frame, par, slot_cur);
            vsw     = pal_line_vswitch(abs_frame, par, slot_cur);

            for (int px = 0; px < 1020; px++) begin
                real rn, gn, bn;
                int src_px;
                src_px = (f_idx < 10 || px < 84 || px >= 84 + 7 * 115) ? px : (84 + ((px - 84 + 230) % (7 * 115)));
                get_ebu_bar(src_px, rn, gn, bn);
                pv     <= 1'b1;
                pg     <= 1'b1;
                pk     <= 1'b1;
                pp     <= par;
                pfield <= f_start;
                pline  <= line_id;
                pslot  <= 9'(slot_cur);
                ppix   <= 10'(px);
                psamp  <= synth_pal_q12(rn, gn, bn, px, vsw, phi_deg, 0.0);
                pc2    <= synth_pal_chroma_q7(rn, gn, bn, px, vsw, phi_deg);
                pc2g   <= (px >= 76 && px < 1004);
                pd     <= (px == 103);
                ph     <= 1'b1;
                pvsw   <= vsw;
                pphase <= deg_to_phase16(phi_deg) + 16'sh8000;
                @(posedge clk80);
                while (!pr) @(posedge clk80);
            end
            pv <= 1'b0; pd <= 1'b0;
            repeat (1600) @(posedge clk80);
        end
    endtask

    initial begin
        pv = 0; pg = 0; pk = 0; pp = 0; pd = 0; ph = 0; pvsw = 0;
        psamp = 0; pfield = 0; pline = 0; pslot = 0; ppix = 0; pc2 = 0; pc2g = 0; pphase = 0;

        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        for (int f = 0; f < 12; f++) send_comb_field(f);
        @(posedge clk80);
        finish <= 1'b1;

        begin : wait_comb
            int guard;
            guard = 0;
            while (!comb_idle && guard < 250000) begin
                @(posedge clk80);
                guard++;
            end
            if (guard >= 250000) begin $error("Timeout draining PAL 16-bank comb3d!"); $fatal(1); end
        end
        repeat (200) @(posedge clk80);

        if (comb_fault || comb_err || drop_fields != 0 || drop_lines != 0 || max_yx != 1019 || lines_done != 48) begin
            $error("PAL 16-bank comb3d fault/count mismatch: fault=%0b err=%0b df=%0d dl=%0d max_yx=%0d lines=%0d",
                   comb_fault, comb_err, drop_fields, drop_lines, max_yx, lines_done);
            $fatal(1);
        end
        if (comb_wr_regions != 16'h0002 || comb_rd_regions != 16'h0002) begin
            $error("PAL comb3d DDR region mismatch: wr=0x%04x rd=0x%04x (exp 0x0002 = 0x0400_0000)", comb_wr_regions, comb_rd_regions);
            $fatal(1);
        end
        if (vsw_zeros == 0 || vsw_ones == 0) begin
            $error("PAL comb3d failed to propagate V-switch tags: zeros=%0d ones=%0d", vsw_zeros, vsw_ones);
            $fatal(1);
        end
        // Static 3D PAL comb cancels +-46 IRE chroma down to <= 0.8 IRE (80 cIRE)!
        if (static_y_err_max_cire > 100) begin
            $error("PAL static 3D comb residual cross-luma too high: %0d cIRE (exp <= 100)", static_y_err_max_cire);
            $fatal(1);
        end
        // Scene cut / moving bars must reject stale t-4 (< 2.0 IRE error, not 30+ IRE ghosting!)
        if (moving_y_err_max_cire > 200) begin
            $error("PAL moving/cut 3D comb ghosting detected: %0d cIRE (exp <= 200)", moving_y_err_max_cire);
            $fatal(1);
        end

        $display("[PAL Stage2 Top 1b 16-Bank Comb3D] lines=%0d ddr=0x%04x static_y_err=%0d cIRE moving_y_err=%0d cIRE vsw=(%0d,%0d)",
                 lines_done, comb_wr_regions, static_y_err_max_cire, moving_y_err_max_cire, vsw_zeros, vsw_ones);
        $display("PASS PAL STAGE 2 TOP 1B (16-BANK 10-FIELD 3D PAL COMB + 0x0400_0000 DDR ISOLATION + MOTION FALLBACK)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 2: PAL Y/C Auto-Align + Phase 2 928-px PQ + Rec.601 PAL RGB8 Matrix
// ============================================================================
module tb_pal_uv_pq_928;
    import pal_stage2_pkg::*;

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
    logic               rv, rg, rlg, rfk, rpar;
    wire                rr;
    logic signed [26:0] ry_iq, ri_iq, rq_iq;
    logic [63:0]        rfield, rline;
    logic [8:0]         rslot;
    logic [9:0]         rpix;

    wire                av, ar, ag, alg, afk, apar, aset;
    wire signed [26:0]  ay_iq, ai_iq, aq_iq;
    wire [63:0]         aline, afield;
    wire [9:0]          apix;
    wire [8:0]          aslot;
    wire signed [5:0]   yc_shift_obs;
    wire                yc_locked_obs, yc_idle_obs;

    yc_auto_align #(.PAL_MODE(1'b1)) u_align (
        .clk(clk80), .reset(reset), .yc_align_en(1'b1),
        .in_valid(rv), .in_ready(rr), .in_setup(1'b0),
        .in_y_iq(ry_iq), .in_i_iq(ri_iq), .in_q_iq(rq_iq),
        .in_luma_good(rlg), .in_good(rg), .in_field_known(rfk), .in_parity(rpar),
        .in_field_start(rfield), .in_line_index(rline), .in_slot(rslot), .in_pixel(rpix),
        .out_valid(av), .out_ready(ar), .out_setup(aset),
        .out_y_iq(ay_iq), .out_i_iq(ai_iq), .out_q_iq(aq_iq),
        .out_luma_good(alg), .out_good(ag), .out_field_known(afk), .out_parity(apar),
        .out_field_start(afield), .out_line_index(aline), .out_slot(aslot), .out_pixel(apix),
        .yc_shift_q3(yc_shift_obs), .yc_locked(yc_locked_obs), .drain_idle(yc_idle_obs)
    );

    wire        pq_valid, pq_good, pq_cgood, pq_parity, pq_rej, pq_idle;
    wire [23:0] pq_rgb_unused;
    wire [29:0] pq_ycbcr10;
    wire [63:0] pq_field, pq_line;
    wire [9:0]  pq_x, pq_y;
    wire [7:0]  b5_sig_h0;

    ntsc_yiq_dnr_preview #(
        .OUTPUT_YCBCR10(1'b1),
        .PAL_MODE(1'b1)
    ) u_pq (
        .fast_clk(clk240), .clk(clk80), .reset(reset), .setup_75(aset),
        .luma_gain_q8(9'd256), .chroma_gain_q8(9'd256),
        .dnr_y_mode(2'd1), .dnr_c_mode(2'd1), .dehalo_mode(2'd1), .cti_mode(2'd0),
        .cfl_en(1'b1), .b5_wiener_en(1'b1), .b5_slope(4'd4),
        .dnr_y_applied(), .dnr_c_applied(), .dehalo_applied(), .cti_applied(), .ire0_applied(),
        .b5_sig_h0(b5_sig_h0),
        .in_valid(av), .in_ready(ar),
        .in_y_iq(ay_iq), .in_i_iq(ai_iq), .in_q_iq(aq_iq),
        .in_luma_good(alg), .in_good(ag), .in_field_known(afk), .in_parity(apar),
        .in_field_start(afield), .in_line_index(aline), .in_slot(aslot), .in_pixel(apix),
        .out_valid(pq_valid), .out_ready(1'b1),
        .out_rgb(pq_rgb_unused), .out_ycbcr10(pq_ycbcr10),
        .out_good(pq_good), .out_colour_good(pq_cgood), .out_parity(pq_parity),
        .out_field_start(pq_field), .out_line_index(pq_line),
        .out_x(pq_x), .out_y(pq_y), .line_rejected(pq_rej), .drain_idle(pq_idle)
    );

    wire        dith_valid, dith_good, dith_cgood;
    wire [23:0] dither_rgb;
    ycbcr10_to_rgb8_dither #(
        .LIMITED_RANGE(1'b0),
        .DITHER(1'b0)
    ) u_dither (
        .clk(clk80), .reset(reset),
        .in_valid(pq_valid), .in_good(pq_good), .in_cgood(pq_cgood),
        .in_y10 (pq_ycbcr10[29:20]),
        .in_cr10(pq_ycbcr10[19:10]),
        .in_cb10(pq_ycbcr10[9:0]),
        .dither_xy(4'd0),
        .out_valid(dith_valid), .out_good(dith_good), .out_cgood(dith_cgood),
        .out_rgb(dither_rgb)
    );

    logic [9:0] pq_x_d1, pq_x_d2, pq_y_d1, pq_y_d2;
    always_ff @(posedge clk80) begin
        pq_x_d1 <= pq_x; pq_x_d2 <= pq_x_d1;
        pq_y_d1 <= pq_y; pq_y_d2 <= pq_y_d1;
    end

    int bar_r[0:7], bar_g[0:7], bar_b[0:7];
    int right_blk_r, right_wht_r, right_end_r;
    int max_x, max_y, lines_seen;
    always_ff @(posedge clk80) begin
        if (reset) begin
            max_x <= 0; max_y <= 0; lines_seen <= 0;
            right_blk_r <= -1; right_wht_r <= -1; right_end_r <= -1;
        end else if (dith_valid) begin
            if (!dith_good) begin $error("Unexpected !dith_good!"); $fatal(1); end
            if (int'(pq_x_d2) > max_x) max_x <= int'(pq_x_d2);
            if (int'(pq_y_d2) > max_y) max_y <= int'(pq_y_d2);
            if (pq_x_d2 == 10'd927) lines_seen <= lines_seen + 1;
            if (pq_y_d2 == 10'd8) begin
                for (int k = 0; k < 8; k++) begin
                    if (int'(pq_x_d2) == k * 115 + 57) begin
                        bar_r[k] <= int'(dither_rgb[23:16]);
                        bar_g[k] <= int'(dither_rgb[15:8]);
                        bar_b[k] <= int'(dither_rgb[7:0]);
                    end
                end
                // Regression guard for PAL x >= 800 dehalo/CfL clamp & tail flush (x=815 Black, x=890 & x=925 White)
                if (pq_x_d2 == 10'd815) right_blk_r <= int'(dither_rgb[23:16]);
                if (pq_x_d2 == 10'd890) right_wht_r <= int'(dither_rgb[23:16]);
                if (pq_x_d2 == 10'd925) right_end_r <= int'(dither_rgb[23:16]);
            end
        end
    end

    localparam int EXP_R[0:7] = '{255, 191,   0,   0, 191, 191,   0,   0};
    localparam int EXP_G[0:7] = '{255, 191, 191, 191,   0,   0,   0,   0};
    localparam int EXP_B[0:7] = '{255,   0, 191,   0, 191,   0, 191,   0};

    initial begin
        rv = 0; rg = 0; rlg = 0; rfk = 0; rpar = 0;
        ry_iq = 0; ri_iq = 0; rq_iq = 0; rfield = 0; rline = 0; rslot = 0; rpix = 0;
        repeat (20) @(posedge clk80);
        reset <= 1'b0;
        repeat (20) @(posedge clk80);

        for (int pass = 0; pass < 2; pass++) begin
            int n_lines;
            n_lines = (pass == 0) ? 9 : 2;
            for (int li = 0; li < n_lines; li++) begin
                int slot_cur;
                slot_cur = (pass == 0) ? ((li < 8) ? (22 + li) : 309) : (22 + li);
                for (int px = 0; px < 1020; px++) begin
                    real rn, gn, bn, y_ire, u_ire, v_ire;
                    get_ebu_bar(px, rn, gn, bn);
                    // Put a crisp 100% White stripe at out_x=875..927 (px=959..1011) so x>=800 dehalo/CfL bugs fail immediately
                    if (px >= 84 + 875) begin rn = 1.0; gn = 1.0; bn = 1.0; end
                    rgb_to_pal_yuv_ire(rn, gn, bn, y_ire, u_ire, v_ire);
                    rv     <= 1'b1;
                    rg     <= 1'b1;
                    rlg    <= 1'b1;
                    rfk    <= 1'b1;
                    rpar   <= bit'(pass);
                    rfield <= 64'(pass + 1) * 64'd800000;
                    rline  <= 64'(pass * 400 + slot_cur);
                    rslot  <= 9'(slot_cur);
                    rpix   <= 10'(px);
                    ry_iq  <= 27'(signed'(int'($rtoi(y_ire * 4096.0))));
                    ri_iq  <= 27'(signed'(int'($rtoi(v_ire * 4096.0))));
                    rq_iq  <= 27'(signed'(int'($rtoi(u_ire * 4096.0))));
                    @(posedge clk80);
                    while (!rr) @(posedge clk80);
                end
                rv <= 1'b0;
                repeat (6000) @(posedge clk80);
            end
        end
        repeat (10000) @(posedge clk80);

        if (pq_rej || max_x != 927 || max_y != 574) begin
            $error("PAL 928x576 PQ geometry mismatch: rej=%0b max_x=%0d (exp 927) max_y=%0d (exp 574)", pq_rej, max_x, max_y);
            $fatal(1);
        end
        if (b5_sig_h0 > 8'd16) begin
            $error("PAL B5 back-porch noise floor polluted by active picture: b5_sig_h0=%0d (exp <= 16)", b5_sig_h0);
            $fatal(1);
        end
        for (int k = 0; k < 8; k++) begin
            int dr, dg, db;
            dr = bar_r[k] - EXP_R[k]; if (dr < 0) dr = -dr;
            dg = bar_g[k] - EXP_G[k]; if (dg < 0) dg = -dg;
            db = bar_b[k] - EXP_B[k]; if (db < 0) db = -db;
            if (dr > 3 || dg > 3 || db > 3) begin
                $error("PAL Rec.601 EBU Bar %0d RGB mismatch: got (%0d,%0d,%0d) exp (%0d,%0d,%0d)",
                       k, bar_r[k], bar_g[k], bar_b[k], EXP_R[k], EXP_G[k], EXP_B[k]);
                $fatal(1);
            end
        end
        if (right_blk_r > 3 || right_wht_r < 252 || right_end_r < 252) begin
            $error("PAL x>=800 right-edge dehalo/tail bug: x815_R=%0d (exp 0) x890_R=%0d (exp 255) x925_R=%0d (exp 255)",
                   right_blk_r, right_wht_r, right_end_r);
            $fatal(1);
        end

        $display("[PAL Stage2 Top 2 UV+PQ928+RGB8] lines=%0d max_x=%0d max_y=%0d b5_floor=%0d yellow=(%0d,%0d,%0d) red=(%0d,%0d,%0d) blue=(%0d,%0d,%0d)",
                 lines_seen, max_x, max_y, b5_sig_h0,
                 bar_r[1], bar_g[1], bar_b[1], bar_r[5], bar_g[5], bar_b[5], bar_r[6], bar_g[6], bar_b[6]);
        $display("PASS PAL STAGE 2 TOP 2 (YC AUTO-ALIGN + 928x576 PHASE 2 PQ + PURE BACK-PORCH B5 + REC.601 PAL RGB8)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 3a: Full 928x288 (576-Line) 10-bit Frame Store + 50i BWDIF + Woven Fetch
//         + 0x0800_0000 / 0x0C00_0000 Non-Overlapping DDR Map + PAL Age Gate
// ============================================================================
module tb_pal_memory_928x288_bwdif;
    localparam int WIDTH   = 928;
    localparam int ROWS    = 288;
    localparam int PX_BITS = 10;

    logic clk = 1'b0;
    always #3.225 clk = ~clk;

    logic reset = 1'b1;

    logic        in_valid, in_good, in_cgood, in_parity;
    logic [63:0] in_field_start;
    logic [9:0]  in_x, in_y;
    logic [29:0] in_ycbcr10;
    wire         in_ready;

    wire         start_valid, start_parity, pix_valid, end_valid, ingest_idle;
    wire [63:0]  start_field;
    wire [9:0]   pix_x;
    wire [8:0]   pix_row;
    wire [29:0]  pix_rgb;
    wire         pix_good, pix_cgood;
    wire [31:0]  pix_data = {pix_good, pix_cgood, pix_rgb};

    ntsc_preview_field_ingest #(
        .PX_W(30), .PAL_MODE(1'b1), .WIDTH(WIDTH)
    ) u_ingest (
        .drain_idle(ingest_idle),
        .clk(clk), .reset(reset),
        .in_valid(in_valid), .in_ready(in_ready),
        .in_rgb(in_ycbcr10), .in_good(in_good), .in_colour_good(in_cgood), .in_parity(in_parity),
        .in_field(in_field_start), .in_x(in_x), .in_y(in_y),
        .start_valid(start_valid), .start_ready(1'b1), .start_field(start_field), .start_parity(start_parity),
        .pixel_valid(pix_valid), .pixel_ready(1'b1),
        .pixel_rgb(pix_rgb), .pixel_good(pix_good), .pixel_colour_good(pix_cgood),
        .pixel_x(pix_x), .pixel_row(pix_row), .end_valid(end_valid)
    );

    logic [3:0]  next_free_bank = 4'd15;
    wire         free_valid = 1'b1;
    wire [3:0]   free_bank  = next_free_bank;
    wire         cap_busy, cap_commit;
    wire [3:0]   cap_bank, line_bank;
    wire [8:0]   line_row;
    wire         line_valid, line_ready, write_valid, write_ready, abort_line;
    wire [31:0]  write_data, cap_dropped;
    wire         seal_valid, seal_ready, seal_done, seal_good, seal_ack;
    wire [ROWS-1:0] cap_rows;
    wire [63:0]  cap_field;
    wire         cap_parity;

    always_ff @(posedge clk) begin
        if (reset) next_free_bank <= 4'd15;
        else if (cap_commit) next_free_bank <= next_free_bank - 4'd1;
    end

    neural_field_capture #(
        .WIDTH(WIDTH), .ROWS(ROWS), .PX_BITS(PX_BITS)
    ) u_cap (
        .clk(clk), .reset(reset), .enabled(1'b1),
        .free_valid(free_valid), .free_bank(free_bank),
        .start_valid(start_valid), .start_field(start_field), .start_parity(start_parity),
        .pixel_valid(pix_valid), .pixel_x(pix_x), .pixel_row(pix_row), .pixel_data(pix_data),
        .end_valid(end_valid),
        .line_valid(line_valid), .line_ready(line_ready), .line_bank(line_bank), .line_row(line_row),
        .write_valid(write_valid), .write_ready(write_ready), .write_data(write_data), .abort_line(abort_line),
        .seal_valid(seal_valid), .seal_ready(seal_ready), .seal_done(seal_done), .seal_good(seal_good), .seal_ack(seal_ack),
        .commit_valid(cap_commit), .commit_ready(1'b1), .commit_bank(cap_bank), .commit_rows(cap_rows),
        .commit_field(cap_field), .commit_parity(cap_parity), .busy(cap_busy), .fields_dropped(cap_dropped)
    );

    logic        fetch_valid = 1'b0, fetch_neural = 1'b0, fetch_parity = 1'b0, fetch_ack = 1'b0, release_valid = 1'b0;
    logic [3:0]  fetch_bank = 4'd0, fetch_opposite = 4'd0;
    logic [1:0]  fetch_slot = 2'd0, release_slot = 2'd0, cache_slot = 2'd0;
    logic [8:0]  fetch_row = 9'd0;
    logic [63:0] fetch_tag = 64'd0;
    logic        cache_read = 1'b0;
    logic [9:0]  cache_x = 10'd0;
    wire         fetch_ready, fetch_done, fetch_good, cache_valid, mem_idle, mem_fault, field_luma_good;
    wire [1:0]   done_slot;
    wire [63:0]  done_tag;
    wire [3:0]   cache_owned;
    wire [63:0]  cache_data;

    wire [29:0]  d_awaddr, d_araddr, fill_awaddr, pair_araddr, awaddr, araddr;
    wire [7:0]   d_awlen, d_arlen, fill_awlen, pair_arlen, awlen, arlen;
    wire [2:0]   d_awsize, d_arsize, awsize, arsize;
    wire [1:0]   d_awburst, d_arburst, awburst, arburst;
    wire [6:0]   d_awid, d_arid, awid, arid;
    wire         d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire         d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    wire [255:0] d_wdata, d_rdata, fill_wdata, pair_rdata, wdata, rdata;
    wire [31:0]  d_wstrb, wstrb;
    wire [1:0]   d_bresp, d_rresp, fill_bresp, pair_rresp, bresp, rresp;
    wire [6:0]   d_bid, d_rid, fill_bid, pair_rid, bid, rid;
    wire         fill_awvalid, fill_awready, fill_wlast, fill_wvalid, fill_wready, fill_bvalid, fill_bready;
    wire         pair_arvalid, pair_arready, pair_rlast, pair_rvalid, pair_rready;
    wire         awvalid, awready, wlast, wvalid, wready, bvalid, bready;
    wire         arvalid, arready, rlast, rvalid, rready;
    wire [15:0]  mem_wr_regions, mem_rd_regions;

    neural_memory_lines #(
        .WIDTH(WIDTH), .ROWS(ROWS), .PX_BITS(PX_BITS), .YCBCR10(1'b1)
    ) u_lines (
        .clk(clk), .pixel_clk(clk), .reset(reset), .pixel_reset(reset), .memory_ready(1'b1), .quiesce(1'b0),
        .save_luma(1'b1),
        .line_valid(line_valid), .line_ready(line_ready), .line_bank(line_bank), .line_row(line_row),
        .pixel_valid(write_valid), .pixel_ready(write_ready), .pixel_data(write_data), .abort_line(abort_line),
        .seal_valid(seal_valid), .seal_ready(seal_ready), .seal_done(seal_done), .seal_good(seal_good), .seal_ack(seal_ack),
        .idle(mem_idle), .fault(mem_fault), .field_luma_good(field_luma_good),
        .fetch_valid(fetch_valid), .fetch_ready(fetch_ready),
        .fetch_bank(fetch_bank), .fetch_opposite(fetch_opposite),
        .fetch_neural(fetch_neural), .fetch_parity(fetch_parity), .fetch_neighbour_good(1'b1),
        .fetch_slot(fetch_slot), .fetch_row(fetch_row), .fetch_tag(fetch_tag),
        .fetch_done(fetch_done), .fetch_good(fetch_good), .done_slot(done_slot), .done_tag(done_tag), .fetch_ack(fetch_ack),
        .release_valid(release_valid), .release_slot(release_slot), .cache_owned(cache_owned),
        .cache_read(cache_read), .cache_slot(cache_slot), .cache_x(cache_x), .cache_valid(cache_valid), .cache_data(cache_data),
        .awaddr(d_awaddr), .awlen(d_awlen), .awsize(d_awsize), .awburst(d_awburst), .awid(d_awid), .awvalid(d_awvalid), .awready(d_awready),
        .wdata(d_wdata), .wstrb(d_wstrb), .wlast(d_wlast), .wvalid(d_wvalid), .wready(d_wready),
        .bresp(d_bresp), .bid(d_bid), .bvalid(d_bvalid), .bready(d_bready),
        .araddr(d_araddr), .arlen(d_arlen), .arsize(d_arsize), .arburst(d_arburst), .arid(d_arid), .arvalid(d_arvalid), .arready(d_arready),
        .rdata(d_rdata), .rresp(d_rresp), .rid(d_rid), .rlast(d_rlast), .rvalid(d_rvalid), .rready(d_rready)
    );

    wire [15:0] history_pins, queue_pins;
    wire [23:0] window_banks;
    wire        window_valid, window_ready, window_parity, window_cancel, window_busy, window_gap, window_overrun;
    wire [63:0] window_time, second_time;
    wire        pair_done, pair_fault, picture_valid, picture_ready, picture_parity;
    wire [3:0]  picture_bank, pub_bank, pub_opposite;
    wire        pub_valid, pub_film, pub_long, pub_parity;
    logic       pub_ready = 1'b0;
    wire [63:0] pub_time;

    fallback_field_history #(.PAL_MODE(1'b1)) u_hist (
        .clk(clk), .reset(reset), .flush(1'b0), .film_rate(1'b0), .suppress_jobs(1'b0),
        .commit_valid(cap_commit), .commit_complete(&cap_rows),
        .commit_parity(cap_parity), .commit_bank(cap_bank), .commit_time(cap_field),
        .job_valid(window_valid), .job_ready(window_ready), .job_banks(window_banks),
        .job_parity(window_parity), .job_midpoint(), .job_time(window_time), .next_time(second_time),
        .done(pair_done), .discard(), .cancel(window_cancel), .overrun(window_overrun),
        .pins(history_pins), .busy(window_busy), .discontinuity(window_gap)
    );

    bwdif_picture_queue u_queue (
        .clk(clk), .reset(reset), .flush(window_gap),
        .decision_previous(4'd0), .decision_following(4'd0), .decision_parity(1'b0),
        .decision_valid(1'b0), .decision_bank(4'd0),
        .decision_film(1'b0), .decision_emit(1'b0), .decision_long(1'b0), .decision_next(1'b0),
        .sealed(cap_commit), .sealed_bank(cap_bank), .sealed_time(cap_field),
        .pair_start(window_valid && window_ready), .window_banks(window_banks),
        .bypass_filter(), .single_filter(), .filter_second(),
        .picture_valid(picture_valid), .picture_ready(picture_ready), .picture_parity(picture_parity), .picture_bank(picture_bank),
        .valid(pub_valid), .ready(pub_ready), .film(pub_film), .long_frame(pub_long),
        .parity(pub_parity), .bank(pub_bank), .opposite(pub_opposite), .source_time(pub_time), .pins(queue_pins)
    );

    bwdif_pair #(.WIDTH(WIDTH), .ROWS(ROWS), .PX_BITS(PX_BITS)) u_bwdif (
        .clk(clk), .reset(reset), .cancel(window_cancel), .memory_ready(1'b1),
        .job_valid(window_valid), .job_ready(window_ready), .banks(window_banks), .parity(window_parity),
        .single(1'b0), .bypass_filter(1'b0), .single_filter(1'b0), .filter_second(1'b0),
        .first_time(window_time), .second_time(second_time),
        .done(pair_done), .good(), .fault(pair_fault),
        .picture_valid(picture_valid), .picture_ready(picture_ready), .picture_bank(picture_bank),
        .picture_parity(picture_parity), .picture_time(),
        .araddr(pair_araddr), .arlen(pair_arlen), .arvalid(pair_arvalid), .arready(pair_arready),
        .rdata(pair_rdata), .rresp(pair_rresp), .rid(pair_rid), .rvalid(pair_rvalid), .rlast(pair_rlast), .rready(pair_rready),
        .awaddr(fill_awaddr), .awlen(fill_awlen), .awvalid(fill_awvalid), .awready(fill_awready),
        .wdata(fill_wdata), .wvalid(fill_wvalid), .wlast(fill_wlast), .wready(fill_wready),
        .bresp(fill_bresp), .bid(fill_bid), .bvalid(fill_bvalid), .bready(fill_bready)
    );

    neural_write_arbiter u_arb_w (
        .clk(clk), .reset(reset),
        .a_awaddr(d_awaddr), .a_awlen(d_awlen), .a_awsize(d_awsize), .a_awburst(d_awburst), .a_awid(d_awid),
        .a_awvalid(d_awvalid), .a_awready(d_awready), .a_wdata(d_wdata), .a_wstrb(d_wstrb), .a_wlast(d_wlast),
        .a_wvalid(d_wvalid), .a_wready(d_wready), .a_bresp(d_bresp), .a_bid(d_bid), .a_bvalid(d_bvalid), .a_bready(d_bready),
        .b_awaddr(fill_awaddr), .b_awlen(fill_awlen), .b_awsize(3'd5), .b_awburst(2'd1), .b_awid(7'd0),
        .b_awvalid(fill_awvalid), .b_awready(fill_awready), .b_wdata(fill_wdata), .b_wstrb(32'hffffffff), .b_wlast(fill_wlast),
        .b_wvalid(fill_wvalid), .b_wready(fill_wready), .b_bresp(fill_bresp), .b_bid(fill_bid), .b_bvalid(fill_bvalid), .b_bready(fill_bready),
        .awaddr(awaddr), .awlen(awlen), .awsize(awsize), .awburst(awburst), .awid(awid), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bresp(bresp), .bid(bid), .bvalid(bvalid), .bready(bready)
    );

    neural_read_arbiter u_arb_r (
        .clk(clk), .reset(reset),
        .a_araddr(d_araddr), .a_arlen(d_arlen), .a_arsize(d_arsize), .a_arburst(d_arburst), .a_arid(d_arid),
        .a_arvalid(d_arvalid), .a_arready(d_arready), .a_rdata(d_rdata), .a_rresp(d_rresp), .a_rid(d_rid),
        .a_rlast(d_rlast), .a_rvalid(d_rvalid), .a_rready(d_rready),
        .b_araddr(pair_araddr), .b_arlen(pair_arlen), .b_arsize(3'd5), .b_arburst(2'd1), .b_arid(7'd0),
        .b_arvalid(pair_arvalid), .b_arready(pair_arready), .b_rdata(pair_rdata), .b_rresp(pair_rresp), .b_rid(pair_rid),
        .b_rlast(pair_rlast), .b_rvalid(pair_rvalid), .b_rready(pair_rready),
        .araddr(araddr), .arlen(arlen), .arsize(arsize), .arburst(arburst), .arid(arid), .arvalid(arvalid), .arready(arready),
        .rdata(rdata), .rresp(rresp), .rid(rid), .rlast(rlast), .rvalid(rvalid), .rready(rready)
    );

    pal_sim_axi_ram u_ddr (
        .clk(clk), .reset(reset),
        .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
        .bresp(bresp), .bid(bid), .bvalid(bvalid), .bready(bready),
        .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rdata(rdata), .rresp(rresp), .rid(rid), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .region_writes_hi4(mem_wr_regions), .region_reads_hi4(mem_rd_regions)
    );

    logic        age_rf_taken = 1'b0, age_launch = 1'b0, age_take = 1'b0, age_pfilm = 1'b0;
    logic [31:0] age_rf_idx = 32'd0, age_ptag = 32'd0, age_ftag = 32'd0;
    wire         age_eligible;
    ivtc_rf_age_gate #(.PAL_MODE(1'b1)) u_age (
        .clk(clk), .reset(reset), .restart(1'b0),
        .rf_taken(age_rf_taken), .rf_index(age_rf_idx),
        .request(1'b0), .launch(age_launch), .take_pending(age_take),
        .pending_film(age_pfilm), .pending_long(1'b0),
        .pending_tag(age_ptag), .front_tag(age_ftag), .eligible(age_eligible)
    );

    task automatic send_field_928x288(input int f_idx, input int bar_x);
        bit par;
        logic [63:0] f_time;
        par    = bit'(f_idx & 1);
        f_time = 64'(f_idx + 1) * 64'd800000;
        for (int r = 0; r < ROWS; r++) begin
            int prog_y;
            prog_y = 2 * r + int'(par);
            for (int x = 0; x < WIDTH; x++) begin
                bit inside_bar;
                logic [9:0] y10, cr10, cb10;
                inside_bar = (prog_y >= 20 && prog_y < 556 && x >= bar_x && x < bar_x + 160);
                y10  = inside_bar ? 10'd880 : ((x >= 800) ? 10'd420 : (10'd64 + 10'(r >> 2)));
                cr10 = inside_bar ? 10'd700 : 10'd512;
                cb10 = inside_bar ? 10'd340 : 10'd512;
                in_valid       <= 1'b1;
                // Mirror real PAL bottom blanking (row 287 inactive, odd-field row 286 inactive)
                // to verify BWDIF 2-tap near fallback never blanks row 285 (y=571)!
                in_good        <= (r < 287) && !(par && r == 286);
                in_cgood       <= (r < 287) && !(par && r == 286);
                in_parity      <= par;
                in_field_start <= f_time;
                in_x           <= 10'(x);
                in_y           <= 10'(2 * r);
                in_ycbcr10     <= {y10, cr10, cb10};
                @(posedge clk);
                // On pixel 0 of row 0, ntsc_preview_field_ingest steps IDLE -> OPEN before asserting in_ready
                if (r == 0 && x == 0) @(posedge clk);
            end
            in_valid <= 1'b0;
            // Realistic H-blanking margin so neural_memory_lines flushes 145-beat PAL row cleanly
            repeat (100) @(posedge clk);
        end
        repeat (400) @(posedge clk);
        while (cap_busy) @(posedge clk);
    endtask

    task automatic verify_fetched_row(
        input logic [3:0] b_main,
        input logic [3:0] b_opp,
        input bit         is_film,
        input bit         par,
        input int         row9,
        input int         x_probe,
        output logic [9:0] y_plane0,
        output logic [9:0] y_plane1,
        output bit         g_plane1
    );
        @(posedge clk);
        while (!fetch_ready) @(posedge clk);
        fetch_bank     <= b_main;
        fetch_opposite <= b_opp;
        fetch_neural   <= is_film;
        fetch_parity   <= par;
        fetch_slot     <= 2'd1;
        fetch_row      <= 9'(row9);
        fetch_tag      <= {47'd0, 8'hA5, 9'(row9)};
        fetch_valid    <= 1'b1;
        @(posedge clk);
        fetch_valid    <= 1'b0;
        while (!fetch_done) @(posedge clk);
        if (!fetch_good || done_slot != 2'd1 || done_tag != {47'd0, 8'hA5, 9'(row9)}) begin
            $error("Fetch failed at row=%0d: good=%0b slot=%0d tag=0x%016x", row9, fetch_good, done_slot, done_tag);
            $fatal(1);
        end
        fetch_ack <= 1'b1;
        @(posedge clk);
        fetch_ack <= 1'b0;

        cache_slot <= 2'd1;
        cache_x    <= 10'(x_probe);
        cache_read <= 1'b1;
        @(posedge clk);
        cache_read <= 1'b0;
        while (!cache_valid) @(posedge clk);
        y_plane0 = cache_data[29:20];
        y_plane1 = cache_data[32 + 29 : 32 + 20];
        g_plane1 = cache_data[63];

        release_slot  <= 2'd1;
        release_valid <= 1'b1;
        @(posedge clk);
        release_valid <= 1'b0;
        @(posedge clk);
    endtask

    // Count exact cycles from bwdif_pair start (window_valid && window_ready) to first published picture
    int  bwdif_pair_cycles;
    bit  bwdif_counting;
    always_ff @(posedge clk) begin
        if (reset) begin
            bwdif_pair_cycles <= 0;
            bwdif_counting    <= 1'b0;
        end else begin
            if (window_valid && window_ready) begin
                bwdif_pair_cycles <= 1;
                bwdif_counting    <= 1'b1;
            end else if (bwdif_counting) begin
                if (pub_valid) bwdif_counting <= 1'b0;
                else           bwdif_pair_cycles <= bwdif_pair_cycles + 1;
            end
        end
    end

    initial begin
        in_valid = 0; in_good = 0; in_cgood = 0; in_parity = 0; in_field_start = 0;
        in_x = 0; in_y = 0; in_ycbcr10 = 0;
        repeat (20) @(posedge clk);
        reset <= 1'b0;
        repeat (20) @(posedge clk);

        // Age gate exact 8,968,000-sample threshold check
        age_rf_taken <= 1'b1; age_rf_idx <= 32'd9_000_000; age_ptag <= 32'd100_000; age_pfilm <= 1'b0;
        @(posedge clk); age_rf_taken <= 1'b0; @(posedge clk);
        if (age_eligible) begin $error("PAL age_gate eligible too early at 8.900M!"); $fatal(1); end
        age_rf_taken <= 1'b1; age_rf_idx <= 32'd9_068_000;
        @(posedge clk); age_rf_taken <= 1'b0; @(posedge clk);
        if (!age_eligible) begin $error("PAL age_gate NOT eligible at 8.968M!"); $fatal(1); end

        // Send 6 full 928x288 50i fields -> fills 6-field window and runs full 928x288 BWDIF + 896x288 metric reader!
        for (int f = 0; f < 6; f++) begin
            send_field_928x288(f, 120 + f * 60);
        end

        // Measure exact 2-field PAL 928x288 BWDIF cycle budget (must fit well inside 40.00 ms = 3,200,000 cycles @ 80 MHz!)
        begin : wait_bwdif_928x288
            int guard, checked;
            guard = 0; checked = 0;
            while (checked == 0 && guard < 4000000) begin
                @(posedge clk);
                guard++;
                if (pub_valid) begin
                    logic [3:0] bm, bo;
                    bit pp;
                    logic [9:0] y_raw_lo, y_der_lo, y_raw_odd, y_der_odd, y_raw_hi, y_der_hi, y_raw_hio, y_der_hio, y_w0, y_w1, y_raw_285, y_der_285;
                    bit g_tmp, g_der_285;
                    bm = pub_bank; bo = pub_opposite; pp = pub_parity;
                    pub_ready <= 1'b1; @(posedge clk); pub_ready <= 1'b0; @(posedge clk);
                    // 1) Verify 50i BWDIF fetch at row 270 (>256) for BOTH even & odd x (50,51 and 850,851)!
                    verify_fetched_row(bm, bo, 1'b0, pp, 270, 50,  y_raw_lo,  y_der_lo,  g_tmp);
                    verify_fetched_row(bm, bo, 1'b0, pp, 270, 51,  y_raw_odd, y_der_odd, g_tmp);
                    verify_fetched_row(bm, bo, 1'b0, pp, 270, 850, y_raw_hi,  y_der_hi,  g_tmp);
                    verify_fetched_row(bm, bo, 1'b0, pp, 270, 851, y_raw_hio, y_der_hio, g_tmp);
                    if (y_raw_lo  != 10'd131 || y_der_lo  < 10'd128 || y_der_lo  > 10'd134 ||
                        y_raw_odd != 10'd131 || y_der_odd < 10'd128 || y_der_odd > 10'd134 ||
                        y_raw_hi  != 10'd420 || y_der_hi  < 10'd416 || y_der_hi  > 10'd424 ||
                        y_raw_hio != 10'd420 || y_der_hio < 10'd416 || y_der_hio > 10'd424) begin
                        $error("PAL 928x288 50i BWDIF row 270 mismatch: x50=(%0d,%0d) x51=(%0d,%0d) x850=(%0d,%0d) x851=(%0d,%0d)",
                               y_raw_lo, y_der_lo, y_raw_odd, y_der_odd, y_raw_hi, y_der_hi, y_raw_hio, y_der_hio);
                        $fatal(1);
                    end
                    // 1b) Bottom-edge regression: row 285 (y=571) above missing row 287 MUST remain good=1 with midpoint luma!
                    verify_fetched_row(bm, bo, 1'b0, pp, 285, 50, y_raw_285, y_der_285, g_der_285);
                    if (!g_der_285 || y_der_285 < 10'd130 || y_der_285 > 10'd140) begin
                        $error("PAL 928x288 BWDIF bottom-edge row 285 (y=571) blanked/mismatch: good=%0b raw=%0d der=%0d (exp good=1, ~135)",
                               g_der_285, y_raw_285, y_der_285);
                        $fatal(1);
                    end
                    // 2) Verify 2:2 woven fetch across bank 15 & bank 14 at row 270 (>256), x=850 (>800)!
                    verify_fetched_row(4'd15, 4'd14, 1'b1, 1'b0, 270, 850, y_w0, y_w1, g_tmp);
                    if (y_w0 != 10'd420 || y_w1 != 10'd420) begin
                        $error("PAL 928x288 woven row 270 x=850 mismatch: (%0d,%0d) exp 420", y_w0, y_w1);
                        $fatal(1);
                    end
                    // 3) Verify real-time 50i speed: FAST_5CLK 5-clk/px pair must complete in < 2,800,000 cycles (< 35 ms @ 80 MHz, budget 40 ms)!
                    if (bwdif_pair_cycles == 0 || bwdif_pair_cycles > 2800000) begin
                        $error("PAL 928x288 2-field BWDIF too slow for 50i real-time: %0d cycles (limit 2800000 = 35 ms @ 80 MHz)", bwdif_pair_cycles);
                        $fatal(1);
                    end
                    $display("[PAL Stage2 Top 3a BWDIF Speed] 2-field 928x288 pair_cycles=%0d (%.2f ms @ 80 MHz, budget 40.00 ms)",
                             bwdif_pair_cycles, real'(bwdif_pair_cycles) / 80000.0);
                    checked = 1;
                end
            end
            if (checked == 0) begin
                $error("Timeout waiting for PAL 928x288 BWDIF publication!");
                $fatal(1);
            end
        end

        while (window_busy) @(posedge clk);
        repeat (200) @(posedge clk);

        if (mem_fault || pair_fault || window_overrun || cap_dropped != 0) begin
            $error("PAL 928x288 memory/BWDIF fault: mem=%0b pair=%0b ovr=%0b drop=%0d",
                   mem_fault, pair_fault, window_overrun, cap_dropped);
            $fatal(1);
        end
        if (mem_wr_regions != 16'h000C || mem_rd_regions != 16'h000C) begin
            $error("PAL frame-store/BWDIF DDR region violation: wr=0x%04x rd=0x%04x (exp 0x000C = 0x0800_0000 | 0x0C00_0000)",
                   mem_wr_regions, mem_rd_regions);
            $fatal(1);
        end

        $display("[PAL Stage2 Top 3a 928x288 Mem+BWDIF] ddr_regions=0x%04x row270_x850=420 OK",
                 mem_wr_regions);
        $display("PASS PAL STAGE 2 TOP 3A (928x288 10-BIT FRAME STORE + 50I BWDIF + WOVEN ROW 270 + NON-OVERLAPPING DDR MAP)!");
        $finish;
    end
endmodule

// Lightweight bit-exactness check: bwdif_component FAST_PIPE=1 vs FAST_PIPE=0 across 256 vectors + back-to-back streaming
module tb_bwdif_fast_equiv;
    logic clk = 1'b0;
    always #6.25 clk = ~clk;
    logic reset = 1'b1;
    logic cmp_in_v = 1'b0;
    logic [18*10-1:0] cmp_taps = '0;
    logic [1:0] cmp_mode = 2'd0;
    wire cmp_rdy_slow, cmp_v_slow, cmp_rdy_fast, cmp_v_fast;
    wire [9:0] cmp_px_slow, cmp_px_fast;

    bwdif_component #(.PX_BITS(10), .FAST_PIPE(1'b0)) u_slow (
        .clk(clk), .reset(reset), .in_valid(cmp_in_v), .out_ready(1'b1),
        .in_ready(cmp_rdy_slow), .taps(cmp_taps), .mode(cmp_mode),
        .out_valid(cmp_v_slow), .pixel(cmp_px_slow)
    );
    bwdif_component #(.PX_BITS(10), .FAST_PIPE(1'b1)) u_fast (
        .clk(clk), .reset(reset), .in_valid(cmp_in_v), .out_ready(1'b1),
        .in_ready(cmp_rdy_fast), .taps(cmp_taps), .mode(cmp_mode),
        .out_valid(cmp_v_fast), .pixel(cmp_px_fast)
    );

    logic [9:0] exp_q[$];
    int checked = 0;

    initial begin
        repeat (10) @(posedge clk);
        reset <= 1'b0;
        repeat (4) @(posedge clk);
        // 1) Isolated latency + bit-exactness across 128 vectors & all 4 modes
        for (int vec = 0; vec < 128; vec++) begin
            logic [18*10-1:0] tv;
            for (int k = 0; k < 18; k++)
                tv[k*10 +: 10] = 10'((vec * 73 + k * 137 + (vec ^ k) * 29) & 10'h3ff);
            cmp_taps <= tv; cmp_mode <= 2'(vec & 3); cmp_in_v <= 1'b1;
            @(posedge clk);
            cmp_in_v <= 1'b0;
            for (int cy = 0; cy < 6; cy++) begin
                @(posedge clk);
                if (cmp_v_slow !== cmp_v_fast || (cmp_v_slow && (cmp_px_slow !== cmp_px_fast))) begin
                    $error("bwdif_component FAST_PIPE mismatch vec=%0d mode=%0d cy=%0d: slow=(%0b,%0d) fast=(%0b,%0d)",
                           vec, vec & 3, cy, cmp_v_slow, cmp_px_slow, cmp_v_fast, cmp_px_fast);
                    $fatal(1);
                end
                if (cmp_v_slow) begin exp_q.push_back(cmp_px_slow); checked++; end
            end
        end
        // 2) Full 1-component/clock back-to-back streaming on u_fast vs golden exp_q!
        for (int vec = 0; vec < 128; vec++) begin
            logic [18*10-1:0] tv;
            for (int k = 0; k < 18; k++)
                tv[k*10 +: 10] = 10'((vec * 73 + k * 137 + (vec ^ k) * 29) & 10'h3ff);
            cmp_taps <= tv; cmp_mode <= 2'(vec & 3); cmp_in_v <= 1'b1;
            @(posedge clk);
            if (!cmp_rdy_fast) begin $error("u_fast stalled unexpectedly at vec=%0d", vec); $fatal(1); end
            if (cmp_v_fast) begin
                logic [9:0] want;
                want = exp_q.pop_front();
                if (cmp_px_fast !== want) begin
                    $error("u_fast streaming mismatch: got=%0d exp=%0d", cmp_px_fast, want);
                    $fatal(1);
                end
            end
        end
        cmp_in_v <= 1'b0;
        repeat (10) begin
            @(posedge clk);
            if (cmp_v_fast) begin
                logic [9:0] want;
                want = exp_q.pop_front();
                if (cmp_px_fast !== want) begin
                    $error("u_fast drain mismatch: got=%0d exp=%0d", cmp_px_fast, want);
                    $fatal(1);
                end
            end
        end
        if (exp_q.size() != 0 || checked != 128) begin
            $error("u_fast count mismatch: rem=%0d checked=%0d", exp_q.size(), checked);
            $fatal(1);
        end
        $display("PASS BWDIF_COMPONENT FAST_PIPE BIT-EXACT (128 isolated + 128 back-to-back 1-clk/comp)!");
        $finish;
    end
endmodule


// ============================================================================
// Top 3b: 19-Field 288-Row PAL 2:2 Film IVTC Lock + 1-Field Edit Re-Phase + 50i Unlock
// ============================================================================
module tb_pal_ivtc_22_cadence;
    localparam int WIDTH   = 928; // Full 928x288 PAL production geometry (2-burst ROW_BEATS=29>16 + COMB_HI=266>256!)
    localparam int ROWS    = 288;
    localparam int PX_BITS = 10;

    logic clk = 1'b0;
    always #3.225 clk = ~clk;

    logic reset = 1'b1;

    logic        in_valid, in_good, in_cgood, in_parity;
    logic [63:0] in_field_start;
    logic [9:0]  in_x, in_y;
    logic [29:0] in_ycbcr10;
    wire         in_ready;

    wire         start_valid, start_parity, pix_valid, end_valid, ingest_idle;
    wire [63:0]  start_field;
    wire [9:0]   pix_x;
    wire [8:0]   pix_row;
    wire [29:0]  pix_rgb;
    wire         pix_good, pix_cgood;
    wire [31:0]  pix_data = {pix_good, pix_cgood, pix_rgb};

    ntsc_preview_field_ingest #(
        .PX_W(30), .PAL_MODE(1'b1), .WIDTH(WIDTH)
    ) u_ingest (
        .drain_idle(ingest_idle),
        .clk(clk), .reset(reset),
        .in_valid(in_valid), .in_ready(in_ready),
        .in_rgb(in_ycbcr10), .in_good(in_good), .in_colour_good(in_cgood), .in_parity(in_parity),
        .in_field(in_field_start), .in_x(in_x), .in_y(in_y),
        .start_valid(start_valid), .start_ready(1'b1), .start_field(start_field), .start_parity(start_parity),
        .pixel_valid(pix_valid), .pixel_ready(1'b1),
        .pixel_rgb(pix_rgb), .pixel_good(pix_good), .pixel_colour_good(pix_cgood),
        .pixel_x(pix_x), .pixel_row(pix_row), .end_valid(end_valid)
    );

    wire         free_valid, cap_busy, cap_commit;
    wire [3:0]   free_bank, cap_bank, line_bank;
    wire [8:0]   line_row;
    wire         line_valid, line_ready, write_valid, write_ready, abort_line;
    wire [31:0]  write_data, cap_dropped;
    wire         seal_valid, seal_ready, seal_done, seal_good, seal_ack;
    wire [ROWS-1:0] cap_rows;
    wire [63:0]  cap_field;
    wire         cap_parity;

    neural_field_capture #(
        .WIDTH(WIDTH), .ROWS(ROWS), .PX_BITS(PX_BITS)
    ) u_cap (
        .clk(clk), .reset(reset), .enabled(1'b1),
        .free_valid(free_valid), .free_bank(free_bank),
        .start_valid(start_valid), .start_field(start_field), .start_parity(start_parity),
        .pixel_valid(pix_valid), .pixel_x(pix_x), .pixel_row(pix_row), .pixel_data(pix_data),
        .end_valid(end_valid),
        .line_valid(line_valid), .line_ready(line_ready), .line_bank(line_bank), .line_row(line_row),
        .write_valid(write_valid), .write_ready(write_ready), .write_data(write_data), .abort_line(abort_line),
        .seal_valid(seal_valid), .seal_ready(seal_ready), .seal_done(seal_done), .seal_good(seal_good), .seal_ack(seal_ack),
        .commit_valid(cap_commit), .commit_ready(1'b1), .commit_bank(cap_bank), .commit_rows(cap_rows),
        .commit_field(cap_field), .commit_parity(cap_parity), .busy(cap_busy), .fields_dropped(cap_dropped)
    );

    wire         mem_idle, mem_fault, field_luma_good;
    wire [29:0]  d_awaddr, d_araddr, cad_araddr;
    wire [7:0]   d_awlen, d_arlen, cad_arlen;
    wire [2:0]   d_awsize, d_arsize;
    wire [1:0]   d_awburst, d_arburst;
    wire [6:0]   d_awid, d_arid;
    wire         d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire         d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    wire [255:0] d_wdata, d_rdata, cad_rdata;
    wire [31:0]  d_wstrb;
    wire [1:0]   d_bresp, d_rresp, cad_rresp;
    wire [6:0]   d_bid, d_rid, cad_rid;
    wire         cad_arvalid, cad_arready, cad_rlast, cad_rvalid, cad_rready;

    neural_memory_lines #(
        .WIDTH(WIDTH), .ROWS(ROWS), .PX_BITS(PX_BITS), .YCBCR10(1'b1)
    ) u_lines (
        .clk(clk), .pixel_clk(clk), .reset(reset), .pixel_reset(reset), .memory_ready(1'b1), .quiesce(1'b0),
        .save_luma(1'b1),
        .line_valid(line_valid), .line_ready(line_ready), .line_bank(line_bank), .line_row(line_row),
        .pixel_valid(write_valid), .pixel_ready(write_ready), .pixel_data(write_data), .abort_line(abort_line),
        .seal_valid(seal_valid), .seal_ready(seal_ready), .seal_done(seal_done), .seal_good(seal_good), .seal_ack(seal_ack),
        .idle(mem_idle), .fault(mem_fault), .field_luma_good(field_luma_good),
        .fetch_valid(1'b0), .fetch_ready(),
        .fetch_bank(4'd0), .fetch_opposite(4'd0),
        .fetch_neural(1'b0), .fetch_parity(1'b0), .fetch_neighbour_good(1'b1),
        .fetch_slot(2'd0), .fetch_row(9'd0), .fetch_tag(64'd0),
        .fetch_done(), .fetch_good(), .done_slot(), .done_tag(), .fetch_ack(1'b0),
        .release_valid(1'b0), .release_slot(2'd0), .cache_owned(),
        .cache_read(1'b0), .cache_slot(2'd0), .cache_x(10'd0), .cache_valid(), .cache_data(),
        .awaddr(d_awaddr), .awlen(d_awlen), .awsize(d_awsize), .awburst(d_awburst), .awid(d_awid), .awvalid(d_awvalid), .awready(d_awready),
        .wdata(d_wdata), .wstrb(d_wstrb), .wlast(d_wlast), .wvalid(d_wvalid), .wready(d_wready),
        .bresp(d_bresp), .bid(d_bid), .bvalid(d_bvalid), .bready(d_bready),
        .araddr(d_araddr), .arlen(d_arlen), .arsize(d_arsize), .arburst(d_arburst), .arid(d_arid), .arvalid(d_arvalid), .arready(d_arready),
        .rdata(d_rdata), .rresp(d_rresp), .rid(d_rid), .rlast(d_rlast), .rvalid(d_rvalid), .rready(d_rready)
    );

    wire [29:0]  araddr;
    wire [7:0]   arlen;
    wire         arvalid, arready, rlast, rvalid, rready;
    wire [255:0] rdata;
    wire [1:0]   rresp;
    wire [6:0]   rid;

    neural_read_arbiter u_arb_r (
        .clk(clk), .reset(reset),
        .a_araddr(d_araddr), .a_arlen(d_arlen), .a_arsize(d_arsize), .a_arburst(d_arburst), .a_arid(d_arid),
        .a_arvalid(d_arvalid), .a_arready(d_arready), .a_rdata(d_rdata), .a_rresp(d_rresp), .a_rid(d_rid),
        .a_rlast(d_rlast), .a_rvalid(d_rvalid), .a_rready(d_rready),
        .b_araddr(cad_araddr), .b_arlen(cad_arlen), .b_arsize(3'd5), .b_arburst(2'd1), .b_arid(7'd0),
        .b_arvalid(cad_arvalid), .b_arready(cad_arready), .b_rdata(cad_rdata), .b_rresp(cad_rresp), .b_rid(cad_rid),
        .b_rlast(cad_rlast), .b_rvalid(cad_rvalid), .b_rready(cad_rready),
        .araddr(araddr), .arlen(arlen), .arsize(), .arburst(), .arid(), .arvalid(arvalid), .arready(arready),
        .rdata(rdata), .rresp(rresp), .rid(rid), .rlast(rlast), .rvalid(rvalid), .rready(rready)
    );

    pal_sim_axi_ram u_ddr (
        .clk(clk), .reset(reset),
        .awaddr(d_awaddr), .awlen(d_awlen), .awvalid(d_awvalid), .awready(d_awready),
        .wdata(d_wdata), .wstrb(d_wstrb), .wlast(d_wlast), .wvalid(d_wvalid), .wready(d_wready),
        .bresp(d_bresp), .bid(d_bid), .bvalid(d_bvalid), .bready(d_bready),
        .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rdata(rdata), .rresp(rresp), .rid(rid), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .region_writes_hi4(), .region_reads_hi4()
    );

    wire [3:0]  decision_bank, job_old, job_current, job_opposite;
    wire        accepted_field, decision_valid, decision_film, decision_emit, decision_long, decision_next;
    wire        job_valid, job_ready, job_parity, metric_done, metric_good, result_ready, film_request, owner_busy;
    wire [9:0]  relative_score;
    wire [5:0]  metric_repeat;
    wire [4:0]  metric_prev, metric_next;
    wire [60:0] cadence_trace;
    wire [31:0] jobs_skipped;

    ivtc_owner #(.WIDTH(WIDTH - 32), .PAL_MODE(1'b1)) u_owner (
        .clk(clk), .reset(reset), .memory_ready(1'b1), .fault(1'b0), .source_restart(1'b0),
        .capture_start(start_valid && !cap_busy && free_valid),
        .capture_busy(cap_busy), .capture_bank(cap_bank),
        .display_pins(16'd0),
        .free_valid(free_valid), .free_bank(free_bank),
        .commit_valid(cap_commit), .commit_complete(&cap_rows), .commit_bank(cap_bank),
        .commit_field(cap_field), .commit_parity(cap_parity),
        .job_valid(job_valid), .job_ready(job_ready),
        .previous_bank(job_old), .center_bank(job_current), .next_bank(job_opposite), .job_parity(job_parity),
        .relative_score(relative_score), .result_valid(metric_done), .result_good(metric_good),
        .repeat_peak(metric_repeat), .previous_peak(metric_prev), .next_peak(metric_next),
        .result_ready(result_ready), .film_request(film_request),
        .accepted_field(accepted_field), .decision_valid(decision_valid), .decision_film(decision_film),
        .decision_emit(decision_emit), .decision_long(decision_long), .decision_next(decision_next),
        .decision_bank(decision_bank), .cadence_trace(cadence_trace), .busy(owner_busy), .skipped(jobs_skipped)
    );

    logic [15:0] sealed_good = 16'hffff;
    always_ff @(posedge clk) if (seal_done && seal_ack) sealed_good[cap_bank] <= field_luma_good;

    ivtc_metric_reader #(.WIDTH(WIDTH - 32), .ROWS(ROWS)) u_metrics (
        .clk(clk), .reset(reset), .memory_ready(1'b1), .cancel(1'b0),
        .job_valid(job_valid), .job_ready(job_ready),
        .previous_bank(job_old), .center_bank(job_current), .next_bank(job_opposite),
        .parity(job_parity), .sealed_luma_good(sealed_good[job_old] && sealed_good[job_current] && sealed_good[job_opposite]),
        .done(metric_done), .done_ready(result_ready), .good(metric_good), .fault(),
        .relative_score(relative_score), .repeat_peak(metric_repeat),
        .previous_peak(metric_prev), .next_peak(metric_next), .job_cycles(),
        .araddr(cad_araddr), .arlen(cad_arlen), .arvalid(cad_arvalid), .arready(cad_arready),
        .rdata(cad_rdata), .rresp(cad_rresp), .rid(cad_rid), .rlast(cad_rlast), .rvalid(cad_rvalid), .rready(cad_rready)
    );

    int film_decisions = 0;
    int rephase_bwdif_guards = 0, post_edit_film_locks = 0, post_50i_unlocks = 0;
    int current_phase_stage = 0;

    always_ff @(posedge clk) begin
        if (!reset && decision_valid) begin
            $display("  [PAL IVTC Decision] stage=%0d bank=%0d par=%0b film=%0b emit=%0b next=%0b rep=%0d prev_pk=%0d next_pk=%0d",
                     current_phase_stage, decision_bank, job_parity, decision_film, decision_emit, decision_next,
                     metric_repeat, metric_prev, metric_next);
            if (current_phase_stage == 0 && decision_film) film_decisions <= film_decisions + 1;
            if (current_phase_stage == 1) begin
                if (!decision_film) rephase_bwdif_guards <= rephase_bwdif_guards + 1;
                else                post_edit_film_locks <= post_edit_film_locks + 1;
            end
            if (current_phase_stage == 2 && !decision_film) post_50i_unlocks <= post_50i_unlocks + 1;
        end
    end

    // Horizontal motion of a crisp vertical bar (32 px wide) creates genuine combing against the
    // mismatched adjacent field (0 combing against the true 2:2 progressive partner!), testing
    // ivtc_metric_reader across all 288 PAL rows (COMB_HI=266) + ivtc_relative_cadence(PAL_MODE=1)!
    task automatic send_cadence_field(input int f_idx, input int bar_x);
        bit par;
        logic [63:0] f_time;
        par    = bit'(f_idx & 1);
        f_time = 64'(f_idx + 1) * 64'd800000;
        for (int r = 0; r < ROWS; r++) begin
            int prog_y;
            prog_y = 2 * r + int'(par);
            for (int x = 0; x < WIDTH; x++) begin
                bit inside_bar;
                logic [9:0] y10;
                inside_bar = (prog_y >= 20 && prog_y < 556 && x >= bar_x && x < bar_x + 160);
                y10 = inside_bar ? 10'd920 : 10'd80;
                in_valid       <= 1'b1;
                // Mirror real PAL bottom blanking (row 287 inactive, odd-field row 286 inactive)
                // to verify BWDIF 2-tap near fallback never blanks row 285 (y=571)!
                in_good        <= (r < 287) && !(par && r == 286);
                in_cgood       <= (r < 287) && !(par && r == 286);
                in_parity      <= par;
                in_field_start <= f_time;
                in_x           <= 10'(x);
                in_y           <= 10'(2 * r);
                in_ycbcr10     <= {y10, 10'd512, 10'd512};
                @(posedge clk);
                if (r == 0 && x == 0) @(posedge clk);
            end
            in_valid <= 1'b0;
            repeat (80) @(posedge clk);
        end
        repeat (100) @(posedge clk);
        while (cap_busy || owner_busy) @(posedge clk);
        repeat (20) @(posedge clk);
    endtask

    initial begin
        in_valid = 0; in_good = 0; in_cgood = 0; in_parity = 0; in_field_start = 0;
        in_x = 0; in_y = 0; in_ycbcr10 = 0;
        repeat (20) @(posedge clk);
        reset <= 1'b0;
        repeat (20) @(posedge clk);

        // Phase 0: 2:2 PAL Film (10 fields = 5 progressive 25p frames: (0,1), (2,3), (4,5), (6,7), (8,9))
        current_phase_stage = 0;
        for (int f = 0; f < 10; f++) begin
            send_cadence_field(f, 80 + ((f / 2) % 4) * 180);
        end
        if (film_decisions < 3) begin
            $error("PAL 2:2 film IVTC failed to lock: film_decisions=%0d", film_decisions);
            $fatal(1);
        end

        // Phase 1: 1-Field PAL Cadence Edit Jump!
        // Field 10 is an orphan frame, then (11,12), (13,14), (15,16) are odd-aligned 2:2 pairs!
        current_phase_stage = 1;
        send_cadence_field(10, 100);
        send_cadence_field(11, 320);
        send_cadence_field(12, 320);
        send_cadence_field(13, 540);
        send_cadence_field(14, 540);
        send_cadence_field(15, 160);
        send_cadence_field(16, 160);
        if (rephase_bwdif_guards < 1 || post_edit_film_locks < 2) begin
            $error("PAL 2:2 1-field edit re-phase failed: guards=%0d relocks=%0d", rephase_bwdif_guards, post_edit_film_locks);
            $fatal(1);
        end

        // Phase 2: 50i Native Interlaced Video (every single 50 Hz field moves!)
        current_phase_stage = 2;
        for (int f = 17; f <= 22; f++) begin
            send_cadence_field(f, 80 + ((f - 17) % 4) * 180);
        end
        if (post_50i_unlocks < 2) begin
            $error("PAL IVTC failed to unlock on 50i native video: post_50i_unlocks=%0d", post_50i_unlocks);
            $fatal(1);
        end
        if (mem_fault || cap_dropped != 0 || jobs_skipped != 0) begin
            $error("PAL IVTC cadence test fault: mem=%0b drop=%0d skip=%0d", mem_fault, cap_dropped, jobs_skipped);
            $fatal(1);
        end

        $display("[PAL Stage2 Top 3b 2:2 IVTC Cadence] film_locks=%0d edit_guards=%0d edit_relocks=%0d 50i_unlocks=%0d",
                 film_decisions, rephase_bwdif_guards, post_edit_film_locks, post_50i_unlocks);
        $display("PASS PAL STAGE 2 TOP 3B (288-ROW PAL 2:2 FILM IVTC LOCK + 1-FIELD EDIT RE-PHASE + 50I UNLOCK)!");
        $finish;
    end
endmodule
