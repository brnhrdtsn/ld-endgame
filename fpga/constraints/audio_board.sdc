# Audio setup/hold 2ns plus provisional 0.5ns board skew each way.
# Dual-rate glitch-free audio clock mux: 44.1 kHz (audio_clock) & 48 kHz (audio_clock_48k).
set aclk44 [get_clock_info -targets [get_clocks {video|audio_clock|audio_pll_outclk0}]]
set aclk48 [get_clock_info -targets [get_clocks {video|audio_clock_48k|audio_pll_48k_outclk0}]]
if {[get_collection_size $aclk44] != 1} {error "Missing 44.1 kHz audio PLL output"}
if {[get_collection_size $aclk48] != 1} {error "Missing 48 kHz audio PLL output"}

# Generated clocks at the glitch-free mux output separate the asynchronous PLL
# inputs (inside intelclkctrl's enable handoff) from the exclusive muxed clock tree.
set amux [get_pins {video|audio_mux|audio_clk_mux|clksel_inst|reduce_or_0|combout}]
if {[get_collection_size $amux] != 1} {error "Missing audio clock mux output pin"}
create_generated_clock -name audio_mux_44 -source $aclk44 -master_clock {video|audio_clock|audio_pll_outclk0} -divide_by 1 $amux
create_generated_clock -name audio_mux_48 -source $aclk48 -master_clock {video|audio_clock_48k|audio_pll_48k_outclk0} -divide_by 1 $amux -add

create_generated_clock -name audio_mclk_44 -source $amux -master_clock audio_mux_44 -divide_by 1 [get_ports HDMI_MCLK]
create_generated_clock -name audio_mclk_48 -source $amux -master_clock audio_mux_48 -divide_by 1 [get_ports HDMI_MCLK] -add

# The divider flop must be a generated-clock target before forwarding its Q.
# A port-only clock skips the sequential clock path and loses clock latency.
set abit [get_registers {video|audio_return|output_path|serializer|divider[1]}]
if {[get_collection_size $abit] != 1} {error "Missing audio bit-clock divider"}
create_generated_clock -name audio_bit_44 -source $amux -master_clock audio_mux_44 -edges {3 7 11} $abit
create_generated_clock -name audio_bit_48 -source $amux -master_clock audio_mux_48 -edges {3 7 11} $abit -add
create_generated_clock -name audio_sclk_44 -source $abit -master_clock audio_bit_44 -divide_by 1 [get_ports HDMI_SCLK]
create_generated_clock -name audio_sclk_48 -source $abit -master_clock audio_bit_48 -divide_by 1 [get_ports HDMI_SCLK] -add

# The registered forwarded clock is also an output data endpoint for DRC.
set abit_q [get_pins {video|audio_return|output_path|serializer|divider[1]|q}]
if {[get_collection_size $abit_q] != 1} {error "Missing audio bit-clock Q pin"}
set_output_delay -clock audio_bit_44 -reference_pin $abit_q -max 0 [get_ports HDMI_SCLK]
set_output_delay -clock audio_bit_44 -reference_pin $abit_q -min 0 [get_ports HDMI_SCLK]
set_output_delay -clock audio_bit_48 -reference_pin $abit_q -max 0 [get_ports HDMI_SCLK] -add_delay
set_output_delay -clock audio_bit_48 -reference_pin $abit_q -min 0 [get_ports HDMI_SCLK] -add_delay

set_output_delay -clock audio_sclk_44 -max 2.5 [get_ports {HDMI_I2S HDMI_LRCLK}]
set_output_delay -clock audio_sclk_44 -min -2.5 [get_ports {HDMI_I2S HDMI_LRCLK}]
set_output_delay -clock audio_sclk_48 -max 2.5 [get_ports {HDMI_I2S HDMI_LRCLK}] -add_delay
set_output_delay -clock audio_sclk_48 -min -2.5 [get_ports {HDMI_I2S HDMI_LRCLK}] -add_delay

# Downstream mux branches are logically exclusive; upstream PLL sources are asynchronous.
set_clock_groups -logically_exclusive \
 -group [get_clocks {audio_mux_44 audio_mclk_44 audio_bit_44 audio_sclk_44}] \
 -group [get_clocks {audio_mux_48 audio_mclk_48 audio_bit_48 audio_sclk_48}]

set_clock_groups -asynchronous \
 -group [get_clocks {video|audio_clock|audio_pll_refclk video|audio_clock_48k|audio_pll_48k_refclk}] \
 -group [get_clocks {video|audio_clock|audio_pll_outclk0 audio_mux_44 audio_mclk_44 audio_bit_44 audio_sclk_44}] \
 -group [get_clocks {video|audio_clock_48k|audio_pll_48k_outclk0 audio_mux_48 audio_mclk_48 audio_bit_48 audio_sclk_48}]

set_clock_groups -asynchronous -group [get_clocks {video|audio_clock|audio_pll_refclk video|audio_clock_48k|audio_pll_48k_refclk video|audio_clock|audio_pll_outclk0 video|audio_clock_48k|audio_pll_48k_outclk0 audio_mux_44 audio_mux_48 audio_mclk_44 audio_mclk_48 audio_bit_44 audio_bit_48 audio_sclk_44 audio_sclk_48}]

# Glitch-free clock mux synchronizer entry registers & audio_mode_ctrl_init reset release.
set mux_first [get_registers {video|audio_mux|audio_clk_mux|clksel_inst|ena_r0[*]}]
if {[get_collection_size $mux_first] != 2} {error "Missing audio_clk_mux synchronizer entry registers"}
set_false_path -to $mux_first

set mode_rst_pins [get_pins -compatibility_mode {audio_mode_ctrl_init|release_pipe*|clrn}]
if {[get_collection_size $mode_rst_pins] != 2} {error "Missing audio_mode_ctrl_init reset release"}
set_false_path -through $mode_rst_pins

# Verify actual generated clocks, not merely a relaxed timing requirement.
foreach clock_name {clocks|iopll_0_outclk0 clocks|iopll_0_outclk1} {
 set c [get_clocks $clock_name]
 if {[get_collection_size $c] != 1} {error "Missing memory PLL output: $clock_name"}
 if {abs([get_clock_info -period $c]-1000.0/155.0)>0.002} {error "Memory PLL is not 155 MHz: $clock_name"}
}
