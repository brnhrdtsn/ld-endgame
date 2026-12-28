// Passive observer of accepted 4*fsc pixels. Five complete burst cycles,
// pixels 84..103, give orthogonal sin/cos/DC sums without coefficient ROM.
module ntsc_burst_measure #(parameter bit EARLY_WINDOW=0, parameter bit COLOR_SHAPE_825=0, parameter bit PAL_MODE=1'b0) (
    input logic clk,reset,in_strobe,in_good,in_discontinuous,
    input logic signed [23:0] in_sample,
    input logic [9:0] in_pixel,
    input logic [63:0] in_line_index,
    output logic out_valid,out_good,out_discontinuous,out_overrun,
    output logic out_supported,
    output logic signed [15:0] out_phase,
    output logic [58:0] out_power,
    output wire [63:0] out_line_index
, output wire drain_idle
);

    typedef enum logic [3:0] {IDLE,COLLECT,TAIL,SQUARE_I,SQUARE_Q,SQUARE_S,CHECK,ROTATE,DONE} state_t;
    state_t state;
    logic have_line,result_sent,window_bad,line_gap,product_valid,quality;
    logic [9:0] next_pixel;
    logic [63:0] line_index;
    assign out_line_index = line_index;
    logic signed [28:0] sum_i,sum_q,sum_dc;
    (* multstyle="dsp" *) logic signed [57:0] wide_product;
    logic [52:0] energy;
    logic [58:0] power;
    logic signed [32:0] x,y,sx,sy,next_x,next_y;
    logic signed [15:0] z,next_z,phase;
    logic [3:0] iteration, sh_rem;
    logic rot_shift;
    // For 20 samples, the fitted fraction of mean-removed energy is
    // 2*(I^2+Q^2)/(20*energy-DC^2). Require at least 33/40 (82.5%).
    // Reuse the phase-rotation cycles to pipeline this exact integer test.
    logic [58:0] centered_energy20;
    logic [64:0] fitted_scaled, required_scaled;
    logic signed [28:0] square_operand;
    function automatic logic signed [15:0] angle(input logic [3:0] k);
        case(k)
            0:angle=8192; 1:angle=4836; 2:angle=2555; 3:angle=1297;
            4:angle=651; 5:angle=326; 6:angle=163; 7:angle=81;
            8:angle=41; 9:angle=20; 10:angle=10; 11:angle=5;
            12:angle=3; 13:angle=1; 14:angle=1; default:angle=0;
        endcase
    endfunction
    always_comb begin
        square_operand=state==SQUARE_I?sum_i:state==SQUARE_Q?sum_q:sum_dc;
        if(y>=0) begin next_x=x+sy; next_y=y-sx; next_z=z+angle(iteration); end
        else begin next_x=x-sy; next_y=y+sx; next_z=z-angle(iteration); end
    end
    logic meets_shape;
    if (COLOR_SHAPE_825) begin : color_shape
      always_ff @(posedge clk) begin
        centered_energy20 <= (59'(energy)<<4) + (59'(energy)<<2) - 59'($unsigned(wide_product));
        fitted_scaled <= (65'(power)<<6) + (65'(power)<<4);
        required_scaled <= (65'(centered_energy20)<<5) + 65'(centered_energy20);
      end
      assign meets_shape = fitted_scaled>=required_scaled;
    end else begin : original_shape
      wire [64:0] energy80=({12'd0,energy}<<6)+({12'd0,energy}<<4);
      wire [64:0] model_power=({6'd0,power}<<3)+{6'd0,power}+({7'd0,wide_product}<<2);
      assign meets_shape = energy80<=model_power;
    end
    localparam logic [9:0] WIN_START = PAL_MODE ? 10'd8  : 10'd84;
    localparam logic [9:0] WIN_NEXT  = PAL_MODE ? 10'd9  : 10'd85;
    localparam logic [9:0] WIN_END   = PAL_MODE ? 10'd27 : 10'd103;
    wire new_line_start = in_strobe && (in_pixel==10'd0 || (EARLY_WINDOW && in_pixel==WIN_START));
    wire sample_sq_en = in_strobe && (
        (EARLY_WINDOW && in_pixel==WIN_START) ||
        (!new_line_start && have_line && in_pixel>=WIN_START && in_pixel<=WIN_END &&
         ((state==IDLE && in_pixel==WIN_START) || state==COLLECT))
    );
    wire state_sq_en = !new_line_start && (state==SQUARE_I || state==SQUARE_Q || state==SQUARE_S);
    wire signed [28:0] sq_in = sample_sq_en ? {{5{in_sample[23]}},in_sample} : square_operand;

    always_ff @(posedge clk) begin
        out_valid<=0; out_overrun<=0; product_valid<=0;
        if(reset) begin
            state<=IDLE; have_line<=0; result_sent<=0; window_bad<=0; line_gap<=0;
            next_pixel<=0; line_index<=0; sum_i<=0; sum_q<=0; sum_dc<=0;
            wide_product<=0; energy<=0; power<=0; quality<=0;
            x<=0; y<=0; sx<=0; sy<=0; z<=0; phase<=0; iteration<=0; sh_rem<=0; rot_shift<=0;
            out_good<=0; out_supported<=0; out_discontinuous<=0; out_phase<=0; out_power<=0;
        end else begin
            if(sample_sq_en || state_sq_en)
                wide_product<=sq_in*sq_in;
            if(new_line_start) begin
                // A missing result means an unknown line/measurement was lost.
                out_overrun<=have_line && !result_sent;
                state<=EARLY_WINDOW && in_pixel==WIN_START ? COLLECT : IDLE;
                have_line<=1; result_sent<=0; window_bad<=EARLY_WINDOW && in_pixel==WIN_START && !in_good;
                line_gap<=in_discontinuous || (have_line && !result_sent);
                line_index<=in_line_index; next_pixel<=EARLY_WINDOW && in_pixel==WIN_START ? WIN_NEXT : 10'd1;
                sum_i<=0; sum_q<=0; sum_dc<=0; energy<=0; power<=0;
                if(EARLY_WINDOW && in_pixel==WIN_START) begin
                    sum_q<={{5{in_sample[23]}},in_sample}; sum_dc<={{5{in_sample[23]}},in_sample};
                    product_valid<=1;
                end
            end else begin
                if(product_valid) energy<=energy+{5'd0,wide_product[47:0]};
                if(in_strobe && have_line && in_pixel<=WIN_END) begin
                    if(in_pixel!=next_pixel || in_line_index!=line_index) window_bad<=1;
                    next_pixel<=in_pixel+10'd1;
                end
                if(in_strobe && have_line && in_pixel>=WIN_START && in_pixel<=WIN_END
                        && ((state==IDLE && in_pixel==WIN_START) || state==COLLECT)) begin
                    state<=in_pixel==WIN_END?TAIL:COLLECT;
                    if(!in_good) window_bad<=1;
                    sum_dc<=sum_dc+{{5{in_sample[23]}},in_sample};
                    case(in_pixel[1:0])
                        0:sum_q<=sum_q+{{5{in_sample[23]}},in_sample};
                        1:sum_i<=sum_i+{{5{in_sample[23]}},in_sample};
                        2:sum_q<=sum_q-{{5{in_sample[23]}},in_sample};
                        3:sum_i<=sum_i-{{5{in_sample[23]}},in_sample};
                    endcase
                    product_valid<=1;
                end else if(in_strobe && have_line && in_pixel>=WIN_END && !result_sent && state==IDLE) begin
                    out_valid<=1; out_good<=0; out_supported<=0; out_phase<=0; out_power<=0;
                    out_discontinuous<=line_gap; result_sent<=1;
                end else if(in_strobe && in_pixel>WIN_END && state==COLLECT) begin
                    window_bad<=1; state<=TAIL;
                end
                case(state)
                    TAIL:state<=SQUARE_I;
                    SQUARE_I:state<=SQUARE_Q;
                    SQUARE_Q:begin power<={1'b0,wide_product}; state<=SQUARE_S; end
                    SQUARE_S:begin power<=power+{1'b0,wide_product}; state<=CHECK; end
                    CHECK:begin
                        quality<=!window_bad && power>=59'd107374182400 && (COLOR_SHAPE_825 || meets_shape);
                        if(sum_i<0) begin
                            x<=-{{4{sum_i[28]}},sum_i}; y<=-{{4{sum_q[28]}},sum_q};
                            sx<=-{{4{sum_i[28]}},sum_i}; sy<=-{{4{sum_q[28]}},sum_q};
                            z<=16'sh8000;
                        end else begin
                            x<={{4{sum_i[28]}},sum_i}; y<={{4{sum_q[28]}},sum_q};
                            sx<={{4{sum_i[28]}},sum_i}; sy<={{4{sum_q[28]}},sum_q};
                            z<=0;
                        end
                        iteration<=0; sh_rem<=0; rot_shift<=0; state<=ROTATE;
                    end
                    ROTATE:begin
                        if (rot_shift) begin
                            sx <= sx >>> 1;
                            sy <= sy >>> 1;
                            if (sh_rem == 4'd1) rot_shift <= 1'b0;
                            sh_rem <= sh_rem - 4'd1;
                        end else begin
                            if(COLOR_SHAPE_825 && iteration==2) quality<=quality && meets_shape;
                            x<=next_x; y<=next_y; z<=next_z;
                            if(iteration==15) begin phase<=next_z; state<=DONE; end
                            else begin
                                iteration<=iteration+4'd1;
                                sx<=next_x; sy<=next_y;
                                sh_rem<=iteration+4'd1;
                                rot_shift<=1'b1;
                            end
                        end
                    end
                    DONE:begin
                        out_valid<=1; out_good<=quality; out_supported<=!window_bad; out_phase<=phase; out_power<=power;
                        out_discontinuous<=line_gap;
                        result_sent<=1; state<=IDLE;
                    end
                    default:;
                endcase
            end
        end
    end
assign drain_idle=(state==IDLE||state==COLLECT)&&!product_valid&&!out_valid&&!in_strobe;
endmodule
