# SPDX-License-Identifier: Apache-2.0
"""Exercise the 64-bit checksum inserter with one metadata slot."""
import random

import cocotb

from lib.csum import Packet, UDP
from test_tx_csum_off64 import Sink, Source, _check, _drain, _setup, expected


SUITES = {
    "tx_csum_off64_one_meta": {
        "toplevel": "tx_csum_off64",
        "sources": ["rtl/sync_fifo.v", "rtl/csum_calc64.v", "rtl/tx_csum_off64.v"],
        "params": {"BUF_ADDR_WIDTH": 3},
    },
}


@cocotb.test()
async def one_meta(dut):
    """Patch full frames and cut oversize frames as the pointers wrap."""
    await _setup(dut)
    rng = random.Random(128)
    src = Source(dut, rng)
    sink = Sink(dut, rng, p_stall=0.3)
    cocotb.start_soon(sink.run())
    sent = []
    for seed, l4_len in enumerate((26, 30, 31, 21, 30, 64, 26, 30)):
        pkt = Packet(family=4, proto=UDP, l4_len=l4_len, bad_l4=True, seed=seed).build()
        frame = pkt.frame()
        users = await src.send(frame, True)
        cut = len(frame) > 64
        want = frame[:64] if cut else expected(pkt, True)
        sent.append((want, users[:8], cut))
    await _drain(dut, sink, len(sent))
    for i, (want, users, cut) in enumerate(sent):
        _check(sink, i, want, users, f"frame {i}", cut=cut)
    assert src.stalls > 0, "the source never waited for the metadata slot"
