#!/usr/bin/env python3
"""antigravity_owner_question_hook.py — interactive Antigravity/Gemini lifecycle guard (#5038).

Four subcommands (stdlib-only, offline `remote=""` on hot path, strict protojson stdout,
fail-open on unexpected exception):

  session-start   Antigravity `SessionStart` hook. Injects a compact (<500 char) reminder of
                  the mandatory `orchestrator:owner_question` protocol when a managed repo's
                  `AGENTS.md` lacks `owner_question` or `submit_brief` within its first 16 KiB
                  (e.g., resumed legacy linked worktrees carrying >100 KB `AGENTS.md`).

  pre-invocation  Antigravity `PreInvocation` hook. Fires turn-level notice strictly when
                  `invocationNum == 0` and debounces per `(conversationId, pending_sig)` in
                  `artifactDirectoryPath/scratch/.owner_question_hook_state.json`. Surfaces
                  local OPEN pending native pins or terminal pending native unpins for
                  `T3CODE_THREAD_ID`. Emits ONLY `injectSteps` (no unknown protojson keys).

  stop            Antigravity `Stop` hook. Runs strictly when
                  `terminationReason == "NO_TOOL_CALL"` and `not continuationActive` (plus a
                  per-`(conversationId, msg_hash)` single-block guard). Parses the live
                  Antigravity `transcript.jsonl` (falling back to sibling `transcript_full.jsonl`
                  when `"content"` or `"tool_calls"` is in `truncated_fields`), pairs
                  `MODEL/PLANNER_RESPONSE` tool calls FIFO with `MODEL/GENERIC` outputs, and
                  enforces the same shared `question_triage` + `triage.ask_signal_detail`
                  contract as Codex:
                    1. Pending native pin / unpin on accepted `submit_brief` / `status`
                       (auto-heals local receipt on verified native readback; blocks once
                       otherwise; narrowed capability-error check rejects thread-not-found
                       and bare unavailable).
                    2. Post-`submit_brief` drift / relabeled option labels; verified `remind`.
                    3. All 4 bypass classes: undefined A/B choice without brief, decision or
                       retention question mixed into status, routine dispatch permission ask,
                       and standalone readable unsubmitted decision (`is_unsubmitted_standalone_decision_ask`),
                       plus guarded-domain asks and unbriefed `tortoise_rank_options`.
                  Emits strictly `{"decision": "continue", "reason": "..."}` or
                  `{"decision": "allow"}`.

  install         Idempotently merges/checks/uninstalls ONLY top-level key
                  `"owner-question-lifecycle"` in `~/.gemini/config/hooks.json` (following
                  symlinks via `os.path.realpath` and atomically replacing the target with
                  mode `0600`), preserving `"t3-model-router"`, `"tortoise-t3-memory"`, and
                  all other hooks untouched.

Zero live notifications, zero network classifier calls on the hook hot path.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import importlib
import importlib.util
import json
import os
import re
import stat
import sys
import urllib.parse
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
HOOK_KEY = "owner-question-lifecycle"
HOOK_MARKER = "antigravity_owner_question_hook.py"

DEFAULT_HOOKS_REL = os.path.join(".gemini", "config", "hooks.json")
DEFAULT_LOG_REL = os.path.join(".pi", "agent", "state", "antigravity-owner-question-hook.jsonl")
DEFAULT_STATE_REL = os.path.join(".pi", "agent", "state", "antigravity-owner-question-hook-state.json")
DEFAULT_TELEMETRY_REL = os.path.join(".pi", "agent", "state", "hook-telemetry.json")
DEFAULT_MAX_LOG_BYTES = 512 * 1024
MAX_SPILL_BYTES = 2 * 1024 * 1024
MAX_BLOCKED_KEYS = 500

_ISSUE_NUM_RE = re.compile(r"(?:^|[^A-Za-z0-9/])#(\d+)\b")
_CMD_EXIT_ERR_RE = re.compile(r"\bCommand exited with code ([1-9]\d*)\b")
_SPILL_FILE_URL_RE = re.compile(r"file://[^\s\"'<>)\]]+?\.system_generated/steps/\d+/output\.txt")
_SPILL_PREFIX_RE = re.compile(
    r"^(?:Created At|Completed At|Duration|Command exited with code \d+|Output):?[^\n]*\n",
    re.I,
)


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
        return _load_py("agy_hook_question_triage", path)
    except Exception:  # noqa: BLE001
        return None


def load_triage() -> Optional[Any]:
    override = str(os.environ.get("ORCH_TRIAGE_PY") or "").strip()
    if override and os.path.isfile(override):
        try:
            return _load_py("agy_hook_triage", override)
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


# ── state / logging / workspace helpers ──────────────────────────────────────────────────────

def _now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _state_dir_home() -> str:
    return os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")


def _default_log_path() -> str:
    return os.environ.get("ORCH_AGY_HOOK_LOG") or os.path.join(_state_dir_home(), DEFAULT_LOG_REL)


def _default_state_path() -> str:
    return os.environ.get("ORCH_AGY_HOOK_STATE") or os.path.join(_state_dir_home(), DEFAULT_STATE_REL)


def _debounce_state_path(data: Dict[str, Any]) -> str:
    art = str(data.get("artifactDirectoryPath") or "").strip()
    if art:
        return os.path.join(art, "scratch", ".owner_question_hook_state.json")
    return _default_state_path()


def _is_child_subagent(data: Dict[str, Any]) -> bool:
    conv_id = str(data.get("conversationId") or "").strip()
    root_id = str(data.get("rootConversationId") or "").strip()
    return bool(conv_id and root_id and conv_id != root_id)


def _extract_workspace(data: Dict[str, Any]) -> str:
    for key in ("cwd", "workspacePath", "workspaceRoot"):
        val = str(data.get(key) or "").strip()
        if val:
            return val
    ws_list = data.get("workspacePaths")
    if isinstance(ws_list, list):
        for item in ws_list:
            val = str(item or "").strip()
            if val:
                return val
    return ""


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
            _atomic_write_bytes(target, tail + line)
            return
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(line)
            fh.flush()
    except OSError:
        pass


def _atomic_write_bytes(target: str, data: bytes) -> None:
    parent = os.path.dirname(os.path.abspath(target))
    os.makedirs(parent, exist_ok=True)
    tmp = "%s.tmp.%d.%s" % (target, os.getpid(), os.urandom(4).hex())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
        os.replace(tmp, target)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _load_json_dict(path: str) -> Dict[str, Any]:
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            obj = json.load(fh)
        return obj if isinstance(obj, dict) else {}
    except Exception:  # noqa: BLE001
        return {}


def _save_json_dict(path: str, payload: Dict[str, Any]) -> None:
    try:
        _atomic_write_bytes(path, (json.dumps(payload, sort_keys=True) + "\n").encode("utf-8"))
    except OSError:
        pass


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
        data = _load_json_dict(path)
        entry = data.get(provider) if isinstance(data.get(provider), dict) else {}
        events = entry.get("events") if isinstance(entry.get("events"), dict) else {}
        ev = events.get(event) if isinstance(events.get(event), dict) else {}
        now = _now_iso()
        digest = _script_sha256(script_path)
        count = ev.get("count")
        ev = {
            "last_fired_at": now,
            "last_verdict": str(verdict or "unknown"),
            "count": (count + 1) if type(count) is int and count >= 0 else 1,
            "script_sha256": digest,
        }
        events[event] = ev
        data[provider] = {
            "last_fired_at": now,
            "script_sha256": digest,
            "events": events,
        }
        _atomic_write_bytes(path, (json.dumps(data, sort_keys=True) + "\n").encode("utf-8"))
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
    data = _load_json_dict(_telemetry_path())
    entry = data.get(provider)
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


_workspace = _load_py("antigravity_owner_question_workspace", os.path.join(HERE, "owner_question_workspace.py"))


def _agents_status(cwd: str) -> Tuple[bool, bool, Optional[str]]:
    forced = str(os.environ.get("ORCH_AGY_HOOK_FORCE") or "").strip() == "1"
    return _workspace.agents_status(cwd, forced=forced)


def _local_receipt_store(qt: Any) -> Any:
    """Strictly offline local-cache store (`remote=""` ignores env remote)."""
    root = os.environ.get("ORCH_QUESTION_RECEIPT_DIR") or os.path.join(
        _state_dir_home(), ".pi", "agent", "state", "owner-questions")
    return qt.ReceiptStore(root=root, remote="")


def _pending_native_receipts_for_thread(store: Any, thread_id: str) -> List[Dict[str, Any]]:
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
        if str(rec.get("state") or "OPEN").upper() != "OPEN":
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


# ── Antigravity transcript parsing (with transcript_full.jsonl fallback) ─────────────────────

def _parse_json_maybe(val: Any) -> Any:
    if isinstance(val, (dict, list)):
        return val
    if not isinstance(val, str):
        return None
    s = val.strip()
    if not s or s[0] not in ("{", "[", '"'):
        return None
    try:
        return json.loads(s)
    except ValueError:
        return None


def _unwrap_arg(val: Any) -> Any:
    if isinstance(val, str):
        parsed = _parse_json_maybe(val)
        if parsed is not None:
            return parsed
    return val


def _unwrap_args_dict(raw: Any) -> Dict[str, Any]:
    parsed = _parse_json_maybe(raw) if isinstance(raw, str) else raw
    if not isinstance(parsed, dict):
        return {}
    return {str(k): _unwrap_arg(v) for k, v in parsed.items()}


def _extract_mcp_text_payload(output: Any) -> Optional[Dict[str, Any]]:
    obj = _parse_json_maybe(output)
    if isinstance(obj, str):
        obj = _parse_json_maybe(obj)
    if not isinstance(obj, dict):
        if isinstance(output, str):
            idx = output.find("{")
            if idx != -1:
                obj = _parse_json_maybe(output[idx:])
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


def _strip_spill_prefixes(text: str) -> str:
    cur = text or ""
    for _ in range(8):
        if cur.lstrip().startswith(("{", "[")):
            break
        m = _SPILL_PREFIX_RE.match(cur)
        if not m:
            break
        cur = cur[m.end():]
    return cur


def _active_steps_dir(transcript_path: str) -> Optional[str]:
    if not transcript_path:
        return None
    abs_tr = os.path.abspath(transcript_path)
    logs_dir = os.path.dirname(abs_tr)
    sys_gen_dir = os.path.dirname(logs_dir)
    if os.path.basename(logs_dir) != "logs" or os.path.basename(sys_gen_dir) != ".system_generated":
        return None
    steps_dir = os.path.join(sys_gen_dir, "steps")
    if os.path.islink(sys_gen_dir) or os.path.islink(steps_dir):
        return None
    return steps_dir


def _resolve_spilled_output(raw_text: str, transcript_path: str) -> Optional[str]:
    """Read a spilled `steps/<N>/output.txt` strictly inside the active conversation dir (#5094)."""
    if not raw_text or ".system_generated/steps/" not in raw_text or "output.txt" not in raw_text:
        return None
    steps_dir = _active_steps_dir(transcript_path)
    if not steps_dir or not os.path.isdir(steps_dir):
        return None
    real_steps = os.path.realpath(steps_dir)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    for m in _SPILL_FILE_URL_RE.finditer(raw_text):
        parsed = urllib.parse.urlparse(m.group(0))
        if parsed.scheme != "file" or parsed.netloc not in ("", "localhost"):
            continue
        decoded = urllib.parse.unquote(parsed.path)
        if "\x00" in decoded or ".." in decoded.split("/"):
            continue
        cand_norm = os.path.normpath(decoded)
        if os.path.basename(cand_norm) != "output.txt":
            continue
        step_dir = os.path.dirname(cand_norm)
        step_digits = os.path.basename(step_dir)
        if not step_digits.isdigit():
            continue
        cand_steps = os.path.dirname(step_dir)
        if os.path.islink(cand_steps) or os.path.islink(step_dir) or os.path.islink(cand_norm):
            continue
        expected_path = os.path.join(real_steps, step_digits, "output.txt")
        if os.path.realpath(cand_norm) != expected_path:
            continue
        try:
            fd = os.open(expected_path, flags)
        except OSError:
            continue
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_SPILL_BYTES:
                continue
            with os.fdopen(fd, "rb") as fh:
                fd = -1
                data = fh.read(MAX_SPILL_BYTES + 1)
            if len(data) > MAX_SPILL_BYTES:
                continue
            return _strip_spill_prefixes(data.decode("utf-8", errors="replace"))
        except OSError:
            continue
        finally:
            if fd != -1:
                try:
                    os.close(fd)
                except OSError:
                    pass
    return None


def _load_full_line(transcript_path: str, line_index: int, cache: Dict[str, Optional[List[str]]]) -> Optional[Dict[str, Any]]:
    full_path = os.path.join(os.path.dirname(os.path.abspath(transcript_path)), "transcript_full.jsonl")
    if full_path not in cache:
        if not os.path.isfile(full_path):
            cache[full_path] = None
        else:
            try:
                with open(full_path, "r", encoding="utf-8", errors="replace") as fh:
                    cache[full_path] = fh.read().splitlines()
            except OSError:
                cache[full_path] = None
    lines = cache.get(full_path)
    if not lines or line_index < 0 or line_index >= len(lines):
        return None
    try:
        ev = json.loads(lines[line_index])
        return ev if isinstance(ev, dict) else None
    except ValueError:
        return None


def _hydrate_entry(transcript_path: str, line_index: int, ev: Dict[str, Any],
                   full_cache: Dict[str, Optional[List[str]]]) -> Dict[str, Any]:
    tf = ev.get("truncated_fields")
    if not isinstance(tf, list):
        return ev
    if "content" not in tf and "tool_calls" not in tf:
        return ev
    full_ev = _load_full_line(transcript_path, line_index, full_cache)
    if full_ev is None:
        return ev
    merged = dict(ev)
    for field in ("content", "tool_calls"):
        if field in tf and field in full_ev:
            merged[field] = full_ev[field]
    return merged


def _normalize_tool_call(raw_tc: Dict[str, Any]) -> Tuple[str, Dict[str, Any]]:
    """Normalize direct MCP calls, `call_mcp_tool`, and `t3-code:tool_call` wrappers."""
    name = str(raw_tc.get("name") or raw_tc.get("tool") or "").strip()
    args = _unwrap_args_dict(raw_tc.get("args") if "args" in raw_tc else raw_tc.get("arguments"))
    low = name.lower()
    if low == "call_mcp_tool":
        tname = str(args.get("ToolName") or "").strip()
        margs = _unwrap_args_dict(args.get("Arguments"))
        if tname:
            name = tname
            args = margs
            low = name.lower()
    if low.endswith("tool_call") and isinstance(args.get("name"), str):
        inner_name = str(args.get("name") or "").strip()
        inner_args = _unwrap_args_dict(args.get("arguments"))
        if inner_name:
            name = inner_name
            args = inner_args
    return name, args


def _is_user_boundary(ev: Dict[str, Any]) -> bool:
    src = str(ev.get("source") or "").upper()
    typ = str(ev.get("type") or "").upper()
    return src == "USER" or typ in ("USER_INPUT", "USER_MESSAGE")


def inspect_antigravity_turn(transcript_path: str) -> Tuple[str, Dict[str, Any]]:
    """Return `(last_assistant_text, turn_summary)` from Antigravity `transcript.jsonl`."""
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
        return "", summary
    raw_entries: List[Tuple[int, Dict[str, Any]]] = []
    try:
        with open(transcript_path, "r", encoding="utf-8", errors="replace") as fh:
            for idx, line in enumerate(fh):
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if isinstance(ev, dict):
                    raw_entries.append((idx, ev))
    except OSError:
        return "", summary

    last_user_pos = -1
    for pos, (_idx, ev) in enumerate(raw_entries):
        if _is_user_boundary(ev):
            last_user_pos = pos
    turn_entries = raw_entries[last_user_pos + 1:] if last_user_pos >= 0 else raw_entries

    full_cache: Dict[str, Optional[List[str]]] = {}
    pending_calls: List[Tuple[str, Dict[str, Any]]] = []
    last_assistant_text = ""

    for line_idx, ev in turn_entries:
        ev = _hydrate_entry(transcript_path, line_idx, ev, full_cache)
        src = str(ev.get("source") or "").upper()
        typ = str(ev.get("type") or "").upper()

        if src == "MODEL" and typ == "PLANNER_RESPONSE":
            content = ev.get("content")
            if isinstance(content, str) and content.strip():
                last_assistant_text = content.strip()
            tcs = ev.get("tool_calls")
            if isinstance(tcs, list):
                for raw_tc in tcs:
                    if not isinstance(raw_tc, dict):
                        continue
                    name, args = _normalize_tool_call(raw_tc)
                    pending_calls.append((name, args))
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

        if src == "MODEL" and typ == "GENERIC":
            if not pending_calls:
                continue
            name, args = pending_calls.pop(0)
            low_name = name.lower()
            raw_out = ev.get("content")
            raw_str = raw_out if isinstance(raw_out, str) else json.dumps(raw_out, default=str)
            payload = _extract_mcp_text_payload(raw_out)
            low_raw = raw_str.lower()
            if payload is None or (
                ".system_generated/steps/" in raw_str
                and "output.txt" in raw_str
                and ("truncated due to being too long" in low_raw or "saved to:" in low_raw)
            ):
                spilled = _resolve_spilled_output(raw_str, transcript_path)
                if spilled is not None:
                    spilled_payload = _extract_mcp_text_payload(spilled)
                    if spilled_payload is not None or payload is None:
                        raw_out = spilled
                        raw_str = spilled
                        payload = spilled_payload
            is_err = (
                str(ev.get("status") or "").upper() == "ERROR"
                or bool(ev.get("is_error") or ev.get("isError"))
                or bool(_CMD_EXIT_ERR_RE.search(raw_str))
            )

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

    return last_assistant_text, summary


# ── event handlers ───────────────────────────────────────────────────────────────────────────

def handle_session_start(data: Dict[str, Any]) -> Dict[str, Any]:
    if _is_child_subagent(data):
        return {}
    cwd = _extract_workspace(data)
    is_managed, missing_16k, agents_path = _agents_status(cwd)
    if not is_managed or not missing_16k:
        return {}
    reminder = (
        "Owner-decision protocol (workspace AGENTS.md misses owner_question/submit_brief in first 16 KiB): "
        "before asking Daniel or presenting ranked options, call orchestrator:owner_question "
        "(triage -> submit_brief; pass tortoise_decision_id after tortoise-decide). "
        "Keep status updates quiet; never mix pending decisions into progress reports. "
        "On persisted_pending_native_surface or transitioned_pending_native_unpin, run native "
        "t3_thread_organize + bounded t3_thread_list once without resubmitting."
    )
    _append_log({"at": _now_iso(), "event": "session_start_injected", "cwd": cwd,
                 "agents_path": agents_path, "conversation_id": data.get("conversationId")})
    return {"injectSteps": [{"systemMessage": {"systemMessage": reminder}}]}


def handle_pre_invocation(data: Dict[str, Any]) -> Dict[str, Any]:
    if _is_child_subagent(data):
        return {}
    try:
        inv_num = int(data.get("invocationNum") or 0)
    except (TypeError, ValueError):
        inv_num = 0
    if inv_num != 0:
        return {}
    cwd = _extract_workspace(data)
    is_managed, _missing_16k, _agents_path = _agents_status(cwd)
    if not is_managed:
        return {}
    tid = str(os.environ.get("T3CODE_THREAD_ID") or "").strip()
    if not tid:
        return {}
    qt = load_question_triage()
    if qt is None:
        return {}
    lstore = _local_receipt_store(qt)
    pending_pins = [str(r.get("receipt_id") or "") for r in _pending_native_receipts_for_thread(lstore, tid)][:3]
    pending_unpins = [str(r.get("receipt_id") or "") for r in _pending_native_unpins_for_thread(lstore, tid)][:3]
    if not pending_pins and not pending_unpins:
        return {}

    sig = "pin=%s|unpin=%s" % (",".join(sorted(pending_pins)), ",".join(sorted(pending_unpins)))
    conv_id = str(data.get("conversationId") or "default").strip()
    state_path = _debounce_state_path(data)
    state = _load_json_dict(state_path)
    pre_map = state.get("pre_invocation") if isinstance(state.get("pre_invocation"), dict) else {}
    if pre_map.get(conv_id) == sig:
        return {}
    pre_map[conv_id] = sig
    state["pre_invocation"] = pre_map
    _save_json_dict(state_path, state)

    lines: List[str] = []
    if pending_pins:
        lines.append(
            "Pending native pin on this thread for OPEN receipt(s): %s — execute native "
            "t3_thread_organize(action='pin') + bounded t3_thread_list readback without resubmitting."
            % ", ".join(pending_pins)
        )
    if pending_unpins:
        lines.append(
            "Pending native unpin on this thread for terminal receipt(s): %s — unless another "
            "OPEN gate remains on this thread, run native t3_thread_organize(action='unpin') + "
            "bounded t3_thread_list readback confirming pinned=false without re-calling status."
            % ", ".join(pending_unpins)
        )
    _append_log({"at": _now_iso(), "event": "pre_invocation_injected", "conversation_id": conv_id,
                 "pending_pins": pending_pins, "pending_unpins": pending_unpins})
    return {"injectSteps": [{"systemMessage": {"systemMessage": "\n".join(lines)}}]}


def _extract_issue_ref_from_text(text: str) -> str:
    m = _ISSUE_NUM_RE.search(text or "")
    return ("#%s" % m.group(1)) if m else ""


def _offline_ask_detail(triage_mod: Any, qt: Any, text: str, *,
                        lane_id: str, issue_ref: str, store: Any) -> Dict[str, Any]:
    def _offline_transport(*_a: Any, **_kw: Any) -> Any:
        raise qt.ClassifierError("offline-stop-hook")

    return triage_mod.ask_signal_detail(
        text, context="interactive antigravity stop hook",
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
        for opt in brief["options"]:
            if isinstance(opt, dict):
                lbl = str(opt.get("label") or opt.get("name") or opt.get("title") or "").strip()
            else:
                lbl = str(opt or "").strip()
            if lbl:
                out.append(lbl)
        return out
    return []


def handle_stop(data: Dict[str, Any]) -> Dict[str, Any]:
    if _is_child_subagent(data):
        return {"decision": "allow"}
    if str(data.get("terminationReason") or "") != "NO_TOOL_CALL":
        return {"decision": "allow"}
    conv_id = str(data.get("conversationId") or "").strip()
    if data.get("continuationActive") is True:
        _append_log({"at": _now_iso(), "event": "stop_loop_guard_allow", "conversation_id": conv_id,
                     "continuation_active": True})
        return {"decision": "allow"}

    cwd = _extract_workspace(data)
    is_managed, _missing_16k, _agents_path = _agents_status(cwd)
    if not is_managed:
        return {"decision": "allow"}

    msg, turn_info = inspect_antigravity_turn(str(data.get("transcriptPath") or ""))
    if not msg:
        return {"decision": "allow"}

    msg_hash = hashlib.sha256(msg.encode("utf-8", errors="replace")).hexdigest()[:16]
    block_key = "%s|%s" % (conv_id, msg_hash)
    state_path = _default_state_path()
    hook_state = _load_json_dict(state_path)
    blocked_keys: List[str] = [str(x) for x in (hook_state.get("blocked_turns") or []) if str(x)]
    if conv_id and block_key in blocked_keys:
        _append_log({"at": _now_iso(), "event": "stop_loop_guard_allow", "conversation_id": conv_id,
                     "repeat_hash": msg_hash})
        return {"decision": "allow"}

    qt = load_question_triage()
    if qt is None:
        return {"decision": "allow"}
    triage_mod = load_triage()
    local_store = _local_receipt_store(qt)
    env_tid = str(os.environ.get("T3CODE_THREAD_ID") or "").strip()

    def _block(code: str, reason: str, extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        if conv_id:
            blocked_keys.append(block_key)
            hook_state["blocked_turns"] = blocked_keys[-MAX_BLOCKED_KEYS:]
            _save_json_dict(state_path, hook_state)
        rec = {"at": _now_iso(), "event": "stop_block", "code": code,
               "conversation_id": conv_id, "msg_hash": msg_hash}
        if extra:
            rec.update(extra)
        _append_log(rec)
        return {"decision": "continue", "reason": reason}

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
        if tid and tid in turn_info["native_pin_verified"]:
            if hasattr(qt, "reconcile_native_surface") and rid:
                qt.reconcile_native_surface(
                    rid, thread_id=tid, pinned=True,
                    verified_by="antigravity_stop_hook_transcript", store=local_store)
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
                        verified_by="antigravity_stop_hook_transcript", store=local_store)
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
        return {"decision": "allow"}

    # Check 2b: verified remind call in this turn.
    if turn_info["remind_results"]:
        rem = turn_info["remind_results"][-1]
        rem_rid = str(rem.get("receipt_id") or "")
        saved = local_store.get(rem_rid) if rem_rid else None
        saved_brief = (saved or {}).get("brief") if isinstance(saved, dict) else None
        if not qt.lint_reminder(msg, brief=saved_brief):
            _append_log({"at": _now_iso(), "event": "stop_allow", "code": "remind_verified",
                         "receipt_id": rem_rid})
            return {"decision": "allow"}

    # Check 3: offline unbriefed asks, mixed status+decision, routine dispatch, standalone decisions,
    # guarded-domain asks, and post-rank_options prose (identical contract to Codex #5016).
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
                     "conversation_id": conv_id})
        return {"decision": "allow"}

    if not pending_rem and not tort_unbriefed and not asked:
        return {"decision": "allow"}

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


# ── installer (~/.gemini/config/hooks.json, symlink-preserving) ──────────────────────────────

def _expected_spec(target_script: str) -> Dict[str, Any]:
    return {
        "enabled": True,
        "SessionStart": [{"type": "command", "command": "%s session-start" % target_script, "timeout": 5}],
        "PreInvocation": [{"type": "command", "command": "%s pre-invocation" % target_script, "timeout": 5}],
        "Stop": [{"type": "command", "command": "%s stop" % target_script, "timeout": 10}],
    }


def _resolve_target(hooks_path: str) -> Tuple[str, Optional[str]]:
    expanded = os.path.expanduser(hooks_path)
    link_target = os.path.realpath(expanded) if os.path.islink(expanded) else None
    real = os.path.realpath(expanded)
    return real, link_target


def install_hooks(hooks_path: str, *, script_path: Optional[str] = None,
                  check: bool = False, uninstall: bool = False) -> Tuple[Dict[str, Any], int]:
    real_path, link_target = _resolve_target(hooks_path)
    target_script = os.path.abspath(script_path or os.path.abspath(__file__))
    expected = _expected_spec(target_script)

    if os.path.exists(real_path):
        try:
            with open(real_path, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
        except Exception as exc:  # noqa: BLE001
            return {"ok": False, "error": "hooks.json unreadable: %s" % exc,
                    "path": hooks_path, "real_path": real_path}, 1
        if not isinstance(raw, dict):
            return {"ok": False, "error": "hooks.json is not an object",
                    "path": hooks_path, "real_path": real_path}, 1
    else:
        raw = {}

    if check:
        existing_entry = raw.get(HOOK_KEY)
        present = existing_entry is not None
        matches = (existing_entry == expected)
        other_keys = sorted(k for k in raw.keys() if k != HOOK_KEY)
        exec_detail = _read_hook_telemetry("antigravity", target_script)
        return {
            "ok": matches,
            "path": hooks_path,
            "real_path": real_path,
            "symlink_target": link_target,
            "hook_key": HOOK_KEY,
            "present": present,
            "drifted": present and not matches,
            "preserved_keys": other_keys,
            "execution": exec_detail["status"],
            "execution_detail": exec_detail,
        }, (0 if matches else 1)

    if uninstall:
        removed = raw.pop(HOOK_KEY, None) is not None
        if removed:
            _atomic_write_bytes(real_path, (json.dumps(raw, indent=2) + "\n").encode("utf-8"))
        return {
            "ok": True,
            "path": hooks_path,
            "real_path": real_path,
            "symlink_target": link_target,
            "hook_key": HOOK_KEY,
            "removed": removed,
            "preserved_keys": sorted(raw.keys()),
        }, 0

    raw[HOOK_KEY] = expected
    _atomic_write_bytes(real_path, (json.dumps(raw, indent=2) + "\n").encode("utf-8"))
    return {
        "ok": True,
        "path": hooks_path,
        "real_path": real_path,
        "symlink_target": link_target,
        "hook_key": HOOK_KEY,
        "installed": ["SessionStart", "PreInvocation", "Stop"],
        "preserved_keys": sorted(k for k in raw.keys() if k != HOOK_KEY),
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


def _emit(payload: Dict[str, Any]) -> int:
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(prog=HOOK_MARKER)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("session-start", help="Antigravity SessionStart hook")
    sub.add_parser("pre-invocation", help="Antigravity PreInvocation hook")
    sub.add_parser("stop", help="Antigravity Stop hook")
    ip = sub.add_parser("install", help="Install/check/uninstall Antigravity hooks.json entry")
    ip.add_argument("--hooks-path", default=os.path.join(os.path.expanduser("~"), DEFAULT_HOOKS_REL))
    ip.add_argument("--script-path", default=None)
    ip.add_argument("--check", action="store_true")
    ip.add_argument("--uninstall", action="store_true")
    ip.add_argument("--json", action="store_true")

    args = p.parse_args(argv)
    if args.cmd == "install":
        payload, rc = install_hooks(
            args.hooks_path, script_path=args.script_path,
            check=args.check, uninstall=args.uninstall)
        print(json.dumps(payload, sort_keys=True))
        return rc
    try:
        data = _read_stdin_json()
        if args.cmd == "session-start":
            out = handle_session_start(data)
            _record_hook_telemetry("antigravity", "session_start", "inject" if out else "allow")
            return _emit(out)
        if args.cmd == "pre-invocation":
            out = handle_pre_invocation(data)
            _record_hook_telemetry("antigravity", "pre_invocation", "inject" if out else "allow")
            return _emit(out)
        if args.cmd == "stop":
            out = handle_stop(data)
            _record_hook_telemetry("antigravity", "stop", str(out.get("decision") or "allow"))
            return _emit(out)
    except Exception as exc:  # noqa: BLE001
        _record_hook_telemetry("antigravity", args.cmd.replace("-", "_"), "error")
        _append_log({"at": _now_iso(), "event": "error", "cmd": args.cmd,
                     "error": "%s: %s" % (type(exc).__name__, exc)})
        if args.cmd == "stop":
            return _emit({"decision": "allow"})
    return _emit({})


if __name__ == "__main__":
    raise SystemExit(main())
