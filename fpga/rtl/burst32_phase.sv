module burst32_phase #(
    parameter bit PAL_MODE = 1'b0
) (
    input logic clk, reset, cancel,
    input logic sample_valid, sample_good, line_gap,
    input logic sample_rf_bad_q = 1'b0,
    input logic signed [23:0] sample_data,
    input logic [9:0] pixel,
    input logic [63:0] sample_line,
    input logic meta_valid, meta_good, meta_known, meta_parity,
    input logic [8:0] meta_slot,
    input logic [63:0] meta_line,
    output logic out_valid, out_good, out_strong,
    output logic out_vswitch,
    output logic signed [15:0] out_phase,
    output logic [7:0] out_amp,
    output logic [63:0] out_line
);
    // 32 consecutive samples of the corrected 4fsc raster. The sign convention
    // matches ntsc_burst_measure: I is sine and Q is cosine of the pixel phase.
    typedef enum logic [2:0] {WAIT_WINDOW, COLLECT, INITIALIZE, ROTATE, MEASURED} state_t;
    state_t state;
    logic [4:0] count;
    logic window_good;
    logic [63:0] window_line;
    logic signed [27:0] sum_i, sum_q;
    // Inner 20-sample flat burst core (pixels 84..103 = 5 cycles) for ramp-free AGC amplitude.
    // Computed sequentially during ROTATE iterations 0..4 on 18-bit core_i/q + 1 DSP (*2704),
    // eliminating the 29-bit combinational hypotenuse + 41-bit 4-term adder tree (~275 ALMs saved).
    logic signed [27:0] core_i, core_q;
    wire signed [27:0] sample_ext = 28'($signed(sample_data));
    logic [17:0] c_max_r, c_min_r;
    logic [18:0] c_hyp_r;
    (* multstyle = "dsp" *) logic [30:0] c_amp_prod_r;
    logic [7:0] core_amp8;
    wire [18:0] c_seg_s0 = {1'b0, c_max_r} + {4'd0, c_min_r[17:3]};
    wire [18:0] c_seg_s1 = {1'b0, c_max_r} - {5'd0, c_max_r[17:4]} + {3'd0, c_min_r[17:2]} + {4'd0, c_min_r[17:3]};
    wire [18:0] c_seg_s2 = {1'b0, c_max_r} - {4'd0, c_max_r[17:3]} - {6'd0, c_max_r[17:5]} + {2'd0, c_min_r[17:1]} + {5'd0, c_min_r[17:4]};
    wire [16:0] c_amp_q  = (c_amp_prod_r + 31'd8192) >> 14;
    logic signed [29:0] x, y, sx, sy;
    logic signed [15:0] phase;
    logic [3:0] iteration, sh_rem;
    logic rot_shift;
    function automatic logic signed [15:0] angle(input logic [3:0] k);
        case(k)
            0:angle=8192; 1:angle=4836; 2:angle=2555; 3:angle=1297;
            4:angle=651; 5:angle=326; 6:angle=163; 7:angle=81;
            8:angle=41; 9:angle=20; 10:angle=10; 11:angle=5;
            12:angle=3; 13:angle=1; 14:angle=1; default:angle=0;
        endcase
    endfunction

    // CORDIC vectoring produces gain * 16 * 4096 counts per IRE of burst.
    // ceil(1.646760258 * 16 * 4096 * {1.25, 8, 36}).
    localparam logic [9:0]  W32_START    = PAL_MODE ? 10'd2    : 10'd78;
    localparam logic [9:0]  CORE_START   = PAL_MODE ? 10'd8    : 10'd84;
    localparam logic [9:0]  CORE_END     = PAL_MODE ? 10'd27   : 10'd103;
    localparam logic [30:0] AMP_SCALE    = 31'd2704;
    localparam logic signed [29:0] WEAK_MIN = 30'sd134903;
    localparam logic signed [29:0] STRONG_MIN = 30'sd863377;
    localparam logic signed [29:0] STRONG_MAX = 30'sd3885192; // 36 IRE peak (72 IRE p-p = 1.8x nominal)
    localparam logic signed [15:0] PHASE_OUTLIER = PAL_MODE ? 16'sd1536 : 16'sd1024;
    localparam logic [2:0] HOLD_MAX = 3'd4; // Up to 4 consecutive burst-corrupted lines
    logic previous_strong, previous_parity;
    logic previous_vswitch, vswitch_known;
    logic [8:0] previous_slot;
    logic signed [15:0] previous_phase;
    logic [2:0] hold_run;
    logic rf_check_q;
    logic captured_gap;
    wire adjacent = previous_strong && meta_known && meta_parity == previous_parity &&
                    {1'b0, meta_slot} == {1'b0, previous_slot} + 10'd1;
    // PAL swinging-burst bimodal step: +V -> -V (v=1) steps by +105 (+0.576 deg); -V -> +V (v=0) steps by -32663 (-179.424 deg).
    wire signed [15:0] pal_err_v1 = phase - (previous_phase + 16'sd105);
    wire signed [15:0] pal_err_v0 = phase - (previous_phase - 16'sd32663);
    wire pal_hit_v1 = (pal_err_v1 >= -16'sd4096) && (pal_err_v1 <= 16'sd4096);
    wire pal_hit_v0 = (pal_err_v0 >= -16'sd4096) && (pal_err_v0 <= 16'sd4096);
    wire pal_next_v = vswitch_known ? !previous_vswitch : (pal_hit_v1 ? 1'b1 : 1'b0);
    wire pal_v_ready = vswitch_known ? adjacent : (adjacent && (pal_hit_v1 || pal_hit_v0));
    wire signed [15:0] predicted = PAL_MODE
        ? (previous_phase + ((!previous_vswitch) ? 16'sd105 : -16'sd32663))
        : (previous_phase ^ 16'sh8000);
    wire signed [15:0] phase_error = PAL_MODE
        ? (vswitch_known ? (phase - predicted) : (pal_hit_v1 ? pal_err_v1 : pal_err_v0))
        : (phase - predicted);
    wire supported = state == MEASURED && window_good && window_line == meta_line;
    wire can_hold = adjacent && (!PAL_MODE || vswitch_known) && meta_good && !captured_gap && (hold_run < HOLD_MAX);
    wire burst_amp_ok = (x >= STRONG_MIN) && (x <= STRONG_MAX);
    wire phase_outlier = can_hold && (phase_error < -PHASE_OUTLIER || phase_error > PHASE_OUTLIER);
    wire strong_burst = supported && burst_amp_ok && !phase_outlier;
    wire hold_weak = can_hold && supported && x >= WEAK_MIN && x < STRONG_MIN &&
                     phase_error >= -16'sd10922 && phase_error <= 16'sd10922;
    wire hold_dropout = can_hold && state == MEASURED && !window_good && window_line == meta_line;
    wire hold_outlier = can_hold && supported && (x > STRONG_MAX || (x >= STRONG_MIN && phase_outlier));
    wire hold_one = hold_weak || hold_dropout || hold_outlier;
    wire signed [15:0] raw_chosen = strong_burst ? phase : (hold_one ? predicted : 16'sd0);
    wire signed [15:0] pal_unwrapped = raw_chosen + (pal_next_v ? -16'sd8192 : 16'sd8192);
    always_ff @(posedge clk) begin
        out_valid <= 0;
        if (reset || cancel) begin
            state <= WAIT_WINDOW;
            previous_strong <= 0;
            previous_vswitch <= 1'b0;
            vswitch_known <= 1'b0;
            hold_run <= 3'd0;
            rf_check_q <= 1'b0;
            out_good <= 0;
            out_strong <= 0;
            out_vswitch <= 1'b0;
            out_phase <= 0;
            out_amp <= 8'd0;
            out_line <= 0;
        end else begin
            if (meta_valid) begin
                out_valid <= 1;
                out_line <= meta_line;
                out_good <= PAL_MODE ? ((strong_burst || hold_one) && pal_v_ready) : (strong_burst || hold_one);
                out_strong <= PAL_MODE ? (strong_burst && pal_v_ready) : strong_burst;
                out_vswitch <= PAL_MODE ? (pal_v_ready && pal_next_v) : 1'b0;
                out_phase <= PAL_MODE ? (pal_v_ready ? pal_unwrapped : 16'sd0) : raw_chosen;
                out_amp <= !strong_burst ? 8'd0 : core_amp8;
                if (strong_burst && meta_good && meta_known && !captured_gap) begin
                    previous_strong <= 1'b1;
                    hold_run <= 3'd0;
                    previous_phase <= phase;
                    if (PAL_MODE) begin
                        if (pal_v_ready) begin
                            vswitch_known <= 1'b1;
                            previous_vswitch <= pal_next_v;
                        end else begin
                            vswitch_known <= 1'b0;
                        end
                    end
                end else if (hold_one) begin
                    previous_strong <= 1'b1;
                    hold_run <= hold_run + 3'd1;
                    previous_phase <= predicted;
                    if (PAL_MODE) previous_vswitch <= pal_next_v;
                end else begin
                    previous_strong <= 1'b0;
                    vswitch_known <= 1'b0;
                    hold_run <= 3'd0;
                    previous_phase <= phase;
                end
                previous_slot <= meta_slot;
                previous_parity <= meta_parity;
                state <= WAIT_WINDOW;
                rf_check_q <= 1'b0;
            end
            if (sample_valid && pixel == 0) begin
                state <= WAIT_WINDOW;
                rf_check_q <= 1'b0;
                if (line_gap) begin
                    previous_strong <= 0;
                    vswitch_known <= 1'b0;
                    hold_run <= 3'd0;
                end
            end else if (sample_valid && pixel == W32_START) begin
                // Reject rather than restart a window with a duplicate first coordinate.
                window_good <= sample_good && state == WAIT_WINDOW;
                rf_check_q <= 1'b1;
                captured_gap <= line_gap;
                window_line <= sample_line;
                sum_i <= 0;
                sum_q <= -sample_ext;
                core_i <= 0;
                core_q <= 0;
                count <= 1;
                state <= COLLECT;
            end else if (!meta_valid) begin
                rf_check_q <= 1'b0;
                if (rf_check_q && sample_rf_bad_q)
                    window_good <= 1'b0;
                case (state)
                    COLLECT: if (sample_valid) begin
                        window_good <= window_good && !(rf_check_q && sample_rf_bad_q) && sample_good &&
                                       pixel == W32_START + {5'b0,count} && sample_line == window_line;
                        rf_check_q <= 1'b1;
                        case (pixel[1:0])
                            0: sum_q <= sum_q + sample_ext;
                            1: sum_i <= sum_i + sample_ext;
                            2: sum_q <= sum_q - sample_ext;
                            3: sum_i <= sum_i - sample_ext;
                        endcase
                        if (pixel >= CORE_START && pixel <= CORE_END) begin
                            case (pixel[1:0])
                                0: core_q <= core_q + sample_ext;
                                1: core_i <= core_i + sample_ext;
                                2: core_q <= core_q - sample_ext;
                                3: core_i <= core_i - sample_ext;
                            endcase
                        end
                        count <= count + 1'b1;
                        if (count == 31) state <= INITIALIZE;
                    end
                    INITIALIZE: begin
                        logic [27:0] ci_a, cq_a;
                        x <= sum_i < 0 ? -30'($signed(sum_i)) : 30'($signed(sum_i));
                        y <= sum_i < 0 ? -30'($signed(sum_q)) : 30'($signed(sum_q));
                        phase <= sum_i < 0 ? 16'sh8000 : 16'd0;
                        ci_a = core_i[27] ? 28'(-core_i) : 28'(core_i);
                        cq_a = core_q[27] ? 28'(-core_q) : 28'(core_q);
                        c_max_r <= (ci_a >= cq_a) ? ci_a[27:10] : cq_a[27:10];
                        c_min_r <= (ci_a >= cq_a) ? cq_a[27:10] : ci_a[27:10];
                        iteration <= 0;
                        sh_rem <= 4'd0;
                        rot_shift <= 1'b0;
                        sx <= sum_i < 0 ? -30'($signed(sum_i)) : 30'($signed(sum_i));
                        sy <= sum_i < 0 ? -30'($signed(sum_q)) : 30'($signed(sum_q));
                        state <= ROTATE;
                    end
                    ROTATE: begin
                        if (rot_shift) begin
                            sx <= sx >>> 1;
                            sy <= sy >>> 1;
                            if (sh_rem == 4'd1) rot_shift <= 1'b0;
                            sh_rem <= sh_rem - 4'd1;
                        end else begin
                            logic signed [29:0] nx, ny;
                            nx = y >= 0 ? (x + sy) : (x - sy);
                            ny = y >= 0 ? (y - sx) : (y + sx);
                            x <= nx;
                            y <= ny;
                            phase <= y >= 0 ? phase + angle(iteration) : phase - angle(iteration);
                            case (iteration)
                                4'd0: c_hyp_r <= c_seg_s0;
                                4'd1: if (c_seg_s1 > c_hyp_r) c_hyp_r <= c_seg_s1;
                                4'd2: if (c_seg_s2 > c_hyp_r) c_hyp_r <= c_seg_s2;
                                4'd3: c_amp_prod_r <= 31'(c_hyp_r) * AMP_SCALE;
                                4'd4: core_amp8 <= (|c_amp_q[16:8]) ? 8'd255 : c_amp_q[7:0];
                                default: ;
                            endcase
                            if (iteration == 4'd15) begin
                                state <= MEASURED;
                            end else begin
                                iteration <= iteration + 4'd1;
                                sx <= nx;
                                sy <= ny;
                                sh_rem <= iteration + 4'd1;
                                rot_shift <= 1'b1;
                            end
                        end
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
