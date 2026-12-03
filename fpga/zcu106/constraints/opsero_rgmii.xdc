# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# Opsero OP031/OP041 1.8 V FMC pinout and AMD UG1244 Table 3-38 (J5).

set_property PACKAGE_PIN AH12 [get_ports USER_SI570_SYSCLK_P]
set_property PACKAGE_PIN AJ12 [get_ports USER_SI570_SYSCLK_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {USER_SI570_SYSCLK_P USER_SI570_SYSCLK_N}]
create_clock -name sysclk_300 -period 3.333 [get_ports USER_SI570_SYSCLK_P]

set_property PACKAGE_PIN F17 [get_ports RGMII_RXC]         ;# G6  LA00_CC_P
set_property PACKAGE_PIN F16 [get_ports RGMII_RX_CTL]      ;# G7  LA00_CC_N
set_property PACKAGE_PIN L20 [get_ports {RGMII_RXD[0]}]     ;# H7  LA02_P
set_property PACKAGE_PIN K20 [get_ports {RGMII_RXD[1]}]     ;# H8  LA02_N
set_property PACKAGE_PIN K19 [get_ports {RGMII_RXD[2]}]     ;# G9  LA03_P
set_property PACKAGE_PIN K18 [get_ports {RGMII_RXD[3]}]     ;# G10 LA03_N
set_property PACKAGE_PIN L16 [get_ports RGMII_TXC]         ;# H11 LA04_N
set_property PACKAGE_PIN J15 [get_ports RGMII_TX_CTL]      ;# H14 LA07_N
set_property PACKAGE_PIN L17 [get_ports {RGMII_TXD[0]}]     ;# H10 LA04_P
set_property PACKAGE_PIN E18 [get_ports {RGMII_TXD[1]}]     ;# G12 LA08_P
set_property PACKAGE_PIN E17 [get_ports {RGMII_TXD[2]}]     ;# G13 LA08_N
set_property PACKAGE_PIN J16 [get_ports {RGMII_TXD[3]}]     ;# H13 LA07_P
set_property PACKAGE_PIN K17 [get_ports FMC_MDC]           ;# D11 LA05_P
set_property PACKAGE_PIN G19 [get_ports FMC_MDIO]          ;# C11 LA06_N
set_property PACKAGE_PIN J17 [get_ports {FMC_PHY_RESET_N[0]}] ;# D12 LA05_N
set_property PACKAGE_PIN C16 [get_ports {FMC_PHY_RESET_N[1]}] ;# H20 LA15_N
set_property PACKAGE_PIN A6  [get_ports {FMC_PHY_RESET_N[2]}] ;# H29 LA24_N
set_property PACKAGE_PIN E8  [get_ports {FMC_PHY_RESET_N[3]}] ;# H38 LA32_N
set_property IOSTANDARD LVCMOS18 [get_ports {RGMII_* FMC_MDC FMC_MDIO FMC_PHY_RESET_N[*]}]
set_property SLEW FAST [get_ports {RGMII_TXD[*] RGMII_TX_CTL RGMII_TXC}]
set_property DRIVE 8 [get_ports {RGMII_TXD[*] RGMII_TX_CTL RGMII_TXC}]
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

# Marvell MV-S107146-U0 Rev G Tables 173 and 175. Budget 0.2 ns each
# for differential board trace delay between clock and data/control.
# With the PHY RX delay on, data stays stable >=1.2 ns on each side
# of RXC. Model changes after a capture edge and before the next one.
create_clock -name rgmii_rxc -period 8.000 [get_ports RGMII_RXC]
set rx_bus [get_ports {RGMII_RXD[*] RGMII_RX_CTL}]
set_input_delay -clock rgmii_rxc -min 1.0 $rx_bus
set_input_delay -clock rgmii_rxc -max 3.0 $rx_bus
set_input_delay -clock rgmii_rxc -clock_fall -add_delay -min 1.0 $rx_bus
set_input_delay -clock rgmii_rxc -clock_fall -add_delay -max 3.0 $rx_bus

set_false_path -from [get_ports {CPU_RESET DIP_LOOP}]
set_false_path -to [get_ports {LED[*] FMC_PHY_RESET_N[*]}]
set_max_delay -datapath_only 20 -from [get_ports FMC_MDIO]
set_max_delay -datapath_only 20 -from [get_clocks -include_generated_clocks sysclk_300] \
    -to [get_ports {FMC_MDC FMC_MDIO}]
