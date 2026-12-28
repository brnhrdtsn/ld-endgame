`timescale 1ns/1ps
// Adaptive OTF + Same-Chroma-Phase Micro-Click Pre-IIR Bidirectional 1-fsc RF Bridge (F1).
//
// Compact RF-root repair engine (4 M20Ks, 0 DSPs):
//   1. Adaptive OTF-compensated 8-sample RF power tracker (player-gain-independent).
//   2. Deep dropout detector (8-sample smoothed power < 6/32 * typical_eff, 3-sample -12 dB
//      carrier blackout, or FM phase-slip), connected < 9/32 shoulders, +/-4 dilation.
//   3. Stage 2 causal fractional 1-fsc (11.1875 RF samples = (13*x[n-11] + 3*x[n-12] + 8) >>> 4)
//      capped at MAX_BRIDGE=64 with HSYNC/back-porch protection.
//   4. Stage 3 bidirectional 1/2/3-fsc lookahead crossfade (36-sample = 0.90 us lookahead)
//      blending causal fwd_pred -> future clean bwd_pred across scratches up to 33 samples
//      (825 ns) while preserving 100% bit-exact passthrough on clean samples and exact
//      sync-tip protection. Total latency = 68 RF samples (1.70 us).
module fm_repair_1fsc_bridge #(
    parameter bit PAL_MODE = 1'b0
) (
    input  wire               clk,
    input  wire               reset,
    input  wire               finish,
    input  wire               in_valid,
    output wire               in_ready,
    input  wire signed [23:0] in_sample,
    input  wire               in_good,
    input  wire               in_freq_ok,
    input  wire               in_supported,
    input  wire        [17:0] in_power,
    input  wire        [63:0] in_index,
    output logic              out_valid,
    input  wire               out_ready,
    output logic signed [23:0] out_sample,
    output logic              out_good,
    output logic              out_original_good,
    output logic              out_repaired,
    output logic       [63:0] out_index,
    output logic              discontinuity,
    output logic       [31:0] repaired_intervals,
    output logic       [31:0] rejected_intervals,
    output wire               drained
);
    localparam integer PRE_DELAY  = 31; // 11 (center tap) + 16 (precursor) + 4 (dilation)
    localparam integer MAX_BRIDGE = 64; // 1.6 us causal bridge cap (~22 TBC px); long scratches use 2D/3D DOC
    localparam integer LA_DEPTH   = 57; // 1.425 us bidirectional 1/2/3/4/5-fsc lookahead (fits in same 64-deep M20K!)

    // -------------------------------------------------------------------------
    // Stream continuity & global pipeline advance
    // -------------------------------------------------------------------------
    wire advance = !out_valid || out_ready;

    logic        have_in_idx;
    logic [63:0] last_in_idx;
    logic        finishing;

    wire idx_break = have_in_idx && ((&last_in_idx) || (in_index != last_in_idx + 64'd1));
    assign in_ready = advance && !finishing && !finish && !reset;
    wire accept_in = in_valid && in_ready;
    wire stream_break = accept_in && idx_break;
    wire flush = reset || stream_break;

    // -------------------------------------------------------------------------
    // Stage 1: Ingress 31-sample raw delay (1 M20K, synchronous 1-cycle read)
    // -------------------------------------------------------------------------
    (* ramstyle = "M20K,no_rw_check" *) logic [25:0] pre_ram [0:31];
    logic [25:0] pre_rd_q;
    logic [4:0]  pre_wp;
    logic [5:0]  pre_count; // 0..PRE_DELAY

    wire pre_step    = accept_in || (finishing && advance && pre_count > 0);
    wire pre_wr_en   = stream_break || (accept_in && !flush);
    wire [4:0] pre_wr_addr = stream_break ? 5'd0 : pre_wp;
    wire [25:0] pre_wr_data = {in_good, in_supported, in_sample};

    wire [4:0] pre_rp_next = flush ? 5'd0 :
                             (accept_in && pre_count == PRE_DELAY[5:0]) ? (pre_wp - 5'd30) :
                             (accept_in && pre_count == (PRE_DELAY - 1)) ? (pre_wp - 5'd30) :
                             (finishing && advance && pre_count > 6'd1) ? (pre_wp - (pre_count[4:0] - 5'd1)) :
                             (pre_wp - pre_count[4:0]);
    wire pre_rd_en = accept_in || (finishing && advance && pre_count > 0);

    always_ff @(posedge clk) begin
        if (pre_wr_en) pre_ram[pre_wr_addr] <= pre_wr_data;
        if (pre_rd_en) pre_rd_q <= pre_ram[pre_rp_next];
    end

    // Shift-register detector history (NO reset muxes -> clean altshift_taps packing!)
    logic [13:0]        p14_sr [0:15]; // in_power[17:4]
    logic [11:0]        freq_ok_sr;
    logic [15:0]        hi_ire_sr;     // tap-aligned peak-white pre-emphasis (>=110 IRE) window
    logic [16:0]        p8_sum;

    // 8-sample group OTF-compensated typical power reference (matches rf_dropout_mask.sv)
    logic [2:0]  grp_cnt;
    logic [20:0] grp_p_sum;
    logic [9:0]  grp_ire_sum;
    logic [25:0] ref_power;
    logic [11:0] hold_groups;
    logic [8:0]  warm_cnt;

    wire [17:0] p18_in = in_power;
    wire signed [11:0] ire12_in = in_sample[23:12];
    wire [6:0]  ire7_in = (ire12_in <= 12'sd0) ? 7'd0 : (ire12_in >= 12'sd127 ? 7'd127 : ire12_in[6:0]);

    wire [20:0] grp_p_next   = (grp_cnt == 3'd0) ? {3'd0, p18_in} : (grp_p_sum + {3'd0, p18_in});
    wire [9:0]  grp_ire_next = (grp_cnt == 3'd0) ? {3'd0, ire7_in} : (grp_ire_sum + {3'd0, ire7_in});
    wire [17:0] grp_mean_p   = grp_p_next[20:3];
    wire [6:0]  grp_mean_ire = grp_ire_next[9:3];

    wire [17:0] typical = ref_power[25:8];
    wire [4:0]  otf_seg2_raw = 5'd2 + {2'b00, (grp_mean_ire - 7'd32) >> 3};
    wire [3:0]  otf_drop = (grp_mean_ire <= 7'd32) ? {2'b00, grp_mean_ire[5:4]}
                         : (otf_seg2_raw > 5'd10 ? 4'd10 : otf_seg2_raw[3:0]);
    wire [12:0] typ32 = typical[17:5];
    wire [17:0] otf_sub = (otf_drop[0] ? {5'd0, typ32}         : 18'd0)
                        + (otf_drop[1] ? {4'd0, typ32, 1'b0}   : 18'd0)
                        + (otf_drop[2] ? {3'd0, typ32, 2'b00}  : 18'd0)
                        + (otf_drop[3] ? {2'd0, typ32, 3'b000} : 18'd0);
    wire [17:0] typ_eff_live = (typical > otf_sub) ? (typical - otf_sub) : 18'd0;
    logic [17:0] typ_eff_r;
    wire [13:0] typ_eff14 = typ_eff_r[17:4];

    // Center-tap (tap 11) detection combinational signals (0 DSPs!)
    wire warmed = (warm_cnt >= 9'd256);
    wire [13:0] p_smooth8  = p8_sum[16:3];
    wire [13:0] typ14_raw  = typical[17:4];
    wire        hi_ire_win = |hi_ire_sr[15:8]; // peak-white pre-emphasis overshoot aligned to p8_sum
    wire [13:0] thr_seed14 = hi_ire_win ? ((typ14_raw >> 4) + (typ14_raw >> 5)) // 3/32 = 9.375% on 10.2-11.7 MHz white strokes
                                        : ((typ_eff14 >> 3) + (typ_eff14 >> 4)); // 6/32 = 18.75% nominal
    wire [13:0] thr_sh14   = (typ_eff14 >> 2) + (typ_eff14 >> 5); // 9/32 = 28.125%
    wire [13:0] thr_blk14  = (typ_eff14 >> 4);                    // 2/32 = 6.25% (-12 dB carrier blackout)
    // Require 3 consecutive blackout samples (< thr_blk14) outside peak-white pre-emphasis:
    // ntsc_fm_conj_phase takes min(cur_power, prev_power), which stretches every 1-sample dip to 2 samples.
    wire        blk_3s     = !hi_ire_win && (p14_sr[11] < thr_blk14) && (p14_sr[10] < thr_blk14) && (p14_sr[9] < thr_blk14);

    wire seed_deep_c = warmed && ((p_smooth8 < thr_seed14) || blk_3s || !freq_ok_sr[11]);
    wire shoulder_c  = warmed && ((p_smooth8 < thr_sh14)   || (p14_sr[11] < thr_seed14));

    // Precursor + forward dropout tracker + dilation shift registers (delay = 11+16+4 = 31)
    logic [15:0] precursor_sr, deep_marks_sr;
    logic        in_deep_do;
    logic [7:0]  deep_dil_sr;   // +/-4 symmetric dilation

    wire [15:0] next_deep_marks = {deep_marks_sr[14:0], 1'b0}
                                | (seed_deep_c ? {precursor_sr[14:0], 1'b1} : 16'd0)
                                | {15'd0, in_deep_do && shoulder_c};
    wire bad_deep_31  = deep_marks_sr[15]  || (|deep_dil_sr);
    wire det_bad_out  = bad_deep_31;

    // -------------------------------------------------------------------------
    // Stage 2: Causal 1-fsc fill backed by 16x24 M20K circular buffer (1 M20K, 0 DSPs!)
    // -------------------------------------------------------------------------
    wire stage2_fire = !flush && pre_step && ((accept_in && pre_count == PRE_DELAY[5:0]) || (finishing && pre_count > 0));

    wire        s2_orig_good = pre_rd_q[25];
    wire        s2_supported = pre_rd_q[24];
    wire signed [23:0] s2_raw_sample = $signed(pre_rd_q[23:0]);
    wire        s2_bad = det_bad_out && s2_supported;

    (* ramstyle = "M20K,no_rw_check" *) logic signed [23:0] fwd_buf [0:15];
    logic [3:0]         fwd_wp, fwd_warm;
    logic signed [23:0] fwd_d11, fwd_d12;
    logic [6:0]         bridge_run;

    wire [3:0] fwd_raddr = fwd_wp - (PAL_MODE ? 4'd8 : 4'd10);
    wire signed [30:0] fwd_pal_sum = (31'(fwd_d11) <<< 6) - 31'(fwd_d11) + 31'(fwd_d12) + 31'sd32;
    wire signed [28:0] fwd_13  = (29'(fwd_d11) <<< 3) + (29'(fwd_d11) <<< 2) + 29'(fwd_d11);
    wire signed [28:0] fwd_3   = (29'(fwd_d12) <<< 1) + 29'(fwd_d12);
    wire signed [28:0] fwd_sum = fwd_13 + fwd_3 + 29'sd8;
    wire signed [23:0] fwd_pred = PAL_MODE ? fwd_pal_sum[29:6] : fwd_sum[27:4];

    // In PAL_MODE, pre-emphasized 4.43 MHz chroma swings +-110 IRE (dipping below -24 IRE on every
    // negative half-cycle of saturated bars), whereas 0.5*fsc = 4.51 samples cancels chroma >20 dB
    // while preserving 100% of flat -42.86 IRE HSYNC pulses!
    logic signed [11:0] raw_ire_sr  [0:4];
    logic signed [11:0] pred_ire_sr [0:4];
    wire signed [11:0] s2_raw_ire   = s2_raw_sample[23:12];
    wire signed [11:0] fwd_pred_ire = fwd_pred[23:12];
    wire signed [12:0] pal_raw_dc2  = 13'(s2_raw_ire)   + 13'(raw_ire_sr[3]);
    wire signed [12:0] pal_pred_dc2 = 13'(fwd_pred_ire) + 13'(pred_ire_sr[3]);
    wire signed [11:0] chk_raw_ire  = PAL_MODE ? 12'(pal_raw_dc2  >>> 1) : s2_raw_ire;
    wire signed [11:0] chk_pred_ire = PAL_MODE ? 12'(pal_pred_dc2 >>> 1) : fwd_pred_ire;
    wire               raw_in_sync  = (chk_raw_ire >= (PAL_MODE ? -12'sd60 : -12'sd56)) && (chk_raw_ire <= -12'sd24);
    wire               pred_in_sync = (chk_pred_ire < -12'sd24);
    wire               sync_veto    = raw_in_sync || pred_in_sync;
    wire               bridge_cap_ok = (bridge_run < MAX_BRIDGE[6:0]);

    wire               s2_repaired = s2_bad && (fwd_warm >= (PAL_MODE ? 4'd10 : 4'd12)) && !sync_veto && bridge_cap_ok;
    wire               s2_clean    = !s2_bad && !raw_in_sync && s2_supported;
    wire signed [23:0] fwd_val = s2_repaired ? fwd_pred : s2_raw_sample;

    always_ff @(posedge clk) begin
        if (stage2_fire) begin
            fwd_buf[fwd_wp] <= fwd_val;
            fwd_d11 <= fwd_buf[fwd_raddr];
            fwd_d12 <= fwd_d11;
            raw_ire_sr[0]  <= s2_raw_ire;
            pred_ire_sr[0] <= fwd_pred_ire;
            for (int k = 1; k < 5; k++) begin
                raw_ire_sr[k]  <= raw_ire_sr[k - 1];
                pred_ire_sr[k] <= pred_ire_sr[k - 1];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3: Bidirectional 1..5-fsc lookahead crossfade (2 M20Ks)
    //   la_cur  (64x28, 1 M20K): full 24-bit fwd_val + 4 flags (bit-exact clean passthrough)
    //   la_pair (64x40, 1 M20K): packed {x_q8[n], x_q8[n-1]} -> reads x[n+k] & x[n+k+1] in 1 clock!
    // -------------------------------------------------------------------------
    (* ramstyle = "M20K,no_rw_check" *) logic [27:0] la_cur  [0:63];
    (* ramstyle = "M20K,no_rw_check" *) logic [39:0] la_pair [0:63];
    logic [5:0]  la_wp;
    logic [6:0]  la_count;
    logic [19:0] la_prev_q8;
    logic [56:0] la_rep_sr, la_clean_sr;
    logic [5:0]  la_pos;
    logic [7:0]  la_inv_step;
    logic [13:0] la_alpha_acc;

    wire la_drain_step = !flush && finishing && (pre_count == 6'd0) && advance && (la_count > 7'd0);
    wire stage3_step   = (stage2_fire && (la_count == LA_DEPTH[6:0])) || la_drain_step;
    wire [5:0] la_rp   = la_wp - la_count[5:0];

    // Reciprocal table round(256 / (L + 1)) for L = 1..56 (0 DSPs)
    function automatic logic [7:0] inv_len_q8(input logic [5:0] len);
        case (len)
            6'd1:  inv_len_q8 = 8'd128; 6'd2:  inv_len_q8 = 8'd85;
            6'd3:  inv_len_q8 = 8'd64;  6'd4:  inv_len_q8 = 8'd51;
            6'd5:  inv_len_q8 = 8'd43;  6'd6:  inv_len_q8 = 8'd37;
            6'd7:  inv_len_q8 = 8'd32;  6'd8:  inv_len_q8 = 8'd28;
            6'd9:  inv_len_q8 = 8'd26;  6'd10: inv_len_q8 = 8'd23;
            6'd11: inv_len_q8 = 8'd21;  6'd12: inv_len_q8 = 8'd20;
            6'd13: inv_len_q8 = 8'd18;  6'd14: inv_len_q8 = 8'd17;
            6'd15: inv_len_q8 = 8'd16;  6'd16: inv_len_q8 = 8'd15;
            6'd17: inv_len_q8 = 8'd14;  6'd18: inv_len_q8 = 8'd13;
            6'd19: inv_len_q8 = 8'd13;  6'd20: inv_len_q8 = 8'd12;
            6'd21: inv_len_q8 = 8'd12;  6'd22: inv_len_q8 = 8'd11;
            6'd23: inv_len_q8 = 8'd11;  6'd24: inv_len_q8 = 8'd10;
            6'd25: inv_len_q8 = 8'd10;  6'd26: inv_len_q8 = 8'd9;
            6'd27: inv_len_q8 = 8'd9;   6'd28: inv_len_q8 = 8'd9;
            6'd29: inv_len_q8 = 8'd9;   6'd30: inv_len_q8 = 8'd8;
            6'd31: inv_len_q8 = 8'd8;   6'd32: inv_len_q8 = 8'd8;
            6'd33: inv_len_q8 = 8'd8;   6'd34: inv_len_q8 = 8'd7;
            6'd35: inv_len_q8 = 8'd7;   6'd36: inv_len_q8 = 8'd7;
            6'd37: inv_len_q8 = 8'd7;   6'd38: inv_len_q8 = 8'd7;
            6'd39: inv_len_q8 = 8'd6;   6'd40: inv_len_q8 = 8'd6;
            6'd41: inv_len_q8 = 8'd6;   6'd42: inv_len_q8 = 8'd6;
            6'd43: inv_len_q8 = 8'd6;   6'd44: inv_len_q8 = 8'd6;
            6'd45: inv_len_q8 = 8'd6;   6'd46: inv_len_q8 = 8'd5;
            6'd47: inv_len_q8 = 8'd5;   6'd48: inv_len_q8 = 8'd5;
            6'd49: inv_len_q8 = 8'd5;   6'd50: inv_len_q8 = 8'd5;
            6'd51: inv_len_q8 = 8'd5;   6'd52: inv_len_q8 = 8'd5;
            6'd53: inv_len_q8 = 8'd5;   6'd54: inv_len_q8 = 8'd5;
            default: inv_len_q8 = 8'd5;
        endcase
    endfunction

    logic        la_bwd_ok_c;
    logic [2:0]  la_bwd_mode_c;
    logic [5:0]  la_bwd_off_c;
    logic [3:0]  la_alpha_c;
    logic [7:0]  la_inv_w_c;
    logic [13:0] la_aprod_c;
    always_comb begin
        logic [5:0] rem_c;
        logic [6:0] tot_c;
        logic [9:0] a_q4;
        logic ok11, ok22, ok33, ok44, ok55;
        rem_c = 6'd57;
        for (int d = 56; d >= 1; d = d - 1) begin
            if (!la_rep_sr[56 - d]) rem_c = 6'(d);
        end
        if (PAL_MODE) begin
            ok11 = la_clean_sr[47] && la_clean_sr[46]; // n+9,  n+10 (1*fsc = 9.022)
            ok22 = la_clean_sr[38] && la_clean_sr[37]; // n+18, n+19 (2*fsc = 18.044)
            ok33 = la_clean_sr[29] && la_clean_sr[28]; // n+27, n+28 (3*fsc = 27.066)
            ok44 = la_clean_sr[20] && la_clean_sr[19]; // n+36, n+37 (4*fsc = 36.088)
            ok55 = la_clean_sr[11] && la_clean_sr[10]; // n+45, n+46 (5*fsc = 45.110)
            la_bwd_ok_c   = 1'b0;
            la_bwd_mode_c = 3'd0;
            la_bwd_off_c  = 6'd10;
            if (la_rep_sr[56] && (rem_c <= 6'd45) && (la_pos <= 6'd45)) begin
                tot_c = {1'b0, la_pos} + {1'b0, rem_c};
                if (tot_c >= 7'd1 && tot_c <= 7'd45) begin
                    if (rem_c <= 6'd9 && ok11) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd0; la_bwd_off_c = 6'd10;
                    end else if (rem_c <= 6'd18 && ok22) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd1; la_bwd_off_c = 6'd19;
                    end else if (rem_c <= 6'd27 && ok33) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd2; la_bwd_off_c = 6'd28;
                    end else if (rem_c <= 6'd36 && ok44) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd3; la_bwd_off_c = 6'd37;
                    end else if (rem_c <= 6'd45 && ok55) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd4; la_bwd_off_c = 6'd46;
                    end
                end
            end else begin
                tot_c = 7'd1;
            end
        end else begin
            ok11 = la_clean_sr[45] && la_clean_sr[44]; // n+11, n+12
            ok22 = la_clean_sr[34] && la_clean_sr[33]; // n+22, n+23
            ok33 = la_clean_sr[23] && la_clean_sr[22]; // n+33, n+34
            ok44 = la_clean_sr[12] && la_clean_sr[11]; // n+44, n+45
            ok55 = la_clean_sr[1]  && la_clean_sr[0];  // n+55, n+56
            la_bwd_ok_c   = 1'b0;
            la_bwd_mode_c = 3'd0;
            la_bwd_off_c  = 6'd12;
            if (la_rep_sr[56] && (rem_c <= 6'd55) && (la_pos <= 6'd55)) begin
                tot_c = {1'b0, la_pos} + {1'b0, rem_c};
                if (tot_c >= 7'd1 && tot_c <= 7'd55) begin
                    if (rem_c <= 6'd11 && ok11) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd0; la_bwd_off_c = 6'd12;
                    end else if (rem_c <= 6'd22 && ok22) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd1; la_bwd_off_c = 6'd23;
                    end else if (rem_c <= 6'd33 && ok33) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd2; la_bwd_off_c = 6'd34;
                    end else if (rem_c <= 6'd44 && ok44) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd3; la_bwd_off_c = 6'd45;
                    end else if (rem_c <= 6'd55 && ok55) begin
                        la_bwd_ok_c = 1'b1; la_bwd_mode_c = 3'd4; la_bwd_off_c = 6'd56;
                    end
                end
            end else begin
                tot_c = 7'd1;
            end
        end
        // Within any repaired run of length L <= 55, tot_c == L is invariant across the run,
        // so (la_pos + 1) * inv_len_q8(L) is an exact per-sample accumulator (0 fabric mults!).
        la_inv_w_c = inv_len_q8(rem_c);
        la_aprod_c = (la_pos == 6'd0) ? {6'd0, la_inv_w_c} : (la_alpha_acc + {6'd0, la_inv_step});
        a_q4       = (la_aprod_c + 14'd8) >> 4;
        if (a_q4 <= 10'd1)       la_alpha_c = 4'd1;
        else if (a_q4 >= 10'd15) la_alpha_c = 4'd15;
        else                     la_alpha_c = a_q4[3:0];
    end

    logic [27:0] la_cur_q;
    logic [39:0] la_pair_q;
    logic        s3a_valid, s3a_bwd_ok;
    logic [2:0]  s3a_bwd_mode;
    logic [3:0]  s3a_alpha;

    always_ff @(posedge clk) begin
        if (stage2_fire) begin
            la_cur[la_wp]  <= {s2_repaired, s2_bad, s2_orig_good, s2_supported, fwd_val};
            la_pair[la_wp] <= {fwd_val[23:4], la_prev_q8};
            la_prev_q8     <= fwd_val[23:4];
        end
        if (stage3_step) begin
            la_cur_q  <= la_cur[la_rp];
            la_pair_q <= la_pair[la_rp + la_bwd_off_c];
            if (la_rep_sr[56]) begin
                if (la_pos == 6'd0) la_inv_step <= la_inv_w_c;
                la_alpha_acc <= la_aprod_c;
            end
        end
    end

    // Stage 3B combinational fractional 1/2/3/4/5-fsc backward predictor + DSP crossfade (2 DSPs, frees ~500 ALUTs!)
    wire        s3_repaired  = la_cur_q[27];
    wire        s3_bad       = la_cur_q[26];
    wire        s3_orig_good = la_cur_q[25];
    wire        s3_supported = la_cur_q[24];
    wire signed [23:0] s3_fwd_val = $signed(la_cur_q[23:0]);
    wire signed [19:0] bwd_x0 = $signed(la_pair_q[19:0]);  // x_q8[n + k]
    wire signed [19:0] bwd_x1 = $signed(la_pair_q[39:20]); // x_q8[n + k + 1]

    logic signed [5:0] bwd_w0;
    always_comb begin
        if (PAL_MODE) begin
            case (s3a_bwd_mode)
                3'd0:    bwd_w0 = 6'sd16; // 1-fsc: 16*x0 + 0*x1 (9.022)
                3'd1:    bwd_w0 = 6'sd15; // 2-fsc: 15*x0 + 1*x1 (18.044)
                3'd2:    bwd_w0 = 6'sd15; // 3-fsc: 15*x0 + 1*x1 (27.066)
                3'd3:    bwd_w0 = 6'sd15; // 4-fsc: 15*x0 + 1*x1 (36.088)
                default: bwd_w0 = 6'sd14; // 5-fsc: 14*x0 + 2*x1 (45.110)
            endcase
        end else begin
            case (s3a_bwd_mode)
                3'd0:    bwd_w0 = 6'sd13; // 1-fsc: 13*x0 + 3*x1
                3'd1:    bwd_w0 = 6'sd10; // 2-fsc: 10*x0 + 6*x1
                3'd2:    bwd_w0 = 6'sd7;  // 3-fsc:  7*x0 + 9*x1
                3'd3:    bwd_w0 = 6'sd4;  // 4-fsc:  4*x0 + 12*x1
                default: bwd_w0 = 6'sd1;  // 5-fsc:  1*x0 + 15*x1
            endcase
        end
    end
    wire signed [20:0] bwd_dx = 21'(bwd_x0) - 21'(bwd_x1);
    (* multstyle = "dsp" *) wire signed [26:0] bwd_prod = bwd_dx * bwd_w0;
    wire signed [24:0] bwd_num  = (25'(bwd_x1) <<< 4) + 25'(bwd_prod) + 25'sd8;
    wire signed [23:0] bwd_pred = {bwd_num[23:4], 4'd0};
    wire signed [11:0] bwd_pred_ire = $signed(bwd_pred[23:12]);
    wire               bwd_sync_ok  = (bwd_pred_ire >= -12'sd24);
    wire signed [24:0] s3_diff = 25'(bwd_pred) - 25'(s3_fwd_val);
    (* multstyle = "dsp" *) wire signed [29:0] s3_diff_a = s3_diff * $signed({1'b0, s3a_alpha});
    wire signed [24:0] s3_blend = 25'(s3_fwd_val) + 25'((s3_diff_a + 30'sd8) >>> 4);
    wire signed [23:0] s3_out_sample = (s3_repaired && s3a_bwd_ok && bwd_sync_ok) ? s3_blend[23:0] : s3_fwd_val;

    // Shift-register data paths (no reset -> clean altshift_taps inference!)
    integer i;
    always_ff @(posedge clk) begin
        if (accept_in) begin
            p14_sr[0] <= in_power[17:4];
            for (i = 1; i < 16; i = i + 1) begin
                p14_sr[i] <= p14_sr[i - 1];
            end
        end
    end

    logic        have_out_base, first_out;
    assign drained = finishing && (pre_count == 0) && (la_count == 0) && !s3a_valid && !out_valid;

    always_ff @(posedge clk) begin
        if (flush) begin
            finishing <= 1'b0;
            have_in_idx <= 1'b0;
            last_in_idx <= 64'd0;
            pre_wp <= 5'd0;
            pre_count <= 6'd0;
            freq_ok_sr <= 12'hfff;
            hi_ire_sr <= 16'd0;
            p8_sum <= 17'd0;
            grp_cnt <= 3'd0;
            grp_p_sum <= 21'd0;
            grp_ire_sum <= 10'd0;
            ref_power <= 26'd0;
            typ_eff_r <= 18'd0;
            hold_groups <= 12'd0;
            warm_cnt <= 9'd0;
            precursor_sr <= 16'd0;
            deep_marks_sr <= 16'd0;
            in_deep_do <= 1'b0;
            deep_dil_sr <= 8'd0;

            fwd_wp <= 4'd0;
            fwd_warm <= 4'd0;
            bridge_run <= 7'd0;
            la_wp <= 6'd0;
            la_count <= 7'd0;
            la_rep_sr <= 57'd0;
            la_clean_sr <= 57'd0;
            la_pos <= 6'd0;
            s3a_valid <= 1'b0;
            s3a_bwd_ok <= 1'b0;
            s3a_bwd_mode <= 3'd0;
            s3a_alpha <= 4'd0;
            have_out_base <= 1'b0;
            first_out <= 1'b0;

            out_valid <= 1'b0;
            out_good <= 1'b0;
            out_original_good <= 1'b0;
            out_repaired <= 1'b0;
            out_index <= 64'd0;

            if (reset) begin
                discontinuity <= 1'b0;
                repaired_intervals <= 32'd0;
                rejected_intervals <= 32'd0;
            end else begin
                discontinuity <= 1'b1;
                have_in_idx <= 1'b1;
                last_in_idx <= in_index;
                pre_wp <= 5'd1;
                pre_count <= 6'd1;
                out_index <= in_index;
                have_out_base <= 1'b1;
                first_out <= 1'b1;
                freq_ok_sr[0] <= in_freq_ok;
                hi_ire_sr[0] <= (ire12_in >= 12'sd110) && in_freq_ok;
                grp_cnt <= 3'd1;
                grp_p_sum <= {3'd0, in_power};
                grp_ire_sum <= {3'd0, ire7_in};
                warm_cnt <= 9'd1;
            end
        end else begin
            if (finish) finishing <= 1'b1;

            // --- Stage 1: Ingress control & detector shift ---
            if (accept_in) begin
                have_in_idx <= 1'b1;
                last_in_idx <= in_index;
                if (!have_out_base) begin
                    out_index     <= in_index;
                    have_out_base <= 1'b1;
                    first_out     <= 1'b1;
                end
                pre_wp <= pre_wp + 5'd1;
                if (pre_count < PRE_DELAY[5:0]) pre_count <= pre_count + 6'd1;

                freq_ok_sr <= {freq_ok_sr[10:0], in_freq_ok};
                hi_ire_sr <= {hi_ire_sr[14:0], (ire12_in >= 12'sd110) && in_freq_ok};
                // 8-sample sliding power sum directly from p14_sr[7] & p14_sr[15] (zero extra p8_sr!)
                if (warm_cnt < 9'd8)       p8_sum <= 17'd0;
                else if (warm_cnt < 9'd16) p8_sum <= p8_sum + {3'd0, p14_sr[7]};
                else                       p8_sum <= p8_sum + {3'd0, p14_sr[7]} - {3'd0, p14_sr[15]};

                if (warm_cnt < 9'd256) warm_cnt <= warm_cnt + 9'd1;
                grp_cnt <= grp_cnt + 3'd1;
                grp_p_sum <= grp_p_next;
                grp_ire_sum <= grp_ire_next;
                if (grp_cnt == 3'd7) begin
                    if (warm_cnt < 9'd8) begin
                        ref_power <= {grp_mean_p, 8'd0};
                        typ_eff_r <= grp_mean_p;
                        hold_groups <= 12'd0;
                    end else begin
                        typ_eff_r <= typ_eff_live;
                        if ((grp_mean_p < ((typ_eff_live >> 2) + (typ_eff_live >> 5))) && (hold_groups < 12'd2048)) begin
                            hold_groups <= hold_groups + 12'd1;
                        end else begin
                            ref_power <= ref_power - {8'd0, typical} + {8'd0, grp_mean_p};
                            if (grp_mean_p >= ((typ_eff_live >> 2) + (typ_eff_live >> 5))) hold_groups <= 12'd0;
                        end
                    end
                end

                precursor_sr <= shoulder_c ? {precursor_sr[14:0], 1'b1} : 16'd0;
                in_deep_do <= seed_deep_c || (in_deep_do && shoulder_c);
                deep_marks_sr <= next_deep_marks;
                deep_dil_sr <= {deep_dil_sr[6:0], deep_marks_sr[15]};
            end else if (finishing && advance && pre_count > 0) begin
                pre_count <= pre_count - 6'd1;
                precursor_sr <= 16'd0;
                in_deep_do <= 1'b0;
                deep_marks_sr <= {deep_marks_sr[14:0], 1'b0};
                deep_dil_sr <= {deep_dil_sr[6:0], deep_marks_sr[15]};
            end

            // --- Stage 2 -> Stage 3A (lookahead push & pop) & Stage 3B (output) ---
            if (advance) begin
                if (stage2_fire) begin
                    fwd_wp <= fwd_wp + 4'd1;
                    if (fwd_warm < 4'd12) fwd_warm <= fwd_warm + 4'd1;
                    if (!s2_bad)          bridge_run <= 7'd0;
                    else if (sync_veto)   bridge_run <= MAX_BRIDGE[6:0];
                    else if (s2_repaired) bridge_run <= bridge_run + 7'd1;

                    la_wp       <= la_wp + 6'd1;
                    la_rep_sr   <= {la_rep_sr[55:0], s2_repaired};
                    la_clean_sr <= {la_clean_sr[55:0], s2_clean};
                    if (la_count < LA_DEPTH[6:0]) la_count <= la_count + 7'd1;
                end else if (la_drain_step) begin
                    la_rep_sr   <= {la_rep_sr[55:0], 1'b0};
                    la_clean_sr <= {la_clean_sr[55:0], 1'b0};
                    la_count    <= la_count - 7'd1;
                end

                s3a_valid <= stage3_step;
                if (stage3_step) begin
                    s3a_bwd_ok   <= la_bwd_ok_c;
                    s3a_bwd_mode <= la_bwd_mode_c;
                    s3a_alpha    <= la_alpha_c;
                    if (la_rep_sr[56]) begin
                        if (la_pos < 6'd63) la_pos <= la_pos + 6'd1;
                    end else begin
                        la_pos <= 6'd0;
                    end
                end

                out_valid <= s3a_valid;
                if (s3a_valid) begin
                    out_sample        <= s3_out_sample;
                    out_good          <= s3_supported;
                    out_original_good <= s3_orig_good;
                    out_repaired      <= s3_repaired;
                    if (first_out) first_out <= 1'b0;
                    else           out_index <= out_index + 64'd1;
                    if (s3_repaired && repaired_intervals != 32'hffffffff)
                        repaired_intervals <= repaired_intervals + 32'd1;
                    else if (s3_bad && !s3_repaired && rejected_intervals != 32'hffffffff)
                        rejected_intervals <= rejected_intervals + 32'd1;
                end
            end
        end
    end
endmodule
