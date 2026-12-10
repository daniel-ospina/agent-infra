"""Coarse-grained behavioral tests for PR drain harness fixes (G1, G2, G5, G6)."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_objective_review_first_and_review_gated(monkeypatch):
    sys.path.insert(0, str(ROOT / "scripts"))
    import objective

    pr = {
        "number": 15800,
        "headRefOid": "a" * 40,
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "BLOCKED",
        "body": "",
    }
    cr_running = [{"name": "test (a)", "status": "IN_PROGRESS", "conclusion": ""}]
    cr_surface_red = [{"name": "surface-guard", "status": "COMPLETED", "conclusion": "FAILURE"}]

    monkeypatch.delenv("PR_REVIEW_FIRST", raising=False)
    monkeypatch.delenv("PR_REVIEW_GATED_MERGE", raising=False)
    assert objective.classify_pr(pr, cr_running, att_clean=False) == "running"

    monkeypatch.setenv("PR_REVIEW_FIRST", "1")
    assert objective.classify_pr(pr, cr_running, att_clean=False) == "record-review"

    monkeypatch.setenv("PR_REVIEW_GATED_MERGE", "1")
    assert objective.classify_pr(pr, cr_running, att_clean=True) == "call-rail"
    assert objective.classify_pr(pr, cr_surface_red, att_clean=True) != "call-rail"

    dirty_pr = {**pr, "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"}
    assert objective.classify_pr(dirty_pr, cr_running, att_clean=True) == "resolve-conflict"


def test_batch_land_review_gated_plan_and_fail_closed():
    sys.path.insert(0, str(ROOT / "scripts" / "landing"))
    bl = _load_module("batch_land", ROOT / "scripts" / "landing" / "batch-land.py")

    rows = [
        {"pr": "10", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"]},
        {"pr": "11", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY", "failed": []},
        {"pr": "12", "head": "c" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["surface-guard"]},
        {"pr": "13", "head": "d" * 40, "verdict": "BLOCKED(merge-conflict)", "binding": "AT", "failed": []},
        {"pr": "14", "head": "e" * 40, "verdict": "BLOCKED(draft)", "binding": "AT", "failed": []},
        {"pr": "15", "head": "f" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "NEEDS-REVIEW", "failed": ["test (a)"]},
    ]
    land_strict, ref_strict, _, _ = bl.plan_rows(rows, {}, review_gated=False)
    assert land_strict == []
    assert len(ref_strict) == 6

    land_rg, ref_rg, _, _ = bl.plan_rows(rows, {}, review_gated=True)
    assert [r["pr"] for r in land_rg] == ["10", "11"]
    assert [p for p, _ in ref_rg] == ["12", "13", "14", "15"]


def test_worker_terminal_parses_cmux_uuid_output():
    script = ROOT / "scripts" / "orchestrator-harness" / "worker-terminal.sh"
    out = "OK resource=local/terminal/D813CBFF-B3BB-4DB2-9A0F-8A445822F263 terminal=D813CBFF-B3BB-4DB2-9A0F-8A445822F263"
    # Verify our shipped parsing block extracts the UUID cleanly.
    cmd = (
        f'out="{out}"; '
        'id="$(printf "%s\\n" "$out" | grep -oE "term_[A-Za-z0-9]+|surface:[0-9]+" | head -1)"; '
        '[ -z "$id" ] && id="$(printf "%s\\n" "$out" | sed -nE "s/.*(^|[[:space:]])terminal=([A-Za-z0-9_-]+).*/\\2/p" | head -1)"; '
        'printf "%s" "$id"'
    )
    res = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, check=True)
    assert res.stdout == "D813CBFF-B3BB-4DB2-9A0F-8A445822F263"
    assert "terminal=([A-Za-z0-9_-]+)" in script.read_text(encoding="utf-8")


def test_spawn_gate_exempts_stallfix_and_claims_warns_cmux():
    sg = (ROOT / "scripts" / "orchestrator-harness" / "spawn-gate.sh").read_text(encoding="utf-8")
    assert "stallfix-*)" in sg
    claims = (ROOT / "scripts" / "orchestrator-harness" / "claims.sh").read_text(encoding="utf-8")
    assert 'generic hostname "cmux"' in claims
