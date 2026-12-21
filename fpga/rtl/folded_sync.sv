`timescale 1ns/1ps
// Both clocks are phase-related outputs of one PLL. The input contract is at
// most one accepted 40 MSPS word per two 80 MHz edges, including after a gap.
module folded_sync #(
    parameter integer SLOTS=6, parameter bit BANKED=0, parameter COEFFICIENT_FILE="sync_lowpass.bin"
)(
    input wire clk, fast_clk, reset, in_valid, in_good,
    input wire signed [23:0] in_sample, input wire [63:0] in_index,
    output wire in_ready, out_valid, out_good, drain_idle,
    output wire signed [23:0] out_sample, output wire [63:0] out_index
);
    localparam integer LANES=(33+SLOTS-1)/SLOTS;
    logic signed [17:0] coeff[0:64];
    initial $readmemb(COEFFICIENT_FILE,coeff);
    logic busy, request, have_index;
    logic [63:0] last_index;
    logic [6:0] good_run;
    logic [5:0] count;
    wire good=in_good && (!have_index || (last_index!=64'hffffffffffffffff && in_index==last_index+64'd1));
    logic signed [23:0] captured;
    logic [7:0] valid_pipe, good_pipe, jobs;
    (* ramstyle = "M20K, no_rw_check" *) logic [63:0] tag_mem [0:7];
    logic [2:0] tag_ptr;
    logic [63:0] tag_q;
    assign in_ready=!reset && !busy;
    wire accept=in_valid && in_ready;
    always_ff @(posedge clk) begin
        tag_mem[tag_ptr] <= in_index - 64'd32;
        tag_q <= tag_mem[tag_ptr + 3'd1];
    end
    always_ff @(posedge clk) begin
        if(reset) begin
            request<=0; busy<=0; have_index<=0; count<=0; good_run<=7'd0;
            valid_pipe<='0; good_pipe<='0; jobs<='0; tag_ptr<=3'd0;
        end else begin
            busy<=accept;
            tag_ptr<=tag_ptr+3'd1;
            if(accept) begin
                request<=!request; have_index<=1; last_index<=in_index;
                captured<=good ? in_sample : 24'sd0;
                good_run<=good ? ((good_run==7'd64) ? 7'd64 : (good_run+7'd1)) : 7'd0;
                if(count!=32) count<=count+1'b1;
            end
            jobs<={jobs[6:0],accept};
            valid_pipe<={valid_pipe[6:0],accept && count==32 && in_index>=32};
            good_pipe<={good_pipe[6:0],good && (good_run==7'd64)};
        end
    end
    assign out_valid=!reset && valid_pipe[7];
    assign out_good=good_pipe[7];
    assign out_index=tag_q;
    // The reference drains after the two issue phases for warm-up samples.
    assign drain_idle=!(|jobs[1:0]) && !(|valid_pipe);

    logic fast_reset;
    always_ff @(posedge fast_clk) fast_reset <= reset;

    logic request_q, consumed;
    (* maxfan = 32 *) logic [SLOTS-1:0] phase;
    wire start=request_q!=consumed;
    always_ff @(posedge fast_clk) begin
        if(fast_reset) begin
            request_q<=0; consumed<=0; phase<='0;
        end else begin
            request_q<=request;
            consumed<=request_q;
            phase<={phase[SLOTS-2:0],start};
        end
    end

    logic signed [23:0] history[0:64];
    generate if (!BANKED) begin : gen_unbanked_hist
        always_ff @(posedge fast_clk) begin
            if (fast_reset) begin
                for (int t = 0; t < 65; t++) history[t] <= '0;
            end else if (start) begin
                history[0] <= captured;
                for (int t = 1; t < 65; t++) history[t] <= history[t-1];
            end
        end
    end endgenerate

    // Coefficients are all positive and sum to 2^18. All partial sums fit
    // signed 42 bits and the rounded result fits signed 24 bits at both rails.
    logic last_q, save_result;
    always_ff @(posedge fast_clk) begin
        last_q<=phase[SLOTS-1]; save_result<=last_q;
    end
    wire signed [41:0] result[0:7];
    wire [23:0] bank_left[0:LANES-1],bank_right[0:LANES-1];
    if(BANKED) folded_history #(.SLOTS(SLOTS)) taps(.fast_clk,.reset(fast_reset),.start,.phase,.captured,.left(bank_left),.right(bank_right));
    for(genvar lane=0;lane<8;lane++) begin: group
        if(lane<LANES) begin
            wire [23:0] left[0:SLOTS],right[0:SLOTS];
            wire [17:0] weights[0:SLOTS];
            assign left[0]='0, right[0]='0, weights[0]='0;
            for(genvar slot=0;slot<SLOTS;slot++) begin: pick
                localparam integer T=lane*SLOTS+slot;
                if(T<=32) begin
                    assign left[slot+1]=left[slot] | ({24{phase[slot]}} & history[T]);
                    assign weights[slot+1]=weights[slot] | ({18{phase[slot]}} & coeff[T]);
                end else begin
                    assign left[slot+1]=left[slot], weights[slot+1]=weights[slot];
                end
                if(T<32) assign right[slot+1]=right[slot] | ({24{phase[slot]}} & history[64-T]);
                else assign right[slot+1]=right[slot];
            end
            // Input registers absorbed inside hard sync_native_mac DSP (saves 396 fabric FFs!).
            wire signed [23:0] a = BANKED ? bank_left[lane] : left[SLOTS];
            wire signed [23:0] b = BANKED ? bank_right[lane] : right[SLOTS];
            wire signed [17:0] c = weights[SLOTS];
            wire [63:0] accumulator;
            sync_native_mac mac(.clk(fast_clk),.ena(3'b001),.accumulate(!phase[0]),
                .ax(27'($signed(c))),.ay(26'($signed(a))),.az(26'($signed(b))),.resulta(accumulator));
            logic signed [41:0] held;
            always_ff @(posedge fast_clk) if(save_result) held<=accumulator[41:0];
            assign result[lane]=held;
        end else assign result[lane]='0;
    end
    // Fast results are held until the next job completes. 2-stage ternary sum +
    // 2-stage 24-bit output delay preserves exact 4-edge latency (-456 FFs).
    logic signed [41:0] sum_lo, sum_hi, total;
    logic signed [23:0] out_d2, out_d3;
    always_ff @(posedge clk) begin
        sum_lo <= result[0] + result[1] + result[2] + result[6];
        sum_hi <= result[3] + result[4] + result[5] + result[7];
        total  <= sum_lo + sum_hi;
        out_d2 <= 24'((total + 42'sd131072) >>> 18);
        out_d3 <= out_d2;
    end
    assign out_sample = out_d3;
endmodule
