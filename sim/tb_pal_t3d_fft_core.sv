`timescale 1ns/1ps
// Bit-exact self-checking testbench for pal_t3d_fft_core (pal_fft16_r4 + pal_t3d_xfft + 3D/2D core).
// Verifies 0-LSB bit-exact match across all 4 Python golden vectors (3D even, 3D odd, 3D thr=0.6,
// 2D odd fallback) AND verifies overlapped X-FFT preload mode (measuring exact cycles/tile!).
module tb_pal_t3d_fft_core;
 logic               clk = 1'b0;
 always #2.083 clk = ~clk; // 240 MHz

 logic               reset = 1'b1;
 logic               start = 1'b0;
 logic               out_odd = 1'b0;
 logic               mode_2d = 1'b0;
 logic [10:0]        t_sq_q10 = 11'd164;
 wire                ready, xbuf_free;
 logic               preload_start = 1'b0, preload_odd = 1'b0, preload_mode_2d = 1'b0;

 wire                in_rd_en, in_rd_half;
 wire  [2:0]         in_rd_z;
 wire  [3:0]         in_rd_y;
 logic [95:0]        in_rd_data;

 wire                out_valid, done;
 wire  [3:0]         out_y;
 wire  signed [13:0] out_px [0:15];

 // External tile RAM model (1-cycle synchronous read latency matching M20K)
 logic [11:0] tile_in_mem [0:1][0:2047];
 logic        active_ram_sel = 1'b0;
 always_ff @(posedge clk) begin
  if (in_rd_en) begin
   int base;
   base = (int'(in_rd_z) * 256) + (int'(in_rd_y) * 16) + (in_rd_half ? 8 : 0);
   for (int k = 0; k < 8; k++) begin
    in_rd_data[12*k +: 12] <= tile_in_mem[active_ram_sel][base + k];
   end
  end
 end

 pal_t3d_fft_core dut (
  .clk, .reset,
  .start, .out_odd, .mode_2d, .t_sq_q10, .ready,
  .xbuf_free, .preload_start, .preload_odd, .preload_mode_2d,
  .in_rd_en, .in_rd_z, .in_rd_y, .in_rd_half, .in_rd_data,
  .out_valid, .out_y, .out_px, .done
 );

 logic [13:0] exp_mem [0:255];
 logic signed [13:0] got_mem [0:15][0:15];
 int got_rows;

 always_ff @(posedge clk) begin
  if (out_valid) begin
   for (int x = 0; x < 16; x++) got_mem[out_y][x] <= out_px[x];
   got_rows <= got_rows + 1;
  end
 end

 task automatic run_case(
  input string name,
  input string in_path,
  input string exp_path,
  input logic  c_odd,
  input logic  c_m2d,
  input logic [10:0] c_tsq
 );
  int cyc, errs, max_err;
  $readmemh(in_path, tile_in_mem[0]);
  $readmemh(exp_path, exp_mem);
  active_ram_sel = 1'b0;
  got_rows = 0;
  @(posedge clk);
  while (!ready) @(posedge clk);
  start    <= 1'b1;
  out_odd  <= c_odd;
  mode_2d  <= c_m2d;
  t_sq_q10 <= c_tsq;
  @(posedge clk);
  start    <= 1'b0;
  cyc = 0;
  while (!done && cyc < 5000) begin
   @(posedge clk);
   cyc++;
  end
  if (!done) $fatal(1, "TIMEOUT on %s after %0d cyc: bstate=%0d xf_w=%0d y_iss=%0d y_done=%0d zf=%0d fl_w=%0d yi_d=%0d xi_o=%0d u0=%0d u1=%0d",
                    name, cyc, dut.bstate, dut.xf_written_cnt, dut.yfft_issued_cnt, dut.yfft_done_cnt,
                    dut.zf_cnt, dut.fl_written_cnt, dut.yi_done_cnt, dut.xi_out_cnt, dut.u0_act, dut.u1_act);
  @(posedge clk);
  if (got_rows != 16) $fatal(1, "%s: expected 16 output rows, got %0d", name, got_rows);
  errs = 0; max_err = 0;
  for (int y = 0; y < 16; y++) begin
   for (int x = 0; x < 16; x++) begin
    logic signed [13:0] ex;
    int d;
    ex = $signed(exp_mem[y * 16 + x]);
    d  = int'(got_mem[y][x]) - int'(ex);
    if (d < 0) d = -d;
    if (d != 0) begin
     if (errs < 8) $display("  MISMATCH %s (y=%0d, x=%0d): got=%0d exp=%0d", name, y, x, got_mem[y][x], ex);
     errs++;
     if (d > max_err) max_err = d;
    end
   end
  end
  $display("[PASS? %0s] %-16s | cycles=%0d | errs=%0d/256 | max_err=%0d LSB",
           (errs == 0) ? "OK" : "FAIL", name, cyc, errs, max_err);
  if (errs != 0) $fatal(1, "Bit-exact check FAILED on %s (%0d errs, max=%0d)", name, errs, max_err);
 endtask

 task automatic run_overlap_test();
  int cyc0, cyc1, errs, preloaded;
  logic [13:0] exp0 [0:255], exp1 [0:255];
  $readmemh("sim/vectors_pal_t3d/case0_3d_even_in.hex",  tile_in_mem[0]);
  $readmemh("sim/vectors_pal_t3d/case0_3d_even_exp.hex", exp0);
  $readmemh("sim/vectors_pal_t3d/case2_3d_t06_in.hex",   tile_in_mem[1]);
  $readmemh("sim/vectors_pal_t3d/case2_3d_t06_exp.hex",  exp1);
  active_ram_sel = 1'b0;
  got_rows = 0;
  preloaded = 0;
  @(posedge clk);
  while (!ready) @(posedge clk);
  start <= 1'b1; out_odd <= 1'b0; mode_2d <= 1'b0; t_sq_q10 <= 11'd164;
  @(posedge clk);
  start <= 1'b0;
  cyc0 = 0;
  while (!done && cyc0 < 5000) begin
   @(posedge clk);
   cyc0++;
   if (xbuf_free && !preloaded) begin
    active_ram_sel  <= 1'b1;
    preload_start   <= 1'b1;
    preload_odd     <= 1'b0;
    preload_mode_2d <= 1'b0;
    preloaded = 1;
   end else begin
    preload_start <= 1'b0;
   end
  end
  preload_start <= 1'b0;
  if (!done || !preloaded) $fatal(1, "Overlap tile 0 failed (done=%0d preloaded=%0d)", done, preloaded);
  // Check tile 0
  errs = 0;
  for (int y = 0; y < 16; y++)
   for (int x = 0; x < 16; x++)
    if (got_mem[y][x] !== $signed(exp0[y * 16 + x])) errs++;
  if (errs != 0) $fatal(1, "Overlap tile 0 bit-exact FAILED (%0d errs)", errs);

  // Immediately launch preloaded tile 1!
  got_rows = 0;
  @(posedge clk);
  start <= 1'b1; out_odd <= 1'b0; mode_2d <= 1'b0; t_sq_q10 <= 11'd369;
  @(posedge clk);
  start <= 1'b0;
  cyc1 = 0;
  while (!done && cyc1 < 5000) begin
   @(posedge clk);
   cyc1++;
  end
  if (!done) $fatal(1, "Overlap tile 1 TIMEOUT");
  @(posedge clk);
  errs = 0;
  for (int y = 0; y < 16; y++)
   for (int x = 0; x < 16; x++)
    if (got_mem[y][x] !== $signed(exp1[y * 16 + x])) errs++;
  $display("[PASS? %0s] overlap_preload  | tile0=%0d cyc, preloaded_tile1=%0d cyc (%.2f ms/field @240MHz) | errs=%0d/256",
           (errs == 0) ? "OK" : "FAIL", cyc0, cyc1, (4440.0 * cyc1) / 240000.0, errs);
  if (errs != 0) $fatal(1, "Overlap tile 1 bit-exact FAILED (%0d errs)", errs);
 endtask

 initial begin
  repeat (6) @(posedge clk);
  reset <= 1'b0;
  repeat (4) @(posedge clk);

  run_case("case0_3d_even", "sim/vectors_pal_t3d/case0_3d_even_in.hex", "sim/vectors_pal_t3d/case0_3d_even_exp.hex", 1'b0, 1'b0, 11'd164);
  run_case("case1_3d_odd",  "sim/vectors_pal_t3d/case1_3d_odd_in.hex",  "sim/vectors_pal_t3d/case1_3d_odd_exp.hex",  1'b1, 1'b0, 11'd164);
  run_case("case2_3d_t06",  "sim/vectors_pal_t3d/case2_3d_t06_in.hex",  "sim/vectors_pal_t3d/case2_3d_t06_exp.hex",  1'b0, 1'b0, 11'd369);
  run_case("case3_2d_odd",  "sim/vectors_pal_t3d/case3_2d_odd_in.hex",  "sim/vectors_pal_t3d/case3_2d_odd_exp.hex",  1'b1, 1'b1, 11'd164);
  run_overlap_test();

  $display("ALL pal_t3d_fft_core TESTS PASSED 0-LSB BIT-EXACT!");
  $finish;
 end
endmodule
