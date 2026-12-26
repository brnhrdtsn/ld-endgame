`timescale 1ns/1ps
// Self-checking testbench for vbi_philips_decoder + vbi_philips_csr:
//  1) Real IEC 60857 Manchester 24-bit words on lines 16-18 (slots 15-17) for both fields
//     with realistic 4*fsc timing (28.64 samples/bit), rise/fall edges, and FM noise
//  2) Atomic 80 MHz -> 100 MHz snapshot & 7-word readback over word-30 CSR (0x5642)
//  3) Blank lines, corrupt lines (>24 transitions), and 16-field stale timeout clearing
module tb_vbi_philips;
 logic bus_clk = 0, clk = 0;
 always #5.00 bus_clk = ~bus_clk; // 100 MHz
 always #6.25 clk = ~clk;         // 80 MHz

 logic bus_reset = 1, reset = 1;
 logic in_valid = 0, in_ready = 1, in_good = 1, in_known = 1, in_parity = 0;
 logic [8:0] in_slot = 0;
 logic [9:0] in_pixel = 0;
 logic signed [23:0] in_sample = 0;

 wire [23:0] f0_l16, f0_l17, f0_l18, f1_l16, f1_l17, f1_l18;
 wire [5:0]  valid_mask;
 wire [15:0] field_seq;

 vbi_philips_decoder u_dec (
  .clk, .reset, .in_valid, .in_ready, .in_good, .in_known, .in_parity,
  .in_slot, .in_pixel, .in_sample,
  .f0_l16, .f0_l17, .f0_l18, .f1_l16, .f1_l17, .f1_l18,
  .valid_mask, .field_seq
 );

 logic csr_read = 0, csr_write = 0;
 logic [31:0] csr_wdata = 0;
 logic [3:0]  csr_be = 4'hF;
 wire  [31:0] csr_rdata;

 logic [23:0] sim_deint_status;
 logic [15:0] sim_fallbacks = 16'd42;
 logic        sim_active = 1'b1, sim_ivtc = 1'b1, sim_locked = 1'b1, sim_film_req = 1'b1;
 wire         deint_clear;
 int          deint_clear_pulses = 0;

 assign sim_deint_status = {4'hD, sim_active, sim_ivtc, sim_locked, sim_film_req, sim_fallbacks};
 always_ff @(posedge clk) begin
  if (reset) begin
   sim_fallbacks      <= 16'd42;
   deint_clear_pulses <= 0;
  end else if (deint_clear) begin
   sim_fallbacks      <= 16'd0;
   deint_clear_pulses <= deint_clear_pulses + 1;
  end
 end

 logic [23:0] sim_cc_word = {6'd0, 1'b1, 17'h1ABCD};
 wire         cc_pop;
 int          cc_pop_pulses = 0;
 always_ff @(posedge clk) begin
  if (reset) cc_pop_pulses <= 0;
  else if (cc_pop) cc_pop_pulses <= cc_pop_pulses + 1;
 end

 vbi_philips_csr u_csr (
  .bus_clk, .bus_reset, .core_clk(clk), .core_reset(reset),
  .read(csr_read), .write(csr_write), .writedata(csr_wdata), .byteenable(csr_be),
  .readdata(csr_rdata),
  .f0_l16, .f0_l17, .f0_l18, .f1_l16, .f1_l17, .f1_l18,
  .valid_mask, .field_seq,
  .deint_status(sim_deint_status), .deint_clear(deint_clear),
  .cc_word(sim_cc_word), .cc_pop(cc_pop),
  .b5_slope_req(4'd9)
 );

 // Synthesize one 910-sample TBC line carrying a 24-bit Manchester VBI word (or blank/junk).
 // Each bit cell = 2.0 us @ 14.31818 MHz = 28.636 samples; transition at cell midpoint:
 //   bit=1 -> 0 in first half, 1 in second half (0->1 at midpoint)
 //   bit=0 -> 1 in first half, 0 in second half (1->0 at midpoint)
 task automatic send_vbi_line(
  input logic parity, input logic [8:0] slot,
  input bit has_vbi, input logic [23:0] word,
  input bit junk_extra_edges = 1'b0,
  input int noise_ire = 4
 );
  localparam real CELL = 28.63636;
  localparam real START_X = 152.0; // ~10.6 us after HSync
  for (int x = 0; x < 910; x++) begin
   real level_ire;
   int n;
   level_ire = 0.0;
   if (has_vbi) begin
    real rel = real'(x) - START_X;
    if (rel >= 0.0 && rel < 24.0 * CELL) begin
     int bi = int'($floor(rel / CELL));
     real frac = (rel - real'(bi) * CELL) / CELL;
     bit b = word[23 - bi];
     // First half = ~b, second half = b -> mid-cell edge is (0->1 for 1, 1->0 for 0)
     bit hi = (frac < 0.5) ? ~b : b;
     // Realistic 2-sample rise/fall transition slope
     if (frac >= 0.46 && frac <= 0.54) level_ire = 40.0;
     else level_ire = hi ? 85.0 : 0.0;
    end else if (junk_extra_edges && x >= 850 && x < 870) begin
     level_ire = 85.0;
    end
   end
   n = (($urandom % (2 * noise_ire + 1)) - noise_ire);
   in_valid  <= 1'b1;
   in_good   <= 1'b1;
   in_known  <= 1'b1;
   in_parity <= parity;
   in_slot   <= slot;
   in_pixel  <= x[9:0];
   in_sample <= 24'(int'(level_ire + real'(n)) * 4096);
   @(posedge clk);
  end
  in_valid <= 1'b0;
  @(posedge clk);
 endtask

 task automatic send_field_start_marker(input logic parity);
  in_valid  <= 1'b1;
  in_good   <= 1'b1;
  in_known  <= 1'b1;
  in_parity <= parity;
  in_slot   <= 9'd21;
  in_pixel  <= 10'd0;
  in_sample <= 24'sd0;
  @(posedge clk);
  in_valid  <= 1'b0;
  @(posedge clk);
 endtask

 task automatic csr_read_word(input logic snap, input logic [2:0] sel, output logic [23:0] val, input logic clr = 1'b0);
  int guard = 0;
  @(posedge bus_clk);
  csr_write <= 1'b1;
  csr_wdata <= {16'h5642, 11'd0, clr, snap, sel};
  @(posedge bus_clk);
  csr_write <= 1'b0;
  @(posedge bus_clk);
  while (csr_rdata[31:24] != 8'h56 && guard < 100) begin
   @(posedge bus_clk);
   guard++;
  end
  if (csr_rdata[31:24] !== 8'h56)
   $fatal(1, "VBI CSR timed out waiting for 0x56 ready: got %08x", csr_rdata);
  val = csr_rdata[23:0];
 endtask

 logic [23:0] r0, r1, r2, r3, r4, r5, rst, rdeint;

 initial begin
  repeat (6) @(posedge bus_clk);
  bus_reset <= 1'b0;
  reset <= 1'b0;
  repeat (6) @(posedge clk);

  // 1) Feed Field 0 & Field 1 real CLV codes from LightYearsAhead / text-vbi.json
  send_vbi_line(1'b0, 9'd15, 1'b1, 24'h8AE322, 1'b0, 8);
  send_vbi_line(1'b0, 9'd16, 1'b1, 24'hF0DD00, 1'b0, 8);
  send_vbi_line(1'b0, 9'd17, 1'b1, 24'hF0DD00, 1'b0, 8);
  send_field_start_marker(1'b0);

  send_vbi_line(1'b1, 9'd15, 1'b1, 24'h8DC000, 1'b0, 8);
  send_vbi_line(1'b1, 9'd16, 1'b1, 24'h87FFFF, 1'b0, 8);
  send_vbi_line(1'b1, 9'd17, 1'b1, 24'h801DDD, 1'b0, 8);
  send_field_start_marker(1'b1);

  // Atomic CSR snapshot + readback of all 7 words
  csr_read_word(1'b1, 3'd6, rst);
  csr_read_word(1'b0, 3'd0, r0);
  csr_read_word(1'b0, 3'd1, r1);
  csr_read_word(1'b0, 3'd2, r2);
  csr_read_word(1'b0, 3'd3, r3);
  csr_read_word(1'b0, 3'd4, r4);
  csr_read_word(1'b0, 3'd5, r5);
  if (r0 !== 24'h8AE322 || r1 !== 24'hF0DD00 || r2 !== 24'hF0DD00 ||
      r3 !== 24'h8DC000 || r4 !== 24'h87FFFF || r5 !== 24'h801DDD ||
      rst[21:16] !== 6'b111111 || rst[15:0] !== 16'd2)
   $fatal(1, "CLV VBI mismatch: f0=%06x/%06x/%06x f1=%06x/%06x/%06x st=%06x",
          r0, r1, r2, r3, r4, r5, rst);
  $display("PASS: Real CLV VBI 2-field decode + atomic CSR snapshot (%06x %06x %06x | %06x %06x %06x)",
           r0, r1, r2, r3, r4, r5);

  // 2) CAV frame + junk/extra-edge rejection + blank line clearing
  send_vbi_line(1'b0, 9'd15, 1'b0, 24'h000000);           // blank line -> valid[0]=0
  send_vbi_line(1'b0, 9'd16, 1'b1, 24'hF12345, 1'b0, 6);  // valid CAV frame 12345
  send_vbi_line(1'b0, 9'd17, 1'b1, 24'hF12345, 1'b1, 6);  // corrupt extra edge -> valid[2]=0
  send_field_start_marker(1'b0);

  csr_read_word(1'b1, 3'd6, rst);
  csr_read_word(1'b0, 3'd1, r1);
  if (r1 !== 24'hF12345 || rst[21:16] !== 6'b111010 || rst[15:0] !== 16'd3)
   $fatal(1, "CAV/reject mismatch: r1=%06x st=%06x", r1, rst);
  $display("PASS: CAV frame 12345 decoded, blank & corrupt lines rejected (mask=%06b)", rst[21:16]);

  // 3) 18 blank fields -> stale VBI clears cleanly
  for (int f = 0; f < 18; f++) send_field_start_marker(f[0]);
  csr_read_word(1'b1, 3'd6, rst);
  if (rst[21:16] !== 6'b000000)
   $fatal(1, "Stale VBI did not clear: mask=%06b", rst[21:16]);
  $display("PASS: 18 blank fields cleared stale VBI cleanly");

  // 4) sel=7 live deinterlacer status readback + atomic 1-cycle deint_clear pulse
  csr_read_word(1'b0, 3'd7, rdeint);
  if (rdeint !== {4'hD, 4'b1111, 16'd42} || deint_clear_pulses !== 0)
   $fatal(1, "sel=7 initial mismatch: got %06x pulses=%0d", rdeint, deint_clear_pulses);
  sim_ivtc <= 1'b0;
  sim_locked <= 1'b0;
  repeat (2) @(posedge clk);
  csr_read_word(1'b0, 3'd7, rdeint);
  if (rdeint !== {4'hD, 4'b1001, 16'd42})
   $fatal(1, "sel=7 live mode update mismatch: got %06x", rdeint);
  // Reset fallback counter via clr=1 (0x56420017) -> must clear in core_clk AND return 0
  csr_read_word(1'b0, 3'd7, rdeint, 1'b1);
  if (rdeint !== {4'hD, 4'b1001, 16'd0} || deint_clear_pulses !== 1)
   $fatal(1, "sel=7 clear mismatch: got %06x pulses=%0d", rdeint, deint_clear_pulses);
  // Confirm normal VBI sel=6 readback still works after sel=7 clear
  csr_read_word(1'b1, 3'd6, rst);
  if (rst[23:22] !== 2'b00 || deint_clear_pulses !== 1)
   $fatal(1, "sel=6 after sel=7 clear mismatch: got %06x pulses=%0d", rst, deint_clear_pulses);
  $display("PASS: sel=7 deinterlacer status + 1-cycle fallback counter clear verified");

  // 5) sel=21 (cmd 0x45) b5_slope readback + warm bus_reset toggle stability (Stage C #4 & #6)
  begin
   logic [23:0] r21, rcc;
   int guard = 0;
   @(posedge bus_clk); csr_write <= 1'b1; csr_wdata <= 32'h56420045;
   @(posedge bus_clk); csr_write <= 1'b0;
   @(posedge bus_clk);
   while (csr_rdata[31:24] != 8'h56 && guard < 100) begin @(posedge bus_clk); guard++; end
   r21 = csr_rdata[23:0];
   if (r21 !== 24'h600009)
    $fatal(1, "sel=21 b5_slope readback mismatch: got %06x expected 600009", r21);
   // Perform one CC pop (sel=17 + snap=1 -> cmd 0x49) and ensure req_tog_bus == 1 before warm bus_reset
   if (u_csr.req_tog_bus == 1'b0) begin
    guard = 0;
    @(posedge bus_clk); csr_write <= 1'b1; csr_wdata <= 32'h56420049;
    @(posedge bus_clk); csr_write <= 1'b0;
    @(posedge bus_clk);
    while (csr_rdata[31:24] != 8'h56 && guard < 100) begin @(posedge bus_clk); guard++; end
   end
   if (u_csr.req_tog_bus !== 1'b1)
    $fatal(1, "Expected req_tog_bus == 1 before warm bus_reset check");
   begin
    int pops_before;
    pops_before = cc_pop_pulses;
    // Pulse warm bus_reset while core_reset == 0
    @(posedge bus_clk); bus_reset <= 1'b1;
    repeat (4) @(posedge bus_clk);
    bus_reset <= 1'b0;
    repeat (20) @(posedge clk);
    if (cc_pop_pulses !== pops_before || csr_rdata[31:24] !== 8'h56)
     $fatal(1, "Warm bus_reset caused spurious cc_pop (%0d -> %0d) or busy lockup (%08x)",
            pops_before, cc_pop_pulses, csr_rdata);
   end
   // Subsequent CSR read still works after warm bus_reset
   csr_read_word(1'b0, 3'd7, rcc);
   if (rcc[23:20] !== 4'hD)
    $fatal(1, "Post-warm-reset sel=7 mismatch: %06x", rcc);
   $display("PASS: sel=21 b5_slope readback (0x600009) + warm bus_reset toggle stability");
  end

  $display("PASS ALL PHILIPS VBI DECODER + CSR CHECKS");
  $finish;
 end
endmodule
