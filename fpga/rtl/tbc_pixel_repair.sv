// Native Q12 composite. Vertical same-field donors (slot +/-2) take priority with
// unbiased rounding; when both vertical donors are damaged (multi-line scratch),
// fall back to phase-aligned (4*fsc) horizontal donor rather than passing raw FM snow.
module tbc_pixel_repair(input wire enable, input wire [24:0] centre,above,below,
    input wire centre_mask,above_mask,below_mask,above_present,below_present,
    input wire [24:0] left=25'd0, input wire left_present=1'b0,
    output logic [24:0] result);
    wire a=above_present && above[24] && !above_mask;
    wire b=below_present && below[24] && !below_mask;
    wire l=left_present && left[24];
    wire signed [25:0] sum=$signed({{2{above[23]}},above[23:0]})+$signed({{2{below[23]}},below[23:0]})+26'sd1;
    always_comb begin
        result=centre;
        if(enable && (centre_mask || !centre[24])) begin
            case ({a,b})
                2'b11: result={1'b1,sum[24:1]};
                2'b10: result=above;
                2'b01: result=below;
                default: result=l ? left : centre;
            endcase
        end
    end
endmodule
