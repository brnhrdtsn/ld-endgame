set analog_cpu [get_clocks {core_clock|core_pll_outclk2}]
set analog_core [get_clocks {core_clock|core_pll_outclk0}]
if {[get_collection_size $analog_cpu]!=1 || [get_collection_size $analog_core]!=1} {error "Missing ANALOG clocks"}
set_clock_groups -asynchronous -group $analog_cpu -group $analog_core
foreach fifo {soc_inst|analog_writer|analog_writer|analog_writer|stream|words soc_inst|analog_writer|analog_writer|analog_writer|stream|timing|crossing} {
 foreach direction {read write} {
  if {$direction eq "read"} {
   set launches [get_keepers -nowarn [format {*%s*|rdptr_g[*]} $fifo]]
   set stages [get_keepers -nowarn [format {*%s*|ws_dgrp|*|dffe*} $fifo]]
  } else {
   set launches [get_keepers -nowarn [format {*%s*|delayed_wrptr_g[*]} $fifo]]
   set stages [get_keepers -nowarn [format {*%s*|rs_dgwp|*|dffe*} $fifo]]
  }
  if {[get_collection_size $launches]!=5 || [get_collection_size $stages]<5} {error "Missing shared FIFO $fifo $direction"}
  set_max_skew -from $launches -to $stages 8.0
  if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
   set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
   set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  }
 }
 foreach side {rdaclr wraclr} {
  set pins [get_pins -compatibility_mode [format {*%s|fifo|auto_generated|%s|dffe*a[0]|clrn} $fifo $side]]
  if {[get_collection_size $pins]!=2} {error "Missing FIFO release $fifo $side"}
  set_false_path -through $pins
 }
}
foreach chain {soc_inst|analog_writer|analog_writer|analog_writer|core_release soc_inst|analog_writer|analog_writer|analog_writer|pixel_release soc_inst|analog_writer|analog_writer|analog_writer|bus_release} {
 set pins [get_pins -compatibility_mode "${chain}|release_pipe*|clrn"]
 if {[get_collection_size $pins]!=2} {error "Missing reset release $chain"}
 set_false_path -through $pins
}
# Bundled metadata is held stable before the reset-release/positive-ready handshake.
# Bound its physical arrival within one destination cycle. No arbitrary data-path cut.
if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
 set source [get_registers {soc_inst|analog_writer|analog_writer|analog_writer|session[*] soc_inst|analog_writer|analog_writer|analog_writer|epoch[*] soc_inst|analog_writer|analog_writer|analog_writer|origin[*]}]
 set destination [get_registers {soc_inst|analog_writer|analog_writer|analog_writer|core_session[*] soc_inst|analog_writer|analog_writer|analog_writer|epoch_meta[*] soc_inst|analog_writer|analog_writer|analog_writer|core_origin[*] soc_inst|analog_writer|analog_writer|analog_writer|pixel_meta[*]}]
 # Fitter may replicate a launch register (observed193 vs192 after synthesis).
 # Require every logical bit, and constrain ALL matches including replicas.
 foreach name {soc_inst|analog_writer|analog_writer|analog_writer|session soc_inst|analog_writer|analog_writer|analog_writer|epoch soc_inst|analog_writer|analog_writer|analog_writer|origin soc_inst|analog_writer|analog_writer|analog_writer|core_session soc_inst|analog_writer|analog_writer|analog_writer|epoch_meta soc_inst|analog_writer|analog_writer|analog_writer|core_epoch soc_inst|analog_writer|analog_writer|analog_writer|core_origin soc_inst|analog_writer|analog_writer|analog_writer|pixel_meta soc_inst|analog_writer|analog_writer|analog_writer|pixel_synced soc_inst|analog_writer|analog_writer|analog_writer|pixel_epoch} {
  for {set bit 0} {$bit<64} {incr bit} {
   if {[get_collection_size [get_registers [format {%s[%d]} $name $bit]]]<1} {error "Missing metadata bit $name $bit"}
  }
 }
 if {[get_collection_size $source]<192 || [get_collection_size $destination]<256} {error "Incomplete metadata bundle"}
 post_message -type info "SHARED_METADATA source=[get_collection_size $source] destination=[get_collection_size $destination] (including fitter replicas)"
 set_max_skew -from $source -to $destination 8.0
 set_net_delay -from $source -to $destination -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
}

# The hard HPS warm-request pin is asynchronous (vendor HPS SDC lines214-215).
# Cut ONLY its path into stage0; stage0->stage1 and all consumers remain timed.
set analog_warm_pin [get_pins -compatibility_mode {*sundancemesa_hps_inst|s2f_pending_rst_req}]
set analog_warm_first [get_registers {soc_inst|analog_writer|analog_writer|analog_writer|warm_sync[0]}]
if {[get_collection_size $analog_warm_pin]!=1 || [get_collection_size $analog_warm_first]!=1} {error "Missing analog warm-request first stage"}
set_false_path -through $analog_warm_pin -to $analog_warm_first

# The new HPS/pixel interface uses explicit two-stage synchronizers plus
# a positive startup acknowledgement. Do not time asynchronous arrival into
# stage zero against the PLL clocks' incidental 0.370 ns phase relationship.
# Only exact first-stage paths are excepted; release, second stages and all
# consumers remain timed. Metadata skew/net-delay constraints above remain.
set timed_audio_prefix {soc_inst|analog_writer|analog_writer|analog_writer|}
foreach {launch capture width} {
 epoch[*] pixel_meta[*] 64
 run_request pixel_run_sync[0] 1
 pixel_active pixel_active_sync[0] 1
 pixel_release|release_pipe[1] pixel_ack[0] 1
} {
 set first_from [get_registers "${timed_audio_prefix}${launch}"]
 set first_to [get_registers "${timed_audio_prefix}${capture}"]
 if {[get_collection_size $first_from]<$width || [get_collection_size $first_to]!=$width} {error "Missing timed-audio first stage: $launch -> $capture"}
 if {$width==1} {
  foreach_in_collection node $first_from {
   set name [get_node_info -name $node]
   if {$name ne "${timed_audio_prefix}${launch}" && $name ne "${timed_audio_prefix}${launch}~DUPLICATE"} {error "Unexpected first-stage source $name"}
  }
 } elseif {[get_collection_size $first_from]!=64} {error "Unexpected metadata replicas"}
 set_false_path -from $first_from -to $first_to
 if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
  set_net_delay -from $first_from -to $first_to -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
 }
}
