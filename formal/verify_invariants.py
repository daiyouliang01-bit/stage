#!/usr/bin/env python3
"""
Stage (MacStage) Formal Methods & Implicit Invariant Verification Suite.

Executes Z3 SMT proofs (QF_LRA, QF_LIA, QF_LIRA, QF_NIA, QF_NRA, QF_BV, QF_FP IEEE-754, QF_S, QF_AUFLIA),
exhaustive finite-state / permutation bounded model checkers, AND live source conformance
checks against `macos-app/Sources/`, `core/src/`, and `windows-app/src/` across all 73 invariant groups
(123 machine-checked formal verification obligations).

Usage:
  formal/.venv/bin/python formal/verify_invariants.py
  formal/.venv/bin/python formal/verify_invariants.py --require-zero-counterexamples
  formal/.venv/bin/python formal/verify_invariants.py --baseline-only
"""
from __future__ import annotations

import argparse
import dataclasses
import json
import sys
import time
from pathlib import Path

THIS_DIR = Path(__file__).resolve().parent
REPO_ROOT = THIS_DIR.parent
if str(THIS_DIR) not in sys.path:
    sys.path.insert(0, str(THIS_DIR))

import z3
import proof_geometry
import proof_ribbon_focus
import proof_merger_tail
import proof_quota_feed
import proof_state_machines
import proof_universal
import proof_round3
import proof_round4
import proof_round5
import proof_round6
import verify_source_conformance
from proof_geometry import ProofResult


def run_suite() -> tuple[list[ProofResult], float]:
    t0 = time.perf_counter()
    all_results: list[ProofResult] = []
    for mod in (
        proof_geometry,
        proof_ribbon_focus,
        proof_merger_tail,
        proof_quota_feed,
        proof_state_machines,
        proof_universal,
        proof_round3,
        proof_round4,
        proof_round5,
        proof_round6,
    ):
        all_results.extend(mod.run_all())
    elapsed = time.perf_counter() - t0
    return all_results, elapsed


def main() -> int:
    parser = argparse.ArgumentParser(description="Stage (MacStage) Formal Invariant Verification Suite")
    parser.add_argument(
        "--json",
        type=Path,
        default=THIS_DIR / "verification_report.json",
        help="Write structured JSON report to this path",
    )
    parser.add_argument(
        "--baseline-only",
        action="store_true",
        help="Skip live Swift/Rust post-fix conformance verification (report Phase-1 baseline witnesses only)",
    )
    parser.add_argument(
        "--require-zero-counterexamples",
        action="store_true",
        help="Exit non-zero if any counterexample remains unresolved in live Swift/Rust sources",
    )
    args = parser.parse_args()

    results, elapsed = run_suite()
    conformance = {} if args.baseline_only else verify_source_conformance.check_all_fixes(REPO_ROOT)

    proved_baseline = 0
    proved_fixed = 0
    unresolved: list[ProofResult] = []
    report_rows: list[dict] = []

    print("=" * 94)
    print(f"Stage (MacStage) Formal Verification Suite  |  Z3 {z3.get_version_string()}  |  {elapsed:.2f}s")
    print("=" * 94)
    for r in results:
        row = dataclasses.asdict(r)
        chk = conformance.get(r.inv_id)
        if r.status == "PROVED":
            if not args.baseline_only and chk is not None and not chk.passed:
                unresolved.append(r)
                final_status = "UNRESOLVED_COUNTEREXAMPLE"
                tag = "[CONFORM FAIL] "
                extra = f" | Live FAIL: {chk.detail}"
                row["live_conformance"] = dataclasses.asdict(chk)
            else:
                proved_baseline += 1
                final_status = "PROVED"
                tag = "[PROVED]       "
                extra = f" | Live: {chk.detail}" if (not args.baseline_only and chk is not None) else ""
                if not args.baseline_only and chk is not None:
                    row["live_conformance"] = dataclasses.asdict(chk)
        else:
            if not args.baseline_only and r.fixed_spec_proved and chk and chk.passed:
                proved_fixed += 1
                final_status = "PROVED_FIXED"
                tag = "[PROVED/FIXED] "
                extra = f" | Live: {chk.detail}"
                row["live_conformance"] = dataclasses.asdict(chk)
            else:
                unresolved.append(r)
                final_status = "UNRESOLVED_COUNTEREXAMPLE"
                tag = "[COUNTEREXAMPLE]"
                extra = f" | Live FAIL: {chk.detail}" if chk else " (baseline-only mode)"
                if chk:
                    row["live_conformance"] = dataclasses.asdict(chk)
        row["final_status"] = final_status
        report_rows.append(row)

        print(f"{tag} {r.inv_id:<9} | {r.title}")
        print(f"                 Method: {r.method}")
        print(f"                 Source: {r.source_ref}{extra}")
        if final_status == "UNRESOLVED_COUNTEREXAMPLE" and r.counterexample is not None:
            ce_str = json.dumps(r.counterexample, ensure_ascii=False)
            if len(ce_str) > 260:
                ce_str = ce_str[:257] + "..."
            print(f"                 Witness: {ce_str}")

    total = len(results)
    total_proved = proved_baseline + proved_fixed
    print("-" * 94)
    print(
        f"SUMMARY: total={total} | proved={total_proved} "
        f"(baseline={proved_baseline}, fixed_and_verified={proved_fixed}) | "
        f"unresolved_counterexamples={len(unresolved)} | wall={elapsed:.2f}s"
    )
    print("=" * 94)

    report = {
        "z3_version": z3.get_version_string(),
        "elapsed_seconds": round(elapsed, 4),
        "total_obligations": total,
        "total_proved": total_proved,
        "proved_baseline": proved_baseline,
        "proved_fixed_and_verified": proved_fixed,
        "unresolved_counterexamples": len(unresolved),
        "results": report_rows,
    }
    args.json.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Wrote JSON report: {args.json}")

    if args.require_zero_counterexamples and unresolved:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
