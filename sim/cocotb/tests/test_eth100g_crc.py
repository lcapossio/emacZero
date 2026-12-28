# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Segmented 512-bit CRC-32 (rtl/eth100g_crc.v) against zlib.

Random frames (60..300 bytes) packed into 8 x 8-byte segments with random
segment gaps and random enable stalls. Half the frames carry their FCS and
must give the residue; the rest must give ~zlib.crc32. A frame ending on
segment 7 is sometimes reported one beat late as eop_seg 0, eop_nb 0.
"""
import random
import zlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

SUITES = {
    "eth100g_crc": {
        "toplevel": "eth100g_crc",
        "sources": ["rtl/eth100g_crc.v"],
        "params": {},
        "skip_vhdl": "100G MAC is Verilog only",
    },
}

RESIDUE = 0xDEBB20E3


def build_beats(rng, nframes):
    """[(data, sop, sop_seg, eop, eop_seg, eop_nb)], [expected crc]."""
    segs = []                      # per segment: (bytes8, sop, eop, nb)
    expect = []
    late = []                      # segment index after which a late eop goes
    for _ in range(nframes):
        n = rng.randrange(60, 300)
        f = bytes(rng.getrandbits(8) for _ in range(n))
        if rng.random() < 0.5:
            f += zlib.crc32(f).to_bytes(4, "little")
            expect.append(RESIDUE)
        else:
            expect.append(~zlib.crc32(f) & 0xFFFFFFFF)
        for _ in range(rng.choice([0, 0, 0, 1, 2, 5])):
            segs.append((bytes(8), 0, 0, 0))
        nseg = (len(f) + 7) // 8
        for i in range(nseg):
            chunk = f[8 * i:8 * i + 8]
            last = i == nseg - 1
            segs.append((chunk.ljust(8, bytes([rng.getrandbits(8)])),
                         int(i == 0), int(last), len(chunk) if last else 0))
        # late report: frame ends at segment 7 of a beat, with a gap after
        if len(segs) % 8 == 0 and len(chunk) == 8 and rng.random() < 0.5:
            late.append(len(segs))
            segs.append((bytes(8), 0, 0, 0))
    while len(segs) % 8:
        segs.append((bytes(8), 0, 0, 0))
    beats = []
    for b in range(len(segs) // 8):
        data = 0
        sop = eop = ss = es = nb = 0
        for j in range(8):
            d, so, eo, n = segs[8 * b + j]
            data |= int.from_bytes(d, "little") << (64 * j)
            if so:
                sop, ss = 1, j
            if eo and (8 * b + j + 1) not in late:
                eop, es, nb = 1, j, n
        if 8 * b in late:
            eop, es, nb = 1, 0, 0
        beats.append((data, sop, ss, eop, es, nb))
    return beats, expect


@cocotb.test()
async def crc_random(dut):
    rng = random.Random(cocotb.RANDOM_SEED)
    beats, expect = build_beats(rng, 400)
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.en.value = 0
    dut.sop.value = 0
    dut.eop.value = 0
    dut.data.value = 0
    dut.sop_seg.value = 0
    dut.eop_seg.value = 0
    dut.eop_nb.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    got = []
    i = 0
    idle = 0
    while len(got) < len(expect):
        await FallingEdge(dut.clk)
        en = rng.random() < 0.8
        dut.en.value = int(en)
        if i < len(beats):
            d, so, ss, eo, es, nb = beats[i]
        else:
            d, so, ss, eo, es, nb = 0, 0, 0, 0, 0, 0
        dut.data.value = d
        dut.sop.value = so
        dut.sop_seg.value = ss
        dut.eop.value = eo
        dut.eop_seg.value = es
        dut.eop_nb.value = nb
        await RisingEdge(dut.clk)
        await ReadOnly()
        if en:
            i += 1
        if en and int(dut.crc_valid.value):
            got.append(int(dut.crc.value))
        idle += 1
        assert idle < 20 * len(beats) + 100
    # crc_valid is read in enabled cycles: it was high in the cycle before
    # the edge just passed
    for k, (g, e) in enumerate(zip(got, expect)):
        assert g == e, (k, hex(g), hex(e))
    dut._log.info("%d frames, %d beats: CRC matches", len(expect), len(beats))
