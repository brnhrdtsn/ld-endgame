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
set comb_dst_80m [get_keepers -nowarn {*comb|worker|line_engine|po_2_1 *comb|worker|line_engine|po_2_3 *comb|worker|line_engine|po_2_6 *comb|worker|line_engine|po_2_9 *comb|worker|line_engine|po_2_12 *comb|worker|line_engine|po_2_15 *comb|worker|line_engine|ps_2_6 *comb|worker|line_engine|ps_2_9 *comb|worker|line_engine|ps_2_12 *comb|worker|line_engine|ps_2_15 *comb|worker|line_engine|po_12_11 *comb|worker|line_engine|po_12_13 *comb|worker|line_engine|po_15_14 *comb|worker|line_engine|po_15_16 *comb|worker|line_engine|pair_phase_ok_r *comb|worker|line_engine|ref_phase_s[*] *comb|worker|line_engine|row_valid_r[*] *comb|worker|line_engine|scene_pair_good_r *comb|worker|line_engine|dup_prev_r *comb|worker|line_engine|dup_next_r *comb|worker|line_engine|busy *comb|worker|line_engine|feeding *comb|worker|line_engine|column[*] *comb|worker|line_engine|micro[*] *comb|worker|line_engine|done *comb|worker|line_engine|elapsed_clocks[*] *comb|worker|line_engine|out_reg_* *comb|worker|line_engine|f_clear *comb|worker|line_engine|f_en *comb|worker|line_engine|f_micro[*]}]
set comb_dst [remove_from_collection [get_keepers -nowarn {*comb|worker|line_engine|*}] $comb_dst_80m]
if {[get_collection_size $comb_src] < 100 || [get_collection_size $comb_dst] < 100 || [get_collection_size $comb_dst_80m] < 20} {
 error "comb3d_board_line multicycle endpoints missing: src=[get_collection_size $comb_src] dst=[get_collection_size $comb_dst] dst80=[get_collection_size $comb_dst_80m]"
}
set_multicycle_path -setup -end -from $comb_src -to $comb_dst 2
set_multicycle_path -hold  -end -from $comb_src -to $comb_dst 1
post_message -type info "COMB3D_MCP: [get_collection_size $comb_src] launch registers -> [get_collection_size $comb_dst] 240 MHz capture registers (2-fast-clk setup, 1-fast-clk hold)"
