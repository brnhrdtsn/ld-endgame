// Eight 40 MHz RF samples per power estimate. The FM phase detector has
// already computed I^2+Q^2 on this RF timeline. A running reference adapts
// to player gain; the thresholds below are in power, not amplitude.
module rf_dropout_mask (
    input wire clk, reset, valid,
    input wire [63:0] rf_index, pixel_index,
    input wire [17:0] power_sample,
    input wire signed [23:0] rf_sample = 24'sd0,
    input wire fm_rep_valid = 1'b0,
    input wire [4:0] fm_rep_group = 5'd0,
    output wire pixel_mask,
    output wire pixel_shallow
);
    logic [20:0] sum;
    logic [17:0] min_p;
    logic [9:0]  ire_sum;
    logic [63:0] previous;
    logic started;
    wire sequential = started && rf_index == previous + 64'd1 && rf_index != 0;
    logic complete_group;
    logic [25:0] reference;
    wire signed [11:0] rf_ire_s = rf_sample[23:12];
    wire [6:0] rf_ire_u = rf_ire_s <= 12'sd0 ? 7'd0 : (rf_ire_s >= 12'sd127 ? 7'd127 : rf_ire_s[6:0]);
    wire [20:0] total = sum + {3'b0,power_sample};
    wire [9:0]  ire_total = ire_sum + {3'b0,rf_ire_u};
    wire [17:0] mean_power = total[20:3];
    wire [6:0]  mean_ire = ire_total[9:3];
    wire [17:0] typical = reference[25:8];
    // PQ Pack 9 (#1 v3): 2-segment optical OTF frequency normalization (0 DSPs).
    // Compensates real LaserDisc -1.1..-1.6 dB/MHz optical roll-off at bright high-frequency
    // white edges (9.3-11.2 MHz) so pre-emphasized highlights do not trigger false fades.
    wire [3:0] otf_seg2_raw = 4'd2 + {1'b0, (mean_ire - 7'd32) >> 3};
    wire [3:0] otf_drop = (mean_ire <= 7'd32) ? {2'b00, mean_ire[5:4]}
                        : (otf_seg2_raw > 4'd10 ? 4'd10 : otf_seg2_raw);
    wire [12:0] typ32 = typical[17:5];
    wire [17:0] otf_sub = (otf_drop[0] ? {5'd0, typ32}        : 18'd0)
                        + (otf_drop[1] ? {4'd0, typ32, 1'b0}  : 18'd0)
                        + (otf_drop[2] ? {3'd0, typ32, 2'b00} : 18'd0)
                        + (otf_drop[3] ? {2'd0, typ32, 3'b000}: 18'd0);
    wire [17:0] typical_eff = (typical > otf_sub) ? (typical - otf_sub) : 18'd0;
    wire [17:0] group_min = (power_sample < min_p) ? power_sample : min_p;
    // 6/32 (18.75%) mean seed catches deep fades; narrow complete RF null (< 1/32 = 3.1% power
    // with group mean < 1/2) catches 2-5 sample FM-click pits that dilute across 8 samples.
    // 19/32 (59.4%) shallow flag feeds downstream Bayesian fusion.
    wire deep_null = (group_min < (typical_eff >> 5)) && (mean_power < (typical_eff >> 1));
    wire seed = (mean_power < (typical_eff >> 3) + (typical_eff >> 4)) || deep_null;
    wire shoulder = mean_power < (typical_eff >> 2) + (typical_eff >> 4);
    wire shallow_now = mean_power < (typical_eff >> 1) + (typical_eff >> 4) + (typical_eff >> 5);
    wire group_tick = valid && sequential && complete_group && (&rf_index[2:0]);
    logic [15:0] precursor, marked;
    logic [18:0] shallow_pipe;
    logic [2:0] weak_history;
    logic in_dropout;
    logic [11:0] hold_groups;
    wire connected = shoulder || (|weak_history);
    wire dropout_now = in_dropout || shoulder || seed;
    // When a seed arrives, include the preceding connected shoulder. In
    // the forward direction the run can continue for as long as it lasts.
    wire [15:0] next_marks = {marked[14:0],1'b0} |
        (seed ? {precursor[14:0],1'b1} : 16'b0) |
        {15'b0,in_dropout && connected};
    logic [4:0] padding;
    // The center of this five-group dilation is group (current - 18).
    wire [60:0] store_group = rf_index[63:3] - 61'd18;
    logic [12:0] groups;
    wire store = group_tick && groups >= 18;
    always_ff @(posedge clk) begin
        if (reset) begin
            started <= 0;
            complete_group <= 0;
            groups <= 0;
            reference <= 0;
            ire_sum <= 0;
            precursor <= 0;
            marked <= 0;
            shallow_pipe <= 0;
            padding <= 0;
            weak_history <= 0;
            in_dropout <= 0;
            hold_groups <= 0;
        end else if (valid) begin
            started <= 1;
            previous <= rf_index;
            if (!sequential || rf_index[2:0] == 0) begin
                sum <= {3'b0,power_sample};
                min_p <= power_sample;
                ire_sum <= {3'b0,rf_ire_u};
            end else begin
                sum <= total;
                if (power_sample < min_p) min_p <= power_sample;
                ire_sum <= ire_total;
            end
            if (!sequential || rf_index[2:0] == 0)
                complete_group <= rf_index[2:0] == 0;
            if (!sequential) begin
                groups <= 0;
                precursor <= 0;
                marked <= 0;
                shallow_pipe <= 0;
                padding <= 0;
                weak_history <= 0;
                in_dropout <= 0;
                hold_groups <= 0;
                reference <= 0;
            end else if (group_tick) begin
                if (groups != 13'd8191) groups <= groups + 1'b1;
                // Freeze RF power reference during dropouts (up to ~6.4 lines) so long scratches
                // do not collapse typical and blind the detector on trailing dropout tails.
                if (groups == 0) begin
                    reference <= {mean_power,8'b0};
                    hold_groups <= 0;
                end else if (dropout_now && hold_groups < 12'd2048) begin
                    hold_groups <= hold_groups + 12'd1;
                end else begin
                    reference <= reference - {8'b0,typical} + {8'b0,mean_power};
                    if (!dropout_now) hold_groups <= 0;
                end
                weak_history <= {weak_history[1:0],shoulder};
                precursor <= connected ? {precursor[14:0],1'b1} : 16'd0;
                in_dropout <= seed || (in_dropout && connected);
                marked <= next_marks;
                shallow_pipe <= {shallow_pipe[17:0], shallow_now};
                padding <= {padding[3:0],marked[15]};
            end
        end
    end
    // At group g, marked[15] describes g-16. padding[3:0] covers
    // g-20..g-17, so this write is centered on g-18. Pack 2 consecutive 2-bit
    // groups {odd, even} into one 2048x4 M20K (1 M20K instead of 2 M20Ks!).
    (* ramstyle="M20K,no_rw_check" *) logic [3:0] masks[0:2047];
    logic [3:0] word_q;
    logic [1:0] even_pair, bypass_q;
    logic even_valid, bypass_hit_q, px_odd_q;
    logic retained;
    logic [60:0] newest;
    logic [12:0] count;
    logic [31:0] fm_rep_grp;
    wire [31:0] store_eq, rep_eq, rep_set;
    for (genvar g = 0; g < 32; g++) begin : gen_rep_dec
        assign store_eq[g] = (store_group[4:0] == 5'(g));
        assign rep_eq[g]   = (fm_rep_group == 5'(g));
        assign rep_set[g]  = fm_rep_valid && (rep_eq[g] || rep_eq[(g + 31) % 32]);
    end
    wire fm_rep_hit = fm_rep_grp[store_group[4:0]] || (fm_rep_valid && (fm_rep_group == store_group[4:0]));
    wire [1:0] store_bits = {marked[15] || (|padding[3:0]) || fm_rep_hit, (|shallow_pipe[18:16])};
    wire [60:0] age = newest - pixel_index[63:3];
    // Checking the full index prevents aliases on a new stream or wrap.
    // Whenever even_valid==1, even_group === newest, so pixel_index[63:3]==even_group iff age==0 (-61 FFs, -61b cmp).
    always_ff @(posedge clk) begin
        if (reset || (valid && !sequential)) begin
            count <= 0;
            even_valid <= 1'b0;
            fm_rep_grp <= 32'd0;
        end else begin
            for (int g = 0; g < 32; g++) begin
                if (store && store_eq[g]) fm_rep_grp[g] <= 1'b0;
                else if (rep_set[g])      fm_rep_grp[g] <= 1'b1;
            end
            if (store) begin
                if (!store_group[0]) begin
                    even_pair <= store_bits;
                    even_valid <= 1'b1;
                end else begin
                    masks[store_group[11:1]] <= {store_bits, even_pair};
                    even_valid <= 1'b0;
                end
                newest <= store_group;
                if (count < 4096) count <= count + 1'b1;
            end
        end
        word_q <= masks[pixel_index[14:4]];
        px_odd_q <= pixel_index[3];
        bypass_hit_q <= even_valid && (age == 61'd0);
        bypass_q <= even_pair;
        retained <= !reset && !(valid && !sequential) && age < {48'd0,count} &&
            !(store && store_group[0] && store_group[11:1] == pixel_index[14:4]);
    end
    wire [1:0] bit_q = bypass_hit_q ? bypass_q : (px_odd_q ? word_q[3:2] : word_q[1:0]);
    assign pixel_mask = retained && bit_q[1];
    assign pixel_shallow = retained && bit_q[0] && !bit_q[1];
endmodule
