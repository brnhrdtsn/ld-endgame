// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
module tb_axil_driver_calibration;
 logic clk = 1'b0;
 always #3.225 clk = ~clk;

 logic rst_n = 1'b0;
 wire [26:0] araddr, awaddr;
 wire [2:0]  arprot, awprot;
 wire        arvalid, rready, awvalid, wvalid, bready, cal_done_rst_n;
 wire [31:0] wdata;
 wire [3:0]  wstrb;
 logic       arready = 1'b0, rvalid = 1'b0;
 logic [31:0] rdata = 32'd0;

 axil_driver_calibration dut (
  .axil_driver_clk(clk), .axil_driver_rst_n(rst_n),
  .axil_driver_araddr(araddr), .axil_driver_arprot(arprot),
  .axil_driver_arvalid(arvalid), .axil_driver_arready(arready),
  .axil_driver_rdata(rdata), .axil_driver_rresp(2'b00),
  .axil_driver_rvalid(rvalid), .axil_driver_rready(rready),
  .axil_driver_awaddr(awaddr), .axil_driver_awprot(awprot),
  .axil_driver_awvalid(awvalid), .axil_driver_awready(1'b0),
  .axil_driver_wdata(wdata), .axil_driver_wstrb(wstrb),
  .axil_driver_wvalid(wvalid), .axil_driver_wready(1'b0),
  .axil_driver_bresp(2'b00), .axil_driver_bvalid(1'b0),
  .axil_driver_bready(bready),
  .cal_done_rst_n(cal_done_rst_n)
 );

 integer polls = 0, errors = 0;

 initial begin
  repeat (4) @(posedge clk);
  if (cal_done_rst_n !== 1'b0 || arvalid !== 1'b0 || awvalid !== 1'b0 || wvalid !== 1'b0) begin
   $display("ERR reset state mismatch"); errors++;
  end
  rst_n = 1'b1;

  // Respond to 2 uncalibrated reads (rdata=0), then calibrated read (rdata=1)
  while (polls < 3) begin
   @(posedge clk);
   if (arvalid) begin
    if (araddr !== 27'h05000400 || arprot !== 3'b000) begin
     $display("ERR bad araddr=%h arprot=%b", araddr, arprot); errors++;
    end
    @(negedge clk); arready = 1'b1;
    @(posedge clk);
    @(negedge clk); arready = 1'b0;
    repeat (2) @(posedge clk);
    if (!rready) begin $display("ERR rready not asserted"); errors++; end
    @(negedge clk);
    rvalid = 1'b1;
    rdata  = (polls == 2) ? 32'h0000_0001 : 32'h0000_0000;
    @(posedge clk);
    @(negedge clk);
    rvalid = 1'b0;
    polls++;
   end
  end

  repeat (20) @(posedge clk);
  if (cal_done_rst_n !== 1'b1) begin $display("ERR cal_done_rst_n never asserted"); errors++; end
  if (arvalid !== 1'b0 || rready !== 1'b0) begin $display("ERR did not stop polling after cal_done"); errors++; end
  if (awvalid !== 1'b0 || wvalid !== 1'b0 || bready !== 1'b0) begin $display("ERR write channel active"); errors++; end

  if (errors == 0) $display("PASS AXIL_DRIVER_CALIBRATION");
  else $fatal(1, "FAIL AXIL_DRIVER_CALIBRATION (%0d errors)", errors);
  $finish;
 end
endmodule
