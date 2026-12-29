# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""100G receive MAC with fused 64B/66B decoder (rtl/eth_mac_100g_rx.v).

Block streams are built here from the clause 82 block formats (/S/ with
preamble and SFD, data blocks, /T/ with 0..7 bytes, idles) and fed 8 blocks
per in_valid beat with random gaps. Output beats are checked against the
segmented interface rules (one start and one end per beat at most, end
first unless one short frame fills the beat, never a start inside a frame,
no valid beat outside a frame) and reassembled. Clean frames must come
out once, in order, FCS stripped, without m_err; damaged frames with m_err;
runts and garbage may be dropped or flagged but never come out clean.
"""
import random
import zlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

from lib.eth100g_seg import Collector

SUITES = {
    "eth_mac_100g_rx": {
        "toplevel": "eth_mac_100g_rx",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_rx.v"],
        "params": {},
        "skip_vhdl": "100G MAC is Verilog only",
    },
}

HD, HC = 0b10, 0b01
TT = [0x87, 0x99, 0xAA, 0xB4, 0xCC, 0xD2, 0xE1, 0xFF]
IDLE = (HC, 0x1E)
S_BLK = (HC, int.from_bytes(bytes([0x78] + [0x55] * 6 + [0xD5]), "little"))


def fcs(p):
    return zlib.crc32(p).to_bytes(4, "little")


def frame_blocks(wire):
    """wire = payload + FCS -> [S, data..., T]."""
    out = [S_BLK]
    n = len(wire) // 8
    for i in range(n):
        out.append((HD, int.from_bytes(wire[8 * i:8 * i + 8], "little")))
    r = wire[8 * n:]
    out.append((HC, int.from_bytes(bytes([TT[len(r)]]) + r + bytes(7 - len(r)), "little")))
    return out


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.in_valid.value = 0
    dut.in_hdr.value = 0
    dut.in_pay.value = 0
    dut.aligned.value = 1
    dut.hi_ber.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1


async def drive(dut, rng, blocks, valid_p, link=None):
    """Send blocks 8 per beat. link: dict beat index -> (aligned, hi_ber)."""
    while len(blocks) % 8:
        blocks.append(IDLE)
    beats = [blocks[i:i + 8] for i in range(0, len(blocks), 8)]
    beats += [[IDLE] * 8] * 12
    col = Collector()
    k = 0
    cyc = 0
    while k < len(beats):
        await FallingEdge(dut.clk)
        v = rng.random() < valid_p
        if link and k in link:
            a, h = link[k]
            dut.aligned.value = a
            dut.hi_ber.value = h
        dut.in_valid.value = int(v)
        if v:
            hdr = pay = 0
            for j, (h, p) in enumerate(beats[k]):
                hdr |= h << (2 * j)
                pay |= p << (64 * j)
            dut.in_hdr.value = hdr
            dut.in_pay.value = pay
            k += 1
        await ReadOnly()
        if int(dut.m_valid.value):
            col.beat(int(dut.m_data.value), int(dut.m_sop.value),
                          int(dut.m_sop_seg.value), int(dut.m_eop.value),
                          int(dut.m_eop_seg.value), int(dut.m_eop_nb.value),
                          int(dut.m_err.value))
        cyc += 1
    await FallingEdge(dut.clk)
    dut.in_valid.value = 0
    dut.aligned.value = 1
    dut.hi_ber.value = 0
    return col


def rand_len(rng):
    r = rng.random()
    if r < 0.35:
        return rng.randrange(60, 72)
    if r < 0.95:
        return rng.randrange(60, 400)
    return rng.randrange(1000, 1519)


@cocotb.test()
async def rx_clean(dut):
    rng = random.Random(cocotb.RANDOM_SEED)
    await setup(dut)
    frames, blocks = [], [IDLE] * rng.randrange(0, 8)
    for _ in range(300):
        p = bytes(rng.getrandbits(8) for _ in range(rand_len(rng)))
        frames.append(p)
        blocks += frame_blocks(p + fcs(p))
        blocks += [IDLE] * rng.choice([0, 0, 0, 1, 2, 5, 9])
    col = await drive(dut, rng, blocks, 0.8)
    assert len(col.frames) == len(frames), (len(col.frames), len(frames))
    for i, ((g, err), p) in enumerate(zip(col.frames, frames)):
        assert not err, ("m_err on a clean frame", i)
        assert g == p, ("payload", i, len(g), len(p))
    dut._log.info("%d clean frames OK", len(frames))


@cocotb.test()
async def rx_errors(dut):
    """FCS errors, bad blocks inside frames, runts, garbage between frames."""
    rng = random.Random(cocotb.RANDOM_SEED + 1)
    await setup(dut)
    expect = []                     # (payload, must_err) for real frames
    blocks = []
    for _ in range(300):
        r = rng.random()
        if r < 0.05:
            # runt: S, 0..6 data blocks, T
            blocks += [S_BLK] + [(HD, rng.getrandbits(64))] * rng.randrange(0, 7)
            blocks.append((HC, TT[rng.randrange(8)] | (0 << 8)))
        elif r < 0.1:
            # runt with a good FCS (5..63 bytes on the wire): dropped or
            # m_err, never clean
            q = bytes(rng.getrandbits(8) for _ in range(rng.randrange(1, 60)))
            blocks += frame_blocks(q + fcs(q))
            blocks += [IDLE] * rng.choice([0, 1])
        elif r < 0.15:
            # garbage outside frames: stray data, /T/, bad headers
            for _ in range(rng.randrange(1, 4)):
                blocks.append(rng.choice([(HD, rng.getrandbits(64)), (HC, 0x87),
                                          (0b00, 0), (0b11, 5), (HC, 0x4B)]))
        p = bytes(rng.getrandbits(8) for _ in range(rand_len(rng)))
        w = bytearray(p + fcs(p))
        kind = rng.random()
        fb = frame_blocks(bytes(w))
        must = False
        if kind < 0.15:
            w[rng.randrange(len(w))] ^= 1 << rng.randrange(8)
            fb = frame_blocks(bytes(w))
            must = True
        elif kind < 0.25:
            i = rng.randrange(1, len(fb) - 1)
            fb[i] = rng.choice([(0b00, fb[i][1]), (0b11, fb[i][1]), IDLE, (HC, 0x4B)])
            must = True
        blocks += fb
        expect.append((p, must))
        blocks += [IDLE] * rng.choice([0, 0, 1, 3])
    col = await drive(dut, rng, blocks, 0.85)
    # every expected frame must appear in order; extra frames must be bad
    gi = 0
    for p, must in expect:
        while True:
            assert gi < len(col.frames), ("missing frame", len(p))
            g, err = col.frames[gi]
            gi += 1
            if g == p or (must and len(g) == len(p)):
                break
            assert err, ("unexpected clean frame", len(g))
        assert err == must or (must and err), ("err flag", must, err)
        if not must:
            assert not err
    for g, err in col.frames[gi:]:
        assert err, "trailing clean frame"
    dut._log.info("%d frames, %d out, errors flagged", len(expect), len(col.frames))


@cocotb.test()
async def rx_link_drop(dut):
    """Link drops mid-frame: the frame ends bad, traffic resumes after."""
    rng = random.Random(cocotb.RANDOM_SEED + 2)
    await setup(dut)
    frames, blocks = [], []
    for _ in range(120):
        p = bytes(rng.getrandbits(8) for _ in range(rng.randrange(200, 400)))
        frames.append(p)
        blocks += frame_blocks(p + fcs(p))
        blocks += [IDLE] * rng.randrange(0, 3)
    nbeats = (len(blocks) + 7) // 8
    link = {}
    for b in sorted(rng.sample(range(20, nbeats - 20), 6)):
        link[b] = (0, rng.randrange(2)) if rng.random() < 0.5 else (1, 1)
        link[b + rng.randrange(1, 4)] = (1, 0)
    col = await drive(dut, rng, blocks, 0.9, link)
    good = [g for g, err in col.frames if not err]
    bad = [g for g, err in col.frames if err]
    assert bad, "no frame was cut"
    # clean outputs are an in-order subsequence of the sent frames
    it = iter(frames)
    for g in good:
        assert any(g == p for p in it), "clean frame out of order or corrupt"
    assert len(good) >= len(frames) - 3 * 6
    dut._log.info("%d sent, %d clean, %d cut", len(frames), len(good), len(bad))
