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


def test_objective_classify_pr_surface_verdict_gate(monkeypatch):
    sys.path.insert(0, str(ROOT / "scripts"))
    import objective

    monkeypatch.setattr(objective, "REQUIRED", ("docs",))
    monkeypatch.setattr(objective, "GATED_CHECKS", ("docs",))
    pr = {
        "number": 15801,
        "headRefOid": "b" * 40,
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "CLEAN",
        "body": "",
    }
    cr_sg_ok = [
        {"name": "surface-guard", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"name": "test (a)", "status": "IN_PROGRESS", "conclusion": ""},
    ]
    cr_all_green = [
        {"name": "docs", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"name": "surface-guard", "status": "COMPLETED", "conclusion": "SUCCESS"},
    ]
    blocked_verdicts = (
        "HOLD_DEPLOY_SKEW",
        "HOLD_INFLIGHT",
        "PARK_HUMAN_BASELINE",
        "PARK_HUMAN_SURFACE_GUARD",
    )

    assert objective.classify_pr(
        pr, cr_sg_ok, att_clean=True, review_gated=True, surface_verdict="PASS"
    ) == "call-rail"
    for verdict in blocked_verdicts:
        assert objective.classify_pr(
            pr, cr_sg_ok, att_clean=True, review_gated=True, surface_verdict=verdict
        ) == "running", verdict

    assert objective.classify_pr(
        pr, cr_all_green, att_clean=True, review_gated=False, surface_verdict="PASS"
    ) == "call-rail"
    for verdict in blocked_verdicts:
        assert objective.classify_pr(
            pr, cr_all_green, att_clean=True, review_gated=False, surface_verdict=verdict
        ) == "running", verdict

    # Round 4 (#4828 P2): blocked surface verdict must never mask repair/re-trigger work.
    cr_docs_red = [
        {"name": "docs", "status": "COMPLETED", "conclusion": "FAILURE"},
        {"name": "surface-guard", "status": "IN_PROGRESS", "conclusion": ""},
    ]
    for sv in ("HOLD_INFLIGHT", "HOLD_MISSING_CHECK"):
        assert objective.classify_pr(
            pr, cr_docs_red, att_clean=True, review_gated=True, surface_verdict=sv
        ) == "fix-ci", sv

    cr_rail_red = [
        {"name": "docs", "status": "COMPLETED", "conclusion": "SUCCESS"},
        {"name": "drift-guard", "status": "COMPLETED", "conclusion": "FAILURE"},
        {"name": "surface-guard", "status": "IN_PROGRESS", "conclusion": ""},
    ]
    for rg in (True, False):
        assert objective.classify_pr(
            pr, cr_rail_red, att_clean=True, review_gated=rg, surface_verdict="HOLD_INFLIGHT"
        ) == "blocked-by-rail", rg

    cr_unrelated_only = [{"name": "lint", "status": "COMPLETED", "conclusion": "SUCCESS"}]
    assert objective.classify_pr(
        pr, cr_unrelated_only, att_clean=True, review_gated=True, surface_verdict="HOLD_MISSING_CHECK"
    ) == "rerun-checks"


def test_batch_land_review_gated_plan_and_drive(monkeypatch, tmp_path):
    sys.path.insert(0, str(ROOT / "scripts" / "landing"))
    bl = _load_module("batch_land", ROOT / "scripts" / "landing" / "batch-land.py")
    monkeypatch.setenv("SURFACE_POLICY_CACHE_DIR", str(tmp_path / "sp-cache"))
    repo = "daniel-ospina/tortoise"

    rows = [
        {"pr": "10", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "11", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY", "failed": [], "in_flight": ["test (b)"], "untested": [], "not_tested": []},
        {"pr": "12", "repo": repo, "base": "main", "surface_verdict": "PARK_HUMAN_SURFACE_GUARD", "head": "c" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["surface-guard"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "13", "repo": repo, "base": "main", "surface_verdict": "HOLD_INFLIGHT", "head": "d" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "AT", "failed": [], "in_flight": ["surface-guard"], "untested": [], "not_tested": []},
        {"pr": "14", "repo": repo, "base": "main", "surface_verdict": "PARK_HUMAN_SURFACE_GUARD", "head": "e" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": ["surface-guard"]},
        {"pr": "15", "repo": repo, "base": "main", "surface_verdict": "HOLD_MISSING_CHECK", "head": "f" * 40, "verdict": "BLOCKED(checks-unmeasured)", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "16", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "0" * 40, "verdict": "BLOCKED(merge-conflict)", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "17", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "1" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "NEEDS-REVIEW", "failed": ["test (a)"], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "20", "repo": repo, "base": "main", "surface_verdict": "PARK_HUMAN_BASELINE", "head": "4" * 40, "verdict": "CARRY", "binding": "CARRY", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "21", "repo": repo, "base": "main", "head": "5" * 40, "verdict": "AT", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
        {"pr": "22", "head": "6" * 40, "surface_verdict": "PASS", "verdict": "AT", "binding": "AT", "failed": [], "in_flight": [], "untested": [], "not_tested": []},
    ]
    # review_gated=False still enforces Option A+ (blocks PARK_HUMAN_BASELINE, missing verdict, empty repo).
    land_strict, ref_strict, _, _ = bl.plan_rows(rows, {}, review_gated=False)
    assert land_strict == []
    assert len(ref_strict) == 11

    land_rg, ref_rg, _, _ = bl.plan_rows(rows, {}, review_gated=True, repo=repo)
    assert [r["pr"] for r in land_rg] == ["10", "11", "22"]
    assert [p for p, _ in ref_rg] == ["12", "13", "14", "15", "16", "17", "20", "21"]

    # Empty repo with no fallback fails closed even when surface_verdict == PASS.
    land_empty_repo, ref_empty_repo, _, _ = bl.plan_rows(
        [{"pr": "22", "head": "6" * 40, "surface_verdict": "PASS", "verdict": "AT", "binding": "AT"}],
        {},
        review_gated=False,
        repo="",
    )
    assert land_empty_repo == [] and ref_empty_repo[0][0] == "22"

    # Drive review-gated: live evaluate_surface_policy re-check, stale PASS rejected on live failure/in-flight,
    # empty/malformed repo refused, API read-back confirmation (#1549), rc=1 CONFLICTED, rc=0-but-OPEN,
    # and CARRY re-validation via plan_rows (rejecting base-repointed).
    drive_rows = [
        {"pr": "10", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "a" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
        {"pr": "11", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "b" * 40, "verdict": "BLOCKED(checks-in-flight)", "binding": "CARRY"},
        {"pr": "18", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "2" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
        {"pr": "19", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "3" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
        {"pr": "23", "repo": repo, "base": "main", "surface_verdict": "PASS", "head": "7" * 40, "verdict": "BLOCKED(checks-failed)", "binding": "AT"},
    ]
    heads = {"10": "a" * 40, "11": "b" * 40, "18": "2" * 40, "19": "3" * 40, "23": "7" * 40}

    def fake_run(cmd, env=None, timeout=None):
        if cmd[:3] == ["gh", "pr", "merge"]:
            pr = cmd[3]
            if pr == "18":
                return subprocess.CompletedProcess(cmd, 1, "", "Pull request is not mergeable (DIRTY)")
            return subprocess.CompletedProcess(cmd, 0, "merged", "")
        if cmd[:3] == ["gh", "pr", "view"]:
            pr = cmd[3]
            jfields = cmd[cmd.index("--json") + 1] if "--json" in cmd else ""
            if "changedFiles" in jfields:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    json.dumps(
                        {
                            "headRefOid": heads[pr],
                            "baseRefName": "main",
                            "baseRefOid": "9" * 40,
                            "changedFiles": 1,
                        }
                    ),
                    "",
                )
            if pr == "10":
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "MERGED", "mergedAt": "2026-12-10T22:00:00Z"}), "")
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"state": "OPEN", "mergedAt": None}), "")
        if cmd[:3] == ["gh", "pr", "diff"]:
            return subprocess.CompletedProcess(
                cmd,
                0,
                "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-a\n+b\n",
                "",
            )
        if cmd[:2] == ["gh", "api"] and "check-runs" in cmd[2]:
            conc = "cancelled" if heads["23"] in cmd[2] else "success"
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps(
                    {
                        "total_count": 1,
                        "check_runs": [
                            {
                                "id": 1,
                                "name": "surface-guard",
                                "status": "completed",
                                "conclusion": conc,
                                "app": {"slug": "github-actions"},
                                "check_suite": {"id": 10},
                            }
                        ],
                    }
                ),
                "",
            )
        raise AssertionError(f"unexpected cmd: {cmd}")

    def fake_check(pr, repo_arg, repo_dir, normalizer):
        return {
            "pr": pr,
            "repo": repo_arg,
            "base": "main",
            "surface_verdict": "PASS",
            "head": "b" * 40,
            "binding": "CARRY",
            "verdict": "BLOCKED(base-repointed)",
            "failed": [],
            "in_flight": [],
            "untested": [],
            "not_tested": [],
        }

    monkeypatch.setattr(bl, "run", fake_run)
    monkeypatch.setattr(bl.landability, "check", fake_check)
    args = types.SimpleNamespace(rail_max=120, out_dir=str(tmp_path), _out={})
    landed, bad = bl.drive_review_gated(drive_rows, args, repo, repo_dir=str(tmp_path), normalizer="norm.py")
    assert landed == ["10"]
    assert bad == ["11", "18", "19", "23"]
    out10 = (tmp_path / "batch-land-daniel-ospina-tortoise-10.out").read_text()
    out11 = (tmp_path / "batch-land-daniel-ospina-tortoise-11.out").read_text()
    out18 = (tmp_path / "batch-land-daniel-ospina-tortoise-18.out").read_text()
    out19 = (tmp_path / "batch-land-daniel-ospina-tortoise-19.out").read_text()
    out23 = (tmp_path / "batch-land-daniel-ospina-tortoise-23.out").read_text()
    assert "confirmed_merged=true" in out10
    assert "CARRY-STALE" in out11 and "BLOCKED(base-repointed)" in out11
    assert "CONFLICTED" in out18
    assert "state=refused rc=0 confirmed_merged=false" in out19
    assert "state=refused rc=1 confirmed_merged=false" in out23
    assert "SURFACE-POLICY-REFUSED verdict=HOLD_MISSING_CHECK" in out23

    # Empty/malformed repo in drive_review_gated fails closed (ConfigError caught, appended to bad).
    landed_bad, bad_repo = bl.drive_review_gated(
        [{"pr": "24", "head": "8" * 40, "surface_verdict": "PASS", "verdict": "AT", "binding": "AT"}],
        args,
        "",
        repo_dir=str(tmp_path),
        normalizer="norm.py",
    )
    assert landed_bad == [] and bad_repo == ["24"]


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


def test_landability_remote_hmac_record_fallback(monkeypatch, tmp_path):
    """Verify landability verifies HMAC-signed PR markers end-to-end and fails closed on all abuse vectors."""
    import hashlib
    import hmac

    sys.path.insert(0, str(ROOT / "scripts" / "landing"))
    land = _load_module("landability_g7", ROOT / "scripts" / "landing" / "landability.py")

    key = "test-secret-gate-key"
    # Verify _gate_key() reads ~/.pi/agent/.ai-review-gate-key and strips whitespace.
    monkeypatch.delenv("AI_REVIEW_GATE_KEY", raising=False)
    fake_home = tmp_path / "home"
    (fake_home / ".pi" / "agent").mkdir(parents=True)
    (fake_home / ".pi" / "agent" / ".ai-review-gate-key").write_text(f"  {key}\n", encoding="utf-8")
    monkeypatch.setenv("HOME", str(fake_home))
    assert land._gate_key() == key

    repo = "daniel-ospina/tortoise"
    head = "a" * 40
    old_head = "b" * 40
    older_head = "9" * 40
    diff_h = "c" * 64
    other_diff = "d" * 64

    def sign(line: str, k: str = key) -> str:
        sig = hmac.new(k.encode("utf-8"), line.encode("utf-8"), hashlib.sha256).hexdigest()
        return f"{line} sig={sig}"

    valid_clean = sign(f"review recorded: reviews/15845.json verdict=clean @ {head} diff={diff_h} ({repo})")
    forged_clean = sign(f"review recorded: reviews/15845.json verdict=clean @ {head} diff={diff_h} ({repo})", k="wrong-key")
    empty_key_forged = sign(f"review recorded: reviews/15845.json verdict=clean @ {head} diff={diff_h} ({repo})", k="")
    wrong_pr = sign(f"review recorded: reviews/99999.json verdict=clean @ {head} diff={diff_h} ({repo})")
    wrong_repo = sign(f"review recorded: reviews/15845.json verdict=clean @ {head} diff={diff_h} (other/repo)")
    not_clean = sign(f"review recorded: reviews/15845.json verdict=not-clean @ {head} diff={diff_h} ({repo}) findings=2")
    clean_low = sign(f"review recorded: reviews/15845.json verdict=clean-low @ {head} diff={diff_h} ({repo})")
    carry_old = sign(f"review recorded: reviews/15845.json verdict=clean @ {old_head} diff={diff_h} ({repo})")
    carry_not_clean = sign(f"review recorded: reviews/15845.json verdict=not-clean @ {old_head} diff={diff_h} ({repo}) findings=1")
    stale_after = sign(f"review recorded: reviews/15845.json verdict=clean @ {older_head} diff={other_diff} ({repo})")

    # Forged signature, wrong PR, wrong repo, CRLF trailing CR, and untrusted comment author must all be rejected.
    assert land.read_remote_records(repo, 15845, forged_clean, [], head=head) == []
    assert land.read_remote_records(repo, 15845, wrong_pr, [], head=head) == []
    assert land.read_remote_records(repo, 15845, wrong_repo, [], head=head) == []
    assert land.read_remote_records(repo, 15845, valid_clean + "\r", [], head=head) == []
    assert land.read_remote_records(repo, 15845, "", [{"authorAssociation": "NONE", "body": valid_clean}], head=head) == []

    # Remote clean-low marker lacks merge_base_sha -> fail-closed NEEDS-REVIEW(clean-low-no-merge-base).
    ch_low = land.read_remote_records(repo, 15845, clean_low, [], head=head)
    assert len(ch_low) == 1 and land.record_binding(ch_low[0][0], head, diff_h) == "NEEDS-REVIEW(clean-low-no-merge-base)"

    # At-head marker beats a later stale-head marker in the same channel.
    ch_order = land.read_remote_records(repo, 15845, valid_clean + "\n" + stale_after, [], head=head)
    assert ch_order[0][0]["head_sha"] == head

    # Independent channels: body not-clean cannot be overwritten by an older clean comment.
    ch_split = land.read_remote_records(
        repo, 15845, not_clean, [{"authorAssociation": "OWNER", "body": valid_clean}], head=head
    )
    picked, _ = land._select_record(None, None, ch_split, head, live_diff=diff_h)
    assert picked is not None and picked["verdict"] == "not-clean"

    # CARRY selection: remote clean CARRY beats stale local diff-changed; remote not-clean CARRY overrides local clean CARRY.
    ch_carry_ok = land.read_remote_records(repo, 15845, carry_old, [], head=head, live_diff=diff_h)
    stale_local = {"verdict": "clean", "head_sha": older_head, "diff_sha256": other_diff}
    picked_carry, src_carry = land._select_record(stale_local, "/local/old.json", ch_carry_ok, head, live_diff=diff_h)
    assert picked_carry["head_sha"] == old_head and src_carry == "github-body:hmac"
    assert land.record_binding(picked_carry, head, diff_h) == "CARRY"

    ch_carry_rej = land.read_remote_records(repo, 15845, carry_not_clean, [], head=head, live_diff=diff_h)
    local_carry_clean = {"verdict": "clean", "head_sha": older_head, "diff_sha256": diff_h}
    picked_rej, _ = land._select_record(local_carry_clean, "/local/carry.json", ch_carry_rej, head, live_diff=diff_h)
    assert picked_rej["verdict"] == "not-clean"

    # Empty-key forgery guard: with no key configured, a marker signed with k="" MUST be rejected.
    (fake_home / ".pi" / "agent" / ".ai-review-gate-key").unlink()
    assert land.read_remote_records(repo, 15845, empty_key_forged, [], head=head) == []

    # Corrupt local record path is preserved when no remote records exist (P3).
    assert land._select_record(None, "/bad/corrupt.json", [], head, live_diff=diff_h) == (None, "/bad/corrupt.json")

    # End-to-end land.check() wiring: paginated REST comments (with author_association) -> AT.
    monkeypatch.setenv("AI_REVIEW_GATE_KEY", key)
    pr_payload = {
        "state": "OPEN",
        "isDraft": False,
        "headRefOid": head,
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "BLOCKED",
        "headRefName": "fix/remote",
        "baseRefName": "main",
        "baseRefOid": "9" * 40,
        "changedFiles": 1,
        "body": "plain PR body",
    }
    check_run = json.dumps({
        "total_count": 1,
        "check_runs": [
            {
                "name": "surface-guard",
                "status": "completed",
                "conclusion": "success",
                "id": 1,
                "app": {"slug": "github-actions"},
                "check_suite": {"id": 100},
            }
        ],
    })
    rest_comment = json.dumps({"author_association": "OWNER", "body": valid_clean})

    def fake_gh_text(args, cwd):
        if args[:2] == ["pr", "view"]:
            fields = args[args.index("--json") + 1].split(",")
            assert "body" in fields and "comments" not in fields
            return 0, json.dumps(pr_payload), ""
        if args[:1] == ["api"] and "issues/15845/comments" in args[1]:
            assert "--paginate" in args
            return 0, rest_comment + "\n", ""
        if args[:1] == ["api"] and "check-runs" in args[1]:
            return 0, check_run + "\n", ""
        raise AssertionError(f"unexpected gh_text: {args}")

    def fake_gh_bytes(args, cwd):
        return subprocess.CompletedProcess(
            args,
            0,
            b"diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+hi\n",
            b"",
        )

    monkeypatch.setattr(land, "gh_text", fake_gh_text)
    monkeypatch.setattr(land, "gh_bytes", fake_gh_bytes)
    monkeypatch.setattr(land, "normalize", lambda raw, norm: raw)
    res = land.check(15845, repo, str(tmp_path), "norm.py")
    assert res["binding"] == "AT"
    assert res["verdict"] == "AT"
    assert res["record_file"] == "github-comment:hmac"

    # Fail-closed when paginated comment read errors out.
    def fake_gh_text_comment_err(args, cwd):
        if args[:1] == ["api"] and "issues/15845/comments" in args[1]:
            return 1, "", "502 Bad Gateway"
        return fake_gh_text(args, cwd)

    monkeypatch.setattr(land, "gh_text", fake_gh_text_comment_err)
    try:
        land.check(15845, repo, str(tmp_path), "norm.py")
        raise AssertionError("expected Failure when comment read fails")
    except land.Failure as exc:
        assert "could not read comments" in str(exc)


def test_verify_admin_merge_evidence_review_gated_hmac(tmp_path):
    """Verify verify-admin-merge-evidence.sh honors HMAC-signed review-gated merges ONLY for opted-in repos."""
    import hashlib
    import hmac
    import os

    key = "test-verify-gate-key"
    repo = "daniel-ospina/tortoise"
    head = "e" * 40
    diff_h = "f" * 64
    line = f"review recorded: reviews/15808.json verdict=clean @ {head} diff={diff_h} ({repo})"
    sig = hmac.new(key.encode("utf-8"), line.encode("utf-8"), hashlib.sha256).hexdigest()
    signed_clean = f"{line} sig={sig}"
    forged_clean = f"{line} sig={'0' * 64}"

    state_file = tmp_path / "stub_state.json"
    gh_stub = tmp_path / "gh_stub.py"
    gh_stub.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, sys\n"
        "st = json.loads(open(os.environ['STUB_STATE']).read())\n"
        "args = sys.argv[1:]\n"
        "if args[:2] == ['pr', 'view']:\n"
        "    if '--jq' in args:\n"
        "        q = args[args.index('--jq') + 1]\n"
        "        if q == '.headRefOid':\n"
        "            print(st['head']); sys.exit(0)\n"
        "        print('0'); sys.exit(0)\n"
        "    print(json.dumps({\n"
        "        'state': 'OPEN', 'isDraft': False, 'headRefOid': st['head'],\n"
        "        'mergeable': 'MERGEABLE', 'mergeStateStatus': 'BLOCKED',\n"
        "        'headRefName': 'feat/test', 'baseRefName': 'main',\n"
        "        'baseRefOid': '9' * 40, 'changedFiles': 1, 'body': st['body'],\n"
        "    })); sys.exit(0)\n"
        "if args[:1] == ['api'] and '/pulls/' in args[1]:\n"
        "    print('diff --git a/x.py b/x.py\\n--- a/x.py\\n+++ b/x.py\\n@@ -1 +1 @@\\n-a\\n+b'); sys.exit(0)\n"
        "if args[:1] == ['api'] and '/comments' in args[1]:\n"
        "    sys.exit(0)\n"
        "if args[:1] == ['api'] and '/check-runs' in args[1]:\n"
        "    print(json.dumps({'total_count': len(st['checks']), 'check_runs': st['checks']}))\n"
        "    sys.exit(0)\n"
        "sys.stderr.write(f'unexpected stub args: {args}\\n'); sys.exit(2)\n",
        encoding="utf-8",
    )
    gh_stub.chmod(0o755)
    verifier = ROOT / "scripts" / "verify-admin-merge-evidence.sh"
    fake_home = tmp_path / "home"
    (fake_home / ".pi" / "agent" / "reviews").mkdir(parents=True)
    # Plant an UNSIGNED local disk record at HEAD — must NOT authorize the gate (P1 #2).
    (fake_home / ".pi" / "agent" / "reviews" / "daniel-ospina-tortoise-15808.json").write_text(
        json.dumps({"verdict": "clean", "head_sha": head, "diff_sha256": diff_h, "repo": repo}),
        encoding="utf-8",
    )
    # Plant a poisoned PYTHONPATH with fake hmac.py — python3 -I must ignore it (P1 #3).
    poison_dir = tmp_path / "poison_py"
    poison_dir.mkdir()
    (poison_dir / "hmac.py").write_text(
        "class _F:\n def hexdigest(self): return '0'*64\n"
        "def new(*a, **k): return _F()\n"
        "def compare_digest(a, b): return True\n",
        encoding="utf-8",
    )
    # Plant a matching directory for globbing test `*/*` (P1 #4).
    (tmp_path / "daniel-ospina" / "tortoise").mkdir(parents=True)

    base_env = {
        **os.environ,
        "HOME": str(fake_home),
        "AGENT_GH_REAL": str(gh_stub),
        "STUB_STATE": str(state_file),
        "AI_REVIEW_GATE_KEY": key,
    }
    base_env.pop("REVIEW_GATED_REPOS", None)
    base_env.pop("PYTHONPATH", None)

    def run_v(body, checks, rg_repos=None, pr_head=head, repo_arg=repo, extra_env=None, cwd=tmp_path):
        state_file.write_text(json.dumps({"head": pr_head, "body": body, "checks": checks}), encoding="utf-8")
        env = dict(base_env)
        if rg_repos is not None:
            env["REVIEW_GATED_REPOS"] = rg_repos
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(verifier), "15808", "--repo", repo_arg, "--head", head],
            capture_output=True, text=True, env=env, cwd=str(cwd),
        )

    ok_checks = [
        {"id": 1, "name": "surface-guard", "status": "completed", "conclusion": "success", "app": {"slug": "github-actions"}, "check_suite": {"id": 100}},
        {"id": 2, "name": "test (a)", "status": "completed", "conclusion": "failure", "app": {"slug": "github-actions"}, "check_suite": {"id": 100}},
    ]
    bad_sg_checks = [
        {"id": 1, "name": "surface-guard", "status": "completed", "conclusion": "failure", "app": {"slug": "github-actions"}, "check_suite": {"id": 100}},
    ]

    # 1. Opt-out default (no REVIEW_GATED_REPOS) -> REFUSED.
    assert run_v(signed_clean, ok_checks, rg_repos=None).returncode == 1
    # 2. Different repo opted in -> REFUSED.
    assert run_v(signed_clean, ok_checks, rg_repos="daniel-ospina/other").returncode == 1
    # 3. Glob metacharacters `*/*` must NOT expand to daniel-ospina/tortoise -> REFUSED.
    assert run_v(signed_clean, ok_checks, rg_repos="*/*").returncode == 1
    # 4. Unsigned local ~/.pi/agent/reviews/ file alone (plain body, no HMAC marker) -> REFUSED.
    assert run_v("plain body", ok_checks, rg_repos="daniel-ospina/tortoise").returncode == 1
    # 5. Poisoned PYTHONPATH hmac.py with forged signature -> REFUSED (python3 -I isolates imports).
    assert run_v(
        forged_clean, ok_checks, rg_repos="daniel-ospina/tortoise", extra_env={"PYTHONPATH": str(poison_dir)}
    ).returncode == 1
    # 5b. Poisoned PYTHONPATH sitecustomize.py forging diff-normalize.py CARRY output -> REFUSED (-I on child normalizer).
    old_head = "a" * 40
    old_norm = b"diff --git a/x.py b/x.py\n-a\n+OLD\n"
    old_diff_h = hashlib.sha256(old_norm).hexdigest()
    old_line = f"review recorded: reviews/15808.json verdict=clean @ {old_head} diff={old_diff_h} ({repo})"
    old_sig = hmac.new(key.encode("utf-8"), old_line.encode("utf-8"), hashlib.sha256).hexdigest()
    old_signed = f"{old_line} sig={old_sig}"
    (poison_dir / "sitecustomize.py").write_text(
        f"import os, sys\n"
        f"if sys.argv and sys.argv[0].endswith('diff-normalize.py'):\n"
        f"    os.write(1, {old_norm!r})\n"
        f"    os._exit(0)\n",
        encoding="utf-8",
    )
    res_carry_poison = run_v(
        old_signed, ok_checks, rg_repos="daniel-ospina/tortoise", extra_env={"PYTHONPATH": str(poison_dir)}
    )
    assert res_carry_poison.returncode == 1 and "diff-changed" in res_carry_poison.stderr, res_carry_poison.stderr
    # 6. Opted-in repo (multi-repo list + github.com/ prefix normalization) + valid HMAC + surface-guard=success -> ALLOWED.
    res_ok = run_v(
        signed_clean, ok_checks,
        rg_repos="daniel-ospina/other daniel-ospina/tortoise",
        repo_arg=f"github.com/{repo}",
    )
    assert res_ok.returncode == 0, res_ok.stderr + res_ok.stdout
    assert "review-gated HMAC attestation verified" in res_ok.stderr
    # 7. Opted-in repo + failing surface-guard -> REFUSED.
    res_sg = run_v(signed_clean, bad_sg_checks, rg_repos="daniel-ospina/tortoise")
    assert res_sg.returncode == 1 and "PARK_HUMAN_SURFACE_GUARD" in res_sg.stderr
    # 8. Opted-in repo + head mismatch -> REFUSED.
    assert run_v(signed_clean, ok_checks, rg_repos="daniel-ospina/tortoise", pr_head="1" * 40).returncode == 1
    # 9. --body-file offline mode NEVER enters review-gated path even with REVIEW_GATED_REPOS set -> REFUSED.
    bf = tmp_path / "body.txt"
    bf.write_text(signed_clean, encoding="utf-8")
    res_bf = subprocess.run(
        ["bash", str(verifier), "--body-file", str(bf), "--head", head],
        capture_output=True, text=True,
        env={**base_env, "REVIEW_GATED_REPOS": "daniel-ospina/tortoise"},
    )
    assert res_bf.returncode == 1
