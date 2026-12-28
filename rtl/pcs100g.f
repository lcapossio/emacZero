# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# emacZero 100GBASE-R filelist (Verilog 2001): clause 82 PCS with CAUI-4
# bit multiplexing for four GTYE4 lanes in 64B/66B async gearbox mode, and the
# 512-bit segmented MAC (fused 64b/66b encoder / decoder, CRC-32).
rtl/pcs100g_scrambler.v
rtl/pcs100g_tx.v
rtl/pcs100g_rx_lane.v
rtl/pcs100g_rx.v
rtl/eth100g_crc.v
rtl/eth_mac_100g_tx.v
rtl/eth_mac_100g_rx.v
