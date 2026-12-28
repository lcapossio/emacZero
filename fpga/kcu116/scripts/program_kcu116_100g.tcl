# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# =============================================================================
# program_kcu116_100g.tcl - Program the KCU116 100G bitstream over JTAG
# Usage: vivado -mode batch -source fpga/kcu116/scripts/program_kcu116_100g.tcl
#            [-tclargs <bitfile>]
# Default bitfile: build_kcu116_100g/kcu116_100g_top.bit. Run from the
# repository root directory.
# =============================================================================

set bitfile [expr {[llength $argv] > 0 ? [lindex $argv 0] : "build_kcu116_100g/kcu116_100g_top.bit"}]

if {![file exists $bitfile]} {
    puts "ERROR: Bitstream not found: $bitfile"
    puts "Run build_kcu116_100g.tcl first."
    exit 1
}

open_hw_manager
connect_hw_server -allow_non_jtag

# Other boards may share the hw_server, so search every JTAG target for the
# KCU116 xcku5p; pick the FPGA by name.
set device ""
foreach target [get_hw_targets] {
    if {[catch {open_hw_target $target}]} {
        continue
    }
    set device [lindex [get_hw_devices -quiet -filter {NAME =~ xcku5p*}] 0]
    if {$device ne ""} {
        puts "Using $device on $target"
        break
    }
    close_hw_target $target
}
if {$device eq ""} {
    puts "ERROR: no xcku5p* device found on any JTAG target: [get_hw_targets]"
    exit 1
}
current_hw_device $device
set_property PROGRAM.FILE $bitfile $device

puts "Programming $device with $bitfile ..."
program_hw_devices $device

puts "Programming complete."
close_hw_target
disconnect_hw_server
close_hw_manager
