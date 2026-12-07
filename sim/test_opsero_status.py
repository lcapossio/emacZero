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


if __name__ == "__main__":
    unittest.main()
