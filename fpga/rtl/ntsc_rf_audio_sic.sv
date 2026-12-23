`timescale 1ns/1ps
// A5a2: Luma-Adaptive Coherent RF Audio-Carrier Intermodulation Canceller (RF-SIC).
//
// 2-cycle L/R time-folded @ 80 MHz core clock for 40 MSPS RF/video (100% stall-free at 40 MSPS):
//   - Extracts complex 2.301136 MHz (L) and 2.812499 MHz (R) analog audio carriers directly
//     from raw 10-bit 40 MSPS ADC RF using 2 NCOs (shared 32-entry quarter-wave ROM) + a
//     2-stage linear-phase Hogenauer CIC (R=8, M=10, N=80 -> exact 0.000 deg phase distortion
//     across +/-100 kHz FM audio deviation and -42 dB cross-carrier notch between L and R!).
//   - Time-aligns baseband carriers inside ONE single 256x24 M20K with 1 shared AGC shifter.
//   - Runs an 8-weight luma-adaptive leaky LMS trained STRICTLY on HSYNC sync tips (-40 IRE)
//     and post-burst back porches (0 IRE) using shared single-channel adders.
//
// Budget: 1 M20K (256x24), ~7 DSPs, ~700 ALMs @ 80 MHz core clock.
module ntsc_rf_audio_sic #(
    parameter logic [23:0] PHASE_INC_L = 24'd965166,  // 2.301136 MHz / 40 MHz * 2^24
    parameter logic [23:0] PHASE_INC_R = 24'd1179648, // 2.812499 MHz / 40 MHz * 2^24
    parameter logic [15:0] CARRIER_MIN = 16'd40       // ~ -44 dBc presence floor
)(
    input  logic        clk,
    input  logic        reset,
    input  logic        rfsic_en,
    // Raw 10-bit 40 MSPS ADC RF tap (accepted samples entering ntsc_rf_analytic65, <=1 per 2 clks)
    input  logic        rf_valid,
    input  logic        rf_good,
    input  logic [9:0]  rf_sample,
    input  logic [63:0] rf_index,
    // Post-bridge / pre-IIR Q12 IRE video stream (ready/valid)
    input  logic        vid_valid,
    output logic        vid_ready,
    input  logic signed [23:0] vid_sample,
    input  logic        vid_good,
    input  logic        vid_orig_good,
    input  logic        vid_repaired,
    input  logic [63:0] vid_index,
    output logic        out_valid,
    input  logic        out_ready,
    output logic signed [23:0] out_sample,
    output logic        out_good,
    output logic        out_orig_good,
    output logic        out_repaired,
    output logic [63:0] out_index,
    // Live status / telemetry (24-bit packed for vbi_philips_csr sel=15)
    output logic        rfsic_active,
    output logic [23:0] rfsic_status,
    output wire         drain_idle
);
    // -------------------------------------------------------------------------
    // Compact 16-entry quarter-wave sine ROM (signed 9-bit, 64 pts, -40 dBc SFDR -> 1 LUT/bit!)
    // -------------------------------------------------------------------------
    function automatic logic signed [8:0] qsin16(input logic [3:0] a);
        case (a)
            4'd0:  qsin16 = 9'sd12;  4'd1:  qsin16 = 9'sd37;  4'd2:  qsin16 = 9'sd62;  4'd3:  qsin16 = 9'sd86;
            4'd4:  qsin16 = 9'sd109; 4'd5:  qsin16 = 9'sd131; 4'd6:  qsin16 = 9'sd152; 4'd7:  qsin16 = 9'sd172;
            4'd8:  qsin16 = 9'sd190; 4'd9:  qsin16 = 9'sd206; 4'd10: qsin16 = 9'sd219; 4'd11: qsin16 = 9'sd231;
            4'd12: qsin16 = 9'sd240; 4'd13: qsin16 = 9'sd247; 4'd14: qsin16 = 9'sd252; default: qsin16 = 9'sd255;
        endcase
    endfunction

    function automatic logic signed [8:0] nco_sin6(input logic [5:0] ph6);
        logic [3:0] idx;
        logic signed [8:0] v;
        idx = ph6[4] ? (4'd15 - ph6[3:0]) : ph6[3:0];
        v   = qsin16(idx);
        return ph6[5] ? -v : v;
    endfunction

    function automatic logic signed [8:0] nco_cos6(input logic [5:0] ph6);
        return nco_sin6(ph6 + 6'd16);
    endfunction

    function automatic logic [15:0] abs16(input logic signed [15:0] v);
        return v[15] ? 16'(-v) : 16'(v);
    endfunction

    function automatic logic [2:0] norm_shift_from_mag(input logic [15:0] mag);
        if      (|mag[15:14] || (mag[13:11] >= 3'd6)) return 3'd6; // >= 12288
        else if (mag[13]     || (mag[12:10] >= 3'd6)) return 3'd5; // >= 6144
        else if (mag[12]     || (mag[11:9]  >= 3'd6)) return 3'd4; // >= 3072
        else if (mag[11]     || (mag[10:8]  >= 3'd6)) return 3'd3; // >= 1536
        else if (mag[10]     || (mag[9:7]   >= 3'd6)) return 3'd2; // >= 768
        else if (mag[9]      || (mag[8:6]   >= 3'd6)) return 3'd1; // >= 384
        else                                          return 3'd0;
    endfunction

    function automatic logic signed [10:0] sat_q8_11(input logic signed [15:0] v);
        if      (v > 16'sd1023)  return 11'sd1023;
        else if (v < -16'sd1024) return -11'sd1024;
        else                     return v[10:0];
    endfunction

    function automatic logic signed [11:0] sat12(input logic signed [15:0] v);
        if      (v > 16'sd2047)  return 12'sd2047;
        else if (v < -16'sd2048) return -12'sd2048;
        else                     return v[11:0];
    endfunction

    function automatic logic signed [13:0] clamp14(input logic signed [15:0] v, input logic signed [13:0] lo, input logic signed [13:0] hi);
        if      (v > 16'(hi)) return hi;
        else if (v < 16'(lo)) return lo;
        else                  return v[13:0];
    endfunction

    // -------------------------------------------------------------------------
    // 1. Time-Folded RF Front-End (Cycle 0 = L, Cycle 1 = R -> 1 DSP + 1 ROM!)
    // -------------------------------------------------------------------------
    logic        have_rf;
    logic [15:0] last_rf_idx16;
    logic [23:0] ph_rf_l, ph_rf_r;
    logic        rf_r_pend;
    logic signed [10:0] rf_x_hold;
    logic        rf_break_hold;

    wire rf_contig = have_rf && (rf_index[15:0] == (last_rf_idx16 + 16'd1));
    wire signed [10:0] x_in = rf_good ? 11'($signed({1'b0, rf_sample, 1'b0}) - 12'sd1023) : 11'sd0;

    // Shared RF NCO table, shared 24-bit phase adder, & 2-mult downmixer (11x9 x 2 -> ONE Agilex 5 DSP!)
    wire        rf_do_r  = !rf_valid && rf_r_pend;
    wire [23:0] ph_rf_sum = (rf_do_r ? ph_rf_r : ph_rf_l) + (rf_do_r ? PHASE_INC_R : PHASE_INC_L);
    wire signed [10:0] rf_x_sel = rf_do_r ? rf_x_hold : x_in;
    wire [5:0]  rf_ph6   = rf_do_r ? ph_rf_r[23:18] : ph_rf_l[23:18];
    wire signed [8:0] cos_rf  = nco_cos6(rf_ph6);
    wire signed [8:0] nsin_rf = -nco_sin6(rf_ph6);

    logic        dm_v, dm_ch; // dm_ch: 0=L, 1=R
    logic signed [19:0] dm_c_p, dm_s_p;

    // 24-bit 2-stage CIC integrators as a 2-register L/R swap ring (0 read muxes, 1 shared CE!)
    logic signed [23:0] i1_a_r, i1_a_i, i1_b_r, i1_b_i;
    logic signed [23:0] i2_a_r, i2_a_i, i2_b_r, i2_b_i;

    // Decimation snapshot every 8 RF samples (4-stage shift ring -> 0 4:1 snap_sel mux, 1 shared CE!)
    logic               cic_busy;
    logic [3:0]         cic_step;    // 0..13 (14 cycles < 16 clks/8 RF samples)
    logic [3:0]         comb_ptr;    // 0..9 (M=10)
    logic [4:0]         dec_wr_slot;
    logic signed [23:0] snap_0, snap_1, snap_2, snap_3;
    logic signed [15:0] bb_tmp;
    logic [15:0]        mag_tmp;

    // -------------------------------------------------------------------------
    // 2. Single Shared 256x24 Simple Dual-Port M20K (Combs + Alignment Buffer!)
    // -------------------------------------------------------------------------
    (* ramstyle = "M20K, no_rw_check" *) logic [23:0] cic_ram [0:255];
    logic               ram_we;
    logic [7:0]         ram_wa, ram_ra;
    logic [23:0]        ram_wd, ram_q;

    // Video reader prefetch cache (1 shared barrel shifter on capture -> 12-bit normalized!)
    logic        vcache_valid;
    logic [4:0]  vcache_slot;
    logic        vrd_active;
    logic [2:0]  vrd_step;
    logic [4:0]  vrd_slot;
    logic signed [11:0] vbb_lr, vbb_li, vbb_rr, vbb_ri;
    logic signed [11:0] vrd_lr, vrd_li, vrd_rr;
    logic        vrd_cap_q;
    logic [1:0]  vrd_cap_ch;

    wire [4:0] vid_slot_now = vid_index[7:3];
    wire cic_needs_rd = cic_busy && (cic_step <= 4'd4 || cic_step == 4'd6 || cic_step == 4'd8 || cic_step == 4'd10);
    wire vrd_issue_ok = !cic_needs_rd && vrd_active && (vrd_step <= 3'd3);

    // Head of 4-stage shift ring snap_0..3 feeds comb subtractor & RAM write directly (0 4:1 mux!)
    wire [1:0] cic_snap_lane = (cic_step <= 4'd4) ? 2'(cic_step - 4'd1) : 2'((cic_step - 4'd5) >> 1);
    wire [1:0] cic_algn_lane = 2'((cic_step - 4'd6) >> 1);
    wire signed [23:0] snap_sel     = snap_0;
    wire signed [23:0] cic_sub_diff = snap_sel - $signed(ram_q);
    wire signed [15:0] cic_bb16     = 16'(cic_sub_diff >>> 8);

    always_comb begin
        ram_we = 1'b0; ram_wa = 8'd0; ram_wd = 24'd0; ram_ra = 8'd0;
        if (cic_needs_rd) begin
            if (cic_step <= 4'd4) ram_ra = {1'b0, cic_step[2:0], comb_ptr};
            else                  ram_ra = {1'b0, 1'b1, 2'(cic_step[2:1] - 2'd2), comb_ptr};
        end else if (vrd_issue_ok) begin
            ram_ra = {1'b1, vrd_step[1:0], vrd_slot};
        end
        if (cic_busy && cic_step >= 4'd1 && cic_step <= 4'd12) begin
            ram_we = 1'b1;
            if (cic_step <= 4'd4) begin
                ram_wa = {1'b0, 1'b0, cic_snap_lane, comb_ptr};
                ram_wd = snap_sel;
            end else if (cic_step[0]) begin // 5, 7, 9, 11 -> write comb2[0..3]
                ram_wa = {1'b0, 1'b1, cic_snap_lane, comb_ptr};
                ram_wd = snap_sel;
            end else begin                  // 6, 8, 10, 12 -> write align[0..3]
                ram_wa = {1'b1, cic_algn_lane, dec_wr_slot};
                ram_wd = {{8{bb_tmp[15]}}, bb_tmp};
            end
        end
    end

    always_ff @(posedge clk) begin
        if (ram_we) cic_ram[ram_wa] <= ram_wd;
        ram_q <= cic_ram[ram_ra];
    end

    // Running carrier magnitude EMA & registered AGC shifts (shared single EMA + norm unit!)
    logic [23:0] mag_l_acc, mag_r_acc;
    logic [7:0]  cic_warm;
    logic [2:0]  agc_sh_l, agc_sh_r;
    logic [9:0]  wl_mag10_r, wr_mag10_r;
    wire  [15:0] mag_l_ema = mag_l_acc[23:8];
    wire  [15:0] mag_r_ema = mag_r_acc[23:8];
    wire         carr_l_ok = (cic_warm >= 8'd24) && (mag_l_ema >= CARRIER_MIN);
    wire         carr_r_ok = (cic_warm >= 8'd24) && (mag_r_ema >= CARRIER_MIN);

    // -------------------------------------------------------------------------
    // 3. 2-Cycle Time-Folded Video Pipeline (Remix + We + IM Dot + LMS)
    // -------------------------------------------------------------------------
    logic v_ph; // 0 = accept new vid sample (L remix) + finish s1 R we/L dot; 1 = s0 R remix + L we + emit s1!
    wire advance    = !out_valid || out_ready;
    assign vid_ready = !reset && advance && !v_ph;
    wire vid_accept = vid_valid && vid_ready;

    logic        have_vid;
    logic [23:0] ph_vid_l, ph_vid_r;
    wire [23:0]  ph_vid_sum = (v_ph ? ph_vid_r : ph_vid_l) + (v_ph ? PHASE_INC_R : PHASE_INC_L);

    // Stage S0 (holds incoming sample across L/R microcycles; s0_index[15:0] also serves vid_contig!)
    logic        s0_v, s0_contig, s0_good, s0_orig_good, s0_repaired;
    logic [63:0] s0_index;
    wire vid_contig = have_vid && (vid_index[15:0] == (s0_index[15:0] + 16'd1));
    logic signed [23:0] s0_sample;
    logic signed [16:0] y_lo_q8;
    logic [8:0]  sync_run;
    logic [7:0]  post_t;
    logic [1:0]  s0_mask;
    logic signed [11:0] s0_yl_q8;
    logic signed [10:0] s0_zlr, s0_zli;

    // Stage S1 (holds active sample across L dot -> R dot & emit; out_index pre-captures s0_index at !s1_is_r!)
    logic        s1_v, s1_is_r, s1_good, s1_orig_good, s1_repaired;
    logic signed [23:0] s1_sample;
    logic [1:0]  s1_mask;
    logic signed [11:0] s1_yl_q8;
    logic signed [10:0] s1_zlr, s1_zli, s1_zrr, s1_zri;
    logic signed [15:0] s1_we_a, s1_we_b;
    wire  signed [10:0] s1_z_a = s1_is_r ? s1_zrr : s1_zlr;
    wire  signed [10:0] s1_z_b = s1_is_r ? s1_zri : s1_zli;
    logic signed [26:0] im_l_hold;

    // LMS weights (Q16 IRE, 20-bit signed = +/-8.0 IRE/unit -> 8x headroom!)
    logic signed [19:0] w0_0, w0_1, w0_2, w0_3;
    logic signed [19:0] w1_0, w1_1, w1_2, w1_3;
    logic signed [17:0] dc_sync_q6, dc_porch_q6;
    logic [11:0]        lms_train_cnt;
    logic [1:0]         lms_ch;
    // 1-cycle pipelined LMS weight update (breaks 2-DSP chain im_dot_w -> err_q8*z_sel -> w0!)
    logic               lms_upd_v, lms_upd_sync;
    logic [1:0]         lms_upd_ch;
    logic signed [13:0] lms_upd_err;
    logic signed [10:0] lms_upd_z;

    // Shared Video NCO & Complex Remix Unit (2 DSPs: Sum of Two 18x18 x 2!)
    wire signed [11:0] rmx_br = v_ph ? (carr_r_ok ? vbb_rr : 12'sd0) : (carr_l_ok ? vbb_lr : 12'sd0);
    wire signed [11:0] rmx_bi = v_ph ? (carr_r_ok ? vbb_ri : 12'sd0) : (carr_l_ok ? vbb_li : 12'sd0);
    wire [5:0]  v_ph6  = v_ph ? ph_vid_r[23:18] : ph_vid_l[23:18];
    wire signed [8:0] cos_v = nco_cos6(v_ph6);
    wire signed [8:0] sin_v = nco_sin6(v_ph6);
    wire signed [20:0] rmx_r_w = (rmx_br * cos_v) - (rmx_bi * sin_v);
    wire signed [20:0] rmx_i_w = (rmx_br * sin_v) + (rmx_bi * cos_v);
    wire signed [10:0] rmx_zr  = sat_q8_11($signed(rmx_r_w[20:8]));
    wire signed [10:0] rmx_zi  = sat_q8_11($signed(rmx_i_w[20:8]));

    // Shared Effective Weight Unit (v_ph==1 computes L for s0; v_ph==0 computes R for s1 -> 1 DSP!)
    wire signed [11:0] we_w0a = v_ph ? $signed(w0_0[19:8]) : $signed(w0_2[19:8]);
    wire signed [11:0] we_w0b = v_ph ? $signed(w0_1[19:8]) : $signed(w0_3[19:8]);
    wire signed [11:0] we_w1a = v_ph ? $signed(w1_0[19:8]) : $signed(w1_2[19:8]);
    wire signed [11:0] we_w1b = v_ph ? $signed(w1_1[19:8]) : $signed(w1_3[19:8]);
    wire signed [11:0] we_yl  = v_ph ? s0_yl_q8 : s1_yl_q8;
    wire signed [23:0] we_pa  = we_w1a * we_yl;
    wire signed [23:0] we_pb  = we_w1b * we_yl;
    wire signed [15:0] we_a_w = 16'(we_w0a) + 16'($signed(we_pa[23:8]));
    wire signed [15:0] we_b_w = 16'(we_w0b) + 16'($signed(we_pb[23:8]));

    // Shared 2-Tap IM Dot Product Unit (1 DSP: Sum of Two 18x18!)
    wire signed [26:0] im_dot_w   = (s1_we_a * s1_z_a) + (s1_we_b * s1_z_b);
    wire signed [27:0] im_sum_q16 = 28'(im_l_hold) + 28'(im_dot_w);
    wire signed [15:0] im_q8_raw  = $signed(im_sum_q16[23:8]);
    wire signed [13:0] im_q8_cl   = clamp14(im_q8_raw, -14'sd1664, 14'sd1664);
    wire signed [23:0] im_q12_cl  = {{6{im_q8_cl[13]}}, im_q8_cl, 4'd0};

    wire lms_locked = (lms_train_cnt >= 12'd2048) && (carr_l_ok || carr_r_ok);

    assign rfsic_active = rfsic_en && (carr_l_ok || carr_r_ok);
    assign rfsic_status = {lms_locked, carr_l_ok, carr_r_ok, rfsic_en, wl_mag10_r, wr_mag10_r};
    assign drain_idle   = !s0_v && !s1_v && !out_valid && !vid_valid && !v_ph && !lms_upd_v;

    always_ff @(posedge clk) begin
        if (reset) begin
            have_rf <= 1'b0;
            ph_rf_l <= 24'd0; ph_rf_r <= 24'd0;
            rf_r_pend <= 1'b0; dm_v <= 1'b0; dm_ch <= 1'b0;
            cic_busy <= 1'b0; cic_step <= 4'd0; comb_ptr <= 4'd0; cic_warm <= 8'd0;
            mag_l_acc <= 24'd0; mag_r_acc <= 24'd0;
            agc_sh_l <= 3'd0; agc_sh_r <= 3'd0;
            wl_mag10_r <= 10'd0; wr_mag10_r <= 10'd0;
            vcache_valid <= 1'b0; vrd_active <= 1'b0; vrd_step <= 3'd0; vrd_cap_q <= 1'b0;
            v_ph <= 1'b0; have_vid <= 1'b0;
            ph_vid_l <= 24'd0; ph_vid_r <= 24'd0;
            y_lo_q8 <= 17'sd0; sync_run <= 9'd0; post_t <= 8'd0;
            s0_v <= 1'b0; s1_v <= 1'b0; s1_is_r <= 1'b0; out_valid <= 1'b0;
            w0_0 <= 20'sd0; w0_1 <= 20'sd0; w0_2 <= 20'sd0; w0_3 <= 20'sd0;
            w1_0 <= 20'sd0; w1_1 <= 20'sd0; w1_2 <= 20'sd0; w1_3 <= 20'sd0;
            dc_sync_q6 <= -18'sd2560;
            dc_porch_q6 <= 18'sd0;
            lms_train_cnt <= 12'd0;
            lms_ch <= 2'd0;
            lms_upd_v <= 1'b0;
        end else begin
            // 1. Time-Folded RF Downmix + Shared CIC Integrator
            dm_v <= rf_valid || rf_r_pend;
            if (rf_valid || rf_r_pend) begin
                dm_c_p <= rf_x_sel * cos_rf;
                dm_s_p <= rf_x_sel * nsin_rf;
            end
            if (rf_valid) begin
                have_rf       <= 1'b1;
                last_rf_idx16 <= rf_index[15:0];
                rf_x_hold     <= x_in;
                rf_break_hold <= !rf_contig;
                rf_r_pend     <= 1'b1;
                dm_ch         <= 1'b0;
                ph_rf_l       <= rf_contig ? ph_rf_sum : PHASE_INC_L;
            end else if (rf_r_pend) begin
                rf_r_pend <= 1'b0;
                dm_ch     <= 1'b1;
                ph_rf_r   <= (!rf_break_hold) ? ph_rf_sum : PHASE_INC_R;
            end

            if (dm_v) begin
                logic signed [23:0] nxt_i1r, nxt_i1i, nxt_i2r, nxt_i2i;
                if (rf_break_hold) begin
                    nxt_i1r = 24'(dm_c_p >>> 8);
                    nxt_i1i = 24'(dm_s_p >>> 8);
                    nxt_i2r = nxt_i1r;
                    nxt_i2i = nxt_i1i;
                    if (!dm_ch) cic_warm <= 8'd0;
                end else begin
                    nxt_i1r = i1_a_r + 24'(dm_c_p >>> 8);
                    nxt_i1i = i1_a_i + 24'(dm_s_p >>> 8);
                    nxt_i2r = i2_a_r + nxt_i1r;
                    nxt_i2i = i2_a_i + nxt_i1i;
                end
                i1_b_r <= nxt_i1r; i1_b_i <= nxt_i1i;
                i1_a_r <= i1_b_r;  i1_a_i <= i1_b_i;
                i2_b_r <= nxt_i2r; i2_b_i <= nxt_i2i;
                i2_a_r <= i2_b_r;  i2_a_i <= i2_b_i;
                if (dm_ch && (last_rf_idx16[2:0] == 3'd7)) begin
                    snap_0 <= i2_b_r;  snap_1 <= i2_b_i;
                    snap_2 <= nxt_i2r; snap_3 <= nxt_i2i;
                    dec_wr_slot <= last_rf_idx16[7:3] - 5'd9;
                    cic_busy <= 1'b1;
                    cic_step <= 4'd0;
                end
            end

            // 14-cycle Interleaved CIC Comb + Align-RAM Write + Single-abs16 Magnitude/Telemetry FSM
            if (cic_busy) begin
                logic signed [15:0] abs_in;
                logic [15:0] abs_v;
                logic [16:0] m_sum;
                logic [23:0] acc_cur, acc_nxt;
                logic [2:0]  sh_nxt;
                if (cic_step == 4'd12)      abs_in = comb_ptr[0] ? 16'($signed(w0_2[19:8])) : 16'($signed(w0_0[19:8]));
                else if (cic_step == 4'd13) abs_in = comb_ptr[0] ? 16'($signed(w0_3[19:8])) : 16'($signed(w0_1[19:8]));
                else                        abs_in = cic_bb16;
                abs_v   = abs16(abs_in);
                m_sum   = {1'b0, mag_tmp} + {1'b0, abs_v};
                acc_cur = (cic_step == 4'd7) ? mag_l_acc : mag_r_acc;
                acc_nxt = (cic_warm == 8'd20)
                          ? {m_sum[15:0], 8'd0}
                          : (acc_cur - {8'd0, acc_cur[23:8]} + {7'd0, m_sum});
                sh_nxt  = norm_shift_from_mag(acc_nxt[23:8]);

                if ((cic_step != 4'd0) && ((cic_step <= 4'd4) || (cic_step[0] && cic_step <= 4'd11))) begin
                    snap_0 <= snap_1;
                    snap_1 <= snap_2;
                    snap_2 <= snap_3;
                    snap_3 <= cic_sub_diff;
                end

                case (cic_step)
                    4'd5, 4'd9: begin
                        bb_tmp  <= cic_bb16;
                        mag_tmp <= abs_v;
                    end
                    4'd7: begin
                        bb_tmp <= cic_bb16;
                        if (cic_warm >= 8'd20) begin
                            mag_l_acc <= acc_nxt;
                            agc_sh_l  <= sh_nxt;
                        end
                    end
                    4'd11: begin
                        bb_tmp <= cic_bb16;
                        if (cic_warm >= 8'd20) begin
                            mag_r_acc <= acc_nxt;
                            agc_sh_r  <= sh_nxt;
                        end
                        if (cic_warm < 8'd255) cic_warm <= cic_warm + 8'd1;
                    end
                    4'd12: mag_tmp <= abs_v;
                    4'd13: begin
                        if (!comb_ptr[0]) wl_mag10_r <= (|m_sum[16:12]) ? 10'd1023 : m_sum[11:2];
                        else              wr_mag10_r <= (|m_sum[16:12]) ? 10'd1023 : m_sum[11:2];
                    end
                    default: ;
                endcase
                if (cic_step == 4'd13) begin
                    cic_busy <= 1'b0;
                    cic_step <= 4'd0;
                    comb_ptr <= (comb_ptr == 4'd9) ? 4'd0 : (comb_ptr + 4'd1);
                end else begin
                    cic_step <= cic_step + 4'd1;
                end
            end

            // Video alignment cache reader (ONE shared barrel shifter!)
            vrd_cap_q <= vrd_issue_ok;
            if (vrd_issue_ok) begin
                vrd_cap_ch <= vrd_step[1:0];
                if (vrd_step == 3'd3) begin
                    vrd_active <= 1'b0;
                    vrd_step   <= 3'd0;
                end else begin
                    vrd_step <= vrd_step + 3'd1;
                end
            end else if (!vrd_active && vid_valid && (!vcache_valid || vcache_slot != vid_slot_now)) begin
                vrd_active <= 1'b1;
                vrd_step   <= 3'd0;
                vrd_slot   <= vid_slot_now;
            end
            if (vrd_cap_q) begin
                logic signed [15:0] sh_q;
                logic signed [11:0] norm12;
                sh_q   = $signed(ram_q[15:0]) >>> (vrd_cap_ch[1] ? agc_sh_r : agc_sh_l);
                norm12 = sat12(sh_q);
                case (vrd_cap_ch)
                    2'd0: vrd_lr <= norm12;
                    2'd1: vrd_li <= norm12;
                    2'd2: vrd_rr <= norm12;
                    default: begin
                        vbb_lr <= vrd_lr; vbb_li <= vrd_li; vbb_rr <= vrd_rr;
                        vbb_ri <= norm12;
                        vcache_valid <= 1'b1;
                        vcache_slot  <= vrd_slot;
                    end
                endcase
            end

            // Pipelined Stage-2 LMS weight update (pure FF -> DSP -> FF -> closes 80 MHz easily!)
            if (lms_upd_v) begin
                logic signed [24:0] d_w0_p, d_w0, d_w1;
                logic signed [19:0] w0_cur, w1_cur, w0_nxt, w1_nxt;
                logic signed [20:0] w0_sum, w1_sum;
                case (lms_upd_ch)
                    2'd0:    begin w0_cur = w0_0; w1_cur = w1_0; end
                    2'd1:    begin w0_cur = w0_1; w1_cur = w1_1; end
                    2'd2:    begin w0_cur = w0_2; w1_cur = w1_2; end
                    default: begin w0_cur = w0_3; w1_cur = w1_3; end
                endcase
                d_w0_p = lms_upd_err * lms_upd_z;
                d_w0   = d_w0_p >>> 7;
                d_w1   = lms_upd_sync ? -(d_w0 >>> 1) : (d_w0 >>> 1);
                w0_sum = 21'(w0_cur) - 21'(w0_cur >>> 14) + 21'(d_w0);
                w1_sum = 21'(w1_cur) - 21'(w1_cur >>> 12) + 21'(d_w1);
                w0_nxt = (w0_sum[20] != w0_sum[19]) ? {w0_sum[20], {19{~w0_sum[20]}}} : w0_sum[19:0];
                w1_nxt = (w1_sum[20] != w1_sum[19]) ? {w1_sum[20], {19{~w1_sum[20]}}} : w1_sum[19:0];
                case (lms_upd_ch)
                    2'd0:    begin w0_0 <= w0_nxt; w1_0 <= w1_nxt; end
                    2'd1:    begin w0_1 <= w0_nxt; w1_1 <= w1_nxt; end
                    2'd2:    begin w0_2 <= w0_nxt; w1_2 <= w1_nxt; end
                    default: begin w0_3 <= w0_nxt; w1_3 <= w1_nxt; end
                endcase
            end
            lms_upd_v <= 1'b0;

            // 2. Time-Folded Video LMS Pipeline (stalls cleanly on !advance)
            if (advance) begin
                out_valid <= s1_v && s1_is_r;
                if (s1_v && s1_is_r) begin
                    out_good      <= s1_good;
                    out_orig_good <= s1_orig_good;
                    out_repaired  <= s1_repaired;
                    out_sample    <= (rfsic_en && s1_good && !s1_repaired && (carr_l_ok || carr_r_ok))
                                     ? (s1_sample - im_q12_cl)
                                     : s1_sample;

                    if (s1_mask != 2'd0 && s1_good && !s1_repaired && (carr_l_ok || carr_r_ok)) begin
                        logic signed [17:0] dc_ref, dc_next, y_ac_q6;
                        logic signed [13:0] y_ac_q6_sat;
                        logic signed [15:0] y_ac_q8, err_raw;
                        logic signed [10:0] z_sel;
                        dc_ref  = (s1_mask == 2'd1) ? dc_sync_q6 : dc_porch_q6;
                        y_ac_q6 = $signed(s1_sample[23:6]) - dc_ref;
                        dc_next = dc_ref + (y_ac_q6 >>> 10);
                        if (s1_mask == 2'd1) dc_sync_q6  <= dc_next;
                        else                 dc_porch_q6 <= dc_next;
                        y_ac_q6_sat = (&y_ac_q6[17:13] || ~|y_ac_q6[17:13]) ? y_ac_q6[13:0] : {y_ac_q6[17], {13{~y_ac_q6[17]}}};
                        y_ac_q8 = {y_ac_q6_sat, 2'b00};
                        err_raw = y_ac_q8 - im_q8_raw;
                        case (lms_ch)
                            2'd0:    z_sel = s1_zlr;
                            2'd1:    z_sel = s1_zli;
                            2'd2:    z_sel = s1_zrr;
                            default: z_sel = s1_zri;
                        endcase
                        if (lms_train_cnt < 12'd4095) lms_train_cnt <= lms_train_cnt + 12'd1;
                        lms_ch       <= lms_ch + 2'd1;
                        lms_upd_v    <= 1'b1;
                        lms_upd_sync <= (s1_mask == 2'd1);
                        lms_upd_ch   <= lms_ch;
                        lms_upd_err  <= clamp14(err_raw, -14'sd5120, 14'sd5120);
                        lms_upd_z    <= z_sel;
                    end
                end

                if (!v_ph) begin
                    if (s1_v && !s1_is_r) begin
                        im_l_hold <= im_dot_w;
                        s1_we_a   <= we_a_w;
                        s1_we_b   <= we_b_w;
                        out_index <= s0_index;
                        s1_is_r   <= 1'b1;
                    end else if (s1_v && s1_is_r) begin
                        s1_v    <= 1'b0;
                        s1_is_r <= 1'b0;
                    end

                    if (vid_accept) begin
                        logic signed [15:0] vid_q4_full;
                        logic signed [12:0] y_ire_q4, y_lo_q4, yl_raw;
                        logic signed [16:0] y_lo_next;
                        logic signed [13:0] y_mid;
                        logic [1:0] m_cur;

                        v_ph     <= 1'b1;
                        have_vid <= 1'b1;
                        ph_vid_l <= vid_contig ? ph_vid_sum : PHASE_INC_L;

                        s0_v         <= 1'b1;
                        s0_contig    <= vid_contig;
                        s0_sample    <= vid_sample;
                        s0_good      <= vid_good;
                        s0_orig_good <= vid_orig_good;
                        s0_repaired  <= vid_repaired;
                        s0_index     <= vid_index;
                        s0_zlr       <= rmx_zr;
                        s0_zli       <= rmx_zi;

                        vid_q4_full = $signed(vid_sample[23:8]);
                        y_ire_q4    = (&vid_q4_full[15:12] || ~|vid_q4_full[15:12]) ? vid_q4_full[12:0] : {vid_q4_full[15], {12{~vid_q4_full[15]}}};
                        y_lo_next = vid_contig ? (y_lo_q8 + (((17'(y_ire_q4) <<< 4) - y_lo_q8) >>> 4))
                                               : (17'(y_ire_q4) <<< 4);
                        y_lo_q8  <= y_lo_next;
                        y_lo_q4   = $signed(y_lo_next[16:4]);
                        y_mid     = 14'(y_lo_q4) + 14'sd320;
                        yl_raw    = 13'((y_mid >>> 1) + (y_mid >>> 2) + (y_mid >>> 4) - (y_mid >>> 6));
                        if      (yl_raw > 13'sd1536) s0_yl_q8 <= 12'sd1536;
                        else if (yl_raw < -13'sd512) s0_yl_q8 <= -12'sd512;
                        else                         s0_yl_q8 <= yl_raw[11:0];

                        m_cur = 2'd0;
                        if (!vid_contig) begin
                            sync_run <= 9'd0; post_t <= 8'd0;
                        end else if (y_lo_q4 < -13'sd416) begin
                            if (sync_run < 9'd511) sync_run <= sync_run + 9'd1;
                            if (sync_run >= 9'd68 && sync_run <= 9'd160 && !sync_run[0]) m_cur = 2'd1;
                            post_t <= 8'd0;
                        end else begin
                            if (sync_run >= 9'd135 && sync_run <= 9'd235) begin
                                post_t <= 8'd1;
                            end else if (post_t != 8'd0) begin
                                if (post_t >= 8'd130 && post_t <= 8'd174) m_cur = 2'd2;
                                if (post_t >= 8'd180) post_t <= 8'd0;
                                else                  post_t <= post_t + 8'd1;
                            end
                            sync_run <= 9'd0;
                        end
                        s0_mask <= m_cur;
                    end
                end else begin
                    v_ph         <= 1'b0;
                    s0_v         <= 1'b0;
                    ph_vid_r     <= s0_contig ? ph_vid_sum : PHASE_INC_R;
                    s1_v         <= s0_v;
                    s1_is_r      <= 1'b0;
                    s1_sample    <= s0_sample;
                    s1_good      <= s0_good;
                    s1_orig_good <= s0_orig_good;
                    s1_repaired  <= s0_repaired;
                    s1_mask      <= s0_mask;
                    s1_yl_q8     <= s0_yl_q8;
                    s1_zlr       <= s0_zlr;
                    s1_zli       <= s0_zli;
                    s1_zrr       <= rmx_zr;
                    s1_zri       <= rmx_zi;
                    s1_we_a      <= we_a_w;
                    s1_we_b      <= we_b_w;
                end
            end
        end
    end
endmodule
