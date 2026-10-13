#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""sfp_stream_test.py - 2500BASE-X line-rate test on the ZCU106 over JTAG.

Needs the stream bitstream (build_zcu106.tcl -tclargs stream) on the board, a
fiber between the SFP0 and SFP1 modules, and a hw_server on :3121. Drives
the fcapz EIO in zcu106_stream_top.

Each SFP has an emacZero MAC on the 312.5 MHz userclk2 behind a 32-bit user
port, with a generator sending frames back to back and a checker verifying
the other side's frames. Both directions run at once. For each frame length:

  - clear, run both generators for --seconds (at least two 2.147 s rate
    windows), read each checker's last window, stop
  - pass if every frame sent arrived good, none bad or lost, and each
    direction's window shows at least 99% of the 2.5G line rate for that
    length: 312.5 MB/s x L / (L + 24), the 24 being FCS, preamble and gap

    python fpga/zcu106/scripts/sfp_stream_test.py
    python fpga/zcu106/scripts/sfp_stream_test.py --lengths 1514 --seconds 600
"""

import argparse
import os
import sys
import time

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "fcapz", "host"))

from fcapz.cli import _chain_shape_kwargs          # noqa: E402
from fcapz.eio import EioController                 # noqa: E402
from fcapz.transport import XilinxHwServerTransport  # noqa: E402

MARKER, LAYOUT = 0x108, 1
WINDOW_S = 2 ** 28 / 125e6             # rate window, 2.147 s

NODE_FIELDS = [("tx", 0, 32), ("good", 32, 32), ("bad", 64, 32), ("lost", 96, 32),
               ("bytes", 128, 48), ("win", 176, 32)]
FIELDS = ([(f"n1_{n}", lsb, w) for n, lsb, w in NODE_FIELDS] +
          [(f"n2_{n}", lsb + 208, w) for n, lsb, w in NODE_FIELDS] +
          [("pcs0", 416, 16), ("pcs1", 432, 16), ("downs0", 448, 16), ("downs1", 464, 16),
           ("uc2", 480, 32), ("rd0", 512, 1), ("rd1", 513, 1), ("mac_up", 514, 1),
           ("user_locked", 515, 1), ("layout", 520, 4), ("marker", 524, 12)])

RUN1, RUN2, CLEAR = 1, 2, 4


class Board:
    def __init__(self, host, port, tap):
        fpga = tap.removesuffix(".tap")
        t = XilinxHwServerTransport(host=host, port=port, fpga_name=fpga,
                                    **_chain_shape_kwargs(fpga))
        self.eio = EioController(t, chain=3)
        self.eio.connect()
        self.length = 1514
        self.bits = 0
        self.write()

    def close(self):
        try:
            self.bits = 0
            self.write()
        finally:
            self.eio.close()

    def write(self):
        self.eio.write_outputs(self.bits | (self.length << 3))

    def read(self):
        raw = self.eio.read_inputs()
        return {n: (raw >> lsb) & ((1 << w) - 1) for n, lsb, w in FIELDS}

    def set(self, bits, on=True):
        self.bits = (self.bits | bits) if on else (self.bits & ~bits)
        self.write()


def line_rate(length):
    """Frame bytes per second at the 2.5G line rate."""
    return 312.5e6 * length / (length + 24)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--lengths", default="1514,512,60",
                    help="comma-separated frame lengths (60..1514, before the FCS)")
    ap.add_argument("--seconds", type=float, default=6.0,
                    help="run time per length (>= 2 rate windows of 2.147 s)")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=3121)
    ap.add_argument("--tap", default="xczu7.tap")
    a = ap.parse_args()
    lengths = [int(x) for x in a.lengths.split(",") if x.strip()]
    seconds = max(a.seconds, 2 * WINDOW_S + 0.5)

    results = []

    def check(name, cond, detail=""):
        results.append(cond)
        print(f"  {'PASS' if cond else 'FAIL'}: {name}  {detail}", flush=True)

    b = Board(a.host, a.port, a.tap)
    try:
        s = b.read()
        print("== links")
        check("stream bitstream", s["marker"] == MARKER and s["layout"] == LAYOUT,
              f"marker 0x{s['marker']:03X} layout {s['layout']}")
        uc2 = s["uc2"] / (2 ** 22 / 50e6) / 1e6
        check("userclk2 at 312.5 MHz", abs(uc2 - 312.5) < 0.5, f"{uc2:.3f} MHz")
        check("both GTs reset done, MACs out of reset",
              s["rd0"] and s["rd1"] and s["mac_up"] and s["user_locked"])
        check("both 2500BASE-X links up", bool(s["pcs0"] & 1 and s["pcs1"] & 1),
              f"status 0x{s['pcs0']:04X} / 0x{s['pcs1']:04X}")
        if not all(results):
            return 1

        for length in lengths:
            print(f"== {length}-byte frames, both directions, {seconds:.0f} s")
            b.set(RUN1 | RUN2, False)
            time.sleep(0.05)
            b.length = length
            b.write()
            b.set(CLEAR)
            time.sleep(0.05)
            b.set(CLEAR, False)
            b.set(RUN1 | RUN2)
            time.sleep(seconds)
            s = b.read()                       # windows closed while running
            b.set(RUN1 | RUN2, False)
            time.sleep(0.2)                    # in-flight frames arrive
            f = b.read()
            exp = line_rate(length)
            for n, peer in (("n1", "n2"), ("n2", "n1")):
                rate = s[f"{n}_win"] / WINDOW_S
                gbps = rate * 8 / 1e9
                wire = rate * (length + 24) / length * 8 / 1e9
                direction = "SFP1 -> SFP0" if n == "n1" else "SFP0 -> SFP1"
                check(f"{direction}: at least 99% of line rate",
                      rate >= 0.99 * exp,
                      f"{gbps:.4f} Gb/s of frames ({wire:.4f} Gb/s on the wire, "
                      f"{100 * rate / exp:.2f}% of line rate)")
                check(f"{direction}: every frame good",
                      f[f"{n}_good"] == f[f"{peer}_tx"] and f[f"{n}_bad"] == 0
                      and f[f"{n}_lost"] == 0 and f[f"{peer}_tx"] > 0,
                      f"sent {f[f'{peer}_tx']}, good {f[f'{n}_good']}, "
                      f"bad {f[f'{n}_bad']}, lost {f[f'{n}_lost']}")
            bits = 8 * (f["n1_bytes"] + f["n2_bytes"])
            clean = not any(f[k] for k in ("n1_bad", "n1_lost", "n2_bad", "n2_lost"))
            if bits and clean:
                print(f"  INFO: {bits:.3g} frame bits error-free: bit error rate "
                      f"< {3 / bits:.2g} (95% confidence)")
            check("no link drops", f["downs0"] == 0 and f["downs1"] == 0,
                  f"{f['downs0']} / {f['downs1']}")
    finally:
        b.close()

    fails = results.count(False)
    print(f"\n{len(results) - fails} passed, {fails} failed")
    print("ALL TESTS PASSED" if not fails else f"{fails} check(s) FAILED")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
