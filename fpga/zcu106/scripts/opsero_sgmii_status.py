#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Read Opsero FMC PHY and MAC link status over fcapz JTAG."""

import argparse
import json
import sys

from sfp_counters import EioController, WrongBuild, mac_session, retry, transport


PHY_FIELDS = (
    ("copper_ready", 1, 1), ("configured", 2, 1), ("fault", 3, 1),
    ("loop_mode", 4, 1), ("phy_reset_n", 5, 1), ("power_good", 6, 2),
    ("step", 8, 4), ("id1", 32, 16), ("id2", 48, 16),
    ("bmsr", 64, 16), ("physts", 80, 16), ("last_mdio_read", 96, 16),
)
LINK_FIELDS = (
    ("pcs_status", 0, 16), ("rx_error_cycles", 16, 32),
    ("blast_frames", 48, 32), ("loop_frames", 80, 32),
    ("gmii_reset_n", 112, 1), ("loop_mode", 113, 1), ("pcs_clk_en", 114, 1),
    ("pcs_isolate", 115, 1), ("traffic_ready", 116, 1), ("ce_fault", 117, 1),
    ("loop_done", 118, 1), ("loop_failed", 119, 1),
)
RGMII_PHY_FIELDS = tuple(field for field in PHY_FIELDS if field[0] not in ("power_good", "step"))
RGMII_PHY_FIELDS += (("rx_delay_ready", 6, 1), ("step", 8, 5))
RGMII_LINK_FIELDS = (
    ("blast_frames", 48, 32), ("loop_frames", 80, 32),
    ("gmii_reset_n", 112, 1), ("loop_mode", 113, 1), ("traffic_ready", 116, 1),
    ("rx_clock_seen", 117, 1), ("loop_done", 118, 1), ("loop_failed", 119, 1),
)


def read_probe(args, chain, width, marker, fields, mask=-1):
    eio = EioController(transport(args), chain=chain)
    port = args.fmc_port
    try:
        eio.connect()
        expected_width = width if port is None else width * 4
        if (eio.in_w, eio.out_w) != (expected_width, 1):
            raise WrongBuild(f"Unexpected USER{chain} probe width")
        previous = None
        for _ in range(12):
            raw = eio.read_inputs()
            if port is not None:
                raw = (raw >> (width * port)) & ((1 << width) - 1)
            if raw >> (width - 16) != marker:
                raise WrongBuild(f"Unexpected USER{chain} board marker")
            stable = raw & mask
            if stable == previous:
                return {name: (raw >> bit) & ((1 << count) - 1) for name, bit, count in fields}
            previous = stable
        raise RuntimeError(f"USER{chain} probe changed on every read; stop traffic before polling")
    finally:
        eio.close()


def expected_link_ready(phy, link, sgmii, mode):
    ready = phy["configured"] and not phy["fault"] and link["traffic_ready"]
    if sgmii:
        ready = (ready and phy["power_good"] == 3 and
                 not link["ce_fault"] and not link.get("address_fault", 0))
    else:
        ready = (ready and phy["rx_delay_ready"] and link["rx_clock_seen"] and
                 not link.get("address_fault", 0))
    if mode == "loop":
        return (ready and phy["loop_mode"] and link["loop_mode"] and link["loop_done"] and
                not link["loop_failed"] and link["loop_frames"] == 1024 and
                not link.get("rx_error_cycles", 0))
    return ready and not phy["loop_mode"] and not link["loop_mode"] and phy["copper_ready"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=3121)
    parser.add_argument("--tap", default="xczu7.tap")
    parser.add_argument("--interface", choices=("sgmii", "rgmii"), default="sgmii")
    parser.add_argument("--fmc-port", type=int, choices=range(4),
                        help="select a lane in the four-port SGMII or RGMII image")
    parser.add_argument("--learning-switch", action="store_true",
                        help="decode the learning-switch image's per-port counters")
    parser.add_argument("--phy-only", action="store_true", help="read USER2 without touching the MAC")
    parser.add_argument("--mac", action="store_true", help="include the emacZero counters")
    parser.add_argument("--clear-mac", action="store_true", help="clear MAC counters before reading them")
    parser.add_argument("--expect", choices=("loop", "switch"), help="fail unless the specified mode is ready")
    args = parser.parse_args()

    four_port = args.fmc_port is not None
    if args.learning_switch and not four_port:
        parser.error("--learning-switch requires --fmc-port")
    if four_port and args.clear_mac:
        parser.error("The four-port image reads MAC counters only; compare two readings")
    if four_port and args.mac and args.interface != "rgmii":
        parser.error("Use the lane's UDP statistics for the four-port SGMII image")
    if args.phy_only and (args.mac or args.clear_mac or args.expect):
        parser.error("--phy-only cannot be combined with a MAC request or --expect")
    if args.expect == "loop" and args.clear_mac:
        parser.error("Omit --clear-mac when using --expect loop to preserve the original MAC counters")

    ready = True
    try:
        # The polling step and most recent MDIO result can change even on
        # an idle link. Require the rest of the status to agree twice.
        sgmii = args.interface == "sgmii"
        phy_mask = ~((0xffff << 96) | ((0xf if sgmii else 0x1f) << 8))
        if four_port:
            phy_marker = 0x1462 if sgmii else 0x1452
        else:
            phy_marker = 0x1062 if sgmii else 0x1052
        phy = retry(read_probe, args, 2, 128, phy_marker,
                    PHY_FIELDS if sgmii else RGMII_PHY_FIELDS, phy_mask)
        status = {"phy": phy}
        if four_port:
            status["fmc_port"] = args.fmc_port
        if not args.phy_only:
            # RUDI fields can change every clock even when the link is idle.
            if four_port:
                link_marker = 0x1463 if sgmii else 0x1453
            else:
                link_marker = 0x1063 if sgmii else 0x1053
            link_fields = LINK_FIELDS if sgmii else RGMII_LINK_FIELDS
            if four_port:
                link_fields += (("address_fault", 120, 1),)
            if args.learning_switch:
                link_marker = 0x1473 if sgmii else 0x1483
                link_fields = tuple(field for field in link_fields if field[0] != "blast_frames")
                link_fields += (("switch_rx_drops", 48, 32), ("switch_tx_frames_low", 121, 23))
            link = retry(read_probe, args, 3, 160, link_marker, link_fields,
                         ~0x007c if sgmii else -1)
            status["link"] = link
            if args.expect:
                ready = expected_link_ready(phy, link, sgmii, args.expect)
            wants_mac = args.mac or (not four_port and (args.clear_mac or args.expect == "loop"))
            if wants_mac and (not args.clear_mac or ready):
                if not link["gmii_reset_n"]:
                    raise RuntimeError("The MAC domain is held in reset. Use --phy-only.")
                # The four-port RGMII image maps lane N's CSRs at 0x100 * N.
                base = 0x100 * args.fmc_port if four_port else 0
                status["mac"] = retry(mac_session, args, args.clear_mac, None, base)
    except (WrongBuild, RuntimeError, OSError) as error:
        print(str(error), file=sys.stderr)
        return 1

    print(json.dumps(status, indent=2))
    if args.expect == "loop" and not four_port:
        ready = ready and not status["mac"]["rx_bad_frames"]
    if not ready:
        print(f"Expected {args.expect} mode has not passed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
