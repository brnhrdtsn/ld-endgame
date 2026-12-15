// SPDX-License-Identifier: GPL-3.0-or-later
// Top-level HPS / peripheral / DMA interconnect wrapper for ld-endgame (DE25-Nano Rev B).
`timescale 1 ps / 1 ps
module qsys_top (
		input wire audio_fast_clk,
		input  wire         analog_core_clock_clk,                  //              analog_core_clock.clk
		input  wire         analog_pixel_clock_clk,                 //             analog_pixel_clock.clk
		input  wire         analog_rf_rf_valid,                     //                      analog_rf.rf_valid
		input  wire         analog_rf_rf_good,                      //                               .rf_good
		input  wire         analog_rf_rf_last,                      //                               .rf_last
		input  wire         analog_rf_rf_break,                     //                               .rf_break
		input  wire [9:0]   analog_rf_rf_sample,                    //                               .rf_sample
		output wire         analog_status_front_ready,              //                  analog_status.front_ready
		output wire         analog_status_fault,                    //                               .fault
		output wire         analog_status_quiesced,                 //                               .quiesced
		output wire [3:0]   analog_status_fault_code,               //                               .fault_code
		input  wire         analog_video_timing_video_done,         //            analog_video_timing.video_done
		input  wire         analog_video_timing_edge_valid,         //                               .edge_valid
		input  wire         analog_video_timing_edge_good,          //                               .edge_good
		input  wire         analog_video_timing_edge_locked,        //                               .edge_locked
		input  wire [63:0]  analog_video_timing_edge_rf,            //                               .edge_rf
		input  wire [7:0]   analog_video_timing_edge_phase,         //                               .edge_phase
		input  wire         analog_video_timing_field_valid,        //                               .field_valid
		input  wire         analog_video_timing_field_good,         //                               .field_good
		input  wire [63:0]  analog_video_timing_field_rf,           //                               .field_rf
		input  wire         analog_display_timing_signal_lost,      //          analog_display_timing.signal_lost
		input  wire         analog_display_timing_display_idle,     //                               .display_idle
		input  wire         analog_display_timing_display_start,    //                               .display_start
		input  wire         analog_display_timing_hdmi_de,          //                               .hdmi_de
		input  wire         analog_display_timing_display_parity,   //                               .display_parity
		input  wire [63:0]  analog_display_timing_display_rf,       //                               .display_rf
		output wire [63:0]  analog_observer_epoch,                  //                analog_observer.epoch
		output wire         analog_observer_active,                 //                               .active
		output wire         analog_observer_reset,                  //                               .reset
		input  wire [258:0] audio_startup_probe_snapshot,           //            audio_startup_probe.snapshot
		output wire [63:0]  audio_startup_probe_cycles,             //                               .cycles
		output wire [4:0]   audio_csr_address,                      //                      audio_csr.address
		output wire         audio_csr_read,                         //                               .read
		output wire         audio_csr_write,                        //                               .write
		output wire [31:0]  audio_csr_writedata,                    //                               .writedata
		output wire [3:0]   audio_csr_byteenable,                   //                               .byteenable
		input  wire [31:0]  audio_csr_readdata,                     //                               .readdata
		input  wire         audio_csr_waitrequest,                  //                               .waitrequest
		output wire         audio_csr_reset,                        //                               .reset
		input  wire         clk_100_clk,                            //                        clk_100.clk
		input  wire         stream_memory_clock_clk,                //            stream_memory_clock.clk
		input  wire         stream_memory_reset_reset,              //            stream_memory_reset.reset
		output wire         stream_command_desc_valid,              //                 stream_command.desc_valid
		input  wire         stream_command_desc_ready,              //                               .desc_ready
		output wire [63:0]  stream_command_desc_sequence,           //                               .desc_sequence
		output wire [31:0]  stream_command_desc_words,              //                               .desc_words
		output wire         stream_command_desc_last,               //                               .desc_last
		output wire         stream_command_data_valid,              //                               .data_valid
		input  wire         stream_command_data_ready,              //                               .data_ready
		output wire [255:0] stream_command_data,                    //                               .data
		output wire         stream_command_start_valid,             //                               .start_valid
		output wire         stream_command_abort_epoch,             //                               .abort_epoch
		output wire         stream_command_epoch_reset,             //                               .epoch_reset
		input  wire         stream_command_restart_safe,            //                               .restart_safe
		input  wire         stream_command_restart_ack,             //                               .restart_ack
		input  wire         stream_command_sealed,                  //                               .sealed
		input  wire [63:0]  stream_command_sealed_sequence,         //                               .sealed_sequence
		input  wire         stream_command_memory_fault,            //                               .memory_fault
		input  wire         stream_command_transactions_idle,       //                               .transactions_idle
		input  wire         stream_command_memory_done,             //                               .memory_done
		output wire         stream_status_fault,                    //                  stream_status.fault
		output wire         stream_status_quarantined,              //                               .quarantined
		input  wire         rf_capture_reset_reset,                 //               rf_capture_reset.reset
		output wire         rf_capture_quarantine_stopped,          //          rf_capture_quarantine.stopped
		output wire         rf_capture_quarantine_read_observation, //                               .read_observation
		output wire         rf_capture_quarantine_bridge_fault,     //                               .bridge_fault
		output wire         rf_capture_quarantine_recorder_reset,   //                               .recorder_reset
		output wire         rf_capture_status_capturing,            //              rf_capture_status.capturing
		output wire         rf_capture_status_active,               //                               .active
		output wire         rf_capture_status_session_done,         //                               .session_done
		output wire [63:0]  rf_capture_status_samples_seen,         //                               .samples_seen
		output wire [63:0]  rf_capture_status_samples_dropped,      //                               .samples_dropped
		input  wire         rf_capture_samples_valid,               //             rf_capture_samples.valid
		input  wire [9:0]   rf_capture_samples_data,                //                               .data
		input  wire         rf_capture_samples_source_ok,           //                               .source_ok
		input  wire         rf_capture_samples_source_fault,        //                               .source_fault
		input  wire [63:0]  rf_capture_samples_sample_index,        //                               .sample_index
		input  wire         rf_capture_clock_clk,                   //               rf_capture_clock.clk
		input  wire         reset_reset_n,                          //                          reset.reset_n
		output wire         ninit_done_ninit_done,                  //                     ninit_done.ninit_done
		input  wire         hps_io_hps_osc_clk,                     //                         hps_io.hps_osc_clk
		inout  wire         hps_io_sdmmc_data0,                     //                               .sdmmc_data0
		inout  wire         hps_io_sdmmc_data1,                     //                               .sdmmc_data1
		output wire         hps_io_sdmmc_cclk,                      //                               .sdmmc_cclk
		inout  wire         hps_io_sdmmc_data2,                     //                               .sdmmc_data2
		inout  wire         hps_io_sdmmc_data3,                     //                               .sdmmc_data3
		inout  wire         hps_io_sdmmc_cmd,                       //                               .sdmmc_cmd
		input  wire         hps_io_usb0_clk,                        //                               .usb0_clk
		output wire         hps_io_usb0_stp,                        //                               .usb0_stp
		input  wire         hps_io_usb0_dir,                        //                               .usb0_dir
		inout  wire         hps_io_usb0_data0,                      //                               .usb0_data0
		inout  wire         hps_io_usb0_data1,                      //                               .usb0_data1
		input  wire         hps_io_usb0_nxt,                        //                               .usb0_nxt
		inout  wire         hps_io_usb0_data2,                      //                               .usb0_data2
		inout  wire         hps_io_usb0_data3,                      //                               .usb0_data3
		inout  wire         hps_io_usb0_data4,                      //                               .usb0_data4
		inout  wire         hps_io_usb0_data5,                      //                               .usb0_data5
		inout  wire         hps_io_usb0_data6,                      //                               .usb0_data6
		inout  wire         hps_io_usb0_data7,                      //                               .usb0_data7
		output wire         hps_io_emac0_tx_clk,                    //                               .emac0_tx_clk
		output wire         hps_io_emac0_tx_ctl,                    //                               .emac0_tx_ctl
		input  wire         hps_io_emac0_rx_clk,                    //                               .emac0_rx_clk
		input  wire         hps_io_emac0_rx_ctl,                    //                               .emac0_rx_ctl
		output wire         hps_io_emac0_txd0,                      //                               .emac0_txd0
		output wire         hps_io_emac0_txd1,                      //                               .emac0_txd1
		input  wire         hps_io_emac0_rxd0,                      //                               .emac0_rxd0
		input  wire         hps_io_emac0_rxd1,                      //                               .emac0_rxd1
		output wire         hps_io_emac0_txd2,                      //                               .emac0_txd2
		output wire         hps_io_emac0_txd3,                      //                               .emac0_txd3
		input  wire         hps_io_emac0_rxd2,                      //                               .emac0_rxd2
		input  wire         hps_io_emac0_rxd3,                      //                               .emac0_rxd3
		inout  wire         hps_io_mdio0_mdio,                      //                               .mdio0_mdio
		output wire         hps_io_mdio0_mdc,                       //                               .mdio0_mdc
		output wire         hps_io_uart1_tx,                        //                               .uart1_tx
		input  wire         hps_io_uart1_rx,                        //                               .uart1_rx
		inout  wire         hps_io_i2c1_sda,                        //                               .i2c1_sda
		inout  wire         hps_io_i2c1_scl,                        //                               .i2c1_scl
		inout  wire         hps_io_gpio28,                          //                               .gpio28
		inout  wire         hps_io_gpio34,                          //                               .gpio34
		inout  wire         hps_io_gpio40,                          //                               .gpio40
		inout  wire         hps_io_gpio41,                          //                               .gpio41
		input  wire [31:0]  f2h_irq1_in_irq,                        //                    f2h_irq1_in.irq
		output wire [0:0]   emif_hps_emif_mem_0_mem_cs,             //            emif_hps_emif_mem_0.mem_cs
		output wire [5:0]   emif_hps_emif_mem_0_mem_ca,             //                               .mem_ca
		output wire [0:0]   emif_hps_emif_mem_0_mem_cke,            //                               .mem_cke
		inout  wire [31:0]  emif_hps_emif_mem_0_mem_dq,             //                               .mem_dq
		inout  wire [3:0]   emif_hps_emif_mem_0_mem_dqs_t,          //                               .mem_dqs_t
		inout  wire [3:0]   emif_hps_emif_mem_0_mem_dqs_c,          //                               .mem_dqs_c
		inout  wire [3:0]   emif_hps_emif_mem_0_mem_dmi,            //                               .mem_dmi
		output wire [0:0]   emif_hps_emif_mem_ck_0_mem_ck_t,        //         emif_hps_emif_mem_ck_0.mem_ck_t
		output wire [0:0]   emif_hps_emif_mem_ck_0_mem_ck_c,        //                               .mem_ck_c
		output wire         emif_hps_emif_mem_reset_n_mem_reset_n,  //      emif_hps_emif_mem_reset_n.mem_reset_n
		input  wire         emif_hps_emif_oct_0_oct_rzqin,          //            emif_hps_emif_oct_0.oct_rzqin
		input  wire         emif_hps_emif_ref_clk_0_clk,            //        emif_hps_emif_ref_clk_0.clk
		input  wire [3:0]   button_pio_external_connection_export,  // button_pio_external_connection.export
		input  wire [3:0]   dipsw_pio_external_connection_export,   //  dipsw_pio_external_connection.export
		input  wire [2:0]   led_pio_external_connection_in_port,    //    led_pio_external_connection.in_port
		output wire [2:0]   led_pio_external_connection_out_port    //                               .out_port
	);

	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_wuser;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_wuser -> subsys_hps:fpga2hps_wuser
	wire   [10:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awstashnid;            // ace5lite_cache_coherency_translator_0:m_ace5lite_awstashnid -> subsys_hps:fpga2hps_awstashnid
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arsnoop;               // ace5lite_cache_coherency_translator_0:m_ace5lite_arsnoop -> subsys_hps:fpga2hps_arsnoop
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awsnoop;               // ace5lite_cache_coherency_translator_0:m_ace5lite_awsnoop -> subsys_hps:fpga2hps_awsnoop
	wire   [31:0] ace5lite_cache_coherency_translator_0_m_ace5lite_wstrb;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_wstrb -> subsys_hps:fpga2hps_wstrb
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_wready;                // subsys_hps:fpga2hps_wready -> ace5lite_cache_coherency_translator_0:m_ace5lite_wready
	wire    [4:0] ace5lite_cache_coherency_translator_0_m_ace5lite_rid;                   // subsys_hps:fpga2hps_rid -> ace5lite_cache_coherency_translator_0:m_ace5lite_rid
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_rready;                // ace5lite_cache_coherency_translator_0:m_ace5lite_rready -> subsys_hps:fpga2hps_rready
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awlen;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_awlen -> subsys_hps:fpga2hps_awlen
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awqos;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_awqos -> subsys_hps:fpga2hps_awqos
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arcache;               // ace5lite_cache_coherency_translator_0:m_ace5lite_arcache -> subsys_hps:fpga2hps_arcache
	wire    [2:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arprot;                // ace5lite_cache_coherency_translator_0:m_ace5lite_arprot -> subsys_hps:fpga2hps_arprot
	wire  [255:0] ace5lite_cache_coherency_translator_0_m_ace5lite_wdata;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_wdata -> subsys_hps:fpga2hps_wdata
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_arvalid;               // ace5lite_cache_coherency_translator_0:m_ace5lite_arvalid -> subsys_hps:fpga2hps_arvalid
	wire    [4:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arid;                  // ace5lite_cache_coherency_translator_0:m_ace5lite_arid -> subsys_hps:fpga2hps_arid
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_arlock;                // ace5lite_cache_coherency_translator_0:m_ace5lite_arlock -> subsys_hps:fpga2hps_arlock
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_awlock;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awlock -> subsys_hps:fpga2hps_awlock
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_bresp;                 // subsys_hps:fpga2hps_bresp -> ace5lite_cache_coherency_translator_0:m_ace5lite_bresp
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_arready;               // subsys_hps:fpga2hps_arready -> ace5lite_cache_coherency_translator_0:m_ace5lite_arready
	wire    [2:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arsize;                // ace5lite_cache_coherency_translator_0:m_ace5lite_arsize -> subsys_hps:fpga2hps_arsize
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awdomain;              // ace5lite_cache_coherency_translator_0:m_ace5lite_awdomain -> subsys_hps:fpga2hps_awdomain
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_bready;                // ace5lite_cache_coherency_translator_0:m_ace5lite_bready -> subsys_hps:fpga2hps_bready
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_wlast;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_wlast -> subsys_hps:fpga2hps_wlast
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awregion;              // ace5lite_cache_coherency_translator_0:m_ace5lite_awregion -> subsys_hps:fpga2hps_awregion
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_buser;                 // subsys_hps:fpga2hps_buser -> ace5lite_cache_coherency_translator_0:m_ace5lite_buser
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_rresp;                 // subsys_hps:fpga2hps_rresp -> ace5lite_cache_coherency_translator_0:m_ace5lite_rresp
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_bvalid;                // subsys_hps:fpga2hps_bvalid -> ace5lite_cache_coherency_translator_0:m_ace5lite_bvalid
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_ruser;                 // subsys_hps:fpga2hps_ruser -> ace5lite_cache_coherency_translator_0:m_ace5lite_ruser
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awburst;               // ace5lite_cache_coherency_translator_0:m_ace5lite_awburst -> subsys_hps:fpga2hps_awburst
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arregion;              // ace5lite_cache_coherency_translator_0:m_ace5lite_arregion -> subsys_hps:fpga2hps_arregion
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_awstashlpiden;         // ace5lite_cache_coherency_translator_0:m_ace5lite_awstashlpiden -> subsys_hps:fpga2hps_awstashlpiden
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_awstashniden;          // ace5lite_cache_coherency_translator_0:m_ace5lite_awstashniden -> subsys_hps:fpga2hps_awstashniden
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arlen;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_arlen -> subsys_hps:fpga2hps_arlen
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arqos;                 // ace5lite_cache_coherency_translator_0:m_ace5lite_arqos -> subsys_hps:fpga2hps_arqos
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awuser;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awuser -> subsys_hps:fpga2hps_awuser
	wire    [5:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awatop;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awatop -> subsys_hps:fpga2hps_awatop
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_wvalid;                // ace5lite_cache_coherency_translator_0:m_ace5lite_wvalid -> subsys_hps:fpga2hps_wvalid
	wire   [31:0] ace5lite_cache_coherency_translator_0_m_ace5lite_araddr;                // ace5lite_cache_coherency_translator_0:m_ace5lite_araddr -> subsys_hps:fpga2hps_araddr
	wire    [2:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awprot;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awprot -> subsys_hps:fpga2hps_awprot
	wire    [3:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awcache;               // ace5lite_cache_coherency_translator_0:m_ace5lite_awcache -> subsys_hps:fpga2hps_awcache
	wire   [31:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awaddr;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awaddr -> subsys_hps:fpga2hps_awaddr
	wire    [4:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awstashlpid;           // ace5lite_cache_coherency_translator_0:m_ace5lite_awstashlpid -> subsys_hps:fpga2hps_awstashlpid
	wire  [255:0] ace5lite_cache_coherency_translator_0_m_ace5lite_rdata;                 // subsys_hps:fpga2hps_rdata -> ace5lite_cache_coherency_translator_0:m_ace5lite_rdata
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_awready;               // subsys_hps:fpga2hps_awready -> ace5lite_cache_coherency_translator_0:m_ace5lite_awready
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_arburst;               // ace5lite_cache_coherency_translator_0:m_ace5lite_arburst -> subsys_hps:fpga2hps_arburst
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_rlast;                 // subsys_hps:fpga2hps_rlast -> ace5lite_cache_coherency_translator_0:m_ace5lite_rlast
	wire    [1:0] ace5lite_cache_coherency_translator_0_m_ace5lite_ardomain;              // ace5lite_cache_coherency_translator_0:m_ace5lite_ardomain -> subsys_hps:fpga2hps_ardomain
	wire    [4:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awid;                  // ace5lite_cache_coherency_translator_0:m_ace5lite_awid -> subsys_hps:fpga2hps_awid
	wire    [4:0] ace5lite_cache_coherency_translator_0_m_ace5lite_bid;                   // subsys_hps:fpga2hps_bid -> ace5lite_cache_coherency_translator_0:m_ace5lite_bid
	wire    [2:0] ace5lite_cache_coherency_translator_0_m_ace5lite_awsize;                // ace5lite_cache_coherency_translator_0:m_ace5lite_awsize -> subsys_hps:fpga2hps_awsize
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_awvalid;               // ace5lite_cache_coherency_translator_0:m_ace5lite_awvalid -> subsys_hps:fpga2hps_awvalid
	wire          ace5lite_cache_coherency_translator_0_m_ace5lite_rvalid;                // subsys_hps:fpga2hps_rvalid -> ace5lite_cache_coherency_translator_0:m_ace5lite_rvalid
	wire    [7:0] ace5lite_cache_coherency_translator_0_m_ace5lite_aruser;                // ace5lite_cache_coherency_translator_0:m_ace5lite_aruser -> subsys_hps:fpga2hps_aruser
	wire          clk_100_out_clk_clk;                                                    // clk_100:out_clk -> [ace5lite_cache_coherency_translator_0:clk, analog_writer:clk, audio_csr:clk, mm_interconnect_0:clk_100_out_clk_clk, mm_interconnect_1:clk_100_out_clk_clk, mm_interconnect_3:clk_100_out_clk_clk, mm_interconnect_4:clk_100_out_clk_clk, replay_loader:cpu_clk, rf_capture:dma_clk, rf_capture_irq_cdc:sender_clk, rf_reset_join:clk, rst_controller:clk, rst_controller_002:clk, rst_controller_003:clk, subsys_hps:f2sdram_adapter_clk_clk, subsys_hps:f2sdram_clk_clk, subsys_hps:fpga2hps_clk_clk, subsys_hps:hps2fpga_clk_clk, subsys_hps:lwhps2fpga_clk_clk, subsys_periph:clk_clk]
	wire          rf_capture_clock_bridge_out_clk_clk;                                    // rf_capture_clock_bridge:out_clk -> [irq_mapper:clk, mm_interconnect_1:rf_capture_clock_bridge_out_clk_clk, rf_capture:clk, rf_capture_irq_cdc:receiver_clk, rst_controller_001:clk]
	wire          rf_reset_join_audio_reset_req;                                          // rf_reset_join:audio_request_n -> analog_writer:warm_request_n
	wire          analog_writer_warm_reset_reset_ack;                                     // analog_writer:warm_ack_n -> rf_reset_join:audio_ack_n
	wire          rf_reset_join_capture_reset_req;                                        // rf_reset_join:capture_request_n -> rf_capture:request_n
	wire          rf_capture_warm_reset_reset_ack;                                        // rf_capture:reset_ack_n -> rf_reset_join:capture_ack_n
	wire          subsys_hps_h2f_warm_reset_handshake_reset_req;                          // subsys_hps:h2f_warm_reset_handshake_reset_req -> rf_reset_join:request_n
	wire          rf_reset_join_upstream_reset_ack;                                       // rf_reset_join:ack_n -> subsys_hps:h2f_warm_reset_handshake_reset_ack
	wire          analog_writer_replay_reset_reset_req;                                   // analog_writer:replay_request_n -> replay_loader:warm_request_n
	wire          replay_loader_warm_reset_reset_ack;                                     // replay_loader:warm_ack_n -> analog_writer:replay_ack_n
	wire          replay_loader_bus_reset_reset;                                          // replay_loader:bus_reset -> [ace5lite_cache_coherency_translator_0:reset, analog_writer:bridge_reset, audio_csr:reset, rf_capture:hps_reset, rst_controller_002:reset_in0, subsys_hps:f2sdram_adapter_rst_reset, subsys_hps:f2sdram_rst_reset, subsys_hps:fpga2hps_rst_reset, subsys_hps:hps2fpga_rst_reset, subsys_hps:lwhps2fpga_rst_reset, subsys_periph:reset_reset_n]
	wire          subsys_hps_h2f_reset_reset;                                             // subsys_hps:h2f_reset_reset -> replay_loader:hps_reset
	wire          rst_in_out_reset_reset;                                                 // rst_in:out_reset_n -> [replay_loader:reset, rst_controller:reset_in0]
	wire    [1:0] subsys_hps_hps2fpga_awburst;                                            // subsys_hps:hps2fpga_awburst -> mm_interconnect_0:subsys_hps_hps2fpga_awburst
	wire    [7:0] subsys_hps_hps2fpga_arlen;                                              // subsys_hps:hps2fpga_arlen -> mm_interconnect_0:subsys_hps_hps2fpga_arlen
	wire   [15:0] subsys_hps_hps2fpga_wstrb;                                              // subsys_hps:hps2fpga_wstrb -> mm_interconnect_0:subsys_hps_hps2fpga_wstrb
	wire          subsys_hps_hps2fpga_wready;                                             // mm_interconnect_0:subsys_hps_hps2fpga_wready -> subsys_hps:hps2fpga_wready
	wire    [3:0] subsys_hps_hps2fpga_rid;                                                // mm_interconnect_0:subsys_hps_hps2fpga_rid -> subsys_hps:hps2fpga_rid
	wire          subsys_hps_hps2fpga_rready;                                             // subsys_hps:hps2fpga_rready -> mm_interconnect_0:subsys_hps_hps2fpga_rready
	wire    [7:0] subsys_hps_hps2fpga_awlen;                                              // subsys_hps:hps2fpga_awlen -> mm_interconnect_0:subsys_hps_hps2fpga_awlen
	wire    [3:0] subsys_hps_hps2fpga_arcache;                                            // subsys_hps:hps2fpga_arcache -> mm_interconnect_0:subsys_hps_hps2fpga_arcache
	wire          subsys_hps_hps2fpga_wvalid;                                             // subsys_hps:hps2fpga_wvalid -> mm_interconnect_0:subsys_hps_hps2fpga_wvalid
	wire   [37:0] subsys_hps_hps2fpga_araddr;                                             // subsys_hps:hps2fpga_araddr -> mm_interconnect_0:subsys_hps_hps2fpga_araddr
	wire    [2:0] subsys_hps_hps2fpga_arprot;                                             // subsys_hps:hps2fpga_arprot -> mm_interconnect_0:subsys_hps_hps2fpga_arprot
	wire    [2:0] subsys_hps_hps2fpga_awprot;                                             // subsys_hps:hps2fpga_awprot -> mm_interconnect_0:subsys_hps_hps2fpga_awprot
	wire  [127:0] subsys_hps_hps2fpga_wdata;                                              // subsys_hps:hps2fpga_wdata -> mm_interconnect_0:subsys_hps_hps2fpga_wdata
	wire          subsys_hps_hps2fpga_arvalid;                                            // subsys_hps:hps2fpga_arvalid -> mm_interconnect_0:subsys_hps_hps2fpga_arvalid
	wire    [3:0] subsys_hps_hps2fpga_awcache;                                            // subsys_hps:hps2fpga_awcache -> mm_interconnect_0:subsys_hps_hps2fpga_awcache
	wire    [3:0] subsys_hps_hps2fpga_arid;                                               // subsys_hps:hps2fpga_arid -> mm_interconnect_0:subsys_hps_hps2fpga_arid
	wire          subsys_hps_hps2fpga_arlock;                                             // subsys_hps:hps2fpga_arlock -> mm_interconnect_0:subsys_hps_hps2fpga_arlock
	wire          subsys_hps_hps2fpga_awlock;                                             // subsys_hps:hps2fpga_awlock -> mm_interconnect_0:subsys_hps_hps2fpga_awlock
	wire   [37:0] subsys_hps_hps2fpga_awaddr;                                             // subsys_hps:hps2fpga_awaddr -> mm_interconnect_0:subsys_hps_hps2fpga_awaddr
	wire    [1:0] subsys_hps_hps2fpga_bresp;                                              // mm_interconnect_0:subsys_hps_hps2fpga_bresp -> subsys_hps:hps2fpga_bresp
	wire          subsys_hps_hps2fpga_arready;                                            // mm_interconnect_0:subsys_hps_hps2fpga_arready -> subsys_hps:hps2fpga_arready
	wire  [127:0] subsys_hps_hps2fpga_rdata;                                              // mm_interconnect_0:subsys_hps_hps2fpga_rdata -> subsys_hps:hps2fpga_rdata
	wire          subsys_hps_hps2fpga_awready;                                            // mm_interconnect_0:subsys_hps_hps2fpga_awready -> subsys_hps:hps2fpga_awready
	wire    [1:0] subsys_hps_hps2fpga_arburst;                                            // subsys_hps:hps2fpga_arburst -> mm_interconnect_0:subsys_hps_hps2fpga_arburst
	wire    [2:0] subsys_hps_hps2fpga_arsize;                                             // subsys_hps:hps2fpga_arsize -> mm_interconnect_0:subsys_hps_hps2fpga_arsize
	wire          subsys_hps_hps2fpga_bready;                                             // subsys_hps:hps2fpga_bready -> mm_interconnect_0:subsys_hps_hps2fpga_bready
	wire          subsys_hps_hps2fpga_rlast;                                              // mm_interconnect_0:subsys_hps_hps2fpga_rlast -> subsys_hps:hps2fpga_rlast
	wire          subsys_hps_hps2fpga_wlast;                                              // subsys_hps:hps2fpga_wlast -> mm_interconnect_0:subsys_hps_hps2fpga_wlast
	wire    [1:0] subsys_hps_hps2fpga_rresp;                                              // mm_interconnect_0:subsys_hps_hps2fpga_rresp -> subsys_hps:hps2fpga_rresp
	wire    [3:0] subsys_hps_hps2fpga_awid;                                               // subsys_hps:hps2fpga_awid -> mm_interconnect_0:subsys_hps_hps2fpga_awid
	wire    [3:0] subsys_hps_hps2fpga_bid;                                                // mm_interconnect_0:subsys_hps_hps2fpga_bid -> subsys_hps:hps2fpga_bid
	wire          subsys_hps_hps2fpga_bvalid;                                             // mm_interconnect_0:subsys_hps_hps2fpga_bvalid -> subsys_hps:hps2fpga_bvalid
	wire    [2:0] subsys_hps_hps2fpga_awsize;                                             // subsys_hps:hps2fpga_awsize -> mm_interconnect_0:subsys_hps_hps2fpga_awsize
	wire          subsys_hps_hps2fpga_awvalid;                                            // subsys_hps:hps2fpga_awvalid -> mm_interconnect_0:subsys_hps_hps2fpga_awvalid
	wire          subsys_hps_hps2fpga_rvalid;                                             // mm_interconnect_0:subsys_hps_hps2fpga_rvalid -> subsys_hps:hps2fpga_rvalid
	wire          mm_interconnect_0_replay_loader_payload_waitrequest;                    // replay_loader:payload_waitrequest -> mm_interconnect_0:replay_loader_payload_waitrequest
	wire    [7:0] mm_interconnect_0_replay_loader_payload_address;                        // mm_interconnect_0:replay_loader_payload_address -> replay_loader:payload_address
	wire   [15:0] mm_interconnect_0_replay_loader_payload_byteenable;                     // mm_interconnect_0:replay_loader_payload_byteenable -> replay_loader:payload_byteenable
	wire          mm_interconnect_0_replay_loader_payload_write;                          // mm_interconnect_0:replay_loader_payload_write -> replay_loader:payload_write
	wire  [127:0] mm_interconnect_0_replay_loader_payload_writedata;                      // mm_interconnect_0:replay_loader_payload_writedata -> replay_loader:payload_writedata
	wire    [1:0] subsys_hps_lwhps2fpga_awburst;                                          // subsys_hps:lwhps2fpga_awburst -> mm_interconnect_1:subsys_hps_lwhps2fpga_awburst
	wire    [7:0] subsys_hps_lwhps2fpga_arlen;                                            // subsys_hps:lwhps2fpga_arlen -> mm_interconnect_1:subsys_hps_lwhps2fpga_arlen
	wire    [3:0] subsys_hps_lwhps2fpga_wstrb;                                            // subsys_hps:lwhps2fpga_wstrb -> mm_interconnect_1:subsys_hps_lwhps2fpga_wstrb
	wire          subsys_hps_lwhps2fpga_wready;                                           // mm_interconnect_1:subsys_hps_lwhps2fpga_wready -> subsys_hps:lwhps2fpga_wready
	wire    [3:0] subsys_hps_lwhps2fpga_rid;                                              // mm_interconnect_1:subsys_hps_lwhps2fpga_rid -> subsys_hps:lwhps2fpga_rid
	wire          subsys_hps_lwhps2fpga_rready;                                           // subsys_hps:lwhps2fpga_rready -> mm_interconnect_1:subsys_hps_lwhps2fpga_rready
	wire    [7:0] subsys_hps_lwhps2fpga_awlen;                                            // subsys_hps:lwhps2fpga_awlen -> mm_interconnect_1:subsys_hps_lwhps2fpga_awlen
	wire    [3:0] subsys_hps_lwhps2fpga_arcache;                                          // subsys_hps:lwhps2fpga_arcache -> mm_interconnect_1:subsys_hps_lwhps2fpga_arcache
	wire          subsys_hps_lwhps2fpga_wvalid;                                           // subsys_hps:lwhps2fpga_wvalid -> mm_interconnect_1:subsys_hps_lwhps2fpga_wvalid
	wire   [28:0] subsys_hps_lwhps2fpga_araddr;                                           // subsys_hps:lwhps2fpga_araddr -> mm_interconnect_1:subsys_hps_lwhps2fpga_araddr
	wire    [2:0] subsys_hps_lwhps2fpga_arprot;                                           // subsys_hps:lwhps2fpga_arprot -> mm_interconnect_1:subsys_hps_lwhps2fpga_arprot
	wire    [2:0] subsys_hps_lwhps2fpga_awprot;                                           // subsys_hps:lwhps2fpga_awprot -> mm_interconnect_1:subsys_hps_lwhps2fpga_awprot
	wire   [31:0] subsys_hps_lwhps2fpga_wdata;                                            // subsys_hps:lwhps2fpga_wdata -> mm_interconnect_1:subsys_hps_lwhps2fpga_wdata
	wire          subsys_hps_lwhps2fpga_arvalid;                                          // subsys_hps:lwhps2fpga_arvalid -> mm_interconnect_1:subsys_hps_lwhps2fpga_arvalid
	wire    [3:0] subsys_hps_lwhps2fpga_awcache;                                          // subsys_hps:lwhps2fpga_awcache -> mm_interconnect_1:subsys_hps_lwhps2fpga_awcache
	wire    [3:0] subsys_hps_lwhps2fpga_arid;                                             // subsys_hps:lwhps2fpga_arid -> mm_interconnect_1:subsys_hps_lwhps2fpga_arid
	wire          subsys_hps_lwhps2fpga_arlock;                                           // subsys_hps:lwhps2fpga_arlock -> mm_interconnect_1:subsys_hps_lwhps2fpga_arlock
	wire          subsys_hps_lwhps2fpga_awlock;                                           // subsys_hps:lwhps2fpga_awlock -> mm_interconnect_1:subsys_hps_lwhps2fpga_awlock
	wire   [28:0] subsys_hps_lwhps2fpga_awaddr;                                           // subsys_hps:lwhps2fpga_awaddr -> mm_interconnect_1:subsys_hps_lwhps2fpga_awaddr
	wire    [1:0] subsys_hps_lwhps2fpga_bresp;                                            // mm_interconnect_1:subsys_hps_lwhps2fpga_bresp -> subsys_hps:lwhps2fpga_bresp
	wire          subsys_hps_lwhps2fpga_arready;                                          // mm_interconnect_1:subsys_hps_lwhps2fpga_arready -> subsys_hps:lwhps2fpga_arready
	wire   [31:0] subsys_hps_lwhps2fpga_rdata;                                            // mm_interconnect_1:subsys_hps_lwhps2fpga_rdata -> subsys_hps:lwhps2fpga_rdata
	wire          subsys_hps_lwhps2fpga_awready;                                          // mm_interconnect_1:subsys_hps_lwhps2fpga_awready -> subsys_hps:lwhps2fpga_awready
	wire    [1:0] subsys_hps_lwhps2fpga_arburst;                                          // subsys_hps:lwhps2fpga_arburst -> mm_interconnect_1:subsys_hps_lwhps2fpga_arburst
	wire    [2:0] subsys_hps_lwhps2fpga_arsize;                                           // subsys_hps:lwhps2fpga_arsize -> mm_interconnect_1:subsys_hps_lwhps2fpga_arsize
	wire          subsys_hps_lwhps2fpga_bready;                                           // subsys_hps:lwhps2fpga_bready -> mm_interconnect_1:subsys_hps_lwhps2fpga_bready
	wire          subsys_hps_lwhps2fpga_rlast;                                            // mm_interconnect_1:subsys_hps_lwhps2fpga_rlast -> subsys_hps:lwhps2fpga_rlast
	wire          subsys_hps_lwhps2fpga_wlast;                                            // subsys_hps:lwhps2fpga_wlast -> mm_interconnect_1:subsys_hps_lwhps2fpga_wlast
	wire    [1:0] subsys_hps_lwhps2fpga_rresp;                                            // mm_interconnect_1:subsys_hps_lwhps2fpga_rresp -> subsys_hps:lwhps2fpga_rresp
	wire    [3:0] subsys_hps_lwhps2fpga_awid;                                             // subsys_hps:lwhps2fpga_awid -> mm_interconnect_1:subsys_hps_lwhps2fpga_awid
	wire    [3:0] subsys_hps_lwhps2fpga_bid;                                              // mm_interconnect_1:subsys_hps_lwhps2fpga_bid -> subsys_hps:lwhps2fpga_bid
	wire          subsys_hps_lwhps2fpga_bvalid;                                           // mm_interconnect_1:subsys_hps_lwhps2fpga_bvalid -> subsys_hps:lwhps2fpga_bvalid
	wire    [2:0] subsys_hps_lwhps2fpga_awsize;                                           // subsys_hps:lwhps2fpga_awsize -> mm_interconnect_1:subsys_hps_lwhps2fpga_awsize
	wire          subsys_hps_lwhps2fpga_awvalid;                                          // subsys_hps:lwhps2fpga_awvalid -> mm_interconnect_1:subsys_hps_lwhps2fpga_awvalid
	wire          subsys_hps_lwhps2fpga_rvalid;                                           // mm_interconnect_1:subsys_hps_lwhps2fpga_rvalid -> subsys_hps:lwhps2fpga_rvalid
	wire   [31:0] mm_interconnect_1_replay_loader_csr_readdata;                           // replay_loader:readdata -> mm_interconnect_1:replay_loader_csr_readdata
	wire          mm_interconnect_1_replay_loader_csr_waitrequest;                        // replay_loader:waitrequest -> mm_interconnect_1:replay_loader_csr_waitrequest
	wire    [3:0] mm_interconnect_1_replay_loader_csr_address;                            // mm_interconnect_1:replay_loader_csr_address -> replay_loader:address
	wire          mm_interconnect_1_replay_loader_csr_read;                               // mm_interconnect_1:replay_loader_csr_read -> replay_loader:read
	wire    [3:0] mm_interconnect_1_replay_loader_csr_byteenable;                         // mm_interconnect_1:replay_loader_csr_byteenable -> replay_loader:byteenable
	wire          mm_interconnect_1_replay_loader_csr_write;                              // mm_interconnect_1:replay_loader_csr_write -> replay_loader:write
	wire   [31:0] mm_interconnect_1_replay_loader_csr_writedata;                          // mm_interconnect_1:replay_loader_csr_writedata -> replay_loader:writedata
	wire   [31:0] mm_interconnect_1_analog_writer_csr_readdata;                           // analog_writer:csr_readdata -> mm_interconnect_1:analog_writer_csr_readdata
	wire          mm_interconnect_1_analog_writer_csr_waitrequest;                        // analog_writer:csr_waitrequest -> mm_interconnect_1:analog_writer_csr_waitrequest
	wire    [5:0] mm_interconnect_1_analog_writer_csr_address;                            // mm_interconnect_1:analog_writer_csr_address -> analog_writer:csr_address
	wire          mm_interconnect_1_analog_writer_csr_read;                               // mm_interconnect_1:analog_writer_csr_read -> analog_writer:csr_read
	wire    [3:0] mm_interconnect_1_analog_writer_csr_byteenable;                         // mm_interconnect_1:analog_writer_csr_byteenable -> analog_writer:csr_byteenable
	wire          mm_interconnect_1_analog_writer_csr_write;                              // mm_interconnect_1:analog_writer_csr_write -> analog_writer:csr_write
	wire   [31:0] mm_interconnect_1_analog_writer_csr_writedata;                          // mm_interconnect_1:analog_writer_csr_writedata -> analog_writer:csr_writedata
	wire   [31:0] mm_interconnect_1_audio_csr_csr_readdata;                               // audio_csr:csr_readdata -> mm_interconnect_1:audio_csr_csr_readdata
	wire          mm_interconnect_1_audio_csr_csr_waitrequest;                            // audio_csr:csr_waitrequest -> mm_interconnect_1:audio_csr_csr_waitrequest
	wire    [4:0] mm_interconnect_1_audio_csr_csr_address;                                // mm_interconnect_1:audio_csr_csr_address -> audio_csr:csr_address
	wire          mm_interconnect_1_audio_csr_csr_read;                                   // mm_interconnect_1:audio_csr_csr_read -> audio_csr:csr_read
	wire    [3:0] mm_interconnect_1_audio_csr_csr_byteenable;                             // mm_interconnect_1:audio_csr_csr_byteenable -> audio_csr:csr_byteenable
	wire          mm_interconnect_1_audio_csr_csr_write;                                  // mm_interconnect_1:audio_csr_csr_write -> audio_csr:csr_write
	wire   [31:0] mm_interconnect_1_audio_csr_csr_writedata;                              // mm_interconnect_1:audio_csr_csr_writedata -> audio_csr:csr_writedata
	wire   [31:0] mm_interconnect_1_rf_capture_csr_readdata;                              // rf_capture:csr_readdata -> mm_interconnect_1:rf_capture_csr_readdata
	wire          mm_interconnect_1_rf_capture_csr_waitrequest;                           // rf_capture:csr_waitrequest -> mm_interconnect_1:rf_capture_csr_waitrequest
	wire    [6:0] mm_interconnect_1_rf_capture_csr_address;                               // mm_interconnect_1:rf_capture_csr_address -> rf_capture:csr_address
	wire          mm_interconnect_1_rf_capture_csr_read;                                  // mm_interconnect_1:rf_capture_csr_read -> rf_capture:csr_read
	wire    [3:0] mm_interconnect_1_rf_capture_csr_byteenable;                            // mm_interconnect_1:rf_capture_csr_byteenable -> rf_capture:csr_byteenable
	wire          mm_interconnect_1_rf_capture_csr_write;                                 // mm_interconnect_1:rf_capture_csr_write -> rf_capture:csr_write
	wire   [31:0] mm_interconnect_1_rf_capture_csr_writedata;                             // mm_interconnect_1:rf_capture_csr_writedata -> rf_capture:csr_writedata
	wire   [31:0] mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdata;                   // subsys_periph:pb_cpu_0_s0_readdata -> mm_interconnect_1:subsys_periph_pb_cpu_0_s0_readdata
	wire          mm_interconnect_1_subsys_periph_pb_cpu_0_s0_waitrequest;                // subsys_periph:pb_cpu_0_s0_waitrequest -> mm_interconnect_1:subsys_periph_pb_cpu_0_s0_waitrequest
	wire          mm_interconnect_1_subsys_periph_pb_cpu_0_s0_debugaccess;                // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_debugaccess -> subsys_periph:pb_cpu_0_s0_debugaccess
	wire   [16:0] mm_interconnect_1_subsys_periph_pb_cpu_0_s0_address;                    // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_address -> subsys_periph:pb_cpu_0_s0_address
	wire          mm_interconnect_1_subsys_periph_pb_cpu_0_s0_read;                       // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_read -> subsys_periph:pb_cpu_0_s0_read
	wire    [3:0] mm_interconnect_1_subsys_periph_pb_cpu_0_s0_byteenable;                 // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_byteenable -> subsys_periph:pb_cpu_0_s0_byteenable
	wire          mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdatavalid;              // subsys_periph:pb_cpu_0_s0_readdatavalid -> mm_interconnect_1:subsys_periph_pb_cpu_0_s0_readdatavalid
	wire          mm_interconnect_1_subsys_periph_pb_cpu_0_s0_write;                      // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_write -> subsys_periph:pb_cpu_0_s0_write
	wire   [31:0] mm_interconnect_1_subsys_periph_pb_cpu_0_s0_writedata;                  // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_writedata -> subsys_periph:pb_cpu_0_s0_writedata
	wire    [0:0] mm_interconnect_1_subsys_periph_pb_cpu_0_s0_burstcount;                 // mm_interconnect_1:subsys_periph_pb_cpu_0_s0_burstcount -> subsys_periph:pb_cpu_0_s0_burstcount
	wire    [7:0] analog_writer_memory_wuser;                                             // analog_writer:wuser -> mm_interconnect_3:analog_writer_memory_wuser
	wire    [1:0] analog_writer_memory_awburst;                                           // analog_writer:awburst -> mm_interconnect_3:analog_writer_memory_awburst
	wire    [7:0] analog_writer_memory_arlen;                                             // analog_writer:arlen -> mm_interconnect_3:analog_writer_memory_arlen
	wire    [3:0] analog_writer_memory_arqos;                                             // analog_writer:arqos -> mm_interconnect_3:analog_writer_memory_arqos
	wire    [7:0] analog_writer_memory_awuser;                                            // analog_writer:awuser -> mm_interconnect_3:analog_writer_memory_awuser
	wire   [31:0] analog_writer_memory_wstrb;                                             // analog_writer:wstrb -> mm_interconnect_3:analog_writer_memory_wstrb
	wire          analog_writer_memory_wready;                                            // mm_interconnect_3:analog_writer_memory_wready -> analog_writer:wready
	wire    [4:0] analog_writer_memory_rid;                                               // mm_interconnect_3:analog_writer_memory_rid -> analog_writer:rid
	wire          analog_writer_memory_rready;                                            // analog_writer:rready -> mm_interconnect_3:analog_writer_memory_rready
	wire    [7:0] analog_writer_memory_awlen;                                             // analog_writer:awlen -> mm_interconnect_3:analog_writer_memory_awlen
	wire    [3:0] analog_writer_memory_awqos;                                             // analog_writer:awqos -> mm_interconnect_3:analog_writer_memory_awqos
	wire    [3:0] analog_writer_memory_arcache;                                           // analog_writer:arcache -> mm_interconnect_3:analog_writer_memory_arcache
	wire   [31:0] analog_writer_memory_araddr;                                            // analog_writer:araddr -> mm_interconnect_3:analog_writer_memory_araddr
	wire          analog_writer_memory_wvalid;                                            // analog_writer:wvalid -> mm_interconnect_3:analog_writer_memory_wvalid
	wire    [2:0] analog_writer_memory_arprot;                                            // analog_writer:arprot -> mm_interconnect_3:analog_writer_memory_arprot
	wire          analog_writer_memory_arvalid;                                           // analog_writer:arvalid -> mm_interconnect_3:analog_writer_memory_arvalid
	wire    [2:0] analog_writer_memory_awprot;                                            // analog_writer:awprot -> mm_interconnect_3:analog_writer_memory_awprot
	wire  [255:0] analog_writer_memory_wdata;                                             // analog_writer:wdata -> mm_interconnect_3:analog_writer_memory_wdata
	wire    [4:0] analog_writer_memory_arid;                                              // analog_writer:arid -> mm_interconnect_3:analog_writer_memory_arid
	wire    [3:0] analog_writer_memory_awcache;                                           // analog_writer:awcache -> mm_interconnect_3:analog_writer_memory_awcache
	wire          analog_writer_memory_arlock;                                            // analog_writer:arlock -> mm_interconnect_3:analog_writer_memory_arlock
	wire          analog_writer_memory_awlock;                                            // analog_writer:awlock -> mm_interconnect_3:analog_writer_memory_awlock
	wire   [31:0] analog_writer_memory_awaddr;                                            // analog_writer:awaddr -> mm_interconnect_3:analog_writer_memory_awaddr
	wire          analog_writer_memory_arready;                                           // mm_interconnect_3:analog_writer_memory_arready -> analog_writer:arready
	wire    [1:0] analog_writer_memory_bresp;                                             // mm_interconnect_3:analog_writer_memory_bresp -> analog_writer:bresp
	wire  [255:0] analog_writer_memory_rdata;                                             // mm_interconnect_3:analog_writer_memory_rdata -> analog_writer:rdata
	wire    [1:0] analog_writer_memory_arburst;                                           // analog_writer:arburst -> mm_interconnect_3:analog_writer_memory_arburst
	wire          analog_writer_memory_awready;                                           // mm_interconnect_3:analog_writer_memory_awready -> analog_writer:awready
	wire    [2:0] analog_writer_memory_arsize;                                            // analog_writer:arsize -> mm_interconnect_3:analog_writer_memory_arsize
	wire          analog_writer_memory_rlast;                                             // mm_interconnect_3:analog_writer_memory_rlast -> analog_writer:rlast
	wire          analog_writer_memory_bready;                                            // analog_writer:bready -> mm_interconnect_3:analog_writer_memory_bready
	wire          analog_writer_memory_wlast;                                             // analog_writer:wlast -> mm_interconnect_3:analog_writer_memory_wlast
	wire    [1:0] analog_writer_memory_rresp;                                             // mm_interconnect_3:analog_writer_memory_rresp -> analog_writer:rresp
	wire    [4:0] analog_writer_memory_awid;                                              // analog_writer:awid -> mm_interconnect_3:analog_writer_memory_awid
	wire    [4:0] analog_writer_memory_bid;                                               // mm_interconnect_3:analog_writer_memory_bid -> analog_writer:bid
	wire          analog_writer_memory_bvalid;                                            // mm_interconnect_3:analog_writer_memory_bvalid -> analog_writer:bvalid
	wire    [7:0] analog_writer_memory_aruser;                                            // analog_writer:aruser -> mm_interconnect_3:analog_writer_memory_aruser
	wire          analog_writer_memory_rvalid;                                            // mm_interconnect_3:analog_writer_memory_rvalid -> analog_writer:rvalid
	wire    [2:0] analog_writer_memory_awsize;                                            // analog_writer:awsize -> mm_interconnect_3:analog_writer_memory_awsize
	wire          analog_writer_memory_awvalid;                                           // analog_writer:awvalid -> mm_interconnect_3:analog_writer_memory_awvalid
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_ruser;            // subsys_hps:f2sdram_adapter_axi4_sub_ruser -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_ruser
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wuser;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wuser -> subsys_hps:f2sdram_adapter_axi4_sub_wuser
	wire    [1:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awburst;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awburst -> subsys_hps:f2sdram_adapter_axi4_sub_awburst
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arregion;         // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arregion -> subsys_hps:f2sdram_adapter_axi4_sub_arregion
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awuser;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awuser -> subsys_hps:f2sdram_adapter_axi4_sub_awuser
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlen;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arlen -> subsys_hps:f2sdram_adapter_axi4_sub_arlen
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arqos;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arqos -> subsys_hps:f2sdram_adapter_axi4_sub_arqos
	wire   [31:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wstrb;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wstrb -> subsys_hps:f2sdram_adapter_axi4_sub_wstrb
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wready;           // subsys_hps:f2sdram_adapter_axi4_sub_wready -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wready
	wire    [4:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rid;              // subsys_hps:f2sdram_adapter_axi4_sub_rid -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rid
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rready;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rready -> subsys_hps:f2sdram_adapter_axi4_sub_rready
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlen;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awlen -> subsys_hps:f2sdram_adapter_axi4_sub_awlen
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awqos;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awqos -> subsys_hps:f2sdram_adapter_axi4_sub_awqos
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arcache;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arcache -> subsys_hps:f2sdram_adapter_axi4_sub_arcache
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wvalid;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wvalid -> subsys_hps:f2sdram_adapter_axi4_sub_wvalid
	wire   [31:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_araddr;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_araddr -> subsys_hps:f2sdram_adapter_axi4_sub_araddr
	wire    [2:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arprot;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arprot -> subsys_hps:f2sdram_adapter_axi4_sub_arprot
	wire    [2:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awprot;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awprot -> subsys_hps:f2sdram_adapter_axi4_sub_awprot
	wire  [255:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wdata;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wdata -> subsys_hps:f2sdram_adapter_axi4_sub_wdata
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arvalid;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arvalid -> subsys_hps:f2sdram_adapter_axi4_sub_arvalid
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awcache;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awcache -> subsys_hps:f2sdram_adapter_axi4_sub_awcache
	wire    [4:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arid;             // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arid -> subsys_hps:f2sdram_adapter_axi4_sub_arid
	wire    [0:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlock;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arlock -> subsys_hps:f2sdram_adapter_axi4_sub_arlock
	wire    [0:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlock;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awlock -> subsys_hps:f2sdram_adapter_axi4_sub_awlock
	wire   [31:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awaddr;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awaddr -> subsys_hps:f2sdram_adapter_axi4_sub_awaddr
	wire    [1:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bresp;            // subsys_hps:f2sdram_adapter_axi4_sub_bresp -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_bresp
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arready;          // subsys_hps:f2sdram_adapter_axi4_sub_arready -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arready
	wire  [255:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rdata;            // subsys_hps:f2sdram_adapter_axi4_sub_rdata -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rdata
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awready;          // subsys_hps:f2sdram_adapter_axi4_sub_awready -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awready
	wire    [1:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arburst;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arburst -> subsys_hps:f2sdram_adapter_axi4_sub_arburst
	wire    [2:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arsize;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_arsize -> subsys_hps:f2sdram_adapter_axi4_sub_arsize
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bready;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_bready -> subsys_hps:f2sdram_adapter_axi4_sub_bready
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rlast;            // subsys_hps:f2sdram_adapter_axi4_sub_rlast -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rlast
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wlast;            // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_wlast -> subsys_hps:f2sdram_adapter_axi4_sub_wlast
	wire    [3:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awregion;         // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awregion -> subsys_hps:f2sdram_adapter_axi4_sub_awregion
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_buser;            // subsys_hps:f2sdram_adapter_axi4_sub_buser -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_buser
	wire    [1:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rresp;            // subsys_hps:f2sdram_adapter_axi4_sub_rresp -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rresp
	wire    [4:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awid;             // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awid -> subsys_hps:f2sdram_adapter_axi4_sub_awid
	wire    [4:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bid;              // subsys_hps:f2sdram_adapter_axi4_sub_bid -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_bid
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bvalid;           // subsys_hps:f2sdram_adapter_axi4_sub_bvalid -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_bvalid
	wire    [2:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awsize;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awsize -> subsys_hps:f2sdram_adapter_axi4_sub_awsize
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awvalid;          // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_awvalid -> subsys_hps:f2sdram_adapter_axi4_sub_awvalid
	wire    [7:0] mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_aruser;           // mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_aruser -> subsys_hps:f2sdram_adapter_axi4_sub_aruser
	wire          mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rvalid;           // subsys_hps:f2sdram_adapter_axi4_sub_rvalid -> mm_interconnect_3:subsys_hps_f2sdram_adapter_axi4_sub_rvalid
	wire    [7:0] rf_capture_memory_wuser;                                                // rf_capture:wuser -> mm_interconnect_4:rf_capture_memory_wuser
	wire    [1:0] rf_capture_memory_awburst;                                              // rf_capture:awburst -> mm_interconnect_4:rf_capture_memory_awburst
	wire    [7:0] rf_capture_memory_arlen;                                                // rf_capture:arlen -> mm_interconnect_4:rf_capture_memory_arlen
	wire    [3:0] rf_capture_memory_arqos;                                                // rf_capture:arqos -> mm_interconnect_4:rf_capture_memory_arqos
	wire    [7:0] rf_capture_memory_awuser;                                               // rf_capture:awuser -> mm_interconnect_4:rf_capture_memory_awuser
	wire   [31:0] rf_capture_memory_wstrb;                                                // rf_capture:wstrb -> mm_interconnect_4:rf_capture_memory_wstrb
	wire          rf_capture_memory_wready;                                               // mm_interconnect_4:rf_capture_memory_wready -> rf_capture:wready
	wire    [4:0] rf_capture_memory_rid;                                                  // mm_interconnect_4:rf_capture_memory_rid -> rf_capture:rid
	wire          rf_capture_memory_rready;                                               // rf_capture:rready -> mm_interconnect_4:rf_capture_memory_rready
	wire    [7:0] rf_capture_memory_awlen;                                                // rf_capture:awlen -> mm_interconnect_4:rf_capture_memory_awlen
	wire    [3:0] rf_capture_memory_awqos;                                                // rf_capture:awqos -> mm_interconnect_4:rf_capture_memory_awqos
	wire    [3:0] rf_capture_memory_arcache;                                              // rf_capture:arcache -> mm_interconnect_4:rf_capture_memory_arcache
	wire   [31:0] rf_capture_memory_araddr;                                               // rf_capture:araddr -> mm_interconnect_4:rf_capture_memory_araddr
	wire          rf_capture_memory_wvalid;                                               // rf_capture:wvalid -> mm_interconnect_4:rf_capture_memory_wvalid
	wire    [2:0] rf_capture_memory_arprot;                                               // rf_capture:arprot -> mm_interconnect_4:rf_capture_memory_arprot
	wire          rf_capture_memory_arvalid;                                              // rf_capture:arvalid -> mm_interconnect_4:rf_capture_memory_arvalid
	wire    [2:0] rf_capture_memory_awprot;                                               // rf_capture:awprot -> mm_interconnect_4:rf_capture_memory_awprot
	wire  [255:0] rf_capture_memory_wdata;                                                // rf_capture:wdata -> mm_interconnect_4:rf_capture_memory_wdata
	wire    [4:0] rf_capture_memory_arid;                                                 // rf_capture:arid -> mm_interconnect_4:rf_capture_memory_arid
	wire    [3:0] rf_capture_memory_awcache;                                              // rf_capture:awcache -> mm_interconnect_4:rf_capture_memory_awcache
	wire          rf_capture_memory_arlock;                                               // rf_capture:arlock -> mm_interconnect_4:rf_capture_memory_arlock
	wire          rf_capture_memory_awlock;                                               // rf_capture:awlock -> mm_interconnect_4:rf_capture_memory_awlock
	wire   [31:0] rf_capture_memory_awaddr;                                               // rf_capture:awaddr -> mm_interconnect_4:rf_capture_memory_awaddr
	wire          rf_capture_memory_arready;                                              // mm_interconnect_4:rf_capture_memory_arready -> rf_capture:arready
	wire    [1:0] rf_capture_memory_bresp;                                                // mm_interconnect_4:rf_capture_memory_bresp -> rf_capture:bresp
	wire  [255:0] rf_capture_memory_rdata;                                                // mm_interconnect_4:rf_capture_memory_rdata -> rf_capture:rdata
	wire    [1:0] rf_capture_memory_arburst;                                              // rf_capture:arburst -> mm_interconnect_4:rf_capture_memory_arburst
	wire          rf_capture_memory_awready;                                              // mm_interconnect_4:rf_capture_memory_awready -> rf_capture:awready
	wire    [2:0] rf_capture_memory_arsize;                                               // rf_capture:arsize -> mm_interconnect_4:rf_capture_memory_arsize
	wire          rf_capture_memory_rlast;                                                // mm_interconnect_4:rf_capture_memory_rlast -> rf_capture:rlast
	wire          rf_capture_memory_bready;                                               // rf_capture:bready -> mm_interconnect_4:rf_capture_memory_bready
	wire          rf_capture_memory_wlast;                                                // rf_capture:wlast -> mm_interconnect_4:rf_capture_memory_wlast
	wire    [1:0] rf_capture_memory_rresp;                                                // mm_interconnect_4:rf_capture_memory_rresp -> rf_capture:rresp
	wire    [4:0] rf_capture_memory_awid;                                                 // rf_capture:awid -> mm_interconnect_4:rf_capture_memory_awid
	wire    [4:0] rf_capture_memory_bid;                                                  // mm_interconnect_4:rf_capture_memory_bid -> rf_capture:bid
	wire          rf_capture_memory_bvalid;                                               // mm_interconnect_4:rf_capture_memory_bvalid -> rf_capture:bvalid
	wire    [7:0] rf_capture_memory_aruser;                                               // rf_capture:aruser -> mm_interconnect_4:rf_capture_memory_aruser
	wire          rf_capture_memory_rvalid;                                               // mm_interconnect_4:rf_capture_memory_rvalid -> rf_capture:rvalid
	wire    [2:0] rf_capture_memory_awsize;                                               // rf_capture:awsize -> mm_interconnect_4:rf_capture_memory_awsize
	wire          rf_capture_memory_awvalid;                                              // rf_capture:awvalid -> mm_interconnect_4:rf_capture_memory_awvalid
	wire    [7:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_ruser;    // ace5lite_cache_coherency_translator_0:s_axi_ruser -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_ruser
	wire    [7:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wuser;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wuser -> ace5lite_cache_coherency_translator_0:s_axi_wuser
	wire    [1:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awburst;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awburst -> ace5lite_cache_coherency_translator_0:s_axi_awburst
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arregion; // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arregion -> ace5lite_cache_coherency_translator_0:s_axi_arregion
	wire    [7:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arlen;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arlen -> ace5lite_cache_coherency_translator_0:s_axi_arlen
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arqos;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arqos -> ace5lite_cache_coherency_translator_0:s_axi_arqos
	wire   [31:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wstrb;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wstrb -> ace5lite_cache_coherency_translator_0:s_axi_wstrb
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wready;   // ace5lite_cache_coherency_translator_0:s_axi_wready -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wready
	wire    [4:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rid;      // ace5lite_cache_coherency_translator_0:s_axi_rid -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rid
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rready;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rready -> ace5lite_cache_coherency_translator_0:s_axi_rready
	wire    [7:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awlen;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awlen -> ace5lite_cache_coherency_translator_0:s_axi_awlen
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awqos;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awqos -> ace5lite_cache_coherency_translator_0:s_axi_awqos
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arcache;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arcache -> ace5lite_cache_coherency_translator_0:s_axi_arcache
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wvalid;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wvalid -> ace5lite_cache_coherency_translator_0:s_axi_wvalid
	wire   [31:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_araddr;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_araddr -> ace5lite_cache_coherency_translator_0:s_axi_araddr
	wire    [2:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arprot;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arprot -> ace5lite_cache_coherency_translator_0:s_axi_arprot
	wire    [2:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awprot;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awprot -> ace5lite_cache_coherency_translator_0:s_axi_awprot
	wire  [255:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wdata;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wdata -> ace5lite_cache_coherency_translator_0:s_axi_wdata
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arvalid;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arvalid -> ace5lite_cache_coherency_translator_0:s_axi_arvalid
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awcache;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awcache -> ace5lite_cache_coherency_translator_0:s_axi_awcache
	wire    [4:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arid;     // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arid -> ace5lite_cache_coherency_translator_0:s_axi_arid
	wire    [0:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arlock;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arlock -> ace5lite_cache_coherency_translator_0:s_axi_arlock
	wire    [0:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awlock;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awlock -> ace5lite_cache_coherency_translator_0:s_axi_awlock
	wire   [31:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awaddr;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awaddr -> ace5lite_cache_coherency_translator_0:s_axi_awaddr
	wire    [1:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_bresp;    // ace5lite_cache_coherency_translator_0:s_axi_bresp -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_bresp
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arready;  // ace5lite_cache_coherency_translator_0:s_axi_arready -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arready
	wire  [255:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rdata;    // ace5lite_cache_coherency_translator_0:s_axi_rdata -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rdata
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awready;  // ace5lite_cache_coherency_translator_0:s_axi_awready -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awready
	wire    [1:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arburst;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arburst -> ace5lite_cache_coherency_translator_0:s_axi_arburst
	wire    [2:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_arsize;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_arsize -> ace5lite_cache_coherency_translator_0:s_axi_arsize
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_bready;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_bready -> ace5lite_cache_coherency_translator_0:s_axi_bready
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rlast;    // ace5lite_cache_coherency_translator_0:s_axi_rlast -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rlast
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_wlast;    // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_wlast -> ace5lite_cache_coherency_translator_0:s_axi_wlast
	wire    [3:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awregion; // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awregion -> ace5lite_cache_coherency_translator_0:s_axi_awregion
	wire    [7:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_buser;    // ace5lite_cache_coherency_translator_0:s_axi_buser -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_buser
	wire    [1:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rresp;    // ace5lite_cache_coherency_translator_0:s_axi_rresp -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rresp
	wire    [4:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awid;     // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awid -> ace5lite_cache_coherency_translator_0:s_axi_awid
	wire    [4:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_bid;      // ace5lite_cache_coherency_translator_0:s_axi_bid -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_bid
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_bvalid;   // ace5lite_cache_coherency_translator_0:s_axi_bvalid -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_bvalid
	wire    [2:0] mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awsize;   // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awsize -> ace5lite_cache_coherency_translator_0:s_axi_awsize
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_awvalid;  // mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_awvalid -> ace5lite_cache_coherency_translator_0:s_axi_awvalid
	wire          mm_interconnect_4_ace5lite_cache_coherency_translator_0_s_axi_rvalid;   // ace5lite_cache_coherency_translator_0:s_axi_rvalid -> mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_rvalid
	wire          irq_mapper_receiver0_irq;                                               // rf_capture:irq -> irq_mapper:receiver0_irq
	wire    [0:0] rf_capture_irq_cdc_receiver_irq;                                        // irq_mapper:sender_irq -> rf_capture_irq_cdc:receiver_irq
	wire          rf_capture_bus_reset_reset;                                             // rf_capture:bridge_reset -> [irq_mapper:reset, rst_controller_001:reset_in0]
	wire          irq_mapper_001_receiver0_irq;                                           // subsys_periph:button_pio_irq_irq -> irq_mapper_001:receiver0_irq
	wire          irq_mapper_001_receiver1_irq;                                           // subsys_periph:dipsw_pio_irq_irq -> irq_mapper_001:receiver1_irq
	wire          irq_mapper_001_receiver2_irq;                                           // rf_capture_irq_cdc:sender_irq -> irq_mapper_001:receiver2_irq
	wire   [31:0] subsys_hps_f2h_irq0_in_irq;                                             // irq_mapper_001:sender_irq -> subsys_hps:f2h_irq0_in_irq
	wire          rst_controller_reset_out_reset;                                         // rst_controller:reset_out -> [analog_writer:reset, rf_reset_join:reset]
	wire          rst_controller_001_reset_out_reset;                                     // rst_controller_001:reset_out -> [mm_interconnect_1:rf_capture_csr_agent_rsp_fifo_clk_reset_reset_bridge_in_reset_reset, mm_interconnect_1:rf_capture_csr_translator_reset_reset_bridge_in_reset_reset, rf_capture_irq_cdc:receiver_reset]
	wire          rst_controller_002_reset_out_reset;                                     // rst_controller_002:reset_out -> [mm_interconnect_0:replay_loader_payload_agent_rsp_fifo_clk_reset_reset_bridge_in_reset_reset, mm_interconnect_0:subsys_hps_hps2fpga_translator_clk_reset_reset_bridge_in_reset_reset, mm_interconnect_1:analog_writer_bridge_reset_reset_bridge_in_reset_reset, mm_interconnect_1:subsys_hps_lwhps2fpga_translator_clk_reset_reset_bridge_in_reset_reset, mm_interconnect_3:analog_writer_memory_translator_clk_reset_reset_bridge_in_reset_reset, mm_interconnect_4:ace5lite_cache_coherency_translator_0_s_axi_translator_clk_reset_reset_bridge_in_reset_reset, rf_capture_irq_cdc:sender_reset]
	wire          rst_controller_003_reset_out_reset;                                     // rst_controller_003:reset_out -> mm_interconnect_4:rf_capture_memory_translator_clk_reset_reset_bridge_in_reset_reset
	wire          rf_capture_dma_bus_reset_reset;                                         // rf_capture:dma_bridge_reset -> rst_controller_003:reset_in0

	// ace5lite_cache_coherency_translator_0 removed: rf_capture shares f2sdram via f2sdram_write_arb.

	qsys_top_analog_writer_5 analog_writer (.fast_clk(audio_fast_clk),
		.clk              (clk_100_out_clk_clk),                             //   input,    width = 1,          clock.clk
		.core_clk         (analog_core_clock_clk),                           //   input,    width = 1,     core_clock.clk
		.pixel_clk        (analog_pixel_clock_clk),                          //   input,    width = 1,    pixel_clock.clk
		.reset            (rst_controller_reset_out_reset),                  //   input,    width = 1,          reset.reset
		.bridge_reset     (replay_loader_bus_reset_reset),                   //   input,    width = 1,   bridge_reset.reset
		.csr_address      (mm_interconnect_1_analog_writer_csr_address),     //   input,    width = 6,            csr.address
		.csr_read         (mm_interconnect_1_analog_writer_csr_read),        //   input,    width = 1,               .read
		.csr_write        (mm_interconnect_1_analog_writer_csr_write),       //   input,    width = 1,               .write
		.csr_writedata    (mm_interconnect_1_analog_writer_csr_writedata),   //   input,   width = 32,               .writedata
		.csr_byteenable   (mm_interconnect_1_analog_writer_csr_byteenable),  //   input,    width = 4,               .byteenable
		.csr_readdata     (mm_interconnect_1_analog_writer_csr_readdata),    //  output,   width = 32,               .readdata
		.csr_waitrequest  (mm_interconnect_1_analog_writer_csr_waitrequest), //  output,    width = 1,               .waitrequest
		.rf_valid         (analog_rf_rf_valid),                              //   input,    width = 1,             rf.rf_valid
		.rf_good          (analog_rf_rf_good),                               //   input,    width = 1,               .rf_good
		.rf_last          (analog_rf_rf_last),                               //   input,    width = 1,               .rf_last
		.rf_break         (analog_rf_rf_break),                              //   input,    width = 1,               .rf_break
		.rf_sample        (analog_rf_rf_sample),                             //   input,   width = 10,               .rf_sample
		.front_ready      (analog_status_front_ready),                       //  output,    width = 1,         status.front_ready
		.fault            (analog_status_fault),                             //  output,    width = 1,               .fault
		.quiesced         (analog_status_quiesced),                          //  output,    width = 1,               .quiesced
		.fault_code       (analog_status_fault_code),                        //  output,    width = 4,               .fault_code
		.video_done       (analog_video_timing_video_done),                  //   input,    width = 1,   video_timing.video_done
		.edge_valid       (analog_video_timing_edge_valid),                  //   input,    width = 1,               .edge_valid
		.edge_good        (analog_video_timing_edge_good),                   //   input,    width = 1,               .edge_good
		.edge_locked      (analog_video_timing_edge_locked),                 //   input,    width = 1,               .edge_locked
		.edge_rf          (analog_video_timing_edge_rf),                     //   input,   width = 64,               .edge_rf
		.edge_phase       (analog_video_timing_edge_phase),                  //   input,    width = 8,               .edge_phase
		.field_valid      (analog_video_timing_field_valid),                 //   input,    width = 1,               .field_valid
		.field_good       (analog_video_timing_field_good),                  //   input,    width = 1,               .field_good
		.field_rf         (analog_video_timing_field_rf),                    //   input,   width = 64,               .field_rf
		.signal_lost      (analog_display_timing_signal_lost),               //   input,    width = 1, display_timing.signal_lost
		.display_idle     (analog_display_timing_display_idle),              //   input,    width = 1,               .display_idle
		.display_start    (analog_display_timing_display_start),             //   input,    width = 1,               .display_start
		.hdmi_de          (analog_display_timing_hdmi_de),                   //   input,    width = 1,               .hdmi_de
		.display_parity   (analog_display_timing_display_parity),            //   input,    width = 1,               .display_parity
		.display_rf       (analog_display_timing_display_rf),                //   input,   width = 64,               .display_rf
		.warm_request_n   (rf_reset_join_audio_reset_req),                   //   input,    width = 1,     warm_reset.reset_req
		.warm_ack_n       (analog_writer_warm_reset_reset_ack),              //  output,    width = 1,               .reset_ack
		.replay_request_n (analog_writer_replay_reset_reset_req),            //  output,    width = 1,   replay_reset.reset_req
		.replay_ack_n     (replay_loader_warm_reset_reset_ack),              //   input,    width = 1,               .reset_ack
		.araddr           (analog_writer_memory_araddr),                     //  output,   width = 32,         memory.araddr
		.arlen            (analog_writer_memory_arlen),                      //  output,    width = 8,               .arlen
		.arsize           (analog_writer_memory_arsize),                     //  output,    width = 3,               .arsize
		.arburst          (analog_writer_memory_arburst),                    //  output,    width = 2,               .arburst
		.arid             (analog_writer_memory_arid),                       //  output,    width = 5,               .arid
		.arcache          (analog_writer_memory_arcache),                    //  output,    width = 4,               .arcache
		.arqos            (analog_writer_memory_arqos),                      //  output,    width = 4,               .arqos
		.arprot           (analog_writer_memory_arprot),                     //  output,    width = 3,               .arprot
		.arlock           (analog_writer_memory_arlock),                     //  output,    width = 1,               .arlock
		.aruser           (analog_writer_memory_aruser),                     //  output,    width = 8,               .aruser
		.arvalid          (analog_writer_memory_arvalid),                    //  output,    width = 1,               .arvalid
		.arready          (analog_writer_memory_arready),                    //   input,    width = 1,               .arready
		.rdata            (analog_writer_memory_rdata),                      //   input,  width = 256,               .rdata
		.rid              (analog_writer_memory_rid),                        //   input,    width = 5,               .rid
		.rresp            (analog_writer_memory_rresp),                      //   input,    width = 2,               .rresp
		.rlast            (analog_writer_memory_rlast),                      //   input,    width = 1,               .rlast
		.rvalid           (analog_writer_memory_rvalid),                     //   input,    width = 1,               .rvalid
		.rready           (analog_writer_memory_rready),                     //  output,    width = 1,               .rready
		.awaddr           (analog_writer_memory_awaddr),                     //  output,   width = 32,               .awaddr
		.awlen            (analog_writer_memory_awlen),                      //  output,    width = 8,               .awlen
		.awsize           (analog_writer_memory_awsize),                     //  output,    width = 3,               .awsize
		.awburst          (analog_writer_memory_awburst),                    //  output,    width = 2,               .awburst
		.awid             (analog_writer_memory_awid),                       //  output,    width = 5,               .awid
		.awcache          (analog_writer_memory_awcache),                    //  output,    width = 4,               .awcache
		.awqos            (analog_writer_memory_awqos),                      //  output,    width = 4,               .awqos
		.awprot           (analog_writer_memory_awprot),                     //  output,    width = 3,               .awprot
		.awlock           (analog_writer_memory_awlock),                     //  output,    width = 1,               .awlock
		.awuser           (analog_writer_memory_awuser),                     //  output,    width = 8,               .awuser
		.awvalid          (analog_writer_memory_awvalid),                    //  output,    width = 1,               .awvalid
		.awready          (analog_writer_memory_awready),                    //   input,    width = 1,               .awready
		.wdata            (analog_writer_memory_wdata),                      //  output,  width = 256,               .wdata
		.wstrb            (analog_writer_memory_wstrb),                      //  output,   width = 32,               .wstrb
		.wuser            (analog_writer_memory_wuser),                      //  output,    width = 8,               .wuser
		.wlast            (analog_writer_memory_wlast),                      //  output,    width = 1,               .wlast
		.wvalid           (analog_writer_memory_wvalid),                     //  output,    width = 1,               .wvalid
		.wready           (analog_writer_memory_wready),                     //   input,    width = 1,               .wready
		.bid              (analog_writer_memory_bid),                        //   input,    width = 5,               .bid
		.bresp            (analog_writer_memory_bresp),                      //   input,    width = 2,               .bresp
		.bvalid           (analog_writer_memory_bvalid),                     //   input,    width = 1,               .bvalid
		.bready           (analog_writer_memory_bready),                     //  output,    width = 1,               .bready
		.observer_epoch   (analog_observer_epoch),                           //  output,   width = 64,       observer.epoch
		.observer_active  (analog_observer_active),                          //  output,    width = 1,               .active
		.observer_reset   (analog_observer_reset),                           //  output,    width = 1,               .reset
		.probe_snapshot   (audio_startup_probe_snapshot),                    //   input,  width = 259,  startup_probe.snapshot
		.probe_cycles     (audio_startup_probe_cycles)                       //  output,   width = 64,               .cycles
	);

	qsys_top_audio_csr_3 audio_csr (
		.clk             (clk_100_out_clk_clk),                         //   input,   width = 1,    clock.clk
		.reset           (replay_loader_bus_reset_reset),               //   input,   width = 1,    reset.reset
		.csr_address     (mm_interconnect_1_audio_csr_csr_address),     //   input,   width = 5,      csr.address
		.csr_read        (mm_interconnect_1_audio_csr_csr_read),        //   input,   width = 1,         .read
		.csr_write       (mm_interconnect_1_audio_csr_csr_write),       //   input,   width = 1,         .write
		.csr_writedata   (mm_interconnect_1_audio_csr_csr_writedata),   //   input,  width = 32,         .writedata
		.csr_byteenable  (mm_interconnect_1_audio_csr_csr_byteenable),  //   input,   width = 4,         .byteenable
		.csr_readdata    (mm_interconnect_1_audio_csr_csr_readdata),    //  output,  width = 32,         .readdata
		.csr_waitrequest (mm_interconnect_1_audio_csr_csr_waitrequest), //  output,   width = 1,         .waitrequest
		.out_address     (audio_csr_address),                           //  output,   width = 5, external.address
		.out_read        (audio_csr_read),                              //  output,   width = 1,         .read
		.out_write       (audio_csr_write),                             //  output,   width = 1,         .write
		.out_writedata   (audio_csr_writedata),                         //  output,  width = 32,         .writedata
		.out_byteenable  (audio_csr_byteenable),                        //  output,   width = 4,         .byteenable
		.out_readdata    (audio_csr_readdata),                          //   input,  width = 32,         .readdata
		.out_waitrequest (audio_csr_waitrequest),                       //   input,   width = 1,         .waitrequest
		.out_reset       (audio_csr_reset)                              //  output,   width = 1,         .reset
	);

	clk_100 clk_100 (
		.in_clk  (clk_100_clk),         //   input,  width = 1,  in_clk.clk
		.out_clk (clk_100_out_clk_clk)  //  output,  width = 1, out_clk.clk
	);

	qsys_top_replay_loader_0 replay_loader (
		.cpu_clk             (clk_100_out_clk_clk),                                 //   input,    width = 1,        clock.clk
		.mem_clk             (stream_memory_clock_clk),                             //   input,    width = 1, memory_clock.clk
		.reset               (~rst_in_out_reset_reset),                             //   input,    width = 1,        reset.reset
		.mem_reset           (stream_memory_reset_reset),                           //   input,    width = 1, memory_reset.reset
		.hps_reset           (subsys_hps_h2f_reset_reset),                          //   input,    width = 1,    hps_reset.reset
		.bus_reset           (replay_loader_bus_reset_reset),                       //  output,    width = 1,    bus_reset.reset
		.address             (mm_interconnect_1_replay_loader_csr_address),         //   input,    width = 4,          csr.address
		.read                (mm_interconnect_1_replay_loader_csr_read),            //   input,    width = 1,             .read
		.write               (mm_interconnect_1_replay_loader_csr_write),           //   input,    width = 1,             .write
		.writedata           (mm_interconnect_1_replay_loader_csr_writedata),       //   input,   width = 32,             .writedata
		.byteenable          (mm_interconnect_1_replay_loader_csr_byteenable),      //   input,    width = 4,             .byteenable
		.readdata            (mm_interconnect_1_replay_loader_csr_readdata),        //  output,   width = 32,             .readdata
		.waitrequest         (mm_interconnect_1_replay_loader_csr_waitrequest),     //  output,    width = 1,             .waitrequest
		.payload_address     (mm_interconnect_0_replay_loader_payload_address),     //   input,    width = 8,      payload.address
		.payload_write       (mm_interconnect_0_replay_loader_payload_write),       //   input,    width = 1,             .write
		.payload_writedata   (mm_interconnect_0_replay_loader_payload_writedata),   //   input,  width = 128,             .writedata
		.payload_byteenable  (mm_interconnect_0_replay_loader_payload_byteenable),  //   input,   width = 16,             .byteenable
		.payload_waitrequest (mm_interconnect_0_replay_loader_payload_waitrequest), //  output,    width = 1,             .waitrequest
		.desc_valid          (stream_command_desc_valid),                           //  output,    width = 1,       stream.desc_valid
		.desc_ready          (stream_command_desc_ready),                           //   input,    width = 1,             .desc_ready
		.desc_sequence       (stream_command_desc_sequence),                        //  output,   width = 64,             .desc_sequence
		.desc_words          (stream_command_desc_words),                           //  output,   width = 32,             .desc_words
		.desc_last           (stream_command_desc_last),                            //  output,    width = 1,             .desc_last
		.data_valid          (stream_command_data_valid),                           //  output,    width = 1,             .data_valid
		.data_ready          (stream_command_data_ready),                           //   input,    width = 1,             .data_ready
		.data                (stream_command_data),                                 //  output,  width = 256,             .data
		.start_valid         (stream_command_start_valid),                          //  output,    width = 1,             .start_valid
		.abort_epoch         (stream_command_abort_epoch),                          //  output,    width = 1,             .abort_epoch
		.epoch_reset         (stream_command_epoch_reset),                          //  output,    width = 1,             .epoch_reset
		.restart_safe        (stream_command_restart_safe),                         //   input,    width = 1,             .restart_safe
		.restart_ack         (stream_command_restart_ack),                          //   input,    width = 1,             .restart_ack
		.sealed              (stream_command_sealed),                               //   input,    width = 1,             .sealed
		.sealed_sequence     (stream_command_sealed_sequence),                      //   input,   width = 64,             .sealed_sequence
		.memory_fault        (stream_command_memory_fault),                         //   input,    width = 1,             .memory_fault
		.transactions_idle   (stream_command_transactions_idle),                    //   input,    width = 1,             .transactions_idle
		.memory_done         (stream_command_memory_done),                          //   input,    width = 1,             .memory_done
		.fault               (stream_status_fault),                                 //  output,    width = 1,       status.fault
		.quarantined         (stream_status_quarantined),                           //  output,    width = 1,             .quarantined
		.warm_request_n      (analog_writer_replay_reset_reset_req),                //   input,    width = 1,   warm_reset.reset_req
		.warm_ack_n          (replay_loader_warm_reset_reset_ack)                   //  output,    width = 1,             .reset_ack
	);

	qsys_top_rf_capture rf_capture (
		.clk              (rf_capture_clock_bridge_out_clk_clk),          //   input,    width = 1,         clock.clk
		.reset            (rf_capture_reset_reset),                       //   input,    width = 1,         reset.reset
		.hps_reset        (replay_loader_bus_reset_reset),                //   input,    width = 1,     hps_reset.reset
		.bridge_reset     (rf_capture_bus_reset_reset),                   //  output,    width = 1,     bus_reset.reset
		.csr_address      (mm_interconnect_1_rf_capture_csr_address),     //   input,    width = 7,           csr.address
		.csr_read         (mm_interconnect_1_rf_capture_csr_read),        //   input,    width = 1,              .read
		.csr_write        (mm_interconnect_1_rf_capture_csr_write),       //   input,    width = 1,              .write
		.csr_writedata    (mm_interconnect_1_rf_capture_csr_writedata),   //   input,   width = 32,              .writedata
		.csr_byteenable   (mm_interconnect_1_rf_capture_csr_byteenable),  //   input,    width = 4,              .byteenable
		.csr_readdata     (mm_interconnect_1_rf_capture_csr_readdata),    //  output,   width = 32,              .readdata
		.csr_waitrequest  (mm_interconnect_1_rf_capture_csr_waitrequest), //  output,    width = 1,              .waitrequest
		.irq              (irq_mapper_receiver0_irq),                     //  output,    width = 1,     interrupt.irq
		.dma_clk          (clk_100_out_clk_clk),                          //   input,    width = 1,     dma_clock.clk
		.dma_bridge_reset (rf_capture_dma_bus_reset_reset),               //  output,    width = 1, dma_bus_reset.reset
		.araddr           (rf_capture_memory_araddr),                     //  output,   width = 32,        memory.araddr
		.arlen            (rf_capture_memory_arlen),                      //  output,    width = 8,              .arlen
		.arsize           (rf_capture_memory_arsize),                     //  output,    width = 3,              .arsize
		.arburst          (rf_capture_memory_arburst),                    //  output,    width = 2,              .arburst
		.arid             (rf_capture_memory_arid),                       //  output,    width = 5,              .arid
		.arcache          (rf_capture_memory_arcache),                    //  output,    width = 4,              .arcache
		.arqos            (rf_capture_memory_arqos),                      //  output,    width = 4,              .arqos
		.arprot           (rf_capture_memory_arprot),                     //  output,    width = 3,              .arprot
		.arlock           (rf_capture_memory_arlock),                     //  output,    width = 1,              .arlock
		.aruser           (rf_capture_memory_aruser),                     //  output,    width = 8,              .aruser
		.arvalid          (rf_capture_memory_arvalid),                    //  output,    width = 1,              .arvalid
		.arready          (rf_capture_memory_arready),                    //   input,    width = 1,              .arready
		.rdata            (rf_capture_memory_rdata),                      //   input,  width = 256,              .rdata
		.rid              (rf_capture_memory_rid),                        //   input,    width = 5,              .rid
		.rresp            (rf_capture_memory_rresp),                      //   input,    width = 2,              .rresp
		.rlast            (rf_capture_memory_rlast),                      //   input,    width = 1,              .rlast
		.rvalid           (rf_capture_memory_rvalid),                     //   input,    width = 1,              .rvalid
		.rready           (rf_capture_memory_rready),                     //  output,    width = 1,              .rready
		.awaddr           (rf_capture_memory_awaddr),                     //  output,   width = 32,              .awaddr
		.awlen            (rf_capture_memory_awlen),                      //  output,    width = 8,              .awlen
		.awsize           (rf_capture_memory_awsize),                     //  output,    width = 3,              .awsize
		.awburst          (rf_capture_memory_awburst),                    //  output,    width = 2,              .awburst
		.awid             (rf_capture_memory_awid),                       //  output,    width = 5,              .awid
		.awcache          (rf_capture_memory_awcache),                    //  output,    width = 4,              .awcache
		.awqos            (rf_capture_memory_awqos),                      //  output,    width = 4,              .awqos
		.awprot           (rf_capture_memory_awprot),                     //  output,    width = 3,              .awprot
		.awlock           (rf_capture_memory_awlock),                     //  output,    width = 1,              .awlock
		.awuser           (rf_capture_memory_awuser),                     //  output,    width = 8,              .awuser
		.awvalid          (rf_capture_memory_awvalid),                    //  output,    width = 1,              .awvalid
		.awready          (rf_capture_memory_awready),                    //   input,    width = 1,              .awready
		.wdata            (rf_capture_memory_wdata),                      //  output,  width = 256,              .wdata
		.wstrb            (rf_capture_memory_wstrb),                      //  output,   width = 32,              .wstrb
		.wuser            (rf_capture_memory_wuser),                      //  output,    width = 8,              .wuser
		.wlast            (rf_capture_memory_wlast),                      //  output,    width = 1,              .wlast
		.wvalid           (rf_capture_memory_wvalid),                     //  output,    width = 1,              .wvalid
		.wready           (rf_capture_memory_wready),                     //   input,    width = 1,              .wready
		.bid              (rf_capture_memory_bid),                        //   input,    width = 5,              .bid
		.bresp            (rf_capture_memory_bresp),                      //   input,    width = 2,              .bresp
		.bvalid           (rf_capture_memory_bvalid),                     //   input,    width = 1,              .bvalid
		.bready           (rf_capture_memory_bready),                     //  output,    width = 1,              .bready
		.request_n        (rf_reset_join_capture_reset_req),              //   input,    width = 1,    warm_reset.reset_req
		.reset_ack_n      (rf_capture_warm_reset_reset_ack),              //  output,    width = 1,              .reset_ack
		.stopped          (rf_capture_quarantine_stopped),                //  output,    width = 1,    quarantine.stopped
		.read_observation (rf_capture_quarantine_read_observation),       //  output,    width = 1,              .read_observation
		.bridge_fault     (rf_capture_quarantine_bridge_fault),           //  output,    width = 1,              .bridge_fault
		.recorder_reset   (rf_capture_quarantine_recorder_reset),         //  output,    width = 1,              .recorder_reset
		.capturing        (rf_capture_status_capturing),                  //  output,    width = 1,        status.capturing
		.active           (rf_capture_status_active),                     //  output,    width = 1,              .active
		.session_done     (rf_capture_status_session_done),               //  output,    width = 1,              .session_done
		.samples_seen     (rf_capture_status_samples_seen),               //  output,   width = 64,              .samples_seen
		.samples_dropped  (rf_capture_status_samples_dropped),            //  output,   width = 64,              .samples_dropped
		.sample_valid     (rf_capture_samples_valid),                     //   input,    width = 1,       samples.valid
		.sample_data      (rf_capture_samples_data),                      //   input,   width = 10,              .data
		.source_ok        (rf_capture_samples_source_ok),                 //   input,    width = 1,              .source_ok
		.source_fault     (rf_capture_samples_source_fault),              //   input,    width = 1,              .source_fault
		.sample_index     (rf_capture_samples_sample_index)               //   input,   width = 64,              .sample_index
	);

	assign rf_capture_clock_bridge_out_clk_clk = rf_capture_clock_clk;

	ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) rf_capture_irq_cdc (
		.clk      (clk_100_out_clk_clk),
		.async_in (rf_capture_irq_cdc_receiver_irq),
		.sync_out (irq_mapper_001_receiver2_irq)
	);

	qsys_top_rf_reset_join rf_reset_join (
		.clk               (clk_100_out_clk_clk),                           //   input,  width = 1,    clock.clk
		.reset             (rst_controller_reset_out_reset),                //   input,  width = 1,    reset.reset
		.request_n         (subsys_hps_h2f_warm_reset_handshake_reset_req), //   input,  width = 1, upstream.reset_req
		.ack_n             (rf_reset_join_upstream_reset_ack),              //  output,  width = 1,         .reset_ack
		.audio_request_n   (rf_reset_join_audio_reset_req),                 //  output,  width = 1,    audio.reset_req
		.audio_ack_n       (analog_writer_warm_reset_reset_ack),            //   input,  width = 1,         .reset_ack
		.capture_request_n (rf_reset_join_capture_reset_req),               //  output,  width = 1,  capture.reset_req
		.capture_ack_n     (rf_capture_warm_reset_reset_ack)                //   input,  width = 1,         .reset_ack
	);

	rst_in rst_in (
		.in_reset_n  (reset_reset_n),          //   input,  width = 1,  in_reset.reset_n
		.out_reset_n (rst_in_out_reset_reset)  //  output,  width = 1, out_reset.reset_n
	);

	user_rst_clkgate_0 user_rst_clkgate_0 (
		.ninit_done (ninit_done_ninit_done)  //  output,  width = 1, ninit_done.ninit_done
	);

	hps_subsys subsys_hps (
		.h2f_reset_reset                       (subsys_hps_h2f_reset_reset),                                     //  output,    width = 1,                 h2f_reset.reset
		.hps2fpga_clk_clk                      (clk_100_out_clk_clk),                                            //   input,    width = 1,              hps2fpga_clk.clk
		.hps2fpga_rst_reset                    (replay_loader_bus_reset_reset),                                  //   input,    width = 1,              hps2fpga_rst.reset
		.hps2fpga_awid                         (subsys_hps_hps2fpga_awid),                                       //  output,    width = 4,                  hps2fpga.awid
		.hps2fpga_awaddr                       (subsys_hps_hps2fpga_awaddr),                                     //  output,   width = 38,                          .awaddr
		.hps2fpga_awlen                        (subsys_hps_hps2fpga_awlen),                                      //  output,    width = 8,                          .awlen
		.hps2fpga_awsize                       (subsys_hps_hps2fpga_awsize),                                     //  output,    width = 3,                          .awsize
		.hps2fpga_awburst                      (subsys_hps_hps2fpga_awburst),                                    //  output,    width = 2,                          .awburst
		.hps2fpga_awlock                       (subsys_hps_hps2fpga_awlock),                                     //  output,    width = 1,                          .awlock
		.hps2fpga_awcache                      (subsys_hps_hps2fpga_awcache),                                    //  output,    width = 4,                          .awcache
		.hps2fpga_awprot                       (subsys_hps_hps2fpga_awprot),                                     //  output,    width = 3,                          .awprot
		.hps2fpga_awvalid                      (subsys_hps_hps2fpga_awvalid),                                    //  output,    width = 1,                          .awvalid
		.hps2fpga_awready                      (subsys_hps_hps2fpga_awready),                                    //   input,    width = 1,                          .awready
		.hps2fpga_wdata                        (subsys_hps_hps2fpga_wdata),                                      //  output,  width = 128,                          .wdata
		.hps2fpga_wstrb                        (subsys_hps_hps2fpga_wstrb),                                      //  output,   width = 16,                          .wstrb
		.hps2fpga_wlast                        (subsys_hps_hps2fpga_wlast),                                      //  output,    width = 1,                          .wlast
		.hps2fpga_wvalid                       (subsys_hps_hps2fpga_wvalid),                                     //  output,    width = 1,                          .wvalid
		.hps2fpga_wready                       (subsys_hps_hps2fpga_wready),                                     //   input,    width = 1,                          .wready
		.hps2fpga_bid                          (subsys_hps_hps2fpga_bid),                                        //   input,    width = 4,                          .bid
		.hps2fpga_bresp                        (subsys_hps_hps2fpga_bresp),                                      //   input,    width = 2,                          .bresp
		.hps2fpga_bvalid                       (subsys_hps_hps2fpga_bvalid),                                     //   input,    width = 1,                          .bvalid
		.hps2fpga_bready                       (subsys_hps_hps2fpga_bready),                                     //  output,    width = 1,                          .bready
		.hps2fpga_arid                         (subsys_hps_hps2fpga_arid),                                       //  output,    width = 4,                          .arid
		.hps2fpga_araddr                       (subsys_hps_hps2fpga_araddr),                                     //  output,   width = 38,                          .araddr
		.hps2fpga_arlen                        (subsys_hps_hps2fpga_arlen),                                      //  output,    width = 8,                          .arlen
		.hps2fpga_arsize                       (subsys_hps_hps2fpga_arsize),                                     //  output,    width = 3,                          .arsize
		.hps2fpga_arburst                      (subsys_hps_hps2fpga_arburst),                                    //  output,    width = 2,                          .arburst
		.hps2fpga_arlock                       (subsys_hps_hps2fpga_arlock),                                     //  output,    width = 1,                          .arlock
		.hps2fpga_arcache                      (subsys_hps_hps2fpga_arcache),                                    //  output,    width = 4,                          .arcache
		.hps2fpga_arprot                       (subsys_hps_hps2fpga_arprot),                                     //  output,    width = 3,                          .arprot
		.hps2fpga_arvalid                      (subsys_hps_hps2fpga_arvalid),                                    //  output,    width = 1,                          .arvalid
		.hps2fpga_arready                      (subsys_hps_hps2fpga_arready),                                    //   input,    width = 1,                          .arready
		.hps2fpga_rid                          (subsys_hps_hps2fpga_rid),                                        //   input,    width = 4,                          .rid
		.hps2fpga_rdata                        (subsys_hps_hps2fpga_rdata),                                      //   input,  width = 128,                          .rdata
		.hps2fpga_rresp                        (subsys_hps_hps2fpga_rresp),                                      //   input,    width = 2,                          .rresp
		.hps2fpga_rlast                        (subsys_hps_hps2fpga_rlast),                                      //   input,    width = 1,                          .rlast
		.hps2fpga_rvalid                       (subsys_hps_hps2fpga_rvalid),                                     //   input,    width = 1,                          .rvalid
		.hps2fpga_rready                       (subsys_hps_hps2fpga_rready),                                     //  output,    width = 1,                          .rready
		.lwhps2fpga_clk_clk                    (clk_100_out_clk_clk),                                            //   input,    width = 1,            lwhps2fpga_clk.clk
		.lwhps2fpga_rst_reset                  (replay_loader_bus_reset_reset),                                  //   input,    width = 1,            lwhps2fpga_rst.reset
		.lwhps2fpga_awid                       (subsys_hps_lwhps2fpga_awid),                                     //  output,    width = 4,                lwhps2fpga.awid
		.lwhps2fpga_awaddr                     (subsys_hps_lwhps2fpga_awaddr),                                   //  output,   width = 29,                          .awaddr
		.lwhps2fpga_awlen                      (subsys_hps_lwhps2fpga_awlen),                                    //  output,    width = 8,                          .awlen
		.lwhps2fpga_awsize                     (subsys_hps_lwhps2fpga_awsize),                                   //  output,    width = 3,                          .awsize
		.lwhps2fpga_awburst                    (subsys_hps_lwhps2fpga_awburst),                                  //  output,    width = 2,                          .awburst
		.lwhps2fpga_awlock                     (subsys_hps_lwhps2fpga_awlock),                                   //  output,    width = 1,                          .awlock
		.lwhps2fpga_awcache                    (subsys_hps_lwhps2fpga_awcache),                                  //  output,    width = 4,                          .awcache
		.lwhps2fpga_awprot                     (subsys_hps_lwhps2fpga_awprot),                                   //  output,    width = 3,                          .awprot
		.lwhps2fpga_awvalid                    (subsys_hps_lwhps2fpga_awvalid),                                  //  output,    width = 1,                          .awvalid
		.lwhps2fpga_awready                    (subsys_hps_lwhps2fpga_awready),                                  //   input,    width = 1,                          .awready
		.lwhps2fpga_wdata                      (subsys_hps_lwhps2fpga_wdata),                                    //  output,   width = 32,                          .wdata
		.lwhps2fpga_wstrb                      (subsys_hps_lwhps2fpga_wstrb),                                    //  output,    width = 4,                          .wstrb
		.lwhps2fpga_wlast                      (subsys_hps_lwhps2fpga_wlast),                                    //  output,    width = 1,                          .wlast
		.lwhps2fpga_wvalid                     (subsys_hps_lwhps2fpga_wvalid),                                   //  output,    width = 1,                          .wvalid
		.lwhps2fpga_wready                     (subsys_hps_lwhps2fpga_wready),                                   //   input,    width = 1,                          .wready
		.lwhps2fpga_bid                        (subsys_hps_lwhps2fpga_bid),                                      //   input,    width = 4,                          .bid
		.lwhps2fpga_bresp                      (subsys_hps_lwhps2fpga_bresp),                                    //   input,    width = 2,                          .bresp
		.lwhps2fpga_bvalid                     (subsys_hps_lwhps2fpga_bvalid),                                   //   input,    width = 1,                          .bvalid
		.lwhps2fpga_bready                     (subsys_hps_lwhps2fpga_bready),                                   //  output,    width = 1,                          .bready
		.lwhps2fpga_arid                       (subsys_hps_lwhps2fpga_arid),                                     //  output,    width = 4,                          .arid
		.lwhps2fpga_araddr                     (subsys_hps_lwhps2fpga_araddr),                                   //  output,   width = 29,                          .araddr
		.lwhps2fpga_arlen                      (subsys_hps_lwhps2fpga_arlen),                                    //  output,    width = 8,                          .arlen
		.lwhps2fpga_arsize                     (subsys_hps_lwhps2fpga_arsize),                                   //  output,    width = 3,                          .arsize
		.lwhps2fpga_arburst                    (subsys_hps_lwhps2fpga_arburst),                                  //  output,    width = 2,                          .arburst
		.lwhps2fpga_arlock                     (subsys_hps_lwhps2fpga_arlock),                                   //  output,    width = 1,                          .arlock
		.lwhps2fpga_arcache                    (subsys_hps_lwhps2fpga_arcache),                                  //  output,    width = 4,                          .arcache
		.lwhps2fpga_arprot                     (subsys_hps_lwhps2fpga_arprot),                                   //  output,    width = 3,                          .arprot
		.lwhps2fpga_arvalid                    (subsys_hps_lwhps2fpga_arvalid),                                  //  output,    width = 1,                          .arvalid
		.lwhps2fpga_arready                    (subsys_hps_lwhps2fpga_arready),                                  //   input,    width = 1,                          .arready
		.lwhps2fpga_rid                        (subsys_hps_lwhps2fpga_rid),                                      //   input,    width = 4,                          .rid
		.lwhps2fpga_rdata                      (subsys_hps_lwhps2fpga_rdata),                                    //   input,   width = 32,                          .rdata
		.lwhps2fpga_rresp                      (subsys_hps_lwhps2fpga_rresp),                                    //   input,    width = 2,                          .rresp
		.lwhps2fpga_rlast                      (subsys_hps_lwhps2fpga_rlast),                                    //   input,    width = 1,                          .rlast
		.lwhps2fpga_rvalid                     (subsys_hps_lwhps2fpga_rvalid),                                   //   input,    width = 1,                          .rvalid
		.lwhps2fpga_rready                     (subsys_hps_lwhps2fpga_rready),                                   //  output,    width = 1,                          .rready
		.h2f_warm_reset_handshake_reset_req    (subsys_hps_h2f_warm_reset_handshake_reset_req),                  //  output,    width = 1,  h2f_warm_reset_handshake.reset_req
		.h2f_warm_reset_handshake_reset_ack    (rf_reset_join_upstream_reset_ack),                               //   input,    width = 1,                          .reset_ack
		.hps_io_hps_osc_clk                    (hps_io_hps_osc_clk),                                             //   input,    width = 1,                    hps_io.hps_osc_clk
		.hps_io_sdmmc_data0                    (hps_io_sdmmc_data0),                                             //   inout,    width = 1,                          .sdmmc_data0
		.hps_io_sdmmc_data1                    (hps_io_sdmmc_data1),                                             //   inout,    width = 1,                          .sdmmc_data1
		.hps_io_sdmmc_cclk                     (hps_io_sdmmc_cclk),                                              //  output,    width = 1,                          .sdmmc_cclk
		.hps_io_sdmmc_data2                    (hps_io_sdmmc_data2),                                             //   inout,    width = 1,                          .sdmmc_data2
		.hps_io_sdmmc_data3                    (hps_io_sdmmc_data3),                                             //   inout,    width = 1,                          .sdmmc_data3
		.hps_io_sdmmc_cmd                      (hps_io_sdmmc_cmd),                                               //   inout,    width = 1,                          .sdmmc_cmd
		.hps_io_usb0_clk                       (hps_io_usb0_clk),                                                //   input,    width = 1,                          .usb0_clk
		.hps_io_usb0_stp                       (hps_io_usb0_stp),                                                //  output,    width = 1,                          .usb0_stp
		.hps_io_usb0_dir                       (hps_io_usb0_dir),                                                //   input,    width = 1,                          .usb0_dir
		.hps_io_usb0_data0                     (hps_io_usb0_data0),                                              //   inout,    width = 1,                          .usb0_data0
		.hps_io_usb0_data1                     (hps_io_usb0_data1),                                              //   inout,    width = 1,                          .usb0_data1
		.hps_io_usb0_nxt                       (hps_io_usb0_nxt),                                                //   input,    width = 1,                          .usb0_nxt
		.hps_io_usb0_data2                     (hps_io_usb0_data2),                                              //   inout,    width = 1,                          .usb0_data2
		.hps_io_usb0_data3                     (hps_io_usb0_data3),                                              //   inout,    width = 1,                          .usb0_data3
		.hps_io_usb0_data4                     (hps_io_usb0_data4),                                              //   inout,    width = 1,                          .usb0_data4
		.hps_io_usb0_data5                     (hps_io_usb0_data5),                                              //   inout,    width = 1,                          .usb0_data5
		.hps_io_usb0_data6                     (hps_io_usb0_data6),                                              //   inout,    width = 1,                          .usb0_data6
		.hps_io_usb0_data7                     (hps_io_usb0_data7),                                              //   inout,    width = 1,                          .usb0_data7
		.hps_io_emac0_tx_clk                   (hps_io_emac0_tx_clk),                                            //  output,    width = 1,                          .emac0_tx_clk
		.hps_io_emac0_tx_ctl                   (hps_io_emac0_tx_ctl),                                            //  output,    width = 1,                          .emac0_tx_ctl
		.hps_io_emac0_rx_clk                   (hps_io_emac0_rx_clk),                                            //   input,    width = 1,                          .emac0_rx_clk
		.hps_io_emac0_rx_ctl                   (hps_io_emac0_rx_ctl),                                            //   input,    width = 1,                          .emac0_rx_ctl
		.hps_io_emac0_txd0                     (hps_io_emac0_txd0),                                              //  output,    width = 1,                          .emac0_txd0
		.hps_io_emac0_txd1                     (hps_io_emac0_txd1),                                              //  output,    width = 1,                          .emac0_txd1
		.hps_io_emac0_rxd0                     (hps_io_emac0_rxd0),                                              //   input,    width = 1,                          .emac0_rxd0
		.hps_io_emac0_rxd1                     (hps_io_emac0_rxd1),                                              //   input,    width = 1,                          .emac0_rxd1
		.hps_io_emac0_txd2                     (hps_io_emac0_txd2),                                              //  output,    width = 1,                          .emac0_txd2
		.hps_io_emac0_txd3                     (hps_io_emac0_txd3),                                              //  output,    width = 1,                          .emac0_txd3
		.hps_io_emac0_rxd2                     (hps_io_emac0_rxd2),                                              //   input,    width = 1,                          .emac0_rxd2
		.hps_io_emac0_rxd3                     (hps_io_emac0_rxd3),                                              //   input,    width = 1,                          .emac0_rxd3
		.hps_io_mdio0_mdio                     (hps_io_mdio0_mdio),                                              //   inout,    width = 1,                          .mdio0_mdio
		.hps_io_mdio0_mdc                      (hps_io_mdio0_mdc),                                               //  output,    width = 1,                          .mdio0_mdc
		.hps_io_uart1_tx                       (hps_io_uart1_tx),                                                //  output,    width = 1,                          .uart1_tx
		.hps_io_uart1_rx                       (hps_io_uart1_rx),                                                //   input,    width = 1,                          .uart1_rx
		.hps_io_i2c1_sda                       (hps_io_i2c1_sda),                                                //   inout,    width = 1,                          .i2c1_sda
		.hps_io_i2c1_scl                       (hps_io_i2c1_scl),                                                //   inout,    width = 1,                          .i2c1_scl
		.hps_io_gpio28                         (hps_io_gpio28),                                                  //   inout,    width = 1,                          .gpio28
		.hps_io_gpio34                         (hps_io_gpio34),                                                  //   inout,    width = 1,                          .gpio34
		.hps_io_gpio40                         (hps_io_gpio40),                                                  //   inout,    width = 1,                          .gpio40
		.hps_io_gpio41                         (hps_io_gpio41),                                                  //   inout,    width = 1,                          .gpio41
		.f2h_irq1_in_irq                       (f2h_irq1_in_irq),                                                //   input,   width = 32,               f2h_irq1_in.irq
		.f2h_irq0_in_irq                       (subsys_hps_f2h_irq0_in_irq),                                     //   input,   width = 32,               f2h_irq0_in.irq
		.f2sdram_clk_clk                       (clk_100_out_clk_clk),                                            //   input,    width = 1,               f2sdram_clk.clk
		.f2sdram_rst_reset                     (replay_loader_bus_reset_reset),                                  //   input,    width = 1,               f2sdram_rst.reset
		.emif_hps_emif_mem_0_mem_cs            (emif_hps_emif_mem_0_mem_cs),                                     //  output,    width = 1,       emif_hps_emif_mem_0.mem_cs
		.emif_hps_emif_mem_0_mem_ca            (emif_hps_emif_mem_0_mem_ca),                                     //  output,    width = 6,                          .mem_ca
		.emif_hps_emif_mem_0_mem_cke           (emif_hps_emif_mem_0_mem_cke),                                    //  output,    width = 1,                          .mem_cke
		.emif_hps_emif_mem_0_mem_dq            (emif_hps_emif_mem_0_mem_dq),                                     //   inout,   width = 32,                          .mem_dq
		.emif_hps_emif_mem_0_mem_dqs_t         (emif_hps_emif_mem_0_mem_dqs_t),                                  //   inout,    width = 4,                          .mem_dqs_t
		.emif_hps_emif_mem_0_mem_dqs_c         (emif_hps_emif_mem_0_mem_dqs_c),                                  //   inout,    width = 4,                          .mem_dqs_c
		.emif_hps_emif_mem_0_mem_dmi           (emif_hps_emif_mem_0_mem_dmi),                                    //   inout,    width = 4,                          .mem_dmi
		.emif_hps_emif_mem_ck_0_mem_ck_t       (emif_hps_emif_mem_ck_0_mem_ck_t),                                //  output,    width = 1,    emif_hps_emif_mem_ck_0.mem_ck_t
		.emif_hps_emif_mem_ck_0_mem_ck_c       (emif_hps_emif_mem_ck_0_mem_ck_c),                                //  output,    width = 1,                          .mem_ck_c
		.emif_hps_emif_mem_reset_n_mem_reset_n (emif_hps_emif_mem_reset_n_mem_reset_n),                          //  output,    width = 1, emif_hps_emif_mem_reset_n.mem_reset_n
		.emif_hps_emif_oct_0_oct_rzqin         (emif_hps_emif_oct_0_oct_rzqin),                                  //   input,    width = 1,       emif_hps_emif_oct_0.oct_rzqin
		.emif_hps_emif_ref_clk_clk             (emif_hps_emif_ref_clk_0_clk),                                    //   input,    width = 1,     emif_hps_emif_ref_clk.clk
		.f2sdram_adapter_clk_clk               (clk_100_out_clk_clk),                                            //   input,    width = 1,       f2sdram_adapter_clk.clk
		.f2sdram_adapter_rst_reset             (replay_loader_bus_reset_reset),                                  //   input,    width = 1,       f2sdram_adapter_rst.reset
		.f2sdram_adapter_axi4_sub_araddr       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_araddr),   //   input,   width = 32,  f2sdram_adapter_axi4_sub.araddr
		.f2sdram_adapter_axi4_sub_arburst      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arburst),  //   input,    width = 2,                          .arburst
		.f2sdram_adapter_axi4_sub_arcache      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arcache),  //   input,    width = 4,                          .arcache
		.f2sdram_adapter_axi4_sub_arid         (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arid),     //   input,    width = 5,                          .arid
		.f2sdram_adapter_axi4_sub_arlen        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlen),    //   input,    width = 8,                          .arlen
		.f2sdram_adapter_axi4_sub_arlock       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlock),   //   input,    width = 1,                          .arlock
		.f2sdram_adapter_axi4_sub_arprot       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arprot),   //   input,    width = 3,                          .arprot
		.f2sdram_adapter_axi4_sub_arqos        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arqos),    //   input,    width = 4,                          .arqos
		.f2sdram_adapter_axi4_sub_arready      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arready),  //  output,    width = 1,                          .arready
		.f2sdram_adapter_axi4_sub_arsize       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arsize),   //   input,    width = 3,                          .arsize
		.f2sdram_adapter_axi4_sub_arvalid      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arvalid),  //   input,    width = 1,                          .arvalid
		.f2sdram_adapter_axi4_sub_awaddr       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awaddr),   //   input,   width = 32,                          .awaddr
		.f2sdram_adapter_axi4_sub_awburst      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awburst),  //   input,    width = 2,                          .awburst
		.f2sdram_adapter_axi4_sub_awcache      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awcache),  //   input,    width = 4,                          .awcache
		.f2sdram_adapter_axi4_sub_awid         (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awid),     //   input,    width = 5,                          .awid
		.f2sdram_adapter_axi4_sub_awlen        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlen),    //   input,    width = 8,                          .awlen
		.f2sdram_adapter_axi4_sub_awlock       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlock),   //   input,    width = 1,                          .awlock
		.f2sdram_adapter_axi4_sub_awprot       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awprot),   //   input,    width = 3,                          .awprot
		.f2sdram_adapter_axi4_sub_awqos        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awqos),    //   input,    width = 4,                          .awqos
		.f2sdram_adapter_axi4_sub_awready      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awready),  //  output,    width = 1,                          .awready
		.f2sdram_adapter_axi4_sub_awsize       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awsize),   //   input,    width = 3,                          .awsize
		.f2sdram_adapter_axi4_sub_awvalid      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awvalid),  //   input,    width = 1,                          .awvalid
		.f2sdram_adapter_axi4_sub_bid          (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bid),      //  output,    width = 5,                          .bid
		.f2sdram_adapter_axi4_sub_bready       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bready),   //   input,    width = 1,                          .bready
		.f2sdram_adapter_axi4_sub_bresp        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bresp),    //  output,    width = 2,                          .bresp
		.f2sdram_adapter_axi4_sub_bvalid       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bvalid),   //  output,    width = 1,                          .bvalid
		.f2sdram_adapter_axi4_sub_rdata        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rdata),    //  output,  width = 256,                          .rdata
		.f2sdram_adapter_axi4_sub_rid          (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rid),      //  output,    width = 5,                          .rid
		.f2sdram_adapter_axi4_sub_rlast        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rlast),    //  output,    width = 1,                          .rlast
		.f2sdram_adapter_axi4_sub_rready       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rready),   //   input,    width = 1,                          .rready
		.f2sdram_adapter_axi4_sub_rresp        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rresp),    //  output,    width = 2,                          .rresp
		.f2sdram_adapter_axi4_sub_rvalid       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rvalid),   //  output,    width = 1,                          .rvalid
		.f2sdram_adapter_axi4_sub_wdata        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wdata),    //   input,  width = 256,                          .wdata
		.f2sdram_adapter_axi4_sub_wlast        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wlast),    //   input,    width = 1,                          .wlast
		.f2sdram_adapter_axi4_sub_wready       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wready),   //  output,    width = 1,                          .wready
		.f2sdram_adapter_axi4_sub_wstrb        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wstrb),    //   input,   width = 32,                          .wstrb
		.f2sdram_adapter_axi4_sub_wvalid       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wvalid),   //   input,    width = 1,                          .wvalid
		.f2sdram_adapter_axi4_sub_aruser       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_aruser),   //   input,    width = 8,                          .aruser
		.f2sdram_adapter_axi4_sub_awuser       (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awuser),   //   input,    width = 8,                          .awuser
		.f2sdram_adapter_axi4_sub_wuser        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wuser),    //   input,    width = 8,                          .wuser
		.f2sdram_adapter_axi4_sub_buser        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_buser),    //  output,    width = 8,                          .buser
		.f2sdram_adapter_axi4_sub_arregion     (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arregion), //   input,    width = 4,                          .arregion
		.f2sdram_adapter_axi4_sub_ruser        (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_ruser),    //  output,    width = 8,                          .ruser
		.f2sdram_adapter_axi4_sub_awregion     (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awregion)  //   input,    width = 4,                          .awregion
	);

	peripheral_subsys subsys_periph (
		.button_pio_external_connection_export (button_pio_external_connection_export),                     //   input,   width = 4, button_pio_external_connection.export
		.button_pio_irq_irq                    (irq_mapper_001_receiver0_irq),                              //  output,   width = 1,                 button_pio_irq.irq
		.dipsw_pio_external_connection_export  (dipsw_pio_external_connection_export),                      //   input,   width = 4,  dipsw_pio_external_connection.export
		.dipsw_pio_irq_irq                     (irq_mapper_001_receiver1_irq),                              //  output,   width = 1,                  dipsw_pio_irq.irq
		.led_pio_external_connection_in_port   (led_pio_external_connection_in_port),                       //   input,   width = 3,    led_pio_external_connection.in_port
		.led_pio_external_connection_out_port  (led_pio_external_connection_out_port),                      //  output,   width = 3,                               .out_port
		.pb_cpu_0_s0_waitrequest               (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_waitrequest),   //  output,   width = 1,                    pb_cpu_0_s0.waitrequest
		.pb_cpu_0_s0_readdata                  (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdata),      //  output,  width = 32,                               .readdata
		.pb_cpu_0_s0_readdatavalid             (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdatavalid), //  output,   width = 1,                               .readdatavalid
		.pb_cpu_0_s0_burstcount                (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_burstcount),    //   input,   width = 1,                               .burstcount
		.pb_cpu_0_s0_writedata                 (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_writedata),     //   input,  width = 32,                               .writedata
		.pb_cpu_0_s0_address                   (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_address),       //   input,  width = 17,                               .address
		.pb_cpu_0_s0_write                     (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_write),         //   input,   width = 1,                               .write
		.pb_cpu_0_s0_read                      (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_read),          //   input,   width = 1,                               .read
		.pb_cpu_0_s0_byteenable                (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_byteenable),    //   input,   width = 4,                               .byteenable
		.pb_cpu_0_s0_debugaccess               (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_debugaccess),   //   input,   width = 1,                               .debugaccess
		.clk_clk                               (clk_100_out_clk_clk),                                       //   input,   width = 1,                            clk.clk
		.reset_reset_n                         (~replay_loader_bus_reset_reset)                             //   input,   width = 1,                          reset.reset_n
	);

	axi4_replay_payload_bridge mm_interconnect_0 (
		.clk            (clk_100_out_clk_clk),
		.reset          (rst_controller_002_reset_out_reset),
		.s_awid         (subsys_hps_hps2fpga_awid),
		.s_awaddr       (subsys_hps_hps2fpga_awaddr),
		.s_awlen        (subsys_hps_hps2fpga_awlen),
		.s_awsize       (subsys_hps_hps2fpga_awsize),
		.s_awburst      (subsys_hps_hps2fpga_awburst),
		.s_awlock       (subsys_hps_hps2fpga_awlock),
		.s_awcache      (subsys_hps_hps2fpga_awcache),
		.s_awprot       (subsys_hps_hps2fpga_awprot),
		.s_awvalid      (subsys_hps_hps2fpga_awvalid),
		.s_awready      (subsys_hps_hps2fpga_awready),
		.s_wdata        (subsys_hps_hps2fpga_wdata),
		.s_wstrb        (subsys_hps_hps2fpga_wstrb),
		.s_wlast        (subsys_hps_hps2fpga_wlast),
		.s_wvalid       (subsys_hps_hps2fpga_wvalid),
		.s_wready       (subsys_hps_hps2fpga_wready),
		.s_bid          (subsys_hps_hps2fpga_bid),
		.s_bresp        (subsys_hps_hps2fpga_bresp),
		.s_bvalid       (subsys_hps_hps2fpga_bvalid),
		.s_bready       (subsys_hps_hps2fpga_bready),
		.s_arid         (subsys_hps_hps2fpga_arid),
		.s_araddr       (subsys_hps_hps2fpga_araddr),
		.s_arlen        (subsys_hps_hps2fpga_arlen),
		.s_arsize       (subsys_hps_hps2fpga_arsize),
		.s_arburst      (subsys_hps_hps2fpga_arburst),
		.s_arlock       (subsys_hps_hps2fpga_arlock),
		.s_arcache      (subsys_hps_hps2fpga_arcache),
		.s_arprot       (subsys_hps_hps2fpga_arprot),
		.s_arvalid      (subsys_hps_hps2fpga_arvalid),
		.s_arready      (subsys_hps_hps2fpga_arready),
		.s_rid          (subsys_hps_hps2fpga_rid),
		.s_rdata        (subsys_hps_hps2fpga_rdata),
		.s_rresp        (subsys_hps_hps2fpga_rresp),
		.s_rlast        (subsys_hps_hps2fpga_rlast),
		.s_rvalid       (subsys_hps_hps2fpga_rvalid),
		.s_rready       (subsys_hps_hps2fpga_rready),
		.avm_address    (mm_interconnect_0_replay_loader_payload_address),
		.avm_write      (mm_interconnect_0_replay_loader_payload_write),
		.avm_writedata  (mm_interconnect_0_replay_loader_payload_writedata),
		.avm_byteenable (mm_interconnect_0_replay_loader_payload_byteenable),
		.avm_waitrequest(mm_interconnect_0_replay_loader_payload_waitrequest)
	);

	axi4_lwhps_csr_bridge mm_interconnect_1 (
		.clk                (clk_100_out_clk_clk),
		.reset              (rst_controller_002_reset_out_reset),
		.rf_clk             (rf_capture_clock_bridge_out_clk_clk),
		.rf_reset           (rst_controller_001_reset_out_reset),
		.s_awid             (subsys_hps_lwhps2fpga_awid),
		.s_awaddr           (subsys_hps_lwhps2fpga_awaddr),
		.s_awlen            (subsys_hps_lwhps2fpga_awlen),
		.s_awsize           (subsys_hps_lwhps2fpga_awsize),
		.s_awburst          (subsys_hps_lwhps2fpga_awburst),
		.s_awlock           (subsys_hps_lwhps2fpga_awlock),
		.s_awcache          (subsys_hps_lwhps2fpga_awcache),
		.s_awprot           (subsys_hps_lwhps2fpga_awprot),
		.s_awvalid          (subsys_hps_lwhps2fpga_awvalid),
		.s_awready          (subsys_hps_lwhps2fpga_awready),
		.s_wdata            (subsys_hps_lwhps2fpga_wdata),
		.s_wstrb            (subsys_hps_lwhps2fpga_wstrb),
		.s_wlast            (subsys_hps_lwhps2fpga_wlast),
		.s_wvalid           (subsys_hps_lwhps2fpga_wvalid),
		.s_wready           (subsys_hps_lwhps2fpga_wready),
		.s_bid              (subsys_hps_lwhps2fpga_bid),
		.s_bresp            (subsys_hps_lwhps2fpga_bresp),
		.s_bvalid           (subsys_hps_lwhps2fpga_bvalid),
		.s_bready           (subsys_hps_lwhps2fpga_bready),
		.s_arid             (subsys_hps_lwhps2fpga_arid),
		.s_araddr           (subsys_hps_lwhps2fpga_araddr),
		.s_arlen            (subsys_hps_lwhps2fpga_arlen),
		.s_arsize           (subsys_hps_lwhps2fpga_arsize),
		.s_arburst          (subsys_hps_lwhps2fpga_arburst),
		.s_arlock           (subsys_hps_lwhps2fpga_arlock),
		.s_arcache          (subsys_hps_lwhps2fpga_arcache),
		.s_arprot           (subsys_hps_lwhps2fpga_arprot),
		.s_arvalid          (subsys_hps_lwhps2fpga_arvalid),
		.s_arready          (subsys_hps_lwhps2fpga_arready),
		.s_rid              (subsys_hps_lwhps2fpga_rid),
		.s_rdata            (subsys_hps_lwhps2fpga_rdata),
		.s_rresp            (subsys_hps_lwhps2fpga_rresp),
		.s_rlast            (subsys_hps_lwhps2fpga_rlast),
		.s_rvalid           (subsys_hps_lwhps2fpga_rvalid),
		.s_rready           (subsys_hps_lwhps2fpga_rready),
		.periph_address     (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_address),
		.periph_write       (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_write),
		.periph_read        (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_read),
		.periph_writedata   (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_writedata),
		.periph_burstcount  (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_burstcount),
		.periph_byteenable  (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_byteenable),
		.periph_debugaccess (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_debugaccess),
		.periph_readdata    (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdata),
		.periph_readdatavalid(mm_interconnect_1_subsys_periph_pb_cpu_0_s0_readdatavalid),
		.periph_waitrequest (mm_interconnect_1_subsys_periph_pb_cpu_0_s0_waitrequest),
		.replay_address     (mm_interconnect_1_replay_loader_csr_address),
		.replay_write       (mm_interconnect_1_replay_loader_csr_write),
		.replay_read        (mm_interconnect_1_replay_loader_csr_read),
		.replay_writedata   (mm_interconnect_1_replay_loader_csr_writedata),
		.replay_byteenable  (mm_interconnect_1_replay_loader_csr_byteenable),
		.replay_readdata    (mm_interconnect_1_replay_loader_csr_readdata),
		.replay_waitrequest (mm_interconnect_1_replay_loader_csr_waitrequest),
		.analog_address     (mm_interconnect_1_analog_writer_csr_address),
		.analog_write       (mm_interconnect_1_analog_writer_csr_write),
		.analog_read        (mm_interconnect_1_analog_writer_csr_read),
		.analog_writedata   (mm_interconnect_1_analog_writer_csr_writedata),
		.analog_byteenable  (mm_interconnect_1_analog_writer_csr_byteenable),
		.analog_readdata    (mm_interconnect_1_analog_writer_csr_readdata),
		.analog_waitrequest (mm_interconnect_1_analog_writer_csr_waitrequest),
		.audio_address      (mm_interconnect_1_audio_csr_csr_address),
		.audio_write        (mm_interconnect_1_audio_csr_csr_write),
		.audio_read         (mm_interconnect_1_audio_csr_csr_read),
		.audio_writedata    (mm_interconnect_1_audio_csr_csr_writedata),
		.audio_byteenable   (mm_interconnect_1_audio_csr_csr_byteenable),
		.audio_readdata     (mm_interconnect_1_audio_csr_csr_readdata),
		.audio_waitrequest  (mm_interconnect_1_audio_csr_csr_waitrequest),
		.rf_address         (mm_interconnect_1_rf_capture_csr_address),
		.rf_write           (mm_interconnect_1_rf_capture_csr_write),
		.rf_read            (mm_interconnect_1_rf_capture_csr_read),
		.rf_writedata       (mm_interconnect_1_rf_capture_csr_writedata),
		.rf_byteenable      (mm_interconnect_1_rf_capture_csr_byteenable),
		.rf_readdata        (mm_interconnect_1_rf_capture_csr_readdata),
		.rf_waitrequest     (mm_interconnect_1_rf_capture_csr_waitrequest)
	);

	axi4_f2sdram_write_arb f2sdram_write_arb (
		.clk        (clk_100_out_clk_clk),
		.reset      (rst_controller_002_reset_out_reset),
		.s0_awaddr  (analog_writer_memory_awaddr),
		.s0_awlen   (analog_writer_memory_awlen),
		.s0_awsize  (analog_writer_memory_awsize),
		.s0_awburst (analog_writer_memory_awburst),
		.s0_awid    (analog_writer_memory_awid),
		.s0_awcache (analog_writer_memory_awcache),
		.s0_awqos   (analog_writer_memory_awqos),
		.s0_awprot  (analog_writer_memory_awprot),
		.s0_awlock  (analog_writer_memory_awlock),
		.s0_awuser  (analog_writer_memory_awuser),
		.s0_awvalid (analog_writer_memory_awvalid),
		.s0_awready (analog_writer_memory_awready),
		.s0_wdata   (analog_writer_memory_wdata),
		.s0_wstrb   (analog_writer_memory_wstrb),
		.s0_wuser   (analog_writer_memory_wuser),
		.s0_wlast   (analog_writer_memory_wlast),
		.s0_wvalid  (analog_writer_memory_wvalid),
		.s0_wready  (analog_writer_memory_wready),
		.s0_bid     (analog_writer_memory_bid),
		.s0_bresp   (analog_writer_memory_bresp),
		.s0_bvalid  (analog_writer_memory_bvalid),
		.s0_bready  (analog_writer_memory_bready),
		.s0_arready (analog_writer_memory_arready),
		.s0_rdata   (analog_writer_memory_rdata),
		.s0_rid     (analog_writer_memory_rid),
		.s0_rresp   (analog_writer_memory_rresp),
		.s0_rlast   (analog_writer_memory_rlast),
		.s0_rvalid  (analog_writer_memory_rvalid),
		.s1_awaddr  (rf_capture_memory_awaddr),
		.s1_awlen   (rf_capture_memory_awlen),
		.s1_awsize  (rf_capture_memory_awsize),
		.s1_awburst (rf_capture_memory_awburst),
		.s1_awid    (rf_capture_memory_awid),
		.s1_awcache (rf_capture_memory_awcache),
		.s1_awqos   (rf_capture_memory_awqos),
		.s1_awprot  (rf_capture_memory_awprot),
		.s1_awlock  (rf_capture_memory_awlock),
		.s1_awuser  (rf_capture_memory_awuser),
		.s1_awvalid (rf_capture_memory_awvalid),
		.s1_awready (rf_capture_memory_awready),
		.s1_wdata   (rf_capture_memory_wdata),
		.s1_wstrb   (rf_capture_memory_wstrb),
		.s1_wuser   (rf_capture_memory_wuser),
		.s1_wlast   (rf_capture_memory_wlast),
		.s1_wvalid  (rf_capture_memory_wvalid),
		.s1_wready  (rf_capture_memory_wready),
		.s1_bid     (rf_capture_memory_bid),
		.s1_bresp   (rf_capture_memory_bresp),
		.s1_bvalid  (rf_capture_memory_bvalid),
		.s1_bready  (rf_capture_memory_bready),
		.s1_arready (rf_capture_memory_arready),
		.s1_rdata   (rf_capture_memory_rdata),
		.s1_rid     (rf_capture_memory_rid),
		.s1_rresp   (rf_capture_memory_rresp),
		.s1_rlast   (rf_capture_memory_rlast),
		.s1_rvalid  (rf_capture_memory_rvalid),
		.m_awaddr   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awaddr),
		.m_awlen    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlen),
		.m_awsize   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awsize),
		.m_awburst  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awburst),
		.m_awid     (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awid),
		.m_awcache  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awcache),
		.m_awqos    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awqos),
		.m_awprot   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awprot),
		.m_awlock   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awlock),
		.m_awuser   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awuser),
		.m_awregion (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awregion),
		.m_awvalid  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awvalid),
		.m_awready  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_awready),
		.m_wdata    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wdata),
		.m_wstrb    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wstrb),
		.m_wuser    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wuser),
		.m_wlast    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wlast),
		.m_wvalid   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wvalid),
		.m_wready   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_wready),
		.m_bid      (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bid),
		.m_bresp    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bresp),
		.m_bvalid   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bvalid),
		.m_bready   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_bready),
		.m_araddr   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_araddr),
		.m_arlen    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlen),
		.m_arsize   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arsize),
		.m_arburst  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arburst),
		.m_arid     (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arid),
		.m_arcache  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arcache),
		.m_arqos    (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arqos),
		.m_arprot   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arprot),
		.m_arlock   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arlock),
		.m_aruser   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_aruser),
		.m_arregion (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arregion),
		.m_arvalid  (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_arvalid),
		.m_rready   (mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rready)
	);

	assign rf_capture_irq_cdc_receiver_irq = irq_mapper_receiver0_irq;

	assign subsys_hps_f2h_irq0_in_irq = {29'd0, irq_mapper_001_receiver2_irq, irq_mapper_001_receiver0_irq, irq_mapper_001_receiver1_irq};

	ipm_cdc_async_rst #(.RST_TYPE("ACTIVE_HIGH"), .NUM_STAGES(3)) rst_controller (
		.clk      (clk_100_out_clk_clk),
		.arst_in  (~rst_in_out_reset_reset),
		.srst_out (rst_controller_reset_out_reset)
	);

	ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(1)) rst_controller_001 (
		.clk      (rf_capture_clock_bridge_out_clk_clk),
		.async_in (rf_capture_bus_reset_reset),
		.sync_out (rst_controller_001_reset_out_reset)
	);

	ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(1)) rst_controller_002 (
		.clk      (clk_100_out_clk_clk),
		.async_in (replay_loader_bus_reset_reset),
		.sync_out (rst_controller_002_reset_out_reset)
	);

	// Preserve F2SDRAM read-return pins against synthesis sweeping (Agilex 5 tennm_sm_soc_mpfe legality).
	(* preserve, noprune *) reg hps_read_termination;
	always @(posedge clk_100_out_clk_clk)
		hps_read_termination <= ^{
			mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rvalid,
			mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rlast,
			mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rresp,
			mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rid,
			mm_interconnect_3_subsys_hps_f2sdram_adapter_axi4_sub_rdata
		};

endmodule
