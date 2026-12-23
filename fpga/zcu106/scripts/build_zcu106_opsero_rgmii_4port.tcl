# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# From the repository root:
# vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii_4port.tcl
# Append -tclargs switch for the four-port learning switch image, or
# -tclargs ip A.B.C.D to give endpoint P0 that address (P1-P3 follow).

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

proc rgmii_bus {port direction} {
    set prefix [expr {$direction eq "rx" ? "RGMII_RX" : "RGMII_TX"}]
    set names {}
    for {set bit 0} {$bit < 4} {incr bit} {
        lappend names "${prefix}D\[[expr {4 * $port + $bit}]\]"
    }
    lappend names "${prefix}_CTL\[$port\]"
    set ports [get_ports $names]
    if {[llength $ports] != 5} {error "Expected five $direction pins on P$port"}
    return $ports
}

proc port_delays {port type prefix count} {
    set delays {}
    foreach cell [get_cells -hierarchical -filter "REF_NAME == $type"] {
        if {[string first "gen_port\[$port\].$prefix" $cell] == 0} {
            lappend delays $cell
        }
    }
    if {[llength $delays] != $count} {error "Expected $count $type cells named $prefix on P$port"}
    return $delays
}

# Shift a port's fixed delays by half the difference between the routed
# setup and hold slack, which balances both checks. UG571 limits the
# calibrated UltraScale+ delay range to 0-1100 ps. Delaying RX data moves
# setup margin to hold; delaying RXC or TXC moves hold margin to setup.
proc center_delays {delays setup hold knob} {
    set current [lsort -unique [get_property DELAY_VALUE $delays]]
    if {[llength $current] != 1} {error "Expected matching delays on $delays"}
    set shift [expr {$knob eq "data" ? $setup - $hold : $hold - $setup}]
    set value [expr {max(0, min(1100, round($current + 500.0 * $shift)))}]
    set_property DELAY_VALUE $value $delays
    return [list $current $value]
}

proc rx_slack {port} {
    set bus [rgmii_bus $port rx]
    set setup [get_property SLACK [get_timing_paths -from $bus -max_paths 1 -setup]]
    set hold [get_property SLACK [get_timing_paths -from $bus -max_paths 1 -hold]]
    if {$setup eq "" || $hold eq ""} {error "Could not find timed RGMII RX paths on P$port"}
    return [list $setup $hold]
}

# Move a routed RX clock to another clock root and route its tree again.
proc reroot_rx_clock {port root} {
    set net [get_nets -of_objects [get_pins "gen_port\[$port\].u_rxc/O"]]
    route_design -unroute -nets $net
    set_property USER_CLOCK_ROOT $root $net
    update_clock_routing
    route_design -nets $net
    if {[get_property CLOCK_ROOT $net] ne $root} {error "P$port RX clock did not move to $root"}
}

set_param general.maxThreads 2
set part xczu7ev-ffvc1156-2-e
set top zcu106_opsero_rgmii_4port_top
set switch_mode 0
set ip_generic {}
set args $argv
while {[llength $args]} {
    set args [lassign $args arg]
    if {$arg eq {switch}} {
        set switch_mode 1
    } elseif {$arg eq {ip} && [llength $args] &&
              [regexp {^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$} [lindex $args 0] -> a b c d] &&
              $a < 256 && $b < 256 && $c < 256 && $d < 253} {
        set ip_generic [format "IP_BASE=32'h%02x%02x%02x%02x" $a $b $c $d]
        set args [lrange $args 1 end]
    } else {
        error "Expected 'switch' or 'ip A.B.C.D' (last octet below 253), got '$argv'"
    }
}
if {$switch_mode && $ip_generic ne {}} {error "The switch image has no IP endpoints"}
set image $top
set output_root build_zcu106_opsero_rgmii_4port
if {$switch_mode} {
    append image _switch
    append output_root _switch
}
set outdir [file normalize $output_root/[clock format [clock seconds] -format %Y%m%d_%H%M%S]_[pid]]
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
        if {$line ne "" && ![string match "#*" $line]} {lappend files $line}
    }
    close $fd
    read_verilog $files
}
read_verilog [list \
    fpga/arty_a7/rtl/arp_responder.v \
    fpga/arty_a7/rtl/arty_tx_arbiter.v \
    fpga/zcu106/rtl/fmc_rgmii_phy.v \
    fpga/zcu106/rtl/fmc_rgmii_mac_lane.v \
    fpga/zcu106/rtl/fmc_csr_read_mux.v \
    fpga/zcu106/rtl/fmc_sgmii_loop_test.v \
    fpga/zcu106/rtl/fmc_sgmii_switch.v \
    fpga/zcu106/rtl/zcu106_eth_demo.v \
    fpga/zcu106/rtl/zcu106_opsero_rgmii_4port_top.v \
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
set rx_timing_xdc fpga/zcu106/constraints/opsero_rgmii_4port_rx_timing.xdc
read_xdc fpga/zcu106/constraints/opsero_rgmii_4port.xdc
read_xdc $rx_timing_xdc
# Enable the vendor XPM FIFO timing constraints in the JTAG bridge.
auto_detect_xpm
set synth [list synth_design -top $top -part $part -flatten_hierarchy rebuilt \
    -generic SWITCH_MODE=$switch_mode]
if {$ip_generic ne {}} {lappend synth -generic $ip_generic}
{*}$synth
write_checkpoint -force $outdir/post_synth.dcp

# Model each 88E151x's internal TX sampling at its forwarded clock plus
# 1.9 ns. Table 173 specifies -0.9 ns setup and 2.7 ns hold at the pin.
# At that shifted reference the limits are 1.0 ns setup and 0.8 ns hold,
# before the same 0.2 ns board-skew allowance as on RX.
set tx_max_delay 1.2
set tx_min_delay -1.0
set sample_clocks {}
foreach port {0 1 2 3} {
    set name rgmii_phy_sample$port
    create_generated_clock -name $name -source [get_pins u_clk125/O] \
        -edges {1 2 3} -edge_shift {1.9 1.9 1.9} [get_ports "RGMII_TXC\[$port\]"]
    set tx_bus [rgmii_bus $port tx]
    set_output_delay -clock $name -max $tx_max_delay $tx_bus
    set_output_delay -clock $name -min $tx_min_delay $tx_bus
    set_output_delay -clock $name -clock_fall -add_delay -max $tx_max_delay $tx_bus
    set_output_delay -clock $name -clock_fall -add_delay -min $tx_min_delay $tx_bus
    lappend sample_clocks $name
}
update_timing
foreach name $sample_clocks {
    set sample_rise [lindex [get_property WAVEFORM [get_clocks $name]] 0]
    if {$sample_rise eq "" || abs($sample_rise - 1.9) > 0.01} {
        error "Expected the $name edge at 1.9 ns, got $sample_rise ns"
    }
}

# The asynchronous assertion only enters the reset synchronizer's CLR
# pins and the controller reset register's PRE pin. The synchronized
# release to the IDELAYCTRL remains timed.
set cal_reset_cells [get_cells -regexp {^delay_ctrl_reset_sync_reg\[[01]\]$}]
set cal_reset_pins [get_pins -of_objects $cal_reset_cells -filter {REF_PIN_NAME == CLR}]
if {[llength $cal_reset_pins] != 2} {error "Expected two calibration reset synchronizer CLR pins"}
set cal_reset_preset [get_pins -of_objects [get_cells delay_ctrl_reset_reg] -filter {REF_PIN_NAME == PRE}]
if {[llength $cal_reset_preset] != 1} {error "Expected one calibration reset register PRE pin"}
set_false_path -to [concat $cal_reset_pins $cal_reset_preset]

set tx_clocks [get_clocks -include_generated_clocks sysclk_300]
set app_clock [get_clocks -of_objects [get_pins u_clk125/O]]
set mgmt_clock [get_clocks -of_objects [get_pins u_clk50/O]]
set rx_clocks [get_clocks {rgmii_rxc0 rgmii_rxc1 rgmii_rxc2 rgmii_rxc3}]
if {![llength $app_clock] || abs([get_property PERIOD $app_clock] - 8.0) > 0.01} {
    error "Expected a 125 MHz RGMII application clock"
}
if {[llength $rx_clocks] != 4} {error "Expected four RGMII RX clocks"}

# The JTAG crossings are diagnostic snapshots (USER2, USER3) and the CSR
# read bridge (USER4), whose own synchronizers carry each crossing. Keep
# them physically short, as in the one-port image.
set bscan_cells [get_cells -hierarchical -filter {REF_NAME == BSCANE2}]
if {[llength $bscan_cells] != 3} {error "Expected USER2, USER3, and USER4 BSCAN connections"}
foreach bscan $bscan_cells {
    set name tck_user[get_property JTAG_CHAIN $bscan]
    create_clock -name $name -period 100.0 [get_pins $bscan/INTERNAL_TCK]
    if {$name ni [get_clocks -of_objects [get_pins $bscan/TCK]]} {
        error "$name did not propagate to TCK"
    }
    set_max_delay -datapath_only 8.0 -from $tx_clocks -to [get_clocks $name]
    set_max_delay -datapath_only 8.0 -from [get_clocks $name] -to $tx_clocks
    set_max_delay -datapath_only 8.0 -from $rx_clocks -to [get_clocks $name]
}
# Keep the physical bound on each port's RX FIFO pointer crossing.
foreach rx_clock $rx_clocks {
    set_max_delay -datapath_only 8.0 -from $tx_clocks -to $rx_clock
    set_max_delay -datapath_only 8.0 -from $rx_clock -to $tx_clocks
}

# P0 keeps the BUFGCE and clock root of the characterized one-port image.
# P2's clock root otherwise drifts between runs, which moves its RX window
# by about 0.4 ns. P1 and P3 enter through fabric routing. Opsero's ZCU106
# design places their buffers in the I/O bank's clock region, or timing
# cannot close.
foreach port {0 1 2 3} \
        site {BUFGCE_X1Y104 BUFGCE_X1Y117 BUFGCE_X1Y143 BUFGCE_X1Y138} \
        root {X2Y4 X1Y4 X2Y5 X1Y5} {
    set buffer [get_cells "gen_port\[$port\].u_rxc"]
    if {[llength $buffer] != 1} {error "Missing the P$port RXC buffer"}
    set_property LOC $site $buffer
    set_property USER_CLOCK_ROOT $root [get_nets -of_objects [get_pins $buffer/O]]
}

opt_design
place_design
route_design

# P1 and P3 have an edge-aligned RXC and no RX delay cells. Their window
# moves by up to 0.1 ns with the placement of each clock's fabric loads.
# Their clock root is the only fine adjustment: try the placed root and
# the regions next to it, and keep the one with the most worst-case slack.
foreach port {1 3} candidates {{X1Y4 X1Y3 X2Y3} {X1Y5 X1Y4 X2Y4}} {
    set best_root {}
    set best_margin -1e9
    set current [lindex $candidates 0]
    foreach root $candidates {
        if {$root ne $current} {
            reroot_rx_clock $port $root
            set current $root
        }
        lassign [rx_slack $port] setup hold
        puts "P$port RGMII RX at clock root $root: setup $setup ns, hold $hold ns"
        if {min($setup, $hold) > $best_margin} {
            set best_margin [expr {min($setup, $hold)}]
            set best_root $root
        }
    }
    if {$current ne $best_root} {reroot_rx_clock $port $best_root}
    puts "P$port RGMII RX clock root: $best_root"
}

# Each RX clock's insertion delay depends on its routed clock tree. Center
# the P0 and P2 RX data delays and every TXC delay in the routed window.
set centered {}
foreach port {0 1 2 3} {
    foreach direction {rx tx} {
        set bus [rgmii_bus $port $direction]
        set side [expr {$direction eq "rx" ? "-from" : "-to"}]
        set setup [get_property SLACK [get_timing_paths $side $bus -max_paths 1 -setup]]
        set hold [get_property SLACK [get_timing_paths $side $bus -max_paths 1 -hold]]
        if {$setup eq "" || $hold eq ""} {error "Could not find timed RGMII $direction paths on P$port"}
        if {$direction eq "rx" && $port % 2} {
            puts "P$port RGMII RX: setup $setup ns, hold $hold ns, no delay cells"
            lappend centered "P$port.rx=none"
            continue
        }
        if {$direction eq "tx"} {
            set delays [port_delays $port ODELAYE3 u_txc_delay 1]
            set knob clock
        } else {
            set delays [port_delays $port IDELAYE3 gen_rx_delay 5]
            set knob data
        }
        lassign [center_delays $delays $setup $hold $knob] old_value new_value
        puts "P$port RGMII [string toupper $direction]: setup $setup ns, hold $hold ns,\
              delay $old_value -> $new_value ps"
        lappend centered "P$port.$direction=$new_value"
    }
}
update_timing -full
puts "RGMII delays after routing: $centered"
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
foreach port {0 1 2 3} {
    if {$port % 2} {
        require_rgmii_io_delays [rgmii_bus $port rx] [get_clocks rgmii_rxc$port] input \
            $rx_edge_min_delay $rx_edge_max_delay
    } else {
        require_rgmii_io_delays [rgmii_bus $port rx] [get_clocks rgmii_rxc$port] input \
            $rx_min_delay $rx_max_delay
    }
    require_rgmii_io_delays [rgmii_bus $port tx] [get_clocks rgmii_phy_sample$port] output \
        $tx_min_delay $tx_max_delay
}
write_checkpoint -force $outdir/post_route.dcp
report_clocks -file $outdir/clocks.rpt
report_clock_interaction -file $outdir/clock_interaction.rpt
check_timing -verbose -file $outdir/check_timing.rpt
report_timing_summary -report_unconstrained -file $outdir/timing.rpt
report_timing -from [get_ports {RGMII_RXD[*] RGMII_RX_CTL[*]}] -delay_type min_max \
    -max_paths 40 -file $outdir/rgmii_rx_timing.rpt
report_timing -to [get_ports {RGMII_TXD[*] RGMII_TX_CTL[*]}] -delay_type min_max \
    -max_paths 40 -file $outdir/rgmii_tx_timing.rpt
report_pulse_width -warn_on_violation -file $outdir/pulse_width.rpt

source [file join [file dirname [info script]] opsero_timing_signoff.tcl]
require_opsero_timing $outdir/timing.rpt
write_bitstream -force $outdir/$image.bit
puts "Bitstream: $outdir/$image.bit"
