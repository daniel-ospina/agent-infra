#!/usr/bin/env python3
"""Synthetic unit & integration tests for codex_owner_question_hook.py (#5016)."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
HOOK_PY = REPO / "tools" / "fleet" / "codex_owner_question_hook.py"


def _load_hook():
    spec = importlib.util.spec_from_file_location("codex_owner_question_hook_test", HOOK_PY)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


hook = _load_hook()
qt = hook.load_question_triage()


def _setup_env(monkeypatch, tmp_path):
    home = tmp_path / "home"
    home.mkdir()
    rdir = tmp_path / "receipts"
    rdir.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(rdir))
    monkeypatch.setenv("ORCH_CODEX_HOOK_LOG", str(tmp_path / "hook.jsonl"))
    monkeypatch.setenv("ORCH_CODEX_HOOK_STATE", str(tmp_path / "hook-state.json"))
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    monkeypatch.delenv("ORCH_CODEX_HOOK_FORCE", raising=False)
    monkeypatch.setenv("T3CODE_THREAD_ID", "mcp:thread-5016")
    repo = tmp_path / "managed-repo"
    repo.mkdir()
    (repo / "AGENTS.md").write_text("# Rules\nUse orchestrator:owner_question.\n")
    return repo, rdir


def _brief(rid="oq-5016-test"):
    return {
        "title": "Pick release channel",
        "gate_type": "decision",
        "context": "Two release channels are ready for the next version.",
        "options": [
            {"label": "Canary", "description": "Roll out to 10%", "analysis": "Lower blast radius."},
            {"label": "Stable", "description": "Roll out to 100%", "analysis": "Faster adoption."},
        ],
        "research_and_contradiction_check": "No prior decision applies; canary run cut errors by 20%.",
        "recommendation": "Canary, because it limits blast radius.",
        "why_human": "Release risk tolerance is an owner call.",
    }


def _write_transcript(path: Path, events):
    path.write_text("\n".join(json.dumps(e) for e in events) + "\n")
    return str(path)


def test_prompt_injects_compact_contract_and_pending_native_pin(monkeypatch, tmp_path):
    repo, rdir = _setup_env(monkeypatch, tmp_path)
    unmanaged = tmp_path / "unmanaged"
    unmanaged.mkdir()
    assert hook.handle_prompt({"cwd": str(unmanaged), "session_id": "s1", "turn_id": "t1"}) == {}

    out = hook.handle_prompt({"cwd": str(repo), "session_id": "s1", "turn_id": "t1"})
    ctx = out["hookSpecificOutput"]["additionalContext"]
    assert "owner_question" in ctx and "submit_brief" in ctx and "t3_thread_organize" in ctx

    # Pending local OPEN native pin is surfaced in UserPromptSubmit on resumed turns.
    store = qt.ReceiptStore(root=str(rdir), remote=None)
    store.create({
        "receipt_id": "oq-pending-pin", "t3_thread_id": "mcp:thread-5016",
        "human_gate": True, "brief_submitted": True, "brief": _brief(),
        "t3_surface": {"applicable": True, "ok": False, "pinned": False,
                       "native_action_required": {"tool": "t3_thread_organize",
                                                  "thread_id": "mcp:thread-5016"}},
    })
    store.create({
        "receipt_id": "oq-routing", "t3_thread_id": "mcp:thread-5016", "human_gate": True,
        "t3_surface": {"native_action_required": {"thread_id": "mcp:thread-5016"}},
    })
    out2 = hook.handle_prompt({"cwd": str(repo), "session_id": "s1", "turn_id": "t2"})
    assert "oq-pending-pin" in out2["hookSpecificOutput"]["additionalContext"]
    assert "oq-routing" not in out2["hookSpecificOutput"]["additionalContext"]


def test_stop_blocks_contextless_reminder_and_allows_controls_and_loop_guard(monkeypatch, tmp_path):
    repo, rdir = _setup_env(monkeypatch, tmp_path)
    # Plain status control -> quiet.
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t1", "stop_hook_active": False,
        "last_assistant_message": "Review finished. No runtime changes made.",
    }) == {}

    # Closed/superseded decision -> quiet.
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t2", "stop_hook_active": False,
        "last_assistant_message": "Decision on #123 was answered and superseded by #456.",
    }) == {}

    # Contextless pending reminder WITHOUT brief -> blocked once.
    rem = "Review finished. Feature #123 remains pending your decision. No runtime changes made."
    b1 = hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t3", "stop_hook_active": False,
        "last_assistant_message": rem,
    })
    assert b1["decision"] == "block" and "owner_question" in b1["reason"]

    # Same turn with stop_hook_active=True OR repeated turn_id -> never loops.
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t3", "stop_hook_active": False,
        "last_assistant_message": rem,
    }) == {}
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t4", "stop_hook_active": True,
        "last_assistant_message": rem,
    }) == {}

    # With matching OPEN brief -> names exact receipt_id for remind.
    store = qt.ReceiptStore(root=str(rdir), remote=None)
    store.create({
        "receipt_id": "oq-123", "issue_ref": "org/app#123", "human_gate": True,
        "brief_submitted": True, "brief_text": "b", "brief": _brief(),
    })
    b2 = hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t5", "stop_hook_active": False,
        "last_assistant_message": rem,
    })
    assert b2["decision"] == "block" and "oq-123" in b2["reason"]

    # Ambiguous bare #123 across two repos does NOT guess either receipt.
    store.create({
        "receipt_id": "oq-123-other", "issue_ref": "other/app#123", "human_gate": True,
        "brief_submitted": True, "brief_text": "b", "brief": _brief(),
    })
    b3 = hook.handle_stop({
        "cwd": str(repo), "session_id": "s1", "turn_id": "t6", "stop_hook_active": False,
        "last_assistant_message": rem,
    })
    assert b3["decision"] == "block" and "oq-123" not in b3["reason"]


def test_stop_and_prompt_pending_native_unpin_recovery(monkeypatch, tmp_path):
    repo, rdir = _setup_env(monkeypatch, tmp_path)
    store = qt.ReceiptStore(root=str(rdir), remote=None)
    store.create({
        "receipt_id": "oq-unpin-1", "state": "ANSWERED",
        "t3_thread_id": "mcp:thread-5016", "human_gate": True,
        "brief_submitted": True, "brief": _brief(),
        "t3_unpin_pending": True, "t3_unpin_pending_threads": ["mcp:thread-5016"],
        "t3_surface": {
            "applicable": True, "action": "unpin", "ok": False, "pinned": True,
            "reason": "no-local-t3-write-connection",
            "native_action_required": {
                "tool": "t3_thread_organize", "thread_id": "mcp:thread-5016",
                "thread_ids": ["mcp:thread-5016"],
                "verify": {"arguments": {"limit": 10}, "expect": {"pinned": False}},
            },
        },
    })
    # Resumed prompt surfaces the pending native unpin on this thread.
    p_out = hook.handle_prompt({"cwd": str(repo), "session_id": "su", "turn_id": "t1"})
    assert "oq-unpin-1" in p_out["hookSpecificOutput"]["additionalContext"]
    assert "unpin" in p_out["hookSpecificOutput"]["additionalContext"]

    status_payload = {
        "refused": False, "updated": True, "receipt_id": "oq-unpin-1",
        "outcome": "transitioned_pending_native_unpin", "surface_complete": False,
        "native_action_required": {
            "tool": "t3_thread_organize", "thread_id": "mcp:thread-5016",
            "thread_ids": ["mcp:thread-5016"],
            "verify": {"arguments": {"limit": 10}, "expect": {"pinned": False}},
        },
    }
    # Without unpin readback: blocks once instructing not to re-call status.
    tp_miss = _write_transcript(tmp_path / "tu-miss.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "close"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "s1", "name": "owner_question",
            "arguments": json.dumps({"action": "status", "receipt_id": "oq-unpin-1", "state": "ANSWERED"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "s1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(status_payload)}]})}},
    ])
    b_miss = hook.handle_stop({
        "cwd": str(repo), "session_id": "su", "turn_id": "tu1", "stop_hook_active": False,
        "transcript_path": tp_miss, "last_assistant_message": "Marked answered.",
    })
    assert b_miss["decision"] == "block" and "do NOT re-call status" in b_miss["reason"]

    # With native unpin + bounded readback pinned=false: heals receipt and allows cleanly.
    tp_ok = _write_transcript(tmp_path / "tu-ok.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "close"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "s1", "name": "owner_question",
            "arguments": json.dumps({"action": "status", "receipt_id": "oq-unpin-1", "state": "ANSWERED"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "s1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(status_payload)}]})}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "u1", "name": "t3_thread_organize",
            "arguments": json.dumps({"action": "unpin", "threadId": "mcp:thread-5016"})}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "l1", "name": "t3_thread_list",
            "arguments": json.dumps({"limit": 10})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "l1",
            "output": json.dumps({"threads": [{"threadId": "mcp:thread-5016", "pinned": False}]})}},
    ])
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "su", "turn_id": "tu2", "stop_hook_active": False,
        "transcript_path": tp_ok, "last_assistant_message": "Marked answered and unpinned.",
    }) == {}
    healed = store.get("oq-unpin-1")
    assert healed["t3_unpin_pending"] is False
    assert healed["t3_surface"]["pinned"] is False
    assert healed["t3_surface"]["reason"] == "confirmed-unpinned"


def test_stop_native_pin_healing_relabel_block_and_capability_error(monkeypatch, tmp_path):
    repo, rdir = _setup_env(monkeypatch, tmp_path)
    store = qt.ReceiptStore(root=str(rdir), remote=None)
    brief = _brief()
    rem_text = qt.reminder_text(brief, receipt_id="oq-nat-1")
    store.create({
        "receipt_id": "oq-nat-1", "t3_thread_id": "mcp:thread-5016",
        "human_gate": True, "brief_submitted": True, "brief": brief,
        "t3_surface": {"applicable": True, "ok": False, "pinned": False,
                       "reason": "no-local-t3-write-connection",
                       "native_action_required": {"tool": "t3_thread_organize",
                                                  "thread_id": "mcp:thread-5016",
                                                  "verify": {"arguments": {"limit": 10}}}},
    })
    submit_payload = {
        "refused": False, "receipt_id": "oq-nat-1", "outcome": "persisted_pending_native_surface",
        "t3_thread_id": "mcp:thread-5016", "surface_complete": False,
        "visible_reply_contract": {"preserve_option_labels": ["Canary", "Stable"],
                                   "do_not_relabel_choices": True},
        "native_action_required": {"tool": "t3_thread_organize",
                                   "thread_id": "mcp:thread-5016",
                                   "verify": {"arguments": {"limit": 10}}},
    }

    # Case A: submit_brief succeeded without native pin -> blocks once without resubmitting.
    tp_a = _write_transcript(tmp_path / "t-a.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "decide"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c1", "name": "owner_question",
            "arguments": json.dumps({"action": "submit_brief"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})}},
    ])
    ba = hook.handle_stop({
        "cwd": str(repo), "session_id": "s2", "turn_id": "ta", "stop_hook_active": False,
        "transcript_path": tp_a, "last_assistant_message": rem_text,
    })
    assert ba["decision"] == "block" and "do NOT resubmit" in ba["reason"]

    # Case B: native pin + verified readback heals receipt, AND relabeled choices block once.
    tp_b = _write_transcript(tmp_path / "t-b.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "decide"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c1", "name": "owner_question",
            "arguments": json.dumps({"action": "submit_brief"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c2", "name": "t3_thread_organize",
            "arguments": json.dumps({"action": "pin", "threadId": "mcp:thread-5016"})}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c3", "name": "t3_thread_list",
            "arguments": json.dumps({"limit": 10})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c3",
            "output": json.dumps({"threads": [{"threadId": "mcp:thread-5016", "pinned": True}]})}},
    ])
    bb = hook.handle_stop({
        "cwd": str(repo), "session_id": "s2", "turn_id": "tb", "stop_hook_active": False,
        "transcript_path": tp_b, "last_assistant_message": "Choose Alpha or Beta.",
    })
    assert bb["decision"] == "block" and "Canary" in bb["reason"] and "Stable" in bb["reason"]
    healed = store.get("oq-nat-1")
    assert healed["t3_surface"]["pinned"] is True and healed["t3_surface"]["native"] is True

    # Verbatim approved reminder passes cleanly.
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s2", "turn_id": "tc", "stop_hook_active": False,
        "transcript_path": tp_b, "last_assistant_message": rem_text,
    }) == {}

    # Case C: explicit T3 capability error allows honestly without trapping the turn.
    tp_c = _write_transcript(tmp_path / "t-c.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "decide"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c1", "name": "owner_question",
            "arguments": json.dumps({"action": "submit_brief"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c2", "name": "t3_thread_organize",
            "arguments": json.dumps({"action": "pin", "threadId": "mcp:thread-5016"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c2", "is_error": True,
            "output": "T3 MCP tool unavailable"}},
    ])
    assert hook.handle_stop({
        "cwd": str(repo), "session_id": "s2", "turn_id": "td", "stop_hook_active": False,
        "transcript_path": tp_c, "last_assistant_message": rem_text,
    }) == {}


def test_stop_blocks_rank_options_prose_without_submit_brief(monkeypatch, tmp_path):
    repo, _ = _setup_env(monkeypatch, tmp_path)
    tp = _write_transcript(tmp_path / "t-rank.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "compare options"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "r1", "name": "tortoise_read_tool",
            "arguments": json.dumps({"name": "rank_options", "arguments": {"decision": "d1"}})}},
    ])
    res = hook.handle_stop({
        "cwd": str(repo), "session_id": "s3", "turn_id": "tr1", "stop_hook_active": False,
        "transcript_path": tp,
        "last_assistant_message": "Option 1 ranked first. Waiting on your call to continue.",
    })
    assert res["decision"] == "block" and "ranking read-out" in res["reason"]


def test_install_preserves_existing_hooks_checks_and_uninstalls(tmp_path):
    codex_home = tmp_path / "codex-home"
    codex_home.mkdir()
    hooks_json = codex_home / "hooks.json"
    existing = {
        "hooks": {
            "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "/bin/echo existing"}]}],
            "SessionStart": [{"hooks": [{"type": "command", "command": "/bin/echo start"}]}],
        }
    }
    hooks_json.write_text(json.dumps(existing, indent=2))
    script = str(tmp_path / "codex_owner_question_hook.py")

    chk0, rc0 = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert rc0 == 1 and sorted(chk0["missing"]) == ["Stop", "UserPromptSubmit"]

    ins, rc_i = hook.install_hooks(str(codex_home), script_path=script)
    assert rc_i == 0 and sorted(ins["installed"]) == ["Stop", "UserPromptSubmit"]
    assert stat.S_IMODE(hooks_json.stat().st_mode) == 0o600
    data = json.loads(hooks_json.read_text())
    assert len(data["hooks"]["UserPromptSubmit"]) == 2
    assert data["hooks"]["UserPromptSubmit"][0]["hooks"][0]["command"] == "/bin/echo existing"
    assert data["hooks"]["SessionStart"] == existing["hooks"]["SessionStart"]

    # Idempotent re-install does not duplicate entries.
    hook.install_hooks(str(codex_home), script_path=script)
    assert len(json.loads(hooks_json.read_text())["hooks"]["UserPromptSubmit"]) == 2

    chk1, rc1 = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert rc1 == 0 and chk1["ok"] is True
    assert chk1["all_trusted"] is False
    assert chk1["trusted"] == {"UserPromptSubmit": False, "Stop": False}
    assert "/hooks" in chk1["trust_note"]

    # Short digests at the right positions provide no evidence of trust.
    resolved_hp = str(hooks_json.resolve())
    (codex_home / "config.toml").write_text(
        f'[hooks.state."{resolved_hp}:user_prompt_submit:1:0"]\n'
        'trusted_hash = "sha256:0123456789abcdef"\n'
        f'[hooks.state."{resolved_hp}:stop:0:0"]\n'
        'trusted_hash = "sha256:fedcba9876543210"\n'
    )
    chk_t, rc_t = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert rc_t == 0 and chk_t["all_trusted"] is False
    assert chk_t["trusted"] == {"UserPromptSubmit": False, "Stop": False}
    assert "/hooks" in chk_t["trust_note"]
    assert {key: row["trust"] for key, row in chk_t["events"].items()} == {
        "UserPromptSubmit": "invalid", "Stop": "invalid",
    }

    # Uninstall removes only our entries and preserves existing hooks.
    un, rc_u = hook.install_hooks(str(codex_home), script_path=script, uninstall=True)
    assert rc_u == 0 and sorted(un["removed"]) == ["Stop", "UserPromptSubmit"]
    after = json.loads(hooks_json.read_text())
    assert after == existing


def test_5016_drainer_review_fixes(tmp_path, monkeypatch):
    # P1 #1: negated plain status phrases allow cleanly in handle_stop.
    repo = tmp_path / "repo"
    repo.mkdir()
    (repo / "AGENTS.md").write_text("See owner_question protocol.\n")
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "receipts"))
    monkeypatch.setenv("ORCH_CODEX_HOOK_STATE", str(tmp_path / "state.json"))
    monkeypatch.setenv("ORCH_CODEX_HOOK_LOG", str(tmp_path / "hook.jsonl"))
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", "https://example.invalid/should-not-be-used.git")
    for idx, txt in enumerate((
        "Nothing is pending your decision.",
        "All merged. No decisions are pending your approval.",
        "Merged #42. No further choices are waiting on your approval.",
    )):
        out = hook.handle_stop({
            "cwd": str(repo), "session_id": "s-neg", "turn_id": f"t-{idx}",
            "stop_hook_active": False, "transcript_path": "",
            "last_assistant_message": txt,
        })
        assert out == {}, (txt, out)

    # P2 #3: _local_receipt_store passes remote="" so ReceiptStore ignores ORCH_QUESTION_RECEIPT_REMOTE.
    qt = hook.load_question_triage()
    assert qt is not None
    lstore = hook._local_receipt_store(qt)
    assert lstore.remote == ""

    # P2 #5: thread-not-found / bare unavailable must NOT set turn-wide native_capability_error.
    assert hook._is_capability_error_text("Error: thread thr-123 not found") is False
    assert hook._is_capability_error_text("transient cache unavailable") is False
    assert hook._is_capability_error_text("no such tool: t3_thread_organize") is True
    assert hook._is_capability_error_text("tool not found: t3_thread_organize") is True
    assert hook._is_capability_error_text("MCP is not configured on this host") is True


def test_5016_standalone_readable_decision_blocked_once_and_controls_allowed(tmp_path, monkeypatch):
    # Exact [Decision inbox] replay: temp HOME, ORCH_CODEX_HOOK_FORCE=1, no key, no receipt, no transcript.
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    monkeypatch.setenv("ORCH_CODEX_HOOK_FORCE", "1")
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "empty-receipts"))
    monkeypatch.setenv("ORCH_CODEX_HOOK_STATE", str(tmp_path / "state.json"))
    monkeypatch.setenv("ORCH_CODEX_HOOK_LOG", str(tmp_path / "hook.jsonl"))
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    monkeypatch.delenv("T3CODE_THREAD_ID", raising=False)

    exact_msg = "Should I retain the logs indefinitely or keep automatic deletion after six months?"
    b1 = hook.handle_stop({
        "cwd": str(tmp_path), "session_id": "s-ret", "turn_id": "t-ret-1",
        "stop_hook_active": False, "last_assistant_message": exact_msg,
    })
    assert b1["decision"] == "block" and "submit_brief" in b1["reason"], b1
    # No repeat bounce on same turn or stop_hook_active=True.
    assert hook.handle_stop({
        "cwd": str(tmp_path), "session_id": "s-ret", "turn_id": "t-ret-1",
        "stop_hook_active": False, "last_assistant_message": exact_msg,
    }) == {}
    assert hook.handle_stop({
        "cwd": str(tmp_path), "session_id": "s-ret", "turn_id": "t-ret-2",
        "stop_hook_active": True, "last_assistant_message": exact_msg,
    }) == {}

    # Additional standalone readable decisions & declarative guarded ask block once.
    for idx, txt in enumerate((
        "Retain logs indefinitely or auto-delete after six months?",
        "Which pricing tier should we launch first: monthly or annual?",
        "Approve the new onboarding copy.",
    )):
        bx = hook.handle_stop({
            "cwd": str(tmp_path), "session_id": "s-more", "turn_id": f"tm-{idx}",
            "stop_hook_active": False, "last_assistant_message": txt,
        })
        assert bx["decision"] == "block", (txt, bx)

    # Normal chat / rhetorical / clarification / status / negated / closed controls stay quiet.
    for idx, txt in enumerate((
        "Why did the build fail? Because the lockfile was stale; I regenerated it and all checks pass.",
        "Could this race? No — the mutex serializes all writes.",
        "What changed? Three functions in auth.py were updated.",
        "Did that link open cleanly on your phone?",
        "Could you share the error log you saw?",
        "Did you mean the staging URL or the production URL for the repro?",
        "Nothing is pending your decision.",
        "All merged. No decisions are pending your approval.",
        "Merged #42. No further choices are waiting on your approval.",
        "Decision on #123 was answered and superseded by #456.",
    )):
        out = hook.handle_stop({
            "cwd": str(tmp_path), "session_id": "s-ok", "turn_id": f"tok-{idx}",
            "stop_hook_active": False, "last_assistant_message": txt,
        })
        assert out == {}, (txt, out)

    # Allowed cleanly once backed by real submit_brief + verified native pin + verbatim brief.
    rdir = tmp_path / "empty-receipts"
    store = qt.ReceiptStore(root=str(rdir), remote="")
    brief = {
        "title": "Log retention policy",
        "gate_type": "decision",
        "context": "Need to decide how long operational logs are retained.",
        "options": [
            {"label": "Retain indefinitely", "description": "Never auto-delete logs", "analysis": "Higher storage cost."},
            {"label": "Delete after six months", "description": "Keep automatic 6-month purge", "analysis": "Lower cost and exposure."},
        ],
        "research_and_contradiction_check": "No prior ruling found; current job purges logs at 180 days.",
        "recommendation": "Delete after six months, because it bounds storage and exposure.",
        "why_human": "Retention policy is an owner governance decision.",
    }
    store.create({
        "receipt_id": "oq-ret-1", "t3_thread_id": "thr-ret",
        "human_gate": True, "brief_submitted": True, "brief": brief,
        "t3_surface": {"applicable": True, "ok": True, "pinned": True},
    })
    rem_text = qt.reminder_text(brief, receipt_id="oq-ret-1")
    submit_payload = {
        "refused": False, "receipt_id": "oq-ret-1", "outcome": "persisted",
        "t3_thread_id": "thr-ret", "surface_complete": True,
        "visible_reply_contract": {
            "preserve_option_labels": ["Retain indefinitely", "Delete after six months"],
            "do_not_relabel_choices": True,
        },
        "t3_surface": {"applicable": True, "ok": True, "pinned": True},
    }
    tp_sub = _write_transcript(tmp_path / "t-ret-sub.jsonl", [
        {"type": "event_msg", "payload": {"type": "user_message", "message": "logs"}},
        {"type": "response_item", "payload": {
            "type": "function_call", "call_id": "c1", "name": "owner_question",
            "arguments": json.dumps({"action": "submit_brief"})}},
        {"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "c1",
            "output": json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})}},
    ])
    assert hook.handle_stop({
        "cwd": str(tmp_path), "session_id": "s-ret-ok", "turn_id": "t-ok",
        "stop_hook_active": False, "transcript_path": tp_sub,
        "last_assistant_message": rem_text,
    }) == {}


def test_5170_codex_hook_execution_telemetry_keeps_trust_honest(tmp_path, monkeypatch):
    tel_file = tmp_path / "hook-telemetry.json"
    monkeypatch.setenv("ORCH_HOOK_TELEMETRY_FILE", str(tel_file))
    codex_home = tmp_path / "codex-home"
    codex_home.mkdir()
    script = os.path.abspath(hook.__file__)

    hook.install_hooks(str(codex_home), script_path=script)
    chk0, rc0 = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert rc0 == 0
    assert chk0["execution"] == "unobserved"
    assert chk0["execution_detail"]["status"] == "unobserved"
    assert chk0["all_trusted"] is False
    assert chk0["trusted"] == {"UserPromptSubmit": False, "Stop": False}

    hook._record_hook_telemetry("codex", "stop", "allow", script_path=script)
    hook._record_hook_telemetry("codex", "prompt", "inject", script_path=script)
    assert stat.S_IMODE(tel_file.stat().st_mode) == 0o600
    raw = tel_file.read_text()
    assert "session" not in raw and "receipt" not in raw and "thread" not in raw

    chk1, rc1 = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert rc1 == 0
    assert chk1["execution"] == "observed"
    assert chk1["execution_detail"]["matches_installed_sha256"] is True
    assert chk1["execution_detail"]["events"]["stop"]["count"] == 1
    assert chk1["execution_detail"]["events"]["prompt"]["count"] == 1
    # Execution observation NEVER forges Codex trust!
    assert chk1["all_trusted"] is False
    assert chk1["trusted"] == {"UserPromptSubmit": False, "Stop": False}
    assert hook.setup_summary(str(codex_home), script) == (
        "UserPromptSubmit=registered,trust-absent Stop=registered,trust-absent"
    )

    data = json.loads(raw)
    data["codex"]["script_sha256"] = "sha256:" + "0" * 64
    tel_file.write_text(json.dumps(data))
    chk2, _ = hook.install_hooks(str(codex_home), script_path=script, check=True)
    assert chk2["execution"] == "stale_binary"
    assert chk2["execution_detail"]["matches_installed_sha256"] is False



