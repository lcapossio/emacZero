# SPDX-License-Identifier: Apache-2.0

import contextlib
import io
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


if __name__ == "__main__":
    unittest.main()
