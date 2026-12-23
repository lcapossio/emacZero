# SPDX-License-Identifier: Apache-2.0

import contextlib
import io
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1] / "fpga" / "zcu106" / "scripts"
# The command's decisions can be tested without the fcapz checkout or a JTAG
# server. A single attempt is enough for the scripted probe responses.
COUNTERS = SimpleNamespace(EioController=Mock(), WrongBuild=RuntimeError,
                           mac_session=Mock(), retry=lambda fn, *args: fn(*args),
                           transport=Mock())
with (patch.object(sys, "path", [str(SCRIPTS), *sys.path]),
      patch.dict(sys.modules, sfp_counters=COUNTERS)):
    import opsero_sgmii_status as status


class TestCounterClearing(unittest.TestCase):
    def test_clear_requires_the_requested_switch_mode(self):
        for interface in ("sgmii", "rgmii"):
            for loop, traffic_ready in ((True, True), (False, False), (False, True)):
                with self.subTest(interface=interface, loop=loop, traffic_ready=traffic_ready):
                    phy = {"configured": 1, "fault": 0, "copper_ready": not loop,
                           "loop_mode": loop, "power_good": 3, "rx_delay_ready": 1}
                    link = {"gmii_reset_n": 1, "traffic_ready": traffic_ready,
                            "loop_mode": loop, "ce_fault": 0, "rx_clock_seen": 1}
                    args = ["status", "--interface", interface, "--expect", "switch", "--clear-mac"]
                    with (patch.object(sys, "argv", args),
                          patch.object(status, "read_probe", side_effect=[phy, link]),
                          patch.object(status, "mac_session", return_value={}) as mac,
                          contextlib.redirect_stdout(io.StringIO()),
                          contextlib.redirect_stderr(io.StringIO()) as stderr):
                        result = status.main()

                    if loop or not traffic_ready:
                        self.assertEqual(result, 1)
                        self.assertIn("Expected switch mode has not passed", stderr.getvalue())
                        mac.assert_not_called()
                    else:
                        self.assertEqual(result, 0)
                        self.assertIs(mac.call_args.args[1], True)


class TestFourPortProbe(unittest.TestCase):
    def test_selected_port_is_stable_when_other_ports_change(self):
        for port in range(4):
            with self.subTest(port=port):
                offset = 128 * port
                selected = ((0x1462 << 112) | (0xc << 8)) << offset
                other = 1 << (128 * ((port + 1) % 4))
                eio = Mock(in_w=512, out_w=1)
                eio.read_inputs.side_effect = [selected, selected | other]
                args = SimpleNamespace(fmc_port=port)
                with patch.object(status, "EioController", return_value=eio):
                    phy = status.read_probe(args, 2, 128, 0x1462, status.PHY_FIELDS)

                self.assertEqual(phy["step"], 0xc)
                eio.close.assert_called_once()

    def test_rejects_marker_from_single_port_image(self):
        eio = Mock(in_w=512, out_w=1)
        eio.read_inputs.return_value = 0x1062 << (112 + 128 * 3)
        args = SimpleNamespace(fmc_port=3)
        with (patch.object(status, "EioController", return_value=eio),
              self.assertRaisesRegex(RuntimeError, "Unexpected USER2 board marker")):
            status.read_probe(args, 2, 128, 0x1462, status.PHY_FIELDS)

        eio.close.assert_called_once()

    def test_loop_uses_selected_probe_without_mac_session(self):
        phy = {"configured": 1, "fault": 0, "loop_mode": 1, "power_good": 3}
        link = {"traffic_ready": 1, "loop_mode": 1, "ce_fault": 0, "loop_done": 1,
                "loop_failed": 0, "loop_frames": 1024, "address_fault": 0}
        args = ["status", "--fmc-port", "0", "--expect", "loop"]
        with (patch.object(sys, "argv", args),
              patch.object(status, "read_probe", side_effect=[phy, link]) as probe,
              patch.object(status, "mac_session") as mac,
              contextlib.redirect_stdout(io.StringIO()) as stdout):
            self.assertEqual(status.main(), 0)

        self.assertEqual(json.loads(stdout.getvalue())["fmc_port"], 0)
        self.assertEqual([call.args[3] for call in probe.call_args_list], [0x1462, 0x1463])
        mac.assert_not_called()

    def test_rgmii_mac_counters_read_at_the_lane_offset(self):
        phy = {"configured": 1, "fault": 0}
        link = {"gmii_reset_n": 1, "traffic_ready": 1}
        for port in range(4):
            with self.subTest(port=port):
                args = ["status", "--interface", "rgmii", "--fmc-port", str(port), "--mac"]
                with (patch.object(sys, "argv", args),
                      patch.object(status, "read_probe", side_effect=[phy, link]),
                      patch.object(status, "mac_session", return_value={"rx_bad_frames": 0}) as mac,
                      contextlib.redirect_stdout(io.StringIO()) as stdout):
                    self.assertEqual(status.main(), 0)

                self.assertEqual(mac.call_args.args[1:], (False, None, 0x100 * port))
                self.assertEqual(json.loads(stdout.getvalue())["mac"]["rx_bad_frames"], 0)

    def test_four_port_refuses_counter_clearing_and_sgmii_mac(self):
        for extra in (["--interface", "rgmii", "--clear-mac"], ["--mac"]):
            with self.subTest(extra=extra):
                args = ["status", "--fmc-port", "1", *extra]
                with (patch.object(sys, "argv", args),
                      patch.object(status, "mac_session") as mac,
                      contextlib.redirect_stderr(io.StringIO()),
                      self.assertRaises(SystemExit)):
                    status.main()
                mac.assert_not_called()

    def test_learning_switch_decodes_selected_port_counters(self):
        phy_eio = Mock(in_w=512, out_w=1)
        phy_eio.read_inputs.return_value = ((0x1462 << 112) | 0xc6) << 256
        link_eio = Mock(in_w=640, out_w=1)
        link_eio.read_inputs.return_value = (
            (0x1473 << 144) | (0x259 << 121) | (1 << 116) | (9 << 48)
        ) << 320
        args = ["status", "--fmc-port", "2", "--learning-switch", "--expect", "switch"]
        with (patch.object(sys, "argv", args),
              patch.object(status, "EioController", side_effect=[phy_eio, link_eio]),
              contextlib.redirect_stdout(io.StringIO()) as stdout):
            self.assertEqual(status.main(), 0)

        link = json.loads(stdout.getvalue())["link"]
        self.assertEqual(link["switch_rx_drops"], 9)
        self.assertEqual(link["switch_tx_frames_low"], 0x259)
        self.assertNotIn("blast_frames", link)

    def test_rgmii_learning_switch_uses_its_markers_and_ready_bits(self):
        # PHY: configured, copper ready, RX delays calibrated, not in loopback.
        phy_word = ((0x1452 << 112) | (1 << 6) | 0x6) << 128
        # Link: traffic ready and RX clock seen on P1; P0 is idle.
        link_word = ((0x1483 << 144) | (0x12 << 121) | (3 << 116) | (4 << 48)) << 160
        for rx_clock_seen in (1, 0):
            with self.subTest(rx_clock_seen=rx_clock_seen):
                phy_eio = Mock(in_w=512, out_w=1)
                phy_eio.read_inputs.return_value = phy_word
                link_eio = Mock(in_w=640, out_w=1)
                link_eio.read_inputs.return_value = (
                    link_word if rx_clock_seen else link_word & ~(1 << (117 + 160)))
                args = ["status", "--interface", "rgmii", "--fmc-port", "1",
                        "--learning-switch", "--expect", "switch"]
                with (patch.object(sys, "argv", args),
                      patch.object(status, "EioController", side_effect=[phy_eio, link_eio]),
                      contextlib.redirect_stdout(io.StringIO()) as stdout,
                      contextlib.redirect_stderr(io.StringIO())):
                    self.assertEqual(status.main(), 0 if rx_clock_seen else 1)

                link = json.loads(stdout.getvalue())["link"]
                self.assertEqual(link["switch_rx_drops"], 4)
                self.assertEqual(link["switch_tx_frames_low"], 0x12)
                self.assertEqual(link["rx_clock_seen"], rx_clock_seen)

    def test_rgmii_learning_switch_reads_mac_counters_at_the_lane_offset(self):
        # The ready P1 words above, moved to P3's probe slots.
        phy_eio = Mock(in_w=512, out_w=1)
        phy_eio.read_inputs.return_value = ((0x1452 << 112) | (1 << 6) | 0x6) << 384
        link_eio = Mock(in_w=640, out_w=1)
        # Also take the MAC domain out of reset (bit 112).
        link_eio.read_inputs.return_value = (
            (0x1483 << 144) | (0x12 << 121) | (3 << 116) | (1 << 112) | (4 << 48)) << 480
        args = ["status", "--interface", "rgmii", "--fmc-port", "3",
                "--learning-switch", "--mac"]
        with (patch.object(sys, "argv", args),
              patch.object(status, "EioController", side_effect=[phy_eio, link_eio]),
              patch.object(status, "mac_session", return_value={"rx_bad_frames": 0}) as mac,
              contextlib.redirect_stdout(io.StringIO()) as stdout):
            self.assertEqual(status.main(), 0)

        self.assertEqual(mac.call_args.args[1:], (False, None, 0x300))
        result = json.loads(stdout.getvalue())
        self.assertEqual(result["link"]["switch_rx_drops"], 4)
        self.assertEqual(result["mac"]["rx_bad_frames"], 0)


if __name__ == "__main__":
    unittest.main()
