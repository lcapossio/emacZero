# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# =============================================================================
# kcu116_100g.xdc - 100GBASE-R CAUI-4 (kcu116_100g_top) on the four SFP28
# cages of the AMD KCU116 (XCKU5P-FFVB676-2-E), one lane per cage. Pins from
# the KCU116 board user guide (UG1239 v1.3, tables 3-6, 3-10 and 3-20); the
# same pins as the 25G build's kcu116_25g.xdc for cages 0 and 1.
# =============================================================================

# ---- 300 MHz system clock (SI5335A CLK0A, LVDS, HP bank 66 at 1.2 V) ----
set_property PACKAGE_PIN K22 [get_ports SYSCLK_300_P]
set_property PACKAGE_PIN K23 [get_ports SYSCLK_300_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {SYSCLK_300_P SYSCLK_300_N}]
create_clock -name sysclk_300 -period 3.333 [get_ports SYSCLK_300_P]

# ---- CPU reset push button SW17 (active high) ----
set_property PACKAGE_PIN B9 [get_ports CPU_RESET]
set_property IOSTANDARD LVCMOS33 [get_ports CPU_RESET]

# ---- SFP28 GTY reference clock: USER_MGT_SI570 (U56), 156.25 MHz at
#      power-up, Quad 226 MGTREFCLK1 ----
set_property PACKAGE_PIN M7 [get_ports SFP_REFCLK_P]
set_property PACKAGE_PIN M6 [get_ports SFP_REFCLK_N]
create_clock -name sfp_refclk -period 6.400 [get_ports SFP_REFCLK_P]

# ---- SFP28 cages 0..3: Quad 226 channels 0..3 = CAUI-4 lanes 0..3 ----
# The pins place the GTYE4_CHANNELs, which place the GTYE4_COMMON (Quad 226);
# build_kcu116_100g.tcl checks the placement after routing.
set_property PACKAGE_PIN N5 [get_ports {SFP_TX_P[0]}]
set_property PACKAGE_PIN N4 [get_ports {SFP_TX_N[0]}]
set_property PACKAGE_PIN M2 [get_ports {SFP_RX_P[0]}]
set_property PACKAGE_PIN M1 [get_ports {SFP_RX_N[0]}]
set_property PACKAGE_PIN L5 [get_ports {SFP_TX_P[1]}]
set_property PACKAGE_PIN L4 [get_ports {SFP_TX_N[1]}]
set_property PACKAGE_PIN K2 [get_ports {SFP_RX_P[1]}]
set_property PACKAGE_PIN K1 [get_ports {SFP_RX_N[1]}]
set_property PACKAGE_PIN J5 [get_ports {SFP_TX_P[2]}]
set_property PACKAGE_PIN J4 [get_ports {SFP_TX_N[2]}]
set_property PACKAGE_PIN H2 [get_ports {SFP_RX_P[2]}]
set_property PACKAGE_PIN H1 [get_ports {SFP_RX_N[2]}]
set_property PACKAGE_PIN G5 [get_ports {SFP_TX_P[3]}]
set_property PACKAGE_PIN G4 [get_ports {SFP_TX_N[3]}]
set_property PACKAGE_PIN F2 [get_ports {SFP_RX_P[3]}]
set_property PACKAGE_PIN F1 [get_ports {SFP_RX_N[3]}]

# ---- SFP TX_DISABLE_B (high = laser on; the cage jumpers can force them) ----
set_property PACKAGE_PIN AB14 [get_ports {SFP_TX_DISABLE_B[0]}]
set_property PACKAGE_PIN AA14 [get_ports {SFP_TX_DISABLE_B[1]}]
set_property PACKAGE_PIN AA15 [get_ports {SFP_TX_DISABLE_B[2]}]
set_property PACKAGE_PIN Y15  [get_ports {SFP_TX_DISABLE_B[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {SFP_TX_DISABLE_B[*]}]

# ---- GPIO LEDs (active high, bank 86) ----
set_property PACKAGE_PIN C9  [get_ports {LED[0]}]
set_property PACKAGE_PIN D9  [get_ports {LED[1]}]
set_property PACKAGE_PIN E10 [get_ports {LED[2]}]
set_property PACKAGE_PIN E11 [get_ports {LED[3]}]
set_property PACKAGE_PIN F9  [get_ports {LED[4]}]
set_property PACKAGE_PIN F10 [get_ports {LED[5]}]
set_property PACKAGE_PIN G9  [get_ports {LED[6]}]
set_property PACKAGE_PIN G10 [get_ports {LED[7]}]
set_property IOSTANDARD LVCMOS33 [get_ports {LED[*]}]

# ---- GT user clocks ----
# Lane 0 drives the user clocks of all four lanes. TXOUTCLK / RXOUTCLK are
# the PROGDIV clocks, 390.625 MHz (25.78125 Gb/s / 66); the BUFG_GTs give
# /1 (TX/RXUSRCLK) and /2 (TX/RXUSRCLK2, the fabric clocks tx_clk / rx_clk,
# 195.3125 MHz).
create_generated_clock -name txoutclk \
    [get_pins -hierarchical -filter {NAME =~ u_quad/g_ch[0].u_ch/u_gt/TXOUTCLK}]
create_generated_clock -name rxoutclk \
    [get_pins -hierarchical -filter {NAME =~ u_quad/g_ch[0].u_ch/u_gt/RXOUTCLK}]

# ---- Clock domains ----
# clk_50, the refclk meter clock, TCK, tx_clk and rx_clk (the recovered
# clock) are unrelated. Between them only resets, static settings and status
# cross, through synchronizers, plus EIO status counters read as debug values
# and the frame length (static while the generator is off): cut as
# asynchronous groups. The data path does not cross: generator, TX MAC and
# TX PCS run on tx_clk; RX PCS, RX MAC and checker on rx_clk.
# TCK is defined on BSCANE2 INTERNAL_TCK, where AMD's timing model starts it.
create_clock -name tck_bscan -period 100.0 \
    [get_pins -of_objects [get_cells -hierarchical -filter {REF_NAME == BSCANE2}] \
              -filter {REF_PIN_NAME == INTERNAL_TCK}]
create_waiver -type METHODOLOGY -id TIMING-2 -user emacZero \
    -objects [get_clocks tck_bscan] \
    -description "fcapz BSCANE2 TCK is the intended JTAG clock source"
set clk_50 [get_clocks -of_objects [get_pins u_clk_50_buf/O]]
set_clock_groups -asynchronous -group [get_clocks tck_bscan]
set_clock_groups -asynchronous -group [get_clocks sfp_refclk]
set_clock_groups -asynchronous -group $clk_50
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks txoutclk] \
    -group [get_clocks -include_generated_clocks rxoutclk]

# Static / slow board inputs and outputs
set_false_path -from [get_ports CPU_RESET]
set_false_path -to   [get_ports {LED[*] SFP_TX_DISABLE_B[*]}]
