#!/usr/bin/env python3
"""tools/fleet/t3_claim_sync.py — automatic T3 thread claim publisher (#4995).

THE MISSING HALF OF #4995. The first half made `<host>:t3:<thread_id>` a valid,
non-reaped owner kind and exposed `claim.acquire` / `claim.renew` / `claim.release`
for interactive threads. That still required either a caller to pass
`--claim-key` or the agent to call a tool by hand. This helper is the host-side
publisher that makes ordinary, unmodified interactive T3 threads claim their work
automatically.

WHAT IT DOES
------------
1. Reads the local T3 thread population with `t3 thread list --json`. For rows
   missing `branch`/`archived` (T3 0.1.16's list omits both for every row), bulk
   enrichment first reads T3's local read-only projection SQLite (exact
   threadId/project/title/updatedAt validation per row), falling back to
   `t3 thread show <id> --json` only for unvalidated/unenriched rows.
2. Derives **explicit** issue/PR keys from structured metadata only:
     * `linkedPullRequest` / `pullRequests` -> `pr-<N>` (and `<N>-<sha12>` when a
       40-hex head sha is present, so the per-head repair gate sees it too)
     * `branch` matching `fix/<N>*` or `feat/<N>*` -> `issue-<N>`
     * `branch` matching `pr-<N>` -> `pr-<N>`
     * explicit `#<N>` in the thread title (or a structured `issue` field) ->
       `issue-<N>`
   No free-text body parsing and no guessing from arbitrary numbers.
3. For every active (unsettled, unarchived) thread it acquires or renews each
   key through `scripts/orchestrator-harness/claims.sh`, owned by
   `<host>:t3:<thread_id>`.
4. Releases every claim fenced (exact owner + claim commit) the moment the thread
   is `settled=true`, `archived=true`, disappears from the thread list, or stops
   naming that key.
5. State lives in one JSON file (`--state`, default `$T3_CLAIM_STATE` or
   `$O/state/t3-claims.json`) so release uses the exact commit token this helper
   minted, never a guessed value.

FAIL-CLOSED
-----------
An unreadable `t3 thread list` (non-zero exit, non-JSON, wrong shape) exits 2
BEFORE any claim read/write: it mints nothing and releases nothing. A per-thread
`t3 thread show` failure mints/drops no keys; it still renews stored claims for a
list-active row and releases stored claims for a list-inactive row. A
corrupt/unreadable state file (including nested records) also refuses to run
rather than overwriting or inventing ownership.

BOUNDED TTL / RECOVERY
----------------------
`--ttl` (or `CLAIM_T3_TTL`, default 1800s) is clamped to T3/claims.sh's ceiling
(48000s for issue keys, 43200s for PR/head keys by claims.sh itself). A crashed
or offline host simply stops renewing; the normal `claims.sh` TTL expiry then
frees the key for another box — no orphan reap is needed, and `claim_orphan_reason`
never treats `<host>:t3:<id>` as a dead local PID while the lease is live.

ZERO PEER LINK
--------------
Outbound to the repository's Git remote only (`refs/claims/*`). Nothing here
contacts a Mac or opens a cell->Mac channel.

STATED HOST BOUNDARY
--------------------
* One target repo per invocation (`--repo`; default `$CLAIM_REPO`/`$REPO`/cwd). The
  `t3 thread list`/`show` calls run in that checkout as cwd, and all claims are
  anchored there — never to a disposable `worktreePath`, which may be removed
  before settle. Hosts with several distinct repos run one invocation per repo
  against a shared state file (records carry their project).
* The window before a thread first names an issue/PR, or before the first sync
  tick, is unclaimed by construction. An interactive thread can close that window
  immediately with the MCP `claim.acquire` tool guided by AGENTS.md; the sync
  tick then adopts/renews the same `<host>:t3:<thread_id>` owner.

BOUNDED PROBES
--------------
Internal environment knobs (defaults keep every probe bounded below the 30 s
controller refusal limit; invalid/empty values fall back to the default):
`T3_CLAIM_SYNC_BUDGET_S` (25), `T3_CLAIM_LIST_TIMEOUT_S` (10),
`T3_CLAIM_LIST_ATTEMPTS` (2), `T3_CLAIM_SHOW_TIMEOUT_S` (8),
`T3_CLAIM_SHOW_WORKERS` (8), `T3_CLAIM_PR_LOOKUP_TIMEOUT_S` (10),
`T3_CLAIM_STATE_DB` (default `$T3CODE_HOME/userdata/statev2.sqlite`; empty disables
projection enrichment).
CLI flags, `--help`, the sync JSON payload and exit codes are unchanged.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Dict, Iterator, List, Optional, Tuple
from urllib.parse import quote

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_TTL = 1800
MAX_T3_TTL = 48000
SYNC_BUDGET_S = 25.0
LIST_TIMEOUT_S = 10.0
LIST_ATTEMPTS = 2
SHOW_TIMEOUT_S = 8.0
SHOW_WORKERS = 8
PR_LOOKUP_TIMEOUT_S = 10.0
PROJECTION_DB_BUSY_TIMEOUT_S = 0.25
_OWNER_ID = r"(?=.{1,200}\Z)(?:[A-Za-z0-9._:-]|%[0-9A-Fa-f]{2})+"
_OWNER_ID_RE = re.compile(r"^" + _OWNER_ID + r"\Z")
_T3_OWNER_RE = re.compile(r"^(?P<host>[A-Za-z0-9._-]{1,128}):t3:(?P<id>" + _OWNER_ID + r")\Z")
_KEY_RE = re.compile(r"^(?:issue-[0-9]{1,12}|pr-[0-9]{1,12}|[0-9]{1,12}-[0-9a-fA-F]{12})\Z")
_TITLE_ISSUE_RE = re.compile(r"(?<![A-Za-z0-9_])#([0-9]{1,12})\b")
_BRANCH_ISSUE_RE = re.compile(r"^(?:fix|feat)/([0-9]{1,12})(?=$|[^0-9])")
_BRANCH_PR_RE = re.compile(r"(?:^|/)pr[-_]?([0-9]{1,12})(?:[-_/]|$)")
_HEX40_RE = re.compile(r"^[0-9a-fA-F]{40}\Z")
_CLI_KEYS = frozenset(("rc", "ref", "owner", "commit", "until", "result"))


def _now() -> int:
    return int(time.time())


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    try:
        val = float(raw)
    except (TypeError, ValueError):
        return default
    return val if math.isfinite(val) and val > 0 else default


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    try:
        val = int(raw)
    except (TypeError, ValueError):
        return default
    return val if val > 0 else default


def _parse_kv(stdout: str) -> Optional[Dict[str, str]]:
    out: Dict[str, str] = {}
    for line in (stdout or "").splitlines():
        if not line.strip():
            continue
        key, sep, val = line.partition("=")
        key = key.strip()
        if not sep or key not in _CLI_KEYS or key in out:
            return None
        out[key] = val
    return out


def _unique_fields(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON field")
    return obj


def _invalid_constant(token: str):
    raise ValueError("invalid JSON constant " + token)


def _parse_json_tolerant(raw: str) -> Any:
    """T3 can print diagnostic lines around its JSON. Never recover a nested or second value."""
    lines = raw.strip(" \t\r\n").split("\n")
    # Only discard standalone text, never a JSON delimiter or scalar.
    diagnostic = re.compile(r"[ \t]*(?!(?:true|false|null|NaN|Infinity)\b)[A-Za-z][^\[\]{}]*")
    while lines and diagnostic.fullmatch(lines[-1]):
        lines.pop()
    start = 0
    while start < len(lines) and diagnostic.fullmatch(lines[start]):
        start += 1
    try:
        return json.loads("\n".join(lines[start:]), object_pairs_hook=_unique_fields,
                          parse_constant=_invalid_constant)
    except ValueError:
        return None


def _lease_needs_renew(rec: Dict[str, Any], ttl: int, now: int) -> bool:
    """Renew only near expiry so the interactive agent's own commit token stays usable."""
    until = rec.get("lease_until")
    if not isinstance(until, int):
        return True
    threshold = max(60, min(ttl // 2, 900))
    return (until - now) <= threshold


def _parse_positive_int(value: Any) -> Optional[int]:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value if value > 0 else None
    if isinstance(value, str) and re.fullmatch(r"[1-9][0-9]*", value.strip()):
        return int(value.strip())
    return None


def _clean_repo_slug(value: str) -> str:
    v = (value or "").strip()
    if v.endswith(".git"):
        v = v[:-4]
    if re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", v):
        return v.lower()
    return ""


def _slug_from_url(url: str) -> str:
    u = (url or "").strip()
    if not u:
        return ""
    if "://" in u:
        scheme, rest = u.split("://", 1)
        if scheme.lower() == "file":
            return ""
        path = rest.split("/", 1)[1] if "/" in rest else ""
    else:
        m = re.match(r"^(?:[^@/\s]+@)?[^:/\s]+:(.+)$", u)
        path = m.group(1) if m else ""
    if not path:
        return ""
    path = path.split("?", 1)[0].split("#", 1)[0]
    parts = [x for x in path.split("/") if x]
    if len(parts) >= 2:
        return _clean_repo_slug(parts[-2] + "/" + parts[-1])
    return ""


def _slug_from_issue_url(value: str) -> str:
    m = re.search(r"/([^/\s]+)/([^/\s]+)/(?:pull|issues)/([0-9]{1,12})\b", value or "")
    if m:
        return _clean_repo_slug(m.group(1) + "/" + m.group(2))
    return ""


def _slug_from_any_url(value: str) -> str:
    return _slug_from_issue_url(value) or _slug_from_url(value)


def _metadata_repo_slug(value: Any) -> str:
    if isinstance(value, dict):
        for k in ("repository", "repo", "repoFullName", "repositoryFullName",
                  "repository_url", "repositoryUrl", "repo_url",
                  "nameWithOwner", "name_with_owner", "fullName", "full_name",
                  "repo_full_name"):
            v = value.get(k)
            if isinstance(v, str):
                slug = _clean_repo_slug(v) or _slug_from_any_url(v)
                if slug:
                    return slug
            elif isinstance(v, dict):
                slug = _metadata_repo_slug(v)
                if slug:
                    return slug
        v = value.get("scope")
        if isinstance(v, (dict, str)):
            slug = _metadata_repo_slug(v)
            if slug:
                return slug
        for k in ("url", "htmlUrl", "html_url", "link"):
            v = value.get(k)
            if isinstance(v, str):
                slug = _slug_from_any_url(v)
                if slug:
                    return slug
        repo_name = value.get("name")
        owner = value.get("owner")
        if isinstance(repo_name, str) and isinstance(owner, dict):
            login = owner.get("login")
            if isinstance(login, str):
                slug = _clean_repo_slug(login + "/" + repo_name)
                if slug:
                    return slug
        return ""
    if isinstance(value, str):
        return _slug_from_any_url(value) or _clean_repo_slug(value)
    return ""


def _metadata_matches_repo(value: Any, origin_slug: str) -> bool:
    if not origin_slug:
        return True
    slug = _metadata_repo_slug(value)
    return (not slug) or slug == origin_slug


def _scope_metadata(value: Any, origin_slug: str) -> Any:
    if not origin_slug:
        return value
    if isinstance(value, list):
        return [item for item in value if _metadata_matches_repo(item, origin_slug)]
    if value is None:
        return None
    return value if _metadata_matches_repo(value, origin_slug) else None


def _repo_origin_slug(repo: str) -> str:
    try:
        proc = subprocess.run(["git", "-C", repo, "remote", "get-url", "origin"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              timeout=15, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if proc.returncode != 0:
        return ""
    return _slug_from_url((proc.stdout or "").strip())


def _pr_numbers(value: Any) -> List[int]:
    """Explicit PR numbers from structured `linkedPullRequest`/`pullRequests`."""
    nums: List[int] = []
    if value is None:
        return nums
    if isinstance(value, list):
        for item in value:
            nums.extend(_pr_numbers(item))
        return nums
    if isinstance(value, dict):
        for k in ("number", "prNumber", "pr_number", "pullRequestNumber"):
            n = _parse_positive_int(value.get(k))
            if n is not None:
                nums.append(n)
        for k in ("url", "htmlUrl", "html_url", "headRefName", "branch"):
            v = value.get(k)
            if isinstance(v, str):
                for m in re.finditer(r"(?:/pull/([0-9]{1,12})\b|(?:^|/)pr[-_]?([0-9]{1,12})\b)",
                                     v):
                    val = m.group(1) or m.group(2)
                    if val:
                        nums.append(int(val))
        return nums
    if isinstance(value, str):
        for m in re.finditer(r"(?:/pull/([0-9]{1,12})\b|(?:^|/)pr[-_]?([0-9]{1,12})\b|"
                             r"(?<![A-Za-z0-9_])#([0-9]{1,12})\b)", value):
            val = m.group(1) or m.group(2) or m.group(3)
            if val:
                nums.append(int(val))
        if not nums:
            n = _parse_positive_int(value)
            if n is not None:
                nums.append(n)
        return nums
    n = _parse_positive_int(value)
    return [n] if n is not None else []


def _pr_head_shas(value: Any) -> List[Tuple[int, str]]:
    """(pr_number, head_sha12) pairs carried by structured PR metadata, when present."""
    pairs: List[Tuple[int, str]] = []
    if isinstance(value, list):
        for item in value:
            pairs.extend(_pr_head_shas(item))
        return pairs
    if not isinstance(value, dict):
        return pairs
    nums = _pr_numbers(value)
    if len(nums) != 1:
        for k in ("headRefName",):
            v = value.get(k)
            if isinstance(v, str):
                for m in re.finditer(r"(?:^|/)pr[-_]?([0-9]{1,12})\b", v):
                    nums = [int(m.group(1))]
                    break
    if not nums:
        return pairs
    for k in ("headSha", "headRefOid", "head_sha", "head_ref_oid", "sha"):
        v = value.get(k)
        if isinstance(v, str) and _HEX40_RE.match(v):
            for n in nums:
                pairs.append((n, v[:12].lower()))
            break
    return pairs


def _issue_numbers_from(value: Any) -> List[int]:
    if value is None:
        return []
    if isinstance(value, list):
        out: List[int] = []
        for item in value:
            out.extend(_issue_numbers_from(item))
        return out
    if isinstance(value, dict):
        out = []
        for k in ("number", "issueNumber", "issue_number"):
            n = _parse_positive_int(value.get(k))
            if n is not None:
                out.append(n)
        for k in ("url", "htmlUrl", "html_url"):
            v = value.get(k)
            if isinstance(v, str):
                out.extend(int(m.group(1)) for m in re.finditer(r"/issues/([0-9]{1,12})\b", v))
        return out
    if isinstance(value, str):
        out = [int(m.group(1)) for m in re.finditer(r"/issues/([0-9]{1,12})\b", value)]
        out.extend(int(m.group(1)) for m in _TITLE_ISSUE_RE.finditer(value))
        if not out:
            n = _parse_positive_int(value)
            if n is not None:
                out.append(n)
        return out
    n = _parse_positive_int(value)
    return [n] if n is not None else []


def extract_keys(thread: Dict[str, Any], origin_slug: str = "") -> List[str]:
    """Explicit T3 claim keys for one thread (sorted, deduplicated)."""
    keys = set()
    for field in ("linkedPullRequest", "pullRequests"):
        val = _scope_metadata(thread.get(field), origin_slug)
        for n in _pr_numbers(val):
            keys.add("pr-%d" % n)
        for n, sha12 in _pr_head_shas(val):
            keys.add("%d-%s" % (n, sha12))
    for field in ("issue", "issueRef", "linkedIssue", "linkedIssues", "issues"):
        for n in _issue_numbers_from(_scope_metadata(thread.get(field), origin_slug)):
            keys.add("issue-%d" % n)

    branch = thread.get("branch")
    if isinstance(branch, str) and branch.strip():
        b = branch.strip()
        if b.startswith("refs/heads/"):
            b = b[len("refs/heads/"):]
        m = _BRANCH_ISSUE_RE.match(b)
        if m:
            keys.add("issue-%d" % int(m.group(1)))
        for m in _BRANCH_PR_RE.finditer(b):
            keys.add("pr-%d" % int(m.group(1)))

    title = thread.get("title")
    if isinstance(title, str):
        for m in _TITLE_ISSUE_RE.finditer(title):
            keys.add("issue-%d" % int(m.group(1)))

    return sorted(k for k in keys if _KEY_RE.match(k))


def _resolve_pr_head_key(repo: str, pr_number: int,
                         timeout: float = PR_LOOKUP_TIMEOUT_S) -> Tuple[Optional[str], bool]:
    """Resolve `<pr>-<sha12>` from the repo's GitHub PR head ref.

    Returns (key, reliable). reliable=False means the lookup itself failed
    (timeout/transport error), so an existing stored per-head claim must be kept;
    reliable=True with key=None means the ref was positively absent.
    """
    ref = "refs/pull/%d/head" % pr_number
    if timeout <= 0:
        return None, False
    try:
        proc = subprocess.run(["git", "-C", repo, "ls-remote", "origin", ref],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None, False
    if proc.returncode != 0:
        return None, False
    for line in (proc.stdout or "").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1] == ref and _HEX40_RE.match(parts[0]):
            return "%d-%s" % (pr_number, parts[0][:12].lower()), True
    return None, True


def augment_pr_head_keys(keys: List[str], repo: str,
                         timeout: float = PR_LOOKUP_TIMEOUT_S,
                         deadline: Optional[float] = None) -> Tuple[List[str], set]:
    out = set(keys)
    unknown = set()
    for key in list(keys):
        if not key.startswith("pr-"):
            continue
        num = _parse_positive_int(key[3:])
        if num is None:
            continue
        if any(k.startswith("%d-" % num) for k in keys):
            continue
        call_timeout = timeout
        if deadline is not None:
            call_timeout = max(0.0, min(timeout, deadline - time.monotonic()))
        head_key, reliable = _resolve_pr_head_key(repo, num, timeout=call_timeout)
        if head_key:
            out.add(head_key)
        elif not reliable:
            unknown.add(num)
    return sorted(k for k in out if _KEY_RE.match(k)), unknown


def _extract_thread_fields(payload: Any) -> Optional[Dict[str, Any]]:
    if not isinstance(payload, dict):
        return None
    if isinstance(payload.get("thread"), dict):
        return payload["thread"]
    if "threadId" in payload:
        return payload
    return None


def read_t3_list(t3_bin: str, project: str,
                 timeout: float = LIST_TIMEOUT_S, attempts: int = LIST_ATTEMPTS,
                 deadline: Optional[float] = None
                 ) -> Tuple[Optional[List[Dict[str, Any]]], str]:
    # `t3 thread list` defaults its project to the CURRENT DIRECTORY. The controller runs from $O
    # (or `/`), not the target checkout, so an unscoped call reads no project (rc=1) while a cwd
    # that happens to be another project would read the WRONG population and release its threads'
    # claims as disappeared. Run the CLI IN the invocation's target checkout.
    last_err = "t3 thread list failed"
    for _attempt in range(max(1, int(attempts or 1))):
        call_timeout = timeout
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None, last_err if last_err != "t3 thread list failed" else (
                    "t3 thread list failed: time budget exhausted")
            call_timeout = min(timeout, remaining)
        try:
            proc = subprocess.run([t3_bin, "thread", "list", "--json"], cwd=project,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, timeout=max(0.05, call_timeout), check=False)
        except subprocess.TimeoutExpired:
            last_err = "t3 thread list failed: timed out after %.1fs" % call_timeout
            continue
        except OSError as exc:
            return None, "t3 thread list failed: %s" % exc
        if proc.returncode != 0:
            last_err = "t3 thread list rc=%d: %s" % (
                proc.returncode, (proc.stderr or proc.stdout or "").strip()[:300])
            continue
        rows = _parse_json_tolerant(proc.stdout or "")
        if rows is None:
            return None, "t3 thread list returned non-JSON"
        if not isinstance(rows, list):
            return None, "t3 thread list returned %s, expected a JSON list" % type(rows).__name__
        out: List[Dict[str, Any]] = []
        seen_ids = set()
        for row in rows:
            if not isinstance(row, dict):
                return None, "t3 thread list carried a non-object row"
            tid = row.get("threadId")
            if not isinstance(tid, str) or not _OWNER_ID_RE.match(tid):
                return None, "t3 thread list carried an invalid threadId"
            if tid in seen_ids:
                return None, "t3 thread list carried duplicate threadId %s" % tid
            seen_ids.add(tid)
            out.append(row)
        return out, ""
    return None, last_err


def read_t3_show(t3_bin: str, thread_id: str, project: str,
                 timeout: float = SHOW_TIMEOUT_S) -> Tuple[Optional[Dict[str, Any]], str]:
    if timeout <= 0:
        return None, "t3 thread show %s skipped: metadata budget exhausted" % thread_id
    try:
        proc = subprocess.run(
            [t3_bin, "thread", "show", thread_id, "--json", "--messages", "0"],
            cwd=project, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            timeout=max(0.05, timeout), check=False)
    except subprocess.TimeoutExpired:
        return None, "t3 thread show %s failed: timed out after %.1fs" % (thread_id, timeout)
    except OSError as exc:
        return None, "t3 thread show %s failed: %s" % (thread_id, exc)
    if proc.returncode != 0:
        return None, "t3 thread show %s rc=%d: %s" % (
            thread_id, proc.returncode, (proc.stderr or proc.stdout or "").strip()[:300])
    payload = _parse_json_tolerant(proc.stdout or "")
    if payload is None:
        return None, "t3 thread show %s returned non-JSON" % thread_id
    # T3's top-level `error` is latestRunError, NOT a read failure; a failed latest
    # run still returns a valid thread object (which is what we need). A payload with
    # no readable thread falls through to the no-thread-object refusal below.
    thread = _extract_thread_fields(payload)
    if thread is None:
        return None, "t3 thread show %s returned no thread object" % thread_id
    got = thread.get("threadId")
    if got != thread_id:
        return None, "t3 thread show %s returned threadId %r" % (thread_id, got)
    return thread, ""


def resolve_t3_state_db(env: Optional[Dict[str, str]] = None) -> str:
    """Path to T3's local projection SQLite (empty disables bulk enrichment)."""
    env = os.environ if env is None else env
    if "T3_CLAIM_STATE_DB" in env:
        return str(env.get("T3_CLAIM_STATE_DB") or "").strip()
    home = str(env.get("T3CODE_HOME") or "").strip()
    if not home:
        home = os.path.join(os.path.expanduser("~"), ".t3")
    return os.path.join(home, "userdata", "statev2.sqlite")


def _validated_projection_metadata(row: Dict[str, Any], tid: str,
                                   db_project: Any, db_title: Any,
                                   db_updated: Any, db_archived: Any,
                                   payload_raw: Any) -> Optional[Dict[str, Any]]:
    """Return show-equivalent metadata only when the DB projection matches the list row."""
    if not isinstance(payload_raw, str) or not payload_raw.strip():
        return None
    try:
        payload = json.loads(payload_raw, object_pairs_hook=_unique_fields,
                             parse_constant=_invalid_constant)
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    list_updated = row.get("updatedAt")
    if not isinstance(db_updated, str) or not db_updated:
        return None
    if not isinstance(list_updated, str) or not list_updated or db_updated != list_updated:
        return None
    payload_updated = payload.get("updatedAt")
    if payload_updated is not None and payload_updated != list_updated:
        return None
    list_title = row.get("title")
    if not isinstance(list_title, str) or not list_title:
        return None
    if isinstance(db_title, str) and db_title != list_title:
        return None
    payload_title = payload.get("title")
    if payload_title is not None and payload_title != list_title:
        return None
    list_project = row.get("projectId")
    if isinstance(list_project, str) and list_project:
        if db_project != list_project:
            return None
        payload_project = payload.get("projectId")
        if payload_project is not None and payload_project != list_project:
            return None
    elif not isinstance(db_project, str) or not db_project:
        return None
    if payload.get("id") not in (None, tid) or payload.get("threadId") not in (None, tid):
        return None
    if "branch" not in payload:
        return None
    branch = payload.get("branch")
    if branch is not None and not isinstance(branch, str):
        return None
    if isinstance(row.get("branch"), str) and row["branch"] != branch:
        return None
    if db_archived is not None and not isinstance(db_archived, str):
        return None
    payload_archived = payload.get("archivedAt")
    if ("archivedAt" in payload and payload_archived is not None
            and not isinstance(payload_archived, str)):
        return None
    if "archivedAt" in payload and bool(db_archived) != bool(payload_archived):
        return None
    archived = bool(db_archived) or bool(payload_archived)
    if isinstance(row.get("archived"), bool) and row["archived"] != archived:
        return None
    worktree = payload.get("worktreePath")
    if worktree is not None and not isinstance(worktree, str):
        return None
    meta = dict(payload)
    meta["threadId"] = tid
    meta["branch"] = branch
    meta["archived"] = archived
    if worktree is not None:
        meta["worktreePath"] = worktree
    if isinstance(row.get("settled"), bool):
        # The list row's settled truth stays authoritative; only fill missing show fields.
        meta.pop("settled", None)
    else:
        meta["settled"] = bool(payload.get("settledAt") or payload.get("settledOverride"))
    return meta


def load_t3_thread_metadata(rows: List[Dict[str, Any]], db_path: str,
                            deadline: Optional[float] = None) -> Dict[str, Dict[str, Any]]:
    """Bulk-enrich missing list metadata from T3's read-only projection SQLite.

    Returns only rows proven to be the same state as the `thread list` snapshot
    (exact threadId, project, title and updatedAt). Any missing DB, schema drift,
    lock, timeout, malformed payload or per-row mismatch simply omits those rows
    so the caller keeps the existing bounded `t3 thread show` fallback path.
    """
    if not db_path or not rows:
        return {}
    if deadline is not None and time.monotonic() >= deadline:
        return {}
    try:
        if not os.path.isfile(db_path):
            return {}
    except OSError:
        return {}
    by_tid: Dict[str, Dict[str, Any]] = {}
    for row in rows:
        tid = row.get("threadId")
        if isinstance(tid, str) and tid:
            by_tid[tid] = row
    if not by_tid:
        return {}
    timeout = PROJECTION_DB_BUSY_TIMEOUT_S
    if deadline is not None:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return {}
        timeout = min(timeout, max(0.05, remaining))
    con = None
    try:
        uri = "file:%s?mode=ro" % quote(os.path.abspath(db_path))
        con = sqlite3.connect(uri, uri=True, timeout=timeout)
        con.execute("PRAGMA query_only = ON")
        if deadline is not None:
            con.set_progress_handler(
                lambda: 1 if time.monotonic() >= deadline else 0, 2000)
        out: Dict[str, Dict[str, Any]] = {}
        tids = sorted(by_tid)
        # One read transaction so every chunk observes the same committed snapshot.
        con.execute("BEGIN")
        for start in range(0, len(tids), 400):
            chunk = tids[start:start + 400]
            sql = ("SELECT thread_id, project_id, title, updated_at, archived_at, payload_json "
                   "FROM orchestration_v2_projection_threads WHERE thread_id IN (%s)"
                   % ",".join("?" * len(chunk)))
            for db_tid, db_project, db_title, db_updated, db_archived, payload_raw in con.execute(sql, chunk):
                row = by_tid.get(db_tid)
                if row is None:
                    continue
                meta = _validated_projection_metadata(
                    row, db_tid, db_project, db_title, db_updated, db_archived, payload_raw)
                if meta is not None:
                    out[db_tid] = meta
        con.rollback()
        return out
    except Exception:  # noqa: BLE001 — enrichment is best-effort; show fallback stays fail-closed
        return {}
    finally:
        if con is not None:
            try:
                con.close()
            except Exception:  # noqa: BLE001
                pass


def _is_fence_refusal(result: str) -> bool:
    r = (result or "").lower()
    return ("fence mismatch" in r or "no longer ours" in r
            or "held by a newer generation" in r)


def _is_held_refusal(result: str) -> bool:
    r = (result or "").lower()
    return "lost the reclaim race" in r or bool(re.search(r"\bheld by\b", r))


def resolve_claims_sh(explicit: str, repo: str) -> str:
    if explicit:
        return os.path.abspath(explicit) if os.path.isfile(explicit) else ""
    cands = [
        os.environ.get("T3_CLAIM_CLAIMS_SH", ""),
        os.environ.get("CLAIMS_SH", ""),
        os.path.join(repo, "scripts", "orchestrator-harness", "claims.sh"),
        os.path.join(HERE, "..", "..", "scripts", "orchestrator-harness", "claims.sh"),
        os.path.join(os.getcwd(), "scripts", "orchestrator-harness", "claims.sh"),
    ]
    for cand in cands:
        if cand and os.path.isfile(cand):
            return os.path.abspath(cand)
    return ""


def _claim_cli(claims_sh: str, verb: str, repo: str, key: str, owner_id: str,
               commit: str = "", ttl: Optional[int] = None,
               owner_host: Optional[str] = None) -> Tuple[Optional[Dict[str, str]], str]:
    verb_arg = {"acquire": "__mcp-claim-acquire", "adopt": "__mcp-claim-adopt",
                "renew": "__mcp-claim-renew", "release": "__mcp-claim-release"}[verb]
    argv = ["bash", claims_sh, verb_arg, repo, key]
    if verb == "acquire":
        argv += [owner_id, "" if ttl is None else str(ttl)]
    elif verb == "adopt":
        argv += [owner_id]
    elif verb == "renew":
        argv += [commit, owner_id, "" if ttl is None else str(ttl)]
    else:
        argv += [commit, owner_id]
    env = dict(os.environ)
    if owner_host:
        env["CLAIM_OWNER_HOST"] = owner_host
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True, timeout=120, env=env, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, "claims.sh %s failed: %s" % (verb, exc)
    if proc.returncode != 0:
        return None, "claims.sh %s rc=%d: %s" % (
            verb, proc.returncode, (proc.stderr or proc.stdout or "").strip()[:300])
    fields = _parse_kv(proc.stdout or "")
    if fields is None or not fields.get("rc"):
        return None, "claims.sh %s returned malformed key=value output" % verb
    return fields, ""


def _owner_host(owner: Any) -> str:
    if not isinstance(owner, str) or ":t3:" not in owner:
        return ""
    return owner.split(":t3:", 1)[0]


def load_state(path: str) -> Tuple[Optional[Dict[str, Any]], str]:
    if not os.path.exists(path):
        return {"version": 1, "claims": {}}, ""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh, object_pairs_hook=_unique_fields, parse_constant=_invalid_constant)
    except (OSError, ValueError) as exc:
        return None, "state %s unreadable: %s" % (path, exc)
    if not isinstance(data, dict) or data.get("version") != 1 or not isinstance(data.get("claims"), dict):
        return None, "state %s has an unrecognised shape" % path
    for tid, kvs in data["claims"].items():
        if not isinstance(tid, str) or not _OWNER_ID_RE.match(tid):
            return None, "state %s has an invalid thread id entry" % path
        if not isinstance(kvs, dict):
            return None, "state %s has a non-object claims entry for %s" % (path, tid)
        for key, rec in kvs.items():
            if not isinstance(key, str) or not _KEY_RE.match(key):
                return None, "state %s has an invalid claim key entry" % path
            if not isinstance(rec, dict):
                return None, "state %s has a non-object claim record for %s %s" % (path, tid, key)
            for fld in ("repo", "ref", "owner", "commit"):
                if not isinstance(rec.get(fld), str) or not rec.get(fld):
                    return None, "state %s has an invalid %s for %s %s" % (path, fld, tid, key)
            owner = _T3_OWNER_RE.match(rec["owner"])
            if not owner or owner["id"] != tid:
                return None, "state %s has an invalid owner for %s %s" % (path, tid, key)
            if not re.match(r"^[0-9a-f]{40}\Z", rec["commit"]):
                return None, "state %s has an invalid commit for %s %s" % (path, tid, key)
            if "project" in rec and (not isinstance(rec["project"], str) or not rec["project"]):
                return None, "state %s has an invalid project for %s %s" % (path, tid, key)
            lt = rec.get("lease_until")
            if lt is not None and (isinstance(lt, bool) or not isinstance(lt, int)):
                return None, "state %s has an invalid lease_until for %s %s" % (path, tid, key)
    return data, ""


_LOCK_BUSY = "__LOCK_BUSY__"


@contextlib.contextmanager
def _state_lock(path: str) -> Iterator[Optional[str]]:
    """Non-blocking single-flight lock beside the state (a concurrent tick skips)."""
    lock_path = path + ".lock"
    parent = os.path.dirname(os.path.abspath(path))
    lock_fh = None
    lerr = None
    try:
        os.makedirs(parent, exist_ok=True)
        lock_fh = open(lock_path, "a+")
        os.chmod(lock_path, 0o600)
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock_fh.close()
            lock_fh = None
            lerr = _LOCK_BUSY
    except OSError as exc:
        lerr = "cannot lock state %s: %s" % (lock_path, exc)
    try:
        yield lerr
    finally:
        if lock_fh is not None:
            try:
                fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            lock_fh.close()


def save_state(path: str, state: Dict[str, Any]) -> str:
    parent = os.path.dirname(os.path.abspath(path))
    try:
        os.makedirs(parent, exist_ok=True)
        tmp = None
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=parent,
                                         prefix=".t3-claims.", delete=False) as tf:
            tmp = tf.name
            json.dump(state, tf, sort_keys=True, indent=2)
            tf.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError as exc:
        return "cannot write state %s: %s" % (path, exc)
    return ""


def _claim_record(fields: Dict[str, str], repo: str, project: str) -> Dict[str, Any]:
    until = fields.get("until", "")
    return {
        "repo": repo,
        "project": project,
        "ref": fields.get("ref", ""),
        "owner": fields.get("owner", ""),
        "commit": fields.get("commit", ""),
        "lease_until": int(until) if until.isdigit() else None,
    }


def _state_path(args: argparse.Namespace) -> str:
    return args.state or os.environ.get("T3_CLAIM_STATE") or os.path.join(
        os.environ.get("O") or os.path.join(os.environ.get("HOME") or os.path.expanduser("~"),
                                            "orchestrator"),
        "state", "t3-claims.json")


def sync(args: argparse.Namespace) -> Tuple[int, Dict[str, Any]]:
    state_path = _state_path(args)
    with _state_lock(state_path) as lerr:
        if lerr == _LOCK_BUSY:
            return 0, {
                "measured_at": _now(), "repo": args.repo or "", "state": state_path,
                "readable": False, "threads_seen": 0, "active_threads": 0,
                "acquired": [], "adopted": [], "renewed": [], "released": [],
                "skipped": [{"reason": "sync-in-progress"}], "errors": [], "busy": True,
            }
        if lerr:
            return 2, {
                "measured_at": _now(), "repo": args.repo or "", "state": state_path,
                "readable": False, "threads_seen": 0, "active_threads": 0,
                "acquired": [], "adopted": [], "renewed": [], "released": [],
                "skipped": [], "errors": [lerr],
            }
        return _sync_locked(args, state_path)


def _sync_locked(args: argparse.Namespace, state_path: str) -> Tuple[int, Dict[str, Any]]:
    t0 = _now()
    repo = os.path.abspath(args.repo or os.environ.get("CLAIM_REPO")
                           or os.environ.get("REPO") or os.getcwd())
    ttl = _parse_positive_int(args.ttl if args.ttl is not None
                              else os.environ.get("CLAIM_T3_TTL") or DEFAULT_TTL)
    if ttl is None:
        ttl = DEFAULT_TTL
    ttl = min(ttl, MAX_T3_TTL)
    claims_sh = resolve_claims_sh(args.claims_sh or "", repo)
    out: Dict[str, Any] = {
        "measured_at": t0, "repo": repo, "state": state_path, "readable": False,
        "threads_seen": 0, "active_threads": 0, "acquired": [], "adopted": [],
        "renewed": [], "released": [], "skipped": [], "errors": [],
    }
    if not claims_sh:
        out["errors"].append("claims.sh not found — refusing to run")
        return 2, out
    state, err = load_state(state_path)
    if state is None:
        out["errors"].append(err)
        return 2, out
    sync_budget = _env_float("T3_CLAIM_SYNC_BUDGET_S", SYNC_BUDGET_S)
    list_timeout = _env_float("T3_CLAIM_LIST_TIMEOUT_S", LIST_TIMEOUT_S)
    list_attempts = _env_int("T3_CLAIM_LIST_ATTEMPTS", LIST_ATTEMPTS)
    show_timeout = _env_float("T3_CLAIM_SHOW_TIMEOUT_S", SHOW_TIMEOUT_S)
    show_workers = _env_int("T3_CLAIM_SHOW_WORKERS", SHOW_WORKERS)
    pr_lookup_timeout = _env_float("T3_CLAIM_PR_LOOKUP_TIMEOUT_S", PR_LOOKUP_TIMEOUT_S)
    state_db = resolve_t3_state_db()
    sync_deadline = time.monotonic() + sync_budget
    rows, err = read_t3_list(args.t3_bin, repo, timeout=list_timeout,
                             attempts=list_attempts, deadline=sync_deadline)
    if rows is None:
        out["errors"].append(err)
        return 2, out
    out["readable"] = True
    out["threads_seen"] = len(rows)

    claims: Dict[str, Dict[str, Dict[str, Any]]] = state["claims"]
    seen = set()
    had_error = False

    def _needs_show(row: Dict[str, Any]) -> bool:
        settled = row.get("settled")
        archived = row.get("archived")
        return (not isinstance(row.get("branch"), str)
                or (settled is not True and archived is not True
                    and not isinstance(row.get("archived"), bool)))

    show_results: Dict[str, Tuple[Optional[Dict[str, Any]], str]] = {}
    pending_shows = [(idx, row["threadId"]) for idx, row in enumerate(rows)
                     if _needs_show(row)]
    # Live-looking rows first: if the metadata budget runs out, active threads get
    # accurate metadata while inactive rows fall back to the existing show_failed path.
    pending_shows.sort(key=lambda item: (
        0 if not (rows[item[0]].get("settled") is True
                  or rows[item[0]].get("archived") is True) else 1, item[0]))
    if pending_shows:
        # Bulk-enrich from T3's local projection DB first; each row is accepted only when
        # its exact projected state matches the list snapshot. Unmatched rows fall through
        # to the bounded concurrent `t3 thread show` path below.
        enriched = load_t3_thread_metadata(
            [rows[idx] for idx, _tid in pending_shows], state_db, deadline=sync_deadline)
        for tid, meta in enriched.items():
            show_results[tid] = (meta, "")
        if enriched:
            pending_shows = [(idx, tid) for idx, tid in pending_shows if tid not in enriched]
    if pending_shows:
        def fetch_show(tid: str) -> Tuple[str, Optional[Dict[str, Any]], str]:
            try:
                remaining = sync_deadline - time.monotonic()
                if remaining <= 0:
                    return tid, None, "t3 thread show %s skipped: metadata budget exhausted" % tid
                show, serr = read_t3_show(args.t3_bin, tid, repo,
                                          timeout=min(show_timeout, remaining))
                return tid, show, serr
            except Exception as exc:  # noqa: BLE001
                return tid, None, "t3 thread show %s failed: %s" % (tid, exc)

        workers = max(1, min(show_workers, len(pending_shows)))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for tid, show, serr in pool.map(fetch_show, [t for _i, t in pending_shows]):
                show_results[tid] = (show, serr)

    def release_one(tid: str, key: str, rec: Dict[str, Any]) -> bool:
        nonlocal had_error
        stored_repo = rec.get("repo") or repo
        owner = rec.get("owner") or ""
        owner_host = _owner_host(owner)
        commit = rec.get("commit", "")
        for attempt in (0, 1):
            fields, err = _claim_cli(claims_sh, "release", stored_repo, key, tid,
                                     commit=commit, owner_host=owner_host or None)
            if fields is None:
                out["errors"].append("%s %s: %s" % (tid, key, err))
                had_error = True
                return False
            rc = fields.get("rc", "")
            result = fields.get("result", "")
            if rc == "0":
                out["released"].append({"thread_id": tid, "key": key,
                                        "ref": fields.get("ref", rec.get("ref", "")),
                                        "owner": fields.get("owner", owner)})
                return True
            if rc == "2" and " is absent" in result.lower():
                return True
            if rc == "1" and _is_fence_refusal(result):
                if attempt == 1:
                    # The ref moved again after adopting the newer generation; keep the
                    # updated record so the next tick retries instead of dropping ownership.
                    out["skipped"].append({"thread_id": tid, "key": key,
                                           "reason": "release-fenced-retry", "result": result})
                    had_error = True
                    return False
                # A same-owner newer generation (the interactive agent called claim.renew,
                # or a prior tick crashed after renew before saving state) looks like a
                # commit fence mismatch. Re-check the holder: adopt it and retry fenced
                # release; only drop state when it is a different owner / absent.
                afields, aerr = _claim_cli(claims_sh, "adopt", stored_repo, key, tid,
                                          owner_host=owner_host or None)
                if afields is not None and afields.get("rc") == "0":
                    commit = afields.get("commit", "") or commit
                    owner = afields.get("owner", owner) or owner
                    owner_host = _owner_host(owner)
                    until = afields.get("until", "")
                    rec["commit"] = commit
                    rec["owner"] = owner
                    rec["lease_until"] = int(until) if until.isdigit() else rec.get("lease_until")
                    continue
                if afields is not None and afields.get("rc") == "1":
                    out["skipped"].append({"thread_id": tid, "key": key,
                                           "reason": "release-fenced", "result": result})
                    return True
                out["errors"].append("%s %s: release fence re-check failed: %s" % (
                    tid, key, aerr or (afields or {}).get("result", "")))
                had_error = True
                return False
            out["errors"].append("%s %s: release rc=%s %s" % (tid, key, rc, result))
            had_error = True
            return False
        return False

    def acquire_one(tid: str, key: str, target_repo: str) -> None:
        nonlocal had_error
        fields, err = _claim_cli(claims_sh, "acquire", target_repo, key, tid, ttl=ttl)
        if fields is None:
            out["errors"].append("%s %s: %s" % (tid, key, err))
            had_error = True
            return
        rc = fields.get("rc", "")
        result = fields.get("result", "")
        if rc == "0":
            rec = _claim_record(fields, target_repo, repo)
            claims.setdefault(tid, {})[key] = rec
            bucket = out["adopted"] if result.lower().startswith("adopted ") else out["acquired"]
            bucket.append({"thread_id": tid, "key": key, "repo": target_repo,
                           "owner": rec["owner"], "commit": rec["commit"],
                           "ref": rec["ref"], "lease_until": rec["lease_until"]})
        elif rc == "1" and _is_held_refusal(result):
            # If the holder is this exact T3 thread (`<host>:t3:<tid>`), the thread
            # minted it immediately via claim.acquire; adopt that live commit into
            # state so this helper renews and fenced-releases it instead of treating
            # it as a peer. Keep the holder's own host name for later fenced ops.
            hm = re.search(r"\bheld by (\S+)", result or "")
            holder = hm.group(1) if hm else ""
            match = _T3_OWNER_RE.match(holder)
            if match and match["id"] == tid:
                holder_host = match["host"]
                afields, aerr = _claim_cli(claims_sh, "adopt", target_repo, key, tid,
                                           owner_host=holder_host or None)
                if afields is not None and afields.get("rc") == "0":
                    rec = _claim_record(afields, target_repo, repo)
                    claims.setdefault(tid, {})[key] = rec
                    out["adopted"].append({"thread_id": tid, "key": key,
                                           "repo": target_repo, "owner": rec["owner"],
                                           "commit": rec["commit"], "ref": rec["ref"],
                                           "lease_until": rec["lease_until"]})
                    return
                if afields is None or afields.get("rc") not in ("0", "1"):
                    out["errors"].append("%s %s: adopt failed: %s" % (
                        tid, key, aerr or (afields or {}).get("result", "")))
                    had_error = True
                    return
            out["skipped"].append({"thread_id": tid, "key": key, "reason": "held",
                                   "result": result})
        else:
            out["errors"].append("%s %s: acquire rc=%s %s" % (tid, key, rc, result))
            had_error = True

    def renew_one(tid: str, key: str, rec: Dict[str, Any]) -> None:
        nonlocal had_error
        stored_repo = rec.get("repo") or repo
        owner = rec.get("owner") or ""
        owner_host = _owner_host(owner)
        fields, err = _claim_cli(claims_sh, "renew", stored_repo, key, tid,
                                 commit=rec.get("commit", ""), ttl=ttl, owner_host=owner_host)
        if fields is None:
            out["errors"].append("%s %s: %s" % (tid, key, err))
            had_error = True
            return
        rc = fields.get("rc", "")
        result = fields.get("result", "")
        if rc == "2" and " is absent" in result.lower():
            # The tracked ref vanished (agent released it, a crash between release and
            # state save, or an external prune): drop the stale token and re-acquire.
            claims.get(tid, {}).pop(key, None)
            out["skipped"].append({"thread_id": tid, "key": key, "reason": "renew-absent",
                                   "result": result})
            acquire_one(tid, key, stored_repo)
            return
        if rc == "0":
            rec2 = _claim_record(fields, stored_repo, rec.get("project") or repo)
            rec2["owner"] = rec2.get("owner") or owner
            claims.setdefault(tid, {})[key] = rec2
            out["renewed"].append({"thread_id": tid, "key": key, "repo": stored_repo,
                                   "owner": rec2["owner"], "commit": rec2["commit"],
                                   "ref": rec2["ref"], "lease_until": rec2["lease_until"]})
            return
        if rc == "1" and _is_fence_refusal(result):
            # Fenced off by a newer generation: drop the stale record and (when the
            # thread still wants the key) try a fresh CAS acquire, which will refuse
            # cleanly if another box legitimately owns it now.
            claims.get(tid, {}).pop(key, None)
            out["skipped"].append({"thread_id": tid, "key": key, "reason": "renew-fenced",
                                   "result": result})
            acquire_one(tid, key, stored_repo)
            return
        out["errors"].append("%s %s: renew rc=%s %s" % (tid, key, rc, result))
        had_error = True

    origin_slug = _repo_origin_slug(repo)
    for row in rows:
        tid = row["threadId"]
        seen.add(tid)

        merged: Dict[str, Any] = dict(row)
        settled = merged.get("settled")
        archived = merged.get("archived")
        # T3 0.1.16's `thread list` omits `branch` and `archived` for every row,
        # including settled/archived ones; fetch `show` whenever key extraction
        # needs branch or an active-looking row needs archiving state. A show
        # failure on a known-active row still renews stored claims (no drops/new
        # keys); on a known-inactive row it still releases stored claims.
        needs_show = _needs_show(row)
        show_failed = False
        if needs_show:
            show, err = show_results.get(
                tid, (None, "t3 thread show %s skipped: metadata budget exhausted" % tid))
            if show is None:
                out["errors"].append(err)
                had_error = True
                show_failed = True
            else:
                for k, v in show.items():
                    if k in ("branch", "worktreePath", "archived", "settled"):
                        merged[k] = v
                    elif v is not None and merged.get(k) in (None, "", [], {}):
                        merged[k] = v
                settled = merged.get("settled")
                archived = merged.get("archived")
        active = (settled is not True) and (archived is not True)
        if active:
            out["active_threads"] += 1

        stored = claims.get(tid)
        if not isinstance(stored, dict):
            stored = {}
        claims[tid] = stored

        # Claims are always anchored to the invocation's target checkout, never to
        # `worktreePath`: a linked worktree is disposable, and a stored claim repo
        # pointing at a removed worktree makes every later renew/release unreadable.
        target_repo = repo
        if show_failed:
            # Do not drop or mint keys from partial metadata; still maintain the
            # already-stored claims based on the list row's active/inactive state.
            for key in list(stored.keys()):
                rec = stored.get(key)
                if not isinstance(rec, dict):
                    continue
                if active:
                    if (rec.get("repo") or repo) == target_repo and _lease_needs_renew(rec, ttl, _now()):
                        renew_one(tid, key, rec)
                else:
                    if release_one(tid, key, rec):
                        stored.pop(key, None)
            if stored:
                claims[tid] = stored
            else:
                claims.pop(tid, None)
            continue

        all_keys, unknown_prs = augment_pr_head_keys(
            extract_keys(merged, origin_slug), repo,
            timeout=pr_lookup_timeout, deadline=sync_deadline)
        if active and unknown_prs:
            # A failed PR-head lookup is not evidence the per-head key vanished:
            # retain stored per-head claims for that PR until it resolves again.
            extras = []
            for k in list(stored.keys()):
                m = re.match(r"^([0-9]{1,12})-[0-9a-fA-F]{12}\Z", k)
                if m and int(m.group(1)) in unknown_prs and k not in all_keys:
                    extras.append(k)
            if extras:
                all_keys = sorted(set(all_keys) | set(extras))
        desired = all_keys if active else []

        # Release claims that are no longer desired or belong to a different repo.
        for key in list(stored.keys()):
            rec = stored.get(key)
            if not isinstance(rec, dict):
                stored.pop(key, None)
                continue
            if key in desired and (rec.get("repo") or repo) == target_repo:
                continue
            if release_one(tid, key, rec):
                stored.pop(key, None)

        if active:
            for key in desired:
                rec = stored.get(key)
                if isinstance(rec, dict) and (rec.get("repo") or repo) == target_repo:
                    if _lease_needs_renew(rec, ttl, _now()):
                        renew_one(tid, key, rec)
                elif isinstance(rec, dict):
                    # The old-repo release above did not succeed; keep its commit
                    # token instead of overwriting it with a second-repo claim.
                    out["skipped"].append({"thread_id": tid, "key": key,
                                           "reason": "old-repo-release-pending"})
                else:
                    acquire_one(tid, key, target_repo)
        else:
            # A settled/archived thread may already hold an immediate MCP claim that
            # this helper never saw in state (settled before the first tick, or state
            # lost). Try to adopt that same-owner claim and release it fenced.
            for key in all_keys:
                if key in stored:
                    continue
                afields, aerr = _claim_cli(claims_sh, "adopt", repo, key, tid)
                if afields is not None and afields.get("rc") == "0":
                    rec = _claim_record(afields, repo, repo)
                    if not release_one(tid, key, rec):
                        stored[key] = rec
                elif afields is None or afields.get("rc") not in ("0", "1"):
                    out["errors"].append("%s %s: inactive adopt failed: %s" % (
                        tid, key, aerr or (afields or {}).get("result", "")))
                    had_error = True

        if stored:
            claims[tid] = stored
        else:
            claims.pop(tid, None)

    # Threads that disappeared from THIS project's thread list are released
    # fenced. A shared host state file can hold records for another project (the
    # documented multi-repo host runs one tick per repo): never release those.
    for tid in list(claims.keys()):
        if tid in seen:
            continue
        stored = claims.get(tid)
        if not isinstance(stored, dict):
            claims.pop(tid, None)
            continue
        for key in list(stored.keys()):
            rec = stored.get(key)
            if not isinstance(rec, dict):
                continue
            rec_project = rec.get("project") or rec.get("repo") or repo
            if os.path.abspath(str(rec_project)) != repo:
                continue
            if release_one(tid, key, rec):
                stored.pop(key, None)
        if stored:
            claims[tid] = stored
        else:
            claims.pop(tid, None)

    out["state_claims"] = sum(len(v) for v in claims.values() if isinstance(v, dict))
    serr = save_state(state_path, {"version": 1, "claims": claims})
    if serr:
        out["errors"].append(serr)
        had_error = True
    return (1 if had_error else 0), out


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        prog="t3_claim_sync.py",
        description="Publisher of refs/claims/* for local T3 threads (#4995).",
    )
    ap.add_argument("--repo", default=None,
                    help="git checkout whose origin holds refs/claims/* (default: $CLAIM_REPO/$REPO/cwd)")
    ap.add_argument("--state", default=None,
                    help="state JSON path (default: $T3_CLAIM_STATE or $O/state/t3-claims.json)")
    ap.add_argument("--ttl", type=int, default=None,
                    help="lease seconds (default: $CLAIM_T3_TTL or %d; clamped by claims.sh ceilings)" % DEFAULT_TTL)
    ap.add_argument("--t3-bin", default=os.environ.get("T3_BIN") or "t3",
                    help="path to the t3 CLI (default: $T3_BIN or t3)")
    ap.add_argument("--claims-sh", default="",
                    help="path to claims.sh (default: resolve from repo / §env)")
    ap.add_argument("--json", action="store_true", help="print the full result as JSON")
    args = ap.parse_args(argv)
    rc, payload = sync(args)
    if args.json:
        print(json.dumps(payload, sort_keys=True, indent=2))
    else:
        print("t3_claim_sync: repo=%s threads=%d active=%d acquired=%d adopted=%d renewed=%d released=%d skipped=%d errors=%d"
              % (payload["repo"], payload["threads_seen"], payload["active_threads"],
                 len(payload["acquired"]), len(payload.get("adopted", [])),
                 len(payload["renewed"]), len(payload["released"]),
                 len(payload["skipped"]), len(payload["errors"])))
        for e in payload["errors"]:
            print("  ERROR: %s" % e, file=sys.stderr)
    return rc


if __name__ == "__main__":
    sys.exit(main())
