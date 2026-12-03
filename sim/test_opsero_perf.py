# SPDX-License-Identifier: Apache-2.0

import socket
import struct
import threading
import unittest
from contextlib import redirect_stdout
from io import StringIO
from types import SimpleNamespace
from unittest.mock import Mock, patch

from fpga.zcu106.scripts import sfp_perf_test as perf


class TestPeerSelection(unittest.TestCase):
    def test_stats_ignores_other_udp_peer(self):
        def reply(packets, final):
            fields = struct.pack("!8I2H", packets, 0, 0, 0, 0, 0, final, 0, 0, 0)
            return b"IPS0" + fields + b"DONE"

        with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as board,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as unrelated):
            board.bind(("127.0.0.1", 0))
            board.settimeout(1)

            def respond():
                request, host = board.recvfrom(16)
                if request == b"G":
                    unrelated.sendto(reply(99, 0), host)
                    board.sendto(reply(1, 2), host)

            thread = threading.Thread(target=respond)
            thread.start()
            try:
                with patch.object(perf, "STATS_PORT", board.getsockname()[1]):
                    stats = perf.query_stats("127.0.0.1", "G", timeout=1, tries=1)
            finally:
                thread.join()
            self.assertEqual(stats["packets"], 1)
            self.assertEqual(stats["final_packets"], 2)

    def test_strict_burst_ignores_other_udp_peer(self):
        with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as board,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as unrelated):
            board.bind(("127.0.0.1", 0))
            board.settimeout(1)
            with patch.object(perf, "TRIGGER_PORT", board.getsockname()[1]):
                receiver = perf.BlastReceiver("127.0.0.1", 0, 2, 18, 0.05, strict=True)
            self.addCleanup(receiver.sock.close)
            receiver.trigger()
            _, host = board.recvfrom(32)
            unrelated.sendto(struct.pack("!I14x", 13), host)
            for seq in range(2):
                board.sendto(struct.pack("!I14x", seq), host)
            unrelated.sendto(struct.pack("!I14x", 2), host)

            receiver.run()
            self.assertEqual(receiver.result["received"], 2)
            self.assertEqual(receiver.result["seq_gaps"], 0)
            self.assertFalse(receiver.result["extra_packet"])
            self.assertIsNone(receiver.result["recv_error"])

    def test_strict_tx_rejects_an_unexpected_final_packet(self):
        count, payload = 100, 1472
        sent = {"sent": count, "secs": count / perf.line_rate_fps(payload), "errors": 0}
        nic = {"tx_pkts": count, "tx_err": 0, "tx_drop": 0}
        stats = {"packets": count, "bytes": count * payload, "first_seq": 0,
                 "last_seq": count - 1, "seq_gaps": 0, "out_of_order": 0, "final_packets": 0}

        with redirect_stdout(StringIO()):
            self.assertTrue(perf.report_tx("tx", payload, sent, stats, nic, strict=True))
            stats["final_packets"] = 1
            self.assertFalse(perf.report_tx("tx", payload, sent, stats, nic, strict=True))


class TestStrictTiming(unittest.TestCase):
    def test_dequeueing_a_slow_burst_quickly_does_not_pass(self):
        count, payload = 100, 1472
        ideal = perf.line_rate_fps(payload)
        for step, queue_delay, expected in ((2000, 0, False), (1e6 / ideal, 0.2, False),
                                            (1e6 / ideal, 0, True)):
            with self.subTest(microseconds_per_frame=step, queue_delay=queue_delay):
                packets = iter(struct.pack("!III", seq, 17, round(seq * step)) for seq in range(count))

                def recv(buffer):
                    packet = next(packets, None)
                    if packet is None:
                        raise socket.timeout
                    buffer[:12] = packet
                    return payload

                peer = Mock()
                peer.recv_into.side_effect = recv
                times = iter(1.0 + queue_delay + seq * 8e-6 for seq in range(count))
                clock = SimpleNamespace(perf_counter=lambda: next(times))
                with (patch.object(perf.socket, "socket", return_value=peer),
                      patch.object(perf, "time", clock)):
                    receiver = perf.BlastReceiver("127.0.0.1", 0, count, payload, 1, strict=True)
                    receiver.trigger_started_at = 1.0 - perf.BLAST_MIN_START_DELAY
                    receiver.run()

                with redirect_stdout(StringIO()):
                    nic = {"rx_pkts": count, "rx_err": 0, "rx_drop": 0}
                    self.assertEqual(perf.report_rx("rx", count, payload, receiver.result, nic, True), expected)

    def test_duplex_overlap_excludes_time_in_the_receive_queue(self):
        args = SimpleNamespace(board="peer", nic="host", count=100, listen_port=5002,
                               idle_timeout=1.0, tx_mbps=0, strict=True, min_duplex_seconds=60.0)

        def fake_send(board, count, payload, rate, output, **kwargs):
            output.update({"first_received_by": 0.5, "last_submit": 65.0})

        for fpga_secs, expected in ((59.0, False), (62.0, True)):
            with self.subTest(fpga_secs=fpga_secs):
                receiver = Mock(result={"start": 1.0, "end": 65.0, "fpga_secs": fpga_secs},
                                trigger_started_at=0.0)
                with (patch.object(perf, "BlastReceiver", return_value=receiver),
                      patch.object(perf.threading, "Thread"), patch.object(perf, "nic_counters", return_value=None),
                      patch.object(perf, "query_stats"), patch.object(perf, "send_iperf", side_effect=fake_send),
                      patch.object(perf, "finish_strict_tx"), patch.object(perf, "report_rx", return_value=True),
                      patch.object(perf, "report_tx", return_value=True), redirect_stdout(StringIO())):
                    self.assertEqual(perf.test_duplex(args), expected)

    def test_late_tx_packets_are_checked_without_extending_timed_duration(self):
        sent = {"sent": 100, "start": 1.0}
        args = SimpleNamespace(board="peer", idle_timeout=0.1)
        complete = {"packets": 100, "final_packets": 0}
        tail = {"packets": 100, "final_packets": 1}
        with (patch.object(perf, "observe_sink", return_value=(complete, 1.5)),
              patch.object(perf.time, "sleep") as sleep,
              patch.object(perf, "query_stats", return_value=tail)):
            self.assertEqual(perf.finish_strict_tx(args, sent), tail)
        sleep.assert_called_once_with(0.1)
        self.assertEqual(sent["secs"], 0.5)


if __name__ == "__main__":
    unittest.main()
