foreach {label pattern} {
    rgb_phase_filter {*|rgb|filter|*}
    dnr_preview      {*|dnr_preview.preview|*}
} {
    set nodes [get_registers $pattern]
    if {[get_collection_size $nodes] == 0} {error "Missing timing endpoints for $label"}
    foreach analysis {setup hold} {
        set file "rgb-matrix-$label-$analysis.rpt"
        report_timing -$analysis -to $nodes -npaths 3 -detail full_path -file $file
        set stream [open $file r]
        set summary [read $stream]
        close $stream
        if {![string match "*Found 3 $analysis paths (0 violated)*" $summary]} {
            error "Incomplete or failing $label $analysis paths in $file"
        }
    }
}
