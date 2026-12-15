// Lossless sequential index coding. Only the first sample and jumps carry a
// 64-bit anchor. A pathological sequence exhausting the anchor store explicitly
// invalidates those samples until a complete new absolute index can be queued.
module tbc_sample_history(input wire clk,reset,push,pop,sample_good,input wire [23:0] sample_data,
    input wire [63:0] sample_index,output wire video_good,output wire [23:0] video_data,
    output wire [63:0] video_index,output wire index_unavailable);
    logic have_origin;logic [63:0] expected_input,expected_output;
    logic [6:0] anchors;
    wire anchor_needed=!have_origin||sample_index!=expected_input;
    wire anchored,lost,stored_good;
    wire pop_anchor=pop&&anchored;
    wire room=anchors<64 || pop_anchor;
    wire push_anchor=push&&anchor_needed&&room;
    wire [63:0] absolute_index;
    tbc_event_history #(.WIDTH(27),.DEPTH(3072)) samples(.clk,.reset,.push,.pop,
        .data({anchor_needed&&room,anchor_needed&&!room,sample_good,sample_data}),
        .head({anchored,lost,stored_good,video_data}));
    tbc_event_history #(.WIDTH(64),.DEPTH(64),.STYLE("M20K")) origins(.clk,.reset,
        .push(push_anchor),.pop(pop_anchor),.data(sample_index),.head(absolute_index));
    assign video_index=anchored?absolute_index:expected_output;
    assign index_unavailable=lost;
    assign video_good=stored_good&&!lost;
    always_ff @(posedge clk)begin
        if(reset)begin have_origin<=0;anchors<=0;expected_input<=0;expected_output<=0;end
        else begin
            case({push_anchor,pop_anchor})
                2'b10: anchors<=anchors+1'b1;
                2'b01: anchors<=anchors-1'b1;
                default: ;
            endcase
            if(push)begin expected_input<=sample_index+64'd1;have_origin<=!anchor_needed||room;end
            if(pop)expected_output<=video_index+64'd1;
        end
    end
endmodule
