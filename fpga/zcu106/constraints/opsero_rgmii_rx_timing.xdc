# SPDX-License-Identifier: Apache-2.0

# Marvell MV-S107146-U0 Rev G Table 175 guarantees 1.2 ns setup and hold
# at the PHY with RX delay enabled. Allow 0.2 ns for board skew.
set rx_bus [get_ports {RGMII_RXD[*] RGMII_RX_CTL}]
set rx_clock [get_clocks rgmii_rxc]
set rx_min_delay 1.0
set rx_max_delay 3.0
set_input_delay -clock $rx_clock -min $rx_min_delay $rx_bus
set_input_delay -clock $rx_clock -max $rx_max_delay $rx_bus
set_input_delay -clock $rx_clock -clock_fall -add_delay -min $rx_min_delay $rx_bus
set_input_delay -clock $rx_clock -clock_fall -add_delay -max $rx_max_delay $rx_bus
