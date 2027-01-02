#!/usr/bin/env python3
"""Unit, integration, fault-injection, and non-vacuity tests for surface_policy.py (#4747)."""
from __future__ import annotations

import concurrent.futures
import importlib.util
import json
import os
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

SP_PATH = Path(__file__).resolve().parent / "orchestrator-harness" / "surface_policy.py"


def _load_sp():
    spec = importlib.util.spec_from_file_location("surface_policy", SP_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["surface_policy"] = mod
    spec.loader.exec_module(mod)
    return mod


sp = _load_sp()

H1 = "1" * 40
H2 = "2" * 40
B1 = "a" * 40
B2 = "b" * 40
REPO = "daniel-ospina/tortoise"


def _clean_env(monkeypatch):
    for key in (
        "SURFACE_POLICY_REPOS",
        "OBJECTIVE_SURFACE_BASELINE",
        "OBJECTIVE_SURFACE",
        "SURFACE_GUARD_NAME",
        "SURFACE_POLICY_CACHE_DIR",
        "PARK_STATE_DIR",
        "HARNESS_PIN_FILE",
        "O",
        "ORCH_DIR",
    ):
        monkeypatch.delenv(key, raising=False)


def _gql_run(
    name="surface-guard",
    status="COMPLETED",
    conclusion="SUCCESS",
    slug="github-actions",
    run_id=10,
    suite_id=100,
    completed_at="2026-12-18T00:00:00Z",
    started_at="2026-12-18T00:00:00Z",
):
    cs = {}
    if suite_id is not None:
        cs["databaseId"] = suite_id
    if slug is not None:
        cs["app"] = {"slug": slug}
    node = {
        "__typename": "CheckRun",
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "completedAt": completed_at,
        "startedAt": started_at,
        "checkSuite": cs,
    }
    if run_id is not None:
        node["databaseId"] = run_id
    return node


def _rest_run(
    name="surface-guard",
    status="completed",
    conclusion="success",
    slug="github-actions",
    run_id=10,
    suite_id=100,
    completed_at="2026-12-18T00:00:00Z",
    started_at="2026-12-18T00:00:00Z",
):
    node = {
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "completed_at": completed_at,
        "started_at": started_at,
    }
    if run_id is not None:
        node["id"] = run_id
    if suite_id is not None:
        node["check_suite"] = {"id": suite_id}
    if slug is not None:
        node["app"] = {"slug": slug}
    return node


# ── Repo Normalization & SURFACE_POLICY_REPOS ─────────────────────────────────────────────────────


def test_normalize_repo_and_active_repos(monkeypatch):
    _clean_env(monkeypatch)
    assert sp.normalize_repo("Daniel-Ospina/Tortoise.git") == "daniel-ospina/tortoise"
    assert sp.normalize_repo("  owner/repo  ") == "owner/repo"
    for bad in ("", "   ", "noslash", "a/b/c", "../repo", "owner/..", "owner/repo space"):
        with pytest.raises(sp.ConfigError):
            sp.normalize_repo(bad)

    # Unset/blank falls back to default (never empty tuple!)
    assert sp.parse_active_repos() == ("daniel-ospina/tortoise",)
    monkeypatch.setenv("SURFACE_POLICY_REPOS", "")
    assert sp.parse_active_repos() == ("daniel-ospina/tortoise",)
    monkeypatch.setenv("SURFACE_POLICY_REPOS", "   \t ")
    assert sp.parse_active_repos() == ("daniel-ospina/tortoise",)

    # Only none / - disables all
    for off in ("none", "NONE", "-"):
        monkeypatch.setenv("SURFACE_POLICY_REPOS", off)
        assert sp.parse_active_repos() == ()
        assert sp.is_active_repo("daniel-ospina/tortoise") is False
        assert sp.is_active_repo("") is False

    # Mixing none with repos fails closed
    monkeypatch.setenv("SURFACE_POLICY_REPOS", "none,daniel-ospina/tortoise")
    with pytest.raises(sp.ConfigError):
        sp.parse_active_repos()

    # Active set non-empty: empty/malformed caller repo raises ConfigError (never False!)
    monkeypatch.delenv("SURFACE_POLICY_REPOS", raising=False)
    assert sp.is_active_repo("Daniel-Ospina/Tortoise.GIT") is True
    assert sp.is_active_repo("daniel-ospina/agent-infra") is False
    assert sp.is_active_repo("daniel-ospina/dmeer") is False
    for bad_repo in ("", "   ", "bad"):
        with pytest.raises(sp.ConfigError):
            sp.is_active_repo(bad_repo)

    # Malformed env raises ConfigError
    monkeypatch.setenv("SURFACE_POLICY_REPOS", "bad-slug")
    with pytest.raises(sp.ConfigError):
        sp.is_active_repo("daniel-ospina/tortoise")


# ── Pattern Normalization, Additive Baseline & Legacy Translation ─────────────────────────────────


def test_normalize_config_pattern_and_trailing_slash():
    assert sp.normalize_config_pattern(".github/workflows/") == ".github/workflows/"
    assert sp.normalize_config_pattern("./.github\\workflows//") == ".github/workflows/"
    assert sp.normalize_config_pattern("././tortoise/sdk.py") == "tortoise/sdk.py"
    assert sp.path_matches_pattern(".github/workflows/evil.yml", ".github/workflows/") is True
    assert sp.path_matches_pattern(".github/workflows2/evil.yml", ".github/workflows/") is False
    assert sp.path_matches_pattern("Config/Surface-Manifest.YML", "config/surface-manifest.yml") is True

    for bad in ("", "   ", "/abs/path", ".", "..", "../escape", "./", "a\x00b", "a\nb"):
        with pytest.raises(sp.ConfigError):
            sp.normalize_config_pattern(bad)


def test_additive_baseline_and_legacy_translation(monkeypatch):
    _clean_env(monkeypatch)
    # OBJECTIVE_SURFACE_BASELINE is strictly additive over SURFACE_BASELINE_ALL_DEFAULT
    monkeypatch.setenv("OBJECTIVE_SURFACE_BASELINE", "custom/approval.md")
    eff = sp.resolve_effective_baseline_paths()
    assert "custom/approval.md" in eff
    assert ".github/workflows/" in eff
    assert "tools/surface-guard.py" in eff
    assert "docs/product/canonical-mcp-tools.md" in eff
    assert "docs/product/mcp-sdk-surface.md" in eff

    # Malformed token in OBJECTIVE_SURFACE_BASELINE raises ConfigError
    monkeypatch.setenv("OBJECTIVE_SURFACE_BASELINE", "good.md,")
    with pytest.raises(sp.ConfigError):
        sp.resolve_effective_baseline_paths()

    # Legacy translation normalizes & casefolds before subtraction and preserves defaults
    monkeypatch.delenv("OBJECTIVE_SURFACE_BASELINE", raising=False)
    code_part, base_part = sp.translate_legacy_surface_paths(
        "./tortoise/sdk.py, Tortoise/SDK.py, extra/doc.md"
    )
    assert code_part == ("tortoise/sdk.py",)
    assert all(p.casefold() != "tortoise/sdk.py" for p in base_part)
    assert "extra/doc.md" in base_part
    assert ".github/workflows/" in base_part
    assert "tools/surface_manifest.py" in base_part

    # Module never reads os.environ["OBJECTIVE_SURFACE"] directly
    monkeypatch.setenv("OBJECTIVE_SURFACE", "env-only/should-not-read.md")
    assert "env-only/should-not-read.md" not in sp.resolve_effective_baseline_paths()
    assert "env-only/should-not-read.md" in sp.resolve_effective_baseline_paths(
        legacy_surface_raw=os.environ["OBJECTIVE_SURFACE"]
    )


def test_normalize_pr_path_and_classification():
    assert sp.normalize_pr_path("./tortoise/sdk.py") == "tortoise/sdk.py"
    for bad in ("", " ", "/etc/passwd", "dir/", ".", "..", "../a", "a\x00b", 123, None):
        assert sp.normalize_pr_path(bad) is None

    # Bad path never silently continue'd -> UNREADABLE_OR_TRUNCATED
    assert (
        sp.classify_file_entries(
            [{"filename": "README.md"}, {"filename": "../escape"}],
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        )
        == "UNREADABLE_OR_TRUNCATED"
    )
    # Baseline hit still outranks bad path
    assert (
        sp.classify_file_entries(
            [{"filename": "Config/surface-manifest.yml"}, {"filename": "../escape"}],
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        )
        == "TOUCHES_BASELINE"
    )
    # previous_filename checked on renames
    assert (
        sp.classify_file_entries(
            [
                {
                    "filename": "docs/other.md",
                    "previous_filename": "docs/product/canonical-mcp-tools.md",
                    "status": "renamed",
                }
            ],
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        )
        == "TOUCHES_BASELINE"
    )
    # Rename without previous_filename fails closed
    assert (
        sp.classify_file_entries(
            [{"filename": "docs/other.md", "status": "renamed"}],
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        )
        == "UNREADABLE_OR_TRUNCATED"
    )
    assert (
        sp.classify_file_entries(
            [{"filename": "tortoise/sdk.py", "status": "modified"}],
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        )
        == "TOUCHES_CODE_ONLY"
    )


# ── Git C-Unquoting & Hunk-Aware Unified Diff Parser ──────────────────────────────────────────────


def test_unquote_git_path():
    assert sp.unquote_git_path("plain/file.py") == "plain/file.py"
    assert sp.unquote_git_path('"docs/caf\\303\\251.md"') == "docs/café.md"
    assert sp.unquote_git_path('"a\\tb\\"c\\\\d"') == 'a\tb"c\\d'
    assert sp.unquote_git_path('"unterminated') is None
    assert sp.unquote_git_path('"bad\\qescape"') is None
    assert sp.unquote_git_path('"bad\\999"') is None


def test_hunk_aware_diff_parser_blocks_spoof_and_handles_renames():
    # Spoofed headers inside @@ hunk body MUST be ignored
    spoof_diff = (
        "diff --git a/README.md b/README.md\n"
        "index 1111111..2222222 100644\n"
        "--- a/README.md\n"
        "+++ b/README.md\n"
        "@@ -1,2 +1,4 @@\n"
        " ok\n"
        "--- a/config/surface-manifest.yml\n"
        "+++ b/config/surface-manifest.yml\n"
        "+diff --git a/tools/surface-guard.py b/tools/surface-guard.py\n"
        "+real line\n"
        "\\ No newline at end of file\n"
    )
    parsed = sp.parse_unified_diff_paths(spoof_diff)
    assert parsed == [{"filename": "README.md", "status": "modified"}]

    # Omitted hunk count defaults to 1
    single_line = (
        "diff --git a/a.py b/a.py\n"
        "--- a/a.py\n"
        "+++ b/a.py\n"
        "@@ -1 +1 @@\n"
        "-old\n"
        "+new\n"
    )
    assert sp.parse_unified_diff_paths(single_line) == [{"filename": "a.py", "status": "modified"}]

    # Rename & copy detected
    rename_diff = (
        "diff --git a/config/surface-manifest.yml b/config/moved.yml\n"
        "similarity index 100%\n"
        "rename from config/surface-manifest.yml\n"
        "rename to config/moved.yml\n"
    )
    assert sp.parse_unified_diff_paths(rename_diff) == [
        {
            "filename": "config/moved.yml",
            "previous_filename": "config/surface-manifest.yml",
            "status": "renamed",
        }
    ]

    # Missing rename from -> None (REST fallback)
    bad_rename = (
        "diff --git a/a b/b\n"
        "rename to b\n"
    )
    assert sp.parse_unified_diff_paths(bad_rename) is None

    # Exact midpoint for unquoted header-only diff with spaces
    header_only = (
        "diff --git a/my file.bin b/my file.bin\n"
        "old mode 100644\n"
        "new mode 100755\n"
    )
    assert sp.parse_unified_diff_paths(header_only) == [
        {"filename": "my file.bin", "status": "modified"}
    ]

    # Ambiguous header-only diff (lhs != rhs, no rename/---/+++) -> None
    ambiguous = "diff --git a/foo b/bar\nnew mode 100755\n"
    assert sp.parse_unified_diff_paths(ambiguous) is None

    # Binary patch -> None (REST fallback)
    bin_patch = (
        "diff --git a/img.png b/img.png\n"
        "index 000..111 100644\n"
        "GIT binary patch\n"
        "literal 4\n"
        "AAAA\n"
    )
    assert sp.parse_unified_diff_paths(bin_patch) is None


# ── Check-Run Grouping, Classification & REST Fallback ────────────────────────────────────────────


@pytest.mark.parametrize(
    "conclusion",
    [
        "FAILURE",
        "TIMED_OUT",
        "ACTION_REQUIRED",
        "NEUTRAL",
        "SKIPPED",
        "STALE",
        "STARTUP_FAILURE",
        "MYSTERY_CONCLUSION",
    ],
)
def test_non_success_terminal_conclusions(conclusion):
    state, fb = sp.classify_check_runs(
        [_gql_run(status="COMPLETED", conclusion=conclusion)],
        source="graphql",
    )
    assert state == "COMPLETED_NON_SUCCESS"
    assert fb is False


def test_completed_null_conclusion_is_inflight():
    for conc in (None, "", "   "):
        state, _ = sp.classify_check_runs(
            [_gql_run(status="COMPLETED", conclusion=conc)],
            source="graphql",
        )
        assert state == "IN_FLIGHT"
    state2, _ = sp.classify_check_runs(
        [_gql_run(status="IN_PROGRESS", conclusion=None)],
        source="graphql",
    )
    assert state2 == "IN_FLIGHT"


def test_status_context_spoof_app_slug_and_final_segment():
    # StatusContext ignored (even if it mimics CheckRun fields), spoofed app.slug ignored, substring check-name ignored
    entries = [
        {"__typename": "StatusContext", "context": "surface-guard", "state": "SUCCESS"},
        {
            "__typename": "StatusContext",
            "name": "surface-guard",
            "status": "COMPLETED",
            "conclusion": "SUCCESS",
            "databaseId": 99,
            "checkSuite": {"databaseId": 10, "app": {"slug": "github-actions"}},
        },
        _gql_run(name="surface-guard", slug="evil-app", conclusion="SUCCESS"),
        _gql_run(name="not-surface-guard-extra", slug="github-actions", conclusion="SUCCESS"),
    ]
    state, fb = sp.classify_check_runs(entries, source="graphql")
    assert state == "MISSING"
    assert fb is True

    # Final / segment matches
    state2, fb2 = sp.classify_check_runs(
        [_gql_run(name="ci / surface-guard", slug="github-actions", conclusion="SUCCESS")],
        source="graphql",
    )
    assert state2 == "SUCCESS"
    assert fb2 is False

    # Missing app.slug triggers REST fallback and is NOT admitted
    state3, fb3 = sp.classify_check_runs(
        [_gql_run(name="surface-guard", slug=None, conclusion="SUCCESS")],
        source="graphql",
    )
    assert state3 == "MISSING"
    assert fb3 is True


def test_unified_suite_grouping_and_missing_id_worst_case():
    # Same suite: higher run_id wins (rerun fixed failure)
    same_suite = [
        _gql_run(run_id=1, suite_id=100, conclusion="FAILURE"),
        _gql_run(run_id=2, suite_id=100, conclusion="SUCCESS"),
    ]
    assert sp.classify_check_runs(same_suite, source="graphql") == ("SUCCESS", False)

    # Cross-suite shadowing: worst-case across distinct check suites
    diff_suite = [
        _gql_run(run_id=1, suite_id=100, conclusion="FAILURE"),
        _gql_run(run_id=99, suite_id=200, conclusion="SUCCESS"),
    ]
    assert sp.classify_check_runs(diff_suite, source="graphql") == (
        "COMPLETED_NON_SUCCESS",
        False,
    )

    # GraphQL len>1 with >=1 missing numeric id/suite_id -> triggers REST fallback
    missing_suite_gql = [
        _gql_run(run_id=1, suite_id=None, conclusion="FAILURE"),
        _gql_run(run_id=2, suite_id=100, conclusion="SUCCESS"),
    ]
    assert sp.classify_check_runs(missing_suite_gql, source="graphql") == (
        "COMPLETED_NON_SUCCESS",
        True,
    )

    # REST len>1 with >=1 missing id -> worst-case (never max(id))
    missing_id_rest = [
        _rest_run(run_id=None, suite_id=100, conclusion="failure"),
        _rest_run(run_id=50, suite_id=100, conclusion="success"),
    ]
    assert sp.classify_check_runs(missing_id_rest, source="rest") == (
        "COMPLETED_NON_SUCCESS",
        False,
    )


@pytest.mark.parametrize("success_present", [False, True])
@pytest.mark.parametrize("source, run", [("graphql", _gql_run), ("rest", _rest_run)])
def test_cancelled_surface_guard_holds_for_a_result(success_present, source, run):
    runs = [run(run_id=2, suite_id=200, conclusion="cancelled")]
    if success_present:
        runs.append(run(run_id=1, suite_id=100, conclusion="success"))
    state, _ = sp.classify_check_runs(runs, source=source)
    assert sp.resolve_surface_verdict("CLEAN_NON_SURFACE", state) == "HOLD_MISSING_CHECK"
    assert sp.resolve_surface_verdict("TOUCHES_BASELINE", state) == "PARK_HUMAN_BASELINE"


def test_complete_rollup_cancellation_needs_no_rest_fallback():
    def unexpected_rest(_args):
        pytest.fail("a complete rollup already reported the cancellation")

    state = sp.fetch_and_classify_surface_guard(
        REPO, H1, file_state="CLEAN_NON_SURFACE",
        rollup=[_gql_run(conclusion="CANCELLED")], gh_text_fn=unexpected_rest,
    )
    assert sp.resolve_surface_verdict("CLEAN_NON_SURFACE", state) == "HOLD_MISSING_CHECK"


def test_fetch_rest_check_runs_validation_and_truncation():
    # Bool total_count rejected
    def gh_bool(_args):
        return json.dumps({"total_count": True, "check_runs": [_rest_run()]})

    runs, ok = sp.fetch_rest_check_runs(REPO, H1, gh_text_fn=gh_bool)
    assert ok is False

    # Short page rejected
    def gh_short(_args):
        return json.dumps({"total_count": 2, "check_runs": [_rest_run()]})

    runs, ok = sp.fetch_rest_check_runs(REPO, H1, gh_text_fn=gh_short)
    assert len(runs) == 1
    assert ok is False

    # Multi-page stream parsed cleanly
    def gh_multi(_args):
        p1 = json.dumps({"total_count": 2, "check_runs": [_rest_run(run_id=1)]})
        p2 = json.dumps({"total_count": 2, "check_runs": [_rest_run(run_id=2)]})
        return f"{p1}\n{p2}\n"

    runs, ok = sp.fetch_rest_check_runs(REPO, H1, gh_text_fn=gh_multi)
    assert len(runs) == 2
    assert ok is True


def test_rollup_truncation_triggers_rest_fallback():
    calls = []

    def gh_rest(args):
        calls.append(args)
        return json.dumps({"total_count": 1, "check_runs": [_rest_run(conclusion="failure")]})

    # Flat list len >= 100 triggers REST fallback
    flat_100 = [_gql_run(name=f"job-{i}", run_id=i) for i in range(99)] + [_gql_run()]
    assert (
        sp.fetch_and_classify_surface_guard(
            REPO, H1, file_state="TOUCHES_CODE_ONLY", rollup=flat_100, gh_text_fn=gh_rest
        )
        == "COMPLETED_NON_SUCCESS"
    )
    assert len(calls) == 1

    # hasNextPage triggers REST fallback
    calls.clear()
    wrapped = {
        "totalCount": 1,
        "pageInfo": {"hasNextPage": True},
        "nodes": [_gql_run()],
    }
    assert (
        sp.fetch_and_classify_surface_guard(
            REPO, H1, file_state="CLEAN_NON_SURFACE", rollup=wrapped, gh_text_fn=gh_rest
        )
        == "COMPLETED_NON_SUCCESS"
    )
    assert len(calls) == 1

    # totalCount > len(nodes) triggers REST fallback
    calls.clear()
    wrapped2 = {
        "totalCount": 5,
        "pageInfo": {"hasNextPage": False},
        "nodes": [_gql_run()],
    }
    assert (
        sp.fetch_and_classify_surface_guard(
            REPO, H1, file_state="CLEAN_NON_SURFACE", rollup=wrapped2, gh_text_fn=gh_rest
        )
        == "COMPLETED_NON_SUCCESS"
    )
    assert len(calls) == 1


# ── Precedence Matrix, TOCTOU, Parity & Cache ─────────────────────────────────────────────────────


def test_precedence_matrix_and_parity(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    assert sp.resolve_surface_verdict("TOUCHES_BASELINE", "SUCCESS") == "PARK_HUMAN_BASELINE"
    assert sp.resolve_surface_verdict("TOUCHES_BASELINE", "MISSING") == "PARK_HUMAN_BASELINE"
    assert sp.resolve_surface_verdict("UNREADABLE_OR_TRUNCATED", "COMPLETED_NON_SUCCESS") == "PARK_HUMAN_SURFACE_GUARD"
    assert sp.resolve_surface_verdict("UNREADABLE_OR_TRUNCATED", "SUCCESS") == "HOLD_UNREADABLE_FILES"
    assert sp.resolve_surface_verdict("UNREADABLE_OR_TRUNCATED", "IN_FLIGHT") == "HOLD_UNREADABLE_FILES"
    assert sp.resolve_surface_verdict("TOUCHES_CODE_ONLY", "COMPLETED_NON_SUCCESS") == "PARK_HUMAN_SURFACE_GUARD"
    assert sp.resolve_surface_verdict("CLEAN_NON_SURFACE", "IN_FLIGHT") == "HOLD_INFLIGHT"
    assert sp.resolve_surface_verdict("CLEAN_NON_SURFACE", "MISSING") == "HOLD_MISSING_CHECK"
    assert sp.resolve_surface_verdict("TOUCHES_CODE_ONLY", "SUCCESS") == "PASS"
    assert sp.resolve_surface_verdict("CLEAN_NON_SURFACE", "SUCCESS") == "PASS"

    # Parity check across all 6 ORCH_PARITY_FILES
    src = tmp_path / "src"
    dst = tmp_path / "dst"
    src.mkdir()
    dst.mkdir()
    for name in sp.ORCH_PARITY_FILES:
        (src / name).write_text(f"content-{name}\n", encoding="utf-8")
        (dst / name).write_text(f"content-{name}\n", encoding="utf-8")
    monkeypatch.setenv("O", str(dst))
    assert sp.check_orch_harness_parity(repo_harness_dir=src) is True
    assert sp.apply_orch_parity_gate(REPO, "PASS", repo_harness_dir=src) == "PASS"

    # Drift in a single non-surface_policy file triggers HOLD_DEPLOY_SKEW (never human park)
    (dst / "pr-sickness.sh").write_text("drifted\n", encoding="utf-8")
    assert sp.check_orch_harness_parity(repo_harness_dir=src) is False
    assert sp.apply_orch_parity_gate(REPO, "PASS", repo_harness_dir=src) == "HOLD_DEPLOY_SKEW"
    assert (
        sp.apply_orch_parity_gate(REPO, "PARK_HUMAN_BASELINE", repo_harness_dir=src)
        == "PARK_HUMAN_BASELINE"
    )
    assert sp.apply_orch_parity_gate("daniel-ospina/agent-infra", "PASS", repo_harness_dir=src) == "PASS"

    # Explicit non-existent O fails closed
    monkeypatch.setenv("O", str(tmp_path / "does-not-exist"))
    assert sp.check_orch_harness_parity(repo_harness_dir=src) is False

    # Neither O nor ORCH_DIR set and ~/orchestrator absent -> True
    monkeypatch.delenv("O", raising=False)
    monkeypatch.setattr(sp, "resolve_orch_dir", lambda: "")
    assert sp.check_orch_harness_parity(repo_harness_dir=src) is True


def test_evaluate_empty_args_toctou_and_inactive(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    monkeypatch.setenv("SURFACE_POLICY_CACHE_DIR", str(tmp_path / "cache"))

    # Empty/whitespace head_sha / expected_base_ref rejected in Python
    with pytest.raises(sp.ConfigError):
        sp.evaluate_surface_policy(REPO, 1, head_sha="")
    with pytest.raises(sp.ConfigError):
        sp.evaluate_surface_policy(REPO, 1, expected_base_ref="   ")
    with pytest.raises(sp.ConfigError):
        sp.evaluate_surface_policy("daniel-ospina/agent-infra", 1, head_sha="")

    # Inactive repo: 0 API calls
    called = []

    def boom(args):
        called.append(args)
        raise AssertionError("gh must not be called for inactive repo")

    assert sp.evaluate_surface_policy("daniel-ospina/agent-infra", 1, gh_text_fn=boom) == (
        "PASS",
        "INACTIVE",
        "INACTIVE",
    )
    assert called == []

    # Live headRefOid / baseRefName mismatch BEFORE cache read -> UNREADABLE_OR_TRUNCATED
    # Pre-warm cache for (H1, B1, "release") and pass clean non-surface files so dropping
    # head_ok or base_ok returns PASS instead of accidentally hitting `boom` (#4747 M15).
    warm_calls = []

    def _clean_gh(args):
        warm_calls.append(args)
        if args[:2] == ["pr", "view"]:
            return json.dumps(
                {
                    "headRefOid": H1,
                    "baseRefName": "release",
                    "baseRefOid": B1,
                    "changedFiles": 1,
                }
            )
        if args[:2] == ["pr", "diff"]:
            return "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-a\n+b\n"
        raise AssertionError(f"unexpected gh call: {args}")

    vw, gw, fw = sp.evaluate_surface_policy(
        REPO,
        10,
        head_sha=H1,
        expected_base_ref="release",
        live_head_sha=H1,
        live_base_ref="release",
        base_sha=B1,
        changed_files=1,
        files=[{"filename": "README.md", "status": "modified"}],
        check_runs=[_rest_run(conclusion="success")],
        check_runs_complete=True,
        gh_text_fn=_clean_gh,
    )
    assert (vw, gw, fw) == ("PASS", "SUCCESS", "CLEAN_NON_SURFACE")

    mismatch_calls = []

    def _mismatch_gh(args):
        mismatch_calls.append(args)
        return _clean_gh(args)

    v, g, f = sp.evaluate_surface_policy(
        REPO,
        10,
        head_sha=H1,
        expected_base_ref="main",
        live_head_sha=H2,
        live_base_ref="main",
        base_sha=B1,
        changed_files=1,
        files=[{"filename": "README.md", "status": "modified"}],
        check_runs=[_rest_run(conclusion="success")],
        check_runs_complete=True,
        gh_text_fn=_mismatch_gh,
    )
    assert (v, g, f) == ("HOLD_UNREADABLE_FILES", "SUCCESS", "UNREADABLE_OR_TRUNCATED")
    assert mismatch_calls == []

    v2, g2, f2 = sp.evaluate_surface_policy(
        REPO,
        10,
        head_sha=H1,
        expected_base_ref="main",
        live_head_sha=H1,
        live_base_ref="release",
        base_sha=B1,
        changed_files=1,
        files=[{"filename": "README.md", "status": "modified"}],
        check_runs=[_rest_run(conclusion="success")],
        check_runs_complete=True,
        gh_text_fn=_mismatch_gh,
    )
    assert (v2, g2, f2) == ("HOLD_UNREADABLE_FILES", "SUCCESS", "UNREADABLE_OR_TRUNCATED")
    assert mismatch_calls == []


def test_file_state_cache_never_caches_guard_state(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    cdir = tmp_path / "cache"
    monkeypatch.setenv("SURFACE_POLICY_CACHE_DIR", str(cdir))

    diff_calls = []
    guard_status = {"conclusion": "success"}

    def gh_fn(args):
        if args[:2] == ["pr", "view"]:
            return json.dumps(
                {
                    "headRefOid": H1,
                    "baseRefName": "main",
                    "baseRefOid": B1,
                    "changedFiles": 1,
                }
            )
        if args[:2] == ["pr", "diff"]:
            diff_calls.append(args)
            return (
                "diff --git a/tortoise/sdk.py b/tortoise/sdk.py\n"
                "--- a/tortoise/sdk.py\n"
                "+++ b/tortoise/sdk.py\n"
                "@@ -1 +1 @@\n-a\n+b\n"
            )
        if args[:1] == ["api"] and "check-runs" in args[1]:
            return json.dumps(
                {
                    "total_count": 1,
                    "check_runs": [_rest_run(conclusion=guard_status["conclusion"])],
                }
            )
        raise AssertionError(f"unexpected gh args: {args}")

    v1, g1, f1 = sp.evaluate_surface_policy(
        REPO, 42, head_sha=H1, expected_base_ref="main", gh_text_fn=gh_fn
    )
    assert (v1, g1, f1) == ("PASS", "SUCCESS", "TOUCHES_CODE_ONLY")
    assert len(diff_calls) == 1
    assert (stat.S_IMODE(os.lstat(cdir).st_mode) & 0o777) == 0o700

    # Same head/base, guard turns failure -> MUST re-fetch guard live, reusing cached file_state
    guard_status["conclusion"] = "failure"
    v2, g2, f2 = sp.evaluate_surface_policy(
        REPO, 42, head_sha=H1, expected_base_ref="main", gh_text_fn=gh_fn
    )
    assert (v2, g2, f2) == ("PARK_HUMAN_SURFACE_GUARD", "COMPLETED_NON_SUCCESS", "TOUCHES_CODE_ONLY")
    assert len(diff_calls) == 1

    # Changing config_digest (OBJECTIVE_SURFACE_BASELINE) invalidates cache
    monkeypatch.setenv("OBJECTIVE_SURFACE_BASELINE", "extra/doc.md")
    v3, _, _ = sp.evaluate_surface_policy(
        REPO, 42, head_sha=H1, expected_base_ref="main", gh_text_fn=gh_fn
    )
    assert v3 == "PARK_HUMAN_SURFACE_GUARD"
    assert len(diff_calls) == 2

    # Changing base_ref_name invalidates cache
    base_holder = {"ref": "main"}

    def gh_base(args):
        if args[:2] == ["pr", "view"]:
            return json.dumps(
                {
                    "headRefOid": H1,
                    "baseRefName": base_holder["ref"],
                    "baseRefOid": B1,
                    "changedFiles": 1,
                }
            )
        return gh_fn(args)

    base_holder["ref"] = "release"
    monkeypatch.delenv("OBJECTIVE_SURFACE_BASELINE", raising=False)
    v4, _, _ = sp.evaluate_surface_policy(
        REPO, 42, head_sha=H1, expected_base_ref="release", gh_text_fn=gh_base
    )
    assert v4 == "PARK_HUMAN_SURFACE_GUARD"
    assert len(diff_calls) == 3

    # Loose permissions reject cache dir
    os.chmod(cdir, 0o755)
    assert sp._resolve_cache_dir() is None


def test_cache_ttl_and_corrupt_json_miss(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    cdir = tmp_path / "cache"
    monkeypatch.setenv("SURFACE_POLICY_CACHE_DIR", str(cdir))
    key = sp._cache_key(REPO, 7, H1, B1, "main", sp.SURFACE_BASELINE_ALL_DEFAULT, "surface-guard")
    assert key is not None
    sp._cache_put_file_state(key, "CLEAN_NON_SURFACE")
    assert sp._cache_get_file_state(key) == "CLEAN_NON_SURFACE"

    # Corrupt JSON -> miss
    (cdir / f"{key}.json").write_text("{corrupt", encoding="utf-8")
    assert sp._cache_get_file_state(key) is None

    # Expired TTL -> miss
    (cdir / f"{key}.json").write_text(
        json.dumps({"ts": time.time() - sp.CACHE_TTL_SECONDS - 5, "file_state": "CLEAN_NON_SURFACE"}),
        encoding="utf-8",
    )
    assert sp._cache_get_file_state(key) is None

    # UNREADABLE_OR_TRUNCATED is never cached
    sp._cache_put_file_state(key, "UNREADABLE_OR_TRUNCATED")
    assert sp._cache_get_file_state(key) is None


# ── fetch_pr_changed_files & Diff Fallback ────────────────────────────────────────────────────────


def test_fetch_pr_changed_files_and_diff_truncation():
    # GraphQL missing changeType -> falls back to REST
    def gh_rest_files(args):
        if args[:1] == ["api"] and "--paginate" in args and "/files" in args[1]:
            return json.dumps(
                [
                    {
                        "filename": "docs/moved.md",
                        "previous_filename": "config/surface-manifest.yml",
                        "status": "renamed",
                    }
                ]
            )
        return json.dumps(
            {
                "headRefOid": H1,
                "baseRefName": "main",
                "baseRefOid": B1,
                "changedFiles": 1,
            }
        )

    st, files = sp.fetch_pr_changed_files(
        REPO,
        5,
        head_sha=H1,
        expected_base_ref="main",
        changed_files=1,
        graphql_files=[{"path": "docs/moved.md"}],
        live_head_sha=H1,
        live_base_ref="main",
        gh_text_fn=gh_rest_files,
    )
    assert st == "OK"
    assert files is not None and files[0]["previous_filename"] == "config/surface-manifest.yml"

    # GraphQL-files branch must also run post-fetch TOCTOU re-verify (#4811 P3)
    def _gh_gql_toctou(args):
        if args[:2] == ["pr", "view"]:
            return json.dumps(
                {
                    "headRefOid": H2,
                    "baseRefName": "main",
                    "baseRefOid": B1,
                    "changedFiles": 1,
                }
            )
        raise AssertionError(f"unexpected gh call: {args}")

    st_t, files_t = sp.fetch_pr_changed_files(
        REPO,
        5,
        head_sha=H1,
        expected_base_ref="main",
        changed_files=1,
        graphql_files=[{"path": "README.md", "previousFilename": None}],
        live_head_sha=H1,
        live_base_ref="main",
        gh_text_fn=_gh_gql_toctou,
    )
    assert (st_t, files_t) == ("UNREADABLE", None)

    # Diff missing entries (< changed_files) falls back to REST
    fstate = sp.classify_pr_files_from_diff_or_rest(
        REPO,
        5,
        head_sha=H1,
        expected_base_ref="main",
        changed_files=2,
        diff_text="diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-a\n+b\n",
        baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
        gh_text_fn=lambda args: json.dumps(
            {
                "headRefOid": H1,
                "baseRefName": "main",
                "baseRefOid": B1,
                "changedFiles": 2,
            }
        )
        if args[:2] == ["pr", "view"]
        else json.dumps(
            [
                {"filename": "README.md", "status": "modified"},
                {"filename": "docs/product/mcp-sdk-surface.md", "status": "modified"},
            ]
        ),
    )
    assert fstate == "TOUCHES_BASELINE"

    # >=950KB, >=20000 lines, >=300 files, and 406/error all fall back to REST
    def _mk_rest_gh(count=1, baseline=False):
        def _gh(args):
            if args[:2] == ["pr", "view"]:
                return json.dumps(
                    {
                        "headRefOid": H1,
                        "baseRefName": "main",
                        "baseRefOid": B1,
                        "changedFiles": count,
                    }
                )
            if args[:2] == ["pr", "diff"]:
                raise RuntimeError("HTTP 406: diff too large")
            files_out = [
                {"filename": f"src/f{i}.py", "status": "modified"} for i in range(count)
            ]
            if baseline:
                files_out[0] = {"filename": "config/surface-manifest.yml", "status": "modified"}
            return json.dumps(files_out)

        return _gh

    assert (
        sp.classify_pr_files_from_diff_or_rest(
            REPO,
            5,
            head_sha=H1,
            expected_base_ref="main",
            changed_files=1,
            diff_text=None,
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
            gh_text_fn=_mk_rest_gh(count=1, baseline=True),
        )
        == "TOUCHES_BASELINE"
    )
    assert (
        sp.classify_pr_files_from_diff_or_rest(
            REPO,
            5,
            head_sha=H1,
            expected_base_ref="main",
            changed_files=1,
            diff_text="x" * sp.MAX_DIFF_BYTES,
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
            gh_text_fn=_mk_rest_gh(count=1, baseline=True),
        )
        == "TOUCHES_BASELINE"
    )
    assert (
        sp.classify_pr_files_from_diff_or_rest(
            REPO,
            5,
            head_sha=H1,
            expected_base_ref="main",
            changed_files=1,
            diff_text="\n" * sp.MAX_DIFF_LINES,
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
            gh_text_fn=_mk_rest_gh(count=1, baseline=True),
        )
        == "TOUCHES_BASELINE"
    )
    diff_300 = "".join(
        f"diff --git a/f{i}.py b/f{i}.py\n--- a/f{i}.py\n+++ b/f{i}.py\n@@ -1 +1 @@\n-a\n+b\n"
        for i in range(sp.MAX_DIFF_FILES)
    )
    assert (
        sp.classify_pr_files_from_diff_or_rest(
            REPO,
            5,
            head_sha=H1,
            expected_base_ref="main",
            changed_files=sp.MAX_DIFF_FILES,
            diff_text=diff_300,
            baseline_paths=sp.SURFACE_BASELINE_ALL_DEFAULT,
            gh_text_fn=_mk_rest_gh(count=sp.MAX_DIFF_FILES, baseline=True),
        )
        == "TOUCHES_BASELINE"
    )


# ── row_surface_blocked ───────────────────────────────────────────────────────────────────────────


def test_row_surface_blocked(monkeypatch):
    _clean_env(monkeypatch)
    assert sp.row_surface_blocked({"repo": REPO, "surface_verdict": "PASS"}) is False
    assert sp.row_surface_blocked({"repo": REPO, "surface_verdict": "PARK_HUMAN_BASELINE"}) is True
    assert sp.row_surface_blocked({"repo": REPO, "surface_verdict": "HOLD_INFLIGHT"}) is True
    assert sp.row_surface_blocked({"repo": REPO}) is True
    assert sp.row_surface_blocked({"surface_verdict": "PASS"}) is True  # empty repo fails closed
    assert sp.row_surface_blocked({"repo": "daniel-ospina/agent-infra"}) is False
    assert sp.row_surface_blocked(
        {"repo": REPO, "surface_verdict": "HOLD_MISSING_CHECK", "review_gated": False}
    ) is True


# ── Atomic park_write, Rollback, Locking & Preserve Guards ────────────────────────────────────────


def test_orch_parity_deployed_self_dir_and_cli_flag(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    # Build a fake canonical repo harness dir and a divergent deployed $O dir containing a copy of surface_policy.py
    repo_root = tmp_path / "repo"
    repo_h = repo_root / "scripts" / "orchestrator-harness"
    dep_o = tmp_path / "deployed-O"
    repo_h.mkdir(parents=True)
    dep_o.mkdir(parents=True)
    for fname in sp.ORCH_PARITY_FILES:
        src = SP_PATH.parent / fname
        content = src.read_bytes()
        (repo_h / fname).write_bytes(content)
        (dep_o / fname).write_bytes(content)
    # Diverge one parity file inside deployed $O
    (dep_o / "park-human.sh").write_bytes((repo_h / "park-human.sh").read_bytes() + b"\n# skew\n")

    # Load surface_policy.py directly from deployed $O — must NOT compare $O to itself when AGENT_INFRA_PATH is set
    spec = importlib.util.spec_from_file_location("sp_from_deployed_o", dep_o / "surface_policy.py")
    assert spec is not None and spec.loader is not None
    dep_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(dep_mod)

    monkeypatch.setenv("O", str(dep_o))
    no_pin_home = tmp_path / "no-pin-home"
    no_pin_home.mkdir()
    monkeypatch.setenv("HOME", str(no_pin_home))
    monkeypatch.setenv("AGENT_INFRA_PATH", str(repo_root))
    assert dep_mod.check_orch_harness_parity() is False

    # Even when all 6 files exist inside deployed $O, missing/invalid AGENT_INFRA_PATH must fail closed (#4811 P2)
    monkeypatch.delenv("AGENT_INFRA_PATH", raising=False)
    assert dep_mod.check_orch_harness_parity() is False
    monkeypatch.setenv("AGENT_INFRA_PATH", str(tmp_path / "no-such-repo"))
    assert dep_mod.check_orch_harness_parity() is False
    monkeypatch.setenv("AGENT_INFRA_PATH", str(repo_root))

    # CLI evaluate --enforce-orch-parity must return HOLD_DEPLOY_SKEW against fake gh
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    fake_gh = fake_bin / "gh"
    fake_gh.write_text(
        "#!/usr/bin/env bash\n"
        'args=" $* "\n'
        'case "$1:$2" in\n'
        '  pr:view) printf \'{"headRefOid":"%s","baseRefName":"main","baseRefOid":"%s","changedFiles":1}\\n\' "'
        + H1
        + '" "'
        + B1
        + '" ;;\n'
        '  pr:diff) printf \'diff --git a/tortoise/sdk.py b/tortoise/sdk.py\\n--- a/tortoise/sdk.py\\n+++ b/tortoise/sdk.py\\n@@ -1 +1 @@\\n-a\\n+b\\n\' ;;\n'
        '  api:*) printf \'{"total_count":1,"check_runs":[{"id":1,"name":"surface-guard","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"check_suite":{"id":10}}]}\\n\' ;;\n'
        '  *) exit 1 ;;\n'
        'esac\n',
        encoding="utf-8",
    )
    fake_gh.chmod(0o755)
    env = dict(
        os.environ,
        PATH=f"{fake_bin}:{os.environ['PATH']}",
        O=str(dep_o),
        AGENT_INFRA_PATH=str(repo_root),
        SURFACE_POLICY_CACHE_DIR=str(tmp_path / "cache"),
    )
    r = subprocess.run(
        [
            sys.executable,
            str(dep_o / "surface_policy.py"),
            "evaluate",
            "--enforce-orch-parity",
            "--repo",
            REPO,
            "--pr",
            "12",
            "--head-sha",
            H1,
            "--expected-base-ref",
            "main",
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == "HOLD_DEPLOY_SKEW", r.stdout


def test_park_write_validation_preserve_and_rollback(tmp_path):
    sd = tmp_path / "state"

    # human requires exact 40-char lowercase hex
    with pytest.raises(sp.ConfigError):
        sp.park_write(str(sd), 10, "abc1234", "reason", origin="human")
    with pytest.raises(sp.ConfigError):
        sp.park_write(str(sd), 10, B1.upper(), "reason", origin="human")

    # harness allows short head
    sp.park_write(str(sd), 10, "abc1234", "harness reason", origin="harness")
    assert (sd / "parked-10").read_text() == "abc1234\n"
    assert (sd / "parkorigin-10").read_text() == "abc1234 harness\n"
    assert (sd / "parkreason-10").read_text() == "harness reason\n"

    # human overwrites harness at full head, then --preserve-human blocks harness overwrite
    sp.park_write(str(sd), 10, H1, "human reason", origin="human")
    sp.park_write(str(sd), 10, H1, "harness try", origin="harness", preserve_human=True)
    assert (sd / "parkorigin-10").read_text() == f"{H1} human\n"
    assert (sd / "parkreason-10").read_text() == "human reason\n"

    # Explicit operator human re-park (no preserve_human) updates parkreason at same head;
    # automated PARK_HUMAN_* calls pass preserve_human=True so they never clobber it (#4811 R5).
    sp.park_write(str(sd), 10, H1, "updated human reason", origin="human")
    assert (sd / "parkorigin-10").read_text() == f"{H1} human\n"
    assert (sd / "parkreason-10").read_text() == "updated human reason\n"
    assert (sd / "parked-10").read_text() == f"{H1}\n"
    sp.park_write(
        str(sd),
        10,
        H1,
        "surface-policy: PARK_HUMAN_BASELINE",
        origin="human",
        preserve_human=True,
    )
    assert (sd / "parkreason-10").read_text() == "updated human reason\n"

    # preserve_existing_reason: preserves unattributed/human reason without stamping parkorigin
    sd2 = tmp_path / "state2"
    sd2.mkdir()
    (sd2 / "parkreason-7").write_text("human note\n", encoding="utf-8")
    sp.park_write(str(sd2), 7, H1, "rail cap", origin="harness", preserve_existing_reason=True)
    assert (sd2 / "parked-7").read_text() == f"{H1}\n"
    assert (sd2 / "parkreason-7").read_text() == "human note\n"
    assert not (sd2 / "parkorigin-7").exists()

    # Prior harness rail-cap park at H1 followed by H2 with preserve_existing_reason=True must
    # refresh all three files so parkorigin never stays stuck at "<H1> harness" (#4811 P2).
    sd2b = tmp_path / "state2b"
    sp.park_write(str(sd2b), 8, H1, f"rail refused 3 time(s) at head={H1}", origin="harness")
    sp.park_write(
        str(sd2b),
        8,
        H2,
        f"rail refused 3 time(s) at head={H2}",
        origin="harness",
        preserve_human=True,
        preserve_existing_reason=True,
    )
    assert (sd2b / "parked-8").read_text() == f"{H2}\n"
    assert (sd2b / "parkorigin-8").read_text() == f"{H2} harness\n"
    assert (sd2b / "parkreason-8").read_text() == f"rail refused 3 time(s) at head={H2}\n"

    # Prior human park at H1 followed by H2 with preserve_existing_reason=True keeps human reason & origin.
    sd2c = tmp_path / "state2c"
    sp.park_write(str(sd2c), 9, H1, "human hold at H1", origin="human")
    sp.park_write(
        str(sd2c),
        9,
        H2,
        f"rail refused 3 time(s) at head={H2}",
        origin="harness",
        preserve_human=True,
        preserve_existing_reason=True,
    )
    assert (sd2c / "parked-9").read_text() == f"{H2}\n"
    assert (sd2c / "parkorigin-9").read_text() == f"{H1} human\n"
    assert (sd2c / "parkreason-9").read_text() == "human hold at H1\n"

    # Rollback on write 2 failure (_was_parked_at_head=1): stray dir at parkorigin-20
    sd3 = tmp_path / "state3"
    sd3.mkdir()
    (sd3 / "parkreason-20").write_text("old reason\n", encoding="utf-8")
    (sd3 / "parked-20").write_text(f"{H1}\n", encoding="utf-8")
    (sd3 / "parkorigin-20").mkdir()
    with pytest.raises(OSError):
        sp.park_write(str(sd3), 20, H1, "new reason", origin="harness")
    assert (sd3 / "parkreason-20").read_text() == "old reason\n"
    assert (sd3 / "parked-20").read_text() == f"{H1}\n"
    assert (sd3 / "parkorigin-20").is_dir()

    # Rollback on write 3 failure (_was_parked_at_head=0): stray dir at parked-30
    sd4 = tmp_path / "state4"
    sd4.mkdir()
    (sd4 / "parked-30").mkdir()
    with pytest.raises(OSError):
        sp.park_write(str(sd4), 30, H1, "new reason", origin="human")
    assert not (sd4 / "parkreason-30").exists()
    assert not (sd4 / "parkorigin-30").exists()
    assert (sd4 / "parked-30").is_dir()

    # Rollback preserves pre-existing symlink and O_NOFOLLOW never mutates symlink target bytes
    sd_sym = tmp_path / "state_sym"
    sd_sym.mkdir()
    target = tmp_path / "sym_target"
    target.write_text("keep\n", encoding="utf-8")
    (sd_sym / "parkreason-50").symlink_to(target)
    with pytest.raises(OSError):
        sp.park_write(str(sd_sym), 50, H1, "new reason", origin="human")
    assert (sd_sym / "parkreason-50").is_symlink()
    assert target.read_text(encoding="utf-8") == "keep\n"
    assert not (sd_sym / "parkorigin-50").exists()
    assert not (sd_sym / "parked-50").exists()

    target2 = tmp_path / "sym_target2"
    target2.write_text("keep2\n", encoding="utf-8")
    (sd_sym / "parked-51").symlink_to(target2)
    with pytest.raises(OSError):
        sp.park_write(str(sd_sym), 51, H1, "new reason 2", origin="human")
    assert (sd_sym / "parked-51").is_symlink()
    assert target2.read_text(encoding="utf-8") == "keep2\n"
    assert not (sd_sym / "parkreason-51").exists()
    assert not (sd_sym / "parkorigin-51").exists()

    # Rollback on chmod 444 write-2 failure (non-root)
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        sd5 = tmp_path / "state5"
        sd5.mkdir()
        (sd5 / "parkreason-40").write_text("prior reason\n", encoding="utf-8")
        (sd5 / "parkorigin-40").write_text(f"{H1} harness\n", encoding="utf-8")
        (sd5 / "parked-40").write_text(f"{H1}\n", encoding="utf-8")
        os.chmod(sd5 / "parkorigin-40", 0o444)
        try:
            with pytest.raises(PermissionError):
                sp.park_write(str(sd5), 40, H2, "updated reason", origin="human")
            assert (sd5 / "parkreason-40").read_text() == "prior reason\n"
            assert (sd5 / "parkorigin-40").read_text() == f"{H1} harness\n"
            assert (sd5 / "parked-40").read_text() == f"{H1}\n"
        finally:
            os.chmod(sd5 / "parkorigin-40", 0o644)


def test_park_write_concurrent_lock(tmp_path):
    sd = tmp_path / "state"

    def worker(i: int):
        sp.park_write(str(sd), 99, H1, f"reason-{i}", origin="harness")

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        list(ex.map(worker, range(16)))
    assert (sd / "parked-99").read_text() == f"{H1}\n"
    assert (sd / "parkorigin-99").read_text() == f"{H1} harness\n"
    assert (sd / "parkreason-99").read_text().startswith("reason-")


# ── ensure_auto_disabled & CLI Contract ───────────────────────────────────────────────────────────


def test_ensure_auto_disabled():
    calls = []

    def gh_null(args):
        calls.append(args)
        return json.dumps({"autoMergeRequest": None})

    sp.ensure_auto_disabled(REPO, 1, gh_text_fn=gh_null)
    assert len(calls) == 1

    calls.clear()
    state = {"amr": {"enabledAt": "2026-12-18T00:00:00Z"}}

    def gh_dis(args):
        calls.append(args)
        if "--disable-auto" in args:
            state["amr"] = None
            return ""
        return json.dumps({"autoMergeRequest": state["amr"]})

    sp.ensure_auto_disabled(REPO, 1, gh_text_fn=gh_dis)
    assert any("--disable-auto" in c for c in calls)

    def gh_stuck(args):
        if "--disable-auto" in args:
            return ""
        return json.dumps({"autoMergeRequest": {"enabledAt": "2026-12-18T00:00:00Z"}})

    with pytest.raises(RuntimeError):
        sp.ensure_auto_disabled(REPO, 1, gh_text_fn=gh_stuck)


def test_cli_contracts(tmp_path):
    # Empty --head-sha rejected with rc=2
    p = subprocess.run(
        [
            sys.executable,
            str(SP_PATH),
            "evaluate",
            "--repo",
            REPO,
            "--pr",
            "1",
            "--head-sha",
            "",
        ],
        capture_output=True,
        text=True,
    )
    assert p.returncode == 2
    assert "CONFIG ERROR" in p.stderr

    # matches-guard exact final segment (0=MATCH, CLI_EXIT_NO=10=NOMATCH, 2=ConfigError)
    p_hit = subprocess.run(
        [sys.executable, str(SP_PATH), "matches-guard", "--name", "ci / surface-guard"],
        capture_output=True,
        text=True,
    )
    assert p_hit.returncode == 0
    assert p_hit.stdout.strip() == "MATCH"
    p_miss = subprocess.run(
        [sys.executable, str(SP_PATH), "matches-guard", "--name", "surface-guard-extra"],
        capture_output=True,
        text=True,
    )
    assert p_miss.returncode == sp.CLI_EXIT_NO == 10
    assert p_miss.stdout.strip() == "NOMATCH"
    bad_mg_env = dict(os.environ, SURFACE_GUARD_NAME="ci/")
    p_mg_err = subprocess.run(
        [sys.executable, str(SP_PATH), "matches-guard", "--name", "surface-guard"],
        capture_output=True,
        text=True,
        env=bad_mg_env,
    )
    assert p_mg_err.returncode == 2
    assert "CONFIG ERROR" in p_mg_err.stderr

    # is-active (0=ACTIVE, CLI_EXIT_NO=10=INACTIVE, 2=ConfigError)
    p_act = subprocess.run(
        [sys.executable, str(SP_PATH), "is-active", "--repo", REPO],
        capture_output=True,
        text=True,
    )
    assert p_act.returncode == 0
    assert p_act.stdout.strip() == "ACTIVE"
    p_inact = subprocess.run(
        [sys.executable, str(SP_PATH), "is-active", "--repo", "daniel-ospina/agent-infra"],
        capture_output=True,
        text=True,
    )
    assert p_inact.returncode == sp.CLI_EXIT_NO == 10
    assert p_inact.stdout.strip() == "INACTIVE"
    p_act_err = subprocess.run(
        [sys.executable, str(SP_PATH), "is-active", "--repo", ""],
        capture_output=True,
        text=True,
    )
    assert p_act_err.returncode == 2
    assert "CONFIG ERROR" in p_act_err.stderr

    # park-write CLI
    sd = tmp_path / "cli-state"
    p_pw = subprocess.run(
        [
            sys.executable,
            str(SP_PATH),
            "park-write",
            "--state-dir",
            str(sd),
            "--pr",
            "12",
            "--head",
            H1,
            "--reason",
            "cli test",
            "--origin",
            "human",
        ],
        capture_output=True,
        text=True,
    )
    assert p_pw.returncode == 0
    assert (sd / "parkorigin-12").read_text() == f"{H1} human\n"

    # resolve-park-state-dir respects PARK_STATE_DIR
    env = dict(os.environ)
    env["PARK_STATE_DIR"] = str(sd)
    p_dir = subprocess.run(
        [sys.executable, str(SP_PATH), "resolve-park-state-dir"],
        capture_output=True,
        text=True,
        env=env,
    )
    assert p_dir.returncode == 0
    assert p_dir.stdout.strip() == str(sd)


def test_audit_fixes_unregistered_load_gql_failure_and_eff_head(monkeypatch, tmp_path):
    _clean_env(monkeypatch)
    # 1. Load under arbitrary unregistered name (no sys.modules[__name__] KeyError)
    spec = importlib.util.spec_from_file_location("sp_custom_alias", SP_PATH)
    assert spec is not None and spec.loader is not None
    alt = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(alt)
    monkeypatch.setenv("O", str(tmp_path / "missing-o"))
    assert alt.check_orch_harness_parity(repo_harness_dir=tmp_path) is False
    monkeypatch.setattr(alt, "resolve_orch_dir", lambda: "")
    assert alt.check_orch_harness_parity(repo_harness_dir=tmp_path) is True

    # 2. Confirmed GraphQL COMPLETED_NON_SUCCESS preserved when REST fallback errors / returns empty
    def gh_fail(_args):
        raise RuntimeError("502 Bad Gateway")

    gql_fail_plus_missing_suite = [
        _gql_run(run_id=1, suite_id=None, conclusion="FAILURE"),
        _gql_run(run_id=2, suite_id=100, conclusion="SUCCESS"),
    ]
    assert (
        sp.fetch_and_classify_surface_guard(
            REPO,
            H1,
            file_state="TOUCHES_CODE_ONLY",
            rollup=gql_fail_plus_missing_suite,
            gh_text_fn=gh_fail,
        )
        == "COMPLETED_NON_SUCCESS"
    )

    # 3. eff_head/cur_live_base forwarded into classify_pr_files_from_diff_or_rest even when caller omitted them
    monkeypatch.setenv("SURFACE_POLICY_CACHE_DIR", str(tmp_path / "cache"))
    calls = []

    def gh_toctou(args):
        calls.append(args)
        if args[:2] == ["pr", "view"]:
            # First view returns H1/main; post-diff view simulates force-push to H2!
            head_val = H1 if len([c for c in calls if c[:2] == ["pr", "view"]]) == 1 else H2
            return json.dumps(
                {
                    "headRefOid": head_val,
                    "baseRefName": "main",
                    "baseRefOid": B1,
                    "changedFiles": 1,
                }
            )
        if args[:2] == ["pr", "diff"]:
            return (
                "diff --git a/README.md b/README.md\n"
                "--- a/README.md\n"
                "+++ b/README.md\n"
                "@@ -1 +1 @@\n-a\n+b\n"
            )
        if args[:1] == ["api"] and "check-runs" in args[1]:
            return json.dumps({"total_count": 1, "check_runs": [_rest_run(conclusion="success")]})
        raise AssertionError(f"unexpected gh args: {args}")

    v, g, f = sp.evaluate_surface_policy(REPO, 77, gh_text_fn=gh_toctou)
    assert (v, g, f) == ("HOLD_UNREADABLE_FILES", "SUCCESS", "UNREADABLE_OR_TRUNCATED")


def test_orch_parity_farm_layout_and_harness_pin_file(monkeypatch, tmp_path):
    """PR 2 (#4747): farm-loaded surface_policy.py resolves complete parity source via pin/env."""
    _clean_env(monkeypatch)
    monkeypatch.delenv("AGENT_INFRA_PATH", raising=False)

    farm_h = tmp_path / "farm" / "scripts" / "orchestrator-harness"
    dep_o = tmp_path / "deployed-O"
    pin_repo = tmp_path / "pin-repo"
    pin_h = pin_repo / "scripts" / "orchestrator-harness"
    fake_home = tmp_path / "home"
    farm_h.mkdir(parents=True)
    dep_o.mkdir(parents=True)
    pin_h.mkdir(parents=True)
    fake_home.mkdir(parents=True)

    # Canonical pin and deployed $O carry all 6 ORCH_PARITY_FILES; farm carries only 2 (production layout).
    saved_bytes = {}
    for fname in sp.ORCH_PARITY_FILES:
        content = (SP_PATH.parent / fname).read_bytes()
        saved_bytes[fname] = content
        (pin_h / fname).write_bytes(content)
        (dep_o / fname).write_bytes(content)
    for fname in ("surface_policy.py", "auto-rail.sh"):
        (farm_h / fname).write_bytes(saved_bytes[fname])

    spec = importlib.util.spec_from_file_location("sp_from_farm", farm_h / "surface_policy.py")
    assert spec is not None and spec.loader is not None
    farm_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(farm_mod)

    monkeypatch.setenv("O", str(dep_o))
    monkeypatch.setenv("HOME", str(fake_home))

    # 1. Explicit HARNESS_PIN_FILE pointing directly to canonical harness dir -> PASS.
    pin_file = tmp_path / "custom.harness-path"
    pin_file.write_text(f"{pin_h}\n", encoding="utf-8")
    monkeypatch.setenv("HARNESS_PIN_FILE", str(pin_file))
    assert farm_mod.check_orch_harness_parity() is True
    assert farm_mod.apply_orch_parity_gate(REPO, "PASS") == "PASS"

    # 2. Default $HOME/.harness-path pointing to repo root (nested scripts/orchestrator-harness)
    #    with leading/trailing whitespace, CR, and diagnostic second line -> PASS.
    monkeypatch.delenv("HARNESS_PIN_FILE", raising=False)
    (fake_home / ".harness-path").write_bytes(f"  {pin_repo}  \r\n# diagnostic line\n".encode("utf-8"))
    assert farm_mod.check_orch_harness_parity() is True

    # 3. Skew in a non-farmed file inside $O (park-human.sh) -> HOLD_DEPLOY_SKEW.
    (dep_o / "park-human.sh").write_bytes(saved_bytes["park-human.sh"] + b"\n# drift\n")
    assert farm_mod.check_orch_harness_parity() is False
    assert farm_mod.apply_orch_parity_gate(REPO, "PASS") == "HOLD_DEPLOY_SKEW"
    (dep_o / "park-human.sh").write_bytes(saved_bytes["park-human.sh"])

    # 4. Skew in farmed surface_policy.py itself vs canonical pin -> fail closed even if $O matches pin.
    (farm_h / "surface_policy.py").write_bytes(saved_bytes["surface_policy.py"] + b"\n# farm drift\n")
    assert farm_mod.check_orch_harness_parity() is False
    (farm_h / "surface_policy.py").write_bytes(saved_bytes["surface_policy.py"])

    # 5. HARNESS_PIN_FILE pointing to $O (self-comparison) -> fail closed.
    pin_file.write_text(f"{dep_o}\n", encoding="utf-8")
    monkeypatch.setenv("HARNESS_PIN_FILE", str(pin_file))
    assert farm_mod.check_orch_harness_parity() is False

    # 6. Relative path in HARNESS_PIN_FILE -> fail closed.
    pin_file.write_text("scripts/orchestrator-harness\n", encoding="utf-8")
    assert farm_mod.check_orch_harness_parity() is False

    # 7. Authoritative $HOME/.harness-path wins over a stale AGENT_INFRA_PATH checkout (#4828 R8).
    stale_repo = tmp_path / "stale-repo"
    stale_h = stale_repo / "scripts" / "orchestrator-harness"
    stale_h.mkdir(parents=True)
    for fname in sp.ORCH_PARITY_FILES:
        (stale_h / fname).write_bytes(saved_bytes[fname])
    (stale_h / "park-human.sh").write_bytes(saved_bytes["park-human.sh"] + b"\n# stale checkout\n")
    monkeypatch.delenv("HARNESS_PIN_FILE", raising=False)
    monkeypatch.setenv("AGENT_INFRA_PATH", str(stale_repo))
    assert farm_mod.check_orch_harness_parity() is True

    # Empty-but-set HARNESS_PIN_FILE behaves identically to unset (still reads $HOME/.harness-path).
    monkeypatch.setenv("HARNESS_PIN_FILE", "")
    assert farm_mod.check_orch_harness_parity() is True
    monkeypatch.delenv("HARNESS_PIN_FILE", raising=False)

    # 8. Present-but-broken $HOME/.harness-path fails closed even when AGENT_INFRA_PATH is valid.
    monkeypatch.setenv("AGENT_INFRA_PATH", str(pin_repo))
    (fake_home / ".harness-path").write_text(f"{tmp_path / 'missing-pin'}\n", encoding="utf-8")
    assert farm_mod.check_orch_harness_parity() is False
    (fake_home / ".harness-path").write_text(f"{dep_o}\n", encoding="utf-8")
    assert farm_mod.check_orch_harness_parity() is False

    # 9. macOS launchd TCC PermissionError on AGENT_INFRA_PATH never blocks valid $HOME/.harness-path.
    (fake_home / ".harness-path").write_bytes(f"  {pin_repo}  \r\n# diagnostic line\n".encode("utf-8"))
    tcc_repo = tmp_path / "tcc-repo"
    real_stat = os.stat

    def _tcc_stat(path, *args, **kwargs):
        if str(path).startswith(str(tcc_repo)):
            raise PermissionError(1, "Operation not permitted", str(path))
        return real_stat(path, *args, **kwargs)

    monkeypatch.setattr(farm_mod.os, "stat", _tcc_stat)
    monkeypatch.setenv("AGENT_INFRA_PATH", str(tcc_repo))
    assert farm_mod.check_orch_harness_parity() is True

    # 10. With no $HOME/.harness-path present, AGENT_INFRA_PATH fallback handles valid/missing/relative.
    (fake_home / ".harness-path").unlink()
    monkeypatch.setattr(farm_mod.os, "stat", real_stat)
    monkeypatch.setenv("AGENT_INFRA_PATH", str(pin_repo))
    assert farm_mod.check_orch_harness_parity() is True
    monkeypatch.setenv("AGENT_INFRA_PATH", str(tmp_path / "no-such-repo"))
    assert farm_mod.check_orch_harness_parity() is False
    monkeypatch.chdir(pin_repo.parent)
    monkeypatch.setenv("AGENT_INFRA_PATH", pin_repo.name)
    assert (Path(pin_repo.name) / "scripts" / "orchestrator-harness" / "surface_policy.py").is_file()
    assert farm_mod.check_orch_harness_parity() is False


def test_default_gh_text_detaches_stdin(monkeypatch):
    """#5095: _default_gh_text must pass stdin=subprocess.DEVNULL so gh shims never drain caller loops."""
    captured = {}

    class _FakeProc:
        returncode = 0
        stdout = "ok"
        stderr = ""

    def _fake_run(cmd, **kwargs):
        captured["cmd"] = cmd
        captured["kwargs"] = kwargs
        return _FakeProc()

    monkeypatch.setattr(sp.subprocess, "run", _fake_run)
    assert sp._default_gh_text(["pr", "view", "1"]) == "ok"
    assert captured["kwargs"].get("stdin") is sp.subprocess.DEVNULL

