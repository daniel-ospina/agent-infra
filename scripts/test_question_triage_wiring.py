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
    for var in ("T3CODE_THREAD_ID", "T3_THREAD_ID", "T3_MCP_URL", "T3_MCP_BEARER_TOKEN"):
        monkeypatch.delenv(var, raising=False)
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


# ── turn-end fail-loud human-gate audit (#4962) ──────────────────────────────────────────────

class _AuditT3Client:
    def __init__(self, state_by_thread):
        self.state_by_thread = state_by_thread
        self.calls = []

    def context(self):
        return {"thread_id": "", "in_t3_thread": False, "mcp_configured": True}

    def organize(self, action, thread_id=None):
        self.calls.append((action, thread_id))
        return {}

    def thread_pinned(self, thread_id):
        self.calls.append(("probe", thread_id))
        val = self.state_by_thread.get(thread_id, "MISSING")
        if val == "MISSING":
            return None, "thread %s not found in local T3 thread list" % thread_id
        if val == "ERROR":
            return None, "local T3 unreachable: connection refused"
        return bool(val), None


def _load_turn_end_audit(monkeypatch):
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_audit_wiring")
    qt = triage.question_triage_module()
    te = _load(os.path.join(_ROOT, "scripts", "turn-end.py"), "turn_end_audit_wiring")
    monkeypatch.setattr(te, "_load_question_triage_for_audit", lambda: qt)
    return te, qt


def _open_gate(store, rid, thread_id="mcp:22222222-2222-2222-2222-222222222222", **extra):
    fields = {"receipt_id": rid, "state": "OPEN", "human_gate": True,
              "brief_submitted": True, "brief_text": "brief text",
              "t3_thread_id": thread_id, "lane_id": "lane-1",
              "issue_ref": "agent-infra#4962"}
    fields.update(extra)
    return store.create(fields)


def test_turn_end_human_gate_audit_passes_when_pinned(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    te, qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    logs = []
    monkeypatch.setattr(te, "log", logs.append)
    store = qt.ReceiptStore()
    _open_gate(store, "r-ok", thread_id="mcp:ok")
    res = te.check_open_human_gates(t3_client=_AuditT3Client({"mcp:ok": True}))
    assert res["ok"] is True and res["checked"] == 1 and res["violations"] == [], res
    assert not any("ERR HUMAN-GATE" in line for line in logs), logs
    assert not (tmp_path / "state" / "human-gate-unpinned.json").exists()


def test_turn_end_human_gate_audit_fails_loud_on_unpinned_or_unconfirmed(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    te, qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    logs = []
    monkeypatch.setattr(te, "log", logs.append)
    store = qt.ReceiptStore()
    _open_gate(store, "r-unpinned", thread_id="mcp:unpinned")
    _open_gate(store, "r-error", thread_id="mcp:error")
    # A Stage 1 triage receipt is OPEN + human_gate=true but not a posted brief.
    store.create({"receipt_id": "r-stage1", "state": "OPEN", "human_gate": True,
                  "route": "HUMAN_APPROVAL", "lane_id": "lane-1"})

    client = _AuditT3Client({"mcp:unpinned": False, "mcp:error": "ERROR"})
    res = te.check_open_human_gates(t3_client=client)
    assert res["ok"] is False and res["checked"] == 2, res
    by_id = {v["receipt_id"]: v for v in res["violations"]}
    assert set(by_id) == {"r-unpinned", "r-error"}
    assert by_id["r-unpinned"]["reason"] == "unpinned"
    assert by_id["r-error"]["reason"] == "unconfirmed"
    assert "unreachable" in by_id["r-error"]["error"]
    joined = "\n".join(logs)
    assert "ERR HUMAN-GATE-UNPINNED receipt=r-unpinned" in joined, joined
    assert "ERR HUMAN-GATE-UNPINNED receipt=r-error" in joined, joined
    assert "ERR HUMAN-GATE-AUDIT FAILED" in joined, joined
    marker = tmp_path / "state" / "human-gate-unpinned.json"
    assert marker.exists()
    data = json.loads(marker.read_text(encoding="utf-8"))
    assert {v["receipt_id"] for v in data["violations"]} == {"r-unpinned", "r-error"}


def test_turn_end_check_human_gates_cli_exits_nonzero_on_violation(monkeypatch, tmp_path, capsys):
    _no_key(monkeypatch, tmp_path)
    te, qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    monkeypatch.setattr(te, "log", lambda *a, **k: None)
    store = qt.ReceiptStore()
    _open_gate(store, "r-cli", thread_id="mcp:cli")
    client = _AuditT3Client({"mcp:cli": False})
    monkeypatch.setattr(qt, "T3ThreadClient", lambda *a, **k: client)

    rc = te.main(["--check-human-gates"])
    out = json.loads(capsys.readouterr().out)
    assert rc == 1 and out["ok"] is False, (rc, out)
    assert out["violations"][0]["receipt_id"] == "r-cli"

    client.state_by_thread["mcp:cli"] = True
    rc2 = te.main(["--check-human-gates"])
    out2 = json.loads(capsys.readouterr().out)
    assert rc2 == 0 and out2["ok"] is True, (rc2, out2)


def test_turn_end_audit_unavailable_writes_marker_and_fails_loud(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    te, _qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    logs = []
    monkeypatch.setattr(te, "log", logs.append)
    monkeypatch.setattr(te, "_load_question_triage_for_audit", lambda: None)
    res = te.check_open_human_gates()
    assert res["ok"] is False and res["violations"], res
    marker = tmp_path / "state" / "human-gate-unpinned.json"
    assert marker.exists()
    joined = "\n".join(logs)
    assert "ERR HUMAN-GATE-AUDIT FAILED" in joined, joined


def test_turn_end_audit_runs_before_nudge_kill_file_exit(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    te, qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    logs = []
    monkeypatch.setattr(te, "log", logs.append)
    kill = tmp_path / "LANE-NUDGE-OFF"
    kill.write_text("1", encoding="utf-8")
    monkeypatch.setattr(te, "NUDGE_KILL", str(kill))
    store = qt.ReceiptStore()
    _open_gate(store, "r-kill", thread_id="mcp:kill")
    client = _AuditT3Client({"mcp:kill": False})
    monkeypatch.setattr(qt, "T3ThreadClient", lambda *a, **k: client)
    assert te.main([]) == 0
    assert any("ERR HUMAN-GATE-UNPINNED receipt=r-kill" in line for line in logs), logs
    assert (tmp_path / "state" / "human-gate-unpinned.json").exists()


def test_question_triage_resolves_from_farmed_scripts_on_farm_only_box(monkeypatch, tmp_path):
    import shutil
    _no_key(monkeypatch, tmp_path)
    home = tmp_path / "home"
    farm_scripts = home / ".pi" / "agent" / "scripts"
    farm_scripts.mkdir(parents=True)
    farmed = farm_scripts / "question_triage.py"
    shutil.copyfile(os.path.join(_ROOT, "mcp-servers", "orchestrator", "question_triage.py"),
                    farmed)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.delenv("AGENT_INFRA_PATH", raising=False)
    monkeypatch.delenv("ORCH_QUESTION_TRIAGE_MODULE", raising=False)

    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_farm_only")
    monkeypatch.setattr(triage, "HERE", str(tmp_path / "isolated" / "tools" / "fleet"))
    assert triage._question_triage_path() == str(farmed)
    assert triage.question_triage_module() is not None

    te = _load(os.path.join(_ROOT, "scripts", "turn-end.py"), "turn_end_farm_only")
    monkeypatch.setattr(te, "_triage", None)
    monkeypatch.setattr(te, "_HERE", str(farm_scripts))
    monkeypatch.setattr(te, "SCRIPTS", str(farm_scripts))
    assert te._load_question_triage_for_audit() is not None


def test_turn_end_clears_marker_after_native_unpin_without_write_creds(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    te, qt = _load_turn_end_audit(monkeypatch)
    monkeypatch.setattr(te, "STATE", str(tmp_path / "state"))
    monkeypatch.setattr(te, "log", lambda *a, **k: None)
    store = qt.ReceiptStore()
    state = {"mcp:nat": True}

    class _NoWriteReadback:
        def context(self):
            return {"thread_id": "mcp:nat", "in_t3_thread": True, "mcp_configured": False}

        def organize(self, action, thread_id=None):
            raise AssertionError("must not call organize without write connection")

        def thread_pinned(self, tid):
            return state.get(tid), None

    client = _NoWriteReadback()
    brief = {
        "title": "Choose the pricing page layout",
        "gate_type": "approval",
        "context": "We are rewriting the pricing page headline and want your approval on the wording.",
        "options": [
            {"label": "A", "description": "Plain headline",
             "analysis": "Easier to scan but less distinctive."},
            {"label": "B", "description": "Value headline",
             "analysis": "More persuasive but needs proof points."},
        ],
        "research_and_contradiction_check": "No recorded decision applies; checked prior briefs.",
        "recommendation": "Option B, because it states the customer outcome clearly.",
    }
    sub = qt.submit_brief(brief, route="HUMAN_APPROVAL", lane_id="lane-nat",
                          store=store, t3_client=client)
    qt.status(receipt_id=sub["receipt_id"], state="ANSWERED", store=store, t3_client=client)
    res1 = te.check_open_human_gates(t3_client=client)
    assert res1["ok"] is False
    marker = tmp_path / "state" / "human-gate-unpinned.json"
    assert marker.exists()
    state["mcp:nat"] = False
    res2 = te.check_open_human_gates(t3_client=client)
    assert res2["ok"] is True and res2["violations"] == [], res2
    assert not marker.exists()
    assert store.get(sub["receipt_id"])["t3_unpin_pending"] is False
