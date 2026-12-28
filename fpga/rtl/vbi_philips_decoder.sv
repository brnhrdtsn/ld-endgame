// IEC 60857 Philips LaserDisc 24-bit Manchester (biphase) VBI decoder for
// NTSC lines 16, 17, 18 (0-based TBC slots 15, 16, 17) on both fields.
// Taps comb3d_board_frontend TBC output (Q12 IRE, 910 samples/line @ 4*fsc).
// Zero DSPs, zero M20Ks.
module vbi_philips_decoder #(
 parameter bit PAL_MODE = 1'b0
)(
 input  logic        clk,
 input  logic        reset,
 input  logic        in_valid,
 input  logic        in_ready,
 input  logic        in_good,
 input  logic        in_known,
 input  logic        in_parity,
 input  logic [8:0]  in_slot,
 input  logic [9:0]  in_pixel,
 input  logic signed [23:0] in_sample,
 output logic [23:0] f0_l16, f0_l17, f0_l18,
 output logic [23:0] f1_l16, f1_l17, f1_l18,
 output logic [5:0]  valid_mask,
 output logic [15:0] field_seq
);
 // Q12 IRE thresholds (1 IRE = 4096):
 // Hysteresis slice between 0 IRE black and 70-100 IRE VBI pulses.
 localparam logic signed [23:0] TH_HIGH = 24'sd196608; // 48 IRE
 localparam logic signed [23:0] TH_LOW  = 24'sd147456; // 36 IRE
 // At 4*fsc = 14.31818 MHz (NTSC): 1.5 us = 21.48 samples, 2.0 us cell = 28.64 samples.
 // At 4*fsc = 17.734475 MHz (PAL): 1.47 us = 26 samples,   2.0 us cell = 35.47 samples.
 localparam logic [4:0] SKIP_SAMPLES   = PAL_MODE ? 5'd26   : 5'd21;
 localparam logic [4:0] SEARCH_TIMEOUT = PAL_MODE ? 5'd28   : 5'd24;
 localparam logic [8:0] AGE_SLOT       = PAL_MODE ? 9'd22   : 9'd21;
 localparam logic [9:0] START_PX_LO    = PAL_MODE ? 10'd60  : 10'd130;
 localparam logic [9:0] START_PX_HI    = PAL_MODE ? 10'd260 : 10'd280;
 localparam logic [9:0] GUARD_PX_HI    = PAL_MODE ? 10'd1010: 10'd880;
 localparam logic [9:0] COMMIT_PX      = PAL_MODE ? 10'd1019: 10'd909;

 typedef enum logic [2:0] {
  S_IDLE      = 3'd0,
  S_WAIT_1ST  = 3'd1,
  S_SKIP      = 3'd2,
  S_WAIT_EDGE = 3'd3,
  S_DONE      = 3'd4,
  S_ABORT     = 3'd5
 } state_t;

 state_t state;
 logic slice_bit, start_state;
 logic [4:0] skip_cnt, wait_cnt, bit_cnt;
 logic [23:0] shift_reg;
 logic active_parity;
 logic [1:0] active_idx; // 0=line16(slot15), 1=line17(slot16), 2=line18(slot17)
 logic [4:0] stale_fields;
 logic seen_vbi_this_field;

 wire accepted = in_valid && in_ready;
 wire target_line = in_known && (in_slot == 9'd15 || in_slot == 9'd16 || in_slot == 9'd17);
 wire [1:0] line_idx = (in_slot == 9'd15) ? 2'd0 : (in_slot == 9'd16) ? 2'd1 : 2'd2;

 logic next_bit;
 always_comb begin
  if (!in_good) next_bit = slice_bit;
  else if (in_sample >= TH_HIGH) next_bit = 1'b1;
  else if (in_sample <= TH_LOW) next_bit = 1'b0;
  else next_bit = slice_bit;
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   state <= S_IDLE;
   slice_bit <= 1'b0;
   start_state <= 1'b0;
   skip_cnt <= 5'd0;
   wait_cnt <= 5'd0;
   bit_cnt <= 5'd0;
   shift_reg <= 24'd0;
   active_parity <= 1'b0;
   active_idx <= 2'd0;
   f0_l16 <= 24'd0; f0_l17 <= 24'd0; f0_l18 <= 24'd0;
   f1_l16 <= 24'd0; f1_l17 <= 24'd0; f1_l18 <= 24'd0;
   valid_mask <= 6'd0;
   field_seq <= 16'd0;
   stale_fields <= 5'd0;
   seen_vbi_this_field <= 1'b0;
  end else if (accepted) begin
   // Track field boundary on slot 21 (NTSC) / slot 22 (PAL) pixel 0 to increment field_seq and age out stale VBI
   if (in_known && in_slot == AGE_SLOT && in_pixel == 10'd0) begin
    if (seen_vbi_this_field) begin
     stale_fields <= 5'd0;
     field_seq <= field_seq + 16'd1;
    end else if (stale_fields >= 5'd16) begin
     valid_mask <= 6'd0;
     f0_l16 <= 24'd0; f0_l17 <= 24'd0; f0_l18 <= 24'd0;
     f1_l16 <= 24'd0; f1_l17 <= 24'd0; f1_l18 <= 24'd0;
    end else begin
     stale_fields <= stale_fields + 5'd1;
    end
    seen_vbi_this_field <= 1'b0;
   end

   if (in_pixel == 10'd0) begin
    slice_bit <= 1'b0;
    shift_reg <= 24'd0;
    bit_cnt <= 5'd0;
    skip_cnt <= 5'd0;
    wait_cnt <= 5'd0;
    if (target_line) begin
     state <= S_WAIT_1ST;
     active_parity <= in_parity;
     active_idx <= line_idx;
    end else begin
     state <= S_IDLE;
    end
   end else if (target_line && state != S_IDLE) begin
    slice_bit <= next_bit;
    case (state)
     S_WAIT_1ST: begin
      // Wait for first 0->1 rising edge in active VBI start window
      if (in_pixel >= START_PX_LO && in_pixel <= START_PX_HI && !slice_bit && next_bit) begin
       shift_reg <= 24'd1; // MSB of every valid Philips VBI word is 1 (0->1)
       bit_cnt <= 5'd1;
       skip_cnt <= SKIP_SAMPLES;
       state <= S_SKIP;
      end else if (in_pixel > START_PX_HI) begin
       state <= S_ABORT;
      end
     end

     S_SKIP: begin
      if (skip_cnt == 5'd1) begin
       start_state <= next_bit;
       wait_cnt <= 5'd0;
       state <= S_WAIT_EDGE;
      end else begin
       skip_cnt <= skip_cnt - 5'd1;
      end
     end

     S_WAIT_EDGE: begin
      if (next_bit != start_state) begin
       // Transition found: 0->1 is bit 1, 1->0 is bit 0
       shift_reg <= {shift_reg[22:0], next_bit};
       if (bit_cnt == 5'd23) begin
        bit_cnt <= 5'd24;
        skip_cnt <= SKIP_SAMPLES;
        state <= S_DONE;
       end else begin
        bit_cnt <= bit_cnt + 5'd1;
        skip_cnt <= SKIP_SAMPLES;
        state <= S_SKIP;
       end
      end else if (wait_cnt >= SEARCH_TIMEOUT) begin
       state <= S_ABORT;
      end else begin
       wait_cnt <= wait_cnt + 5'd1;
      end
     end

     S_DONE: begin
      // Reject lines with extra transitions beyond 24 bits (e.g. non-VBI video)
      if (skip_cnt != 5'd0) begin
       skip_cnt <= skip_cnt - 5'd1;
       start_state <= next_bit;
      end else if (in_pixel <= GUARD_PX_HI && next_bit != start_state) begin
       state <= S_ABORT;
      end
     end

     default: begin end
    endcase

    // Commit decoded 24-bit word at end of line
    if (in_pixel == COMMIT_PX) begin
     if (state == S_DONE && bit_cnt == 5'd24) begin
      seen_vbi_this_field <= 1'b1;
      if (!active_parity) begin
       case (active_idx)
        2'd0: begin f0_l16 <= shift_reg; valid_mask[0] <= 1'b1; end
        2'd1: begin f0_l17 <= shift_reg; valid_mask[1] <= 1'b1; end
        default: begin f0_l18 <= shift_reg; valid_mask[2] <= 1'b1; end
       endcase
      end else begin
       case (active_idx)
        2'd0: begin f1_l16 <= shift_reg; valid_mask[3] <= 1'b1; end
        2'd1: begin f1_l17 <= shift_reg; valid_mask[4] <= 1'b1; end
        default: begin f1_l18 <= shift_reg; valid_mask[5] <= 1'b1; end
       endcase
      end
     end else begin
      // Clear only this specific slot's valid bit if line was blank/corrupt
      if (!active_parity) begin
       case (active_idx)
        2'd0: valid_mask[0] <= 1'b0;
        2'd1: valid_mask[1] <= 1'b0;
        default: valid_mask[2] <= 1'b0;
       endcase
      end else begin
       case (active_idx)
        2'd0: valid_mask[3] <= 1'b0;
        2'd1: valid_mask[4] <= 1'b0;
        default: valid_mask[5] <= 1'b0;
       endcase
      end
     end
     state <= S_IDLE;
    end
   end
  end
 end
endmodule
