#!/usr/bin/env python3
"""Synthetic end-to-end acceptance tests for owner_question_watch.py (#4994).

Acceptance case (2), shared with #4983 / #4993 (zero real alerts/pins to Daniel,
no private repository names/URLs/VM ids, #4952 zero-peer-link preserved):

  1. A cloud question opens on `pi-cell-3` (`t3_thread_id="mcp:synthetic-lane-1"`,
     repo, issue_ref, pr_number) in the shared canonical receipt store.
  2. Repeated outbound-only Mac `poll` ticks yield ONE deduplicated self-contained
     Mac question entry (call count = 1, not N).
  3. Outbound `reply` routes via
     `cmux vm exec` to the cell's `t3 thread send mcp:synthetic-lane-1 <msg>`, records
     `reply_delivered_at` / `reply_delivery_target`; a second call is idempotent
     (`already_delivered`, zero duplicate `t3 thread send`).
  4. Two OPEN questions on the same `(origin_host, t3_thread_id)`: answering the
     first keeps BOTH Mac and origin pinned; answering the second (last open)
     clears/unpins cleanly.
  5. Offline/unreadable remote or failed `cmux vm exec` fails closed: zero bogus
     unpins, zero false `reply_delivered_at`, reply stays retryable.
  6. Pre-existing local rollout receipts remain protected (never wiped/duplicated).
  7. Zero inbound listeners or cell->Mac peer links required.
"""

from __future__ import annotations

import datetime
import hashlib
import importlib.util
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
WATCH_PY = REPO / "tools" / "fleet" / "owner_question_watch.py"
QT_PY = REPO / "mcp-servers" / "orchestrator" / "question_triage.py"


def _load_watch():
    spec = importlib.util.spec_from_file_location("owner_question_watch_under_test", WATCH_PY)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


watch = _load_watch()
qt = watch.load_question_triage(str(QT_PY))


@pytest.fixture(autouse=True)
def _isolate(monkeypatch, tmp_path):
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    monkeypatch.setenv("GIT_ALLOW_PROTOCOL", "file")
    for var in (
        "ORCH_QUESTION_RECEIPT_REMOTE", "ORCH_QUESTION_RECEIPT_DIR",
        "ORCH_QUESTION_RECEIPT_HOST", "ORCH_HOST_NAME",
        "OWNER_QUESTION_WATCH_T3_THREAD_ID", "OWNER_QUESTION_WATCH_T3_BIN",
        "OWNER_QUESTION_WATCH_CMUX", "OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD",
        "CMUX_BIN", "CAP_CMUX_BIN", "T3_BIN", "T3_MCP_URL", "T3_MCP_BEARER_TOKEN",
        "T3CODE_THREAD_ID", "T3_THREAD_ID", "TYPESAFE_API_KEY", "JEV_API_KEY",
        "ORCH_QUESTION_FALLBACK_URL",
    ):
        monkeypatch.delenv(var, raising=False)
    return home


def _bare_remote(tmp_path):
    remote = tmp_path / "owner-question-receipts.git"
    subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
    return remote


def _brief(title="Pick the rollout order"):
    return {
        "title": title,
        "gate_type": "decision",
        "context": "Two rollout orders are viable for the next release.",
        "options": [
            {"label": "Option 1: canary first",
             "description": "Roll out to one cell first",
             "analysis": "Bounds blast radius; slower rollout."},
            {"label": "Option 2: all cells first",
             "description": "Roll out everywhere at once",
             "analysis": "Fast rollout; wider blast radius."},
        ],
        "research_and_contradiction_check": (
            "No prior rollout decision applies; checked the recorded decisions and found none."
        ),
        "recommendation": "Option 1, because it bounds blast radius.",
        "why_human": "Choosing rollout risk is an owner policy call.",
    }


def _open_cloud_question(remote, tmp_path, *, rid="oq-synthetic-1", host="pi-cell-3",
                         thread="mcp:synthetic-lane-1", repo="org/app",
                         issue_ref="org/app#42", pr_number=77, title="Pick the rollout order",
                         state="OPEN"):
    store = qt.ReceiptStore(root=str(tmp_path / f"cache-{host}-{rid}"),
                            remote=str(remote), host=host)
    rec = store.create({
        "receipt_id": rid,
        "origin_host": host,
        "origin_thread_id": thread,
        "t3_thread_id": thread,
        "repo": repo,
        "issue_ref": issue_ref,
        "pr_number": pr_number,
        "lane_id": "lane-synthetic-1",
        "human_gate": True,
        "brief_submitted": True,
        "question": title,
        "context_summary": "Two rollout orders are viable for the next release.",
    })
    brief = _brief(title)
    rec.update({
        "human_gate": True,
        "brief_submitted": True,
        "gate_type": "decision",
        "brief": brief,
        "brief_text": qt.format_brief(brief, receipt_id=rid),
        "reminder_text": qt.reminder_text(brief, receipt_id=rid),
        "route": "TORTOISE_LIGHT",
        "required_workflow": "TORTOISE_LIGHT",
    })
    saved = store.save(rec)
    assert saved.get("persisted_remotely") is True, saved
    if state != "OPEN":
        tr = store.transition(rid, state, "test setup")
        assert tr.get("updated") is True, tr
    return store


class FakeNotifier:
    def __init__(self, mac_thread_id="mcp:mac-inbox"):
        self.mac_thread_id = mac_thread_id
        self.calls = 0
        self.surfaces = []
        self.pins = []
        self.unpins = []

    def surface(self, receipt, message, *, group_key="", mac_thread_id=""):
        self.calls += 1
        self.surfaces.append({
            "receipt_id": receipt.get("receipt_id"),
            "group_key": group_key,
            "message": message,
            "mac_thread_id": mac_thread_id or self.mac_thread_id,
        })
        return {
            "ok": True, "surfaced": True,
            "entry_id": "mac-entry-%s" % receipt.get("receipt_id"),
            "mac_thread_id": mac_thread_id or self.mac_thread_id,
            "native_action_required": None, "error": None,
        }

    def pin_group(self, group, entry):
        self.pins.append(group.get("group_key") or group.get("t3_thread_id") or "")
        return {"ok": True, "mac_thread_id": group.get("mac_thread_id") or self.mac_thread_id}

    def unpin_group(self, group, entry):
        self.unpins.append(entry.get("receipt_id"))
        return {"ok": True, "mac_thread_id": group.get("mac_thread_id") or self.mac_thread_id}


def _mac_watcher(remote, tmp_path, notifier, *, host="macbook", state_file=None,
                 cmux_bin=None, env=None):
    receipt_dir = tmp_path / "mac-cache"
    store = qt.ReceiptStore(root=str(receipt_dir), remote=str(remote), host=host)
    state_file = state_file or (tmp_path / "owner-question-watch.json")
    watcher = watch.OwnerQuestionWatcher(
        store=store, qt=qt, state_file=str(state_file), host=host,
        notifier=notifier, cmux_bin=cmux_bin, env=env or dict(os.environ))
    return watcher, store, Path(state_file)


def _make_stubs(tmp_path):
    bindir = tmp_path / "stub-bin"
    bindir.mkdir(exist_ok=True)
    t3_log = tmp_path / "t3-calls.jsonl"
    cmux_log = tmp_path / "cmux-calls.jsonl"
    t3 = bindir / "t3"
    t3.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, sys\n"
        "with open(os.environ['T3_LOG'], 'a', encoding='utf-8') as fh:\n"
        "    fh.write(json.dumps({'argv': sys.argv[1:]}) + '\\n')\n"
        "sys.exit(0)\n"
    )
    t3.chmod(0o755)
    cmux = bindir / "cmux"
    cmux.write_text(
        "#!/usr/bin/env bash\n"
        "printf '%s\\n' \"$*\" >> \"${CMUX_LOG:?}\"\n"
        "if [ \"${1:-}\" = \"vm\" ] && [ \"${2:-}\" = \"list\" ]; then\n"
        "  if [ \"${3:-}\" = \"--json\" ]; then\n"
        "    printf '{\"vms\":[{\"id\":\"vm-cell-3\",\"displayName\":\"pi-cell-3\",\"status\":\"running\"}]}\\n'\n"
        "  else\n"
        "    printf 'NAME\\tLABEL\\tSTATE\\nvm-cell-3\\tpi-cell-3\\trunning\\n'\n"
        "  fi\n"
        "  exit 0\n"
        "fi\n"
        "if [ \"${1:-}\" = \"vm\" ] && [ \"${2:-}\" = \"exec\" ]; then\n"
        "  if [ \"${CMUX_FAIL_EXEC:-0}\" = \"1\" ]; then exit 1; fi\n"
        "  if [ \"${CMUX_UNREACHABLE:-0}\" = \"1\" ]; then exit 255; fi\n"
        "  shift 4\n"
        "  exec \"$@\"\n"
        "fi\n"
        "exit 1\n"
    )
    cmux.chmod(0o755)
    return bindir, t3, cmux, t3_log, cmux_log


# ── 1/2/6: dedup + self-contained entry + local rollout protection ───────────────────────────

def test_poll_surfaces_foreign_open_once_self_contained_and_protects_local(tmp_path):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-synthetic-1")

    # Pre-existing local rollout receipt (origin_host == mac) and a pre-seeded state entry.
    local_store = qt.ReceiptStore(root=str(tmp_path / "mac-cache"), remote=str(remote), host="macbook")
    local_rec = local_store.create({
        "receipt_id": "oq-local-rollout-1",
        "origin_host": "macbook",
        "origin_thread_id": "mcp:local-1",
        "t3_thread_id": "mcp:local-1",
        "repo": "org/app",
        "issue_ref": "org/app#7",
        "human_gate": True,
        "brief_submitted": True,
        "brief_text": "local rollout question",
        "brief": {"title": "Local rollout question", "gate_type": "decision"},
    })
    assert local_rec.get("persisted_remotely") is True
    local_file = tmp_path / "mac-cache" / "oq-local-rollout-1.json"
    local_bytes_before = local_file.read_bytes()
    state_file = tmp_path / "owner-question-watch.json"
    state_file.write_text(json.dumps({
        "version": 1,
        "entries": {"preexisting-unrelated": {"status": "kept", "note": "do not wipe"}},
        "groups": {"preexisting-group": {"mac_pinned": True}},
    }))

    notifier = FakeNotifier()
    watcher, _, _ = _mac_watcher(remote, tmp_path, notifier, state_file=str(state_file))

    results = [watcher.poll() for _ in range(3)]
    assert all(rc == 0 and out["ok"] is True for out, rc in results), results

    # Deduplicated: exactly ONE Mac question entry across repeated polls.
    assert notifier.calls == 1, notifier.surfaces
    surfaced_once = sum(1 for out, _ in results if out["surfaced"] == ["oq-synthetic-1"])
    assert surfaced_once == 1
    assert sum(1 for out, _ in results if out["deduped"] == ["oq-synthetic-1"]) == 2

    message = notifier.surfaces[0]["message"]
    for needle in (
        "**Decision needed** — Pick the rollout order",
        "Context", "Two rollout orders are viable for the next release.",
        "Evidence", "No prior rollout decision applies",
        "Option 1: canary first", "Bounds blast radius; slower rollout.",
        "Option 2: all cells first", "Fast rollout; wider blast radius.",
        "Recommendation", "Option 1, because it bounds blast radius.",
        "Why your call", "Choosing rollout risk is an owner policy call.",
        "Origin: pi-cell-3", "org/app", "org/app#42", "PR #77",
        "Ref: oq-synthetic-1",
        "Reply directly in this thread",
    ):
        assert needle in message, (needle, message)
    for forbidden in (
        "owner_question_watch.py",
        "reply --receipt-id",
        "cmux vm exec",
        "t3 thread send",
        "t3_thread_organize",
        "t3_thread_list",
        "html_preview",
        "html_render",
        "--message",
        "reply_delivered_at",
    ):
        assert forbidden not in message, (forbidden, message)

    state = json.loads(state_file.read_text())
    entry = state["entries"]["oq-synthetic-1"]
    assert entry["status"] == "active" and entry["surface_count"] == 1
    assert entry["origin_host"] == "pi-cell-3"
    assert entry["t3_thread_id"] == "mcp:synthetic-lane-1"
    assert entry["repo"] == "org/app" and entry["issue_ref"] == "org/app#42"
    assert entry["pr_number"] == 77
    group = state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group["mac_pinned"] is True and group["active_receipt_ids"] == ["oq-synthetic-1"]

    # Protected: pre-existing local rollout receipt was never surfaced, wiped, or duplicated.
    assert "oq-local-rollout-1" not in state["entries"]
    assert local_file.read_bytes() == local_bytes_before
    assert "oq-local-rollout-1" in results[0][0]["skipped_local"]
    # Unrelated pre-existing watcher state survives untouched.
    assert state["entries"]["preexisting-unrelated"] == {"status": "kept", "note": "do not wipe"}
    assert state["groups"]["preexisting-group"] == {"mac_pinned": True}


# ── 3/5: outbound positional idempotent reply + fail-closed failure ──────────────────────────

def test_reply_outbound_positional_idempotent_and_fail_closed(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-reply-1")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ["PATH"])
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))

    notifier = FakeNotifier()
    watcher, mac_store, state_file = _mac_watcher(remote, tmp_path, notifier, cmux_bin=str(cmux))
    out, rc = watcher.poll()
    assert rc == 0 and out["surfaced"] == ["oq-reply-1"]

    # No inbox CLI on this notifier. A direct reply can reconcile, but cannot
    # certify that the watcher can read ordinary replies.
    assert watcher.watch()[1] == watch.EXIT_FAILED
    out, rc = watcher.reply("oq-reply-1", "Option 1: canary first")
    assert rc == 0 and out["ok"] is True and out["delivered"] is True, out
    assert out["transitioned_to"] == "ANSWERED"
    assert watch.health_check(str(state_file))[1] == watch.EXIT_FAILED

    assert "vm exec vm-cell-3 -- sh -c " in cmux_log.read_text()
    t3_calls = [json.loads(l) for l in t3_log.read_text().splitlines() if l.strip()]
    sends = [c for c in t3_calls if c["argv"][:2] == ["thread", "send"]]
    assert sends == [{"argv": ["thread", "send", "mcp:synthetic-lane-1", "Option 1: canary first"]}]

    canon = mac_store.lookup("oq-reply-1")
    assert canon["found"] is True and canon["authoritative"] is True
    rec = canon["receipt"]
    assert rec["state"] == "ANSWERED"
    assert rec.get("reply_delivered_at")
    assert rec.get("reply_delivery_target") == "pi-cell-3:mcp:synthetic-lane-1"
    state = json.loads(state_file.read_text())
    assert state["entries"]["oq-reply-1"]["status"] == "cleared"
    assert state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]["mac_pinned"] is False

    # Second reply is idempotent: no duplicate `t3 thread send`, no state change.
    before_cmux = len(cmux_log.read_text().splitlines())
    before_t3 = len(t3_log.read_text().splitlines())
    out2, rc2 = watcher.reply("oq-reply-1", "Option 1: canary first")
    assert rc2 == 0 and out2["status"] == "already_delivered" and out2["already_delivered"] is True
    assert len(cmux_log.read_text().splitlines()) == before_cmux
    assert len(t3_log.read_text().splitlines()) == before_t3

    # Failed cmux exec: fails closed, no delivery marker, no transition, retryable.
    _open_cloud_question(remote, tmp_path, rid="oq-reply-fail", title="Second decision")
    out, rc = watcher.poll()
    assert rc == 0 and "oq-reply-fail" in out["surfaced"]
    monkeypatch.setenv("CMUX_FAIL_EXEC", "1")
    before_t3 = len(t3_log.read_text().splitlines())
    fail, frc = watcher.reply("oq-reply-fail", "retry me later")
    assert frc != 0 and fail["ok"] is False and fail["sent"] is False
    assert fail["status"] == "send-failed" and fail.get("retryable") is True
    # Stub cmux failed BEFORE exec -> t3 never invoked.
    assert len(t3_log.read_text().splitlines()) == before_t3
    rec_fail = mac_store.lookup("oq-reply-fail")["receipt"]
    assert rec_fail["state"] == "OPEN" and not rec_fail.get("reply_delivered_at")
    assert rec_fail.get("reply_delivery_target") in (None, "")

    # Retry succeeds once the transport recovers.
    monkeypatch.delenv("CMUX_FAIL_EXEC")
    ok, rc3 = watcher.reply("oq-reply-fail", "retry me later")
    assert rc3 == 0 and ok["delivered"] is True and ok["status"] == "delivered"
    rec_ok = mac_store.lookup("oq-reply-fail")["receipt"]
    assert rec_ok["state"] == "ANSWERED" and rec_ok.get("reply_delivered_at")
    assert rec_ok["reply_delivery_target"] == "pi-cell-3:mcp:synthetic-lane-1"


# ── 4: last-open guard on two questions sharing one origin thread ────────────────────────────

def test_last_open_guard_keeps_both_pinned_until_last_question_closes(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-pair-1", title="First paired decision")
    _open_cloud_question(remote, tmp_path, rid="oq-pair-2", title="Second paired decision")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ.get("PATH", ""))
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))
    hook_marker = tmp_path / "origin-unpin-hook-ran"
    monkeypatch.setenv("OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD",
                       json.dumps(["touch", str(hook_marker)]))
    env = dict(os.environ)
    notifier = FakeNotifier()
    watcher, mac_store, state_file = _mac_watcher(
        remote, tmp_path, notifier, cmux_bin=str(cmux), env=env)
    out, rc = watcher.poll()
    assert rc == 0 and sorted(out["surfaced"]) == ["oq-pair-1", "oq-pair-2"]
    assert notifier.calls == 2 and len(notifier.pins) == 1  # one pinned Mac group

    # Answer the first: BOTH Mac and origin stay pinned (shared last-open guard abstains).
    r1, rc1 = watcher.reply("oq-pair-1", "answer one")
    assert rc1 == 0 and r1["transitioned_to"] == "ANSWERED"
    assert notifier.unpins == []
    assert not hook_marker.exists(), "origin unpin hook must not run while another gate is open"
    state = json.loads(state_file.read_text())
    group = state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group["mac_pinned"] is True
    assert group["active_receipt_ids"] == ["oq-pair-2"]
    assert group["origin_unpin_status"] == "kept-pinned"
    assert state["entries"]["oq-pair-1"]["status"] == "cleared"
    assert state["entries"]["oq-pair-2"]["status"] == "active"

    # Origin side shared guard agrees: target 1 still has a non-terminal peer on the thread.
    origin_store = qt.ReceiptStore(root=str(tmp_path / "origin-verify-cache"),
                                   remote=str(remote), host="pi-cell-3")
    rec1 = origin_store.lookup("oq-pair-1")["receipt"]
    guard1 = origin_store.last_open_guard(rec1, thread_id="mcp:synthetic-lane-1")
    assert guard1["allowed"] is False and guard1["reason"] == "non-terminal-peer"
    assert guard1.get("remaining") == ["oq-pair-2"]

    # Answer the second (last open): Mac unpins and origin unpin is unblocked/attempted cleanly.
    r2, rc2 = watcher.reply("oq-pair-2", "answer two")
    assert rc2 == 0 and r2["transitioned_to"] == "ANSWERED"
    assert notifier.unpins == ["oq-pair-2"]
    assert hook_marker.exists(), "origin unpin hook should run on last-open close"
    state = json.loads(state_file.read_text())
    group = state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group["mac_pinned"] is False and group["active_receipt_ids"] == []
    assert group["origin_unpin_status"] == "unpinned"
    assert state["entries"]["oq-pair-2"]["status"] == "cleared"

    guard2 = origin_store.last_open_guard(rec1, thread_id="mcp:synthetic-lane-1")
    assert guard2["allowed"] is True and guard2["reason"] == "last-open-confirmed"


# ── 5: offline/unreadable remote abstains loudly and preserves state ─────────────────────────

def test_unmeasured_remote_abstains_preserving_state_with_no_alerts(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-offline-1")
    notifier = FakeNotifier()
    watcher, _, state_file = _mac_watcher(remote, tmp_path, notifier)
    out, rc = watcher.poll()
    assert rc == 0 and out["surfaced"] == ["oq-offline-1"]
    state_before = json.loads(state_file.read_text())
    calls_before = notifier.calls

    offline = tmp_path / "missing-remote.git"
    offline_watcher, offline_store, _ = _mac_watcher(
        offline, tmp_path, notifier, state_file=str(state_file))
    out, rc = offline_watcher.poll()
    assert rc == 3 and out["abstained"] is True and out["ok"] is False, out
    assert out["surfaced"] == [] and out["unpins"] == [] and out["cleared"] == []
    assert notifier.calls == calls_before  # no duplicate alert while unmeasured
    state_after = json.loads(state_file.read_text())
    assert state_after["entries"] == state_before["entries"]
    assert state_after["groups"] == state_before["groups"]
    assert state_after["last_poll"]["status"] == "abstained"

    # Reply against an unreadable store fails closed before any send.
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    offline_watcher.cmux_bin = str(cmux)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ.get("PATH", ""))
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))
    rep, rrc = offline_watcher.reply("oq-offline-1", "reply while offline")
    assert rrc == 3 and rep["abstained"] is True and rep["sent"] is False
    assert not cmux_log.exists() or cmux_log.read_text().strip() == ""


# ── 5: CLI end-to-end with synthetic t3/cmux stubs ────────────────────────────────────────────

def test_cli_poll_and_reply_with_synthetic_t3_cmux_stubs(tmp_path):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-cli-1")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    home = tmp_path / "cli-home"
    home.mkdir()
    state_file = tmp_path / "cli-watch-state.json"
    env = dict(os.environ)
    env.update({
        "PATH": str(bindir) + os.pathsep + env.get("PATH", ""),
        "HOME": str(home),
        "CELL_HOME": str(home),
        "ORCH_QUESTION_RECEIPT_REMOTE": str(remote),
        "ORCH_QUESTION_RECEIPT_DIR": str(tmp_path / "cli-mac-cache"),
        "ORCH_QUESTION_RECEIPT_HOST": "macbook",
        "OWNER_QUESTION_WATCH_T3_THREAD_ID": "mcp:mac-inbox",
        "T3_BIN": str(t3),
        "OWNER_QUESTION_WATCH_CMUX": str(cmux),
        "T3_LOG": str(t3_log),
        "CMUX_LOG": str(cmux_log),
        "GIT_ALLOW_PROTOCOL": "file",
    })
    base = [sys.executable, str(WATCH_PY), "--state-file", str(state_file),
            "--current-host", "macbook"]

    p1 = subprocess.run(base + ["poll", "--json"], env=env, capture_output=True, text=True)
    assert p1.returncode == 0, (p1.stdout, p1.stderr)
    out1 = json.loads(p1.stdout)
    assert out1["surfaced"] == ["oq-cli-1"]
    t3_calls_1 = [json.loads(l) for l in t3_log.read_text().splitlines() if l.strip()]
    assert len(t3_calls_1) == 1
    assert t3_calls_1[0]["argv"][:3] == ["thread", "send", "mcp:mac-inbox"]
    assert "Context" in t3_calls_1[0]["argv"][3]
    assert stat.S_IMODE(state_file.stat().st_mode) == 0o600

    # Repeated poll is deduplicated (still exactly one Mac T3 question entry).
    p2 = subprocess.run(base + ["poll", "--json"], env=env, capture_output=True, text=True)
    assert p2.returncode == 0
    assert json.loads(p2.stdout)["surfaced"] == []
    assert len(t3_log.read_text().splitlines()) == 1

    # Outbound positional reply via cmux vm exec -> t3 thread send <tid> <message>.
    r1 = subprocess.run(base + ["reply", "--receipt-id", "oq-cli-1",
                                "--message", "Option 1: canary first", "--json"],
                        env=env, capture_output=True, text=True)
    assert r1.returncode == 0, (r1.stdout, r1.stderr)
    r_out = json.loads(r1.stdout)
    assert r_out["delivered"] is True and r_out["status"] == "delivered"
    cmux_text = cmux_log.read_text()
    assert "vm exec vm-cell-3 -- sh -c " in cmux_text
    t3_after = [json.loads(l) for l in t3_log.read_text().splitlines() if l.strip()]
    assert len(t3_after) == 2
    assert t3_after[-1]["argv"] == ["thread", "send", "mcp:synthetic-lane-1", "Option 1: canary first"]

    # Second reply is idempotent (no duplicate t3 send).
    r2 = subprocess.run(base + ["reply", "--receipt-id", "oq-cli-1",
                                "--message", "Option 1: canary first", "--json"],
                        env=env, capture_output=True, text=True)
    assert r2.returncode == 0
    assert json.loads(r2.stdout)["status"] == "already_delivered"
    assert len(t3_log.read_text().splitlines()) == 2

    # Canonical store shows delivered marker + terminal state.
    reader = qt.ReceiptStore(root=str(tmp_path / "reader-cache"), remote=str(remote), host="macbook")
    canon = reader.lookup("oq-cli-1")["receipt"]
    assert canon["state"] == "ANSWERED"
    assert canon["reply_delivered_at"]
    assert canon["reply_delivery_target"] == "pi-cell-3:mcp:synthetic-lane-1"


# ── config: non-executing keys.env fallback ───────────────────────────────────────────────────

def test_resolve_remote_reads_keys_env_without_executing(tmp_path, monkeypatch):
    home = tmp_path / "home2"
    (home / ".pi" / "agent").mkdir(parents=True)
    pwned = tmp_path / "pwned"
    (home / ".pi" / "agent" / "keys.env").write_text(
        "# comment\n"
        "export ORCH_QUESTION_RECEIPT_REMOTE=\"%s\"\n"
        "EVIL=$(touch %s)\n" % (tmp_path / "shared.git", pwned)
    )
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    monkeypatch.delenv("ORCH_QUESTION_RECEIPT_REMOTE", raising=False)
    got = watch.resolve_remote(None)
    assert got == str(tmp_path / "shared.git")
    assert not pwned.exists(), "keys.env must never be executed/sourced"
    # Explicit --state-file disables the keys.env fallback; explicit env wins.
    assert watch.resolve_remote(None, state_file=str(tmp_path / "custom.json")) == ""
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", "/explicit/remote.git")
    assert watch.resolve_remote(None) == "/explicit/remote.git"


# ── 7: zero inbound listeners / zero cell->Mac peer links ─────────────────────────────────────

def test_zero_inbound_listeners_or_peer_links_required(tmp_path):
    src = WATCH_PY.read_text()
    for forbidden in ("socket.bind", "socketserver", "HTTPServer", "create_server",
                      "t3_environment_link", "t3_environment_links", "shell=True"):
        assert forbidden not in src, forbidden

    # A local-only watcher (no shared remote) refuses rather than inventing a peer link.
    notifier = FakeNotifier()
    watcher, _, _ = _mac_watcher("", tmp_path, notifier)
    out, rc = watcher.poll()
    assert rc == 3 and out["abstained"] is True and out["reason"] == "no-shared-remote"
    assert notifier.calls == 0


def test_missing_t3_binary_retries_and_never_claims_surfaced(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-not3-1")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    bad_env = dict(os.environ)
    bad_env["T3_BIN"] = str(tmp_path / "absent-t3")
    bad_env["OWNER_QUESTION_WATCH_T3_THREAD_ID"] = "mcp:mac-inbox"
    mac_store = qt.ReceiptStore(root=str(tmp_path / "mac-cache"),
                                remote=str(remote), host="macbook")
    state_file = tmp_path / "not3-state.json"
    notifier = watch.MacT3Notifier(env=bad_env, qt_module=qt)
    watcher = watch.OwnerQuestionWatcher(
        store=mac_store, qt=qt, state_file=str(state_file), host="macbook",
        notifier=notifier, cmux_bin=str(cmux), env=bad_env)
    out, rc = watcher.poll()
    assert rc == 0 and out["surfaced"] == []
    assert out["native_action_required"] == []
    state = json.loads(state_file.read_text())
    entry = state["entries"]["oq-not3-1"]
    assert entry["status"] == "surface_error" and entry["surface_count"] == 0
    assert "t3 CLI binary not found" in entry["surface_error"]
    group = state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group["mac_pinned"] is False and group.get("pin_skip_reason") == "no-surfaced-entry"
    assert not group.get("pin_native_action_required")
    assert not t3_log.exists() or t3_log.read_text().strip() == ""

    # Once the binary is present, the next poll retries and surfaces it exactly once.
    env = dict(os.environ)
    env["PATH"] = str(bindir) + os.pathsep + os.environ.get("PATH", "")
    env["T3_BIN"] = str(t3)
    env["T3_LOG"] = str(t3_log)
    env["OWNER_QUESTION_WATCH_T3_THREAD_ID"] = "mcp:mac-inbox"
    monkeypatch.setenv("PATH", env["PATH"])
    monkeypatch.setenv("T3_LOG", str(t3_log))
    notifier.env = env
    notifier.t3_bin = notifier._find_t3(None)
    watcher.env = env
    out2, rc2 = watcher.poll()
    assert rc2 == 0 and out2["surfaced"] == ["oq-not3-1"]
    state2 = json.loads(state_file.read_text())
    assert state2["entries"]["oq-not3-1"]["status"] == "active"
    assert state2["entries"]["oq-not3-1"]["surface_count"] == 1
    assert len(t3_log.read_text().splitlines()) == 1


def test_pin_and_unpin_state_never_lies_on_failure(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-pin-fail-1")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ.get("PATH", ""))
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))
    env = dict(os.environ)

    class FailPinNotifier(FakeNotifier):
        def __init__(self):
            super().__init__()
            self.unpin_ok = False

        def pin_group(self, group, entry):
            super().pin_group(group, entry)
            return {"ok": False, "error": "no MCP write"}

        def unpin_group(self, group, entry):
            super().unpin_group(group, entry)
            return {"ok": False, "error": "no MCP write"}

    notifier = FailPinNotifier()
    watcher, mac_store, state_file = _mac_watcher(remote, tmp_path, notifier,
                                                  cmux_bin=str(cmux), env=env)
    out, rc = watcher.poll()
    assert rc == 0 and out["surfaced"] == ["oq-pin-fail-1"]
    state = json.loads(state_file.read_text())
    group = state["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group["mac_pinned"] is False
    assert group["pin_error"] == "no MCP write"

    # Clearing a group that was never pinned must not flip mac_pinned to True or call unpin.
    rep, rrc = watcher.reply("oq-pin-fail-1", "answer")
    assert rrc == 0 and rep["delivered"] is True
    state2 = json.loads(state_file.read_text())
    group2 = state2["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert group2["mac_pinned"] is False
    assert notifier.unpins == []

    # Pinned group whose unpin fails stays honestly pinned and retries on the next poll.
    _open_cloud_question(remote, tmp_path, rid="oq-pin-fail-2")

    class PinOkUnpinFail(FakeNotifier):
        def __init__(self):
            super().__init__()
            self.unpin_ok = False

        def unpin_group(self, group, entry):
            self.unpins.append(entry.get("receipt_id"))
            if self.unpin_ok:
                return {"ok": True, "mac_thread_id": self.mac_thread_id}
            return {"ok": False, "error": "transient write error"}

    n2 = PinOkUnpinFail()
    w2, _, _ = _mac_watcher(remote, tmp_path, n2, state_file=str(tmp_path / "s2.json"),
                            cmux_bin=str(cmux), env=env)
    o2, rc2 = w2.poll()
    assert rc2 == 0 and o2["surfaced"] == ["oq-pin-fail-2"]
    st = json.loads((tmp_path / "s2.json").read_text())
    assert st["groups"]["pi-cell-3|mcp:synthetic-lane-1"]["mac_pinned"] is True
    rep2, rr2 = w2.reply("oq-pin-fail-2", "answer")
    assert rr2 == 0
    st2 = json.loads((tmp_path / "s2.json").read_text())
    g2 = st2["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert g2["mac_pinned"] is True and g2["unpin_ok"] is False
    n2.unpin_ok = True
    o3, _ = w2.poll()
    assert o3["ok"] is True
    st3 = json.loads((tmp_path / "s2.json").read_text())
    g3 = st3["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert g3["mac_pinned"] is False and g3["unpin_ok"] is True

    # A native-action unpin failure is retried on a later poll and clears once the write works.
    _open_cloud_question(remote, tmp_path, rid="oq-native-unpin-1")

    class NativeUnpinThenOk(FakeNotifier):
        def __init__(self):
            super().__init__()
            self.mcp_ready = False

        def unpin_group(self, group, entry):
            self.unpins.append(entry.get("receipt_id"))
            if self.mcp_ready:
                return {"ok": True, "mac_thread_id": self.mac_thread_id}
            return {"ok": False, "error": "T3_NATIVE_ORGANIZER_REQUIRED",
                    "native_action_required": {"tool": "t3_thread_organize",
                                               "reason": "no local T3 MCP write connection"}}

    n3 = NativeUnpinThenOk()
    w3, _, _ = _mac_watcher(remote, tmp_path, n3, state_file=str(tmp_path / "s3.json"),
                            cmux_bin=str(cmux), env=env)
    w3.poll()
    r3, _ = w3.reply("oq-native-unpin-1", "answer native")
    assert r3["delivered"] is True
    sn = json.loads((tmp_path / "s3.json").read_text())
    gn = sn["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert gn["mac_pinned"] is True and gn["unpin_ok"] is False
    assert gn.get("unpin_native_action_required")
    n3.mcp_ready = True
    o3, _ = w3.poll()
    assert o3["ok"] is True
    sn3 = json.loads((tmp_path / "s3.json").read_text())
    gn3 = sn3["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert gn3["mac_pinned"] is False and gn3["unpin_ok"] is True
    assert not gn3.get("unpin_native_action_required")


def test_mid_reconcile_lookup_failure_abstains_before_side_effects(tmp_path):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-order-old")
    notifier = FakeNotifier()
    watcher, mac_store, state_file = _mac_watcher(remote, tmp_path, notifier)
    out, rc = watcher.poll()
    assert rc == 0 and out["surfaced"] == ["oq-order-old"]

    origin_store = qt.ReceiptStore(root=str(tmp_path / "origin-old"),
                                   remote=str(remote), host="pi-cell-3")
    assert origin_store.transition("oq-order-old", "ANSWERED")["updated"] is True
    _open_cloud_question(remote, tmp_path, rid="oq-order-new", title="New question")

    orig_lookup = mac_store.lookup

    def flaky_lookup(rid, *a, **kw):
        if rid == "oq-order-old":
            return {"found": None, "lookup_status": "unmeasured",
                    "authoritative": False, "error": "simulated transient read"}
        return orig_lookup(rid, *a, **kw)

    mac_store.lookup = flaky_lookup
    out2, rc2 = watcher.poll()
    assert rc2 == 3 and out2["abstained"] is True
    # The abstain happened before any surface/pin side effect for the new receipt.
    assert notifier.calls == 1
    st = json.loads(state_file.read_text())
    assert "oq-order-new" not in st["entries"]
    assert st["entries"]["oq-order-old"]["status"] == "active"

    mac_store.lookup = orig_lookup
    out3, rc3 = watcher.poll()
    assert rc3 == 0 and out3["surfaced"] == ["oq-order-new"]
    assert out3["cleared"] == ["oq-order-old"] and notifier.calls == 2
    out4, rc4 = watcher.poll()
    assert rc4 == 0 and out4["surfaced"] == [] and notifier.calls == 2


def test_two_same_group_closures_call_unpin_once_per_reconcile(tmp_path):
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-close-1", title="First")
    _open_cloud_question(remote, tmp_path, rid="oq-close-2", title="Second")

    class FailUnpinOnce(FakeNotifier):
        def __init__(self):
            super().__init__()
            self.fail = True

        def unpin_group(self, group, entry):
            self.unpins.append(entry.get("receipt_id"))
            if self.fail:
                return {"ok": False, "error": "transient write error"}
            return {"ok": True, "mac_thread_id": self.mac_thread_id}

    notifier = FailUnpinOnce()
    watcher, mac_store, state_file = _mac_watcher(remote, tmp_path, notifier)
    out, rc = watcher.poll()
    assert rc == 0 and len(out["surfaced"]) == 2
    origin_store = qt.ReceiptStore(root=str(tmp_path / "origin-close"),
                                   remote=str(remote), host="pi-cell-3")
    assert origin_store.transition("oq-close-1", "ANSWERED")["updated"] is True
    assert origin_store.transition("oq-close-2", "ANSWERED")["updated"] is True
    out2, rc2 = watcher.poll()
    assert rc2 == 0 and sorted(out2["cleared"]) == ["oq-close-1", "oq-close-2"]
    assert len(notifier.unpins) == 1, notifier.unpins
    g = json.loads(state_file.read_text())["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert g["mac_pinned"] is True and g["unpin_ok"] is False

    notifier.fail = False
    out3, rc3 = watcher.poll()
    assert rc3 == 0 and len(notifier.unpins) == 2
    g3 = json.loads(state_file.read_text())["groups"]["pi-cell-3|mcp:synthetic-lane-1"]
    assert g3["mac_pinned"] is False and g3["unpin_ok"] is True


def test_real_cmux_table_shape_ambiguity_and_generic_hostname_fail_closed(tmp_path, monkeypatch):
    # Real `cmux vm list` table: NAME (addressable) first, LABEL later, status words excluded.
    table = ("  NAME\tLABEL\tSTATE\tLINK\tPEERS\n"
             "  vm-cell-3\tpi-cell-3\trunning\treachable\tlinked\n"
             "* vm-cell-4\tpi-cell-4\trunning\t(this machine)\n")
    notifier = FakeNotifier()

    def runner_ok(argv, timeout=30):
        if argv[1:3] == ["vm", "list"] and "--json" not in argv:
            return 0, table, ""
        if argv[1:3] == ["vm", "list"] and "--json" in argv:
            return 0, json.dumps({"vms": [
                {"id": "vm-cell-3", "displayName": "pi-cell-3", "status": "running"}]}), ""
        return 1, "", "nope"

    res = watch.resolve_vm_id("cmux", "pi-cell-3", runner=runner_ok)
    assert res["ok"] is True and res["vm_id"] == "vm-cell-3" and res["source"] == "table"
    res_id = watch.resolve_vm_id("cmux", "vm-cell-3", runner=runner_ok)
    assert res_id["ok"] is True and res_id["vm_id"] == "vm-cell-3"
    res_json = watch.resolve_vm_id("cmux", "pi-cell-3", env={"OWNER_QUESTION_WATCH_HOST_MAP": ""},
                                   runner=lambda a, timeout=30: ((0, json.dumps(
                                       {"vms": [{"id": "vm-cell-3", "displayName": "pi-cell-3"}]}), "")
                                       if a[-1] == "--json" else (1, "", "no table")))
    assert res_json["ok"] is True and res_json["vm_id"] == "vm-cell-3"

    # Ambiguous label matches two boxes -> refuse, never guess.
    amb_table = ("NAME\tLABEL\tSTATE\n"
                 "vm-a\tshared-label\trunning\n"
                 "vm-b\tshared-label\trunning\n")
    amb = watch.resolve_vm_id("cmux", "shared-label",
                              runner=lambda a, timeout=30: (0, amb_table, ""))
    assert amb["ok"] is False and amb["status"] == "ambiguous-host"

    # Generic shared hostname (real legacy cell hostname shape) fails closed; explicit map resolves.
    generic = watch.resolve_vm_id("cmux", "cmux", runner=runner_ok)
    assert generic["ok"] is False and generic["status"] == "host-unaddressable"
    mapped = watch.resolve_vm_id("cmux", "cmux", runner=runner_ok,
                                 env={"OWNER_QUESTION_WATCH_HOST_MAP":
                                      json.dumps({"cmux": "pi-cell-3"})})
    assert mapped["ok"] is True and mapped["vm_id"] == "vm-cell-3" and mapped["mapped"] is True

    # End-to-end reply with a generic origin_host: fail closed unmapped, deliver when mapped.
    remote = _bare_remote(tmp_path)
    _open_cloud_question(remote, tmp_path, rid="oq-generic-1", host="cmux")
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ.get("PATH", ""))
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))
    w, _, _ = _mac_watcher(remote, tmp_path, notifier, cmux_bin=str(cmux),
                           env=dict(os.environ))
    out, rc = w.poll()
    assert rc == 0 and out["surfaced"] == ["oq-generic-1"]
    bad, brc = w.reply("oq-generic-1", "answer via map")
    assert brc == 3 and bad["ok"] is False and bad["status"] == "host-unaddressable"
    assert not cmux_log.exists() or "vm exec" not in cmux_log.read_text()
    still_open = w.store.lookup("oq-generic-1")["receipt"]
    assert still_open["state"] == "OPEN" and not still_open.get("reply_delivered_at")

    env_map = dict(os.environ)
    env_map["OWNER_QUESTION_WATCH_HOST_MAP"] = json.dumps({"cmux": "pi-cell-3"})
    w2, _, _ = _mac_watcher(remote, tmp_path, notifier, cmux_bin=str(cmux), env=env_map)
    ok, orc = w2.reply("oq-generic-1", "answer via map")
    assert orc == 0 and ok["delivered"] is True, ok
    assert "vm exec vm-cell-3 -- sh -c " in cmux_log.read_text()
    assert json.loads(t3_log.read_text())["argv"] == [
        "thread", "send", "mcp:synthetic-lane-1", "answer via map"]


def _routing_gate():
    return dict(receipt_id="oq-stage-5055", state="OPEN", human_gate=True,
                gate_type="criteria_check", question="Check the rollout?",
                context_summary="Compare release timing.", t3_thread_id="mcp:synthetic")


def _mixed_criteria():
    brief = _brief()
    brief.update(gate_type="criteria_check", criteria="Limit rollout risk.",
                 validation_plan="Check failures on the first cell.",
                 research_and_contradiction_check="No prior rollout decision applies. "
                 "The rollout test found 3 failures across 10 cells.",
                 recommendation="A because it limits the impact of failures.")
    for option, label in zip(brief["options"], ("A", "B")):
        option["label"] = label
    return brief


def test_5055_submission_evidence_and_legacy_controls():
    record = _routing_gate()
    for module in (None, qt):
        for tid in ("", "mcp:synthetic"):
            routing = dict(record, t3_thread_id=tid)
            assert not watch._submitted_open(routing, module)
            assert not qt._is_submitted_human_gate_receipt(routing)
        for payload in ({"brief": _brief()}, {"brief_text": "Legacy full brief"}):
            legacy = dict(record, **payload)
            assert watch._submitted_open(legacy, module)
            assert not watch._submitted_open(dict(legacy, brief_submitted=False), module)
            assert not watch._submitted_open(dict(legacy, state="ANSWERED"), module)
            assert not watch._submitted_open(dict(legacy, human_gate=False), module)
        assert not watch._submitted_open(dict(record, brief_text="  ", brief={}), module)


def test_5055_mixed_criteria_and_dangling_labels():
    brief = _mixed_criteria()
    text = qt.reminder_text(brief)
    assert "Reply 'Approve criteria' or say what to change." in text
    assert "Reply 'A'" not in text
    assert qt.lint_reminder(text, brief) == []
    for opt in brief["options"]:
        assert opt["description"] in text and opt["analysis"] in text
        stripped = text.replace(opt["analysis"], "")
        assert "reminder_dropped_options" in {f["code"] for f in qt.lint_reminder(stripped, brief)}
    lost = qt.reminder_text(dict(brief, options=[]))
    lost_codes = {f["code"] for f in qt.lint_reminder(lost, brief)}
    assert {"reminder_dropped_options", "undefined_option_reference"} <= lost_codes
    for choice in ("C", "Choose C first", "C is best"):
        dangling = dict(brief, recommendation=choice + " because it limits rollout risk.")
        assert "undefined_option_reference" in {f["code"] for f in qt.lint_brief(dangling)}
        assert "undefined_option_reference" in {f["code"] for f in qt.lint_reminder(
            qt.reminder_text(dangling), brief)}
    for pair, valid in (("1 over 2", True), ("3 over 2", False), ("1 over 3", False)):
        numbered = dict(brief, options=_brief()["options"],
                        recommendation=f"Choose {pair} because it limits rollout risk.")
        for failures in (qt.lint_brief(numbered), qt.lint_reminder(qt.reminder_text(numbered), numbered)):
            assert (not failures) if valid else "undefined_option_reference" in {f["code"] for f in failures}
    explicit = dict(brief, options=[], recommendation="Choose A over B because it limits risk.")
    assert "undefined_option_reference" in {f["code"] for f in qt.lint_brief(explicit)}
    assert "undefined_option_reference" in {f["code"] for f in qt.lint_reminder(
        qt.reminder_text(explicit), explicit)}
    strings = dict(brief, options=["A: Roll out to one cell first to reduce the risk of failure",
                                   "B: Roll out to all cells now to ship the change sooner"])
    assert not qt.lint_brief(strings)
    assert not qt.lint_reminder(qt.reminder_text(strings), strings)
    pure = dict(brief, options=[], recommendation="A phased rollout helps because it limits risk.")
    assert not qt.lint_brief(pure) and not qt.lint_reminder(qt.reminder_text(pure), pure)
    for label in ("A. Canary", "A) Canary", "Option A: Canary"):
        named = dict(brief, options=[dict(brief["options"][0], label=label), brief["options"][1]])
        assert not qt.lint_brief(named) and not qt.lint_reminder(qt.reminder_text(named), named)
    bad_opts = [dict(o, analysis="") for o in brief["options"]]
    assert "missing_option_implications" in {f["code"] for f in qt.lint_brief(dict(brief, options=bad_opts))}


@pytest.mark.parametrize("original,replacement", [("below 1%", "above 1%"),
                                                   ("Stop if ten requests fail.", ""),
                                                   ("below 10", "below 100"), ("reaches 5", "reaches 50")])
def test_5055_remind_preserves_complete_criteria(tmp_path, original, replacement):
    remote = _bare_remote(tmp_path)
    store = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    brief = dict(_mixed_criteria(), criteria="The rollout must keep the failure rate below 1%.",
                 validation_plan="Check failures on the first cell. Stop if ten requests fail.")
    if original in ("below 10", "reaches 5"):
        brief.update(criteria="Keep the number of failed requests below 10",
                     validation_plan="Repeat the rollout test and stop if the failure count reaches 5")
    rid = store.create(_routing_gate())["receipt_id"]
    submitted = qt.submit_brief(brief, receipt_id=rid, store=store, prototype_shown=True,
                                t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not submitted["refused"]
    text = qt.remind(receipt_id=rid, store=store)["reminder"]
    assert original in text
    rejected = qt.remind(receipt_id=rid, store=store, message=text.replace(original, replacement))
    assert rejected["refused"] and rejected["suggested"] == text
    assert "criteria_check_dropped_details" in {f["code"] for f in rejected["exact_failures"]}
    wrapped = text.replace("failure rate", "failure\nrate").replace("Stop if", "Stop  if")
    assert qt.remind(receipt_id=rid, store=store, message=wrapped)["validated"]


@pytest.mark.parametrize("bad", ["no_definition", "duplicate", "missing_label"])
def test_5055_criteria_need_unambiguous_definitions(bad):
    brief = _mixed_criteria()
    if bad == "no_definition":
        del brief["options"][0]["description"]
    elif bad == "duplicate":
        brief["options"][1]["label"] = "A"
    else:
        brief["recommendation"] = "Go with C because it limits rollout risk."
    assert qt.lint_brief(brief)
    assert qt.lint_reminder(qt.reminder_text(brief), brief)


@pytest.mark.parametrize("old_entry", ["none", "before", "after", "changed_type"])
def test_5055_same_id_delivery_and_upgrade(tmp_path, old_entry):
    remote = _bare_remote(tmp_path)
    origin = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    gate_type = "approval" if old_entry == "changed_type" else "criteria_check"
    routing = origin.create(dict(_routing_gate(), gate_type=gate_type, route="HUMAN_APPROVAL"))
    rid = routing["receipt_id"]
    notifier = FakeNotifier()
    watcher, mac, state_file = _mac_watcher(remote, tmp_path, notifier, cmux_bin="synthetic")
    watcher.runner = lambda *a, **kw: pytest.fail("unexpected outbound call")
    assert qt.list_open_receipts(store=mac)["exit_code"] == 10
    assert qt.open_human_gate_receipts(mac) == []
    assert qt.remind(receipt_id=rid, store=mac)["refused"]
    assert not qt.reconcile_native_surface(rid, thread_id=routing["t3_thread_id"], pinned=True,
                                           verified_by="synthetic", store=origin)["ok"]
    assert not watcher.reply(rid, "Approve criteria")[0]["sent"]
    assert not origin.lookup(rid)["receipt"].get("reply_delivered_at")
    assert watcher.poll()[0]["surfaced"] == []
    if old_entry != "none":
        # Pre-fix Mac message, with no stage marker and no approved brief.
        msg = ("**Decision needed** — Check the rollout?\nOrigin: pi-cell-3\nRef: " + rid
               + "\n\nCheck the rollout?\nContext: Compare release timing.\n"
               "Reply 'Approve criteria' or say what to change.\n\n(Receipt " + rid
               + ")\n\nReply directly in this thread to answer (include `Ref: " + rid
               + "` if more than one question is open).\n")
        if old_entry == "changed_type":
            msg = msg.replace("Reply 'Approve criteria' or say what to change.\n", "")
        state = watch.load_state(str(state_file))
        state["entries"][rid] = dict(receipt_id=rid, managed_by=watch.MANAGED_BY,
                                     scope="foreign", status="active", message=msg,
                                     issue_ref="org/app#92", pr_number=80,
                                     group_key=watch.group_key_for(routing))
        watch.save_state(str(state_file), state)
    if old_entry == "before":
        assert watcher.poll()[0]["surfaced"] == []
        assert watch.load_state(str(state_file))["entries"][rid]["status"] != "active"
    assert not notifier.surfaces and not notifier.pins
    brief = _mixed_criteria()
    submitted = qt.submit_brief(brief, receipt_id=rid, store=origin, prototype_shown=True,
                                t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not submitted["refused"] and submitted["receipt_id"] == rid, submitted
    rec = origin.lookup(rid)["receipt"]
    rec["reminder_text"] = qt.reminder_text(dict(brief, options=[]), receipt_id=rid)
    origin.save(rec)
    reminder = qt.remind(receipt_id=rid, store=mac)["reminder"]
    if old_entry == "none":
        vote = reminder.replace("Reply 'Approve criteria' or say what to change.", "Reply 'A' or 'B'.")
        rejected = qt.remind(receipt_id=rid, store=mac, message=vote)
        assert rejected["refused"] and rejected["suggested"] == reminder
        assert qt.remind(receipt_id=rid, store=mac, message=reminder)["validated"]
        wrong_ref = reminder.replace(f"(Receipt {rid})", "(Receipt oq-other)")
        assert qt.remind(receipt_id=rid, store=mac, message=wrong_ref)["refused"]
    if old_entry == "before":
        # A transient failure cannot turn an old reply into an answer to a peer.
        surface = notifier.surface
        notifier.surface = lambda *a, **kw: {"ok": False, "error": "transient"}
        assert watcher.poll()[0]["surfaced"] == []
        pending = watch.load_state(str(state_file))["entries"]
        peer = {"receipt_id": "oq-valid", "issue_ref": "org/app#92", "pr_number": 80}
        for text in ("Approve criteria", "#92 yes", "PR #80 yes", "oq-valid and oq-stage-5055 yes"):
            assert watch._match_reply_target(text, [peer], pending)[0] is None
        assert watch._match_reply_target("Ref: oq-valid yes", [peer], pending)[0] == peer
        assert not watcher.reply(rid, "Approve criteria")[0]["sent"]
        notifier.surface = surface
    assert watcher.poll()[0]["surfaced"] == [rid]
    for body in (notifier.surfaces[0]["message"], reminder):
        for key in ("criteria", "validation_plan", "recommendation", "why_human"):
            assert brief[key] in body
        for opt in brief["options"]:
            assert opt["analysis"] in body and opt["description"] in body
    assert len(notifier.pins) == 1
    # Valid old entries must stay deduplicated even when the origin metadata changes.
    state = watch.load_state(str(state_file))
    state["entries"][rid].pop("submitted", None)
    watch.save_state(str(state_file), state)
    rec = origin.lookup(rid)["receipt"]
    rec["issue_ref"] = "org/app#92"
    origin.save(rec)
    again, _, _ = _mac_watcher(remote, tmp_path, notifier)
    assert again.poll()[0]["deduped"] == [rid]
    assert len(notifier.surfaces) == 1
    assert origin.lookup(rid)["receipt"]["state"] == "OPEN"


def test_5055_routing_peer_protects_pin_without_becoming_a_reply_target(tmp_path):
    remote = _bare_remote(tmp_path)
    origin = _open_cloud_question(remote, tmp_path, rid="oq-valid", thread="mcp:synthetic")
    other = _open_cloud_question(remote, tmp_path, rid="oq-other", thread="mcp:other")
    notifier = FakeNotifier()
    watcher, _, _ = _mac_watcher(remote, tmp_path, notifier)
    assert watcher.poll()[0]["surfaced"] == ["oq-other", "oq-valid"]
    origin.create(_routing_gate())
    assert other.transition("oq-other", "ANSWERED")["updated"]
    assert origin.transition("oq-valid", "ANSWERED")["updated"]
    tick, rc = watcher.poll()
    assert rc == 0 and tick["kept_pinned"] and tick["active_foreign_open"] == []
    assert len(notifier.surfaces) == len(notifier.pins) == 2 and not notifier.unpins
    assert watcher.poll()[0]["surfaced"] == [] and not notifier.unpins
    assert origin.transition("oq-stage-5055", "WITHDRAWN")["updated"]
    assert watcher.poll()[0]["cleared"] == ["oq-valid"]
    assert notifier.unpins == ["oq-valid"]


def test_farm_layout_finds_farmed_sibling_question_triage(tmp_path, monkeypatch):
    # Farmed Mac layout: $DEST/scripts/fleet/owner_question_watch.py with the shared MCP module
    # farmed beside it at $DEST/scripts/question_triage.py (mcp_module_srcs).
    dest = tmp_path / "farm-dest"
    fleet_dir = dest / "scripts" / "fleet"
    fleet_dir.mkdir(parents=True)
    sibling = dest / "scripts" / "question_triage.py"
    sibling.write_bytes(QT_PY.read_bytes())
    other_home = tmp_path / "other-home"
    other_home.mkdir()
    monkeypatch.setenv("HOME", str(other_home))
    monkeypatch.setenv("CELL_HOME", str(other_home))
    monkeypatch.setattr(watch, "HERE", str(fleet_dir))
    monkeypatch.setattr(watch, "REPO_ROOT", str(dest))
    monkeypatch.delenv("ORCH_QUESTION_TRIAGE_PY", raising=False)
    stale = other_home / "mcp-servers" / "orchestrator" / "question_triage.py"
    stale.parent.mkdir(parents=True)
    stale.write_text("raise AssertionError('stale checkout')", encoding="utf-8")
    monkeypatch.setenv("AGENT_INFRA_PATH", str(other_home))
    found = watch._find_question_triage()
    assert os.path.realpath(found) == os.path.realpath(str(sibling))
    assert not watch.load_question_triage()._is_submitted_human_gate_receipt(_routing_gate())


# ── #5015: launchd activation, keys.env, flock, reply intake, shared-inbox guard, health ─────

def test_5015_resolve_watch_config_trust_and_empty_opt_out(tmp_path, monkeypatch):
    home = tmp_path / "cfg-home"
    agent_dir = home / ".pi" / "agent"
    agent_dir.mkdir(parents=True)
    keys = agent_dir / "keys.env"
    keys.write_text(
        "ORCH_QUESTION_RECEIPT_REMOTE=/from/keys.git\n"
        "export OWNER_QUESTION_WATCH_T3_THREAD_ID='mcp:inbox-from-keys'\n"
        "OWNER_QUESTION_WATCH_HOST_MAP='{\"cmux\":\"pi-cell-3\"}'\n"
        "OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD='[\"true\"]'\n"
        "readonly ORCH_QUESTION_RECEIPT_HOST=mac-from-keys\n"
    )
    keys.chmod(0o600)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("CELL_HOME", str(home))
    for k in watch._KEYS_ENV_CONFIG_KEYS:
        monkeypatch.delenv(k, raising=False)

    cfg = watch.resolve_watch_config()
    assert cfg["ORCH_QUESTION_RECEIPT_REMOTE"] == "/from/keys.git"
    assert cfg["OWNER_QUESTION_WATCH_T3_THREAD_ID"] == "mcp:inbox-from-keys"
    assert cfg["OWNER_QUESTION_WATCH_HOST_MAP"] == '{"cmux":"pi-cell-3"}'
    assert cfg["OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD"] == '["true"]'
    assert cfg["ORCH_QUESTION_RECEIPT_HOST"] == "mac-from-keys"

    # Explicit empty env var opts out instead of falling back to keys.env.
    monkeypatch.setenv("OWNER_QUESTION_WATCH_T3_THREAD_ID", "")
    assert watch.resolve_watch_config()["OWNER_QUESTION_WATCH_T3_THREAD_ID"] == ""
    monkeypatch.delenv("OWNER_QUESTION_WATCH_T3_THREAD_ID")

    # Non-default state file ignores keys.env.
    assert watch.resolve_watch_config(state_file=str(tmp_path / "other.json"))[
        "OWNER_QUESTION_WATCH_T3_THREAD_ID"] == ""

    # Group/world-writable keys.env is untrusted and ignored.
    keys.chmod(0o666)
    try:
        assert watch.resolve_watch_config()["ORCH_QUESTION_RECEIPT_REMOTE"] == ""
    finally:
        keys.chmod(0o600)


def test_5015_watch_ordinary_reply_intake_restart_dedupe_and_retry(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    state_file = tmp_path / "watch-e2e.json"
    log_file = tmp_path / "watch-e2e.log"
    bindir, t3, cmux, t3_log, cmux_log = _make_stubs(tmp_path)
    monkeypatch.setenv("PATH", str(bindir) + os.pathsep + os.environ["PATH"])
    monkeypatch.setenv("T3_LOG", str(t3_log))
    monkeypatch.setenv("CMUX_LOG", str(cmux_log))

    inbox_messages = [
        {"role": "user", "runId": "r-hist", "text": "historical chat before watcher activation"},
        {"role": "assistant", "runId": "r-hist", "text": "historical assistant reply"},
    ]
    sent_to_cell = []

    def runner(argv, timeout=30, input_text=None):
        if argv[:4] == [str(t3), "thread", "show", "mcp:mac-inbox"]:
            return 0, json.dumps({"thread": {"threadId": "mcp:mac-inbox",
                                              "itemCount": len(inbox_messages)},
                                  "messages": inbox_messages[-int(argv[-2]):], "error": None}), ""
        if argv[:4] == [str(t3), "thread", "send", "mcp:mac-inbox"]:
            inbox_messages.append({"role": "assistant", "runId": "r-watch", "text": argv[4]})
            return 0, "{}", ""
        if argv[:3] == [str(cmux), "vm", "list"]:
            return 0, "NAME\tLABEL\tSTATE\nvm-cell-3\tpi-cell-3\trunning\n", ""
        if argv[:3] == [str(cmux), "vm", "exec"]:
            if os.environ.get("CMUX_FAIL_EXEC") == "1":
                return 1, "", "cell temporarily unreachable"
            sent_to_cell.append(argv[-5:])
            return 0, "ok", ""
        return 1, "", "unexpected argv: %r" % (argv,)

    def make_watcher():
        env = dict(os.environ)
        env["OWNER_QUESTION_WATCH_T3_THREAD_ID"] = "mcp:mac-inbox"
        store = qt.ReceiptStore(root=str(tmp_path / "mac-cache"), remote=str(remote), host="macbook")
        notifier = watch.MacT3Notifier(env=env, runner=runner, t3_bin=str(t3),
                                       mac_thread_id="mcp:mac-inbox", qt_module=qt)
        return watch.OwnerQuestionWatcher(
            store=store, qt=qt, state_file=str(state_file), host="macbook",
            notifier=notifier, cmux_bin=str(cmux), runner=runner, env=env), store

    # First watch baselines historical chat (never replays it).
    w1, _ = make_watcher()
    out0, rc0 = w1.watch(log_file=str(log_file))
    assert rc0 == 0 and out0["inbox"]["initialized"] is True
    assert sent_to_cell == []
    assert stat.S_IMODE(log_file.stat().st_mode) == 0o600

    # Open a cloud question and also a withdrawn question (withdrawn must never be surfaced/replayed).
    _open_cloud_question(remote, tmp_path, rid="oq-e2e-1", issue_ref="org/app#42", pr_number=77)
    _open_cloud_question(remote, tmp_path, rid="oq-withdrawn-1", state="WITHDRAWN",
                         title="Already withdrawn")
    # Even an explicit reply typed before the accepted question appeared cannot answer it.
    inbox_messages.append({"role": "user", "runId": "r-early", "text": "Ref: oq-e2e-1 yes"})
    out1, rc1 = w1.watch(log_file=str(log_file))
    assert sent_to_cell == [] and out1["inbox"]["routed"] == []
    assert rc1 == 0 and out1["poll"]["surfaced"] == ["oq-e2e-1"]
    assert "oq-withdrawn-1" not in out1["poll"]["surfaced"]
    inbox_messages.append({"role": "user", "runId": "r-other", "text": "#999 approve"})
    # Agent-sent message and watcher's own post are ignored.
    inbox_messages.append({
        "role": "user", "runId": "r-agent",
        "text": "[T3 Code: the agent in T3 thread \"other\"] status update",
    })
    out_ig, rc_ig = w1.watch(log_file=str(log_file))
    assert rc_ig == 0 and out_ig["inbox"]["routed"] == [] and sent_to_cell == []

    # A premature post cannot donate an answer to the sole submitted peer,
    # even if it closes between the user reply and the next successful intake.
    origin = qt.ReceiptStore(root=str(tmp_path / "early"), remote=str(remote), host="pi-cell-3")
    routing = origin.create(_routing_gate())
    rid = routing["receipt_id"]
    state = watch.load_state(str(state_file))
    state["entries"][rid] = dict(receipt_id=rid, managed_by=watch.MANAGED_BY, scope="foreign",
                                 status="active", group_key=watch.group_key_for(routing))
    watch.save_state(str(state_file), state)
    for phase in ("pending", "withdrawn"):
        inbox_messages.append({"role": "user", "runId": phase, "text": "Approve criteria"})
        if phase == "withdrawn":
            assert origin.transition(rid, "WITHDRAWN")["updated"]
            assert rid in w1.poll()[0]["cleared"]
        result, rc = make_watcher()[0].watch()
        assert rc == 0 and not result["inbox"]["routed"] and not sent_to_cell
        assert origin.lookup("oq-e2e-1")["receipt"]["state"] == "OPEN"

    # A queued reference to the premature question must not follow its old
    # issue number to another gate when submission changes the metadata.
    other = origin.create(dict(_routing_gate(), receipt_id="oq-changed", issue_ref="org/app#42"))
    state = watch.load_state(str(state_file))
    state["entries"]["oq-changed"] = dict(receipt_id="oq-changed", managed_by=watch.MANAGED_BY,
                                           scope="foreign", status="active", issue_ref="org/app#42",
                                           group_key=watch.group_key_for(other))
    watch.save_state(str(state_file), state)
    assert w1.watch()[1] == 0
    inbox_messages.append({"role": "user", "runId": "old-issue", "text": "#42 yes"})
    origin.save(dict(other, brief_submitted=True, brief=_mixed_criteria(), issue_ref="org/app#43"))
    changed, rc = w1.watch()
    assert rc == 0 and changed["poll"]["surfaced"] == ["oq-changed"]
    assert not sent_to_cell and not changed["inbox"]["routed"]
    for open_id in ("oq-e2e-1", "oq-changed"):
        assert origin.lookup(open_id)["receipt"]["state"] == "OPEN"
    assert origin.transition("oq-changed", "WITHDRAWN")["updated"]
    assert w1.watch()[1] == 0

    # T3 includes system messages in the same window as ordinary replies.
    inbox_messages.append({"role": "system", "runId": "r-system", "text": "Ref: oq-e2e-1 yes"})
    assert w1.watch()[1] == 0
    assert watch.health_check(str(state_file))[1] == 0
    assert sent_to_cell == []

    # The cursor key excludes role. A malformed role must not consume a reply
    # that becomes readable on the next tick.
    inbox_messages.append({"role": "", "runId": "r-reply-1", "text": "Go with canary first"})
    before = watch.load_state(str(state_file))["inbox_cursor"]
    assert w1.watch()[1] == watch.EXIT_FAILED
    assert watch.health_check(str(state_file))[1] == watch.EXIT_FAILED
    assert watch.load_state(str(state_file))["inbox_cursor"] == before
    assert sent_to_cell == []

    # Ordinary user reply fails transiently -> NOT marked processed, retries on next tick.
    inbox_messages[-1]["role"] = "user"
    monkeypatch.setenv("CMUX_FAIL_EXEC", "1")
    w2, _ = make_watcher()
    out_fail, rc_fail = w2.watch(log_file=str(log_file))
    assert rc_fail != 0 and len(out_fail["inbox"]["retryable"]) == 1
    assert "cell temporarily unreachable" not in json.dumps(out_fail)
    assert "cell temporarily unreachable" not in log_file.read_text()
    assert watch.health_check(str(state_file))[1] == watch.EXIT_FAILED
    assert sent_to_cell == []

    # Restart watcher with transport restored -> reply delivered ONCE.
    monkeypatch.delenv("CMUX_FAIL_EXEC")
    w3, store3 = make_watcher()
    out_ok, rc_ok = w3.watch(log_file=str(log_file))
    assert rc_ok == 0 and len(out_ok["inbox"]["routed"]) == 1
    assert watch.health_check(str(state_file))[1] == watch.EXIT_OK
    assert out_ok["inbox"]["routed"][0]["receipt_id"] == "oq-e2e-1"
    assert sent_to_cell == [["t3", "thread", "send", "mcp:synthetic-lane-1", "Go with canary first"]]
    canon = store3.lookup("oq-e2e-1")["receipt"]
    assert canon["state"] == "ANSWERED" and canon.get("reply_delivered_at")

    # Restart watcher again -> deduped, zero duplicate sends.
    w4, _ = make_watcher()
    out_dup, rc_dup = w4.watch(log_file=str(log_file))
    assert rc_dup == 0 and out_dup["inbox"]["routed"] == []
    assert len(sent_to_cell) == 1

    # Explicit reference to a withdrawn receipt is ignored, never routed elsewhere.
    _open_cloud_question(remote, tmp_path, rid="oq-e2e-2", title="New unrelated open")
    w4.watch(log_file=str(log_file))
    inbox_messages.append({"role": "user", "runId": "r-wd", "text": "Ref: oq-withdrawn-1 cancel"})
    out_wd, rc_wd = w4.watch(log_file=str(log_file))
    assert rc_wd == 0 and out_wd["inbox"]["routed"] == []
    assert len(sent_to_cell) == 1


@pytest.mark.parametrize("retry_pair", [None, "current", "legacy"])
def test_5015_multi_question_disambiguation_and_shared_inbox_guard(tmp_path, retry_pair):
    remote = _bare_remote(tmp_path)
    state_file = tmp_path / "watch-multi.json"
    _open_cloud_question(remote, tmp_path, rid="oq-cell3-a", host="pi-cell-3",
                         thread="mcp:lane-a", issue_ref="org/app#101", pr_number=201,
                         title="Question A")
    _open_cloud_question(remote, tmp_path, rid="oq-cell4-b", host="pi-cell-4",
                         thread="mcp:lane-b", issue_ref="org/app#102", pr_number=202,
                         title="Question B")
    inbox_messages = []
    fail_first = [True] if retry_pair else []
    sent = []

    def runner(argv, timeout=30, input_text=None):
        if argv[1:4] == ["thread", "show", "mcp:shared-inbox"]:
            return 0, json.dumps({"thread": {"threadId": "mcp:shared-inbox",
                                              "itemCount": len(inbox_messages)},
                                  "messages": inbox_messages[-int(argv[-2]):], "error": None}), ""
        if argv[1:4] == ["thread", "send", "mcp:shared-inbox"]:
            inbox_messages.append({"role": "assistant", "runId": "r-bot", "text": argv[4]})
            return 0, "{}", ""
        if argv[1:3] == ["vm", "list"]:
            return 0, ("NAME\tLABEL\tSTATE\n"
                       "vm-cell-3\tpi-cell-3\trunning\n"
                       "vm-cell-4\tpi-cell-4\trunning\n"), ""
        if argv[1:3] == ["vm", "exec"]:
            if fail_first and fail_first.pop():
                return 1, "", "transient"
            sent.append((argv[3], *argv[-2:]))
            return 0, "ok", ""
        return 1, "", "unexpected"

    class TrackingNotifier(watch.MacT3Notifier):
        def __init__(self, *a, **kw):
            super().__init__(*a, **kw)
            self.pin_calls = []
            self.unpin_calls = []

        def pin_group(self, group, entry):
            self.pin_calls.append(group.get("mac_thread_id"))
            return {"ok": True, "mac_thread_id": self.mac_thread_id}

        def unpin_group(self, group, entry):
            self.unpin_calls.append(entry.get("receipt_id"))
            return {"ok": True, "mac_thread_id": self.mac_thread_id}

    env = dict(os.environ)
    env["OWNER_QUESTION_WATCH_T3_THREAD_ID"] = "mcp:shared-inbox"
    store = qt.ReceiptStore(root=str(tmp_path / "mac-cache"), remote=str(remote), host="macbook")
    notifier = TrackingNotifier(env=env, runner=runner, t3_bin="/usr/bin/true",
                                mac_thread_id="mcp:shared-inbox", qt_module=qt)
    watcher = watch.OwnerQuestionWatcher(
        store=store, qt=qt, state_file=str(state_file), host="macbook",
        notifier=notifier, cmux_bin="/usr/bin/true", runner=runner, env=env)

    # First tick initializes inbox cursor and surfaces both questions.
    out, rc = watcher.watch()
    assert rc == 0 and sorted(out["poll"]["surfaced"]) == ["oq-cell3-a", "oq-cell4-b"]

    if retry_pair:
        if retry_pair == "legacy":
            state = watch.load_state(str(state_file))
            state["entries"]["oq-cell3-a"].pop("submitted")
            watch.save_state(str(state_file), state)
        inbox_messages.extend({"role": "user", "runId": str(i), "text": text}
                              for i, text in enumerate(("#101 yes", "yes", "#101 again", "#102 yes")))
        assert watcher.watch()[0]["inbox"]["retryable"] and not sent
        retried, rc = watcher.watch()
        assert rc == 0 and sent == [("vm-cell-3", "mcp:lane-a", "#101 yes"),
                                    ("vm-cell-4", "mcp:lane-b", "#102 yes")]
        assert len(retried["inbox"]["ignored"]) == 2
        assert watcher.watch()[1] == 0 and len(sent) == 2
        return

    # Ambiguous plain reply -> never guesses, posts one disambiguation notice.
    inbox_messages.append({"role": "user", "runId": "r-amb", "text": "Approve option 1"})
    out_amb, rc_amb = watcher.watch()
    assert rc_amb == 0 and sent == [] and len(out_amb["inbox"]["disambiguated"]) == 1
    assert any("More than one decision is open" in m["text"] for m in inbox_messages)

    # Disambiguated reply targeting PR #201 routes ONLY to pi-cell-3; shared Mac inbox stays pinned!
    inbox_messages.append({"role": "user", "runId": "r-a", "text": "PR #201 approve"})
    out_a, rc_a = watcher.watch()
    assert rc_a == 0 and sent == [("vm-cell-3", "mcp:lane-a", "PR #201 approve")]
    assert notifier.unpin_calls == [], "shared Mac inbox must remain pinned while cell-4 is open"
    st_a = json.loads(state_file.read_text())
    assert st_a["groups"]["pi-cell-3|mcp:lane-a"]["mac_unpin_deferred"] == "shared-inbox-peer-open"

    # Answering the last remaining question on the shared inbox (by Ref) unpins cleanly.
    inbox_messages.append({"role": "user", "runId": "r-b", "text": "Ref: oq-cell4-b reject"})
    out_b, rc_b = watcher.watch()
    assert rc_b == 0 and sent[-1] == ("vm-cell-4", "mcp:lane-b", "Ref: oq-cell4-b reject")
    assert len(notifier.unpin_calls) >= 1
    st_b = json.loads(state_file.read_text())
    assert st_b["groups"]["pi-cell-4|mcp:lane-b"]["mac_pinned"] is False
    assert st_b["groups"]["pi-cell-3|mcp:lane-a"]["mac_pinned"] is False

    # Failed clarification must never turn an ambiguous reply into an answer
    # to the surviving question, even after the new post becomes visible.
    first = _open_cloud_question(remote, tmp_path, rid="oq-first")
    assert watcher.watch()[1] == 0
    second = _open_cloud_question(remote, tmp_path, rid="oq-second", thread="mcp:second")
    assert watcher.poll()[0]["surfaced"] == ["oq-second"]
    inbox_messages.append({"role": "user", "runId": "ambiguous", "text": "Yes"})
    surface = notifier.surface
    notifier.surface = lambda rec, *a, **kw: (
        {"ok": False} if rec["receipt_id"] == "disambiguate" else surface(rec, *a, **kw))
    before = list(sent)
    assert watcher.watch()[0]["inbox"]["retryable"][0]["reason"] == "disambiguation-send-failed"
    assert first.transition("oq-first", "WITHDRAWN")["updated"]
    notifier.surface = surface
    retried, rc = watcher.watch()
    assert rc == 0 and retried["inbox"]["ignored"][0]["reason"] == "reply-target-changed"
    assert sent == before
    assert second.lookup("oq-second")["receipt"]["state"] == "OPEN"


@pytest.fixture
def rolling_inbox(tmp_path):
    from types import SimpleNamespace
    import hashlib

    path = str(tmp_path / "state.json")
    box = SimpleNamespace(rows=[], calls=[], attempts=[], fail=False, rc=0, path=path)
    box.notifier = FakeNotifier("inbox")
    box.notifier.t3_bin = "fake"
    post = "synthetic watcher post"
    digest = hashlib.sha256((post + "\n").encode()).hexdigest()
    box.rows.append(dict(role="assistant", runId="baseline", text=post))
    watch.save_state(path, {"entries": {"oq-test": dict(
        receipt_id="oq-test", scope="foreign", status="active", managed_by=watch.MANAGED_BY,
        submitted=True, message_digest=digest)}})

    def read(argv, timeout):
        limit = int(argv[-2])
        box.calls.append((limit, timeout))
        result = {"messages": box.rows[-limit:]}
        items = getattr(box, "items", len(box.rows))
        if items is not None:
            result["thread"] = {"threadId": "inbox", "itemCount": items}
        return box.rc, json.dumps(result), "private-marker"

    def reply(rid, text, *, format_structured=False):
        box.attempts.append((rid, text))
        return ({"status": "failed"}, 1) if box.fail else ({"status": "delivered"}, 0)

    def tick():
        watcher = watch.OwnerQuestionWatcher(
            store=None, qt=None, state_file=path, host="test", env={}, runner=read,
            notifier=box.notifier)
        watcher.reply = reply
        return watcher.ingest_inbox_replies()

    def append(count=1, role="assistant"):
        for _ in range(count):
            n = str(len(box.rows))
            box.rows.append(dict(role=role, runId=n, text="synthetic-" + n))

    box.tick, box.append, box.reply = tick, append, reply
    box.cursor = lambda: watch.load_state(path)["inbox_cursor"]
    return box


@pytest.mark.parametrize("retry", [False, True])
def test_5066_recover_after_timeout_and_restart(rolling_inbox, retry):
    b = rolling_inbox
    b.rows.insert(0, dict(role="user", runId="old", text="historical"))
    assert b.tick()["initialized"]
    assert b.calls == [(50, 15)]
    b.append(role="user")
    if retry:
        b.fail = True
        assert b.tick()["retryable"]
        b.fail = False
    cursor = b.cursor()
    b.rc = 124
    for _ in range(3):
        out = b.tick()
        assert not out["ok"] and "private-marker" not in str(out)
        assert b.cursor() == cursor
    b.append(50)
    b.append(role="user")
    if not retry:
        b.rc = 0
        assert not b.tick()["ok"] and b.cursor() == cursor
        assert b.calls[-1] == (8, 15)
    b.rc = 124
    assert not b.tick()["ok"] and b.cursor() == cursor
    b.rc = 0
    out = b.tick()
    assert not out["ok"] and len(out["routed"]) == 1
    assert b.calls[-2:] == [(500, 15), (500, 15)]
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-2")] * (1 + retry) + [("oq-test", "synthetic-53")]
    assert not b.cursor()["retry_routes"]
    assert "synthetic-" not in Path(b.path).read_text()


@pytest.mark.parametrize("legacy", [False, True])
def test_5066_baseline_visibility(rolling_inbox, legacy):
    b = rolling_inbox
    b.append(7)
    b.tick()
    if legacy:
        state = watch.load_state(b.path)
        state["inbox_cursor"] = {k: state["inbox_cursor"][k] for k in
                                 ("thread_id", "initialized_at", "processed_keys")}
        watch.save_state(b.path, state)
    b.append(role="user")
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.calls[1] == (500 if legacy else 8, 15)
    assert b.attempts == [("oq-test", "synthetic-8")]


def test_5066_retry_blocks_later_reply(rolling_inbox):
    b = rolling_inbox
    b.tick()
    b.append(2, role="user")
    b.fail = True
    assert not b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-1")]
    b.fail = False
    assert b.tick()["ok"]
    assert b.attempts[1:] == [("oq-test", "synthetic-1"), ("oq-test", "synthetic-2")]


def _post_to_rolling_inbox(b, *, crash=False):
    class Poster(FakeNotifier):
        def surface(self, receipt, message, **kwargs):
            b.rows.append(dict(role="user", runId=str(len(b.rows)), text=message))
            if crash:
                raise RuntimeError("interrupted after send")
            return super().surface(receipt, message, **kwargs)

    publisher = watch.OwnerQuestionWatcher(
        store=None, qt=None, state_file=b.path, host="test", env={}, notifier=Poster("inbox"))
    rec = dict(receipt_id="oq-test", origin_host="cell", t3_thread_id="lane",
               human_gate=True, brief_submitted=True, brief_text="synthetic brief")
    publisher._resolve_foreign_open = lambda: ({"oq-test": rec}, None, [], [], set())
    assert publisher.poll()[1] == watch.EXIT_OK


@pytest.mark.parametrize("size", [500, 501, 620])
def test_5066_before_submitted_post_cannot_block_ordered_retry(rolling_inbox, size):
    b = rolling_inbox
    post = b.rows.pop()
    if size > 500:
        watch.save_state(b.path, {"entries": {}})
    b.append(size - 4)
    b.tick()
    b.append(role="user")
    if size > 500:
        _post_to_rolling_inbox(b)
    else:
        b.rows.append(post)
    b.append(2, role="user")
    b.fail = True
    if size == 500:
        assert not b.tick()["ok"] and not b.attempts
    assert not b.tick()["ok"]
    first = ("oq-test", f"synthetic-{size - 2}")
    second = ("oq-test", f"synthetic-{size - 1}")
    assert b.attempts == [first]
    b.fail = False
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [first, first, second]
    assert b.calls == [(50, 15), (8, 15)] + [(500, 15)] * (2 if size == 500 else 1) + [(8, 15)]


@pytest.mark.parametrize("following", [50, 498])
@pytest.mark.parametrize("prior_cursor", [False, True])
def test_5066_later_echo_cannot_hide_first_post(rolling_inbox, following, prior_cursor):
    b = rolling_inbox
    b.rows.clear()
    watch.save_state(b.path, {"entries": {}})
    if prior_cursor:
        b.append(10)
        b.tick()
    _post_to_rolling_inbox(b)
    post = b.rows[-1]
    b.append(following, role="system")
    if prior_cursor:
        # The initial read for this thread must not grant ordering proof for
        # a later baseline that no longer includes the original post.
        state = watch.load_state(b.path)
        del state["inbox_cursor"]
        watch.save_state(b.path, state)
    assert b.tick()["initialized"]
    b.append(role="user")
    b.rows.append(dict(post, runId="echo", role="assistant"))
    assert not b.tick()["ok"] and not b.attempts
    if following == 50:
        assert b.tick()["ok"] and b.tick()["ok"]
        assert b.attempts == [("oq-test", f"synthetic-{len(b.rows) - 2}")]
    else:
        assert b.tick()["retryable"][0]["reason"] == "inbox history gap"
        assert not b.attempts


@pytest.mark.parametrize("damage", ["missing", "invalid", "empty", "offset", "maps", "digest", "null"])
def test_5066_damaged_retry_cannot_consume_reply(rolling_inbox, damage):
    b = rolling_inbox
    b.tick()
    b.append(role="user")
    b.fail = True
    assert not b.tick()["ok"]
    state = watch.load_state(b.path)
    cursor = state["inbox_cursor"]
    key = next(iter(cursor["retry_routes"]))
    if damage == "missing":
        cursor["retry_routes"].clear()
    elif damage == "maps":
        del cursor["retry_routes"], cursor["retry_offsets"]
    elif damage in ("digest", "null"):
        cursor["retry_routes"][key]["oq-test"] = "invalid" if damage == "digest" else None
    elif damage == "offset":
        cursor["retry_offsets"][key] = -1.0
    else:
        cursor["retry_routes"][key] = None if damage == "invalid" else {}
    watch.save_state(b.path, state)
    b.fail = False
    b.append(role="user")
    assert not b.tick()["ok"] and b.cursor() == cursor
    assert b.attempts == [("oq-test", "synthetic-1")]


@pytest.mark.parametrize("damage", ["thread", "cursor", "mismatch"])
def test_5066_pending_recovery_cannot_be_rebaselined(rolling_inbox, damage):
    b = rolling_inbox
    b.tick()
    b.append(role="user")
    b.fail = True
    assert not b.tick()["ok"]
    state = watch.load_state(b.path)
    if damage == "thread":
        del state["inbox_cursor"]["thread_id"]
    elif damage == "cursor":
        del state["inbox_cursor"]
    else:
        state["inbox_cursor"]["thread_id"] = "other"
    watch.save_state(b.path, state)
    b.append(role="user")
    b.fail = False
    assert not b.tick()["ok"] and watch.load_state(b.path) == state
    assert b.attempts == [("oq-test", "synthetic-1")]


def test_5066_new_thread_baselines_its_own_history(rolling_inbox):
    b = rolling_inbox
    b.tick()
    state = watch.load_state(b.path)
    state["inbox_cursor"]["thread_id"] = "other"
    watch.save_state(b.path, state)
    b.append(role="user")
    assert b.tick()["initialized"] and not b.attempts


@pytest.mark.parametrize("repost", [True, False])
def test_5066_missing_or_hidden_original_stays_unresolved(rolling_inbox, repost):
    b = rolling_inbox
    if repost:
        b.rows.clear()
        watch.save_state(b.path, {"entries": {}})
        with pytest.raises(RuntimeError, match="interrupted after send"):
            _post_to_rolling_inbox(b, crash=True)
    else:
        b.rows[0]["text"] = "unrelated"
    b.append(497)
    b.tick()
    b.append(role="user")
    if repost:
        _post_to_rolling_inbox(b)
    b.append(role="user")
    assert not b.tick()["ok"]
    for _ in range(2):
        assert b.tick()["retryable"][0]["reason"] == "inbox history gap"
    assert not b.attempts


@pytest.mark.parametrize("field,value", [
    ("minimum_position", None), ("position", "invalid"), ("through", []), ("through", None),
    ("thread_id", ""), ("thread_id", []),
    ("visible_posts", [[]]), ("remaining", False), ("item_count", -1),
    ("inbox_clear_remaining", None),
    ("inbox_clear_remaining", "invalid"),
])
def test_5066_invalid_checkpoint_cannot_consume_reply(rolling_inbox, field, value):
    b = rolling_inbox
    b.tick()
    b.append(role="user")
    state = watch.load_state(b.path)
    cursor = state["inbox_cursor"]
    if field == "inbox_clear_remaining":
        state["entries"]["oq-test"].update(pending_inbox_clear=True, inbox_clear_remaining=value)
    elif field in ("minimum_position", "through") and value is None:
        del cursor[field]
    else:
        cursor[field] = value
    watch.save_state(b.path, state)
    result = b.tick()
    assert not result["ok"] and result["error"]
    assert b.cursor() == cursor and not b.attempts


def test_5066_full_window_without_item_count_requires_recovery(rolling_inbox):
    b = rolling_inbox
    b.items = None
    b.append(12)
    b.tick()
    b.append(role="user")
    assert not b.tick()["ok"] and not b.attempts
    assert b.tick()["ok"] and b.attempts == [("oq-test", "synthetic-13")]
    assert b.calls == [(50, 15), (8, 15), (500, 15)]


@pytest.mark.parametrize("gap", ["overflow", "ambiguous", "missing", "malformed"])
def test_5066_never_advance_over_unknown_history(rolling_inbox, gap):
    b = rolling_inbox
    b.tick()
    cursor = b.cursor()
    if gap == "overflow":
        b.append(500)
    elif gap == "ambiguous":
        b.rows.append(b.rows[0])
    elif gap == "missing":
        b.rows.clear()
    else:
        b.rows.append({"role": "user", "text": None})
    b.append(role="user")
    for _ in range(2):
        assert not b.tick()["ok"]
        assert b.cursor() == cursor and not b.attempts


def test_5066_empty_baseline_and_truncated_recovery(rolling_inbox):
    b = rolling_inbox
    post = b.rows.pop()
    assert b.tick()["baselined"] == 0
    b.append(role="user")
    b.rows.append(post)
    b.append(6)
    b.append(role="user")
    assert not b.tick()["ok"] and not b.attempts
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-8")]


def test_5066_no_history_replay_on_widening(rolling_inbox):
    b = rolling_inbox
    b.rows.insert(0, dict(role="user", runId="old", text="historical"))
    b.append(49)
    assert b.tick()["baselined"] == 50
    b.append(8)
    b.append(role="user")
    assert not b.tick()["ok"]
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-59")]


def test_5066_streaming_and_multiple_assistant_records(rolling_inbox):
    b = rolling_inbox
    b.append()
    b.tick()
    b.rows[-1]["text"] += " (complete)"
    b.append(role="user")
    assert not b.tick()["ok"]
    assert b.tick()["ok"]
    b.append()
    b.tick()
    b.rows.append(dict(b.rows[-1], text="other output in same run"))
    b.append(role="user")
    assert b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-2"), ("oq-test", "synthetic-5")]


def test_5066_missing_retry_cannot_be_replaced(rolling_inbox):
    b = rolling_inbox
    b.tick()
    b.append(role="user")
    b.fail = True
    assert b.tick()["retryable"]
    cursor = b.cursor()
    b.rows[-1]["runId"] = "different"
    b.fail = False
    assert not b.tick()["ok"] and b.cursor() == cursor and len(b.attempts) == 1


@pytest.mark.parametrize("run", [None, "same-run"])
@pytest.mark.parametrize("between", [6, 7])
def test_5066_repeated_boundary_beyond_short_window(rolling_inbox, run, between):
    b = rolling_inbox
    repeated = dict(role="system", text="status", runId=run)
    b.rows.append(repeated)
    b.tick()
    cursor = b.cursor()
    b.append(role="user")
    b.append(between)
    b.rows.append(repeated)
    assert not b.tick()["ok"] and b.cursor() == cursor
    assert not b.tick()["ok"] and b.cursor() == cursor
    assert not b.attempts


def test_5066_edited_duplicate_never_replays_history(rolling_inbox):
    b = rolling_inbox
    b.append()
    b.append(role="user")
    b.rows.append(dict(b.rows[1]))
    b.tick()
    b.rows[-1]["text"] += " (complete)"
    for _ in range(2):
        assert not b.tick()["ok"] and not b.attempts


def test_5066_echo_does_not_mask_user_retry(rolling_inbox):
    b = rolling_inbox
    b.tick()
    b.append(role="user")
    b.rows.append(dict(b.rows[-1], role="assistant"))
    b.fail = True
    assert b.tick()["retryable"]
    b.fail = False
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", "synthetic-1")] * 2


@pytest.mark.parametrize("following", [0, 1, 9])
def test_5066_completed_stream_establishes_visibility(rolling_inbox, following):
    b = rolling_inbox
    post = b.rows[0]["text"]
    b.rows[0]["text"] = post[:-1]
    b.append(following, role="system")
    b.tick()
    b.rows[0]["text"] = post
    b.append(role="user")
    b.tick()
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", f"synthetic-{following + 1}")]


@pytest.mark.parametrize("run", [None, "same-run"])
def test_5066_repeated_suffix_cannot_replace_a_truncated_boundary(rolling_inbox, run):
    b = rolling_inbox
    b.items = None
    suffix = [dict(role="system", runId=run, text=str(i)) for i in range(3)]
    b.rows.extend(suffix)
    b.tick()
    before = b.cursor()
    b.append(role="user")
    b.append(6)
    b.rows.extend(suffix)
    for _ in range(2):
        assert not b.tick()["ok"] and b.cursor() == before and not b.attempts


def test_5066_timeline_growth_can_displace_a_whole_window(rolling_inbox):
    b = rolling_inbox
    b.append(9)
    b.items = 100
    b.tick()
    b.append(role="user")
    b.items += 1
    assert b.tick()["ok"] and len(b.attempts) == 1
    cursor = b.cursor()
    suffix = b.rows[-3:]
    b.append(role="user")
    b.append(6)
    b.rows.extend(suffix)
    b.items += 10
    assert not b.tick()["ok"] and b.cursor() == cursor
    assert not b.tick()["ok"] and b.cursor() == cursor
    assert len(b.attempts) == 1


@pytest.mark.parametrize("offset", [0, 2])
def test_5066_edited_full_baseline_cannot_replay_an_older_suffix(rolling_inbox, offset):
    b = rolling_inbox
    b.append(42 - offset)
    suffix = [dict(role="system", runId=None, text=str(i)) for i in range(2)]
    suffix.append(dict(role="assistant", runId="same", text="partial"))
    b.rows.extend(suffix)
    b.append(role="user")
    b.append(offset)
    b.rows.extend(dict(m) for m in suffix)
    b.items = 50
    assert b.tick()["baselined"] == 50
    before = b.cursor()
    b.rows[-1]["text"] += " finished"
    for _ in range(2):
        assert not b.tick()["ok"] and not b.attempts and b.cursor() == before


def test_5066_saturated_legacy_boundary_cannot_replace_history(rolling_inbox):
    b = rolling_inbox
    status = dict(role="system", runId=None, text="status")
    b.rows.append(status)
    b.tick()
    state = watch.load_state(b.path)
    before = {k: state["inbox_cursor"][k] for k in
              ("thread_id", "initialized_at", "processed_keys", "visible_posts")}
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    b.append(role="user")
    b.append(498)
    b.rows.append(status)
    b.items = 502
    assert not b.tick()["ok"] and not b.attempts and b.cursor() == before


@pytest.mark.parametrize("run", [None, "same-run"])
def test_5066_edited_boundary_and_later_copy(rolling_inbox, run):
    b = rolling_inbox
    b.append(4)
    suffix = [dict(role="system", runId=None, text=str(i)) for i in range(2)]
    suffix.append(dict(role="assistant", runId=run, text="partial"))
    b.rows.extend(dict(m) for m in suffix)
    b.tick()
    b.rows[-1]["text"] += " finished"
    b.append(role="user")
    b.rows.extend(suffix)
    assert not b.tick()["ok"] and not b.attempts
    out = b.tick()
    assert not out["ok"] or b.attempts == [("oq-test", "synthetic-8")]


def test_5066_prior_copy_outside_edited_baseline(rolling_inbox):
    b = rolling_inbox
    b.items = None
    suffix = [dict(role="system", runId=None, text=str(i)) for i in range(2)]
    suffix.append(dict(role="assistant", runId="r", text="partial"))
    b.rows[:0] = suffix
    b.append(role="user")
    b.append(45)
    b.rows.extend(dict(m) for m in suffix)
    b.tick()
    b.rows[-1]["text"] += " finished"
    for _ in range(2):
        b.tick()
        assert not b.attempts


@pytest.mark.parametrize("trailing", [False, True])
def test_5066_legacy_unmarked_retry_is_not_an_ack(rolling_inbox, trailing):
    b = rolling_inbox
    b.tick()
    state = watch.load_state(b.path)
    b.append(role="user")
    b.append()
    state["inbox_cursor"] = {
        "thread_id": "inbox", "initialized_at": "legacy", "last_checked_at": "legacy",
        "processed_keys": [watch._inbox_message_key(m, {}) for m in
                           (b.rows[:1] if trailing else b.rows[::2])],
    }
    watch.save_state(b.path, state)
    assert not b.tick()["ok"] and not b.attempts
    assert b.cursor() == state["inbox_cursor"]


@pytest.mark.parametrize("following", [0, 6, 48, 49, 50])
@pytest.mark.parametrize("legacy", [False, True])
@pytest.mark.parametrize("corrected", [False, True])
def test_5066_visible_post_before_the_successful_repost(rolling_inbox, following, corrected, legacy):
    b = rolling_inbox
    state = watch.load_state(b.path)
    entry = state["entries"].pop("oq-test")
    if corrected:
        state["entries"]["oq-test"] = dict(entry, status="awaiting_submission", message_digest="old")
        entry["corrected"] = True
    watch.save_state(b.path, state)
    b.append(following, role="system")
    b.tick()  # Original post reached the transcript before its sender timed out.
    b.append(role="user")
    b.rows.append(dict(b.rows[0], runId="repost"))
    state = watch.load_state(b.path)
    state["entries"]["oq-test"] = entry
    if legacy:
        state["inbox_cursor"] = {k: state["inbox_cursor"][k] for k in
                                 ("thread_id", "initialized_at", "processed_keys")}
    watch.save_state(b.path, state)
    first = b.tick()
    if following and not corrected and not legacy:
        assert not first["ok"] and not b.attempts
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", f"synthetic-{following + 1}")]


def test_5066_corrected_post_beyond_recovery_limit(rolling_inbox):
    b = rolling_inbox
    b.append(498, role="system")
    b.tick()
    cursor = b.cursor()
    state = watch.load_state(b.path)
    state["entries"]["oq-test"]["corrected"] = True
    watch.save_state(b.path, state)
    b.append(role="user")
    b.rows.append(dict(b.rows[0], runId="repost"))
    for _ in range(2):
        assert not b.tick()["ok"] and b.calls[-1] == (500, 15)
        assert b.cursor() == cursor and not b.attempts


@pytest.mark.parametrize("checked", [False, True])
def test_5066_short_legacy_history_cannot_move_to_a_later_copy(rolling_inbox, checked):
    b = rolling_inbox
    post = b.rows.pop()
    original = dict(role="assistant", runId=None, text="I")
    b.rows.append(original)
    b.tick()
    state = watch.load_state(b.path)
    before = {k: state["inbox_cursor"][k] for k in
              ("thread_id", "initialized_at", "processed_keys")}
    if checked:
        before.update(last_checked_at="legacy", visible_posts=[], retry_routes={})
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    b.rows[0] = dict(original, text="I understand.")
    b.rows.append(post)
    b.append(role="user")
    b.rows.append(original)
    for _ in range(2):
        assert not b.tick()["ok"] and b.cursor() == before and not b.attempts


@pytest.mark.parametrize("pending", [False, True])
def test_5066_legacy_occurrence_collision_after_retry(rolling_inbox, pending):
    b = rolling_inbox
    b.rows.insert(0, dict(role="assistant", runId=None, text="Yes"))
    b.append(49)
    b.tick()
    state = watch.load_state(b.path)
    cursor = state["inbox_cursor"]
    b.append(role="user")
    b.rows.append(dict(role="user", runId=None, text="Yes"))
    first, second = [watch._inbox_message_key(m, {}) for m in b.rows[-2:]]
    # Old cursors appended successes in delivery order. Widening now
    # assigns the user key to the earlier assistant outside the baseline.
    before = {k: cursor[k] for k in
              ("thread_id", "initialized_at", "processed_keys", "visible_posts")}
    before["last_checked_at"] = "legacy"
    before["processed_keys"] += [first] if pending else [second, first]
    before["retry_routes"] = {second: {"oq-test": cursor["visible_posts"][0]}} if pending else {}
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    for _ in range(2):
        assert not b.tick()["ok"] and b.cursor() == before and not b.attempts


def test_5066_legacy_baseline_cannot_be_reordered_on_widening(rolling_inbox):
    b = rolling_inbox
    b.rows[:0] = [dict(role="assistant", runId=None, text=t) for t in ("Yes", "I")]
    b.append(47)
    b.rows.extend([dict(role="user", runId=None, text="Yes"), dict(b.rows[1])])
    assert b.tick()["baselined"] == 50
    state = watch.load_state(b.path)
    before = {k: state["inbox_cursor"][k] for k in
              ("thread_id", "initialized_at", "processed_keys")}
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    b.rows[-1]["text"] += " understand."
    assert not b.tick()["ok"] and b.cursor() == before and not b.attempts


@pytest.mark.parametrize("size", [49, 50, 51])
def test_5066_checked_legacy_prefix_cannot_rotate_into_a_user_reply(rolling_inbox, size):
    b = rolling_inbox
    b.rows.insert(0, dict(role="assistant", runId=None, text="Yes"))
    b.append(size - 2, role="system")
    b.tick()
    state = watch.load_state(b.path)
    before = {k: state["inbox_cursor"][k] for k in
              ("thread_id", "initialized_at", "visible_posts")}
    before.update(last_checked_at="legacy", retry_routes={},
                  processed_keys=[watch._inbox_message_key(m, {}) for m in b.rows])
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    b.rows[0]["text"] += ", understood."
    b.rows.extend(dict(role="user", runId=None, text=t) for t in ("Yes", "No"))
    for _ in range(2):
        assert not b.tick()["ok"] and b.cursor() == before and not b.attempts


@pytest.mark.parametrize("displaced", [False, True])
def test_5066_migrated_retry_stays_before_the_boundary(rolling_inbox, displaced):
    b = rolling_inbox
    b.tick()
    state = watch.load_state(b.path)
    cursor = state["inbox_cursor"]
    reply = dict(role="user", runId=None, text="Yes")
    b.rows.append(reply)
    b.append(3, role="system")
    before = {k: cursor[k] for k in
              ("thread_id", "initialized_at", "processed_keys", "visible_posts")}
    before["last_checked_at"] = "legacy"
    before["processed_keys"] += [watch._inbox_message_key(m, {}) for m in b.rows[2:]]
    before["retry_routes"] = {watch._inbox_message_key(reply, {}):
                              {"oq-test": cursor["visible_posts"][0]}}
    state["inbox_cursor"] = before
    watch.save_state(b.path, state)
    b.fail = True
    assert b.tick()["retryable"] and b.attempts == [("oq-test", "Yes")]
    saved = b.cursor()
    b.fail = False
    b.rows.append(dict(reply, text="No"))
    if displaced:
        b.append(495, role="system")
        b.rows.append(dict(reply))
        for _ in range(2):
            assert not b.tick()["ok"] and b.cursor() == saved
        assert b.attempts == [("oq-test", "Yes")]
    else:
        assert b.tick()["ok"]
        assert b.attempts[1:] == [("oq-test", "Yes"), ("oq-test", "No")]


@pytest.mark.parametrize("second_clear", [False, True])
def test_5066_withdrawal_guard_ends_at_observed_backlog(rolling_inbox, second_clear):
    b = rolling_inbox
    b.tick()

    def withdraw(rid):
        state = watch.load_state(b.path)
        state["entries"]["oq-test"]["issue_ref"] = "repo#32"
        state["entries"][rid] = dict(managed_by=watch.MANAGED_BY, status="cleared",
                                     pending_inbox_clear=True)
        watch.save_state(b.path, state)

    withdraw("oq-first")
    b.append(59, role="system")
    b.rows.append(dict(role="user", runId="early", text="Regarding #32 early"))
    assert not b.tick()["ok"] and b.calls[-1] == (500, 15)
    assert b.cursor()["remaining"] == 10
    b.rows.append(dict(role="user", runId="late", text="Regarding #32 yes"))
    if second_clear:
        withdraw("oq-second")
    out = b.tick()
    assert out["ok"]
    assert b.attempts == ([] if second_clear else [("oq-test", "Regarding #32 yes")])
    assert [m["reason"] for m in out["ignored"]] == ["awaiting-submission"] * (1 + second_clear)
    assert b.tick()["ok"]


@pytest.mark.parametrize("count", [7, 8, 9, 49])
def test_5066_first_read_after_withdrawal_sets_cutoff(rolling_inbox, count):
    b = rolling_inbox
    b.tick()
    state = watch.load_state(b.path)
    state["entries"]["oq-test"]["issue_ref"] = "repo#32"
    state["entries"]["oq-first"] = dict(managed_by=watch.MANAGED_BY, status="cleared",
                                       pending_inbox_clear=True)
    watch.save_state(b.path, state)
    b.append(count, role="system")
    b.tick()
    b.rows.append(dict(role="user", runId="late", text="Regarding #32 yes"))
    assert b.tick()["ok"] and b.tick()["ok"]
    assert b.attempts == [("oq-test", "Regarding #32 yes")]


def test_5015_flock_busy_skips_cleanly_mac_only_and_health(tmp_path, monkeypatch):
    remote = _bare_remote(tmp_path)
    state_file = tmp_path / "lock-watch.json"
    notifier = FakeNotifier(mac_thread_id="")
    watcher, _, _ = _mac_watcher(remote, tmp_path, notifier, state_file=str(state_file))

    # Missing state -> unhealthy.
    h0, rc0 = watch.health_check(str(state_file))
    assert rc0 != 0 and h0["reason"] == "missing-state"

    # Held flock -> non-blocking poll/watch exits 0 with skipped='busy'.
    with watch.watch_lock(str(state_file), blocking=False) as got:
        assert got is True
        p_busy, p_rc = watcher.poll()
        assert p_rc == 0 and p_busy["skipped"] == "busy"
        w_busy, w_rc = watcher.watch()
        assert w_rc == 0 and w_busy["skipped"] == "busy"

    # Real pass -> healthy.
    out, rc = watcher.watch()
    assert rc == 0 and out["ok"] is True
    h1, rc1 = watch.health_check(str(state_file), max_age_seconds=300)
    assert rc1 == 0 and h1["healthy"] is True

    # Stale timestamp -> unhealthy.
    import datetime as _dt
    future = _dt.datetime.now(_dt.timezone.utc) + _dt.timedelta(seconds=600)
    h2, rc2 = watch.health_check(str(state_file), max_age_seconds=300, now=future)
    assert rc2 != 0 and h2["reason"] == "stale"

    # Non-ok last_poll -> unhealthy.
    st = json.loads(state_file.read_text())
    st["last_poll"]["status"] = "abstained"
    st["last_poll"]["reason"] = "offline"
    state_file.write_text(json.dumps(st))
    h3, rc3 = watch.health_check(str(state_file))
    assert rc3 != 0 and h3["reason"] == "last-poll-not-ok"

    # --mac-only exits 0 cleanly on non-Darwin.
    monkeypatch.setattr(watch.sys, "platform", "linux")
    out_m, rc_m = watcher.watch(mac_only=True)
    assert rc_m == 0 and out_m["skipped"] == "non-darwin"

    # Rolling log cap stays bounded and 0600.
    log_path = tmp_path / "rolling.log"
    for i in range(40):
        watch._append_rolling_log(str(log_path), {"i": i, "pad": "x" * 100}, max_bytes=1024)
    assert log_path.stat().st_size <= 1024
    assert stat.S_IMODE(log_path.stat().st_mode) == 0o600


@pytest.fixture
def relay(tmp_path):
    from types import SimpleNamespace

    def make(runner, thread="synthetic-inbox"):
        return watch.OwnerQuestionWatcher(
            store=SimpleNamespace(remote="synthetic"),
            qt=SimpleNamespace(list_open_receipts=lambda **kw: {
                "lookup_status": "canonical", "receipts": []}),
            state_file=str(tmp_path / "relay.json"), host="synthetic", env={},
            notifier=SimpleNamespace(mac_thread_id=thread, t3_bin="fake-t3"),
            runner=runner)
    return make


def test_5066_corrupt_checkpoint_records_failed_intake(relay):
    reader = relay(lambda *a, **kw: (0, '{"messages":[]}', ""))
    assert reader.watch()[1] == watch.EXIT_OK
    state = watch.load_state(reader.state_file)
    del state["inbox_cursor"]["minimum_position"]
    watch.save_state(reader.state_file, state)
    result, rc = reader.watch()
    assert rc == watch.EXIT_FAILED and not result["inbox"]["ok"]
    assert watch.health_check(reader.state_file)[0]["last_inbox_status"] == "failed"
    assert watch.load_state(reader.state_file)["inbox_cursor"] == state["inbox_cursor"]


def test_5064_timeout_poll_restart_and_recovery(relay, tmp_path):
    calls = []
    log = tmp_path / "relay.log"

    def timeout(argv, *, timeout):
        calls.append((argv, timeout))
        return 124, "", "Bearer private-marker https://example.invalid/private"

    reader = relay(timeout)
    path = Path(reader.state_file)
    for i in range(4):
        result, rc = reader.watch(log_file=str(log))
        assert rc == 1 and not result["ok"] and result["poll"]["ok"]
        assert len(calls) == i + 1
        health, code = watch.health_check(str(path))
        assert code == 1 and not health["healthy"] and not health["ok"]
        assert health["last_poll_status"] == "ok" and health["last_inbox_status"] == "failed"
        assert "rc=124" in result["inbox"]["error"]
        assert "private-marker" not in json.dumps([health, result]) + log.read_text() + path.read_text()
    assert calls[0] == (["fake-t3", "thread", "show", "synthetic-inbox",
                          "--messages", "50", "--json"], 15.0)
    assert "inbox_cursor" not in watch.load_state(str(path))
    assert relay(timeout).poll()[1] == 0
    assert len(calls) == 4
    cli = subprocess.run([sys.executable, str(WATCH_PY), "--state-file", str(path),
                          "health", "--json"], text=True, capture_output=True)
    assert cli.returncode == 1 and json.loads(cli.stdout)["reason"] == "last-inbox-not-ok"
    assert "synthetic-inbox" not in cli.stdout
    recovered = relay(lambda *a, **kw: (0, '{"messages":[]}', ""))
    assert recovered.watch()[1] == 0
    health, code = watch.health_check(str(path))
    assert code == 0 and health["healthy"] and health["last_inbox_status"] == "ok"


@pytest.mark.parametrize("response", [
    "not JSON", '{"error":"private-marker"}', '{}', '{"messages":null}',
    '{"thread":{"threadId":"other"},"messages":[]}',
    '{"threadId":"other","messages":[]}',
    '{"messages":[{"role":"unknown","text":"private-marker"}]}',
    '{"messages":[null]}', '{"messages":[{"role":"user","text":{}}]}',
])
def test_5064_unreadable_inbox_cannot_advance_cursor(relay, response):
    reader = relay(lambda *a, **kw: (0, '{"messages":[]}', ""))
    assert reader.watch()[1] == 0
    cursor = watch.load_state(reader.state_file)["inbox_cursor"]

    def read(*args, **kwargs):
        # Concurrent health must not see the previous success after a new poll.
        assert watch.health_check(reader.state_file)[1] == 1
        return 0, response, ""

    reader.runner = read
    result, rc = reader.watch()
    assert rc == 1 and "private-marker" not in json.dumps(result)
    assert watch.health_check(reader.state_file)[1] == 1
    assert watch.load_state(reader.state_file)["inbox_cursor"] == cursor


def test_5064_config_and_independent_freshness(relay, monkeypatch):
    reader = relay(lambda *a, **kw: (0, '{"messages":[]}', ""))
    path = reader.state_file
    assert reader.poll()[1] == 0
    assert watch.health_check(path)[1] == 1
    assert reader.watch()[1] == 0
    state = watch.load_state(path)
    monkeypatch.setenv("OWNER_QUESTION_WATCH_T3_THREAD_ID", "different-inbox")
    assert watch.health_check(path)[1] == 1
    monkeypatch.setenv("OWNER_QUESTION_WATCH_T3_THREAD_ID", "synthetic-inbox")
    assert watch.health_check(path)[1] == 0
    for stamp in ("2000-01-01T00:00:00Z", "bad", "2999-01-01T00:00:00Z"):
        state["last_inbox"]["at"] = stamp
        watch.save_state(path, state)
        assert reader.poll()[1] == 0
        health, rc = watch.health_check(path)
        assert rc == 1 and health["last_poll_status"] == "ok"
    del state["last_inbox"]
    watch.save_state(path, state)
    assert watch.health_check(path)[1] == 1
    monkeypatch.delenv("OWNER_QUESTION_WATCH_T3_THREAD_ID")
    assert watch.health_check(path)[1] == 1  # legacy cursor alone proves no recent read
    disabled = relay(lambda *a, **kw: pytest.fail("unexpected read"), thread="")
    assert disabled.watch()[1] == 0
    assert watch.health_check(path)[1] == 0
    monkeypatch.setenv("OWNER_QUESTION_WATCH_T3_THREAD_ID", "synthetic-inbox")
    assert watch.health_check(path)[1] == 1
    assert reader.poll()[1] == 0
    monkeypatch.delenv("OWNER_QUESTION_WATCH_T3_THREAD_ID")
    assert watch.health_check(path)[1] == 1
    assert reader.watch()[1] == 0
    assert relay(None, thread="changed").poll()[1] == 0
    assert watch.health_check(path)[1] == 1


def test_5064_status_write_failure_keeps_unmeasured(relay, monkeypatch):
    reader = relay(lambda *a, **kw: (0, '{"messages":[]}', ""))
    assert reader.watch()[1] == 0
    save = watch.save_state

    def fail_final(path, state):
        if state["last_inbox"]["status"] == "ok":
            raise OSError("private-marker")
        save(path, state)

    monkeypatch.setattr(watch, "save_state", fail_final)
    result, rc = reader.watch()
    assert rc == 1 and not result["ok"] and "private-marker" not in json.dumps(result)
    health, rc = watch.health_check(reader.state_file)
    assert rc == 1 and health["last_inbox_status"] == "unmeasured"


# #5084 — all probes and outbound effects terminate in this synthetic transport.
class OriginTransport(FakeNotifier):
    t3_bin = "synthetic-t3"

    def __init__(self):
        super().__init__()
        self.link = dict(environmentId="env-3", label="arbitrary", access="auto",
                         expiresAt="2099-01-01T00:00:00Z", status="reachable", lastError=None)
        self.links = [self.link]
        self.shows = {}
        self.reads = []
        self.replies = []
        self.inbox = []

    def deliver(self, rec):
        tid = rec["t3_thread_id"]
        thread = dict(threadId=tid, pinned=True, archived=False, settled=False, snoozed=False,
                      parentThreadId=None, relationshipToParent=None,
                      link=f"[Synthetic lane](t3-thread://v2/env-3/{tid})")
        show = self.shows.setdefault(tid, dict(thread=thread, messages=[], error=None))
        show["messages"].append(dict(role="assistant", runId="run-1",
                                     text=qt.reminder_text(rec["brief"], receipt_id=rec["receipt_id"])))
        return show

    def surface(self, receipt, message, **kw):
        self.inbox.append(dict(role="assistant", runId="watch", text=message))
        return super().surface(receipt, message, **kw)

    def run(self, argv, timeout):
        assert 0 < timeout <= 30
        if argv == [self.t3_bin, "environment", "list", "--json"]:
            return 0, json.dumps(self.links), ""
        if argv[:4] == [self.t3_bin, "thread", "show", self.mac_thread_id]:
            thread = dict(threadId=self.mac_thread_id, itemCount=len(self.inbox))
            return 0, json.dumps(dict(thread=thread, messages=self.inbox[-int(argv[-2]):])), ""
        if argv == ["cmux", "vm", "list"]:
            return 0, "NAME\tLABEL\tSTATE\nvm-3\tpi-cell-3\trunning\n", ""
        assert argv[:7] == ["cmux", "vm", "exec", "vm-3", "--", "sh", "-c"]
        name, command, action, tid, *args = argv[8:]
        assert (name, command) == ("t3", "thread")
        if action == "show":
            assert args == ["--messages", "8", "--json"]
            self.reads.append(tid)
            if tid in self.shows:
                return 0, json.dumps(self.shows[tid]), ""
            return 1, "", "thread_not_found"
        assert action == "send"
        self.replies.append([tid, *args])
        return (0, "ok", "") if tid in self.shows else (1, "", "thread_not_found")


@pytest.fixture
def origins(tmp_path):
    remote = _bare_remote(tmp_path)
    transport = OriginTransport()

    def create(rid="oq-current", tid="mcp:visible"):
        store = _open_cloud_question(remote, tmp_path, rid=rid, thread=tid)
        rec = store.lookup(rid)["receipt"]
        rec.update(brief=dict(_mixed_criteria(), tortoise_decision_id="synthetic-decision"),
                   gate_type="criteria_check", origin_thread_id="mcp:visible")
        rec.update(brief_text=qt.format_brief(rec["brief"], receipt_id=rid),
                   reminder_text=qt.reminder_text(rec["brief"], receipt_id=rid))
        store.save(rec)
        return store, rec

    def restart():
        watcher, _, _ = _mac_watcher(remote, tmp_path, transport, cmux_bin="cmux", env={"PATH": ""})
        watcher.runner = transport.run
        return watcher
    return transport, create, restart


@pytest.mark.parametrize("install", ["home", "missing", "nonexecutable", "failing-path"])
def test_5084_noninteractive_cmux(origins, tmp_path, install):
    transport, create, restart = origins
    store, rec = create()
    home = tmp_path / "cell home"
    bindir = tmp_path / "cell-bin"
    bindir.mkdir()
    (bindir / "sh").symlink_to("/bin/sh")
    local = home / ".local/bin/t3"
    local.parent.mkdir(parents=True)
    (home / ".profile").write_text("exit 91\n")
    (home / "show").write_text(json.dumps(transport.deliver(rec)))
    log = home / "calls"
    log.touch()

    def install_t3(path, rc):
        path.write_text(f"""#!{sys.executable}
import json, sys
from pathlib import Path
home = Path.home()
with (home / 'calls').open('a') as out:
    print(json.dumps(sys.argv), file=out)
if sys.argv[1:3] == ['thread', 'show']:
    print((home / 'show').read_text())
sys.exit({rc})
""")
        path.chmod(0o755)

    if install != "missing":
        install_t3(local, 0)
    if install == "nonexecutable":
        local.chmod(0o644)
    if install == "failing-path":
        # A binary can accept the send and still exit 127. Never try the other one.
        install_t3(bindir / "t3", 127)

    cmux = tmp_path / "cmux"
    cmux.write_text(f"""#!{sys.executable}
import os, shlex, sys
if sys.argv[1:] == ['vm', 'list']:
    print('NAME\\tLABEL\\tSTATE\\nvm-3\\tpi-cell-3\\trunning')
    sys.exit(0)
assert sys.argv[1:5] == ['vm', 'exec', 'vm-3', '--']
os.execve('/bin/sh', ['sh', '-c', shlex.join(sys.argv[5:])],
          {{'HOME': {str(home)!r}, 'PATH': {str(bindir)!r}}})
""")
    cmux.chmod(0o755)
    watcher = restart()
    watcher.cmux_bin = str(cmux)

    def run(argv, timeout):
        if argv[0] == transport.t3_bin:
            return transport.run(argv, timeout)
        assert argv[0] == str(cmux)
        return watch.default_runner(argv, timeout=timeout)

    watcher.runner = run
    rid, tid = rec["receipt_id"], rec["t3_thread_id"]
    visible = install == "home"
    for _ in range(2):
        result, rc = watcher.poll()
        assert rc == 0 and result["origin_visible"] == ([rid] if visible else [])
    assert len(transport.surfaces) == (0 if visible else 1)
    message = "  '\"; $(> \"$HOME/expanded\") `echo hi` * $HOME \\\nsecond line\t& | < >\n"
    result, rc = watcher.reply(rid, message)
    saved = store.lookup(rid)["receipt"]
    if visible:
        assert rc == 0 and result["delivered"] and saved["state"] == "ANSWERED"
        assert watcher.reply(rid, message)[0]["already_delivered"]
    else:
        assert rc == watch.EXIT_FAILED and result["status"] == "send-failed"
        assert result["rc"] == 127 and not result["delivered"]
        assert saved["state"] == "OPEN" and not saved.get("reply_delivered_at")
        assert not transport.unpins
    assert not (home / "expanded").exists()
    binary = str(local if visible else bindir / "t3")
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    shows = [[binary, "thread", "show", tid, "--messages", "8", "--json"]] * (2 if visible else 1)
    expected = shows + [[binary, "thread", "send", tid, message]]
    assert calls == (expected if install in ("home", "failing-path") else [])


@pytest.mark.parametrize("route, workflow", [
    ("HUMAN_APPROVAL", "HUMAN_APPROVAL"), ("TORTOISE_LIGHT", ""), ("", "TORTOISE_LIGHT"),
])
def test_5084_origin_validation_matches_submission_route(origins, route, workflow):
    t, create, restart = origins
    store, rec = create()
    rec.update(route=route, required_workflow=workflow, gate_type="decision")
    brief = rec["brief"]
    brief["gate_type"] = "decision"
    for field in ("criteria", "validation_plan", "tortoise_decision_id"):
        del brief[field]
    if route == "HUMAN_APPROVAL":
        del brief["why_human"]  # The route itself carries the approval requirement.
    store.save(rec)
    t.deliver(rec)
    valid = not qt.lint_brief(brief, route=route, required_workflow=workflow)
    assert valid == (route == "HUMAN_APPROVAL")
    out, rc = restart().poll()
    assert rc == 0 and out["origin_visible"] == (["oq-current"] if valid else [])
    assert out["surfaced"] == ([] if valid else ["oq-current"])


def test_5084_origin_rechecked_after_restart_and_loss(origins):
    t, create, restart = origins
    store, rec = create()
    show = t.deliver(rec)
    for _ in range(2):
        w = restart()
        out, rc = w.watch()
        assert rc == 0 and out["poll"]["origin_visible"] == ["oq-current"]
        state = watch.load_state(w.state_file)
        assert not state["entries"] and not state["groups"]
        assert rec["reminder_text"] not in json.dumps(state)
    assert not t.surfaces and not t.pins and t.reads == ["mcp:visible"] * 2
    show["thread"]["snoozed"] = True
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current"]
    show["thread"]["snoozed"] = False
    t.inbox.append(dict(role="user", runId="owner", text="Approve criteria"))
    assert restart().watch()[0]["inbox"]["routed"]
    assert t.replies == [["mcp:visible", "Approve criteria"]]
    assert len(t.surfaces) == len(t.pins) == len(t.unpins) == 1
    assert store.lookup("oq-current")["receipt"]["state"] == "ANSWERED"


def test_5084_shared_origin_is_not_a_reply_route_or_supersession(origins):
    t, create, restart = origins
    older, old = create("oq-older", "mcp:missing")
    current, rec = create()
    t.deliver(rec)
    out, rc = restart().watch()
    assert rc == 0 and out["poll"]["surfaced"] == ["oq-older"]
    assert out["poll"]["origin_visible"] == ["oq-current"]
    assert t.pins == ["mcp:missing"]
    t.inbox.append(dict(role="user", runId="owner", text="Ref: oq-older yes"))
    for _ in range(2):
        assert restart().watch()[0]["inbox"]["retryable"]
        for store, rid in [(older, "oq-older"), (current, "oq-current")]:
            saved = store.lookup(rid)["receipt"]
            assert saved["state"] == "OPEN" and not saved.get("reply_delivered_at")
    assert t.replies == [["mcp:missing", "Ref: oq-older yes"]] * 2
    assert not t.unpins and len(t.surfaces) == 1
    older.transition(old["receipt_id"], "WITHDRAWN", "synthetic")
    assert restart().watch()[0]["poll"]["cleared"] == ["oq-older"]
    assert t.unpins == ["oq-older"] and len(t.replies) == 2
    current.transition("oq-current", "ANSWERED", "synthetic")
    assert not restart().poll()[0]["unpins"] and len(t.unpins) == 1


@pytest.mark.parametrize("lost_before_close", [False, True])
def test_5084_peer_protects_existing_pin_only(origins, lost_before_close):
    t, create, restart = origins
    origin, rec = create()
    show = t.deliver(rec)
    other, _ = create("oq-other")
    assert restart().poll()[0]["surfaced"] == ["oq-other"]
    assert t.reads == ["mcp:visible"]
    other.transition("oq-other", "WITHDRAWN", "synthetic")
    assert restart().poll()[0]["kept_pinned"] and not t.unpins
    if lost_before_close:
        show["thread"]["pinned"] = False
        t.surface = lambda *a, **kw: {"ok": False, "error": "temporary"}
        assert not restart().poll()[0]["surfaced"]
    origin.transition("oq-current", "WITHDRAWN", "synthetic")
    assert restart().poll()[0]["cleared"] == ["oq-other"]
    assert t.unpins == ["oq-other"] and len(t.pins) == 1


def test_5084_changed_brief_rejects_stale_delivery(origins):
    t, create, restart = origins
    store, rec = create()
    t.deliver(rec)
    assert not restart().poll()[0]["surfaced"]
    rec["brief"]["criteria"] = "Changed criteria for the next release."
    store.save(rec)  # Deliberately leave the old cached renderings.
    assert restart().poll()[0]["surfaced"] == ["oq-current"]
    assert rec["brief"]["criteria"] in t.surfaces[0]["message"]
    assert restart().poll()[0]["deduped"] == ["oq-current"]


@pytest.mark.parametrize("damage", [
    "unlinked", "expired", "offline", "read_only", "ambiguous", "different_env", "bad_link",
    "absent_pin", "snoozed", "archived", "settled", "child", "wrong_thread", "conflict", "only_pin",
    "user_echo", "partial", "different_receipt", "unknown", "thread_error", "timeout",
])
def test_5084_missing_proof_requires_fallback(damage, tmp_path):
    t = OriginTransport()
    rec = dict(receipt_id="oq-current", origin_host="pi-cell-3", t3_thread_id="mcp:visible",
               brief=_mixed_criteria())
    show = t.deliver(rec)
    thread, msg = show["thread"], show["messages"][0]
    if damage == "unlinked":
        t.links.clear()
    elif damage == "expired":
        t.link["expiresAt"] = "2000-01-01T00:00:00Z"
    elif damage == "offline":
        t.link["status"] = "unreachable"
    elif damage == "read_only":
        t.link["access"] = "read-only"
    elif damage == "ambiguous":
        t.links.append(dict(t.link))
    elif damage == "different_env":
        t.link["environmentId"] = "env-other"
    elif damage == "bad_link":
        thread["link"] = "[wrong](t3-thread://v2/env-3/mcp:other)"
    elif damage == "absent_pin":
        del thread["pinned"]
    elif damage in ("snoozed", "archived", "settled"):
        thread[damage] = True
    elif damage == "child":
        thread["relationshipToParent"] = "subagent"
    elif damage == "wrong_thread":
        thread["threadId"] = "mcp:sibling"
    elif damage == "conflict":
        show["threadId"] = "mcp:sibling"
    elif damage == "only_pin":
        show["messages"] = []
    elif damage == "user_echo":
        msg["role"] = "user"
    elif damage == "partial":
        msg["text"] = "(Receipt oq-current)"
    elif damage == "different_receipt":
        msg["text"] = msg["text"].replace("oq-current", "oq-sibling")
    elif damage == "unknown":
        thread["snoozed"] = None
    elif damage == "thread_error":
        show["error"] = "thread_not_found"
    elif damage == "timeout":
        t.run = lambda *a, **kw: (124, "", "private timeout")
    w = watch.OwnerQuestionWatcher(store=None, qt=qt, state_file=str(tmp_path / "s"),
                                   host="mac", notifier=t, cmux_bin="cmux", runner=t.run)
    assert w._visible_origins({"oq-current": rec}) == set()


def test_5084_changed_during_probe_abstains(origins):
    t, create, restart = origins
    store, rec = create()
    t.deliver(rec)
    w = restart()

    def close(argv, timeout):
        if "show" in argv:
            store.transition("oq-current", "WITHDRAWN", "synthetic")
            return 1, "", "private detail"
        return t.run(argv, timeout)

    w.runner = close
    out, rc = w.poll()
    assert rc == watch.EXIT_UNMEASURED and out["abstained"]
    assert "private detail" not in json.dumps(out)
    assert restart().poll()[0]["active_foreign_open"] == []
    assert not t.surfaces and not t.pins


@pytest.mark.parametrize("change", ["route", "criteria", "superseded", "legacy"])
def test_5084_queued_answer_cannot_follow_changed_submission(origins, change):
    t, create, restart = origins
    store, rec = create()
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current"]
    if change == "legacy":
        path = restart().state_file
        state = watch.load_state(path)
        state["entries"]["oq-current"].pop("submitted")
        state["entries"]["oq-current"].pop("body_digest")
        watch.save_state(path, state)
    t.inbox.append(dict(role="user", runId="owner", text="Ref: oq-current yes"))
    assert restart().watch()[0]["inbox"]["retryable"]
    assert t.replies == [["mcp:visible", "Ref: oq-current yes"]]
    if change == "route":
        rec["t3_thread_id"] = "mcp:other"
    elif change in ("criteria", "legacy"):
        rec["brief"]["criteria"] = "Require a second canary before rollout."
    else:
        rec["superseded_by"] = "oq-next"
        _, other = create("oq-next")
        t.deliver(other)
    store.save(rec)
    t.deliver(rec)
    if change == "criteria":
        t.links.clear()
    out, _ = restart().watch()
    if change == "route":
        assert out["poll"]["route_conflicts"] == ["oq-current"]
    elif change == "criteria":
        assert out["poll"]["surfaced"] == ["oq-current"]
        assert rec["brief"]["criteria"] in t.surfaces[-1]["message"]
    else:
        assert out["poll"]["origin_visible"] == ["oq-next" if change == "superseded" else "oq-current"]
    assert not restart().watch()[0]["poll"]["surfaced"]
    assert len(t.replies) == 1 and not t.unpins
    saved = store.lookup("oq-current")["receipt"]
    assert saved["state"] == "OPEN" and not saved.get("reply_delivered_at")


def test_5084_nested_reply_does_not_restart_probe_budget(origins):
    t, create, restart = origins
    _, rec = create()
    t.deliver(rec)
    create("oq-inbox")
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-inbox"]
    t.reads.clear()
    t.inbox.append(dict(role="user", runId="owner", text="Ref: oq-inbox yes"))
    out, rc = restart().watch()
    assert rc == 0 and out["inbox"]["routed"]
    assert t.reads == ["mcp:visible"] and len(t.surfaces) == 1


def test_5084_all_origin_reads_share_one_deadline(tmp_path, monkeypatch):
    t = OriginTransport()
    elapsed = [0]
    budgets = []

    def run(argv, timeout):
        budgets.append(timeout)
        elapsed[0] += 8
        return t.run(argv, timeout)

    w = watch.OwnerQuestionWatcher(store=None, qt=qt, state_file=str(tmp_path / "s"),
                                   host="mac", notifier=t, cmux_bin="cmux", runner=run)
    monkeypatch.setattr(watch.time, "monotonic", lambda: elapsed[0])
    rec = dict(receipt_id="oq-current", origin_host="pi-cell-3", t3_thread_id="mcp:visible",
               brief=_mixed_criteria())
    t.deliver(rec)
    assert not w._visible_origins({"oq-current": rec})
    assert budgets == [15, 7] and not t.reads


def test_5084_nested_cleanup_preserves_revised_origin_delivery(origins):
    t, create, restart = origins
    origin, rec = create()
    create("oq-inbox")
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current", "oq-inbox"]
    rec["brief"]["criteria"] = "Check both cells before rollout."
    origin.save(rec)
    t.deliver(rec)
    t.inbox.append(dict(role="user", runId="owner", text="Ref: oq-inbox yes"))
    out, _ = restart().watch()
    assert out["poll"]["origin_visible"] == ["oq-current"] and out["inbox"]["routed"]
    assert not restart().watch()[0]["poll"]["surfaced"]
    assert [s["receipt_id"] for s in t.surfaces] == ["oq-current", "oq-inbox"]
    t.links.clear()
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current"]
    assert rec["brief"]["criteria"] in t.surfaces[-1]["message"]


def test_5084_restored_text_cannot_move_pending_reply(origins):
    t, create, restart = origins
    store, rec = create()
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current"]
    t.inbox.append(dict(role="user", runId="owner", text="Ref: oq-current yes"))
    assert restart().watch()[0]["inbox"]["retryable"]
    original = rec["brief"]["criteria"]
    rec["brief"]["criteria"] = "Check the second canary first."
    store.save(rec)
    t.deliver(rec)
    assert restart().poll()[0]["origin_visible"] == ["oq-current"]
    rec["brief"]["criteria"] = original
    rec["t3_thread_id"] = "mcp:other"
    store.save(rec)
    t.deliver(rec)
    assert restart().watch()[0]["poll"]["route_conflicts"] == ["oq-current"]
    assert len(t.replies) == len(t.surfaces) == 1
    assert store.lookup("oq-current")["receipt"]["state"] == "OPEN"
    store.transition("oq-current", "WITHDRAWN", "synthetic")
    restart().poll()
    assert t.unpins == ["oq-current"]


def test_5084_unproven_later_copy_cannot_narrow_choices(rolling_inbox):
    import hashlib

    b = rolling_inbox
    b.append(50, role="system")
    b.rows.append(dict(role="assistant", runId="other", text="another question"))
    state = watch.load_state(b.path)
    state["entries"]["oq-other"] = dict(
        state["entries"]["oq-test"], receipt_id="oq-other",
        message_digest=hashlib.sha256(b"another question\n").hexdigest())
    watch.save_state(b.path, state)
    b.tick()  # The first question fell outside the baseline.
    b.append(role="user")
    b.rows.append(dict(b.rows[0], runId="echo"))
    assert not b.tick()["ok"] and not b.attempts and not b.notifier.surfaces
    # The wider read recovers both posts before the reply.
    assert b.tick()["disambiguated"] and not b.attempts


def test_5084_early_refs_cannot_redirect_or_block_later_reply(origins):
    t, create, restart = origins
    _, old = create("oq-older", "mcp:missing")
    _, rec = create()
    show = t.deliver(rec)
    restart().watch()
    t.inbox.append(dict(role="user", runId="early", text="Ref: oq-current yes"))
    t.inbox.append(dict(role="user", runId="mixed", text="oq-older or oq-current?"))
    show["thread"]["pinned"] = False
    t.deliver(old)
    restart().poll()
    t.inbox.append(dict(role="user", runId="later", text="Ref: oq-current no"))
    out, rc = restart().watch()
    assert rc == 0 and not out["inbox"]["disambiguated"]
    assert t.replies == [["mcp:visible", "Ref: oq-current no"]]


@pytest.mark.parametrize("answer", ["Approve criteria", "Approve #42", "PR #77 yes"])
def test_5084_first_intake_before_fallback(origins, answer):
    t, create, restart = origins
    older, old = create("oq-older", "mcp:missing")
    current, rec = create()
    show = t.deliver(rec)
    first, _ = restart().watch()
    assert first["poll"]["surfaced"] == ["oq-older"]
    assert first["poll"]["origin_visible"] == ["oq-current"]
    t.inbox.append(dict(role="user", runId="owner", text=answer))
    show["thread"]["pinned"] = False
    t.deliver(old)
    out, rc = restart().watch()
    assert out["poll"]["surfaced"] == ["oq-current"]
    assert t.replies == [["mcp:missing", answer]]
    assert rc == 0 and not out["inbox"]["disambiguated"] and not out["inbox"]["retryable"]
    assert older.lookup("oq-older")["receipt"]["state"] == "ANSWERED"
    assert current.lookup("oq-current")["receipt"]["state"] == "OPEN"
    t.inbox.append(dict(role="user", runId="later", text="Yes"))
    assert restart().watch()[0]["inbox"]["routed"]
    assert t.replies == [["mcp:missing", answer], ["mcp:visible", "Yes"]]


@pytest.mark.parametrize("failed_fallback", [False, True])
@pytest.mark.parametrize("retired", [False, True])
def test_5084_loss_does_not_swallow_pending_plain_reply(origins, failed_fallback, retired):
    t, create, restart = origins
    older, old = create("oq-older", "mcp:missing")
    current, rec = create()
    if retired:
        assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current", "oq-older"]
        rec["brief"]["criteria"] = "Require a second canary before rollout."
        current.save(rec)
    show = t.deliver(rec)
    assert restart().watch()[0]["poll"]["origin_visible"] == ["oq-current"]
    t.inbox.append(dict(role="user", runId="owner", text="Approve criteria"))
    assert restart().watch()[0]["inbox"]["retryable"]
    show["thread"]["pinned"] = False
    if failed_fallback:
        surface = t.surface
        t.surface = lambda *a, **kw: {"ok": False, "error": "temporary"}
        assert not restart().poll()[0]["surfaced"]
        t.surface = surface
    t.deliver(old)
    out, _ = restart().watch()
    assert out["poll"]["surfaced"] == ["oq-current"]
    assert t.replies == [["mcp:missing", "Approve criteria"]] * 2
    assert older.lookup("oq-older")["receipt"]["state"] == "ANSWERED"
    t.inbox.append(dict(role="user", runId="new", text="Yes"))
    assert restart().watch()[0]["inbox"]["routed"]
    assert t.replies[-1] == ["mcp:visible", "Yes"]


@pytest.mark.parametrize("visible", [True, False])
def test_5084_unrelated_revision_keeps_bound_answer(origins, visible):
    t, create, restart = origins
    older, old = create("oq-older", "mcp:missing")
    current, rec = create()
    rec.update(issue_ref="org/app#43", pr_number=78)
    current.save(rec)
    assert restart().watch()[0]["poll"]["surfaced"] == ["oq-current", "oq-older"]
    t.inbox.append(dict(role="user", runId="owner", text="Approve #42"))
    assert restart().watch()[0]["inbox"]["retryable"]
    rec["brief"]["criteria"] = "Require a second canary before rollout."
    current.save(rec)
    if visible:
        t.deliver(rec)
    t.deliver(old)
    assert restart().watch()[0]["inbox"]["routed"]
    assert t.replies == [["mcp:missing", "Approve #42"]] * 2
    assert older.lookup("oq-older")["receipt"]["state"] == "ANSWERED"
    assert current.lookup("oq-current")["receipt"]["state"] == "OPEN"


def test_5084_changed_text_only_brief_requires_correction(origins):
    t, create, restart = origins
    store, rec = create()
    del rec["brief"]
    store.save(rec)
    assert restart().poll()[0]["surfaced"] == ["oq-current"]
    assert restart().poll()[0]["deduped"] == ["oq-current"]
    rec["brief_text"] = "Require a second canary before rollout."
    store.save(rec)
    assert not restart().reply("oq-current", "Yes")[0]["sent"] and not t.replies
    assert restart().poll()[0]["surfaced"] == ["oq-current"]
    assert rec["brief_text"] in t.surfaces[-1]["message"]


def test_5084_multiline_title_does_not_split_submitted_body(origins):
    t, create, restart = origins
    store, rec = create()
    rec["brief"]["title"] = "Pick the rollout order.\n\nWhich cells first?"
    assert not qt.lint_brief(rec["brief"])
    store.save(rec)
    assert restart().poll()[0]["surfaced"] == ["oq-current"]
    assert restart().poll()[0]["deduped"] == ["oq-current"]
    assert len(t.surfaces) == 1


@pytest.mark.parametrize("retired", [False, True])
@pytest.mark.parametrize("history", [0, 510])
def test_5084_new_fallback_does_not_change_queued_clarification(origins, retired, history):
    t, create, restart = origins
    t.inbox.extend(dict(role="system", runId=str(i), text=str(i)) for i in range(history))
    create("oq-first", "mcp:first")
    create("oq-second", "mcp:second")
    current, rec = create()
    if retired:
        assert len(restart().watch()[0]["poll"]["surfaced"]) == 3
        rec["brief"]["criteria"] = "Require a second canary before rollout."
        current.save(rec)
    show = t.deliver(rec)
    assert restart().watch()[0]["poll"]["origin_visible"] == ["oq-current"]
    t.inbox.append(dict(role="user", runId="owner", text="Approve criteria"))
    surface = t.surface
    t.surface = lambda *a, **kw: {"ok": False, "error": "temporary"}
    assert restart().watch()[0]["inbox"]["retryable"][0]["reason"] == "disambiguation-send-failed"
    show["thread"]["pinned"] = False
    assert not restart().poll()[0]["surfaced"]
    t.surface = surface
    out, _ = restart().watch()
    assert out["poll"]["surfaced"] == ["oq-current"]
    assert out["inbox"]["disambiguated"] and not t.replies
    notice = t.surfaces[-1]["message"]
    assert "oq-first" in notice and "oq-second" in notice and "oq-current" not in notice


def test_5015_watch_abstained_log_redacts_detail(tmp_path, monkeypatch):
    log_path = tmp_path / "abstain.log"
    state_file = tmp_path / "state.json"

    class FakeStore:
        remote = "https://example.invalid/owner-q.git"

    class FakeQt:
        TERMINAL_STATES = ("ANSWERED", "WITHDRAWN")

        @staticmethod
        def list_open_receipts(store=None):
            return {
                "lookup_status": "unmeasured",
                "coverage": "unmeasured",
                "authoritative": False,
                "errors": [
                    "git batch fetch timed out for https://github.com/org/priv.git "
                    "token=ghp_1234567890abcdef tid=11111111-2222-3333-4444-555555555555"
                ],
                "exit_code": 3,
            }

    watcher = watch.OwnerQuestionWatcher(
        store=FakeStore(), qt=FakeQt(), state_file=str(state_file),
        host="mac-test", env={},
    )
    out, rc = watcher.watch(log_file=str(log_path))
    assert rc == watch.EXIT_UNMEASURED
    assert out["abstained"] is True
    row = json.loads(log_path.read_text().strip())
    assert row["lookup_status"] == "unmeasured"
    assert "timed out" in row["error_summary"]
    assert "https://" not in row["error_summary"]
    assert "ghp_" not in row["error_summary"]
    assert "11111111-2222-3333-4444-555555555555" not in row["error_summary"]
    assert "<url>" in row["error_summary"]
    assert "<token>" in row["error_summary"]
    assert "<id>" in row["error_summary"]


@pytest.fixture
def sparse_history(rolling_inbox):
    """Reproduce a full CLI checkpoint and six placements of the same run marker."""
    b = rolling_inbox
    b.append(493)
    for i in range(6):
        b.rows.append(dict(role="assistant", runId="stream", text=f"line-{i}"))
    b.rows.insert(480, b.rows.pop(0))
    b.items = 36404
    assert b.tick()["initialized"]
    state = watch.load_state(b.path)
    state["inbox_recovery"] = "inbox"
    watch.save_state(b.path, state)
    assert b.tick()["ok"]
    cursor = b.cursor()
    assert cursor["minimum_position"] == 500 and cursor["position"] is None
    b.append(132)
    for i in range(2):
        b.rows[500+i].update(runId="stream")
    b.items += 1127
    assert sum(all(m["runId"] == "stream" for m in b.rows[i:i+3]) for i in range(132, 630)) == 6
    assert not b.tick()["ok"]
    assert b.tick()["error"] == "inbox history gap" and b.cursor() == cursor

    b.pages = []
    b.history = [
        dict(position=36404 + (i-500)*8, sourceThreadId="inbox", visibility="local",
             itemId=f"item-{i}", messageId=f"msg-{i}", type="assistant_message",
             createdBy="agent", creationSource="provider", runId=m["runId"],
             status="completed", text=m["text"], textTruncated=False)
        for i, m in enumerate(b.rows)
    ]

    def human(i, text="Ref: oq-test accept", **changes):
        row = b.history[i]
        row.update(type="user_message", text=text, createdBy="user", creationSource="web")
        row.update(changes)

    def page(name, args):
        assert name == "t3_thread_read" and args["view"] == "messages"
        assert args["threadId"] == "inbox" and 0 < args["limit"] <= 100
        b.pages.append(args)
        limit = min(args["limit"], getattr(b, "page_size", 100))
        before = args.get("beforePosition")
        if before is None:
            rows = [m for m in b.history if m["position"] > args["afterPosition"]][:limit]
        else:
            rows = [m for m in b.history if m["position"] < before][-limit:]
        return dict(thread=dict(threadId="inbox", itemCount=b.items), items=rows,
                    nextPosition=rows[-1]["position"] if rows else None,
                    hasMore=bool(rows and rows[-1] != b.history[-1]))

    def native(log=None):
        notifier = watch.MacT3Notifier(env={}, mac_thread_id="inbox", mcp_call=b.read)
        watcher = watch.OwnerQuestionWatcher(store=None, qt=None, state_file=b.path, host="test",
                                             notifier=notifier, env={}, runner=lambda *a, **kw: pytest.fail("CLI"))
        watcher.reply = b.reply
        if log:
            watcher._reconcile = lambda **kw: {"ok": True}
            return watcher.watch(log_file=str(log))[0]["inbox"]
        return watcher.ingest_inbox_replies()

    b.human, b.native, b.read = human, native, page
    return b


def test_5083_sparse_history_recovers_only_ordered_human_answers(sparse_history):
    b = sparse_history
    b.human(500, "unrelated chat")
    b.human(501, createdBy="agent", creationSource="mcp")
    b.human(502, senderThreadId="other")
    b.human(503, "Ref: oq-stale reject")
    b.human(504, "what happened in #123?")
    b.human(505, "Ref: oq-test first")
    b.human(630, "Ref: oq-test last", creationSource="mobile")
    assert not b.native()["ok"] and b.attempts == [("oq-test", "Ref: oq-test first")]
    assert not b.native()["ok"] and len(b.attempts) == 1
    assert b.native()["ok"] and b.native()["ok"]
    assert b.attempts == [("oq-test", "Ref: oq-test first"), ("oq-test", "Ref: oq-test last")]
    assert len(b.pages) <= 5
    assert "unrelated chat" not in Path(b.path).read_text()


@pytest.fixture
def corrected_history(sparse_history):
    import hashlib

    b = sparse_history
    state = watch.load_state(b.path)
    state["entries"]["oq-test"].update(corrected=True, mac_thread_id="inbox",
                                       message_digest=hashlib.sha256(b"new post\n").hexdigest())
    watch.save_state(b.path, state)
    b.human(570, "new post", createdBy="agent", creationSource="mcp")
    b.human(600, "Ref: oq-test valid")
    return b


@pytest.mark.parametrize("automation", [False, True])
def test_5083_correction_across_native_pages(corrected_history, automation):
    b = corrected_history
    if automation:
        b.human(501, "Ref: oq-test automation", createdBy="agent", creationSource="mcp")
    for index in (549, 599):
        assert b.native()["error"] == "inbox recovery pending"
        assert b.cursor()["timeline"]["itemId"] == b.history[index]["itemId"]
        assert not b.attempts
    for _ in range(2):
        assert b.native()["ok"]
        assert b.attempts == [("oq-test", "Ref: oq-test valid")]


@pytest.mark.parametrize("author, error", [
    ({}, "inbox history gap"),
    ({"createdBy": None}, "inbox history page unverified"),
    ({"creationSource": None}, "inbox history page unverified"),
])
def test_5083_unseen_correction_preserves_possible_reply(corrected_history, author, error):
    b = corrected_history
    b.human(501, "Ref: oq-test early", **author)
    before = b.cursor()
    for _ in range(2):
        assert b.native()["error"] == error
        assert b.cursor() == before and not b.attempts


@pytest.mark.parametrize("damage", [
    "ambiguous", "different-cut", "foreign-thread", "missing-author", "truncated",
    "duplicate", "out-of-order", "bad-position", "bad-next", "regressed", "timeout",
])
def test_5083_unverified_page_has_no_effects(sparse_history, damage):
    b = sparse_history
    b.human(501)
    before = b.cursor()
    read = b.read

    def damaged(name, args):
        page = read(name, args)
        rows = page["items"]
        if "beforePosition" in args:
            if damage == "ambiguous":
                rows[-2]["text"] = rows[-1]["text"]
            if damage == "different-cut":
                rows[-1]["text"] = "changed"
        else:
            if damage == "timeout":
                raise TimeoutError("private-marker")
            if damage == "foreign-thread":
                page["thread"]["threadId"] = "other"
            if damage == "missing-author":
                rows[2]["createdBy"] = None
            if damage == "truncated":
                rows[2]["textTruncated"] = True
            if damage == "duplicate":
                rows[-1]["messageId"] = rows[2]["messageId"]
            if damage == "out-of-order":
                rows[-3], rows[-2] = rows[-2], rows[-3]
            if damage == "bad-position":
                rows[-2]["position"] = True
            if damage == "bad-next":
                page["nextPosition"] += 1
            if damage == "regressed":
                page["thread"]["itemCount"] -= 1
        return page

    b.read = damaged
    result = b.native()
    assert not result["ok"] and result["error"] and "private-marker" not in str(result)
    assert b.cursor() == before and not b.attempts
    assert len(b.pages) <= 2


@pytest.mark.parametrize("changed", [None, "target", "author", "id", "text", "offline"])
def test_5083_failed_send_blocks_later_replies(sparse_history, changed):
    b = sparse_history
    b.human(501, "Ref: oq-test first")
    b.human(502, "Ref: oq-test second")
    b.fail = True
    assert b.native()["retryable"] and len(b.attempts) == 1
    b.fail = False
    cursor = b.cursor()
    if changed == "target":
        state = watch.load_state(b.path)
        state["entries"]["oq-test"]["status"] = "cleared"
        watch.save_state(b.path, state)
        assert b.native()["ignored"][0]["reason"] == "reply-target-changed"
        assert len(b.attempts) == 1
    elif changed:
        if changed == "offline":
            b.read = None
        elif changed == "text":
            b.history[501]["text"] = "Ref: oq-test changed"
        elif changed == "id":
            b.history[501]["itemId"] = "different"
        else:
            b.history[501]["createdBy"] = "agent"
        result = b.native()
        assert not result["ok"] and b.cursor() == cursor and len(b.attempts) == 1
    else:
        assert not b.native()["ok"]
        assert [msg for _, msg in b.attempts] == ["Ref: oq-test first"] * 2 + ["Ref: oq-test second"]
        assert not b.cursor()["retry_routes"]


def test_5083_short_pages_withdrawal_and_steady_reply(sparse_history, tmp_path):
    b = sparse_history
    state = watch.load_state(b.path)
    state["entries"]["oq-old"] = dict(managed_by=watch.MANAGED_BY, status="cleared",
                                      pending_inbox_clear=True)
    watch.save_state(b.path, state)
    b.page_size = 12
    b.human(510, "unrelated chat")
    b.human(530, visibility="inherited")
    b.human(550, visibility="synthetic")
    b.human(570, sourceThreadId="other")
    b.human(605, "late chat")
    log = tmp_path / "internal.log"
    for _ in range(11):
        assert not b.native(log)["ok"]
        state = watch.load_state(b.path)
        assert state["last_inbox"]["status"] == "failed"
        assert state["entries"]["oq-old"]["inbox_clear_before"] == b.items
    b.history.append(dict(b.history[-1], position=b.items, itemId="fresh", messageId="fresh-id"))
    b.items += 1
    b.human(-1, "accept")
    b.page_size = 20
    assert b.native(log)["ok"]
    assert b.attempts == [("oq-test", "accept")]
    state = watch.load_state(b.path)
    assert state["last_inbox"]["status"] == "ok"
    assert "pending_inbox_clear" not in state["entries"]["oq-old"]
    assert "unrelated chat" not in log.read_text()
    assert sum(json.loads(line)["unaddressed_history"] for line in log.read_text().splitlines()) == 2


def test_5083_default_config_only_reads_with_one_deadline(sparse_history, monkeypatch):
    b = sparse_history
    keys = Path(watch._keys_env_path())
    keys.parent.mkdir(parents=True)
    keys.write_text("T3_MCP_URL=http://localhost/test\nT3_MCP_BEARER_TOKEN=synthetic\n")
    notifier = watch.MacT3Notifier(env={}, mac_thread_id="inbox")
    watcher = watch.OwnerQuestionWatcher(store=None, qt=qt, state_file=b.path, host="test",
                                         notifier=notifier, env={})
    assert watcher._history_reader() is None
    watcher.state_file = watch._default_state_file()
    watch.save_state(watcher.state_file, watch.load_state(b.path))
    deadlines = []

    def call(url, token, name, args, *, deadline):
        assert (url, token) == ("http://localhost/test", "synthetic")
        deadlines.append(deadline)
        return b.read(name, args)

    monkeypatch.setattr(qt, "_t3_mcp_tool_call", call)
    start = watch.time.monotonic()
    assert not watcher.ingest_inbox_replies()["ok"]
    assert len(deadlines) == 2 and deadlines[0] == deadlines[1]
    assert start < deadlines[0] <= watch.time.monotonic() + 15
    assert not notifier._mcp_available()
    watcher.env["T3_MCP_URL"] = ""
    assert watcher._history_reader() is None


def test_5083_streaming_assistant_can_finish_at_native_boundary(sparse_history):
    b = sparse_history
    b.history[-1].update(status="running", text="in progress")
    assert not b.native()["ok"] and not b.native()["ok"] and b.native()["ok"]
    b.history[-1].update(status="completed", text="now done")
    b.history.append(dict(b.history[-1], position=b.items, itemId="next", messageId="next-id"))
    b.items += 1
    b.human(-1, "accept")
    assert b.native()["ok"] and b.attempts == [("oq-test", "accept")]


@pytest.mark.parametrize("damage", ["itemId", "messageId", "continuation", "source"])
def test_5083_page_continuity_before_any_delivery(sparse_history, damage):
    b = sparse_history
    b.human(501)
    b.human(551)
    assert not b.native()["ok"]
    cursor = b.cursor()
    if damage == "continuation":
        del b.history[550:]
    elif damage == "source":
        b.human(552, creationSource="invalid")
    else:
        b.history[551][damage] = b.history[501][damage]
    assert not b.native()["ok"] and b.cursor() == cursor and len(b.attempts) == 1


def test_5083_early_reply_before_later_page_post(sparse_history):
    import hashlib

    b = sparse_history
    state = watch.load_state(b.path)
    state["entries"]["oq-test"].update(mac_thread_id="inbox", first_post_after=36404,
                                          message_digest=hashlib.sha256(b"new post\n").hexdigest())
    watch.save_state(b.path, state)
    b.human(551, "Ref: oq-test early")
    b.human(570, "new post", createdBy="agent", creationSource="mcp")
    b.human(600, "Ref: oq-test valid")
    assert not b.native()["ok"]
    assert b.native()["ignored"][0]["reason"] == "before-submitted-post"
    assert b.native()["ok"] and b.attempts == [("oq-test", "Ref: oq-test valid")]


def test_5083_beyond_cli_window_with_restart_and_deadline(sparse_history, monkeypatch):
    b = sparse_history
    for i in range(500):
        b.history.append(dict(b.history[-1], position=b.items, itemId=f"extra-{i}",
                              messageId=f"extra-message-{i}"))
        b.items += 1
    b.human(500, "Ref: oq-test first")
    b.human(-1, "Ref: oq-test last")
    before = b.cursor()
    with monkeypatch.context() as patch:
        ticks = iter((0, 0, 14, 14, 16))
        patch.setattr(watch.time, "monotonic", lambda: next(ticks))
        assert not b.native()["ok"]
    assert len(b.pages) == 2 and b.cursor() == before and not b.attempts
    for _ in range(12):
        assert not b.native()["ok"]
    assert b.native()["ok"]
    assert len(b.pages) == 16
    assert b.attempts == [("oq-test", "Ref: oq-test first"), ("oq-test", "Ref: oq-test last")]
    assert len(b.cursor()["timeline"]["recent"]) == 500


@pytest.mark.parametrize("loss", ["bridge", "replaced", "short-retry", "changed"])
def test_5083_observed_backlog_cannot_disappear(sparse_history, loss):
    b = sparse_history
    b.human(550, "Ref: oq-test lost")
    if loss == "bridge":
        read = b.read

        def hide_new(name, args):
            page = read(name, args)
            if "beforePosition" in args:
                del b.history[500:]
            return page

        b.read = hide_new
    elif loss == "replaced":
        assert not b.native()["ok"]
        del b.history[550:]
        for i in range(51):
            b.history.append(dict(b.history[-1], itemId=f"a-{i}", messageId=f"b-{i}", position=b.items))
            b.items += 1
        b.human(550, "Ref: oq-test new")
    else:
        b.human(501)
        b.human(520, "Ref: oq-test lost")
        b.fail = True
        assert b.native()["retryable"]
        b.fail = False
        b.page_size = 3
        assert not b.native()["ok"]
        if loss == "short-retry":
            del b.history[505:]
        else:
            b.history[505]["messageId"] = "different"
    before = b.cursor()
    attempts = b.attempts.copy()
    assert not b.native()["ok"] and b.cursor() == before and b.attempts == attempts


@pytest.mark.parametrize("ref", ["oq-test-", "oq-a--", "oq-test.", "oq-missing"])
def test_5083_history_requires_exact_receipt(sparse_history, ref):
    b = sparse_history
    b.human(502, f"Ref: {ref} accept")
    b.human(503, f"Ref: {ref} or oq-test reject")
    assert not b.native()["ok"] and not b.attempts


def test_5083_completed_sparse_range_cannot_sprout_replies(sparse_history):
    b = sparse_history
    assert not b.native()["ok"] and not b.native()["ok"] and b.native()["ok"]
    b.items += 10
    assert b.native()["ok"]
    before = b.cursor()
    b.history.append(dict(b.history[-1], position=b.items - 1, itemId="late", messageId="late-message"))
    b.human(-1, "unrelated chat")
    assert not b.native()["ok"] and b.cursor() == before and not b.attempts


def test_5083_promise_past_last_position_cannot_commit(sparse_history):
    b = sparse_history
    del b.history[502:]
    b.human(501)
    b.history[-1]["position"] = b.items - 1
    read = b.read

    def impossible(name, args):
        page = read(name, args)
        if "afterPosition" in args:
            page["hasMore"] = True
        return page

    b.read = impossible
    before = b.cursor()
    assert not b.native()["ok"] and not b.attempts and b.cursor() == before
    b.read = read
    assert b.native()["ok"] and len(b.attempts) == 1


def test_5084_origin_format_brief_and_whitespace_match(tmp_path):
    remote = _bare_remote(tmp_path)
    origin = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    rec = origin.create(dict(_routing_gate(), t3_thread_id="thr-5084-a", origin_thread_id="thr-5084-a"))
    rid = rec["receipt_id"]
    brief = _mixed_criteria()
    sub = qt.submit_brief(brief, receipt_id=rid, store=origin, prototype_shown=True,
                          t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not sub["refused"], sub
    full_rec = origin.lookup(rid)["receipt"]
    formatted = qt.format_brief(brief, receipt_id=rid, banner=full_rec.get("banner")).replace("\n", "\r\n") + "   \n\n\n"
    future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
    links = [{"environmentId": "env-1", "status": "reachable", "access": "full-access", "expiresAt": future}]

    def fake_runner(argv, timeout=15.0):
        if argv[1:4] == ["environment", "list", "--json"]:
            return 0, json.dumps(links), ""
        if argv[:4] == ["cmux", "vm", "list", "--json"]:
            return 0, json.dumps({"vms": [{"id": "vm-1", "displayName": "pi-cell-3"}]}), ""
        if argv[:3] == ["cmux", "vm", "list"]:
            return 1, "", "use json"
        return 0, json.dumps({
            "threadId": "thr-5084-a",
            "thread": {
                "threadId": "thr-5084-a", "pinned": True, "snoozed": False,
                "archived": False, "settled": False, "readOnly": False,
                "parentThreadId": None, "relationshipToParent": None,
                "link": "[Q](t3-thread://v2/env-1/thr-5084-a)",
            },
            "messages": [{"role": "assistant", "text": "[10:00 AM] " + formatted}],
        }), ""

    notifier = FakeNotifier()
    watcher, _mac, _sf = _mac_watcher(remote, tmp_path, notifier, cmux_bin="cmux")
    watcher.notifier.t3_bin = "t3"
    watcher.runner = fake_runner
    assert rid in watcher._visible_origins({rid: full_rec})

    # Quoted copy must NOT count as visible origin delivery.
    def quote_runner(argv, timeout=15.0):
        rc, out, err = fake_runner(argv, timeout=timeout)
        if "thread" in argv and "show" in argv:
            d = json.loads(out)
            d["messages"][0]["text"] = "> " + formatted.replace("\r\n", "\n> ")
            return 0, json.dumps(d), ""
        return rc, out, err

    watcher.runner = quote_runner
    assert rid not in watcher._visible_origins({rid: full_rec})


def test_5084_settling_grace_defers_reachable_but_surfaces_unlinked_immediately(tmp_path):
    remote = _bare_remote(tmp_path)
    origin = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    rec = origin.create(dict(_routing_gate(), t3_thread_id="thr-5084-g", origin_thread_id="thr-5084-g"))
    rid = rec["receipt_id"]
    sub = qt.submit_brief(_mixed_criteria(), receipt_id=rid, store=origin, prototype_shown=True,
                          t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not sub["refused"], sub
    future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
    links = [{"environmentId": "env-1", "status": "reachable", "access": "full-access", "expiresAt": future}]

    def make_runner(*, active_run, status):
        def _run(argv, timeout=15.0):
            if argv[1:4] == ["environment", "list", "--json"]:
                return 0, json.dumps(links), ""
            if argv[:4] == ["cmux", "vm", "list", "--json"]:
                return 0, json.dumps({"vms": [{"id": "vm-1", "displayName": "pi-cell-3"}]}), ""
            if argv[:3] == ["cmux", "vm", "list"]:
                return 1, "", "use json"
            return 0, json.dumps({
                "threadId": "thr-5084-g",
                "thread": {
                    "threadId": "thr-5084-g", "pinned": True, "snoozed": False,
                    "archived": False, "settled": False, "readOnly": False,
                    "status": status, "activeRunId": active_run,
                    "parentThreadId": None, "relationshipToParent": None,
                    "link": "[Q](t3-thread://v2/env-1/thr-5084-g)",
                },
                "messages": [{"role": "assistant", "text": "still working"}],
            }), ""
        return _run

    notifier = FakeNotifier()
    watcher, _mac, _sf = _mac_watcher(remote, tmp_path, notifier, cmux_bin="cmux")
    watcher.notifier.t3_bin = "t3"
    watcher.runner = make_runner(active_run="run-live", status="running")
    watcher.env["OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S"] = "90"
    out1, rc1 = watcher.poll()
    assert rc1 == 0 and rid in out1["deferred_settling"] and not notifier.surfaces

    # Completed origin turn without brief MUST surface immediately (no 90s stall).
    watcher.runner = make_runner(active_run=None, status="completed")
    out_done, rc_done = watcher.poll()
    assert rc_done == 0 and out_done["surfaced"] == [rid] and len(notifier.surfaces) == 1

    # Grace disabled on active turn -> surfaces immediately.
    notifier2 = FakeNotifier()
    watcher2, _m2, _sf2 = _mac_watcher(remote, tmp_path / "g0", notifier2, cmux_bin="cmux")
    watcher2.notifier.t3_bin = "t3"
    watcher2.runner = make_runner(active_run="run-live", status="running")
    watcher2.env["OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S"] = "0"
    out2, rc2 = watcher2.poll()
    assert rc2 == 0 and out2["surfaced"] == [rid] and len(notifier2.surfaces) == 1

    # Unreachable cell surfaces immediately even with grace=90.
    notifier3 = FakeNotifier()
    watcher3, _m3, _sf3 = _mac_watcher(remote, tmp_path / "u", notifier3, cmux_bin="cmux")
    watcher3.notifier.t3_bin = "t3"
    watcher3.env["OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S"] = "90"
    watcher3.runner = lambda argv, timeout=15.0: (0, "[]", "")
    out3, rc3 = watcher3.poll()
    assert rc3 == 0 and out3["surfaced"] == [rid] and len(notifier3.surfaces) == 1


def test_5084_timeout_after_delivery_reconciles_without_duplicate(tmp_path):
    remote = _bare_remote(tmp_path)
    origin = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    rec = origin.create(dict(_routing_gate(), origin_thread_id="thr-5084-t"))
    rid = rec["receipt_id"]
    sub = qt.submit_brief(_mixed_criteria(), receipt_id=rid, store=origin, prototype_shown=True,
                          t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not sub["refused"], sub
    full_rec = origin.lookup(rid)["receipt"]
    msg = watch.build_mac_question_message(full_rec, current_host="mac", qt=qt)

    calls = {"surface": 0, "show_mode": "present"}

    class TimeoutOnceNotifier(FakeNotifier):
        t3_bin = "t3"

        def surface(self, receipt, message, **kw):
            calls["surface"] += 1
            return {"ok": False, "surfaced": False, "error": "t3 thread send failed rc=124: timeout"}

    notifier = TimeoutOnceNotifier(mac_thread_id="mac-inbox")
    watcher, _mac, state_file = _mac_watcher(remote, tmp_path, notifier, cmux_bin="cmux")

    def fake_runner(argv, timeout=15.0):
        if "show" in argv:
            if calls["show_mode"] == "unreadable":
                return 124, "", "timeout"
            return 0, json.dumps({
                "threadId": "mac-inbox",
                "messages": [{"role": "assistant", "text": msg}],
            }), ""
        return 0, "[]", ""

    watcher.runner = fake_runner
    # Poll 1: send times out with rc=124 -> surface_error
    out1, rc1 = watcher.poll()
    assert rc1 == 0 and calls["surface"] == 1
    assert watch.load_state(str(state_file))["entries"][rid]["status"] == "surface_error"

    # Poll 2a: inbox unreadable -> fail closed, do NOT resend
    calls["show_mode"] = "unreadable"
    watcher.poll()
    assert calls["surface"] == 1
    assert watch.load_state(str(state_file))["entries"][rid]["status"] == "surface_error"

    # Poll 2b: inbox readable and already contains message -> promote without resend!
    calls["show_mode"] = "present"
    out3, rc3 = watcher.poll()
    assert rc3 == 0 and calls["surface"] == 1
    entry = watch.load_state(str(state_file))["entries"][rid]
    assert entry["status"] == "active" and entry["reconciled_after_surface_error"] is True
    assert rid in out3["surfaced"]


def test_5169_webhook_delivery_and_url_validation(tmp_path):
    assert watch._validate_webhook_url("https://example.com/hook") == "https://example.com/hook"
    assert watch._validate_webhook_url("http://127.0.0.1:9999/hook") == "http://127.0.0.1:9999/hook"
    assert watch._validate_webhook_url("http://example.com/hook") is None
    assert watch._validate_webhook_url("ftp://example.com/hook") is None

    posted = []

    def poster(url, payload, timeout):
        posted.append((url, payload))
        return 202, "accepted"

    n = watch.MacT3Notifier(
        mac_thread_id="mac-fb",
        webhook_url="https://example.com/webhook/abc",
        webhook_poster=poster,
    )
    res = n.surface({"receipt_id": "oq-wh-1"}, "Hello phone brief")
    assert res["ok"] is True and res["delivery_mode"] == "webhook"
    assert len(posted) == 1
    body = posted[0][1]
    assert body["event"] == "owner_question_fallback"
    assert body["receipt_id"] == "oq-wh-1"
    assert body["replayKey"].startswith("oq-wh-1:")
    import base64
    assert base64.b64decode(body["payload_b64"]).decode("utf-8") == "Hello phone brief"


def test_5169_parse_structured_reply():
    brief = {
        "gate_type": "decision",
        "options": [
            {"label": "Keep", "description": "Keep current schedule"},
            {"label": "Change", "description": "Switch to hourly"},
        ],
    }
    assert watch.parse_structured_reply("A", brief)["option_label"] == "Keep"
    assert watch.parse_structured_reply("b: ship it", brief)["option_label"] == "Change"
    assert watch.parse_structured_reply("b: ship it", brief)["note"] == "ship it"
    assert watch.parse_structured_reply("2", brief)["option_label"] == "Change"
    assert watch.parse_structured_reply("Option 1 - yes", brief)["option_label"] == "Keep"
    assert watch.parse_structured_reply("Ref: oq-123 Keep", brief)["option_label"] == "Keep"
    # Negative controls: prose and out-of-range numbers MUST pass through as None.
    assert watch.parse_structured_reply("Actually wait a second", brief) is None
    assert watch.parse_structured_reply("All cells look fine", brief) is None
    assert watch.parse_structured_reply("9", brief) is None
    assert watch.parse_structured_reply("C", brief) is None

    crit_brief = {"gate_type": "criteria_check", "criteria": "Error rate < 1%", "validation_plan": "Run canary."}
    assert watch.parse_structured_reply("Approve criteria", crit_brief)["option_label"] == "Approve criteria"
    assert watch.parse_structured_reply("Wait, change threshold to 0.5%", crit_brief) is None


def test_5169_legacy_inbox_cursor_snapshot_and_drain(tmp_path):
    remote = _bare_remote(tmp_path)
    origin = qt.ReceiptStore(root=str(tmp_path / "origin"), remote=str(remote), host="pi-cell-3")
    rec = origin.create(dict(_routing_gate(), origin_thread_id="thr-leg"))
    rid = rec["receipt_id"]
    sub = qt.submit_brief(_mixed_criteria(), receipt_id=rid, store=origin, prototype_shown=True,
                          t3_client=type("Offline", (), {"context": lambda self: {}})())
    assert not sub["refused"], sub
    full_rec = origin.lookup(rid)["receipt"]
    msg = watch.build_mac_question_message(full_rec, current_host="mac", qt=qt)
    digest = hashlib.sha256((msg.strip() + "\n").encode()).hexdigest()
    m0_key = watch._inbox_message_key({"id": "m0", "role": "assistant", "text": msg}, {})
    m0_anchor = "assistant:" + m0_key

    notifier = FakeNotifier(mac_thread_id="new-fb")
    watcher, _mac, state_file = _mac_watcher(remote, tmp_path, notifier, cmux_bin="cmux")
    watcher.notifier.t3_bin = "t3"
    watcher.env["OWNER_QUESTION_WATCH_LEGACY_INBOX_THREAD_IDS"] = "old-inbox"

    # Seed legacy primary cursor pointing at old-inbox with an active entry bound to old-inbox.
    state = watch.load_state(str(state_file))
    state["entries"][rid] = {
        "receipt_id": rid, "managed_by": watch.MANAGED_BY, "scope": "foreign",
        "status": "active", "submitted": True, "origin_host": "pi-cell-3",
        "t3_thread_id": "thr-leg", "group_key": watch.group_key_for(full_rec),
        "mac_thread_id": "old-inbox", "message": msg, "message_digest": digest,
        "body_digest": hashlib.sha256(watch._submitted_body(full_rec, qt).encode()).hexdigest(),
    }
    state["inbox_cursor"] = {
        "thread_id": "old-inbox", "initialized_at": "2027-01-01T00:00:00Z",
        "processed_keys": [m0_key], "through": m0_anchor,
        "unique": True, "overlap": [m0_anchor],
        "position": 1, "minimum_position": 1, "item_count": 1, "remaining": 0,
        "retry_routes": {}, "retry_offsets": {}, "visible_posts": [digest],
    }
    watch.save_state(str(state_file), state)

    sent_remote = []

    def fake_runner(argv, timeout=15.0):
        if "show" in argv and "new-fb" in argv:
            return 0, json.dumps({"threadId": "new-fb", "thread": {"threadId": "new-fb", "itemCount": 0}, "messages": []}), ""
        if "show" in argv and "old-inbox" in argv:
            return 0, json.dumps({
                "threadId": "old-inbox", "thread": {"threadId": "old-inbox", "itemCount": 2},
                "messages": [
                    {"id": "m0", "role": "assistant", "text": msg},
                    {"id": "m1", "role": "user", "text": "2"},
                ],
            }), ""
        if argv[:4] == ["cmux", "vm", "list", "--json"]:
            return 0, json.dumps({"vms": [{"id": "vm-1", "displayName": "pi-cell-3"}]}), ""
        if argv[:3] == ["cmux", "vm", "list"]:
            return 1, "", "use json"
        if "send" in argv:
            sent_remote.append(argv[-1])
            return 0, "ok", ""
        return 0, "[]", ""

    watcher.runner = fake_runner
    res = watcher.ingest_inbox_replies()
    assert res["ok"] is True, res
    assert len(res["routed"]) == 1 and res["routed"][0]["receipt_id"] == rid
    assert sent_remote and "Selected: B" in sent_remote[0] and "Verbatim: 2" in sent_remote[0]
    after = watch.load_state(str(state_file))
    assert after["inbox_cursor"]["thread_id"] == "new-fb"
    assert after["legacy_inbox_cursors"]["old-inbox"]["thread_id"] == "old-inbox"

