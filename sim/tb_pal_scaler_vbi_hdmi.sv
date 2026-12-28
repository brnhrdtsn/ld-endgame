`timescale 1ns/1ps

// ============================================================================
// PAL Stage 3 Verification Suite (2 focused tops to stay under Questa FSE limit):
//
// Top 1: tb_pal_s3_scaler
//   - PAL Direct720 1280x720p50 (VIC 19) Scaler (neural_cached_raster PAL_MODE=1):
//     * Exact CEA-861D VIC 19 timing (HT=1980, VT=750, HSYNC=1720..1759, VSYNC=724..729)
//     * Mode 0 (4:3 Pillarbox 960x720, 576->720 4:5),
//       Mode 1 (16:9 Letterbox Zoom 1280x720, 432->720 3:5, vstart=36 -> 72 lines),
//       Mode 2 (16:9 Anamorphic / Line 23 WSS Squeeze 1280x720, 576->720 4:5)
//     * 9-bit row grants via command[20] (rows 0..287 > 256), 0 row underflows!
//
// Top 2: tb_pal_s3_vbi_hdmi
//   - PAL Philips IEC 60857 Manchester VBI Decoder (vbi_philips_decoder PAL_MODE=1)
//   - ITU-R BT.1119 PAL Line 23 WSS Decoder (vbi_cc_wss_decoder PAL_MODE=1)
//     * 16:9 Anamorphic (0x2A57), 16:9 Letterbox (0x153B), 4:3 (0x0008),
//       Group 1 parity reject, Field 1 ignore, extended PAL active dropout window
//   - ADV7513 VIC 19 (0x3C=0x13) + EDID Compatibility + Runtime AVI 4:3 <-> 16:9
//   - yiq_dnr_csr(PAL_MODE=1) default ZOOM_INIT=36, max=72, reject=73
// ============================================================================

module tb_pal_s3_scaler;
    logic pixel_clk = 1'b0;
    always #6.734 pixel_clk = ~pixel_clk; // 74.250 MHz

    logic reset = 1'b1;

    logic [79:0] command = 80'd0;
    logic        command_valid = 1'b0;
    wire         command_take;
    wire [17:0]  event_data;
    wire         event_valid;
    logic        cache_valid = 1'b0;
    logic [63:0] cache_data = 64'd0;
    wire         cache_read;
    wire [1:0]   cache_slot;
    wire [9:0]   cache_x;
    wire [23:0]  out_rgb;
    wire         out_de, out_hsync_n, out_vsync_n, out_good, out_colour_good, out_frame_start, out_parity;
    wire [63:0]  out_field;
    wire [10:0]  out_x, out_y;
    wire [2:0]   video_pixel_flags;
    wire [31:0]  row_underflows, frames_repeated;
    wire         signal_lost, event_overflow;
    logic [8:0]  zoom_ctrl = 9'd36;
    wire [8:0]   zoom_applied;

    neural_cached_raster #(
        .BOB(1), .WIDTH(928), .ROWS(288), .LIMITED_RANGE(1'b1),
        .PX_BITS(10), .YCBCR10(1'b1), .PAL_MODE(1'b1)
    ) u_raster (
        .pixel_clk, .reset, .film_request(1'b1), .film_mode(),
        .command, .command_valid, .command_take,
        .event_data, .event_valid, .event_ready(1'b1),
        .cache_read, .cache_slot, .cache_x, .cache_valid, .cache_data,
        .out_rgb, .out_de, .out_hsync_n, .out_vsync_n, .out_good, .out_colour_good,
        .out_frame_start, .out_parity, .out_field, .out_x, .out_y,
        .video_pixel_flags, .row_underflows, .frames_repeated,
        .signal_lost, .event_overflow,
        .zoom_ctrl, .zoom_applied
    );

    // 576-row YCbCr10 PAL pattern:
    //   Rows   0.. 71: Top letterbox bar (Y=64), EXCEPT rows 8..23 = marker (Y=620)
    //   Rows  72..503: Active 16:9 picture (Y=820 -> bright ~192 RGB), WITH:
    //     * Rows 160..199: horizontal alternating 740/900 (tests phase=0/253 signed 13-bit wrap!)
    //     * Rows 340..379: vertical alternating 740/900   (tests PAL Letterbox vcoeff ph=2 wrap!)
    //   Rows 504..575: Bottom letterbox bar (Y=64), EXCEPT rows 540..564 = bottom marker >512 (Y=900 -> ~210 RGB)!
    function automatic [31:0] src_pal_ycbcr10(input int row576, input int x);
        logic [9:0] y10;
        if (x < 2 || x >= 926)                  y10 = 10'd64;
        else if (row576 >= 160 && row576 < 200) y10 = x[0] ? 10'd900 : 10'd740;
        else if (row576 >= 340 && row576 < 380) y10 = row576[0] ? 10'd900 : 10'd740;
        else if (row576 >= 72  && row576 < 504) y10 = 10'd820;
        else if (row576 >= 540 && row576 < 564) y10 = 10'd900;
        else if (row576 >= 8   && row576 < 24)  y10 = 10'd620;
        else                                    y10 = 10'd64;
        return {2'b11, y10, 10'd512, 10'd512};
    endfunction

    logic [8:0]  slot_pair_row[0:3];
    logic [3:0]  slot_busy, prepared;
    logic [8:0]  next_grant_pair, retired, cycle_pair_end, cycle_pair_start;
    logic [1:0]  cycle_zoom_mode;
    logic [6:0]  cycle_zoom_vstart;
    logic [7:0]  cur_epoch = 8'd0;
    logic [63:0] cur_fid = 64'd1;
    logic        cycle_active = 1'b0, frame_requested = 1'b0, header_sent = 1'b0, adopted = 1'b0;
    logic        fetch_busy = 1'b0;
    logic [6:0]  fetch_cnt = 7'd0;
    logic [8:0]  fetch_row_r = 9'd0;
    logic        sched_fault = 1'b0;
    int          frames_done = 0;

    always_ff @(posedge pixel_clk) begin
        if (reset) begin
            cache_valid <= 1'b0; cache_data <= 64'd0;
        end else begin
            cache_valid <= cache_read;
            if (cache_read) begin
                int p_row;
                p_row = int'(slot_pair_row[cache_slot]);
                cache_data <= {src_pal_ycbcr10(2*p_row + 1, int'(cache_x)),
                               src_pal_ycbcr10(2*p_row,     int'(cache_x))};
            end
        end
    end

    // Scheduler mirroring neural_memory_output.sv in PAL_MODE=1 (9-bit pair rows 0..287, command[20]=row[8])
    always_ff @(posedge pixel_clk) begin
        if (reset) begin
            command_valid <= 1'b0; command <= 80'd0;
            slot_busy <= 4'd0; prepared <= 4'd0;
            next_grant_pair <= 9'd0; retired <= 9'd0;
            cycle_pair_start <= 9'd0; cycle_pair_end <= 9'd288;
            cycle_zoom_mode <= 2'd0; cycle_zoom_vstart <= 7'd36;
            cur_epoch <= 8'd0; cur_fid <= 64'd1;
            cycle_active <= 1'b0; frame_requested <= 1'b0; header_sent <= 1'b0; adopted <= 1'b0;
            fetch_busy <= 1'b0; fetch_cnt <= 7'd0; fetch_row_r <= 9'd0;
            sched_fault <= 1'b0; frames_done <= 0;
            for (int s = 0; s < 4; s++) slot_pair_row[s] <= 9'd0;
        end else begin
            command_valid <= 1'b0;
            if (event_valid) begin
                if (event_data[17:16] == 2'b00) begin
                    frame_requested <= 1'b1;
                end else if (event_data[17:16] == 2'b01 && event_data[15:8] == cur_epoch && cycle_active) begin
                    adopted <= 1'b1;
                end else if (event_data[17:16] == 2'b10 && event_data[15:8] == cur_epoch && cycle_active) begin
                    if (event_data[7:0] != retired[7:0]) sched_fault <= 1'b1;
                    slot_busy[event_data[1:0]] <= 1'b0;
                    retired <= retired + 9'd1;
                end
            end

            if (cycle_active && adopted && retired == cycle_pair_end && slot_busy == 4'd0 && !fetch_busy) begin
                cycle_active <= 1'b0;
                frames_done  <= frames_done + 1;
            end

            if (!cycle_active && frame_requested) begin
                logic [9:0] z_vpx, z_lo, z_hi;
                logic [8:0] p_start, p_end;
                z_vpx   = {2'b00, zoom_ctrl[6:0], 1'b0};
                z_lo    = (z_vpx >= 10'd2) ? (z_vpx - 10'd2) : 10'd0;
                z_hi    = (z_vpx + 10'd433 <= 10'd575) ? (z_vpx + 10'd433) : 10'd575;
                p_start = (zoom_ctrl[8:7] == 2'd1) ? {z_lo[9:3], 2'b00} : 9'd0;
                p_end   = (zoom_ctrl[8:7] == 2'd1) ? (z_hi[9:1] + 9'd1) : 9'd288;
                cycle_active      <= 1'b1;
                frame_requested   <= 1'b0;
                cur_epoch         <= cur_epoch + 8'd1;
                cur_fid           <= cur_fid + 64'd800000;
                cycle_zoom_mode   <= zoom_ctrl[8:7];
                cycle_zoom_vstart <= zoom_ctrl[6:0];
                cycle_pair_start  <= p_start;
                cycle_pair_end    <= p_end;
                next_grant_pair   <= p_start;
                retired           <= p_start;
                slot_busy         <= 4'd0;
                prepared          <= 4'd0;
                header_sent       <= 1'b0;
                adopted           <= 1'b0;
                fetch_busy        <= 1'b0;
            end else if (cycle_active) begin
                if (fetch_busy) begin
                    if (fetch_cnt == 7'd0) begin
                        logic [1:0] sl;
                        sl = fetch_row_r[1:0];
                        fetch_busy <= 1'b0;
                        slot_pair_row[sl] <= fetch_row_r;
                        command_valid <= 1'b1;
                        command <= {1'b0, cur_epoch, 50'd0, fetch_row_r[8], cycle_zoom_mode, cycle_zoom_vstart,
                                    fetch_row_r[7:0], sl, 1'b1};
                        if (fetch_row_r < cycle_pair_start + 9'd4) prepared[sl] <= 1'b1;
                    end else begin
                        fetch_cnt <= fetch_cnt - 7'd1;
                    end
                end else if (prepared == 4'b1111 && !header_sent) begin
                    command_valid <= 1'b1;
                    command <= {1'b1, cur_epoch, cur_fid, 1'b0, 1'b1, 5'd0};
                    header_sent <= 1'b1;
                end else if (next_grant_pair < cycle_pair_end && !slot_busy[next_grant_pair[1:0]]) begin
                    slot_busy[next_grant_pair[1:0]] <= 1'b1;
                    fetch_busy  <= 1'b1;
                    fetch_row_r <= next_grant_pair;
                    fetch_cnt   <= 7'd60;
                    next_grant_pair <= next_grant_pair + 9'd1;
                end
            end
        end
    end

    // Measure VIC 19 timing & sample pixels across all 3 PAL scaler modes
    int hsync_w_meas, h_total_meas, de_px_frame;
    int hs_rise_x, hs_fall_x;
    logic prev_hs;
    int px_since_fs;
    int f_idx_vis;
    logic [1:0] vis_mode;
    logic [2:0] mode_seen;
    logic [7:0] sample_pill_l[0:2], sample_pill_r[0:2];
    logic [7:0] sample_top_mark[0:2], sample_mid_act[0:2], sample_bot_mark[0:2];
    int         m0_ph0_hi_cnt, m0_ph0_sum, m1_vph2_hi_cnt;

    always_ff @(posedge pixel_clk) begin
        if (reset) begin
            hsync_w_meas <= 0; h_total_meas <= 0; de_px_frame <= 0;
            prev_hs <= 0; px_since_fs <= 0; f_idx_vis <= 0;
            vis_mode <= 2'd0; mode_seen <= 3'd0;
            hs_rise_x <= -1; hs_fall_x <= -1;
            m0_ph0_hi_cnt <= 0; m0_ph0_sum <= 0; m1_vph2_hi_cnt <= 0;
            for (int k = 0; k < 3; k++) begin
                sample_pill_l[k] <= 0; sample_pill_r[k] <= 0;
                sample_top_mark[k] <= 0; sample_mid_act[k] <= 0; sample_bot_mark[k] <= 0;
            end
        end else begin
            prev_hs <= out_hsync_n;
            if (out_frame_start) begin
                if (f_idx_vis > 0) begin
                    if (de_px_frame != 1280 * 720) begin
                        $error("PAL 720p50 active pixel count mismatch: %0d (exp 921600)", de_px_frame);
                        $fatal(1);
                    end
                    if (hsync_w_meas != 40 || h_total_meas != 1980 || hs_rise_x != 1720 || hs_fall_x != 1760) begin
                        $error("PAL VIC 19 HSYNC mismatch: HT=%0d HSW=%0d rise=%0d fall=%0d (exp 1980,40,1720,1760)",
                               h_total_meas, hsync_w_meas, hs_rise_x, hs_fall_x);
                        $fatal(1);
                    end
                end
                f_idx_vis    <= f_idx_vis + 1;
                vis_mode     <= zoom_applied[8:7];
                de_px_frame  <= out_de ? 1 : 0;
                px_since_fs  <= 1;
                hsync_w_meas <= 0;
            end else begin
                px_since_fs <= px_since_fs + 1;
                if (out_de) de_px_frame <= de_px_frame + 1;
            end
            if (px_since_fs < 2000) begin
                if (!prev_hs && out_hsync_n) hs_rise_x <= px_since_fs;
                if (prev_hs && !out_hsync_n) hs_fall_x <= px_since_fs;
                if (out_hsync_n) hsync_w_meas <= hsync_w_meas + 1;
            end
            if (px_since_fs == 1980 && out_de && out_x == 11'd0 && out_y == 11'd1) h_total_meas <= 1980;
            if (out_de && f_idx_vis >= 2 && vis_mode <= 2'd2) begin
                if (out_y == 11'd360 && out_x == 11'd40)   sample_pill_l[vis_mode]   <= out_rgb[23:16];
                if (out_y == 11'd360 && out_x == 11'd1240) sample_pill_r[vis_mode]   <= out_rgb[23:16];
                if (out_y == 11'd20  && out_x == 11'd640)  sample_top_mark[vis_mode] <= out_rgb[23:16];
                if (out_y == 11'd360 && out_x == 11'd640)  sample_mid_act[vis_mode]  <= out_rgb[23:16];
                if (out_y == 11'd690 && out_x == 11'd640)  sample_bot_mark[vis_mode] <= out_rgb[23:16];
                // Regression check: signed 13-bit tap overflow at phase==0 (x960 = 42 + 127*k)
                // previously forced every 127th column to min(4 neighbors) (~174 instead of alternating ~174/~208).
                if (vis_mode == 2'd0 && !mode_seen[0] && out_y == 11'd225 && out_x >= 11'd160 && out_x < 11'd1120) begin
                    int x960;
                    x960 = int'(out_x) - 160;
                    if (x960 >= 42 && ((x960 - 42) % 127) == 0) begin
                        m0_ph0_sum <= m0_ph0_sum + int'(out_rgb[23:16]);
                        if (out_rgb[23:16] >= 8'd200) m0_ph0_hi_cnt <= m0_ph0_hi_cnt + 1;
                    end
                end
                // Regression check: PAL Letterbox vertical ph==2 (out_y % 5 == 2) on alternating rows 340..379
                // (out_y = 460..500) must pass high rows (>=200) instead of clamping all ph==2 rows to low (~174).
                if (vis_mode == 2'd1 && !mode_seen[1] && out_x == 11'd640 && out_y >= 11'd460 && out_y < 11'd500) begin
                    if ((int'(out_y) % 5) == 2 && out_rgb[23:16] >= 8'd200)
                        m1_vph2_hi_cnt <= m1_vph2_hi_cnt + 1;
                end
                if (out_y == 11'd719 && out_x == 11'd1279) mode_seen[vis_mode]       <= 1'b1;
            end
        end
    end

    initial begin
        repeat (20) @(posedge pixel_clk);
        reset <= 1'b0;

        zoom_ctrl <= {2'd0, 7'd36};
        wait (mode_seen[0] == 1'b1);
        zoom_ctrl <= {2'd1, 7'd36};
        wait (mode_seen[1] == 1'b1);
        zoom_ctrl <= {2'd2, 7'd36};
        wait (mode_seen[2] == 1'b1);
        repeat (50) @(posedge pixel_clk);

        if (sched_fault || row_underflows != 0 || event_overflow || video_pixel_flags != 3'd0) begin
            $error("PAL 720p50 scaler fault: sched=%0b underflows=%0d ovf=%0b flags=%b",
                   sched_fault, row_underflows, event_overflow, video_pixel_flags);
            $fatal(1);
        end
        // Mode 0 (4:3): left/right pillarbox = 16 (limited black), top marker ~146, mid ~192, bot marker (>512!) ~210
        if (sample_pill_l[0] != 8'd16 || sample_pill_r[0] != 8'd16 ||
            sample_top_mark[0] < 8'd135 || sample_mid_act[0] < 8'd180 || sample_bot_mark[0] < 8'd195) begin
            $error("PAL Mode 0 (4:3) pixel check failed: pill=(%0d,%0d) top=%0d mid=%0d bot=%0d",
                   sample_pill_l[0], sample_pill_r[0], sample_top_mark[0], sample_mid_act[0], sample_bot_mark[0]);
            $fatal(1);
        end
        // Mode 1 (16:9 Letterbox 432->720): FULL width bright (~192) at x=40 & x=1240, AND top/bot cropped into bright active picture!
        if (sample_pill_l[1] < 8'd180 || sample_pill_r[1] < 8'd180 ||
            sample_top_mark[1] < 8'd180 || sample_mid_act[1] < 8'd180 || sample_bot_mark[1] < 8'd180) begin
            $error("PAL Mode 1 (16:9 Letterbox 432->720) pixel check failed: edges=(%0d,%0d) top=%0d mid=%0d bot=%0d",
                   sample_pill_l[1], sample_pill_r[1], sample_top_mark[1], sample_mid_act[1], sample_bot_mark[1]);
            $fatal(1);
        end
        // Mode 2 (16:9 Squeeze 576->720): FULL width bright (~192) at edges AND full 576-line markers preserved at top & bottom!
        if (sample_pill_l[2] < 8'd180 || sample_pill_r[2] < 8'd180 ||
            sample_top_mark[2] < 8'd135 || sample_mid_act[2] < 8'd180 || sample_bot_mark[2] < 8'd195) begin
            $error("PAL Mode 2 (16:9 Squeeze 576->720) pixel check failed: edges=(%0d,%0d) top=%0d mid=%0d bot=%0d",
                   sample_pill_l[2], sample_pill_r[2], sample_top_mark[2], sample_mid_act[2], sample_bot_mark[2]);
            $fatal(1);
        end

        // Signed 13-bit tap overflow regression check (phase==0 horizontal & PAL Letterbox ph==2 vertical)
        if (m0_ph0_hi_cnt < 3 || m1_vph2_hi_cnt < 2) begin
            $error("PAL scaler signed-13b tap wrap regression failed: m0_ph0_hi_cnt=%0d (sum=%0d) m1_vph2_hi_cnt=%0d",
                   m0_ph0_hi_cnt, m0_ph0_sum, m1_vph2_hi_cnt);
            $fatal(1);
        end

        $display("[PAL Stage3 Scaler] HT=%0d HSW=%0d frames=%0d underflows=%0d ph0_hi=%0d/8 vph2_hi=%0d/8 M0=(%0d,%0d,%0d) M1=(%0d,%0d,%0d) M2=(%0d,%0d,%0d)",
                 h_total_meas, hsync_w_meas, f_idx_vis, row_underflows, m0_ph0_hi_cnt, m1_vph2_hi_cnt,
                 sample_pill_l[0], sample_top_mark[0], sample_bot_mark[0],
                 sample_pill_l[1], sample_top_mark[1], sample_bot_mark[1],
                 sample_pill_l[2], sample_top_mark[2], sample_bot_mark[2]);
        $display("PASS ALL PAL STAGE 3 SCALER (720P50 VIC19 3-MODE + 9-BIT ROWS) CHECKS!");
        $finish;
    end

    initial begin
        repeat (10000000) @(posedge pixel_clk);
        $error("[PAL Stage3 Scaler] WATCHDOG TIMEOUT: f_idx=%0d mode_seen=%b zoom_ctrl=%03x zoom_app=%03x retired=%0d/%0d make_row=%0d/%0d v=%0d",
               f_idx_vis, mode_seen, zoom_ctrl, zoom_applied, retired, cycle_pair_end,
               u_raster.make_row, u_raster.make_row_end, u_raster.v);
        $fatal(1);
    end
endmodule


module tb_pal_s3_vbi_hdmi;
    logic core_clk = 1'b0, bus_clk = 1'b0, ctrl_clk = 1'b0;
    always #6.25  core_clk  = ~core_clk;  // 80.000 MHz
    always #5.00  bus_clk   = ~bus_clk;   // 100.000 MHz
    always #10.00 ctrl_clk  = ~ctrl_clk;  // 50.000 MHz

    logic reset = 1'b1;

    // ------------------------------------------------------------------------
    // PAL Philips VBI + ITU-R BT.1119 Line 23 WSS Decoders
    // ------------------------------------------------------------------------
    logic               vbi_valid = 1'b0, vbi_good = 1'b1, vbi_known = 1'b1, vbi_parity = 1'b0, vbi_rep = 1'b0;
    logic [8:0]         vbi_slot = 9'd0;
    logic [9:0]         vbi_pixel = 10'd0;
    logic signed [23:0] vbi_sample = 24'sd0;
    wire [23:0]         f0_l16, f0_l17, f0_l18, f1_l16, f1_l17, f1_l18;
    wire [5:0]          vbi_vmask;
    wire [15:0]         vbi_fseq;
    wire [23:0]         cc_word, wss_word, ped_word, do_word;

    vbi_philips_decoder #(.PAL_MODE(1'b1)) u_vbi (
        .clk(core_clk), .reset,
        .in_valid(vbi_valid), .in_ready(1'b1), .in_good(vbi_good), .in_known(vbi_known),
        .in_parity(vbi_parity), .in_slot(vbi_slot), .in_pixel(vbi_pixel), .in_sample(vbi_sample),
        .f0_l16, .f0_l17, .f0_l18, .f1_l16, .f1_l17, .f1_l18,
        .valid_mask(vbi_vmask), .field_seq(vbi_fseq)
    );

    vbi_cc_wss_decoder #(.PAL_MODE(1'b1)) u_wss (
        .clk(core_clk), .reset,
        .in_valid(vbi_valid), .in_ready(1'b1), .in_good(vbi_good), .in_known(vbi_known),
        .in_parity(vbi_parity), .in_slot(vbi_slot), .in_pixel(vbi_pixel), .in_sample(vbi_sample),
        .in_repaired(vbi_rep), .cc_pop(1'b0),
        .cc_word, .wss_word, .ped_word, .do_word
    );

    task automatic send_pal_philips_line(input bit par, input int slot_i, input logic [23:0] word24, input bit blank_line);
        for (int px = 0; px < 1020; px++) begin
            real ire;
            ire = 0.0;
            if (!blank_line) begin
                real rel;
                rel = real'(px) - 112.0;
                if (rel >= 0.0 && rel < 24.0 * 35.46895) begin
                    int bi;
                    real frac;
                    bit bval;
                    bi   = int'($floor(rel / 35.46895));
                    frac = (rel / 35.46895) - real'(bi);
                    bval = word24[23 - bi];
                    ire  = bval ? ((frac >= 0.5) ? 75.0 : 0.0) : ((frac < 0.5) ? 75.0 : 0.0);
                end
            end
            vbi_valid  <= 1'b1; vbi_good <= 1'b1; vbi_known <= 1'b1; vbi_parity <= par; vbi_rep <= 1'b0;
            vbi_slot   <= 9'(slot_i); vbi_pixel <= 10'(px);
            vbi_sample <= 24'(signed'(int'($rtoi(ire * 4096.0))));
            @(posedge core_clk);
        end
        vbi_valid <= 1'b0;
        @(posedge core_clk);
    endtask

    task automatic send_pal_wss_line23(input bit par, input logic [13:0] wss14);
        localparam logic [28:0] RUNIN   = 29'b11111_000111_000111_000111_000111;
        localparam logic [23:0] STARTCD = 24'h1E3C1F;
        logic [136:0] chips;
        int idx;
        idx = 0;
        for (int i = 28; i >= 0; i--) chips[idx++] = RUNIN[i];
        for (int i = 23; i >= 0; i--) chips[idx++] = STARTCD[i];
        for (int b = 0; b < 14; b++) begin
            if (wss14[b]) begin
                chips[idx++] = 1'b1; chips[idx++] = 1'b1; chips[idx++] = 1'b1;
                chips[idx++] = 1'b0; chips[idx++] = 1'b0; chips[idx++] = 1'b0;
            end else begin
                chips[idx++] = 1'b0; chips[idx++] = 1'b0; chips[idx++] = 1'b0;
                chips[idx++] = 1'b1; chips[idx++] = 1'b1; chips[idx++] = 1'b1;
            end
        end
        for (int px = 0; px < 1020; px++) begin
            real rel, ire;
            int ci;
            rel = real'(px) - 96.0;
            ire = 0.0;
            if (rel >= 0.0) begin
                ci = int'($floor(rel / 3.546895));
                if (ci >= 0 && ci < 137) ire = chips[ci] ? 71.4 : 0.0;
            end
            vbi_valid  <= 1'b1; vbi_good <= 1'b1; vbi_known <= 1'b1; vbi_parity <= par; vbi_rep <= 1'b0;
            vbi_slot   <= 9'd22; vbi_pixel <= 10'(px);
            vbi_sample <= 24'(signed'(int'($rtoi(ire * 4096.0))));
            @(posedge core_clk);
        end
        vbi_valid <= 1'b0;
        @(posedge core_clk);
    endtask

    // ------------------------------------------------------------------------
    // ADV7513 Control (PAL_MODE=1 -> VIC 19 0x3C=0x13 + AVI 4:3 <-> 16:9)
    // ------------------------------------------------------------------------
    tri1 scl, sda;
    wire irq_n, scl_low, sda_low, i2c_done, i2c_start, i2c_read, hdmi_ready, hdmi_fault;
    wire [6:0] i2c_addr;
    wire [7:0] i2c_reg, i2c_wdata, i2c_rdata;
    wire [1:0] i2c_err;
    wire [3:0] hdmi_fcode;
    logic wide_req = 1'b0;
    wire  wide_app;
    assign scl = scl_low ? 1'b0 : 1'bz;
    assign sda = sda_low ? 1'b0 : 1'bz;

    i2c_register_master #(.QUARTER(4), .TIMEOUT_CYCLES(2000)) u_i2c (
        .clk(ctrl_clk), .reset, .start(i2c_start), .read_cmd(i2c_read), .address(i2c_addr),
        .reg_address(i2c_reg), .write_data(i2c_wdata), .scl_in(scl), .sda_in(sda),
        .scl_low, .sda_low, .busy(), .done(i2c_done), .error(i2c_err), .read_data(i2c_rdata),
        .recovery_failed(), .recovery_attempted(), .bus_levels()
    );

    adv7513_control #(
        .POLL_CYCLES(50), .RETRY_CYCLES(100), .EDID_POLLS(4),
        .AUDIO_ENABLE(1), .AUDIO_RATE_HZ(44100), .REQUIRE_MONITOR_SENSE(0),
        .DIRECT_480(1'b0), .PAL_MODE(1'b1)
    ) u_adv (
        .clk(ctrl_clk), .reset, .irq_n,
        .start(i2c_start), .read_cmd(i2c_read), .address(i2c_addr),
        .reg_address(i2c_reg), .write_data(i2c_wdata),
        .done(i2c_done), .bus_error(i2c_err), .read_data(i2c_rdata),
        .ready(hdmi_ready), .fault(hdmi_fault), .fault_code(hdmi_fcode),
        .audio_mode(2'b00), .audio_mode_applied(), .audio_mode_busy(), .audio_clk_48k(),
        .video_aspect_wide(wide_req), .video_aspect_applied(wide_app),
        .video_interlaced(1'b0), .video_interlaced_applied()
    );

    adv7513_model u_sink (.scl, .sda, .irq_n);

    // ------------------------------------------------------------------------
    // yiq_dnr_csr (PAL_MODE=1 -> default vstart=36, max=72, reject=73)
    // ------------------------------------------------------------------------
    logic        csr_write = 1'b0;
    logic [31:0] csr_wdata = 32'd0;
    wire [8:0]   csr_zoom_bus;
    yiq_dnr_csr #(.PAL_MODE(1'b1)) u_csr (
        .bus_clk, .bus_reset(reset), .core_clk, .core_reset(reset),
        .read(1'b0), .write(1'b0), .writedata(csr_wdata), .byteenable(4'hF), .readdata(),
        .y_requested(), .c_requested(), .dehalo_requested(), .rf_mtf_requested(), .ire0_requested(),
        .y_applied(2'd0), .c_applied(2'd0),
        .cti_read(1'b0), .cti_write(csr_write), .cti_readdata(), .cti_waitrequest(),
        .cti_requested(), .rf_eq_ctrl_bus(), .p2_ctrl_bus(), .zoom_ctrl_bus(csr_zoom_bus)
    );

    initial begin
        begin : init_pal_edid
            logic [7:0] sum0, sum1;
            for (int i = 0; i < 256; i++) u_sink.edid[i] = 8'h00;
            u_sink.edid[0] = 8'h00; u_sink.edid[1] = 8'hFF; u_sink.edid[2] = 8'hFF; u_sink.edid[3] = 8'hFF;
            u_sink.edid[4] = 8'hFF; u_sink.edid[5] = 8'hFF; u_sink.edid[6] = 8'hFF; u_sink.edid[7] = 8'h00;
            u_sink.edid[18] = 8'h01; u_sink.edid[19] = 8'h03; u_sink.edid[20] = 8'h80; u_sink.edid[126] = 8'h01;
            sum0 = 8'h00;
            for (int i = 0; i < 127; i++) sum0 = sum0 + u_sink.edid[i];
            u_sink.edid[127] = 8'h00 - sum0;
            u_sink.edid[128] = 8'h02; u_sink.edid[129] = 8'h03; u_sink.edid[130] = 8'd12; u_sink.edid[131] = 8'h40;
            u_sink.edid[132] = 8'h41; u_sink.edid[133] = 8'h13;
            u_sink.edid[134] = 8'h65; u_sink.edid[135] = 8'h03; u_sink.edid[136] = 8'h0C;
            u_sink.edid[137] = 8'h00; u_sink.edid[138] = 8'h10; u_sink.edid[139] = 8'h00;
            sum1 = 8'h00;
            for (int i = 128; i < 255; i++) sum1 = sum1 + u_sink.edid[i];
            u_sink.edid[255] = 8'h00 - sum1;
            u_sink.hpd = 1'b1;
        end

        repeat (20) @(posedge core_clk);
        reset <= 1'b0;

        // yiq_dnr_csr PAL zoom bounds
        repeat (25) @(posedge core_clk);
        if (csr_zoom_bus !== 9'd36) begin
            $error("PAL yiq_dnr_csr ZOOM_INIT mismatch: got %0d (exp 36)", csr_zoom_bus);
            $fatal(1);
        end
        @(posedge bus_clk); csr_write <= 1'b1; csr_wdata <= 32'h5A4D_00C8;
        @(posedge bus_clk); csr_write <= 1'b0;
        repeat (25) @(posedge core_clk);
        if (csr_zoom_bus !== {2'd1, 7'd72}) begin
            $error("PAL yiq_dnr_csr failed to accept vstart=72: got 0x%03x", csr_zoom_bus);
            $fatal(1);
        end
        @(posedge bus_clk); csr_write <= 1'b1; csr_wdata <= 32'h5A4D_00C9;
        @(posedge bus_clk); csr_write <= 1'b0;
        repeat (25) @(posedge core_clk);
        if (csr_zoom_bus !== {2'd1, 7'd72}) begin
            $error("PAL yiq_dnr_csr failed to reject vstart=73: got 0x%03x", csr_zoom_bus);
            $fatal(1);
        end

        // PAL Philips VBI + Line 23 WSS + Extended Dropout Window
        send_pal_philips_line(1'b0, 15, 24'h80EEEE, 1'b0);
        send_pal_philips_line(1'b0, 16, 24'h8BA039, 1'b0);
        send_pal_philips_line(1'b0, 17, 24'hF80001, 1'b0);
        send_pal_wss_line23(1'b0, 14'h2A57);
        send_pal_philips_line(1'b1, 15, 24'h80EEEE, 1'b0);
        send_pal_philips_line(1'b1, 16, 24'h881234, 1'b0);
        send_pal_philips_line(1'b1, 17, 24'hF80002, 1'b0);
        send_pal_wss_line23(1'b1, 14'h0008);
        repeat (10) @(posedge core_clk);
        if (vbi_vmask !== 6'b111111 || f0_l16 !== 24'h80EEEE || f0_l17 !== 24'h8BA039 || f0_l18 !== 24'hF80001 ||
            f1_l16 !== 24'h80EEEE || f1_l17 !== 24'h881234 || f1_l18 !== 24'hF80002 || vbi_fseq < 16'd1) begin
            $error("PAL Philips VBI decode mismatch: mask=%b f0=(%06x,%06x,%06x) f1=(%06x,%06x,%06x) seq=%0d",
                   vbi_vmask, f0_l16, f0_l17, f0_l18, f1_l16, f1_l17, f1_l18, vbi_fseq);
            $fatal(1);
        end
        if (wss_word[23:20] !== 4'h5 || !wss_word[19] || wss_word[13:0] !== 14'h2A57) begin
            $error("PAL Line 23 WSS 16:9 Anamorphic mismatch: wss_word=0x%06x", wss_word);
            $fatal(1);
        end
        send_pal_wss_line23(1'b0, 14'h153B);
        repeat (5) @(posedge core_clk);
        if (!wss_word[19] || wss_word[13:0] !== 14'h153B) begin
            $error("PAL Line 23 WSS 16:9 Letterbox mismatch: wss_word=0x%06x", wss_word);
            $fatal(1);
        end
        send_pal_wss_line23(1'b0, 14'h1530);
        repeat (5) @(posedge core_clk);
        if (wss_word[13:0] !== 14'h153B) begin
            $error("PAL Line 23 WSS accepted bad Group 1 parity: wss_word=0x%06x", wss_word);
            $fatal(1);
        end
        send_pal_wss_line23(1'b0, 14'h0008);
        repeat (5) @(posedge core_clk);
        if (wss_word[13:0] !== 14'h0008) begin
            $error("PAL Line 23 WSS 4:3 mismatch: wss_word=0x%06x", wss_word);
            $fatal(1);
        end
        for (int px = 0; px < 1020; px++) begin
            vbi_valid <= 1'b1; vbi_good <= 1'b1; vbi_known <= 1'b1; vbi_parity <= 1'b0;
            vbi_slot <= 9'd280; vbi_pixel <= 10'(px); vbi_sample <= 24'sd0;
            vbi_rep <= (px >= 940 && px < 960);
            @(posedge core_clk);
        end
        vbi_valid <= 1'b0; vbi_rep <= 1'b0;
        repeat (5) @(posedge core_clk);
        if (do_word[15:0] < 16'd1) begin
            $error("PAL extended active dropout window missed dropout: do_word=0x%06x", do_word);
            $fatal(1);
        end

        // ADV7513 PAL VIC 19 (0x13) + runtime 4:3 -> 16:9 AVI
        wait (hdmi_ready == 1'b1);
        if (hdmi_fault || u_sink.registers[8'h3c] !== 8'h13 || u_sink.registers[8'h56] !== 8'h69) begin
            $error("ADV7513 PAL init mismatch: fault=%0b reg3c=0x%02x reg56=0x%02x",
                   hdmi_fault, u_sink.registers[8'h3c], u_sink.registers[8'h56]);
            $fatal(1);
        end
        wide_req <= 1'b1;
        wait (wide_app == 1'b1);
        if (!hdmi_ready || u_sink.registers[8'h3c] !== 8'h13 || u_sink.registers[8'h56] !== 8'h6a) begin
            $error("ADV7513 PAL wide switch mismatch: ready=%0b reg3c=0x%02x reg56=0x%02x",
                   hdmi_ready, u_sink.registers[8'h3c], u_sink.registers[8'h56]);
            $fatal(1);
        end

        $display("[PAL Stage3 VBI+WSS+HDMI+CSR] VIC=0x%02x AVI=0x%02x VBI=%06x/%06x WSS=0x%04x do=%0d",
                 u_sink.registers[8'h3c], u_sink.registers[8'h56], f0_l16, f0_l17, wss_word[13:0], do_word[15:0]);
        $display("PASS ALL PAL STAGE 3 VBI+WSS+HDMI+CSR CHECKS!");
        $finish;
    end
endmodule
