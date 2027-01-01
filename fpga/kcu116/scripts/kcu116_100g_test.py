#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""kcu116_100g_test.py - Drive and read the KCU116 100GBASE-R CAUI-4 loopback
design (fpga/kcu116: kcu116_100g_top, build_kcu116_100g.tcl) over its fcapz
EIO on USER3.

Needs the bitstream on the board and a hw_server on :3121. Every SFP28 cage
must be looped back (SFP28 loopback modules, or a fibre from each cage's TX
to its own RX), unless --loopback pma / pcs loops the GTs internally.

    python fpga/kcu116/scripts/kcu116_100g_test.py status
    python fpga/kcu116/scripts/kcu116_100g_test.py reset
    python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pma --len 60
    python fpga/kcu116/scripts/kcu116_100g_test.py run --len 1514 --seconds 10
    python fpga/kcu116/scripts/kcu116_100g_test.py run --sweep --len 9000
    python fpga/kcu116/scripts/kcu116_100g_test.py run --len 512 --inject 3 --line-inject 2

status  prints the GT / PCS state, the clock meters and the counters.
reset   resets the whole GT quad (QPLL0 and all four channels) and waits for
        QPLL0 lock and TX / RX reset done.
run     sets the loopback (none / pcs / pma) and the lane polarity
        (--txpol / --rxpol, one bit per cage), restarts the RX path, waits for
        the PCS to align, clears the counters, runs the generator for
        --seconds (up to 25) with --len byte frames (no FCS; --sweep steps
        60..len), stops it and lets the link drain. PASS when the PCS stayed aligned
        (no alignment loss, no high BER, no BIP or deskew error), every
        frame sent came back good and in sequence (no gap, no interface
        error), the FCS errors are exactly the --line-inject errors, the bad
        frames exactly --inject + --line-inject, and the frame rate is at
        least RATE_MIN of the 100 Gb/s line rate for the length (unless
        errors are injected). --inject flips a payload bit at the generator,
        before the MAC (the FCS covers it; the checker's payload compare
        finds it); --line-inject flips one after the MAC (the receiving MAC
        flags the FCS). Exit status 0 on PASS.

The frames are not addressed (word 0 holds a sequence number and the
length): run this only in a loopback, never toward another device.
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

MARKER, LAYOUT = 0x100E, 1
EIO_IN_W, EIO_OUT_W = 512, 64

# probe_in fields (name, lsb, width), see kcu116_100g_top.v
FIELDS = [
    ("layout", 0, 16), ("marker", 16, 16),
    ("qpll0lock", 32, 1), ("tx_done", 33, 1), ("rx_done", 34, 1),
    ("aligned", 37, 1), ("hi_ber", 38, 1), ("bad_seen", 39, 1),
    ("block_lock", 40, 4), ("am_lock", 44, 4), ("rxcdrlock", 48, 4),
    ("txpol", 52, 4), ("rxpol", 56, 4), ("loopback", 60, 3),
    ("gen_frames", 64, 32), ("good", 96, 32), ("bad", 128, 32),
    ("errs", 160, 32), ("gaps", 192, 32), ("proto", 224, 16),
    ("align_loss", 240, 16), ("good_bytes", 256, 48), ("deskew", 304, 16),
    ("fcs_err", 320, 32), ("bip", 352, 32), ("bip_lanes", 384, 20),
    ("fm_ref", 416, 25), ("fm_tx", 448, 25), ("fm_rx", 480, 25),
]
METER_MASK = 0
for _n, _lsb, _w in FIELDS:
    if _n.startswith("fm_"):
        METER_MASK |= ((1 << _w) - 1) << _lsb
STABLE_MASK = ((1 << EIO_IN_W) - 1) & ~METER_MASK

# probe_out bits
LOOPBACK = {"none": 0, "pcs": 1, "pma": 2}
B_LPM, B_RXRST, B_GTRST, B_GEN, B_SWEEP = 3, 4, 5, 6, 7
B_INJ, B_LINE_INJ, B_CLEAR, B_LASER_OFF = 8, 9, 10, 11
F_TXPOL, F_RXPOL = 12, 16        # 4 bits each, bit i = cage / GT lane i
F_LEN = 32
WINDOW_S = (1 << 22) / 50e6      # frequency meter window
RATE_MIN = 0.98
MAX_SECONDS = 25
AM_OVERHEAD = 1.0 / 16384        # one marker block per 16384 per lane


def line_fps(length):
    """Frames per second at 100 Gb/s: length + FCS + preamble/SFD + 12 IPG."""
    return 100e9 / (8 * (length + 4 + 8 + 12)) * (1 - AM_OVERHEAD)


class Board:
    def __init__(self, args):
        fpga = args.tap.removesuffix(".tap")
        t = XilinxHwServerTransport(host=args.host, port=args.port, fpga_name=fpga,
                                    **_chain_shape_kwargs(fpga))
        self.eio = EioController(t, chain=3)
        self.eio.connect()
        if (self.eio.in_w, self.eio.out_w) != (EIO_IN_W, EIO_OUT_W):
            raise SystemExit("EIO on USER3 is %d in / %d out, expected %d / %d: "
                             "not the 100G build"
                             % (self.eio.in_w, self.eio.out_w, EIO_IN_W, EIO_OUT_W))
        f = self.read()
        if (f["marker"], f["layout"]) != (MARKER, LAYOUT):
            raise SystemExit("EIO marker 0x%04x layout %d, expected 0x%04x layout %d"
                             % (f["marker"], f["layout"], MARKER, LAYOUT))
        self.ctrl = self.eio.read_outputs()

    def close(self):
        self.eio.close()

    def read(self):
        # counters cross into TCK unsynchronized: take two equal reads
        prev = None
        for _ in range(20):
            raw = self.eio.read_inputs()
            if prev is not None and (raw ^ prev) & STABLE_MASK == 0:
                break
            prev = raw
        return {n: (raw >> lsb) & ((1 << w) - 1) for n, lsb, w in FIELDS}

    def write(self, value):
        self.eio.write_outputs(value)
        got = self.eio.read_outputs()
        if got != value:
            raise RuntimeError("EIO output reads 0x%x after writing 0x%x" % (got, value))
        self.ctrl = value

    def set_bit(self, bit, on):
        self.write((self.ctrl | (1 << bit)) if on else (self.ctrl & ~(1 << bit)))

    def set_field(self, lsb, width, value):
        m = ((1 << width) - 1) << lsb
        self.write((self.ctrl & ~m) | ((value << lsb) & m))

    def pulse(self, bit, hold=0.01):
        try:
            self.set_bit(bit, True)
            time.sleep(hold)
        finally:
            self.set_bit(bit, False)


def mhz(count):
    return count / WINDOW_S / 1e6


def show(f):
    print("QPLL0 lock %d  TX done %d  RX done %d  LOOPBACK %d"
          % (f["qpll0lock"], f["tx_done"], f["rx_done"], f["loopback"]))
    print("block lock %s  AM lock %s  aligned %d  hi BER %d  CDR lock %s"
          % (format(f["block_lock"], "04b"), format(f["am_lock"], "04b"),
             f["aligned"], f["hi_ber"], format(f["rxcdrlock"], "04b")))
    print("clocks: refclk %.3f MHz  tx_clk %.3f MHz  rx_clk %.3f MHz"
          % (mhz(f["fm_ref"]), mhz(f["fm_tx"]), mhz(f["fm_rx"])))
    print("generator %d  good %d  bad %d  m_err %d  gaps %d  proto %d  bytes %d"
          % (f["gen_frames"], f["good"], f["bad"], f["errs"], f["gaps"],
             f["proto"], f["good_bytes"]))
    print("FCS errors %d  BIP errors %d (lanes %05x)  deskew errors %d  "
          "alignment losses %d"
          % (f["fcs_err"], f["bip"], f["bip_lanes"], f["deskew"], f["align_loss"]))


def wait_aligned(b, timeout=2.0):
    t_end = time.time() + timeout
    while time.time() < t_end:
        f = b.read()
        if f["aligned"] and not f["hi_ber"]:
            return f
        time.sleep(0.05)
    return b.read()


def cmd_status(b, args):
    show(b.read())
    return 0


def cmd_reset(b, args):
    b.set_bit(B_GEN, False)
    b.pulse(B_GTRST)
    t_end = time.time() + 2.0
    while True:
        f = b.read()
        up = f["qpll0lock"] and f["tx_done"] and f["rx_done"]
        if up or time.time() > t_end:
            break
        time.sleep(0.05)
    show(f)
    if not up:
        print("FAIL: QPLL0 lock %d, TX reset done %d, RX reset done %d after "
              "the GT reset" % (f["qpll0lock"], f["tx_done"], f["rx_done"]))
        return 1
    print("GT reset done")
    return 0


def cmd_run(b, args):
    b.set_bit(B_GEN, False)
    b.set_field(0, 3, LOOPBACK[args.loopback])
    b.set_bit(B_LPM, args.lpm)
    b.set_field(F_TXPOL, 4, args.txpol)
    b.set_field(F_RXPOL, 4, args.rxpol)
    b.set_field(F_LEN, 16, args.len)
    b.set_bit(B_SWEEP, args.sweep)
    b.pulse(B_RXRST)
    time.sleep(0.2)
    f = wait_aligned(b)
    if not f["aligned"] or f["hi_ber"]:
        show(f)
        print("FAIL: the PCS did not align" if not f["aligned"] else
              "FAIL: the PCS is aligned but reports a high BER")
        return 1
    time.sleep(0.1)
    b.pulse(B_CLEAR)
    g0 = b.read()["gen_frames"]
    b.set_bit(B_GEN, True)
    t0 = time.time()
    t_inj = [t0 + args.seconds * (i + 1) / (args.inject + args.line_inject + 1)
             for i in range(args.inject + args.line_inject)]
    for i, t in enumerate(t_inj):
        time.sleep(max(0.0, t - time.time()))
        b.pulse(B_INJ if i < args.inject else B_LINE_INJ)
    time.sleep(max(0.0, t0 + args.seconds - time.time()))
    b.set_bit(B_GEN, False)
    t1 = time.time()
    time.sleep(0.1)
    f = b.read()
    show(f)
    sent = (f["gen_frames"] - g0) & 0xFFFFFFFF
    n_bad = args.inject + args.line_inject
    ok = True

    def fail(msg):
        nonlocal ok
        ok = False
        print("FAIL: " + msg)

    if not f["aligned"] or f["hi_ber"] or f["align_loss"]:
        fail("the PCS lost alignment or saw a high BER")
    if f["bip"] or f["deskew"]:
        fail("BIP or deskew errors")
    rcvd = (f["good"] + f["bad"]) & 0xFFFFFFFF
    if rcvd != sent:
        fail("%d frames sent, %d received" % (sent, rcvd))
    if f["bad"] != n_bad:
        fail("%d bad frames, expected %d" % (f["bad"], n_bad))
    if f["errs"] != args.line_inject or f["fcs_err"] != args.line_inject:
        fail("%d m_err / %d FCS errors, expected %d"
             % (f["errs"], f["fcs_err"], args.line_inject))
    if f["gaps"] or f["proto"]:
        fail("sequence gaps or interface errors")
    secs = t1 - t0          # within the EIO round trip time
    fps = sent / secs if secs > 0 else 0.0
    avg = (60 + args.len) / 2 if args.sweep else args.len
    line = line_fps(avg)
    print("%d frames in %.2f s: %.3f Mframe/s, %.3f of line rate for %s bytes "
          "(%.2f Gb/s of frame data)"
          % (sent, secs, fps / 1e6, fps / line,
             ("%.0f avg" % avg) if args.sweep else args.len,
             f["good_bytes"] * 8 / secs / 1e9 if secs > 0 else 0.0))
    if n_bad == 0 and fps < RATE_MIN * line:
        fail("frame rate below %.2f of line rate" % RATE_MIN)
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--host", default="localhost")
    p.add_argument("--port", type=int, default=3121)
    p.add_argument("--tap", default="xcku5p")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    sub.add_parser("reset")
    r = sub.add_parser("run")
    r.add_argument("--loopback", choices=list(LOOPBACK), default="none")
    r.add_argument("--lpm", action="store_true", help="RX LPM instead of DFE")
    r.add_argument("--txpol", type=lambda v: int(v, 0), default=0,
                   help="invert TX polarity, bit i = cage i (e.g. 0x5)")
    r.add_argument("--rxpol", type=lambda v: int(v, 0), default=0,
                   help="invert RX polarity, bit i = cage i")
    r.add_argument("--len", type=int, default=1514)
    r.add_argument("--sweep", action="store_true")
    r.add_argument("--seconds", type=float, default=5.0)
    r.add_argument("--inject", type=int, default=0)
    r.add_argument("--line-inject", type=int, default=0)
    args = p.parse_args()
    if args.cmd == "run":
        # checked before the JTAG connection is opened
        if not 60 <= args.len <= 65535:
            p.error("--len must be 60..65535")
        if not (0 <= args.txpol <= 15 and 0 <= args.rxpol <= 15):
            p.error("--txpol and --rxpol are 4-bit masks (0..0xF)")
        if args.inject < 0 or args.line_inject < 0:
            p.error("--inject and --line-inject must not be negative")
        if not 0 < args.seconds <= MAX_SECONDS:
            p.error("--seconds must be up to %d: the 32-bit frame counters "
                    "wrap after about 29 s of 60-byte frames" % MAX_SECONDS)
    b = Board(args)
    try:
        return {"status": cmd_status, "reset": cmd_reset,
                "run": cmd_run}[args.cmd](b, args)
    finally:
        b.close()


if __name__ == "__main__":
    sys.exit(main())
