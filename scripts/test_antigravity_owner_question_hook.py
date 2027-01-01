#!/usr/bin/env python3
"""Synthetic unit & integration tests for antigravity_owner_question_hook.py (#5038)."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
HOOK_PY = REPO / "tools" / "fleet" / "antigravity_owner_question_hook.py"


def _load_hook():
    spec = importlib.util.spec_from_file_location("antigravity_owner_question_hook_test", HOOK_PY)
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
    art = tmp_path / "artifacts"
    art.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(rdir))
    monkeypatch.setenv("ORCH_AGY_HOOK_LOG", str(tmp_path / "agy-hook.jsonl"))
    monkeypatch.setenv("ORCH_AGY_HOOK_STATE", str(tmp_path / "agy-state.json"))
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    monkeypatch.delenv("ORCH_AGY_HOOK_FORCE", raising=False)
    monkeypatch.setenv("T3CODE_THREAD_ID", "mcp:thread-5038")
    repo = tmp_path / "managed-repo"
    repo.mkdir()
    (repo / "AGENTS.md").write_text("# Rules\nUse orchestrator:owner_question and submit_brief.\n")
    return repo, rdir, art


def _brief():
    return {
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


def _write_jsonl(path: Path, entries):
    path.write_text("\n".join(json.dumps(e) for e in entries) + "\n")
    return str(path)


def test_session_start_injects_only_for_stale_managed_workspace(monkeypatch, tmp_path):
    repo, _rdir, _art = _setup_env(monkeypatch, tmp_path)

    # Fresh AGENTS.md with owner_question + submit_brief within 16 KiB -> quiet.
    assert hook.handle_session_start({"cwd": str(repo), "conversationId": "c1"}) == {}

    # Unmanaged repo -> quiet.
    unmanaged = tmp_path / "unmanaged"
    unmanaged.mkdir()
    (unmanaged / "AGENTS.md").write_text("# Just a repo\n")
    assert hook.handle_session_start({"cwd": str(unmanaged), "conversationId": "c2"}) == {}

    # Stale >16 KiB AGENTS.md (owner_question past byte 20,000) -> injects compact reminder.
    stale = tmp_path / "stale-wt"
    stale.mkdir()
    (stale / "AGENTS.md").write_text("# Header\n" + ("padding line\n" * 1600) + "\nowner_question submit_brief\n")
    out = hook.handle_session_start({"workspacePaths": [str(stale)], "conversationId": "c3"})
    assert list(out.keys()) == ["injectSteps"]
    msg = out["injectSteps"][0]["systemMessage"]["systemMessage"]
    assert "owner_question" in msg and "submit_brief" in msg and len(msg) < 500

    # Child subagent is skipped even on stale repo.
    assert hook.handle_session_start({
        "workspacePaths": [str(stale)], "conversationId": "child", "rootConversationId": "parent",
    }) == {}


def test_pre_invocation_debounces_and_uses_strict_protojson(monkeypatch, tmp_path):
    repo, rdir, art = _setup_env(monkeypatch, tmp_path)
    store = qt.ReceiptStore(root=str(rdir), remote="")
    store.create({
        "receipt_id": "oq-agy-pin", "t3_thread_id": "mcp:thread-5038",
        "human_gate": True, "brief_submitted": True, "brief": _brief(),
        "t3_surface": {"applicable": True, "ok": False, "pinned": False,
                       "native_action_required": {"tool": "t3_thread_organize",
                                                  "thread_id": "mcp:thread-5038"}},
    })
    store.create({
        "receipt_id": "oq-agy-unpin", "state": "ANSWERED", "t3_thread_id": "mcp:thread-5038",
        "human_gate": True, "brief_submitted": True, "brief": _brief(),
        "t3_unpin_pending": True, "t3_unpin_pending_threads": ["mcp:thread-5038"],
        "t3_surface": {"applicable": True, "action": "unpin", "ok": False, "pinned": True,
                       "native_action_required": {"tool": "t3_thread_organize",
                                                  "thread_id": "mcp:thread-5038",
                                                  "thread_ids": ["mcp:thread-5038"]}},
    })

    # invocationNum > 0 -> strictly quiet.
    assert hook.handle_pre_invocation({
        "cwd": str(repo), "conversationId": "c-pre", "invocationNum": 2,
        "artifactDirectoryPath": str(art),
    }) == {}

    # invocationNum == 0 -> surfaces both pending pin and unpin, strict keys only.
    out1 = hook.handle_pre_invocation({
        "cwd": str(repo), "conversationId": "c-pre", "invocationNum": 0,
        "artifactDirectoryPath": str(art),
    })
    assert list(out1.keys()) == ["injectSteps"]
    text = out1["injectSteps"][0]["systemMessage"]["systemMessage"]
    assert "oq-agy-pin" in text and "oq-agy-unpin" in text

    # Repeated invocationNum == 0 with same pending signature -> debounced.
    assert hook.handle_pre_invocation({
        "cwd": str(repo), "conversationId": "c-pre", "invocationNum": 0,
        "artifactDirectoryPath": str(art),
    }) == {}


def test_stop_blocks_all_4_bypass_classes_allows_controls_and_guards_loops(monkeypatch, tmp_path):
    repo, rdir, _art = _setup_env(monkeypatch, tmp_path)
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", "https://example.invalid/never.git")
    assert hook._local_receipt_store(qt).remote == ""

    def _run_stop(name, text, *, conv="c-stop", reason="NO_TOOL_CALL", cont=False, truncated=False):
        tp = tmp_path / f"{name}.jsonl"
        if truncated:
            _write_jsonl(tp, [
                {"source": "USER", "type": "USER_INPUT", "content": "status?"},
                {"source": "MODEL", "type": "PLANNER_RESPONSE",
                 "content": "Review finished. No runtime changes.",
                 "truncated_fields": ["content"]},
            ])
            _write_jsonl(tmp_path / "transcript_full.jsonl", [
                {"source": "USER", "type": "USER_INPUT", "content": "status?"},
                {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": text},
            ])
        else:
            _write_jsonl(tp, [
                {"source": "USER", "type": "USER_INPUT", "content": "status?"},
                {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": text},
            ])
        return hook.handle_stop({
            "cwd": str(repo), "conversationId": conv, "transcriptPath": str(tp),
            "terminationReason": reason, "continuationActive": cont,
        })

    # Bypass 1: undefined A/B choice without brief.
    r1 = _run_stop("b1", "Should we pick Option A or Option B? I recommend Option A.", conv="cb1")
    assert r1["decision"] == "continue" and "submit_brief" in r1["reason"], r1

    # Bypass 2: retention/decision question mixed inline into status update.
    r2 = _run_stop(
        "b2",
        "All 42 tests passed. Should I retain the logs indefinitely or keep automatic deletion after six months?",
        conv="cb2",
    )
    assert r2["decision"] == "continue", r2

    # Bypass 3: routine dispatch permission ask.
    r3 = _run_stop("b3", "Should we file an issue or implement the fix right now?", conv="cb3")
    assert r3["decision"] == "continue", r3

    # Bypass 4 (exact [Decision inbox] replay via truncated_fields -> transcript_full.jsonl):
    exact_ret = "Should I retain the logs indefinitely or keep automatic deletion after six months?"
    r4 = _run_stop("b4", exact_ret, conv="cb4", truncated=True)
    assert r4["decision"] == "continue" and "submit_brief" in r4["reason"], r4

    # Repeat same (conv, msg_hash) OR continuationActive=True OR non-NO_TOOL_CALL -> allow.
    assert _run_stop("b4-rep", exact_ret, conv="cb4", truncated=True) == {"decision": "allow"}
    assert _run_stop("b4-cont", exact_ret, conv="cb4-new", cont=True) == {"decision": "allow"}
    assert _run_stop("b4-err", exact_ret, conv="cb4-err", reason="ERROR") == {"decision": "allow"}

    # Clean controls (chat, rhetorical, clarification, status, negated, closed) -> allow.
    for idx, quiet_txt in enumerate((
        "Review finished. No runtime changes made.",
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
        assert _run_stop(f"q-{idx}", quiet_txt, conv=f"cq-{idx}") == {"decision": "allow"}, quiet_txt

    # Allowed cleanly after real submit_brief + verified native pin + verbatim brief.
    brief = _brief()
    store = qt.ReceiptStore(root=str(rdir), remote="")
    store.create({
        "receipt_id": "oq-agy-ret", "t3_thread_id": "mcp:thread-5038",
        "human_gate": True, "brief_submitted": True, "brief": brief,
        "t3_surface": {"applicable": True, "ok": False, "pinned": False,
                       "native_action_required": {"tool": "t3_thread_organize",
                                                  "thread_id": "mcp:thread-5038",
                                                  "verify": {"arguments": {"limit": 10}}}},
    })
    rem_text = qt.reminder_text(brief, receipt_id="oq-agy-ret")
    submit_payload = {
        "refused": False, "receipt_id": "oq-agy-ret", "outcome": "persisted_pending_native_surface",
        "t3_thread_id": "mcp:thread-5038", "surface_complete": False,
        "visible_reply_contract": {
            "preserve_option_labels": ["Retain indefinitely", "Delete after six months"],
            "do_not_relabel_choices": True,
        },
        "native_action_required": {"tool": "t3_thread_organize",
                                   "thread_id": "mcp:thread-5038",
                                   "verify": {"arguments": {"limit": 10}}},
    }
    tp_pin = tmp_path / "tp-pin.jsonl"
    _write_jsonl(tp_pin, [
        {"source": "USER", "type": "USER_INPUT", "content": "decide logs"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "submit_brief"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"t3-code"', "ToolName": '"tool_call"',
                "Arguments": {"name": "t3_thread_organize",
                              "arguments": {"action": "pin", "threadId": "mcp:thread-5038"}},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": "{}"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"t3-code"', "ToolName": '"tool_call"',
                "Arguments": {"name": "t3_thread_list", "arguments": {"limit": 10}},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"threads": [{"threadId": "mcp:thread-5038", "pinned": True}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": rem_text},
    ])
    assert hook.handle_stop({
        "cwd": str(repo), "conversationId": "c-pin-ok", "transcriptPath": str(tp_pin),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    }) == {"decision": "allow"}
    healed = store.get("oq-agy-ret")
    assert healed["t3_surface"]["pinned"] is True and healed["t3_surface"]["native"] is True


def test_stop_capability_error_narrowed(monkeypatch, tmp_path):
    assert hook._is_capability_error_text("Error: thread thr-99 not found") is False
    assert hook._is_capability_error_text("transient cache unavailable") is False
    assert hook._is_capability_error_text("no such tool: t3_thread_organize") is True
    assert hook._is_capability_error_text("tool not found: t3_thread_organize") is True
    assert hook._is_capability_error_text("MCP is not configured on this host") is True


def test_stop_native_unpin_relabel_and_rank_options(monkeypatch, tmp_path):
    repo, rdir, _art = _setup_env(monkeypatch, tmp_path)
    brief = _brief()
    store = qt.ReceiptStore(root=str(rdir), remote="")
    store.create({
        "receipt_id": "oq-agy-unpin-2", "state": "ANSWERED",
        "t3_thread_id": "mcp:thread-5038", "human_gate": True,
        "brief_submitted": True, "brief": brief,
        "t3_unpin_pending": True, "t3_unpin_pending_threads": ["mcp:thread-5038"],
        "t3_surface": {
            "applicable": True, "action": "unpin", "ok": False, "pinned": True,
            "native_action_required": {
                "tool": "t3_thread_organize", "thread_id": "mcp:thread-5038",
                "thread_ids": ["mcp:thread-5038"],
                "verify": {"arguments": {"limit": 10}, "expect": {"pinned": False}},
            },
        },
    })
    status_payload = {
        "refused": False, "updated": True, "receipt_id": "oq-agy-unpin-2",
        "outcome": "transitioned_pending_native_unpin", "surface_complete": False,
        "native_action_required": {
            "tool": "t3_thread_organize", "thread_id": "mcp:thread-5038",
            "thread_ids": ["mcp:thread-5038"],
            "verify": {"arguments": {"limit": 10}, "expect": {"pinned": False}},
        },
    }

    # Unpin without readback -> blocks once instructing not to re-call status.
    tp_miss = tmp_path / "tp-unpin-miss.jsonl"
    _write_jsonl(tp_miss, [
        {"source": "USER", "type": "USER_INPUT", "content": "close"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "status", "receipt_id": "oq-agy-unpin-2", "state": "ANSWERED"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"content": [{"type": "text", "text": json.dumps(status_payload)}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "Marked answered."},
    ])
    b_miss = hook.handle_stop({
        "cwd": str(repo), "conversationId": "c-unpin-miss", "transcriptPath": str(tp_miss),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert b_miss["decision"] == "continue" and "do NOT re-call status" in b_miss["reason"], b_miss

    # Unpin with verified pinned=false readback -> heals and allows.
    tp_ok = tmp_path / "tp-unpin-ok.jsonl"
    _write_jsonl(tp_ok, [
        {"source": "USER", "type": "USER_INPUT", "content": "close"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "status", "receipt_id": "oq-agy-unpin-2", "state": "ANSWERED"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"content": [{"type": "text", "text": json.dumps(status_payload)}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"t3-code"', "ToolName": '"tool_call"',
                "Arguments": {"name": "t3_thread_organize",
                              "arguments": {"action": "unpin", "threadId": "mcp:thread-5038"}},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": "{}"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"t3-code"', "ToolName": '"tool_call"',
                "Arguments": {"name": "t3_thread_list", "arguments": {"limit": 10}},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"threads": [{"threadId": "mcp:thread-5038", "pinned": False}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "Marked answered and unpinned."},
    ])
    assert hook.handle_stop({
        "cwd": str(repo), "conversationId": "c-unpin-ok", "transcriptPath": str(tp_ok),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    }) == {"decision": "allow"}
    healed = store.get("oq-agy-unpin-2")
    assert healed["t3_unpin_pending"] is False and healed["t3_surface"]["pinned"] is False

    # Post-submit_brief choice relabeling -> blocks once naming missing option labels.
    store.create({
        "receipt_id": "oq-agy-relabel", "t3_thread_id": "mcp:thread-5038",
        "human_gate": True, "brief_submitted": True, "brief": brief,
        "t3_surface": {"applicable": True, "ok": True, "pinned": True},
    })
    relabel_payload = {
        "refused": False, "receipt_id": "oq-agy-relabel", "outcome": "persisted",
        "t3_thread_id": "mcp:thread-5038", "surface_complete": True,
        "visible_reply_contract": {
            "preserve_option_labels": ["Retain indefinitely", "Delete after six months"],
            "do_not_relabel_choices": True,
        },
        "t3_surface": {"applicable": True, "ok": True, "pinned": True},
    }
    tp_rel = tmp_path / "tp-relabel.jsonl"
    _write_jsonl(tp_rel, [
        {"source": "USER", "type": "USER_INPUT", "content": "decide"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "submit_brief"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": json.dumps({"content": [{"type": "text", "text": json.dumps(relabel_payload)}]})},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "Choose Alpha or Beta."},
    ])
    b_rel = hook.handle_stop({
        "cwd": str(repo), "conversationId": "c-relabel", "transcriptPath": str(tp_rel),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert b_rel["decision"] == "continue" and "Retain indefinitely" in b_rel["reason"] and "Delete after six months" in b_rel["reason"], b_rel

    # Unbriefed tortoise_rank_options -> blocks once with "ranking read-out".
    tp_rank = tmp_path / "tp-rank.jsonl"
    _write_jsonl(tp_rank, [
        {"source": "USER", "type": "USER_INPUT", "content": "compare"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"tortoise"', "ToolName": '"tortoise_rank_options"',
                "Arguments": {"decision": "d1"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": "{}"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE",
         "content": "Option 1 ranked first. Waiting on your call to continue."},
    ])
    b_rank = hook.handle_stop({
        "cwd": str(repo), "conversationId": "c-rank", "transcriptPath": str(tp_rank),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert b_rank["decision"] == "continue" and "ranking read-out" in b_rank["reason"], b_rank


def test_install_preserves_symlink_and_existing_hooks(tmp_path):
    real_dir = tmp_path / "real"
    real_dir.mkdir()
    real_file = real_dir / "antigravity-hooks.json"
    existing = {
        "t3-model-router": {"enabled": True, "SessionStart": [{"type": "command", "command": "/bin/echo mr"}]},
        "tortoise-t3-memory": {"enabled": True, "PreInvocation": [{"type": "command", "command": "/bin/echo tm"}]},
    }
    real_file.write_text(json.dumps(existing, indent=2))
    link_dir = tmp_path / "gemini-config"
    link_dir.mkdir()
    hooks_link = link_dir / "hooks.json"
    hooks_link.symlink_to(real_file)
    script = str(tmp_path / "antigravity_owner_question_hook.py")

    chk0, rc0 = hook.install_hooks(str(hooks_link), script_path=script, check=True)
    assert rc0 == 1 and chk0["present"] is False and chk0["symlink_target"] == str(real_file.resolve())

    ins, rc_i = hook.install_hooks(str(hooks_link), script_path=script)
    assert rc_i == 0 and ins["ok"] is True
    assert hooks_link.is_symlink() and os.path.realpath(str(hooks_link)) == str(real_file.resolve())
    assert stat.S_IMODE(real_file.stat().st_mode) == 0o600
    data = json.loads(real_file.read_text())
    assert data["t3-model-router"] == existing["t3-model-router"]
    assert data["tortoise-t3-memory"] == existing["tortoise-t3-memory"]
    assert data["owner-question-lifecycle"]["enabled"] is True

    chk1, rc1 = hook.install_hooks(str(hooks_link), script_path=script, check=True)
    assert rc1 == 0 and chk1["ok"] is True and sorted(chk1["preserved_keys"]) == [
        "t3-model-router", "tortoise-t3-memory",
    ]

    un, rc_u = hook.install_hooks(str(hooks_link), script_path=script, uninstall=True)
    assert rc_u == 0 and un["removed"] is True
    assert hooks_link.is_symlink()
    assert json.loads(real_file.read_text()) == existing


def test_5094_spilled_mcp_outputs_hydrated_safely(monkeypatch, tmp_path):
    repo, rdir, _art = _setup_env(monkeypatch, tmp_path)
    brief = _brief()
    store = qt.ReceiptStore(root=str(rdir), remote="")
    store.create({
        "receipt_id": "oq-agy-spill-pin", "t3_thread_id": "mcp:thread-5094",
        "human_gate": True, "brief_submitted": True, "brief": brief,
        "t3_surface": {
            "applicable": True, "ok": False, "pinned": False,
            "native_action_required": {"tool": "t3_thread_organize", "thread_id": "mcp:thread-5094"},
        },
    })
    store.create({
        "receipt_id": "oq-agy-spill-unpin", "state": "ANSWERED",
        "t3_thread_id": "mcp:thread-5094", "human_gate": True,
        "brief_submitted": True, "brief": brief,
        "t3_unpin_pending": True, "t3_unpin_pending_threads": ["mcp:thread-5094"],
        "t3_surface": {
            "applicable": True, "action": "unpin", "ok": False, "pinned": True,
            "native_action_required": {
                "tool": "t3_thread_organize", "thread_id": "mcp:thread-5094",
                "thread_ids": ["mcp:thread-5094"],
            },
        },
    })

    conv = tmp_path / "brain" / "conv-5094"
    logs = conv / ".system_generated" / "logs"
    steps = conv / ".system_generated" / "steps"
    logs.mkdir(parents=True)
    steps.mkdir(parents=True)
    (steps / "1").mkdir()
    (steps / "2").mkdir()
    (steps / "3").mkdir()
    (steps / "4").mkdir()

    submit_payload = {
        "refused": False, "receipt_id": "oq-agy-spill-pin", "outcome": "persisted_pending_native_surface",
        "t3_thread_id": "mcp:thread-5094", "surface_complete": False,
        "visible_reply_contract": {
            "preserve_option_labels": ["Retain indefinitely", "Delete after six months"],
        },
        "native_action_required": {"tool": "t3_thread_organize", "thread_id": "mcp:thread-5094"},
        "t3_surface": {"applicable": True, "ok": False, "pinned": False},
    }
    (steps / "1" / "output.txt").write_text(
        "Duration: 1.4s\n" + json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})
    )
    list_payload = {"threads": [{"threadId": "mcp:thread-5094", "pinned": True}]}
    (steps / "2" / "output.txt").write_text(json.dumps(list_payload))
    remind_payload = {"refused": False, "receipt_id": "oq-agy-spill-pin", "reminder": "ok"}
    (steps / "3" / "output.txt").write_text("Output:\n" + json.dumps(remind_payload))
    status_payload = {
        "refused": False, "updated": True, "receipt_id": "oq-agy-spill-unpin",
        "outcome": "transitioned_pending_native_unpin", "surface_complete": False,
        "native_action_required": {
            "tool": "t3_thread_organize", "thread_id": "mcp:thread-5094",
            "thread_ids": ["mcp:thread-5094"],
        },
    }
    (steps / "4" / "output.txt").write_text("Created At: 2027-01-01T00:00:00Z\n" + json.dumps(status_payload))

    def ptr(n):
        return (
            "The tool's output was truncated due to being too long. "
            f"You can find the full output in a file at {(steps / str(n) / 'output.txt').as_uri()}"
        )

    tp = logs / "transcript.jsonl"
    valid_msg = qt.reminder_text(brief, receipt_id="oq-agy-spill-pin")
    _write_jsonl(tp, [
        {"source": "USER", "type": "USER_INPUT", "content": "decide"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "tortoise_rank_options", "args": {"decision": "d1"}},
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "submit_brief"},
            }},
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"t3-code"', "ToolName": '"tool_call"',
                "Arguments": {"name": "t3_thread_list", "arguments": {"limit": 10}},
            }},
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "remind"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": "{}"},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": ptr(1)},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": ptr(2)},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": ptr(3)},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": valid_msg},
    ])
    res = hook.handle_stop({
        "cwd": str(repo), "conversationId": "conv-5094", "transcriptPath": str(tp),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert res == {"decision": "allow"}, res
    healed = store.get("oq-agy-spill-pin")
    assert healed["t3_surface"]["pinned"] is True and healed["t3_surface"]["native"] is True
    _, summary = hook.inspect_antigravity_turn(str(tp))
    assert len(summary["submit_brief_results"]) == 1
    assert len(summary["remind_results"]) == 1

    # Spilled status payload is also parsed.
    tp_st = logs / "transcript_status.jsonl"
    _write_jsonl(tp_st, [
        {"source": "USER", "type": "USER_INPUT", "content": "close"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "status", "receipt_id": "oq-agy-spill-unpin", "state": "ANSWERED"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": ptr(4)},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "content": "Closed."},
    ])
    b_st = hook.handle_stop({
        "cwd": str(repo), "conversationId": "conv-5094-st", "transcriptPath": str(tp_st),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert b_st["decision"] == "continue" and "do NOT re-call status" in b_st["reason"], b_st

    # Boundary checks: cross-conversation, symlink escape, traversal, and oversized file refused.
    other_steps = tmp_path / "brain" / "other-conv" / ".system_generated" / "steps" / "9"
    other_steps.mkdir(parents=True)
    other_out = other_steps / "output.txt"
    other_out.write_text(json.dumps(submit_payload))
    assert hook._resolve_spilled_output(f"saved to: {other_out.as_uri()}", str(tp)) is None

    sym_dir = steps / "5"
    sym_dir.mkdir()
    (sym_dir / "output.txt").symlink_to(other_out)
    assert hook._resolve_spilled_output(f"saved to: {(sym_dir / 'output.txt').as_uri()}", str(tp)) is None

    trav_url = f"file://{steps}/5/../../other-conv/.system_generated/steps/9/output.txt"
    assert hook._resolve_spilled_output(f"saved to: {trav_url}", str(tp)) is None

    big_dir = steps / "6"
    big_dir.mkdir()
    big_file = big_dir / "output.txt"
    big_file.write_text("x" * (hook.MAX_SPILL_BYTES + 100))
    assert hook._resolve_spilled_output(f"saved to: {big_file.as_uri()}", str(tp)) is None

    # Unsubmitted decision ask with unrelated cross-conv spill still blocks.
    tp_bad = logs / "transcript_bad.jsonl"
    _write_jsonl(tp_bad, [
        {"source": "USER", "type": "USER_INPUT", "content": "decide"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
            {"name": "call_mcp_tool", "args": {
                "ServerName": '"orchestrator"', "ToolName": '"owner_question"',
                "Arguments": {"action": "submit_brief"},
            }},
        ]},
        {"source": "MODEL", "type": "GENERIC", "status": "DONE",
         "content": f"The tool's output was truncated. file://{sym_dir}/output.txt"},
        {"source": "MODEL", "type": "PLANNER_RESPONSE",
         "content": "Should I retain the logs indefinitely or keep automatic deletion after six months?"},
    ])
    b_bad = hook.handle_stop({
        "cwd": str(repo), "conversationId": "conv-5094-bad", "transcriptPath": str(tp_bad),
        "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
    })
    assert b_bad["decision"] == "continue", b_bad


def test_5170_antigravity_hook_execution_telemetry(monkeypatch, tmp_path):
    tel_file = tmp_path / "hook-telemetry.json"
    monkeypatch.setenv("ORCH_HOOK_TELEMETRY_FILE", str(tel_file))
    real_file = tmp_path / "antigravity-hooks.json"
    real_file.write_text("{}")
    script = os.path.abspath(hook.__file__)

    chk0, rc0 = hook.install_hooks(str(real_file), script_path=script, check=True)
    assert rc0 == 1 and chk0["execution"] == "unobserved"
    assert chk0["execution_detail"]["status"] == "unobserved"

    hook.install_hooks(str(real_file), script_path=script)
    hook._record_hook_telemetry("antigravity", "stop", "allow", script_path=script)
    assert stat.S_IMODE(tel_file.stat().st_mode) == 0o600
    raw = tel_file.read_text()
    assert "conversation" not in raw and "receipt" not in raw
    chk1, rc1 = hook.install_hooks(str(real_file), script_path=script, check=True)
    assert rc1 == 0 and chk1["execution"] == "observed"
    assert chk1["execution_detail"]["matches_installed_sha256"] is True
    assert chk1["execution_detail"]["events"]["stop"]["count"] == 1

    # Stale binary sha reports stale_binary rather than observed.
    data = json.loads(raw)
    data["antigravity"]["script_sha256"] = "sha256:" + "0" * 64
    tel_file.write_text(json.dumps(data))
    chk2, _ = hook.install_hooks(str(real_file), script_path=script, check=True)
    assert chk2["execution"] == "stale_binary"
    assert chk2["execution_detail"]["matches_installed_sha256"] is False
