// SPDX-License-Identifier: GPL-3.0-or-later
// qsys_top_rf_capture.v


`timescale 1 ps / 1 ps
module qsys_top_rf_capture #(
		parameter TRANSPORT_DEPTH = 2048
	) (
		input  wire         clk,              //         clock.clk
		input  wire         reset,            //         reset.reset
		input  wire         hps_reset,        //     hps_reset.reset
		output wire         bridge_reset,     //     bus_reset.reset
		input  wire [6:0]   csr_address,      //           csr.address
		input  wire         csr_read,         //              .read
		input  wire         csr_write,        //              .write
		input  wire [31:0]  csr_writedata,    //              .writedata
		input  wire [3:0]   csr_byteenable,   //              .byteenable
		output wire [31:0]  csr_readdata,     //              .readdata
		output wire         csr_waitrequest,  //              .waitrequest
		output wire         irq,              //     interrupt.irq
		input  wire         dma_clk,          //     dma_clock.clk
		output wire         dma_bridge_reset, // dma_bus_reset.reset
		output wire [31:0]  araddr,           //        memory.araddr
		output wire [7:0]   arlen,            //              .arlen
		output wire [2:0]   arsize,           //              .arsize
		output wire [1:0]   arburst,          //              .arburst
		output wire [4:0]   arid,             //              .arid
		output wire [3:0]   arcache,          //              .arcache
		output wire [3:0]   arqos,            //              .arqos
		output wire [2:0]   arprot,           //              .arprot
		output wire         arlock,           //              .arlock
		output wire [7:0]   aruser,           //              .aruser
		output wire         arvalid,          //              .arvalid
		input  wire         arready,          //              .arready
		input  wire [255:0] rdata,            //              .rdata
		input  wire [4:0]   rid,              //              .rid
		input  wire [1:0]   rresp,            //              .rresp
		input  wire         rlast,            //              .rlast
		input  wire         rvalid,           //              .rvalid
		output wire         rready,           //              .rready
		output wire [31:0]  awaddr,           //              .awaddr
		output wire [7:0]   awlen,            //              .awlen
		output wire [2:0]   awsize,           //              .awsize
		output wire [1:0]   awburst,          //              .awburst
		output wire [4:0]   awid,             //              .awid
		output wire [3:0]   awcache,          //              .awcache
		output wire [3:0]   awqos,            //              .awqos
		output wire [2:0]   awprot,           //              .awprot
		output wire         awlock,           //              .awlock
		output wire [7:0]   awuser,           //              .awuser
		output wire         awvalid,          //              .awvalid
		input  wire         awready,          //              .awready
		output wire [255:0] wdata,            //              .wdata
		output wire [31:0]  wstrb,            //              .wstrb
		output wire [7:0]   wuser,            //              .wuser
		output wire         wlast,            //              .wlast
		output wire         wvalid,           //              .wvalid
		input  wire         wready,           //              .wready
		input  wire [4:0]   bid,              //              .bid
		input  wire [1:0]   bresp,            //              .bresp
		input  wire         bvalid,           //              .bvalid
		output wire         bready,           //              .bready
		input  wire         request_n,        //    warm_reset.reset_req
		output wire         reset_ack_n,      //              .reset_ack
		output wire         stopped,          //    quarantine.stopped
		output wire         read_observation, //              .read_observation
		output wire         bridge_fault,     //              .bridge_fault
		output wire         recorder_reset,   //              .recorder_reset
		output wire         capturing,        //        status.capturing
		output wire         active,           //              .active
		output wire         session_done,     //              .session_done
		output wire [63:0]  samples_seen,     //              .samples_seen
		output wire [63:0]  samples_dropped,  //              .samples_dropped
		input  wire         sample_valid,     //       samples.valid
		input  wire [9:0]   sample_data,      //              .data
		input  wire         source_ok,        //              .source_ok
		input  wire         source_fault,     //              .source_fault
		input  wire [63:0]  sample_index      //              .sample_index
	);

	rf_continuous_split #(
		.TRANSPORT_DEPTH (TRANSPORT_DEPTH)
	) rf_capture (
		.clk              (clk),              //   input,    width = 1,         clock.clk
		.reset            (reset),            //   input,    width = 1,         reset.reset
		.hps_reset        (hps_reset),        //   input,    width = 1,     hps_reset.reset
		.bridge_reset     (bridge_reset),     //  output,    width = 1,     bus_reset.reset
		.csr_address      (csr_address),      //   input,    width = 7,           csr.address
		.csr_read         (csr_read),         //   input,    width = 1,              .read
		.csr_write        (csr_write),        //   input,    width = 1,              .write
		.csr_writedata    (csr_writedata),    //   input,   width = 32,              .writedata
		.csr_byteenable   (csr_byteenable),   //   input,    width = 4,              .byteenable
		.csr_readdata     (csr_readdata),     //  output,   width = 32,              .readdata
		.csr_waitrequest  (csr_waitrequest),  //  output,    width = 1,              .waitrequest
		.irq              (irq),              //  output,    width = 1,     interrupt.irq
		.dma_clk          (dma_clk),          //   input,    width = 1,     dma_clock.clk
		.dma_bridge_reset (dma_bridge_reset), //  output,    width = 1, dma_bus_reset.reset
		.araddr           (araddr),           //  output,   width = 32,        memory.araddr
		.arlen            (arlen),            //  output,    width = 8,              .arlen
		.arsize           (arsize),           //  output,    width = 3,              .arsize
		.arburst          (arburst),          //  output,    width = 2,              .arburst
		.arid             (arid),             //  output,    width = 5,              .arid
		.arcache          (arcache),          //  output,    width = 4,              .arcache
		.arqos            (arqos),            //  output,    width = 4,              .arqos
		.arprot           (arprot),           //  output,    width = 3,              .arprot
		.arlock           (arlock),           //  output,    width = 1,              .arlock
		.aruser           (aruser),           //  output,    width = 8,              .aruser
		.arvalid          (arvalid),          //  output,    width = 1,              .arvalid
		.arready          (arready),          //   input,    width = 1,              .arready
		.rdata            (rdata),            //   input,  width = 256,              .rdata
		.rid              (rid),              //   input,    width = 5,              .rid
		.rresp            (rresp),            //   input,    width = 2,              .rresp
		.rlast            (rlast),            //   input,    width = 1,              .rlast
		.rvalid           (rvalid),           //   input,    width = 1,              .rvalid
		.rready           (rready),           //  output,    width = 1,              .rready
		.awaddr           (awaddr),           //  output,   width = 32,              .awaddr
		.awlen            (awlen),            //  output,    width = 8,              .awlen
		.awsize           (awsize),           //  output,    width = 3,              .awsize
		.awburst          (awburst),          //  output,    width = 2,              .awburst
		.awid             (awid),             //  output,    width = 5,              .awid
		.awcache          (awcache),          //  output,    width = 4,              .awcache
		.awqos            (awqos),            //  output,    width = 4,              .awqos
		.awprot           (awprot),           //  output,    width = 3,              .awprot
		.awlock           (awlock),           //  output,    width = 1,              .awlock
		.awuser           (awuser),           //  output,    width = 8,              .awuser
		.awvalid          (awvalid),          //  output,    width = 1,              .awvalid
		.awready          (awready),          //   input,    width = 1,              .awready
		.wdata            (wdata),            //  output,  width = 256,              .wdata
		.wstrb            (wstrb),            //  output,   width = 32,              .wstrb
		.wuser            (wuser),            //  output,    width = 8,              .wuser
		.wlast            (wlast),            //  output,    width = 1,              .wlast
		.wvalid           (wvalid),           //  output,    width = 1,              .wvalid
		.wready           (wready),           //   input,    width = 1,              .wready
		.bid              (bid),              //   input,    width = 5,              .bid
		.bresp            (bresp),            //   input,    width = 2,              .bresp
		.bvalid           (bvalid),           //   input,    width = 1,              .bvalid
		.bready           (bready),           //  output,    width = 1,              .bready
		.request_n        (request_n),        //   input,    width = 1,    warm_reset.reset_req
		.reset_ack_n      (reset_ack_n),      //  output,    width = 1,              .reset_ack
		.stopped          (stopped),          //  output,    width = 1,    quarantine.stopped
		.read_observation (read_observation), //  output,    width = 1,              .read_observation
		.bridge_fault     (bridge_fault),     //  output,    width = 1,              .bridge_fault
		.recorder_reset   (recorder_reset),   //  output,    width = 1,              .recorder_reset
		.capturing        (capturing),        //  output,    width = 1,        status.capturing
		.active           (active),           //  output,    width = 1,              .active
		.session_done     (session_done),     //  output,    width = 1,              .session_done
		.samples_seen     (samples_seen),     //  output,   width = 64,              .samples_seen
		.samples_dropped  (samples_dropped),  //  output,   width = 64,              .samples_dropped
		.sample_valid     (sample_valid),     //   input,    width = 1,       samples.valid
		.sample_data      (sample_data),      //   input,   width = 10,              .data
		.source_ok        (source_ok),        //   input,    width = 1,              .source_ok
		.source_fault     (source_fault),     //   input,    width = 1,              .source_fault
		.sample_index     (sample_index)      //   input,   width = 64,              .sample_index
	);

endmodule
