// Post-FM early-pilot affine TBC. Cancellation flushes in-flight pixels and tags.
// Field events remain retrospective; line metadata is retained through stalls.
module ntsc_video_early_av #(
    parameter COEFFICIENT_FILE = "coefficients.bin",
    parameter bit SYNC_FILTER_ENABLE=1,
    parameter SYNC_COEFFICIENT_FILE="sync_lowpass.bin",
    parameter bit PAL_MODE=1'b0
)(
 input wire sync_fast_clk,
    input logic clk, reset,
    input logic in_valid, output logic in_ready,
    input logic in_good,
    input logic signed [23:0] in_sample,
    input logic [63:0] in_index,
    output logic out_valid, input logic out_ready,
    output logic signed [23:0] out_sample,
    output logic out_good, out_clipped,
    output logic [63:0] out_index,
    output logic [7:0] out_phase,
    output logic [9:0] out_pixel,
    output logic [63:0] out_line_index,
    output logic [7:0] out_line_phase,
    output logic out_discontinuous, out_burst_locked,
    output logic [1:0] out_burst_state,
    output logic out_reference_reset,
    output logic out_slope, out_cancel, request_expired,
    output logic burst_valid, burst_good, burst_discontinuous, burst_reference_reset, burst_overrun,
    output logic [1:0] burst_state,
    output logic signed [15:0] burst_phase, burst_correction,
    output logic [58:0] burst_power,
    output logic [63:0] burst_line_index,
    output logic field_valid,
    output logic [63:0] field_start,
    output logic field_parity, parity_known,
    output logic line_dropped,
    output logic [31:0] dropped_intervals
,
 output wire repair_vertical,output wire [141:0] audio_sync_bus
, output wire sync_tip_valid
, output wire drain_idle
);
wire d_deemp,d_refine,d_coordinates,d_resampler,d_tracker;

    logic have_input;
    logic [63:0] previous_input;
    logic guarded_good;
    assign guarded_good = in_good && (!have_input ||
        (previous_input != 64'hffffffffffffffff && in_index == previous_input+64'd1));
    always_ff @(posedge clk) begin
        if (reset) begin have_input <= 0; previous_input <= 0; end
        else if (in_valid && in_ready) begin have_input <= 1; previous_input <= in_index; end
    end
    logic sample_valid, sample_good;
    logic signed [23:0] sample_data;
    logic [63:0] sample_index;
    video_deemphasis #(.PAL(PAL_MODE)) deemp(.drain_idle(d_deemp),.clk,.reset,.in_valid,.in_ready,.in_good(guarded_good),
        .in_sample,.in_index,.out_valid(sample_valid),.out_good(sample_good),
        .out_sample(sample_data),.out_index(sample_index),.out_clipped());
    logic sync_valid,sync_good,sync_ready,sync_idle;
    logic signed[23:0] sync_data;logic[63:0] sync_index;
    generate if(SYNC_FILTER_ENABLE)begin: sync_lowpass
        folded_sync #(.SLOTS(6),.BANKED(1'b1),.COEFFICIENT_FILE(SYNC_COEFFICIENT_FILE)) filter(.fast_clk(sync_fast_clk),
          .clk,.reset,.in_valid(sample_valid),.in_good(sample_good),.in_ready(sync_ready),
          .in_sample(sample_data),.in_index(sample_index),.out_valid(sync_valid),
          .out_good(sync_good),.out_sample(sync_data),.out_index(sync_index),.drain_idle(sync_idle));
        // Both stages accept one sample per two core cycles; no stall is legal here.
        // synthesis translate_off
        always @(posedge clk)if(!reset&&sample_valid&&!sync_ready)$fatal(1,"Sync FIR input overrun");
        // synthesis translate_on
    end else begin: sync_bypass
        assign sync_valid=sample_valid;assign sync_good=sample_good;
        assign sync_data=sample_data;assign sync_index=sample_index;
        assign sync_ready=1'b1;assign sync_idle=!sample_valid;
    end endgenerate
    logic pulse_valid, line_locked;wire hold_crossing,pulse_estimated;
    logic [1:0] pulse_kind, missed_lines;
    logic [63:0] pulse_start, pulse_end;
    // 25.6 us maximum H/V-lock holdover (~14.7 us real RF speck budget above the
    // 435-sample IIR+deemp+sync-FIR support window); sample validity and TBC
    // cancellation remain unchanged, so damaged support is still discarded.
    wire rf_field,rf_known,rf_parity;wire [63:0] rf_start;
    ntsc_sync #(.SHORT_GAP_SAMPLES(1024),.H_END_HOLD(64),.H_PREDICT(1),.V_END_HOLD(192),.H_LOCKED_MAX(256),.PAL_MODE(PAL_MODE)) sync(.hold_crossing,.pulse_estimated,.clk,.reset,.in_strobe(sync_valid),.in_good(sync_good),
        .in_sample(sync_data),.in_index(sync_index),.pulse_valid,.pulse_kind,.pulse_start,
        .pulse_end,.line_locked,.missed_lines,.field_valid(rf_field),.field_start(rf_start),.field_parity(rf_parity),.parity_known(rf_known));
    logic edge_valid, edge_good, edge_locked, stream_break;
    logic [1:0] edge_missed;
    logic [63:0] edge_index;
    logic [7:0] edge_phase;
    ntsc_edge_refine #(.SYNC_HOLD(1),.PAL_MODE(PAL_MODE)) refine(.hold_crossing,.pulse_estimated,.drain_idle(d_refine),.clk,.reset,.in_strobe(sync_valid),.in_good(sync_good),
        .in_sample(sync_data),.in_index(sync_index),.pulse_valid,.pulse_kind,.pulse_start,
        .line_locked,.missed_lines,.edge_valid,.edge_good,.edge_locked,.edge_missed,
        .edge_index,.edge_phase,.stream_break);
    logic req_valid, req_ready, memory_ready;
    logic [63:0] req_start, req_line_index;
    logic [7:0] req_phase, req_line_phase;
    logic [9:0] req_pixel;
    logic req_discontinuous;
    logic req_pilot, req_sync_tip, req_reference_reset;
    logic req_pilot_predicted, req_pilot_origin_qual, req_pilot_origin_sign;
    logic [1:0] req_burst_state;
    logic req_slope, cancel;wire[16:0] req_gain;
    wire video_sample,video_good,use_valid,use_good,use_locked,geometry_break,timing_vertical,history_idle;
    wire [23:0] video_data;wire [63:0] video_index;wire [1:0] use_missed;wire [71:0] use_position;
    tbc_timing_history #(.PAL_MODE(PAL_MODE)) history(.clk,.reset,.sample_valid,.sample_good,.sample_data,.sample_index,
        .sync_index,.sync_valid,.sync_good,.raw_break(stream_break),.pulse_valid,.estimated(pulse_estimated),
        .line_locked,.kind(pulse_kind),.edge_missed,.pulse_start,.pulse_end_low(pulse_end[8:0]),.edge_index,.field_start(rf_start),
        .edge_phase,.edge_valid,.edge_good,.edge_locked,.field_valid(rf_field),.parity_known(rf_known),
        .field_parity(rf_parity),.video_sample,.video_good,.video_data,.video_index,.use_valid,.use_good,
        .use_locked,.use_missed,.use_position,.geometry_break,.timing_vertical,
        .video_field(field_valid),.video_parity(field_parity),.video_known(parity_known),.video_start(field_start),
        .idle(history_idle));
    logic [63:0] latest_index;
    always_ff @(posedge clk) begin
        if(reset) latest_index<=0;
        else if(video_sample) latest_index<=video_index;
    end
    assign out_cancel=cancel;
    ntsc_early_coordinates #(.PAL_MODE(PAL_MODE)) coordinates(.req_gain,.drain_idle(d_coordinates),.burst_valid,.burst_correction,.burst_state,
        .burst_reference_reset,.burst_line_index,.req_pilot,.req_sync_tip,.req_pilot_predicted,.req_pilot_origin_qual,.req_pilot_origin_sign,
        .req_reference_reset,.req_burst_state,
        .req_slope,.cancel,.request_expired,.latest_index,.clk,.reset,.stream_break(geometry_break),.edge_valid(use_valid),.edge_good(use_good),
        .edge_locked(use_locked),.edge_missed(use_missed),.edge_index(use_position[71:8]),.edge_phase(use_position[7:0]),
        .vertical_event(timing_vertical),.req_valid,.req_ready,.req_start,
        .req_phase,.req_pixel,.req_line_index,.req_line_phase,.req_discontinuous,
        .line_dropped,.dropped_intervals);
    // Separate metadata FIFO mirrors accepted resampler requests exactly.
    // ntsc_resampler latency (>=8 cycles) guarantees tags[next_read_pointer]
    // is always written >=2 cycles before pop, so registered M20K needs no bypass.
    (* ramstyle="M20K, no_rw_check" *) logic [105:0] tags [0:7];
    logic [105:0] tags_q;
    logic [2:0] write_pointer, read_pointer;
    logic [3:0] count;
    logic push, pop;
    assign req_ready = memory_ready && count < 8;
    assign push = req_valid && req_ready;
    logic res_valid,res_ready,res_good,res_clipped,tag_pilot,tag_sync_tip;
    logic signed [23:0] res_sample;
    logic [63:0] res_index;
    logic [7:0] res_phase;
    wire level_valid,level_ready,level_clipped,d_level;wire signed[23:0] level_sample;
    wire[162:0] level_tag;
    speed_level #(.TAG_WIDTH(163)) level(.clk,.reset(cancel),.in_valid(res_valid&&!cancel),.in_ready(res_ready),
      .in_sample(res_sample),.in_gain(tags_q[105:89]),
      .in_tag({res_good,res_clipped,res_index,res_phase,tags_q[88:0]}),
      .out_valid(level_valid),.out_ready(level_ready),.out_sample(level_sample),.out_clipped(level_clipped),.out_tag(level_tag),.drain_idle(d_level));
    assign level_ready=tag_pilot||out_ready;
    assign pop = res_valid && res_ready && !cancel;
    wire [2:0] next_read_pointer = cancel ? 3'd0 : (pop ? (read_pointer + 3'd1) : read_pointer);
    always_ff @(posedge clk) begin
        if (push && !cancel)
            tags[write_pointer] <= {req_gain,req_sync_tip,req_pilot,req_burst_state,req_reference_reset,req_slope,req_line_index,req_line_phase,req_pixel,req_discontinuous};
        tags_q <= tags[next_read_pointer];
    end
    assign out_valid=level_valid && !tag_pilot && !cancel;
    assign sync_tip_valid=PAL_MODE && level_valid && tag_pilot && tag_sync_tip && !cancel;
    assign out_sample=level_sample;
    assign out_good=level_tag[162]&&!level_clipped;
    assign out_clipped=level_tag[161]||level_clipped;
    assign out_index=level_tag[160:97];
    assign out_phase=level_tag[96:89];
    assign {tag_sync_tip,tag_pilot,out_burst_state,out_reference_reset,out_slope,out_line_index,out_line_phase,out_pixel,out_discontinuous} = level_tag[88:0];
    assign out_burst_locked = out_burst_state==2;
    always_ff @(posedge clk) begin
        if (cancel) begin write_pointer <= 0; read_pointer <= 0; count <= 0; end
        else begin
            if (push) write_pointer <= write_pointer+3'd1;
            if (pop) read_pointer <= read_pointer+3'd1;
            case ({push,pop})
                2'b10: count <= count+4'd1;
                2'b01: count <= count-4'd1;
                default: ;
            endcase
        end
    end
    ntsc_resampler #(.COEFFICIENT_FILE(COEFFICIENT_FILE)) resampler(.drain_idle(d_resampler),.clk,.reset(cancel),
        .sample_valid(video_sample),.sample_good(video_good),.sample_data(video_data),.sample_index(video_index),
        .req_valid(req_valid && count < 8),.req_ready(memory_ready),.req_start,.req_phase,
        .out_valid(res_valid),.out_ready(res_ready),.out_sample(res_sample),.out_good(res_good),
        .out_clipped(res_clipped),.out_index(res_index),.out_phase(res_phase));
    // Keep only the direction of a significant measured horizontal correction.
    // Two RF counter boundaries expire it in 1.64 to 3.28 ms at 40 MSPS.
    logic origin_sign, origin_qualified;
    logic [1:0] origin_fresh;
    always_ff @(posedge clk) begin
        if (reset || geometry_break || (cancel && !timing_vertical)) begin
            origin_fresh <= 0;
            origin_qualified <= 0;
            origin_sign <= 0;
        end else if (!cancel && burst_valid && burst_state == 2) begin
            origin_fresh <= 2'b11;
            origin_sign <= req_pilot_predicted ? req_pilot_origin_sign : burst_correction[15];
            origin_qualified <= req_pilot_predicted ? req_pilot_origin_qual
                                                    : (burst_correction > 16'sd8192 || burst_correction < -16'sd8192);
        end else if (video_sample && (&video_index[15:0])) begin
            origin_fresh <= {1'b0, origin_fresh[1]};
        end
    end
    ntsc_burst_tracker #(.EARLY_WINDOW(1),.PAL_MODE(PAL_MODE)) tracker(.origin_qualified(origin_qualified && origin_fresh[0]),.origin_sign,
        .in_pilot_predicted(req_pilot_predicted),.drain_idle(d_tracker),.clk,.reset(cancel),.in_strobe(level_valid&&level_ready&&tag_pilot&&!tag_sync_tip&&!cancel),.in_good(out_good),
        .in_discontinuous(out_discontinuous),.in_sample(level_sample),.in_pixel(out_pixel),
        .in_line_index(out_line_index),.out_valid(burst_valid),.out_good(burst_good),
        .out_discontinuous(burst_discontinuous),.out_reference_reset(burst_reference_reset),
        .out_overrun(burst_overrun),.out_state(burst_state),.out_phase(burst_phase),
        .out_correction(burst_correction),.out_power(burst_power),.out_line_index(burst_line_index));
// Observe the exact qualified edges used by video TBC. The video break
// bit is diagnostic only: an invalid video sample is not lost RF audio data.
assign repair_vertical=pulse_valid&&pulse_kind!=1;
assign audio_sync_bus={edge_valid,edge_good,edge_locked,edge_index,edge_phase,
                       rf_field,rf_known,rf_start,stream_break};
assign drain_idle=history_idle&&sync_idle&&!sync_valid&&d_deemp&&d_refine&&d_coordinates&&d_resampler&&d_tracker&&d_level&&count==0&&!sample_valid&&!pulse_valid&&!field_valid;
endmodule
