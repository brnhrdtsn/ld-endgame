// Production 101-tap analog RF decimator. Core and fast clocks are the
// phase-aligned 80 and 240 MHz outputs of the board's core PLL.
module audio_fir_240 #(parameter COEFF_FILE="audio_common.hex")(
    input wire clk, fast_clk, reset, in_valid, in_good,
    input wire signed [10:0] in_sample,
    output logic out_valid, out_good, overrun,
    output logic signed [17:0] out_sample
);
    logic signed [17:0] coeff[0:100];
    initial $readmemh(COEFF_FILE,coeff);
    logic [2:0] phase;
    logic [4:0] row, completed_rows, anchor, available;
    logic [6:0] good_run;
    logic request, reset_fast, job_good;
    logic [7:0] pending;
    wire group_end=in_valid && phase==4;
    wire signed [10:0] sample_value=in_good ? in_sample : 11'sd0;
    logic signed [10:0] center_delay[0:9], center;
    wire [63:0] mac_result;
    wire signed [50:0] rounded=$signed(mac_result[63:13]);
    always_ff @(posedge clk) begin
        reset_fast<=reset;
        if(reset) begin
            row<=0; completed_rows<=0; phase<=0; good_run<=0;
            request<=0; pending<=0; job_good<=0; overrun<=0;
            out_valid<=0; out_good<=0; out_sample<=0;
        end else begin
            pending<={pending[6:0],group_end && pending==0};
            out_valid<=pending[7];
            if(pending[7]) begin
                out_sample<=rounded[17:0];
                out_good<=job_good && rounded==51'($signed(rounded[17:0]));
            end
            if(in_valid) begin
                phase<=group_end ? 0 : phase+1'b1;
                if(!in_good) good_run<=0;
                else if(good_run!=100) good_run<=good_run+1'b1;
            end
            if(group_end) begin
                row<=row+1'b1;
                if(completed_rows!=20) completed_rows<=completed_rows+1'b1;
                center_delay[0]<=sample_value;
                for(int k=1;k<10;k++) center_delay[k]<=center_delay[k-1];
                if(|pending) overrun<=1;
                else begin
                    request<=!request; anchor<=row; available<=completed_rows;
                    center<=completed_rows>=10 ? center_delay[9] : 11'sd0;
                    job_good<=good_run==100 && in_good;
                end
            end
        end
    end

    // Tap 5*i+1 pairs banks 3/0 and tap 5*i+2 pairs banks 2/1.
    // In the next slot, 5*i+4 and 5*i+3 swap the near and far rows.
    // Bank 4 contributes only the center tap. Other multiples of five are zero.
    logic seen, reading, odd_slot;
    logic [3:0] group_index;
    logic [4:0] near_row,far_row;
    wire start=request!=seen;
    logic use_center, product_valid, valid_low, valid_high;
    logic signed [17:0] weight_a, weight_b;
    wire signed [17:0] even_a[0:9],even_b[0:9],odd_a[0:9],odd_b[0:9];
    for(genvar g=0;g<10;g++) begin: weights
        assign even_a[g]=coeff[5*g+1], even_b[g]=coeff[5*g+2];
        assign odd_a[g]=coeff[5*g+4], odd_b[g]=coeff[5*g+3];
    end
    wire near_valid=5'(group_index)<=available;
    wire far_valid=(5'd19-5'(group_index))<=available;
    always_ff @(posedge fast_clk) begin
        if(reset_fast) begin
            seen<=0; reading<=0; odd_slot<=0; group_index<=0;
            product_valid<=0; use_center<=0;
        end else begin
            seen<=request; product_valid<=start || reading; use_center<=start;
            if(start) begin
                reading<=1; odd_slot<=0; group_index<=0;
                near_row<=anchor; far_row<=anchor-5'd19;
                weight_a<=coeff[50]; weight_b<=18'sd4096;
            end else if(reading) begin
                weight_a<=odd_slot ? odd_a[group_index] : even_a[group_index];
                weight_b<=odd_slot ? odd_b[group_index] : even_b[group_index];
                valid_low<=odd_slot ? near_valid : far_valid;
                valid_high<=odd_slot ? far_valid : near_valid;
                odd_slot<=!odd_slot;
                if(odd_slot) begin
                    if(group_index==9) reading<=0;
                    else group_index<=group_index+1'b1;
                    near_row<=near_row-1'b1; far_row<=far_row+1'b1;
                end
            end
        end
    end
    // Pair co-addressed banks (0/1 and 2/3) into 2x(32x22) SDP M20Ks (2 M20Ks instead of 4 M20Ks).
    logic signed [10:0] even_sample_hold;
    always_ff @(posedge clk)
        if(!reset && in_valid && (phase==3'd0 || phase==3'd2))
            even_sample_hold<=sample_value;
    wire signed [10:0] operand[0:3];
    for(genvar pair=0;pair<2;pair++) begin: sample_pairs
        (* ramstyle="M20K, no_rw_check" *) logic [21:0] history[0:31];
        wire [4:0] address=(pair==0)==odd_slot ? near_row : far_row;
        logic [21:0] value;
        always_ff @(posedge clk)
            if(!reset && in_valid && phase==3'(2*pair+1))
                history[row]<={sample_value,even_sample_hold};
        always_ff @(posedge fast_clk) value<=history[address];
        wire pair_valid=(pair==0) ? valid_low : valid_high;
        assign operand[2*pair]  =pair_valid ? $signed(value[10:0])  : 11'sd0;
        assign operand[2*pair+1]=pair_valid ? $signed(value[21:11]) : 11'sd0;
    end
    // The first operation loads the center product plus the rounding constant.
    // Twenty further dual products accumulate the remaining symmetric terms.
    logic signed [17:0] ax,bx;
    logic signed [10:0] ay,az,by_operand,bz;
    logic issue,accumulate;
    always_ff @(posedge fast_clk) begin
        ax<=weight_a; bx<=weight_b;
        ay<=use_center ? center : operand[0];
        az<=use_center ? 11'sd0 : operand[3];
        by_operand<=use_center ? 11'sd1 : operand[1];
        bz<=use_center ? 11'sd0 : operand[2];
        issue<=product_valid && !reset_fast; accumulate<=!use_center;
    end
    rf_native_mac mac(.clk(fast_clk),.ena({2'b0,issue}),.accumulate(accumulate),
        .ax,.ay(18'(ay)),.az(18'(az)),.bx,.by(18'(by_operand)),.bz(18'(bz)),.resulta(mac_result));
endmodule
