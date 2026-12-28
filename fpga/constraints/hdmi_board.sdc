# Reduced picture diagnostics profile: picture_init is absent. All remaining endpoint checks retained.
# The generated PLL SDC supplies reference/output clocks.
# Use its clock target rather than an RTL port optimized out of the netlist.
derive_clock_uncertainty
# Trace the actual PLL output net (or dual-rate glitch-free PAL pixel mux) to the inverted forwarded clock.
set prefclk [get_clocks {video|*pixel_clock|pixel_pll*_refclk}]
if {[get_collection_size $prefclk] != 1} {error "Missing pixel PLL reference clock"}
set pmux [get_pins -nowarn {video|*pixel_mux|audio_clk_mux|clksel_inst|reduce_or_0|combout}]
if {[get_collection_size $pmux] == 1} {
 set pclk74_col [get_clocks {video|*pixel_clock|pixel_pll_pal_dual_outclk0}]
 set pclk27_col [get_clocks {video|*pixel_clock|pixel_pll_pal_dual_outclk1}]
 if {[get_collection_size $pclk74_col] != 1 || [get_collection_size $pclk27_col] != 1} {error "Missing PAL dual pixel PLL clocks"}
 set pclk74_name [get_clock_info -name $pclk74_col]
 set pclk27_name [get_clock_info -name $pclk27_col]
 set pclk74 [get_clock_info -targets $pclk74_col]
 set pclk27 [get_clock_info -targets $pclk27_col]
 create_generated_clock -name pixel_mux_74 -source $pclk74 -master_clock $pclk74_name -divide_by 1 $pmux
 create_generated_clock -name pixel_mux_27 -source $pclk27 -master_clock $pclk27_name -divide_by 1 $pmux -add
 create_generated_clock -name hdmi_capture -source $pmux -master_clock pixel_mux_74 -divide_by 1 -invert [get_ports HDMI_TX_CLK]
 create_generated_clock -name hdmi_capture_27 -source $pmux -master_clock pixel_mux_27 -divide_by 1 -invert [get_ports HDMI_TX_CLK] -add
 # ADV7513 Rev B requires setup 1.8 ns, hold 1.3 ns (+0.5 ns board skew margin each direction).
 set_output_delay -clock hdmi_capture -max 2.3 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}]
 set_output_delay -clock hdmi_capture -min -1.8 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}]
 set_output_delay -clock hdmi_capture_27 -max 2.3 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}] -add_delay
 set_output_delay -clock hdmi_capture_27 -min -1.8 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}] -add_delay
 set_clock_groups -logically_exclusive \
  -group [get_clocks {pixel_mux_74 hdmi_capture}] \
  -group [get_clocks {pixel_mux_27 hdmi_capture_27}]
 set_clock_groups -asynchronous \
  -group [get_clocks [list $pclk74_name pixel_mux_74 hdmi_capture]] \
  -group [get_clocks [list $pclk27_name pixel_mux_27 hdmi_capture_27]]
 set pmux_first [get_registers {video|*pixel_mux|audio_clk_mux|clksel_inst|ena_r0[*]}]
 if {[get_collection_size $pmux_first] != 2} {error "Missing pixel_mux synchronizer entry registers"}
 set_false_path -to $pmux_first
 set pixel_group [get_clocks [list $pclk74_name $pclk27_name pixel_mux_74 pixel_mux_27 hdmi_capture hdmi_capture_27]]
 post_message -type info "PAL_PIXEL_MUX: 74.25 MHz (720p50) / 27.00 MHz (576p/576i) glitch-free clock mux constrained"
} else {
 set pclk_col [get_clocks {video|*pixel_clock|pixel_pll*_outclk0}]
 if {[get_collection_size $pclk_col] != 1} {error "Missing pixel PLL output clock"}
 set pclk [get_clock_info -targets $pclk_col]
 if {[get_collection_size $pclk] != 1} {error "Missing pixel PLL output"}
 create_generated_clock -name hdmi_capture -source $pclk -divide_by 1 -invert [get_ports HDMI_TX_CLK]
 # ADV7513 Rev B requires setup 1.8 ns, hold 1.3 ns. Reserve another 0.5 ns
 # each direction for unmeasured board data/clock skew; qualify on hardware.
 set_output_delay -clock hdmi_capture -max 2.3 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}]
 set_output_delay -clock hdmi_capture -min -1.8 [get_ports {HDMI_TX_D[*] HDMI_TX_DE HDMI_TX_HS HDMI_TX_VS}]
 set pixel_group [add_to_collection $pclk_col [get_clocks {hdmi_capture}]]
}
foreach chain {video|pixel_init video|control_init video|output_stage|output_reset} {
 set clears [get_pins [list ${chain}|mka_rst_meta0|clrn ${chain}|mka_rst_meta1|clrn [format {%s|rst_pipe[0]|clrn} $chain]]]
 if {[get_collection_size $clears] != 3} {error "Missing reset synchronizer $chain"}
 set_false_path -through $clears
}
# Asynchronous arrival may occupy any phase of the 20 ns control cycle.
# This bookkeeping window is not a synchronous peripheral guarantee;
# the exceptions below end only at the first synchronizer stages.
set_input_delay -clock $prefclk -max 20 [get_ports {HDMI_I2C_SCL HDMI_I2C_SDA HDMI_TX_INT}]
set_input_delay -clock $prefclk -min 0 [get_ports {HDMI_I2C_SCL HDMI_I2C_SDA HDMI_TX_INT}]
# Serial inputs are sampled through identified two-flop synchronizers.
# Only entry paths are asynchronous; interstage paths retain timing.
set serial_first [get_registers {video|bus|scl_sync[0] video|bus|sda_sync[0] video|control|irq_sync[0]}]
if {[get_collection_size $serial_first] != 3} {error "Missing serial input synchronizers"}
set_false_path -from [get_ports {HDMI_I2C_SCL HDMI_I2C_SDA HDMI_TX_INT}] -to $serial_first
# Serial output propagation budget (not a synchronous sink sampling contract).
# The bit engine provides microseconds of I2C setup/hold; reserve 2 ns of the 20 ns control cycle here.
set_output_delay -clock $prefclk -max 2 [get_ports {HDMI_I2C_SCL HDMI_I2C_SDA}]
set_output_delay -clock $prefclk -min 0 [get_ports {HDMI_I2C_SCL HDMI_I2C_SDA}]

# EMIF and generated IOPLL supply their reference/output clock constraints.
derive_pll_clocks
derive_clock_uncertainty
set fabric_clocks [get_clocks {clocks|iopll_0_outclk* clocks|iopll_0|tennm_ph2_iopll|ref_clk0}]
if {[get_collection_size $fabric_clocks] != 3} {error "Missing fabric PLL clocks"}
# Diagnostic-only virtual observation, not a synchronous external interface.
# These vendor reset synchronizers asynchronously assert and synchronously
# release. Cut only their asynchronous clear pins, retaining all data-stage
# timing and recovery/removal checks from their synchronized outputs.
foreach chain {video|pipeline|decoder_reset replay_init replay_ready_init mem_init axil_init soc_inst|rst_controller video|pipeline|memory_path|bridge|core_reset video|pipeline|memory_path|bridge|memory_reset video|pipeline|memory_path|bridge|ready_sync video|pipeline|memory_path|video|core_reset video|pipeline|memory_path|video|raster_reset} {
 set clear_pins [get_pins -nowarn [list ${chain}|mka_rst_meta0|clrn ${chain}|mka_rst_meta1|clrn [format {%s|rst_pipe[0]|clrn} $chain]]]
 if {[get_collection_size $clear_pins] != 3} {error "Missing reset synchronizer clear pins: $chain"}
 set_false_path -through $clear_pins
}
# Debug-only JTAG interface, constrained for a maximum 10 MHz cable clock.
create_clock -name debug_tck -period 100 [get_ports altera_reserved_tck]
set_input_delay -clock debug_tck -clock_fall -max 10 [get_ports {altera_reserved_tdi altera_reserved_tms}]
set_input_delay -clock debug_tck -clock_fall -min 0 [get_ports {altera_reserved_tdi altera_reserved_tms}]
set_output_delay -clock debug_tck -max 10 [get_ports altera_reserved_tdo]
set_output_delay -clock debug_tck -min 0 [get_ports altera_reserved_tdo]
set_clock_groups -asynchronous -group [get_clocks debug_tck]
set_clock_groups -asynchronous -group $prefclk -group $pixel_group -group $fabric_clocks -group [get_clocks {core_clock|core_pll_outclk0 core_clock|core_pll_outclk1}] -group [get_clocks {core_clock|core_pll_outclk2}]
# LED delays are bookkeeping for human indicators, not a synchronous receiver.
set_output_delay -clock $prefclk -max 2 [get_ports {LED[*]}]
set_output_delay -clock $prefclk -min 0 [get_ports {LED[*]}]
set_false_path -to [get_ports {LED[*]}] ;# Human indicators, no synchronous receiver.
