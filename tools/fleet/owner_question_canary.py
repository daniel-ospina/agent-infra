#!/usr/bin/env python3
"""owner_question_canary.py — daily synthetic E2E + read-only live canary (#5170).

Runs isolated synthetic end-to-end checks covering the owner-question pipeline
(`triage` -> phone-first `submit_brief`, watcher dedupe/settling-grace/webhook/
timeout-reconcile/structured-reply/last-open-unpin, and both Codex/Antigravity
Stop hooks + spilled outputs + telemetry heartbeats) alongside optional
read-only live Mac health checks (watcher health, provider hook install checks,
and linked T3 cloud-cell reachability).

Never sends real alerts, never modifies live receipts or threads, never logs
secrets, tokens, or brief text, and writes non-sensitive rolling status metadata
with mode 0600.

Exit codes:
  0 — all requested checks passed
  1 — one or more concrete check failures
  3 — unmeasured / timeout / missing required runtime dependency
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import datetime
import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, List, Optional, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_UNMEASURED = 3

DEFAULT_EXPECTED_CELLS = (
    "pi-cell-1",
    "pi-cell-2",
    "pi-cell-3",
    "pi-cell-4",
    "pi-cell-5",
)
DEFAULT_STATE_REL = os.path.join(".pi", "agent", "state", "owner-question-canary.json")
DEFAULT_LOG_REL = os.path.join(".pi", "agent", "state", "owner-question-canary.log")
DEFAULT_MAX_LOG_BYTES = 512 * 1024
LIVE_CMD_TIMEOUT_S = 20.0


def _now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _home_dir() -> str:
    return os.environ.get("HOME") or os.path.expanduser("~")


def _default_state_file() -> str:
    return os.path.join(_home_dir(), DEFAULT_STATE_REL)


def _default_log_file() -> str:
    return os.path.join(_home_dir(), DEFAULT_LOG_REL)


def _load_py_module(name: str, path: str) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load module %s from %s" % (name, path))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _find_sibling(filename: str, env_override: str = "") -> str:
    candidates: List[str] = []
    if env_override:
        override = str(os.environ.get(env_override) or "").strip()
        if override:
            candidates.append(override)
    candidates.append(os.path.join(HERE, filename))
    for root in (
        REPO_ROOT,
        str(os.environ.get("AGENT_INFRA_PATH") or "").strip(),
    ):
        if root:
            candidates.append(os.path.join(root, "tools", "fleet", filename))
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    raise RuntimeError("%s not found alongside %s" % (filename, HERE))


def _find_question_triage() -> str:
    candidates: List[str] = []
    override = str(os.environ.get("ORCH_QUESTION_TRIAGE_PY") or "").strip()
    if override:
        candidates.append(override)
    candidates.append(os.path.join(os.path.dirname(HERE), "question_triage.py"))
    for root in (
        REPO_ROOT,
        str(os.environ.get("AGENT_INFRA_PATH") or "").strip(),
        os.path.dirname(os.path.dirname(HERE)),
    ):
        if root:
            candidates.append(
                os.path.join(root, "mcp-servers", "orchestrator", "question_triage.py")
            )
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    candidates.extend([
        os.path.join(home, "agent-infra", "mcp-servers", "orchestrator", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "fleet", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "mcp-servers", "orchestrator", "question_triage.py"),
    ])
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    raise RuntimeError("question_triage.py not found (set ORCH_QUESTION_TRIAGE_PY)")


def _find_t3_bin() -> Optional[str]:
    for cand in (
        os.environ.get("T3_BIN") or "",
        os.path.join(_home_dir(), ".local", "bin", "t3"),
        shutil.which("t3") or "",
    ):
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


@contextlib.contextmanager
def _temp_env(overrides: Dict[str, Optional[str]]) -> Iterator[None]:
    saved: Dict[str, Optional[str]] = {k: os.environ.get(k) for k in overrides}
    try:
        for key, value in overrides.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        yield
    finally:
        for key, old in saved.items():
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old


def _atomic_write_json_0600(path: str, payload: Dict[str, Any]) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(4).hex())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, sort_keys=True, indent=2)
            fh.write("\n")
            fh.flush()
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _append_rolling_log_0600(log_file: str, record: Dict[str, Any],
                             max_bytes: int = DEFAULT_MAX_LOG_BYTES) -> None:
    parent = os.path.dirname(os.path.abspath(log_file))
    os.makedirs(parent, exist_ok=True)
    line = (json.dumps(record, sort_keys=True) + "\n").encode("utf-8")
    existing = b""
    if os.path.exists(log_file):
        try:
            with open(log_file, "rb") as fh:
                existing = fh.read()
        except OSError:
            existing = b""
    combined = existing + line
    if len(combined) > max_bytes:
        tail = combined[-max_bytes:]
        nl = tail.find(b"\n")
        combined = tail[nl + 1:] if nl >= 0 else line[-max_bytes:]
    tmp = "%s.tmp.%d.%s" % (log_file, os.getpid(), os.urandom(4).hex())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(combined)
            fh.flush()
        os.chmod(tmp, 0o600)
        os.replace(tmp, log_file)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _default_runner(argv: List[str], timeout: float = LIVE_CMD_TIMEOUT_S) -> Tuple[int, str, str]:
    try:
        proc = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout or "", proc.stderr or ""
    except subprocess.TimeoutExpired:
        return 124, "", "timeout after %.1fs" % timeout
    except FileNotFoundError as exc:
        return 127, "", str(exc)
    except OSError as exc:
        return 126, "", str(exc)


def _offline_t3(qt: Any) -> Any:
    return qt.T3ThreadClient(env={}, run_cli=lambda argv: (1, "", "offline"))


def _synthetic_brief(title: str = "Enable log rotation?") -> Dict[str, Any]:
    return {
        "title": title,
        "gate_type": "decision",
        "context": "Synthetic canary check verifying phone-first decision formatting.",
        "options": [
            {
                "label": "Weekly",
                "description": "Rotate logs every 7 days",
                "analysis": "Smaller disk footprint.",
            },
            {
                "label": "Monthly",
                "description": "Rotate logs every 30 days",
                "analysis": "Longer local history.",
            },
        ],
        "research_and_contradiction_check": (
            "Ran local checks: 17 of 17 smoke tests passed, "
            "728 of 728 supplementary tests passed; no prior decision applies."
        ),
        "recommendation": "Weekly, because version 0.2.48 passed checksum checks and limits disk growth.",
        "why_human": "Retention window is a synthetic governance preference.",
    }


def _check_triage_phone_brief(qt: Any, tmp_dir: Path) -> Dict[str, Any]:
    rdir = tmp_dir / "triage-receipts"
    rdir.mkdir()
    store = qt.ReceiptStore(root=str(rdir), remote=None, host="canary-local")
    triage = qt.triage(
        question="Should we add a new public MCP tool for log rotation or keep the existing surface?",
        context_summary="Retention policy governance check for synthetic canary.",
        changes_surface_membership=True,
        t3_thread_id="mcp:canary-triage-1",
        store=store,
        key="",
    )
    if triage.get("refused"):
        return {"ok": False, "status": "fail", "detail": "triage refused: %s" % triage.get("reason")}
    rid = str(triage.get("receipt_id") or "")
    if not rid:
        return {"ok": False, "status": "fail", "detail": "triage returned empty receipt_id"}

    brief = _synthetic_brief()
    brief["tortoise_decision_id"] = "canary-dec-1"
    sub = qt.submit_brief(
        brief,
        receipt_id=rid,
        store=store,
        prototype_shown=True,
        key="",
        t3_client=_offline_t3(qt),
    )
    if sub.get("refused"):
        return {"ok": False, "status": "fail", "detail": "submit_brief refused: %s" % (sub.get("exact_failures") or sub.get("reason"))}

    # #5164: dotted semver and verbatim Evidence line must not trip mixed-status refusal.
    rem = qt.reminder_text(brief, receipt_id=rid)
    fmt = qt.format_brief(brief, receipt_id=rid)
    if "---" not in rem or "## Breakdown" not in rem:
        return {"ok": False, "status": "fail", "detail": "reminder_text missing phone-first split"}
    if "---" not in fmt or "## Breakdown" not in fmt:
        return {"ok": False, "status": "fail", "detail": "format_brief missing phone-first split"}
    lint_errs = qt.lint_reminder(rem, brief=brief, receipt_id=rid)
    if lint_errs:
        return {"ok": False, "status": "fail", "detail": "lint_reminder errors: %s" % lint_errs}

    # Verify mixed status + evidence string passes when grounded in stored brief.
    evidence_brief = dict(brief)
    evidence_brief["research_and_contradiction_check"] = (
        "Local checks: 0.2.48 passed. Evidence: 12 tests passed; no prior decision applies."
    )
    sub2 = qt.submit_brief(
        evidence_brief,
        receipt_id=rid,
        store=store,
        prototype_shown=True,
        key="",
        t3_client=_offline_t3(qt),
    )
    if sub2.get("refused"):
        return {"ok": False, "status": "fail", "detail": "semver/evidence brief refused: %s" % (sub2.get("exact_failures") or sub2.get("reason"))}
    return {"ok": True, "status": "ok", "detail": "triage + phone-first brief + #5164 semver/evidence verified"}


def _check_watcher_e2e(qt: Any, watch: Any, tmp_dir: Path) -> Dict[str, Any]:
    remote = tmp_dir / "receipts.git"
    subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)

    def _open(rid: str, thread: str, title: str) -> Tuple[Any, Dict[str, Any]]:
        origin = qt.ReceiptStore(
            root=str(tmp_dir / ("origin-" + rid)),
            remote=str(remote),
            host="canary-cell",
        )
        rec = origin.create({
            "receipt_id": rid,
            "origin_host": "canary-cell",
            "origin_thread_id": thread,
            "t3_thread_id": thread,
            "repo": "org/canary",
            "issue_ref": "org/canary#1",
            "pr_number": 1,
            "human_gate": True,
            "question": title,
            "context_summary": "Synthetic canary watcher test.",
        })
        brief = _synthetic_brief(title=title)
        sub = qt.submit_brief(
            brief,
            receipt_id=rid,
            store=origin,
            prototype_shown=True,
            key="",
            t3_client=_offline_t3(qt),
        )
        if sub.get("refused"):
            raise RuntimeError("canary submit_brief refused for %s: %s" % (rid, sub.get("exact_failures") or sub.get("reason")))
        return origin, origin.lookup(rid)["receipt"]

    def _mk_notifier(mac_tid: str, *, webhook_url: str = "",
                     posted: Optional[List[Dict[str, Any]]] = None,
                     fail_timeout: bool = False) -> Any:
        class CanaryNotifier:
            t3_bin = "t3"

            def __init__(self) -> None:
                self.mac_thread_id = mac_tid
                self.surfaces: List[Tuple[str, str]] = []
                self.webhook_url = webhook_url

            def surface(self, receipt: Dict[str, Any], message: str, **kw: Any) -> Dict[str, Any]:
                self.surfaces.append((receipt["receipt_id"], message))
                if fail_timeout:
                    return {"ok": False, "surfaced": False, "error": "t3 thread send failed rc=124: timeout"}
                if self.webhook_url and posted is not None:
                    real = watch.MacT3Notifier(
                        mac_thread_id=self.mac_thread_id,
                        webhook_url=self.webhook_url,
                        webhook_poster=lambda url, payload, timeout: (posted.append(payload) or (202, "ok")),
                    )
                    return real.surface(receipt, message, **kw)
                return {
                    "ok": True,
                    "surfaced": True,
                    "delivery_mode": "cli",
                    "mac_thread_id": kw.get("mac_thread_id") or self.mac_thread_id,
                    "native_action_required": None,
                    "error": None,
                }

            def pin_group(self, group: Dict[str, Any], entry: Dict[str, Any]) -> Dict[str, Any]:
                return {"ok": True, "mac_thread_id": group.get("mac_thread_id") or self.mac_thread_id}

            def unpin_group(self, group: Dict[str, Any], entry: Dict[str, Any]) -> Dict[str, Any]:
                return {"ok": True, "mac_thread_id": group.get("mac_thread_id") or self.mac_thread_id}

        return CanaryNotifier()

    # Subcheck 1: Origin-visible canonical format_brief skips Mac fallback (#5084).
    _o1, rec1 = _open("oq-can-vis", "thr-vis", "Visible origin question")
    fmt1 = qt.format_brief(rec1["brief"], receipt_id="oq-can-vis")
    future_iso = (
        datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)
    ).strftime("%Y-%m-%dT%H:%M:%SZ")
    links_ok = [{"environmentId": "env-1", "status": "reachable", "access": "full-access", "expiresAt": future_iso}]

    def _origin_runner(*, messages: List[Dict[str, Any]], active_run: Optional[str], status: str) -> Callable[..., Tuple[int, str, str]]:
        def _run(argv: List[str], timeout: float = 15.0) -> Tuple[int, str, str]:
            if argv[1:4] == ["environment", "list", "--json"]:
                return 0, json.dumps(links_ok), ""
            if argv[:4] == ["cmux", "vm", "list", "--json"]:
                return 0, json.dumps({"vms": [{"id": "vm-canary", "displayName": "canary-cell"}]}), ""
            if argv[:3] == ["cmux", "vm", "list"]:
                return 1, "", "use json"
            return 0, json.dumps({
                "threadId": "thr-vis",
                "thread": {
                    "threadId": "thr-vis", "pinned": True, "snoozed": False,
                    "archived": False, "settled": False, "readOnly": False,
                    "status": status, "activeRunId": active_run,
                    "parentThreadId": None, "relationshipToParent": None,
                    "link": "[Q](t3-thread://v2/env-1/thr-vis)",
                },
                "messages": messages,
            }), ""
        return _run

    mac1 = qt.ReceiptStore(root=str(tmp_dir / "mac1"), remote=str(remote), host="canary-mac")
    n1 = _mk_notifier("mac-inbox-1")
    w1 = watch.OwnerQuestionWatcher(
        store=mac1, qt=qt, state_file=str(tmp_dir / "state1.json"),
        host="canary-mac", notifier=n1, cmux_bin="cmux",
        env={"OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S": "0"},
        runner=_origin_runner(
            messages=[{"role": "assistant", "text": fmt1}],
            active_run=None, status="completed",
        ),
    )
    out1, rc1 = w1.poll()
    if rc1 != 0 or n1.surfaces:
        return {"ok": False, "status": "fail", "detail": "origin-visible format_brief surfaced unexpectedly: %s" % out1}

    # Subcheck 2: Active-turn pinned origin defers within settling grace (#5084).
    w1_grace = watch.OwnerQuestionWatcher(
        store=mac1, qt=qt, state_file=str(tmp_dir / "state1g.json"),
        host="canary-mac", notifier=_mk_notifier("mac-inbox-1"), cmux_bin="cmux",
        env={"OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S": "90"},
        runner=_origin_runner(
            messages=[{"role": "assistant", "text": "still working"}],
            active_run="run-live", status="running",
        ),
    )
    out1g, rc1g = w1_grace.poll()
    if rc1g != 0 or "oq-can-vis" not in (out1g.get("deferred_settling") or []):
        return {"ok": False, "status": "fail", "detail": "active-turn pinned origin did not defer within grace: %s" % out1g}

    # Subcheck 3: Unlinked origin surfaces once via webhook with Base64 payload + deterministic replayKey (#5169).
    posted: List[Dict[str, Any]] = []
    n_wh = _mk_notifier("mac-inbox-wh", webhook_url="https://example.com/hook", posted=posted)
    w_wh = watch.OwnerQuestionWatcher(
        store=mac1, qt=qt, state_file=str(tmp_dir / "state-wh.json"),
        host="canary-mac", notifier=n_wh, cmux_bin="cmux",
        env={"OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S": "90"},
        runner=lambda argv, timeout=15.0: (0, "[]", ""),
    )
    out_wh, rc_wh = w_wh.poll()
    if rc_wh != 0 or out_wh.get("surfaced") != ["oq-can-vis"] or len(posted) != 1:
        return {"ok": False, "status": "fail", "detail": "webhook delivery failed: %s" % out_wh}
    decoded = base64.b64decode(posted[0]["payload_b64"]).decode("utf-8")
    if "oq-can-vis" not in decoded or not str(posted[0].get("replayKey") or "").startswith("oq-can-vis:"):
        return {"ok": False, "status": "fail", "detail": "webhook payload/replayKey invalid"}

    # Subcheck 4: rc=124 timeout-after-delivery reconciles without resend (#5084).
    msg1 = watch.build_mac_question_message(rec1, current_host="canary-mac", qt=qt)
    n_to = _mk_notifier("mac-inbox-to", fail_timeout=True)
    state_to = tmp_dir / "state-to.json"
    w_to = watch.OwnerQuestionWatcher(
        store=mac1, qt=qt, state_file=str(state_to),
        host="canary-mac", notifier=n_to, cmux_bin="cmux",
        env={"OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S": "0"},
        runner=lambda argv, timeout=15.0: (
            (0, json.dumps({"threadId": "mac-inbox-to", "messages": [{"role": "assistant", "text": msg1}]}), "")
            if "show" in argv else (0, "[]", "")
        ),
    )
    w_to.poll()
    w_to.poll()
    entry_to = watch.load_state(str(state_to))["entries"].get("oq-can-vis") or {}
    if len(n_to.surfaces) != 1 or not entry_to.get("reconciled_after_surface_error"):
        return {"ok": False, "status": "fail", "detail": "rc=124 reconcile duplicated or failed"}

    # Subcheck 5: Structured shorthand reply routes cleanly (#5169).
    parsed = watch.parse_structured_reply("A — ship it", rec1["brief"])
    if not parsed or parsed.get("option_label") != "Weekly" or parsed.get("kind") != "letter":
        return {"ok": False, "status": "fail", "detail": "structured reply parse mismatch: %s" % parsed}
    m0_key = watch._inbox_message_key({"id": "m0", "role": "assistant", "text": msg1}, {})
    m0_anchor = "assistant:" + m0_key
    digest1 = hashlib.sha256((msg1.strip() + "\n").encode()).hexdigest()
    state_rep = tmp_dir / "state-rep.json"
    watch.save_state(str(state_rep), {
        "entries": {
            "oq-can-vis": {
                "receipt_id": "oq-can-vis", "managed_by": watch.MANAGED_BY, "scope": "foreign",
                "status": "active", "submitted": True, "origin_host": "canary-cell",
                "t3_thread_id": "thr-vis", "group_key": watch.group_key_for(rec1),
                "mac_thread_id": "mac-rep", "message": msg1, "message_digest": digest1,
                "body_digest": hashlib.sha256(watch._submitted_body(rec1, qt).encode()).hexdigest(),
            }
        },
        "inbox_cursor": {
            "thread_id": "mac-rep", "initialized_at": _now_iso(),
            "processed_keys": [m0_key], "through": m0_anchor,
            "unique": True, "overlap": [m0_anchor],
            "position": 1, "minimum_position": 1, "item_count": 1, "remaining": 0,
            "retry_routes": {}, "retry_offsets": {}, "visible_posts": [digest1],
        },
    })
    sent_remote: List[str] = []
    w_rep = watch.OwnerQuestionWatcher(
        store=mac1, qt=qt, state_file=str(state_rep),
        host="canary-mac", notifier=_mk_notifier("mac-rep"), cmux_bin="cmux",
        runner=lambda argv, timeout=15.0: (
            (0, json.dumps({
                "threadId": "mac-rep", "thread": {"threadId": "mac-rep", "itemCount": 2},
                "messages": [
                    {"id": "m0", "role": "assistant", "text": msg1},
                    {"id": "m1", "role": "user", "text": "A — ship it"},
                ],
            }), "") if "show" in argv else
            (0, json.dumps({"vms": [{"id": "vm-canary", "displayName": "canary-cell"}]}), "")
            if argv[:4] == ["cmux", "vm", "list", "--json"] else
            (sent_remote.append(argv[-1]) or (0, "ok", "")) if "send" in argv else
            (0, "[]", "")
        ),
    )
    rep_out = w_rep.ingest_inbox_replies()
    if not rep_out.get("ok") or not sent_remote or "Selected: Weekly" not in sent_remote[0]:
        return {"ok": False, "status": "fail", "detail": "structured reply routing failed: %s" % rep_out}

    # Subcheck 6: Last-open guard unpins only after final open question closes.
    u_dir = tmp_dir / "unpin-receipts"
    u_dir.mkdir()
    u_store = qt.ReceiptStore(root=str(u_dir), remote=None, host="canary-local")
    for rid in ("oq-u1", "oq-u2"):
        u_store.create({
            "receipt_id": rid, "t3_thread_id": "mcp:canary-u", "human_gate": True,
            "brief_submitted": True, "brief": _synthetic_brief(),
            "t3_surface": {"applicable": True, "ok": True, "pinned": True},
        })
    offline_t3 = _offline_t3(qt)
    s1 = qt.status(receipt_id="oq-u1", state="ANSWERED", store=u_store, t3_client=offline_t3)
    if s1.get("t3_surface", {}).get("action") == "unpin":
        return {"ok": False, "status": "fail", "detail": "unpinned while another open question remained"}
    s2 = qt.status(receipt_id="oq-u2", state="ANSWERED", store=u_store, t3_client=offline_t3)
    if s2.get("outcome") != "transitioned_pending_native_unpin" and s2.get("t3_surface", {}).get("action") != "unpin":
        return {"ok": False, "status": "fail", "detail": "did not request unpin on last open close: %s" % s2}

    return {
        "ok": True,
        "status": "ok",
        "detail": "origin-visible skip, settling grace, webhook, rc=124 reconcile, structured reply, and last-open unpin verified",
    }


def _check_provider_hooks_and_telemetry(qt: Any, agy_hook: Any, codex_hook: Any, tmp_dir: Path) -> Dict[str, Any]:
    tel_file = tmp_dir / "hook-telemetry.json"
    home = tmp_dir / "hook-home"
    home.mkdir()
    repo = tmp_dir / "hook-repo"
    repo.mkdir()
    (repo / "AGENTS.md").write_text("# Rules\nUse orchestrator:owner_question and submit_brief.\n")
    brief = _synthetic_brief()
    unsubmitted = "Should I keep the current weekly rotation or switch to monthly retention?"

    # Codex replay (#5016 + #5170).
    codex_rdir = tmp_dir / "codex-receipts"
    codex_rdir.mkdir()
    codex_home = tmp_dir / "codex-home"
    codex_home.mkdir()
    with _temp_env({
        "HOME": str(home),
        "CELL_HOME": str(home),
        "ORCH_QUESTION_RECEIPT_DIR": str(codex_rdir),
        "ORCH_QUESTION_RECEIPT_REMOTE": None,
        "ORCH_CODEX_HOOK_LOG": str(tmp_dir / "codex.jsonl"),
        "ORCH_CODEX_HOOK_STATE": str(tmp_dir / "codex-state.json"),
        "ORCH_HOOK_TELEMETRY_FILE": str(tel_file),
        "ORCH_CODEX_HOOK_FORCE": "1",
        "T3CODE_THREAD_ID": "mcp:canary-codex",
    }):
        c_store = qt.ReceiptStore(root=str(codex_rdir), remote=None)
        c_store.create({
            "receipt_id": "oq-can-codex", "t3_thread_id": "mcp:canary-codex",
            "human_gate": True, "brief_submitted": True, "brief": brief,
        })
        c_tp_block = tmp_dir / "codex-block.jsonl"
        c_tp_block.write_text(json.dumps({"type": "event_msg", "payload": {"type": "user_message", "message": "decide"}}) + "\n")
        blocked = codex_hook.handle_stop({
            "cwd": str(repo), "session_id": "s-can", "turn_id": "t-block",
            "stop_hook_active": False, "transcript_path": str(c_tp_block),
            "last_assistant_message": unsubmitted,
        })
        if blocked.get("decision") != "block":
            return {"ok": False, "status": "fail", "detail": "codex Stop hook did not block unsubmitted decision"}

        c_tp_ok = tmp_dir / "codex-ok.jsonl"
        c_tp_ok.write_text("\n".join([
            json.dumps({"type": "event_msg", "payload": {"type": "user_message", "message": "decide"}}),
            json.dumps({"type": "response_item", "payload": {
                "type": "function_call", "call_id": "c1", "name": "owner_question",
                "arguments": json.dumps({"action": "submit_brief"}),
            }}),
            json.dumps({"type": "response_item", "payload": {
                "type": "function_call_output", "call_id": "c1",
                "output": json.dumps({"refused": False, "receipt_id": "oq-can-codex", "surface_complete": True}),
            }}),
        ]) + "\n")
        allowed = codex_hook.handle_stop({
            "cwd": str(repo), "session_id": "s-can", "turn_id": "t-ok",
            "stop_hook_active": False, "transcript_path": str(c_tp_ok),
            "last_assistant_message": qt.reminder_text(brief, receipt_id="oq-can-codex"),
        })
        if allowed != {}:
            return {"ok": False, "status": "fail", "detail": "codex Stop hook blocked valid accepted brief: %s" % allowed}

        c_script = os.path.abspath(codex_hook.__file__)
        c_proc = subprocess.run(
            [sys.executable, c_script, "stop"],
            input=json.dumps({
                "cwd": str(repo), "session_id": "s-can", "turn_id": "t-ok-cli",
                "stop_hook_active": False, "transcript_path": str(c_tp_ok),
                "last_assistant_message": qt.reminder_text(brief, receipt_id="oq-can-codex"),
            }),
            text=True, capture_output=True, timeout=15, check=False,
        )
        if c_proc.returncode != 0:
            return {"ok": False, "status": "fail", "detail": "codex CLI stop rc=%d: %s" % (c_proc.returncode, c_proc.stderr[:200])}
        codex_hook.install_hooks(str(codex_home), script_path=c_script)
        c_chk, c_rc = codex_hook.install_hooks(str(codex_home), script_path=c_script, check=True)
        if c_rc != 0 or c_chk.get("execution") != "observed" or c_chk.get("all_trusted") is not False:
            return {"ok": False, "status": "fail", "detail": "codex telemetry/trust check failed: %s" % c_chk}

    # Antigravity replay (#5038 + #5094 + #5170).
    agy_rdir = tmp_dir / "agy-receipts"
    agy_rdir.mkdir()
    with _temp_env({
        "HOME": str(home),
        "CELL_HOME": str(home),
        "ORCH_QUESTION_RECEIPT_DIR": str(agy_rdir),
        "ORCH_QUESTION_RECEIPT_REMOTE": None,
        "ORCH_AGY_HOOK_LOG": str(tmp_dir / "agy.jsonl"),
        "ORCH_AGY_HOOK_STATE": str(tmp_dir / "agy-state.json"),
        "ORCH_HOOK_TELEMETRY_FILE": str(tel_file),
        "ORCH_AGY_HOOK_FORCE": "1",
        "T3CODE_THREAD_ID": "mcp:canary-agy",
    }):
        a_store = qt.ReceiptStore(root=str(agy_rdir), remote=None)
        a_store.create({
            "receipt_id": "oq-can-agy", "t3_thread_id": "mcp:canary-agy",
            "human_gate": True, "brief_submitted": True, "brief": brief,
            "t3_surface": {
                "applicable": True, "ok": False, "pinned": False,
                "native_action_required": {"tool": "t3_thread_organize", "thread_id": "mcp:canary-agy"},
            },
        })
        conv = tmp_dir / "brain" / "conv-can"
        logs = conv / ".system_generated" / "logs"
        steps = conv / ".system_generated" / "steps"
        logs.mkdir(parents=True)
        (steps / "1").mkdir(parents=True)
        (steps / "2").mkdir(parents=True)
        (steps / "3").mkdir(parents=True)

        tp_block = logs / "block.jsonl"
        tp_block.write_text("\n".join([
            json.dumps({"source": "USER", "type": "USER_INPUT", "content": "decide"}),
            json.dumps({"source": "MODEL", "type": "PLANNER_RESPONSE", "content": unsubmitted}),
        ]) + "\n")
        a_blk = agy_hook.handle_stop({
            "cwd": str(repo), "conversationId": "conv-can", "transcriptPath": str(tp_block),
            "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
        })
        if a_blk.get("decision") == "allow":
            return {"ok": False, "status": "fail", "detail": "antigravity Stop hook did not block unsubmitted decision"}

        submit_payload = {
            "refused": False, "receipt_id": "oq-can-agy", "outcome": "persisted_pending_native_surface",
            "t3_thread_id": "mcp:canary-agy", "surface_complete": False,
            "visible_reply_contract": {"preserve_option_labels": ["Weekly", "Monthly"]},
            "native_action_required": {"tool": "t3_thread_organize", "thread_id": "mcp:canary-agy"},
            "t3_surface": {"applicable": True, "ok": False, "pinned": False},
        }
        (steps / "1" / "output.txt").write_text(
            "Duration: 0.4s\n" + json.dumps({"content": [{"type": "text", "text": json.dumps(submit_payload)}]})
        )
        (steps / "2" / "output.txt").write_text(
            json.dumps({"threads": [{"threadId": "mcp:canary-agy", "pinned": True}]})
        )
        (steps / "3" / "output.txt").write_text(
            "Output:\n" + json.dumps({"refused": False, "receipt_id": "oq-can-agy", "reminder": "ok"})
        )

        def _ptr(n: int) -> str:
            return (
                "The tool's output was truncated due to being too long. "
                "You can find the full output in a file at %s" % (steps / str(n) / "output.txt").as_uri()
            )

        tp_ok = logs / "ok.jsonl"
        tp_ok.write_text("\n".join([
            json.dumps({"source": "USER", "type": "USER_INPUT", "content": "decide"}),
            json.dumps({"source": "MODEL", "type": "PLANNER_RESPONSE", "tool_calls": [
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
            ]}),
            json.dumps({"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": _ptr(1)}),
            json.dumps({"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": _ptr(2)}),
            json.dumps({"source": "MODEL", "type": "GENERIC", "status": "DONE", "content": _ptr(3)}),
            json.dumps({"source": "MODEL", "type": "PLANNER_RESPONSE",
                        "content": qt.reminder_text(brief, receipt_id="oq-can-agy")}),
        ]) + "\n")
        a_ok = agy_hook.handle_stop({
            "cwd": str(repo), "conversationId": "conv-can", "transcriptPath": str(tp_ok),
            "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
        })
        if a_ok != {"decision": "allow"}:
            return {"ok": False, "status": "fail", "detail": "antigravity spilled #5094 flow blocked: %s" % a_ok}

        a_hooks_json = tmp_dir / "agy-hooks.json"
        a_script = os.path.abspath(agy_hook.__file__)
        a_proc = subprocess.run(
            [sys.executable, a_script, "stop"],
            input=json.dumps({
                "cwd": str(repo), "conversationId": "conv-can", "transcriptPath": str(tp_ok),
                "terminationReason": "NO_TOOL_CALL", "continuationActive": False,
            }),
            text=True, capture_output=True, timeout=15, check=False,
        )
        if a_proc.returncode != 0:
            return {"ok": False, "status": "fail", "detail": "antigravity CLI stop rc=%d: %s" % (a_proc.returncode, a_proc.stderr[:200])}
        agy_hook.install_hooks(str(a_hooks_json), script_path=a_script)
        a_chk, a_rc = agy_hook.install_hooks(str(a_hooks_json), script_path=a_script, check=True)
        if a_rc != 0 or a_chk.get("execution") != "observed":
            return {"ok": False, "status": "fail", "detail": "antigravity telemetry check failed: %s" % a_chk}

    return {
        "ok": True,
        "status": "ok",
        "detail": "codex + antigravity Stop hooks, #5094 spill hydration, and #5170 telemetry verified",
    }


def run_synthetic_suite() -> Dict[str, Any]:
    checks: Dict[str, Dict[str, Any]] = {}
    failures: List[str] = []
    unmeasured = False
    try:
        qt = _load_py_module("canary_question_triage", _find_question_triage())
        watch = _load_py_module("canary_owner_question_watch", _find_sibling("owner_question_watch.py", "ORCH_WATCH_PY"))
        agy_hook = _load_py_module("canary_agy_hook", _find_sibling("antigravity_owner_question_hook.py", "ORCH_AGY_HOOK_PY"))
        codex_hook = _load_py_module("canary_codex_hook", _find_sibling("codex_owner_question_hook.py", "ORCH_CODEX_HOOK_PY"))
    except Exception as exc:  # noqa: BLE001
        return {
            "ok": False,
            "unmeasured": True,
            "checks": {"loader": {"ok": False, "status": "unmeasured", "detail": str(exc)}},
            "failures": ["synthetic.loader: %s" % exc],
        }

    with tempfile.TemporaryDirectory(prefix="oq-canary-") as td, _temp_env({
        "ORCH_QUESTION_RECEIPT_REMOTE": None,
        "T3_MCP_URL": None,
        "T3_MCP_BEARER_TOKEN": None,
        "OWNER_QUESTION_WATCH_WEBHOOK_URL": None,
        "OPENROUTER_API_KEY": None,
        "OPENAI_API_KEY": None,
        "ANTHROPIC_API_KEY": None,
        "GEMINI_API_KEY": None,
        "GOOGLE_API_KEY": None,
        "DEEPSEEK_API_KEY": None,
    }):
        tmp = Path(td)
        for name, fn in (
            ("triage_phone_brief", lambda: _check_triage_phone_brief(qt, tmp)),
            ("watcher_dedupe_webhook_reply_unpin", lambda: _check_watcher_e2e(qt, watch, tmp)),
            ("provider_stop_hooks_and_telemetry", lambda: _check_provider_hooks_and_telemetry(qt, agy_hook, codex_hook, tmp)),
        ):
            try:
                res = fn()
            except Exception as exc:  # noqa: BLE001
                res = {"ok": False, "status": "fail", "detail": "%s: %s" % (type(exc).__name__, exc)}
            checks[name] = res
            if not res.get("ok"):
                if res.get("status") == "unmeasured":
                    unmeasured = True
                failures.append("synthetic.%s: %s" % (name, res.get("detail") or res.get("status")))

    return {
        "ok": not failures and not unmeasured,
        "unmeasured": unmeasured,
        "checks": checks,
        "failures": failures,
    }


def _parse_json_output(raw: str) -> Optional[Any]:
    text = str(raw or "").strip()
    if not text:
        return None
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return None


def run_live_suite(
    *,
    expected_cells: List[str],
    runner: Optional[Callable[..., Tuple[int, str, str]]] = None,
    t3_bin: Optional[str] = None,
) -> Dict[str, Any]:
    active_runner = runner or _default_runner
    checks: Dict[str, Dict[str, Any]] = {}
    failures: List[str] = []
    warnings: List[str] = []
    unmeasured = False

    # 1. Watcher health (read-only).
    try:
        watch_path = _find_sibling("owner_question_watch.py", "ORCH_WATCH_PY")
        rc, out, err = active_runner([sys.executable, watch_path, "health", "--json"], timeout=LIVE_CMD_TIMEOUT_S)
        payload = _parse_json_output(out)
        if rc in (3, 124, 126, 127) or payload is None:
            unmeasured = True
            detail = "unmeasured rc=%s" % rc if payload is None else "rc=%s %s" % (rc, payload.get("reason") or payload.get("error") or err.strip()[:160])
            checks["watcher_health"] = {"ok": False, "status": "unmeasured", "detail": detail}
            failures.append("live.watcher_health: %s" % detail)
        elif (
            rc == 0
            and isinstance(payload, dict)
            and payload.get("healthy") is True
            and payload.get("last_poll_status") == "ok"
            and payload.get("last_inbox_status") == "ok"
        ):
            checks["watcher_health"] = {
                "ok": True,
                "status": "ok",
                "last_poll_status": payload.get("last_poll_status"),
                "last_inbox_status": payload.get("last_inbox_status"),
            }
        else:
            detail = "healthy=%s last_poll=%s last_inbox=%s rc=%s" % (
                payload.get("healthy") if isinstance(payload, dict) else None,
                payload.get("last_poll_status") if isinstance(payload, dict) else None,
                payload.get("last_inbox_status") if isinstance(payload, dict) else None,
                rc,
            )
            checks["watcher_health"] = {"ok": False, "status": "fail", "detail": detail}
            failures.append("live.watcher_health: %s" % detail)
    except Exception as exc:  # noqa: BLE001
        unmeasured = True
        checks["watcher_health"] = {"ok": False, "status": "unmeasured", "detail": str(exc)}
        failures.append("live.watcher_health: %s" % exc)

    # 2. Provider hook checks (read-only; offline Codex trust=False is informational).
    hook_results: Dict[str, Any] = {}
    hook_ok = True
    hook_unmeasured = False
    for provider, fname, env_key in (
        ("antigravity", "antigravity_owner_question_hook.py", "ORCH_AGY_HOOK_PY"),
        ("codex", "codex_owner_question_hook.py", "ORCH_CODEX_HOOK_PY"),
    ):
        try:
            path = _find_sibling(fname, env_key)
            rc, out, err = active_runner([sys.executable, path, "install", "--check", "--json"], timeout=LIVE_CMD_TIMEOUT_S)
            payload = _parse_json_output(out)
            if rc in (3, 124, 126, 127) or not isinstance(payload, dict):
                hook_ok = False
                hook_unmeasured = True
                hook_results[provider] = {"ok": False, "status": "unmeasured", "rc": rc, "detail": (err or out).strip()[:160]}
                failures.append("live.provider_hooks.%s: unmeasured rc=%s" % (provider, rc))
            else:
                exec_str = str(payload.get("execution") or "unobserved")
                ok = (rc == 0 and payload.get("ok") is True)
                row: Dict[str, Any] = {
                    "ok": ok,
                    "status": "ok" if ok else "fail",
                    "execution": exec_str,
                    "execution_detail": payload.get("execution_detail"),
                }
                if provider == "codex":
                    row["all_trusted"] = payload.get("all_trusted")
                    if payload.get("all_trusted") is False:
                        warnings.append("codex offline check reports all_trusted=false (informational)")
                hook_results[provider] = row
                if not ok:
                    hook_ok = False
                    failures.append("live.provider_hooks.%s: rc=%s ok=%s" % (provider, rc, payload.get("ok")))
        except Exception as exc:  # noqa: BLE001
            hook_ok = False
            hook_unmeasured = True
            hook_results[provider] = {"ok": False, "status": "unmeasured", "detail": str(exc)}
            failures.append("live.provider_hooks.%s: %s" % (provider, exc))
    if hook_unmeasured:
        unmeasured = True
    checks["provider_hooks"] = {
        "ok": hook_ok,
        "status": "ok" if hook_ok else ("unmeasured" if hook_unmeasured else "fail"),
        "providers": hook_results,
    }

    # 3. Cloud cell link reachability (read-only).
    if expected_cells:
        bin_path = t3_bin or _find_t3_bin()
        if not bin_path:
            unmeasured = True
            checks["cell_links"] = {"ok": False, "status": "unmeasured", "detail": "t3 binary not found"}
            failures.append("live.cell_links: t3 binary not found")
        else:
            rc, out, err = active_runner([bin_path, "environment", "list", "--json"], timeout=LIVE_CMD_TIMEOUT_S)
            payload = _parse_json_output(out)
            if rc in (3, 124, 126, 127) or not isinstance(payload, list):
                unmeasured = True
                detail = "t3 environment list rc=%s" % rc
                checks["cell_links"] = {"ok": False, "status": "unmeasured", "detail": detail}
                failures.append("live.cell_links: %s" % detail)
            else:
                by_label = {str(item.get("label") or ""): item for item in payload if isinstance(item, dict)}
                missing: List[str] = []
                unreachable: List[str] = []
                reachable: List[str] = []
                for cell in expected_cells:
                    row = by_label.get(cell)
                    if not row:
                        missing.append(cell)
                    elif str(row.get("status") or "").lower() != "reachable":
                        unreachable.append("%s(%s)" % (cell, row.get("status") or "unknown"))
                    else:
                        reachable.append(cell)
                ok = not missing and not unreachable
                checks["cell_links"] = {
                    "ok": ok,
                    "status": "ok" if ok else "fail",
                    "expected": expected_cells,
                    "reachable": reachable,
                    "missing": missing,
                    "unreachable": unreachable,
                }
                if not ok:
                    parts = []
                    if missing:
                        parts.append("unlinked=%s" % ",".join(missing))
                    if unreachable:
                        parts.append("unreachable=%s" % ",".join(unreachable))
                    failures.append("live.cell_links: %s" % " ".join(parts))
    else:
        checks["cell_links"] = {"ok": True, "status": "skipped", "detail": "no expected cells configured"}

    return {
        "ok": not failures and not unmeasured,
        "unmeasured": unmeasured,
        "checks": checks,
        "failures": failures,
        "warnings": warnings,
    }


def _parse_expected_cells(raw: str) -> List[str]:
    return [part.strip() for part in str(raw or "").split(",") if part.strip()]


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Daily owner-question synthetic E2E + live canary (#5170).")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--synthetic-only", action="store_true", help="Run isolated synthetic checks only.")
    mode.add_argument("--live-only", action="store_true", help="Run read-only live Mac checks only.")
    parser.add_argument("--json", action="store_true", help="Emit structured JSON output.")
    parser.add_argument(
        "--expected-cells",
        default=",".join(DEFAULT_EXPECTED_CELLS),
        help="Comma-separated expected linked cloud cell labels (empty string disables).",
    )
    parser.add_argument("--state-file", default=None, help="Override canary state JSON path.")
    parser.add_argument("--log-file", default=None, help="Override canary JSONL log path.")
    parser.add_argument("--no-state", action="store_true", help="Do not persist state or rolling log.")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = _build_parser().parse_args(argv)
    run_syn = not args.live_only
    run_live = not args.synthetic_only
    mode = "synthetic-only" if args.synthetic_only else ("live-only" if args.live_only else "full")

    syn_res = run_synthetic_suite() if run_syn else None
    live_res = run_live_suite(expected_cells=_parse_expected_cells(args.expected_cells)) if run_live else None

    failures: List[str] = []
    warnings: List[str] = []
    unmeasured = False
    if syn_res is not None:
        failures.extend(syn_res.get("failures") or [])
        unmeasured = unmeasured or bool(syn_res.get("unmeasured"))
    if live_res is not None:
        failures.extend(live_res.get("failures") or [])
        warnings.extend(live_res.get("warnings") or [])
        unmeasured = unmeasured or bool(live_res.get("unmeasured"))

    has_concrete_fail = any(
        not r.get("ok") and r.get("status") == "fail"
        for suite in (syn_res, live_res)
        if suite is not None
        for r in (suite.get("checks") or {}).values()
    )
    if not failures and not unmeasured:
        exit_code = EXIT_OK
        status = "ok"
    elif has_concrete_fail:
        exit_code = EXIT_FAILED
        status = "fail"
    else:
        exit_code = EXIT_UNMEASURED
        status = "unmeasured"

    payload: Dict[str, Any] = {
        "ok": exit_code == EXIT_OK,
        "status": status,
        "exit_code": exit_code,
        "timestamp": _now_iso(),
        "mode": mode,
        "synthetic": syn_res,
        "live": live_res,
        "failures": failures,
        "warnings": warnings,
    }

    if not args.no_state:
        state_file = args.state_file or _default_state_file()
        log_file = args.log_file or _default_log_file()
        _atomic_write_json_0600(state_file, payload)
        _append_rolling_log_0600(log_file, {
            "timestamp": payload["timestamp"],
            "mode": mode,
            "ok": payload["ok"],
            "status": status,
            "exit_code": exit_code,
            "failure_count": len(failures),
            "failures": failures[:10],
        })

    if args.json:
        print(json.dumps(payload, sort_keys=True))
    else:
        print("owner-question-canary: status=%s exit=%d mode=%s failures=%d" % (
            status, exit_code, mode, len(failures),
        ))
        for item in failures:
            print("  FAIL: %s" % item)
        for item in warnings:
            print("  WARN: %s" % item)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
