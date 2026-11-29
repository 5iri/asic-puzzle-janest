# pe256.sdc — implementation + signoff SDC for tt_um_pe256 (60 MHz tapeout).
# Wired via PNR_SDC_FILE / SIGNOFF_SDC_FILE (replaces the base fallback SDC,
# so this file is self-contained: clock, I/O, driving cells, load, derate).
# Only OpenSTA/LibreLane-supported commands are used.

set clk_port $::env(CLOCK_PORT)
if { [llength $clk_port] != 1 } {
    puts "\[WARNING] pe256.sdc: multi-clock designs are not supported; constraining the first clock only."
    set clk_port [lindex $clk_port 0]
}
set port_args [get_ports $clk_port]
puts "\[INFO] Using clock $clk_port with period $::env(CLOCK_PERIOD) ns."
create_clock {*}$port_args -name $clk_port -period $::env(CLOCK_PERIOD)

# 20% I/O delays (3.3333 ns at 16.6667 ns).
set io_delay_value [expr {$::env(CLOCK_PERIOD) * 20.0 / 100.0}]
puts "\[INFO] Setting input/output delay to: $io_delay_value"
set clk_input [get_port $clk_port]
set clk_indx [lsearch [all_inputs] $clk_input]
set all_inputs_wo_clk [lreplace [all_inputs] $clk_indx $clk_indx ""]
set clocks [get_clocks $clk_port]
set_input_delay $io_delay_value -clock $clocks $all_inputs_wo_clk
set_output_delay $io_delay_value -clock $clocks [all_outputs]

# Realistic 0.20 ns input transition passed directly to set_driving_cell
# (a standalone set_input_transition would be overwritten by set_driving_cell).
if { ![info exists ::env(SYNTH_CLK_DRIVING_CELL)] } {
    set ::env(SYNTH_CLK_DRIVING_CELL) $::env(SYNTH_DRIVING_CELL)
}
set_driving_cell \
    -lib_cell [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 1] \
    -input_transition_rise 0.20 \
    -input_transition_fall 0.20 \
    $all_inputs_wo_clk
set_driving_cell \
    -lib_cell [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 1] \
    -input_transition_rise 0.20 \
    -input_transition_fall 0.20 \
    $clk_input

set cap_load [expr $::env(OUTPUT_CAP_LOAD) / 1000.0]
puts "\[INFO] Setting load to: $cap_load"
set_load $cap_load [all_outputs]

puts "\[INFO] Setting clock uncertainty to: 0.25"
set_clock_uncertainty 0.25 $clocks

puts "\[INFO] Setting clock transition."
if { [info exists ::env(CLOCK_TRANSITION_CONSTRAINT)] } {
    set_clock_transition $::env(CLOCK_TRANSITION_CONSTRAINT) $clocks
}

puts "\[INFO] Setting timing derate."
set_timing_derate -early [expr 1-[expr $::env(TIME_DERATING_CONSTRAINT) / 100.0]]
set_timing_derate -late [expr 1+[expr $::env(TIME_DERATING_CONSTRAINT) / 100.0]]

# LibreLane marks the stages that run before the clock tree is built.
if { [info exists ::env(OPENLANE_SDC_IDEAL_CLOCKS)] && $::env(OPENLANE_SDC_IDEAL_CLOCKS) } {
    unset_propagated_clock [all_clocks]
} else {
    set_propagated_clock [all_clocks]
}

# ena is quasi-static (power-gating only): keep it unconstrained to internal
# sequential logic, but KEEP the ena -> uio_oe[*] combinational path fully
# constrained (6.0 ns) so the pad enable timing is still signed off.
# OpenSTA includes the external input and output delays in a port-to-port
# max-delay check. Budget those separately so the on-chip path gets 6 ns.
set_max_delay [expr {6.0 + 2*$io_delay_value}] -ignore_clock_latency \
    -from [get_ports ena] -to [get_ports {uio_oe[*]}]
set_false_path -from [get_ports ena] -to [all_registers]
