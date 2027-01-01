# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""100GBASE-R PCS loopback: rtl/pcs100g_tx.v -> channel -> rtl/pcs100g_rx.v.

The channel model works on the four serial lanes in wire order (the GTYE4
async gearbox mapping measured on the transceiver model): each lane gets its
own bit skew, lanes can be swapped, bits can be flipped, and RXGEARBOXSLIP
skips one bit of the lane, as on the GTYE4 model.

  loop_skew      random skew per lane (under half a marker period): lock, deskew, and the RX block stream
                 equals the TX input stream; BIP clean
  loop_swap      as loop_skew with the physical lanes permuted
  bit_errors     single bit flips in data blocks after lock: one BIP3 error
                 per flip, on the hit PCS lanes only, locks held
  marker_errors  single bit flips in marker fields: two BIP3 errors for the
                 BIP3 field (that marker's check and the next period, which
                 covers the marker), one otherwise, also for the marker bytes
                 of the lane's first PCS lane (the slot stays known)
  hi_ber         a burst of sync header errors raises hi_ber, which clears
                 after a clean window; locks come back
  hi_ber_edge    BER_COUNT - 1 bad headers in a window leave hi_ber low; the
                 BER_COUNT-th in the last or second-to-last cycle raises it
  relock         a lane jumps by some bits: that lane relocks, the deskew
                 restarts and the stream resumes intact
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.handle import Force, Release
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge

from lib.pcs10gbr_model import SYNC_CTRL, SYNC_DATA

SUITES = {
    "pcs100g_loop": {
        "toplevel": "h_pcs100g_loop",
        "sources": ["rtl/pcs100g_scrambler.v", "rtl/pcs100g_tx.v",
                    "rtl/pcs100g_rx_lane.v", "rtl/pcs100g_rx.v",
                    "sim/cocotb/hdl/h_pcs100g_loop.v"],
        "params": {"AM_FRAMES": 16, "SLIP_WAIT": 8, "BER_CYCLES": 2000},
        "skip_vhdl": "100G PCS is Verilog only",
    },
    "pcs100g_loop_noperm": {
        "toplevel": "h_pcs100g_loop",
        "sources": ["rtl/pcs100g_scrambler.v", "rtl/pcs100g_tx.v",
                    "rtl/pcs100g_rx_lane.v", "rtl/pcs100g_rx.v",
                    "sim/cocotb/hdl/h_pcs100g_loop.v"],
        "params": {"AM_FRAMES": 13, "SLIP_WAIT": 8, "LANE_PERM": 0,
                   "DESKEW_DEPTH": 16, "BER_CYCLES": 2000},
        "skip_vhdl": "100G PCS is Verilog only",
    },
}

M64 = (1 << 64) - 1
M128 = (1 << 128) - 1

# Table 82-2: {M2, M1, M0} per PCS lane
AM_M = [0x2168C1, 0x8E719D, 0xE84B59, 0x7B954D, 0x0907F5, 0xC214DD,
        0x264A9A, 0x66457B, 0x7624A0, 0xFBC968, 0x996CFD, 0x5591B9,
        0xB2B95C, 0xBDF81A, 0xCAC783, 0xCD3635, 0x4C31C4, 0xB7D6AD,
        0x2A665F, 0xE5F0C0]
AM_LANE = {m: n for n, m in enumerate(AM_M)}


class Channel:
    """Four lanes of serial bits ('0'/'1' strings) between TX and RX."""

    def __init__(self, rng, skew, perm):
        self.rng = rng
        self.perm = perm                       # TX lane m -> RX lane perm[m]
        self.buf = ["".join(rng.choice("01") for _ in range(400 + s))
                    for s in skew]
        self.ptr = [0] * 4
        self.flip = {}                         # rx lane -> [bit positions]
        self.skip = [0] * 4                    # extra bits to drop once
        self.am_flip = {}                      # PCS lane -> marker block bit
        self.txn = [0] * 4                     # TX bits sent per lane

    def mark(self, m):
        """Flip the requested block bit in the next marker of the PCS lanes
        on TX lane m. A lane's superblock is five 66-bit units from a unit
        boundary; serial bit 5k + i is bit k of block i (PCS lane m + 4i).
        Check the superblocks that have just become complete."""
        p = self.perm[m]
        for back in (396, 330):
            if self.txn[m] < back:
                continue
            at = len(self.buf[p]) - back
            w = self.buf[p][at:at + 330]
            blk0 = int(w[0::5][::-1], 2)        # bit k = serial bit 5k
            if blk0 & 3 != 1 or (blk0 >> 2) & 0xFFFFFF != AM_M[m]:
                continue
            for i in range(5):
                bit = self.am_flip.pop(m + 4 * i, None)
                if bit is None:
                    continue
                k = at + 5 * bit + i
                assert k >= self.ptr[p], "marker already received"
                b = self.buf[p]
                self.buf[p] = b[:k] + ("1" if b[k] == "0" else "0") + b[k + 1:]

    def push(self, txdata, txheader):
        for m in range(4):
            d = (txdata >> (128 * m)) & M128
            h = (txheader >> (6 * m)) & 0x3F
            bits = (f"{(h >> 4) & 1}{(h >> 3) & 1}{d >> 64:064b}"
                    f"{(h >> 1) & 1}{h & 1}{d & M64:064b}")
            self.buf[self.perm[m]] += bits
            self.txn[m] += 132
            if self.am_flip:
                self.mark(m)

    def pull(self, slip):
        data = hdr = 0
        for p in range(4):
            if (slip >> p) & 1:
                self.ptr[p] += 1
            self.ptr[p] += self.skip[p]
            self.skip[p] = 0
            b = self.buf[p]
            if len(b) < self.ptr[p] + 132:
                b += "".join(self.rng.choice("01")
                             for _ in range(self.ptr[p] + 132 - len(b)))
            c = list(b[self.ptr[p]:self.ptr[p] + 132])
            for pos in self.flip.pop(p, []):
                c[pos] = "1" if c[pos] == "0" else "0"
            c = "".join(c)
            self.ptr[p] += 132
            if self.ptr[p] > 4096:
                b = b[self.ptr[p]:]
                self.ptr[p] = 0
            self.buf[p] = b
            data |= ((int(c[2:66], 2) << 64) | int(c[68:132], 2)) << (128 * p)
            h = (int(c[0]) << 4) | (int(c[1]) << 3) | (int(c[66]) << 1) | int(c[67])
            hdr |= h << (6 * p)
        return data, hdr


class Bench:
    def __init__(self, dut, rng, skew, perm):
        self.dut = dut
        self.rng = rng
        self.ch = Channel(rng, skew, perm)
        self.sent = []
        self.got = []
        self.bip = [0] * 20
        self.deskew_errs = 0
        self.hi_ber_seen = False
        self.cycles = 0
        self.word = None
        self.prev_rdy = 0
        self.hook = None

    def next_word(self):
        hdr = pay = 0
        blocks = []
        for k in range(8):
            h = SYNC_DATA if self.rng.random() < 0.8 else SYNC_CTRL
            p = self.rng.getrandbits(64)
            blocks.append((h, p))
            hdr |= h << (2 * k)
            pay |= p << (64 * k)
        self.word = (hdr, pay, blocks)
        self.dut.in_hdr.value = hdr
        self.dut.in_pay.value = pay

    async def start(self):
        dut = self.dut
        cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
        dut.rst_n.value = 0
        dut.gt_rxdata.value = 0
        dut.gt_rxheader.value = 0
        self.next_word()
        for _ in range(3):
            await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        dut.rst_n.value = 1

    async def run(self, n):
        dut = self.dut
        for _ in range(n):
            await RisingEdge(dut.clk)
            await ReadOnly()
            self.cycles += 1
            self.ch.push(int(dut.gt_txdata.value), int(dut.gt_txheader.value))
            slip = int(dut.gt_rxslip.value)
            taken = self.prev_rdy
            self.prev_rdy = int(dut.in_ready.value)
            if int(dut.out_valid.value):
                hdr = int(dut.out_hdr.value)
                pay = int(dut.out_pay.value)
                for k in range(8):
                    self.got.append(((hdr >> (2 * k)) & 3,
                                     (pay >> (64 * k)) & M64))
            b = int(dut.bip_err.value)
            for i in range(20):
                self.bip[i] += (b >> i) & 1
            self.deskew_errs += int(dut.deskew_err.value)
            self.hi_ber_seen |= bool(int(dut.hi_ber.value))
            await FallingEdge(dut.clk)
            if taken:
                self.sent += self.word[2]
                self.next_word()
            d, h = self.ch.pull(slip)
            dut.gt_rxdata.value = d
            dut.gt_rxheader.value = h
            if self.hook:
                self.hook(self)

    async def wait_aligned(self, limit):
        for _ in range(limit // 50):
            await self.run(50)
            if int(self.dut.aligned.value):
                return
        raise AssertionError(
            "no alignment: block_lock %s am_lock %s" %
            (self.dut.block_lock.value, self.dut.am_lock.value))

    def check_stream(self, start=0, min_blocks=500):
        """got[start+8:] must be a contiguous run of sent."""
        got = self.got[start + 8:]
        assert len(got) > min_blocks, len(got)
        idx = [i for i, b in enumerate(self.sent) if b == got[0]]
        if len(idx) != 1:
            pos = {p: i for i, (h, p) in enumerate(self.sent)}
            rows = []
            for i, (h, p) in enumerate(got[:48]):
                j = pos.get(p)
                rows.append((i, h, j, None if j is None else self.sent[j][0]))
            self.dut._log.error("got -> sent index: %s", rows)
        assert len(idx) == 1, ("first block not found once", len(idx))
        s = idx[0]
        for i, b in enumerate(got):
            assert b == self.sent[s + i], ("mismatch", i, len(got))
        return len(got)


def rand_skew(rng):
    return [rng.randrange(0, 3000) for _ in range(4)]


@cocotb.test()
async def loop_skew(dut):
    rng = random.Random(cocotb.RANDOM_SEED)
    skew = rand_skew(rng)
    b = Bench(dut, rng, skew, [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    dut._log.info("aligned after %d cycles (skew %s)", b.cycles, skew)
    n0 = len(b.got)
    await b.run(1500)
    n = b.check_stream(n0)
    assert sum(b.bip) == 0, b.bip
    assert int(dut.aligned.value) == 1
    assert not int(dut.hi_ber.value)
    dut._log.info("%d blocks intact, BIP clean", n)


@cocotb.test()
async def loop_swap(dut):
    if not int(dut.LANE_PERM.value):
        dut._log.info("LANE_PERM=0: lanes must stay in order")
        return
    rng = random.Random(cocotb.RANDOM_SEED + 1)
    skew = rand_skew(rng)
    perm = [0, 1, 2, 3]
    while perm == [0, 1, 2, 3]:
        rng.shuffle(perm)
    b = Bench(dut, rng, skew, perm)
    await b.start()
    await b.wait_aligned(30000)
    n0 = len(b.got)
    await b.run(1500)
    n = b.check_stream(n0)
    assert sum(b.bip) == 0, b.bip
    dut._log.info("perm %s: %d blocks intact", perm, n)


@cocotb.test()
async def bit_errors(dut):
    rng = random.Random(cocotb.RANDOM_SEED + 2)
    b = Bench(dut, rng, rand_skew(rng), [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    await b.run(200)
    # flip half a marker period after RX lane 2's marker slot, so that every
    # flip hits a data block (marker_errors covers the markers)
    lane = dut.u_rx.g_lane[2].u_lane
    while not (int(lane.sb_valid.value) and int(lane.sb_am_pos.value)):
        await b.run(1)
    await b.run(5 * int(dut.AM_FRAMES.value) // 2)
    b.bip = [0] * 20
    # one flip in RX lane 2 per marker period
    hits = 0
    for _ in range(6):
        b.ch.flip[2] = [rng.randrange(2, 66)]   # unit 0 of a cycle
        hits += 1
        await b.run(5 * int(dut.AM_FRAMES.value))
    await b.run(5 * int(dut.AM_FRAMES.value) * 2)
    assert int(dut.block_lock.value) == 0xF and int(dut.am_lock.value) == 0xF
    assert int(dut.aligned.value) == 1
    lanes_hit = [i for i in range(20) if b.bip[i]]
    assert lanes_hit and all(10 <= i < 15 for i in lanes_hit), b.bip
    assert sum(b.bip) == hits, (sum(b.bip), hits, b.bip)
    dut._log.info("BIP errors %s for %d flips", b.bip, hits)


@cocotb.test()
async def marker_errors(dut):
    rng = random.Random(cocotb.RANDOM_SEED + 7)
    # skew of 1000 bits or more: a marker is still in the channel when its
    # superblock is complete, so the flip lands before the RX reads it
    b = Bench(dut, rng, [rng.randrange(1000, 3000) for _ in range(4)],
              [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    await b.run(200)
    period = 5 * int(dut.AM_FRAMES.value)
    b.bip = [0] * 20
    # (PCS lane, marker block bit, BIP3 errors); block bits: 2..25 M0-M2,
    # 26..33 BIP3, 34..57 ~M0-M2, 58..65 ~BIP3
    cases = [(rng.randrange(4), rng.randrange(2, 26), 1),   # first PCS lane
             (rng.randrange(4, 20), rng.randrange(2, 26), 1),
             (rng.randrange(20), rng.randrange(26, 34), 2),
             (rng.randrange(20), rng.randrange(34, 58), 1),
             (rng.randrange(20), rng.randrange(58, 66), 1)]
    want = [0] * 20
    for lane, bit, n in cases:
        b.ch.am_flip[lane] = bit
        await b.run(2 * period)
        assert not b.ch.am_flip, ("marker not found", lane)
        # RX lane m, block i carries PCS lane m + 4 i (no lane swap here)
        want[5 * (lane % 4) + lane // 4] += n
    await b.run(2 * period)
    assert int(dut.block_lock.value) == 0xF and int(dut.am_lock.value) == 0xF
    assert int(dut.aligned.value) == 1
    assert b.bip == want, (cases, b.bip, want)
    dut._log.info("marker flips %s: BIP errors %s", cases, b.bip)


@cocotb.test()
async def hi_ber(dut):
    rng = random.Random(cocotb.RANDOM_SEED + 3)
    b = Bench(dut, rng, rand_skew(rng), [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    assert not int(dut.hi_ber.value)

    # corrupt sync headers on every lane: the first 5 bits of both units
    # (all 5 header bit 0s when the unit starts a superblock), 60 cycles:
    # far more than BER_COUNT bad headers, too few superblocks to lose lock
    def burst(bench):
        if bench.burst > 0:
            for p in range(4):
                bench.ch.flip[p] = [0, 1, 2, 3, 4, 66, 67, 68, 69, 70]
            bench.burst -= 1
    b.burst = 60
    b.hook = burst
    await b.run(200)
    assert b.hi_ber_seen
    b.hook = None
    await b.wait_aligned(60000)
    await b.run(2 * int(dut.BER_CYCLES.value) + 100)
    assert not int(dut.hi_ber.value)
    n0 = len(b.got)
    await b.run(800)
    b.check_stream(n0, 300)


@cocotb.test()
async def hi_ber_edge(dut):
    """The BER window counts up to its last cycle, and hi_ber rises at
    exactly BER_COUNT bad headers. The RX's per-cycle bad header count
    (shb) is forced, so the errors land on chosen cycles of the window."""
    rng = random.Random(cocotb.RANDOM_SEED + 5)
    b = Bench(dut, rng, rand_skew(rng), [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    rx = dut.u_rx
    w = int(dut.BER_CYCLES.value)
    c = int(dut.BER_COUNT.value)
    pat = {}

    def drive(bench):
        # at the falling edge ber_t is the cycle the next rising edge counts
        rx.shb.value = Force(pat.get(int(rx.ber_t.value), 0))
    b.hook = drive

    def spread(n, end):
        """n bad headers in chunks of 24 in the cycles just before end."""
        out = {}
        t = end
        while n:
            t -= 1
            out[t] = min(24, n)
            n -= out[t]
        return out

    async def window(errs):
        await b.run((w - int(rx.ber_t.value)) % w)
        assert int(rx.ber_t.value) == 0
        pat.update(errs)
        b.hi_ber_seen = False
        await b.run(w)                    # counts cycles 0 .. w-1
        pat.clear()
        return int(dut.hi_ber.value), b.hi_ber_seen

    assert await window({}) == (0, False)
    assert await window(spread(c - 1, w)) == (0, False), "hi_ber below count"
    hb, _ = await window({**spread(c - 1, w - 2), w - 1: 1})
    assert hb == 1, "error in the window's last cycle was lost"
    assert (await window({}))[0] == 0, "hi_ber held after a clean window"
    hb, _ = await window({**spread(c - 1, w - 3), w - 2: 1})
    assert hb == 1, "count reached in the second-to-last cycle was lost"
    assert (await window({}))[0] == 0
    rx.shb.value = Release()
    b.hook = None


@cocotb.test()
async def relock(dut):
    rng = random.Random(cocotb.RANDOM_SEED + 4)
    b = Bench(dut, rng, rand_skew(rng), [0, 1, 2, 3])
    await b.start()
    await b.wait_aligned(30000)
    await b.run(300)
    b.ch.skip[1] = 37                         # lane 1 loses 37 bits
    lost = False
    for _ in range(40):
        await b.run(50)
        if not int(dut.aligned.value):
            lost = True
            break
    await b.wait_aligned(60000)
    assert lost, "alignment survived a 37-bit jump"
    n0 = len(b.got)
    await b.run(1500)
    b.check_stream(n0)
    dut._log.info("relocked, stream intact")
