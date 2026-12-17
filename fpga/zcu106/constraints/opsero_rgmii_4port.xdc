# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# All four ports of the Opsero OP031/OP041 1.8 V FMC on ZCU106 HPC0 (J5).
# Pins match Opsero's ethernet-fmc-zynq-gem zcu106_hpc0.xdc; comments give
# the FMC LA net. P0/P1 are in bank 67, P2/P3 in bank 68.

set_property PACKAGE_PIN AH12 [get_ports USER_SI570_SYSCLK_P]
set_property PACKAGE_PIN AJ12 [get_ports USER_SI570_SYSCLK_N]
set_property IOSTANDARD DIFF_SSTL12 [get_ports {USER_SI570_SYSCLK_P USER_SI570_SYSCLK_N}]
create_clock -name sysclk_300 -period 3.333 [get_ports USER_SI570_SYSCLK_P]

# Port 0
set_property PACKAGE_PIN F17  [get_ports {RGMII_RXC[0]}] ;# LA00_CC_P
set_property PACKAGE_PIN F16  [get_ports {RGMII_RX_CTL[0]}] ;# LA00_CC_N
set_property PACKAGE_PIN L20  [get_ports {RGMII_RXD[0]}] ;# LA02_P
set_property PACKAGE_PIN K20  [get_ports {RGMII_RXD[1]}] ;# LA02_N
set_property PACKAGE_PIN K19  [get_ports {RGMII_RXD[2]}] ;# LA03_P
set_property PACKAGE_PIN K18  [get_ports {RGMII_RXD[3]}] ;# LA03_N
set_property PACKAGE_PIN L16  [get_ports {RGMII_TXC[0]}] ;# LA04_N
set_property PACKAGE_PIN J15  [get_ports {RGMII_TX_CTL[0]}] ;# LA07_N
set_property PACKAGE_PIN L17  [get_ports {RGMII_TXD[0]}] ;# LA04_P
set_property PACKAGE_PIN E18  [get_ports {RGMII_TXD[1]}] ;# LA08_P
set_property PACKAGE_PIN E17  [get_ports {RGMII_TXD[2]}] ;# LA08_N
set_property PACKAGE_PIN J16  [get_ports {RGMII_TXD[3]}] ;# LA07_P
set_property PACKAGE_PIN J17  [get_ports {FMC_PHY_RESET_N[0]}] ;# LA05_N
set_property PACKAGE_PIN K17  [get_ports {FMC_MDC[0]}] ;# LA05_P
set_property PACKAGE_PIN G19  [get_ports {FMC_MDIO[0]}] ;# LA06_N

# Port 1
set_property PACKAGE_PIN H18  [get_ports {RGMII_RXC[1]}] ;# LA01_CC_P
set_property PACKAGE_PIN H17  [get_ports {RGMII_RX_CTL[1]}] ;# LA01_CC_N
set_property PACKAGE_PIN H19  [get_ports {RGMII_RXD[4]}] ;# LA06_P
set_property PACKAGE_PIN H16  [get_ports {RGMII_RXD[5]}] ;# LA09_P
set_property PACKAGE_PIN K15  [get_ports {RGMII_RXD[6]}] ;# LA10_N
set_property PACKAGE_PIN G16  [get_ports {RGMII_RXD[7]}] ;# LA09_N
set_property PACKAGE_PIN A12  [get_ports {RGMII_TXC[1]}] ;# LA11_N
set_property PACKAGE_PIN D16  [get_ports {RGMII_TX_CTL[1]}] ;# LA15_P
set_property PACKAGE_PIN F18  [get_ports {RGMII_TXD[4]}] ;# LA12_N
set_property PACKAGE_PIN A13  [get_ports {RGMII_TXD[5]}] ;# LA11_P
set_property PACKAGE_PIN D17  [get_ports {RGMII_TXD[6]}] ;# LA16_P
set_property PACKAGE_PIN C17  [get_ports {RGMII_TXD[7]}] ;# LA16_N
set_property PACKAGE_PIN C16  [get_ports {FMC_PHY_RESET_N[1]}] ;# LA15_N
set_property PACKAGE_PIN F15  [get_ports {FMC_MDC[1]}] ;# LA13_N
set_property PACKAGE_PIN C12  [get_ports {FMC_MDIO[1]}] ;# LA14_N

# Port 2
set_property PACKAGE_PIN F11  [get_ports {RGMII_RXC[2]}] ;# LA17_CC_P
set_property PACKAGE_PIN F12  [get_ports {RGMII_RX_CTL[2]}] ;# LA20_P
set_property PACKAGE_PIN E12  [get_ports {RGMII_RXD[8]}] ;# LA20_N
set_property PACKAGE_PIN D12  [get_ports {RGMII_RXD[9]}] ;# LA19_P
set_property PACKAGE_PIN B11  [get_ports {RGMII_RXD[10]}] ;# LA23_P
set_property PACKAGE_PIN A11  [get_ports {RGMII_RXD[11]}] ;# LA23_N
set_property PACKAGE_PIN B10  [get_ports {RGMII_TXC[2]}] ;# LA21_P
set_property PACKAGE_PIN C7   [get_ports {RGMII_TX_CTL[2]}] ;# LA25_P
set_property PACKAGE_PIN C11  [get_ports {RGMII_TXD[8]}] ;# LA19_N
set_property PACKAGE_PIN H13  [get_ports {RGMII_TXD[9]}] ;# LA22_P
set_property PACKAGE_PIN H12  [get_ports {RGMII_TXD[10]}] ;# LA22_N
set_property PACKAGE_PIN A10  [get_ports {RGMII_TXD[11]}] ;# LA21_N
set_property PACKAGE_PIN A6   [get_ports {FMC_PHY_RESET_N[2]}] ;# LA24_N
set_property PACKAGE_PIN B6   [get_ports {FMC_MDC[2]}] ;# LA24_P
set_property PACKAGE_PIN C6   [get_ports {FMC_MDIO[2]}] ;# LA25_N

# Port 3
set_property PACKAGE_PIN D11  [get_ports {RGMII_RXC[3]}] ;# LA18_CC_P
set_property PACKAGE_PIN D10  [get_ports {RGMII_RX_CTL[3]}] ;# LA18_CC_N
set_property PACKAGE_PIN B9   [get_ports {RGMII_RXD[12]}] ;# LA26_P
set_property PACKAGE_PIN A8   [get_ports {RGMII_RXD[13]}] ;# LA27_P
set_property PACKAGE_PIN B8   [get_ports {RGMII_RXD[14]}] ;# LA26_N
set_property PACKAGE_PIN A7   [get_ports {RGMII_RXD[15]}] ;# LA27_N
set_property PACKAGE_PIN L13  [get_ports {RGMII_TXC[3]}] ;# LA28_N
set_property PACKAGE_PIN E9   [get_ports {RGMII_TX_CTL[3]}] ;# LA30_P
set_property PACKAGE_PIN J10  [get_ports {RGMII_TXD[12]}] ;# LA29_N
set_property PACKAGE_PIN M13  [get_ports {RGMII_TXD[13]}] ;# LA28_P
set_property PACKAGE_PIN F7   [get_ports {RGMII_TXD[14]}] ;# LA31_P
set_property PACKAGE_PIN E7   [get_ports {RGMII_TXD[15]}] ;# LA31_N
set_property PACKAGE_PIN E8   [get_ports {FMC_PHY_RESET_N[3]}] ;# LA32_N
set_property PACKAGE_PIN D9   [get_ports {FMC_MDC[3]}] ;# LA30_N
set_property PACKAGE_PIN F8   [get_ports {FMC_MDIO[3]}] ;# LA32_P

set_property IOSTANDARD LVCMOS18 [get_ports {RGMII_* FMC_MDC[*] FMC_MDIO[*] FMC_PHY_RESET_N[*]}]
set_property SLEW FAST [get_ports {RGMII_TXD[*] RGMII_TX_CTL[*] RGMII_TXC[*]}]
set_property DRIVE 8 [get_ports {RGMII_TXD[*] RGMII_TX_CTL[*] RGMII_TXC[*]}]
set_property SLEW SLOW [get_ports {FMC_MDC[*] FMC_MDIO[*] FMC_PHY_RESET_N[*]}]

# LA01_CC and LA18_CC reach QBC pins, not global-clock pins, on this
# carrier. Their RXC takes fabric routing to the BUFG; the build centers
# each port's data delay on the routed clock.
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets -of_objects [get_pins {gen_port[1].u_rxc/I}]]
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets -of_objects [get_pins {gen_port[3].u_rxc/I}]]

# P2's TXC and TX_CTL and P3's TXD[1] use bitslices that calibrate with
# the delay controller. Each MAC stays in reset until calibration completes.
set_property UNAVAILABLE_DURING_CALIBRATION TRUE [get_ports {RGMII_TXC[2] RGMII_TX_CTL[2] RGMII_TXD[13]}]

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

create_clock -name rgmii_rxc0 -period 8.000 [get_ports {RGMII_RXC[0]}]
create_clock -name rgmii_rxc1 -period 8.000 [get_ports {RGMII_RXC[1]}]
create_clock -name rgmii_rxc2 -period 8.000 [get_ports {RGMII_RXC[2]}]
create_clock -name rgmii_rxc3 -period 8.000 [get_ports {RGMII_RXC[3]}]

set_false_path -from [get_ports {CPU_RESET DIP_LOOP}]
set_false_path -to [get_ports {LED[*] FMC_PHY_RESET_N[*]}]
set_max_delay -datapath_only 20 -from [get_ports {FMC_MDIO[*]}]
set_max_delay -datapath_only 20 -from [get_clocks -include_generated_clocks sysclk_300] \
    -to [get_ports {FMC_MDC[*] FMC_MDIO[*]}]
