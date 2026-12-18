`timescale 1ns/1ps
// Adaptive OTF + Same-Chroma-Phase Micro-Click Pre-IIR Causal 1-fsc RF Bridge (D1).
//
// Ultra-compact RF-root repair engine replacing the 24-M20K / 1-DSP / 1,374-ALM
// fm_repair_guarded + fm_repair_eligibility stack using 2 M20Ks, 0 DSPs, and ~400 ALMs:
//   1. Adaptive OTF-compensated 8-sample RF power tracker (matches rf_dropout_mask.sv,
//      100% player-gain-independent without hardcoded RF_POWER_MIN).
//   2. Deep dropout detector (8-sample smoothed power < 6/32 * typical_eff, instantaneous
//      -12 dB carrier collapse < 2/32 * typical_eff, or FM phase-slip), connected < 9/32
//      shoulders (up to 16-sample precursor + unlimited forward), +/-4 dilation.
//      Note: mild shallow speckles (25-59% RF power) are intentionally left for the 3D comb's
//      temporal shallow_click/shallow_snow DOC so thin inner-CLV peak-white text strokes
//      (where optical MTF naturally dips RF power to 30-45%) never false-trigger 1D RF bridging.
//   3. Causal fractional 1-fsc (11.1875 RF samples = (13*x[n-11] + 3*x[n-12] + 8) >>> 4,
//      <0.5 deg phase error, 0 DSPs) backed by a 16x24 M20K circular buffer (zero 288-FF shift muxes),
//      total pipeline latency = 32 RF samples (0.8 us).
module fm_repair_1fsc_bridge (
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

    // Circular 16x24 M20K stores recent causal outputs; reading (fwd_wp - 10) on every stage2_fire
    // latches x[n-11] into fwd_d11 and shifts previous fwd_d11 into fwd_d12 (exact x[n-12])!
    // Check timing:
    //   On fire k=0..9:  write x[k] to fwd_buf[k], read (k-10) -> don't care
    //   On fire k=10:    write x[10] to fwd_buf[10], read (10-10=0) -> fwd_d11 <= x[0]
    //   On fire k=11:    write x[11] to fwd_buf[11], read (11-10=1) -> fwd_d11 <= x[1], fwd_d12 <= x[0]
    //   On fire k=12:    fwd_d11 == x[1] (n-11) and fwd_d12 == x[0] (n-12)! EXACT!
    (* ramstyle = "M20K,no_rw_check" *) logic signed [23:0] fwd_buf [0:15];
    logic [3:0]         fwd_wp, fwd_warm;
    logic signed [23:0] fwd_d11, fwd_d12;
    logic [6:0]         bridge_run;

    wire [3:0] fwd_raddr = fwd_wp - 4'd10;
    wire signed [28:0] fwd_13  = (29'(fwd_d11) <<< 3) + (29'(fwd_d11) <<< 2) + 29'(fwd_d11);
    wire signed [28:0] fwd_3   = (29'(fwd_d12) <<< 1) + 29'(fwd_d12);
    wire signed [28:0] fwd_sum = fwd_13 + fwd_3 + 29'sd8;
    wire signed [23:0] fwd_pred = fwd_sum[27:4];

    // Protect HSYNC/VSYNC/EQ sync tips (-40 IRE nominal, [-56..-24] IRE window) from
    // being overwritten by pre-HSYNC active video during radial scratches, and never smear
    // a sync tip (< -24 IRE) forward into active video. Cap causal bridging to MAX_BRIDGE
    // samples so long multi-microsecond disc scratches never smear edge luma across 300+ px.
    wire signed [11:0] s2_raw_ire   = s2_raw_sample[23:12];
    wire signed [11:0] fwd_pred_ire = fwd_pred[23:12];
    wire               raw_in_sync  = (s2_raw_ire >= -12'sd56) && (s2_raw_ire <= -12'sd24);
    wire               pred_in_sync = (fwd_pred_ire < -12'sd24);
    wire               sync_veto    = raw_in_sync || pred_in_sync;
    wire               bridge_cap_ok = (bridge_run < MAX_BRIDGE[6:0]);

    wire               s2_repaired = s2_bad && (fwd_warm >= 4'd12) && !sync_veto && bridge_cap_ok;
    wire signed [23:0] fwd_val = s2_repaired ? fwd_pred : s2_raw_sample;

    always_ff @(posedge clk) begin
        if (stage2_fire) begin
            fwd_buf[fwd_wp] <= fwd_val;
            fwd_d11 <= fwd_buf[fwd_raddr];
            fwd_d12 <= fwd_d11;
        end
    end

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

    logic [63:0] out_idx_ctr;
    logic        have_out_base;
    assign drained = finishing && (pre_count == 0) && !out_valid;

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
            out_idx_ctr <= 64'd0;
            have_out_base <= 1'b0;

            out_valid <= 1'b0;
            out_sample <= 24'sd0;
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
                out_idx_ctr <= in_index;
                have_out_base <= 1'b1;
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
                    out_idx_ctr <= in_index;
                    have_out_base <= 1'b1;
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

            // --- Stage 2: Causal 1-fsc output ---
            if (advance) begin
                out_valid <= stage2_fire;
                if (stage2_fire) begin
                    fwd_wp <= fwd_wp + 4'd1;
                    if (fwd_warm < 4'd12) fwd_warm <= fwd_warm + 4'd1;
                    if (!s2_bad)          bridge_run <= 7'd0;
                    else if (sync_veto)   bridge_run <= MAX_BRIDGE[6:0];
                    else if (s2_repaired) bridge_run <= bridge_run + 7'd1;
                    out_sample        <= fwd_val;
                    out_good          <= s2_supported;
                    out_original_good <= s2_orig_good;
                    out_repaired      <= s2_repaired;
                    out_index         <= out_idx_ctr;
                    out_idx_ctr       <= out_idx_ctr + 64'd1;
                    if (s2_repaired && repaired_intervals != 32'hffffffff)
                        repaired_intervals <= repaired_intervals + 32'd1;
                    else if (s2_bad && !s2_repaired && rejected_intervals != 32'hffffffff)
                        rejected_intervals <= rejected_intervals + 32'd1;
                end
            end
        end
    end
endmodule
