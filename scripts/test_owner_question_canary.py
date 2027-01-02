#!/usr/bin/env python3
"""Unit and E2E tests for tools/fleet/owner_question_canary.py (#5170)."""

from __future__ import annotations

import importlib.util
import json
import stat
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CANARY_PY = REPO / "tools" / "fleet" / "owner_question_canary.py"


def _load_canary():
    spec = importlib.util.spec_from_file_location("owner_question_canary_test", CANARY_PY)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


canary = _load_canary()


def test_5170_synthetic_only_passes_and_writes_0600_state(tmp_path, capsys):
    state_file = tmp_path / "canary-state.json"
    log_file = tmp_path / "canary.log"
    rc = canary.main([
        "--synthetic-only",
        "--json",
        "--state-file", str(state_file),
        "--log-file", str(log_file),
    ])
    assert rc == 0
    out = json.loads(capsys.readouterr().out)
    assert out["ok"] is True
    assert out["status"] == "ok"
    assert out["live"] is None
    checks = out["synthetic"]["checks"]
    assert set(checks.keys()) == {
        "triage_phone_brief",
        "watcher_dedupe_webhook_reply_unpin",
        "provider_stop_hooks_and_telemetry",
    }
    assert all(c["ok"] is True for c in checks.values()), checks
    assert stat.S_IMODE(state_file.stat().st_mode) == 0o600
    assert stat.S_IMODE(log_file.stat().st_mode) == 0o600
    raw = state_file.read_text() + log_file.read_text()
    for forbidden in ("fleet-owner-questions", "a9d725ae", "dcd7aa17", "T3_MCP_BEARER_TOKEN"):
        assert forbidden not in raw


def test_5170_live_suite_passes_with_healthy_watcher_hooks_and_cells():
    def fake_runner(argv, timeout=20.0):
        joined = " ".join(argv)
        if "owner_question_watch.py" in joined:
            return 0, json.dumps({
                "healthy": True,
                "last_poll_status": "ok",
                "last_inbox_status": "ok",
            }), ""
        if "antigravity_owner_question_hook.py" in joined:
            return 0, json.dumps({
                "ok": True,
                "execution": "observed",
                "execution_detail": {"status": "observed"},
            }), ""
        if "codex_owner_question_hook.py" in joined:
            return 0, json.dumps({
                "ok": True,
                "execution": "observed",
                "execution_detail": {"status": "observed"},
                "all_trusted": False,
            }), ""
        if "environment" in argv and "list" in argv:
            return 0, json.dumps([
                {"label": "pi-cell-1", "status": "reachable"},
                {"label": "pi-cell-2", "status": "reachable"},
            ]), ""
        return 1, "", "unexpected command"

    res = canary.run_live_suite(
        expected_cells=["pi-cell-1", "pi-cell-2"],
        runner=fake_runner,
        t3_bin="/fake/t3",
    )
    assert res["ok"] is True, res
    assert res["unmeasured"] is False
    assert res["checks"]["cell_links"]["reachable"] == ["pi-cell-1", "pi-cell-2"]
    assert any("all_trusted=false" in w for w in res["warnings"])


def test_5170_live_suite_fails_loudly_on_missing_cell_and_exit_1(tmp_path, monkeypatch, capsys):
    def fake_runner(argv, timeout=20.0):
        joined = " ".join(argv)
        if "owner_question_watch.py" in joined:
            return 0, json.dumps({"healthy": True, "last_poll_status": "ok", "last_inbox_status": "ok"}), ""
        if "hook.py" in joined:
            return 0, json.dumps({"ok": True, "execution": "observed", "execution_detail": {}}), ""
        if "environment" in argv:
            return 0, json.dumps([{"label": "pi-cell-2", "status": "reachable"}]), ""
        return 1, "", "unexpected"

    monkeypatch.setattr(canary, "_default_runner", fake_runner)
    monkeypatch.setattr(canary, "_find_t3_bin", lambda: "/fake/t3")
    rc = canary.main([
        "--live-only",
        "--json",
        "--expected-cells", "pi-cell-1,pi-cell-2",
        "--no-state",
    ])
    assert rc == 1
    out = json.loads(capsys.readouterr().out)
    assert out["ok"] is False
    assert out["status"] == "fail"
    assert out["live"]["checks"]["cell_links"]["missing"] == ["pi-cell-1"]
    assert any("unlinked=pi-cell-1" in f for f in out["failures"])


def test_5170_live_suite_timeout_returns_unmeasured_exit_3(tmp_path, monkeypatch, capsys):
    def timeout_runner(argv, timeout=20.0):
        return 124, "", "timeout"

    monkeypatch.setattr(canary, "_default_runner", timeout_runner)
    monkeypatch.setattr(canary, "_find_t3_bin", lambda: "/fake/t3")
    rc = canary.main([
        "--live-only",
        "--json",
        "--expected-cells", "pi-cell-1",
        "--no-state",
    ])
    assert rc == 3
    out = json.loads(capsys.readouterr().out)
    assert out["ok"] is False
    assert out["status"] == "unmeasured"
    assert out["live"]["unmeasured"] is True
