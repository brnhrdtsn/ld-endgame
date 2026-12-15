foreach {label hierarchy} {
    owner       {capture|owner}
    row_reader  {worker|reader}
    line_engine {worker|line_engine}
} {
    set nodes [get_registers "*|comb|${hierarchy}|*"]
    if {[get_collection_size $nodes] == 0} {error "Missing comb timing endpoints for $label"}
    foreach analysis {setup hold} {
        set file "comb-$label-$analysis.rpt"
        report_timing -$analysis -to $nodes -npaths 3 -detail full_path -file $file
        set stream [open $file r]
        set report [read $stream]
        close $stream
        if {![string match "*Found 3 $analysis paths (0 violated)*" $report]} {
            error "Incomplete or failing $analysis paths in $file"
        }
    }
}
