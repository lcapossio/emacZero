# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Segmented 512-bit frame interface of the 100G MACs (8 x 8-byte segments,
one start and one end per beat at most): beat builder and checker.
"""


def make_beats(rng, frames, gap_fn, idle_beat_p):
    """Pack (payload, err) frames into beats.

    gap_fn() -> empty segments before each frame. Returns a list of beats,
    each None (s_valid low) or a dict of the input fields.
    """
    segs = []                       # (bytes8, sop, eop, nb, err) or None
    for payload, err in frames:
        segs += [None] * gap_fn()
        n = (len(payload) + 7) // 8
        for i in range(n):
            c = payload[8 * i:8 * i + 8]
            last = i == n - 1
            segs.append((c.ljust(8, b"\xA5"), i == 0, last,
                         len(c) if last else 0, err and last))
    while len(segs) % 8:
        segs.append(None)
    beats = []
    in_frame = False
    for b in range(len(segs) // 8):
        if not in_frame and rng.random() < idle_beat_p:
            beats.append(None)
        data = 0
        bt = dict(sop=0, sop_seg=0, eop=0, eop_seg=0, eop_nb=8, err=0)
        for j in range(8):
            s = segs[8 * b + j]
            if s is None:
                continue
            d, so, eo, nb, er = s
            data |= int.from_bytes(d, "little") << (64 * j)
            if so:
                bt.update(sop=1, sop_seg=j)
                in_frame = True
            if eo:
                bt.update(eop=1, eop_seg=j, eop_nb=nb, err=int(er))
                in_frame = False
        bt["data"] = data
        beats.append(bt)
    return beats


class Collector:
    """Reassembles frames from output beats and checks the beat rules."""

    def __init__(self):
        self.frames = []            # (bytes, err)
        self.cur = None
        self.inframe = False

    def beat(self, data, sop, ss, eop, es, nb, err):
        segb = [((data >> (64 * j)) & ((1 << 64) - 1)).to_bytes(8, "little")
                for j in range(8)]
        assert 1 <= nb <= 8
        assert sop or eop or self.inframe, "valid beat outside a frame"
        used_sop = False
        if eop:
            if self.inframe:
                assert not sop or es < ss, ("end must come before start", es, ss)
                self.cur += b"".join(segb[:es]) + segb[es][:nb]
            else:
                assert sop and ss <= es, "end outside a frame"
                self.cur = b"".join(segb[ss:es]) + segb[es][:nb]
                used_sop = True
            self.frames.append((bytes(self.cur), err))
            self.cur = None
            self.inframe = False
        if sop and not used_sop:
            assert not self.inframe, "start inside a frame"
            self.inframe = True
            self.cur = b"".join(segb[ss:])
        elif self.inframe and not eop:
            self.cur += b"".join(segb)
