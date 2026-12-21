// Each RAM row holds samples SLOTS input intervals apart. One row update
// inserts a sample and advances every column. Two reads supply all DSP lanes.
// For SLOTS=6 (COLS=11), column 4 is only ever read on left_word while right_word
// only ever reads columns 5..10, so splitting into left_mem (cols 0..5, 6x144) and
// right_mem (cols 5..10, 6x144) drops dead right-port col 4 (16 MLABs vs 21 MLABs).
module folded_history #(parameter integer SLOTS=6, LANES=(33+SLOTS-1)/SLOTS)(
    input wire fast_clk,reset,start, input wire [SLOTS-1:0] phase,
    input wire [23:0] captured,
    output wire [23:0] left[0:LANES-1],right[0:LANES-1]
);
    localparam integer COLS=64/SLOTS+1, AW=$clog2(SLOTS), REM=64%SLOTS;
    logic [AW-1:0] write_row,left_row,right_row;
    logic [SLOTS-1:0] initialized;
    function automatic [AW-1:0] next_row(input logic [AW-1:0] x);
        return x==AW'(SLOTS-1) ? '0 : x+1'b1;
    endfunction
    wire [AW-1:0] next_left_row  = reset ? '0 :
                                   start ? write_row :
                                   (|phase[SLOTS-2:0]) ? (left_row==0 ? AW'(SLOTS-1) : left_row-1'b1) : left_row;
    wire [AW-1:0] next_right_row = reset ? '0 :
                                   start ? (write_row>=AW'(REM) ? write_row-AW'(REM) : write_row+AW'(SLOTS-REM)) :
                                   (|phase[SLOTS-2:0]) ? next_row(right_row) : right_row;
    always_ff @(posedge fast_clk) begin
        if(reset) begin
            initialized<='0; write_row<='0; left_row<='0; right_row<='0;
        end else begin
            left_row  <= next_left_row;
            right_row <= next_right_row;
            if(start) begin
                initialized[write_row]<=1;
                write_row<=next_row(write_row);
            end
        end
    end

    generate if (SLOTS == 6) begin : gen_split6
        (* ramstyle="M20K, no_rw_check" *) logic [143:0] left_mem[0:5];
        (* ramstyle="M20K, no_rw_check" *) logic [143:0] right_mem[0:5];
        logic [143:0] left_word, right_word;
        logic [143:0] new_left, new_right;
        logic [AW-1:0] target_row;
        always_ff @(posedge fast_clk) if (start && !reset) begin
            new_left   <= {initialized[write_row] ? left_word[119:0] : 120'd0, captured};
            new_right  <= initialized[write_row] ? {right_word[119:0], left_word[119:96]} : 144'd0;
            target_row <= write_row;
        end
        always @(posedge fast_clk) begin
            if (phase[0] && !reset) begin
                left_mem[target_row]  <= new_left;
                right_mem[target_row] <= new_right;
            end
            left_word  <= left_mem[next_left_row];
            right_word <= right_mem[next_right_row];
        end
        for (genvar lane = 0; lane < LANES; lane++) begin : tap
            localparam integer BASE = lane * SLOTS, RC_SH = 5 - lane;
            localparam logic [SLOTS-1:0] LEFT_MASK  = SLOTS'((1 << (33 - BASE)) - 1);
            localparam logic [SLOTS-1:0] RIGHT_MASK = SLOTS'((1 << (32 - BASE)) - 1);
            wire [23:0] rdata;
            if (lane == 5) assign rdata = right_word[0 +: 24];
            else assign rdata = phase[5] ? right_word[24*(RC_SH-1) +: 24] : right_word[24*RC_SH +: 24];
            assign left[lane]  = phase[0] ? new_left[24*lane +: 24] :
                                 (|(phase & LEFT_MASK)) ? left_word[24*lane +: 24] : '0;
            assign right[lane] = (|(phase & RIGHT_MASK)) ? rdata : '0;
        end
        // synthesis translate_off
        always @(posedge fast_clk) if (start && !reset && (left_row !== write_row || right_row !== write_row))
            $fatal(1, "row update misaligned");
        always @(posedge fast_clk) if (phase[0] && !reset && (start || right_row == target_row))
            $fatal(1, "used memory read collides with write");
        // synthesis translate_on
    end else begin : gen_generic
        (* ramstyle="MLAB" *) logic [24*COLS-1:0] columns[0:SLOTS-1];
        wire [24*COLS-1:0] left_word=columns[left_row], right_word=columns[right_row];
        logic [24*COLS-1:0] new_word;
        logic [AW-1:0] target_row;
        always_ff @(posedge fast_clk) if(start && !reset) begin
            new_word<={initialized[write_row] ? left_word[24*(COLS-1)-1:0] : '0, captured};
            target_row<=write_row;
        end
        always_ff @(posedge fast_clk) if(phase[0] && !reset) columns[target_row]<=new_word;
        for(genvar lane=0;lane<LANES;lane++) begin: tap
            localparam integer BASE=lane*SLOTS, RC=COLS-1-lane;
            localparam logic [SLOTS-1:0] LEFT_MASK=SLOTS'((1<<(33-BASE))-1);
            localparam logic [SLOTS-1:0] RIGHT_MASK=SLOTS'((1<<(32-BASE))-1);
            wire [23:0] rdata;
            if(REM==SLOTS-1) assign rdata=right_word[24*RC+:24];
            else assign rdata=(|phase[SLOTS-1:REM+1]) ? right_word[24*(RC-1)+:24] : right_word[24*RC+:24];
            assign left[lane]=phase[0] ? new_word[24*lane+:24] :
                              (|(phase & LEFT_MASK)) ? left_word[24*lane+:24] : '0;
            assign right[lane]=(|(phase & RIGHT_MASK)) ? rdata : '0;
        end
        // synthesis translate_off
        always @(posedge fast_clk) if(start && !reset && left_row!==write_row) $fatal(1,"row update misaligned");
        always @(posedge fast_clk) if(phase[0] && !reset && (start || right_row==target_row))
            $fatal(1,"used memory read collides with write");
        // synthesis translate_on
    end endgenerate
endmodule
