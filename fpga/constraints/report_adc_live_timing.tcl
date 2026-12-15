# Run with quartus_sta --report_script to retain the normal vendor constraints.
report_clocks -file adc-clocks.rpt
report_ucp -file adc-unconstrained.rpt
check_timing -file adc-check-timing.rpt
report_timing -from [get_ports {ADC_D[*]}] -to [get_registers {adc_capture|sample_data[*]}] -setup -npaths 10 -detail full_path -file adc-input-setup.rpt
report_timing -from [get_ports {ADC_D[*]}] -to [get_registers {adc_capture|sample_data[*]}] -hold -npaths 10 -detail full_path -file adc-input-hold.rpt
