# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""100GBASE-R PCS transmit (rtl/pcs100g_tx.v) against lib/pcs100g_model.py.

The DUT is fed random 66-bit blocks whenever in_ready is high. Its GT words
are turned back into four serial lanes with the measured GTYE4 async gearbox
order and handed to the model's general receiver, which demuxes the 20 PCS
lanes, locks, deskews, checks marker order, spacing and BIP3, and
descrambles. The recovered block stream must be the input stream, and
in_ready must give exactly 16 words per 20 lane-blocks between markers.
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

from lib.pcs100g_model import Rx
from lib.pcs10gbr_model import SYNC_CTRL, SYNC_DATA

SUITES = {
    "pcs100g_tx": {
        "toplevel": "pcs100g_tx",
        "sources": ["rtl/pcs100g_scrambler.v", "rtl/pcs100g_tx.v"],
        "params": {"AM_FRAMES": 3},
        "skip_vhdl": "100G PCS is Verilog only",
    },
    "pcs100g_tx_am1": {
        "toplevel": "pcs100g_tx",
        "sources": ["rtl/pcs100g_scrambler.v", "rtl/pcs100g_tx.v"],
        "params": {"AM_FRAMES": 1, "SCR_POW": 4},
        "skip_vhdl": "100G PCS is Verilog only",
    },
}

M64 = (1 << 64) - 1


def unit_bits(hdr2, data64):
    """hdr2 = (first bit, second bit); data64 sent MSB first."""
    return list(hdr2) + [(data64 >> (63 - j)) & 1 for j in range(64)]


def gt_to_bits(txdata, txheader, lanes):
    for m in range(4):
        d = (txdata >> (128 * m)) & ((1 << 128) - 1)
        h = (txheader >> (6 * m)) & 0x3F
        lanes[m] += unit_bits(((h >> 4) & 1, (h >> 3) & 1), d >> 64)
        lanes[m] += unit_bits(((h >> 1) & 1, h & 1), d & M64)


@cocotb.test()
async def tx_stream(dut):
    am_frames = int(dut.AM_FRAMES.value)
    period = 2 * am_frames                       # lane blocks per marker
    rng = random.Random(cocotb.RANDOM_SEED)
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.in_hdr.value = 0
    dut.in_pay.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1

    sent = []                                    # (hdr, pay) in order
    lanes = [[] for _ in range(4)]
    ready_hist = []
    ncyc = 5 * am_frames * 12 + 40

    def next_word():
        hdr = pay = 0
        blocks = []
        for k in range(8):
            h = SYNC_DATA if rng.random() < 0.8 else SYNC_CTRL
            p = rng.getrandbits(64)
            blocks.append((h, p))
            hdr |= h << (2 * k)
            pay |= p << (64 * k)
        return hdr, pay, blocks

    hdr, pay, blocks = next_word()
    dut.in_hdr.value = hdr
    dut.in_pay.value = pay
    prev_rdy = 0
    for _ in range(ncyc):
        await RisingEdge(dut.clk)
        await ReadOnly()
        gt_to_bits(int(dut.gt_txdata.value), int(dut.gt_txheader.value), lanes)
        taken = prev_rdy             # word taken at this edge
        prev_rdy = int(dut.in_ready.value)
        ready_hist.append(prev_rdy)
        await FallingEdge(dut.clk)
        if taken:
            sent += blocks
            hdr, pay, blocks = next_word()
            dut.in_hdr.value = hdr
            dut.in_pay.value = pay

    # in_ready: steady state, 5*AM_FRAMES - 2.5 words per AM_FRAMES frames
    steady = ready_hist[20:20 + 10 * am_frames]
    assert sum(steady) == 10 * am_frames - 5, (sum(steady), steady)

    rx = Rx(period=period)
    out = rx.run(lanes)
    assert sum(rx.bip_errors[l] for l in range(20)) == 0, rx.bip_errors
    # align: skip the first recovered block (descrambler warm-up)
    first = out[1]
    starts = [i for i, b in enumerate(sent) if b == first]
    assert len(starts) == 1, starts
    s = starts[0] - 1
    n = 0
    for i in range(1, len(out)):
        assert out[i] == sent[s + i], (i, out[i], sent[s + i])
        n += 1
    assert n > 30 * period, n
    dut._log.info("recovered %d blocks, %d markers per lane, BIP clean",
                  n, len(out) // (19 * period) + 1)
