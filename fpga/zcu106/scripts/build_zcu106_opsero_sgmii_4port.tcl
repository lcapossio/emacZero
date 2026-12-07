# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# From the repository root:
# vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_sgmii_4port.tcl
# Append -tclargs switch for the transparent Layer 2 switch image.

set_param general.maxThreads 2
set part xczu7ev-ffvc1156-2-e
set top zcu106_opsero_sgmii_4port_top
if {$argc != 0 && $argv ne {switch}} {error "Expected zero arguments or 'switch'"}
set switch_mode [expr {$argv eq {switch}}]
set image $top
set output_root build_zcu106_opsero_sgmii_4port
if {$switch_mode} {
    append image _switch
    append output_root _switch
}
set outdir [file normalize $output_root/[clock format [clock seconds] -format %Y%m%d_%H%M%S]_[pid]]
if {![file exists fcapz/rtl/fcapz_eio_xilinxus.v]} {
    error "Initialize the fcapz submodule with git submodule update --init -- fcapz"
}

file mkdir $outdir/ip
create_project -in_memory -part $part
set_property target_language Verilog [current_project]
set_property include_dirs [list rtl fcapz/rtl] [current_fileset]
set_property verilog_define {SYNTHESIS=1 XILINX_ULTRASCALE_PLUS=1} [current_fileset]

# HPC0 DP0 through DP3, in OP080 port order. P0 owns shared GT logic.
foreach port {0 1 2 3} location {X0Y14 X0Y13 X0Y15 X0Y12} {
    set name pcs_fmc$port
    set support [expr {$port == 0 ?
        "Include_Shared_Logic_in_Core" : "Include_Shared_Logic_in_Example_Design"}]
    create_ip -name gig_ethernet_pcs_pma -vendor xilinx.com -library ip \
        -module_name $name -dir $outdir/ip
    set pcs [get_ips $name]
    set_property -dict [list \
        CONFIG.Standard             SGMII \
        CONFIG.Physical_Interface   Transceiver \
        CONFIG.GT_Type              GTH \
        CONFIG.GT_Location          $location \
        CONFIG.RefClkSrc             clk0 \
        CONFIG.RefClkRate            125 \
        CONFIG.RxGmiiClkSrc          TXOUTCLK \
        CONFIG.DrpClkRate            50.0 \
        CONFIG.SupportLevel          $support \
        CONFIG.EMAC_IF_TEMAC          TEMAC \
        CONFIG.SGMII_PHY_Mode        false \
        CONFIG.Auto_Negotiation      true \
        CONFIG.Management_Interface false \
    ] $pcs
    generate_target all $pcs
    synth_ip $pcs
}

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
    fpga/zcu106/rtl/fmc_sgmii_phy.v \
    fpga/zcu106/rtl/fmc_sgmii_phy_bank.v \
    fpga/zcu106/rtl/fmc_sgmii_link_gate.v \
    fpga/zcu106/rtl/fmc_sgmii_loop_test.v \
    fpga/zcu106/rtl/fmc_sgmii_mac_lane.v \
    fpga/zcu106/rtl/fmc_sgmii_switch.v \
    fpga/zcu106/rtl/zcu106_eth_demo.v \
    fpga/zcu106/rtl/zcu106_opsero_sgmii_4port_top.v \
    fcapz/rtl/jtag_tap/jtag_tap_xilinx7.v \
    fcapz/rtl/jtag_reg_iface.v \
    fcapz/rtl/fcapz_eio.v \
    fcapz/rtl/fcapz_eio_xilinx7.v \
    fcapz/rtl/fcapz_eio_xilinxus.v \
]
read_xdc fpga/zcu106/constraints/opsero_sgmii_common.xdc
read_xdc fpga/zcu106/constraints/opsero_sgmii_4port.xdc
synth_design -top $top -part $part -flatten_hierarchy rebuilt -generic SWITCH_MODE=$switch_mode

set carrier_clocks [get_clocks -include_generated_clocks sysclk_300]
set fmc_clocks [get_clocks -include_generated_clocks fmc_refclk]
set gmii_clocks [get_clocks -of_objects [get_pins u_pcs0/userclk2_out]]
if {![llength $gmii_clocks]} {error "Missing shared GMII clock"}
foreach clock $gmii_clocks {
    if {abs([get_property PERIOD $clock] - 8.0) > 0.01} {
        error "Expected 125 MHz GMII clock at $clock"
    }
}
set fmc_clocks [lsort -unique [concat $fmc_clocks $gmii_clocks]]
set_clock_groups -asynchronous -group $carrier_clocks -group $fmc_clocks

# The auxiliary IP XDC uses the local RXOUTCLK to cut the elastic-buffer
# RAM-to-read-register path. These cores use P0's RX user clock instead.
# Match the vendor's RAM exception on the actual clock and leave the
# vendor datapath-only bounds on the Gray pointer synchronizers in force.
set shared_rx_clocks [get_clocks -of_objects [get_pins u_pcs0/rxuserclk_out]]
if {[llength $shared_rx_clocks] != 1} {error "Missing a unique shared PCS RX clock"}
foreach port {1 2 3} {
    set buffer u_pcs$port/inst/transceiver_inst/rx_elastic_buffer_inst
    set read_pins [get_pins -hierarchical -filter "NAME =~ $buffer/rd_data_reg*/D"]
    if {![llength $read_pins]} {error "Missing elastic-buffer read registers on P$port"}
    set_false_path -from $shared_rx_clocks -to $read_pins
}

# The only JTAG crossings are diagnostic snapshots read while traffic is idle.
set bscan_cells [get_cells -hierarchical -filter {REF_NAME == BSCANE2}]
if {[llength $bscan_cells] != 2} {error "Expected USER2 and USER3 BSCAN connections"}
foreach bscan $bscan_cells {
    set name tck_user[get_property JTAG_CHAIN $bscan]
    create_clock -name $name -period 100.0 [get_pins $bscan/INTERNAL_TCK]
    if {$name ni [get_clocks -of_objects [get_pins $bscan/TCK]]} {
        error "$name did not propagate to TCK"
    }
    set_max_delay -datapath_only 8.0 -from $fmc_clocks -to [get_clocks $name]
    set_max_delay -datapath_only 8.0 -from $carrier_clocks -to [get_clocks $name]
}

write_checkpoint -force $outdir/post_synth.dcp
opt_design
place_design
set build_root [pwd]
cd $outdir
route_design
cd $build_root
set channels [get_cells -hierarchical -filter {REF_NAME == GTHE4_CHANNEL}]
set channel_sites [lsort [get_property LOC $channels]]
if {$channel_sites ne {GTHE4_CHANNEL_X0Y12 GTHE4_CHANNEL_X0Y13 GTHE4_CHANNEL_X0Y14 GTHE4_CHANNEL_X0Y15}} {
    error "Unexpected routed GT channels: $channel_sites"
}
puts "Routed channels: $channel_sites"
write_checkpoint -force $outdir/post_route.dcp
report_route_status -file $outdir/route_status.rpt
report_utilization -file $outdir/utilization.rpt
report_clocks -file $outdir/clocks.rpt
report_clock_interaction -file $outdir/clock_interaction.rpt
report_methodology -file $outdir/methodology.rpt
report_cdc -details -file $outdir/cdc.rpt
report_drc -file $outdir/drc.rpt
check_timing -verbose -file $outdir/check_timing.rpt
report_timing_summary -report_unconstrained -file $outdir/timing.rpt
report_pulse_width -warn_on_violation -file $outdir/pulse_width.rpt
source [file join [file dirname [info script]] opsero_timing_signoff.tcl]
require_opsero_timing $outdir/timing.rpt
write_bitstream -force $outdir/$image.bit
puts "Bitstream: $outdir/$image.bit"
