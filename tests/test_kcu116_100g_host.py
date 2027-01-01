# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Dry run of fpga/kcu116/scripts/kcu116_100g_test.py without a board.

fcapz is replaced by a fake EIO that behaves like kcu116_100g_top as the
script sees it: the counters advance in real time while the generator runs,
inject, clear and RX reset act on their rising edges, and each test turns
on one fault. Each test checks the script's verdict, its message, and the
control bits it wrote.

    python -m pytest tests/test_kcu116_100g_host.py
"""

import importlib.util
import sys
import time
import types
from pathlib import Path

import pytest

SCRIPT = (Path(__file__).resolve().parents[1]
          / "fpga" / "kcu116" / "scripts" / "kcu116_100g_test.py")


class FakeDesign:
    """kcu116_100g_top behind its EIO, as the host script sees it."""

    def __init__(self, mod, **fault):
        self.m = mod
        self.fault = fault
        self.in_w = fault.get("in_w", mod.EIO_IN_W)
        self.out_w = mod.EIO_OUT_W
        self.ctrl = 0
        self.writes = []
        self.t = time.monotonic()
        self.frac = 0.0
        self.align_at = self.t
        self.gt_up_at = self.t
        self.v = {n: 0 for n, _, _ in mod.FIELDS}
        self.v.update(marker=fault.get("marker", mod.MARKER), layout=mod.LAYOUT,
                      qpll0lock=1, tx_done=1, rx_done=1, block_lock=0xF,
                      am_lock=0xF, rxcdrlock=0xF,
                      gen_frames=fault.get("gen_start", 0))
        meter = lambda mhz: int(mhz * 1e6 * mod.WINDOW_S)
        self.v.update(fm_ref=meter(156.25), fm_tx=meter(195.3125),
                      fm_rx=meter(195.3125))

    # ---- the design ----------------------------------------------------
    def bit(self, b, v=None):
        return (self.ctrl >> b) & 1 if v is None else (v >> b) & 1

    def length(self):
        n = (self.ctrl >> self.m.F_LEN) & 0xFFFF
        return (60 + n) / 2 if self.bit(self.m.B_SWEEP) else n

    def advance(self):
        now = time.monotonic()
        dt, self.t = now - self.t, now
        v = self.v
        gt = now >= self.gt_up_at and not self.fault.get("no_qpll")
        v["qpll0lock"] = v["tx_done"] = v["rx_done"] = int(gt)
        up = (gt and now >= self.align_at
              and not self.fault.get("no_align"))
        v["aligned"] = int(up)
        v["hi_ber"] = int(up and bool(self.fault.get("hi_ber")))
        if self.bit(self.m.B_GEN) and up:
            self.frac += (dt * self.m.line_fps(self.length())
                          * self.fault.get("rate", 1.0))
            n, self.frac = int(self.frac), self.frac % 1
            v["gen_frames"] += n
            got = n - min(n, self.fault.pop("drop", 0))
            v["good"] += got
            v["good_bytes"] += int(got * self.length())
            if self.fault.pop("lose_align", 0):
                v["align_loss"] += 1
            if self.fault.pop("bip", 0):
                v["bip"] += 1
            if self.fault.pop("stray_bad", 0):
                v["bad"] += 1
                v["good"] -= 1

    def edge(self, old, new):
        v, m = self.v, self.m
        rose = lambda b: not self.bit(b, old) and self.bit(b, new)
        if rose(m.B_RXRST):
            self.align_at = time.monotonic() + 0.1
        if rose(m.B_GTRST):
            self.gt_up_at = time.monotonic() + 0.1
            self.align_at = self.gt_up_at + 0.1
        if rose(m.B_CLEAR):
            for n in ("good", "bad", "errs", "gaps", "proto", "align_loss",
                      "good_bytes", "deskew", "fcs_err", "bip", "bip_lanes"):
                v[n] = 0
        for b, line in ((m.B_INJ, False), (m.B_LINE_INJ, True)):
            if rose(b) and self.bit(m.B_GEN, new):
                v["gen_frames"] += 1
                v["bad"] += 1
                if line:
                    v["errs"] += 1
                    v["fcs_err"] += 0 if self.fault.get("miss_fcs") else 1

    # ---- the EIO -------------------------------------------------------
    def connect(self):
        pass

    def close(self):
        pass

    def read_inputs(self):
        self.advance()
        self.v["loopback"] = self.ctrl & 7
        self.v["txpol"] = (self.ctrl >> self.m.F_TXPOL) & 0xF
        self.v["rxpol"] = (self.ctrl >> self.m.F_RXPOL) & 0xF
        raw = 0
        for n, lsb, w in self.m.FIELDS:
            raw |= (self.v[n] & ((1 << w) - 1)) << lsb
        return raw

    def read_outputs(self):
        return self.ctrl

    def write_outputs(self, value):
        self.advance()
        old, self.ctrl = self.ctrl, value
        self.writes.append(value)
        self.edge(old, value)


@pytest.fixture
def host(monkeypatch):
    """Load the script with fcapz stubbed; return (module, run(fault, argv))."""
    fcapz = types.ModuleType("fcapz")
    cli = types.ModuleType("fcapz.cli")
    cli._chain_shape_kwargs = lambda fpga: {}
    eio = types.ModuleType("fcapz.eio")
    box = {}
    eio.EioController = lambda t, chain: box["d"]   # bound at import
    transport = types.ModuleType("fcapz.transport")
    transport.XilinxHwServerTransport = lambda **kw: kw
    for name, m in (("fcapz", fcapz), ("fcapz.cli", cli), ("fcapz.eio", eio),
                    ("fcapz.transport", transport)):
        monkeypatch.setitem(sys.modules, name, m)
    spec = importlib.util.spec_from_file_location("kcu116_100g_test", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    def run(argv, **fault):
        d = FakeDesign(mod, **fault)
        box["d"] = d
        monkeypatch.setattr(sys, "argv", ["kcu116_100g_test.py"] + argv)
        return mod.main(), d

    return mod, run


RUN = ["run", "--seconds", "0.5"]


def test_clean_pass(host, capsys):
    mod, run = host
    rc, d = run(RUN + ["--len", "1514"])
    out = capsys.readouterr().out
    assert rc == 0 and out.rstrip().endswith("PASS"), out
    # the control word the script left: length 1514, loopback none, DFE
    assert (d.ctrl >> mod.F_LEN) & 0xFFFF == 1514
    assert d.ctrl & 7 == 0 and not d.bit(mod.B_LPM) and not d.bit(mod.B_GEN)


def test_loopback_lpm_sweep_bits(host, capsys):
    mod, run = host
    rc, d = run(RUN + ["--loopback", "pma", "--lpm", "--sweep", "--len", "9000"])
    assert rc == 0, capsys.readouterr().out
    assert d.ctrl & 7 == 2 and d.bit(mod.B_LPM) and d.bit(mod.B_SWEEP)
    # the RX reset was pulsed after the loopback was set
    i_lb = next(i for i, w in enumerate(d.writes) if w & 7 == 2)
    i_rst = next(i for i, w in enumerate(d.writes) if (w >> mod.B_RXRST) & 1)
    assert i_lb < i_rst


def test_injected_errors_pass(host, capsys):
    _, run = host
    rc, _ = run(RUN + ["--len", "512", "--inject", "2", "--line-inject", "1"])
    out = capsys.readouterr().out
    assert rc == 0 and "PASS" in out, out


def test_generator_counter_wrap(host, capsys):
    _, run = host
    rc, _ = run(RUN + ["--len", "60"], gen_start=(1 << 32) - 1000)
    out = capsys.readouterr().out
    assert rc == 0 and "PASS" in out, out


@pytest.mark.parametrize("fault, argv, msg", [
    ({"no_align": 1}, [], "did not align"),
    ({"hi_ber": 1}, [], "high BER"),
    ({"lose_align": 1}, [], "lost alignment"),
    ({"bip": 1}, [], "BIP or deskew"),
    ({"drop": 5}, [], "received"),
    ({"stray_bad": 1}, [], "bad frames, expected 0"),
    ({"miss_fcs": 1}, ["--line-inject", "1"], "FCS errors, expected 1"),
    ({"rate": 0.9}, [], "frame rate below"),
])
def test_faults_fail(host, capsys, fault, argv, msg):
    _, run = host
    rc, _ = run(RUN + ["--len", "1514"] + argv, **fault)
    out = capsys.readouterr().out
    assert rc == 1 and msg in out, out
    assert out.rstrip().splitlines()[-1].startswith("FAIL"), out


@pytest.mark.parametrize("fault, msg", [
    ({"marker": 0x1234}, "EIO marker"),
    ({"in_w": 256}, "not the 100G build"),
])
def test_wrong_build_refused(host, fault, msg):
    _, run = host
    with pytest.raises(SystemExit) as e:
        run(["status"], **fault)
    assert msg in str(e.value)


def test_status_meters(host, capsys):
    _, run = host
    rc, _ = run(["status"])
    out = capsys.readouterr().out
    assert rc == 0
    assert "refclk 156.250 MHz" in out and "tx_clk 195.312 MHz" in out, out


def test_polarity_bits(host, capsys):
    mod, run = host
    rc, d = run(RUN + ["--txpol", "0x5", "--rxpol", "0xa"])
    assert rc == 0, capsys.readouterr().out
    assert (d.ctrl >> mod.F_TXPOL) & 0xF == 0x5
    assert (d.ctrl >> mod.F_RXPOL) & 0xF == 0xA


def test_gt_reset(host, capsys):
    mod, run = host
    rc, d = run(["reset"])
    out = capsys.readouterr().out
    assert rc == 0 and "GT reset done" in out, out
    # the reset bit was pulsed and released
    assert any((w >> mod.B_GTRST) & 1 for w in d.writes)
    assert not d.bit(mod.B_GTRST)


def test_gt_reset_no_lock(host, capsys):
    _, run = host
    rc, _ = run(["reset"], no_qpll=1)
    out = capsys.readouterr().out
    assert rc == 1 and "FAIL: QPLL0 lock 0" in out, out
