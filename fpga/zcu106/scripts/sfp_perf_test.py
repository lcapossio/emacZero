#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
#
"""
sfp_perf_test.py - 1 Gb/s throughput test of the ZCU106 SFP0 demo from a host.

The demo (zcu106_eth_demo.v) has the throughput blocks of the Arty demo:
  UDP/9997  blast trigger: the FPGA sends a bounded, back-to-back burst of
            iperf2-format datagrams to the socket that sent the trigger
  UDP/5001  iperf2 UDP sink, counting packets, bytes and sequence gaps
  UDP/9996  sink stats ("G" read, "C" read and clear)

Tests (--tests, comma separated; default rx,tx,duplex):
  rx      FPGA -> host, 1472-byte payloads at line rate. Every datagram is
          received and checked for sequence; the NIC's own counters are read
          too, so a host that cannot keep up shows as host drops, not as link
          loss.
  tx      host -> FPGA, 1472-byte payloads as fast as the host sends; the FPGA
          counts what arrived.
  duplex  rx and tx at the same time.
  sweep   (information only) one second of line-rate frames from the FPGA at
          each of 1518, 1024, 512, 256, 128 and 64 bytes, counted by the NIC.
          A host receive path has a frame-rate ceiling, so the small sizes
          show the host's limit rather than the link's.
  echo    verify all returned payload bytes at small, mixed and MTU sizes.

A packet the host stack sends out of order arrives late at the FPGA: the
sink counts a sequence gap and then an out-of-order packet. The tx checks
pass when every packet and byte arrived; reorders are reported, not failed.
Use --strict for endpoint sequence, NIC error and 99% throughput checks.

Line rate for 1472-byte UDP payloads is 81,274 frames/s, 957.1 Mb/s of UDP
payload (987 Mb/s of Ethernet frames, 1000 Mb/s on the wire).

The host NIC needs an address on the demo's subnet, e.g. 192.168.137.1/24.
NIC counters are read with PowerShell on Windows and from sysfs on Linux
(--nic names the interface; omit it to skip them).

Usage:
  python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface>
  python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface> --tests rx --count 5000000
"""

import argparse
import json
import math
import os
import socket
import struct
import subprocess
import sys
import threading
import time

BOARD_IP = "192.168.137.200"
TRIGGER_PORT = 9997
SINK_PORT = 5001
STATS_PORT = 9996
LISTEN_PORT = 5002

ETH_OVERHEAD = 14 + 20 + 8 + 4 + 8 + 12   # MAC hdr, IP, UDP, FCS, preamble, IFG
FPGA_TIMESTAMP_TICK = 1e-6
FPGA_CLOCK_MARGIN = 0.001                 # 1000 ppm allowance on the 125 MHz timebase
BLAST_MIN_START_DELAY = 1.0 / (1 + FPGA_CLOCK_MARGIN)  # zcu106_eth_demo's 125,000,000 cycles


def line_rate_fps(payload):
    return 125_000_000 / (payload + ETH_OVERHEAD)


def mbps(nbytes, secs):
    return nbytes * 8 / secs / 1e6 if secs > 0 else 0.0


# --------------------------------------------------------------------------
# NIC counters
# --------------------------------------------------------------------------
def nic_counters(nic):
    if not nic:
        return None
    if sys.platform.startswith("win"):
        cmd = ("Get-NetAdapterStatistics -Name $env:EMACZERO_PERF_NIC | Select-Object "
               "ReceivedUnicastPackets,ReceivedBytes,ReceivedDiscardedPackets,"
               "ReceivedPacketErrors,SentUnicastPackets,SentBytes,"
               "OutboundDiscardedPackets,OutboundPacketErrors | ConvertTo-Json")
        ps = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32",
                          "WindowsPowerShell", "v1.0", "powershell.exe")
        out = subprocess.run([ps, "-NoProfile", "-Command", cmd],
                             capture_output=True, text=True, timeout=30,
                             env={**os.environ, "EMACZERO_PERF_NIC": nic})
        if out.returncode != 0 or not out.stdout.strip():
            raise RuntimeError("cannot read NIC counters for %r: %s" % (nic, out.stderr.strip()))
        d = json.loads(out.stdout)
        return {
            "rx_pkts": d["ReceivedUnicastPackets"], "rx_bytes": d["ReceivedBytes"],
            "rx_drop": d["ReceivedDiscardedPackets"], "rx_err": d["ReceivedPacketErrors"],
            "tx_pkts": d["SentUnicastPackets"], "tx_bytes": d["SentBytes"],
            "tx_drop": d["OutboundDiscardedPackets"], "tx_err": d["OutboundPacketErrors"],
        }
    base = "/sys/class/net/%s/statistics/" % nic

    def rd(n):
        with open(base + n) as fh:
            return int(fh.read())
    return {
        "rx_pkts": rd("rx_packets"), "rx_bytes": rd("rx_bytes"),
        "rx_drop": rd("rx_dropped"), "rx_err": rd("rx_errors"),
        "tx_pkts": rd("tx_packets"), "tx_bytes": rd("tx_bytes"),
        "tx_drop": rd("tx_dropped"), "tx_err": rd("tx_errors"),
    }


def nic_delta(a, b):
    if a is None or b is None:
        return None
    return {k: b[k] - a[k] for k in a}


# --------------------------------------------------------------------------
# FPGA sink stats
# --------------------------------------------------------------------------
def query_stats(board, command, timeout=1.0, tries=5):
    for _ in range(tries):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(timeout)
            sock.connect((board, STATS_PORT))
            try:
                sock.send(command.encode("ascii"))
                data = sock.recv(256)
            except socket.timeout:
                continue
        if len(data) != 44 or data[:4] != b"IPS0" or data[40:44] != b"DONE":
            raise RuntimeError("unexpected stats reply: " + data.hex())
        f = struct.unpack("!7I I H H", data[4:40])
        return {"packets": f[0], "bytes": f[1], "first_seq": f[2], "last_seq": f[3],
                "seq_gaps": f[4], "out_of_order": f[5], "final_packets": f[6]}
    raise RuntimeError("no stats reply from %s:%d" % (board, STATS_PORT))


# --------------------------------------------------------------------------
# FPGA -> host
# --------------------------------------------------------------------------
def blast_timestamp(data, size):
    """Read the FPGA's iperf2 timestamp in microseconds."""
    if size < 12:
        return None
    seconds, micros = struct.unpack_from("!II", data, 4)
    if micros >= 1_000_000:
        return None
    return seconds * 1_000_000 + micros


class BlastReceiver:
    """Trigger a blast from a bound socket and count what comes back."""

    def __init__(self, board, port, count, payload, idle_timeout, strict=False):
        self.count, self.payload = count, payload
        self.idle_timeout = idle_timeout
        self.strict = strict
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 64 << 20)
            self.sock.bind(("", port))
            # The FPGA sources the burst from the trigger's destination
            # port. Filter unrelated traffic in the OS at line rate.
            self.sock.connect((board, TRIGGER_PORT))
        except OSError:
            self.sock.close()
            raise
        self.port = port
        self.result = None
        self.trigger_started_at = None

    def trigger(self):
        trig = struct.pack("!3sIHH", b"\x00\x00\x00", self.count, self.port, self.payload)
        self.trigger_started_at = time.perf_counter()
        self.sock.send(trig)

    def run(self):
        buf = bytearray(2048)
        recv_into = self.sock.recv_into
        n = nbytes = bad_len = gaps = ooo = 0
        expect = 0
        first_seq = None
        extra_packet = False
        recv_error = None
        t_first = t_last = None
        fpga_first = fpga_last = None
        try:
            self.sock.settimeout(3.0)        # wait for the first datagram
            while n < self.count:
                k = recv_into(buf)
                t = time.perf_counter()
                if t_first is None:
                    t_first = t
                    self.sock.settimeout(self.idle_timeout)
                t_last = t
                n += 1
                nbytes += k
                if k != self.payload:
                    bad_len += 1
                if self.strict and n == 1:
                    fpga_first = blast_timestamp(buf, k)
                if self.strict and n == self.count:
                    fpga_last = blast_timestamp(buf, k)
                if k < 4:
                    continue
                seq = (buf[0] << 24) | (buf[1] << 16) | (buf[2] << 8) | buf[3]
                if first_seq is None:
                    first_seq = seq
                if seq != expect:
                    if seq > expect:
                        gaps += seq - expect
                    else:
                        ooo += 1
                expect = seq + 1
            if self.strict:
                recv_into(buf)
                extra_packet = True
        except socket.timeout:
            pass
        except OSError as error:
            recv_error = str(error)
        finally:
            self.sock.close()
        secs = (t_last - t_first) if (t_first and t_last and t_last > t_first) else 0.0
        fpga_secs = 0.0
        if fpga_first is not None and fpga_last is not None:
            fpga_secs = ((fpga_last - fpga_first) % (2**32 * 1_000_000)) * FPGA_TIMESTAMP_TICK
        end_to_end_secs = 0.0
        if t_last is not None and self.trigger_started_at is not None:
            end_to_end_secs = t_last - self.trigger_started_at - BLAST_MIN_START_DELAY
        self.result = {"received": n, "bytes": nbytes, "bad_len": bad_len,
                       "seq_gaps": gaps, "out_of_order": ooo, "secs": secs,
                       "fpga_secs": fpga_secs, "end_to_end_secs": end_to_end_secs,
                       "first_seq": first_seq, "last_seq": expect - 1,
                       "start": t_first, "end": t_last, "extra_packet": extra_packet,
                       "recv_error": recv_error}


def report_rx(name, count, payload, r, nic_d, strict=False):
    ideal = line_rate_fps(payload)
    print("[%s] FPGA -> host, %d x %d-byte payload" % (name, count, payload))
    if r.get("recv_error") is not None:
        print("  FAIL to receive the burst: %s" % r["recv_error"])
        return False
    timed_frames, timed_bytes = r["received"], r["bytes"]
    if strict and timed_frames:
        # The first receipt marks the start of the measured interval.
        timed_frames -= 1
        timed_bytes = max(0, timed_bytes - payload)
    rate = timed_frames / r["secs"] if r["secs"] else 0
    print("  host app: %d received (%.4f%% lost), %.1f Mb/s payload, %.0f frames/s "
          "(%.2f%% of line rate), seq gaps %d, out of order %d, bad length %d"
          % (r["received"], 100.0 * (count - r["received"]) / count,
             mbps(timed_bytes, r["secs"]), rate, 100.0 * rate / ideal,
             r["seq_gaps"], r["out_of_order"], r["bad_len"]))
    ok = r["out_of_order"] == 0 and r["bad_len"] == 0
    if nic_d is not None:
        # The NIC decides link loss: datagrams the host app missed but the
        # NIC received are host drops. Other traffic on the port can add a
        # few frames; none may go missing.
        print("  NIC: %d frames received (%+d vs sent), rx errors %d, rx discards %d"
              % (nic_d["rx_pkts"], nic_d["rx_pkts"] - count, nic_d["rx_err"], nic_d["rx_drop"]))
        ok &= nic_d["rx_pkts"] >= count and nic_d["rx_err"] == 0
    else:
        ok &= r["received"] == count
    if strict:
        fpga_rate = 0.0
        if r["fpga_secs"] > 0:
            fpga_elapsed = (r["fpga_secs"] + FPGA_TIMESTAMP_TICK) / (1 - FPGA_CLOCK_MARGIN)
            fpga_rate = timed_frames / fpga_elapsed
        print("  FPGA timestamps: %.0f frames/s (%.2f%% of line rate)" %
              (fpga_rate, 100.0 * fpga_rate / ideal))
        end_to_end_secs = r["end_to_end_secs"]
        end_to_end_rate = timed_frames / end_to_end_secs if end_to_end_secs > 0 else 0.0
        print("  trigger to last receipt, excluding startup delay: %.0f frames/s (%.2f%% of line rate)" %
              (end_to_end_rate, 100.0 * end_to_end_rate / ideal))
        ok &= (r["received"] == count and r["seq_gaps"] == 0 and
               r["first_seq"] == 0 and r["last_seq"] == count - 1 and
               r["bytes"] == count * payload and not r["extra_packet"] and
               min(rate, fpga_rate, end_to_end_rate) >= 0.99 * ideal and
               nic_d is not None and nic_d["rx_drop"] == 0)
        if r["extra_packet"]:
            print("  unexpected extra datagram after the burst")
    print("  %s" % ("PASS" if ok else "FAIL"))
    return ok


def test_rx(args, payload, count):
    nic0 = nic_counters(args.nic)
    rx = BlastReceiver(args.board, args.listen_port, count, payload, args.idle_timeout, args.strict)
    th = threading.Thread(target=rx.run)
    th.start()
    try:
        rx.trigger()
    finally:
        th.join()
    nic1 = nic_counters(args.nic)
    return report_rx("rx", count, payload, rx.result, nic_delta(nic0, nic1), args.strict)


def test_sweep(args):
    """One second of line-rate frames per size, counted by the NIC."""
    if not args.nic:
        print("[sweep] needs --nic; skipped")
        return
    print("[sweep] FPGA -> host, 1 s of line-rate frames per size (NIC counters)")
    for payload in (1472, 978, 466, 210, 82, 18):
        fps = line_rate_fps(payload)
        count = int(fps)
        nic0 = nic_counters(args.nic)
        rx = BlastReceiver(args.board, args.listen_port, count, payload, args.idle_timeout)
        rx.trigger()
        last, d = None, None
        while True:                       # until the count stops moving
            time.sleep(1.5)
            d = nic_delta(nic0, nic_counters(args.nic))
            if d["rx_pkts"] == last:
                break
            last = d["rx_pkts"]
        rx.sock.close()
        print("  %4d-byte frames, %7.0f frames/s: NIC received %7d of %7d (%6.2f%%), "
              "discards %d" % (payload + 46, fps, d["rx_pkts"], count,
                               100.0 * d["rx_pkts"] / count, d["rx_drop"]))


# --------------------------------------------------------------------------
# host -> FPGA
# --------------------------------------------------------------------------
def observe_sink(board, count, timeout):
    """Return a sink snapshot and the host time by which it was observed."""
    deadline = time.perf_counter() + timeout
    while True:
        remaining = max(0.001, deadline - time.perf_counter())
        stats = query_stats(board, "G", timeout=remaining, tries=1)
        observed = time.perf_counter()
        if stats["packets"] >= count or observed >= deadline:
            return stats, observed
        time.sleep(min(0.01, deadline - observed))


def send_iperf(board, count, payload, mbps_limit, out, *, observe_start=None):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 8 << 20)
    sock.connect((board, SINK_PORT))
    pkt = bytearray(payload)
    send = sock.send
    pack = struct.pack_into
    gap = (payload * 8 / (mbps_limit * 1e6)) if mbps_limit else 0.0
    sent = errors = 0
    first_received_by = last_submit = None
    t0 = time.perf_counter()
    next_t = t0
    try:
        for i in range(count):
            pack("!I", pkt, 0, i)
            if i == count - 1:
                last_submit = time.perf_counter()
            try:
                send(pkt)
                sent += 1
            except OSError:
                errors += 1
            if i == 0 and sent and observe_start is not None:
                stats, observed = observe_sink(board, 1, observe_start)
                if stats["packets"]:
                    first_received_by = observed
            if gap:
                next_t += gap
                while time.perf_counter() < next_t:
                    pass
        end = time.perf_counter()
    finally:
        sock.close()
    out.update({"sent": sent, "errors": errors, "secs": end - t0,
                "start": t0, "end": end, "first_received_by": first_received_by,
                "last_submit": last_submit})


def finish_strict_tx(args, sent):
    stats, received_by = observe_sink(args.board, sent["sent"], args.idle_timeout)
    # send() may return while many packets are still queued at the host.
    # The FPGA stats reply gives a conservative upper bound on receipt time.
    sent["secs"] = received_by - sent["start"]
    if stats["packets"] == sent["sent"] and not stats["final_packets"]:
        # Tail traffic after the completion snapshot must still be counted.
        time.sleep(args.idle_timeout)
        stats = query_stats(args.board, "G")
    return stats


def report_tx(name, payload, s, st, nic_d, strict=False):
    ideal = line_rate_fps(payload)
    rate = s["sent"] / s["secs"] if s["secs"] else 0
    print("[%s] host -> FPGA, %d x %d-byte payload" % (name, s["sent"], payload))
    measurement = " through FPGA receipt" if strict else ""
    print("  host sent: %d in %.2f s%s, %.1f Mb/s payload, %.0f frames/s "
          "(%.2f%% of line rate), send errors %d" %
          (s["sent"], s["secs"], measurement, mbps(s["sent"] * payload, s["secs"]),
           rate, 100.0 * rate / ideal, s["errors"]))
    if nic_d is not None:
        print("  NIC: %d frames sent, tx errors %d, tx discards %d"
              % (nic_d["tx_pkts"], nic_d["tx_err"], nic_d["tx_drop"]))
    lost = s["sent"] - st["packets"]
    print("  FPGA counted: %d packets, %d bytes mod 2^32 (%d lost), seq gaps %d, out of order %d%s"
          % (st["packets"], st["bytes"], lost, st["seq_gaps"], st["out_of_order"],
             " (reordered by the host, none lost)"
             if lost == 0 and st["out_of_order"] else ""))
    # The FPGA counters are 32 bits: compare bytes modulo 2^32 (a 10-minute
    # line-rate run is about 72 GB).
    ok = (lost == 0 and st["bytes"] == (s["sent"] * payload) & 0xFFFFFFFF
          and st["seq_gaps"] <= st["out_of_order"])
    if strict:
        ok &= (s["errors"] == 0 and st["seq_gaps"] == 0 and st["out_of_order"] == 0 and
               st["final_packets"] == 0 and
               st["first_seq"] == 0 and st["last_seq"] == s["sent"] - 1 and
               rate >= 0.99 * ideal and
               nic_d is not None and nic_d["tx_pkts"] >= s["sent"] and
               nic_d["tx_err"] == 0 and nic_d["tx_drop"] == 0)
        if st["final_packets"]:
            print("  unexpected iperf final packets: %d" % st["final_packets"])
    print("  %s" % ("PASS" if ok else "FAIL"))
    return ok


def test_tx(args):
    query_stats(args.board, "C")
    nic0 = nic_counters(args.nic)
    s = {}
    send_iperf(args.board, args.count, 1472, args.tx_mbps, s)
    if args.strict:
        st = finish_strict_tx(args, s)
    else:
        time.sleep(0.5)
        st = query_stats(args.board, "G")
    nic1 = nic_counters(args.nic)
    return report_tx("tx", 1472, s, st, nic_delta(nic0, nic1), args.strict)


def test_duplex(args):
    query_stats(args.board, "C")
    nic0 = nic_counters(args.nic)
    rx = BlastReceiver(args.board, args.listen_port, args.count, 1472, args.idle_timeout, args.strict)
    th = threading.Thread(target=rx.run)
    th.start()
    s = {}
    try:
        rx.trigger()
        send_iperf(args.board, args.count, 1472, args.tx_mbps, s,
                   observe_start=args.idle_timeout if args.strict else None)
        if args.strict:
            st = finish_strict_tx(args, s)
    finally:
        th.join()
    if not args.strict:
        time.sleep(0.5)
        st = query_stats(args.board, "G")
    nic1 = nic_counters(args.nic)
    d = nic_delta(nic0, nic1)
    ok_rx = report_rx("duplex", args.count, 1472, rx.result, d, args.strict)
    ok_tx = report_tx("duplex", 1472, s, st, d, args.strict)
    overlap = 0.0
    # For strict runs, the first positive sink snapshot is at or after
    # the first arrival, and the final submission is before the last arrival.
    tx_start = s["first_received_by"] if args.strict else s["start"]
    tx_end = s["last_submit"] if args.strict else s["end"]
    rx_end = rx.result["end"]
    if args.strict:
        # The FPGA cannot start generating frames before the trigger. Its
        # elapsed time then gives a lower bound on the last packet's time,
        # even if that packet sat in the host queue before being dequeued.
        interval = max(0.0, rx.result["fpga_secs"] - FPGA_TIMESTAMP_TICK)
        rx_end = rx.trigger_started_at + interval / (1 + FPGA_CLOCK_MARGIN)
    if rx.result["start"] is not None and tx_start is not None and tx_end is not None:
        overlap = max(0.0, min(rx_end, tx_end) -
                      max(rx.result["start"], tx_start))
    print("  duplex overlap: %.2f s" % overlap)
    if args.strict and overlap == 0:
        print("  FAIL: no simultaneous traffic was observed")
        return False
    if overlap < args.min_duplex_seconds:
        print("  FAIL: needed at least %.2f s of simultaneous traffic" % args.min_duplex_seconds)
        return False
    return ok_rx and ok_tx


def test_echo(args):
    sizes = (18, 19, 29, 82, 210, 466, 978, 1471, 1472)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(args.idle_timeout)
        sock.connect((args.board, 9999))
        for seq in range(args.count):
            length = sizes[seq % len(sizes)]
            payload = struct.pack("!I", seq) + bytes((seq + i) & 255 for i in range(length - 4))
            sock.send(payload)
            try:
                reply = sock.recv(2048)
            except socket.timeout:
                print("[echo] missing response at packet %d (%d bytes)" % (seq, length))
                return False
            if reply != payload:
                print("[echo] incorrect response at packet %d (%d bytes)" % (seq, length))
                return False
    print("[echo] %d mixed-size UDP payloads verified" % args.count)
    return True


def main():
    ap = argparse.ArgumentParser(description="ZCU106 1 Gb/s Ethernet demo throughput test")
    ap.add_argument("--board", default=BOARD_IP)
    ap.add_argument("--nic", default=None,
                    help="host interface facing the board, for NIC counters")
    ap.add_argument("--tests", default="rx,tx,duplex")
    ap.add_argument("--count", type=int, default=1_000_000,
                    help="frames per direction for rx / tx / duplex (default 1,000,000)")
    ap.add_argument("--tx-mbps", type=float, default=0.0,
                    help="pace host -> FPGA payload rate (0 = as fast as possible)")
    ap.add_argument("--listen-port", type=int, default=LISTEN_PORT)
    ap.add_argument("--idle-timeout", type=float, default=1.0)
    ap.add_argument("--strict", action="store_true",
                    help="require intact endpoint sequences, zero NIC errors/drops and >= 99%% wire rate")
    ap.add_argument("--min-duplex-seconds", type=float, default=0.0,
                    help="minimum overlap of transmit and receive during the duplex test")
    args = ap.parse_args()
    if not 0 < args.count < 2**31:
        ap.error("--count must be between 1 and 2147483647")
    durations = (args.min_duplex_seconds, args.idle_timeout, args.tx_mbps)
    if (any(not math.isfinite(value) or value < 0 for value in durations) or
        args.idle_timeout == 0):
        ap.error("invalid duration, timeout or TX rate")

    tests = [t.strip() for t in args.tests.split(",") if t.strip()]
    if args.strict and any(t in ("rx", "tx", "duplex") for t in tests) and not args.nic:
        ap.error("--strict throughput checks require --nic")
    print("Board %s, NIC %s, line rate at 1472 B: %.0f frames/s, %.1f Mb/s payload"
          % (args.board, args.nic or "(not read)", line_rate_fps(1472),
             mbps(line_rate_fps(1472) * 1472, 1.0)))
    query_stats(args.board, "G")              # reachable at all?
    results = {}
    for t in tests:
        if t == "rx":
            results[t] = test_rx(args, 1472, args.count)
        elif t == "sweep":
            test_sweep(args)
            continue
        elif t == "tx":
            results[t] = test_tx(args)
        elif t == "duplex":
            results[t] = test_duplex(args)
        elif t == "echo":
            results[t] = test_echo(args)
        else:
            ap.error("unknown test %r" % t)
        time.sleep(0.5)
    print()
    for t, ok in results.items():
        print("%-7s %s" % (t, "PASS" if ok else "FAIL"))
    return 0 if all(results.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
