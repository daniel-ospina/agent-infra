"""Unit tests for #4881: Python cmux send callers route through cmux_payload.deliver_verified."""
from __future__ import annotations

import importlib.util
import pathlib
import sys
import types

import pytest

SCRIPTS = pathlib.Path(__file__).resolve().parent


def _load_script(name: str, filename: str):
    path = SCRIPTS / filename
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _fake_payload(verdict: str, diag: str = ""):
    mod = types.SimpleNamespace()
    mod.DEFAULT_VERIFY_TIMEOUT_S = 90.0
    mod.calls = []
    mod.resolve_verify_timeout = lambda env, default_s, max_s: min(default_s, max_s)

    def deliver_verified(ws, text, **kw):
        mod.calls.append((ws, text, kw))
        return verdict, diag

    mod.deliver_verified = deliver_verified
    return mod


@pytest.mark.parametrize("verdict,diag,expected_ok", [
    ("VERIFIED", "", True),
    ("PANE_ONLY", "", False),
    ("SUBMIT_FAILED", " resubmit_rc=2", False),
    ("UNVERIFIED", "", False),
    ("NO-VERDICT", " diag=[boom]", False),
    ("", "", False),
])
def test_turn_end_deliver_via_payload_verdicts(monkeypatch, verdict, diag, expected_ok):
    te = _load_script("_te_4881", "turn-end.py")
    fp = _fake_payload(verdict, diag)
    monkeypatch.setattr(te, "_load_cmux_payload", lambda: fp)
    got_v, got_d, rc2 = te._deliver_via_payload("ws-1", "hello", "/tmp/s.jsonl", 10)
    assert len(fp.calls) == 1
    assert (got_v == "VERIFIED") is expected_ok
    if verdict == "":
        assert got_v == "NO-VERDICT"
    assert rc2 == 0
    assert diag in got_d


def test_turn_end_missing_checker_falls_back_loudly(monkeypatch):
    te = _load_script("_te_4881_fb", "turn-end.py")
    monkeypatch.setattr(te, "_load_cmux_payload", lambda: None)
    monkeypatch.setattr(te, "sh", lambda argv, timeout=45: (0, ""))
    got_v, got_d, rc2 = te._deliver_via_payload("ws-1", "hello\nworld", None, None)
    assert got_v == "NO-USABLE-CHECKER" and rc2 == 0 and "unavailable" in got_d


@pytest.mark.parametrize("verdict,prefix", [
    ("VERIFIED", "SENT (verdict=VERIFIED)"),
    ("PANE_ONLY", "NOT-SUBMITTED (verdict=PANE_ONLY)"),
    ("SUBMIT_FAILED", "NOT-SUBMITTED (verdict=SUBMIT_FAILED)"),
    ("UNVERIFIED", "UNVERIFIED (verdict=UNVERIFIED)"),
    ("NO-VERDICT", "UNVERIFIED (verdict=NO-VERDICT)"),
    ("", "UNVERIFIED (verdict=NO-VERDICT)"),
])
def test_turn_classify_send_verdicts(monkeypatch, verdict, prefix):
    tc = _load_script("_tc_4881", "turn-classify.py")
    fp = _fake_payload(verdict)
    monkeypatch.setattr(tc, "_load_cmux_payload", lambda: fp)
    res = tc.send("lane-1", "ws-1", "continue", "/tmp/s.jsonl", 10, False)
    assert res.startswith(prefix), res
    assert len(fp.calls) == 1


def test_turn_classify_missing_checker_fails_closed_without_transcript(monkeypatch):
    tc = _load_script("_tc_4881_fb", "turn-classify.py")
    monkeypatch.setattr(tc, "_load_cmux_payload", lambda: None)
    monkeypatch.setattr(tc, "sh", lambda argv, timeout=45: (0, ""))
    monkeypatch.setattr(tc, "wait_for_landing", lambda f, b: False)
    res = tc.send("lane-1", "ws-1", "continue", "/tmp/s.jsonl", 10, False)
    assert res.startswith("UNVERIFIED (verdict=NO-USABLE-CHECKER)"), res


@pytest.mark.parametrize("verdict,prefix", [
    ("VERIFIED", "NOTIFIED Lane A (verdict=VERIFIED)"),
    ("PANE_ONLY", "NOTIFY-PANE-ONLY Lane A verdict=PANE_ONLY"),
    ("SUBMIT_FAILED", "NOTIFY-NOT-SUBMITTED Lane A verdict=SUBMIT_FAILED"),
    ("UNVERIFIED", "NOTIFY-UNCONFIRMED Lane A verdict=UNVERIFIED"),
    ("NO-VERDICT", "NOTIFY-UNCONFIRMED Lane A verdict=NO-VERDICT"),
    ("", "NOTIFY-UNCONFIRMED Lane A verdict=NO-VERDICT"),
])
def test_ask_owner_notify_lane_verdicts(monkeypatch, verdict, prefix):
    ao = _load_script("_ao_4881", "ask-owner.py")
    fp = _fake_payload(verdict)
    monkeypatch.setattr(ao, "_load_cmux_payload", lambda: fp)
    monkeypatch.setattr(ao, "lane_session_file", lambda ws: None)
    res = ao.notify_lane("Lane A", "ws-1", "daniel-ospina/agent-infra", 4881, False)
    assert res.startswith(prefix), res
    assert len(fp.calls) == 1


def test_ask_owner_missing_checker_unverifiable_without_session(monkeypatch):
    ao = _load_script("_ao_4881_fb", "ask-owner.py")
    monkeypatch.setattr(ao, "_load_cmux_payload", lambda: None)
    monkeypatch.setattr(ao, "lane_session_file", lambda ws: None)
    monkeypatch.setattr(ao, "sh_status", lambda argv, timeout=45: (0, "", ""))
    monkeypatch.setattr(ao, "lane_landed", lambda ws, before, sentinel: None)
    res = ao.notify_lane("Lane A", "ws-1", "daniel-ospina/agent-infra", 4881, False)
    assert res.startswith("NOTIFY-UNVERIFIABLE Lane A verdict=NO-USABLE-CHECKER"), res


@pytest.mark.parametrize("verdict,expected_ok", [
    ("VERIFIED", True),
    ("PANE_ONLY", False),
    ("SUBMIT_FAILED", False),
    ("UNVERIFIED", False),
    ("NO-VERDICT", False),
    ("", False),
])
def test_lane_route_surface_send_verdicts(monkeypatch, verdict, expected_ok):
    lr = _load_script("_lr_4881", "lane-route.py")
    fp = _fake_payload(verdict)
    monkeypatch.setattr(lr, "_load_cmux_payload", lambda: fp)
    surf = lr.CmuxSurface(sessions={"ws-1": "/tmp/nonexistent-4881.jsonl"})
    ok = surf.send("ws-1", "hello\nworld")
    assert ok is expected_ok
    assert surf.last_verdict["ws-1"] == (verdict or "NO-VERDICT")
    if expected_ok or verdict == "PANE_ONLY":
        assert surf.last_sent["ws-1"] == "hello world"
    else:
        assert "ws-1" not in surf.last_sent


def test_lane_route_missing_checker_fails_closed(monkeypatch):
    lr = _load_script("_lr_4881_fb", "lane-route.py")
    monkeypatch.setattr(lr, "_load_cmux_payload", lambda: None)
    monkeypatch.setattr(lr, "_cmux", lambda argv, timeout=45: (0, "", ""))
    surf = lr.CmuxSurface(sessions={})
    assert surf.send("ws-1", "hello") is False
    assert surf.last_verdict["ws-1"] == "NO-USABLE-CHECKER"
    assert "ws-1" not in surf.last_sent


@pytest.mark.parametrize("send_result,expect_acted", [
    ("SENT (verdict=VERIFIED)", True),
    ("SENT", True),
    ("SENT-FAILED (rc=1)", False),
    ("NOT-SUBMITTED (verdict=PANE_ONLY)", False),
    ("NOT-SUBMITTED (verdict=SUBMIT_FAILED)", False),
    ("UNVERIFIED (verdict=UNVERIFIED)", False),
    ("UNVERIFIED (verdict=NO-VERDICT)", False),
])
def test_turn_classify_main_stamps_honest_marker_on_idle_and_jev_paths(
    tmp_path, monkeypatch, send_result, expect_acted
):
    import json

    sess = tmp_path / "s.jsonl"
    sess.write_text('{"role":"assistant"}\n', encoding="utf-8")
    for path_kind in ("idle", "jev"):
        tc = _load_script(f"_tc_main_{path_kind}_{abs(hash(send_result))}", "turn-classify.py")
        markers = []
        monkeypatch.setattr(tc, "KILL", str(tmp_path / "no-kill"))
        monkeypatch.setattr(tc, "STATE", str(tmp_path / f"st-{path_kind}"))
        monkeypatch.setattr(tc, "LOCK", str(tmp_path / f"lk-{path_kind}"))
        monkeypatch.setattr(tc, "LOG", str(tmp_path / f"lg-{path_kind}"))
        monkeypatch.setattr(tc, "registry", lambda: [{"lane": "L1", "ws": "ws-1", "issue_label": "lbl"}])
        monkeypatch.setattr(tc, "lanes_with_open_question", lambda labels: (set(), True))
        monkeypatch.setattr(tc, "read_marker", lambda lane: {})
        monkeypatch.setattr(tc, "write_marker", lambda lane, **kw: markers.append((lane, kw)))
        monkeypatch.setattr(tc, "lane_cwd", lambda f: None)
        monkeypatch.setattr(tc, "send", lambda *a, **k: send_result)
        monkeypatch.setattr(tc, "consumable_now", lambda ws, lane: (True, "ok"))
        monkeypatch.setattr(tc, "last_turn_text", lambda f: "Work remains in this lane.")
        monkeypatch.setattr(tc, "jev_choice", lambda prompt: ("stopped_with_work_left", {"confidence": 0.95, "model": "m"}))
        verdict = "DONE-IDLE" if path_kind == "idle" else "STOPPED"
        status_json = json.dumps([
            {"lane": "L1", "sid": "sid-1", "size": sess.stat().st_size, "file": str(sess), "verdict": verdict}
        ])
        monkeypatch.setattr(tc, "sh", lambda argv, timeout=75: (0, status_json))
        assert tc.main([]) == 0
        assert len(markers) == 1, (path_kind, send_result, markers)
        m = markers[0][1]
        assert m["acted"] is expect_acted, (path_kind, send_result, markers)
        assert m["result"] == send_result, (path_kind, send_result, markers)
        if expect_acted or send_result.startswith("NOT-SUBMITTED"):
            assert m["sid"] == "sid-1" and m["size"] == sess.stat().st_size, (path_kind, send_result, m)
        else:
            assert "sid" not in m and "size" not in m, (path_kind, send_result, m)


def test_turn_classify_jev_retries_unverified_after_cooldown(tmp_path, monkeypatch):
    import json

    sess = tmp_path / "tc-retry.jsonl"
    sess.write_text('{"role":"assistant"}\n', encoding="utf-8")
    size = sess.stat().st_size
    tc = _load_script("_tc_retry_4881", "turn-classify.py")
    state = {}
    now_box = {"t": 10000.0}
    outcomes = iter(["UNVERIFIED (verdict=UNVERIFIED)", "SENT (verdict=VERIFIED)"])
    jev_calls = []
    send_calls = []

    monkeypatch.setattr(tc, "KILL", str(tmp_path / "no-kill"))
    monkeypatch.setattr(tc, "STATE", str(tmp_path / "tc-st"))
    monkeypatch.setattr(tc, "LOCK", str(tmp_path / "tc-lk"))
    monkeypatch.setattr(tc, "LOG", str(tmp_path / "tc-lg"))
    monkeypatch.setattr(tc, "registry", lambda: [{"lane": "L1", "ws": "ws-1", "issue_label": "lbl"}])
    monkeypatch.setattr(tc, "lanes_with_open_question", lambda labels: (set(), True))
    monkeypatch.setattr(tc, "read_marker", lambda lane: dict(state))
    monkeypatch.setattr(tc, "write_marker", lambda lane, **kw: state.update(kw))
    monkeypatch.setattr(tc, "lane_cwd", lambda f: None)
    monkeypatch.setattr(tc, "consumable_now", lambda ws, lane: (True, "ok"))
    monkeypatch.setattr(tc, "last_turn_text", lambda f: "Work remains in this lane.")
    monkeypatch.setattr(tc.time, "time", lambda: now_box["t"])

    def fake_jev(prompt):
        jev_calls.append(now_box["t"])
        return "stopped_with_work_left", {"confidence": 0.95, "model": "m"}

    def fake_send(*a, **k):
        res = next(outcomes)
        send_calls.append(res)
        return res

    monkeypatch.setattr(tc, "jev_choice", fake_jev)
    monkeypatch.setattr(tc, "send", fake_send)
    status_json = json.dumps([
        {"lane": "L1", "sid": "sid-1", "size": size, "file": str(sess), "verdict": "STOPPED"}
    ])
    monkeypatch.setattr(tc, "sh", lambda argv, timeout=75: (0, status_json))

    # Tick 1: UNVERIFIED leaves sid/size unstamped with acted=False.
    assert tc.main([]) == 0
    assert send_calls == ["UNVERIFIED (verdict=UNVERIFIED)"]
    assert len(jev_calls) == 1
    assert state["acted"] is False and "sid" not in state and "size" not in state

    # Tick 2 within MIN_GAP_S: skips BEFORE calling jev_choice or send.
    now_box["t"] += tc.MIN_GAP_S - 10
    assert tc.main([]) == 0
    assert len(jev_calls) == 1 and len(send_calls) == 1

    # Tick 3 after MIN_GAP_S: retries, delivers, and claims sid/size with acted=True.
    now_box["t"] += 20
    assert tc.main([]) == 0
    assert len(jev_calls) == 2
    assert send_calls == ["UNVERIFIED (verdict=UNVERIFIED)", "SENT (verdict=VERIFIED)"]
    assert state["acted"] is True and state["sid"] == "sid-1" and state["size"] == size


@pytest.mark.parametrize("verdict,landed,expect_delivered", [
    ("VERIFIED", False, True),
    ("PANE_ONLY", True, False),
    ("SUBMIT_FAILED", True, False),
    ("UNVERIFIED", True, False),
    ("NO-VERDICT", True, False),
    ("NO-USABLE-CHECKER", False, False),
    ("NO-USABLE-CHECKER", True, True),
])
def test_turn_end_main_stamps_honest_marker_on_every_attempt(
    tmp_path, monkeypatch, verdict, landed, expect_delivered
):
    import json

    sess = tmp_path / "te.jsonl"
    sess.write_text('{"role":"assistant"}\n', encoding="utf-8")
    te = _load_script(f"_te_main_{verdict}_{landed}", "turn-end.py")
    markers = []
    monkeypatch.setattr(te, "NUDGE_KILL", str(tmp_path / "no-kill"))
    monkeypatch.setattr(te, "STATE", str(tmp_path / "te-st"))
    monkeypatch.setattr(te, "LOCK", str(tmp_path / "te-lk"))
    monkeypatch.setattr(te, "LOG", str(tmp_path / "te-lg"))
    monkeypatch.setattr(te, "_triage", None)
    monkeypatch.setattr(te, "lanes_with_open_question", lambda: set())
    monkeypatch.setattr(te, "read_marker", lambda lane: {})
    monkeypatch.setattr(te, "write_marker", lambda lane, **kw: markers.append((lane, kw)))
    monkeypatch.setattr(te, "session_path", lambda sid: str(sess))
    monkeypatch.setattr(te, "_deliver_via_payload", lambda ws, msg, sf, pre: (verdict, "", 0))
    monkeypatch.setattr(te, "wait_for_landing", lambda f, pre: landed)
    rows = [
        {"lane": "L1", "ws": "ws-1", "issue_label": "lbl", "verdict": "WIP-IDLE",
         "stale_s": te.IDLE_MIN_S + 60, "sid": "sid-1", "size": sess.stat().st_size, "recent": []}
    ]
    monkeypatch.setattr(te, "sh", lambda argv, timeout=300: (0, json.dumps(rows)))
    assert te.main([]) == 0
    assert len(markers) == 1, (verdict, landed, markers)
    m = markers[0][1]
    assert m["delivered"] is expect_delivered, (verdict, landed, markers)
    assert m["send_verdict"] == verdict, (verdict, landed, markers)
    assert "verdict" not in m, (verdict, landed, m)
    if expect_delivered or verdict in ("PANE_ONLY", "SUBMIT_FAILED"):
        assert m["sid"] == "sid-1" and m["size"] == sess.stat().st_size, (verdict, landed, m)
        assert "last" in m, (verdict, landed, m)
    else:
        assert "sid" not in m and "size" not in m, (verdict, landed, m)
        assert "last_attempt" in m and "last" not in m, (verdict, landed, m)


def test_turn_end_preserves_turn_classify_verdict_and_last_on_failure(tmp_path, monkeypatch):
    import json

    sess = tmp_path / "te-shared.jsonl"
    sess.write_text('{"role":"assistant"}\n', encoding="utf-8")
    size = sess.stat().st_size
    te = _load_script("_te_shared_4881", "turn-end.py")
    monkeypatch.setattr(te, "NUDGE_KILL", str(tmp_path / "no-kill"))
    monkeypatch.setattr(te, "STATE", str(tmp_path / "te-st"))
    monkeypatch.setattr(te, "LOCK", str(tmp_path / "te-lk"))
    monkeypatch.setattr(te, "LOG", str(tmp_path / "te-lg"))
    monkeypatch.setattr(te, "_triage", None)
    monkeypatch.setattr(te, "lanes_with_open_question", lambda: set())
    monkeypatch.setattr(te, "session_path", lambda sid: str(sess))
    monkeypatch.setattr(te.time, "time", lambda: 20000.0)
    rows = [
        {"lane": "L1", "ws": "ws-1", "issue_label": "lbl", "verdict": "WIP-IDLE",
         "stale_s": te.IDLE_MIN_S + 60, "sid": "sid-1", "size": size, "recent": []}
    ]
    monkeypatch.setattr(te, "sh", lambda argv, timeout=300: (0, json.dumps(rows)))

    # (a) VERIFIED and PANE_ONLY preserve turn-classify's `verdict` and record `send_verdict`.
    for v in ("VERIFIED", "PANE_ONLY"):
        state = {"verdict": "idle_next_work", "acted": True, "last": 1000}
        monkeypatch.setattr(te, "read_marker", lambda lane, _s=state: dict(_s))
        monkeypatch.setattr(te, "write_marker", lambda lane, _s=state, **kw: _s.update(kw))
        monkeypatch.setattr(te, "_deliver_via_payload", lambda ws, msg, sf, pre, _v=v: (_v, "", 0))
        assert te.main([]) == 0
        assert state["verdict"] == "idle_next_work", (v, state)
        assert state["send_verdict"] == v, (v, state)
        assert state["last"] == 20000, (v, state)

    # (b) UNVERIFIED preserves BOTH `verdict` AND `last`, stamping only `last_attempt`.
    state_fail = {"verdict": "idle_next_work", "acted": True, "last": 1000}
    monkeypatch.setattr(te, "read_marker", lambda lane: dict(state_fail))
    monkeypatch.setattr(te, "write_marker", lambda lane, **kw: state_fail.update(kw))
    monkeypatch.setattr(te, "_deliver_via_payload", lambda ws, msg, sf, pre: ("UNVERIFIED", "", 0))
    assert te.main([]) == 0
    assert state_fail["verdict"] == "idle_next_work", state_fail
    assert state_fail["last"] == 1000, state_fail
    assert state_fail["last_attempt"] == 20000, state_fail
    assert state_fail["send_verdict"] == "UNVERIFIED", state_fail
    assert state_fail["delivered"] is False, state_fail


def test_turn_end_retries_unverified_and_claims_pane_only(tmp_path, monkeypatch):
    import json

    sess = tmp_path / "te-retry.jsonl"
    sess.write_text('{"role":"assistant"}\n', encoding="utf-8")
    size = sess.stat().st_size
    te = _load_script("_te_retry_4881", "turn-end.py")
    state = {}
    now_box = {"t": 20000.0}
    verdicts = iter(["UNVERIFIED", "VERIFIED"])
    calls = []

    monkeypatch.setattr(te, "NUDGE_KILL", str(tmp_path / "no-kill"))
    monkeypatch.setattr(te, "STATE", str(tmp_path / "te-st"))
    monkeypatch.setattr(te, "LOCK", str(tmp_path / "te-lk"))
    monkeypatch.setattr(te, "LOG", str(tmp_path / "te-lg"))
    monkeypatch.setattr(te, "_triage", None)
    monkeypatch.setattr(te, "lanes_with_open_question", lambda: set())
    monkeypatch.setattr(te, "read_marker", lambda lane: dict(state))
    monkeypatch.setattr(te, "write_marker", lambda lane, **kw: state.update(kw))
    monkeypatch.setattr(te, "session_path", lambda sid: str(sess))
    monkeypatch.setattr(te.time, "time", lambda: now_box["t"])
    monkeypatch.setattr(te, "_deliver_via_payload", lambda ws, msg, sf, pre: (
        (v := next(verdicts)), calls.append(v) or "", 0
    ))
    rows = [
        {"lane": "L1", "ws": "ws-1", "issue_label": "lbl", "verdict": "WIP-IDLE",
         "stale_s": te.IDLE_MIN_S + 60, "sid": "sid-1", "size": size, "recent": []}
    ]
    monkeypatch.setattr(te, "sh", lambda argv, timeout=300: (0, json.dumps(rows)))

    # Tick 1: UNVERIFIED stamps cooldown without claiming (sid, size).
    assert te.main([]) == 0
    assert calls == ["UNVERIFIED"]
    assert state["delivered"] is False and "sid" not in state and "size" not in state

    # Tick 2 within MIN_GAP_S: skipped due to cooldown.
    now_box["t"] += te.MIN_GAP_S - 10
    assert te.main([]) == 0
    assert calls == ["UNVERIFIED"]

    # Tick 3 after MIN_GAP_S: retried and delivered.
    now_box["t"] += 20
    assert te.main([]) == 0
    assert calls == ["UNVERIFIED", "VERIFIED"]
    assert state["delivered"] is True and state["sid"] == "sid-1" and state["size"] == size

    # Separate check: PANE_ONLY claims (sid, size) so Tick 2 after MIN_GAP_S does NOT re-send.
    state.clear()
    po_calls = []
    monkeypatch.setattr(te, "_deliver_via_payload", lambda ws, msg, sf, pre: (
        po_calls.append("PANE_ONLY") or "PANE_ONLY", "", 0
    ))
    now_box["t"] += te.MIN_GAP_S + 10
    assert te.main([]) == 0
    assert po_calls == ["PANE_ONLY"]
    assert state["delivered"] is False and state["sid"] == "sid-1" and state["size"] == size
    now_box["t"] += te.MIN_GAP_S + 10
    assert te.main([]) == 0
    assert po_calls == ["PANE_ONLY"]


def test_lane_route_dedupes_pane_only_and_retries_failed(tmp_path, monkeypatch):
    import io
    import json
    import contextlib

    lr = _load_script("_lr_dedupe_4881", "lane-route.py")
    ta = lr.triage_arms
    rows_file = tmp_path / "rows.json"
    rows_file.write_text(json.dumps([{"lane": "lane-q"}]), encoding="utf-8")
    ev = lr.triage.Evidence(
        lane="lane-q",
        last_text="Should I merge, or hold?",
        lane_verdict="WIP-IDLE",
        steerable=True,
    )

    class _StubSurface(ta.Surface):
        def __init__(self, verdict):
            self.verdict = verdict
            self.sends = []
            self.last_sent = {}
            self.last_verdict = {}
            self._spaces = [{"id": "ws_owner", "name": "lane-q", "index": 3}]

        def list_workspaces(self):
            return list(self._spaces)

        def new_workspace(self, name):
            sp = {"id": "ws_q", "name": name, "index": len(self._spaces)}
            self._spaces.append(sp)
            return "ws_q"

        def move_workspace(self, ws, index):
            for sp in self._spaces:
                if sp["id"] == ws:
                    sp["index"] = index
                    return True
            return False

        def send(self, ws, text):
            self.sends.append((ws, text))
            self.last_verdict[ws] = self.verdict
            if self.verdict in ("VERIFIED", "PANE_ONLY"):
                self.last_sent[ws] = " ".join((text or "").split())
            return self.verdict == "VERIFIED"

        def screen_tail(self, ws, lines=40):
            return self.last_sent.get(ws, "")

    def _run_apply(surf, state_dir):
        monkeypatch.setattr(lr, "CmuxSurface", lambda sessions=None: surf)
        monkeypatch.setattr(lr, "evidence_for", lambda row, **kw: (ev, {"ws": "ws_owner", "child": {}}))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = lr.main(["--apply", "--json", "--stdin", str(rows_file), "--state", str(state_dir)])
        assert rc == 0
        return json.loads(out.getvalue())[0]["result"]

    # PANE_ONLY queued mid-turn: tick 1 records queued/PANE_ONLY, tick 2 dedupes without re-sending.
    st_po = tmp_path / "st-po"
    surf_po = _StubSurface("PANE_ONLY")
    res1 = _run_apply(surf_po, st_po)
    assert res1["verified"] is False and res1["sent"] is True
    assert res1["artifact"]["send_verdict"] == "PANE_ONLY"
    assert res1["artifact"]["queued"] is True
    assert res1["artifact"]["moved"] is True and res1["artifact"]["pane_missing"] == []
    assert len(surf_po.sends) == 1

    res2 = _run_apply(surf_po, st_po)
    assert res2["action"] == "already-queued"
    assert res2["verified"] is False and res2["sent"] is False
    assert len(surf_po.sends) == 1

    # UNVERIFIED and SUBMIT_FAILED must NOT dedupe: tick 2 retries send().
    for bad_verdict in ("UNVERIFIED", "SUBMIT_FAILED"):
        st_bad = tmp_path / f"st-{bad_verdict}"
        surf_bad = _StubSurface(bad_verdict)
        r1 = _run_apply(surf_bad, st_bad)
        assert r1["verified"] is False and r1["sent"] is False
        assert len(surf_bad.sends) == 1
        _run_apply(surf_bad, st_bad)
        assert len(surf_bad.sends) == 2


def test_arm_continue_handles_pane_only_and_unverified():
    lr = _load_script("_lr_cont_4881", "lane-route.py")
    ta = lr.triage_arms

    class _ContSurface(ta.Surface):
        def __init__(self, verdict, before, after):
            self.verdict = verdict
            self.before = before
            self.after = after
            self.calls = 0
            self.last_verdict = {}

        def transcript_size(self, ws):
            self.calls += 1
            return self.before if self.calls == 1 else self.after

        def send(self, ws, text):
            self.last_verdict[ws] = self.verdict
            return self.verdict == "VERIFIED"

    p_grow = ta.arm_continue("ws-1", "L1", _ContSurface("PANE_ONLY", 100, 150))
    assert p_grow.verified is True and p_grow.sent is True
    assert p_grow.artifact["send_verdict"] == "PANE_ONLY"

    p_flat = ta.arm_continue("ws-1", "L1", _ContSurface("PANE_ONLY", 100, 100))
    assert p_flat.verified is False and p_flat.sent is True
    assert p_flat.artifact["send_verdict"] == "PANE_ONLY"

    p_fail = ta.arm_continue("ws-1", "L1", _ContSurface("UNVERIFIED", 100, 150))
    assert p_fail.verified is False and p_fail.sent is False
    assert "send failed" in p_fail.detail
    assert p_fail.artifact["send_verdict"] == "UNVERIFIED"


@pytest.mark.parametrize("filename,env_name,invoke", [
    ("turn-end.py", "TURN_END_VERIFY_TIMEOUT",
     lambda m: m._deliver_via_payload("ws-1", "hi", None, None)),
    ("turn-classify.py", "TURN_CLASSIFY_VERIFY_TIMEOUT",
     lambda m: m.send("L1", "ws-1", "hi", None, None, False)),
    ("ask-owner.py", "ASK_OWNER_VERIFY_TIMEOUT",
     lambda m: m.notify_lane("L1", "ws-1", "o/r", 1, False)),
    ("lane-route.py", "LANE_ROUTE_VERIFY_TIMEOUT",
     lambda m: m.CmuxSurface(sessions={}).send("ws-1", "hi")),
])
def test_callers_use_90s_default_and_allow_120s_override(monkeypatch, filename, env_name, invoke):
    cp = _load_script("_cp_real_4881", "lib/cmux_payload.py")
    mod = _load_script(f"_tmo_{filename.replace('-', '_').replace('.', '_')}", filename)
    captured = []
    fp = types.SimpleNamespace(
        DEFAULT_VERIFY_TIMEOUT_S=cp.DEFAULT_VERIFY_TIMEOUT_S,
        resolve_verify_timeout=cp.resolve_verify_timeout,
        deliver_verified=lambda ws, text, **kw: (captured.append(kw["timeout_s"]), ("VERIFIED", ""))[1],
    )
    monkeypatch.setattr(mod, "_load_cmux_payload", lambda: fp)
    if filename == "ask-owner.py":
        monkeypatch.setattr(mod, "lane_session_file", lambda ws: None)
    monkeypatch.delenv(env_name, raising=False)
    invoke(mod)
    assert captured[-1] == 90.0, (filename, captured)
    monkeypatch.setenv(env_name, "120")
    invoke(mod)
    assert captured[-1] == 120.0, (filename, captured)


@pytest.mark.parametrize("filename,func_name", [
    ("turn-end.py", "_deliver_via_payload"),
    ("turn-classify.py", "send"),
    ("ask-owner.py", "notify_lane"),
    ("lane-route.py", "CmuxSurface.send"),
])
def test_no_raw_cmux_send_outside_fallback_block(filename, func_name):
    import ast

    source = (SCRIPTS / filename).read_text(encoding="utf-8")
    tree = ast.parse(source, filename=filename)

    def _is_raw_send_list(node: ast.AST) -> bool:
        if not isinstance(node, ast.List) or not node.elts:
            return False
        vals = [e.value for e in node.elts[:2] if isinstance(e, ast.Constant) and isinstance(e.value, str)]
        return vals[:2] in (["cmux", "send"], ["send", "--workspace"])

    def _always_returns(stmts: list[ast.stmt]) -> bool:
        if not stmts:
            return False
        last = stmts[-1]
        if isinstance(last, ast.Return):
            return True
        if isinstance(last, ast.If):
            return _always_returns(last.body) and _always_returns(last.orelse)
        return False

    def _is_mod_check(node: ast.AST, want_none: bool) -> bool:
        return (
            isinstance(node, ast.Compare)
            and isinstance(node.left, ast.Name)
            and node.left.id == "mod"
            and len(node.ops) == 1
            and isinstance(node.ops[0], ast.Is if want_none else ast.IsNot)
            and len(node.comparators) == 1
            and isinstance(node.comparators[0], ast.Constant)
            and node.comparators[0].value is None
        )

    def _in_fallback_branch(stack: list[ast.AST], target_fn: ast.AST) -> bool:
        if target_fn not in stack:
            return False
        for i, ancestor in enumerate(stack):
            if isinstance(ancestor, ast.If) and _is_mod_check(ancestor.test, want_none=True):
                if i + 1 < len(stack) and stack[i + 1] in ancestor.body:
                    return True
        idx = stack.index(target_fn)
        body = target_fn.body
        saw_returning_mod_guard = False
        target_stmt = stack[idx + 1] if idx + 1 < len(stack) else None
        for stmt in body:
            if stmt is target_stmt:
                return saw_returning_mod_guard
            if isinstance(stmt, ast.If) and _is_mod_check(stmt.test, want_none=False):
                if _always_returns(stmt.body):
                    saw_returning_mod_guard = True
        return False

    raw_hits = []
    target_node = None

    def _walk(node: ast.AST, stack: list[ast.AST], qual: list[str]) -> None:
        nonlocal target_node
        next_qual = qual
        if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            next_qual = qual + [node.name]
            if ".".join(next_qual) == func_name:
                target_node = node
        if _is_raw_send_list(node):
            raw_hits.append((node, list(stack)))
        for child in ast.iter_child_nodes(node):
            _walk(child, stack + [node], next_qual)

    _walk(tree, [], [])
    assert target_node is not None, (filename, func_name)
    assert len(raw_hits) == 1, (filename, [(n.lineno, ast.unparse(n)) for n, _ in raw_hits])
    hit_node, hit_stack = raw_hits[0]
    assert _in_fallback_branch(hit_stack, target_node), (filename, func_name, hit_node.lineno)
    fn_src = ast.get_source_segment(source, target_node) or ""
    assert "_load_cmux_payload()" in fn_src and "NO-USABLE-CHECKER" in fn_src, (filename, func_name)
