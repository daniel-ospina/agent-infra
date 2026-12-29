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
import subprocess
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
    for var in ("ORCH_QUESTION_RECEIPT_REMOTE", "ORCH_QUESTION_RECEIPT_HOST",
                "ORCH_HOST_NAME"):
        monkeypatch.delenv(var, raising=False)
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
                  "route": "HUMAN_APPROVAL", "lane_id": "lane-1", "t3_thread_id": "mcp:stage1"})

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
        "research_and_contradiction_check": (
            "No recorded decision applies. Landing headline test showed value copy lifted clicks "
            "by 12% while plain copy scanned faster."
        ),
        "recommendation": "Option B, because it states the customer outcome clearly.",
    }
    sub = qt.submit_brief(brief, route="HUMAN_APPROVAL", lane_id="lane-nat",
                          store=store, t3_client=client, prototype_shown=True)
    assert sub["refused"] is False, sub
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


def test_skipped_tool_passive_net_catches_lossy_reminders_and_passes_status_or_good(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_4979_wiring")
    qt = triage.question_triage_module()
    store = qt.ReceiptStore()
    brief = {
        "title": "Should Goals and Work share a tab?",
        "gate_type": "decision",
        "context": "Switching tabs on a phone resets the active filter during navigation.",
        "options": [
            {"label": "Option 1: Combine", "description": "Merge the two tabs",
             "analysis": "Keeps filters in place and saves space on phones."},
            {"label": "Option 2: Separate", "description": "Keep separate tabs",
             "analysis": "Direct access to Work without leaving the current screen."},
        ],
        "research_and_contradiction_check": (
            "In the phone test, 3 of 5 people lost their place. No prior tab decision was found."
        ),
        "recommendation": "Option 1: Combine, because people move from goals to tasks without losing filters.",
    }
    sub = qt.submit_brief(brief, route="HUMAN_APPROVAL", lane_id="lane-4979",
                          store=store, prototype_shown=True)
    assert sub["refused"] is False, sub

    # Lossy reminder with Option 1 / Option 2 and bare recommendation bounces with suggested text.
    d1 = triage.ask_signal_detail(
        "Ready to pick Option 1 or Option 2? I recommend Option 1.",
        lane_id="lane-4979", store=store)
    assert d1["ask_signal"] == triage.ASKED and d1["opaque"] is True, d1
    assert "undefined_option_reference" in {f["code"] for f in d1["reminder_failures"]}
    assert "Should Goals and Work share a tab?" in d1["refusal"]["suggested"]

    # Second Dec 25 reproduction: mixed progress + pending ask + filing/implementing.
    mixed = ("799 passed, all green. Still waiting on your call for collapsing the command "
             "classifier, or filing or implementing onboarding URL copy cleanup.")
    d2 = triage.ask_signal_detail(mixed, lane_id="lane-4979", store=store)
    assert d2["ask_signal"] == triage.ASKED and d2["opaque"] is True, d2
    c2 = {f["code"] for f in d2["reminder_failures"]}
    assert "mixed_status_and_decision" in c2 and "routine_dispatch_not_owner_ask" in c2, c2

    # Plain status update stays clean and does not ask/alert.
    d3 = triage.ask_signal_detail("799 passed", lane_id="lane-4979", store=store)
    assert d3["ask_signal"] == triage.NOT_ASKED and d3["opaque"] is False, d3

    # Good self-contained decision is ASKED and NOT opaque (both prose and reminder_text output).
    good = ("Should Goals and Work share a tab? Switching tabs on a phone resets the active filter. "
            "In the phone test, 3 of 5 people lost their place, and no prior tab decision was found. "
            "Combine them to keep filters in place and save space on phones. Keep separate tabs for "
            "direct access to Work. I recommend combining them because people can move from goals "
            "to tasks without losing their filters. Reply 'Combine' or 'Keep separate'.")
    d4 = triage.ask_signal_detail(good, lane_id="lane-4979", store=store)
    assert d4["ask_signal"] == triage.ASKED and d4["opaque"] is False, d4
    d4_rt = triage.ask_signal_detail(qt.reminder_text(brief), lane_id="lane-4979", store=store)
    assert d4_rt["ask_signal"] == triage.ASKED and d4_rt["opaque"] is False, d4_rt
    # Lossy reminder omitting context & evidence bounces with context/evidence failure codes.
    lossy_ctx = ("Should Goals and Work share a tab? Combine them for simpler use. "
                 "Keep separate for direct access. I recommend combining them because it saves space. "
                 "Reply 'Combine' or 'Keep separate'.")
    d4_lossy = triage.ask_signal_detail(lossy_ctx, lane_id="lane-4979", store=store)
    assert d4_lossy["ask_signal"] == triage.ASKED and d4_lossy["opaque"] is True, d4_lossy
    lcodes = {f["code"] for f in d4_lossy["reminder_failures"]}
    assert "reminder_dropped_context" in lcodes and "reminder_dropped_evidence" in lcodes, lcodes
    # Skipped-tool placeholder research claim bounces.
    d_ph = triage.ask_signal_detail(
        "I checked prior briefs, research done. Ready for your call on shipping this?",
        lane_id="lane-other", store=store)
    assert d_ph["ask_signal"] == triage.ASKED and d_ph["opaque"] is True, d_ph
    assert "unsubstantiated_research" in {f["code"] for f in d_ph["reminder_failures"]}, d_ph
    # Raw developer/tool instructions leaking into a visible decision reminder bounce (#4991).
    d_leak = triage.ask_signal_detail(
        qt.reminder_text(brief) + "\nRun html_preview and html_render inline first.",
        lane_id="lane-4979", store=store)
    assert d_leak["ask_signal"] == triage.ASKED and d_leak["opaque"] is True, d_leak
    assert "developer_instructions_in_user_reply" in {f["code"] for f in d_leak["reminder_failures"]}, d_leak
    # Live-classifier opaque verdict on terse non-ask status ("799 passed") stays NOT_ASKED/non-opaque.
    def _opaque_live_transport(url, _headers, _body, _timeout=None):
        body = json.dumps({
            "model": "jev-latest",
            "answers": {
                "is_trivial_yes": {"type": "noul", "noul": 0.05},
                "is_process_self_fix": {"type": "noul", "noul": 0.05},
                "touches_ux_or_copy": {"type": "noul", "noul": 0.05},
                "touches_ontology_or_contract": {"type": "noul", "noul": 0.05},
                "has_p0_irreversible_risk": {"type": "noul", "noul": 0.05},
                "is_opaque_unclassifiable": {"type": "noul", "noul": 0.95},
                "domain": {"type": "choice", "choice": "routine_impl", "confidence": 0.8},
                "complexity": {"type": "score", "score": 1.0, "confidence": 0.8},
            },
        })
        return (200, url, body)
    d3_live = triage.ask_signal_detail(
        "799 passed", lane_id="lane-4979", store=store,
        key="sk-test-fake", transport=_opaque_live_transport)
    assert (d3_live["degraded"] is False
            and d3_live["ask_signal"] == triage.NOT_ASKED
            and d3_live["opaque"] is False), d3_live

    # turn-end.py route_gate bounces lossy reminder with suggested replacement.
    te = _load(os.path.join(_ROOT, "scripts", "turn-end.py"), "turn_end_4979_wiring")
    monkeypatch.setattr(te, "_triage", triage)
    row = {"lane": "lane-4979", "verdict": "WIP-IDLE", "sid": None, "ws": "ws", "cwd": "/tmp"}
    may, route = te.route_gate(row, _session(tmp_path, mixed))
    assert may is False and route.route == "user-question" and route.subcase == "opaque", route
    assert "suggested=" in route.reason, route.reason


def test_unbriefed_tortoise_decision_caught_and_briefed_passes(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_4988_tortoise")
    qt = triage.question_triage_module()
    store = qt.ReceiptStore()

    # Exact shape seen on tortoise#17416: opened pending Tortoise decision with no owner_question brief.
    opened = (
        "Opened Tortoise decision Event 1a2b39a2330-48ccc37ff35c "
        "('How Tortoise cleans up hook scripts when custom hook commands exist') "
        "to evaluate the architecture tradeoff with tortoise-decide before replacing that behavior."
    )
    d_open = triage.ask_signal_detail(opened, lane_id="lane-tort", store=store)
    assert d_open["ask_signal"] == triage.ASKED and d_open["opaque"] is True, d_open
    assert "unbriefed_tortoise_decision" in {f["code"] for f in d_open["reminder_failures"]}, d_open
    assert d_open["refusal"]["refused"] is True and d_open["refusal"]["exact_fix"]

    # Completed resolution report stays clean (not misread as an unbriefed pending decision).
    done = "Recorded your decision 1a2b39a2330-48ccc37ff35c and merged the PR."
    d_done = triage.ask_signal_detail(done, lane_id="lane-tort", store=store)
    assert d_done["ask_signal"] == triage.NOT_ASKED and d_done["opaque"] is False, d_done

    # Once a submitted OPEN owner_question brief carries that tortoise_decision_id, no unbriefed flag fires.
    brief = {
        "title": "How should Tortoise clean up custom hook commands?",
        "gate_type": "decision",
        "context": "Uninstall currently skips or over-matches custom shell hook commands.",
        "options": [
            {"label": "Option 1: Static match", "description": "Keep static shell modifier matching",
             "analysis": "Zero shell execution risk, misses dynamic wrappers."},
            {"label": "Option 2: Opt-in manifest", "description": "Track installed hooks in a manifest",
             "analysis": "Exact cleanup for new installs, needs migration for older ones."},
        ],
        "research_and_contradiction_check": (
            "No prior hook-cleanup decision was found. Audit of tortoise#17416, the issue tracking "
            "custom hook script cleanup, showed static matching missed 6 wrapper patterns while "
            "leaving custom commands untouched."
        ),
        "recommendation": "Option 2: Opt-in manifest, because it prevents accidental deletion of custom hooks.",
        "why_human": "Choosing between migration effort and cleanup safety is an owner policy tradeoff.",
        "tortoise_decision_id": "1a2b39a2330-48ccc37ff35c",
    }
    sub = qt.submit_brief(brief, route="TORTOISE_LIGHT", lane_id="lane-tort2", store=store)
    assert sub["refused"] is False, sub
    d_briefed = triage.ask_signal_detail(opened, lane_id="lane-other-lane", store=store)
    codes = {f["code"] for f in d_briefed.get("reminder_failures") or ()}
    assert "unbriefed_tortoise_decision" not in codes, d_briefed


def test_passive_net_reads_canonical_shared_remote_receipt(monkeypatch, tmp_path):
    """#4983: the passive open-brief lookup reads the shared Git CAS remote, not just local disk."""
    _no_key(monkeypatch, tmp_path)
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    remote = tmp_path / "owner-question-receipts.git"
    subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_4983_remote")
    qt = triage.question_triage_module()
    creator = qt.ReceiptStore(root=str(tmp_path / "box-a-cache"),
                              remote=str(remote), host="host-a")
    brief = {
        "title": "Choose the rollout order",
        "gate_type": "decision",
        "context": "Two rollout orders are viable for the next release.",
        "options": ["Option 1: canary first", "Option 2: all cells first"],
        "research_and_contradiction_check": "No prior rollout decision applies.",
        "recommendation": "Option 1, because it bounds blast radius.",
    }
    rec = creator.create({
        "receipt_id": "oq-remote-brief", "issue_ref": "agent-infra#4983",
        "lane_id": "lane-remote", "human_gate": True, "brief_submitted": True,
        "brief_text": "brief", "brief": brief, "origin_thread_id": "mcp:remote",
        "t3_thread_id": "mcp:remote",
    })
    assert rec["persisted_remotely"] is True
    # The reader's local cache is empty; only the canonical remote holds the receipt.
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", str(remote))
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "box-b-cache"))
    store = qt.ReceiptStore()
    got_brief, got_rid, _ux = triage._lookup_unambiguous_open_brief(
        qt, lane_id="lane-remote", store=store)
    assert got_rid == "oq-remote-brief" and got_brief is not None
    meta = store.lookup("oq-remote-brief")
    assert meta["found"] is True and meta["lookup_status"] == "found"
    assert meta["coverage"] == "canonical" and meta["authoritative"] is True
    assert not (tmp_path / "box-b-cache" / "oq-remote-brief.json").exists()

    # Unmeasured/offline read never asserts absence.
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", str(tmp_path / "offline.git"))
    off_store = qt.ReceiptStore()
    assert off_store.lookup("oq-remote-brief")["found"] is None
    assert off_store.lookup("oq-absent")["found"] is None


def test_passive_net_unmeasured_does_not_treat_cached_brief_as_verified(monkeypatch, tmp_path):
    """#4983 r5: an unmeasured shared-store read must not consume a stale cached OPEN brief."""
    _no_key(monkeypatch, tmp_path)
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    remote = tmp_path / "owner-question-r5.git"
    subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
    repo_fleet = os.path.join(_ROOT, "tools", "fleet")
    if repo_fleet not in sys.path:
        sys.path.insert(0, repo_fleet)
    sys.modules.pop("triage", None)
    triage = _load(os.path.join(repo_fleet, "triage.py"), "triage_4983_r5")
    qt = triage.question_triage_module()
    box_b = qt.ReceiptStore(root=str(tmp_path / "box-b-cache"),
                            remote=str(remote), host="host-b")
    brief = {
        "title": "How should Tortoise clean up custom hook commands?",
        "gate_type": "decision",
        "context": "Uninstall currently skips or over-matches custom shell hook commands.",
        "options": ["Option 1: Static match", "Option 2: Opt-in manifest"],
        "research_and_contradiction_check": "No prior cleanup decision applies.",
        "recommendation": "Option 2, because it prevents accidental deletion.",
        "tortoise_decision_id": "1a2b39a2330-48ccc37ff35c",
    }
    box_b.create({
        "receipt_id": "r-stale-r5", "issue_ref": "agent-infra#4983",
        "lane_id": "lane-r5", "human_gate": True, "brief_submitted": True,
        "brief_text": "brief", "brief": brief, "origin_thread_id": "mcp:r5",
    })
    box_a = qt.ReceiptStore(root=str(tmp_path / "box-a-cache"),
                            remote=str(remote), host="host-a")
    assert box_a.transition("r-stale-r5", "ANSWERED")["updated"] is True
    # box-b's remote is now unreachable while its local cache still holds OPEN r-stale-r5.
    offline = qt.ReceiptStore(root=str(tmp_path / "box-b-cache"),
                              remote=str(tmp_path / "offline-r5.git"), host="host-b")
    got_brief, got_rid, _ux = triage._lookup_unambiguous_open_brief(
        qt, issue_ref="agent-infra#4983", store=offline)
    assert got_brief is None and got_rid is None
    got_brief2, got_rid2, _ux2, meta = triage._lookup_unambiguous_open_brief_meta(
        qt, issue_ref="agent-infra#4983", store=offline)
    assert got_brief2 is None and got_rid2 is None
    assert meta["found"] is None and meta["lookup_status"] == "unmeasured"
    opened = (
        "Opened Tortoise decision Event 1a2b39a2330-48ccc37ff35c "
        "to evaluate the architecture tradeoff with tortoise-decide."
    )
    detail = triage.ask_signal_detail(opened, store=offline)
    assert detail.get("lookup_status") == "unmeasured", detail
    assert "unbriefed_tortoise_decision" in {
        f["code"] for f in detail.get("reminder_failures") or ()}, detail


def test_5016_pending_decision_reminder_with_and_without_brief_and_controls(monkeypatch, tmp_path):
    _no_key(monkeypatch, tmp_path)
    triage = _load(os.path.join(_ROOT, "tools", "fleet", "triage.py"), "triage_5016_wiring")
    qt = triage.question_triage_module()

    rem = "Review finished. Feature #123 remains pending your decision. No runtime changes made."
    # Without brief: flagged asked + opaque + mixed_status_and_decision.
    d_no_brief = triage.ask_signal_detail(rem, issue_ref="org/app#123")
    assert d_no_brief["ask_signal"] == "asked"
    assert d_no_brief["opaque"] is True
    codes = {f["code"] for f in d_no_brief.get("reminder_failures") or ()}
    assert "mixed_status_and_decision" in codes

    # With matching OPEN brief: returns self-contained suggested reminder.
    store = qt.ReceiptStore(root=str(tmp_path / "receipts"), remote=None)
    brief = {
        "title": "Feature rollout choice",
        "gate_type": "decision",
        "context": "Two rollout paths exist for Feature #123.",
        "options": [
            {"label": "Gradual", "description": "Start with 10%", "analysis": "Safer."},
            {"label": "Full", "description": "Enable for 100%", "analysis": "Faster."},
        ],
        "research_and_contradiction_check": "No prior decision applies; canary test cut errors by 40%.",
        "recommendation": "Gradual, because it reduces blast radius.",
        "why_human": "Rollout risk is an owner call.",
    }
    store.create({
        "receipt_id": "oq-5016-123", "issue_ref": "org/app#123", "lane_id": "lane-123",
        "human_gate": True, "brief_submitted": True, "brief_text": "brief", "brief": brief,
    })
    d_brief = triage.ask_signal_detail(rem, issue_ref="org/app#123", store=store)
    assert d_brief["ask_signal"] == "asked" and d_brief["opaque"] is True
    assert d_brief["refusal"].get("suggested") and "Gradual" in d_brief["refusal"]["suggested"]

    # Distinct key (#999) does NOT conflate with #123's brief.
    d_other = triage.ask_signal_detail(
        "Review finished. Feature #999 remains pending your decision. No runtime changes made.",
        issue_ref="org/app#999", store=store)
    assert not (d_other.get("refusal") or {}).get("suggested")

    # Plain status control and closed/superseded reports stay quiet.
    assert triage.ask_signal_detail(
        "Review finished. No runtime changes made.", store=store)["ask_signal"] == "not-asked"
    assert triage.ask_signal_detail(
        "Decision on #123 was answered and superseded by #456.", store=store)["ask_signal"] == "not-asked"
