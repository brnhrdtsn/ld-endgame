// Four ordered 8-tap beats per pixel; group-delay-corrected coefficients.
// Global pipeline stall provides lossless output backpressure. Q12 samples/Q17 coefficients.
module ntsc_resampler_mac #(
    parameter COEFFICIENT_FILE = "coefficients.bin"
)(
    input logic clk, reset,
    input logic in_valid, output logic in_ready,
    input logic [191:0] in_samples,
    input logic in_good,
    input logic [1:0] in_group,
    input logic [7:0] in_phase,
    input logic [63:0] in_index,
    output logic out_valid, input logic out_ready,
    output logic signed [23:0] out_sample,
    output logic out_good, out_clipped,
    output logic [63:0] out_index,
    output logic [7:0] out_phase
, output wire drain_idle
);

    // Group-delay correction gives each fractional phase an asymmetric impulse response.
    // Split into Inner (groups 1,2: 512x120 = 3 M20Ks) and Outer (groups 0,3: 512x120 = 3 M20Ks)
    // to eliminate non-constant sign-extension MSB waste (6 M20Ks vs 8 M20Ks, 100% bit-exact
    // for both NTSC coefficients.bin and wideband PAL coefficients_pal.bin!).
    (* ramstyle="M20K" *) logic [119:0] rom_inner [0:511];
    (* ramstyle="M20K" *) logic [119:0] rom_outer [0:511];
    initial begin : init_roms
        logic [143:0] tmp_rom [0:1023];
        $readmemb(COEFFICIENT_FILE, tmp_rom);
        for (int ph = 0; ph < 256; ph++) begin
            for (int half = 0; half < 2; half++) begin
                logic [143:0] wi, wo;
                logic [126:0] packed_in;
                logic [112:0] packed_out;
                wi = tmp_rom[{ph[7:0], (half ? 2'd2 : 2'd1)}];
                if (half == 0) begin
                    packed_in = {
                        wi[7*18 +: 17], wi[6*18 +: 17], wi[5*18 +: 15], wi[4*18 +: 15],
                        wi[3*18 +: 16], wi[2*18 +: 16], wi[1*18 +: 16], wi[0*18 +: 15]
                    };
                end else begin
                    packed_in = {
                        wi[0*18 +: 17], wi[1*18 +: 17], wi[2*18 +: 15], wi[3*18 +: 15],
                        wi[4*18 +: 16], wi[5*18 +: 16], wi[6*18 +: 16], wi[7*18 +: 15]
                    };
                end
                wo = tmp_rom[{ph[7:0], (half ? 2'd3 : 2'd0)}];
                packed_out = {
                    wo[7*18 +: 15], wo[6*18 +: 15], wo[5*18 +: 15], wo[4*18 +: 14],
                    wo[3*18 +: 14], wo[2*18 +: 14], wo[1*18 +: 13], wo[0*18 +: 13]
                };
                rom_inner[{ph[7:0], half[0]}] = packed_in[119:0];
                rom_outer[{ph[7:0], half[0]}] = {packed_in[126:120], packed_out};
                // synthesis translate_off
                for (int t = 0; t < 8; t++) begin
                    logic signed [17:0] exp_i, got_i, exp_o, got_o;
                    int ti;
                    ti    = (half == 0) ? t : (7 - t);
                    exp_i = $signed(wi[ti*18 +: 18]);
                    case (t)
                        0: got_i = {{3{packed_in[14]}},  packed_in[0   +: 15]};
                        1: got_i = {{2{packed_in[30]}},  packed_in[15  +: 16]};
                        2: got_i = {{2{packed_in[46]}},  packed_in[31  +: 16]};
                        3: got_i = {{2{packed_in[62]}},  packed_in[47  +: 16]};
                        4: got_i = {{3{packed_in[77]}},  packed_in[63  +: 15]};
                        5: got_i = {3'b000,              packed_in[78  +: 15]};
                        6: got_i = {packed_in[109],      packed_in[93  +: 17]};
                        default: got_i = {packed_in[126], packed_in[110 +: 17]};
                    endcase
                    if (got_i !== exp_i)
                        $fatal(1, "ntsc_resampler_mac inner tap overflow at ph=%0d half=%0d t=%0d: exp=%0d got=%0d", ph, half, t, exp_i, got_i);
                    exp_o = $signed(wo[t*18 +: 18]);
                    case (t)
                        0: got_o = {{5{packed_out[12]}},  packed_out[0  +: 13]};
                        1: got_o = {{5{packed_out[25]}},  packed_out[13 +: 13]};
                        2: got_o = {{4{packed_out[39]}},  packed_out[26 +: 14]};
                        3: got_o = {{4{packed_out[53]}},  packed_out[40 +: 14]};
                        4: got_o = {{4{packed_out[67]}},  packed_out[54 +: 14]};
                        5: got_o = {{3{packed_out[82]}},  packed_out[68 +: 15]};
                        6: got_o = {{3{packed_out[97]}},  packed_out[83 +: 15]};
                        default: got_o = {{3{packed_out[112]}}, packed_out[98 +: 15]};
                    endcase
                    if (got_o !== exp_o)
                        $fatal(1, "ntsc_resampler_mac outer tap overflow at ph=%0d half=%0d t=%0d: exp=%0d got=%0d", ph, half, t, exp_o, got_o);
                end
                // synthesis translate_on
            end
        end
    end

    logic [119:0] rom_inner_q;
    logic [119:0] rom_outer_q;
    logic [191:0] samples;
    logic v0, v1, v2, good0, good1, good2, emit_pend, accumulated_good;
    logic [1:0] grp0, grp1, grp2;
    logic [7:0] ph0, ph1, emit_ph;
    logic [63:0] idx0, idx1, emit_idx;
    logic signed [48:0] accumulator;
    wire advance = !out_valid || out_ready;
    assign in_ready = advance && !reset;

    wire [126:0] in_packed_q = {rom_outer_q[119:113], rom_inner_q};
    wire signed [17:0] in_k [0:7];
    assign in_k[0] = {{3{in_packed_q[14]}},  in_packed_q[0   +: 15]};
    assign in_k[1] = {{2{in_packed_q[30]}},  in_packed_q[15  +: 16]};
    assign in_k[2] = {{2{in_packed_q[46]}},  in_packed_q[31  +: 16]};
    assign in_k[3] = {{2{in_packed_q[62]}},  in_packed_q[47  +: 16]};
    assign in_k[4] = {{3{in_packed_q[77]}},  in_packed_q[63  +: 15]};
    assign in_k[5] = {3'b000,                in_packed_q[78  +: 15]};
    assign in_k[6] = {in_packed_q[109],      in_packed_q[93  +: 17]};
    assign in_k[7] = {in_packed_q[126],      in_packed_q[110 +: 17]};

    wire signed [17:0] out_i [0:7];
    assign out_i[0] = {{5{rom_outer_q[12]}},  rom_outer_q[0  +: 13]};
    assign out_i[1] = {{5{rom_outer_q[25]}},  rom_outer_q[13 +: 13]};
    assign out_i[2] = {{4{rom_outer_q[39]}},  rom_outer_q[26 +: 14]};
    assign out_i[3] = {{4{rom_outer_q[53]}},  rom_outer_q[40 +: 14]};
    assign out_i[4] = {{4{rom_outer_q[67]}},  rom_outer_q[54 +: 14]};
    assign out_i[5] = {{3{rom_outer_q[82]}},  rom_outer_q[68 +: 15]};
    assign out_i[6] = {{3{rom_outer_q[97]}},  rom_outer_q[83 +: 15]};
    assign out_i[7] = {{3{rom_outer_q[112]}}, rom_outer_q[98 +: 15]};

    // Split into two parallel 4-DSP hard chainout cascades (k=0..3 and k=4..7)
    // so each chain spans only 4 DSPs (~8.0 ns << 12.5 ns @ 80 MHz, > +4.3 ns slack).
    wire [63:0] chain_lo [0:4];
    wire [63:0] chain_hi [0:4];
    wire [63:0] dsp_lo, dsp_hi;
    assign chain_lo[0] = 64'd0;
    assign chain_hi[0] = 64'd0;
    wire dsp_in_ce  = advance && v0 && !reset;
    wire dsp_out_ce = advance && v1 && !reset;

    for (genvar k = 0; k < 8; k++) begin : mac_chain
        localparam bit IS_HEAD = (k == 0) || (k == 4);
        localparam bit IS_TAIL = (k == 3) || (k == 7);
        wire signed [17:0] ck = (grp0 == 2'd1) ? in_k[k] :
                                (grp0 == 2'd2) ? in_k[7 - k] : out_i[k];
        wire signed [26:0] ax_w = {{9{ck[17]}}, ck};
        wire signed [26:0] ay_w = {{3{samples[k*24+23]}}, samples[k*24 +: 24]};
        wire [63:0] res_w, cout_w;
        tennm_mac #(
            .operation_mode("m27x27"),
            .ax_width(27),
            .ay_scan_in_width(27),
            .signed_max("true"),
            .signed_may("true"),
            .result_a_width(64),
            .chain_inout_width(64),
            .use_chainadder(IS_HEAD ? "false" : "true"),
            .ax_clken("0"),
            .ay_scan_in_clken("0"),
            .accumulate_clken("no_reg"),
            .output_clken(IS_TAIL ? "1" : "no_reg"),
            .clear_type("none")
        ) dsp_u (
            .clk(clk),
            .clr(2'b00),
            .ena(IS_TAIL ? {1'b0, dsp_out_ce, dsp_in_ce} : {2'b00, dsp_in_ce}),
            .accumulate(1'b0),
            .ax(ax_w),
            .ay(ay_w),
            .chainin((k < 4) ? chain_lo[k] : chain_hi[k - 4]),
            .chainout(cout_w),
            .resulta(res_w)
        );
        if (k < 4) assign chain_lo[k + 1] = cout_w;
        else       assign chain_hi[k - 3] = cout_w;
        if (k == 3) assign dsp_lo = res_w;
        if (k == 7) assign dsp_hi = res_w;
    end

    wire signed [45:0] sum8 = $signed(dsp_lo[44:0]) + $signed(dsp_hi[44:0]);
    wire signed [48:0] sum8_ext = {{3{sum8[45]}}, sum8};
    wire signed [32:0] rounded = ($signed(accumulator[48:16]) + 33'sd1) >>> 1;
    wire clip_hi = rounded > 33'sd8388607;
    wire clip_lo = rounded < -33'sd8388608;

    always_ff @(posedge clk) begin
        if (advance) begin
            rom_inner_q <= rom_inner[{in_phase, in_group[1]}];
            rom_outer_q <= rom_outer[{in_phase, in_group[1]}];
            if (in_valid) samples <= in_samples;
        end
        if (reset) begin
            v0 <= 1'b0;
            v1 <= 1'b0;
            v2 <= 1'b0;
            good0 <= 1'b0;
            good1 <= 1'b0;
            good2 <= 1'b0;
            grp0 <= 2'd0;
            grp1 <= 2'd0;
            grp2 <= 2'd0;
            ph0 <= 8'd0;
            ph1 <= 8'd0;
            idx0 <= 64'd0;
            idx1 <= 64'd0;
            emit_pend <= 1'b0;
            emit_ph <= 8'd0;
            emit_idx <= 64'd0;
            accumulator <= 49'sd0;
            out_valid <= 1'b0;
            out_good <= 1'b0;
            out_clipped <= 1'b0;
            out_sample <= 24'sd0;
            out_index <= 64'd0;
            out_phase <= 8'd0;
            accumulated_good <= 1'b0;
        end else if (advance) begin
            v0 <= in_valid;
            if (in_valid) begin
                good0 <= in_good;
                grp0 <= in_group;
                if (in_group == 2'd3) begin
                    ph0 <= in_phase;
                    idx0 <= in_index;
                end
            end
            v1 <= v0;
            if (v0) begin
                good1 <= good0;
                grp1 <= grp0;
                if (grp0 == 2'd3) begin
                    ph1 <= ph0;
                    idx1 <= idx0;
                end
            end
            v2 <= v1;
            if (v1) begin
                good2 <= good1;
                grp2 <= grp1;
                if (grp1 == 2'd3) begin
                    emit_idx <= idx1;
                    emit_ph <= ph1;
                end
            end
            if (v2) begin
                accumulator <= (grp2 == 2'd0) ? sum8_ext : (accumulator + sum8_ext);
                accumulated_good <= (grp2 == 2'd0) ? good2 : (accumulated_good && good2);
            end
            emit_pend <= v2 && (grp2 == 2'd3);
            out_valid <= emit_pend;
            if (emit_pend) begin
                out_index <= emit_idx;
                out_phase <= emit_ph;
                out_clipped <= clip_hi || clip_lo;
                out_good <= accumulated_good && !clip_hi && !clip_lo;
                out_sample <= clip_hi ? 24'sh7fffff : (clip_lo ? 24'sh800000 : rounded[23:0]);
            end
        end
    end
assign drain_idle = !v0 && !v1 && !v2 && !emit_pend && !out_valid && !in_valid;
endmodule
