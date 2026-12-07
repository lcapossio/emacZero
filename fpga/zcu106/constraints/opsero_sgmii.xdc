# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# ZCU106 UG1244 Table 3-38 (J5/HPC0) and Opsero OP080 FMC pinout.
# Confirm VADJ = 1.8 V on the carrier before programming this bitstream.

set_property PACKAGE_PIN R6 [get_ports FMC_TX_P]
set_property PACKAGE_PIN R5 [get_ports FMC_TX_N]
set_property PACKAGE_PIN R2 [get_ports FMC_RX_P]
set_property PACKAGE_PIN R1 [get_ports FMC_RX_N]
