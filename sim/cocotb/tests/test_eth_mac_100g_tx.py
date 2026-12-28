# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""100G transmit MAC with fused 64B/66B encoder (rtl/eth_mac_100g_tx.v).

Frames go in as 8 x 8-byte segments, packed back to back or with random
gaps, while pcs_ready drops at random like the PCS marker stalls. The output
blocks are decoded with the clause 49 block model (lib/pcs10gbr_model.py,
same block formats as clause 82 for the types used) into a character stream
and parsed independently: /S/ in lane 0 with preamble and SFD, data, /T/.
Checks: every frame comes out once and in order with a good FCS (a bad one
for s_err frames), no error blocks, every IPG at or above the deficit idle
count bound, and with saturated input every IPG is the shortest allowed and
the output rate matches it.
"""
import random
import zlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

from lib.eth100g_seg import make_beats
from lib.pcs10gbr_model import I, S, T, decode

SUITES = {
    "eth_mac_100g_tx": {
        "toplevel": "eth_mac_100g_tx",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v"],
        "params": {},
        "skip_vhdl": "100G MAC is Verilog only",
    },
    "eth_mac_100g_tx_dic3": {
        "toplevel": "eth_mac_100g_tx",
        "sources": ["rtl/eth100g_crc.v", "rtl/eth_mac_100g_tx.v"],
        "params": {"DIC_MAX": 3},
        "skip_vhdl": "100G MAC is Verilog only",
    },
}

M64 = (1 << 64) - 1
PRE = bytes([0x55] * 6 + [0xD5])


def frame_len(rng):
    r = rng.random()
    if r < 0.4:
        return rng.randrange(60, 73)
    if r < 0.95:
        return rng.randrange(60, 400)
    return rng.randrange(1000, 1519)


def parse(chars, dic_max, strict):
    """chars: [(byte, is_ctrl)] -> (frames, ipg_violations, ipgs)."""
    frames, ipgs, bad = [], [], []
    i, n = 0, len(chars)
    d = 0
    last_k = None                   # set once a /T/ has been seen
    gap = 0
    while i < n:
        b, c = chars[i]
        if c and b == S:
            assert i % 8 == 0, "start not in lane 0"
            if last_k is not None:
                ipgs.append(gap)
                thr = 12 - (dic_max - d)
                if gap < thr:
                    bad.append((len(frames), gap, d))
                if strict:
                    # the shortest allowed: 8 - k + 8 n
                    m = 8 - last_k
                    while m < thr:
                        m += 8
                    if gap != m:
                        bad.append(("not-min", len(frames), gap, m, d))
                d = max(0, min(dic_max, d + 12 - gap))
            j = i + 1
            body = bytearray()
            while j < n and not chars[j][1]:
                body.append(chars[j][0])
                j += 1
            if j >= n:
                break               # frame cut off at the end of the capture
            assert chars[j][0] == T, ("frame not ended by /T/", hex(chars[j][0]))
            assert bytes(body[:7]) == PRE, body[:7].hex()
            frames.append(bytes(body[7:]))
            last_k = j % 8
            gap = 0
            i = j
            while i < n and chars[i][1] and chars[i][0] in (T, I):
                gap += 1
                i += 1
            continue
        assert c and b == I, ("unexpected character", i, hex(b), c)
        gap += 1
        i += 1
    return frames, bad, ipgs


async def run(dut, nframes, gap_fn, idle_beat_p, ready_p, err_p, strict):
    dic_max = int(dut.DIC_MAX.value)
    rng = random.Random(cocotb.RANDOM_SEED + nframes)
    frames = []
    for _ in range(nframes):
        p = bytes(rng.getrandbits(8) for _ in range(frame_len(rng)))
        frames.append((p, rng.random() < err_p))
    beats = make_beats(rng, frames, gap_fn, idle_beat_p)

    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    dut.rst_n.value = 0
    dut.s_valid.value = 0
    dut.pcs_ready.value = 0
    for nm in ("s_data", "s_sop", "s_sop_seg", "s_eop", "s_eop_seg",
               "s_eop_nb", "s_err"):
        getattr(dut, nm).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1

    chars = []
    k = 0
    cyc = ready_cyc = 0
    done_at = None
    while True:
        await FallingEdge(dut.clk)
        rdy = rng.random() < ready_p
        dut.pcs_ready.value = int(rdy)
        bt = beats[k] if k < len(beats) else None
        dut.s_valid.value = int(bt is not None)
        if bt is not None:
            dut.s_data.value = bt["data"]
            dut.s_sop.value = bt["sop"]
            dut.s_sop_seg.value = bt["sop_seg"]
            dut.s_eop.value = bt["eop"]
            dut.s_eop_seg.value = bt["eop_seg"]
            dut.s_eop_nb.value = bt["eop_nb"]
            dut.s_err.value = bt["err"]
        await ReadOnly()
        if rdy:
            ready_cyc += 1
            hdr = int(dut.out_hdr.value)
            pay = int(dut.out_pay.value)
            for b in range(8):
                dd, cc, rt = decode((hdr >> (2 * b)) & 3, (pay >> (64 * b)) & M64)
                assert rt != "E", ("error block", cyc, b, hex(hdr), rt)
                for ln in range(8):
                    chars.append(((dd >> (8 * ln)) & 0xFF, (cc >> ln) & 1))
        if int(dut.s_ready.value) and k < len(beats):
            k += 1
        if k >= len(beats) and done_at is None:
            done_at = cyc
        cyc += 1
        if done_at is not None and cyc > done_at + 40:
            break
        assert cyc < 40 * len(beats) + 1000

    got, bad, ipgs = parse(chars, dic_max, strict)
    assert not bad, bad[:10]
    assert len(got) == len(frames), (len(got), len(frames))
    for idx, (g, (p, err)) in enumerate(zip(got, frames)):
        assert g[:-4] == p, ("payload", idx, len(g), len(p))
        good = zlib.crc32(g) == 0x2144DF1C
        assert good != err, ("FCS", idx, err)
    avg = sum(ipgs) / max(1, len(ipgs))
    dut._log.info("%d frames, %d beats, %d ready cycles, avg IPG %.3f, min %d",
                  len(frames), len(beats), ready_cyc, avg, min(ipgs))
    return frames, ipgs, ready_cyc, chars


@cocotb.test()
async def tx_random(dut):
    """Random gaps, idle beats, pcs_ready stalls and errored frames."""
    rng = random.Random(1)
    await run(dut, 300, lambda: rng.choice([0, 0, 0, 1, 2, 3, 7, 8, 13, 30]),
              0.1, 0.85, 0.15, strict=False)


@cocotb.test()
async def tx_saturated(dut):
    """Back-to-back frames: shortest IPGs, average 12, full rate."""
    frames, ipgs, ready_cyc, chars = await run(
        dut, 400, lambda: 0, 0.0, 0.9, 0.0, strict=True)
    dic_max = int(dut.DIC_MAX.value)
    # With starts on 8-byte boundaries, a deficit range of 0..7 is needed for
    # a long-run average of 12 bytes; a smaller DIC_MAX averages above 12
    avg = sum(ipgs) / len(ipgs)
    if dic_max >= 7:
        assert abs(avg - 12) <= (dic_max + 1) / len(ipgs) * 2 + 0.05, avg
    else:
        assert avg >= 12, avg
    # Wire time: every frame + 8 bytes preamble + 4 FCS + its IPG
    need = sum(len(p) + 12 for p, _ in frames) + sum(ipgs)
    assert len(chars) >= need


@cocotb.test()
async def tx_min_frames(dut):
    """Only 60..64 byte frames (one beat each), back to back."""
    rng = random.Random(7)
    nframes = 200
    global frame_len
    saved = frame_len
    frame_len = lambda r: r.randrange(60, 65)     # noqa: E731
    try:
        await run(dut, nframes, lambda: rng.choice([0, 0, 1]),
                  0.0, 0.95, 0.1, strict=False)
    finally:
        frame_len = saved
