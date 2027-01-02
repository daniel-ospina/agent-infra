#!/usr/bin/env python3
"""owner_question_watch.py — outbound-only Mac watcher & reply relay (#4994).

Cloud cells never receive inbound access to the Mac (#4952 zero-peer-link policy).
The shared canonical owner-question receipt store (Git CAS, configured via
`ORCH_QUESTION_RECEIPT_REMOTE`) determines which human gates are OPEN:

  * `poll` reads OPEN submitted human-gate receipts whose `origin_host` is not
    this host, checks for a visible origin delivery, and otherwise posts a Mac entry per
    `receipt_id` (persisted in a local state file, atomic write), keeps the Mac
    entry pinned while any question on the same `(origin_host, t3_thread_id)`
    remains OPEN, and clears/unpins it only after the last OPEN gate on that
    origin thread closes (fail-closed on unmeasured peer listings).
  * `reply` resolves `origin_host` -> cmux VM id via `cmux vm list` and sends
    the reply via outbound cmux, resolving t3 on the cell before running
        t3 thread send <t3_thread_id> <message>
    (positional args, never a `--message` flag). Delivery is idempotent: a
    canonical `reply_delivered_at` marker is checked first, and recorded via
    `ReceiptStore.mark_reply_delivered()` ONLY after `cmux` exits 0. A failed or
    offline send leaves the receipt retryable with no false delivery marker.

The watcher reads existing outbound T3 links and uses outbound cmux probes.
It never creates a link or opens a listener.

STATED HOST BOUNDARIES
----------------------
* Mac T3 surfacing: posting into a Mac T3 inbox thread uses the local `t3` CLI
  (`t3 thread send <mac-thread-id> <message>`, configured with
  `OWNER_QUESTION_WATCH_T3_THREAD_ID`). Pin/unpin writes are MCP-only in T3
  0.1.16 (`T3_MCP_URL` / `T3_MCP_BEARER_TOKEN`); when those credentials are
  absent the watcher returns a structured `native_action_required` payload
  (exact `t3_thread_organize` actions) instead of claiming a pin/unpin that did
  not happen. With no Mac inbox thread configured and no MCP write access, the
  entry is still recorded once in local state with `native_action_required`.
* Origin unpin: the cell's T3 MCP write token is injected per-thread, not into a
  generic `cmux vm exec` shell. The origin lane's own
  `owner_question(action="status", ...)` / `audit_open_human_gates` unpins under
  the shared fail-closed last-open guard. The watcher clears/unpins the Mac
  entry only on last-open and leaves origin unpin to that shared guard (or to an
  explicit `OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD` outbound hook if configured).
* Deep links: included when the receipt carries a `thread_link`/`link` field;
  otherwise the owning `t3_thread_id` + `origin_host` are stated plainly.
* Host identity: `cmux vm <verb>` addresses the NAME column while `pi-cell-N` is a
  LABEL; `resolve_vm_id` matches either and refuses ambiguity. Cells must stamp a
  unique addressable `origin_host` (`ORCH_QUESTION_RECEIPT_HOST=pi-cell-N` in the
  cell keys.env / T3 service env); a generic shared hostname (`cmux`) fails closed
  with `host-unaddressable` unless mapped via `OWNER_QUESTION_WATCH_HOST_MAP`.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import datetime
import errno
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import socket
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from typing import Any, Callable, Dict, Iterator, List, Optional, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

DEFAULT_STATE_REL = os.path.join(".pi", "agent", "state", "owner-question-watch.json")
DEFAULT_LOG_REL = os.path.join(".pi", "agent", "state", "owner-question-watch.log")
DEFAULT_RECEIPT_REL = os.path.join(".pi", "agent", "state", "owner-questions")
DEFAULT_MAX_LOG_BYTES = 512 * 1024
DEFAULT_HEALTH_MAX_AGE_S = 300.0
INBOX_MESSAGES_LIMIT = 50
INBOX_STEADY_LIMIT = 8
PROCESSED_CURSOR_CAP = 500
_LOCK_WAIT_SLICE_S = 0.05

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2
EXIT_UNMEASURED = 3

MANAGED_BY = "owner_question_watch"
_THREAD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$")
_HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$")
_CMUX_TIMEOUT_S = 30.0
_T3_TIMEOUT_S = 15.0
ORIGIN_SETTLE_GRACE_S = 90.0
_RECONCILE_READ_LIMIT = 20


# ── question_triage loading ──────────────────────────────────────────────────────────────────

def _find_question_triage() -> str:
    candidates = []
    override = str(os.environ.get("ORCH_QUESTION_TRIAGE_PY") or "").strip()
    if override:
        candidates.append(override)
    # A farm update installs the watcher and its shared predicate together.
    # Prefer that pair over an unrelated checkout in AGENT_INFRA_PATH.
    candidates.append(os.path.join(os.path.dirname(HERE), "question_triage.py"))
    for root in (
        REPO_ROOT,
        str(os.environ.get("AGENT_INFRA_PATH") or "").strip(),
        os.path.dirname(os.path.dirname(HERE)),
    ):
        if root:
            candidates.append(os.path.join(root, "mcp-servers", "orchestrator",
                                           "question_triage.py"))
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    candidates.extend([
        os.path.join(home, "agent-infra", "mcp-servers", "orchestrator",
                     "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "scripts", "fleet", "question_triage.py"),
        os.path.join(home, ".pi", "agent", "mcp-servers", "orchestrator",
                     "question_triage.py"),
    ])
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    raise RuntimeError("question_triage.py not found (set ORCH_QUESTION_TRIAGE_PY)")


def load_question_triage(path: Optional[str] = None) -> Any:
    module_path = path or _find_question_triage()
    name = "owner_question_triage_under_test"
    spec = importlib.util.spec_from_file_location(name, module_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load question_triage from %s" % module_path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


# ── config / env helpers ─────────────────────────────────────────────────────────────────────

def _default_state_file() -> str:
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    return os.path.join(home, DEFAULT_STATE_REL)


def _default_receipt_dir() -> str:
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    return os.path.join(home, DEFAULT_RECEIPT_REL)


def _default_log_file() -> str:
    home = os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
    return os.path.join(home, DEFAULT_LOG_REL)


def _is_default_state_file(state_file: Optional[str]) -> bool:
    if not state_file:
        return True
    return os.path.abspath(state_file) == os.path.abspath(_default_state_file())


def _keys_env_path(env: Optional[Dict[str, str]] = None) -> str:
    src = os.environ if env is None else env
    home = src.get("CELL_HOME") or src.get("HOME") or os.path.expanduser("~")
    return os.path.join(home, ".pi", "agent", "keys.env")


def parse_keys_env(path: str) -> Dict[str, str]:
    """Non-executing, trust-checked KEY=VALUE reader (never sources/evaluates the file).

    Mirrors `question_triage._read_keys_env_var`: requires a regular file owned by the
    current uid and not group/other writable (`st_mode & 0o022 == 0`).
    """
    out: Dict[str, str] = {}
    try:
        st = os.stat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
            return out
        if st.st_mode & 0o022:
            return out
    except OSError:
        return out
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        return out
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        changed = True
        while changed:
            changed = False
            for prefix in ("export", "readonly"):
                if (line.startswith(prefix) and len(line) > len(prefix)
                        and line[len(prefix)] in (" ", "\t")):
                    line = line[len(prefix):].lstrip()
                    changed = True
            if (line.startswith("declare") and len(line) > 7
                    and line[7] in (" ", "\t")):
                rest = line[7:].lstrip()
                if rest.startswith("-x") and (len(rest) == 2 or rest[2] in (" ", "\t")):
                    line = rest[2:].lstrip()
                    changed = True
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", key):
            continue
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        out[key] = val
    return out


_KEYS_ENV_CONFIG_KEYS = (
    "ORCH_QUESTION_RECEIPT_REMOTE",
    "OWNER_QUESTION_WATCH_T3_THREAD_ID",
    "OWNER_QUESTION_WATCH_HOST_MAP",
    "OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD",
    "ORCH_QUESTION_RECEIPT_HOST",
    "OWNER_QUESTION_WATCH_WEBHOOK_URL",
    "OWNER_QUESTION_WATCH_LEGACY_INBOX_THREAD_IDS",
    "OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S",
)


def resolve_watch_config(*, remote_arg: Optional[str] = None,
                         host_arg: Optional[str] = None,
                         state_file: Optional[str] = None,
                         env: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    """Resolve watcher config from explicit args -> env (including `""` opt-out) -> keys.env.

    `keys.env` is consulted ONLY when the default state file is in use, so isolated
    synthetic runs passing `--state-file` never pick up production routing settings.
    """
    src = os.environ if env is None else env
    use_keys_env = _is_default_state_file(state_file)
    keys_vals = parse_keys_env(_keys_env_path(src)) if use_keys_env else {}
    resolved: Dict[str, str] = {}
    for key in _KEYS_ENV_CONFIG_KEYS:
        if key in src:
            resolved[key] = str(src.get(key) or "").strip()
        elif use_keys_env:
            resolved[key] = str(keys_vals.get(key) or "").strip()
        else:
            resolved[key] = ""
    if remote_arg is not None:
        resolved["ORCH_QUESTION_RECEIPT_REMOTE"] = str(remote_arg).strip()
    if host_arg:
        resolved["ORCH_QUESTION_RECEIPT_HOST"] = str(host_arg).strip()
    return resolved


def resolve_remote(remote_arg: Optional[str] = None, *, state_file: Optional[str] = None,
                   env: Optional[Dict[str, str]] = None) -> str:
    return resolve_watch_config(
        remote_arg=remote_arg, state_file=state_file, env=env
    )["ORCH_QUESTION_RECEIPT_REMOTE"]


def resolve_host(host_arg: Optional[str] = None, *, state_file: Optional[str] = None,
                 env: Optional[Dict[str, str]] = None) -> str:
    src = os.environ if env is None else env
    if host_arg:
        return str(host_arg).strip()
    cfg_host = resolve_watch_config(state_file=state_file, env=src)["ORCH_QUESTION_RECEIPT_HOST"]
    if cfg_host:
        return cfg_host
    alt = str(src.get("ORCH_HOST_NAME") or "").strip()
    if alt:
        return alt
    return socket.gethostname()


def _parse_iso_utc(raw: Any) -> Optional[datetime.datetime]:
    text = str(raw or "").strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.astimezone(datetime.timezone.utc)


@contextlib.contextmanager
def watch_lock(state_file: str, *, blocking: bool = False,
               timeout_s: float = 10.0) -> Iterator[bool]:
    """OS-released single-instance flock beside `state_file` (mode 0600)."""
    lock_path = state_file + ".lock"
    parent = os.path.dirname(os.path.abspath(lock_path))
    os.makedirs(parent, exist_ok=True)
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    acquired = False
    try:
        if not blocking:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
            except OSError as exc:
                if exc.errno not in (errno.EAGAIN, errno.EACCES):
                    raise
        else:
            deadline = time.monotonic() + max(0.0, timeout_s)
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    acquired = True
                    break
                except OSError as exc:
                    if exc.errno not in (errno.EAGAIN, errno.EACCES):
                        raise
                    if time.monotonic() >= deadline:
                        break
                    time.sleep(_LOCK_WAIT_SLICE_S)
        yield acquired
    finally:
        if acquired:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
        try:
            os.close(fd)
        except OSError:
            pass


def _append_rolling_log(log_file: str, record: Dict[str, Any],
                        *, max_bytes: int = DEFAULT_MAX_LOG_BYTES) -> None:
    """Append one compact JSONL line to a 0600 log file capped at `max_bytes`."""
    parent = os.path.dirname(os.path.abspath(log_file))
    os.makedirs(parent, exist_ok=True)
    line = (json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
    try:
        if max_bytes > 0 and os.path.exists(log_file):
            cur_size = os.path.getsize(log_file)
            if cur_size + len(line) > max_bytes:
                with open(log_file, "rb") as fh:
                    existing = fh.read()
                keep_budget = max(0, max_bytes - len(line))
                tail = existing[-keep_budget:] if keep_budget > 0 else b""
                nl = tail.find(b"\n")
                if nl != -1 and nl + 1 < len(tail):
                    tail = tail[nl + 1:]
                tmp = "%s.tmp.%d.%s" % (log_file, os.getpid(), os.urandom(4).hex())
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                try:
                    with os.fdopen(fd, "wb") as fh:
                        fh.write(tail + line)
                        fh.flush()
                        os.fsync(fh.fileno())
                    os.replace(tmp, log_file)
                finally:
                    try:
                        if os.path.exists(tmp):
                            os.unlink(tmp)
                    except OSError:
                        pass
                return
        fd = os.open(log_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(line)
            fh.flush()
    except OSError:
        pass


def _now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# ── durable watcher state (atomic write) ─────────────────────────────────────────────────────

class StateError(RuntimeError):
    pass


def load_state(path: str) -> Dict[str, Any]:
    if not os.path.exists(path):
        return {"version": 1, "entries": {}, "groups": {}}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:  # noqa: BLE001
        raise StateError("watcher state unreadable: %s: %s" % (type(exc).__name__, exc))
    if not isinstance(data, dict):
        raise StateError("watcher state is not a JSON object")
    entries = data.get("entries")
    groups = data.get("groups")
    if entries is not None and not isinstance(entries, dict):
        raise StateError("watcher state entries is not an object")
    if groups is not None and not isinstance(groups, dict):
        raise StateError("watcher state groups is not an object")
    data.setdefault("version", 1)
    data.setdefault("entries", {})
    data.setdefault("groups", {})
    return data


def save_state(path: str, state: Dict[str, Any]) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp = "%s.tmp.%d.%s" % (path, os.getpid(), os.urandom(4).hex())
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    finally:
        try:
            if os.path.exists(tmp):
                os.unlink(tmp)
        except OSError:
            pass


# ── cmux transport helpers ───────────────────────────────────────────────────────────────────

def _remote_t3_argv(cmux_bin: str, vm_id: str, *args: str) -> List[str]:
    """Resolve t3 in the noninteractive cell shell before a single execution."""
    # sh -c consumes "t3" as $0. Keep thread IDs and message text in "$@".
    # Never retry with another binary after a possibly successful send.
    script = """\
bin=$(command -v t3) || bin=
if ! [ -f "$bin" ] || ! [ -x "$bin" ]; then
    [ -n "$HOME" ] || exit 127
    bin="$HOME/.local/bin/t3"
    [ -f "$bin" ] && [ -x "$bin" ] || exit 127
fi
exec "$bin" "$@"
"""
    return [cmux_bin, "vm", "exec", vm_id, "--", "sh", "-c", script, "t3", *args]


def default_runner(argv: List[str], *, timeout: float = _CMUX_TIMEOUT_S,
                   input_text: Optional[str] = None) -> Tuple[int, str, str]:
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout,
                           input=input_text)
        return p.returncode, p.stdout or "", p.stderr or ""
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except OSError as exc:
        return 127, "", "%s: %s" % (type(exc).__name__, exc)


def _find_cmux(explicit: Optional[str] = None, *, env: Optional[Dict[str, str]] = None) -> Optional[str]:
    src = os.environ if env is None else env
    for cand in (explicit, src.get("OWNER_QUESTION_WATCH_CMUX"), src.get("CMUX_BIN"),
                 src.get("CAP_CMUX_BIN")):
        if cand and os.path.isfile(str(cand)) and os.access(str(cand), os.X_OK):
            return str(cand)
    path = src.get("PATH", os.environ.get("PATH", ""))
    for directory in path.split(os.pathsep):
        if not directory:
            continue
        cand = os.path.join(directory, "cmux")
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    fallback = "/Applications/cmux.app/Contents/Resources/bin/cmux"
    if os.path.isfile(fallback) and os.access(fallback, os.X_OK):
        return fallback
    return None


_GENERIC_HOSTS = frozenset({"cmux", "localhost", "localhost.localdomain",
                            "unknown", "host", "box"})
_STATUS_WORDS = frozenset({"running", "reachable", "linked", "stopped", "starting", "paused",
                           "unknown", "name", "vm", "id", "label", "state", "-"})


def _load_host_map(env: Optional[Dict[str, str]] = None) -> Tuple[Optional[Dict[str, str]], Optional[str]]:
    """Explicit alias -> cell label/VM-name mapping (JSON inline or a JSON file path)."""
    src = os.environ if env is None else env
    raw = str(src.get("OWNER_QUESTION_WATCH_HOST_MAP") or "").strip()
    if not raw:
        return {}, None
    try:
        if raw.startswith("{"):
            data = json.loads(raw)
        else:
            with open(raw, "r", encoding="utf-8") as fh:
                data = json.load(fh)
    except (OSError, ValueError) as exc:
        return None, "host map unreadable: %s: %s" % (type(exc).__name__, exc)
    if not isinstance(data, dict):
        return None, "host map must be a JSON object mapping host aliases to cell labels/names"
    out: Dict[str, str] = {}
    for key, val in data.items():
        if not isinstance(key, str) or not isinstance(val, str) or not key.strip() or not val.strip():
            return None, "host map entries must be non-empty strings"
        out[key.strip()] = val.strip()
    return out, None


def _match_vm_table(text: str, want: str) -> Tuple[Optional[str], Optional[str]]:
    """Parse `cmux vm list/ls` table: NAME column is addressable; LABEL is a later column."""
    rows: List[List[str]] = []
    for line in (text or "").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts and parts[0] == "*":
            parts = parts[1:]
        if not parts:
            continue
        if parts[0].lower() == "name":
            continue
        if set(parts[0]) <= set("-= "):
            continue
        if not _HOST_RE.match(parts[0]):
            continue
        rows.append(parts)
    matches = set()
    for parts in rows:
        name = parts[0]
        cols = [name] + [c for c in parts[1:] if c.lower() not in _STATUS_WORDS]
        if want in cols:
            matches.add(name)
    if len(matches) > 1:
        return None, ("ambiguous-host: %r matches multiple cmux VM names (%s) — refusing to guess"
                      % (want, ", ".join(sorted(matches))))
    if not matches:
        return None, None
    return next(iter(matches)), None


def _match_vm_json(text: str, want: str) -> Tuple[Optional[str], Optional[str]]:
    try:
        data = json.loads(text)
    except ValueError:
        return None, None
    items = None
    if isinstance(data, dict):
        if isinstance(data.get("vms"), list):
            items = data["vms"]
        elif isinstance(data.get("machines"), list):
            items = data["machines"]
    elif isinstance(data, list):
        items = data
    if not isinstance(items, list):
        return None, None
    matches = set()
    for item in items:
        if not isinstance(item, dict):
            continue
        vid = str(item.get("id") or item.get("name") or "").strip()
        if not vid:
            continue
        ids = {vid,
               str(item.get("displayName") or "").strip(),
               str(item.get("name") or "").strip()}
        if want in ids:
            matches.add(vid)
    if len(matches) > 1:
        return None, ("ambiguous-host: %r matches multiple cmux VM ids (%s) — refusing to guess"
                      % (want, ", ".join(sorted(matches))))
    if not matches:
        return None, None
    return next(iter(matches)), None


def resolve_vm_id(cmux_bin: str, origin_host: str, *,
                  runner: Callable[..., Tuple[int, str, str]] = default_runner,
                  timeout: float = _CMUX_TIMEOUT_S,
                  env: Optional[Dict[str, str]] = None) -> Dict[str, Any]:
    """Resolve `origin_host` (cell label or id) -> cmux addressable VM NAME.

    Mirrors `remote_dispatch._resolve_box`: `cmux vm <verb>` addresses the NAME column (the first
    column of the table / JSON `id`), while `pi-cell-N` is a LABEL later in the row. An explicit
    `OWNER_QUESTION_WATCH_HOST_MAP` alias map is applied first; generic shared hostnames (`cmux`)
    fail closed with `host-unaddressable`; ambiguous matches fail closed.
    """
    if not origin_host or not _HOST_RE.match(origin_host):
        return {"ok": False, "status": "host-unresolvable", "error": "invalid origin_host"}
    host_map, map_err = _load_host_map(env)
    if map_err is not None:
        return {"ok": False, "status": "host-map-invalid", "error": map_err}
    mapped = bool(host_map and origin_host in host_map)
    want = host_map[origin_host] if mapped else origin_host
    if want.lower() in _GENERIC_HOSTS:
        return {
            "ok": False, "status": "host-unaddressable",
            "error": ("origin_host %r is a shared/non-addressable hostname; set "
                      "ORCH_QUESTION_RECEIPT_HOST=<cell label or VM name> in the cell keys.env / "
                      "T3 service env, or map it via OWNER_QUESTION_WATCH_HOST_MAP" % want),
        }
    errors: List[str] = []
    probes = (
        ("table", [cmux_bin, "vm", "list"]),
        ("json", [cmux_bin, "vm", "list", "--json"]),
        ("table", [cmux_bin, "vm", "ls"]),
    )
    for kind, argv in probes:
        rc, out, err = runner(argv, timeout=timeout)
        if rc != 0:
            detail = (err or "").strip()[:120]
            errors.append("rc=%s%s" % (rc, (": " + detail) if detail else ""))
            continue
        if kind == "json":
            vm_id, aerr = _match_vm_json(out, want)
        else:
            vm_id, aerr = _match_vm_table(out, want)
        if aerr:
            return {"ok": False, "status": "ambiguous-host", "error": aerr}
        if vm_id:
            return {"ok": True, "status": "resolved", "vm_id": vm_id, "source": kind,
                    "origin_host": origin_host, "resolved_from": want, "mapped": mapped}
    return {
        "ok": False,
        "status": "host-unresolvable",
        "error": "cmux vm list could not resolve %r (%s)"
                 % (want, "; ".join(errors[:2]) or "no matching row"),
    }


# ── Mac T3 notifier ──────────────────────────────────────────────────────────────────────────

def _native_action_required(thread_id: str, *, for_pin: bool) -> Dict[str, Any]:
    tid = str(thread_id or "").strip()
    if for_pin:
        actions = [
            {"action": "unsnooze", "threadId": tid},
            {"action": "pin", "threadId": tid},
            {"action": "mark_unread", "threadId": tid, "best_effort": True},
        ]
        verify = {"tool": "t3_thread_list", "expect": {"pinned": True},
                  "note": "read back pinned=true before treating the gate as surfaced"}
    else:
        actions = [{"action": "unpin", "threadId": tid}] if tid else []
        verify = {"tool": "t3_thread_list", "expect": {"pinned": False},
                  "thread_ids": [tid] if tid else [],
                  "note": "read back pinned=false before treating it as unpinned"}
    return {
        "tool": "t3_thread_organize",
        "thread_id": tid,
        "actions": actions,
        "mark_unread_best_effort": bool(for_pin),
        "verify": verify,
        "reason": "no local T3 MCP write connection in this process",
    }


def _normalize_brief_text(text: str) -> str:
    """Normalize harmless line-ending/blank-line/trailing-space drift without weakening exact match."""
    norm = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    norm = "\n".join(line.rstrip(" \t") for line in norm.split("\n"))
    norm = re.sub(r"\n{3,}", "\n\n", norm)
    return norm.strip()


def _validate_webhook_url(raw: str) -> Optional[str]:
    """Allow HTTPS webhooks or loopback HTTP (for isolated tests); reject everything else."""
    url = str(raw or "").strip()
    if not url:
        return None
    try:
        parsed = urllib.parse.urlparse(url)
    except ValueError:
        return None
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    if not host or parsed.username is not None or parsed.password is not None:
        return None
    if scheme == "https":
        return url
    if scheme == "http" and host in ("127.0.0.1", "localhost", "::1"):
        return url
    return None


def _parse_legacy_thread_ids(raw: str, *, exclude: str = "") -> List[str]:
    out: List[str] = []
    seen = {exclude.strip()} if exclude else set()
    for part in str(raw or "").split(","):
        tid = part.strip()
        if not tid or tid in seen or not _THREAD_ID_RE.fullmatch(tid):
            continue
        seen.add(tid)
        out.append(tid)
    return out


def _resolve_origin_settle_grace(env: Dict[str, str]) -> float:
    raw = str(env.get("OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S") or "").strip()
    if not raw:
        return ORIGIN_SETTLE_GRACE_S
    try:
        val = float(raw)
    except ValueError:
        return ORIGIN_SETTLE_GRACE_S
    return max(0.0, val)


def _receipt_settle_age_s(rec: Dict[str, Any], now_dt: datetime.datetime) -> Optional[float]:
    for key in ("brief_submitted_at", "submitted_at", "updated_at", "created_at"):
        dt = _parse_iso_utc(rec.get(key))
        if dt is not None:
            age = (now_dt - dt).total_seconds()
            if age < -5.0:
                return None
            return max(0.0, age)
    return None


def _extract_brief_option_labels(brief: Optional[Dict[str, Any]]) -> Optional[List[str]]:
    if not isinstance(brief, dict):
        return None
    opts = brief.get("options")
    if not isinstance(opts, list) or not opts:
        return None
    labels: List[str] = []
    seen = set()
    for i, opt in enumerate(opts, 1):
        if isinstance(opt, dict):
            lbl = str(opt.get("label") or opt.get("name") or opt.get("title") or "").strip()
        else:
            lbl = str(opt or "").strip()
            if ":" in lbl:
                lbl = lbl.split(":", 1)[0].strip()
        if not lbl:
            lbl = "Option %d" % i
        key = lbl.casefold()
        if key in seen:
            return None
        seen.add(key)
        labels.append(lbl)
    return labels


def parse_structured_reply(raw_text: str, brief: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    """Map unambiguous shorthand (`A`, `1`, `B: note`, exact label, `Approve criteria`) to an option."""
    if not isinstance(brief, dict):
        return None
    text = (raw_text or "").strip()
    if not text:
        return None
    # Strip optional leading `Ref: oq-...` address prefix before matching option tokens.
    body = re.sub(r"(?i)^ref:\s*oq-[A-Za-z0-9._-]+\s+", "", text).strip()
    if not body:
        return None
    # Single-line matching only for shorthand/label parsing; preserve multiline prose verbatim.
    first_line, sep, rest = body.partition("\n")
    head = first_line.strip()
    if not head:
        return None
    extra_lines = rest.strip() if sep else ""

    gate_type = str(brief.get("gate_type") or "").strip()
    if gate_type == "criteria_check" or (
        (brief.get("criteria") or brief.get("validation_plan")) and not brief.get("options")
    ):
        mc = re.fullmatch(r"(?i)approve\s+criteria(?:\s*[:\-–—.]\s*(.*))?", head)
        if mc:
            note = " ".join(p for p in ((mc.group(1) or "").strip(), extra_lines) if p)
            return {
                "matched": True, "kind": "criteria_approval",
                "option_index": None, "option_label": "Approve criteria",
                "note": note, "raw": raw_text,
            }

    labels = _extract_brief_option_labels(brief)
    if not labels:
        return None

    # 1) Exact option label (case-insensitive), optionally followed by delimiter + note.
    for idx, lbl in enumerate(labels):
        pat = r"(?i)" + re.escape(lbl) + r"(?:\s*[:\-–—.]\s*(.*))?"
        ml = re.fullmatch(pat, head)
        if ml:
            note = " ".join(p for p in ((ml.group(1) or "").strip(), extra_lines) if p)
            return {
                "matched": True, "kind": "exact_label",
                "option_index": idx, "option_label": lbl,
                "note": note, "raw": raw_text,
            }

    # 2) Standalone letter (`A`, `Option A`, `A: note`, `A - note`, `A) note`, `A. note`).
    if len(labels) <= 26:
        ma = re.fullmatch(r"(?i)(?:option\s+)?([A-Za-z])(?:\s*[:\-–—).]\s*(.*))?", head)
        if ma:
            idx = ord(ma.group(1).upper()) - ord("A")
            if 0 <= idx < len(labels):
                note = " ".join(p for p in ((ma.group(2) or "").strip(), extra_lines) if p)
                return {
                    "matched": True, "kind": "letter",
                    "option_index": idx, "option_label": labels[idx],
                    "note": note, "raw": raw_text,
                }

    # 3) Standalone 1-based number (`1`, `Option 1`, `1: note`, `1 - note`).
    mn = re.fullmatch(r"(?i)(?:option\s+)?(\d+)(?:\s*[:\-–—).]\s*(.*))?", head)
    if mn:
        idx = int(mn.group(1)) - 1
        if 0 <= idx < len(labels):
            note = " ".join(p for p in ((mn.group(2) or "").strip(), extra_lines) if p)
            return {
                "matched": True, "kind": "number",
                "option_index": idx, "option_label": labels[idx],
                "note": note, "raw": raw_text,
            }
    return None


def _default_webhook_post(url: str, payload: Dict[str, Any], timeout: float) -> Tuple[int, str]:
    body = json.dumps(payload, sort_keys=True).encode("utf-8")
    req = urllib.request.Request(
        url, data=body, method="POST",
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return int(resp.status), resp.read(2048).decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        return int(exc.code), "http_%d" % exc.code
    except Exception as exc:  # noqa: BLE001
        return 0, type(exc).__name__


class MacT3Notifier:
    """Surfaces foreign-host questions into the Mac T3 inbox thread (outbound local write).

    The MAC inbox thread id comes from OWNER_QUESTION_WATCH_T3_THREAD_ID (or an
    explicit constructor arg). Posting uses OWNER_QUESTION_WATCH_WEBHOOK_URL when
    configured (event-driven webhook with Base64 payload + replayKey) and
    otherwise the local `t3` CLI; pin/unpin uses the local T3 MCP endpoint
    (T3_MCP_URL / T3_MCP_BEARER_TOKEN). Missing write credentials never claim
    success — they return exact `native_action_required`.
    """

    def __init__(self, *, env: Optional[Dict[str, str]] = None,
                 runner: Callable[..., Tuple[int, str, str]] = default_runner,
                 t3_bin: Optional[str] = None,
                 mac_thread_id: Optional[str] = None,
                 webhook_url: Optional[str] = None,
                 webhook_poster: Optional[Callable[[str, Dict[str, Any], float], Tuple[int, str]]] = None,
                 mcp_call: Optional[Callable[[str, Dict[str, Any]], Dict[str, Any]]] = None,
                 qt_module: Any = None,
                 timeout: float = _T3_TIMEOUT_S) -> None:
        self.env = dict(os.environ if env is None else env)
        self.runner = runner
        self.timeout = timeout
        self.qt = qt_module
        self.mcp_call = mcp_call
        self.webhook_poster = webhook_poster
        self.mac_thread_id = str(
            mac_thread_id if mac_thread_id is not None
            else (self.env.get("OWNER_QUESTION_WATCH_T3_THREAD_ID") or "")
        ).strip()
        self.webhook_url = str(
            webhook_url if webhook_url is not None
            else (self.env.get("OWNER_QUESTION_WATCH_WEBHOOK_URL") or "")
        ).strip()
        self.t3_bin = self._find_t3(t3_bin)

    def _find_t3(self, explicit: Optional[str]) -> Optional[str]:
        # An explicit override that is not executable is a named failure, not a silent fallback.
        override = explicit
        if not override:
            override = self.env.get("T3_BIN") or self.env.get("OWNER_QUESTION_WATCH_T3_BIN")
        if override:
            return str(override) if (os.path.isfile(str(override))
                                     and os.access(str(override), os.X_OK)) else None
        path = self.env.get("PATH", os.environ.get("PATH", ""))
        for directory in path.split(os.pathsep):
            if not directory:
                continue
            cand = os.path.join(directory, "t3")
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                return cand
        for cand in (os.path.expanduser("~/.local/bin/t3"), "/opt/homebrew/bin/t3",
                     "/usr/local/bin/t3"):
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                return cand
        return None

    def _mcp_available(self) -> bool:
        return self.mcp_call is not None or bool(
            (self.env.get("T3_MCP_URL") or "").strip()
            and (self.env.get("T3_MCP_BEARER_TOKEN") or "").strip())

    def _call_tool(self, name: str, args: Dict[str, Any]) -> Dict[str, Any]:
        if self.mcp_call is not None:
            return self.mcp_call(name, args)
        qt = self.qt
        if qt is None:
            raise RuntimeError("question_triage module required for T3 MCP calls")
        url = (self.env.get("T3_MCP_URL") or "").strip()
        token = (self.env.get("T3_MCP_BEARER_TOKEN") or "").strip()
        return qt._t3_mcp_tool_call(url, token, name, args, timeout=self.timeout)

    def _organize(self, action: str, thread_id: str) -> Dict[str, Any]:
        return self._call_tool("t3_thread_organize",
                               {"action": action, "threadId": thread_id})

    def surface(self, receipt: Dict[str, Any], message: str, *, group_key: str = "",
                mac_thread_id: str = "") -> Dict[str, Any]:
        rid = str(receipt.get("receipt_id") or "")
        mac_tid = str(mac_thread_id or self.mac_thread_id or "").strip()
        out: Dict[str, Any] = {
            "ok": False, "surfaced": False, "entry_id": rid, "mac_thread_id": mac_tid,
            "native_action_required": None, "error": None,
        }
        if not mac_tid:
            out["native_action_required"] = {
                "kind": "mac_inbox_thread_required",
                "reason": ("no Mac T3 inbox thread configured "
                           "(set OWNER_QUESTION_WATCH_T3_THREAD_ID) and no local T3 MCP write "
                           "connection — post this entry into Mac T3 natively"),
                "receipt_id": rid,
                "message": message,
            }
            return out
        if self.webhook_url:
            valid_url = _validate_webhook_url(self.webhook_url)
            if not valid_url:
                out["error"] = "invalid webhook URL (https or loopback http required)"
                return out
            digest = hashlib.sha256(message.encode("utf-8")).hexdigest()
            replay_key = "%s:%s" % (rid or "notice", digest[:16])
            payload = {
                "event": "owner_question_fallback",
                "receipt_id": rid,
                "replayKey": replay_key,
                "payload_b64": base64.b64encode(message.encode("utf-8")).decode("ascii"),
            }
            poster = self.webhook_poster or _default_webhook_post
            status_code, detail = poster(valid_url, payload, self.timeout)
            if 200 <= int(status_code) < 300:
                out["surfaced"] = True
                out["ok"] = True
                out["delivery_mode"] = "webhook"
                out["replay_key"] = replay_key
                return out
            out["error"] = "webhook delivery failed status=%s: %s" % (
                status_code, str(detail)[:120])
            out["delivery_ambiguous"] = (int(status_code) == 0 or int(status_code) >= 500)
            return out
        if not self.t3_bin:
            # A missing local t3 binary is a transport failure: retry on the next poll rather than
            # recording an active entry whose question was never posted.
            out["error"] = "t3 CLI binary not found on PATH or ~/.local/bin"
            out["native_action_required"] = None
            out["delivery_ambiguous"] = False
            return out
        rc, stdout, stderr = self.runner(
            [self.t3_bin, "thread", "send", mac_tid, message],
            timeout=self.timeout,
        )
        if rc != 0:
            err_text = (stderr or stdout).strip()[:200]
            out["error"] = "t3 thread send failed rc=%s: %s" % (rc, err_text)
            out["delivery_ambiguous"] = (int(rc) == 124 or "timeout" in err_text.lower())
            return out
        out["surfaced"] = True
        out["ok"] = True
        out["delivery_mode"] = "cli"
        return out

    def pin_group(self, group: Dict[str, Any], entry: Dict[str, Any]) -> Dict[str, Any]:
        mac_tid = str(group.get("mac_thread_id") or entry.get("mac_thread_id")
                      or self.mac_thread_id or "").strip()
        if not mac_tid:
            return {"ok": False, "native_action_required": {
                "kind": "mac_inbox_thread_required",
                "reason": "no Mac T3 inbox thread id to pin",
            }}
        if not self._mcp_available():
            return {"ok": False, "native_action_required": _native_action_required(mac_tid, for_pin=True)}
        errors: List[str] = []
        try:
            self._organize("unsnooze", mac_tid)
            self._organize("pin", mac_tid)
            self._organize("mark_unread", mac_tid)
        except Exception as exc:  # noqa: BLE001
            msg = str(exc)
            if "no completed run to mark unread" not in msg.lower():
                errors.append(msg)
        if errors:
            return {"ok": False, "error": "; ".join(errors),
                    "native_action_required": _native_action_required(mac_tid, for_pin=True)}
        return {"ok": True, "mac_thread_id": mac_tid}

    def unpin_group(self, group: Dict[str, Any], entry: Dict[str, Any]) -> Dict[str, Any]:
        mac_tid = str(group.get("mac_thread_id") or entry.get("mac_thread_id")
                      or self.mac_thread_id or "").strip()
        if not mac_tid:
            return {"ok": False, "native_action_required": {
                "kind": "mac_inbox_thread_required",
                "reason": "no Mac T3 inbox thread id to unpin",
            }}
        if not self._mcp_available():
            return {"ok": False, "native_action_required": _native_action_required(mac_tid, for_pin=False)}
        try:
            self._organize("unpin", mac_tid)
        except Exception as exc:  # noqa: BLE001
            return {"ok": False, "error": str(exc),
                    "native_action_required": _native_action_required(mac_tid, for_pin=False)}
        return {"ok": True, "mac_thread_id": mac_tid}


# ── message rendering ────────────────────────────────────────────────────────────────────────

def _submitted_body(receipt: dict, qt: Any) -> str:
    # Older cached criteria reminders omitted options. Prefer the submitted source.
    brief = receipt.get("brief")
    if isinstance(brief, dict) and brief and hasattr(qt, "reminder_text"):
        return qt.reminder_text(brief, receipt_id=str(receipt.get("receipt_id") or "")).strip()
    return str(receipt.get("brief_text") or receipt.get("reminder_text") or "").strip()


def build_mac_question_message(receipt: Dict[str, Any], *, current_host: str,
                               qt: Any = None) -> str:
    rid = str(receipt.get("receipt_id") or "")
    origin_host = str(receipt.get("origin_host") or "")
    t3_thread_id = str(receipt.get("t3_thread_id") or receipt.get("origin_thread_id") or "")
    repo = str(receipt.get("repo") or "")
    issue_ref = str(receipt.get("issue_ref") or "")
    pr_number = receipt.get("pr_number")
    brief = receipt.get("brief") if isinstance(receipt.get("brief"), dict) else {}
    body = _submitted_body(receipt, qt)
    title = ""
    if isinstance(brief, dict):
        title = str(brief.get("title") or "").strip()
    if not title:
        first_line = body.splitlines()[0].lstrip("# ").strip() if body else ""
        title = first_line or ("Owner question on %s" % (origin_host or "a cloud lane"))
    link = str(receipt.get("thread_link") or receipt.get("link") or "").strip()
    # Clean phone-sized copy: zero raw CLI commands, flags, or internal tool names.
    header = ["**Decision needed** — %s" % title]
    origin_bits = [origin_host or "cloud lane"]
    if repo:
        origin_bits.append(repo)
    if issue_ref:
        origin_bits.append(issue_ref)
    if pr_number not in (None, ""):
        origin_bits.append("PR #%s" % pr_number)
    header.append("Origin: %s" % " · ".join(origin_bits))
    header.append("Ref: %s" % rid)
    if link:
        header.append("Link: %s" % link)
    footer = [
        "",
        "Reply directly in this thread to answer (include `Ref: %s` if more than one question is open)." % rid,
    ]
    return "\n".join(header + ["", body] + footer).strip() + "\n"


# ── group / scope helpers ────────────────────────────────────────────────────────────────────

def _origin_thread_id(rec: Dict[str, Any]) -> str:
    return str(rec.get("t3_thread_id") or rec.get("origin_thread_id") or "").strip()


def group_key_for(rec: Dict[str, Any]) -> str:
    return "%s|%s" % (str(rec.get("origin_host") or "").strip(), _origin_thread_id(rec))


def _submitted_open(rec: Dict[str, Any], qt: Any) -> bool:
    if not isinstance(rec, dict):
        return False
    if str(rec.get("state") or "OPEN").upper() != "OPEN":
        return False
    if qt is not None and hasattr(qt, "_is_submitted_human_gate_receipt"):
        try:
            return bool(qt._is_submitted_human_gate_receipt(rec))
        except Exception:  # noqa: BLE001
            return False
    if (rec.get("human_gate") is not True or rec.get("stale") is True or rec.get("superseded_by")
            or ("brief_submitted" in rec and rec["brief_submitted"] is not True)):
        return False
    return bool((isinstance(rec.get("brief"), dict) and rec["brief"])
                or (isinstance(rec.get("brief_text"), str) and rec["brief_text"].strip()))


def _origin_thread_reachable(show: Any, tid: str, links: list) -> bool:
    if not isinstance(show, dict) or show.get("error") or show.get("threadId", tid) != tid:
        return False
    thread = show.get("thread")
    if (not isinstance(thread, dict) or thread.get("threadId") != tid
            or thread.get("archived") is not False or thread.get("readOnly")
            or thread.get("parentThreadId") is not None
            or thread.get("relationshipToParent") is not None):
        return False
    link = thread.get("link")
    if not isinstance(link, str):
        return False
    if link.startswith("[") and link.endswith(")"):
        link = link.rpartition("](")[2][:-1]
    elif link.startswith("<") and link.endswith(">"):
        link = link[1:-1]
    match = re.fullmatch(r"t3-thread://v2/([\w.-]+)/" + re.escape(tid), link)
    if not match:
        return False
    peers = [p for p in links if isinstance(p, dict) and p.get("environmentId") == match[1]]
    if len(peers) != 1:
        return False
    peer = peers[0]
    expiry = _parse_iso_utc(peer.get("expiresAt"))
    return bool(
        peer.get("status") == "reachable" and not peer.get("lastError")
        and peer.get("access") in ("approval-required", "auto-accept-edits", "auto", "full-access")
        and expiry and expiry > datetime.datetime.now(datetime.timezone.utc)
    )


def _visible_origin_messages(show: Any, tid: str, links: list) -> set:
    """Bind the VM's thread to an accessible Mac link by ID, never by display name."""
    if not _origin_thread_reachable(show, tid, links):
        return set()
    thread = show.get("thread")
    if (thread.get("pinned") is not True or thread.get("snoozed") is not False
            or thread.get("settled") is not False):
        return set()
    messages = show.get("messages")
    if not isinstance(messages, list):
        return set()
    return {_normalize_brief_text(re.sub(r"^\[\d\d:\d\d [AP]M\]\s+", "", m["text"].strip()))
            for m in messages if isinstance(m, dict) and m.get("role") == "assistant"
            and isinstance(m.get("text"), str)}


def _changed_post(entry: dict, rec: dict, qt: Any) -> bool:
    """Ignore header metadata changes, but never answer a different submitted question."""
    if rec.get("reply_delivered_at"):
        return False
    message = entry.get("message") or ""
    if not message.startswith("**Decision needed** —"):
        return False
    expected = _submitted_body(rec, qt)
    if "body_digest" in entry:
        return entry["body_digest"] != hashlib.sha256(expected.encode("utf-8")).hexdigest()
    # A legacy title can contain blank lines. Anchor on the reference line.
    header = re.search(r"\nRef: " + re.escape(rec["receipt_id"]) + r"\n(?:Link: [^\n]*\n)?\n", message)
    posted = message.rpartition("\n\nReply directly in this thread")[0]
    return not header or posted[header.end():] != expected


def _premature_post(entry: Dict[str, Any], rec: Dict[str, Any], qt: Any) -> bool:
    """Recognize only the old Stage 1 body. Headers and issue metadata can change."""
    if entry.get("submitted") or rec.get("reply_delivered_at") or not rec.get("question"):
        return False
    message = str(entry.get("message") or "")
    if not message.startswith("**Decision needed** —") or not hasattr(qt, "reminder_text"):
        return False
    body = message.partition("\n\n")[2].partition("\n\nReply directly in this thread")[0]
    # submit_brief replaces gate_type. Stage 1 had just two possible renderings.
    routing = {"title": rec["question"], "context": rec.get("context_summary") or ""}
    return any(body == qt.reminder_text(dict(routing, gate_type=gate),
                                        receipt_id=rec.get("receipt_id", "")).strip()
               for gate in ("", "criteria_check"))


_DISAMBIGUATION_PREFIX = "More than one decision is open"
_AGENT_SEND_PREFIX = "[T3 Code: the agent in T3 thread"
_RECEIPT_ID_RE = re.compile(r"\boq-[A-Za-z0-9][A-Za-z0-9._-]{2,}\b")
_PR_REF_RE = re.compile(r"\bPR\s*#\s*(\d+)\b", re.I)
_ISSUE_NUM_RE = re.compile(r"(?:^|[^A-Za-z0-9/])#(\d+)\b")


def _issue_number_from_ref(issue_ref: str) -> str:
    m = re.search(r"#(\d+)\s*$", str(issue_ref or "").strip())
    return m.group(1) if m else ""


def _inbox_message_key(msg: Dict[str, Any], occ_counts: Dict[Tuple[str, str], int]) -> str:
    text = str(msg.get("text") or "")
    digest = hashlib.sha256(text.encode("utf-8")).hexdigest()[:24]
    msg_id = str(msg.get("id") or msg.get("messageId") or "").strip()
    if msg_id:
        return "id:%s:%s" % (msg_id, digest)
    run_id = str(msg.get("runId") or "").strip()
    pair = (run_id, digest)
    occ = occ_counts.get(pair, 0) + 1
    occ_counts[pair] = occ
    if run_id:
        return "run:%s:%d:%s" % (run_id, occ, digest)
    return "txt:%d:%s" % (occ, digest)


def _is_watcher_post(text: str, known_digests: set) -> bool:
    stripped = (text or "").strip()
    if not stripped:
        return True
    if hashlib.sha256(stripped.encode("utf-8")).hexdigest() in known_digests:
        return True
    if hashlib.sha256((stripped + "\n").encode("utf-8")).hexdigest() in known_digests:
        return True
    if stripped.startswith(("**Decision needed** —", "[owner-question] ", _DISAMBIGUATION_PREFIX)):
        return True
    return False


def _match_reply_target(text: str, active_entries: List[Dict[str, Any]],
                        all_entries: Dict[str, Any], *,
                        visible: Optional[set] = None,
                        later_posts: Optional[set] = None,
                        retry: Optional[dict] = None) -> Tuple[Optional[Dict[str, Any]], str, List[Dict[str, Any]]]:
    """Match an ordinary user reply to an active foreign entry; never guess when ambiguous."""
    active_by_rid = {str(e.get("receipt_id") or ""): e for e in active_entries if e.get("receipt_id")}
    # Retry the original delivery or clarification. A later post cannot join
    # the choices, and a withdrawal cannot turn a clarification into a send.
    if retry:
        bound = []
        for rid, digest in retry.items():
            entry = active_by_rid.get(rid)
            if not entry or entry.get("message_digest") != digest:
                return None, "reply-target-changed", []
            bound.append(entry)
        if len(bound) == 1:
            return bound[0], "bound-retry", []
        return None, "ambiguous", bound
    mentioned_rids = _RECEIPT_ID_RE.findall(text or "")
    if mentioned_rids:
        matched_active = [active_by_rid[r] for r in dict.fromkeys(mentioned_rids) if r in active_by_rid]
        if later_posts and any(e.get("message_digest") in later_posts for e in matched_active):
            return None, "before-submitted-post", []
        if len(matched_active) == 1 and len(set(mentioned_rids)) == 1:
            return matched_active[0], "explicit-receipt-id", []
        if len(matched_active) > 1:
            return None, "ambiguous", matched_active
        # Explicit reference points to a cleared/withdrawn or unknown receipt; never divert it.
        if any(r in all_entries for r in mentioned_rids):
            return None, "ignored-non-active-ref", []
        return None, "unknown-ref", []

    # Poll can post a fallback after the reply but before intake. Only exclude
    # a later post when the transcript covers its first appearance.
    if later_posts:
        active_entries = [e for e in active_entries if e.get("message_digest") not in later_posts]

    pr_nums = set(_PR_REF_RE.findall(text or ""))
    issue_nums = set(_ISSUE_NUM_RE.findall(text or ""))

    def references(entry):
        pr = str(entry.get("pr_number") or "")
        issue = _issue_number_from_ref(str(entry.get("issue_ref") or ""))
        return pr in pr_nums or issue in issue_nums or pr in issue_nums

    # A successful delivery can close one question mid-batch. It still
    # blocks a plain reply or a shared number, but not a distinct reference.
    for entry in all_entries.values():
        if not isinstance(entry, dict) or entry.get("managed_by") != MANAGED_BY:
            continue
        if (entry.get("status") == "awaiting_submission"
                or (entry.get("status") == "active" and entry.get("corrected")
                    and entry.get("message_digest") not in (visible or set()))):
            return None, "awaiting-submission", []
        if entry.get("pending_inbox_clear") and (
                not entry.get("inbox_answered") or not (pr_nums or issue_nums) or references(entry)):
            return None, "awaiting-submission", []

    if pr_nums or issue_nums:
        matched = [entry for entry in active_entries if references(entry)]
        if len(matched) == 1:
            return matched[0], "explicit-issue-or-pr", []
        if len(matched) > 1:
            return None, "ambiguous", matched
        return None, "unknown-ref", []

    if len(active_entries) == 1:
        return active_entries[0], "single-active", []
    if len(active_entries) > 1:
        return None, "ambiguous", list(active_entries)
    return None, "no-active", []


def _format_disambiguation_notice(candidates: List[Dict[str, Any]]) -> str:
    lines = ["%s — please include the Ref id in your reply so it goes to the right lane:" % _DISAMBIGUATION_PREFIX]
    for entry in sorted(candidates, key=lambda e: str(e.get("receipt_id") or "")):
        rid = str(entry.get("receipt_id") or "")
        origin = str(entry.get("origin_host") or "cloud lane")
        issue = str(entry.get("issue_ref") or "")
        pr = entry.get("pr_number")
        extra = " · ".join(x for x in (origin, issue, ("PR #%s" % pr) if pr not in (None, "") else "") if x)
        lines.append("- Ref: %s (%s)" % (rid, extra) if extra else "- Ref: %s" % rid)
    return "\n".join(lines)


# ── watcher ──────────────────────────────────────────────────────────────────────────────────

class OwnerQuestionWatcher:
    def __init__(self, *, store: Any, qt: Any, state_file: str, host: str,
                 notifier: Any = None, cmux_bin: Optional[str] = None,
                 runner: Callable[..., Tuple[int, str, str]] = default_runner,
                 env: Optional[Dict[str, str]] = None) -> None:
        self.store = store
        self.qt = qt
        self.state_file = state_file
        self.host = host
        self.env = dict(os.environ if env is None else env)
        self.notifier = notifier if notifier is not None else MacT3Notifier(
            env=self.env, runner=runner, qt_module=qt)
        self.runner = runner
        self.cmux_bin = cmux_bin or _find_cmux(env=self.env)

    # ── fail-closed helper ─────────────────────────────────────────────────────────────────

    def _inbox_thread(self) -> str:
        return str(getattr(self.notifier, "mac_thread_id", "") or "").strip()

    def _canonical_open(self) -> Tuple[Optional[Dict[str, Any]], Optional[Dict[str, Any]]]:
        """Return (list_open_receipts_result, error_dict) — fail closed unless canonical was read.

        A shared store with a clean canonical read and *unmigrated local* rollout receipts
        reports `lookup_status == "local_only"`, `authoritative == False`, `exit_code == 3`
        (no `errors`). That is a complete canonical snapshot plus protected local rows, so the
        watcher processes the canonical foreign rows and leaves the local rows untouched.
        Any error, an unreachable remote, or an unmeasured read abstains.
        """
        res = self.qt.list_open_receipts(store=self.store)
        errors = res.get("errors") or []
        status = str(res.get("lookup_status") or "")
        remote = str(getattr(self.store, "remote", "") or "").strip()
        if not remote:
            return None, {
                "ok": False, "abstained": True, "reason": "no-shared-remote",
                "lookup_status": status, "coverage": res.get("coverage"),
                "authoritative": res.get("authoritative"), "errors": errors,
                "exit_code": res.get("exit_code"),
            }
        canonical_clean = (not errors) and status in ("canonical", "local_only")
        if not canonical_clean:
            return None, {
                "ok": False, "abstained": True, "reason": "unmeasured-or-incomplete",
                "lookup_status": res.get("lookup_status"),
                "coverage": res.get("coverage"),
                "authoritative": res.get("authoritative"),
                "errors": errors,
                "exit_code": res.get("exit_code"),
            }
        return res, None

    def _abstain(self, reason: str, detail: Any, *, extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        """Preserve existing watcher entries; record only the failed poll metadata."""
        out: Dict[str, Any] = {
            "ok": False, "abstained": True, "reason": reason, "detail": detail,
            "surfaced": [], "deduped": [], "cleared": [], "unpins": [], "kept_pinned": [],
        }
        try:
            state = load_state(self.state_file)
            state["last_poll"] = {
                "at": _now_iso(), "status": "abstained", "reason": reason,
            }
            save_state(self.state_file, state)
        except StateError as exc:
            out["state_error"] = str(exc)
        if extra:
            out.update(extra)
        return out

    def _resolve_foreign_open(self) -> Tuple[Optional[Dict[str, Dict[str, Any]]], Optional[Dict[str, Any]],
                                             List[str], List[str], set]:
        """Resolve all holds before separating submitted deliveries from unpin guards."""
        res, err = self._canonical_open()
        if err is not None:
            return None, err, [], [], set()
        foreign: Dict[str, Dict[str, Any]] = {}
        skipped_local: List[str] = []
        skipped_unscoped: List[str] = []
        for row in res.get("receipts") or []:
            rid = str(row.get("receipt_id") or "").strip()
            if not rid:
                continue
            origin_host = str(row.get("origin_host") or "").strip()
            if not origin_host:
                skipped_unscoped.append(rid)
                continue
            if origin_host == self.host:
                skipped_local.append(rid)
                continue
            meta = self.store.lookup(rid)
            if not (meta.get("authoritative") is True and meta.get("found") is True
                    and meta.get("lookup_status") in ("found", "archived")):
                return None, {
                    "ok": False, "abstained": True, "reason": "receipt-lookup-unmeasured",
                    "receipt_id": rid, "lookup_status": meta.get("lookup_status"),
                    "error": meta.get("error"),
                }, skipped_local, skipped_unscoped, set()
            rec = meta.get("receipt") if isinstance(meta.get("receipt"), dict) else {}
            if rec.get("human_gate") is not True or str(rec.get("state") or "OPEN").upper() != "OPEN":
                continue
            rec_host = str(rec.get("origin_host") or origin_host).strip()
            if not rec_host:
                skipped_unscoped.append(rid)
                continue
            if rec_host == self.host:
                skipped_local.append(rid)
                continue
            rec = dict(rec)
            rec.setdefault("receipt_id", rid)
            rec["origin_host"] = rec_host
            foreign[rid] = rec
        local_open_tids = {
            str(r.get("t3_thread_id") or "").strip()
            for r in (res.get("receipts") or [])
            if str(r.get("origin_host") or "").strip() == self.host
            and str(r.get("t3_thread_id") or "").strip()
        }
        return foreign, None, skipped_local, skipped_unscoped, local_open_tids

    def _expected_origin_bodies(self, rid: str, rec: Dict[str, Any]) -> set:
        expected = set()
        brief = rec.get("brief")
        if not isinstance(brief, dict):
            return expected
        if hasattr(self.qt, "reminder_text"):
            expected.add(_normalize_brief_text(self.qt.reminder_text(brief, receipt_id=rid)))
        if hasattr(self.qt, "format_brief"):
            expected.add(_normalize_brief_text(self.qt.format_brief(brief, receipt_id=rid)))
            banner = str(rec.get("banner") or "").strip()
            if banner:
                expected.add(_normalize_brief_text(
                    self.qt.format_brief(brief, receipt_id=rid, banner=banner)))
        expected.discard("")
        return expected

    def _probe_origins(self, candidates: dict, *, prior_entries: Optional[dict] = None,
                       grace_s: Optional[float] = None) -> Tuple[set, set]:
        """Return `(origin_visible, deferred_settling)` for candidate foreign receipts (#5084)."""
        t3 = getattr(self.notifier, "t3_bin", None)
        if not candidates or not t3 or not self.cmux_bin:
            return set(), set()

        # The scheduled watcher holds its lock through inbox intake. Share one
        # timeout across link discovery, VM resolution (including retries) and reads.
        deadline = time.monotonic() + _T3_TIMEOUT_S

        def run(argv, *, timeout=_T3_TIMEOUT_S):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return 124, "", ""
            try:
                return self.runner(argv, timeout=min(timeout, remaining))
            except (OSError, UnicodeError, subprocess.TimeoutExpired):
                return 1, "", ""

        def read(argv):
            try:
                rc, out, _ = run(argv)
                return json.loads(out) if rc == 0 else None
            except (ValueError, RecursionError):
                return None

        links = read([t3, "environment", "list", "--json"])
        if not isinstance(links, list) or not links:
            return set(), set()
        settle_grace = _resolve_origin_settle_grace(self.env) if grace_s is None else max(0.0, grace_s)
        now_dt = datetime.datetime.now(datetime.timezone.utc)
        vms = {}
        shows = {}
        messages = {}
        visible = set()
        settling = set()
        for rid, rec in candidates.items():
            host, tid = rec["origin_host"], _origin_thread_id(rec)
            if host not in vms:
                result = resolve_vm_id(self.cmux_bin, host, runner=run, env=self.env)
                vms[host] = result.get("vm_id") if result.get("ok") else None
            if not vms[host]:
                continue
            if (host, tid) not in messages:
                show = read(_remote_t3_argv(self.cmux_bin, vms[host], "thread", "show", tid,
                                            "--messages", str(INBOX_STEADY_LIMIT), "--json"))
                shows[host, tid] = show
                messages[host, tid] = _visible_origin_messages(show, tid, links)
            # Re-render canonical forms from the submitted fields (#5084). A cached reminder
            # or pin can survive an edit, and an issue may carry multiple receipts.
            expected_set = self._expected_origin_bodies(rid, rec)
            if expected_set and any(exp in messages[host, tid] for exp in expected_set):
                visible.add(rid)
                continue
            prior = (prior_entries or {}).get(rid)
            is_new = not isinstance(prior, dict) or prior.get("status") == "deferred_settling"
            show_obj = shows[host, tid]
            thread_obj = (show_obj.get("thread") if isinstance(show_obj, dict) else None) or {}
            is_active_turn = bool(
                thread_obj.get("activeRunId")
                or str(thread_obj.get("status") or "").lower() in ("running", "in_progress", "streaming")
            )
            if (is_new and settle_grace > 0 and _origin_thread_reachable(show_obj, tid, links)
                    and thread_obj.get("pinned") is True and thread_obj.get("snoozed") is False
                    and thread_obj.get("settled") is False and is_active_turn):
                age_s = _receipt_settle_age_s(rec, now_dt)
                if age_s is not None and age_s < settle_grace:
                    settling.add(rid)
        return visible, settling

    def _visible_origins(self, candidates: dict) -> set:
        """Only new deliveries can choose the origin. An existing inbox post can have queued replies."""
        visible, _settling = self._probe_origins(candidates, grace_s=0.0)
        return visible

    def _reconcile_existing_inbox_post(self, rid: str, rec: Dict[str, Any], message: str,
                                       *, mac_tid: str) -> str:
        """Check whether an ambiguous prior send (`rc=124`/error) already landed in `mac_tid` (#5084).

        Returns `"present"`, `"absent"`, or `"unknown"` (fail closed on unreadable history).
        """
        if not mac_tid:
            return "absent"
        expected_msg = _normalize_brief_text(message)
        expected_body = _normalize_brief_text(_submitted_body(rec, self.qt))
        ref_marker = "Ref: %s" % rid
        deadline = time.monotonic() + getattr(self.notifier, "timeout", _T3_TIMEOUT_S)
        rows: Optional[List[Dict[str, Any]]] = None
        reader = self._history_reader()
        if reader is not None:
            try:
                page = reader(dict(threadId=mac_tid, view="messages", limit=_RECONCILE_READ_LIMIT,
                                   runLimit=1, maxCharsPerItem=20000), deadline)
                if isinstance(page, dict) and not page.get("error") and isinstance(page.get("items"), list):
                    rows = [
                        {
                            "text": str(it.get("text") or ""),
                            "automated": not (it.get("createdBy") == "user"
                                              and it.get("creationSource") in ("web", "mobile")),
                        }
                        for it in page["items"] if isinstance(it, dict)
                    ]
            except Exception:  # noqa: BLE001
                return "unknown"
        else:
            t3_bin = getattr(self.notifier, "t3_bin", None)
            if not t3_bin:
                return "unknown"
            try:
                rc, out, _ = self.runner(
                    [t3_bin, "thread", "show", mac_tid, "--messages", str(_RECONCILE_READ_LIMIT), "--json"],
                    timeout=getattr(self.notifier, "timeout", _T3_TIMEOUT_S),
                )
            except (OSError, UnicodeError, subprocess.TimeoutExpired):
                return "unknown"
            if rc != 0:
                return "unknown"
            try:
                show = json.loads(out)
            except ValueError:
                return "unknown"
            if not isinstance(show, dict) or show.get("error") or not isinstance(show.get("messages"), list):
                return "unknown"
            rows = [
                {
                    "text": str(m.get("text") or ""),
                    "automated": m.get("role") == "assistant",
                }
                for m in show["messages"] if isinstance(m, dict)
            ]
        if rows is None:
            return "unknown"
        for row in rows:
            if not row.get("automated"):
                continue
            norm = _normalize_brief_text(re.sub(r"^\[\d\d:\d\d [AP]M\]\s+", "", row["text"].strip()))
            if not norm or norm.startswith(">"):
                continue
            if norm == expected_msg:
                return "present"
            if ref_marker in norm and expected_body and expected_body in norm:
                return "present"
        return "absent"

    def _maybe_unpin_origin(self, entry: Dict[str, Any], group: Dict[str, Any]) -> Dict[str, Any]:
        """Last-open origin unpin attempt (outbound-only). Never claims success it cannot prove."""
        origin_host = str(entry.get("origin_host") or "").strip()
        t3_tid = str(entry.get("t3_thread_id") or entry.get("origin_thread_id") or "").strip()
        if not origin_host or not t3_tid:
            return {"status": "abstained", "attempted": False,
                    "reason": "missing-origin-scope"}
        hook_raw = str(self.env.get("OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD") or "").strip()
        if not hook_raw:
            return {
                "status": "deferred-to-origin-guard", "attempted": False,
                "reason": ("origin lane's owner_question(status)/audit unpins with the cell's local "
                           "T3 MCP credentials under the shared fail-closed last-open guard; an "
                           "outbound cmux exec has no T3 MCP write token"),
            }
        try:
            hook = json.loads(hook_raw)
            if not isinstance(hook, list) or not all(isinstance(x, str) and x for x in hook):
                raise ValueError("hook must be a JSON list of strings")
        except ValueError as exc:
            return {"status": "hook-invalid", "attempted": False,
                    "error": str(exc)}
        if not self.cmux_bin:
            return {"status": "cmux-absent", "attempted": False,
                    "error": "no cmux binary found for outbound origin unpin"}
        resolved = resolve_vm_id(self.cmux_bin, origin_host, runner=self.runner, env=self.env)
        if not resolved.get("ok"):
            return {"status": resolved.get("status") or "host-unresolvable", "attempted": False,
                    "error": resolved.get("error")}
        vm_id = resolved["vm_id"]
        argv = [self.cmux_bin, "vm", "exec", vm_id, "--"] + hook
        rc, out, err = self.runner(argv, timeout=_CMUX_TIMEOUT_S)
        return {
            "status": "unpinned" if rc == 0 else "origin-unpin-failed",
            "attempted": True, "vm_id": vm_id, "rc": rc,
            "error": None if rc == 0 else ((err or out).strip()[:200] or "rc=%s" % rc),
        }

    def _shared_mac_inbox_has_open_peer(self, mac_tid: str, closing_gid: str,
                                        groups: Dict[str, Any],
                                        local_open_tids: set) -> bool:
        """True if another open foreign group or local open gate shares `mac_tid`."""
        tid = str(mac_tid or "").strip()
        if not tid:
            return False
        if tid in local_open_tids:
            return True
        for other_gid, other_group in groups.items():
            if other_gid == closing_gid or not isinstance(other_group, dict):
                continue
            if other_group.get("managed_by") != MANAGED_BY:
                continue
            if str(other_group.get("mac_thread_id") or "").strip() != tid:
                continue
            if other_group.get("active_receipt_ids"):
                return True
        return False

    def _reconcile(self, *, invoked_by: str, receipt_id: Optional[str] = None) -> Dict[str, Any]:
        holds, err, skipped_local, skipped_unscoped, local_open_tids = self._resolve_foreign_open()
        if err is not None:
            if receipt_id is not None:
                err = dict(err)
                err["receipt_id"] = err.get("receipt_id") or receipt_id
            return self._abstain(str(err.get("reason") or "unmeasured"), err.get("detail") or err)
        try:
            state = load_state(self.state_file)
        except StateError as exc:
            return {"ok": False, "abstained": True, "reason": "state-unreadable",
                    "detail": str(exc), "surfaced": [], "deduped": [], "cleared": [], "unpins": []}
        entries: Dict[str, Any] = state["entries"]
        groups: Dict[str, Any] = state["groups"]
        now = _now_iso()

        # A routing hold can keep a prior pin in place but never initiate a pin.
        submitted = {rid: rec for rid, rec in holds.items() if _submitted_open(rec, self.qt)}
        candidates = {}
        moved = set()
        deferred = set()
        for rid, rec in submitted.items():
            prior = entries.get(rid) or {}
            if (prior.get("status") in ("active", "awaiting_submission", "held_closed")
                    and prior.get("group_key") not in (None, group_key_for(rec))):
                moved.add(rid)
                continue
            if prior.get("status") == "active" and (
                    _changed_post(prior, rec, self.qt) or _premature_post(prior, rec, self.qt)):
                prior["status"] = "awaiting_submission"
            if prior.get("status") == "active":
                continue
            # A nested reply may clean up a prior post, never initiate or retry one.
            if invoked_by == "reply":
                deferred.add(rid)
                continue
            tid = _origin_thread_id(rec)
            if (not _THREAD_ID_RE.fullmatch(tid)
                    or rec.get("receipt_id") != rid or rec.get("reply_delivered_at")
                    or rec.get("origin_thread_id", tid) != tid
                    or not isinstance(rec.get("brief"), dict)
                    or self.qt.lint_brief(rec["brief"], route=str(rec.get("route") or ""),
                                          required_workflow=str(rec.get("required_workflow") or ""))):
                continue
            candidates[rid] = rec
        origin_visible = set()
        deferred_settling = set()
        if candidates and self.cmux_bin and getattr(self.notifier, "t3_bin", None):
            origin_visible, deferred_settling = self._probe_origins(candidates, prior_entries=entries)
            for rid, rec in candidates.items():
                latest = self.store.lookup(rid)
                if (latest.get("authoritative") is not True or latest.get("found") is not True
                        or latest.get("lookup_status") != "found" or latest.get("receipt") != rec):
                    return self._abstain("receipt-changed-during-probe", {"receipt_id": rid})
        # An origin delivery is a last-open hold, never an inbox post, reply
        # target or watcher-owned pin. Re-probe it even after a restart.
        active_foreign = {rid: rec for rid, rec in submitted.items() if rid not in origin_visible
                          and rid not in deferred and rid not in deferred_settling and rid not in moved}
        for rid in sorted(deferred_settling):
            rec = submitted[rid]
            prior = entries.get(rid)
            if not isinstance(prior, dict) or prior.get("status") == "deferred_settling":
                entries[rid] = {
                    "receipt_id": rid, "managed_by": MANAGED_BY, "scope": "foreign",
                    "status": "deferred_settling", "surface_count": 0,
                    "origin_host": str(rec.get("origin_host") or ""),
                    "t3_thread_id": _origin_thread_id(rec),
                    "group_key": group_key_for(rec),
                    "last_checked_at": now,
                }
        routing_groups: Dict[str, List[str]] = {}
        for rid in holds.keys() - active_foreign.keys():
            routing_groups.setdefault(group_key_for(holds[rid]), []).append(rid)
            prior = entries.get(rid)
            if rid in moved:
                # Keep ownership on the original group until canonical closure.
                routing_groups.setdefault(prior["group_key"], []).append(rid)
                continue
            if not (isinstance(prior, dict) and prior.get("managed_by") == MANAGED_BY
                    and prior.get("scope") == "foreign"):
                continue
            if prior.get("status") == "active":
                prior["status"] = "awaiting_submission"
            if rid in origin_visible and prior.get("status") == "awaiting_submission":
                # Retire the obsolete inbox revision under the existing backlog
                # guard. An open origin must not block unrelated replies forever.
                prior["status"] = "held_closed"
                if state.get("inbox_cursor"):
                    prior["pending_inbox_clear"] = True
        active_groups: Dict[str, List[str]] = {}
        for rid, rec in active_foreign.items():
            active_groups.setdefault(group_key_for(rec), []).append(rid)
        for gid in active_groups:
            active_groups[gid].sort()

        surfaced: List[str] = []
        deduped: List[str] = []
        cleared: List[str] = []
        unpins: List[Dict[str, Any]] = []
        kept_pinned: List[Dict[str, Any]] = []
        native_actions: List[Dict[str, Any]] = []

        # Preflight authoritative terminal lookups for previously-active entries that left the OPEN
        # set BEFORE any notifier side effect: a mid-reconcile unmeasured lookup must abstain
        # without posting a duplicate Mac alert or pinning an unrecorded entry.
        terminal_by_rid: Dict[str, str] = {}
        for _rid in sorted(list(entries.keys())):
            _entry = entries.get(_rid)
            if not isinstance(_entry, dict) or _entry.get("managed_by") != MANAGED_BY:
                continue
            if (_entry.get("scope") != "foreign"
                    or _entry.get("status") not in ("active", "awaiting_submission", "held_closed")):
                continue
            if _rid in holds:
                continue
            meta = self.store.lookup(_rid)
            if meta.get("found") is None or meta.get("authoritative") is not True:
                return self._abstain("receipt-lookup-unmeasured", {
                    "receipt_id": _rid, "lookup_status": meta.get("lookup_status"),
                    "error": meta.get("error"),
                })
            terminal = False
            cleared_state = ""
            if meta.get("found") is True:
                rec = meta.get("receipt") if isinstance(meta.get("receipt"), dict) else {}
                cleared_state = str(rec.get("state") or "").upper()
                if meta.get("lookup_status") == "archived":
                    terminal = True
                    cleared_state = cleared_state or "ARCHIVED"
                elif cleared_state in tuple(getattr(self.qt, "TERMINAL_STATES",
                                                       ("ANSWERED", "WITHDRAWN"))):
                    terminal = True
                elif cleared_state == "OPEN":
                    continue
                else:
                    terminal = False
            elif meta.get("found") is False:
                terminal = True
                cleared_state = "ABSENT"
            if terminal:
                terminal_by_rid[_rid] = cleared_state or "TERMINAL"

        # A crash after sending must not turn a repost into evidence of a first
        # post. Reserve new receipts together before any transport side effects.
        inbox = self._inbox_thread()
        cursor = state.get("inbox_cursor")
        before_send = (cursor.get("item_count") if inbox and isinstance(cursor, dict)
                       and cursor.get("thread_id") == inbox else None)
        fresh = (active_foreign.keys() - entries.keys()) if inbox else set()
        if fresh:
            reserved = {rid: {"receipt_id": rid, "managed_by": MANAGED_BY, "scope": "foreign",
                              "status": "surface_error", "surface_count": 0} for rid in fresh}
            try:
                save_state(self.state_file, {**state, "entries": {**entries, **reserved}})
            except OSError as exc:
                return {"ok": False, "abstained": True, "reason": "state-write-failed",
                        "detail": str(exc), "surfaced": [], "deduped": [], "cleared": [], "unpins": []}

        # 1) Surface each new foreign OPEN receipt exactly once (keyed by receipt_id in state).
        for rid in sorted(active_foreign):
            rec = active_foreign[rid]
            existing = entries.get(rid)
            if (isinstance(existing, dict) and existing.get("managed_by") == MANAGED_BY
                    and existing.get("status") == "active"):
                existing["last_checked_at"] = now
                deduped.append(rid)
                continue
            # Once the old inbox backlog has drained, a revision delivered
            # only at origin is a new inbox choice if its visibility is lost.
            if (isinstance(existing, dict) and existing.get("status") == "held_closed"
                    and existing.get("pending_inbox_clear")):
                existing["status"] = "awaiting_submission"
            gid = group_key_for(rec)
            group = groups.get(gid) if isinstance(groups.get(gid), dict) else {}
            mac_thread_id = str(group.get("mac_thread_id") or "").strip()
            target_mac_tid = mac_thread_id or self._inbox_thread()
            message = build_mac_question_message(rec, current_host=self.host, qt=self.qt)
            digest = hashlib.sha256(message.encode("utf-8")).hexdigest()
            # Pre-retry target inbox reconciliation (#5084): after a previous send timeout
            # (`rc=124`) or ambiguous error, verify the message did NOT already land before resending.
            reconciled_existing = False
            prev_err_low = str((existing or {}).get("surface_error") or "").lower()
            is_ambiguous_retry = isinstance(existing, dict) and (
                existing.get("surface_delivery_ambiguous") is True
                or "rc=124" in prev_err_low
                or "timeout" in prev_err_low
            )
            if (rid not in fresh and isinstance(existing, dict)
                    and existing.get("status") == "surface_error"
                    and is_ambiguous_retry and target_mac_tid):
                check = self._reconcile_existing_inbox_post(rid, rec, message, mac_tid=target_mac_tid)
                if check == "present":
                    reconciled_existing = True
                elif check == "unknown":
                    existing["surface_error"] = "pre-retry inbox reconcile unmeasured"
                    existing["surface_delivery_ambiguous"] = True
                    existing["last_checked_at"] = now
                    continue
            if reconciled_existing:
                nres = {"ok": True, "surfaced": True, "entry_id": rid,
                        "mac_thread_id": target_mac_tid, "reconciled": True}
            else:
                nres = self.notifier.surface(rec, message, group_key=gid,
                                             mac_thread_id=mac_thread_id)
            nres = nres if isinstance(nres, dict) else {"ok": False}
            native_req = nres.get("native_action_required")
            native_terminal = bool(
                isinstance(native_req, dict)
                and native_req.get("kind") == "mac_inbox_thread_required"
                and native_req.get("receipt_id") == rid
                and str(native_req.get("message") or "").strip()
            )
            if not nres.get("ok") and not native_terminal:
                # Transport failure (or an unusable native payload): keep retryable, never claim
                # surfaced and never dedupe it as active.
                if isinstance(existing, dict) and existing.get("status") in ("awaiting_submission", "held_closed"):
                    existing.update(
                        surface_error=nres.get("error") or "surface failed",
                        surface_delivery_ambiguous=bool(nres.get("delivery_ambiguous")),
                        last_checked_at=now,
                    )
                    continue
                entries[rid] = {
                    "receipt_id": rid, "managed_by": MANAGED_BY, "scope": "foreign",
                    "status": "surface_error", "surface_count": 0,
                    "origin_host": str(rec.get("origin_host") or ""),
                    "t3_thread_id": _origin_thread_id(rec),
                    "group_key": gid,
                    "surface_error": nres.get("error") or "surface failed",
                    "surface_delivery_ambiguous": bool(nres.get("delivery_ambiguous")),
                    "last_checked_at": now,
                }
                continue
            entry = {
                "receipt_id": rid,
                "managed_by": MANAGED_BY,
                "scope": "foreign",
                "status": "active",
                "submitted": True,
                "first_post_after": (before_send if rid in fresh and nres.get("ok")
                                     and nres.get("mac_thread_id") == inbox else None),
                "corrected": isinstance(existing, dict) and existing.get("status") == "awaiting_submission",
                "origin_host": str(rec.get("origin_host") or ""),
                "t3_thread_id": _origin_thread_id(rec),
                "origin_thread_id": str(rec.get("origin_thread_id") or _origin_thread_id(rec)),
                "repo": str(rec.get("repo") or ""),
                "issue_ref": str(rec.get("issue_ref") or ""),
                "pr_number": rec.get("pr_number"),
                "group_key": gid,
                "message": message,
                "message_digest": digest,
                "body_digest": hashlib.sha256(_submitted_body(rec, self.qt).encode("utf-8")).hexdigest(),
                "surface_count": 1,
                "first_surfaced_at": now,
                "last_checked_at": now,
                "surface_ok": bool(nres.get("ok")),
                "surface_error": nres.get("error"),
                "reconciled_after_surface_error": bool(nres.get("reconciled")),
                "delivery_mode": nres.get("delivery_mode"),
                "replay_key": nres.get("replay_key"),
                "mac_thread_id": str(nres.get("mac_thread_id") or mac_thread_id or ""),
                "mac_entry_id": str(nres.get("entry_id") or rid),
                "native_action_required": nres.get("native_action_required"),
            }
            if entry["native_action_required"]:
                native_actions.append({"receipt_id": rid, "kind": "surface",
                                       "native_action_required": entry["native_action_required"]})
            entries[rid] = entry
            if not mac_thread_id and entry["mac_thread_id"]:
                group["mac_thread_id"] = entry["mac_thread_id"]
                groups[gid] = group
            if nres.get("ok") or nres.get("surfaced"):
                surfaced.append(rid)

        # 2) Pin each group with >=1 actually-surfaced active receipt (deduplicated in group state).
        for gid in sorted(active_groups):
            rids = active_groups[gid]
            group = groups.get(gid) if isinstance(groups.get(gid), dict) else {}
            group.setdefault("managed_by", MANAGED_BY)
            group.setdefault("mac_pinned", False)
            group.update({
                "origin_host": active_foreign[rids[0]].get("origin_host") or "",
                "t3_thread_id": _origin_thread_id(active_foreign[rids[0]]),
                "active_receipt_ids": list(rids),
                "last_checked_at": now,
            })
            surfaced_rids = [r for r in rids
                             if (entries.get(r) or {}).get("status") == "active"]
            if not group.get("mac_thread_id"):
                for rid in surfaced_rids or rids:
                    mt = entries.get(rid, {}).get("mac_thread_id")
                    if mt:
                        group["mac_thread_id"] = mt
                        break
            if not group.get("mac_pinned") and surfaced_rids:
                res_pin = self.notifier.pin_group(group, entries.get(surfaced_rids[0]) or {})
                res_pin = res_pin if isinstance(res_pin, dict) else {"ok": False}
                group["mac_pinned"] = bool(res_pin.get("ok"))
                group["pin_native_action_required"] = res_pin.get("native_action_required")
                group["pin_error"] = res_pin.get("error")
                if res_pin.get("ok"):
                    # A confirmed new pin clears any stale unpin bookkeeping from an earlier close.
                    group.pop("unpin_ok", None)
                    group.pop("unpin_error", None)
                    group.pop("unpin_native_action_required", None)
                    group.pop("unpin_skip_reason", None)
                    group.pop("unpin_retry_pending", None)
                    group.pop("pin_skip_reason", None)
                    group["origin_unpin_status"] = "open"
                if res_pin.get("native_action_required"):
                    native_actions.append({"group": gid, "kind": "pin",
                                           "native_action_required": res_pin.get("native_action_required")})
            elif not group.get("mac_pinned"):
                # Nothing was posted to Mac T3 for this group: no pin/native action may be emitted.
                group["pin_skip_reason"] = "no-surfaced-entry"
            group["origin_unpin_status"] = group.get("origin_unpin_status") or "open"
            groups[gid] = group

        # Existing pins also protect a routing hold on the same shared inbox.
        for gid in routing_groups:
            held = groups.get(gid)
            if isinstance(held, dict) and held.get("mac_pinned") and held.get("mac_thread_id"):
                local_open_tids.add(held["mac_thread_id"])

        # Watcher-managed groups with no remaining OPEN foreign receipt have no active lane scope.
        for gid in list(groups.keys()):
            group = groups.get(gid)
            if (isinstance(group, dict) and group.get("managed_by") == MANAGED_BY
                    and gid not in active_groups):
                group["active_receipt_ids"] = []
                groups[gid] = group

        # 3) Reconcile previously surfaced entries that are no longer OPEN foreign receipts.
        cleared_inboxes: set = set()
        attempted_unpin_gids: set = set()
        attempted_origin_gids: set = set()
        unpin_results: Dict[str, Any] = {}
        last_open_recorded: set = set()
        for rid in sorted(list(entries.keys())):
            entry = entries.get(rid)
            if not isinstance(entry, dict) or entry.get("managed_by") != MANAGED_BY:
                continue
            if entry.get("scope") != "foreign":
                continue
            if entry.get("status") not in ("active", "awaiting_submission", "held_closed"):
                continue
            if rid in holds:
                continue
            if rid not in terminal_by_rid:
                continue
            cleared_state = terminal_by_rid[rid]
            gid = str(entry.get("group_key") or "")
            remaining = sorted(active_groups.get(gid, []))
            # Poll may run separately or before a failed inbox read. Queued
            # replies must not fall through to a surviving peer on withdrawal.
            if entry["status"] in ("active", "awaiting_submission") and state.get("inbox_cursor"):
                entry["pending_inbox_clear"] = True
                # reply() verified submission and delivery before reconciling.
                # Legacy entries can lack the local submitted flag.
                entry["inbox_answered"] = (invoked_by == "reply" and receipt_id == rid
                                           and cleared_state == "ANSWERED")
                entry.pop("inbox_clear_remaining", None)
            # Only a posted peer can take over cleanup. A failed fallback can
            # close without ever acquiring an active inbox entry of its own.
            if (remaining or gid in routing_groups) and not any(
                    entries.get(peer, {}).get("status") == "active" for peer in remaining):
                entry["status"] = "held_closed"
                kept_pinned.append({"receipt_id": rid, "group": gid,
                                    "remaining_open": sorted(remaining + routing_groups.get(gid, []))})
                continue
            entry["status"] = "cleared"
            entry["cleared_at"] = now
            entry["cleared_state"] = cleared_state or "TERMINAL"
            entry["clear_reason"] = "canonical-terminal"
            entry["last_checked_at"] = now
            cleared.append(rid)
            group = groups.get(gid) if isinstance(groups.get(gid), dict) else {
                "managed_by": MANAGED_BY,
                "mac_pinned": False,
                "origin_host": entry.get("origin_host") or "",
                "t3_thread_id": entry.get("t3_thread_id") or "",
                "group_key": gid,
            }
            group["last_checked_at"] = now
            if remaining:
                # Shared last-open guard: another OPEN submitted human-gate receipt remains on the
                # same (origin_host, t3_thread_id) — keep BOTH Mac and origin pinned.
                entry["kept_pinned_reason"] = "remaining-open-gates"
                entry["remaining_open_gates"] = remaining
                group["active_receipt_ids"] = remaining
                group["mac_pinned"] = bool(group.get("mac_pinned"))
                group["origin_unpin_status"] = "kept-pinned"
                kept_pinned.append({"receipt_id": rid, "group": gid, "remaining_open": remaining})
                unpins.append({
                    "receipt_id": rid, "group": gid, "action": "kept-pinned",
                    "remaining_open_gates": remaining,
                    "guard": "peer-open",
                })
            else:
                if not (entry.get("origin_host")
                        and (entry.get("t3_thread_id") or entry.get("origin_thread_id"))):
                    entry["origin_unpin_status"] = "abstained-missing-origin-scope"
                    unpins.append({
                        "receipt_id": rid, "group": gid, "action": "abstained",
                        "reason": "missing-origin-scope",
                    })
                    group["origin_unpin_status"] = "abstained-missing-origin-scope"
                else:
                    if gid in unpin_results:
                        ures = unpin_results[gid]
                        mac_cleared = bool(ures.get("ok"))
                    else:
                        was_pinned = bool(group.get("mac_pinned"))
                        ures = {"ok": True}
                        if was_pinned:
                            mac_tid = str(group.get("mac_thread_id") or entry.get("mac_thread_id") or "").strip()
                            if self._shared_mac_inbox_has_open_peer(mac_tid, gid, groups, local_open_tids):
                                ures = {"ok": False, "deferred": True}
                                group["mac_pinned"] = True
                                group["unpin_ok"] = False
                                group["unpin_skip_reason"] = "shared-inbox-peer-open"
                                group["mac_unpin_deferred"] = "shared-inbox-peer-open"
                            else:
                                group.pop("mac_unpin_deferred", None)
                                attempted_unpin_gids.add(gid)
                                ures = self.notifier.unpin_group(group, entry)
                                ures = ures if isinstance(ures, dict) else {"ok": False}
                                if ures.get("ok"):
                                    if mac_tid:
                                        cleared_inboxes.add(mac_tid)
                                    group["mac_pinned"] = False
                                    group["mac_unpinned_at"] = now
                                    group["unpin_ok"] = True
                                    group["unpin_error"] = None
                                    group["unpin_native_action_required"] = None
                                    group.pop("unpin_skip_reason", None)
                                else:
                                    # Honest state: never flip an unpinned group to pinned (or a pinned one
                                    # to unpinned) because a write failed.
                                    group["mac_pinned"] = was_pinned
                                    group["unpin_ok"] = False
                                    group["unpin_error"] = ures.get("error")
                                    group["unpin_native_action_required"] = ures.get("native_action_required")
                                if ures.get("native_action_required"):
                                    native_actions.append({"group": gid, "kind": "unpin",
                                                           "native_action_required":
                                                               ures.get("native_action_required")})
                        else:
                            group["mac_pinned"] = False
                            group["unpin_ok"] = True
                            group["unpin_skip_reason"] = "not-pinned"
                        unpin_results[gid] = ures
                        mac_cleared = bool(ures.get("ok"))
                    if gid in attempted_origin_gids:
                        origin_res = group.get("origin_unpin_detail") or {
                            "status": group.get("origin_unpin_status") or "already-attempted"}
                    else:
                        attempted_origin_gids.add(gid)
                        origin_res = self._maybe_unpin_origin(entry, group)
                    group["origin_unpin_status"] = origin_res.get("status")
                    group["origin_unpin_detail"] = origin_res
                    entry["origin_unpin_status"] = origin_res.get("status")
                    if gid not in last_open_recorded:
                        last_open_recorded.add(gid)
                        unpins.append({
                            "receipt_id": rid, "group": gid,
                            "action": ("cleared-last-open" if mac_cleared
                                       else "clear-native-required"),
                            "mac_unpinned": mac_cleared,
                            "origin_unpin": origin_res,
                            "guard": "last-open-confirmed",
                        })
                    group["active_receipt_ids"] = remaining
            entry["origin_host"] = entry.get("origin_host") or group.get("origin_host")
            entries[rid] = entry
            groups[gid] = group

        # Retry a previously failed Mac unpin on a group with no remaining open receipts (next poll,
        # never twice in the same reconcile). A native-action marker is guidance, not a permanent park:
        # once the notifier can write, the retry clears it honestly.
        for gid in sorted(list(groups.keys())):
            group = groups.get(gid)
            if not isinstance(group, dict):
                continue
            if gid in attempted_unpin_gids:
                continue
            if gid in routing_groups or group.get("active_receipt_ids") or not group.get("mac_pinned"):
                continue
            if group.get("unpin_ok") is True:
                continue
            if "unpin_ok" not in group:
                continue
            retry_mac_tid = str(group.get("mac_thread_id") or "").strip()
            if self._shared_mac_inbox_has_open_peer(retry_mac_tid, gid, groups, local_open_tids):
                group["mac_unpin_deferred"] = "shared-inbox-peer-open"
                group["unpin_skip_reason"] = "shared-inbox-peer-open"
                groups[gid] = group
                continue
            group.pop("mac_unpin_deferred", None)
            last_entry = next((e for e in entries.values()
                               if isinstance(e, dict) and e.get("group_key") == gid
                               and e.get("managed_by") == MANAGED_BY), {})
            res_unpin = ({"ok": True} if retry_mac_tid in cleared_inboxes
                         else self.notifier.unpin_group(group, last_entry))
            res_unpin = res_unpin if isinstance(res_unpin, dict) else {"ok": False}
            if res_unpin.get("ok"):
                if retry_mac_tid:
                    cleared_inboxes.add(retry_mac_tid)
                group["mac_pinned"] = False
                group["unpin_ok"] = True
                group["unpin_error"] = None
                group["unpin_native_action_required"] = None
                group["mac_unpinned_at"] = now
            else:
                group["unpin_ok"] = False
                group["unpin_error"] = res_unpin.get("error")
                group["unpin_native_action_required"] = res_unpin.get("native_action_required")
            groups[gid] = group

        state["entries"] = entries
        state["groups"] = groups
        # Publish the poll and invalidate an unfinished watch together. Neither
        # a manual poll nor reply()'s nested reconciliation measures intake.
        thread = self._inbox_thread()
        if invoked_by == "watch":
            state["last_inbox"] = {"status": "unmeasured" if thread else "disabled"}
        elif thread and _inbox_status(state, thread) == "unmeasured":
            state["last_inbox"] = {"status": "unmeasured"}
        state["last_ok_at"] = now
        state["last_poll"] = {
            "at": now, "status": "ok", "invoked_by": invoked_by,
            "last_ok_at": now,
            "active_foreign_open": sorted(submitted),
            "origin_visible": sorted(origin_visible),
            "deferred_settling": sorted(deferred_settling),
            "route_conflicts": sorted(moved),
            "skipped_local": sorted(skipped_local),
            "skipped_unscoped": sorted(skipped_unscoped),
        }
        try:
            save_state(self.state_file, state)
        except OSError as exc:
            return {"ok": False, "abstained": True, "reason": "state-write-failed",
                    "detail": str(exc), "surfaced": surfaced, "deduped": deduped,
                    "cleared": cleared, "unpins": unpins}
        return {
            "ok": True, "abstained": False,
            "surfaced": surfaced, "deduped": deduped, "cleared": cleared,
            "unpins": unpins, "kept_pinned": kept_pinned,
            "native_action_required": native_actions,
            "active_foreign_open": sorted(submitted),
            "origin_visible": sorted(origin_visible),
            "deferred_settling": sorted(deferred_settling),
            "route_conflicts": sorted(moved),
            "skipped_local": sorted(skipped_local),
            "skipped_unscoped": sorted(skipped_unscoped),
            "state_file": self.state_file,
        }

    # ── public verbs ───────────────────────────────────────────────────────────────────────

    def poll(self) -> Tuple[Dict[str, Any], int]:
        with watch_lock(self.state_file, blocking=False) as got_lock:
            if not got_lock:
                return {"ok": True, "abstained": False, "skipped": "busy",
                        "surfaced": [], "deduped": [], "cleared": [], "unpins": []}, EXIT_OK
            out = self._reconcile(invoked_by="poll")
        if out.get("abstained"):
            return out, EXIT_UNMEASURED
        return out, (EXIT_OK if out.get("ok") else EXIT_FAILED)

    def _record_processed_keys(self, cursor: Dict[str, Any], new_keys: List[str]) -> None:
        existing = [str(k) for k in (cursor.get("processed_keys") or []) if str(k)]
        seen = set(existing)
        for key in new_keys:
            if key not in seen:
                existing.append(key)
                seen.add(key)
        cursor["processed_keys"] = existing[-PROCESSED_CURSOR_CAP:]

    def _history_reader(self):
        """Use only an existing local T3 connection, without enabling organizer writes."""
        injected = getattr(self.notifier, "mcp_call", None)
        if injected is not None:
            return lambda args, deadline: injected("t3_thread_read", args)
        config = self.env
        if (_is_default_state_file(self.state_file)
                and "T3_MCP_URL" not in config and "T3_MCP_BEARER_TOKEN" not in config):
            config = parse_keys_env(_keys_env_path(config))
        url = config.get("T3_MCP_URL", "").strip()
        token = config.get("T3_MCP_BEARER_TOKEN", "").strip()
        if url and token:
            return lambda args, deadline: self.qt._t3_mcp_tool_call(
                url, token, "t3_thread_read", args, deadline=deadline)
        return None

    def _history_page(self, read, thread, cursor):
        """Bridge a CLI snapshot once, then re-read the stable boundary on every page."""
        deadline = time.monotonic() + getattr(self.notifier, "timeout", _T3_TIMEOUT_S)
        previous = cursor["item_count"]
        if type(previous) is not int or previous <= 0:
            raise ValueError

        def fetch(limit, **bounds):
            if time.monotonic() >= deadline:
                raise TimeoutError
            page = read(dict(threadId=thread, view="messages", limit=limit, runLimit=1,
                             maxCharsPerItem=20000, **bounds), deadline)
            if time.monotonic() >= deadline:
                raise TimeoutError
            count = page["thread"]["itemCount"]
            items = page["items"]
            if (page.get("error") or page["thread"]["threadId"] != thread
                    or type(count) is not int or count < previous
                    or not isinstance(items, list) or not 0 < len(items) <= limit
                    or type(page["hasMore"]) is not bool
                    or type(page["nextPosition"]) is not int
                    or page["nextPosition"] != items[-1]["position"]):
                raise ValueError
            last = bounds.get("afterPosition", -1)
            seen = set()
            rows = []
            for item in items:
                pos = item["position"]
                if (type(pos) is not int or not last < pos < bounds.get("beforePosition", count)
                        or item["textTruncated"] is not False or not isinstance(item["text"], str)
                        or item["visibility"] not in ("local", "inherited", "synthetic")
                        or item["createdBy"] not in ("user", "agent", "system", None)
                        or item["creationSource"] not in ("web", "mobile", "mcp", "provider", "server", None)
                        or not all(isinstance(item[k], str) and item[k].strip()
                                   for k in ("itemId", "messageId", "sourceThreadId"))
                        or item["messageId"] in seen or item["itemId"] in seen):
                    raise ValueError
                last = pos
                seen.update((item["messageId"], item["itemId"]))
                role = {"user_message": "user", "assistant_message": "assistant"}[item["type"]]
                local = item["visibility"] == "local" and item["sourceThreadId"] == thread
                human = (local and item["createdBy"] == "user"
                         and item["creationSource"] in ("web", "mobile")
                         and item.get("senderThreadId") is None and item.get("subagentId") is None)
                if role == "user" and local and (item["createdBy"] is None
                                                  or item["creationSource"] is None):
                    raise ValueError
                rows.append(dict(item, role=role, human=human, local=local))
            return rows, count, page["hasMore"]

        if "timeline" not in cursor:
            # itemCount counts activity, not messages. The last message strictly
            # before that cut must match BOTH the old CLI key and its run context.
            n = len(cursor["overlap"])
            if not 1 <= n <= 3 or cursor["remaining"] != 0 or cursor.get("retry_routes"):
                raise ValueError
            prefix, previous, has_newer = fetch(n, beforePosition=previous)
            old = [dict(role=m["role"], runId=m["runId"], text=m["text"]) for m in prefix]
            keys = [m["role"] + ":" + _inbox_message_key(m, {}) for m in old]
            markers = ["assistant-run:" + str(m["runId"] or "") if m["role"] == "assistant"
                       else key for m, key in zip(old, keys)]
            if (markers != cursor["overlap"] or keys[-1] != cursor["through"]
                    or keys.count(keys[-1]) != 1 or keys[-1].split(":", 1)[1] not in cursor["processed_keys"]):
                raise ValueError
            boundary = prefix[-1]
            cutoff = previous
            floor = cursor["item_count"]
            recent = [[m["itemId"], m["messageId"]] for m in prefix]
            expected = []
            next_before = previous if has_newer else None
            covered = floor if has_newer else previous
        else:
            boundary = cursor["timeline"]
            cutoff = boundary["cutoff"]
            floor = boundary["floor"]
            recent = boundary["recent"]
            expected = boundary["pending"]
            next_before = boundary["next_before"]
            covered = boundary["covered"]
            if (type(covered) is not int or not 0 < covered <= previous
                    or not isinstance(expected, list) or len(expected) > INBOX_MESSAGES_LIMIT
                    or (next_before is not None and (type(next_before) is not int
                                                    or not 0 < next_before <= previous))
                    or cursor["remaining"] != len(expected) + int(next_before is not None)):
                raise ValueError
            if (type(cutoff) is not int or type(floor) is not int or not 0 < floor <= cutoff <= previous
                    or not isinstance(recent, list) or not 1 <= len(recent) <= PROCESSED_CURSOR_CAP
                    or any(not isinstance(pair, list) or len(pair) != 2
                           or not all(isinstance(v, str) and v for v in pair) for pair in recent)
                    or recent[-1] != [boundary["itemId"], boundary["messageId"]]):
                raise ValueError
        pos = boundary["position"]
        if type(pos) is not int or not 0 <= pos < previous:
            raise ValueError
        rows, count, more = fetch(INBOX_MESSAGES_LIMIT + 1, afterPosition=pos - 1)
        if (any(rows[0][k] != boundary[k] for k in ("position", "itemId", "messageId", "type", "human"))
                or (more and len(rows) == 1)
                or ("timeline" not in cursor and (
                    rows[0]["text"] != boundary["text"] or rows[0]["runId"] != boundary["runId"]
                    or (len(rows) > 1 and rows[1]["position"] < cursor["item_count"])))):
            raise ValueError
        seen = {value for pair in recent for value in pair}
        if any(m["itemId"] in seen or m["messageId"] in seen for m in rows[1:]):
            raise ValueError

        # A retry can leave part of a page unread. Byte limits can shorten the
        # next page, so carry the entire observed suffix until it is consumed.
        # hasMore also promises at least one row below that snapshot's count.
        observed = [[m["position"], m["itemId"], m["messageId"], m["role"], m["human"],
                     _inbox_message_key(m, {}) if m["role"] == "user" else None] for m in rows[1:]]
        common = min(len(observed), len(expected))
        if observed[:common] != expected[:common]:
            raise ValueError
        # A completed range may include trailing non-message activity. A new
        # row inside it contradicts the earlier read, even with a fresh ID.
        if len(observed) > len(expected):
            first_new = observed[len(expected)][0]
            if first_new < covered or (next_before is not None and first_new >= next_before):
                raise ValueError
            next_before = None
        if not more and (len(observed) < len(expected) or next_before is not None):
            raise ValueError
        if more and next_before is None:
            next_before = count
        covered = max(covered, rows[-1]["position"] + 1) if more else count
        if next_before is not None and covered >= next_before:
            raise ValueError
        proof = dict(cutoff=cutoff, floor=floor, recent=recent, covered=covered,
                     pending=observed + expected[common:], next_before=next_before)
        return rows, count, more, proof

    def _legacy_inbox_threads(self) -> List[str]:
        return _parse_legacy_thread_ids(
            self.env.get("OWNER_QUESTION_WATCH_LEGACY_INBOX_THREAD_IDS") or "",
            exclude=self._inbox_thread(),
        )

    def _should_drain_legacy(self, state: Dict[str, Any], ltid: str) -> bool:
        for e in (state.get("entries") or {}).values():
            if (isinstance(e, dict) and e.get("managed_by") == MANAGED_BY
                    and e.get("scope") == "foreign" and e.get("status") == "active"
                    and str(e.get("mac_thread_id") or "").strip() == ltid):
                return True
        pri = state.get("inbox_cursor")
        if isinstance(pri, dict) and pri.get("thread_id") == ltid:
            return True
        leg = (state.get("legacy_inbox_cursors") or {}).get(ltid)
        if isinstance(leg, dict) and (leg.get("remaining") or 0) > 0:
            return True
        leg_rec = state.get("legacy_inbox_recovery")
        if isinstance(leg_rec, dict) and leg_rec.get(ltid):
            return True
        return False

    def ingest_inbox_replies(self) -> Dict[str, Any]:
        """Read ordinary user replies from the primary Mac inbox and any active legacy inboxes."""
        mac_tid = self._inbox_thread()
        legacy_tids = self._legacy_inbox_threads()
        if not mac_tid and not legacy_tids:
            return {"ok": True, "checked": 0, "routed": [], "skipped": "no-inbox-thread"}
        # Snapshot a retiring primary inbox cursor before switching primary threads so zero replies are lost.
        if mac_tid and legacy_tids:
            try:
                st = load_state(self.state_file)
                cur = st.get("inbox_cursor")
                cur_tid = cur.get("thread_id") if isinstance(cur, dict) else None
                if cur_tid and cur_tid != mac_tid and cur_tid in legacy_tids:
                    leg_map = st.setdefault("legacy_inbox_cursors", {})
                    if cur_tid not in leg_map:
                        leg_map[cur_tid] = cur
                        if st.get("inbox_recovery") == cur_tid:
                            st.setdefault("legacy_inbox_recovery", {})[cur_tid] = True
                        if st.get("inbox_history_gap") == cur_tid:
                            st.setdefault("legacy_inbox_history_gap", {})[cur_tid] = True
                        save_state(self.state_file, st)
            except (StateError, OSError):
                return {"ok": False, "checked": 0, "routed": [], "error": "legacy cursor snapshot failed"}

        primary = (self._ingest_single_inbox(mac_tid, is_legacy=False)
                   if mac_tid else {"ok": True, "checked": 0, "routed": [],
                                    "disambiguated": [], "ignored": [], "retryable": []})
        if not legacy_tids:
            return primary
        try:
            st_after = load_state(self.state_file)
        except StateError as exc:
            return dict(primary, ok=False, error=str(exc))
        legacy_results: Dict[str, Any] = {}
        ok = bool(primary.get("ok"))
        checked = int(primary.get("checked") or 0)
        routed = list(primary.get("routed") or [])
        disambiguated = list(primary.get("disambiguated") or [])
        ignored = list(primary.get("ignored") or [])
        retryable = list(primary.get("retryable") or [])
        for ltid in legacy_tids:
            if not self._should_drain_legacy(st_after, ltid):
                continue
            lres = self._ingest_single_inbox(ltid, is_legacy=True)
            legacy_results[ltid] = lres
            ok = ok and bool(lres.get("ok"))
            checked += int(lres.get("checked") or 0)
            routed.extend(lres.get("routed") or [])
            disambiguated.extend(lres.get("disambiguated") or [])
            ignored.extend(lres.get("ignored") or [])
            retryable.extend(lres.get("retryable") or [])
        out = dict(primary, ok=ok, checked=checked, routed=routed,
                   disambiguated=disambiguated, ignored=ignored, retryable=retryable)
        if legacy_results:
            out["legacy"] = legacy_results
            if not ok and not out.get("error"):
                first_err = next((r.get("error") for r in legacy_results.values() if r.get("error")), None)
                if first_err:
                    out["error"] = "legacy inbox: %s" % first_err
        return out

    def _ingest_single_inbox(self, mac_tid: str, *, is_legacy: bool = False) -> Dict[str, Any]:
        """Read ordinary user replies from one Mac inbox thread and relay them once.

        First run on a given `mac_thread_id` baselines all existing messages so historical
        inbox chat is never misrouted. Subsequent runs match explicit `Ref: oq-...` / `#issue`
        / `PR #N` tokens, route a plain reply iff exactly one foreign entry is active, fail
        closed with a single disambiguation notice when >1 entry is active, and leave transient
        send failures unmarked so the next tick retries them cleanly.
        """
        if not mac_tid:
            return {"ok": True, "checked": 0, "routed": [], "skipped": "no-inbox-thread"}
        try:
            state = load_state(self.state_file)
        except StateError as exc:
            return {"ok": False, "checked": 0, "routed": [], "error": str(exc)}

        def _get_cursor(st_obj: Dict[str, Any]) -> Any:
            if not is_legacy:
                return st_obj.get("inbox_cursor")
            leg_map = st_obj.get("legacy_inbox_cursors")
            if isinstance(leg_map, dict) and mac_tid in leg_map:
                return leg_map.get(mac_tid)
            pri = st_obj.get("inbox_cursor")
            if isinstance(pri, dict) and pri.get("thread_id") == mac_tid:
                return pri
            return None

        def _set_cursor(st_obj: Dict[str, Any], val: Dict[str, Any]) -> None:
            if not is_legacy:
                st_obj["inbox_cursor"] = val
            else:
                st_obj.setdefault("legacy_inbox_cursors", {})[mac_tid] = val

        def _in_recovery(st_obj: Dict[str, Any]) -> bool:
            if not is_legacy:
                return st_obj.get("inbox_recovery") == mac_tid
            return bool((st_obj.get("legacy_inbox_recovery") or {}).get(mac_tid))

        def _set_recovery(st_obj: Dict[str, Any], active: bool) -> None:
            if not is_legacy:
                if active:
                    st_obj["inbox_recovery"] = mac_tid
                else:
                    st_obj.pop("inbox_recovery", None)
            else:
                rmap = st_obj.setdefault("legacy_inbox_recovery", {})
                if active:
                    rmap[mac_tid] = True
                else:
                    rmap.pop(mac_tid, None)

        def _in_gap(st_obj: Dict[str, Any]) -> bool:
            if not is_legacy:
                return st_obj.get("inbox_history_gap") == mac_tid
            return bool((st_obj.get("legacy_inbox_history_gap") or {}).get(mac_tid))

        def _set_gap(st_obj: Dict[str, Any], active: bool) -> None:
            if not is_legacy:
                if active:
                    st_obj["inbox_history_gap"] = mac_tid
                else:
                    st_obj.pop("inbox_history_gap", None)
            else:
                gmap = st_obj.setdefault("legacy_inbox_history_gap", {})
                if active:
                    gmap[mac_tid] = True
                else:
                    gmap.pop(mac_tid, None)

        cursor = _get_cursor(state)
        prior_thread = cursor.get("thread_id") if isinstance(cursor, dict) else None
        initial = prior_thread != mac_tid

        def failure(reason):
            return {"ok": False, "checked": 0, "routed": [], "error": reason}

        # Never baseline away a known backlog or an unidentified checkpoint.
        if initial and (_in_recovery(state) or (
                not is_legacy and "inbox_cursor" in state
                and (not isinstance(prior_thread, str) or not prior_thread.strip()))):
            return failure("invalid inbox thread checkpoint")

        def valid_digest(value):
            return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None

        for entry in state["entries"].values():
            if not isinstance(entry, dict):
                continue
            if entry.get("pending_inbox_clear") and "inbox_clear_remaining" in entry:
                left = entry["inbox_clear_remaining"]
                if type(left) is not int or not 0 < left <= PROCESSED_CURSOR_CAP:
                    return failure("invalid inbox withdrawal checkpoint")
            digest = entry.get("message_digest")
            if ((digest is not None and not isinstance(digest, str))
                    or (entry.get("status") == "active" and entry.get("submitted") and not valid_digest(digest))):
                return failure("invalid inbox post digest")
        if not initial:
            posts = cursor.get("visible_posts", [])
            if not isinstance(posts, list) or not all(map(valid_digest, posts)):
                return failure("invalid inbox visibility checkpoint")

        # A correction blocks even target selection until its post is seen.
        # Recover its ordering before the matcher can classify a reply as early.
        corrections = {e["message_digest"] for e in state["entries"].values()
                       if isinstance(e, dict) and e.get("status") == "active"
                       and e.get("corrected") and e.get("message_digest")}
        # Establish a withdrawal cutoff on the first read. Deferring a
        # wider read would also suppress replies arriving between ticks.
        withdrawal = any(isinstance(e, dict) and e.get("pending_inbox_clear")
                         for e in state["entries"].values())
        # A second CLI startup can starve the wider read. Reserve a full tick
        # for recovery, even across a restart or a failed recovery attempt.
        if initial:
            limit = INBOX_MESSAGES_LIMIT
        elif (withdrawal or _in_recovery(state) or "through" not in cursor
              or corrections.difference(cursor.get("visible_posts") or [])):
            limit = PROCESSED_CURSOR_CAP
        else:
            limit = INBOX_STEADY_LIMIT

        # A full, unresolved CLI snapshot can have hundreds of indistinguishable
        # placements. Do not spend another CLI timeout before trying a position read.
        native = not initial and "timeline" in cursor
        bridge = (not initial and _in_recovery(state)
                  and cursor.get("through") and cursor.get("remaining") == 0
                  and not cursor.get("retry_routes") and cursor.get("item_count") is not None
                  and (cursor.get("minimum_position") == PROCESSED_CURSOR_CAP
                       or _in_gap(state)))
        reader = self._history_reader() if native or bridge else None
        more = False
        if native and not reader:
            return failure("inbox history reader unavailable")
        if reader:
            try:
                messages, item_count, more, proof = self._history_page(reader, mac_tid, cursor)
                for entry in state["entries"].values():
                    if not isinstance(entry, dict) or not entry.get("pending_inbox_clear"):
                        continue
                    cleared_before = entry.get("inbox_clear_before", item_count)
                    if (type(cleared_before) is not int or not 0 < cleared_before <= item_count
                            or "inbox_clear_remaining" in entry):
                        return failure("invalid inbox withdrawal checkpoint")
            except Exception:
                return failure("inbox history page unverified")
        else:
            t3_bin = getattr(self.notifier, "t3_bin", None)
            if not t3_bin:
                return failure("t3 CLI binary not found")
            rc, out, _ = self.runner(
                [t3_bin, "thread", "show", mac_tid, "--messages", str(limit), "--json"],
                timeout=getattr(self.notifier, "timeout", _T3_TIMEOUT_S),
            )
            if rc != 0:
                return failure("t3 thread show failed rc=%s" % rc)
            try:
                show = json.loads(out)
            except ValueError:
                return failure("t3 thread show returned non-JSON")
            if not isinstance(show, dict) or show.get("error"):
                return failure("t3 thread show returned an error")
            if show.get("threadId", mac_tid) != mac_tid or (
                    "thread" in show and (not isinstance(show["thread"], dict)
                                          or show["thread"].get("threadId") != mac_tid)):
                return failure("t3 thread show returned an unexpected thread")
            messages = show.get("messages")
            if not isinstance(messages, list) or len(messages) > PROCESSED_CURSOR_CAP or any(
                    not isinstance(m, dict) or m.get("role") not in ("assistant", "system", "user")
                    or not isinstance(m.get("text"), str) for m in messages):
                return failure("t3 thread show returned invalid messages")

            item_count = show.get("thread", {}).get("itemCount")

        entries = state.get("entries") if isinstance(state.get("entries"), dict) else {}
        known_digests = {
            str(e.get("message_digest") or "")
            for e in entries.values()
            if isinstance(e, dict) and e.get("message_digest")
        }
        now = _now_iso()
        occ_counts: Dict[Tuple[str, str], int] = {}
        keyed_msgs = [(_inbox_message_key(m, occ_counts), m) for m in messages]
        keys = [k for k, _ in keyed_msgs]
        # Occurrence counters are local to a CLI slice. Never rely on one to
        # distinguish repeated copies of the same message at a boundary.
        # Native assistant text can keep streaming at a stable item ID.
        # User text stays part of the anchor, including during delivery retry.
        identities = [("id:" + m["messageId"] if reader and m["role"] == "assistant"
                       else _inbox_message_key(m, {})) for m in messages]
        anchors = [m["role"] + ":" + key for m, key in zip(messages, identities)]

        counts = Counter(anchors)
        if type(item_count) is not int or item_count < len(messages):
            item_count = None

        # An assistant line may still be streaming. Its current text must
        # never break a tie between two possible positions in the same run.
        markers = [
            ("assistant-run:" + str(m.get("runId") or ""))
            if m["role"] == "assistant" and not identity.startswith("id:")
            else anchor
            for m, identity, anchor in zip(messages, identities, anchors)
        ]

        def checkpoint(end):
            return {
                "through": anchors[end - 1] if end else None,
                "unique": not end or counts[anchors[end - 1]] == 1,
                "overlap": markers[max(0, end - 3):end],
                "position": end if len(messages) < limit else None,
                "minimum_position": end,
                "item_count": item_count,
                "remaining": len(messages) - end,
            }

        def gap():
            if limit == PROCESSED_CURSOR_CAP:
                _set_gap(state, True)
            if not _in_recovery(state) or limit == PROCESSED_CURSOR_CAP:
                _set_recovery(state, True)
                save_state(self.state_file, state)
            return failure("inbox history gap" if limit == PROCESSED_CURSOR_CAP
                           else "inbox recovery scheduled")

        def post_digest(m):
            if reader and not m["local"]:
                return None
            return hashlib.sha256((m["text"].strip() + "\n").encode()).hexdigest()

        def is_reply_author(m):
            # CLI rows lack provenance. Native user-role rows can also be automation.
            return m["role"] == "user" and (not reader or m["human"])

        if initial:
            _set_cursor(state, {
                "thread_id": mac_tid,
                "initialized_at": now,
                "processed_keys": keys,
                **checkpoint(len(keys)),
                "visible_posts": sorted(known_digests.intersection(map(post_digest, messages))),
            })
            _set_recovery(state, False)
            save_state(self.state_file, state)
            return {"ok": True, "initialized": True, "baselined": len(keys),
                    "checked": len(keys), "routed": []}

        processed = cursor.get("processed_keys")
        prior_routes = cursor.get("retry_routes", {})
        if (not isinstance(processed, list) or not all(isinstance(k, str) for k in processed)
                or not isinstance(prior_routes, dict)):
            return gap()
        legacy = "through" not in cursor
        truncated = bool(reader) or len(messages) >= limit
        if legacy:
            if "minimum_position" in cursor or "retry_offsets" in cursor:
                return gap()
            # Every legacy key must map to one record, regardless of role.
            # Widening can renumber occurrences and the last success can
            # be an older retry, not the transcript boundary.
            legacy_counts = Counter(identities)
            if any(legacy_counts[k] != 1 for k in set(processed).union(prior_routes)):
                return gap()
            # The old cursor did not record roles. A stale assistant key
            # could match a later user reply. Require the entire ordered
            # ledger, allowing holes only for explicitly pending retries.
            short = len(processed) + len(prior_routes) < INBOX_MESSAGES_LIMIT
            known = [i for i, k in enumerate(keys) if k in processed]
            start = known[-1] + 1 if known else 0
            first = 0 if short or not known else known[0]
            if [k for k in keys[first:start] if k not in prior_routes] != processed:
                return gap()
            if truncated and (not start or not identities[start - 1].startswith("id:")):
                return gap()
            if ("last_checked_at" in cursor and "retry_routes" not in cursor
                    and any(m["role"] == "user" for m in messages[start:])):
                return gap()
        else:
            overlap = cursor.get("overlap")
            position = cursor.get("position")
            minimum = cursor.get("minimum_position")
            remaining = cursor.get("remaining")
            through = cursor["through"]
            previous = cursor.get("item_count")
            if (type(minimum) is not int or type(remaining) is not int
                    or minimum < 0 or remaining < 0 or minimum + remaining > PROCESSED_CURSOR_CAP
                    or "position" not in cursor or "item_count" not in cursor
                    or (previous is not None and (type(previous) is not int or previous < minimum + remaining))
                    or (position is not None and (type(position) is not int or position != minimum))
                    or not isinstance(overlap, list) or len(overlap) != min(3, minimum)
                    or not all(isinstance(m, str) for m in overlap)
                    or (minimum > 0 and not isinstance(through, str))
                    or (minimum == 0 and through is not None)
                    or "visible_posts" not in cursor or cursor.get("unique") is not True
                    or counts[through] > 1):
                return gap()

            if reader:
                start = 1
                if (not minimum or not overlap or (native and (
                        through != anchors[0] or overlap[-1] != markers[0]))):
                    return gap()
            else:
                # The CLI clips the left side. A prior absolute position can
                # only move left, and only in a truncated response.
                lower = 0 if truncated else minimum
                upper = len(messages)
                if position is not None:
                    upper = min(upper, position)

                # Timeline growth includes non-messages. Only compare placements
                # that could leave the observed number of records outstanding.
                possible = None
                if item_count is not None and previous is not None:
                    if item_count < previous:
                        return gap()
                    possible = item_count - previous + remaining
                    lower = max(lower, len(messages) - possible)
                    upper = min(upper, len(messages) - remaining)

                if not overlap:
                    if processed or truncated or lower > 0:
                        return gap()
                    start = 0
                else:
                    matches = []
                    for end in range(max(1, lower), upper + 1):
                        n = min(end, len(overlap))
                        if (n == len(overlap) or truncated) and markers[end - n:end] == overlap[-n:]:
                            matches.append(end)
                    if len(matches) != 1 or matches[0] < len(overlap):
                        return gap()
                    start = matches[0]
                    if (truncated and (possible is None or possible >= limit)
                            and not identities[start - 1].startswith("id:")):
                        return gap()
                    if anchors[start - 1] != cursor["through"] and limit != PROCESSED_CURSOR_CAP:
                        return gap()

        # Migrate pending keys once. New retry identities include the role,
        # independent of any same-text assistant echo in this CLI slice.
        retries = {}
        offsets = cursor.get("retry_offsets", {})
        if (not legacy and "last_checked_at" in cursor
                and not {"retry_routes", "retry_offsets"} <= cursor.keys()):
            return gap()
        if not legacy and (not isinstance(offsets, dict) or offsets.keys() != prior_routes.keys()):
            return gap()
        for key, route in prior_routes.items():
            if (not isinstance(route, dict) or not route
                    or any(not rid or not valid_digest(digest)
                           for rid, digest in route.items())):
                return gap()
            lookup = keys if legacy else anchors
            if lookup.count(key) != 1:
                return gap()
            i = lookup.index(key)
            # A migrated retry may precede several successful records. A
            # later copy must never replace it when the left edge rolls.
            if not legacy and (type(offsets[key]) is not int or offsets[key] != i - start):
                return gap()
            if counts[anchors[i]] != 1 or messages[i]["role"] != "user":
                return gap()
            retries[anchors[i]] = route
        prior_routes = retries

        pending = [i for i, key in enumerate(anchors) if key in prior_routes or i >= start]
        batch = pending[:INBOX_MESSAGES_LIMIT]
        if any(counts[anchors[i]] != 1 for i in batch
               if messages[i]["role"] == "user" or i == batch[-1]):
            return gap()
        routed: List[Dict[str, Any]] = []
        disambiguated: List[str] = []
        ignored: List[Dict[str, Any]] = []
        retryable: List[Dict[str, Any]] = []
        new_processed: List[str] = []

        # Poll runs before intake. A reply already in the inbox may predate the
        # newly posted (or corrected) brief, even when it names that exact ID.
        # Use transcript order, including posts baselined on a previous tick.
        visible = set(cursor.get("visible_posts") or []) & known_digests
        # A streaming post can finish behind a system update. Establish
        # visibility in transcript order, including the already read prefix.
        visible.update(known_digests.intersection(map(post_digest, messages[:start])))
        # A later copy could be an echo or a repost. Require coverage back
        # to the first send. Timeline growth bounds new messages from above.
        proven_posts = set()
        if reader:
            # Native continuity proves coverage from the previous read, even
            # when a newly submitted post is on a later page.
            proven_posts = {e.get("message_digest") for e in entries.values()
                            if isinstance(e, dict) and e.get("mac_thread_id") == mac_tid
                            and type(e.get("first_post_after")) is int
                            and proof["floor"] <= e["first_post_after"] <= item_count}
        elif truncated and item_count is not None:
            eligible = set()
            if item_count == len(messages):
                eligible = known_digests
            else:
                for entry in entries.values():
                    if not isinstance(entry, dict) or entry.get("mac_thread_id") != mac_tid:
                        continue
                    before = entry.get("first_post_after")
                    if type(before) is int and 0 < item_count - before <= len(messages):
                        eligible.add(entry.get("message_digest"))
            proven_posts = eligible.intersection(map(post_digest, messages))
        if not truncated:
            proven_posts = known_digests.intersection(map(post_digest, messages))
        if truncated and corrections - visible:
            unseen = corrections - visible - proven_posts
            for i in batch:
                msg = messages[i]
                unseen.discard(post_digest(msg))
                if not unseen:
                    break
                if is_reply_author(msg) and not _is_watcher_post(msg["text"], known_digests):
                    return gap()
        # A failed clarification must not turn into an answer on retry.
        retry_routes = dict(prior_routes)
        end = start
        for i in batch:
            if retryable:
                break
            key, msg = keyed_msgs[i]
            end = max(end, i + 1)
            retry_routes.pop(anchors[i], None)
            text = msg["text"].strip()
            digest = post_digest(msg)
            if digest in known_digests:
                visible.add(digest)
            if not is_reply_author(msg):
                new_processed.append(key)
                continue
            if not text or _is_watcher_post(text, known_digests) or text.startswith(_AGENT_SEND_PREFIX):
                new_processed.append(key)
                continue

            if reader and (msg["position"] < proof["cutoff"] or text.lower().startswith("ref:")):
                # Never let a malformed or partial address fall through to the
                # single-active rule, or let another mention redirect a reply.
                address = re.match(r"(?i:ref):\s*(\S+)\s+\S", text)
                if (not address or not _RECEIPT_ID_RE.fullmatch(address[1])
                        or set(_RECEIPT_ID_RE.findall(text)) != {address[1]}):
                    new_processed.append(key)
                    ignored.append({"key": key, "reason": "unaddressed-history"})
                    continue

            # Refresh active foreign entries before routing each reply.
            try:
                cur_state = load_state(self.state_file)
            except StateError:
                cur_state = state
            cur_entries = cur_state.get("entries") if isinstance(cur_state.get("entries"), dict) else {}
            # A withdrawal only guards the backlog visible on its first
            # successful read. New arrivals can share the final batch.
            for entry in cur_entries.values():
                if (isinstance(entry, dict) and entry.get("pending_inbox_clear")
                        and (msg["position"] >= entry.get("inbox_clear_before", item_count) if reader
                             else i - start >= entry.get("inbox_clear_remaining", len(messages) - start))):
                    entry.pop("pending_inbox_clear", None)
            active_entries = [
                e for e in cur_entries.values()
                if isinstance(e, dict)
                and e.get("managed_by") == MANAGED_BY
                and e.get("scope") == "foreign"
                and e.get("status") == "active"
            ]
            target, match_kind, candidates = _match_reply_target(
                text, active_entries, cur_entries, visible=visible, later_posts=proven_posts - visible,
                retry=prior_routes.get(anchors[i]))
            route = {e["receipt_id"]: e.get("message_digest")
                     for e in ([target] if target else candidates)}
            if anchors[i] in prior_routes and prior_routes[anchors[i]] != route:
                new_processed.append(key)
                ignored.append({"key": key, "reason": "reply-target-changed"})
                continue
            if target is None:
                if match_kind == "ambiguous":
                    # An unseen choice may be an earlier post outside this
                    # window. Recover before consuming or binding the reply.
                    if anchors[i] not in prior_routes and any(
                            e.get("submitted") and e["message_digest"] not in visible for e in candidates):
                        end = i
                        retryable.append({"key": key, "reason": "inbox history gap"
                                          if limit == PROCESSED_CURSOR_CAP else "inbox recovery scheduled"})
                        break
                    notice = _format_disambiguation_notice(candidates)
                    nres = self.notifier.surface(
                        {"receipt_id": "disambiguate"}, notice, mac_thread_id=mac_tid)
                    if isinstance(nres, dict) and nres.get("ok"):
                        new_processed.append(key)
                        disambiguated.append(key)
                    else:
                        retry_routes[anchors[i]] = route
                        retryable.append({"key": key, "reason": "disambiguation-send-failed"})
                else:
                    new_processed.append(key)
                    ignored.append({"key": key, "reason": match_kind})
                continue

            rid = str(target.get("receipt_id") or "")
            if target.get("submitted") and target.get("message_digest") not in visible:
                if truncated and target.get("message_digest") not in proven_posts:
                    retry_routes[anchors[i]] = route
                    retryable.append({"key": key, "reason": "inbox history gap"
                                      if limit == PROCESSED_CURSOR_CAP else "inbox recovery scheduled"})
                    break
                new_processed.append(key)
                ignored.append({"key": key, "reason": "before-submitted-post"})
                continue
            rep, rrc = self.reply(rid, text, format_structured=True)
            status = str(rep.get("status") or "")
            if status == "not-submitted":
                new_processed.append(key)
                ignored.append({"key": key, "reason": status})
                continue
            if rrc == EXIT_OK or status in ("already_delivered", "already_terminal", "not-found"):
                new_processed.append(key)
                routed.append({"receipt_id": rid, "match": match_kind, "status": status or "delivered"})
            else:
                retry_routes[anchors[i]] = route
                retryable.append({"receipt_id": rid, "match": match_kind,
                                  "status": status or "failed"})

        # Reload after any reply() reconcile so we preserve its updated entries/groups/last_poll.
        final_state = load_state(self.state_file)
        final_cursor = _get_cursor(final_state)
        if not isinstance(final_cursor, dict) or str(final_cursor.get("thread_id") or "") != mac_tid:
            final_cursor = {"thread_id": mac_tid, "initialized_at": now, "processed_keys": []}
        self._record_processed_keys(final_cursor, list(cursor.get("processed_keys") or []) + new_processed)
        final_cursor.update(checkpoint(end))
        if reader:
            proof.update({k: messages[end - 1][k]
                          for k in ("position", "itemId", "messageId", "type", "human")})
            proof["recent"].extend([m["itemId"], m["messageId"]] for m in messages[start:end])
            proof["recent"] = proof["recent"][-PROCESSED_CURSOR_CAP:]
            proof["pending"] = proof["pending"][end - start:]
            final_cursor["remaining"] = len(proof["pending"]) + int(proof["next_before"] is not None)
            final_cursor["timeline"] = proof
        _set_gap(final_state, False)
        catching_up = more or len(pending) > len(batch) or bool(retryable)
        _set_recovery(final_state, catching_up)
        for entry in final_state.get("entries", {}).values():
            if not isinstance(entry, dict) or not entry.get("pending_inbox_clear"):
                continue
            if reader:
                cutoff = entry.setdefault("inbox_clear_before", item_count)
                if (more or end < len(messages)) and messages[end - 1]["position"] + 1 < cutoff:
                    continue
                entry.pop("inbox_clear_before", None)
            remaining = entry.get("inbox_clear_remaining", len(messages) - start) - (end - start)
            if not reader and remaining > 0:
                entry["inbox_clear_remaining"] = remaining
            else:
                entry.pop("pending_inbox_clear", None)
                entry.pop("inbox_answered", None)
                entry.pop("inbox_clear_remaining", None)
        final_cursor["retry_routes"] = retry_routes
        final_cursor["retry_offsets"] = {key: i - end for i, key in enumerate(anchors)
                                         if key in retry_routes}
        final_cursor["visible_posts"] = sorted(visible)
        final_cursor["last_checked_at"] = now
        _set_cursor(final_state, final_cursor)
        save_state(self.state_file, final_state)
        return {
            "ok": not catching_up,
            **({"error": "inbox recovery pending"} if catching_up and not retryable else {}),
            "checked": len(keyed_msgs),
            "routed": routed,
            "disambiguated": disambiguated,
            "ignored": ignored,
            "retryable": retryable,
        }

    def watch(self, *, mac_only: bool = False, log_file: Optional[str] = None,
              max_log_bytes: int = DEFAULT_MAX_LOG_BYTES) -> Tuple[Dict[str, Any], int]:
        if mac_only and sys.platform != "darwin":
            return {"ok": True, "skipped": "non-darwin", "platform": sys.platform}, EXIT_OK
        with watch_lock(self.state_file, blocking=False) as got_lock:
            if not got_lock:
                return {"ok": True, "abstained": False, "skipped": "busy"}, EXIT_OK
            poll_out = self._reconcile(invoked_by="watch")
            if poll_out.get("abstained"):
                inbox_out: Dict[str, Any] = {"ok": True, "skipped": "poll-abstained", "routed": []}
                rc = EXIT_UNMEASURED
            else:
                started = _now_iso()
                inbox_out = self.ingest_inbox_replies()
                rc = EXIT_OK if (poll_out.get("ok") and inbox_out.get("ok")) else EXIT_FAILED
                if self._inbox_thread():
                    # Intake can update the cursor and reconcile delivered replies.
                    # Reload under the same lock and never store transport output.
                    try:
                        state = load_state(self.state_file)
                        state["last_inbox"] = {
                            "at": started, "status": "ok" if rc == EXIT_OK else "failed",
                        }
                        save_state(self.state_file, state)
                    except (StateError, OSError):
                        inbox_out.update(ok=False, error="inbox status write failed")
                        rc = EXIT_FAILED
        payload: Dict[str, Any] = {
            "ok": rc == EXIT_OK,
            "at": _now_iso(),
            "poll": poll_out,
            "inbox": inbox_out,
        }
        if poll_out.get("abstained"):
            payload["abstained"] = True
            payload["reason"] = poll_out.get("reason")
        if log_file:
            log_entry: Dict[str, Any] = {
                "at": payload["at"],
                "ok": payload["ok"],
                "abstained": bool(payload.get("abstained")),
                "reason": payload.get("reason"),
                "surfaced": poll_out.get("surfaced") or [],
                "deduped": len(poll_out.get("deduped") or []),
                "origin_visible": len(poll_out.get("origin_visible") or []),
                "cleared": poll_out.get("cleared") or [],
                "routed": inbox_out.get("routed") or [],
                "retryable": inbox_out.get("retryable") or [],
                "inbox_error": inbox_out.get("error"),
                "unaddressed_history": sum(row.get("reason") == "unaddressed-history"
                                           for row in inbox_out.get("ignored", [])),
            }
            if poll_out.get("abstained"):
                detail = poll_out.get("detail")
                if isinstance(detail, dict):
                    if detail.get("lookup_status") is not None:
                        log_entry["lookup_status"] = str(detail.get("lookup_status"))[:40]
                    raw_errs = detail.get("errors")
                    raw_err = ""
                    if isinstance(raw_errs, list) and raw_errs:
                        raw_err = str(raw_errs[0])
                    elif detail.get("error"):
                        raw_err = str(detail.get("error"))
                else:
                    raw_err = str(detail or "")
                if raw_err:
                    raw_err = re.sub(r"(?:https?://\S+|git@\S+)", "<url>", raw_err)
                    raw_err = re.sub(r"(?i)\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]+\b|github_pat_[A-Za-z0-9_]+", "<token>", raw_err)
                    raw_err = re.sub(r"(?i)\bBearer\s+\S+", "Bearer <token>", raw_err)
                    raw_err = re.sub(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b", "<id>", raw_err)
                    log_entry["error_summary"] = " ".join(raw_err.split())[:160]
            _append_rolling_log(log_file, log_entry, max_bytes=max_log_bytes)
        return payload, rc

    def reply(self, receipt_id: str, message: str, *, keep_open: bool = False,
              format_structured: bool = False) -> Tuple[Dict[str, Any], int]:
        rid = str(receipt_id or "").strip()
        msg = str(message or "")
        if not rid:
            return {"ok": False, "error": "receipt_id is required"}, EXIT_USAGE
        if not msg.strip():
            return {"ok": False, "error": "message is required"}, EXIT_USAGE
        if "\x00" in msg:
            return {"ok": False, "error": "message contains NUL byte"}, EXIT_USAGE

        meta = self.store.lookup(rid)
        if meta.get("found") is None or meta.get("authoritative") is not True:
            return {
                "ok": False, "abstained": True, "reason": "receipt-unmeasured",
                "receipt_id": rid, "lookup_status": meta.get("lookup_status"),
                "error": meta.get("error"), "sent": False, "delivered": False,
            }, EXIT_UNMEASURED
        if meta.get("found") is not True:
            return {"ok": False, "receipt_id": rid, "status": "not-found",
                    "sent": False, "delivered": False}, EXIT_FAILED
        rec = dict(meta.get("receipt") or {})
        cur_state = str(rec.get("state") or "OPEN").upper()
        if rec.get("reply_delivered_at"):
            return {
                "ok": True, "receipt_id": rid, "status": "already_delivered",
                "already_delivered": True, "sent": False, "delivered": False,
                "reply_delivered_at": rec.get("reply_delivered_at"),
                "reply_delivery_target": rec.get("reply_delivery_target") or "",
                "state": cur_state,
            }, EXIT_OK
        if cur_state in tuple(getattr(self.qt, "TERMINAL_STATES", ("ANSWERED", "WITHDRAWN"))):
            return {"ok": False, "receipt_id": rid, "status": "already_terminal",
                    "state": cur_state, "sent": False, "delivered": False,
                    "error": "receipt is %s without a reply-delivery marker" % cur_state}, EXIT_FAILED

        try:
            entry = load_state(self.state_file)["entries"].get(rid) or {}
        except StateError as exc:
            return {"ok": False, "abstained": True, "reason": "state-unreadable",
                    "error": str(exc), "sent": False, "delivered": False}, EXIT_UNMEASURED
        if (not _submitted_open(rec, self.qt) or entry.get("status") == "awaiting_submission"
                or _premature_post(entry, rec, self.qt) or _changed_post(entry, rec, self.qt)
                or (entry.get("group_key") and entry["group_key"] != group_key_for(rec))):
            return {"ok": False, "receipt_id": rid, "status": "not-submitted",
                    "sent": False, "delivered": False}, EXIT_FAILED

        origin_host = str(rec.get("origin_host") or "").strip()
        if not origin_host:
            return {"ok": False, "receipt_id": rid, "status": "missing-origin-host",
                    "sent": False, "delivered": False}, EXIT_FAILED
        if origin_host == self.host:
            return {"ok": False, "receipt_id": rid, "status": "not-foreign-host",
                    "sent": False, "delivered": False,
                    "error": "origin_host %s is this host (%s)" % (origin_host, self.host)}, EXIT_FAILED
        t3_tid = _origin_thread_id(rec)
        if not t3_tid or not _THREAD_ID_RE.match(t3_tid):
            return {"ok": False, "receipt_id": rid, "status": "missing-or-invalid-thread-id",
                    "sent": False, "delivered": False}, EXIT_FAILED

        if not self.cmux_bin:
            return {"ok": False, "receipt_id": rid, "status": "cmux-absent",
                    "sent": False, "delivered": False,
                    "error": "no cmux binary found"}, EXIT_FAILED
        resolved = resolve_vm_id(self.cmux_bin, origin_host, runner=self.runner, env=self.env)
        if not resolved.get("ok"):
            return {"ok": False, "receipt_id": rid,
                    "status": resolved.get("status") or "host-unresolvable",
                    "sent": False, "delivered": False,
                    "error": resolved.get("error")}, EXIT_UNMEASURED
        vm_id = resolved["vm_id"]

        parsed_choice = parse_structured_reply(
            msg, rec.get("brief") if isinstance(rec.get("brief"), dict) else None)
        outbound_msg = (
            "Owner reply (Ref: %s) — Selected: %s | Verbatim: %s"
            % (rid, parsed_choice["option_label"], msg)
            if (format_structured and parsed_choice
                and parsed_choice.get("kind") in ("letter", "number")) else msg
        )
        send_argv = _remote_t3_argv(self.cmux_bin, vm_id, "thread", "send", t3_tid, outbound_msg)
        rc, out, err = self.runner(send_argv, timeout=_CMUX_TIMEOUT_S)
        if rc != 0:
            return {
                "ok": False, "receipt_id": rid, "status": "send-failed",
                "sent": False, "delivered": False, "rc": rc,
                "vm_id": vm_id, "thread_id": t3_tid,
                "error": (err or out).strip()[:300] or "cmux vm exec rc=%s" % rc,
                "retryable": True,
            }, EXIT_FAILED

        target = "%s:%s" % (origin_host, t3_tid)
        mark = self.store.mark_reply_delivered(rid, target=target)
        if isinstance(mark, dict) and mark.get("already_delivered"):
            already = True
        elif isinstance(mark, dict) and mark.get("delivered"):
            already = False
        else:
            return {
                "ok": False, "receipt_id": rid, "status": "delivery-marker-failed",
                "sent": True, "delivered": False, "vm_id": vm_id, "thread_id": t3_tid,
                "error": (mark or {}).get("error") if isinstance(mark, dict) else "unknown",
                "persist_status": (mark or {}).get("persist_status") if isinstance(mark, dict) else None,
            }, EXIT_FAILED

        transitioned_to = None
        transition_note = ""
        transition_warning = None
        if not keep_open:
            tr = self.qt.status(receipt_id=rid, state="ANSWERED",
                                note="reply delivered outbound by owner_question_watch",
                                store=self.store)
            if isinstance(tr, dict) and tr.get("updated"):
                transitioned_to = "ANSWERED"
            elif isinstance(tr, dict) and tr.get("already_terminal"):
                transitioned_to = str((tr.get("receipt") or {}).get("state") or "TERMINAL")
            else:
                transition_warning = (tr or {}).get("error") or "transition did not apply"
                transition_note = str(transition_warning)

        # Reconcile Mac surfacing state after a successful reply/transition (fail-closed).
        reconcile: Dict[str, Any]
        if keep_open:
            reconcile = {"ok": True, "skipped": "keep-open"}
        else:
            reconcile = self._reconcile(invoked_by="reply", receipt_id=rid)
            if reconcile.get("abstained"):
                transition_warning = transition_warning or (
                    "watcher state reconcile abstained: %s" % reconcile.get("reason"))
        final_state = (transitioned_to if transitioned_to in
                       tuple(getattr(self.qt, "TERMINAL_STATES", ("ANSWERED", "WITHDRAWN")))
                       else cur_state)
        return {
            "ok": True, "receipt_id": rid, "status": "delivered" if not already else "already_delivered",
            "already_delivered": already, "sent": True, "delivered": True,
            "vm_id": vm_id, "thread_id": t3_tid, "target": target,
            "reply_delivered_at": (mark or {}).get("reply_delivered_at"),
            "reply_delivery_target": (mark or {}).get("reply_delivery_target") or target,
            "transitioned_to": transitioned_to,
            "transition_warning": transition_warning or transition_note or None,
            "parsed_choice": parsed_choice,
            "state": final_state.upper(),
            "watcher": reconcile,
        }, EXIT_OK


def _inbox_status(state: Dict[str, Any], thread: str) -> str:
    """A health process may lack the watcher's environment. Keep persisted failures."""
    inbox = state.get("last_inbox")
    status = inbox.get("status") if isinstance(inbox, dict) else None
    if status == "failed":
        return "failed"
    if status == "ok":
        cursor = state.get("inbox_cursor")
        measured = cursor.get("thread_id") if isinstance(cursor, dict) else None
        if measured and (not thread or thread == measured):
            return "ok"
    # A legacy cursor establishes configuration, never a successful latest read.
    if not thread and (status == "disabled" or (
            "last_inbox" not in state and "inbox_cursor" not in state)):
        return "disabled"
    return "unmeasured"


def health_check(state_file: str, *, max_age_seconds: float = DEFAULT_HEALTH_MAX_AGE_S,
                 now: Optional[datetime.datetime] = None) -> Tuple[Dict[str, Any], int]:
    """Check receipt freshness and configured reply intake without contacting either service."""
    if not os.path.exists(state_file):
        return {"ok": False, "healthy": False, "reason": "missing-state",
                "state_file": state_file}, EXIT_FAILED
    try:
        state = load_state(state_file)
    except StateError as exc:
        return {"ok": False, "healthy": False, "reason": "state-unreadable",
                "error": str(exc), "state_file": state_file}, EXIT_FAILED
    last_poll = state.get("last_poll") if isinstance(state.get("last_poll"), dict) else {}
    status = str(last_poll.get("status") or "")
    last_ok_raw = last_poll.get("last_ok_at") or state.get("last_ok_at") or (
        last_poll.get("at") if status == "ok" else None)
    ref_now = now if now is not None else datetime.datetime.now(datetime.timezone.utc)
    thread = resolve_watch_config(state_file=state_file)["OWNER_QUESTION_WATCH_T3_THREAD_ID"]
    inbox_status = _inbox_status(state, thread)
    result = {
        "ok": False, "healthy": False, "state_file": state_file,
        "last_poll_status": status or "missing", "last_ok_at": last_ok_raw,
        "active_foreign_open": last_poll.get("active_foreign_open") or [],
        "last_inbox_status": inbox_status, "max_age_seconds": max_age_seconds,
    }
    if status != "ok":
        result.update(reason="last-poll-not-ok", last_poll_reason=last_poll.get("reason"))
        return result, EXIT_FAILED
    last_ok_dt = _parse_iso_utc(last_ok_raw)
    if last_ok_dt is None:
        return dict(result, reason="invalid-last-ok-timestamp"), EXIT_FAILED
    age_s = (ref_now - last_ok_dt).total_seconds()
    result["age_seconds"] = round(age_s, 2)
    if not 0 <= age_s <= max_age_seconds:
        return dict(result, reason="stale"), EXIT_FAILED
    if inbox_status != "disabled":
        if inbox_status != "ok":
            return dict(result, reason="last-inbox-not-ok"), EXIT_FAILED
        checked = _parse_iso_utc(state["last_inbox"].get("at"))
        if checked is None:
            return dict(result, reason="invalid-inbox-timestamp"), EXIT_FAILED
        inbox_age = (ref_now - checked).total_seconds()
        result["inbox_age_seconds"] = round(inbox_age, 2)
        if not 0 <= inbox_age <= max_age_seconds:
            return dict(result, reason="stale-inbox"), EXIT_FAILED
    return dict(result, ok=True, healthy=True), EXIT_OK


# ── CLI ──────────────────────────────────────────────────────────────────────────────────────

def _build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="owner_question_watch.py",
        description=(
            "Outbound-only Mac watcher & reply relay for foreign-host OPEN owner-question "
            "receipts (#4994, #5015, #4952 zero-peer-link)."),
        epilog=(
            "Environment (also read non-executing from $HOME/.pi/agent/keys.env when unset and "
            "the default state file is used):\n"
            "  ORCH_QUESTION_RECEIPT_REMOTE          shared canonical Git CAS remote\n"
            "  ORCH_QUESTION_RECEIPT_HOST            this box's host name (default hostname)\n"
            "  OWNER_QUESTION_WATCH_T3_THREAD_ID     Mac T3 inbox thread id for surfaced entries\n"
            "  OWNER_QUESTION_WATCH_HOST_MAP         JSON object or path mapping origin_host aliases\n"
            "  T3_MCP_URL / T3_MCP_BEARER_TOKEN      local Mac T3 MCP endpoint for pin/unpin writes\n"
            "  OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD optional JSON argv outbound hook on last-open\n"
            "  OWNER_QUESTION_WATCH_CMUX / CMUX_BIN  cmux binary override\n\n"
            "Host boundaries: T3 0.1.16 has no T3 CLI pin/unpin, and a cell's T3 MCP write token is "
            "injected per-thread, not into a generic outbound `cmux vm exec` shell. Missing Mac "
            "T3 write credentials return structured `native_action_required` actions instead of "
            "claiming a pin/unpin."),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("--state-file", default=None,
                   help="watcher state JSON (default ~/.pi/agent/state/owner-question-watch.json)")
    p.add_argument("--current-host", default=None,
                   help="this box's host name (default ORCH_QUESTION_RECEIPT_HOST/ORCH_HOST_NAME/hostname)")
    p.add_argument("--remote", default=None,
                   help="shared canonical receipt remote (default env/keys.env)")
    p.add_argument("--receipt-dir", default=None,
                   help="local receipt cache/retry dir (default ORCH_QUESTION_RECEIPT_DIR)")
    p.add_argument("--cmux-bin", default=None, help="cmux executable (default PATH)")
    p.add_argument("--host-map", default=None,
                   help="JSON object or path mapping origin_host aliases to cell labels/VM names")
    p.add_argument("--json", action="store_true", help="emit JSON (default)")

    sub = p.add_subparsers(dest="cmd", required=True)
    pp = sub.add_parser("poll", help="reconcile foreign-host OPEN questions into Mac T3")
    pp.add_argument("--json", action="store_true", help="emit JSON")

    wp = sub.add_parser("watch", help="run serialized poll + ordinary inbox reply relay pass")
    wp.add_argument("--mac-only", action="store_true",
                    help="exit 0 cleanly on non-Darwin platforms")
    wp.add_argument("--log-file", default=None,
                    help="capped 0600 JSONL log file (default ~/.pi/agent/state/owner-question-watch.log)")
    wp.add_argument("--max-log-bytes", type=int, default=DEFAULT_MAX_LOG_BYTES,
                    help="maximum rolling log size in bytes")
    wp.add_argument("--json", action="store_true", help="emit JSON")

    hp = sub.add_parser("health", help="verify receipt polling and configured reply intake")
    hp.add_argument("--max-age-seconds", type=float, default=DEFAULT_HEALTH_MAX_AGE_S,
                    help="maximum age of each required measurement in seconds (default 300)")
    hp.add_argument("--json", action="store_true", help="emit JSON")

    rp = sub.add_parser("reply", help="send an outbound reply to the owning cloud thread")
    rp.add_argument("--receipt-id", required=True, help="OPEN receipt id")
    rp.add_argument("--message", default=None, help="reply text")
    rp.add_argument("--message-file", default=None, help="file containing reply text ('-' stdin)")
    rp.add_argument("--keep-open", action="store_true",
                    help="record delivery marker but leave receipt OPEN")
    rp.add_argument("--json", action="store_true", help="emit JSON")
    return p


def _emit(payload: Dict[str, Any], *, as_json: bool) -> None:
    if as_json:
        print(json.dumps(payload, sort_keys=True))
        return
    if payload.get("abstained"):
        sys.stdout.write("ABSTAINED: %s\n" % (payload.get("reason") or "unmeasured"))
        return
    if "surfaced" in payload:
        sys.stdout.write(
            "poll ok surfaced=%d deduped=%d cleared=%d\n"
            % (len(payload.get("surfaced") or []), len(payload.get("deduped") or []),
               len(payload.get("cleared") or [])))
        return
    sys.stdout.write("%s %s\n" % (payload.get("status") or ("ok" if payload.get("ok") else "failed"),
                                  payload.get("receipt_id") or ""))


def main(argv: Optional[List[str]] = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    state_file = args.state_file or _default_state_file()
    if args.cmd == "health":
        payload, rc = health_check(state_file, max_age_seconds=args.max_age_seconds)
        _emit(payload, as_json=True)
        return rc
    if args.cmd == "watch" and args.mac_only and sys.platform != "darwin":
        _emit({"ok": True, "skipped": "non-darwin", "platform": sys.platform}, as_json=True)
        return EXIT_OK
    try:
        qt = load_question_triage()
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write("owner_question_watch: cannot load question_triage: %s\n" % exc)
        return EXIT_FAILED
    cfg = resolve_watch_config(
        remote_arg=args.remote, host_arg=args.current_host, state_file=args.state_file)
    host = resolve_host(args.current_host, state_file=args.state_file)
    remote = cfg["ORCH_QUESTION_RECEIPT_REMOTE"]
    receipt_dir = args.receipt_dir or os.environ.get("ORCH_QUESTION_RECEIPT_DIR") or _default_receipt_dir()
    store = qt.ReceiptStore(root=receipt_dir, remote=remote or None, host=host)
    env = dict(os.environ)
    for k, v in cfg.items():
        if v or k in env:
            env[k] = v
    if args.host_map:
        env["OWNER_QUESTION_WATCH_HOST_MAP"] = args.host_map
    cmux_bin = args.cmux_bin or _find_cmux(env=env)
    watcher = OwnerQuestionWatcher(
        store=store, qt=qt, state_file=state_file, host=host,
        notifier=MacT3Notifier(env=env, qt_module=qt), cmux_bin=cmux_bin, env=env)
    if args.cmd == "poll":
        payload, rc = watcher.poll()
        _emit(payload, as_json=True)
        return rc
    if args.cmd == "watch":
        log_file = args.log_file
        if log_file is None and _is_default_state_file(args.state_file):
            log_file = _default_log_file()
        payload, rc = watcher.watch(
            mac_only=args.mac_only, log_file=log_file, max_log_bytes=args.max_log_bytes)
        _emit(payload, as_json=True)
        return rc
    if args.cmd == "reply":
        msg = args.message
        if msg is None and args.message_file:
            if args.message_file == "-":
                msg = sys.stdin.read()
            else:
                try:
                    with open(args.message_file, "r", encoding="utf-8") as fh:
                        msg = fh.read()
                except OSError as exc:
                    sys.stderr.write("owner_question_watch: cannot read message file: %s\n" % exc)
                    return EXIT_USAGE
        with watch_lock(state_file, blocking=True, timeout_s=10.0) as got_lock:
            if not got_lock:
                _emit({"ok": False, "abstained": True, "reason": "state-lock-busy",
                       "sent": False, "delivered": False}, as_json=True)
                return EXIT_UNMEASURED
            payload, rc = watcher.reply(args.receipt_id, msg or "", keep_open=args.keep_open)
        _emit(payload, as_json=True)
        return rc
    return EXIT_USAGE


if __name__ == "__main__":
    raise SystemExit(main())
