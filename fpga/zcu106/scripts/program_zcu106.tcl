# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# =============================================================================
# program_zcu106.tcl - Program the ZCU106 PL via Vivado Hardware Manager
# Usage: vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl
#            [-tclargs <bitfile> [<hw_target> [<jtag_hz>]]]
# Use the full hw_target from get_hw_targets to select a particular cable.
# Default bitfile: build_zcu106/zcu106_top.bit (the loopback build is
# build_zcu106_lb/zcu106_top.bit). Run from the repository root directory.
# =============================================================================

if {[llength $argv] > 3} {
    error "Expected -tclargs <bitfile> ?hw_target? ?jtag_hz?"
}
set bitfile [expr {[llength $argv] > 0 ? [lindex $argv 0] : "build_zcu106/zcu106_top.bit"}]
set target [lindex $argv 1]
set jtag_hz [lindex $argv 2]
if {[llength $argv] >= 2 && $target eq ""} {
    error "Expected a nonempty hw_target when selecting a JTAG cable"
}
if {$jtag_hz ne "" && (![string is integer -strict $jtag_hz] || $jtag_hz <= 0)} {
    error "Expected a positive JTAG frequency in Hz"
}

if {![file exists $bitfile]} {
    puts "ERROR: Bitstream not found: $bitfile"
    puts "Run build_zcu106.tcl first."
    exit 1
}

open_hw_manager
connect_hw_server -allow_non_jtag

# A shared hardware server may see several carriers. Without a cable
# selection, check all accessible targets before programming any FPGA.
set targets [get_hw_targets]
# Hardware Manager identifies the ZCU106 FPGA as either xczu7_0 or
# xczu7ev, depending on the cable and Vivado device discovery.
set device_filter {NAME == xczu7 || NAME =~ xczu7_* || NAME == xczu7ev || NAME =~ xczu7ev_*}
if {$target eq ""} {
    set candidates {}
    foreach candidate $targets {
        if {[catch {open_hw_target $candidate}]} {
            continue
        }
        if {[llength [get_hw_devices -quiet -filter $device_filter]]} {
            lappend candidates $candidate
        }
        close_hw_target $candidate
    }
    if {[llength $candidates] != 1} {
        error "Expected one target with an xczu7ev, found [llength $candidates] ($candidates). Pass the exact hw_target. Available targets: $targets"
    }
    set target [lindex $candidates 0]
} elseif {$target ni $targets} {
    error "JTAG target $target is unavailable. Available targets: $targets"
}

if {$jtag_hz ne ""} {
    set_property PARAM.FREQUENCY $jtag_hz [get_hw_targets $target]
}
open_hw_target $target
if {$jtag_hz ne ""} {
    set actual_hz [get_property PARAM.FREQUENCY [get_hw_targets $target]]
    if {![string is double -strict $actual_hz] || !($actual_hz > 0 && $actual_hz <= $jtag_hz)} {
        error "JTAG target $target reports $actual_hz Hz, expected no more than $jtag_hz Hz"
    }
    puts "JTAG clock: $actual_hz Hz"
}
set devices [get_hw_devices -quiet -filter $device_filter]
if {[llength $devices] != 1} {
    error "Expected one xczu7ev on $target, found [llength $devices]"
}
set device [lindex $devices 0]
puts "Using $device on $target"
current_hw_device $device
set_property PROGRAM.FILE $bitfile $device

puts "Programming $device with $bitfile ..."
program_hw_devices $device

puts "Programming complete."
close_hw_target
disconnect_hw_server
close_hw_manager
