#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Leonardo Capossio - bard0 design
"""Run every translateHDL parity manifest in sim/parity/ with --strict.

    python sim/parity/run_all.py --translatehdl <translateHDL checkout> [-j N] [module ...]

Each sim/parity/<module>/ directory runs its manifests one after another (they
share a GHDL work library there), then any prove_*.py in it: a proof that
drives translateHDL's L2 directly where a manifest cannot express it, called
with the translateHDL scripts directory. Up to N directories run in parallel.
GHDL and Yosys come from $GHDL / $YOSYS or PATH, as translateHDL looks them up.
Prints each module's log, then a summary, and exits 1 if any manifest did not
pass. Under GitHub Actions each module's log is a collapsible group.
"""

import argparse
import os
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
# docs/vhdl_port.md records the unclosed flattened proofs.
OPEN_L2 = {"eth_mac_sys_10g", "harness_h_eth_mac_sys_10g_loop"}
NON_SEC_LAYERS = "L0,L1,L2b,L3a,L3b,L4"


def modules() -> list[str]:
    # stubs/ and defines/ hold shared files, no manifests.
    return sorted(d.name for d in HERE.iterdir() if d.is_dir() and any(d.glob("*.yml")))


def run_module(name: str, parity: Path, ci: bool) -> tuple[str, list[tuple[str, int]], str, float]:
    """Every manifest and prove_*.py of one module: (name, [(file, rc)], log, seconds)."""
    start = time.monotonic()
    results, log = [], []
    layers = ["--only", NON_SEC_LAYERS] if ci and name in OPEN_L2 else []
    cmds = [(m.name, [sys.executable, str(parity), m.name, "--strict", *layers])
            for m in sorted((HERE / name).glob("*.yml"))]
    cmds += [(p.name, [sys.executable, str(p), str(parity.parent)])
             for p in sorted((HERE / name).glob("prove_*.py"))]
    for label, cmd in cmds:
        res = subprocess.run(cmd, cwd=HERE / name, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, check=False)
        results.append((label, res.returncode))
        log.append(f"===== {name}/{label} (exit {res.returncode})\n{res.stdout}")
    return name, results, "\n".join(log), time.monotonic() - start


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--translatehdl", default=os.environ.get("TRANSLATEHDL"),
                    help="translateHDL checkout (default: $TRANSLATEHDL)")
    ap.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1,
                    help="module directories run in parallel (default: CPU count)")
    ap.add_argument("--ci", action="store_true",
                    help="run all configured layers except the two documented open 10G L2 proofs")
    ap.add_argument("--shard", nargs=2, type=int, metavar=("INDEX", "COUNT"),
                    help="select one shard of the module list (one-based index)")
    ap.add_argument("module", nargs="*", help="modules to run (default: all)")
    args = ap.parse_args()

    if not args.translatehdl:
        ap.error("give --translatehdl or set $TRANSLATEHDL")
    # Resolved here: each manifest runs from its own directory.
    parity = (Path(args.translatehdl).resolve() / "skills" / "translate-hdl" / "scripts"
              / "parity.py")
    if not parity.is_file():
        ap.error(f"{parity} not found")
    names = args.module or modules()
    unknown = sorted(set(names) - set(modules()))
    if unknown:
        ap.error(f"no manifests for: {', '.join(unknown)}")
    if args.shard:
        index, count = args.shard
        if not 1 <= index <= count:
            ap.error("shard index must be between 1 and shard count")
        names = names[index - 1::count]
    if not names:
        ap.error("no modules selected")

    gha = os.environ.get("GITHUB_ACTIONS") == "true"
    done = []
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        tasks = (pool.submit(run_module, name, parity, args.ci) for name in names)
        for task in as_completed(tasks):
            name, results, log, secs = task.result()
            ok = all(rc == 0 for _, rc in results)
            label = f"{name} {'PASS' if ok else 'FAIL'}"
            if args.ci and name in OPEN_L2:
                label += " (L2 open)"
            print(f"::group::{label}" if gha else f"\n##### {label}", flush=True)
            print(log, flush=True)
            if gha:
                print("::endgroup::", flush=True)
            done.append((name, results, secs))

    print("\nSummary")
    failed = []
    for name, results, secs in sorted(done):
        bad = [m for m, rc in results if rc != 0]
        failed += [f"{name}/{m}" for m in bad]
        verdict = "PASS" if not bad else "FAIL " + ", ".join(bad)
        if args.ci and name in OPEN_L2:
            verdict += " (L2 open)"
        print(f"  {name:<32} {len(results)} proof(s)  {secs:6.0f} s  {verdict}")
    if failed:
        print(f"\n{len(failed)} proof(s) did not pass: {', '.join(failed)}")
        if gha:
            for f in failed:
                print(f"::error::parity {f} did not pass")
        return 1
    print(f"\nAll {sum(len(r) for _, r, _ in done)} manifest and script runs passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
