# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""KCU116 100G test path: eth100g_test_gen -> MACs (and PCS) ->
eth100g_test_chk (sim/cocotb/hdl/h_eth100g_gen_chk.v).

Fixed lengths across the segment alignments and a sweep: every frame the
generator starts must arrive good, in sequence, with the byte count of its
length, at line rate. A bit error injected at the source must show as one
bad frame (payload check), one injected after the TX MAC as one bad frame
with m_err; a link drop must cost frames and one sequence gap but
nothing else.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge

SUITES = {
    "eth100g_gen_chk": {
        "toplevel": "h_eth100g_gen_chk",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v",
                    "rtl/eth_mac_100g_rx.v", "fpga/kcu116/rtl/eth100g_line_inject.v",
                    "fpga/kcu116/rtl/eth100g_test_gen.v",
                    "fpga/kcu116/rtl/eth100g_test_chk.v",
                    "sim/cocotb/hdl/h_eth100g_loop.v",
                    "sim/cocotb/hdl/h_eth100g_gen_chk.v"],
        "params": {"USE_PCS": 0},
        "skip_vhdl": "100G MAC is Verilog only",
    },
    "eth100g_gen_chk_pcs": {
        "toplevel": "h_eth100g_gen_chk",
        "sources": ["rtl/pcs100g_scrambler.v", "rtl/pcs100g_tx.v",
                    "rtl/pcs100g_rx_lane.v", "rtl/pcs100g_rx.v",
                    "rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v",
                    "rtl/eth_mac_100g_rx.v", "fpga/kcu116/rtl/eth100g_line_inject.v",
                    "fpga/kcu116/rtl/eth100g_test_gen.v",
                    "fpga/kcu116/rtl/eth100g_test_chk.v",
                    "sim/cocotb/hdl/h_eth100g_loop.v",
                    "sim/cocotb/hdl/h_eth100g_gen_chk.v"],
        "params": {"USE_PCS": 1, "AM_FRAMES": 16},
        "skip_vhdl": "100G MAC is Verilog only",
    },
}


def counts(dut):
    return {n: int(getattr(dut, n).value) for n in
            ("frames", "good", "bad", "errs", "gaps", "proto", "good_bytes")}


async def cycles(dut, n):
    for _ in range(n):
        await RisingEdge(dut.clk)


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.ready_in.value = 1
    dut.link_ok.value = 1
    dut.en.value = 0
    dut.len_max.value = 60
    dut.sweep.value = 0
    dut.inject.value = 0
    dut.line_inj.value = 0
    dut.clr.value = 0
    await cycles(dut, 3)
    dut.rst_n.value = 1
    if int(dut.USE_PCS.value):
        for _ in range(20000):
            await RisingEdge(dut.clk)
            if int(dut.aligned.value):
                break
        assert int(dut.aligned.value), "PCS did not align"
    await cycles(dut, 50)


async def burst(dut, length, sweep, n_cyc):
    """Run the generator for n_cyc cycles, drain, return the counters."""
    await FallingEdge(dut.clk)
    dut.len_max.value = length
    dut.sweep.value = sweep
    dut.clr.value = 1
    await FallingEdge(dut.clk)
    dut.clr.value = 0
    # the generator samples the length one frame ahead: one primer frame
    dut.en.value = 1
    await cycles(dut, n_cyc)
    await FallingEdge(dut.clk)
    dut.en.value = 0
    await cycles(dut, 300)
    return counts(dut)


def line_frames(length, n_cyc, pcs):
    """Line-rate bound on frames in n_cyc cycles (64 bytes per cycle)."""
    r = 64.0 * n_cyc / (length + 4 + 20)
    if pcs:
        r *= (5 * 16 - 2.5) / (5 * 16)    # AM_FRAMES 16 marker overhead
    return r


@cocotb.test()
async def fixed_lengths(dut):
    await setup(dut)
    pcs = int(dut.USE_PCS.value)
    tot = 0
    for length in (60, 61, 63, 64, 65, 71, 72, 73, 100, 127, 128, 129,
                   200, 511, 512, 513, 1500, 1514, 9000):
        n_cyc = 600 if length < 2000 else 2000
        c = await burst(dut, length, 0, n_cyc)
        got = c["good"]
        assert c["bad"] == 0 and c["errs"] == 0 and c["proto"] == 0, (length, c)
        assert c["gaps"] == 0, (length, c)
        # all frames started since the clear arrived (frames counts total)
        sent = c["frames"] - tot
        tot = c["frames"]
        assert got == sent, (length, sent, c)
        # the first frame of a burst may still carry the previous length
        assert c["good_bytes"] >= (got - 1) * length, (length, c)
        rate = got / line_frames(length, n_cyc, pcs)
        dut._log.info("len %5d: %5d frames, %.3f of line rate", length, got, rate)
        if length < 2000:
            assert rate > 0.95, (length, rate)


@cocotb.test()
async def sweep(dut):
    await setup(dut)
    c0 = counts(dut)["frames"]
    c = await burst(dut, 400, 1, 4000)
    assert c["bad"] == 0 and c["gaps"] == 0 and c["proto"] == 0, c
    assert c["good"] == c["frames"] - c0, c
    dut._log.info("sweep 60..400: %d frames", c["good"])


async def inject3(dut, sig):
    await FallingEdge(dut.clk)
    dut.len_max.value = 300
    dut.en.value = 1
    await cycles(dut, 200)
    for _ in range(3):
        await FallingEdge(dut.clk)
        getattr(dut, sig).value = 1
        await cycles(dut, 40)
        await FallingEdge(dut.clk)
        getattr(dut, sig).value = 0
        await cycles(dut, 40)
    await FallingEdge(dut.clk)
    dut.en.value = 0
    await cycles(dut, 300)
    return counts(dut)


@cocotb.test()
async def inject_error(dut):
    """Source error: the FCS covers it, the payload check finds it."""
    await setup(dut)
    c = await inject3(dut, "inject")
    assert c["bad"] == 3 and c["errs"] == 0, c
    assert c["good"] + 3 == c["frames"], c
    assert c["gaps"] == 0 and c["proto"] == 0, c


@cocotb.test()
async def inject_word0(dut):
    """Source error in a frame's word 0: the first frame after enable starts
    in segment 0 with no frame open, so the flip lands on word 0 (the
    marker), twice: from reset and after a restart. Each must be one bad
    frame, not a sequence gap."""
    await setup(dut)
    for _ in range(2):
        await FallingEdge(dut.clk)
        dut.inject.value = 1
        await cycles(dut, 4)
        await FallingEdge(dut.clk)
        dut.inject.value = 0
        dut.len_max.value = 200
        dut.en.value = 1
        await cycles(dut, 100)
        await FallingEdge(dut.clk)
        dut.en.value = 0
        await cycles(dut, 300)
    c = counts(dut)
    assert c["bad"] == 2 and c["errs"] == 0, c
    assert c["good"] + 2 == c["frames"], c
    assert c["gaps"] == 0 and c["proto"] == 0, c


@cocotb.test()
async def line_error(dut):
    """Line error after the TX MAC: the receiving MAC flags the FCS."""
    await setup(dut)
    c = await inject3(dut, "line_inj")
    assert c["bad"] == 3 and c["errs"] == 3, c
    assert c["good"] + 3 == c["frames"], c
    assert c["gaps"] == 0 and c["proto"] == 0, c


@cocotb.test()
async def link_drop(dut):
    await setup(dut)
    if int(dut.USE_PCS.value):
        return          # the direct loop drives link_ok; the PCS tests cover it
    await FallingEdge(dut.clk)
    dut.len_max.value = 1000
    dut.en.value = 1
    await cycles(dut, 300)
    await FallingEdge(dut.clk)
    dut.link_ok.value = 0
    await cycles(dut, 37)
    await FallingEdge(dut.clk)
    dut.link_ok.value = 1
    await cycles(dut, 300)
    await FallingEdge(dut.clk)
    dut.en.value = 0
    await cycles(dut, 300)
    c = counts(dut)
    assert c["proto"] == 0, c
    assert c["gaps"] == 1, c
    assert c["bad"] <= 2, c
    assert c["good"] + c["bad"] < c["frames"], c
