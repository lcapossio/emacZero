# SPDX-License-Identifier: Apache-2.0

import socket
import struct
import threading
import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest.mock import patch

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


if __name__ == "__main__":
    unittest.main()
