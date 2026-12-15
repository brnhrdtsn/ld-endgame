// Reset only drained RF transport. EMIF, video AXI, HPS and HDMI stay alive.
// ACK requires clocked observation in both domains, including stopped-clock cases.
module rf_stream_epoch_reset(
 input wire clk,mem_clk,reset,epoch_reset,
 output wire local_reset,local_mem_reset,local_core_reset,
 output logic restart_ack
);
 assign local_reset=reset||epoch_reset;
 reset_sync mr(.clk(mem_clk),.async_reset(local_reset),.reset(local_mem_reset));
 reset_sync cr(.clk(clk),.async_reset(local_reset),.reset(local_core_reset));
 wire cold_mem_reset,cold_core_reset;
 reset_sync cold_mr(.clk(mem_clk),.async_reset(reset),.reset(cold_mem_reset));
 reset_sync cold_cr(.clk(clk),.async_reset(reset),.reset(cold_core_reset));
 logic core_observed;
 always_ff @(posedge clk or posedge cold_core_reset)
  if(cold_core_reset) core_observed<=0;else core_observed<=local_core_reset;
 // Vendor three-stage level synchronizer: no reset mux on its data path.
 // Initial value is zero; core_observed is held low during a cold reset.
 // The restart protocol waits for clocked assertion AND release, so an old
 // value cannot acknowledge a new epoch when either clock has stopped.
 wire observed;
 ipm_cdc_1clk_sync #(.NUM_STAGES(3),.INITIAL_VALUE(0)) observed_cdc(
  .clk(mem_clk),.async_in(core_observed),.sync_out(observed));
 always_ff @(posedge mem_clk or posedge cold_mem_reset)
  if(cold_mem_reset) restart_ack<=0;
  else if(local_mem_reset&&observed) restart_ack<=1;
  else if(!local_mem_reset&&!observed) restart_ack<=0;
endmodule
