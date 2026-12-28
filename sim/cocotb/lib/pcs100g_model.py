# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Reference model of the 100GBASE-R PCS (IEEE 802.3 clause 82) and the
CAUI-4 bit multiplexing of clause 83, written from the standard and
independently of the RTL: everything runs one block or one bit at a time.

Conventions (as in pcs10gbr_model):
  - Block: (hdr, pay). hdr is 2 bits with bit 0 first on the wire
    (data = 0b10, control = 0b01); pay is 64 bits, bit 0 first.
  - As a 66-bit integer: blk = hdr | pay << 2, bit 0 first on the wire.

Transmit (82.2): blocks are scrambled as one aggregate stream (the sync
header is not scrambled), distributed round robin to 20 PCS lanes, and every
16384 blocks each lane sends an alignment marker in place of a data block
(82.2.7). Markers are not scrambled.

CAUI-4 (83.5.2): each of the 4 physical lanes carries 5 PCS lanes bit
interleaved. Which PCS lanes share a physical lane is up to the transmitter;
this design puts PCS lanes m, m+4, m+8, m+12, m+16 on physical lane m, in
that order (bit 5k+i of physical lane m = bit k of PCS lane m+4i).

The receive side is general: any PCS lane on any physical lane, in any
order, with any skew; it finds lanes from their markers.
"""

try:
    from .pcs10gbr_model import Scrambler, SYNC_CTRL, SYNC_DATA
except ImportError:                      # run as a plain script
    from pcs10gbr_model import Scrambler, SYNC_CTRL, SYNC_DATA

NLANES = 20
NPHYS = 4
AM_PERIOD = 16384          # blocks per PCS lane, marker included

# Table 82-2, (M0, M1, M2) per PCS lane; M4..M6 = ~M0..M2, BIP7 = ~BIP3
AM_M = [
    (0xC1, 0x68, 0x21), (0x9D, 0x71, 0x8E), (0x59, 0x4B, 0xE8),
    (0x4D, 0x95, 0x7B), (0xF5, 0x07, 0x09), (0xDD, 0x14, 0xC2),
    (0x9A, 0x4A, 0x26), (0x7B, 0x45, 0x66), (0xA0, 0x24, 0x76),
    (0x68, 0xC9, 0xFB), (0xFD, 0x6C, 0x99), (0xB9, 0x91, 0x55),
    (0x5C, 0xB9, 0xB2), (0x1A, 0xF8, 0xBD), (0x83, 0xC7, 0xCA),
    (0x35, 0x36, 0xCD), (0xC4, 0x31, 0x4C), (0xAD, 0xD6, 0xB7),
    (0x5F, 0x66, 0x2A), (0xC0, 0xF0, 0xE5),
]


def phys_lanes(m):
    """PCS lanes carried by physical lane m, in bit-interleave order."""
    return [m + 4 * i for i in range(5)]


def bip_bit_of(pos):
    """BIP3 bit fed by bit `pos` (0..65) of a 66-bit block (82.2.8):
    sync header bits 0 and 1 feed BIP3 bits 3 and 4; payload bit
    pos >= 2 feeds BIP3 bit (pos - 2) % 8."""
    if pos == 0:
        return 3
    if pos == 1:
        return 4
    return (pos - 2) % 8


def bip_of_block(blk):
    b = 0
    for pos in range(66):
        if (blk >> pos) & 1:
            b ^= 1 << bip_bit_of(pos)
    return b


def am_block(lane, bip3):
    m0, m1, m2 = AM_M[lane]
    by = [m0, m1, m2, bip3, m0 ^ 0xFF, m1 ^ 0xFF, m2 ^ 0xFF, bip3 ^ 0xFF]
    pay = sum(b << (8 * i) for i, b in enumerate(by))
    return SYNC_CTRL | (pay << 2)


def am_lane_of(blk):
    """PCS lane number if blk is a valid marker (BIP fields ignored)."""
    if blk & 3 != SYNC_CTRL:
        return None
    pay = blk >> 2
    by = [(pay >> (8 * i)) & 0xFF for i in range(8)]
    for lane, (m0, m1, m2) in enumerate(AM_M):
        if by[0:3] == [m0, m1, m2] and by[4:7] == [m0 ^ 0xFF, m1 ^ 0xFF, m2 ^ 0xFF]:
            return lane
    return None


class Tx:
    """Aggregate blocks -> 4 physical-lane bit lists.

    am_offset: lane-block index of the first marker (0 = first block of
    each lane is a marker). period: blocks per lane between markers
    (16384 in the standard; shorter in simulation)."""

    def __init__(self, am_offset=0, period=AM_PERIOD):
        self.period = period
        self.scr = Scrambler()
        self.cnt = am_offset % period         # lane-block index in period
        self.bip = [0] * NLANES
        self.next_lane = 0
        self.lane_bits = [[] for _ in range(NLANES)]
        self.pending = []                      # data blocks of the round

    def _lane_block(self, lane, blk):
        for pos in range(66):
            self.lane_bits[lane].append((blk >> pos) & 1)

    def push(self, hdr, pay):
        """One aggregate data block (unscrambled)."""
        spay = self.scr.block(pay)
        self.pending.append(hdr | (spay << 2))
        if len(self.pending) == NLANES:
            self._round(self.pending)
            self.pending = []

    def _round(self, blocks):
        if self.cnt == 0:
            for lane in range(NLANES):
                am = am_block(lane, self.bip[lane])
                self._lane_block(lane, am)
                # BIP restarts with (and includes) the marker just sent
                self.bip[lane] = bip_of_block(am)
            self.cnt = 1
        for lane, blk in enumerate(blocks):
            self._lane_block(lane, blk)
            self.bip[lane] ^= bip_of_block(blk)
        self.cnt = (self.cnt + 1) % self.period

    def phys_bits(self):
        """Bit-interleave the PCS lanes onto the 4 physical lanes."""
        out = []
        for m in range(NPHYS):
            ls = [self.lane_bits[l] for l in phys_lanes(m)]
            n = min(len(x) for x in ls)
            bits = []
            for k in range(n):
                for x in ls:
                    bits.append(x[k])
            out.append(bits)
        return out


def bits_to_blocks(bits, offset):
    """66-bit blocks from a bit list starting at `offset`."""
    out = []
    for s in range(offset, len(bits) - 65, 66):
        out.append(sum(bits[s + i] << i for i in range(66)))
    return out


class Rx:
    """4 physical-lane bit lists -> aggregate (hdr, pay) blocks.

    General receiver: demux each physical lane into 5 bit streams, find
    block lock and the marker in each, identify PCS lanes, deskew and
    reorder, check BIP, descramble."""

    def __init__(self, period=AM_PERIOD):
        self.period = period
        self.bip_errors = [0] * NLANES

    def run(self, phys):
        lanes = {}
        for bits in phys:
            for ph in range(5):
                stream = bits[ph::5]
                found = self._lock(stream)
                if found is None:
                    raise ValueError('no block/marker lock')
                lane, blocks = found
                if lane in lanes:
                    raise ValueError('lane %d seen twice' % lane)
                lanes[lane] = blocks
        if sorted(lanes) != list(range(NLANES)):
            raise ValueError('lanes found: %s' % sorted(lanes))
        # each lane's block list starts at its first marker: deskewed
        n = min(len(b) for b in lanes.values())
        desc = Scrambler(descramble=True)
        out = []
        bip = [None] * NLANES
        for k in range(n):
            for lane in range(NLANES):
                blk = lanes[lane][k]
                if k % self.period == 0:
                    assert am_lane_of(blk) == lane, (k, lane)
                    rx_bip = (blk >> 2 >> 24) & 0xFF
                    if bip[lane] is not None and rx_bip != bip[lane]:
                        self.bip_errors[lane] += 1
                    bip[lane] = bip_of_block(blk)
                    continue
                bip[lane] ^= bip_of_block(blk)
                hdr = blk & 3
                out.append((hdr, desc.block(blk >> 2)))
        return out

    @staticmethod
    def _lock(stream):
        """Block alignment where a marker is followed by valid sync
        headers; returns (lane, blocks from that marker on)."""
        for off in range(66):
            blocks = bits_to_blocks(stream, off)
            for i, b in enumerate(blocks):
                lane = am_lane_of(b)
                if lane is None:
                    continue
                if all((x & 3) in (SYNC_CTRL, SYNC_DATA) for x in blocks[i:i + 64]):
                    return lane, blocks[i:]
        return None
