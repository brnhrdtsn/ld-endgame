# Only asynchronous clear and first synchronizer stages are excepted here.
# Generated interconnect FIFO pointer skew/net-delay constraints remain active.
foreach chain {rf_capture_initial soc_inst|rf_capture|rf_capture|bridge_release} {
 set pins [get_pins -compatibility_mode "${chain}|release_pipe*|clrn"]
 if {[get_collection_size $pins] != 2} {error "RF capture reset chain missing: $chain"}
 set_false_path -through $pins
}
set base "soc_inst|rf_capture|rf_capture|guard"
set clear [get_pins -compatibility_mode "${base}|request_*|clrn"]
if {[get_collection_size $clear] != 2} {error "RF capture request synchronizer clears missing"}
set_false_path -through $clear
set first [get_registers -nowarn "${base}|request_meta"]
if {[get_collection_size $first] != 1} {error "RF capture request first stage missing"}
set_false_path -to $first
# HPS request and participant acknowledgements enter the 100 MHz join.
# Keep the interstage, registered result and its reset release timed.
set base "soc_inst|rf_reset_join|rf_reset_join"
foreach stage {ack_meta ack_sync} {
    set clear [get_pins -compatibility_mode "${base}|${stage}*|clrn"]
    if {[get_collection_size $clear] != 2} {error "Missing RF ACK synchronizer reset pins: $stage"}
    set_false_path -through $clear
}
set first [get_registers -nowarn [format {%s|ack_meta[*]} $base]]
if {[get_collection_size $first] != 2} {error "Missing RF participant ACK first stages"}
set_false_path -to $first
set request_pin [get_pins -compatibility_mode {*sundancemesa_hps_inst|s2f_pending_rst_req}]
set request_first [get_registers -nowarn "${base}|request_meta"]
if {[get_collection_size $request_pin] != 1 || [get_collection_size $request_first] != 1} {
    error "Missing HPS reset request pin or join first stage"
}
set_false_path -through $request_pin -to $request_first
