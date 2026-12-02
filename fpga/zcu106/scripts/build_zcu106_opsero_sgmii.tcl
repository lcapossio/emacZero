# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# Run from the repository root.
# vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_sgmii.tcl

set_param general.maxThreads 2
set part xczu7ev-ffvc1156-2-e
set top zcu106_opsero_sgmii_top
set outdir [file normalize build_zcu106_opsero_sgmii/[clock format [clock seconds] -format %Y%m%d_%H%M%S]_[pid]]
if {![file exists fcapz/rtl/fcapz_eio_xilinxus.v]} {
    error "Initialize the fcapz submodule with git submodule update --init -- fcapz"
}

file mkdir $outdir/ip
create_project -in_memory -part $part
set_property target_language Verilog [current_project]
set_property include_dirs [list rtl fcapz/rtl] [current_fileset]
set_property verilog_define {SYNTHESIS=1 XILINX_ULTRASCALE_PLUS=1} [current_fileset]

# DP0 on HPC0 uses GTHE4_CHANNEL_X0Y14 and GBTCLK0 from the FMC oscillator.
create_ip -name gig_ethernet_pcs_pma -vendor xilinx.com -library ip \
    -module_name pcs_opsero_sgmii -dir $outdir/ip
set pcs [get_ips pcs_opsero_sgmii]
set_property -dict [list \
    CONFIG.Standard             SGMII \
    CONFIG.Physical_Interface   Transceiver \
    CONFIG.GT_Type              GTH \
    CONFIG.GT_Location          X0Y14 \
    CONFIG.RefClkSrc             clk0 \
    CONFIG.RefClkRate            125 \
    CONFIG.RxGmiiClkSrc          TXOUTCLK \
    CONFIG.DrpClkRate            50.0 \
    CONFIG.SupportLevel          Include_Shared_Logic_in_Core \
    CONFIG.EMAC_IF_TEMAC          TEMAC \
    CONFIG.SGMII_PHY_Mode        false \
    CONFIG.Auto_Negotiation      true \
    CONFIG.Management_Interface false \
] $pcs
generate_target all $pcs
synth_ip $pcs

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
    fpga/zcu106/rtl/fmc_sgmii_phy.v \
    fpga/zcu106/rtl/fmc_sgmii_loop_test.v \
    fpga/zcu106/rtl/fmc_sgmii_link_gate.v \
    fpga/zcu106/rtl/zcu106_eth_demo.v \
    fpga/zcu106/rtl/zcu106_opsero_sgmii_top.v \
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
read_xdc fpga/zcu106/constraints/opsero_sgmii.xdc
synth_design -top $top -part $part -flatten_hierarchy rebuilt

# The FMC reference and carrier oscillator are physically unrelated. The
# application port shares the PCS's TX-derived 125 MHz GMII clock.
set carrier_clocks [get_clocks -include_generated_clocks sysclk_300]
set fmc_clocks [get_clocks -include_generated_clocks fmc_refclk]
set gmii_clocks [get_clocks -of_objects [get_pins u_pcs/userclk2_out]]
if {![llength $gmii_clocks]} {
    error "The PCS-generated GMII clock is missing from timing analysis"
}
foreach clk $gmii_clocks {
    if {abs([get_property PERIOD $clk] - 8.0) > 0.01} {
        error "Expected a 125 MHz GMII clock, got $clk at [get_property PERIOD $clk] ns"
    }
}
set fmc_clocks [lsort -unique [concat $fmc_clocks $gmii_clocks]]
set bscan_cells [get_cells -hierarchical -filter {REF_NAME == BSCANE2}]
if {[llength $bscan_cells] != 3} {
    error "Expected USER2, USER3 and USER4 BSCAN connections"
}
# UG570 uses the hard INTERNAL_TCK pin so the timing arcs through BSCANE2
# reach both the fabric TCK output and the hard TDO register.
set jtag_clocks {}
foreach bscan $bscan_cells {
    set clock_name tck_user[get_property JTAG_CHAIN $bscan]
    create_clock -name $clock_name -period 100.0 [get_pins $bscan/INTERNAL_TCK]
    set propagated [get_clocks -of_objects [get_pins $bscan/TCK]]
    if {$clock_name ni $propagated} {
        error "The clock on $bscan/INTERNAL_TCK did not propagate to TCK"
    }
    lappend jtag_clocks $clock_name
}
set_clock_groups -asynchronous -group $carrier_clocks -group $fmc_clocks
set_clock_groups -asynchronous -group $carrier_clocks -group $jtag_clocks
# Do not cut JTAG-to-GMII paths with a clock group. The XPM FIFOs in the
# fcapz AXI bridge supply specific delay bounds for their synchronizers.
# This clock-to-clock bound covers the remaining debug CDC paths.
set_max_delay -datapath_only 8.0 -from $jtag_clocks -to $gmii_clocks
set_max_delay -datapath_only 8.0 -from $gmii_clocks -to $jtag_clocks

write_checkpoint -force $outdir/post_synth.dcp
opt_design
place_design
route_design
write_checkpoint -force $outdir/post_route.dcp
report_utilization -file $outdir/utilization.rpt
report_clocks -file $outdir/clocks.rpt
report_clock_interaction -file $outdir/clock_interaction.rpt
check_timing -verbose -file $outdir/check_timing.rpt
report_timing_summary -report_unconstrained -file $outdir/timing.rpt
report_bus_skew -file $outdir/bus_skew.rpt
report_methodology -file $outdir/methodology.rpt
report_cdc -details -file $outdir/cdc.rpt
report_drc -file $outdir/drc.rpt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
puts "WNS = $wns ns, WHS = $whs ns"
if {$wns eq "" || $whs eq "" || $wns < 0 || $whs < 0} {
    error "Timing closure failed; see $outdir/timing.rpt"
}
write_bitstream -force $outdir/$top.bit
puts "Bitstream: $outdir/$top.bit"
