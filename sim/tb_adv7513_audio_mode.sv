`timescale 1ns/1ps
// Self-checking testbench for audio_mode_csr (0x414D) + adv7513_control runtime
// switching between 44.1 kHz LPCM, 48 kHz IEC 61937 Non-PCM (AC-3 5.1),
// 44.1 kHz IEC 61937 Non-PCM (DTS-LD 5.1), and 48 kHz LPCM without video blanking.
module tb_adv7513_audio_mode;
 reg bus_clk = 0, ctrl_clk = 0;
 reg bus_reset = 1, ctrl_reset = 1;
 always #5 bus_clk = ~bus_clk;    // 100 MHz HPS bus
 always #10 ctrl_clk = ~ctrl_clk; // 50 MHz ADV7513 I2C control

 reg csr_read = 0, csr_write = 0;
 reg [31:0] csr_wdata = 0;
 reg [3:0] csr_be = 4'hF;
 wire [31:0] csr_rdata;
 wire [1:0] mode_ctrl, mode_applied;
 wire mode_busy, audio_clk_48k;
 reg wide_req = 0;
 wire wide_app;

 audio_mode_csr csr(
  .bus_clk, .bus_reset, .ctrl_clk, .ctrl_reset,
  .read(csr_read), .write(csr_write),
  .writedata(csr_wdata), .byteenable(csr_be), .readdata(csr_rdata),
  .mode_ctrl, .mode_applied, .mode_busy
 );

 tri1 scl, sda;
 wire irq_n, scl_low, sda_low, busy, done, start, read_cmd, ready, fault;
 wire [6:0] address;
 wire [7:0] reg_address, write_data, read_data;
 wire [1:0] bus_error;
 wire [3:0] fault_code;
 assign scl = scl_low ? 1'b0 : 1'bz;
 assign sda = sda_low ? 1'b0 : 1'bz;

 i2c_register_master #(.QUARTER(4), .TIMEOUT_CYCLES(2000)) bus(
  .clk(ctrl_clk), .reset(ctrl_reset), .start, .read_cmd, .address,
  .reg_address, .write_data, .scl_in(scl), .sda_in(sda),
  .scl_low, .sda_low, .busy, .done, .error(bus_error), .read_data,
  .recovery_failed(), .recovery_attempted(), .bus_levels()
 );

 adv7513_control #(
  .POLL_CYCLES(100), .RETRY_CYCLES(200), .EDID_POLLS(4),
  .AUDIO_ENABLE(1), .AUDIO_RATE_HZ(44100), .REQUIRE_MONITOR_SENSE(0)
 ) dut(
  .clk(ctrl_clk), .reset(ctrl_reset), .irq_n,
  .start, .read_cmd, .address, .reg_address, .write_data,
  .done, .bus_error, .read_data, .ready, .fault, .fault_code,
  .audio_mode(mode_ctrl), .audio_mode_applied(mode_applied), .audio_mode_busy(mode_busy),
  .audio_clk_48k(audio_clk_48k),
  .video_aspect_wide(wide_req), .video_aspect_applied(wide_app)
 );

 adv7513_model sink(.scl, .sda, .irq_n);

 task automatic write_csr(input [31:0] val);
  @(posedge bus_clk);
  csr_write <= 1; csr_wdata <= val; csr_be <= 4'hF;
  @(posedge bus_clk);
  csr_write <= 0;
 endtask

 task automatic wait_applied(input [1:0] expected);
  integer guard;
  begin
   guard = 0;
   while (!(csr_rdata[3:2] === expected && csr_rdata[4] === 1'b0)) begin
    @(posedge bus_clk);
    if (!ready) $fatal(1, "Video ready dropped during runtime audio mode switch!");
    guard = guard + 1;
    if (guard > 600000) $fatal(1, "Timeout waiting for audio mode %b (rdata=%h state=%d)", expected, csr_rdata, dut.state);
   end
  end
 endtask

 // Monitor that 0x44=0x11 mute precedes any 0x12/0x15/0x03 change during runtime switch
 // and that audio_clk_48k (R-8) ONLY toggles while ADV7513 is muted (0x44 == 0x11)!
 reg saw_mute_on_switch = 0;
 reg prev_audio_clk_48k = 0;
 always @(posedge ctrl_clk) begin
  if (ctrl_reset) begin
   prev_audio_clk_48k <= 0;
  end else begin
   if (dut.state == dut.AUDIO_MUTE_CHECK && read_data == 8'h11) saw_mute_on_switch <= 1;
   if (ready && (audio_clk_48k !== prev_audio_clk_48k) && (sink.registers[8'h44] !== 8'h11))
    $fatal(1, "FAIL R-8: audio_clk_48k toggled (%b->%b) while ADV7513 unmuted (0x44=%h)!",
           prev_audio_clk_48k, audio_clk_48k, sink.registers[8'h44]);
   prev_audio_clk_48k <= audio_clk_48k;
  end
 end

 initial begin
  // Populate a minimal valid 720p60 (VIC4) + HDMI VSDB + Basic Audio EDID
  // directly in sink.edid (independent of external edid.hex working dir).
  begin : init_edid
   integer i;
   reg [7:0] sum0, sum1;
   for (i = 0; i < 256; i = i + 1) sink.edid[i] = 8'h00;
   // Base block header + version 1.3 + digital input + 1 CTA extension
   sink.edid[0] = 8'h00; sink.edid[1] = 8'hFF; sink.edid[2] = 8'hFF; sink.edid[3] = 8'hFF;
   sink.edid[4] = 8'hFF; sink.edid[5] = 8'hFF; sink.edid[6] = 8'hFF; sink.edid[7] = 8'h00;
   sink.edid[18] = 8'h01; sink.edid[19] = 8'h03; sink.edid[20] = 8'h80; sink.edid[126] = 8'h01;
   sum0 = 8'h00;
   for (i = 0; i < 127; i = i + 1) sum0 = sum0 + sink.edid[i];
   sink.edid[127] = 8'h00 - sum0;
   // CTA v3 extension: Basic Audio (bit 6), Video Data Block (VIC 4), HDMI VSDB (03 0C 00)
   sink.edid[128] = 8'h02; sink.edid[129] = 8'h03; sink.edid[130] = 8'd12; sink.edid[131] = 8'h40;
   sink.edid[132] = 8'h41; sink.edid[133] = 8'd4; // Tag=2 (Video), len=1, VIC 4 (720p60)
   sink.edid[134] = 8'h65; // Tag=3 (VSDB), len=5
   sink.edid[135] = 8'h03; sink.edid[136] = 8'h0C; sink.edid[137] = 8'h00;
   sink.edid[138] = 8'h10; sink.edid[139] = 8'h00;
   sum1 = 8'h00;
   for (i = 128; i < 255; i = i + 1) sum1 = sum1 + sink.edid[i];
   sink.edid[255] = 8'h00 - sum1;
  end
  repeat(6) @(negedge ctrl_clk);
  bus_reset = 0;
  ctrl_reset = 0;
  sink.hpd = 1;

  // Wait for initial boot ready (default mode 0 = 44.1 kHz LPCM)
  begin : wait_init
   integer g;
   g = 0;
   while (!ready) begin
    @(posedge ctrl_clk);
    g = g + 1;
    if (g > 400000) $fatal(1, "Initial ready timeout state=%d code=%d", dut.state, fault_code);
   end
  end
  repeat(20) @(posedge bus_clk);
  if (csr_rdata[31:16] !== 16'h414D || csr_rdata[3:0] !== 4'b0000)
   $fatal(1, "Unexpected initial audio_mode_csr: %h", csr_rdata);
  if (sink.registers[8'h03] !== 8'h80 || sink.registers[8'h12] !== 8'h00 ||
      sink.registers[8'h15] !== 8'h00 || sink.registers[8'h73] !== 8'h01 ||
      sink.registers[8'h44] !== 8'h79 || sink.registers[8'h56] !== 8'h69)
   $fatal(1, "Initial 44.1 kHz LPCM / 4:3 AVI register mismatch (56=%h)", sink.registers[8'h56]);

  // Bad signature write must be ignored
  write_csr(32'hDEAD0003);
  repeat(20) @(posedge bus_clk);
  if (csr_rdata[1:0] !== 2'b00) $fatal(1, "Bad signature mutated audio_mode_csr");

  // Switch to Mode 3: 48 kHz IEC 61937 Non-PCM (AC-3 5.1 bitstream passthrough)
  saw_mute_on_switch = 0;
  write_csr(32'h414D0003);
  wait_applied(2'b11);
  if (!saw_mute_on_switch) $fatal(1, "Missing 0x44=0x11 audio mute before mode 3 switch");
  if (audio_clk_48k !== 1'b1) $fatal(1, "FAIL R-8: audio_clk_48k did not assert for 48 kHz mode 3");
  if (sink.registers[8'h03] !== 8'h00 || sink.registers[8'h12] !== 8'h80 ||
      sink.registers[8'h15] !== 8'h20 || sink.registers[8'h73] !== 8'h00 ||
      sink.registers[8'h0c] !== 8'h84 || sink.registers[8'h44] !== 8'h79)
   $fatal(1, "Mode 3 (48k AC-3 Non-PCM) register mismatch: 03=%h 12=%h 15=%h 73=%h 44=%h",
          sink.registers[8'h03], sink.registers[8'h12], sink.registers[8'h15],
          sink.registers[8'h73], sink.registers[8'h44]);

  // Switch to Mode 2: 44.1 kHz IEC 61937 Non-PCM (future DTS-LD 5.1)
  saw_mute_on_switch = 0;
  write_csr(32'h414D0002);
  wait_applied(2'b10);
  if (!saw_mute_on_switch) $fatal(1, "Missing 0x44=0x11 audio mute before mode 2 switch");
  if (audio_clk_48k !== 1'b0) $fatal(1, "FAIL R-8: audio_clk_48k did not clear for 44.1 kHz mode 2");
  if (sink.registers[8'h03] !== 8'h80 || sink.registers[8'h12] !== 8'h80 ||
      sink.registers[8'h15] !== 8'h00 || sink.registers[8'h73] !== 8'h00 ||
      sink.registers[8'h44] !== 8'h79)
   $fatal(1, "Mode 2 (44.1k Non-PCM) register mismatch");

  // Switch back to Mode 0: 44.1 kHz LPCM
  saw_mute_on_switch = 0;
  write_csr(32'h414D0000);
  wait_applied(2'b00);
  if (!saw_mute_on_switch) $fatal(1, "Missing 0x44=0x11 audio mute before mode 0 switch");
  if (sink.registers[8'h03] !== 8'h80 || sink.registers[8'h12] !== 8'h00 ||
      sink.registers[8'h15] !== 8'h00 || sink.registers[8'h73] !== 8'h01 ||
      sink.registers[8'h44] !== 8'h79)
   $fatal(1, "Mode 0 (44.1k LPCM) return register mismatch");

  // Live AVI InfoFrame aspect switch (4:3 0x69 -> 16:9 0x6A -> 4:3 0x69) without blanking or audio mute
  saw_mute_on_switch = 0;
  wide_req = 1;
  begin : wait_avi_wide
   integer g;
   g = 0;
   while (!wide_app) begin
    @(posedge ctrl_clk);
    if (!ready) $fatal(1, "Video ready dropped during AVI InfoFrame aspect switch!");
    g = g + 1;
    if (g > 200000) $fatal(1, "Timeout waiting for AVI aspect wide=1");
   end
  end
  if (saw_mute_on_switch || sink.registers[8'h56] !== 8'h6A || sink.registers[8'h44] !== 8'h79)
   $fatal(1, "AVI wide=1 mismatch: 56=%h 44=%h mute=%b", sink.registers[8'h56], sink.registers[8'h44], saw_mute_on_switch);

  wide_req = 0;
  begin : wait_avi_43
   integer g;
   g = 0;
   while (wide_app) begin
    @(posedge ctrl_clk);
    if (!ready) $fatal(1, "Video ready dropped during AVI InfoFrame return to 4:3!");
    g = g + 1;
    if (g > 200000) $fatal(1, "Timeout waiting for AVI aspect wide=0");
   end
  end
  if (sink.registers[8'h56] !== 8'h69 || sink.registers[8'h44] !== 8'h79)
   $fatal(1, "AVI wide=0 return mismatch: 56=%h 44=%h", sink.registers[8'h56], sink.registers[8'h44]);

  if (fault) $fatal(1, "Unexpected fault during audio/AVI switches");

  // Stage C #3 & #7: Test DVI / video-only EDID (!edid_audio) runtime audio_mode switch without deadlock,
  // followed by 48 kHz-only LPCM SAD (basic_audio=0, SAD 48 kHz bit 2 = 1) qualifying edid_audio == 1.
  sink.hpd = 0;
  repeat(50) @(posedge ctrl_clk);
  // While disconnected (HPD=0), audio_mode switch 00 -> 01 must still apply!
  write_csr(32'h414D0001);
  begin : wait_disc_apply
   integer g;
   g = 0;
   while (!(csr_rdata[3:2] === 2'b01 && csr_rdata[4] === 1'b0)) begin
    @(posedge bus_clk);
    g = g + 1;
    if (g > 200000) $fatal(1, "Timeout waiting for disconnected audio_mode 01 apply (rdata=%h)", csr_rdata);
   end
  end
  if (audio_clk_48k !== 1'b1) $fatal(1, "Disconnected audio_clk_48k did not track mode 01");

  // Reconnect with DVI / video-only HDMI EDID (Basic Audio bit 6 = 0, no SAD)
  begin : init_dvi_edid
   integer i;
   reg [7:0] sum1;
   sink.edid[131] = 8'h00; // clear Basic Audio!
   sum1 = 8'h00;
   for (i = 128; i < 255; i = i + 1) sum1 = sum1 + sink.edid[i];
   sink.edid[255] = 8'h00 - sum1;
  end
  sink.hpd = 1;
  begin : wait_dvi_ready
   integer g;
   g = 0;
   while (!ready) begin
    @(posedge ctrl_clk);
    g = g + 1;
    if (g > 400000) $fatal(1, "DVI ready timeout state=%d code=%d", dut.state, fault_code);
   end
  end
  // On !edid_audio sink, ADV7513 0x44 stays 0x11 (muted) and runtime audio_mode 01 -> 11 -> 00 applies cleanly!
  if (sink.registers[8'h44] !== 8'h11)
   $fatal(1, "Expected 0x44=0x11 on !edid_audio sink, got %h", sink.registers[8'h44]);
  write_csr(32'h414D0003);
  wait_applied(2'b11);
  if (audio_clk_48k !== 1'b1) $fatal(1, "!edid_audio audio_clk_48k mismatch for mode 3");
  write_csr(32'h414D0000);
  wait_applied(2'b00);
  if (audio_clk_48k !== 1'b0) $fatal(1, "!edid_audio audio_clk_48k mismatch for mode 0");

  // Reconnect with basic_audio=0 + 48 kHz-only LPCM SAD (Tag=1, len=3: 0x09 0x04 0x01) -> edid_audio must be 1!
  sink.hpd = 0;
  repeat(50) @(posedge ctrl_clk);
  begin : init_sad48_edid
   integer i;
   reg [7:0] sum1;
   sink.edid[130] = 8'd16; // cta_end += 4
   sink.edid[131] = 8'h00; // basic_audio = 0
   sink.edid[132] = 8'h41; sink.edid[133] = 8'd4;
   sink.edid[134] = 8'h65;
   sink.edid[135] = 8'h03; sink.edid[136] = 8'h0C; sink.edid[137] = 8'h00;
   sink.edid[138] = 8'h10; sink.edid[139] = 8'h00;
   sink.edid[140] = 8'h23; // Tag=1 (Audio), len=3
   sink.edid[141] = 8'h09; // LPCM, 2ch
   sink.edid[142] = 8'h04; // 48 kHz ONLY (bit 2 = 1, bit 1 = 0)
   sink.edid[143] = 8'h01; // 16-bit
   sum1 = 8'h00;
   for (i = 128; i < 255; i = i + 1) sum1 = sum1 + sink.edid[i];
   sink.edid[255] = 8'h00 - sum1;
  end
  sink.hpd = 1;
  begin : wait_sad48_ready
   integer g;
   g = 0;
   while (!ready) begin
    @(posedge ctrl_clk);
    g = g + 1;
    if (g > 400000) $fatal(1, "SAD48 ready timeout state=%d code=%d", dut.state, fault_code);
   end
  end
  if (sink.registers[8'h44] !== 8'h79)
   $fatal(1, "48 kHz-only LPCM SAD did not enable HDMI audio (0x44=%h)", sink.registers[8'h44]);

  if (fault) $fatal(1, "Unexpected fault during !edid_audio / SAD48 checks");
  $display("PASS: ADV7513 runtime audio_mode_csr (44.1k LPCM <-> 48k IEC 61937 AC-3 <-> 44.1k Non-PCM) + !edid_audio + 48k SAD + live AVI aspect (0x69 <-> 0x6A) with zero video interruption");
  $finish;
 end
 initial begin #150000000; $fatal(1, "global timeout"); end
endmodule
