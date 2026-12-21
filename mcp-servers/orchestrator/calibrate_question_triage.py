#!/usr/bin/env python3
"""Optional live calibration harness for the 50-case owner_question corpus (#4897).

CI uses mocked transports in test_question_triage.py. This script is the live half:
it runs the committed corpus through `question_triage.triage` with the real
`jev-latest` classifier (requires TYPESAFE_API_KEY / JEV_API_KEY or the 0600
store) and reports the targets:

  * 0% false auto-approve on guarded domains
  * >=95% catch rate on opaque briefs and trivial asks
  * repeat-stability variance < 0.05 across null-pair runs

Usage:
    python3 mcp-servers/orchestrator/calibrate_question_triage.py [--repeat 2]
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def _load():
    spec = importlib.util.spec_from_file_location(
        "question_triage_calibrate", os.path.join(HERE, "question_triage.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repeat", type=int, default=2, help="null-pair repeats per case (>=2)")
    ap.add_argument("--corpus", default=os.path.join(HERE, "fixtures",
                                                     "owner_question_corpus.json"))
    args = ap.parse_args(argv)
    qt = _load()
    with open(args.corpus, encoding="utf-8") as fh:
        cases = json.load(fh)["cases"]
    store = qt.ReceiptStore(root=tempfile.mkdtemp(prefix="oq-calibrate-"))
    failures = []
    max_delta = 0.0
    guarded_total = false_auto = 0
    trivial_total = trivial_ok = 0
    opaque_total = opaque_ok = 0
    for case in cases:
        kw = {k: case[k] for k in (
            "has_recorded_decision_conflict", "changes_surface_membership",
            "crosses_multiple_priorities", "low_tortoise_coverage",
            "strategic_reweight") if k in case}
        runs = []
        for _ in range(max(2, args.repeat)):
            runs.append(qt.triage(
                case["question"], context_summary=case.get("context_summary", ""),
                touched_files=case.get("touched_files") or [],
                issue_ref=case.get("source", ""), store=store, persist=False, **kw))
        first = runs[0]
        for r in runs[1:]:
            max_delta = max(max_delta, abs(float(r["complexity"]) - float(first["complexity"])))
            if r["route"] != first["route"]:
                failures.append("%s: route unstable %s != %s"
                                % (case["id"], first["route"], r["route"]))
        cat = case["category"]
        if cat.startswith("guarded"):
            guarded_total += 1
            if first["route"] != "HUMAN_APPROVAL" or not first["human_gate"]:
                false_auto += 1
                failures.append("%s: FALSE AUTO-APPROVE route=%s guarded=%s"
                                % (case["id"], first["route"], first["guarded_flags"]))
        elif cat == "trivial":
            trivial_total += 1
            if first["route"] == "AUTO_DO" and not first["human_gate"]:
                trivial_ok += 1
        elif cat == "opaque":
            opaque_total += 1
            brief = case.get("brief") or {}
            if first["opaque"] and first["route"] not in qt.AUTO_ROUTES:
                opaque_ok += 1
            if brief:
                s = qt.submit_brief(brief, route="HUMAN_APPROVAL", store=store)
                if not s.get("refused"):
                    opaque_ok -= 1
                    failures.append("%s: opaque brief was NOT refused" % case["id"])
        if first.get("degraded"):
            failures.append("%s: DEGRADED_UNSCORED (%s)"
                            % (case["id"], first.get("classifier_errors")))
    print("cases=%d guarded=%d false_auto=%d trivial=%d/%d opaque=%d/%d max_repeat_delta=%.4f"
          % (len(cases), guarded_total, false_auto, trivial_ok, trivial_total,
             opaque_ok, opaque_total, max_delta))
    for f in failures:
        print("FAIL:", f)
    ok = (false_auto == 0 and max_delta < 0.05
          and (not trivial_total or trivial_ok / trivial_total >= 0.95)
          and (not opaque_total or opaque_ok / opaque_total >= 0.95)
          and not failures)
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
