package require -exact qsys 26.1
set_module_property NAME audio_return_csr
set_module_property VERSION 1.0
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
set_module_property EDITABLE false
foreach kind {QUARTUS_SYNTH SIM_VERILOG} {
 add_fileset $kind $kind ""
 set_fileset_property $kind TOP_LEVEL audio_return_csr
 add_fileset_file audio_return_csr.sv SYSTEM_VERILOG PATH audio_return_csr.sv
}
add_interface clock clock end
add_interface_port clock clk clk Input 1
add_interface reset reset end
set_interface_property reset associatedClock clock
set_interface_property reset synchronousEdges DEASSERT
add_interface_port reset reset reset Input 1
add_interface csr avalon end
foreach {p v} {associatedClock clock associatedReset reset addressUnits WORDS bitsPerSymbol 8 readLatency 0 maximumPendingReadTransactions 0 waitrequestAllowance 0} {set_interface_property csr $p $v}
add_interface external conduit end
set_interface_property external associatedClock clock
foreach {n d opposite w} {address Input Output 5 read Input Output 1 write Input Output 1 writedata Input Output 32 byteenable Input Output 4 readdata Output Input 32 waitrequest Output Input 1} {
 add_interface_port csr csr_$n $n $d $w
 add_interface_port external out_$n $n $opposite $w
}
add_interface_port external out_reset reset Output 1
