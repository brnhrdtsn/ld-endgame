// All ports run on the video core clock. The raster request has already
// crossed the existing pixel-to-core event FIFO at line 720.
module ivtc_rf_age_gate #(
    parameter bit PAL_MODE = 1'b0
)(
    input wire clk, reset, restart, rf_taken,
    input wire [31:0] rf_index,
    input wire request, launch, take_pending, pending_film, pending_long,
    input wire [31:0] pending_tag, front_tag,
    output logic eligible
);
    localparam integer BLANK_SAMPLES     = 26697; // 30 of 750 lines at 59.93268 Hz
    localparam integer ENTRY_AGE         = 5306292 - BLANK_SAMPLES;
    localparam integer SHORT_AGE         = 5280000 - BLANK_SAMPLES;
    localparam integer LONG_AGE          = 5332667 - BLANK_SAMPLES;
    localparam integer PAL_BLANK_SAMPLES = 32000; // 30 of 750 lines at 50.00000 Hz
    localparam integer PAL_ENTRY_AGE     = 9000000 - PAL_BLANK_SAMPLES; // 11.21 PAL fields (10-field comb + 6-field BWDIF)

    logic [31:0] now_rf;
    logic half_tick, holding_film, long_hold;
    logic [1:0] held;
    // Correct on every accepted ADC or replay sample. Between samples, also
    // while draining EOF, advance at 40 MHz on the 80 MHz core clock.
    always_ff @(posedge clk) begin
        if (reset || restart) begin
            now_rf <= 0;
            half_tick <= 0;
        end else begin
            if (rf_taken) begin
                now_rf <= rf_index;
                half_tick <= 0;
            end else begin
                half_tick <= !half_tick;
                if (half_tick) now_rf <= now_rf + 1'b1;
            end
        end
    end
    // Signed modular age tolerates wrap and rejects a not-yet-due film
    // descriptor. Comparisons span milliseconds within one source epoch.
    // Eligibility is consumed at launch, which can be almost a refresh after the request.
    wire signed [31:0] age = $signed(now_rf - pending_tag);
    wire [31:0] field_spacing = pending_tag - front_tag;
    always_comb begin
        if (PAL_MODE) begin
            if (!holding_film)
                eligible = age >= PAL_ENTRY_AGE;
            else if (!pending_film)
                eligible = held >= 1 || field_spacing <= 32'd1200000;
            else
                eligible = held >= 1 && age >= PAL_ENTRY_AGE;
        end else begin
            if (!holding_film)
                eligible = age >= ENTRY_AGE;
            else if (!pending_film)
                eligible = held >= 2 || field_spacing <= 32'd1001000;
            else
                eligible = held == 3 || (held == 2 && age >= (long_hold ? LONG_AGE : SHORT_AGE));
        end
    end
    always_ff @(posedge clk) begin
        if (reset || restart) begin
            held <= 0;
            holding_film <= 0;
            long_hold <= 0;
        end else if (launch) begin
            if (take_pending) begin
                held <= 1;
                holding_film <= pending_film;
                long_hold <= pending_long;
            end else if (held != 3) held <= held + 1'b1;
        end
    end
endmodule
