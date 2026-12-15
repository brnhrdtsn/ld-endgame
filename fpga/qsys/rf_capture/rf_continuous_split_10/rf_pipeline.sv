// One synchronous clock domain. start/stop/sample signals must already be in it.
// stop excludes the sample on that edge; subsequent samples are outside capture.
// A reset aborts the session; a new start clears capture counters and indices.
module rf_pipeline #(
    parameter integer FIFO_DEPTH=1024, BLOCK_SAMPLES=512
) (
    input logic clk, reset, start, stop,
    input logic [63:0] session_id,
    input logic sample_valid, input logic [9:0] sample_data,
    output wire start_ready, capturing, busy, done,
    output wire out_valid, input logic out_ready, output wire [63:0] out_word,
    output wire [63:0] samples_seen, samples_accepted, samples_dropped, samples_sent,
    output wire [$clog2(FIFO_DEPTH+1)-1:0] occupancy, high_water,
    output wire loss_sticky, index_wrapped, stats_saturated
);
    typedef enum logic [1:0] {IDLE, CAPTURE, DRAIN} state_t;
    state_t state;
    wire framer_ready, framer_done, cv, cr;
    wire [9:0] cd;
    wire [63:0] ci;
    wire begin_session=start && start_ready;
    assign start_ready=!reset && state==IDLE && framer_ready;
    assign capturing=!reset && state==CAPTURE && !stop;
    assign busy=!reset && state!=IDLE;
    assign done=framer_done;
    always_ff @(posedge clk) begin
        if(reset) state<=IDLE;
        else case(state)
            IDLE: if(begin_session) state<=stop ? DRAIN : CAPTURE;
            CAPTURE: if(stop) state<=DRAIN;
            DRAIN: if(framer_done) state<=IDLE;
            default: state<=IDLE;
        endcase
    end
    rf_capture #(.FIFO_DEPTH(FIFO_DEPTH)) capture (
        .clk(clk),.reset(reset || begin_session),
        .sample_valid(sample_valid && capturing),.sample_data(sample_data),
        .out_valid(cv),.out_ready(cr),.out_sample(cd),.out_index(ci),
        .occupancy(occupancy),.high_water(high_water),.samples_seen(samples_seen),
        .samples_accepted(samples_accepted),.samples_dropped(samples_dropped),
        .samples_sent(samples_sent),.loss_sticky(loss_sticky),
        .index_wrapped(index_wrapped),.stats_saturated(stats_saturated));
    rf_framer #(.BLOCK_SAMPLES(BLOCK_SAMPLES)) framer (
        .clk(clk),.reset(reset),.start(begin_session),.session_id(session_id),
        .start_ready(framer_ready),.stop(state==DRAIN),
        .in_valid(cv),.in_ready(cr),.in_sample(cd),.in_index(ci),
        .samples_seen(samples_seen),.samples_dropped(samples_dropped),
        .index_wrapped(index_wrapped),.stats_saturated(stats_saturated),
        .out_valid(out_valid),.out_ready(out_ready),.out_word(out_word),.done(framer_done));
endmodule
