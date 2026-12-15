# Additional 100 MHz HPS CSR / 310 MHz private-memory crossings.
# These bounds follow the installed vendor DCFIFO constraint pattern.
foreach fifo_name {commands acknowledgements} {
 set base "soc_inst|replay_loader|replay_loader|${fifo_name}|*"
 foreach direction {read write} {
  if {$direction eq "read"} {
   set launches [get_keepers -nowarn [format {%s|rdptr_g[*]} $base]]
   set stages [get_keepers -nowarn "${base}|ws_dgrp|*|dffe*"]
  } else {
   set launches [get_keepers -nowarn [format {%s|delayed_wrptr_g[*]} $base]]
   set stages [get_keepers -nowarn "${base}|rs_dgwp|*|dffe*"]
  }
  if {[get_collection_size $launches] != 5 || [get_collection_size $stages] < 5} {
   error "HPS replay FIFO endpoints missing: $fifo_name $direction"
  }
  set_max_skew -from $launches -to $stages 2.5
  if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
   set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
   set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  }
  post_message -type info "HPS_STREAM_CDC $fifo_name ${direction}: [get_collection_size $launches] launches, [get_collection_size $stages] stages"
 }
}
# Cut only asynchronous clear pins. The two release stages and their consumers
# remain timed; no blanket register or HPS clock-domain exception is introduced.
foreach chain {playback_epoch|mr playback_epoch|cr playback_epoch|cold_mr playback_epoch|cold_cr soc_inst|replay_loader|replay_loader|initial_release soc_inst|replay_loader|replay_loader|mem_epoch_release hps_initial soc_inst|replay_loader|replay_loader|cr soc_inst|replay_loader|replay_loader|hr soc_inst|replay_loader|replay_loader|wr} {
 set clear_pins [get_pins -compatibility_mode "${chain}|release_pipe*|clrn"]
 if {[get_collection_size $clear_pins] != 2} {error "Missing HPS reset release: $chain"}
 set_false_path -through $clear_pins
}
set cpu_clock [get_clocks {core_clock|core_pll_outclk2}]
set memory_clock [get_clocks {clocks|iopll_0_outclk0}]
if {[get_collection_size $cpu_clock] != 1 || [get_collection_size $memory_clock] != 1} {error "Missing HPS/memory clocks"}
set_clock_groups -asynchronous -group $cpu_clock -group $memory_clock
# Registered ACK enters the hard HPS asynchronous reset-handshake input.
# This endpoint is explicitly identified in the vendor HPS SDC; its global
# optional false-path switch remains disabled.
set ack [get_registers {soc_inst|rf_reset_join|rf_reset_join|ack_n}]
set ack_port [get_pins -compatibility_mode {*sundancemesa_hps_inst|f2s_pending_rst_ack}]
if {[get_collection_size $ack] != 1 || [get_collection_size $ack_port] != 1} {error "Missing warm-reset ACK endpoint"}
set_false_path -from $ack -through $ack_port

# Sticky completion crosses from the core; constrain only its first CPU stage.
set done_first [get_registers {soc_inst|replay_loader|replay_loader|done_sync[0]}]
if {[get_collection_size $done_first] != 1} {error "Missing stream done synchronizer"}
set_false_path -to $done_first

# Playback reset acknowledgement uses the vendor three-stage level synchronizer.
set epoch_first [get_registers {playback_epoch|observed_cdc|meta0}]
if {[get_collection_size $epoch_first] != 1} {error "Missing playback reset ACK synchronizer"}
set_false_path -to $epoch_first
# Observation and ACK cold resets now release through cold_cr/cold_mr above.
# Their consumer recovery/removal paths remain timed (no consumer clear cut).

# DCFIFO read_aclr_synch=ON contains its own asynchronous-assert/synchronous-
# release chain. The CPU-generated epoch reset is asynchronous to that chain.
# Cut ONLY its two asynchronous clear pins, not the chain's data/release paths
# or the FIFO consumers. Check exact endpoints so a changed IP cannot silently
# widen this exception. Write-side entry is already in the CPU/memory group.
set sample_reset_clears [get_pins -compatibility_mode {replay|samples|fifo|auto_generated|rdaclr|dffe7a[0]|clrn replay|samples|fifo|auto_generated|rdaclr|dffe8a[0]|clrn}]
if {[get_collection_size $sample_reset_clears] != 2} {error "Missing sample FIFO read reset synchronizer clear pins"}
set_false_path -through $sample_reset_clears
