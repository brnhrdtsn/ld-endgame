# One additional vendor DCFIFO, same 310 MHz bound as the AXI bridge FIFOs.
foreach direction {read write} {
 if {$direction eq "read"} {
  set launches [get_keepers -nowarn {*|samples|*|rdptr_g[*]}]
  set stages [get_keepers -nowarn {*|samples|*|ws_dgrp|*|dffe*}]
 } else {
  set launches [get_keepers -nowarn {*|samples|*|delayed_wrptr_g[*]}]
  set stages [get_keepers -nowarn {*|samples|*|rs_dgwp|*|dffe*}]
 }
 if {[get_collection_size $launches] != 8 || [get_collection_size $stages] < 8} {error "Missing replay FIFO pointers"}
 set_max_skew -from $launches -to $stages 2.5
 if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
  set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
 }
}
# Only the first stage of the two single-bit replay flag synchronizers.
set replay_first [get_registers {replay|arm_sync[0] replay|bad_sync[0]}]
if {[get_collection_size $replay_first] != 2} {error "Missing replay flag synchronizers"}
set_false_path -to $replay_first
