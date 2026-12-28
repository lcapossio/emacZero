# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# =============================================================================
# build_kcu116_100g.tcl - Vivado non-project build of the 100GBASE-R CAUI-4
# loopback test design (kcu116_100g_top) for the AMD KCU116, all four SFP28
# cages. No IP is generated: the GTY transceiver primitives are instantiated
# directly. Needs Vivado with Kintex UltraScale+ device support.
# Usage: vivado -mode batch -source fpga/kcu116/scripts/build_kcu116_100g.tcl
# Output goes to build_kcu116_100g/. Run from the repository root directory.
# =============================================================================

set part   xcku5p-ffvb676-2-e
set top    kcu116_100g_top
set outdir build_kcu116_100g

file mkdir $outdir
create_project -in_memory -part $part
set_property target_language Verilog [current_project]

# -----------------------------------------------------------------------------
# Sources
# -----------------------------------------------------------------------------
set_property include_dirs [list rtl fpga/kcu116/rtl fpga/zcu106/rtl fcapz/rtl] [current_fileset]
read_verilog [list \
    rtl/pcs100g_scrambler.v \
    rtl/pcs100g_tx.v \
    rtl/pcs100g_rx_lane.v \
    rtl/pcs100g_rx.v \
    rtl/eth100g_crc.v \
    rtl/eth_mac_100g_tx.v \
    rtl/eth_mac_100g_rx.v \
    fpga/zcu106/rtl/gt10g_reset.v \
    fpga/kcu116/rtl/gtye4_common_100g.v \
    fpga/kcu116/rtl/gtye4_channel_100g.v \
    fpga/kcu116/rtl/gt100g_quad.v \
    fpga/kcu116/rtl/eth100g_test_gen.v \
    fpga/kcu116/rtl/eth100g_test_chk.v \
    fpga/kcu116/rtl/eth100g_line_inject.v \
    fpga/kcu116/rtl/kcu116_100g_top.v \
    fcapz/rtl/jtag_tap/jtag_tap_xilinx7.v \
    fcapz/rtl/jtag_reg_iface.v \
    fcapz/rtl/fcapz_eio.v \
    fcapz/rtl/fcapz_eio_xilinx7.v \
    fcapz/rtl/fcapz_eio_xilinxus.v \
]
read_xdc fpga/kcu116/constraints/kcu116_100g.xdc
set_property verilog_define {SYNTHESIS=1 XILINX_ULTRASCALE_PLUS=1} [current_fileset]

# -----------------------------------------------------------------------------
# Synthesis and implementation
# -----------------------------------------------------------------------------
puts "============================================================"
puts "  Synthesizing $top for $part"
puts "============================================================"
synth_design -top $top -part $part -flatten_hierarchy rebuilt
write_checkpoint -force $outdir/post_synth.dcp
report_utilization -file $outdir/utilization_synth.rpt

# Clock check. The XDC names the clocks Vivado derives on lane 0's TXOUTCLK
# and RXOUTCLK (390.625 MHz); tx_clk and rx_clk are their BUFG_GT /2. If the
# renaming fails (critical warnings Constraints 18-851, Vivado 12-4739),
# the fabric would be unclocked and the timing check below would pass on
# unconstrained logic, so stop.
proc check_clocks {} {
    set ok 1
    foreach n {txoutclk rxoutclk} {
        set c [get_clocks -quiet $n]
        if {[llength $c] != 1} {
            puts "ERROR: clock $n is not defined (the XDC rename found no derived GT clock)"
            set ok 0
        } elseif {abs([get_property PERIOD $c] - 2.56) > 0.01} {
            puts "ERROR: clock $n has period [get_property PERIOD $c] ns, expected 2.56"
            set ok 0
        }
    }
    foreach pin {u_quad/u_txusrclk2/O u_quad/u_rxusrclk2/O} {
        set c [get_clocks -quiet -of_objects [get_pins $pin]]
        if {[llength $c] != 1 || abs([get_property PERIOD $c] - 5.12) > 0.01} {
            puts "ERROR: $pin carries clocks {$c}, expected one clock of 5.12 ns"
            set ok 0
        }
    }
    set r [check_timing -quiet -override_defaults no_clock -return_string]
    if {[regexp {There (?:is|are) (\d+) register/latch pins? with no clock} $r -> n] && $n > 0} {
        puts "ERROR: $n register/latch pins with no clock"
        set ok 0
    }
    return $ok
}
if {![check_clocks]} { exit 1 }

puts "============================================================"
puts "  Running implementation"
puts "============================================================"
opt_design
place_design
phys_opt_design
route_design
# a second physical optimization pass on the routed design; it does
# nothing when timing is already met
if {[get_property SLACK [get_timing_paths -max_paths 1 -setup]] < 0} {
    phys_opt_design
}
write_checkpoint -force $outdir/post_route.dcp

# Placement check: the four channels and the COMMON in one quad, and the
# reference clock buffer on that quad's MGTREFCLK1 buffer (IBUFDS1), the one
# the M7/M6 pins and QPLL0's GTREFCLK10 input belong to.
set cm [get_cells -hierarchical -filter {REF_NAME == GTYE4_COMMON}]
set ib [get_cells -hierarchical -filter {REF_NAME == IBUFDS_GTE4}]
set cm_site [get_property LOC $cm]
set ok 1
if {[get_property LOC $ib] ne $cm_site ||
    [get_property BEL $ib] ne "GTYE4_COMMON.IBUFDS1_GTYE4"} {
    puts "ERROR: reference clock buffer on [get_property LOC $ib] [get_property BEL $ib], COMMON on $cm_site"
    set ok 0
}
set chs [get_cells -hierarchical -filter {REF_NAME == GTYE4_CHANNEL}]
if {[llength $chs] != 4} {
    puts "ERROR: [llength $chs] GTYE4_CHANNELs, expected 4"
    set ok 0
}
# Site names give the quad: GTYE4_CHANNEL_X<x>Y<4q..4q+3> belongs to
# GTYE4_COMMON_X<x>Y<q>. A name that does not parse fails the check.
if {![regexp {^GTYE4_COMMON_X(\d+)Y(\d+)$} $cm_site -> cm_x cm_y]} {
    puts "ERROR: COMMON site '$cm_site' does not parse: quad not checked"
    set ok 0
    set cm_x -1
    set cm_y -1
}
foreach ch $chs {
    set loc [get_property LOC $ch]
    puts "GT: $ch on $loc"
    if {![regexp {^GTYE4_CHANNEL_X(\d+)Y(\d+)$} $loc -> ch_x ch_y]} {
        puts "ERROR: channel site '$loc' does not parse: quad not checked"
        set ok 0
    } elseif {$ch_x != $cm_x || $ch_y / 4 != $cm_y} {
        puts "ERROR: $ch on $loc is not in the quad of the COMMON ($cm_site)"
        set ok 0
    }
}
puts "GT: COMMON on $cm_site, reference clock buffer [get_property BEL $ib]"
foreach p [get_pins -of $cm -filter {DIRECTION == IN && REF_PIN_NAME =~ GT*REFCLK*}] {
    if {[get_property TYPE [get_nets -of $p]] eq "SIGNAL"} {
        puts "Reference clock: [get_property REF_PIN_NAME $p] -> BEL pin [get_bel_pins -quiet -of $p]"
    }
}
if {!$ok} { exit 1 }

report_utilization -file $outdir/utilization_route.rpt
report_utilization -hierarchical -file $outdir/utilization_hier.rpt
report_timing_summary -file $outdir/timing.rpt
report_clocks -file $outdir/clocks.rpt
report_clock_interaction -file $outdir/clock_interaction.rpt
report_methodology -file $outdir/methodology.rpt
report_cdc -details -file $outdir/cdc.rpt
report_drc -file $outdir/drc.rpt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
puts "============================================================"
puts "  WNS = $wns ns, WHS = $whs ns"
puts "============================================================"
if {$wns < 0 || $whs < 0} {
    puts "ERROR: timing not met"
    exit 1
}

write_bitstream -force $outdir/$top.bit
puts "Bitstream: $outdir/$top.bit"
