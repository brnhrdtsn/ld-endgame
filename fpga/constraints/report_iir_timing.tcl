foreach pass {forward reverse} {
    foreach section {0 1 2} {
        set regs [get_registers "*|acausal_lowpass.lowpass|engine|${pass}_pass|s${section}|*"]
        if {[get_collection_size $regs] == 0} {error "Missing $pass section $section"}
        foreach analysis {setup hold} {
            report_timing -$analysis -to $regs -npaths 3 -detail full_path \
                -file "iir-$pass-$section-$analysis.rpt"
        }
    }
}
