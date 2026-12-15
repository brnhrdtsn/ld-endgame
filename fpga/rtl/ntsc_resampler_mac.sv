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
    (* ramstyle="M20K" *) logic [143:0] rom [0:1023];
    initial $readmemb(COEFFICIENT_FILE, rom);
    logic [143:0] coeff;
    logic [191:0] samples;
    (* multstyle = "dsp" *) logic signed [41:0] product [0:7];
    logic signed [42:0] sum4 [0:3];
    logic signed [43:0] sum2 [0:1];
    logic signed [44:0] sum1;
    logic [4:0] valid_pipe, good_pipe;
    logic [1:0] group_pipe [0:4];
    logic [7:0] phase_pipe [0:4];
    logic [63:0] index_pipe [0:4];
    logic signed [48:0] accumulator, total, rounded;
    logic accumulated_good, advance;
    assign advance = !out_valid || out_ready;
    assign in_ready = advance && !reset;
    always_comb begin
        total = accumulator + {{4{sum1[44]}},sum1};
        rounded = (total + 49'sd65536) >>> 17;
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            valid_pipe <= 0;
            good_pipe <= 0;
            out_valid <= 0;
            out_good <= 0;
            out_clipped <= 0;
            out_sample <= 0;
            out_index <= 0;
            out_phase <= 0;
            accumulator <= 0;
            accumulated_good <= 0;
        end else if (advance) begin
            valid_pipe <= {valid_pipe[3:0],in_valid};
            good_pipe <= {good_pipe[3:0],in_good};
            group_pipe[0] <= in_group;
            phase_pipe[0] <= in_phase;
            index_pipe[0] <= in_index;
            for (int i=1;i<5;i++) begin
                group_pipe[i] <= group_pipe[i-1];
                phase_pipe[i] <= phase_pipe[i-1];
                index_pipe[i] <= index_pipe[i-1];
            end
            if (in_valid) begin
                coeff <= rom[{in_phase,in_group}];
                samples <= in_samples;
            end
            for (int i=0;i<8;i++)
                product[i] <= $signed(samples[i*24+:24]) * $signed(coeff[i*18+:18]);
            for (int i=0;i<4;i++) sum4[i] <= {product[2*i][41],product[2*i]} + {product[2*i+1][41],product[2*i+1]};
            for (int i=0;i<2;i++) sum2[i] <= {sum4[2*i][42],sum4[2*i]} + {sum4[2*i+1][42],sum4[2*i+1]};
            sum1 <= {sum2[0][43],sum2[0]} + {sum2[1][43],sum2[1]};
            out_valid <= 0;
            if (valid_pipe[4]) begin
                if (group_pipe[4] == 0) begin
                    accumulator <= {{4{sum1[44]}},sum1};
                    accumulated_good <= good_pipe[4];
                end else begin
                    accumulator <= total;
                    accumulated_good <= accumulated_good && good_pipe[4];
                    if (group_pipe[4] == 3) begin
                        out_valid <= 1;
                        out_index <= index_pipe[4];
                        out_phase <= phase_pipe[4];
                        out_clipped <= rounded > 49'sd8388607 || rounded < -49'sd8388608;
                        out_good <= accumulated_good && good_pipe[4] && rounded <= 49'sd8388607 && rounded >= -49'sd8388608;
                        if (rounded > 49'sd8388607) out_sample <= 24'sh7fffff;
                        else if (rounded < -49'sd8388608) out_sample <= 24'sh800000;
                        else out_sample <= rounded[23:0];
                    end
                end
            end
        end
    end
assign drain_idle=!(|valid_pipe)&&!out_valid&&!in_valid;
endmodule
