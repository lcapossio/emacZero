# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""100G MAC loop: eth_mac_100g_tx -> (pcs100g_tx -> pcs100g_rx) ->
eth_mac_100g_rx (sim/cocotb/hdl/h_eth100g_loop.v).

Every frame sent must come back once, in order, intact; s_err frames come
back with m_err. The saturated run measures the frame rate against the
line-rate bound (each frame costs its length + 20 bytes on average, plus
the marker overhead when the PCS is in the loop).
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

from lib.eth100g_seg import Collector, make_beats

SUITES = {
    "eth100g_mac_loop": {
        "toplevel": "h_eth100g_loop",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v",
                    "rtl/eth_mac_100g_rx.v", "fpga/kcu116/rtl/eth100g_line_inject.v", "sim/cocotb/hdl/h_eth100g_loop.v"],
        "params": {"USE_PCS": 0},
        "skip_vhdl": "100G MAC is Verilog only",
    },
    "eth100g_sys_loop": {
        "toplevel": "h_eth100g_loop",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v",
                    "rtl/eth_mac_100g_rx.v", "fpga/kcu116/rtl/eth100g_line_inject.v", "rtl/pcs100g_scrambler.v",
                    "rtl/pcs100g_tx.v", "rtl/pcs100g_rx_lane.v",
                    "rtl/pcs100g_rx.v", "sim/cocotb/hdl/h_eth100g_loop.v"],
        "params": {"USE_PCS": 1, "AM_FRAMES": 16},
        "skip_vhdl": "100G MAC is Verilog only",
    },
}


def lens(rng, n, lo, hi):
    return [rng.randrange(lo, hi) for _ in range(n)]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.ready_in.value = 1
    dut.link_ok.value = 1
    dut.line_inj.value = 0
    dut.s_valid.value = 0
    for nm in ("s_data", "s_sop", "s_sop_seg", "s_eop", "s_eop_seg",
               "s_eop_nb", "s_err"):
        getattr(dut, nm).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    if int(dut.USE_PCS.value):
        for _ in range(20000):
            await RisingEdge(dut.clk)
            if int(dut.aligned.value):
                break
        assert int(dut.aligned.value), "PCS did not align"
        for _ in range(50):
            await RisingEdge(dut.clk)


async def run(dut, frames, gap_fn, idle_p, ready_p):
    rng = random.Random(len(frames))
    beats = make_beats(rng, frames, gap_fn, idle_p)
    col = Collector()
    k = 0
    cyc = 0
    first = last = None
    neop = 0
    tail = 0
    while True:
        await FallingEdge(dut.clk)
        dut.ready_in.value = int(rng.random() < ready_p)
        bt = beats[k] if k < len(beats) else None
        dut.s_valid.value = int(bt is not None)
        if bt is not None:
            dut.s_data.value = bt["data"]
            for f in ("sop", "sop_seg", "eop", "eop_seg", "eop_nb", "err"):
                getattr(dut, "s_" + f).value = bt[f]
        await ReadOnly()
        if int(dut.s_ready.value) and k < len(beats):
            k += 1
        if int(dut.m_valid.value):
            if int(dut.m_eop.value):
                neop += 1
                if first is None:
                    first = cyc
                last = cyc
            col.beat(int(dut.m_data.value), int(dut.m_sop.value),
                     int(dut.m_sop_seg.value), int(dut.m_eop.value),
                     int(dut.m_eop_seg.value), int(dut.m_eop_nb.value),
                     int(dut.m_err.value))
        cyc += 1
        if k >= len(beats):
            tail += 1
            if neop >= len(frames) or tail > 400:
                break
        assert cyc < 50 * len(beats) + 20000
    await FallingEdge(dut.clk)
    dut.s_valid.value = 0
    assert len(col.frames) == len(frames), (len(col.frames), len(frames))
    for i, ((g, err), (p, e)) in enumerate(zip(col.frames, frames)):
        assert g == p, ("payload", i, len(g), len(p))
        assert bool(err) == bool(e), ("err", i, err, e)
    return first, last


@cocotb.test()
async def loop_random(dut):
    rng = random.Random(cocotb.RANDOM_SEED)
    await setup(dut)
    frames = []
    for n in lens(rng, 300, 60, 400) + lens(rng, 10, 1000, 1519) + lens(rng, 60, 60, 66):
        frames.append((bytes(rng.getrandbits(8) for _ in range(n)), rng.random() < 0.1))
    rng.shuffle(frames)
    rp = 1.0 if int(dut.USE_PCS.value) else 0.8
    await run(dut, frames, lambda: rng.choice([0, 0, 0, 1, 3, 9]), 0.05, rp)
    dut._log.info("%d frames looped", len(frames))


@cocotb.test()
async def loop_line_rate(dut):
    """Back-to-back frames of fixed sizes: rate vs the line-rate bound."""
    rng = random.Random(5)
    await setup(dut)
    pcs = int(dut.USE_PCS.value)
    am = int(dut.AM_FRAMES.value)
    for n in (60, 61, 64, 65, 68, 72, 100, 127, 128, 256, 1500):
        frames = [(bytes(rng.getrandbits(8) for _ in range(n)), False)
                  for _ in range(max(40, 6000 // n))]
        first, last = await run(dut, frames, lambda: 0, 0.0, 1.0)
        # bytes on the line per frame: 8 preamble + n + 4 FCS + 12 IPG
        cycles = last - first
        ideal = (len(frames) - 1) * (n + 24) / 64.0
        if pcs:
            ideal *= (5 * am) / (5 * am - 2.5)    # 2.5 marker cycles per period
        eff = ideal / cycles
        dut._log.info("len %4d: %d frames in %d cycles, %.4f of line rate",
                      n, len(frames), cycles, eff)
        assert eff > 0.985, (n, eff)
