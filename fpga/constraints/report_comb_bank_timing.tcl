set pal_t3d [get_registers -nowarn "*|comb|*worker|u_t3d|*"]
set pal_n2  [get_registers -nowarn "*|comb|*gen_pal_n2*worker|*"]
if {[get_collection_size $pal_t3d] > 0} {
    set comb_targets {
        owner      {capture|owner}
        t3d_worker {*worker}
        t3d_fft    {*worker|u_t3d}
    }
} elseif {[get_collection_size $pal_n2] > 0} {
    set pal_bbc2d [get_registers -nowarn "*|comb|*gen_pal_n2*worker|*u_bbc2d|*"]
    if {[get_collection_size $pal_bbc2d] > 0} {
        set comb_targets {
            owner      {capture|owner}
            n2_worker  {*gen_pal_n2*worker}
            bbc2d_fft  {*gen_pal_n2*worker|*u_bbc2d}
        }
    } else {
        set comb_targets {
            owner      {capture|owner}
            n2_worker  {*gen_pal_n2*worker}
        }
    }
} else {
    set comb_targets {
        owner       {capture|owner}
        row_reader  {*worker|reader}
        line_engine {*worker|line_engine}
    }
}
foreach {label hierarchy} $comb_targets {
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
