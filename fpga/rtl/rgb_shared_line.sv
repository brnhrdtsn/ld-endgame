// Finite completed-line filters use explicit zero extension outside 0..909.
// Actual invalid RF/composite input samples remain invalid.
// Two-line ping-pong RAM overlaps line N+1 capture with line N CORDIC/FIR streaming
// so comb3d_board_worker runs at full 11.4 ms/field speed with zero serial stall.
module rgb_shared_line #(parameter bit SKIP_RGB_MATRIX=0, parameter bit PAL_MODE=1'b0)(input wire fast_clk,
 output wire [7:0] status_observe,
 input logic clk,reset,cancel,setup_75,
 input logic asym_iq_en = 1'b0,
 input logic in_valid,output logic in_ready,
 input logic signed [25:0] in_y,
 input logic signed [24:0] in_c,
 input logic in_good,in_field_known,in_parity,
 input logic [63:0] in_index,in_line_index,in_field_start,
 input logic [7:0] in_phase,
 input logic [9:0] in_pixel,
 input logic [8:0] in_slot,
 input logic desc_valid,desc_good,
 input logic desc_vswitch = 1'b0,
 input logic signed [15:0] desc_phase,
 input logic [63:0] desc_line,
 output logic out_valid,input logic out_ready,
 output logic signed [39:0] out_r,out_g,out_b,
 output logic signed [26:0] out_y_iq,out_i_iq,out_q_iq,
 output logic out_good,out_luma_good,out_field_known,out_parity,
 output logic [63:0] out_index,out_line_index,out_field_start,
 output logic [7:0] out_phase,
 output logic [9:0] out_pixel,
 output logic [8:0] out_slot,
 output wire out_setup,
 output logic protocol_error
, output wire drain_idle
);
wire d_filter,filter_step;

 typedef enum logic [2:0] {P_IDLE,P_ROTATE,P_START,P_STREAM,P_DRAIN} pstate_t;
 pstate_t pstate;
 localparam logic [10:0] LINE_WIDTH  = PAL_MODE ? 11'd1020 : 11'd910;
 localparam logic [9:0]  LAST_PIXEL  = 10'(LINE_WIDTH - 11'd1);
 localparam logic [10:0] DRAIN_PIXEL = LINE_WIDTH + 11'd7;
 logic wr_bank, rd_bank;
 logic [1:0] bank_full, bank_have_phase, bank_burst_good, bank_vswitch, bank_setup, bank_field_known, bank_parity;
 logic signed [15:0] bank_phase [0:1];
 logic [63:0] bank_line_index [0:1], bank_field_start [0:1];
 logic [8:0]  bank_slot [0:1];

 localparam int Y_MEM_W = SKIP_RGB_MATRIX ? 13 : 26;
 localparam int MEM_W   = Y_MEM_W + 98; // {Y[26|13], C25, index64, phase8, good1}

 logic [9:0]  cap_pixel;
 logic [10:0] read_pixel,read_pixel_q;
 logic cap_active,negative,read_valid;
 logic signed [23:0] x,y;
 logic signed [16:0] z;
 logic [3:0] iteration;
 logic signed [17:0] sine,cosine,step_sine,step_cosine;

 // 2 ping-pong lines x 1024 slots -> 2048 deep SDP M20K.
 // Under SKIP_RGB_MATRIX==1, pre-rounding Y from Q12 (26b) to signed 13b Q4 shrinks
 // active board width to <=39 bits (4 M20Ks instead of 5) with 0-LSB loss downstream.
 (* ramstyle="M20K, no_rw_check" *) logic [MEM_W-1:0] memory [0:2047];
 logic [MEM_W-1:0] record;

 function automatic logic signed [12:0] y_to_q4_13(input logic signed [25:0] v);
  logic signed [19:0] r;
  r = (20'($signed(v[25:7])) + 20'sd1) >>> 1;
  if (r > 20'sd4095)  return 13'sd4095;
  if (r < -20'sd4096) return -13'sd4096;
  return r[12:0];
 endfunction

 // NTSC: +33 deg (+6007) rotates sin->Q, cos->I.
 // PAL: burst32_phase unwraps both +-135 deg bursts to theta_0 + 180 deg, so +0 deg + V-switch sign flip
 // on step_cosine yields exact out_i_iq = +V and out_q_iq = +U in Q12 IRE!
 wire signed [15:0] rd_phase_iq = bank_phase[rd_bank] + (PAL_MODE ? 16'sd0 : 16'sd6007);
 wire advance    = !out_valid || out_ready;
 wire tick       = advance && filter_step;
 wire read_issue = (pstate == P_STREAM) && tick && !reset && !cancel;
 assign in_ready = !bank_full[wr_bank] && !reset && !cancel;
 wire accepted   = in_valid && in_ready;
 wire setup_line = bank_setup[rd_bank];
 wire burst_good = bank_burst_good[rd_bank];
 assign out_setup       = setup_line;
 assign out_line_index  = bank_line_index[rd_bank];
 assign out_field_start = bank_field_start[rd_bank];
 assign out_slot        = bank_slot[rd_bank];
 assign out_field_known = bank_field_known[rd_bank];
 assign out_parity      = bank_parity[rd_bank];

 function automatic logic signed [16:0] angle(input logic [3:0] k);
  case(k)
   0:angle=8192;1:angle=4836;2:angle=2555;3:angle=1297;4:angle=651;5:angle=326;
   6:angle=163;7:angle=81;8:angle=41;9:angle=20;10:angle=10;11:angle=5;
   12:angle=3;13:angle=1;14:angle=1;default:angle=0;
  endcase
 endfunction
 function automatic logic signed [17:0] osc(input logic signed [23:0] value,input logic neg);
  logic signed [24:0] rounded;
  begin
   rounded=((neg?-25'(value):25'(value))+25'sd8)>>>4;
   if(rounded>65536) osc=65536;else if(rounded< -65536) osc=-65536;else osc=18'(rounded);
  end
 endfunction
 always_comb begin
  case(read_pixel_q[1:0])
   0:begin step_sine=sine;step_cosine=cosine;end
   1:begin step_sine=cosine;step_cosine=-sine;end
   2:begin step_sine=-sine;step_cosine=-cosine;end
   default:begin step_sine=-cosine;step_cosine=sine;end
  endcase
 end
 wire [Y_MEM_W-1:0] mem_y_in = SKIP_RGB_MATRIX ? Y_MEM_W'(y_to_q4_13(in_y)) : Y_MEM_W'(in_y);
 wire signed [25:0] rec_y    = 26'($signed(record[MEM_W-1:98]));
 wire signed [17:0] eff_cos = (PAL_MODE && bank_vswitch[rd_bank]) ? -step_cosine : step_cosine;
 always_ff @(posedge clk) begin
  if (accepted) memory[{wr_bank, in_pixel}] <= {mem_y_in,in_c,in_index,in_phase,in_good};
  if (read_issue && read_pixel < LINE_WIDTH) record <= memory[{rd_bank, read_pixel[9:0]}];
 end
 rgb_phase_filter_240 #(.SKIP_RGB_MATRIX(SKIP_RGB_MATRIX),.PAL_MODE(PAL_MODE)) filter(
  .fast_clk,.step(filter_step),.drain_idle(d_filter),.clk,.reset(reset||cancel),.en(advance),.in_strobe(read_valid),
  .in_good(read_pixel_q>=LINE_WIDTH || record[0]),.in_burst_good(burst_good),.setup_75(setup_line),.asym_iq_en(PAL_MODE ? 1'b0 : asym_iq_en),
  .in_y(read_pixel_q < LINE_WIDTH ? rec_y                   : 26'sd0),
  .in_c(read_pixel_q < LINE_WIDTH ? $signed(record[97:73])  : 25'sd0),
  .in_sin(step_sine),.in_cos(eff_cos),.in_index(read_pixel_q < LINE_WIDTH ? record[72:9] : 64'd0),
  .in_phase(read_pixel_q < LINE_WIDTH ? record[8:1] : 8'd0),.in_pixel(read_pixel_q[9:0]),.in_tail(read_pixel_q >= LINE_WIDTH),
  .out_valid,.out_good,.out_luma_good,.out_r,.out_g,.out_b,.out_y_iq,.out_i_iq,.out_q_iq,.out_index,.out_phase,.out_pixel
 );
 always_ff @(posedge clk) begin
  protocol_error <= 1'b0;
  if (reset || cancel) begin
   pstate <= P_IDLE; wr_bank <= 1'b0; rd_bank <= 1'b0;
   bank_full <= 2'b00; bank_have_phase <= 2'b00; bank_burst_good <= 2'b00; bank_vswitch <= 2'b00;
   bank_setup <= 2'b00; bank_field_known <= 2'b00; bank_parity <= 2'b00;
   for (int b = 0; b < 2; b++) begin
    bank_phase[b] <= 16'sd0; bank_line_index[b] <= 64'd0; bank_field_start[b] <= 64'd0; bank_slot[b] <= 9'd0;
   end
   cap_pixel <= 10'd0; cap_active <= 1'b0;
   x <= 24'sd0; y <= 24'sd0; z <= 17'sd0; iteration <= 4'd0; negative <= 1'b0; sine <= 18'sd0; cosine <= 18'sd0;
   read_pixel <= 11'd0; read_pixel_q <= 11'd0; read_valid <= 1'b0;
  end else begin
   // --- Capture side (writes wr_bank) ---
   if (accepted) begin
    if (!cap_active) begin
     cap_active                 <= 1'b1;
     bank_setup[wr_bank]        <= setup_75;
     bank_line_index[wr_bank]   <= in_line_index;
     bank_field_start[wr_bank]  <= in_field_start;
     bank_slot[wr_bank]         <= in_slot;
     bank_field_known[wr_bank]  <= in_field_known;
     bank_parity[wr_bank]       <= in_parity;
    end
    if (in_pixel != cap_pixel || (cap_active && in_line_index != bank_line_index[wr_bank]))
     protocol_error <= 1'b1;
    if (cap_pixel == LAST_PIXEL) begin
     bank_full[wr_bank] <= 1'b1;
     wr_bank            <= !wr_bank;
     cap_pixel          <= 10'd0;
     cap_active         <= 1'b0;
    end else begin
     cap_pixel <= cap_pixel + 10'd1;
    end
   end

   // Descriptor (burst phase) arrives at pixel 103 during capture, or shortly after line close.
   if (desc_valid) begin
    if (cap_active && !bank_full[wr_bank] && desc_line == bank_line_index[wr_bank]) begin
     bank_phase[wr_bank]      <= desc_phase;
     bank_burst_good[wr_bank] <= desc_good;
     bank_vswitch[wr_bank]    <= desc_vswitch;
     bank_have_phase[wr_bank] <= 1'b1;
    end else if (bank_full[rd_bank] && !bank_have_phase[rd_bank] && desc_line == bank_line_index[rd_bank]) begin
     bank_phase[rd_bank]      <= desc_phase;
     bank_burst_good[rd_bank] <= desc_good;
     bank_vswitch[rd_bank]    <= desc_vswitch;
     bank_have_phase[rd_bank] <= 1'b1;
    end else if (bank_full[!wr_bank] && !bank_have_phase[!wr_bank] && desc_line == bank_line_index[!wr_bank]) begin
     bank_phase[!wr_bank]      <= desc_phase;
     bank_burst_good[!wr_bank] <= desc_good;
     bank_vswitch[!wr_bank]    <= desc_vswitch;
     bank_have_phase[!wr_bank] <= 1'b1;
    end else begin
     protocol_error <= 1'b1;
    end
   end

   // --- Stream side (reads rd_bank) ---
   if (tick) begin
    read_valid <= read_issue;
    if (read_issue) begin
     read_pixel_q <= read_pixel;
     read_pixel   <= read_pixel + 11'd1;
     if (read_pixel == DRAIN_PIXEL) pstate <= P_DRAIN;
    end
   end

   case (pstate)
    P_IDLE: begin
     if (bank_full[rd_bank] && bank_have_phase[rd_bank]) begin
      x               <= 24'sd636751;
      y               <= 24'sd0;
      iteration       <= 4'd0;
      negative        <= (rd_phase_iq > 16'sd16384) || (rd_phase_iq < -16'sd16384);
      if (rd_phase_iq > 16'sd16384)       z <= 17'(rd_phase_iq) - 17'sd32768;
      else if (rd_phase_iq < -16'sd16384) z <= 17'(rd_phase_iq) + 17'sd32768;
      else                                z <= 17'(rd_phase_iq);
      pstate          <= P_ROTATE;
     end
    end
    P_ROTATE: begin
     if (z >= 17'sd0) begin x <= x - (y >>> iteration); y <= y + (x >>> iteration); z <= z - angle(iteration); end
     else             begin x <= x + (y >>> iteration); y <= y - (x >>> iteration); z <= z + angle(iteration); end
     iteration <= iteration + 4'd1;
     if (iteration == 4'd15) pstate <= P_START;
    end
    P_START: begin
     sine       <= osc(y, negative);
     cosine     <= osc(x, negative);
     read_pixel <= 11'd0;
     pstate     <= P_STREAM;
    end
    P_STREAM, P_DRAIN: begin
     if (out_valid && out_ready && out_pixel == LAST_PIXEL) begin
      bank_full[rd_bank]       <= 1'b0;
      bank_have_phase[rd_bank] <= 1'b0;
      rd_bank                  <= !rd_bank;
      pstate                   <= P_IDLE;
     end
    end
    default: pstate <= P_IDLE;
   endcase
  end
 end

 assign drain_idle     = (pstate == P_IDLE) && (bank_full == 2'b00) && !cap_active && d_filter && !read_valid && !out_valid && !in_valid && !desc_valid;
 assign status_observe = {1'b0, cap_active, bank_have_phase[rd_bank], in_ready, out_valid, pstate};
endmodule
