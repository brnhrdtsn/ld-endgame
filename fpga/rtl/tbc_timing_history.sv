// Single sync classifier. Its raw events still feed audio and FM repair live.
// Only video geometry, metadata and the resampler run on the delayed timeline.
module tbc_timing_history #(
    parameter bit PAL_MODE = 1'b0
) (
    input wire clk,reset,sample_valid,sample_good,input wire [23:0] sample_data,
    input wire [63:0] sample_index,sync_index,
    input wire sync_valid,sync_good,raw_break,pulse_valid,estimated,line_locked,
    input wire [1:0] kind,edge_missed,input wire [63:0] pulse_start,edge_index,field_start,
    input wire [8:0] pulse_end_low, input wire [7:0] edge_phase,input wire edge_valid,edge_good,edge_locked,
    input wire field_valid,parity_known,field_parity,
    output wire video_sample,video_good,output wire [23:0] video_data,output wire [63:0] video_index,
    output wire use_valid,use_good,use_locked,output wire [1:0] use_missed,output wire [71:0] use_position,
    output wire geometry_break,timing_vertical,video_field,video_parity,video_known,
    output wire [63:0] video_start,output wire idle
);
    localparam DELAY=6144;
    wire vertical=pulse_valid && kind!=1;
    wire eq=pulse_valid && kind==2;
    // Field start is the first equalizing pulse. Include the last visible
    // slots but leave a guard before the next 262.5-line field.
    function automatic logic picture(input logic [63:0] index_value);
        logic [63:0] distance;
        distance=index_value-field_start;
        return parity_known && distance>=45756 && distance<=(PAL_MODE ? 64'd791040 : 64'd663462);
    endfunction
    wire scout_active=picture(edge_index);
    wire possible_eq=eq && line_locked && picture(pulse_start);
    wire weak_h=edge_valid && !edge_good && edge_locked && scout_active;
    logic estimated_h;
    logic [8:0] measured_width;
    always_ff @(posedge clk)
        if (pulse_valid && kind==1) measured_width <= pulse_end_low - pulse_start[8:0];
    always_ff @(posedge clk)
        if(reset) estimated_h<=0;
        else if(pulse_valid&&kind==1) estimated_h<=estimated;

    // Keep sample validity intact for pixel repair. Only a short run of
    // consecutive invalid samples is eligible for timing continuation.
    logic have_index;
    logic [63:0] previous_index;
    logic [9:0] invalid_run;
    wire index_jump=sync_valid && have_index && sync_index!=previous_index+64'd1;
    wire possible_dropout=raw_break && sync_valid && !sync_good && have_index &&
        !index_jump && line_locked && picture(sync_index) && !invalid_run[9];
    wire hard_break=index_jump || (raw_break && !possible_dropout);
    always_ff @(posedge clk) begin
        if(reset) begin have_index<=0;previous_index<=0;invalid_run<=0;end
        else if(sync_valid) begin
            have_index<=1;
            previous_index<=sync_index;
            if(sync_good) invalid_run<=0;
            else if(!invalid_run[9]) invalid_run<=invalid_run+1'b1;
        end
    end

    logic [12:0] address,remaining;
    logic filled;
    wire [12:0] next_address=address==DELAY-1?13'd0:address+1'b1;
    wire ignore_duplicate,restore_lock;
    wire keep_edge=edge_valid && !ignore_duplicate;
    wire [6:0] flags={sample_valid,possible_dropout,hard_break,keep_edge,vertical,possible_eq,field_valid};
    (* ramstyle="M20K, no_rw_check" *) logic [6:0] calendar[0:DELAY-1];
    logic [6:0] read_flags;
    always_ff @(posedge clk) begin
        calendar[address]<=flags;
        read_flags<=calendar[next_address];
        if(reset) begin address<=0;filled<=0;remaining<=0;end
        else begin
            address<=next_address;
            if(address==DELAY-1) filled<=1;
            if(|flags) remaining<=13'(DELAY);
            else if(remaining!=0) remaining<=remaining-1'b1;
        end
    end
    assign idle=remaining==0 && !(|flags);
    wire delayed_dropout,delayed_geometry,delayed_edge,delayed_vertical,delayed_eq;
    assign {video_sample,delayed_dropout,delayed_geometry,delayed_edge,delayed_vertical,delayed_eq,video_field}
        =(filled&&!reset)?read_flags:7'd0;
    // Deemphasis accepts at most one sample every two clocks. Normal H and EQ
    // minimum widths are 140 and 60 RF samples. Predicted H requires line lock.
    wire index_unavailable;
    tbc_sample_history data_history(.clk,.reset,.push(sample_valid),.pop(video_sample),
        .sample_good,.sample_data,.sample_index,.video_good,.video_data,.video_index,.index_unavailable);
    wire dg,dl;wire [1:0] dm;wire [71:0] dp;
    tbc_event_history #(.WIDTH(76),.DEPTH(32),.STYLE("M20K")) edge_history(.clk,.reset,
        .push(keep_edge),.pop(delayed_edge),.data({edge_good,edge_locked||restore_lock,edge_missed,edge_index,edge_phase}),
        .head({dg,dl,dm,dp}));

    // At most one field_valid can ever reside inside the 6144-clock calendar window;
    // a 2-entry ping-pong register replaces 4x66 + 66 head FFs (-121 ALMs).
    (* ramstyle="logic" *) logic [65:0] field_slot [0:1] = '{default: '0};
    logic field_wp, field_rp;
    always_ff @(posedge clk) begin
        if (reset) begin
            field_wp <= 1'b0;
            field_rp <= 1'b0;
        end else begin
            if (field_valid) begin
                field_slot[field_wp] <= {field_start, parity_known, field_parity};
                field_wp <= ~field_wp;
            end
            if (video_field) begin
                field_rp <= ~field_rp;
            end
        end
    end
    assign {video_start, video_known, video_parity} = field_slot[field_rp];
    wire covered;
    assign timing_vertical=delayed_vertical && !(delayed_eq && covered);
    assign geometry_break=delayed_geometry || (delayed_dropout && !covered) ||
                          (video_sample && index_unavailable);
    tbc_gap_lookahead #(.PAL_MODE(PAL_MODE)) gap(.clk,.reset,.scout_edge(edge_valid&&!weak_h),.scout_weak(weak_h),
        .scout_measured(edge_good&&!estimated_h),.scout_locked(edge_locked),.scout_active,
        .scout_break(hard_break||(vertical&&!possible_eq)||field_valid),.scout_missed(edge_missed),
        .pulse_width(measured_width),.head_pop(delayed_edge),.scout_position({edge_index,edge_phase}),.tbc_break(geometry_break||timing_vertical||video_field),
        .edge_valid(delayed_edge && !(!dg && dl && covered)),.edge_good(dg),.edge_locked(dl),.edge_missed(dm),.edge_position(dp),
        .covered,.ignore_duplicate,.restore_lock,
        .repaired_valid(use_valid),.repaired_good(use_good),.repaired_locked(use_locked),
        .repaired_missed(use_missed),.repaired_position(use_position),.insert_edge(),.accept_trailing());
endmodule
