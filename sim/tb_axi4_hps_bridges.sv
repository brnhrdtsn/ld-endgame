`timescale 1ns/1ps
// Self-checking testbench for axi4_replay_payload_bridge and axi4_lwhps_csr_bridge.
module tb_axi4_hps_bridges;
 logic clk = 0;
 logic rf_clk = 0;
 always #5.0  clk    = ~clk;    // 100 MHz
 always #6.25 rf_clk = ~rf_clk; // 80 MHz

 logic reset = 1, rf_reset = 1;

 // =========================================================================
 // DUT 1: axi4_replay_payload_bridge (128-bit AXI4 -> write-only Avalon-MM)
 // =========================================================================
 logic [3:0]   p_awid, p_arid, p_bid, p_rid;
 logic [37:0]  p_awaddr, p_araddr;
 logic [7:0]   p_awlen, p_arlen;
 logic [2:0]   p_awsize = 3'd4, p_arsize = 3'd4;
 logic [1:0]   p_awburst = 2'b01, p_arburst = 2'b01;
 logic         p_awvalid = 0, p_awready;
 logic [127:0] p_wdata = 0;
 logic [15:0]  p_wstrb = 16'hFFFF;
 logic         p_wlast = 0, p_wvalid = 0, p_wready;
 logic [1:0]   p_bresp, p_rresp;
 logic         p_bvalid, p_bready = 0;
 logic         p_arvalid = 0, p_arready;
 logic [127:0] p_rdata;
 logic         p_rlast, p_rvalid, p_rready = 0;

 logic [7:0]   p_avm_addr;
 logic         p_avm_write;
 logic [127:0] p_avm_wdata;
 logic [15:0]  p_avm_be;
 wire          p_avm_wait;

 axi4_replay_payload_bridge dut_payload (
  .clk, .reset,
  .s_awid(p_awid), .s_awaddr(p_awaddr), .s_awlen(p_awlen), .s_awsize(p_awsize),
  .s_awburst(p_awburst), .s_awlock(1'b0), .s_awcache(4'd0), .s_awprot(3'd0),
  .s_awvalid(p_awvalid), .s_awready(p_awready),
  .s_wdata(p_wdata), .s_wstrb(p_wstrb), .s_wlast(p_wlast),
  .s_wvalid(p_wvalid), .s_wready(p_wready),
  .s_bid(p_bid), .s_bresp(p_bresp), .s_bvalid(p_bvalid), .s_bready(p_bready),
  .s_arid(p_arid), .s_araddr(p_araddr), .s_arlen(p_arlen), .s_arsize(p_arsize),
  .s_arburst(p_arburst), .s_arlock(1'b0), .s_arcache(4'd0), .s_arprot(3'd0),
  .s_arvalid(p_arvalid), .s_arready(p_arready),
  .s_rid(p_rid), .s_rdata(p_rdata), .s_rresp(p_rresp), .s_rlast(p_rlast),
  .s_rvalid(p_rvalid), .s_rready(p_rready),
  .avm_address(p_avm_addr), .avm_write(p_avm_write),
  .avm_writedata(p_avm_wdata), .avm_byteenable(p_avm_be),
  .avm_waitrequest(p_avm_wait)
 );

 // Payload slave model with periodic backpressure + combinational waitrequest check.
 logic [7:0]   cap_addr[0:15];
 logic [127:0] cap_data[0:15];
 logic [15:0]  cap_be[0:15];
 integer       cap_cnt = 0;
 integer       p_cyc = 0;
 always_ff @(posedge clk) begin
  if (reset) begin
   cap_cnt <= 0;
   p_cyc   <= 0;
  end else begin
   p_cyc <= p_cyc + 1;
   if (p_avm_write && !p_avm_wait) begin
    cap_addr[cap_cnt] <= p_avm_addr;
    cap_data[cap_cnt] <= p_avm_wdata;
    cap_be[cap_cnt]   <= p_avm_be;
    cap_cnt           <= cap_cnt + 1;
   end
  end
 end
 // Model combinational dependency of waitrequest on avm_write (like rf_stream_ingress).
 assign p_avm_wait = p_avm_write && ((p_cyc % 3) == 1);

 // =========================================================================
 // DUT 2: axi4_lwhps_csr_bridge (32-bit AXI4 -> 5 Avalon-MM slaves + CDC)
 // =========================================================================
 logic [3:0]  c_awid = 0, c_arid = 0, c_bid, c_rid;
 logic [28:0] c_awaddr = 0, c_araddr = 0;
 logic [7:0]  c_awlen = 0, c_arlen = 0;
 logic [2:0]  c_awsize = 3'd2, c_arsize = 3'd2;
 logic [1:0]  c_awburst = 2'b01, c_arburst = 2'b01;
 logic        c_awvalid = 0, c_awready;
 logic [31:0] c_wdata = 0;
 logic [3:0]  c_wstrb = 4'hF;
 logic        c_wlast = 0, c_wvalid = 0, c_wready;
 logic [1:0]  c_bresp, c_rresp;
 logic        c_bvalid, c_bready = 0;
 logic        c_arvalid = 0, c_arready;
 logic [31:0] c_rdata;
 logic        c_rlast, c_rvalid, c_rready = 0;

 wire [16:0] periph_addr; wire periph_wr, periph_rd, periph_bc, periph_dbg;
 wire [31:0] periph_wdata; wire [3:0] periph_be;
 logic [31:0] periph_rdata; logic periph_rdv, periph_wait;

 wire [3:0]  replay_addr; wire replay_wr, replay_rd;
 wire [31:0] replay_wdata; wire [3:0] replay_be;
 logic [31:0] replay_rdata; logic replay_wait;

 wire [5:0]  analog_addr; wire analog_wr, analog_rd;
 wire [31:0] analog_wdata; wire [3:0] analog_be;
 logic [31:0] analog_rdata; logic analog_wait;

 wire [4:0]  audio_addr; wire audio_wr, audio_rd;
 wire [31:0] audio_wdata; wire [3:0] audio_be;
 logic [31:0] audio_rdata; logic audio_wait;

 wire [6:0]  rf_addr; wire rf_wr, rf_rd;
 wire [31:0] rf_wdata; wire [3:0] rf_be;
 logic [31:0] rf_rdata; logic rf_wait;

 axi4_lwhps_csr_bridge dut_csr (
  .clk, .reset, .rf_clk, .rf_reset,
  .s_awid(c_awid), .s_awaddr(c_awaddr), .s_awlen(c_awlen), .s_awsize(c_awsize),
  .s_awburst(c_awburst), .s_awlock(1'b0), .s_awcache(4'd0), .s_awprot(3'd0),
  .s_awvalid(c_awvalid), .s_awready(c_awready),
  .s_wdata(c_wdata), .s_wstrb(c_wstrb), .s_wlast(c_wlast),
  .s_wvalid(c_wvalid), .s_wready(c_wready),
  .s_bid(c_bid), .s_bresp(c_bresp), .s_bvalid(c_bvalid), .s_bready(c_bready),
  .s_arid(c_arid), .s_araddr(c_araddr), .s_arlen(c_arlen), .s_arsize(c_arsize),
  .s_arburst(c_arburst), .s_arlock(1'b0), .s_arcache(4'd0), .s_arprot(3'd0),
  .s_arvalid(c_arvalid), .s_arready(c_arready),
  .s_rid(c_rid), .s_rdata(c_rdata), .s_rresp(c_rresp), .s_rlast(c_rlast),
  .s_rvalid(c_rvalid), .s_rready(c_rready),
  .periph_address(periph_addr), .periph_write(periph_wr), .periph_read(periph_rd),
  .periph_writedata(periph_wdata), .periph_burstcount(periph_bc),
  .periph_byteenable(periph_be), .periph_debugaccess(periph_dbg),
  .periph_readdata(periph_rdata), .periph_readdatavalid(periph_rdv),
  .periph_waitrequest(periph_wait),
  .replay_address(replay_addr), .replay_write(replay_wr), .replay_read(replay_rd),
  .replay_writedata(replay_wdata), .replay_byteenable(replay_be),
  .replay_readdata(replay_rdata), .replay_waitrequest(replay_wait),
  .analog_address(analog_addr), .analog_write(analog_wr), .analog_read(analog_rd),
  .analog_writedata(analog_wdata), .analog_byteenable(analog_be),
  .analog_readdata(analog_rdata), .analog_waitrequest(analog_wait),
  .audio_address(audio_addr), .audio_write(audio_wr), .audio_read(audio_rd),
  .audio_writedata(audio_wdata), .audio_byteenable(audio_be),
  .audio_readdata(audio_rdata), .audio_waitrequest(audio_wait),
  .rf_address(rf_addr), .rf_write(rf_wr), .rf_read(rf_rd),
  .rf_writedata(rf_wdata), .rf_byteenable(rf_be),
  .rf_readdata(rf_rdata), .rf_waitrequest(rf_wait)
 );

 // Slave 0: periph (byte-addressed, 2-cycle delayed readdatavalid, 1-cycle waitrequest)
 logic [31:0] periph_mem[0:15];
 logic [1:0]  periph_rd_pipe;
 logic [31:0] periph_rd_val;
 logic        periph_stall;
 assign periph_wait = (periph_wr || periph_rd) && periph_stall;
 always_ff @(posedge clk) begin
  if (reset) begin
   periph_rd_pipe <= 0; periph_rdv <= 0; periph_rdata <= 0; periph_stall <= 1;
   for (int i = 0; i < 16; i++) periph_mem[i] <= 32'h1000_0000 + i;
  end else begin
   periph_stall <= !periph_stall;
   periph_rdv   <= 1'b0;
   if (periph_wr && !periph_wait) begin
    for (int b = 0; b < 4; b++)
     if (periph_be[b]) periph_mem[periph_addr[5:2]][b*8 +: 8] <= periph_wdata[b*8 +: 8];
   end
   if (periph_rd && !periph_wait) begin
    periph_rd_pipe <= 2'd2;
    periph_rd_val  <= periph_mem[periph_addr[5:2]];
   end else if (periph_rd_pipe != 0) begin
    periph_rd_pipe <= periph_rd_pipe - 2'd1;
    if (periph_rd_pipe == 2'd1) begin
     periph_rdv   <= 1'b1;
     periph_rdata <= periph_rd_val;
    end
   end
  end
 end

 // Slaves 1..3: word-addressed, readLatency=0, with waitrequest stalls
 logic [31:0] replay_mem[0:15], analog_mem[0:63], audio_mem[0:31];
 logic        s1_stall;
 assign replay_wait  = (replay_wr || replay_rd) && s1_stall;
 assign analog_wait  = 1'b0;
 assign audio_wait   = audio_wr && s1_stall;
 assign replay_rdata = replay_mem[replay_addr];
 assign analog_rdata = analog_mem[analog_addr];
 assign audio_rdata  = audio_mem[audio_addr];
 always_ff @(posedge clk) begin
  if (reset) begin
   s1_stall <= 1'b1;
   for (int i = 0; i < 16; i++) replay_mem[i] <= 32'h5246_0000 + i;
   for (int i = 0; i < 64; i++) analog_mem[i] <= 32'h3154_0000 + i;
   for (int i = 0; i < 32; i++) audio_mem[i]  <= 32'h4143_0000 + i;
  end else begin
   s1_stall <= !s1_stall;
   if (replay_wr && !replay_wait) replay_mem[replay_addr] <= replay_wdata;
   if (analog_wr && !analog_wait) analog_mem[analog_addr] <= analog_wdata;
   if (audio_wr  && !audio_wait)  audio_mem[audio_addr]   <= audio_wdata;
  end
 end

 // Slave 4: rf_capture_csr (rf_clk 80 MHz, byte-addressed, readLatency=0, waitrequest stall)
 logic [31:0] rf_mem[0:31];
 logic        rf_stall;
 assign rf_wait  = (rf_wr || rf_rd) && rf_stall;
 assign rf_rdata = rf_mem[rf_addr[6:2]];
 always_ff @(posedge rf_clk) begin
  if (rf_reset) begin
   rf_stall <= 1'b1;
   for (int i = 0; i < 32; i++) rf_mem[i] <= 32'h5245_0000 + (i * 4);
  end else begin
   rf_stall <= !rf_stall;
   if (rf_wr && !rf_wait) begin
    for (int b = 0; b < 4; b++)
     if (rf_be[b]) rf_mem[rf_addr[6:2]][b*8 +: 8] <= rf_wdata[b*8 +: 8];
   end
  end
 end

 // Helper tasks for CSR AXI4 single/burst transactions
 task automatic csr_write(input logic [28:0] addr, input logic [31:0] data, input logic [3:0] be, input logic [3:0] id);
  @(negedge clk);
  c_awid = id; c_awaddr = addr; c_awlen = 0; c_awsize = 3'd2; c_awburst = 2'b01; c_awvalid = 1;
  do @(posedge clk); while (!c_awready);
  @(negedge clk); c_awvalid = 0;
  c_wdata = data; c_wstrb = be; c_wlast = 1; c_wvalid = 1; c_bready = 1;
  do @(posedge clk); while (!c_wready);
  @(negedge clk); c_wvalid = 0; c_wlast = 0;
  while (!c_bvalid) @(posedge clk);
  if (c_bid !== id || c_bresp !== 2'b00) $fatal(1, "CSR write resp mismatch id=%0d resp=%0d", c_bid, c_bresp);
  @(negedge clk); c_bready = 0;
 endtask

 task automatic csr_read(input logic [28:0] addr, input logic [3:0] id, output logic [31:0] val);
  @(negedge clk);
  c_arid = id; c_araddr = addr; c_arlen = 0; c_arsize = 3'd2; c_arburst = 2'b01; c_arvalid = 1; c_rready = 1;
  do @(posedge clk); while (!c_arready);
  @(negedge clk); c_arvalid = 0;
  while (!c_rvalid) @(posedge clk);
  if (c_rid !== id || c_rresp !== 2'b00 || !c_rlast) $fatal(1, "CSR read resp mismatch");
  val = c_rdata;
  @(negedge clk); c_rready = 0;
 endtask

 logic [31:0] got;

 initial begin
  repeat (6) @(posedge clk);
  @(negedge clk); reset = 0;
  @(negedge rf_clk); rf_reset = 0;
  repeat (4) @(posedge clk);

  // 1. Test 128-bit payload bridge: 4-beat INCR burst with combinational waitrequest
  @(negedge clk);
  p_awid = 4'hA; p_awaddr = 38'h0000_0040; p_awlen = 8'd3; p_awburst = 2'b01; p_awvalid = 1;
  do @(posedge clk); while (!p_awready);
  @(negedge clk); p_awvalid = 0; p_bready = 1;
  for (int i = 0; i < 4; i++) begin
   p_wdata = {32'hDEAD_0000 + i, 32'hBEEF_0000 + i, 32'hCAFE_0000 + i, 32'h1234_0000 + i};
   p_wstrb = (i == 3) ? 16'h00FF : 16'hFFFF;
   p_wlast = (i == 3);
   p_wvalid = 1;
   do @(posedge clk); while (!p_wready);
   @(negedge clk);
  end
  p_wvalid = 0; p_wlast = 0;
  while (!p_bvalid) @(posedge clk);
  if (p_bid !== 4'hA || p_bresp !== 2'b00) $fatal(1, "Payload BRESP mismatch");
  @(negedge clk); p_bready = 0;
  if (cap_cnt !== 4) $fatal(1, "Payload beat count %0d != 4", cap_cnt);
  for (int i = 0; i < 4; i++) begin
   if (cap_addr[i] !== 8'h04 + i) $fatal(1, "Payload addr[%0d]=%0h", i, cap_addr[i]);
   if (cap_data[i][31:0] !== 32'h1234_0000 + i) $fatal(1, "Payload data[%0d] mismatch", i);
  end
  if (cap_be[3] !== 16'h00FF) $fatal(1, "Payload wstrb mismatch");

  // 2. Test 128-bit payload bridge read response (never stalls)
  @(negedge clk);
  p_arid = 4'h5; p_araddr = 38'h0; p_arlen = 8'd1; p_arvalid = 1; p_rready = 1;
  do @(posedge clk); while (!p_arready);
  @(negedge clk); p_arvalid = 0;
  for (int i = 0; i < 2; i++) begin
   while (!p_rvalid) @(negedge clk);
   if (p_rid !== 4'h5 || p_rdata !== 128'd0 || p_rlast !== (i == 1)) $fatal(1, "Payload read beat %0d mismatch", i);
   @(posedge clk); @(negedge clk);
  end
  @(negedge clk); p_rready = 0;

  // 3. Test all 5 CSR slaves on axi4_lwhps_csr_bridge (single write/read + byte enable)
  // Slave 0: periph (readdatavalid delayed)
  csr_write(29'h00010, 32'hAABB_CCDD, 4'hF, 4'h1);
  csr_write(29'h00010, 32'h0000_5500, 4'h2, 4'h2); // partial byte write
  csr_read (29'h00010, 4'h3, got);
  if (got !== 32'hAABB_55DD) $fatal(1, "Periph readback %08h != AABB55DD", got);

  // Slave 1: replay_loader_csr [0x20000, 0x20040)
  csr_write(29'h20014, 32'h1122_3344, 4'hF, 4'h4);
  csr_read (29'h20014, 4'h5, got);
  if (got !== 32'h1122_3344) $fatal(1, "Replay CSR readback %08h", got);

  // Slave 2: analog_writer_csr [0x21000, 0x21100)
  csr_write(29'h21050, 32'h5566_7788, 4'hF, 4'h6);
  csr_read (29'h21050, 4'h7, got);
  if (got !== 32'h5566_7788) $fatal(1, "Analog CSR readback %08h", got);

  // Slave 3: audio_csr [0x22000, 0x22080) (word 28 = 0x22070, word 31 = 0x2207C)
  csr_write(29'h22070, 32'h444E_0FAA, 4'hF, 4'h8);
  csr_read (29'h22070, 4'h9, got);
  if (got !== 32'h444E_0FAA) $fatal(1, "Audio CSR readback %08h", got);

  // Slave 4: rf_capture_csr [0x23000, 0x23080) across 100 MHz <-> 80 MHz CDC!
  csr_write(29'h23040, 32'hCAFE_BABE, 4'hF, 4'hA);
  csr_write(29'h23040, 32'h0000_005A, 4'h1, 4'hB);
  csr_read (29'h23040, 4'hC, got);
  if (got !== 32'hCAFE_BA5A) $fatal(1, "RF capture CDC CSR readback %08h != CAFEBA5A", got);
  csr_read (29'h23044, 4'hD, got);
  if (got !== 32'h5245_0044) $fatal(1, "RF capture CDC CSR[0x44] readback %08h", got);

  // 4. Test multi-beat INCR burst read on audio_csr (4 words from 0x22000)
  @(negedge clk);
  c_arid = 4'hE; c_araddr = 29'h22000; c_arlen = 8'd3; c_arsize = 3'd2; c_arburst = 2'b01; c_arvalid = 1; c_rready = 1;
  do @(posedge clk); while (!c_arready);
  @(negedge clk); c_arvalid = 0;
  for (int i = 0; i < 4; i++) begin
   while (!c_rvalid) @(negedge clk);
   if (c_rid !== 4'hE || c_rdata !== (32'h4143_0000 + i) || c_rlast !== (i == 3))
    $fatal(1, "CSR INCR burst beat %0d got %08h", i, c_rdata);
   @(posedge clk); @(negedge clk);
  end
  @(negedge clk); c_rready = 0;

  $display("PASS: AXI4 HPS replay payload and 5-slave LWHPS CSR bridges (including 100<->80 MHz CDC)");
  $finish;
 end

 initial begin #500000; $fatal(1, "timeout"); end
endmodule
