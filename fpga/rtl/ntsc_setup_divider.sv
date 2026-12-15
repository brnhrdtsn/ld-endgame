// Shared once-per-line unsigned restoring divider.
module ntsc_setup_divider(input logic clk,reset,start,
    input logic [35:0] numerator, input logic [23:0] denominator,
    output logic done, output logic [35:0] quotient, output logic [23:0] remainder);
    logic busy;
    logic [35:0] dividend;
    logic [23:0] divisor;
    logic [5:0] count;
    logic [24:0] trial;
    assign trial={remainder,dividend[35]};
    always_ff @(posedge clk) begin
        done<=0;
        if(reset) begin busy<=0; dividend<=0; divisor<=1; count<=0; quotient<=0; remainder<=0; end
        else if(start && !busy) begin
            busy<=1; dividend<=numerator; divisor<=denominator; quotient<=0; remainder<=0; count<=36;
        end else if(busy) begin
            dividend<=dividend<<1; quotient<={quotient[34:0],trial>={1'b0,divisor}};
            remainder<=24'(trial>={1'b0,divisor} ? trial-{1'b0,divisor} : trial);
            count<=count-6'd1;
            if(count==1) begin busy<=0; done<=1; end
        end
    end
endmodule
