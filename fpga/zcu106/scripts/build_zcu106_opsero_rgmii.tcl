# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# Run from the repository root.
# vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii.tcl

proc require_rgmii_io_delays {ports clock direction min_delay max_delay} {
    if {[llength $ports] != 5 || [llength $clock] != 1} {
        error "Expected five RGMII $direction pins and one reference clock"
    }
    set path_side [expr {$direction eq "input" ? "from" : "to"}]
    set delay_property [string toupper ${direction}_delay]
    foreach port $ports {
        foreach edge {rise fall} {
            foreach bound {min max} expected [list $min_delay $max_delay] {
                set path [get_timing_paths -quiet -max_paths 1 -delay_type $bound \
                    -${edge}_${path_side} $clock -through $port]
                if {![llength $path]} {
                    error "Missing RGMII $edge $bound $direction timing path on $port"
                }
                set delay [get_property $delay_property $path]
                if {$delay eq "" || abs($delay - $expected) > 0.001} {
                    error "RGMII $edge $bound $direction delay on $port is '$delay', expected $expected ns"
                }
            }
        }
    }
}

set_param general.maxThreads 2
set part xczu7ev-ffvc1156-2-e
set top zcu106_opsero_rgmii_top
set outdir [file normalize build_zcu106_opsero_rgmii/[clock format [clock seconds] -format %Y%m%d_%H%M%S]_[pid]]
if {![file exists fcapz/rtl/fcapz_eio_xilinxus.v]} {
    error "Initialize the fcapz submodule with git submodule update --init -- fcapz"
}

file mkdir $outdir
create_project -in_memory -part $part
set_property target_language Verilog [current_project]
set_property include_dirs [list rtl fcapz/rtl] [current_fileset]
set_property verilog_define {SYNTHESIS=1 XILINX_ULTRASCALE_PLUS=1} [current_fileset]

foreach filelist {rtl/eth_mac_sys.f rtl/eth_mac_sys_l3.f} {
    set fd [open $filelist r]
    set files {}
    while {[gets $fd line] >= 0} {
        set line [string trim $line]
        if {$line ne "" && ![string match "#*" $line]} {
            lappend files $line
        }
    }
    close $fd
    read_verilog $files
}
read_verilog [list \
    fpga/arty_a7/rtl/arp_responder.v \
    fpga/arty_a7/rtl/arty_tx_arbiter.v \
    fpga/zcu106/rtl/fmc_rgmii_phy.v \
    fpga/zcu106/rtl/fmc_sgmii_loop_test.v \
    fpga/zcu106/rtl/zcu106_eth_demo.v \
    fpga/zcu106/rtl/zcu106_opsero_rgmii_top.v \
    fcapz/rtl/jtag_tap/jtag_tap_xilinx7.v \
    fcapz/rtl/jtag_reg_iface.v \
    fcapz/rtl/fcapz_eio.v \
    fcapz/rtl/fcapz_eio_xilinx7.v \
    fcapz/rtl/fcapz_eio_xilinxus.v \
    fcapz/rtl/fcapz_async_fifo.v \
    fcapz/rtl/fcapz_ejtagaxi.v \
    fcapz/rtl/fcapz_ejtagaxi_xilinx7.v \
    fcapz/rtl/fcapz_ejtagaxi_xilinxus.v \
]
set rx_timing_xdc fpga/zcu106/constraints/opsero_rgmii_rx_timing.xdc
read_xdc fpga/zcu106/constraints/opsero_rgmii.xdc
read_xdc $rx_timing_xdc
# Enable the vendor XPM FIFO timing constraints in this non-project flow.
auto_detect_xpm
synth_design -top $top -part $part -flatten_hierarchy rebuilt
write_checkpoint -force $outdir/post_synth.dcp

# Model the 88E151x's internal TX sampling at the forwarded clock plus
# 1.9 ns. Table 173 specifies -0.9 ns setup and 2.7 ns hold at the pin.
# At that shifted reference the limits are 1.0 ns setup and 0.8 ns hold,
# before the same 0.2 ns board-skew allowance as on RX.
create_generated_clock -name rgmii_phy_sample -source [get_pins u_clk125/O] \
    -edges {1 2 3} -edge_shift {1.9 1.9 1.9} [get_ports RGMII_TXC]
update_timing
set sample_rise [lindex [get_property WAVEFORM [get_clocks rgmii_phy_sample]] 0]
if {$sample_rise eq "" || abs($sample_rise - 1.9) > 0.01} {
    error "Expected the PHY sampling edge at 1.9 ns, got $sample_rise ns"
}
set tx_bus [get_ports {RGMII_TXD[*] RGMII_TX_CTL}]
set tx_max_delay 1.2
set tx_min_delay -1.0
set_output_delay -clock rgmii_phy_sample -max $tx_max_delay $tx_bus
set_output_delay -clock rgmii_phy_sample -min $tx_min_delay $tx_bus
set_output_delay -clock rgmii_phy_sample -clock_fall -add_delay -max $tx_max_delay $tx_bus
set_output_delay -clock rgmii_phy_sample -clock_fall -add_delay -min $tx_min_delay $tx_bus

# The asynchronous assertion only enters the reset synchronizer's CLR
# pins. The synchronized release to the IDELAYCTRL remains timed.
set cal_reset_cells [get_cells -regexp {^delay_ctrl_reset_sync_reg\[[01]\]$}]
set cal_reset_pins [get_pins -of_objects $cal_reset_cells -filter {REF_PIN_NAME == CLR}]
if {[llength $cal_reset_pins] != 2} {error "Expected two calibration reset synchronizer CLR pins"}
set_false_path -to $cal_reset_pins

set bscan_cells [get_cells -hierarchical -filter {REF_NAME == BSCANE2}]
if {[llength $bscan_cells] != 3} {
    error "Expected three bscan chains"
}
set jtag_clocks {}
foreach bscan $bscan_cells {
    set clock_name tck_user[get_property JTAG_CHAIN $bscan]
    create_clock -name $clock_name -period 100.0 [get_pins $bscan/INTERNAL_TCK]
    if {$clock_name ni [get_clocks -of_objects [get_pins $bscan/TCK]]} {
        error "BSCAN clock did not propagate to TCK: $bscan"
    }
    lappend jtag_clocks $clock_name
}

set tx_clocks [get_clocks -include_generated_clocks sysclk_300]
set app_clock [get_clocks -of_objects [get_pins u_clk125/O]]
set mgmt_clock [get_clocks -of_objects [get_pins u_clk50/O]]
set rx_clock [get_clocks rgmii_rxc]
if {![llength $app_clock] || abs([get_property PERIOD $app_clock] - 8.0) > 0.01} {
    error "Expected a 125 MHz RGMII application clock"
}
set_clock_groups -asynchronous -group $mgmt_clock -group $jtag_clocks
set_clock_groups -asynchronous -group $rx_clock -group $jtag_clocks
# Keep the physical bounds on the RX FIFO pointer crossing and the XPM
# constraints inside the JTAG bridge. The TXC and data are related clocks.
set_max_delay -datapath_only 8.0 -from $tx_clocks -to $rx_clock
set_max_delay -datapath_only 8.0 -from $rx_clock -to $tx_clocks
set_max_delay -datapath_only 8.0 -from $app_clock -to $jtag_clocks
set_max_delay -datapath_only 8.0 -from $jtag_clocks -to $app_clock

# Preserve the characterized insertion delay on the source-synchronous
# RX clock, which the fixed, calibrated IDELAYE3 data delays compensate.
set_property LOC BUFGCE_X1Y104 [get_cells u_rxc]
set_property USER_CLOCK_ROOT X2Y4 [get_nets -of_objects [get_pins u_rxc/O]]

opt_design
place_design
route_design

# The RX clock insertion delay depends on the routed clock tree. If an
# input path misses timing, center the calibrated data delay in the routed
# setup/hold window. The final signoff still checks the actual paths.
set rx_bus [get_ports {RGMII_RXD[*] RGMII_RX_CTL}]
set rx_setup [get_property SLACK [get_timing_paths -from $rx_bus -max_paths 1 -setup]]
set rx_hold [get_property SLACK [get_timing_paths -from $rx_bus -max_paths 1 -hold]]
if {$rx_setup eq "" || $rx_hold eq ""} {error "Could not find timed RGMII RX paths"}
if {$rx_setup < 0 || $rx_hold < 0} {
    set delays [get_cells -hierarchical -filter {REF_NAME == IDELAYE3 && NAME =~ gen_rx_delay*}]
    set current_delay [lsort -unique [get_property DELAY_VALUE $delays]]
    if {[llength $delays] != 5 || [llength $current_delay] != 1} {
        error "Expected five matching RGMII RX input delays"
    }
    # Shifting by half the slack difference balances both checks. UG571
    # limits the calibrated UltraScale+ IDELAYE3 range to 0–1100 ps.
    set centered_delay [expr {round($current_delay + 500.0 * ($rx_setup - $rx_hold))}]
    set centered_delay [expr {max(0, min(1100, $centered_delay))}]
    puts "RGMII RX input delay: $current_delay ps -> $centered_delay ps after routing"
    set_property DELAY_VALUE $centered_delay $delays
    update_timing -full
}
report_route_status -file $outdir/route_status.rpt
report_utilization -file $outdir/utilization.rpt
report_methodology -file $outdir/methodology.rpt
report_cdc -details -file $outdir/cdc.rpt
report_drc -file $outdir/drc.rpt

# Vivado's diagnostics can replay the project XDC when a DCP is open.
# Restore the RX constraints and verify every DDR edge on the live design
# before recording the bitstream timing evidence.
source $rx_timing_xdc
update_timing
require_rgmii_io_delays $rx_bus $rx_clock input $rx_min_delay $rx_max_delay
require_rgmii_io_delays $tx_bus [get_clocks rgmii_phy_sample] output $tx_min_delay $tx_max_delay
write_checkpoint -force $outdir/post_route.dcp
report_clocks -file $outdir/clocks.rpt
report_clock_interaction -file $outdir/clock_interaction.rpt
check_timing -verbose -file $outdir/check_timing.rpt
report_timing_summary -report_unconstrained -file $outdir/timing.rpt
report_timing -from $rx_bus -delay_type min_max \
    -max_paths 10 -file $outdir/rgmii_rx_timing.rpt
report_timing -to $tx_bus -delay_type min_max -max_paths 10 -file $outdir/rgmii_tx_timing.rpt
report_pulse_width -warn_on_violation -file $outdir/pulse_width.rpt
report_bus_skew -file $outdir/bus_skew.rpt

source [file join [file dirname [info script]] opsero_timing_signoff.tcl]
require_opsero_timing $outdir/timing.rpt
require_opsero_bus_skew $outdir/bus_skew.rpt
write_bitstream -force $outdir/$top.bit
puts "Bitstream: $outdir/$top.bit"
