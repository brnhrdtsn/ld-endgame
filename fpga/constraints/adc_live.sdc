# ADS825 data max12ns + SN74LVTH541 max3.5ns + board roundtrip0..2ns.
# Buffer min is deliberately ZERO: published1.1ns applies to50pF loading.
# Direct stacking selected by user. Actual duty/loading still unmeasured.
set adc_core [get_clocks {core_clock|core_pll_outclk0}]
if {[get_collection_size $adc_core] != 1} {error "ADC core clock absent"}
set adc_div [get_registers {adc_capture|clock_divider}]
if {[get_collection_size $adc_div] != 1} {error "ADC divider absent"}
create_generated_clock -name adc_divided -source [get_clock_info -targets $adc_core] -divide_by 2 $adc_div
create_generated_clock -name adc_forwarded -source $adc_div -divide_by 1 [get_ports ADC_CLK]
if {abs([get_clock_info -period [get_clocks adc_forwarded]]-25.0)>0.001} {error "ADC clock not40MHz"}
set adc_div_q [get_pins {adc_capture|clock_divider|q}]
if {[get_collection_size $adc_div_q] != 1} {error "Missing ADC divider Q pin"}
set_output_delay -clock adc_divided -reference_pin $adc_div_q -max 0 [get_ports ADC_CLK]
set_output_delay -clock adc_divided -reference_pin $adc_div_q -min 0 [get_ports ADC_CLK]
set_input_delay -clock adc_forwarded -min 3.9 [get_ports {ADC_D[*]}]
set_input_delay -clock adc_forwarded -max 17.5 [get_ports {ADC_D[*]}]
set adc_regs [get_registers {adc_capture|sample_data[*]}]
if {[get_collection_size $adc_regs] != 10} {error "Expected10 ADC capture registers"}
# Capture on falling core edge6.25ns after divider rises, previous ADC word.
# Expected relationships: setup31.25ns, hold6.25ns; report/assert both.
set_multicycle_path -setup -end 3 -from [get_ports {ADC_D[*]}] -to $adc_regs
set_multicycle_path -hold -end 1 -from [get_ports {ADC_D[*]}] -to $adc_regs
