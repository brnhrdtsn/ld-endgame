# Post-fit timing, ADC I/O, and expanded CDC signoff check for audio_video_board revisions.
# Run from fpga/: quartus_sta -t signoff.tcl [revision]
load_package sta
load_package drc
set rev [expr {[llength $quartus(args)] > 0 ? [lindex $quartus(args) 0] : "audio_video_board"}]
set cdc_rpt [expr {$rev eq "audio_video_board" ? "expanded-cdc.rpt" : "expanded-cdc-${rev}.rpt"}]
file delete -force $cdc_rpt
project_open audio_video_board -revision $rev
create_timing_netlist
read_sdc
update_timing_netlist
source constraints/report_adc_live_timing.tcl
set stage [lindex [drc::get_stage_info -snapshot [get_current_snapshot] -executable timing_signoff] 0]
set rule_set [lindex [drc::get_stage_info -stage $stage] 2]
puts "REVISION=$rev EXPANDED_DRC_STAGE=$stage RULE_SET=$rule_set"
drc::run_checks -rule_set $rule_set -executable timing_signoff -enable_rules {{CDC-50001 {max_violations 5000}} {CDC-50012 {max_violations 5000}} {CDC-50011 {max_violations 5000}} {CDC-50004 {max_violations 5000}} {CDC-50003 {max_violations 5000}} {RES-50001 {max_violations 5000}} {TMC-20012 {max_violations 5000}}} -output_file $cdc_rpt -folder_path {Timing Analyzer} -report_panel {Expanded CDC}
source constraints/report_iir_timing.tcl
source constraints/report_rgb_matrix_timing.tcl
source constraints/report_comb_bank_timing.tcl
project_close -dont_export_assignments
if {![file exists $cdc_rpt]} {error "Expanded CDC report $cdc_rpt was not written"}
