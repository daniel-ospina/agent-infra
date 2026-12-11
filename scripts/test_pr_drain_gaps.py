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


def test_objective_review_first_and_review_gated_pure(monkeypatch):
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
    cr_sg_red = [{"name": "ci / surface-guard", "status": "COMPLETED", "conclusion": "FAILURE"}]
    cr_sg_inflight = [{"name": "surface-guard", "status": "IN_PROGRESS", "conclusion": ""}]
    cr_sg_cancelled = [{"name": "surface-guard", "status": "COMPLETED", "conclusion": "CANCELLED"}]
    cr_sg_skipped = [{"name": "surface-guard", "status": "COMPLETED", "conclusion": "SKIPPED"}]
    cr_sg_neutral = [{"name": "surface-guard", "status": "COMPLETED", "conclusion": "NEUTRAL"}]
    cr_sg_ok = [
        {"name": "surface-guard", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"name": "test (a)", "status": "IN_PROGRESS", "conclusion": ""},
    ]
    # Re-run ordering (F1): newest attempt by `id` must win regardless of list order.
    cr_sg_rerun_red_newest_first = [
        {"id": 200, "name": "surface-guard", "status": "COMPLETED", "conclusion": "FAILURE"},
        {"id": 100, "name": "surface-guard", "status": "COMPLETED", "conclusion": "SUCCESS"},
    ]
    cr_sg_rerun_ok_newest_first = [
        {"id": 200, "name": "surface-guard", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"id": 100, "name": "surface-guard", "status": "COMPLETED", "conclusion": "FAILURE"},
    ]

    # Pure: ambient env vars do NOT affect classify_pr directly.
    monkeypatch.setenv("PR_REVIEW_FIRST", "1")
    monkeypatch.setenv("PR_REVIEW_GATED_MERGE", "1")
    assert objective.classify_pr(pr, cr_running, att_clean=False) == "running"

    # Env->flag policy resolution helper (used by classify_one) honors repo-scoped & global knobs.
    monkeypatch.delenv("PR_REVIEW_FIRST", raising=False)
    monkeypatch.delenv("PR_REVIEW_GATED_MERGE", raising=False)
    monkeypatch.setenv("PR_REVIEW_FIRST_REPOS", "daniel-ospina/tortoise")
    monkeypatch.setenv("PR_REVIEW_GATED_REPOS", "daniel-ospina/tortoise")
    assert objective._review_policy_for_repo("daniel-ospina/tortoise") == (True, True)
    assert objective._review_policy_for_repo("daniel-ospina/other") == (False, False)

    # Explicit flags drive review-first and review-gated behavior.
    assert objective.classify_pr(pr, cr_running, att_clean=False, review_first=True) == "record-review"
    assert objective.classify_pr(pr, cr_sg_ok, att_clean=True, review_gated=True) == "call-rail"

    # Fail-closed when checks are unmeasured (empty) or newest surface-guard is not SUCCESS.
    assert objective.classify_pr(pr, [], att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_red, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_inflight, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_cancelled, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_skipped, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_neutral, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_rerun_red_newest_first, att_clean=True, review_gated=True) != "call-rail"
    assert objective.classify_pr(pr, cr_sg_rerun_ok_newest_first, att_clean=True, review_gated=True) == "call-rail"

    dirty_pr = {**pr, "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"}
    assert objective.classify_pr(dirty_pr, cr_sg_ok, att_clean=True, review_gated=True) == "resolve-conflict"


def test_batch_land_review_gated_plan_and_drive(monkeypatch, tmp_path):
    sys.path.insert(0, str(ROOT / "scripts" / "landing"))
    bl = _load_module("batch_land", ROOT / "scripts" / "landing" / "batch-land.py")

    rows = [
        {"pr": "10", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "11", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY", "failed": [], "in_flight": ["test (b)"], "untested": [], "not_tested": []},
        {"pr": "12", "head": "c" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["surface-guard"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "13", "head": "d" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "AT", "failed": [], "in_flight": ["surface-guard"], "untested": [], "not_tested": []},
        {"pr": "14", "head": "e" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": ["surface-guard"]},
        {"pr": "15", "head": "f" * 40, "verdict": "BLOCKED(checks-unmeasured)", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "16", "head": "0" * 40, "verdict": "BLOCKED(merge-conflict)", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "17", "head": "1" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "NEEDS-REVIEW", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "20", "head": "4" * 40, "verdict": "CARRY", "binding": "CARRY", "failed": [], "in_flight": [], "untested": [], "not_tested": ["surface-guard"]},
    ]
    land_strict, ref_strict, _, _ = bl.plan_rows(rows, {}, review_gated=False)
    assert [r["pr"] for r in land_strict] == ["20"]
    assert len(ref_strict) == 8

    land_rg, ref_rg, _, _ = bl.plan_rows(rows, {}, review_gated=True)
    assert [r["pr"] for r in land_rg] == ["10", "11"]
    assert [p for p, _ in ref_rg] == ["12", "13", "14", "15", "16", "17", "20"]

    # Drive review-gated: verifies API read-back confirmation (#1549), rc=1 CONFLICTED refusal,
    # rc=0-but-OPEN refusal, and CARRY re-validation via plan_rows (rejecting base-repointed).
    drive_rows = [
        {"pr": "10", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
        {"pr": "11", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY"},
        {"pr": "18", "head": "2" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
        {"pr": "19", "head": "3" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
    ]

    def fake_run(cmd, env=None, timeout=None):
        pr = cmd[3]
        if cmd[:3] == ["gh", "pr", "merge"]:
            if pr == "18":
                return subprocess.CompletedProcess(cmd, 1, "", "Pull request is not mergeable (DIRTY)")
            return subprocess.CompletedProcess(cmd, 0, "merged", "")
        if cmd[:3] == ["gh", "pr", "view"]:
            if pr == "10":
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "MERGED", "mergedAt": "2026-12-10T22:00:00Z"}), "")
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "OPEN", "mergedAt": None}), "")
        raise AssertionError(f"unexpected cmd: {cmd}")

    # Simulate sibling #10 landing and repointing base for CARRY row #11 (BLOCKED(base-repointed)).
    def fake_check(pr, repo, repo_dir, normalizer):
        return {"pr": pr, "head": "b" * 40, "binding": "CARRY", "verdict": "BLOCKED(base-repointed)", "failed": [], "in_flight": [], "untested": [], "not_tested": []}

    monkeypatch.setattr(bl, "run", fake_run)
    monkeypatch.setattr(bl.landability, "check", fake_check)
    args = types.SimpleNamespace(rail_max=120, out_dir=str(tmp_path), _out={})
    landed, bad = bl.drive_review_gated(drive_rows, args, "daniel-ospina/tortoise", repo_dir=str(tmp_path), normalizer="norm.py")
    assert landed == ["10"]
    assert bad == ["11", "18", "19"]
    out10 = (tmp_path / "batch-land-daniel-ospina-tortoise-10.out").read_text()
    out11 = (tmp_path / "batch-land-daniel-ospina-tortoise-11.out").read_text()
    out18 = (tmp_path / "batch-land-daniel-ospina-tortoise-18.out").read_text()
    out19 = (tmp_path / "batch-land-daniel-ospina-tortoise-19.out").read_text()
    assert "confirmed_merged=true" in out10
    assert "CARRY-STALE" in out11 and "BLOCKED(base-repointed)" in out11
    assert "CONFLICTED" in out18
    assert "state=refused rc=0 confirmed_merged=false" in out19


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

    # On non-cmux host, once-flag must still arm unconditionally (zero repeat forks).
    (bin_dir / "hostname").write_text("#!/usr/bin/env bash\necho pi-cell-1\n", encoding="utf-8")
    cmd_other = f'export PATH="{bin_dir}:$PATH"; unset CLAIM_OWNER_HOST; . "{claims}"; claim_host_warn_seam; echo "FLAG=${{CLAIM_GENERIC_HOST_WARNED:-0}}"'
    res_other = subprocess.run(["bash", "-c", cmd_other], capture_output=True, text=True)
    assert res_other.returncode == 0
    assert res_other.stderr == ""
    assert "FLAG=1" in res_other.stdout


def test_spawn_gate_stallfix_exemption_requires_verified_state(tmp_path):
    """Verify spawn-gate.sh uses $prompt (not undefined $prompt_file) and requires drain-stall + briefs path."""
    sg_text = (ROOT / "scripts" / "orchestrator-harness" / "spawn-gate.sh").read_text(encoding="utf-8")
    assert "${prompt_file:-}" not in sg_text
    assert 'case "${prompt:-}" in "${O:-${HOME:-}/orchestrator}"/state/briefs/stall-fix-*.md)' in sg_text
    assert '[ -f "${O:-${HOME:-}/orchestrator}/state/drain-stall" ]' in sg_text
