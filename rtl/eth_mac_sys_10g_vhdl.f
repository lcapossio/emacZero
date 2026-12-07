# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
# emacZero eth_mac_sys_10g flat filelist (VHDL port, analyse in order as
# VHDL-93): the 10G MAC system and the 10GBASE-R PCS, as rtl/eth_mac_sys_10g.f.
# Paths are relative to the project root. See docs/vhdl_port.md.
#   ghdl   -> ghdl -a --std=93 $(grep -v '^#' rtl/eth_mac_sys_10g_vhdl.f)
#   vivado -> read_vhdl <each file>
# Nothing here depends on the vendor target, so no target package is needed.
# See sim/parity/ for the manifests and docs/vhdl_port.md for proof status.
#
# Tops: eth_mac_sys_10g (MAC system), pcs10gbr (PCS)
rtl/vhdl/emz_util_pkg.vhd
rtl/vhdl/emz_version_pkg.vhd
rtl/vhdl/crc32_d64.vhd
rtl/vhdl/async_fifo.vhd
rtl/vhdl/axis_async_frame_fifo.vhd
rtl/vhdl/cdc_event_count.vhd
rtl/vhdl/sync_fifo.vhd
rtl/vhdl/csum_calc64.vhd
rtl/vhdl/tx_csum_off64.vhd
rtl/vhdl/eth_mac_10g_tx.vhd
rtl/vhdl/eth_mac_10g_rx.vhd
rtl/vhdl/eth_rs_10g.vhd
rtl/vhdl/eth_pause_10g.vhd
rtl/vhdl/eth_mac_sys_10g.vhd
rtl/vhdl/pcs10gbr_enc.vhd
rtl/vhdl/pcs10gbr_dec.vhd
rtl/vhdl/pcs10gbr_scrambler.vhd
rtl/vhdl/pcs10gbr_gearbox_tx.vhd
rtl/vhdl/pcs10gbr_gearbox_rx.vhd
rtl/vhdl/pcs10gbr_block_lock.vhd
rtl/vhdl/pcs10gbr_ber_mon.vhd
rtl/vhdl/pcs10gbr.vhd
