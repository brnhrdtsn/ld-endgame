// SPDX-License-Identifier: GPL-3.0-or-later
// qsys_top_analog_writer_5.v


`timescale 1 ps / 1 ps
module qsys_top_analog_writer_5 #(
		parameter EFM_MODE     = 1,
		parameter RUNTIME_MODE = 1,
		parameter PROBE_ENABLE = 1
	) (
		input  wire         clk,              //          clock.clk
		input wire fast_clk,
		input  wire         core_clk,         //     core_clock.clk
		input  wire         pixel_clk,        //    pixel_clock.clk
		input  wire         reset,            //          reset.reset
		input  wire         bridge_reset,     //   bridge_reset.reset
		input  wire [5:0]   csr_address,      //            csr.address
		input  wire         csr_read,         //               .read
		input  wire         csr_write,        //               .write
		input  wire [31:0]  csr_writedata,    //               .writedata
		input  wire [3:0]   csr_byteenable,   //               .byteenable
		output wire [31:0]  csr_readdata,     //               .readdata
		output wire         csr_waitrequest,  //               .waitrequest
		input  wire         rf_valid,         //             rf.rf_valid
		input  wire         rf_good,          //               .rf_good
		input  wire         rf_last,          //               .rf_last
		input  wire         rf_break,         //               .rf_break
		input  wire [9:0]   rf_sample,        //               .rf_sample
		output wire         front_ready,      //         status.front_ready
		output wire         fault,            //               .fault
		output wire         quiesced,         //               .quiesced
		output wire [3:0]   fault_code,       //               .fault_code
		input  wire         video_done,       //   video_timing.video_done
		input  wire         edge_valid,       //               .edge_valid
		input  wire         edge_good,        //               .edge_good
		input  wire         edge_locked,      //               .edge_locked
		input  wire [63:0]  edge_rf,          //               .edge_rf
		input  wire [7:0]   edge_phase,       //               .edge_phase
		input  wire         field_valid,      //               .field_valid
		input  wire         field_good,       //               .field_good
		input  wire [63:0]  field_rf,         //               .field_rf
		input  wire         signal_lost,      // display_timing.signal_lost
		input  wire         display_idle,     //               .display_idle
		input  wire         display_start,    //               .display_start
		input  wire         hdmi_de,          //               .hdmi_de
		input  wire         display_parity,   //               .display_parity
		input  wire [63:0]  display_rf,       //               .display_rf
		input  wire         warm_request_n,   //     warm_reset.reset_req
		output wire         warm_ack_n,       //               .reset_ack
		output wire         replay_request_n, //   replay_reset.reset_req
		input  wire         replay_ack_n,     //               .reset_ack
		output wire [31:0]  araddr,           //         memory.araddr
		output wire [7:0]   arlen,            //               .arlen
		output wire [2:0]   arsize,           //               .arsize
		output wire [1:0]   arburst,          //               .arburst
		output wire [4:0]   arid,             //               .arid
		output wire [3:0]   arcache,          //               .arcache
		output wire [3:0]   arqos,            //               .arqos
		output wire [2:0]   arprot,           //               .arprot
		output wire         arlock,           //               .arlock
		output wire [7:0]   aruser,           //               .aruser
		output wire         arvalid,          //               .arvalid
		input  wire         arready,          //               .arready
		input  wire [255:0] rdata,            //               .rdata
		input  wire [4:0]   rid,              //               .rid
		input  wire [1:0]   rresp,            //               .rresp
		input  wire         rlast,            //               .rlast
		input  wire         rvalid,           //               .rvalid
		output wire         rready,           //               .rready
		output wire [31:0]  awaddr,           //               .awaddr
		output wire [7:0]   awlen,            //               .awlen
		output wire [2:0]   awsize,           //               .awsize
		output wire [1:0]   awburst,          //               .awburst
		output wire [4:0]   awid,             //               .awid
		output wire [3:0]   awcache,          //               .awcache
		output wire [3:0]   awqos,            //               .awqos
		output wire [2:0]   awprot,           //               .awprot
		output wire         awlock,           //               .awlock
		output wire [7:0]   awuser,           //               .awuser
		output wire         awvalid,          //               .awvalid
		input  wire         awready,          //               .awready
		output wire [255:0] wdata,            //               .wdata
		output wire [31:0]  wstrb,            //               .wstrb
		output wire [7:0]   wuser,            //               .wuser
		output wire         wlast,            //               .wlast
		output wire         wvalid,           //               .wvalid
		input  wire         wready,           //               .wready
		input  wire [4:0]   bid,              //               .bid
		input  wire [1:0]   bresp,            //               .bresp
		input  wire         bvalid,           //               .bvalid
		output wire         bready,           //               .bready
		output wire [63:0]  observer_epoch,   //       observer.epoch
		output wire         observer_active,  //               .active
		output wire         observer_reset,   //               .reset
		input  wire [258:0] probe_snapshot,   //  startup_probe.snapshot
		output wire [63:0]  probe_cycles      //               .cycles
	);

	analog_timed_return_bridge #(
		.EFM_MODE     (EFM_MODE),
		.RUNTIME_MODE (RUNTIME_MODE),
		.PROBE_ENABLE (PROBE_ENABLE)
	) analog_writer (
		.clk              (clk),              //   input,    width = 1,          clock.clk
		.fast_clk(fast_clk), .core_clk         (core_clk),         //   input,    width = 1,     core_clock.clk
		.pixel_clk        (pixel_clk),        //   input,    width = 1,    pixel_clock.clk
		.reset            (reset),            //   input,    width = 1,          reset.reset
		.bridge_reset     (bridge_reset),     //   input,    width = 1,   bridge_reset.reset
		.csr_address      (csr_address),      //   input,    width = 6,            csr.address
		.csr_read         (csr_read),         //   input,    width = 1,               .read
		.csr_write        (csr_write),        //   input,    width = 1,               .write
		.csr_writedata    (csr_writedata),    //   input,   width = 32,               .writedata
		.csr_byteenable   (csr_byteenable),   //   input,    width = 4,               .byteenable
		.csr_readdata     (csr_readdata),     //  output,   width = 32,               .readdata
		.csr_waitrequest  (csr_waitrequest),  //  output,    width = 1,               .waitrequest
		.rf_valid         (rf_valid),         //   input,    width = 1,             rf.rf_valid
		.rf_good          (rf_good),          //   input,    width = 1,               .rf_good
		.rf_last          (rf_last),          //   input,    width = 1,               .rf_last
		.rf_break         (rf_break),         //   input,    width = 1,               .rf_break
		.rf_sample        (rf_sample),        //   input,   width = 10,               .rf_sample
		.front_ready      (front_ready),      //  output,    width = 1,         status.front_ready
		.fault            (fault),            //  output,    width = 1,               .fault
		.quiesced         (quiesced),         //  output,    width = 1,               .quiesced
		.fault_code       (fault_code),       //  output,    width = 4,               .fault_code
		.video_done       (video_done),       //   input,    width = 1,   video_timing.video_done
		.edge_valid       (edge_valid),       //   input,    width = 1,               .edge_valid
		.edge_good        (edge_good),        //   input,    width = 1,               .edge_good
		.edge_locked      (edge_locked),      //   input,    width = 1,               .edge_locked
		.edge_rf          (edge_rf),          //   input,   width = 64,               .edge_rf
		.edge_phase       (edge_phase),       //   input,    width = 8,               .edge_phase
		.field_valid      (field_valid),      //   input,    width = 1,               .field_valid
		.field_good       (field_good),       //   input,    width = 1,               .field_good
		.field_rf         (field_rf),         //   input,   width = 64,               .field_rf
		.signal_lost      (signal_lost),      //   input,    width = 1, display_timing.signal_lost
		.display_idle     (display_idle),     //   input,    width = 1,               .display_idle
		.display_start    (display_start),    //   input,    width = 1,               .display_start
		.hdmi_de          (hdmi_de),          //   input,    width = 1,               .hdmi_de
		.display_parity   (display_parity),   //   input,    width = 1,               .display_parity
		.display_rf       (display_rf),       //   input,   width = 64,               .display_rf
		.warm_request_n   (warm_request_n),   //   input,    width = 1,     warm_reset.reset_req
		.warm_ack_n       (warm_ack_n),       //  output,    width = 1,               .reset_ack
		.replay_request_n (replay_request_n), //  output,    width = 1,   replay_reset.reset_req
		.replay_ack_n     (replay_ack_n),     //   input,    width = 1,               .reset_ack
		.araddr           (araddr),           //  output,   width = 32,         memory.araddr
		.arlen            (arlen),            //  output,    width = 8,               .arlen
		.arsize           (arsize),           //  output,    width = 3,               .arsize
		.arburst          (arburst),          //  output,    width = 2,               .arburst
		.arid             (arid),             //  output,    width = 5,               .arid
		.arcache          (arcache),          //  output,    width = 4,               .arcache
		.arqos            (arqos),            //  output,    width = 4,               .arqos
		.arprot           (arprot),           //  output,    width = 3,               .arprot
		.arlock           (arlock),           //  output,    width = 1,               .arlock
		.aruser           (aruser),           //  output,    width = 8,               .aruser
		.arvalid          (arvalid),          //  output,    width = 1,               .arvalid
		.arready          (arready),          //   input,    width = 1,               .arready
		.rdata            (rdata),            //   input,  width = 256,               .rdata
		.rid              (rid),              //   input,    width = 5,               .rid
		.rresp            (rresp),            //   input,    width = 2,               .rresp
		.rlast            (rlast),            //   input,    width = 1,               .rlast
		.rvalid           (rvalid),           //   input,    width = 1,               .rvalid
		.rready           (rready),           //  output,    width = 1,               .rready
		.awaddr           (awaddr),           //  output,   width = 32,               .awaddr
		.awlen            (awlen),            //  output,    width = 8,               .awlen
		.awsize           (awsize),           //  output,    width = 3,               .awsize
		.awburst          (awburst),          //  output,    width = 2,               .awburst
		.awid             (awid),             //  output,    width = 5,               .awid
		.awcache          (awcache),          //  output,    width = 4,               .awcache
		.awqos            (awqos),            //  output,    width = 4,               .awqos
		.awprot           (awprot),           //  output,    width = 3,               .awprot
		.awlock           (awlock),           //  output,    width = 1,               .awlock
		.awuser           (awuser),           //  output,    width = 8,               .awuser
		.awvalid          (awvalid),          //  output,    width = 1,               .awvalid
		.awready          (awready),          //   input,    width = 1,               .awready
		.wdata            (wdata),            //  output,  width = 256,               .wdata
		.wstrb            (wstrb),            //  output,   width = 32,               .wstrb
		.wuser            (wuser),            //  output,    width = 8,               .wuser
		.wlast            (wlast),            //  output,    width = 1,               .wlast
		.wvalid           (wvalid),           //  output,    width = 1,               .wvalid
		.wready           (wready),           //   input,    width = 1,               .wready
		.bid              (bid),              //   input,    width = 5,               .bid
		.bresp            (bresp),            //   input,    width = 2,               .bresp
		.bvalid           (bvalid),           //   input,    width = 1,               .bvalid
		.bready           (bready),           //  output,    width = 1,               .bready
		.observer_epoch   (observer_epoch),   //  output,   width = 64,       observer.epoch
		.observer_active  (observer_active),  //  output,    width = 1,               .active
		.observer_reset   (observer_reset),   //  output,    width = 1,               .reset
		.probe_snapshot   (probe_snapshot),   //   input,  width = 259,  startup_probe.snapshot
		.probe_cycles     (probe_cycles)      //  output,   width = 64,               .cycles
	);

endmodule
