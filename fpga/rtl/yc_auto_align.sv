`timescale 1ns/1ps
// B4a: Blind Sub-Pixel Y/C Group-Delay Auto-Alignment (0 M20Ks, 1 MLAB, 3 DSPs, ~400 ALMs @ 80 MHz).
//
// Sits between rgb_shared_line (ntsc_rf_rgb_av) and ntsc_yiq_dnr_preview:
//   1. Measures real-time 7-lag horizontal edge cross-correlation (d in [-3..+3] TBC px)
//      between 5-tap band-limited luma edges |dY_lp| and vector chroma edges (|dI|+|dQ|)/2
//      across active field interior (slots 45..229, px 165..874) using a round-robin
//      1-lag-per-pixel single-MAC accumulator stored in a tiny 8x24 MLAB (zero bias since gcd(7, 710) = 1!).
//   2. Automatically bypasses monochrome / low-confidence discs (c_mean < 3.0 IRE or peak/min < 1.125).
//   3. Runs a compact 25-cycle sequential VSYNC peak + parabolic 1/8-px solver (0 dividers).
//   4. Shifts chroma (I, Q) horizontally via exact 4-tap Catmull-Rom cubic Farrow FIR
//      using ONE 7-to-1 integer-lag tap per channel feeding a 3-tap shift register (eliminates 75% of muxes!)
//      and 3 Agilex 5 DSPs (0 LUT mults!), while delaying Y by an exact 5-pixel integer tap.
module yc_auto_align #(
    parameter integer MIN_SAMPLES = 4096, // minimum active pixels per field to update estimate
    parameter bit     PAL_MODE    = 1'b0
)(
    input  logic        clk,
    input  logic        reset,
    input  logic        yc_align_en,
    // Upstream YIQ stream (pixels 0..909 per line, Q12 IRE)
    input  logic        in_valid,
    output logic        in_ready,
    input  logic signed [26:0] in_y_iq, in_i_iq, in_q_iq,
    input  logic        in_luma_good, in_good, in_field_known, in_parity, in_setup,
    input  logic [63:0] in_field_start, in_line_index,
    input  logic [8:0]  in_slot,
    input  logic [9:0]  in_pixel,
    // Downstream YIQ stream (exact 0..909 framing preserved!)
    output logic        out_valid,
    input  logic        out_ready,
    output logic signed [26:0] out_y_iq, out_i_iq, out_q_iq,
    output logic        out_luma_good, out_good, out_field_known, out_parity, out_setup,
    output logic [63:0] out_field_start, out_line_index,
    output logic [8:0]  out_slot,
    output logic [9:0]  out_pixel,
    // Telemetry
    output logic signed [5:0] yc_shift_q3, // -24..+24 (1/8 px units; positive = advance delayed C left)
    output logic        yc_locked,
    output wire         drain_idle
);
    // -------------------------------------------------------------------------
    // Helpers: Q12 -> Q4 signed saturation + factored Catmull-Rom Q8 weights
    // -------------------------------------------------------------------------
    function automatic logic signed [11:0] q12_to_q4(input logic signed [26:0] v);
        logic signed [20:0] r;
        r = (21'($signed(v[26:7])) + 21'sd1) >>> 1;
        if      (r > 21'sd2047)  return 12'sd2047;
        else if (r < -21'sd2048) return -12'sd2048;
        else                     return r[11:0];
    endfunction

    function automatic logic [11:0] abs12(input logic signed [11:0] v);
        return v[11] ? 12'(-v) : 12'(v);
    endfunction

    // Catmull-Rom w_p1(f) in [0..247] (unsigned 8-bit)
    function automatic logic [7:0] cr_wp1(input logic [2:0] f);
        case (f)
            3'd0: return 8'd0;   3'd1: return 8'd23;  3'd2: return 8'd58;  3'd3: return 8'd100;
            3'd4: return 8'd144; 3'd5: return 8'd185; 3'd6: return 8'd222; default: return 8'd247;
        endcase
    endfunction

    // Outer Catmull-Rom weight w0(f) in {0,-12,-18,-19,-16,-10,-6,-2} (signed 6-bit)
    function automatic logic signed [5:0] cr_w0(input logic [2:0] f);
        case (f)
            3'd0: return  6'sd0;   3'd1: return -6'sd12;  3'd2: return -6'sd18;  3'd3: return -6'sd19;
            3'd4: return -6'sd16;  3'd5: return -6'sd10;  3'd6: return -6'sd6;   default: return -6'sd2;
        endcase
    endfunction

    // -------------------------------------------------------------------------
    // 1. Sliding Window (exact 0..909 line framing with 6-cycle tail drain)
    //    sr[0] = x+5 (newest), sr[5] = x (center), sr[6] = x-1
    // -------------------------------------------------------------------------
    logic        flushing;
    logic [2:0]  flush_rem; // 6..1
    logic [2:0]  init_rem;  // 6..1 serial pixel-0 prefill (eliminates 276-LE 3:1 parallel-load mux)
    logic [9:0]  emit_x;
    logic        line_active;

    logic        l_field_known, l_parity, l_setup;
    logic [63:0] l_field_start, l_line_index;
    logic [8:0]  l_slot, prev_slot;
    logic        have_slot;

    // Line-constant metadata driven directly from l_* (safe: in_ready=0 during flush and
    // accept_in on in_pixel==0 requires advance, so l_* holds line N until pixel 909 retires!)
    assign out_field_known = l_field_known;
    assign out_parity      = l_parity;
    assign out_setup       = l_setup;
    assign out_field_start = l_field_start;
    assign out_line_index  = l_line_index;
    assign out_slot        = l_slot;

    // Y, I, Q kept in exact 12-bit Q4 (matches downstream ntsc_yiq_dnr_preview q12_to_q4 1:1!)
    logic signed [11:0] y_sr [0:5];
    logic signed [11:0] i_sr [0:6];
    logic signed [11:0] q_sr [0:6];
    logic signed [11:0] cr_i1, cr_i2, cr_i3;
    logic signed [11:0] cr_q1, cr_q2, cr_q3;
    logic [5:0]         lg_sr, cg_sr;

    // Tracked sub-pixel shift (Q3: -24..+24) & field-latched active shift
    logic signed [8:0]  shift_ema_q5;
    logic signed [5:0]  tracked_shift_q3;
    logic               tracked_locked;
    logic [1:0]         mono_cnt;      // consecutive monochrome fields (unlocks after 2 B&W fields)
    logic signed [5:0]  line_shift_q3; // latched once per line at in_pixel==0 (includes yc_align_en)

    assign yc_shift_q3 = tracked_shift_q3;
    assign yc_locked   = tracked_locked;

    // 2-cycle time-folded 1-channel Catmull-Rom FIR (40 MSPS @ 80 MHz -> 100% stall-free at 14.3 MSPS!)
    logic               cr_ph; // 0 = compute I into i_hold_q4; 1 = compute Q & emit!
    logic signed [11:0] i_hold_q4;

    wire advance    = !out_valid || out_ready;
    wire emit_req   = ((init_rem == 3'd0) && in_valid && line_active && (in_pixel >= 10'd6)) || flushing;
    wire cr_need_i  = advance && emit_req && !cr_ph;
    assign in_ready = !reset && advance && !flushing && (init_rem == 3'd0) && !(line_active && (in_pixel >= 10'd6) && !cr_ph);
    wire accept_in  = in_valid && in_ready;
    wire emit_now   = cr_ph && advance && ((accept_in && line_active && (in_pixel >= 10'd6)) || flushing);

    // Shared 1-channel Catmull-Rom integer tap select (cr_ph=0 -> I, cr_ph=1 -> Q -> HALF the logic & DSPs!)
    wire signed [5:0] eff_shift_q3 = line_shift_q3;
    wire signed [2:0] d_int_s      = eff_shift_q3[5:3]; // -3..+3
    wire [2:0]        frac_q3      = eff_shift_q3[2:0];
    wire [2:0]        frac_mir     = (frac_q3 == 3'd0) ? 3'd0 : (3'd0 - frac_q3); // 8 - frac_q3

    logic signed [11:0] ip2, qp2;
    always_comb begin
        case (d_int_s)
             3'sd3:  begin ip2 = i_sr[0]; qp2 = q_sr[0]; end
             3'sd2:  begin ip2 = i_sr[1]; qp2 = q_sr[1]; end
             3'sd1:  begin ip2 = i_sr[2]; qp2 = q_sr[2]; end
             3'sd0:  begin ip2 = i_sr[3]; qp2 = q_sr[3]; end
            -3'sd1:  begin ip2 = i_sr[4]; qp2 = q_sr[4]; end
            -3'sd2:  begin ip2 = i_sr[5]; qp2 = q_sr[5]; end
            default: begin ip2 = i_sr[6]; qp2 = q_sr[6]; end // -3
        endcase
    end
    wire signed [11:0] cp2 = cr_ph ? qp2   : ip2;
    wire signed [11:0] cp1 = cr_ph ? cr_q1 : cr_i1;
    wire signed [11:0] c0  = cr_ph ? cr_q2 : cr_i2;
    wire signed [11:0] cm1 = cr_ph ? cr_q3 : cr_i3;

    wire signed [12:0] dc_10 = 13'(cp1) - 13'(c0), dc_m1 = 13'(cm1) - 13'(c0), dc_p2 = 13'(cp2) - 13'(c0);
    wire signed [8:0]  wp1_s = $signed({1'b0, cr_wp1(frac_q3)});
    wire signed [5:0]  wm1_s = cr_w0(frac_q3);
    wire signed [5:0]  wp2_s = cr_w0(frac_mir);

    // Exact factored Catmull-Rom: c0 + ((c1-c0)*wp1 + (cm1-c0)*wm1 + (c2-c0)*wp2 + 128) >>> 8
    // 3 narrow signed multiplies -> packs into 2 Agilex 5 DSPs (0 LUT multipliers!)
    (* multstyle = "dsp" *) wire signed [21:0] pc_lin = dc_10 * wp1_s;
    (* multstyle = "dsp" *) wire signed [18:0] pc_m1  = dc_m1 * wm1_s;
    (* multstyle = "dsp" *) wire signed [18:0] pc_p2  = dc_p2 * wp2_s;
    wire signed [21:0] cr_c_adj = pc_lin + 22'(pc_m1) + 22'(pc_p2) + 22'sd128;
    wire signed [12:0] c_sh_raw = 13'(c0) + 13'(cr_c_adj >>> 8);
    wire signed [11:0] c_shifted_q4 = (c_sh_raw > 13'sd2047) ? 12'sd2047 : (c_sh_raw < -13'sd2048) ? -12'sd2048 : c_sh_raw[11:0];

    // -------------------------------------------------------------------------
    // 2. Round-Robin 7-Lag Horizontal Edge Cross-Correlator (1 MAC + 8x24 MLAB!)
    // -------------------------------------------------------------------------
    // 5-tap band-limited Y_lp centered at x+2 (y_sr[1..5], matched via 6-stage ey_sr[5]!)
    wire signed [15:0] ylp_sum16 = 16'(y_sr[1]) + (16'(y_sr[2]) <<< 1) + (16'(y_sr[3]) <<< 2)
                                 + (16'(y_sr[4]) <<< 1) + 16'(y_sr[5]);
    wire signed [11:0] ylp_cur   = $signed(ylp_sum16[15:4]);
    // Chroma 1-norm magnitude (1 IRE = 8 in cm_cur)
    wire [12:0] cm_cur_q4 = {1'b0, abs12(i_sr[5])} + {1'b0, abs12(q_sr[5])};
    wire [11:0] cm_cur    = cm_cur_q4[12:1];

    logic signed [11:0] ylp_d1, ylp_d2;
    logic signed [11:0] i_d1, i_d2, q_d1, q_d2;
    logic [5:0]         ey_sr [0:5];
    logic [5:0]         ec_sr [0:6];
    logic [3:0]         edge_warm;
    logic [2:0]         corr_k;
    (* multstyle = "dsp" *) wire [11:0] corr_prod12_w = ey_sr[5] * ec_sr[3'd6 - corr_k];

    wire signed [12:0] dy_raw_s = 13'(ylp_cur) - 13'(ylp_d2);
    wire [11:0]        dy_abs   = dy_raw_s[12] ? 12'(-dy_raw_s) : 12'(dy_raw_s);
    // Noise gate 2.0 IRE (= 20 in ylp_cur scale) -> shift >> 2 -> 6-bit clamped edge (0..63, linear to ~18 IRE)
    wire [11:0]        dy_sub   = (dy_abs > 12'd20) ? (dy_abs - 12'd20) : 12'd0;
    wire [5:0]         ey6_now  = (|dy_sub[11:8]) ? 6'd63 : dy_sub[7:2];

    // True vector chroma derivative (|dI| + |dQ|) / 2 (1 IRE = 8, exact same scale as cm_cur).
    // Unlike |d(|I|+|Q|)|, this peaks cleanly at lag=0 even on 180-deg hue reversals (e.g. Green->Magenta)!
    wire signed [12:0] di_raw_s = 13'(i_sr[5]) - 13'(i_d2);
    wire signed [12:0] dq_raw_s = 13'(q_sr[5]) - 13'(q_d2);
    wire [12:0]        di_abs13 = di_raw_s[12] ? 13'(-di_raw_s) : 13'(di_raw_s);
    wire [12:0]        dq_abs13 = dq_raw_s[12] ? 13'(-dq_raw_s) : 13'(dq_raw_s);
    wire [13:0]        dc_vec14 = {1'b0, di_abs13} + {1'b0, dq_abs13};
    wire [12:0]        dc_abs   = dc_vec14[13:1];
    // Noise gate 1.5 IRE (= 12 in dc_abs scale) -> shift >> 2 -> 6-bit clamped edge (0..63, linear to ~33 IRE)
    wire [12:0]        dc_sub   = (dc_abs > 13'd12) ? (dc_abs - 13'd12) : 13'd0;
    wire [5:0]         ec6_now  = (|dc_sub[12:8]) ? 6'd63 : dc_sub[7:2];

    // 7-stage circular shift ring correlator bank (0 M20Ks, 0 MLABs, 0 7:1 read muxes / write decoders!):
    // Invariant during ROI: corr_ring[j] == lag_acc[(corr_k + j) % 7] (prod12 >> 7 -> 5-bit sum never saturates 18 bits!).
    logic [17:0]        corr_ring [0:6];
    logic               corr_upd_v;
    logic [4:0]         corr_prod_r;
    logic [22:0]        cm_sum; // sum of 1.0-IRE chroma mag (cm_cur >> 3)
    logic [15:0]        cm_cnt;

    localparam logic [9:0] LAST_PIXEL  = PAL_MODE ? 10'd1019 : 10'd909;
    localparam logic [8:0] ROI_SLOT_HI = PAL_MODE ? 9'd280   : 9'd230;
    localparam logic [9:0] ROI_X_LO    = PAL_MODE ? 10'd120  : 10'd165;
    localparam logic [9:0] ROI_X_HI    = PAL_MODE ? 10'd965  : 10'd875; // 845 px in PAL: gcd(7, 845) = 1!

    wire in_meas_roi = emit_now && l_field_known && lg_sr[5] && cg_sr[5]
                    && (l_slot >= 9'd45) && (l_slot < ROI_SLOT_HI)
                    && (emit_x >= ROI_X_LO) && (emit_x < ROI_X_HI);

    // -------------------------------------------------------------------------
    // 3. Compact Sequential VSYNC Solver (shared 24-bit subtractor, 0 dividers!)
    // -------------------------------------------------------------------------
    logic [3:0]         sol_st;   // 0=idle, 1=align, 3=scan, 4..6=parab, 7/10=frac, 8=update+clear
    logic [2:0]         sol_k, sol_bk, sol_frac;
    logic [17:0]        sol_bc, sol_mc, sol_cm_r, sol_cp_r;
    logic signed [19:0] sol_num_s, sol_den_s;
    logic [22:0]        sol_rem, sol_d2;

    logic [19:0]        sol_num_abs, sol_den_abs;
    logic [22:0]        sol_sub_a, sol_sub_b;
    logic [23:0]        sol_diff24;

    always_comb begin
        sol_num_abs = sol_num_s[19] ? 20'(-sol_num_s) : 20'(sol_num_s);
        sol_den_abs = sol_den_s[19] ? 20'd0           : 20'(sol_den_s);
        case (sol_st)
            4'd4:    begin sol_sub_a = {5'd0, sol_cp_r};     sol_sub_b = {5'd0, sol_cm_r};    end // cp - cm
            4'd5:    begin sol_sub_a = {4'd0, sol_bc, 1'b0}; sol_sub_b = {5'd0, sol_cm_r};    end // 2*bc - cm
            4'd6:    begin sol_sub_a = sol_rem;              sol_sub_b = {5'd0, sol_cp_r};    end // (2*bc - cm) - cp
            4'd7:    begin sol_sub_a = {sol_num_abs, 3'd0};  sol_sub_b = {3'd0, sol_den_abs}; end // a8 - d1
            default: begin sol_sub_a = sol_rem;              sol_sub_b = sol_d2;              end // rem - d2
        endcase
        sol_diff24 = {1'b0, sol_sub_a} - {1'b0, sol_sub_b};
    end

    assign drain_idle = !flushing && (init_rem == 3'd0) && !cr_ph && !out_valid && !in_valid;

    // -------------------------------------------------------------------------
    // 4. Main Sequential Datapath (80 MHz clk)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (reset) begin
            flushing <= 1'b0; flush_rem <= 3'd0; init_rem <= 3'd0; emit_x <= 10'd0; line_active <= 1'b0;
            cr_ph <= 1'b0;
            l_field_known <= 1'b0; have_slot <= 1'b0;
            lg_sr <= 6'd0; cg_sr <= 6'd0;
            shift_ema_q5 <= 9'sd0; tracked_shift_q3 <= 6'sd0; tracked_locked <= 1'b0;
            mono_cnt <= 2'd0;
            line_shift_q3 <= 6'sd0;
            edge_warm <= 4'd0; corr_k <= 3'd0; corr_upd_v <= 1'b0;
            for (int j = 0; j < 7; j++) corr_ring[j] <= 18'd0;
            cm_sum <= 23'd0; cm_cnt <= 16'd0;
            sol_st <= 4'd0; sol_k <= 3'd0; sol_bk <= 3'd3; sol_frac <= 3'd0;
            out_valid <= 1'b0;
        end else begin
            // Circular ring accumulator update (1 cycle after ROI MAC; never collides with next ROI pixel)
            if (corr_upd_v) begin
                logic [18:0] corr_sum19;
                corr_sum19 = {1'b0, corr_ring[0]} + {14'd0, corr_prod_r};
                for (int j = 0; j < 6; j++) corr_ring[j] <= corr_ring[j + 1];
                corr_ring[6] <= corr_sum19[18] ? 18'h3ffff : corr_sum19[17:0];
                corr_k       <= (corr_k == 3'd6) ? 3'd0 : (corr_k + 3'd1);
            end

            // Sequential VSYNC solver (runs during hblank before emit_x >= 165!)
            case (sol_st)
                4'd1: begin
                    if (!corr_upd_v) begin
                        if (corr_k != 3'd0) begin
                            for (int j = 0; j < 6; j++) corr_ring[j] <= corr_ring[j + 1];
                            corr_ring[6] <= corr_ring[0];
                            corr_k       <= (corr_k == 3'd6) ? 3'd0 : (corr_k + 3'd1);
                        end else begin
                            sol_bc   <= corr_ring[3];
                            sol_mc   <= corr_ring[3];
                            sol_bk   <= 3'd3;
                            sol_cm_r <= corr_ring[2];
                            sol_cp_r <= corr_ring[4];
                            sol_k    <= 3'd0;
                            sol_st   <= 4'd3;
                        end
                    end
                end
                4'd3: begin
                    if (corr_ring[0] > sol_bc) begin
                        sol_bc   <= corr_ring[0];
                        sol_bk   <= sol_k;
                        sol_cm_r <= corr_ring[6];
                        sol_cp_r <= corr_ring[1];
                    end
                    if (corr_ring[0] < sol_mc) sol_mc <= corr_ring[0];
                    for (int j = 0; j < 6; j++) corr_ring[j] <= corr_ring[j + 1];
                    corr_ring[6] <= corr_ring[0];
                    if (sol_k == 3'd6) begin
                        if ((corr_ring[0] > sol_bc) || (sol_bk == 3'd0)) begin
                            sol_num_s <= 20'sd0;
                            sol_den_s <= 20'sd0;
                            sol_frac  <= 3'd0;
                            sol_st    <= 4'd8;
                        end else begin
                            sol_st    <= 4'd4;
                        end
                    end else begin
                        sol_k <= sol_k + 3'd1;
                    end
                end
                4'd4: begin
                    sol_num_s <= $signed(sol_diff24[19:0]);
                    sol_st    <= 4'd5;
                end
                4'd5: begin
                    sol_rem <= sol_diff24[22:0];
                    sol_st  <= 4'd6;
                end
                4'd6: begin
                    sol_den_s <= $signed(sol_diff24[19:0]);
                    sol_st    <= 4'd7;
                end
                4'd7: begin
                    if (sol_den_abs == 20'd0 || sol_diff24[23]) begin
                        sol_frac <= 3'd0;
                        sol_st   <= 4'd8;
                    end else begin
                        sol_rem  <= sol_diff24[22:0];
                        sol_d2   <= {2'd0, sol_den_abs, 1'b0};
                        sol_frac <= 3'd1;
                        sol_st   <= 4'd10;
                    end
                end
                4'd10: begin
                    if (!sol_diff24[23] && sol_frac < 3'd4) begin
                        sol_rem  <= sol_diff24[22:0];
                        sol_frac <= sol_frac + 3'd1;
                    end else begin
                        sol_st   <= 4'd8;
                    end
                end
                4'd8: begin
                    logic signed [6:0] raw_q3;
                    logic signed [5:0] lag_q3;
                    logic has_samples, has_chroma, valid_peak;

                    raw_q3 = (7'($signed({1'b0, sol_bk})) - 7'sd3) <<< 3;
                    if (sol_num_s[19]) raw_q3 = raw_q3 - 7'($signed({1'b0, sol_frac}));
                    else               raw_q3 = raw_q3 + 7'($signed({1'b0, sol_frac}));

                    if      (raw_q3 > 7'sd24)  lag_q3 = 6'sd24;
                    else if (raw_q3 < -7'sd24) lag_q3 = -6'sd24;
                    else                       lag_q3 = raw_q3[5:0];

                    // cm_sum accumulates cm_cur[11:3] (1.0 IRE/unit) -> 3 * cm_cnt == 3.0 IRE mean chroma!
                    has_samples = (cm_cnt >= MIN_SAMPLES[15:0]);
                    has_chroma  = (cm_sum >= ({6'd0, cm_cnt, 1'd0} + {7'd0, cm_cnt}));
                    valid_peak  = (sol_bc > 18'd8)
                               && ({3'd0, sol_bc, 3'd0} >= ({3'd0, sol_mc, 3'd0} + {6'd0, sol_mc}));
                    if (has_samples && has_chroma && valid_peak) begin
                        logic signed [8:0] target_q5, diff_q5, step_q5, next_ema, rnd_q3;
                        // Sign-extend Q3 -> Q5 (NEVER use unsigned concat {lag_q3, 2'b00}, which zero-extends negative shifts!)
                        target_q5 = 9'(lag_q3) <<< 2;
                        diff_q5   = target_q5 - shift_ema_q5;
                        step_q5   = (diff_q5 + (diff_q5[8] ? 9'sd1 : 9'sd2)) >>> 2;
                        next_ema  = tracked_locked ? (shift_ema_q5 + step_q5) : target_q5;
                        rnd_q3    = (next_ema + 9'sd2) >>> 2;
                        shift_ema_q5     <= next_ema;
                        tracked_shift_q3 <= rnd_q3[5:0];
                        tracked_locked   <= 1'b1;
                        mono_cnt         <= 2'd0;
                    end else if (has_samples && !has_chroma) begin
                        // Monochrome / B&W disc: unlock cleanly after 2 consecutive B&W fields
                        if (mono_cnt >= 2'd1) begin
                            shift_ema_q5     <= 9'sd0;
                            tracked_shift_q3 <= 6'sd0;
                            tracked_locked   <= 1'b0;
                        end else begin
                            mono_cnt <= mono_cnt + 2'd1;
                        end
                    end else if (has_samples && has_chroma) begin
                        // Color scene with soft/low-contrast edges (e.g. sky/ocean): HOLD locked disc Y/C shift!
                        mono_cnt <= 2'd0;
                    end
                    for (int j = 0; j < 7; j++) corr_ring[j] <= 18'd0;
                    corr_k <= 3'd0;
                    cm_sum <= 23'd0;
                    cm_cnt <= 16'd0;
                    sol_st <= 4'd0;
                end
                default: ;
            endcase

            if (cr_need_i) begin
                i_hold_q4 <= c_shifted_q4;
                cr_ph     <= 1'b1;
            end else if (emit_now) begin
                cr_ph <= 1'b0;
            end

            if (advance) begin
                out_valid <= emit_now;
                if (emit_now) begin
                    out_y_iq      <= {{7{y_sr[5][11]}}, y_sr[5], 8'd0};
                    out_i_iq      <= {{7{i_hold_q4[11]}}, i_hold_q4, 8'd0};
                    out_q_iq      <= {{7{c_shifted_q4[11]}}, c_shifted_q4, 8'd0};
                    out_luma_good <= lg_sr[5];
                    out_good      <= cg_sr[5];
                    out_pixel     <= emit_x;
                end
            end

            corr_upd_v <= 1'b0;
            if (in_meas_roi && sol_st == 4'd0) begin
                ylp_d1 <= ylp_cur; ylp_d2 <= ylp_d1;
                i_d1   <= i_sr[5]; i_d2   <= i_d1;
                q_d1   <= q_sr[5]; q_d2   <= q_d1;
                if (cm_cnt < 16'hffff) begin
                    cm_sum <= cm_sum + {14'd0, cm_cur[11:3]};
                    cm_cnt <= cm_cnt + 16'd1;
                end
                // Warmup: 2 pixels for ylp_d2/i_d2/q_d2 + 7 pixels to fill ec_sr[0..6] -> 9 pixels total!
                if (edge_warm < 4'd9) edge_warm <= edge_warm + 4'd1;
                ey_sr[0] <= ey6_now;
                for (int k = 1; k < 6; k++) ey_sr[k] <= ey_sr[k - 1];
                ec_sr[0] <= ec6_now;
                for (int k = 1; k < 7; k++) ec_sr[k] <= ec_sr[k - 1];
                if (edge_warm >= 4'd9) begin
                    corr_prod_r <= corr_prod12_w[11:7];
                    corr_upd_v  <= 1'b1;
                end
            end else if (accept_in && in_pixel == 10'd0) begin
                edge_warm <= 4'd0;
            end

            begin
                logic sr_load0, sr_init, sr_step;
                logic signed [11:0] iq_y_in, iq_i_in, iq_q_in;
                sr_load0 = accept_in && (in_pixel == 10'd0);
                sr_init  = (init_rem != 3'd0);
                sr_step  = sr_init || (flushing && advance && cr_ph) || (accept_in && line_active && (in_pixel != 10'd0));
                iq_y_in  = q12_to_q4(in_y_iq);
                iq_i_in  = q12_to_q4(in_i_iq);
                iq_q_in  = q12_to_q4(in_q_iq);

                if (sr_step) begin
                    for (int k = 5; k > 0; k--) begin
                        y_sr[k]  <= y_sr[k - 1];
                        lg_sr[k] <= lg_sr[k - 1];
                        cg_sr[k] <= cg_sr[k - 1];
                    end
                    for (int k = 6; k > 0; k--) begin
                        i_sr[k] <= i_sr[k - 1];
                        q_sr[k] <= q_sr[k - 1];
                    end
                    cr_i1 <= sr_init ? i_sr[0] : ip2; cr_i2 <= cr_i1; cr_i3 <= cr_i2;
                    cr_q1 <= sr_init ? q_sr[0] : qp2; cr_q2 <= cr_q1; cr_q3 <= cr_q2;
                end
                if (sr_load0 || (accept_in && line_active)) begin
                    y_sr[0]  <= iq_y_in;
                    i_sr[0]  <= iq_i_in;
                    q_sr[0]  <= iq_q_in;
                    lg_sr[0] <= in_luma_good;
                    cg_sr[0] <= in_good;
                end

                if (sr_init) begin
                    init_rem <= init_rem - 3'd1;
                end else if (flushing && advance && cr_ph) begin
                    emit_x <= emit_x + 10'd1;
                    if (flush_rem == 3'd1) begin
                        flushing    <= 1'b0;
                        flush_rem   <= 3'd0;
                        line_active <= 1'b0;
                    end else begin
                        flush_rem <= flush_rem - 3'd1;
                    end
                end else if (sr_load0) begin
                    if (have_slot && in_field_known && (in_slot < prev_slot) && sol_st == 4'd0) begin
                        sol_st <= 4'd1;
                    end
                    if (in_field_known) begin
                        prev_slot <= in_slot;
                        have_slot <= 1'b1;
                    end
                    l_field_known <= in_field_known;
                    l_parity      <= in_parity;
                    l_setup       <= in_setup;
                    l_field_start <= in_field_start;
                    l_line_index  <= in_line_index;
                    l_slot        <= in_slot;
                    line_shift_q3 <= yc_align_en ? tracked_shift_q3 : 6'sd0;
                    line_active   <= 1'b1;
                    init_rem      <= 3'd6;
                    emit_x        <= 10'd0;
                    cr_ph         <= 1'b0;
                end else if (accept_in && line_active) begin
                    if (in_pixel >= 10'd6) emit_x <= emit_x + 10'd1;
                    if (in_pixel == LAST_PIXEL) begin
                        flushing  <= 1'b1;
                        flush_rem <= 3'd6;
                    end
                end
            end
        end
    end
endmodule
