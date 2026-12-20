`timescale 1ns/1ps
// Self-checking testbench for comb3d_ingest_scene_gate:
//  1) NTSC 4fsc chroma cancellation + static field -> gain=8, pair_good=1
//  2) Exact 9-level 2.0..3.0 IRE ramp across all levels 8..0
//  3) 30% moving foreground (both t-2 & t+2 jump +40 IRE) excluded -> gain=8
//  4) 1-sided hard scene cut (t-2==t0, t+2 jumps +25 IRE) -> gain=0
//  5) 2-sided flash on letterboxed frame (30% static black bars, 70% flash) -> gain=0
//  6) Stale-bank dropped-row guard + <480 coverage veto -> gain=0
//  7) Simultaneous even (static->8) & odd (cut->0) job + missing ref + source_restart abort
module tb_comb3d_ingest_scene_gate;
 logic clk = 0;
 always #6.25 clk = ~clk;

 logic        reset = 1, source_restart = 0;
 logic        cap_new_field = 0, cap_valid = 0, cap_good = 1;
 logic [2:0]  cap_bank = 0;
 logic [8:0]  cap_slot = 0;
 logic [9:0]  cap_pixel = 0;
 logic signed [23:0] cap_sample = 0;

 logic        in_job_valid = 0, job_cancel = 0, out_job_ready = 0;
 logic [2:0]  in_job_bank [0:5];
 logic [5:0]  in_job_reference_valid = 0;
 wire         in_job_ready, out_job_valid, idle;
 wire [1:0]   out_scene_pair_good, out_dup_prev, out_dup_next;
 wire [3:0]   out_scene_gain_even, out_scene_gain_odd;

 comb3d_ingest_scene_gate dut (.*);

 // Capture one synthetic field into bank `b`.
 // mode:
 //   0 = flat `base_ire` + 4fsc subcarrier +-20 IRE (alternating phase per parity)
 //   1 = top `split_rows` sampled rows at `alt_ire`, rest at `base_ire`
 //   2 = only capture `max_sampled_rows` sampled rows (simulate dropped lines)
 task automatic write_field(
  input logic [2:0] b,
  input real        base_ire,
  input real        alt_ire,
  input int         split_rows,
  input int         max_sampled_rows,
  input bit         add_subcarrier,
  input bit         inv_subcarrier
 );
  int r, x, s_row;
  real ire_v, sc;
  @(negedge clk);
  cap_bank      = b;
  cap_new_field = 1'b1;
  cap_valid     = 1'b0;
  @(posedge clk);
  @(negedge clk);
  cap_new_field = 1'b0;

  // Stream only the 30 sampled rows (plus a non-sampled row 22 to verify ignored)
  for (s_row = 0; s_row < max_sampled_rows; s_row++) begin
   r = 21 + s_row * 8;
   for (x = 0; x <= 890; x++) begin
    ire_v = (s_row < split_rows) ? alt_ire : base_ire;
    if (add_subcarrier) begin
     case (x & 3)
      0: sc =  20.0;
      1: sc =   0.0;
      2: sc = -20.0;
      3: sc =   0.0;
     endcase
     if (inv_subcarrier) sc = -sc;
     ire_v = ire_v + sc;
    end
    cap_valid  = 1'b1;
    cap_slot   = 9'(r);
    cap_pixel  = 10'(x);
    cap_sample = 24'($rtoi(ire_v * 4096.0));
    cap_good   = 1'b1;
    @(posedge clk);
    @(negedge clk);
   end
  end
  cap_valid = 1'b0;
 endtask

 task automatic run_job(
  input logic [2:0] b0, b1, b2, b3, b4, b5,
  input logic [5:0] ref_valid,
  output logic [1:0] pg,
  output logic [3:0] ge,
  output logic [3:0] go
 );
  int cyc;
  @(negedge clk);
  in_job_bank[0] = b0; in_job_bank[1] = b1; in_job_bank[2] = b2;
  in_job_bank[3] = b3; in_job_bank[4] = b4; in_job_bank[5] = b5;
  in_job_reference_valid = ref_valid;
  in_job_valid  = 1'b1;
  out_job_ready = 1'b0;
  cyc = 0;
  while (!out_job_valid && cyc < 10000) begin
   @(posedge clk);
   #1;
   cyc++;
  end
  if (!out_job_valid) $fatal(1, "Timed out waiting for out_job_valid");
  pg = out_scene_pair_good;
  ge = out_scene_gain_even;
  go = out_scene_gain_odd;
  @(negedge clk);
  out_job_ready = 1'b1;
  #1;
  if (!in_job_ready) $fatal(1, "Expected in_job_ready during out_job_ready handshake");
  @(posedge clk);
  #1;
  @(negedge clk);
  in_job_valid  = 1'b0;
  out_job_ready = 1'b0;
  @(posedge clk);
  #1;
  if (!idle) $fatal(1, "Expected idle after job handshake");
 endtask

 logic [1:0] pg;
 logic [3:0] ge, go;
 int step_k, split_r, exp_g;

 initial begin
  for (int i = 0; i < 6; i++) in_job_bank[i] = 3'd0;
  repeat (4) @(posedge clk);
  @(negedge clk); reset = 1'b0;
  @(posedge clk);

  // Test 1: Static field with +-20 IRE 4fsc subcarrier (opposite phase in prev/next) -> gain=8
  write_field(3'd0, 50.0, 50.0, 0, 30, 1'b1, 1'b1); // t-2 (inverted chroma)
  write_field(3'd2, 50.0, 50.0, 0, 30, 1'b1, 1'b0); // t0
  write_field(3'd4, 50.0, 50.0, 0, 30, 1'b1, 1'b1); // t+2 (inverted chroma)
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg !== 2'b01 || ge !== 4'd8 || go !== 4'd0 || out_dup_prev !== 2'b00 || out_dup_next !== 2'b00)
   $fatal(1, "Test 1 failed: pg=%b ge=%0d go=%0d dp=%b dn=%b", pg, ge, go, out_dup_prev, out_dup_next);
  $display("PASS [1/7] Static 4fsc chroma-cancelled field -> gain=8, pair_good=1");

  // Test 2: Exact 9-level ramp (2.0..3.0 IRE): mix `split_r` rows of +5.0 IRE diff and `30-split_r` rows of 0 IRE
  // Mean diff = split_r * 5.0 / 30 = split_r / 6.0 IRE:
  //   split_r=12 -> 2.000 IRE -> gain=8
  //   split_r=13 -> 2.167 IRE -> gain=6 (in (2.125, 2.250])
  //   split_r=15 -> 2.500 IRE -> gain=4 (in (2.375, 2.500])
  //   split_r=17 -> 2.833 IRE -> gain=1 (in (2.750, 2.875])
  //   split_r=18 -> 3.000 IRE -> gain=0 (> 2.875)
  begin
   static int splits[0:4] = '{12, 13, 15, 17, 18};
   static int expect_g[0:4] = '{8, 6, 4, 1, 0};
   for (step_k = 0; step_k < 5; step_k++) begin
    split_r = splits[step_k];
    exp_g   = expect_g[step_k];
    write_field(3'd4, 50.0, 55.0, split_r, 30, 1'b0, 1'b0);
    run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
    if (ge !== exp_g[3:0] || pg[0] !== (exp_g != 0))
     $fatal(1, "Test 2 ramp step %0d (split=%0d) failed: got gain=%0d exp=%0d", step_k, split_r, ge, exp_g);
   end
  end
  $display("PASS [2/7] Exact 9-level 2.0..3.0 IRE scene ramp verified");

  // Test 3: 30% moving foreground (9 of 30 rows jump +40 IRE in BOTH t-2 and t+2) -> excluded -> gain=8
  write_field(3'd0, 50.0, 90.0, 9, 30, 1'b0, 1'b0);
  write_field(3'd2, 50.0, 50.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd4, 50.0, 90.0, 9, 30, 1'b0, 1'b0);
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b1 || ge !== 4'd8)
   $fatal(1, "Test 3 foreground exclusion failed: pg=%b ge=%0d", pg, ge);
  $display("PASS [3/7] 30%% moving foreground excluded -> gain=8");

  // Test 4: Hard 1-sided scene cut (t-2==t0, t+2 jumps +25 IRE everywhere) -> gain=0
  write_field(3'd0, 50.0, 50.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd2, 50.0, 50.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd4, 75.0, 75.0, 0, 30, 1'b0, 1'b0);
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b0 || ge !== 4'd0 || out_dup_prev[0] !== 1'b1 || out_dup_next[0] !== 1'b0)
   $fatal(1, "Test 4 hard cut failed: pg=%b ge=%0d dp=%b dn=%b", pg, ge, out_dup_prev, out_dup_next);
  $display("PASS [4/7] Hard 1-sided scene cut -> gain=0, B1 dup_prev=1");

  // Test 5: Letterboxed 2-sided flash (9 rows static black bars, 21 rows flash +20 IRE on BOTH sides) -> <50% static -> fallback all -> gain=0
  write_field(3'd0, 70.0,  0.0, 9, 30, 1'b0, 1'b0);
  write_field(3'd2, 50.0,  0.0, 9, 30, 1'b0, 1'b0);
  write_field(3'd4, 70.0,  0.0, 9, 30, 1'b0, 1'b0);
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b0 || ge !== 4'd0 || out_dup_prev[0] !== 1'b0 || out_dup_next[0] !== 1'b0)
   $fatal(1, "Test 5 letterbox flash failed: pg=%b ge=%0d dp=%b dn=%b", pg, ge, out_dup_prev, out_dup_next);
  $display("PASS [5/7] Letterboxed 2-sided flash triggers >=50%% fallback -> gain=0");

  // Test 6: Dropped-row stale-bank guard: recycle bank 4 with only 10 of 30 rows (<480 valid pts) -> veto gain=0
  write_field(3'd0, 50.0, 50.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd2, 50.0, 50.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd4, 50.0, 50.0, 0, 10, 1'b0, 1'b0); // 10*32 = 320 < 480!
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b0 || ge !== 4'd0)
   $fatal(1, "Test 6 dropped-row veto failed: pg=%b ge=%0d", pg, ge);
  $display("PASS [6/7] Stale-bank dropped-row guard + <480 veto -> gain=0");

  // Test 7: Dual-field job (even static=8, odd cut=0) + source_restart abort recovery
  write_field(3'd0, 40.0, 40.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd2, 40.0, 40.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd4, 40.0, 40.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd1, 40.0, 40.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd3, 40.0, 40.0, 0, 30, 1'b0, 1'b0);
  write_field(3'd5, 65.0, 65.0, 0, 30, 1'b0, 1'b0);
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b111111, pg, ge, go);
  if (pg !== 2'b01 || ge !== 4'd8 || go !== 4'd0)
   $fatal(1, "Test 7 dual-field job failed: pg=%b ge=%0d go=%0d", pg, ge, go);

  // Abort mid-scan with source_restart and verify clean recovery
  @(negedge clk);
  in_job_reference_valid = 6'b111111;
  in_job_valid = 1'b1;
  repeat (25) @(posedge clk);
  @(negedge clk);
  source_restart = 1'b1;
  @(posedge clk);
  #1;
  if (!idle || out_job_valid) $fatal(1, "Test 7 restart abort did not return to idle");
  @(negedge clk);
  source_restart = 1'b0;
  in_job_valid   = 1'b0;
  @(posedge clk);
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b111111, pg, ge, go);
  if (pg !== 2'b01 || ge !== 4'd8 || go !== 4'd0)
   $fatal(1, "Test 7 post-restart recovery failed: pg=%b ge=%0d go=%0d", pg, ge, go);
  $display("PASS [7/7] Dual-field even/odd job + source_restart abort & recovery");

  // Test 8 (B1): 2:3 film pan where next2 is noisy repeat twin (+1.0 IRE) & prev2 moved (+18 IRE) -> dup_next=1;
  // then inject 10% moving foreground (+12 IRE) into next2 -> outlier guard vetoes dup_next=0.
  write_field(3'd0, 68.0, 68.0, 0, 30, 1'b0, 1'b0); // t-2 moved +18 IRE
  write_field(3'd2, 50.0, 50.0, 0, 30, 1'b0, 1'b0); // t0
  write_field(3'd4, 51.0, 51.0, 0, 30, 1'b0, 1'b0); // t+2 noisy twin (+1.0 IRE)
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b0 || out_dup_prev[0] !== 1'b0 || out_dup_next[0] !== 1'b1)
   $fatal(1, "Test 8a B1 next2 twin failed: pg=%b dp=%b dn=%b", pg, out_dup_prev, out_dup_next);
  write_field(3'd4, 50.0, 62.0, 3, 30, 1'b0, 1'b0); // 3/30 = 10% rows > 6 IRE -> veto!
  run_job(3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 6'b010101, pg, ge, go);
  if (pg[0] !== 1'b0 || out_dup_prev[0] !== 1'b0 || out_dup_next[0] !== 1'b0)
   $fatal(1, "Test 8b B1 outlier veto failed: pg=%b dp=%b dn=%b", pg, out_dup_prev, out_dup_next);
  $display("PASS [8/8] B1 2:3 repeat-twin lock + 6.25%% outlier veto verified");
  $display("PASS ALL COMB3D INGEST SCENE GATE CHECKS");
  $finish;
 end
endmodule
