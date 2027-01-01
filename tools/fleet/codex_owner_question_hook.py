#!/usr/bin/env python3
"""codex_owner_question_hook.py — interactive Codex lifecycle guard for owner decisions (#5016).

Three subcommands (stdlib-only, fast & offline on the hot path):

  prompt    Codex `UserPromptSubmit` hook. Injects a compact (<500 char) reminder of the
            mandatory `orchestrator:owner_question` / native-pin / self-contained reminder
            contract into BOTH new and resumed sessions for managed repos, including
            registered linked worktrees with missing or outdated instructions. Also
            surfaces any local OPEN receipt awaiting native pinning on `T3CODE_THREAD_ID`.

  stop      Codex `Stop` hook. Checks `last_assistant_message` and the current turn in
            `transcript_path` (with `stop_hook_active` + per-turn marker loop guards so a
            turn can never be blocked more than once):
              1. Pending `native_action_required` after an accepted `submit_brief`:
                 - If transcript proves `t3_thread_organize(pin)` + `t3_thread_list`
                   returned `pinned: true` for that thread, heals the local receipt via
                   `reconcile_native_surface()`.
                 - If transcript shows an explicit T3 capability error, allows once.
                 - Otherwise blocks ONCE without resubmitting `submit_brief`.
              2. Post-`submit_brief` drift / relabeling: blocks ONCE if approved option
                 labels or brief context/options/recommendation were dropped or relabeled.
              3. Unbriefed owner asks, contextless pending-decision reminders, or prose
                 after `rank_options` / `tortoise_rank_options` without `submit_brief`:
                 blocks ONCE; leaves plain status updates and closed/superseded decision
                 reports completely quiet (`{}`).

  install   Idempotently merges/checks/removes ONLY this hook's `UserPromptSubmit` and
            `Stop` entries in `$CODEX_HOME/hooks.json` (atomic 0600 write), preserving all
            existing hooks untouched.

Zero live notifications, zero network classifier calls on the hook path.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import re
import stat
import sys
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
HOOK_MARKER = "codex_owner_question_hook.py"

DEFAULT_LOG_REL = os.path.join(".pi", "agent", "state", "codex-owner-question-hook.jsonl")
DEFAULT_STATE_REL = os.path.join(".pi", "agent", "state", "codex-owner-question-hook-state.json")
DEFAULT_TELEMETRY_REL = os.path.join(".pi", "agent", "state", "hook-telemetry.json")
DEFAULT_MAX_LOG_BYTES = 512 * 1024
MAX_BLOCKED_TURNS = 500

_ISSUE_NUM_RE = re.compile(r"(?:^|[^A-Za-z0-9/])#(\d+)\b")


# ── module loading ───────────────────────────────────────────────────────────────────────────

def _find_module(env_var: str, candidates: Iterable[str]) -> Optional[str]:
    override = str(os.environ.get(env_var) or "").strip()
    if override and os.path.isfile(override):
        return override
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    return None


def _load_py(name: str, path: str) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load module %s from %s" % (name, path))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def load_question_triage() -> Optional[Any]:
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    infra = str(os.environ.get("AGENT_INFRA_PATH") or "").strip()
    cands = [
        os.path.join(REPO_ROOT, "mcp-servers", "orchestrator", "question_triage.py"),
        os.path.join(infra, "mcp-servers", "orchestrator", "question_triage.py") if infra else "",
        os.path.join(HERE, "question_triage.py"),
        os.path.join(os.path.dirname(HERE), "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "fleet", "question_triage.py"),
        os.path.join(home, "agent-infra", "mcp-servers", "orchestrator", "question_triage.py"),
    ]
    path = _find_module("ORCH_QUESTION_TRIAGE_PY", cands)
    if not path:
        return None
    try:
        return _load_py("codex_hook_question_triage", path)
    except Exception:  # noqa: BLE001
        return None


def load_triage() -> Optional[Any]:
    override = str(os.environ.get("ORCH_TRIAGE_PY") or "").strip()
    if override and os.path.isfile(override):
        try:
            return _load_py("codex_hook_triage", override)
        except Exception:  # noqa: BLE001
            return None
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    infra = str(os.environ.get("AGENT_INFRA_PATH") or "").strip()
    dirs = [
        HERE,
        os.path.join(REPO_ROOT, "tools", "fleet"),
        os.path.join(infra, "tools", "fleet") if infra else "",
        os.path.join(home, ".pi", "agent", "scripts", "fleet"),
        os.path.join(home, "agent-infra", "tools", "fleet"),
    ]
    import importlib
    for d in dirs:
        if not d or not os.path.isdir(d):
            continue
        if d not in sys.path:
            sys.path.insert(0, d)
        try:
            return importlib.import_module("triage")
        except Exception:  # noqa: BLE001
            continue
    return None


# ── state / logging / managed-repo detection ─────────────────────────────────────────────────

def _now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _state_dir_home() -> str:
    return os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")


def _default_log_path() -> str:
    return os.environ.get("ORCH_CODEX_HOOK_LOG") or os.path.join(_state_dir_home(), DEFAULT_LOG_REL)


def _default_state_path() -> str:
    return os.environ.get("ORCH_CODEX_HOOK_STATE") or os.path.join(_state_dir_home(), DEFAULT_STATE_REL)


def _telemetry_path() -> str:
    return os.environ.get("ORCH_HOOK_TELEMETRY_FILE") or os.path.join(
        _state_dir_home(), DEFAULT_TELEMETRY_REL)


def _script_sha256(path: Optional[str] = None) -> str:
    target = os.path.abspath(path or __file__)
    try:
        with open(target, "rb") as fh:
            return "sha256:" + hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return ""


def _record_hook_telemetry(provider: str, event: str, verdict: str, *,
                           script_path: Optional[str] = None) -> None:
    """Best-effort atomic 0600 heartbeat with non-sensitive execution metadata only."""
    try:
        path = _telemetry_path()
        data: Dict[str, Any] = {}
        if os.path.exists(path):
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    parsed = json.load(fh)
                if isinstance(parsed, dict):
                    data = parsed
            except Exception:  # noqa: BLE001
                data = {}
        entry = data.get(provider) if isinstance(data.get(provider), dict) else {}
        events = entry.get("events") if isinstance(entry.get("events"), dict) else {}
        ev = events.get(event) if isinstance(events.get(event), dict) else {}
        now = _now_iso()
        digest = _script_sha256(script_path)
        count = ev.get("count")
        events[event] = {
            "last_fired_at": now,
            "last_verdict": str(verdict or "unknown"),
            "count": (count + 1) if type(count) is int and count >= 0 else 1,
            "script_sha256": digest,
        }
        data[provider] = {
            "last_fired_at": now,
            "script_sha256": digest,
            "events": events,
        }
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(4).hex())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(data, fh, sort_keys=True)
                fh.write("\n")
                fh.flush()
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
    except Exception:  # noqa: BLE001
        pass


def _read_hook_telemetry(provider: str, installed_script_path: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {
        "status": "unobserved",
        "last_fired_at": None,
        "age_seconds": None,
        "matches_installed_sha256": None,
        "events": {},
    }
    path = _telemetry_path()
    if not os.path.exists(path):
        return out
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:  # noqa: BLE001
        return out
    entry = data.get(provider) if isinstance(data, dict) else None
    if not isinstance(entry, dict):
        return out
    last_raw = entry.get("last_fired_at")
    recorded_sha = str(entry.get("script_sha256") or "")
    events = entry.get("events") if isinstance(entry.get("events"), dict) else {}
    installed_sha = _script_sha256(installed_script_path)
    matches = bool(installed_sha and recorded_sha and recorded_sha == installed_sha)
    age_s: Optional[float] = None
    if isinstance(last_raw, str) and last_raw.strip():
        try:
            dt = datetime.datetime.fromisoformat(last_raw.replace("Z", "+00:00"))
            age_s = round(max(0.0, (datetime.datetime.now(datetime.timezone.utc) - dt).total_seconds()), 2)
        except ValueError:
            age_s = None
    out.update({
        "status": "observed" if matches else ("stale_binary" if last_raw else "unobserved"),
        "last_fired_at": last_raw if isinstance(last_raw, str) else None,
        "age_seconds": age_s,
        "matches_installed_sha256": matches if (installed_sha and recorded_sha) else None,
        "events": events,
    })
    return out


def _append_log(record: Dict[str, Any], *, log_path: Optional[str] = None,
                max_bytes: int = DEFAULT_MAX_LOG_BYTES) -> None:
    target = log_path or _default_log_path()
    try:
        parent = os.path.dirname(os.path.abspath(target))
        os.makedirs(parent, exist_ok=True)
        line = (json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
        if max_bytes > 0 and os.path.exists(target) and os.path.getsize(target) + len(line) > max_bytes:
            with open(target, "rb") as fh:
                existing = fh.read()
            keep = max(0, max_bytes - len(line))
            tail = existing[-keep:] if keep > 0 else b""
            nl = tail.find(b"\n")
            if nl != -1 and nl + 1 < len(tail):
                tail = tail[nl + 1:]
            tmp = "%s.tmp.%d.%s" % (target, os.getpid(), os.urandom(4).hex())
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                with os.fdopen(fd, "wb") as fh:
                    fh.write(tail + line)
                    fh.flush()
                os.replace(tmp, target)
            finally:
                if os.path.exists(tmp):
                    try:
                        os.unlink(tmp)
                    except OSError:
                        pass
            return
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(line)
            fh.flush()
    except OSError:
        pass


def _load_hook_state(path: str) -> Dict[str, Any]:
    if not os.path.exists(path):
        return {"blocked_turns": []}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict) and isinstance(data.get("blocked_turns"), list):
            return data
    except Exception:  # noqa: BLE001
        pass
    return {"blocked_turns": []}


def _save_hook_state(path: str, state: Dict[str, Any]) -> None:
    try:
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        turns = [str(x) for x in state.get("blocked_turns") or [] if str(x)]
        state = {"blocked_turns": turns[-MAX_BLOCKED_TURNS:]}
        tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(4).hex())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(state, fh, sort_keys=True)
                fh.write("\n")
                fh.flush()
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
    except OSError:
        pass


_workspace = _load_py("codex_owner_question_workspace", os.path.join(HERE, "owner_question_workspace.py"))


def is_managed_repo(cwd: str) -> bool:
    forced = str(os.environ.get("ORCH_CODEX_HOOK_FORCE") or "").strip() == "1"
    return _workspace.agents_status(cwd, forced=forced)[0]


def _local_receipt_store(qt: Any) -> Any:
    """Strictly offline local-cache store (zero git/network calls on hook hot path)."""
    root = os.environ.get("ORCH_QUESTION_RECEIPT_DIR") or os.path.join(
        _state_dir_home(), ".pi", "agent", "state", "owner-questions")
    return qt.ReceiptStore(root=root, remote="")


def _pending_native_receipts_for_thread(store: Any, qt: Any, thread_id: str) -> List[Dict[str, Any]]:
    if not thread_id or store is None:
        return []
    out: List[Dict[str, Any]] = []
    try:
        recs = store.all()
    except Exception:  # noqa: BLE001
        return []
    for rec in recs:
        if not isinstance(rec, dict):
            continue
        if not qt._is_submitted_human_gate_receipt(rec):
            continue
        rec_tid = str(rec.get("t3_thread_id") or rec.get("origin_thread_id") or "").strip()
        surf = rec.get("t3_surface") if isinstance(rec.get("t3_surface"), dict) else {}
        if rec_tid != thread_id and str(surf.get("thread_id") or "").strip() != thread_id:
            continue
        if surf.get("native_action_required") and surf.get("pinned") is not True:
            out.append(rec)
    return out


def _pending_native_unpins_for_thread(store: Any, thread_id: str) -> List[Dict[str, Any]]:
    if not thread_id or store is None:
        return []
    out: List[Dict[str, Any]] = []
    try:
        recs = store.all()
    except Exception:  # noqa: BLE001
        return []
    for rec in recs:
        if not isinstance(rec, dict):
            continue
        if str(rec.get("state") or "OPEN").upper() not in ("ANSWERED", "WITHDRAWN"):
            continue
        surf = rec.get("t3_surface") if isinstance(rec.get("t3_surface"), dict) else {}
        pending_tids = [str(x).strip() for x in (rec.get("t3_unpin_pending_threads") or []) if str(x).strip()]
        tids = {
            str(rec.get("t3_thread_id") or "").strip(),
            str(rec.get("origin_thread_id") or "").strip(),
            str(surf.get("thread_id") or "").strip(),
            *pending_tids,
        } - {""}
        if thread_id not in tids:
            continue
        if rec.get("t3_unpin_pending") is True or (
            surf.get("action") == "unpin"
            and surf.get("native_action_required")
            and surf.get("pinned") is not False
        ):
            out.append(rec)
    return out


def _find_unique_open_receipt(store: Any, qt: Any, *, thread_id: str = "", issue_ref: str = "") -> str:
    """Return one unambiguous OPEN submitted human-gate receipt_id, or '' on miss/ambiguity."""
    if store is None or (not thread_id and not issue_ref):
        return ""
    try:
        recs = store.all()
    except Exception:  # noqa: BLE001
        return ""

    def _is_eligible(rec: Dict[str, Any]) -> bool:
        return (
            isinstance(rec, dict)
            and str(rec.get("state") or "OPEN").upper() == "OPEN"
            and not rec.get("superseded_by")
            and rec.get("stale") is not True
            and qt._is_submitted_human_gate_receipt(rec)
        )

    def _thread_matches(rec: Dict[str, Any], tid: str) -> bool:
        if not tid:
            return False
        surf = rec.get("t3_surface") if isinstance(rec.get("t3_surface"), dict) else {}
        return tid in {
            str(rec.get("t3_thread_id") or "").strip(),
            str(rec.get("origin_thread_id") or "").strip(),
            str(rec.get("lane_id") or "").strip(),
            str(surf.get("thread_id") or "").strip(),
        }

    def _issue_matches(rec_ref: str, wanted: str) -> bool:
        if not rec_ref or not wanted:
            return False
        if rec_ref == wanted:
            return True
        if wanted.startswith("#"):
            return rec_ref.endswith(wanted)
        return False

    eligible = [r for r in recs if _is_eligible(r)]
    if issue_ref:
        matches = [r for r in eligible if _issue_matches(str(r.get("issue_ref") or "").strip(), issue_ref)]
        if len(matches) == 1:
            return str(matches[0].get("receipt_id") or "")
        if len(matches) > 1 and thread_id:
            narrowed = [r for r in matches if _thread_matches(r, thread_id)]
            if len(narrowed) == 1:
                return str(narrowed[0].get("receipt_id") or "")
        return ""
    matches = [r for r in eligible if _thread_matches(r, thread_id)]
    if len(matches) == 1:
        return str(matches[0].get("receipt_id") or "")
    return ""


# ── transcript parsing (current turn only) ───────────────────────────────────────────────────

def _parse_json_maybe(val: Any) -> Any:
    if isinstance(val, (dict, list)):
        return val
    if not isinstance(val, str):
        return None
    s = val.strip()
    if not s or s[0] not in ("{", "["):
        return None
    try:
        return json.loads(s)
    except ValueError:
        return None


def _extract_mcp_text_payload(output: Any) -> Optional[Dict[str, Any]]:
    obj = _parse_json_maybe(output)
    if isinstance(obj, dict):
        content = obj.get("content")
        if isinstance(content, list):
            for item in content:
                if isinstance(item, dict) and isinstance(item.get("text"), str):
                    inner = _parse_json_maybe(item["text"])
                    if isinstance(inner, dict):
                        return inner
        if isinstance(obj.get("structuredContent"), dict):
            return obj["structuredContent"]
        return obj
    return None


def _is_user_turn_boundary(ev: Dict[str, Any]) -> bool:
    etype = str(ev.get("type") or "")
    if etype == "event_msg":
        payload = ev.get("payload") if isinstance(ev.get("payload"), dict) else {}
        return str(payload.get("type") or "") == "user_message"
    if etype == "response_item":
        payload = ev.get("payload") if isinstance(ev.get("payload"), dict) else {}
        return str(payload.get("role") or "") == "user"
    if etype == "message":
        msg = ev.get("message") if isinstance(ev.get("message"), dict) else {}
        return str(msg.get("role") or "") == "user"
    if etype == "user" or str(ev.get("role") or "") == "user":
        return True
    return False


def _extract_call_name_and_args(ev: Dict[str, Any]) -> Optional[Tuple[str, str, Dict[str, Any]]]:
    """Return (call_id, tool_name, args_dict) for tool-call events across transcript formats."""
    etype = str(ev.get("type") or "")
    payload = ev.get("payload") if isinstance(ev.get("payload"), dict) else ev
    ptype = str(payload.get("type") or "")
    if etype in ("response_item", "") and ptype in ("function_call", "custom_tool_call"):
        name = str(payload.get("name") or "")
        args = _parse_json_maybe(payload.get("arguments") or payload.get("input"))
        cid = str(payload.get("call_id") or payload.get("id") or "")
        return cid, name, (args if isinstance(args, dict) else {})
    if etype in ("tool_call", "function_call"):
        name = str(ev.get("name") or ev.get("tool") or "")
        args = _parse_json_maybe(ev.get("arguments") or ev.get("args") or ev.get("input"))
        cid = str(ev.get("call_id") or ev.get("id") or "")
        return cid, name, (args if isinstance(args, dict) else {})
    return None


def _extract_call_output(ev: Dict[str, Any]) -> Optional[Tuple[str, Any, bool]]:
    """Return (call_id, raw_output, is_error) for tool-output events."""
    etype = str(ev.get("type") or "")
    payload = ev.get("payload") if isinstance(ev.get("payload"), dict) else ev
    ptype = str(payload.get("type") or "")
    if etype in ("response_item", "") and ptype in ("function_call_output", "custom_tool_call_output"):
        cid = str(payload.get("call_id") or payload.get("id") or "")
        out = payload.get("output")
        is_err = bool(payload.get("is_error") or payload.get("isError"))
        return cid, out, is_err
    if etype in ("tool_result", "tool_output", "function_call_output"):
        cid = str(ev.get("call_id") or ev.get("id") or "")
        out = ev.get("output") if "output" in ev else ev.get("result")
        is_err = bool(ev.get("is_error") or ev.get("isError"))
        return cid, out, is_err
    return None


def _is_capability_error_text(text: str) -> bool:
    low = (text or "").lower()
    if re.search(r"\bthread\b.{0,40}\bnot\s+found\b", low):
        return False
    return any(tok in low for tok in (
        "no such tool", "tool not found", "unknown tool", "method not found",
        "mcp is not configured", "not configured", "connection refused",
        "unreachable", "permission denied", "unauthorized",
        "tool unavailable", "mcp unavailable", "service unavailable",
    ))


def inspect_current_turn(transcript_path: str) -> Dict[str, Any]:
    """Summarize owner_question / t3_thread_organize / t3_thread_list / rank_options in current turn."""
    summary: Dict[str, Any] = {
        "submit_brief_results": [],
        "remind_results": [],
        "status_results": [],
        "native_pin_calls": set(),
        "native_pin_verified": set(),
        "native_unpin_calls": set(),
        "native_unpin_verified": set(),
        "native_capability_error": False,
        "rank_options_called": False,
    }
    if not transcript_path or not os.path.isfile(transcript_path):
        return summary
    events: List[Dict[str, Any]] = []
    try:
        with open(transcript_path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if isinstance(ev, dict):
                    events.append(ev)
    except OSError:
        return summary

    # Restrict strictly to events after the last user message boundary.
    last_user_idx = -1
    for i, ev in enumerate(events):
        if _is_user_turn_boundary(ev):
            last_user_idx = i
    turn_events = events[last_user_idx + 1:] if last_user_idx >= 0 else events

    calls_by_id: Dict[str, Tuple[str, Dict[str, Any]]] = {}
    for ev in turn_events:
        call = _extract_call_name_and_args(ev)
        if call is not None:
            cid, name, args = call
            if cid:
                calls_by_id[cid] = (name, args)
            low_name = name.lower()
            if "rank_options" in low_name or (
                low_name.endswith("tortoise_read_tool")
                and str(args.get("name") or "").lower() == "rank_options"
            ):
                summary["rank_options_called"] = True
            if low_name.endswith("t3_thread_organize"):
                org_action = str(args.get("action") or "")
                tid = str(args.get("threadId") or os.environ.get("T3CODE_THREAD_ID") or "").strip()
                if org_action == "pin" and tid:
                    summary["native_pin_calls"].add(tid)
                elif org_action == "unpin" and tid:
                    summary["native_unpin_calls"].add(tid)
            continue

        out_info = _extract_call_output(ev)
        if out_info is None:
            continue
        cid, raw_out, is_err = out_info
        name, args = calls_by_id.get(cid, ("", {}))
        low_name = name.lower()
        payload = _extract_mcp_text_payload(raw_out)
        raw_str = raw_out if isinstance(raw_out, str) else json.dumps(raw_out, default=str)

        if low_name.endswith("t3_thread_organize") or low_name.endswith("t3_thread_list"):
            if is_err and _is_capability_error_text(raw_str):
                summary["native_capability_error"] = True
            rows: List[Any] = []
            if low_name.endswith("t3_thread_list") and isinstance(payload, dict) and isinstance(payload.get("threads"), list):
                rows = payload["threads"]
            elif low_name.endswith("t3_thread_list") and isinstance(raw_out, list):
                rows = raw_out
            for row in rows:
                if not isinstance(row, dict):
                    continue
                rtid = str(row.get("threadId") or "").strip()
                if not rtid:
                    continue
                if row.get("pinned") is True:
                    summary["native_pin_verified"].add(rtid)
                elif row.get("pinned") is False:
                    summary["native_unpin_verified"].add(rtid)
            continue

        if low_name.endswith("owner_question") and isinstance(payload, dict):
            action = str(args.get("action") or "").strip()
            if action == "submit_brief" and payload.get("refused") is False and payload.get("receipt_id"):
                summary["submit_brief_results"].append(payload)
            elif action == "remind" and payload.get("refused") is False:
                summary["remind_results"].append(payload)
            elif action == "status" and payload.get("refused") is False and payload.get("updated") is True:
                summary["status_results"].append(payload)
    return summary


# ── prompt / stop handlers ───────────────────────────────────────────────────────────────────

def handle_prompt(data: Dict[str, Any]) -> Dict[str, Any]:
    cwd = str(data.get("cwd") or "")
    if not is_managed_repo(cwd):
        return {}
    lines = [
        "Owner-decision contract: before asking Daniel or presenting ranked options, call "
        "orchestrator:owner_question (triage -> submit_brief; pass tortoise_decision_id after "
        "tortoise-decide — rank_options is not an owner notification).",
        "If submit_brief returns outcome='persisted_pending_native_surface' (refused=false), do NOT "
        "resubmit: run the listed native t3_thread_organize actions once, verify pinned=true with "
        "the bounded t3_thread_list arguments, and post the approved brief verbatim without "
        "relabeling choices.",
        "Keep plain status updates quiet. For any reminder on an OPEN gate, call "
        "owner_question(action='remind', ...) and post its self-contained text verbatim.",
    ]
    tid = str(os.environ.get("T3CODE_THREAD_ID") or "").strip()
    if tid:
        qt = load_question_triage()
        if qt is not None:
            lstore = _local_receipt_store(qt)
            pending = _pending_native_receipts_for_thread(lstore, qt, tid)
            if pending:
                rids = ", ".join(str(r.get("receipt_id") or "") for r in pending[:3])
                lines.append(
                    "Pending native pin on this thread for OPEN receipt(s): %s — execute the "
                    "native t3_thread_organize pin + bounded t3_thread_list readback without "
                    "resubmitting." % rids
                )
            pending_unpins = _pending_native_unpins_for_thread(lstore, tid)
            if pending_unpins:
                urids = ", ".join(str(r.get("receipt_id") or "") for r in pending_unpins[:3])
                lines.append(
                    "Pending native unpin on this thread for terminal receipt(s): %s — unless "
                    "another OPEN gate remains on this thread, run native "
                    "t3_thread_organize(action='unpin') + bounded t3_thread_list readback "
                    "confirming pinned=false without re-calling status." % urids
                )
    _append_log({"at": _now_iso(), "event": "prompt_injected", "cwd": cwd,
                 "session_id": data.get("session_id"), "turn_id": data.get("turn_id")})
    return {
        "hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": "\n".join(lines),
        }
    }


def _extract_issue_ref_from_text(text: str, repo_hint: str = "") -> str:
    m = _ISSUE_NUM_RE.search(text or "")
    if not m:
        return ""
    num = m.group(1)
    return ("%s#%s" % (repo_hint, num)) if repo_hint else ("#%s" % num)


def _offline_ask_detail(triage_mod: Any, qt: Any, text: str, *,
                        lane_id: str, issue_ref: str, store: Any) -> Dict[str, Any]:
    def _offline_transport(*_a: Any, **_kw: Any) -> Any:
        raise qt.ClassifierError("offline-stop-hook")

    return triage_mod.ask_signal_detail(
        text, context="interactive codex stop hook",
        lane_id=lane_id, issue_ref=issue_ref,
        store=store, transport=_offline_transport, key="offline-stop-hook",
    )


def _option_labels_from_brief_or_contract(result: Dict[str, Any], saved_rec: Optional[Dict[str, Any]]) -> List[str]:
    vrc = result.get("visible_reply_contract")
    if isinstance(vrc, dict) and isinstance(vrc.get("preserve_option_labels"), list):
        return [str(x) for x in vrc["preserve_option_labels"] if str(x).strip()]
    brief = (saved_rec or {}).get("brief") if isinstance(saved_rec, dict) else None
    if isinstance(brief, dict) and isinstance(brief.get("options"), list):
        out: List[str] = []
        for i, opt in enumerate(brief["options"], 1):
            if isinstance(opt, dict):
                lbl = str(opt.get("label") or opt.get("name") or opt.get("title") or "").strip()
            else:
                lbl = str(opt or "").strip()
            if lbl:
                out.append(lbl)
        return out
    return []


def handle_stop(data: Dict[str, Any]) -> Dict[str, Any]:
    cwd = str(data.get("cwd") or "")
    if not is_managed_repo(cwd):
        return {}
    session_id = str(data.get("session_id") or "")
    turn_id = str(data.get("turn_id") or "")
    turn_key = "%s|%s" % (session_id, turn_id)
    state_path = _default_state_path()
    hook_state = _load_hook_state(state_path)
    blocked_turns: List[str] = [str(x) for x in (hook_state.get("blocked_turns") or [])]

    if data.get("stop_hook_active") is True or (turn_id and turn_key in blocked_turns):
        _append_log({"at": _now_iso(), "event": "stop_loop_guard_allow",
                     "session_id": session_id, "turn_id": turn_id,
                     "stop_hook_active": bool(data.get("stop_hook_active"))})
        return {}

    msg = str(data.get("last_assistant_message") or "").strip()
    if not msg:
        return {}

    qt = load_question_triage()
    if qt is None:
        return {}
    triage_mod = load_triage()
    local_store = _local_receipt_store(qt)
    turn_info = inspect_current_turn(str(data.get("transcript_path") or ""))
    env_tid = str(os.environ.get("T3CODE_THREAD_ID") or "").strip()

    def _block(code: str, reason: str, extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        if turn_id:
            blocked_turns.append(turn_key)
            _save_hook_state(state_path, {"blocked_turns": blocked_turns})
        rec = {"at": _now_iso(), "event": "stop_block", "code": code,
               "session_id": session_id, "turn_id": turn_id}
        if extra:
            rec.update(extra)
        _append_log(rec)
        return {"decision": "block", "reason": reason}

    # Check 1: pending native_action_required on accepted submit_brief in this turn.
    for res in turn_info["submit_brief_results"]:
        rid = str(res.get("receipt_id") or "")
        surf = res.get("t3_surface") if isinstance(res.get("t3_surface"), dict) else {}
        native = res.get("native_action_required") or surf.get("native_action_required")
        if not native:
            continue
        if surf.get("pinned") is True or res.get("surface_complete") is True:
            continue
        tid = str(native.get("thread_id") or res.get("t3_thread_id") or surf.get("thread_id") or env_tid).strip()
        if tid and tid in turn_info["native_pin_verified"] and (
            tid in turn_info["native_pin_calls"] or tid in turn_info["native_pin_verified"]
        ):
            if hasattr(qt, "reconcile_native_surface") and rid:
                qt.reconcile_native_surface(
                    rid, thread_id=tid, pinned=True,
                    verified_by="codex_stop_hook_transcript", store=local_store)
                _append_log({"at": _now_iso(), "event": "native_pin_healed",
                             "receipt_id": rid, "thread_id": tid})
            continue
        if turn_info["native_capability_error"]:
            _append_log({"at": _now_iso(), "event": "stop_allow", "code": "native_capability_error",
                         "receipt_id": rid, "thread_id": tid})
            continue
        verify = native.get("verify") if isinstance(native.get("verify"), dict) else {}
        verify_args = json.dumps(verify.get("arguments") or {"limit": 10}, sort_keys=True)
        return _block(
            "pending_native_pin",
            "Brief %s IS ALREADY SAVED OPEN (do NOT resubmit submit_brief). Execute native "
            "t3_thread_organize(action='pin', threadId='%s') (and unsnooze if snoozed) once, "
            "verify pinned=true via bounded t3_thread_list(%s), then post the approved brief "
            "verbatim without relabeling choices." % (rid, tid, verify_args),
            {"receipt_id": rid, "thread_id": tid},
        )

    # Check 1b: pending native_action_required on accepted status transition in this turn.
    for res in turn_info["status_results"]:
        rec_obj = res.get("receipt") if isinstance(res.get("receipt"), dict) else {}
        rid = str(res.get("receipt_id") or rec_obj.get("receipt_id") or "").strip()
        surf = res.get("t3_surface") if isinstance(res.get("t3_surface"), dict) else {}
        native = res.get("native_action_required") or surf.get("native_action_required")
        if res.get("outcome") != "transitioned_pending_native_unpin" and not native:
            continue
        if surf.get("pinned") is False and res.get("surface_complete") is True:
            continue
        raw_tids = (native or {}).get("thread_ids") if isinstance(native, dict) else None
        if isinstance(raw_tids, list) and raw_tids:
            target_tids = [str(x).strip() for x in raw_tids if str(x).strip()]
        else:
            one = str(((native or {}).get("thread_id") if isinstance(native, dict) else "")
                      or surf.get("thread_id") or rec_obj.get("t3_thread_id") or env_tid).strip()
            target_tids = [one] if one else []
        if target_tids and all(t in turn_info["native_unpin_verified"] for t in target_tids):
            if hasattr(qt, "reconcile_native_surface") and rid:
                for t in target_tids:
                    h = qt.reconcile_native_surface(
                        rid, thread_id=t, pinned=False,
                        verified_by="codex_stop_hook_transcript", store=local_store)
                    if h.get("ok"):
                        _append_log({"at": _now_iso(), "event": "native_unpin_healed",
                                     "receipt_id": rid, "thread_id": t})
            continue
        if turn_info["native_capability_error"]:
            _append_log({"at": _now_iso(), "event": "stop_allow", "code": "native_capability_error",
                         "receipt_id": rid, "thread_ids": target_tids})
            continue
        verify = (native or {}).get("verify") if isinstance(native, dict) and isinstance((native or {}).get("verify"), dict) else {}
        verify_args = json.dumps(verify.get("arguments") or {"limit": 10}, sort_keys=True)
        return _block(
            "pending_native_unpin",
            "Transition for receipt %s IS ALREADY SAVED (do NOT re-call status). Unless another "
            "OPEN gate remains on the thread(s), execute native "
            "t3_thread_organize(action='unpin') for %s once and verify pinned=false via bounded "
            "t3_thread_list(%s)." % (rid, ", ".join(target_tids) or env_tid, verify_args),
            {"receipt_id": rid, "thread_ids": target_tids},
        )

    # Check 2: post-submit_brief choice-relabeling / brief-drift check.
    if turn_info["submit_brief_results"]:
        last_res = turn_info["submit_brief_results"][-1]
        rid = str(last_res.get("receipt_id") or "")
        saved = local_store.get(rid) if rid else None
        saved_brief = (saved or {}).get("brief") if isinstance(saved, dict) else None
        labels = _option_labels_from_brief_or_contract(last_res, saved)
        low_msg = msg.lower()
        missing_labels = [lbl for lbl in labels if lbl.lower() not in low_msg]
        lint_fails = qt.lint_reminder(msg, brief=saved_brief) if saved_brief else []
        if missing_labels or lint_fails:
            hint = ("Missing/relabeled option labels: %s. " % ", ".join(missing_labels)
                    if missing_labels else "")
            if lint_fails:
                hint += " ".join(str(f.get("fix") or f.get("message") or "") for f in lint_fails[:2])
            return _block(
                "brief_drift_or_relabel",
                "Do NOT resubmit submit_brief (receipt %s is already saved OPEN). Present the "
                "approved brief/reminder text verbatim with all option labels intact. %s"
                % (rid, hint.strip()),
                {"receipt_id": rid, "missing_labels": missing_labels},
            )
        _append_log({"at": _now_iso(), "event": "stop_allow", "code": "submit_brief_verified",
                     "receipt_id": rid})
        return {}

    # Check 2b: if remind succeeded cleanly in this turn and message passes lint, allow.
    if turn_info["remind_results"]:
        rem = turn_info["remind_results"][-1]
        rem_rid = str(rem.get("receipt_id") or "")
        saved = local_store.get(rem_rid) if rem_rid else None
        saved_brief = (saved or {}).get("brief") if isinstance(saved, dict) else None
        if not qt.lint_reminder(msg, brief=saved_brief):
            _append_log({"at": _now_iso(), "event": "stop_allow", "code": "remind_verified",
                         "receipt_id": rem_rid})
            return {}

    # Check 3: offline unbriefed ask / contextless pending-decision reminder / post-rank_options prose.
    issue_ref = _extract_issue_ref_from_text(msg)
    pending_rem = bool(qt.is_pending_decision_reminder(msg))
    tort_unbriefed = bool(qt.is_unbriefed_tortoise_decision_text(msg))
    detail: Dict[str, Any] = {}
    if triage_mod is not None:
        try:
            detail = _offline_ask_detail(
                triage_mod, qt, msg, lane_id=env_tid, issue_ref=issue_ref, store=local_store)
        except Exception:  # noqa: BLE001
            detail = {}
    asked = detail.get("ask_signal") == "asked"
    opaque = bool(detail.get("opaque"))
    human_gate_ask = bool(
        asked and (
            detail.get("human_gate") is True
            or detail.get("route") in getattr(qt, "REACHES_DANIEL", ())
        )
    )
    standalone_decision = bool(
        asked and getattr(qt, "is_unsubmitted_standalone_decision_ask", lambda _t: False)(msg)
    )
    rank_without_brief = bool(
        turn_info["rank_options_called"] and (asked or pending_rem or tort_unbriefed)
    )

    if not (pending_rem or tort_unbriefed or rank_without_brief
            or (asked and opaque) or human_gate_ask or standalone_decision):
        _append_log({"at": _now_iso(), "event": "stop_allow", "code": "quiet",
                     "session_id": session_id, "turn_id": turn_id})
        return {}

    # Check if the message references a closed/superseded decision only (fail quiet).
    if not pending_rem and not tort_unbriefed and not asked:
        return {}

    # Look up matching OPEN receipt by distinct key (never conflate unrelated issues).
    open_rid = str(detail.get("receipt_id") or "")
    if not open_rid and (env_tid or issue_ref):
        open_rid = _find_unique_open_receipt(
            local_store, qt, thread_id=env_tid, issue_ref=issue_ref)

    if rank_without_brief or tort_unbriefed:
        return _block(
            "unbriefed_tortoise_decision",
            "A Tortoise ranking read-out is not an owner notification. Call "
            "orchestrator:owner_question(action='triage') and then submit_brief(tortoise_decision_id=...) "
            "before asking or waiting on Daniel, or keep this turn as a plain status update without "
            "asking for a decision.",
            {"open_rid": open_rid or None},
        )
    if pending_rem and open_rid:
        return _block(
            "contextless_reminder_with_open_brief",
            "Omit the unrelated pending-decision reminder from this status update completely, OR "
            "call orchestrator:owner_question(action='remind', receipt_id='%s') and post its "
            "self-contained text verbatim." % open_rid,
            {"open_rid": open_rid},
        )
    if (human_gate_ask or standalone_decision) and not pending_rem and not (asked and opaque):
        return _block(
            "unsubmitted_decision_ask",
            "Standalone owner decisions must go through orchestrator:owner_question(action='triage') "
            "and (if a human gate) submit_brief(...) before surfacing to Daniel — do not ask "
            "decision questions directly without a saved brief receipt.",
            {"issue_ref": issue_ref or None, "open_rid": open_rid or None,
             "route": detail.get("route")},
        )
    return _block(
        "unbriefed_or_contextless_ask",
        "Never append a contextless pending-decision reminder or bare ask. Either omit the "
        "reminder from this status update completely, or run "
        "orchestrator:owner_question(action='triage') and submit_brief(...) before asking Daniel.",
        {"issue_ref": issue_ref or None, "open_rid": open_rid or None},
    )


# ── installer ($CODEX_HOME/hooks.json) ───────────────────────────────────────────────────────

def _command_hook(command: str, timeout: int) -> Dict[str, Any]:
    return {"type": "command", "command": command, "timeout": timeout}


def _is_our_entry(entry: Any) -> bool:
    if not isinstance(entry, dict):
        return False
    hooks = entry.get("hooks")
    if not isinstance(hooks, list):
        return False
    return any(isinstance(h, dict) and HOOK_MARKER in str(h.get("command") or "") for h in hooks)


def _command_hash(cmd: str) -> str:
    return "sha256:" + hashlib.sha256(cmd.encode("utf-8")).hexdigest()


def _write_hooks_atomic(path: Path, data: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name("%s.tmp.%d.%s" % (path.name, os.getpid(), os.urandom(4).hex()))
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2)
            fh.write("\n")
            fh.flush()
        os.replace(str(tmp), str(path))
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


_EVENT_SNAKE = {"UserPromptSubmit": "user_prompt_submit", "Stop": "stop"}
_MAX_CONFIG_BYTES = 1024 * 1024


def _read_hook_file(path: Path) -> Optional[Dict[str, Any]]:
    """Missing files are empty. Unreadable or unsupported inputs are unknown."""
    try:
        # A FIFO or device in a user-controlled directory must not hang setup.
        if not stat.S_ISREG(path.stat().st_mode):
            return None
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return None
            data = stream.read(_MAX_CONFIG_BYTES + 1)
        if len(data) > _MAX_CONFIG_BYTES:
            return None
        if path.suffix == ".toml":
            import tomllib
            return tomllib.loads(data.decode("utf-8"))
        raw = json.loads(data.decode("utf-8"))
        return raw if isinstance(raw, dict) else None
    except FileNotFoundError:
        return {}
    except (ImportError, OSError, ValueError, RecursionError, OverflowError):
        return None


def _local_state(config: Optional[Dict[str, Any]], path: Path,
                 suffix: str) -> Tuple[str, Optional[bool]]:
    """A positional record cannot prove equality with Codex's current definition hash."""
    if config is None:
        return "unavailable", None
    try:
        features = config.get("features", {})
        states = config.get("hooks", {}).get("state", {})
        key = f"{path.absolute()}:{suffix}"
        if key not in states:
            key = f"{path.resolve()}:{suffix}"
        state = states.get(key, {})
        flags = (features.get("hooks", True), features.get("codex_hooks", True),
                 state.get("enabled", True))
    except (AttributeError, TypeError, OSError, RuntimeError):
        return "unavailable", None
    if not all(isinstance(value, bool) for value in flags):
        return "unavailable", None
    digest = state.get("trusted_hash")
    if digest is None:
        trust = "absent"
    elif isinstance(digest, str) and re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest):
        trust = "unverified"
    else:
        trust = "invalid"
    return trust, not all(flags)


def _registration(groups: Any, expected: Dict[str, Any]) -> Tuple[str, Optional[Tuple[int, int]]]:
    if not isinstance(groups, list):
        return "unavailable", None
    matches = []
    for i, group in enumerate(groups):
        if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
            return "unavailable", None
        for j, handler in enumerate(group["hooks"]):
            if not isinstance(handler, dict):
                return "unavailable", None
            command = handler.get("command")
            if isinstance(command, str) and (command == expected["command"] or HOOK_MARKER in command):
                matches.append((i, j, handler))
    if not matches:
        return "missing", None
    if len(matches) != 1:
        return "drifted", None
    i, j, handler = matches[0]
    exact = handler == expected and isinstance(handler.get("timeout"), int)
    return ("registered" if exact else "drifted"), (i, j)


def _diagnose_hooks(path: Path, raw: Optional[Dict[str, Any]],
                    expected: Dict[str, Dict[str, Any]],
                    target_script: Optional[str] = None) -> Dict[str, Any]:
    hooks = raw.get("hooks", {}) if raw is not None else None
    config = _read_hook_file(path.with_name("config.toml"))
    events = {}
    for event, definition in expected.items():
        groups = hooks.get(event, []) if isinstance(hooks, dict) else None
        registration, position = _registration(groups, definition)
        trust, disabled = "unavailable", None
        if position is not None:
            i, j = position
            trust, disabled = _local_state(config, path, f"{_EVENT_SNAKE[event]}:{i}:{j}")
        events[event] = {"registration": registration, "trust": trust, "disabled": disabled}
    return {
        "events": events,
        "execution": _read_hook_telemetry("codex", target_script or __file__),
        "trusted": dict.fromkeys(events, False), "all_trusted": False,
        "trust_note": "Offline check cannot verify current trust. Inspect /hooks in Codex.",
    }


def setup_summary(codex_home: str, script_path: str) -> str:
    report, _ = install_hooks(codex_home, script_path=script_path, check=True)
    parts = []
    for event, row in report["events"].items():
        status = row["registration"]
        if row["disabled"]:
            status += ",disabled"
        if row["registration"] in ("registered", "drifted"):
            status += ",trust-" + row["trust"]
        parts.append(f"{event}={status}")
    ex = report.get("execution")
    if isinstance(ex, dict) and ex.get("status"):
        parts.append("execution=" + str(ex["status"]))
    return " ".join(parts)


def install_hooks(codex_home: str, *, script_path: Optional[str] = None,
                  check: bool = False, uninstall: bool = False) -> Tuple[Dict[str, Any], int]:
    hooks_path = Path(codex_home) / "hooks.json"
    target_script = os.path.abspath(script_path or __file__)
    expected = {
        "UserPromptSubmit": _command_hook(f"{target_script} prompt", 5),
        "Stop": _command_hook(f"{target_script} stop", 10),
    }
    commands = {k: {"command": v["command"], "sha256": _command_hash(v["command"])}
                for k, v in expected.items()}
    if check:
        report = _diagnose_hooks(hooks_path, _read_hook_file(hooks_path), expected, target_script)
        states = {k: row["registration"] for k, row in report["events"].items()}
        ok = all(state == "registered" for state in states.values())
        return {
            "ok": ok, "path": str(hooks_path), "expected": commands,
            "missing": [k for k, v in states.items() if v == "missing"],
            "drifted": [k for k, v in states.items() if v == "drifted"],
            **report,
        }, (0 if ok else 1)

    if hooks_path.exists():
        try:
            raw = json.loads(hooks_path.read_text(encoding="utf-8"))
        except Exception as exc:  # noqa: BLE001
            return {"ok": False, "error": "hooks.json unreadable: %s" % exc,
                    "path": str(hooks_path)}, 1
        if not isinstance(raw, dict):
            return {"ok": False, "error": "hooks.json is not an object",
                    "path": str(hooks_path)}, 1
    else:
        raw = {}

    hooks_obj = raw.get("hooks") if isinstance(raw.get("hooks"), dict) else {}
    raw["hooks"] = hooks_obj

    if uninstall:
        removed: List[str] = []
        for event in list(expected.keys()):
            entries = hooks_obj.get(event)
            if not isinstance(entries, list):
                continue
            kept = [e for e in entries if not _is_our_entry(e)]
            if len(kept) != len(entries):
                removed.append(event)
            if kept:
                hooks_obj[event] = kept
            else:
                hooks_obj.pop(event, None)
        if removed:
            _write_hooks_atomic(hooks_path, raw)
        return {"ok": True, "path": str(hooks_path), "removed": removed}, 0

    for event, definition in expected.items():
        existing = hooks_obj.get(event) if isinstance(hooks_obj.get(event), list) else []
        kept = [e for e in existing if not _is_our_entry(e)]
        kept.append({"hooks": [definition]})
        hooks_obj[event] = kept

    _write_hooks_atomic(hooks_path, raw)
    return {
        "ok": True, "path": str(hooks_path), "installed": list(expected.keys()),
        "entries": commands, **_diagnose_hooks(hooks_path, raw, expected, target_script),
    }, 0


# ── CLI ──────────────────────────────────────────────────────────────────────────────────────

def _read_stdin_json() -> Dict[str, Any]:
    raw = sys.stdin.read()
    if not raw.strip():
        return {}
    try:
        obj = json.loads(raw)
        return obj if isinstance(obj, dict) else {}
    except ValueError:
        return {}


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(prog="codex_owner_question_hook.py")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("prompt", help="Codex UserPromptSubmit hook")
    sub.add_parser("stop", help="Codex Stop hook")
    ip = sub.add_parser("install", help="Install/check/uninstall Codex hooks.json entries")
    ip.add_argument("--codex-home", default=os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"))
    ip.add_argument("--script-path", default=None)
    ip.add_argument("--check", action="store_true")
    ip.add_argument("--uninstall", action="store_true")
    ip.add_argument("--json", action="store_true")

    args = p.parse_args(argv)
    if args.cmd == "install":
        payload, rc = install_hooks(
            args.codex_home, script_path=args.script_path,
            check=args.check, uninstall=args.uninstall)
        print(json.dumps(payload, sort_keys=True))
        return rc
    try:
        data = _read_stdin_json()
        out = handle_prompt(data) if args.cmd == "prompt" else handle_stop(data)
        verdict = ("inject" if out else "allow") if args.cmd == "prompt" else str(out.get("decision") or "allow")
        _record_hook_telemetry("codex", args.cmd, verdict)
    except Exception as exc:  # noqa: BLE001
        _record_hook_telemetry("codex", args.cmd, "error")
        _append_log({"at": _now_iso(), "event": "error", "cmd": args.cmd,
                     "error": "%s: %s" % (type(exc).__name__, exc)})
        out = {}
    print(json.dumps(out, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
