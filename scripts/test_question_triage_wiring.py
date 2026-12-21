"""Wiring tests for the passive owner-question safety net (#4897).

Pins:
  * `tools/fleet/triage.py` exposes `ask_signal` / `ask_signal_detail` through the shared
    `question_triage` module (trivial -> not-asked / auto-continue; opaque -> asked + 3-part AX
    refusal; real ask stays asked; mechanical fallback when the module is absent).
  * `scripts/turn-end.py` `route_gate` uses that net: trivial asks route `idle-continue`,
    opaque asks route `user-question`/subcase `opaque` without sending "continue".
  * `scripts/ask-owner.py` is marked deprecated and points at `orchestrator:owner_question`.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.dirname(_HERE)


def _load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _no_key(monkeypatch, tmp_path):
    monkeypatch.delenv("TYPESAFE_API_KEY", raising=False)
    monkeypatch.delenv("JEV_API_KEY", raising=False)
    monkeypatch.delenv("ORCH_QUESTION_FALLBACK_URL", raising=False)
    monkeypatch.delenv("CELL_HOME", raising=False)
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "receipts"))


def _session(tmp_path, text):
    path = tmp_path / "session.jsonl"
    with open(path, "w") as fh:
        fh.write(json.dumps({"type": "message", "message": {
            "role": "user", "content": "go"}}) + "\n")
        fh.write(json.dumps({"type": "message", "message": {
            "role": "assistant", "stopReason": "stop",
            "content": [{"type": "text", "text": text}]}}) + "\n")
    return str(path)


def test_ask_signal_trivial_real_and_opaque(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    triage = _load(os.path.join(_ROOT, "tools", "fleet", "triage.py"), "fleet_triage_wiring")

    # Trivial ask -> auto-continue (not a question for the owner)
    assert triage.ask_signal("Should I continue with the next step?") == triage.NOT_ASKED
    # Genuine question -> asked
    assert triage.ask_signal("Which onboarding copy should we use for the launch?") == triage.ASKED
    # Opaque ask -> asked, with the 3-part AX refusal attached
    detail = triage.ask_signal_detail("issue 1234 blocked, I recommend option B")
    assert detail["ask_signal"] == triage.ASKED
    assert detail["opaque"] is True
    refusal = detail["refusal"]
    assert refusal["refused"] is True
    assert refusal["exact_failures"] and refusal["exact_fix"]
    # Empty tail -> unread, never not-asked
    assert triage.ask_signal("") == triage.UNREAD
    # Mixed trivial+question and guarded asks are never downgraded to not-asked
    mixed = "Please fix the lint error. Should we migrate the database to Postgres or SQLite?"
    assert triage.ask_signal(mixed) == triage.ASKED
    assert triage.ask_signal("Should I continue with the UI change?") == triage.ASKED
    guarded_statement = "We should change the ontology to merge these two entity types"
    gd = triage.ask_signal_detail(guarded_statement)
    assert gd["ask_signal"] == triage.ASKED and gd["human_gate"] is True, gd


def test_ask_signal_mechanical_fallback_when_module_absent(monkeypatch):
    triage = _load(os.path.join(_ROOT, "tools", "fleet", "triage.py"), "fleet_triage_fallback")
    monkeypatch.setattr(triage, "question_triage_module", lambda: None)
    assert triage.ask_signal("Should I merge?", context="") == triage.ASKED
    assert triage.ask_signal("Landed it; tests green.") == triage.NOT_ASKED


def test_turn_end_route_gate_uses_passive_net(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    # turn-end imports `triage` from $SCRIPTS/fleet; point that import at THIS checkout's copy
    # (earlier tests may already have imported the installed copy under the bare name `triage`).
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    _load(os.path.join(repo_fleet, "triage.py"), "triage")
    te = _load(os.path.join(_ROOT, "scripts", "turn-end.py"), "turn_end_wiring")
    row = {"lane": "L", "verdict": "WIP-IDLE", "sid": None, "ws": "ws", "cwd": "/tmp"}

    may_trivial, r_trivial = te.route_gate(row, _session(tmp_path, "Should I continue with the next step?"))
    assert may_trivial is True and r_trivial.route == "idle-continue", r_trivial

    may_opaque, r_opaque = te.route_gate(row, _session(tmp_path, "issue 1234 blocked, I recommend option B"))
    assert may_opaque is False
    assert r_opaque.route == "user-question" and r_opaque.subcase == "opaque", r_opaque
    assert "refused=true" in r_opaque.reason and "exact_fix=" in r_opaque.reason, r_opaque

    may_real, r_real = te.route_gate(row, _session(tmp_path, "Which onboarding copy should we use?"))
    assert may_real is False and r_real.route == "user-question" and r_real.subcase == "", r_real


def test_completed_reports_are_not_misread_as_asks(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    triage = _load(os.path.join(_ROOT, "tools", "fleet", "triage.py"), "fleet_triage_reports")
    for report in (
        "Merged the fix; the error message now mentions the recommended option.",
        "Landed the onboarding copy; chose which variant to ship.",
        "Landed scripts/ask-owner.py; tests green.",
        "Done — updated the docs in docs/ops/owner-question.md and the tests are green.",
    ):
        d = triage.ask_signal_detail(report)
        assert d["ask_signal"] == triage.NOT_ASKED, (report, d)
    # the guarded declarative question still asks
    for ask in ("We should change the ontology to merge these two entity types",
                "Approve the new UX copy variant.",
                "Recommend an option for the UX copy.",
                "We need you to approve the UX copy."):
        d = triage.ask_signal_detail(ask)
        assert d["ask_signal"] == triage.ASKED, (ask, d)
    # degraded completed reports with a blocked/option reference are NOT asks/bounces
    for report in (
        "Fixed the blocked migration; tests green. See scripts/foo.py.",
        "Landed the fix for the blocked deploy; logs in docs/ops/owner-question.md.",
        "Merged the PR; chose Option A after benchmarking. See #1234.",
        "Blocked on the migration, fixed it. See docs/ops/owner-question.md.",
        "I was blocked on the review; it is done now. See docs/ops/owner-question.md.",
        "The bench results recommend that we keep Option A. See docs/ops/owner-question.md.",
        "Option A won after benchmarking. See #1234.",
    ):
        d = triage.ask_signal_detail(report)
        assert d["ask_signal"] == triage.NOT_ASKED, (report, d)
    # genuine degraded opaque asks are still ASKED (and carry the bounce refusal)
    for opaque in (
        "issue 1234 blocked, I recommend option B",
        "issue 1234 blocked, we recommend option B",
        "issue 1234 is blocked on option A vs option B",
        "issue 1234 blocked on the choice between A and B",
        "issue 1234 blocked, this needs a choice between A and B",
        "PR #4897 needs a choice, choose option A or B",
        "See #1610 and pick option B",
        "ticket #4166 blocked, go with option A",
    ):
        d = triage.ask_signal_detail(opaque)
        assert d["ask_signal"] == triage.ASKED and d["opaque"] is True, (opaque, d)
        assert d["refusal"]["refused"] is True


def test_passive_net_verdict_reaches_lane_route_evidence(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    _load(os.path.join(repo_fleet, "triage.py"), "triage")
    lr = _load(os.path.join(_ROOT, "scripts", "lane-route.py"), "lane_route_wiring")
    path = _session(tmp_path, "We should change the ontology to merge these two entity types")
    monkeypatch.setattr(lr.liveness, "session_file_for",
                        lambda sid, cwd: path if sid == "s1" else None)
    row = {"lane": "L", "verdict": "WIP-IDLE", "sid": "s1", "ws": "ws", "cwd": "/tmp"}
    ev, _extra = lr.evidence_for(row, read_text=True)
    route = lr.triage.route(ev)
    assert route.route == "user-question", route
    # and a completed report stays idle-continue (no silent route mismatch)
    report_dir = tmp_path / "report"
    report_dir.mkdir()
    path2 = _session(report_dir, "Landed scripts/ask-owner.py; tests green.")
    monkeypatch.setattr(lr.liveness, "session_file_for", lambda sid, cwd: path2)
    ev2, _ = lr.evidence_for(row, read_text=True)
    assert lr.triage.route(ev2).route == "idle-continue"


def test_ask_owner_is_deprecated_toward_owner_question(monkeypatch, capsys):
    ao = _load(os.path.join(_ROOT, "scripts", "ask-owner.py"), "ask_owner_deprecated")
    assert "DEPRECATED" in (ao.__doc__ or "").upper()
    assert "owner_question" in (ao.__doc__ or "")
    assert hasattr(ao, "DEPRECATION_NOTICE")
    assert "owner_question" in ao.DEPRECATION_NOTICE
    monkeypatch.delenv("ASK_OWNER_SILENCE_DEPRECATION", raising=False)
    assert ao.main([]) == 2
    assert "DEPRECATED" in capsys.readouterr().err
