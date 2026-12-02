# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# ZCU106 UG1244 Table 3-38 (J5/HPC0) and Opsero OP080 FMC pinout.
# Confirm VADJ = 1.8 V on the carrier before programming this bitstream.

set_property PACKAGE_PIN AH12 [get_ports USER_SI570_SYSCLK_P]
set_property PACKAGE_PIN AJ12 [get_ports USER_SI570_SYSCLK_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {USER_SI570_SYSCLK_P USER_SI570_SYSCLK_N}]
create_clock -name sysclk_300 -period 3.333 [get_ports USER_SI570_SYSCLK_P]

set_property PACKAGE_PIN V8 [get_ports FMC_REFCLK_P]
set_property PACKAGE_PIN V7 [get_ports FMC_REFCLK_N]
create_clock -name fmc_refclk -period 8.000 [get_ports FMC_REFCLK_P]

set_property PACKAGE_PIN R6 [get_ports FMC_TX_P]
set_property PACKAGE_PIN R5 [get_ports FMC_TX_N]
set_property PACKAGE_PIN R2 [get_ports FMC_RX_P]
set_property PACKAGE_PIN R1 [get_ports FMC_RX_N]

set_property PACKAGE_PIN F11 [get_ports FMC_MDC]
set_property PACKAGE_PIN E10 [get_ports FMC_MDIO]
set_property PACKAGE_PIN G18 [get_ports {FMC_PHY_RESET_N[0]}]
set_property PACKAGE_PIN F18 [get_ports {FMC_PHY_RESET_N[1]}]
set_property PACKAGE_PIN A13 [get_ports {FMC_PHY_RESET_N[2]}]
set_property PACKAGE_PIN A12 [get_ports {FMC_PHY_RESET_N[3]}]
set_property PACKAGE_PIN G15 [get_ports {FMC_POWER_GOOD[0]}]
set_property PACKAGE_PIN F15 [get_ports {FMC_POWER_GOOD[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {FMC_MDC FMC_MDIO FMC_PHY_RESET_N[*] FMC_POWER_GOOD[*]}]
set_property SLEW SLOW [get_ports {FMC_MDC FMC_MDIO FMC_PHY_RESET_N[*]}]

set_property PACKAGE_PIN G13 [get_ports CPU_RESET]
set_property PACKAGE_PIN A17 [get_ports DIP_LOOP]
set_property IOSTANDARD LVCMOS18 [get_ports {CPU_RESET DIP_LOOP}]
set_property PACKAGE_PIN AL11 [get_ports {LED[0]}]
set_property PACKAGE_PIN AL13 [get_ports {LED[1]}]
set_property PACKAGE_PIN AK13 [get_ports {LED[2]}]
set_property PACKAGE_PIN AE15 [get_ports {LED[3]}]
set_property PACKAGE_PIN AM8  [get_ports {LED[4]}]
set_property PACKAGE_PIN AM9  [get_ports {LED[5]}]
set_property PACKAGE_PIN AM10 [get_ports {LED[6]}]
set_property PACKAGE_PIN AM11 [get_ports {LED[7]}]
set_property IOSTANDARD LVCMOS12 [get_ports {LED[*]}]

# Async board inputs and slow control/diagnostic outputs. MDIO at 1 MHz
# launches and samples on opposite edges (500 ns external timing budget).
set_false_path -from [get_ports {CPU_RESET DIP_LOOP FMC_POWER_GOOD[*]}]
set_false_path -to [get_ports {LED[*] FMC_PHY_RESET_N[*]}]
set_max_delay -datapath_only 20 -from [get_ports FMC_MDIO]
set_max_delay -datapath_only 20 -from [get_clocks -include_generated_clocks sysclk_300] \
    -to [get_ports {FMC_MDC FMC_MDIO}]
