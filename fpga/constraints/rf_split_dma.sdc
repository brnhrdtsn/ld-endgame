# Only asynchronous clear pins of the per-domain reset release chains.
set recorder "soc_inst|rf_capture|rf_capture"
foreach chain {cold_release dma_bridge_release capture_release csr_release} {
    set pins [get_pins -compatibility_mode "${recorder}|${chain}|release_pipe*|clrn"]
    if {[get_collection_size $pins] != 2} {error "Missing split DMA reset chain: $chain"}
    set_false_path -through $pins
}
# Both 16-entry vendor DCFIFOs have 5-bit Gray pointers. Bound physical
# skew and net delay as for the existing replay crossing.
foreach fifo {requests responses} {
    foreach {src dst} {{rdptr_g[*]} {ws_dgrp|*|dffe*} {delayed_wrptr_g[*]} {rs_dgwp|*|dffe*}} {
        set launch [get_keepers -nowarn "${recorder}|${fifo}|*|${src}"]
        set stages [get_keepers -nowarn "${recorder}|${fifo}|*|${dst}"]
        if {[get_collection_size $launch] != 5 || [get_collection_size $stages] < 5} {
            error "Missing split DMA FIFO pointer chain: $fifo $src"
        }
        set_max_skew -from $launch -to $stages 2.5
        if {$::TimeQuestInfo(nameofexecutable) ne "quartus_syn"} {
            set_net_delay -from $launch -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
            set_net_delay -from $stages -to $stages -max -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
        }
    }
}
