# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design

# P0 and P2: Marvell MV-S107146-U0 Rev G Table 175 guarantees 1.2 ns setup
# and hold at the PHY with RX delay enabled. Allow 0.2 ns for board skew.
# Each port is timed to its own RXC. Managed XDC has no loops, so the ports
# are listed out.
set rx_min_delay 1.0
set rx_max_delay 3.0
# P1 and P3 run with the PHY's RX delay off, so data changes within the
# RGMII v2.0 TskewT of +/-0.5 ns of each RXC edge. Allow the same 0.2 ns for
# board skew. The edges are timed against the opposite RXC edge, like the
# center-aligned ports, so each IDDR edge keeps its nibble.
set rx_edge_min_delay 3.3
set rx_edge_max_delay 4.7
set rx_bus [get_ports {RGMII_RXD[0] RGMII_RXD[1] RGMII_RXD[2] RGMII_RXD[3] RGMII_RX_CTL[0]}]
set_input_delay -clock [get_clocks rgmii_rxc0] -min $rx_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc0] -max $rx_max_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc0] -clock_fall -add_delay -min $rx_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc0] -clock_fall -add_delay -max $rx_max_delay $rx_bus

set rx_bus [get_ports {RGMII_RXD[4] RGMII_RXD[5] RGMII_RXD[6] RGMII_RXD[7] RGMII_RX_CTL[1]}]
set_input_delay -clock [get_clocks rgmii_rxc1] -min $rx_edge_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc1] -max $rx_edge_max_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc1] -clock_fall -add_delay -min $rx_edge_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc1] -clock_fall -add_delay -max $rx_edge_max_delay $rx_bus

set rx_bus [get_ports {RGMII_RXD[8] RGMII_RXD[9] RGMII_RXD[10] RGMII_RXD[11] RGMII_RX_CTL[2]}]
set_input_delay -clock [get_clocks rgmii_rxc2] -min $rx_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc2] -max $rx_max_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc2] -clock_fall -add_delay -min $rx_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc2] -clock_fall -add_delay -max $rx_max_delay $rx_bus

set rx_bus [get_ports {RGMII_RXD[12] RGMII_RXD[13] RGMII_RXD[14] RGMII_RXD[15] RGMII_RX_CTL[3]}]
set_input_delay -clock [get_clocks rgmii_rxc3] -min $rx_edge_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc3] -max $rx_edge_max_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc3] -clock_fall -add_delay -min $rx_edge_min_delay $rx_bus
set_input_delay -clock [get_clocks rgmii_rxc3] -clock_fall -add_delay -max $rx_edge_max_delay $rx_bus
