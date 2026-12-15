# Each first stage samples a separate registered sticky diagnostic level.
set first [get_registers -nowarn {soc_inst|rf_capture|rf_capture|cause_meta[*]}]
if {[get_collection_size $first] != 3} {error "Missing recorder diagnostic first stages"}
set_false_path -to $first

# Only the asynchronous input to each first-stage flop is excepted.
foreach name {arm_meta armed_meta} {
    set first [get_registers -nowarn "soc_inst|rf_capture|rf_capture|$name"]
    if {[get_collection_size $first] != 1} {error "Missing capture arming register $name"}
    set_false_path -to $first
}
