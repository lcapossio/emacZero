#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Prove the default one-entry metadata FIFO with strict L2 and its base case."""

import sys
import tempfile
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent


def main() -> int:
    sys.path.insert(0, str(Path(sys.argv[1]).resolve()))
    import formal_equiv
    import parity

    prepass = formal_equiv._prepass_renames

    def align(own, peer):
        if own is None or peer is None:
            raise RuntimeError("could not inspect both synthesized designs")
        renames = prepass(own, peer)
        for name, other in (("meta_mem", "meta_mem[0]"), ("meta_mem[0]", "meta_mem")):
            if name in own[0] and name not in own[1] and other in peer[0] and other not in peer[1]:
                target = "meta_entry"
                if target in own[0] or target in peer[0] or any(old == name for old, _ in renames):
                    raise RuntimeError("cannot align the singleton metadata register")
                print(f"Pairing singleton metadata register {name} as {target}", flush=True)
                return renames + [(name, target)]
        raise RuntimeError("missing scalar/array-entry metadata registers")

    # GHDL produces a scalar vector. Yosys maps the Verilog array to entry 0.
    # Match those wires by name while keeping all proof and base-case checks.
    formal_equiv._prepass_renames = align
    manifest = yaml.safe_load((HERE / "parity.yml").read_text(encoding="utf-8"))
    manifest["formal"]["modules"][0]["param_sets"] = [{"BUF_ADDR_WIDTH": 3}]
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=HERE, prefix=".formal_single_entry_", suffix=".yaml", delete=False
    ) as source:
        yaml.safe_dump(manifest, source)
    path = Path(source.name)
    try:
        sys.argv[1:] = [str(path), "--only", "L2", "--strict"]
        return parity.main()
    finally:
        path.unlink()


if __name__ == "__main__":
    sys.exit(main())
