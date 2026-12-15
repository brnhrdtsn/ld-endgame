// SPDX-License-Identifier: GPL-3.0-or-later
// qsys_top_replay_loader_0.v


`timescale 1 ps / 1 ps
module qsys_top_replay_loader_0 (
		input  wire         cpu_clk,             //        clock.clk
		input  wire         mem_clk,             // memory_clock.clk
		input  wire         reset,               //        reset.reset
		input  wire         mem_reset,           // memory_reset.reset
		input  wire         hps_reset,           //    hps_reset.reset
		output wire         bus_reset,           //    bus_reset.reset
		input  wire [3:0]   address,             //          csr.address
		input  wire         read,                //             .read
		input  wire         write,               //             .write
		input  wire [31:0]  writedata,           //             .writedata
		input  wire [3:0]   byteenable,          //             .byteenable
		output wire [31:0]  readdata,            //             .readdata
		output wire         waitrequest,         //             .waitrequest
		input  wire [7:0]   payload_address,     //      payload.address
		input  wire         payload_write,       //             .write
		input  wire [127:0] payload_writedata,   //             .writedata
		input  wire [15:0]  payload_byteenable,  //             .byteenable
		output wire         payload_waitrequest, //             .waitrequest
		output wire         desc_valid,          //       stream.desc_valid
		input  wire         desc_ready,          //             .desc_ready
		output wire [63:0]  desc_sequence,       //             .desc_sequence
		output wire [31:0]  desc_words,          //             .desc_words
		output wire         desc_last,           //             .desc_last
		output wire         data_valid,          //             .data_valid
		input  wire         data_ready,          //             .data_ready
		output wire [255:0] data,                //             .data
		output wire         start_valid,         //             .start_valid
		output wire         abort_epoch,         //             .abort_epoch
		output wire         epoch_reset,         //             .epoch_reset
		input  wire         restart_safe,        //             .restart_safe
		input  wire         restart_ack,         //             .restart_ack
		input  wire         sealed,              //             .sealed
		input  wire [63:0]  sealed_sequence,     //             .sealed_sequence
		input  wire         memory_fault,        //             .memory_fault
		input  wire         transactions_idle,   //             .transactions_idle
		input  wire         memory_done,         //             .memory_done
		output wire         fault,               //       status.fault
		output wire         quarantined,         //             .quarantined
		input  wire         warm_request_n,      //   warm_reset.reset_req
		output wire         warm_ack_n           //             .reset_ack
	);

	rf_stream_ingress replay_loader (
		.cpu_clk             (cpu_clk),             //   input,    width = 1,        clock.clk
		.mem_clk             (mem_clk),             //   input,    width = 1, memory_clock.clk
		.reset               (reset),               //   input,    width = 1,        reset.reset
		.mem_reset           (mem_reset),           //   input,    width = 1, memory_reset.reset
		.hps_reset           (hps_reset),           //   input,    width = 1,    hps_reset.reset
		.bus_reset           (bus_reset),           //  output,    width = 1,    bus_reset.reset
		.address             (address),             //   input,    width = 4,          csr.address
		.read                (read),                //   input,    width = 1,             .read
		.write               (write),               //   input,    width = 1,             .write
		.writedata           (writedata),           //   input,   width = 32,             .writedata
		.byteenable          (byteenable),          //   input,    width = 4,             .byteenable
		.readdata            (readdata),            //  output,   width = 32,             .readdata
		.waitrequest         (waitrequest),         //  output,    width = 1,             .waitrequest
		.payload_address     (payload_address),     //   input,    width = 8,      payload.address
		.payload_write       (payload_write),       //   input,    width = 1,             .write
		.payload_writedata   (payload_writedata),   //   input,  width = 128,             .writedata
		.payload_byteenable  (payload_byteenable),  //   input,   width = 16,             .byteenable
		.payload_waitrequest (payload_waitrequest), //  output,    width = 1,             .waitrequest
		.desc_valid          (desc_valid),          //  output,    width = 1,       stream.desc_valid
		.desc_ready          (desc_ready),          //   input,    width = 1,             .desc_ready
		.desc_sequence       (desc_sequence),       //  output,   width = 64,             .desc_sequence
		.desc_words          (desc_words),          //  output,   width = 32,             .desc_words
		.desc_last           (desc_last),           //  output,    width = 1,             .desc_last
		.data_valid          (data_valid),          //  output,    width = 1,             .data_valid
		.data_ready          (data_ready),          //   input,    width = 1,             .data_ready
		.data                (data),                //  output,  width = 256,             .data
		.start_valid         (start_valid),         //  output,    width = 1,             .start_valid
		.abort_epoch         (abort_epoch),         //  output,    width = 1,             .abort_epoch
		.epoch_reset         (epoch_reset),         //  output,    width = 1,             .epoch_reset
		.restart_safe        (restart_safe),        //   input,    width = 1,             .restart_safe
		.restart_ack         (restart_ack),         //   input,    width = 1,             .restart_ack
		.sealed              (sealed),              //   input,    width = 1,             .sealed
		.sealed_sequence     (sealed_sequence),     //   input,   width = 64,             .sealed_sequence
		.memory_fault        (memory_fault),        //   input,    width = 1,             .memory_fault
		.transactions_idle   (transactions_idle),   //   input,    width = 1,             .transactions_idle
		.memory_done         (memory_done),         //   input,    width = 1,             .memory_done
		.fault               (fault),               //  output,    width = 1,       status.fault
		.quarantined         (quarantined),         //  output,    width = 1,             .quarantined
		.warm_request_n      (warm_request_n),      //   input,    width = 1,   warm_reset.reset_req
		.warm_ack_n          (warm_ack_n)           //  output,    width = 1,             .reset_ack
	);

endmodule
