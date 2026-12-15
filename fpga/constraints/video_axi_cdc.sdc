# Altera DCFIFO Gray pointer bounds, following the installed FIFO IP SDC pattern.
# set_net_delay/set_max_skew remain effective across asynchronous clock groups.
# Fail closed if a tool update changes the generated hierarchy.
foreach fifo_name {aw_crossing w_crossing b_crossing ar_crossing r_crossing} {
 foreach direction {read write} {
  if {$direction eq "read"} {
   set launches [get_keepers -nowarn [format {*|%s|*|rdptr_g[*]} $fifo_name]]
   set stages [get_keepers -nowarn "*|${fifo_name}|*|ws_dgrp|*|dffe*"]
  } else {
   set launches [get_keepers -nowarn [format {*|%s|*|delayed_wrptr_g[*]} $fifo_name]]
   set stages [get_keepers -nowarn "*|${fifo_name}|*|rs_dgwp|*|dffe*"]
  }
  if {[get_collection_size $launches] != 5 || [get_collection_size $stages] < 5} {
   error "Video FIFO constraint endpoints missing: $fifo_name $direction"
  }
  # Bound both directions to 80% of the faster (310 MHz) clock period.
  # The slower source-period bound is insufficient for signoff into clk.
  set_max_skew -from $launches -to $stages 2.5
  if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
   set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
   set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  }
  post_message -type info "AXI_CDC $fifo_name ${direction}: [get_collection_size $launches] launch registers, [get_collection_size $stages] synchronizer registers"
 }
}
