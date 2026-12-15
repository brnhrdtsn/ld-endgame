# Altera DCFIFO Gray pointer bounds, following the installed FIFO IP SDC pattern.
# set_net_delay/set_max_skew remain effective across asynchronous clock groups.
# Fail closed if a tool update changes the generated hierarchy.
foreach fifo_name {commands events} {
 foreach direction {read write} {
  if {$direction eq "read"} {
   set launches [get_keepers -nowarn [format {video|pipeline|memory_path|video|%s|*|rdptr_g[*]} $fifo_name]]
   set stages [get_keepers -nowarn "video|pipeline|memory_path|video|${fifo_name}|*|ws_dgrp|*|dffe*"]
  } else {
   set launches [get_keepers -nowarn [format {video|pipeline|memory_path|video|%s|*|delayed_wrptr_g[*]} $fifo_name]]
   set stages [get_keepers -nowarn "video|pipeline|memory_path|video|${fifo_name}|*|rs_dgwp|*|dffe*"]
  }
  if {[get_collection_size $launches] != 5 || [get_collection_size $stages] < 5} {
   error "Video FIFO constraint endpoints missing: $fifo_name $direction"
  }
  # Bound both directions to 80% of the faster (80 MHz) clock period.
  # The slower source-period bound is insufficient for signoff into clk.
  set_max_skew -from $launches -to $stages 10.0
  if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
   set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
   set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  }
  post_message -type info "VIDEO_CDC $fifo_name ${direction}: [get_collection_size $launches] launch registers, [get_collection_size $stages] synchronizer registers"
 }
}

# 240 MHz comb3d_board_line samples 80 MHz comb3d_reuse_cache / residual / worker row
# inputs only during t=0..7 (held stable across the 4-clk pixel slot from micro=0->1,
# sampled at least 2 fast_clk cycles after launch and idle during t=8..11).
set comb_src [get_keepers -nowarn {*comb|worker|cache|* *comb|worker|residual|* *comb|worker|map* *comb|worker|slot_good* *comb|worker|heads*}]
set comb_dst [get_keepers -nowarn {*comb|worker|line_engine|*}]
if {[get_collection_size $comb_src] < 100 || [get_collection_size $comb_dst] < 100} {
 error "comb3d_board_line multicycle endpoints missing: src=[get_collection_size $comb_src] dst=[get_collection_size $comb_dst]"
}
set_multicycle_path -setup -end -from $comb_src -to $comb_dst 2
set_multicycle_path -hold  -end -from $comb_src -to $comb_dst 1
post_message -type info "COMB3D_MCP: [get_collection_size $comb_src] launch registers -> [get_collection_size $comb_dst] 240 MHz capture registers (2-fast-clk setup, 1-fast-clk hold)"
