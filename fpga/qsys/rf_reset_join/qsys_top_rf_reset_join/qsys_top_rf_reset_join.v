// SPDX-License-Identifier: GPL-3.0-or-later
// qsys_top_rf_reset_join.v


`timescale 1 ps / 1 ps
module qsys_top_rf_reset_join (
		input  wire  clk,               //    clock.clk
		input  wire  reset,             //    reset.reset
		input  wire  request_n,         // upstream.reset_req
		output wire  ack_n,             //         .reset_ack
		output wire  audio_request_n,   //    audio.reset_req
		input  wire  audio_ack_n,       //         .reset_ack
		output wire  capture_request_n, //  capture.reset_req
		input  wire  capture_ack_n      //         .reset_ack
	);

	rf_capture_reset_join rf_reset_join (
		.clk               (clk),               //   input,  width = 1,    clock.clk
		.reset             (reset),             //   input,  width = 1,    reset.reset
		.request_n         (request_n),         //   input,  width = 1, upstream.reset_req
		.ack_n             (ack_n),             //  output,  width = 1,         .reset_ack
		.audio_request_n   (audio_request_n),   //  output,  width = 1,    audio.reset_req
		.audio_ack_n       (audio_ack_n),       //   input,  width = 1,         .reset_ack
		.capture_request_n (capture_request_n), //  output,  width = 1,  capture.reset_req
		.capture_ack_n     (capture_ack_n)      //   input,  width = 1,         .reset_ack
	);

endmodule
