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
    if expected_ok:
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
        assert markers[0][1]["acted"] is expect_acted, (path_kind, send_result, markers)
        assert markers[0][1]["result"] == send_result, (path_kind, send_result, markers)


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
    assert markers[0][1]["delivered"] is expect_delivered, (verdict, landed, markers)
    assert markers[0][1]["verdict"] == verdict, (verdict, landed, markers)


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


@pytest.mark.parametrize("filename", [
    "turn-end.py",
    "turn-classify.py",
    "ask-owner.py",
    "lane-route.py",
])
def test_no_raw_cmux_send_outside_fallback_block(filename):
    text = (SCRIPTS / filename).read_text(encoding="utf-8")
    lines = text.splitlines()
    raw_hits = [
        (idx, line.strip())
        for idx, line in enumerate(lines, 1)
        if not line.lstrip().startswith("#")
        and ('["cmux", "send"' in line or '["send", "--workspace"' in line)
    ]
    # Exactly one raw fallback send per caller, guarded by NO-USABLE-CHECKER in nearby lines.
    assert len(raw_hits) == 1, (filename, raw_hits)
    ln, _ = raw_hits[0]
    window = "\n".join(lines[max(0, ln - 10):min(len(lines), ln + 10)])
    assert "NO-USABLE-CHECKER" in window or "checker unavailable" in window, (filename, ln, window)
