// Average four horizontal luma samples before taking their same-parity
// difference. All 8 columns per strip contribute (two 4-px cells = 2x SNR,
// 0 extra DDR reads) across 32 central field rows.
module ivtc_relative_score #(
    parameter integer ROW_W = 8
)(
    input wire clk, start, accepted,
    input wire [7:0] column, columns,
    input wire [ROW_W-1:0] row_index,
    input wire [23:0] previous_rgb, next_rgb,
    output wire [9:0] score
);
    function automatic [7:0] luma(input logic [23:0] rgb);
        return 8'(({2'b0,rgb[23:16]} + {1'b0,rgb[15:8],1'b0}
                   + {2'b0,rgb[7:0]} + 10'd2) >> 2);
    endfunction

    wire inside_row = column >= 1 && column <= columns;
    wire selected_row = int'(row_index) >= 56 && int'(row_index) < 184 && row_index[1:0] == 2;
    // Column 1 is the first actual pixel after the left halo. Every strip
    // starts on an eight-pixel boundary; both 4-px halves are accumulated.
    wire signed [8:0] delta = $signed({1'b0,luma(previous_rgb)})
                            - $signed({1'b0,luma(next_rgb)});
    logic signed [10:0] partial;
    wire signed [10:0] combined = partial + 11'($signed(delta));
    logic signed [10:0] cell_delta;
    logic cell_valid, add_valid;
    wire [10:0] magnitude = cell_delta[10] ? $unsigned(-cell_delta) : $unsigned(cell_delta);
    // 6-count deadzone (1.5 LSB/px over 4-px cell) suppresses analog film-grain pedestal so quiet
    // grainy film scenes (e.g. NOTLD) lock 2:3 cadence in <0.5s instead of waiting for large motion.
    wire [10:0] mag_cored = (magnitude > 11'd6) ? (magnitude - 11'd6) : 11'd0;
    logic [4:0] clipped;
    logic [16:0] total;
    assign score = total[16:7];

    always_ff @(posedge clk) begin
        cell_valid <= 0;
        add_valid <= cell_valid;
        if (start) begin
            total <= 0;
            add_valid <= 0;
        end else begin
            if (accepted && inside_row && selected_row) begin
                case (column[1:0])
                    2'd1: partial <= 11'($signed(delta));
                    2'd2, 2'd3: partial <= combined;
                    default: begin cell_delta <= combined; cell_valid <= 1; end
                endcase
            end
            clipped <= mag_cored >= 11'd62 ? 5'd16 : 5'((mag_cored + 11'd2) >> 2);
            if (add_valid) total <= total + {12'd0,clipped};
        end
    end
endmodule
