"""Coarse-grained behavioral tests for PR drain harness fixes (G1, G2, G5, G6)."""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import types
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
    cr_surface_red = [{"name": "ci / surface-guard", "status": "COMPLETED", "conclusion": "FAILURE"}]
    cr_surface_inflight = [{"name": "surface-guard", "status": "IN_PROGRESS", "conclusion": ""}]

    monkeypatch.delenv("PR_REVIEW_FIRST", raising=False)
    monkeypatch.delenv("PR_REVIEW_GATED_MERGE", raising=False)
    monkeypatch.delenv("PR_REVIEW_GATED_REPOS", raising=False)
    monkeypatch.delenv("PR_REVIEW_FIRST_REPOS", raising=False)
    assert objective.classify_pr(pr, cr_running, att_clean=False) == "running"

    monkeypatch.setenv("PR_REVIEW_FIRST", "1")
    assert objective.classify_pr(pr, cr_running, att_clean=False) == "record-review"

    monkeypatch.setenv("PR_REVIEW_GATED_MERGE", "1")
    assert objective.classify_pr(pr, cr_running, att_clean=True) == "call-rail"
    # Fail-closed when surface-guard is red or still in flight (including workflow-qualified name).
    assert objective.classify_pr(pr, cr_surface_red, att_clean=True) != "call-rail"
    assert objective.classify_pr(pr, cr_surface_inflight, att_clean=True) != "call-rail"

    dirty_pr = {**pr, "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"}
    assert objective.classify_pr(dirty_pr, cr_running, att_clean=True) == "resolve-conflict"

    # Per-repo scoping via PR_REVIEW_GATED_REPOS: only matches REPO.
    monkeypatch.delenv("PR_REVIEW_FIRST", raising=False)
    monkeypatch.delenv("PR_REVIEW_GATED_MERGE", raising=False)
    monkeypatch.setenv("PR_REVIEW_GATED_REPOS", "other/repo")
    assert objective.classify_pr(pr, cr_running, att_clean=True) == "running"
    monkeypatch.setenv("PR_REVIEW_GATED_REPOS", objective.REPO)
    assert objective.classify_pr(pr, cr_running, att_clean=True) == "call-rail"


def test_batch_land_review_gated_plan_and_drive(monkeypatch, tmp_path):
    sys.path.insert(0, str(ROOT / "scripts" / "landing"))
    bl = _load_module("batch_land", ROOT / "scripts" / "landing" / "batch-land.py")

    rows = [
        {"pr": "10", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"], "in_flight": [], "untested": []},
        {"pr": "11", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY", "failed": [], "in_flight": ["test (b)"], "untested": []},
        {"pr": "12", "head": "c" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["surface-guard"], "in_flight": [], "untested": []},
        {"pr": "13", "head": "d" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "AT", "failed": [], "in_flight": ["surface-guard"], "untested": []},
        {"pr": "14", "head": "e" * 40, "verdict": "BLOCKED(merge-conflict)", "binding": "AT", "failed": [], "in_flight": [], "untested": []},
        {"pr": "15", "head": "f" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "NEEDS-REVIEW", "failed": ["test (a)"], "in_flight": [], "untested": []},
    ]
    land_strict, ref_strict, _, _ = bl.plan_rows(rows, {}, review_gated=False)
    assert land_strict == []
    assert len(ref_strict) == 6

    land_rg, ref_rg, _, _ = bl.plan_rows(rows, {}, review_gated=True)
    assert [r["pr"] for r in land_rg] == ["10", "11"]
    assert [p for p, _ in ref_rg] == ["12", "13", "14", "15"]

    # Drive review-gated: verifies API read-back confirmation (#1549) and conflict refusal.
    calls = []

    def fake_run(cmd, env=None, timeout=None):
        calls.append((cmd, timeout))
        if cmd[:3] == ["gh", "pr", "merge"]:
            pr = cmd[3]
            if pr == "10":
                return subprocess.CompletedProcess(cmd, 0, "merged", "")
            return subprocess.CompletedProcess(cmd, 1, "", "Pull Request has merge conflicts")
        if cmd[:3] == ["gh", "pr", "view"]:
            pr = cmd[3]
            if pr == "10":
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "MERGED", "mergedAt": "2026-12-10T22:00:00Z"}), "")
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "OPEN", "mergedAt": None}), "")
        raise AssertionError(f"unexpected cmd: {cmd}")

    monkeypatch.setattr(bl, "run", fake_run)
    args = types.SimpleNamespace(rail_max=120, out_dir=str(tmp_path), _out={})
    landed, bad = bl.drive_review_gated(land_rg, args, "daniel-ospina/tortoise")
    assert landed == ["10"]
    assert bad == ["11"]
    out10 = (tmp_path / "batch-land-daniel-ospina-tortoise-10.out").read_text()
    out11 = (tmp_path / "batch-land-daniel-ospina-tortoise-11.out").read_text()
    assert "confirmed_merged=true" in out10
    assert "confirmed_merged=false" in out11 and "CONFLICTED" in out11


def test_worker_terminal_shipped_spawn_parses_uuid(tmp_path):
    """Execute the shipped worker-terminal.sh wt_spawn against a stub cmux printing terminal=<UUID>."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    cmux_stub = bin_dir / "cmux"
    cmux_stub.write_text(
        "#!/usr/bin/env bash\n"
        'case "$1 $2" in\n'
        '  "tree --json") echo \'{"workspaces":[]}\'; exit 0 ;;\n'
        '  "surface --help") echo "surface new-terminal"; exit 0 ;;\n'
        '  "surface new-terminal") echo "OK resource=local/terminal/D813CBFF-B3BB-4DB2-9A0F-8A445822F263 terminal=D813CBFF-B3BB-4DB2-9A0F-8A445822F263"; exit 0 ;;\n'
        '  *) exit 0 ;;\n'
        "esac\n",
        encoding="utf-8",
    )
    cmux_stub.chmod(0o755)
    wt_script = ROOT / "scripts" / "orchestrator-harness" / "worker-terminal.sh"
    state_o = tmp_path / "orch"
    (state_o / "state").mkdir(parents=True)
    cmd = f'export PATH="{bin_dir}:$PATH" O="{state_o}"; . "{wt_script}"; wt_spawn test-uuid "{tmp_path}" "echo hi"'
    res = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    assert res.returncode == 0, res.stderr + res.stdout
    rec = (state_o / "state" / "worker-test-uuid").read_text(encoding="utf-8")
    assert "id=D813CBFF-B3BB-4DB2-9A0F-8A445822F263" in rec


def test_claims_warns_once_on_generic_cmux_linux(tmp_path):
    """Verify claim_host_warn_seam warns exactly once when Linux host is generic 'cmux'."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "uname").write_text("#!/usr/bin/env bash\necho Linux\n", encoding="utf-8")
    (bin_dir / "uname").chmod(0o755)
    (bin_dir / "hostname").write_text("#!/usr/bin/env bash\necho cmux\n", encoding="utf-8")
    (bin_dir / "hostname").chmod(0o755)
    claims = ROOT / "scripts" / "orchestrator-harness" / "claims.sh"
    cmd = f'export PATH="{bin_dir}:$PATH"; unset CLAIM_OWNER_HOST; . "{claims}"; claim_host_warn_seam; claim_host_warn_seam'
    res = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    assert res.returncode == 0
    assert res.stderr.count('generic hostname "cmux"') == 1, res.stderr
