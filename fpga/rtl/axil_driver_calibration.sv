// SPDX-License-Identifier: GPL-3.0-or-later
// Clean AXI4-Lite poller for Agilex 5 IO96B LPDDR4 EMIF calibration status.
// Reads STATUS_REGISTER_ADDRESS until bit 0 (cal_done) is set, then holds cal_done_rst_n high.
`timescale 1 ps / 1 ps
module axil_driver_calibration #(
 parameter logic [26:0] STATUS_REGISTER_ADDRESS   = 27'h05000400,
 parameter integer      AXIL_DRIVER_ADDRESS_WIDTH = 27
) (
 input  wire                                 axil_driver_clk,
 input  wire                                 axil_driver_rst_n,
 output logic [AXIL_DRIVER_ADDRESS_WIDTH-1:0] axil_driver_araddr,
 output logic [2:0]                          axil_driver_arprot,
 output logic                                axil_driver_arvalid,
 input  wire                                 axil_driver_arready,
 input  wire  [31:0]                         axil_driver_rdata,
 input  wire  [1:0]                          axil_driver_rresp,
 input  wire                                 axil_driver_rvalid,
 output logic                                axil_driver_rready,

 output logic [AXIL_DRIVER_ADDRESS_WIDTH-1:0] axil_driver_awaddr,
 output logic [2:0]                          axil_driver_awprot,
 output logic                                axil_driver_awvalid,
 input  wire                                 axil_driver_awready,
 output logic [31:0]                         axil_driver_wdata,
 output logic [3:0]                          axil_driver_wstrb,
 output logic                                axil_driver_wvalid,
 input  wire                                 axil_driver_wready,
 input  wire  [1:0]                          axil_driver_bresp,
 input  wire                                 axil_driver_bvalid,
 output logic                                axil_driver_bready,

 output logic                                cal_done_rst_n
);
 typedef enum logic [1:0] {
  S_DELAY = 2'd0,
  S_ADDR  = 2'd1,
  S_RESP  = 2'd2,
  S_DONE  = 2'd3
 } state_t;

 state_t     state;
 logic [3:0] delay_cnt;

 // Write channel permanently idle (read-only status poller).
 assign axil_driver_awaddr  = '0;
 assign axil_driver_awprot  = 3'b000;
 assign axil_driver_awvalid = 1'b0;
 assign axil_driver_wdata   = 32'd0;
 assign axil_driver_wstrb   = 4'b0000;
 assign axil_driver_wvalid  = 1'b0;
 assign axil_driver_bready  = 1'b0;

 assign axil_driver_araddr  = STATUS_REGISTER_ADDRESS[AXIL_DRIVER_ADDRESS_WIDTH-1:0];
 assign axil_driver_arprot  = 3'b000;

 always_ff @(posedge axil_driver_clk or negedge axil_driver_rst_n) begin
  if (!axil_driver_rst_n) begin
   state               <= S_DELAY;
   delay_cnt           <= 4'd8;
   axil_driver_arvalid <= 1'b0;
   axil_driver_rready  <= 1'b0;
   cal_done_rst_n      <= 1'b0;
  end else begin
   case (state)
    S_DELAY: begin
     axil_driver_arvalid <= 1'b0;
     axil_driver_rready  <= 1'b0;
     if (delay_cnt == 4'd0) begin
      state               <= S_ADDR;
      axil_driver_arvalid <= 1'b1;
     end else begin
      delay_cnt <= delay_cnt - 4'd1;
     end
    end
    S_ADDR: begin
     if (axil_driver_arready) begin
      axil_driver_arvalid <= 1'b0;
      axil_driver_rready  <= 1'b1;
      state               <= S_RESP;
     end
    end
    S_RESP: begin
     if (axil_driver_rvalid) begin
      axil_driver_rready <= 1'b0;
      cal_done_rst_n     <= axil_driver_rdata[0];
      if (axil_driver_rdata[0]) begin
       state <= S_DONE;
      end else begin
       delay_cnt <= 4'd8;
       state     <= S_DELAY;
      end
     end
    end
    S_DONE: begin
     axil_driver_arvalid <= 1'b0;
     axil_driver_rready  <= 1'b0;
    end
   endcase
  end
 end
endmodule
