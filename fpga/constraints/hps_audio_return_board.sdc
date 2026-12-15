# Audio-return CDC: exact first stages and Intel FIFO Gray bounds only.
set prefix {video|audio_return|}
foreach suffix {first_reset_sync control|b control|c control|global_pixel control|global_audio control|pb control|pc control|pp control|pa output_path|cr output_path|ar output_path|ingress|bus_release output_path|ingress|core_release} {
 set pins [get_pins -compatibility_mode "${prefix}${suffix}|release_pipe*|clrn"]
 if {[get_collection_size $pins]!=2} {error "Missing audio-return reset $suffix"}
 set_false_path -through $pins
}
foreach fifo {control|commands output_path|delivery|requests output_path|delivery|responses} {
 set path "${prefix}${fifo}"
 foreach direction {read write} {
  if {$direction eq "read"} {
   set launches [get_keepers -nowarn [format {%s*|rdptr_g[*]} $path]]
   set stages [get_keepers -nowarn "${path}*|ws_dgrp|*|dffe*"]
  } else {
   set launches [get_keepers -nowarn [format {%s*|delayed_wrptr_g[*]} $path]]
   set stages [get_keepers -nowarn "${path}*|rs_dgwp|*|dffe*"]
  }
  if {[get_collection_size $launches]!=5 || [get_collection_size $stages]<5} {error "Missing audio-return FIFO $fifo $direction"}
  set_false_path -from $launches -to $stages
  set_max_skew -from $launches -to $stages 8.0
  if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
   set_net_delay -from $launches -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
   set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
  }
 }
 foreach side {rdaclr wraclr} {
  set pins [get_pins -compatibility_mode [format {%s|fifo|auto_generated|%s|dffe*a[0]|clrn} $path $side]]
  if {[get_collection_size $pins]!=2} {error "Missing FIFO release $fifo $side"}
  set_false_path -through $pins
 }
}
foreach target {control|seen_meta[*] control|ack_meta control|fault_meta control|poison_meta output_path|ingress_meta output_path|audio_meta output_path|mute_meta output_path|ingress|req_meta[*] output_path|ingress|ack_meta[*] output_path|ingress|reset_meta output_path|ingress|poison_meta} {
 set first [get_registers "${prefix}${target}"]
 if {[get_collection_size $first]==0} {error "Missing audio-return first stage $target"}
 set_false_path -to $first
}
set locked_first [get_registers {video|locked_meta}]
if {[get_collection_size $locked_first]!=1} {error "Missing audio PLL lock synchronizer"}
set_false_path -to $locked_first
# Independent held mailbox ownership bits: constrain their physical propagation.
foreach pair {{request req_meta} {ack ack_meta} {poison poison_meta}} {
 lassign $pair a b
 set from [get_registers "${prefix}output_path|ingress|${a}*"]
 set to [get_registers "${prefix}output_path|ingress|${b}*"]
 if {[get_collection_size $from]==0||[get_collection_size $to]==0} {error "Missing mailbox ownership $pair"}
 if {![string equal "quartus_syn" $::TimeQuestInfo(nameofexecutable)]} {
  set_net_delay -from $from -to $to -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
 }
}

set startup_clear [get_pins -compatibility_mode {video|return_bus_init|release_pipe*|clrn}]
if {[get_collection_size $startup_clear]!=2} {error "Missing audio-return startup reset"}
set_false_path -through $startup_clear

# Bound skew of independent mailbox ownership toggles as well as net delay.
foreach pair {{request req_meta} {ack ack_meta}} {
 lassign $pair a b
 set from [get_registers "video|audio_return|output_path|ingress|${a}*"]
 set to [get_registers "video|audio_return|output_path|ingress|${b}*"]
 if {[get_collection_size $from]==0||[get_collection_size $to]!=2} {error "Missing ownership skew endpoints $pair"}
 set_max_skew -from $from -to $to 8.0
}
