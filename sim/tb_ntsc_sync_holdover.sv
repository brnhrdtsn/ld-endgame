`timescale 1ns/1ps
module tb_ntsc_sync_holdover;
 logic clk=0; always #5 clk=~clk;
 logic reset=1,in_strobe=0,in_good=1;
 logic signed [23:0] in_sample=0;
 logic [63:0] in_index=0;
 logic pulse_valid,line_locked,field_valid,field_parity,parity_known;
 logic [1:0] pulse_kind,missed_lines;
 logic [63:0] pulse_start,pulse_end,field_start;
 wire hold_crossing,pulse_estimated;
 ntsc_sync #(.SHORT_GAP_SAMPLES(512)) dut(.*);
 integer pulses=0,fields=0;
 always @(negedge clk) begin
  if(pulse_valid) pulses++;
  if(field_valid) fields++;
 end
 task automatic sample(input bit good,input integer value);
  @(negedge clk); in_strobe=1;in_good=good;in_sample=24'(value);
  @(posedge clk); #1; in_index++;
 endtask
 task automatic flat(input integer count,input bit good=1);
  repeat(count) sample(good,0);
 endtask
 task automatic pulse(input integer width=188);
  repeat(width) sample(1,-163840);
  sample(1,0);
 endtask
 task automatic fresh(input logic [63:0] base=0);
  @(negedge clk);reset=1;in_strobe=0;
  @(negedge clk);reset=0;in_index=base;
  flat(20);
  repeat(4) begin pulse();flat(2353);end
  if(!line_locked) $fatal(1,"acquisition failed");
 endtask
 task automatic send_h_lines(input integer n_lines, input integer final_blank=2353);
  for (int l = 0; l < n_lines; l++) begin
   pulse(188);
   flat((l == n_lines - 1) ? final_blank : 2354);
  end
 endtask
 task automatic send_clean_vtrain(output logic [63:0] f0);
  f0 = in_index;
  for (int j = 0; j < 18; j++) begin
   if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
   else                  begin pulse(85);   flat(1185); end
  end
 endtask
 integer saved;
 initial begin
  fresh();
  saved=pulses;flat(307,0);
  if(!line_locked || pulses!=saved || field_valid) $fatal(1,"short gap lost lock/generated pulse");
  // Idle clocks must not spend the sample-count budget.
  @(negedge clk);in_strobe=0;
  repeat(600) @(negedge clk);
  if(!line_locked) $fatal(1,"idle clocks consumed holdover");
  // Next genuine H edge is one nominal line after the previous H.
  // fresh ended at a next-line boundary: delay here produces a nonstandard
  // interval, which must reject lock rather than trusting a stale prediction.
  flat(1);pulse();
  if(line_locked) $fatal(1,"bad H spacing retained lock");

  fresh();pulse();flat(300);flat(307,0);flat(1746);pulse();
  if(!line_locked || missed_lines!=0) $fatal(1,"valid H after gap failed");
  fresh();pulse();flat(2200);flat(307,0);flat(2388);pulse();
  if(!line_locked || missed_lines!=1) $fatal(1,"missed H was not reported");
  fresh();flat(512,0);
  if(!line_locked) $fatal(1,"inclusive budget failed");
  flat(1,0);
  if(line_locked) $fatal(1,"long gap retained lock");
  fresh();in_index+=9;sample(0,0);
  if(line_locked) $fatal(1,"index gap retained lock");
  fresh();in_index+=9;sample(1,0);
  if(line_locked) $fatal(1,"good index gap retained lock");
  fresh(64'hffffffffffffffff-64'd10188);flat(1);flat(1);
  if(line_locked) $fatal(1,"index wrap retained lock");
  fresh();saved=pulses;
  repeat(80) sample(1,-163840);
  flat(1,0);repeat(107) sample(1,-163840);flat(1);
  @(negedge clk);
  if(pulses!=saved) $fatal(1,"pulse spanning invalid support accepted");
  fresh();pulse(90);flat(1,0);
  if(line_locked || dut.position!=0) $fatal(1,"vertical candidate survived gap");
  fresh();flat(11001);
  if(line_locked) $fatal(1,"missing-sync timeout failed");
  fresh();repeat(6000) begin sample(0,0);sample(1,0);end
  if(line_locked) $fatal(1,"repeated short gaps bypassed timeout");
  if(fields!=0) $fatal(1,"unexpected field synthesized");

  // Fix #3: Locked-field vertical blanking laser-rot speck recovery (Black #1, #2/#3, #4).
  // Acquire 2 full clean NTSC fields (262.5 lines = 667333 samples/field -> parity_known=1).
  begin : fix3_vsync_specks
   logic [63:0] exp_start;
   // Cold-acquire line lock + field 0 (par=0) + field 1 (par=1) -> line_locked=1, parity_known=1
   fresh(64'd1000);
   send_h_lines(253, 2353);
   send_clean_vtrain(exp_start);
   if (fields != 1 || !parity_known || field_parity !== 1'b0) $fatal(1, "Fix3 setup field0 failed");
   send_h_lines(254, 1082); // +262.5 lines -> half_phase -> par=1
   send_clean_vtrain(exp_start);
   if (fields != 2 || !parity_known || field_parity !== 1'b1) $fatal(1, "Fix3 setup field1 failed");

   // Case A (Black #1): 440-sample in_good=0 blackout erases EQ #0 (first_eq), then EQ #1..5 + 6 broad + 6 post-EQ clean!
   send_h_lines(253, 2253);
   exp_start = in_index + 64'd100; // true EQ #0 start (erased by 440-sample blackout)
   flat(440, 0);
   flat(1271 - 440 + 100); // land at EQ #1 start = exp_start + 1271
   for (int j = 1; j < 18; j++) begin
    if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
    else                  begin pulse(85);   flat(1185); end
   end
   if (fields != 3 || !parity_known || field_parity !== 1'b0 || field_start !== exp_start)
    $fatal(1, "Fix3 Case A (missed first_eq) failed: fields=%0d par=%0d start=%0d exp=%0d", fields, field_parity, field_start, exp_start);

   // Case B (Black #2/#3): 450-sample in_good=0 blackout erases EQ #3 (pos=3) inside locked vertical train!
   send_h_lines(254, 1082);
   exp_start = in_index;
   for (int j = 0; j < 18; j++) begin
    if (j == 3) begin flat(450, 0); flat(1271 - 450); end
    else if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
    else                       begin pulse(85);   flat(1185); end
   end
   if (fields != 4 || !parity_known || field_parity !== 1'b1 || field_start !== exp_start)
    $fatal(1, "Fix3 Case B (erased EQ #3) failed: fields=%0d par=%0d start=%0d exp=%0d", fields, field_parity, field_start, exp_start);

   // Case C (Black #4): 503-sample in_good=0 blackout at pos=16 (where h_over_11000==1!) between post-EQ #15 and #16!
   send_h_lines(253, 2353);
   exp_start = in_index;
   for (int j = 0; j < 18; j++) begin
    if (j == 15) begin pulse(85); flat(42); flat(503, 0); flat(1185 - 42 - 503); end
    else if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
    else                       begin pulse(85);   flat(1185); end
   end
   if (fields != 5 || !parity_known || field_parity !== 1'b0 || field_start !== exp_start)
    $fatal(1, "Fix3 Case C (pos=16 blackout) failed: fields=%0d par=%0d start=%0d exp=%0d", fields, field_parity, field_start, exp_start);

   // Case D: Mid-line 4.5 us (180-sample) RF dropout inside active video (line ~60, hd=1480 < 2422).
   // Must be ignored (0 bogus pulses, line_locked stays 1, real HSYNC at hd=2542 locks with missed_lines=0).
   send_h_lines(60, 1480 - 189);
   in_strobe = 0; @(negedge clk); saved = pulses;
   pulse(180); // spurious mid-line H-width dropout at hd=1480
   in_strobe = 0; @(negedge clk);
   if (!line_locked || pulses != saved)
    $fatal(1, "Case D mid-line dropout broke line_locked or emitted pulse! locked=%0d pulses=%0d/%0d", line_locked, pulses, saved);
   flat(2542 - 1480 - 181); // land on genuine HSYNC at hd=2542
   pulse(188);
   in_strobe = 0; @(negedge clk);
   if (!line_locked || pulses != saved + 1 || missed_lines != 0)
    $fatal(1, "Case D genuine HSYNC after mid-line dropout failed! locked=%0d pulses=%0d/%0d missed=%0d", line_locked, pulses, saved + 1, missed_lines);

   // Case E: Genuine sudden phase shift (-1000 samples) during active video MUST still unlock on line 2!
   flat(1542 - 189); // pulse 1 at hd=1542 (ignored once by h_midline_noise)
   pulse(188);
   flat(2353);       // pulse 2 at hd=1542+2542=4084 (>= 2422, multiple==0 -> MUST unlock!)
   pulse(188);
   in_strobe = 0; @(negedge clk);
   if (line_locked)
    $fatal(1, "Case E genuine phase shift failed to unlock!");
   // Case F (R-4 & R-5): Reset clears have_period/trusted_period/previous_estimated + dropped post-EQ pulse 16 & 17 bridged!
   @(negedge clk); reset = 1'b1; in_strobe = 1'b0;
   @(posedge clk); #1;
   if (dut.have_period !== 1'b0 || dut.trusted_period !== 12'd2542 || dut.previous_estimated !== 1'b0)
    $fatal(1, "FAIL R-5: reset did not clear have_period=%b trusted_period=%0d prev_est=%b",
           dut.have_period, dut.trusted_period, dut.previous_estimated);
   fresh(64'd500000);
   send_h_lines(253, 2353);
   send_clean_vtrain(exp_start);
   if (!parity_known || field_parity !== 1'b0) $fatal(1, "R-4 setup field0 failed");
   send_h_lines(254, 1082);
   send_clean_vtrain(exp_start);
   if (!parity_known || field_parity !== 1'b1) $fatal(1, "R-4 setup field1 failed");
   saved = fields;
   send_h_lines(253, 2353);
   exp_start = in_index;
   for (int j = 0; j < 18; j++) begin
    if (j == 16) begin flat(1270); end // drop post-EQ pulse 16 cleanly!
    else if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
    else                       begin pulse(85);   flat(1185); end
   end
   if (fields != saved + 1 || !parity_known || field_parity !== 1'b0 || field_start !== exp_start)
    $fatal(1, "FAIL R-4: dropped post-EQ pulse 16 broke VSYNC lock (fields=%0d/%0d)", fields, saved + 1);
   saved = fields;
   send_h_lines(254, 1082);
   exp_start = in_index;
   for (int j = 0; j < 18; j++) begin
    if (j == 17) begin flat(2541); end // Field 1 (par=1): drop final post-EQ #17 -> 1.5H (3812) to first post-VBI HSYNC!
    else if (j >= 6 && j < 12) begin pulse(1074); flat(196); end
    else                       begin pulse(85);   flat(1185); end
   end
   pulse(188); flat(10); // First post-VBI HSYNC lands at 1.5H after post-EQ #16 -> triggers v_bridged_last_eq!
   if (fields != saved + 1 || !parity_known || field_parity !== 1'b1 || field_start !== exp_start)
    $fatal(1, "FAIL R-4: dropped post-EQ pulse 17 (par=1) broke VSYNC lock (fields=%0d/%0d)", fields, saved + 1);
   $display("PASS: R-4 dropped post-EQ pulse 16 & 17 bridged + R-5 reset cleared period state");

   $display("PASS: Case D mid-line HSYNC noise rejection + Case E genuine phase-shift unlock");
  end
  $display("PASS: bounded sync holdover, recovery, budget, idle, discontinuity, pulse/field rejection, timeout, and Fix #3 VSYNC specks");
  $finish;
 end
 initial begin #80000000;$fatal(1,"timeout");end
endmodule
