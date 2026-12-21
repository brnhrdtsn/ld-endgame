// 4096 contiguous Q12 samples, 8 banks x512 words. No capture backpressure.
// Legacy request coordinate remains start+47. Read only start+32..start+63 (32 taps).
// Expired, future, discontinuous or bad support produces explicit invalid beats.
module ntsc_sample_store (
    input logic clk, reset,
    input logic sample_valid, sample_good,
    input logic signed [23:0] sample_data,
    input logic [63:0] sample_index,
    input logic req_valid, output logic req_ready,
    input logic [63:0] req_start,
    input logic [7:0] req_phase,
    output logic out_valid, input logic out_ready,
    output logic [191:0] out_samples,
    output logic out_good,
    output logic [1:0] out_group,
    output logic [7:0] out_phase,
    output logic [63:0] out_index
, output wire drain_idle
);

    logic have_samples, busy, active_cancelled, active_range_good;
    logic [63:0] newest, active_start, read_start;
    logic [12:0] valid_count;
    wire [63:0] next_sample_index = newest + 64'd1;
    wire discontinuity=sample_valid && (!have_samples || (&newest) || sample_index!=next_sample_index);
    logic [7:0] active_phase;
    logic [1:0] group_number;
    logic [24:0] bank_data [0:7];
    logic [2:0] rotation;
    logic support_good, issue;
    assign req_ready = (!busy || (group_number==3 && (!out_valid||out_ready))) && !reset;
    assign issue = busy && (!out_valid || out_ready) && !reset;
    assign read_start = {active_start[63:3] + {59'd0, group_number}, active_start[2:0]};
    wire [64:0] read_age = {1'b0, newest} - {1'b0, read_start};
    wire read_in_window = !read_age[64] && !(|read_age[63:12]) && read_age[11:0] >= 12'd7 && {1'b0, read_age[11:0]} < valid_count;
    // Explicit logarithmic rotation shares each intermediate lane selection.
    // After stage s, lane i holds bank (i + rotation[s-1:0]) modulo 8.
    wire [23:0] rotated[0:3][0:7];
    for(genvar lane=0;lane<8;lane++)begin: rotation_input
        assign rotated[0][lane]=bank_data[lane][23:0];
    end
    for(genvar stage=0;stage<3;stage++)begin: rotation_stage
        for(genvar lane=0;lane<8;lane++)begin: lane_mux
            assign rotated[stage+1][lane]=rotation[stage] ?
                rotated[stage][(lane+(1<<stage))%8] : rotated[stage][lane];
        end
    end
    always_comb begin
        out_good = support_good;
        for (int i=0;i<8;i++) begin
            out_samples[i*24+:24] = rotated[3][i];
            out_good = out_good && bank_data[i][24];
        end
    end
    wire [8:0] row_base=read_start[11:3];
    wire [8:0] row_next=row_base+9'd1;
    for (genvar b=0;b<8;b++) begin: banks
        (* ramstyle="M20K, no_rw_check" *) logic [24:0] memory [0:511];
        wire [8:0] row_address=(3'(b)<read_start[2:0])?row_next:row_base;
        always_ff @(posedge clk) begin
            if (sample_valid && !reset && sample_index[2:0] == 3'(b))
                memory[sample_index[11:3]] <= {sample_good,sample_data};
            if (issue) bank_data[b] <= memory[row_address];
        end
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            have_samples <= 0;
            valid_count <= 0;
            newest <= 0;
            busy <= 0;
            out_valid <= 0;
            support_good <= 0;
            out_group <= 0;
            out_phase <= 0;
            out_index <= 0;
            rotation <= 0;
            active_start <= 0;
            active_cancelled <= 0;
            active_range_good <= 0;
            active_phase <= 0;
            group_number <= 0;
        end else begin
            if (discontinuity && busy) active_cancelled <= 1;
            if (sample_valid) begin
                have_samples <= 1;
                newest <= sample_index;
                if (discontinuity)
                    valid_count <= 13'd1;
                else if (valid_count < 13'd4096)
                    valid_count <= valid_count + 13'd1;
            end
            if (out_ready) out_valid <= 0;
            if (issue) begin
                out_valid <= 1;
                out_group <= group_number;
                out_phase <= active_phase;
                out_index <= active_start+15;
                rotation <= read_start[2:0];
                // Conservative collision policy avoids vendor read-during-write dependence.
                support_good <= have_samples && active_range_good && !active_cancelled
                    && read_in_window
                    && !discontinuity
                    && !(sample_valid && (sample_index[11:0]-read_start[11:0]) < 12'd8);
                if (group_number == 3) busy <= 0;
                else group_number <= group_number+2'd1;
            end
            if (req_valid && req_ready) begin
                active_start <= req_start+64'd32;
                active_cancelled <= 0;
                active_range_good <= !((&req_start[63:6]) && (|req_start[5:0]));
                active_phase <= req_phase;
                group_number <= 0;
                busy <= 1;
            end
        end
    end
assign drain_idle=!busy&&!out_valid&&!req_valid;
endmodule
