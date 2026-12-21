#!/usr/bin/env python3
"""lane_registry.py — the lane STATE primitive: did this lane finish?

    lane_registry.py start | beat | done | fail | list | show

WHY THIS EXISTS (agent-infra#3382, owner steer 2026-11-04)
---------------------------------------------------------
The fleet ran 26 lanes and the orchestrator **could not tell whether any single one had finished**.
Every verdict was an inference over a proxy, and each proxy produced a WRONG answer:

    artifact byte count                     -> "parked, superseded"   (the lane was mid-turn)
    `cmux vm exec` timing out               -> "control plane failed" (the box was saturated)
    an empty `git diff` from a fetch that
      silently never ran                    -> "48 PRs already absorbed"  (0 were)
    a truncated list page                   -> "P0 collapsed 13 -> 3"     (it was 13)
    a merge count keyed on OPEN labels      -> "0 P0 landed"              (invisible by construction)

So the FIRST tool is not a convenience wrapper; it is the state primitive. An orchestration MCP whose
tools cannot answer "did it finish" is a typed façade over blindness.

THE CONTRACT — FOUR STATES, NO FIFTH
------------------------------------
    RUNNING   a record exists, and its lease is open
    DONE      a TERMINAL record exists whose artifacts are named
    FAILED    a TERMINAL record exists whose reason is stated
    EXPIRED   no heartbeat past the stated budget, and no terminal record

`EXPIRED` is **DERIVED, NEVER WRITTEN**. That is the whole point: a state the writer could forget to
record is the proxy problem again, one layer down. Any reader can derive it from two numbers in the
record (`lease_until` and `budget_s`), so a box that dies mid-lane needs no actor to notice — the lease
simply runs out. `start`/`beat`/`done`/`fail` REFUSE `expired` as an argument (exit 2), which is what
makes "derived" structural rather than a convention.

⚠️ `NOT-FOUND` IS A LOOKUP OUTCOME, NOT A STATE. A lane id with no record is `NOT-FOUND` (exit 4);
an unreadable registry is `UNMEASURED(<cmd> + <error>)` (exit 3). Neither may ever be reported as one
of the four states — "unknown ≠ zero" is #3382's invariant 1, and collapsing "I could not read" into
"nothing is running" is exactly the FALSE-CLEAN class the fleet keeps paying for.

WHY GIT REFS, AND WHY NOT A FILE (or a database, or the server's memory)
-----------------------------------------------------------------------
`refs/lanes/<lane-id>`, one small JSON per lane, force-updated by its own writer. Four reasons, each of
which rules out the obvious alternative:

* **It survives a dead box.** The lane runs on a cloud cell; the reader runs on the hub. A file on the
  cell is unreadable exactly when the cell is the thing that died — and `cmux vm exec` timing out is one
  of the five proxies above. A ref is readable from the repo by anything with a clone.
* **No exec channel.** Reading a cell's file needs `cmux vm exec`; reading a ref needs `git ls-remote`.
  The transport is the one this fleet already trusts for `refs/claims/*` (`claims.sh`: "the boxes already
  share exactly one durable store: the repository").
* **It cannot fire CI.** `refs/lanes/*` is outside the branch namespace and matches no `on: push:`
  trigger — verified empirically for `refs/claims/*` on 2026-10-14 in both repos (claims.sh §"WHY
  `refs/claims/*` AND NOT `refs/heads/claim/*`"), and this namespace has the same shape.
* **Persistence is not the server's job.** The MCP server is a reader; a state store that lived in its
  process would die with the process — the failure the long-running-MCP literature names as the reason
  to "persist job state outside the server process" (§8 references in `docs/ops/lane-registry.md`).

⛔ AND WHY NOT THE THING THAT ALREADY EXISTS: `refs/claims/<pr>-<sha12>` answers **"who holds this
head?"**, and #1777 states precisely why it cannot answer **"is this lane finished?"** — it is
HEAD-keyed (a lane that lands a second commit mints a second key), it is DELETED ON RELEASE and PRUNED
ON EXPIRY (`claims.sh`), it is RELEASED MID-LANE between `fix-one.sh` and `merge-one.sh` by design, and
it is ABSENT when `HEAD` is unresolvable. A durable, lane-keyed, never-deleted record is a different
object, and #1777's plan says so in as many words ("it does **not** supply the durable 'lane registry'").
This module is that registry. It does not read or write `refs/claims/*`, and it emits no liveness
verdict — `tools/fleet/liveness.py` remains the ONE verdict function over reader-side evidence
(#1178/#3382 §1.2). A registry record is HOLDER-AUTHORED EVIDENCE, which is the axis liveness.py has no
access to at all.

THE EXIT-CODE + LEASE MODEL IS NOT INVENTED HERE
------------------------------------------------
It is how CI systems already represent completion, and the comparables are unanimous on both halves:

* **A terminal condition is an explicit record, not an inference.** Kubernetes `Job` carries
  `.status.conditions` with `Complete=True` / `Failed=True`, and a Job is finished when *either*
  terminal condition is present; `completionTime` is set on success only. `kubernetes/kubernetes#117303`
  records why the intermediate counters (`.status.succeeded`) must NOT be read as definitive completion.
  → `done`/`fail` write a terminal condition; `RUNNING` is never terminal.
* **Liveness is a lease that is RENEWED, and expiry is the absence of renewal.** kubelet renews a Lease
  every ~10 s and the node goes unreachable at ~40 s; the docs are explicit that this "makes lease
  renewal/expiry an explicit liveness signal rather than a filesystem timestamp". A file's mtime is not
  an act — anything that touches the file resets it, and nothing that dies can stop touching it.
  → `budget_s` + `heartbeat_at` is the lease; `EXPIRED` is what its expiry means.
* **Return a handle, poll a status tool, enumerate the terminal states explicitly.** The long-running-MCP
  guidance converges on `running | completed | failed | not_found` with `not_found` as a lookup outcome
  rather than a state — which is exactly the four-state-plus-abstention split above.

REUSING, NOT RE-DERIVING
------------------------
#1759 (one source, one version stamp) → one writer contract (`run_agent` + `reconcile`), one store
(the ref), one schema.
#1761 (one owner per controller) → `lane_id` embeds host + start instant, so two boxes can never mint
the same id; explicit `--force-with-lease` CAS + dominance lattice guarantees `reconcile` and retries
can never clobber a peer's or terminal record.
#943 (a stalled turn is indistinguishable from progress) → this module never claims a lane is *working*;
it reports only whether a RECORD exists and whether its lease is open. Quiet is not a verdict here either.
#3016 (deployed drift) → every read names its `source`, and `--json` carries `readable` + `detail`, so a
stale or absent registry is DETECTABLE instead of silent.
#3382 Phase 1 (`docs/ops/orchestrator-mcp-inventory.md`) → this is the state primitive tools 1–3 rest on;
it is a WRAPPER-shaped addition in the sense that it wraps `git` and nothing else, and it is recorded in
that inventory's follow-up rather than duplicating any of its 14 rows.

EXIT CODES
----------
    0  OK — the verb did what it says
    2  USAGE — bad or contradictory arguments (including `--state expired`, which cannot be written)
    3  UNMEASURED — the registry could not be read. NOT an empty registry.
    4  NOT-FOUND — this lane id has no record. NOT a state.
    5  REFUSED — a contract violation: `done` with no artifact, `fail` with no reason, a second
                  terminal transition, or a write against an unparsable existing record
    6  LOCAL-ONLY — the record was written locally and the ref push failed. The lane is recorded on
                  THIS box and is invisible to peers; the caller must not read this as success.
    7  PERSIST-FAILED — BOTH the local witness write AND the ref push failed. Nothing was persisted.

PORTABILITY (mac / Linux cell / CELL_HOME cell)
-----------------------------------------------
stdlib only, `python3` only, no `timeout(1)`, no `bc`, no `/proc`. `git` is the sole external binary and
every call is bounded by `--timeout` (default 20 s). Paths resolve through `CELL_HOME` then `HOME`.
"""

from __future__ import annotations

import argparse
import contextlib
import errno
import hashlib
import json
import math
import os
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

try:                                                     # POSIX (mac / Linux cells)
    import fcntl as _fcntl
except ImportError:                                      # pragma: no cover - non-POSIX
    _fcntl = None

SCHEMA = 1
NS = "refs/lanes"
REF_GLOB = NS + "/*"
PAYLOAD_PATH = "lane.json"

STATES = ("RUNNING", "DONE", "FAILED", "EXPIRED")
TERMINAL = ("DONE", "FAILED")
WRITABLE = ("RUNNING", "DONE", "FAILED")   # `EXPIRED` is DERIVED — see the module docstring

# ⛔ THE LANE ID IS BOTH A FILENAME AND A REF COMPONENT, so it is screened by ONE pattern in three
# places: minting (`new_lane_id`), reading (`_record_problem`) and writing (`_write_local`). It must
# start with an alnum (a leading `.` hides the file and is not a legal ref component), contain no `/`,
# `..`, `~`, `^`, `:`, `?`, `*`, `[`, `\\`, space or NUL, and stay short enough for a path component.
# ⛔ AND IT MUST BE A LEGAL REF COMPONENT, NOT JUST A LEGAL FILENAME. The old pattern accepted `a..b`,
# `a.` and `a.lock` — all of which GIT REFUSES in a ref name (`invalid refspec`, rc 6, measured). The id
# was validated, the local witness written, the handle PRINTED, and only then did the push fail, so the
# lane reads `LOCAL-ONLY`/`EXPIRED` to every peer forever while `start`'s own warning says peers
# "cannot see this lane until it is" pushed. `?`-free by construction: git's rules for a ref component
# are `..`, a trailing `.`, `.lock` and the control characters, and this pattern is the one place they
# belong. See T17b for the shapes.
# ⛔ `\Z`, NOT `$`. Python's `$` also matches IMMEDIATELY BEFORE A TRAILING NEWLINE, so `"good-1\n"`
# passed `.match()` while `git check-ref-format` refused the ref — the same LOCAL-ONLY-forever handle
# this pattern exists to prevent, reachable with one byte. `\Z` is the absolute end of the string.
LANE_ID_RE = re.compile(r"^(?!.*\.\.)(?!.*\.lock\Z)[A-Za-z0-9](?:[A-Za-z0-9._-]{0,158}[A-Za-z0-9_-])?\Z")

DEFAULT_BUDGET_S = 36000     # == spawn-gate.sh's LANE_BACKSTOP_S (the lane's absolute backstop,
#                            #    agent-infra#4034: 5x the 7200 this carried when the seam was landed)
DEFAULT_BEAT_S = 60
DEFAULT_TIMEOUT_S = 20.0
MAX_BUDGET_S = 86_400        # a budget above a day is a typo, not a plan; clamp LOUDLY
CACHE_MARKER = "lane-registry-cache"
GC_TIMEOUT_S = 5.0           # bounded best-effort gc after a fetch, never before the payload read
PACK_REFS_TIMEOUT_S = 10.0   # bounded best-effort pack-refs so for-each-ref stays O(1 file)
DELTA_FETCH_MAX_REFS = 200   # above this delta size, a single glob fetch is cheaper than N refspecs
LOOSE_REF_PACK_THRESHOLD = 50
PRUNE_DEFAULT_HOURS = 168.0  # 7 days default retention for terminal/expired refs
PRUNE_DEFAULT_BATCH = 200    # max ref deletions per git push batch
PRUNE_ALLOWED_STATES = ("DONE", "FAILED", "EXPIRED")
READ_NS = "refs/lane-read"   # the cache's private ref namespace; normalized back to lane ids

# Exit codes — named, because a caller reads the number and the number is the contract.
OK = 0
USAGE = 2
UNMEASURED = 3
NOT_FOUND = 4
REFUSED = 5
LOCAL_ONLY = 6
PERSIST_FAILED = 7


# ── paths ────────────────────────────────────────────────────────────────────────────────────────

def _home() -> str:
    """The box's durable state root: `CELL_HOME` wins over `HOME` (cells set only the former)."""
    return os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~")


def state_root() -> str:
    return os.environ.get("LANE_REGISTRY_STATE") or os.path.join(_home(), ".pi", "agent", "state")


def local_dir() -> str:
    """Per-box write-through copy. The REF is the shared authority; this is the box's own witness."""
    return os.environ.get("LANE_REGISTRY_LOCAL") or os.path.join(state_root(), "lanes")


def pending_dir() -> str:
    """Per-box pending-push queue — contains one marker per lane_id whose push returned LOCAL_ONLY (6)."""
    return os.environ.get("LANE_REGISTRY_PENDING") or os.path.join(state_root(), "lanes-pending")


def work_git() -> str:
    """A shared BARE repo used only to assemble objects. Never the caller's checkout.

    ⛔ NOT the caller's repo: writing lane objects into a checkout's object database pollutes a tree the
    lane is about to commit, and a lane's own `git status`-adjacent tooling would see it. A dedicated
    bare repo also means concurrent lanes writing objects at once are safe (loose object writes are
    atomic) with no lock of ours to get wrong.
    """
    return os.environ.get("LANE_REGISTRY_GIT") or os.path.join(state_root(), "lane-registry.git")


def cache_root() -> str:
    """Root for the per-remote READ cache. Env override or `<state_root>/lane-registry-cache`."""
    return os.environ.get("LANE_REGISTRY_CACHE") or os.path.join(state_root(), "lane-registry-cache")


def lane_registry_cache_git(url: str) -> str:
    """The persistent read-cache path for ONE remote (URL hash keyed, never shared across remotes)."""
    digest = hashlib.sha256(str(url).encode("utf-8")).hexdigest()[:16]
    return os.path.join(cache_root(), digest + ".git")


def short_host() -> str:
    try:
        return socket.gethostname().split(".")[0] or "unknown-host"
    except Exception:                                    # noqa: BLE001 - hostname is best-effort
        return "unknown-host"


# ── git plumbing ────────────────────────────────────────────────────────────────────────────────

_URL_CRED_RE = re.compile(r"([A-Za-z][A-Za-z0-9+.-]*://)[^/\s@]+@")


def _redact_text(text: str) -> str:
    """Strip embedded credentials (`scheme://user:pass@host`) from any log, error, or argv string."""
    return _URL_CRED_RE.sub(r"\1", text or "")


class GitError(RuntimeError):
    def __init__(self, argv: Sequence[str], rc: int, err: str):
        self.argv = [_redact_text(str(a)) for a in argv]
        self.rc = rc
        self.err = _redact_text((err or "").strip())
        super().__init__("git %s -> rc=%d%s" % (" ".join(self.argv), rc,
                                                "" if not self.err else ": " + self.err))


def _git_env() -> dict:
    """The ONE env every git call gets.

    ⛔ `GIT_AUTHOR_*` / `GIT_COMMITTER_*` ARE PART OF IT, and not as a formality: `commit-tree` REFUSES
    with `rc=128 Author identity unknown` on a box with no global git identity — which is every cell
    (measured on cell-4, 2026-11-04: `fatal: unable to auto-detect email address (got
    'cmux@cmux.(none)')`). They must be set for the piped plumbing calls too, not only for `_git`'s,
    or the write path works on the hub and fails on the box that actually runs the lanes.
    """
    env = dict(os.environ)
    env["GIT_TERMINAL_PROMPT"] = "0"        # a prompt is an unbounded wait
    env.setdefault("GIT_AUTHOR_NAME", "lane-registry")
    env.setdefault("GIT_AUTHOR_EMAIL", "lane-registry@localhost")
    env.setdefault("GIT_COMMITTER_NAME", env["GIT_AUTHOR_NAME"])
    env.setdefault("GIT_COMMITTER_EMAIL", env["GIT_AUTHOR_EMAIL"])
    return env


def _safe_cwd() -> str:
    """Return a valid cwd for subprocess calls even when the caller's cwd was deleted (#2833 Comment 4).

    Without this, `subprocess.run(["git", ...])` from a reaped worktree raises `FileNotFoundError`
    on POSIX, which `_git()` misreported as `127: git not found` and aborted terminal writes.
    """
    try:
        return os.getcwd()
    except OSError:
        try:
            d = tempfile.gettempdir()
            if os.path.isdir(d):
                return d
        except OSError:
            pass
        return "/"


def _safe_cwd_or_none() -> Optional[str]:
    try:
        return os.getcwd()
    except OSError:
        return None


def _run_piped(argv: Sequence[str], stdin_text: str, timeout: float) -> subprocess.CompletedProcess:
    """A git call that carries its payload on STDIN, with `_git`'s bounds and env."""
    return subprocess.run(["git"] + list(argv), input=stdin_text, capture_output=True, text=True,
                          timeout=timeout, env=_git_env(), cwd=_safe_cwd())


def _git(argv: Sequence[str], timeout: float = DEFAULT_TIMEOUT_S, *,
         check: bool = True) -> Tuple[int, str, str]:
    """Run git, bounded. Never uses the shell, never inherits a pager."""
    env = _git_env()
    argv = ["git"] + list(argv)
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=env,
                              stdin=subprocess.DEVNULL, cwd=_safe_cwd())
    except FileNotFoundError as exc:
        raise GitError(argv, 127, "git not found: %s" % exc)
    except subprocess.TimeoutExpired:
        raise GitError(argv, 124, "timed out after %.0fs" % timeout)
    if check and proc.returncode != 0:
        raise GitError(argv, proc.returncode, proc.stderr)
    return proc.returncode, proc.stdout, proc.stderr


def _ensure_work_git() -> Tuple[str, bool]:
    """The shared bare object store. Returns `(path, is_temp)`.

    Refuses to "initialise" a path that is somebody's WORKING TREE. When `work_git()` under
    `state_root()` is unwritable (read-only HOME, EACCES, ENOSPC on state mount), falls back to a
    per-call temp bare repo (`is_temp=True`) so the shared ref push can still land, and `_push()`
    cleans it up in `finally:`.
    """
    path = work_git()
    marker = os.path.join(path, "lane-registry-store")
    obj_dir = os.path.join(path, "objects")
    if os.path.exists(marker) and os.path.isdir(obj_dir) and os.access(obj_dir, os.W_OK):
        return path, False
    if os.path.exists(os.path.join(path, ".git")):
        raise GitError(["check", path], 1,
                       "%s is a WORKING TREE (it has .git/) — refusing to `git init --bare` inside it; "
                       "point LANE_REGISTRY_GIT at a dedicated bare path" % path)
    try:
        if os.path.exists(marker) and os.path.isdir(obj_dir):
            raise PermissionError("work_git objects dir %s is not writable" % obj_dir)
        os.makedirs(path, exist_ok=True)
        rc, _out, err = _git(["init", "-q", "--bare", path], check=False)
        if rc != 0:
            raise GitError(["init", "--bare", path], rc, err)
        try:
            with open(marker, "w", encoding="utf-8") as fh:
                fh.write("%s\n" % path)
        except OSError:
            pass
        return path, False
    except (OSError, GitError) as primary_exc:
        try:
            tmp = tempfile.mkdtemp(prefix="lane-registry-work-")
        except OSError as tmp_exc:
            raise GitError(["init", "--bare", path], 1,
                           "work_git %s failed (%s) and temp fallback failed (%s)"
                           % (path, primary_exc, tmp_exc))
        try:
            rc, _out, err = _git(["init", "-q", "--bare", tmp], check=False)
            if rc != 0:
                raise GitError(["init", "--bare", tmp], rc,
                               "work_git %s failed (%s) and temp init failed: %s"
                               % (path, primary_exc, err))
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise
        return tmp, True


def _script_checkout_root() -> Optional[str]:
    """Resolve the harness checkout from this script's location ONLY when inside a real checkout.

    Gated on all three checks so flat-deployed copies (`~/.pi/agent/scripts/lane_registry.py` or
    `$O/lane_registry.py`) NEVER resolve `$HOME/.pi` or `/tmp`.
    """
    try:
        p = Path(__file__).resolve()
    except OSError:
        return None
    if len(p.parents) < 3:
        return None
    root = p.parents[2]
    if (root / ".git").exists() and (root / "scripts" / "orchestrator-harness" / "lane_registry.py").is_file():
        return str(root)
    return None


def registry_repo() -> str:
    """The ONE filesystem checkout the registry lives in — the HARNESS repo, not a worker's repo.

    Resolution (path-only): `LANE_REGISTRY_REPO` → `AGENT_INFRA_PATH` → script-ancestor checkout
    (3-part guarded) → guarded `os.getcwd()` (`cwd(UNSHARED)`). Never returns a remote URL.
    """
    if os.environ.get("LANE_REGISTRY_REPO"):
        return os.environ["LANE_REGISTRY_REPO"]
    if os.environ.get("AGENT_INFRA_PATH"):
        return os.environ["AGENT_INFRA_PATH"]
    ancestor = _script_checkout_root()
    if ancestor:
        return ancestor
    try:
        cwd = os.getcwd()
    except OSError as exc:
        raise GitError(["getcwd"], 1,
                       "working directory is unavailable (%s) and neither LANE_REGISTRY_REPO, "
                       "AGENT_INFRA_PATH, nor a harness checkout ancestor is set" % exc)
    sys.stderr.write("[lane-registry] WARN no LANE_REGISTRY_REPO and no AGENT_INFRA_PATH — using the "
                     "CURRENT CHECKOUT (%s) as the registry. If another box resolves a different "
                     "checkout, its lanes and yours are in two registries and neither reader can see "
                     "the other. Set LANE_REGISTRY_REPO to the shared harness repo.\n" % cwd)
    return cwd


def registry_repo_source() -> str:
    """WHICH rung of `registry_repo()` answered — carried in every payload so a split registry is visible."""
    if os.environ.get("LANE_REGISTRY_REPO"):
        return "env:LANE_REGISTRY_REPO"
    if os.environ.get("AGENT_INFRA_PATH"):
        return "env:AGENT_INFRA_PATH"
    if _script_checkout_root():
        return "script:checkout"
    return "cwd(UNSHARED)"


def _display_registry_target() -> Tuple[str, str]:
    """Display-layer `(registry_repo, registry_repo_source)` for `list_payload()` — never leaks creds."""
    env_url = (os.environ.get("LANE_REGISTRY_URL") or "").strip()
    if env_url:
        return _redact(env_url), "env:LANE_REGISTRY_URL"
    try:
        return registry_repo(), registry_repo_source()
    except (GitError, OSError):
        return "<unresolvable>", "cwd(UNSHARED)"


def _remote_url(remote: Optional[str], timeout: float) -> str:
    """The remote to push to / read from: explicit `--remote` URL/path → `LANE_REGISTRY_URL` →
    named remote in `registry_repo()` (never `os.getcwd()` directly)."""
    rem = (remote or "").strip() or None
    if rem and ("://" in rem or rem.startswith("git@") or rem.startswith("/")
                or os.path.isdir(rem)):
        return rem
    if rem is None:
        env_url = (os.environ.get("LANE_REGISTRY_URL") or "").strip()
        if env_url:
            return env_url
    name = rem or "origin"
    repo = registry_repo()
    rc, out, err = _git(["-C", repo, "remote", "get-url", name], timeout, check=False)
    if rc != 0 or not out.strip():
        raise GitError(["-C", repo, "remote", "get-url", name], rc or 1,
                       err or "no remote named %r in %s" % (name, repo))
    return out.strip()


def _redact(url: str) -> str:
    """Never print a credential that a remote URL may carry."""
    if "@" in url and "://" in url:
        scheme, _, rest = url.partition("://")
        _cred, _, host = rest.rpartition("@")
        return "%s://%s" % (scheme, host)
    return url


# ── the record ──────────────────────────────────────────────────────────────────────────────────

def new_lane_id(kind: str, tag: str, now: int, pid: Optional[int]) -> str:
    """`<host>.k<kind>-<tag>-<epoch>-p<pid>` — unique without a lock, safe as a ref component.

    #1761 (one owner per controller) is what makes this sufficient: host + start instant + pid is
    unique across boxes AND across lanes on one box, so the force-update below can never clobber a
    peer's record, and no registry-wide CAS is needed. A ref name may not contain `..`, `~`, `^`, `:`,
    `?`, `*`, `[`, `\\`, a space, or end in `.` — none of which the id can produce once kind/tag are
    screened (`_slug`).
    """
    # ⛔ THE RANDOM SUFFIX IS NOT DECORATION (measured, T15): two lanes started in the same second from
    # the same launcher produced the SAME id — host + instant + ppid are all identical for a controller
    # that dispatches twice in one tick, and the second `start` would then force-update the first lane's
    # record out of existence. 8 hex chars (32 bits) over a fleet of ~30 concurrent lanes makes a
    # collision a ~1-in-2-million event per dispatch pair, and the `start` CAS check below makes even that
    # impossible to lose silently.
    tag_part = "%s.k%s-%s-%d-p%d" % (short_host(), _slug(kind), _slug(tag), now, pid or 0)
    return "%s-%s" % (tag_part, secrets.token_hex(4))


def _slug(value: str) -> str:
    out = []
    for ch in str(value or ""):
        out.append(ch if (ch.isalnum() or ch in "-_") else "-")
    s = "".join(out).strip("-.")
    return s or "x"


def _derived(record: Dict[str, Any], now: int) -> Tuple[str, str]:
    """The FOUR-state reading of a record. One function, so no reader can invent a fifth.

    Returns `(state, state_reason)`. `EXPIRED` is derived here and nowhere else — a RUNNING record whose
    lease has lapsed is `EXPIRED`, and the reason names the two numbers it was derived from, because a
    verdict that cannot cite its inputs is a guess.
    """
    state = record.get("state")
    if state in TERMINAL:
        return state, "terminal-record" if state == "DONE" else "terminal-record:%s" % (
            record.get("reason") or "no-reason-recorded")
    if state != "RUNNING":
        # ⛔ UNREACHABLE BY CONSTRUCTION: `_record_problem` VALIDATES `state in WRITABLE` and every read
        # path refuses the WHOLE registry when a record fails it, so an unreadable state can never be
        # rendered as one of the four. Raising here — rather than folding it into EXPIRED — is what stops
        # "I could not read this" from being published as "no heartbeat past the budget", which would be
        # a false verdict of exactly the class this module exists to remove.
        raise ValueError("unvalidated state %r reached _derived — read paths must call _record_problem"
                         % (state,))
    lease = int(record["lease_until"])
    if now > lease:
        return "EXPIRED", "lease-lapsed:now=%d>lease_until=%d (heartbeat_at=%s budget_s=%s)" % (
            now, lease, record.get("heartbeat_at"), record.get("budget_s"))
    return "RUNNING", "lease-open:lease_until=%d" % lease


def _record_problem(rec: Any) -> Optional[str]:
    """Why this payload cannot be read as a lane record, or None when it can.

    ⛔ A CORRUPT RECORD FAILS THE WHOLE READ. It must not be skipped: skipping it would report a lane as
    NEVER HAVING EXISTED (a false-clean), and it must not be rendered as `EXPIRED`: that would assert
    "no heartbeat past the budget" about a record whose heartbeat field may be perfectly present.
    """
    if not isinstance(rec, dict):
        return "not a JSON object"
    lane_id = rec.get("lane_id")
    if not lane_id:
        return "no lane_id"
    # ⛔ THE ID IS SCREENED HERE, AT THE ONE PLACE EVERY READER PASSES, because it is used as a FILENAME
    # (`_write_local`) and as a REF COMPONENT (`_push`). A record published by a peer, or hand-edited, is
    # attacker-controlled data: `lane_id: "../../ESCAPED"` wrote outside the state root (measured), and a
    # temp name derived from it is a symlink target.
    if not LANE_ID_RE.match(str(lane_id)):
        return "lane_id %r is not a safe id (%s)" % (lane_id, LANE_ID_RE.pattern)
    if rec.get("state") not in WRITABLE:
        return "state %r is not one of %s (EXPIRED is DERIVED, never written)" % (
            rec.get("state"), list(WRITABLE))
    # ⛔ EVERY FIELD THE READER *ARITHMETICALLY* USES IS VALIDATED, not just the two easy ones. Missing
    # `lease_until` used to read as `int(0)` — i.e. EXPIRED — from a record whose heartbeat was perfectly
    # fresh, and `"lease_until": "soon"` raised an uncaught ValueError and killed `list` with exit 1
    # (measured). Both are the "corrupt record rendered as a verdict" failure the contract forbids.
    for field in ("heartbeat_at", "budget_s", "lease_until", "started_at"):
        try:
            int(rec.get(field))
        except (TypeError, ValueError):
            return "%s is not an integer (%r)" % (field, rec.get(field))
    budget = int(rec["budget_s"])
    if budget < 1 or budget > MAX_BUDGET_S:
        return "budget_s %r is outside 1..%d" % (budget, MAX_BUDGET_S)
    # Invariant I1, VERIFIED ON READ rather than trusted from the writer: a record whose lease does not
    # follow from its own heartbeat can otherwise claim RUNNING forever (a far-future `lease_until`).
    if int(rec["lease_until"]) != int(rec["heartbeat_at"]) + budget:
        return ("lease_until %s does not equal heartbeat_at+budget_s (%s+%s) — the record is "
                "self-inconsistent" % (rec["lease_until"], rec["heartbeat_at"], budget))
    # ⛔ THE TERMINAL INVARIANTS ARE RE-CHECKED ON READ, NOT TRUSTED FROM THE WRITER. They were enforced
    # only in `terminal_refusal`, which is the WRITE path — so a peer-published or hand-edited
    # `state:"DONE", artifacts:[]` read back as a perfectly good DONE, and the module's own threat model
    # treats records as attacker-controlled. The invariant is "a DONE record names what it produced", and
    # an invariant that only one writer is trusted to keep is not an invariant.
    if rec.get("state") == "DONE":
        arts = rec.get("artifacts")
        if not isinstance(arts, list) or not arts:
            return "state is DONE but artifacts is empty — a done that names nothing is unverifiable"
    if rec.get("state") == "FAILED" and not str(rec.get("reason") or "").strip():
        return "state is FAILED but reason is empty — a failure without a stated cause cannot be acted on"
    return None


def _clean_record(record: Dict[str, Any]) -> Dict[str, Any]:
    """Return a shallow copy stripped of internal `_`-prefixed reader keys (`_ref`, `_sha`, `_expected_sha`)."""
    return {k: v for k, v in record.items() if not str(k).startswith("_")}


def _mark_pending(lane_id: str) -> None:
    """Record a lane_id whose push returned LOCAL_ONLY (6) so `reconcile` can retry it in O(K)."""
    if not LANE_ID_RE.match(lane_id):
        return
    try:
        d = pending_dir()
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, lane_id)
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".%s." % lane_id, suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write("%d\n" % _now())
            os.replace(tmp, path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    except OSError:
        pass


def _clear_pending(lane_id: str) -> None:
    if not LANE_ID_RE.match(lane_id):
        return
    try:
        os.unlink(os.path.join(pending_dir(), lane_id))
    except OSError:
        pass


def _write_local(record: Dict[str, Any]) -> str:
    """Write this box's own copy. `mkstemp`, not a predictable name:
    `<lane>.json.tmp.<pid>` is guessable, and a pre-planted symlink there is followed — measured
    overwriting an unrelated file when `LANE_REGISTRY_LOCAL` is shared."""
    clean = _clean_record(record)
    lane_id = str(clean.get("lane_id") or "")
    if not LANE_ID_RE.match(lane_id):
        raise ValueError("refusing to write a record whose lane_id %r is not a safe filename" % (lane_id,))
    d = local_dir()
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "%s.json" % lane_id)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".%s." % lane_id, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(clean, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)      # atomic: a reader never sees a half-written record
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return path


def _read_local() -> Tuple[bool, str, Dict[str, Dict[str, Any]]]:
    """Read this box's write-through copies. `(readable, detail, records)`."""
    d = local_dir()
    if not os.path.isdir(d):
        return True, "no local records (%s absent)" % d, {}
    out: Dict[str, Dict[str, Any]] = {}
    try:
        names = [n for n in os.listdir(d) if n.endswith(".json")]
    except OSError as exc:
        return False, "listdir %s: %s" % (d, exc), {}
    for name in names:
        path = os.path.join(d, name)
        try:
            with open(path, encoding="utf-8") as fh:
                rec = json.load(fh)
        except (OSError, ValueError) as exc:
            # ⛔ A corrupt local record is UNREADABLE, not absent. Dropping it would report a lane as
            # never having existed, which is the false-clean direction.
            return False, "unreadable local record %s: %s" % (path, exc), out
        problem = _record_problem(rec)
        if problem:
            return False, "local record %s: %s" % (path, problem), out
        out[rec["lane_id"]] = rec
    return True, "local %s (%d record(s))" % (d, len(out)), out


def _is_cas_rejection(detail: str) -> bool:
    low = (detail or "").lower()
    return ("stale info" in low) or ("fetch first" in low) or ("non-fast-forward" in low) or ("failed to lock" in low)


def _push(record: Dict[str, Any], remote: Optional[str], timeout: float,
          expected_sha: Optional[str] = None) -> Tuple[bool, str]:
    """Publish the record as `refs/lanes/<lane-id>`. `(pushed, detail)` — never raises.

    3-arg compatible (`_push(record, remote, timeout)`). When `expected_sha` is supplied (`""` for
    create-only, or the 40-hex SHA read before writing), pushes with explicit
    `--force-with-lease=refs/lanes/<id>:<expected_sha>` so concurrent `reconcile` or retries can
    never silently overwrite a newer or terminal record.
    """
    repo = ""
    is_temp = False
    try:
        clean = _clean_record(record)
        lane_id = str(clean.get("lane_id") or "")
        # ⛔ THE DESTINATION IS THE *RECORD'S OWN* ID, AND THE RECORD'S ID MUST BE A SAFE ONE.
        if not LANE_ID_RE.match(lane_id):
            return False, "refusing to push lane_id %r — not a safe ref component" % (lane_id,)
        repo, is_temp = _ensure_work_git()
        url = _remote_url(remote, timeout)
        body = json.dumps(clean, indent=2, sort_keys=True) + "\n"
        proc = _run_piped(["-C", repo, "hash-object", "-w", "--stdin"], body, timeout)
        if proc.returncode != 0:
            return False, "hash-object rc=%d: %s" % (proc.returncode, proc.stderr.strip())
        blob = proc.stdout.strip()
        if not blob:
            return False, "hash-object produced no blob"
        tree_in = "100644 blob %s\t%s\n" % (blob, PAYLOAD_PATH)
        proc = _run_piped(["-C", repo, "mktree"], tree_in, timeout)
        if proc.returncode != 0:
            return False, "mktree rc=%d: %s" % (proc.returncode, proc.stderr.strip())
        tree = proc.stdout.strip()
        msg = "lane %s state=%s host=%s ts=%d" % (clean["lane_id"], clean["state"],
                                                   clean.get("host", "?"), int(time.time()))
        proc = _run_piped(["-C", repo, "commit-tree", tree], msg + "\n", timeout)
        if proc.returncode != 0:
            return False, "commit-tree rc=%d: %s" % (proc.returncode, proc.stderr.strip())
        commit = proc.stdout.strip()
        ref = "%s/%s" % (NS, lane_id)
        if expected_sha is not None:
            lease_arg = "--force-with-lease=%s:%s" % (ref, expected_sha)
            push_argv = ["-C", repo, "push", "--quiet", lease_arg, url, "%s:%s" % (commit, ref)]
        else:
            push_argv = ["-C", repo, "push", "--quiet", "--force", url, "%s:%s" % (commit, ref)]
        rc, _out, err = _git(push_argv, timeout, check=False)
        if rc != 0:
            return False, "push %s: %s" % (ref, _redact_text(err.strip()) or ("rc=%d" % rc))
        _clear_pending(lane_id)
        return True, "pushed %s" % ref
    except GitError as exc:
        return False, _redact_text(str(exc))
    except Exception as exc:                             # noqa: BLE001 - push must never raise
        return False, "%s: %s" % (type(exc).__name__, _redact_text(str(exc)))
    finally:
        if is_temp and repo:
            shutil.rmtree(repo, ignore_errors=True)


class _CacheFallback(Exception):
    """The persistent read cache cannot be used here; fall back to a temp bare repo."""


class _CacheLockTimeout(Exception):
    """A cache lock was not acquired before the overall deadline."""


class _CorruptRecord(Exception):
    """A remote payload object is malformed (not a blob / truncated) — corrupt, not UNMEASURED."""


_CACHE_PROCESS_LOCKS: Dict[str, threading.Lock] = {}
_CACHE_PROCESS_LOCKS_GUARD = threading.Lock()


def _cache_process_lock(path: str, deadline: float):
    """Process-local per-path lock (same-process async readers must not race cache init/fetch)."""
    key = os.path.realpath(path)
    with _CACHE_PROCESS_LOCKS_GUARD:
        lock = _CACHE_PROCESS_LOCKS.setdefault(key, threading.Lock())
    rem = deadline - time.monotonic()
    if rem <= 0 or not lock.acquire(timeout=rem):
        raise _CacheLockTimeout("timed out waiting for cache lock")
    return lock


@contextlib.contextmanager
def _cache_file_lock(target: str, deadline: float):
    """Fresh-fd per-acquisition flock on `<cache>.lock`, held across the whole read pipeline."""
    lock_path = target + ".lock"
    if _fcntl is None:                                   # pragma: no cover - non-POSIX
        yield
        return
    flags = os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(lock_path, flags, 0o600)
    try:
        while True:
            try:
                _fcntl.flock(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
                break
            except OSError as exc:
                if exc.errno not in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                    raise
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise _CacheLockTimeout("timed out waiting for cache lock")
                time.sleep(min(0.05, rem))
        yield
    finally:
        try:
            _fcntl.flock(fd, _fcntl.LOCK_UN)
        except OSError:
            pass
        try:
            os.close(fd)
        except OSError:
            pass


def _require_remaining(deadline: float, argv: Sequence[str]) -> float:
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise GitError(list(argv), 124, "timed out after declared deadline")
    return rem


def _path_is_within(path: str, parent: str) -> bool:
    p = os.path.realpath(path)
    par = os.path.realpath(parent)
    return p == par or p.startswith(par.rstrip(os.sep) + os.sep)


def _has_git_ancestor(path: str) -> bool:
    """True when `path` or any ancestor carries a `.git` entry (file for linked worktrees!)."""
    cur = os.path.realpath(path)
    while True:
        if os.path.lexists(os.path.join(cur, ".git")):
            return True
        parent = os.path.dirname(cur)
        if parent == cur:
            return False
        cur = parent


def _is_regular_marker(path: str) -> bool:
    """True iff `path` is a regular file (never following symlinks)."""
    try:
        return stat.S_ISREG(os.lstat(path).st_mode)
    except OSError:
        return False


def _lstat_target(target: str) -> Tuple[str, Optional[os.stat_result]]:
    """Strip trailing path separators and `lstat` `target` without following leaf symlinks."""
    probe = target.rstrip(os.sep) or target
    try:
        return probe, os.lstat(probe)
    except FileNotFoundError:
        return probe, None


def _write_cache_marker(target: str) -> None:
    """Create or rewrite `CACHE_MARKER` inside `target` without following symlinks."""
    marker = os.path.join(target, CACHE_MARKER)
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(marker, flags, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            fh.write("%s\n" % target)
    finally:
        if fd != -1:
            os.close(fd)


def _validate_cache_paths(root: str, target: str) -> Optional[str]:
    """Reject unsafe/unowned cache paths BEFORE creating any directory or lock file."""
    explicit = os.environ.get("LANE_REGISTRY_CACHE")
    if explicit:
        try:
            if os.path.realpath(root) == os.path.realpath(state_root()):
                return "LANE_REGISTRY_CACHE equals state_root()"
        except OSError:
            pass
    for label, path in (("cache root", root), ("cache target", target)):
        if _has_git_ancestor(path):
            return "%s %s is inside a working tree" % (label, path)
    protected: List[str] = []
    for getter in (work_git, local_dir):
        try:
            protected.append(os.path.realpath(getter()))
        except OSError:
            pass
    try:
        protected.append(os.path.realpath(registry_repo()))
    except (GitError, OSError):
        pass                                   # unresolvable (flat copy + deleted cwd) = no constraint
    for prot in protected:
        if _path_is_within(root, prot):
            return "cache root %s is inside protected path %s" % (root, prot)
    if os.path.exists(root) and not os.path.isdir(root):
        return "cache root %s is not a directory" % root
    try:
        probe, st = _lstat_target(target)
    except OSError as exc:
        return "cache target %s is unreadable: %s" % (target, exc)
    if st is not None:
        if not stat.S_ISDIR(st.st_mode):
            return "cache target %s is not a directory" % target
        marker = os.path.join(probe, CACHE_MARKER)
        if not _is_regular_marker(marker):
            try:
                entries = os.listdir(probe)
            except OSError as exc:
                return "cache target %s is unreadable: %s" % (target, exc)
            # Re-check after listdir: a concurrent process creating target -> marker between our
            # initial _is_regular_marker() and listdir() would otherwise look "non-empty without marker".
            if entries and not _is_regular_marker(marker):
                return "cache target %s is non-empty without ownership marker" % target
    return None


def _cache_looks_valid(target: str) -> bool:
    return (os.path.isdir(target) and os.path.isfile(os.path.join(target, "HEAD"))
            and os.path.isdir(os.path.join(target, "objects")))


def _clear_git_locks(target: str) -> None:
    """Remove leftover git lock files inside OUR marker-owned cache (never outside it)."""
    for dirpath, _dirnames, filenames in os.walk(target):
        for name in filenames:
            if name.endswith(".lock"):
                try:
                    os.remove(os.path.join(dirpath, name))
                except OSError:
                    pass


def _init_bare_marked(target: str, deadline: float) -> None:
    rem = _require_remaining(deadline, ["init", "--bare", target])
    os.makedirs(target, exist_ok=True)
    _write_cache_marker(target)
    rc, _o, err = _git(["init", "-q", "--bare", target], rem, check=False)
    if rc != 0:
        raise GitError(["init", "-q", "--bare", target], rc, err)


def _wipe_and_init_cache_locked(target: str, deadline: float) -> None:
    _require_remaining(deadline, ["init", "--bare", target])
    probe, st = _lstat_target(target)
    if st is not None:
        if not stat.S_ISDIR(st.st_mode):
            raise _CacheFallback("cache target is not a directory")
        with os.scandir(probe) as it:
            entries = list(it)
        for entry in entries:
            if entry.name == CACHE_MARKER and entry.is_file(follow_symlinks=False):
                continue
            if entry.is_dir(follow_symlinks=False):
                shutil.rmtree(entry.path)
            else:
                os.unlink(entry.path)
    _init_bare_marked(probe, deadline)


def _ensure_cache_locked(target: str, deadline: float) -> None:
    """Marker-owned cache state machine; only called while locks are held and path is validated."""
    probe, st = _lstat_target(target)
    if st is None:
        _init_bare_marked(probe, deadline)
        return
    if not stat.S_ISDIR(st.st_mode):
        raise _CacheFallback("cache target is not a directory")
    marker = os.path.join(probe, CACHE_MARKER)
    if not _is_regular_marker(marker):
        if os.listdir(probe):
            raise _CacheFallback("cache target is non-empty without ownership marker")
        _init_bare_marked(probe, deadline)
        return
    if not _cache_looks_valid(probe):
        _wipe_and_init_cache_locked(probe, deadline)


def _for_each_ref_lane_map(repo: str, deadline: float) -> Dict[str, str]:
    rem = _require_remaining(deadline, ["for-each-ref"])
    rc, out, err = _git(["-C", repo, "for-each-ref",
                         "--format=%(objectname) %(refname)", READ_NS], rem, check=False)
    if rc != 0:
        raise GitError(["-C", repo, "for-each-ref"], rc, err)
    lane_map: Dict[str, str] = {}
    prefix = READ_NS + "/"
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].startswith(prefix):
            lane_map[parts[1][len(prefix):]] = parts[0]
    return lane_map


def _fetch_lane_refs(repo: str, url: str, deadline: float, source: str) -> Tuple[bool, str]:
    rem = _require_remaining(deadline, ["fetch", url])
    rc, _o, err = _git(["-C", repo, "-c", "fetch.negotiationAlgorithm=noop",
                        "fetch", "-q", "--no-tags", "--depth=1", "--prune", "--no-auto-gc", url,
                        "+%s:%s/*" % (REF_GLOB, READ_NS)], rem, check=False)
    if rc != 0:
        return False, "%s: fetch rc=%d %s" % (source, rc, err.strip())
    return True, ""


def _delete_cached_refs(repo: str, lane_ids: Sequence[str], deadline: float) -> bool:
    """Remove deleted refs from the local read cache in one `git update-ref --stdin` process."""
    if not lane_ids:
        return True
    argv = ["-C", repo, "update-ref", "--stdin"]
    rem = _require_remaining(deadline, argv)
    cmds = "".join("delete %s/%s\n" % (READ_NS, lid) for lid in lane_ids)
    try:
        proc = _run_piped(argv, cmds, rem)
    except subprocess.TimeoutExpired:
        raise GitError(["git"] + argv, 124, "timed out after %.1fs" % rem)
    except OSError as exc:
        raise GitError(["git"] + argv, 127, str(exc))
    return proc.returncode == 0


def _fetch_delta_refs(repo: str, url: str, lane_ids: Sequence[str],
                      deadline: float, source: str) -> Tuple[bool, str]:
    """Fetch only added/updated lane refs in one `git fetch` call without negotiating all refs."""
    if not lane_ids:
        return True, ""
    if any(not LANE_ID_RE.match(lid) for lid in lane_ids):
        return False, "%s: unsafe ref component for delta fetch" % source
    rem = _require_remaining(deadline, ["fetch", url])
    refspecs = ["+%s/%s:%s/%s" % (NS, lid, READ_NS, lid) for lid in lane_ids]
    rc, _o, err = _git(["-C", repo, "-c", "fetch.negotiationAlgorithm=noop",
                        "fetch", "-q", "--no-tags", "--depth=1", "--no-auto-gc", url] + refspecs,
                       rem, check=False)
    if rc != 0:
        return False, "%s: delta fetch rc=%d %s" % (source, rc, err.strip())
    return True, ""


def _has_many_loose_refs(repo: str, threshold: int = LOOSE_REF_PACK_THRESHOLD) -> bool:
    """True when `refs/lane-read` has at least `threshold` loose ref files (O(threshold) stat)."""
    ref_dir = os.path.join(repo, *READ_NS.split("/"))
    try:
        count = 0
        with os.scandir(ref_dir) as it:
            for _entry in it:
                count += 1
                if count >= threshold:
                    return True
    except OSError:
        return False
    return False


def _cat_file_batch(repo: str, items: Sequence[Tuple[str, str]], deadline: float
                    ) -> List[Optional[bytes]]:
    """ONE `git cat-file --batch` process, byte-exact parsing (multibyte/CRLF safe)."""
    if not items:
        return []
    rem = _require_remaining(deadline, ["cat-file", "--batch"])
    payload = b"".join(("%s:%s\n" % (sha, PAYLOAD_PATH)).encode("utf-8") for sha, _lane in items)
    argv = ["git", "-C", repo, "cat-file", "--batch"]
    try:
        proc = subprocess.run(argv, input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=rem, env=_git_env(), cwd=_safe_cwd())
    except subprocess.TimeoutExpired:
        raise GitError(argv, 124, "timed out after %.1fs" % rem)
    except OSError as exc:
        raise GitError(argv, 127, str(exc))
    if proc.returncode != 0:
        raise GitError(argv, proc.returncode, proc.stderr.decode("utf-8", "replace"))
    buf = proc.stdout
    pos = 0
    out: List[Optional[bytes]] = []
    for sha, _lane in items:
        nl = buf.find(b"\n", pos)
        if nl < 0:
            raise _CorruptRecord("truncated batch header for %s" % sha)
        header = buf[pos:nl].decode("utf-8", "replace")
        pos = nl + 1
        parts = header.split()
        if len(parts) >= 2 and parts[-1] == "missing":
            out.append(None)
            continue
        if len(parts) < 3 or parts[1] != "blob":
            raise _CorruptRecord("unexpected batch header: %s" % header)
        try:
            size = int(parts[2])
        except ValueError:
            raise _CorruptRecord("bad batch size: %s" % header)
        body = buf[pos:pos + size]
        pos += size
        if len(body) != size:
            raise _CorruptRecord("truncated batch body for %s" % sha)
        if buf[pos:pos + 1] == b"\n":
            pos += 1
        out.append(body)
    return out


def _commits_present(repo: str, shas: Sequence[str], deadline: float) -> set:
    if not shas:
        return set()
    rem = _require_remaining(deadline, ["cat-file", "--batch-check"])
    argv = ["git", "-C", repo, "cat-file", "--batch-check"]
    text = "".join("%s\n" % sha for sha in shas)
    try:
        proc = subprocess.run(argv, input=text, capture_output=True, text=True, timeout=rem,
                              env=_git_env(), cwd=_safe_cwd())
    except subprocess.TimeoutExpired:
        raise GitError(argv, 124, "timed out after %.1fs" % rem)
    except OSError as exc:
        raise GitError(argv, 127, str(exc))
    if proc.returncode != 0:
        raise GitError(argv, proc.returncode, proc.stderr)
    present = set()
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1] != "missing":
            present.add(parts[0])
    return present


def _read_from_repo(repo: str, url: str, ref_order: Sequence[str],
                    desired: Dict[str, str], deadline: float, source: str, timeout: float,
                    *, is_persistent_cache: bool, allow_rebuild: bool
                    ) -> Tuple[bool, str, Dict[str, Dict[str, Any]], bool]:
    cached = _for_each_ref_lane_map(repo, deadline)
    removed = [lid for lid in cached if lid not in desired]
    to_fetch = [lid for lid, sha in desired.items() if cached.get(lid) != sha]
    fetched_this_call = False
    fetched_full = False
    if removed or to_fetch:
        if is_persistent_cache:
            _clear_git_locks(repo)
        if not to_fetch:
            # Deletions only: prune locally with zero network fetch; fall back to full fetch on error.
            if not _delete_cached_refs(repo, removed, deadline):
                ok, detail = _fetch_lane_refs(repo, url, deadline, source)
                if not ok:
                    return False, detail, {}, False
                fetched_this_call = True
                fetched_full = True
            cached = _for_each_ref_lane_map(repo, deadline)
        elif is_persistent_cache and cached and len(to_fetch) <= DELTA_FETCH_MAX_REFS:
            # Warm cache with a bounded delta: delete removed refs locally and fetch only changed/added
            # refs. If a ref disappeared between ls-remote and fetch (or delete failed), fall back once
            # to a full glob fetch while budget remains.
            del_ok = _delete_cached_refs(repo, removed, deadline) if removed else True
            ok, detail = (_fetch_delta_refs(repo, url, to_fetch, deadline, source)
                          if del_ok else (False, "local ref delete failed"))
            if ok:
                fetched_this_call = True
            else:
                if (deadline - time.monotonic()) <= 0:
                    return False, detail, {}, False
                ok, detail = _fetch_lane_refs(repo, url, deadline, source)
                if not ok:
                    return False, detail, {}, False
                fetched_this_call = True
                fetched_full = True
            cached = _for_each_ref_lane_map(repo, deadline)
        else:
            ok, detail = _fetch_lane_refs(repo, url, deadline, source)
            if not ok:
                return False, detail, {}, False
            fetched_this_call = True
            fetched_full = True
            cached = _for_each_ref_lane_map(repo, deadline)

    def _items() -> List[Tuple[str, str]]:
        return [(cached[lid], lid) for lid in ref_order if lid in cached]

    items = _items()
    try:
        bodies = _cat_file_batch(repo, items, deadline)
    except _CorruptRecord as exc:
        return False, "%s: %s" % (source, exc), {}, True
    missing = [(sha, lid) for (sha, lid), body in zip(items, bodies) if body is None]
    if missing and not fetched_this_call and allow_rebuild:
        # Warm-cache missing object (cache fault, NOT remote corrupt): rebuild/refetch once.
        _wipe_and_init_cache_locked(repo, deadline)
        fetched_this_call = True
        ok, detail = _fetch_lane_refs(repo, url, deadline, source)
        if not ok:
            return False, detail, {}, False
        cached = _for_each_ref_lane_map(repo, deadline)
        items = _items()
        try:
            bodies = _cat_file_batch(repo, items, deadline)
        except _CorruptRecord as exc:
            return False, "%s: %s" % (source, exc), {}, True
        missing = [(sha, lid) for (sha, lid), body in zip(items, bodies) if body is None]
    if missing:
        present = _commits_present(repo, [sha for sha, _lid in missing], deadline)
        for sha, lid in missing:
            if sha in present:
                return (False, "%s: %s/%s unreadable: %s missing from commit"
                        % (source, NS, lid, PAYLOAD_PATH), {}, True)
        sha, lid = missing[0]
        return (False, "%s: commit %s for %s unavailable after fetch (UNMEASURED)"
                % (source, sha, lid), {}, False)

    records: Dict[str, Dict[str, Any]] = {}
    for (sha, lane_id), body in zip(items, bodies):
        ref = "%s/%s" % (NS, lane_id)
        if body is None:                         # handled above; defensive
            return False, "%s: %s unreadable: missing" % (source, ref), {}, True
        try:
            rec = json.loads(body.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            return False, "%s: %s is not JSON: %s" % (source, ref, exc), {}, True
        problem = _record_problem(rec)
        if problem:
            return False, "%s: %s: %s" % (source, ref, problem), {}, True
        if rec["lane_id"] != lane_id:
            return False, ("%s: %s payload names lane_id %r — a ref/record mismatch is a corrupt "
                           "record, not a lane" % (source, ref, rec["lane_id"])), {}, True
        rec["_ref"] = ref
        rec["_sha"] = sha
        records[lane_id] = rec

    if is_persistent_cache and fetched_this_call:
        rem = deadline - time.monotonic()
        if rem >= 2.0 and (fetched_full or _has_many_loose_refs(repo)):
            try:
                rc_p, _o, _e = _git(["-C", repo, "pack-refs", "--all"],
                                    min(rem, PACK_REFS_TIMEOUT_S), check=False)
                if rc_p != 0:
                    _clear_git_locks(repo)
            except (GitError, OSError):
                _clear_git_locks(repo)
        rem = deadline - time.monotonic()
        if rem >= 2.0:
            try:
                rc_g, _o, _e = _git(["-C", repo, "gc", "--prune=now", "--quiet"],
                                    min(rem, GC_TIMEOUT_S), check=False)
                if rc_g != 0:
                    _clear_git_locks(repo)
            except (GitError, OSError):
                _clear_git_locks(repo)
    return True, "%s: %d ref(s)" % (source, len(records)), records, False


def _read_remote(remote: Optional[str], timeout: float) -> Tuple[bool, str, Dict[str, Dict[str, Any]], bool]:
    """Read the shared registry. `(readable, detail, records, corrupt)` — `readable=False` is NOT empty.

    The pattern is `claims.sh`'s, reused rather than re-invented: `ls-remote` is the AUTHORITY ON
    PRESENCE (it can distinguish "the read failed" from "there are no refs"), and the payloads are
    fetched into an ISOLATED cache bare repo so a racing registry can neither write nor delete a local ref.

    ⛔ `corrupt` IS ITS OWN AXIS, NOT A KIND OF "UNREACHABLE". A registry that ANSWERED and was
    unreadable is a different fact from one that could not be reached, and only the second may be
    replaced by this box's own copy — otherwise a corrupt shared record is silently masked by a stale
    local cache, which is the one read that most needs to be loud.
    """
    try:
        timeout_f = max(0.0, float(timeout))
    except (TypeError, ValueError):
        timeout_f = DEFAULT_TIMEOUT_S
    deadline = time.monotonic() + timeout_f
    try:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False, "cannot resolve remote: timed out after %.1fs" % timeout_f, {}, False
        url = _remote_url(remote, rem)
    except (GitError, OSError) as exc:
        return False, "cannot resolve remote: %s" % exc, {}, False
    rem = deadline - time.monotonic()
    if rem <= 0:
        return (False, "pull %s %s: timed out after %.1fs" % (_redact(url), REF_GLOB, timeout_f),
                {}, False)
    try:
        return _read_remote_from(url, rem)
    except (GitError, OSError) as exc:
        return False, "%s" % exc, {}, False


def _read_remote_from(url: str, timeout: float) -> Tuple[bool, str, Dict[str, Dict[str, Any]], bool]:
    source = "pull %s %s" % (_redact(url), REF_GLOB)
    try:
        timeout_f = max(0.0, float(timeout))
    except (TypeError, ValueError):
        timeout_f = DEFAULT_TIMEOUT_S
    deadline = time.monotonic() + timeout_f

    def timeout_result() -> Tuple[bool, str, Dict[str, Dict[str, Any]], bool]:
        return False, "%s: timed out after %.1fs" % (source, timeout_f), {}, False

    try:
        rem = _require_remaining(deadline, ["ls-remote", url, REF_GLOB])
        rc, out, err = _git(["ls-remote", url, REF_GLOB], rem, check=False)
    except (GitError, OSError) as exc:
        return False, "%s: %s" % (source, exc), {}, False
    if rc != 0:
        return False, "%s rc=%d%s" % (source, rc, "" if not err.strip() else ": " + err.strip()), {}, False

    refs: List[Tuple[str, str]] = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        sha, ref = parts[0].strip(), parts[1].strip()
        if ref.startswith(NS + "/") and ref != NS:
            refs.append((sha, ref))
    if not refs:
        return True, "%s: 0 ref(s) — a READ registry with no lanes" % source, {}, False

    ref_order = [ref[len(NS) + 1:] for _sha, ref in refs]
    desired: Dict[str, str] = {}
    for sha, ref in refs:
        desired[ref[len(NS) + 1:]] = sha

    target = lane_registry_cache_git(url)
    root = os.path.dirname(target)
    lock = None
    try:
        lock = _cache_process_lock(target, deadline)
        reject = _validate_cache_paths(root, target)
        if not reject:
            os.makedirs(root, exist_ok=True)
            with _cache_file_lock(target, deadline):
                _ensure_cache_locked(target, deadline)
                ok, detail, records, corrupt = _read_from_repo(
                    target, url, ref_order, desired, deadline, source,
                    timeout_f, is_persistent_cache=True, allow_rebuild=True)
                if ok or corrupt:
                    return ok, detail, records, corrupt
                reject = "cache read failed: %s" % detail
    except _CacheLockTimeout as exc:
        return False, "%s: %s" % (source, exc), {}, False
    except _CacheFallback as exc:
        reject = str(exc)
    except OSError as exc:
        reject = "cache path unusable: %s" % exc
    except GitError as exc:
        reject = str(exc)
    finally:
        if lock is not None:
            lock.release()
    # Fallback: a per-call temp bare repo, still deadline-bounded and nothing written at rejected path.
    tmp = tempfile.mkdtemp(prefix="lane-registry-")
    try:
        _init_bare_marked(tmp, deadline)
        return _read_from_repo(tmp, url, ref_order, desired, deadline, source,
                               timeout_f, is_persistent_cache=False, allow_rebuild=False)
    except _CacheLockTimeout as exc:
        return False, "%s: %s" % (source, exc), {}, False
    except (GitError, OSError) as exc:
        return False, "%s: %s" % (source, exc), {}, False
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def read_registry(remote: Optional[str] = None, timeout: float = DEFAULT_TIMEOUT_S,
                  *, allow_local_fallback: bool = True) -> Tuple[bool, str, Dict[str, Dict[str, Any]], str]:
    """The ONE read path. `(readable, detail, records, source)` — `source` is `ref` / `local` / `none`.

    ⛔ `source` IS RETURNED, NOT INFERRED FROM THE PROSE. It used to be recovered by substring-matching
    `"[source=local"` inside `detail` (see `coverage`), so every `isError` on the MCP surface and every
    NOT-FOUND suppression hung off the wording of a human-readable log line — reword one message and the
    whole fleet silently reports `coverage: shared` for a box's own witness.
    """
    ok, detail, records, corrupt = _read_remote(remote, timeout)
    if ok:
        return True, detail + " [source=ref]", records, "ref"
    if corrupt:
        # ⛔ A CORRUPT SHARED REGISTRY IS NOT A REASON TO ANSWER FROM THE LOCAL CACHE. That would hide the
        # corruption from the one reader placed to notice it, and report a stale local view as the fleet.
        return (False, detail + " | NOT replaced by the local copy: the shared registry answered and was "
                                "corrupt, which is a different fact from unreachable", {}, "none")
    if not allow_local_fallback:
        return False, detail, {}, "none"
    lok, ldetail, lrecs = _read_local()
    if not lok:
        return False, "%s | local ALSO unreadable: %s" % (detail, ldetail), {}, "none"
    if not lrecs:
        # ⛔ AN EMPTY LOCAL WITNESS IS NOT EVIDENCE OF AN EMPTY FLEET. This box's own records are the only
        # thing the fallback can speak to; with none, the honest answer is still UNMEASURED — reporting
        # `RUNNING=0` here would publish "nothing is running" from a read that never reached the shared
        # store, which is the FALSE-CLEAN this module exists to make impossible (the fleet's 26 lanes run
        # on OTHER boxes, so zero local rows says nothing about them).
        return (False, "%s | local %s has 0 record(s) — an empty local witness is NOT an empty fleet"
                % (detail, local_dir()), {}, "none")
    return True, ("%s | FELL BACK to %s [source=local: THIS BOX ONLY — peer lanes invisible]"
                  % (detail, ldetail)), lrecs, "local"


# ── verbs ──────────────────────────────────────────────────────────────────────────────────────

def coverage(source: str) -> str:
    """`shared` when the SHARED store answered; `local-only` when only this box's copies did.

    A pure mapping over the `source` that `read_registry` RETURNS — never over the wording of a log line.

    ⛔ THIS IS A SEPARATE FIELD FROM `readable`, AND THE DISTINCTION IS THE WHOLE POINT. A local fallback
    answers "which of THIS BOX's lanes are running" and says nothing about the fleet — on 2026-11-04
    that was 26 lanes across several boxes. Reporting it as a complete answer is the false-clean class
    again, so every payload carries it and the MCP surface raises `isError` on `local-only`: a caller
    must not conclude "no peer lanes" from a read that never reached the shared store.
    """
    return "shared" if source == "ref" else "local-only"


def _now() -> int:
    return int(time.time())


def _budget(value: Optional[int]) -> int:
    b = DEFAULT_BUDGET_S if value is None else int(value)
    if b < 1:
        raise SystemExit(_die(USAGE, "budget must be >= 1 second (got %r)" % value))
    if b > MAX_BUDGET_S:
        sys.stderr.write("[lane-registry] WARN budget %ds clamped to %ds — a budget above a day is a "
                         "typo, not a plan\n" % (b, MAX_BUDGET_S))
        b = MAX_BUDGET_S
    return b


def _die(code: int, msg: str) -> int:
    sys.stderr.write("[lane-registry] %s\n" % msg)
    return code


def _read_own_local(lane_id: str) -> Optional[Dict[str, Any]]:
    """O(1) read of ONLY this lane's local witness (immune to corrupt sibling `.json` files)."""
    if not LANE_ID_RE.match(lane_id):
        return None
    try:
        with open(os.path.join(local_dir(), "%s.json" % lane_id), "r", encoding="utf-8") as fh:
            local = json.load(fh)
    except (OSError, ValueError):
        return None
    if isinstance(local, dict) and local.get("lane_id") == lane_id and not _record_problem(local):
        return local
    return None


def _read_single_remote(lane_id: str, remote: Optional[str],
                        timeout: float) -> Tuple[bool, Optional[Dict[str, Any]], bool, str]:
    """O(1) single-ref remote read for `measure_existing`: `(reachable, rec_or_none, corrupt, detail)`.

    Replaces the O(N) full `read_registry()` fetch (measured 69s at 16,317+ refs) on the write path
    (`beat`/`done`/`fail`), while preserving corrupt-ref fail-closed (`corrupt=True`) and unreachable
    abstention (`reachable=False`).
    """
    if not LANE_ID_RE.match(lane_id):
        return True, None, False, "invalid lane_id"
    try:
        url = _remote_url(remote, timeout)
    except (GitError, OSError) as exc:
        return False, None, False, "cannot resolve remote: %s" % exc
    ref = "%s/%s" % (NS, lane_id)
    try:
        rc, out, err = _git(["ls-remote", url, ref], timeout, check=False)
    except (GitError, OSError) as exc:
        return False, None, False, "ls-remote %s: %s" % (ref, exc)
    if rc != 0:
        return False, None, False, "ls-remote %s rc=%d%s" % (
            ref, rc, "" if not err.strip() else ": " + _redact_text(err.strip()))
    sha = ""
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].strip() == ref:
            sha = parts[0].strip()
            break
    if not sha:
        return True, None, False, "ls-remote %s: absent" % ref
    tmp = tempfile.mkdtemp(prefix="lane-registry-one-")
    try:
        rc, _o, ierr = _git(["-C", tmp, "init", "-q", "--bare"], timeout, check=False)
        if rc != 0:
            return False, None, False, "temp init rc=%d %s" % (rc, _redact_text(ierr.strip()))
        rc, _o, ferr = _git(["-C", tmp, "fetch", "-q", "--no-tags", "--depth=1", url,
                             "+%s:refs/lane-read/one" % ref], timeout, check=False)
        if rc != 0:
            return False, None, False, "fetch %s rc=%d %s" % (ref, rc, _redact_text(ferr.strip()))
        # Resolve the ACTUALLY FETCHED tip SHA so a concurrent ref advance between ls-remote and
        # --depth=1 fetch never turns into a false cat-file corrupt=True (P2 #4).
        rc, tip_out, _terr = _git(["-C", tmp, "rev-parse", "--verify", "refs/lane-read/one"],
                                  timeout, check=False)
        if rc == 0 and tip_out.strip():
            sha = tip_out.strip()
        rc, body, cerr = _git(["-C", tmp, "cat-file", "-p", "%s:%s" % (sha, PAYLOAD_PATH)],
                              timeout, check=False)
        if rc != 0:
            return False, None, True, "%s unreadable: %s" % (ref, _redact_text(cerr.strip()))
        try:
            rec = json.loads(body)
        except ValueError as exc:
            return False, None, True, "%s is not JSON: %s" % (ref, exc)
        problem = _record_problem(rec)
        if problem:
            return False, None, True, "%s: %s" % (ref, problem)
        if rec["lane_id"] != lane_id:
            return False, None, True, "%s payload names lane_id %r" % (ref, rec["lane_id"])
        rec["_ref"] = ref
        rec["_sha"] = sha
        return True, rec, False, "fetched %s" % ref
    except (GitError, OSError) as exc:
        return False, None, False, "%s" % _redact_text(str(exc))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def measure_existing(lane_id: str, remote: Optional[str],
                     timeout: float) -> Tuple[bool, Optional[Dict[str, Any]]]:
    """Read ONE record in O(1), remote-first. `(readable, record_or_None)` — a TRI-STATE, on purpose.

    1. Remote reachable + ref present + valid -> `(True, rec)` (with `rec["_sha"]`).
    2. Remote ref corrupt -> `(False, None)` (`UNMEASURED`, never masked by local copy).
    3. Remote reachable + ref absent -> check `own_local` (valid -> `(True, own_local)` with
       `_expected_sha=""`; absent or corrupt `own_local` -> `(True, None)` `NOT_FOUND`).
    4. Remote unreachable -> check `own_local` in O(1) (immune to corrupt sibling `.json`;
       valid -> `(True, own_local)` with `_expected_sha=""` so writes never downgrade to blind
       `--force` if remote recovers mid-write; absent/corrupt -> `(False, None)` `UNMEASURED`).
    """
    reachable, rec, corrupt, _detail = _read_single_remote(lane_id, remote, timeout)
    if corrupt:
        return False, None
    if reachable:
        if rec is not None:
            return True, rec
        own = _read_own_local(lane_id)
        if own is not None:
            own["_expected_sha"] = ""
            return True, own
        return True, None
    own = _read_own_local(lane_id)
    if own is not None:
        own["_expected_sha"] = ""
        return True, own
    return False, None


def ref_exists(lane_id: str, remote: Optional[str],
               timeout: float) -> Tuple[bool, bool, str]:
    """`(readable, exists, detail)` for ONE lane, in ONE round trip — the WRITE side's existence probe."""
    try:
        url = _remote_url(remote, timeout)
    except (GitError, OSError) as exc:
        return False, False, "cannot resolve remote: %s" % exc
    ref = "%s/%s" % (NS, lane_id)
    try:
        rc, out, err = _git(["ls-remote", url, ref], timeout, check=False)
    except (GitError, OSError) as exc:
        return False, False, "ls-remote %s: %s" % (ref, exc)
    if rc != 0:
        return False, False, "ls-remote %s rc=%d%s" % (ref, rc,
                                                        "" if not err.strip() else ": " + err.strip())
    present = bool(out.strip())
    return True, present, "ls-remote %s: %s" % (ref, "present" if present else "absent")


def _commit(record: Dict[str, Any], remote: Optional[str], timeout: float, *, quiet: bool,
            expected_sha: Optional[str] = None) -> Tuple[int, str]:
    """Persist (ref push + local copy) and return `(exit_code, push_detail)`.

    - On a CAS-guarded push (`expected_sha is not None`), push FIRST:
      - If pushed -> write local witness (best-effort) and return `OK (0)`.
      - If CAS-rejected (`stale info` / non-fast-forward) -> NEVER regress local witness and NEVER
        enqueue `lanes-pending/`; return `REFUSED (5)` so the caller can re-read or refuse cleanly.
      - If push failed for a non-CAS transport/remote error -> write local witness; if `local_ok`
        enqueue `lanes-pending/` and return `LOCAL_ONLY (6)`, else return `PERSIST_FAILED (7)`.
    - When `expected_sha is None` (direct non-CAS callers), write local best-effort then push.
    """
    lane_id = str(record.get("lane_id") or "")
    if expected_sha is not None:
        pushed, detail = _push(record, remote, timeout, expected_sha=expected_sha)
        if not quiet:
            sys.stderr.write("[lane-registry] %s %s: %s\n"
                             % (lane_id, record.get("state"), detail))
        if pushed:
            try:
                _write_local(record)
            except (OSError, ValueError) as exc:
                sys.stderr.write("[lane-registry] WARN could not write the local copy of %s: %s "
                                 "(the ref is the authority; continuing)\n" % (lane_id, exc))
            return OK, detail
        if _is_cas_rejection(detail):
            return REFUSED, detail
        local_ok = False
        try:
            _write_local(record)
            local_ok = True
        except (OSError, ValueError) as exc:
            sys.stderr.write("[lane-registry] WARN could not write the local copy of %s: %s "
                             "(push also failed)\n" % (lane_id, exc))
        if local_ok:
            _mark_pending(lane_id)
            return LOCAL_ONLY, detail
        return PERSIST_FAILED, detail
    local_ok = False
    try:
        _write_local(record)
        local_ok = True
    except (OSError, ValueError) as exc:
        sys.stderr.write("[lane-registry] WARN could not write the local copy of %s: %s "
                         "(the ref is the authority; continuing)\n" % (lane_id, exc))
    pushed, detail = _push(record, remote, timeout, expected_sha=None)
    if not quiet:
        sys.stderr.write("[lane-registry] %s %s: %s\n"
                         % (lane_id, record.get("state"), detail))
    if pushed:
        return OK, detail
    if local_ok:
        _mark_pending(lane_id)
        return LOCAL_ONLY, detail
    return PERSIST_FAILED, detail


def cmd_start(args: argparse.Namespace) -> int:
    now = _now()
    budget = _budget(args.budget)
    pid = args.pid if args.pid is not None else os.getppid()
    lane_id = args.lane_id or new_lane_id(args.kind, args.tag, now, pid)
    rec: Dict[str, Any] = {
        "schema": SCHEMA,
        "lane_id": lane_id,
        "state": "RUNNING",
        "host": short_host(),
        "pid": pid,
        "kind": args.kind,
        "tag": str(args.tag),
        "repo": args.repo,
        "branch": args.branch,
        "worktree": args.worktree or _safe_cwd_or_none(),
        "issue": args.issue,
        "attempt": args.attempt,
        "started_at": now,
        "heartbeat_at": now,
        "budget_s": budget,
        "lease_until": now + budget,          # I1: the ONE derivation — see _derived()
        "artifacts": [],
        "reason": None,
        "exit_code": None,
    }
    if not LANE_ID_RE.match(lane_id):
        return _die(USAGE, "start: lane id %r is not a safe ref component (want %s) — refused before "
                           "anything was written" % (lane_id, LANE_ID_RE.pattern))
    own_local = os.path.join(local_dir(), "%s.json" % lane_id)
    if os.path.exists(own_local):
        return _die(REFUSED, "start REFUSED: %s already exists in this box's own witness (%s) — pick "
                             "another id, or use `beat` if this IS that lane" % (lane_id, own_local))
    readable, exists, rdetail = ref_exists(lane_id, args.remote, args.timeout)
    if not readable and args.lane_id:
        return _die(UNMEASURED, "start REFUSED: the registry could not be read, so the id %r you supplied "
                                "cannot be checked for an existing record — NOT a missing record, and "
                                "not a reason to overwrite one (%s)" % (lane_id, rdetail))
    if not readable and not args.lane_id:
        sys.stderr.write("[lane-registry] WARN start: the registry is unreadable (%s); opening a "
                         "LOCAL-ONLY record for the generated id %s — this lane is visible on this box "
                         "only until its record can be pushed\n" % (rdetail, lane_id))
    if exists:
        return _die(REFUSED, "start REFUSED: %s already exists — pick another id, or use `beat` if this "
                             "IS that lane (%s)" % (lane_id, rdetail))
    # Always create-only CAS (`expected_sha=""`): never downgrade to blind `--force` if the remote
    # recovers between `ref_exists` and `_push` (P1 #2).
    rc, _detail = _commit(rec, args.remote, args.timeout, quiet=args.quiet, expected_sha="")
    if not args.quiet and rc in (OK, LOCAL_ONLY):
        sys.stdout.write("%s\n" % lane_id)     # only emit handle when something was actually persisted
    return rc


def cmd_beat(args: argparse.Namespace) -> int:
    for attempt in range(2):
        ok, rec = measure_existing(args.lane_id, args.remote, args.timeout)
        if not ok:
            return _die(UNMEASURED, "beat: the registry could not be read, so %r cannot be shown to exist "
                                    "(this is NOT 'not found')" % args.lane_id)
        if rec is None:
            return _die(NOT_FOUND, "beat: no record for %r — NOT a state; start it first" % args.lane_id)
        state, why = _derived(rec, _now())
        if state in TERMINAL:
            return _die(REFUSED, "beat REFUSED: %s is %s (%s) — a terminal record is final"
                        % (args.lane_id, state, why))
        expected_sha = rec.get("_sha") if "_sha" in rec else rec.get("_expected_sha")
        now = _now()
        budget = int(rec["budget_s"])
        old_lease = int(rec["lease_until"])
        rec["heartbeat_at"] = now
        rec["lease_until"] = now + budget
        rec["state"] = "RUNNING"
        if args.push or now >= old_lease - budget // 2:
            rc, detail = _commit(rec, args.remote, args.timeout, quiet=args.quiet, expected_sha=expected_sha)
            if rc != OK and expected_sha is not None and _is_cas_rejection(detail) and attempt == 0:
                continue
            return rc
        try:
            _write_local(rec)
        except (OSError, ValueError) as exc:
            sys.stderr.write("[lane-registry] WARN could not write the local copy of %s: %s\n"
                             % (rec["lane_id"], exc))
            return PERSIST_FAILED
        if not args.quiet:
            sys.stderr.write("[lane-registry] %s RUNNING: lease held locally (renews the ref at the "
                             "half-way point)\n" % rec["lane_id"])
        return OK
    return LOCAL_ONLY


def _artifacts(args: argparse.Namespace) -> List[Dict[str, str]]:
    out: List[Dict[str, str]] = []
    for raw in (args.artifact or []):
        kind, sep, value = raw.partition(":")
        if not sep or not kind.strip() or not value.strip():
            raise SystemExit(_die(USAGE, "--artifact wants <kind>:<value> (got %r)" % raw))
        out.append({"kind": kind.strip(), "value": value.strip()})
    # `getattr`, because `fail` accepts artifacts but has no `--pr`: a shared helper that reaches for
    # an attribute only one subparser declares crashes the OTHER verb (measured: `fail` died with
    # `Namespace has no attribute 'pr'` before any record was written).
    pr = getattr(args, "pr", None)
    if pr:
        out.append({"kind": "pr", "value": str(pr)})
    for sha in (getattr(args, "sha", None) or []):
        out.append({"kind": "sha", "value": sha})
    return out


def terminal_refusal(state: str, arts: Sequence[Dict[str, str]], reason: Optional[str]) -> Optional[str]:
    """The TERMINAL-RECORD guard, as a PURE function — so the guard itself can be mutation-tested.

    ⛔ `DONE` MUST NAME ITS ARTIFACTS (the brief's own acceptance criterion). A done that names nothing is
    the mirror image of the FALSE-DEATH the fleet paid for: it asserts finished, and cannot say finished
    WITH WHAT, which is the question the orchestrator actually needs answered. `ARTIFACTS` are what let a
    reader verify the end instead of trusting the word.
    ⛔ `FAILED` MUST STATE A CAUSE. "It failed" is precisely what the fleet already had; a failure whose
    reason is blank costs a full re-investigation.
    """
    if state == "DONE" and not arts:
        return ("done REFUSED: --artifact/--pr/--sha is REQUIRED — a DONE record must name what it "
                "produced (a done that names nothing is unverifiable)")
    if state == "FAILED" and not (reason or "").strip():
        return ("fail REFUSED: --reason is REQUIRED — a failure without a stated cause cannot be acted "
                "on, and 'it failed' is what the fleet already had")
    return None


def _terminal(args: argparse.Namespace, state: str, reason: Optional[str],
              exit_code: Optional[int]) -> int:
    arts = _artifacts(args)
    refusal = terminal_refusal(state, arts, reason)
    for attempt in range(2):
        ok, rec = measure_existing(args.lane_id, args.remote, args.timeout)
        if not ok:
            return _die(UNMEASURED, "%s: the registry could not be read, so %r cannot be shown to exist "
                                    "(this is NOT 'not found')" % (state.lower(), args.lane_id))
        if rec is None:
            return _die(NOT_FOUND, "%s: no record for %r" % (state.lower(), args.lane_id))
        cur, why = _derived(rec, _now())
        if cur in TERMINAL:
            return _die(REFUSED, "%s REFUSED: %s is already %s (%s) — a terminal record is final"
                        % (state.lower(), args.lane_id, cur, why))
        if refusal:
            return _die(REFUSED, refusal)
        expected_sha = rec.get("_sha") if "_sha" in rec else rec.get("_expected_sha")
        now = _now()
        rec["state"] = state
        rec["heartbeat_at"] = now
        rec["lease_until"] = now + int(rec["budget_s"])
        rec["artifacts"] = arts or rec.get("artifacts") or []
        rec["reason"] = (reason or "").strip() or None
        rec["exit_code"] = exit_code
        rec["ended_at"] = now
        rec["duration_s"] = now - int(rec["started_at"])
        rc, detail = _commit(rec, args.remote, args.timeout, quiet=args.quiet, expected_sha=expected_sha)
        if rc != OK and expected_sha is not None and _is_cas_rejection(detail) and attempt == 0:
            continue
        return rc
    return LOCAL_ONLY


def _same_terminal(a: Dict[str, Any], b: Dict[str, Any]) -> bool:
    return (a.get("state") == b.get("state")
            and a.get("exit_code") == b.get("exit_code")
            and (a.get("reason") or None) == (b.get("reason") or None)
            and (a.get("artifacts") or []) == (b.get("artifacts") or []))


def cmd_reconcile(args: argparse.Namespace) -> int:
    """Reconcile LOCAL_ONLY records in `lanes-pending/` (or all local records with `--all`) against remote.

    - Zero-network short-circuit when `lanes-pending/` is empty (preserving `cmd_beat`'s local-only
      beat economy, T19).
    - O(K) batched `ls-remote` + batched single-pass `fetch` only for K pending IDs.
    - Strict dominance lattice + `--force-with-lease` CAS: never push `RUNNING` over remote
      `DONE`/`FAILED`, never overwrite conflicting terminal records, idempotent on repeat runs.
    """
    ids_set = set()
    pdir = pending_dir()
    if os.path.isdir(pdir):
        try:
            for name in os.listdir(pdir):
                if LANE_ID_RE.match(name) and os.path.isfile(os.path.join(pdir, name)):
                    ids_set.add(name)
        except OSError as exc:
            return _die(UNMEASURED, "reconcile: cannot list %s: %s" % (pdir, exc))
    if getattr(args, "all", False):
        ldir = local_dir()
        if os.path.isdir(ldir):
            try:
                for name in os.listdir(ldir):
                    if name.endswith(".json"):
                        stem = name[:-5]
                        if LANE_ID_RE.match(stem):
                            ids_set.add(stem)
            except OSError as exc:
                return _die(UNMEASURED, "reconcile: cannot list %s: %s" % (ldir, exc))
    pending_ids = sorted(ids_set)
    if not pending_ids:
        if not args.quiet:
            sys.stdout.write("reconcile: pending=0 pushed=0 already_current=0 skipped_terminal=0 conflict=0 failed=0\n")
        return OK

    try:
        url = _remote_url(args.remote, args.timeout)
    except (GitError, OSError) as exc:
        return _die(UNMEASURED, "reconcile: cannot resolve remote: %s" % exc)

    ref_args = ["%s/%s" % (NS, lid) for lid in pending_ids]
    try:
        rc, out, err = _git(["ls-remote", url] + ref_args, args.timeout, check=False)
    except (GitError, OSError) as exc:
        return _die(UNMEASURED, "reconcile: ls-remote failed: %s" % exc)
    if rc != 0:
        return _die(UNMEASURED, "reconcile: ls-remote rc=%d%s" % (
            rc, "" if not err.strip() else ": " + _redact_text(err.strip())))

    remote_shas: Dict[str, str] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].startswith(NS + "/"):
            lid = parts[1][len(NS) + 1:]
            remote_shas[lid] = parts[0].strip()

    remote_recs: Dict[str, Optional[Dict[str, Any]]] = {}
    remote_corrupt: set = set()
    present_ids = [lid for lid in pending_ids if lid in remote_shas]
    if present_ids:
        tmp = tempfile.mkdtemp(prefix="lane-registry-rec-")
        try:
            rc, _o, ierr = _git(["-C", tmp, "init", "-q", "--bare"], args.timeout, check=False)
            if rc != 0:
                return _die(UNMEASURED, "reconcile: temp init rc=%d %s" % (rc, _redact_text(ierr.strip())))
            fetch_specs = ["+%s/%s:refs/lane-read/%s" % (NS, lid, lid) for lid in present_ids]
            rc, _o, ferr = _git(["-C", tmp, "fetch", "-q", "--no-tags", "--depth=1", url] + fetch_specs,
                                args.timeout, check=False)
            if rc != 0:
                return _die(UNMEASURED, "reconcile: fetch rc=%d %s" % (rc, _redact_text(ferr.strip())))
            for lid in present_ids:
                rc, tip_out, _terr = _git(["-C", tmp, "rev-parse", "--verify", "refs/lane-read/%s" % lid],
                                          args.timeout, check=False)
                if rc == 0 and tip_out.strip():
                    remote_shas[lid] = tip_out.strip()
                sha = remote_shas[lid]
                rc, body, _cerr = _git(["-C", tmp, "cat-file", "-p", "%s:%s" % (sha, PAYLOAD_PATH)],
                                       args.timeout, check=False)
                if rc != 0:
                    remote_corrupt.add(lid)
                    continue
                try:
                    rrec = json.loads(body)
                except ValueError:
                    remote_corrupt.add(lid)
                    continue
                if _record_problem(rrec) or rrec.get("lane_id") != lid:
                    remote_corrupt.add(lid)
                    continue
                remote_recs[lid] = rrec
        except (GitError, OSError) as exc:
            return _die(UNMEASURED, "reconcile: remote read failed: %s" % exc)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    pushed = 0
    already_current = 0
    skipped_terminal = 0
    conflict = 0
    failed = 0
    for lid in pending_ids:
        own = _read_own_local(lid)
        if own is None:
            own_path = os.path.join(local_dir(), "%s.json" % lid)
            if not os.path.exists(own_path):
                _clear_pending(lid)
                already_current += 1
            else:
                sys.stderr.write("[lane-registry] WARN reconcile: corrupt local record %s — skipping\n" % own_path)
                failed += 1
            continue
        if lid in remote_corrupt:
            sys.stderr.write("[lane-registry] WARN reconcile: remote ref %s/%s is corrupt — refusing to overwrite\n"
                             % (NS, lid))
            conflict += 1
            continue
        rsha = remote_shas.get(lid)
        if not rsha:
            ok_push, detail = _push(own, args.remote, args.timeout, expected_sha="")
            if ok_push:
                pushed += 1
            else:
                sys.stderr.write("[lane-registry] WARN reconcile: push %s failed: %s\n" % (lid, detail))
                failed += 1
            continue
        rrec = remote_recs.get(lid)
        assert rrec is not None
        rstate = rrec.get("state")
        lstate = own.get("state")
        if rstate in TERMINAL:
            if lstate not in TERMINAL:
                _clear_pending(lid)
                skipped_terminal += 1
            elif _same_terminal(own, rrec):
                _clear_pending(lid)
                already_current += 1
            else:
                sys.stderr.write("[lane-registry] WARN reconcile: conflicting terminal record for %s "
                                 "(remote=%s vs local=%s) — refusing to overwrite\n" % (lid, rstate, lstate))
                conflict += 1
            continue
        # Remote is RUNNING
        if lstate in TERMINAL or int(own["heartbeat_at"]) > int(rrec["heartbeat_at"]):
            ok_push, detail = _push(own, args.remote, args.timeout, expected_sha=rsha)
            if ok_push:
                pushed += 1
            else:
                sys.stderr.write("[lane-registry] WARN reconcile: CAS push %s failed: %s\n" % (lid, detail))
                failed += 1
        else:
            _clear_pending(lid)
            already_current += 1

    if not args.quiet:
        sys.stdout.write("reconcile: pending=%d pushed=%d already_current=%d skipped_terminal=%d conflict=%d failed=%d\n"
                         % (len(pending_ids), pushed, already_current, skipped_terminal, conflict, failed))
    if failed > 0:
        return LOCAL_ONLY
    if conflict > 0:
        return REFUSED
    return OK


def cmd_done(args: argparse.Namespace) -> int:
    return _terminal(args, "DONE", None, args.exit_code)


def cmd_fail(args: argparse.Namespace) -> int:
    return _terminal(args, "FAILED", args.reason, args.exit_code)


def collect(args: argparse.Namespace) -> Tuple[bool, str, List[Dict[str, Any]], int, Dict[str, Any], Dict[str, Any]]:
    """Shared by `list` and `show`: `(readable, detail, rows, exit_code_hint, filters_applied, extra)`.

    ⛔ THE FILTERS ARE APPLIED HERE, NOT IN `cmd_list`. They used to live only in `cmd_list`, so the MCP
    surface — which calls this — silently ignored `state`/`host`/`repo` and answered a WIDER population
    than the caller asked for, with no marker (measured: `lane.list {state:"FAILED"}` returned the DONE
    and the RUNNING lane while the CLI with the same filter returned none). One implementation, two
    surfaces, and the same answer from both.

    ⛔ AND AN UNRECOGNISED FILTER IS A USAGE ERROR, NOT A ZERO. The CLI got that from argparse `choices`;
    the MCP did not, so `lane.list {state:"BOGUS"}` (or `"RUNNING "` with a stray space) answered a
    DEFINITE `RUNNING=0` with `isError: false` — a filter-shaped false clean on the surface the owner is
    meant to use, and the exact invariant-1 violation this module exists to forbid. The check lives here
    because this is the one place both surfaces pass through.
    """
    want_state = getattr(args, "state", None)
    if want_state and str(want_state).strip().upper() not in STATES:
        return (False, "filter state %r is not one of %s" % (want_state, list(STATES)),
                [], USAGE, {}, {})
    ok, detail, records, source = read_registry(args.remote, args.timeout)
    now = _now()
    if not ok:
        return False, detail, [], UNMEASURED, {}, {"source": source}
    rows: List[Dict[str, Any]] = []
    try:
        for rec in records.values():
            state, why = _derived(rec, now)
            row = dict(rec)
            row["state"] = state
            row["state_reason"] = why
            row["age_s"] = now - int(rec["started_at"])
            row["heartbeat_age_s"] = now - int(rec["heartbeat_at"])
            rows.append(row)
    except (KeyError, TypeError, ValueError) as exc:
        # ⛔ VALIDATION SHOULD HAVE CAUGHT THIS; IF IT DID NOT, THE ANSWER IS UNMEASURED, NOT A TRACEBACK.
        # An uncaught arithmetic error used to exit 1 with empty stdout — outside the documented table.
        return False, "%s | record rendering failed: %s: %s" % (detail, type(exc).__name__, exc), \
               [], UNMEASURED, {}, {"source": source}
    rows.sort(key=lambda r: int(r.get("started_at") or 0))
    applied = {k: v for k, v in (("state", want_state),
                                 ("host", getattr(args, "host", None)),
                                 ("repo", getattr(args, "repo", None))) if v}
    extra: Dict[str, Any] = {"source": source}
    # ⛔ A FILTER THAT CANNOT MATCH IS NOT A ZERO, IT IS A BLIND SPOT — and say which. A record whose
    # `repo` was never written (an origin that does not parse to `owner/name`, a peer's older record) can
    # never satisfy `--repo`, so `--repo o/n → RUNNING=0` may mean "no such lane" or "no lane could say".
    # The count of rows that could not answer is published rather than left to the reader to assume.
    unfiltered = len(rows)
    if applied.get("state"):
        want = str(applied["state"]).strip().upper()
        rows = [r for r in rows if r["state"] == want]
        applied["state"] = want
    if applied.get("host"):
        missing = sum(1 for r in rows if not r.get("host"))
        rows = [r for r in rows if r.get("host") == applied["host"]]
        if missing:
            extra["excluded_no_host"] = missing
    if applied.get("repo"):
        missing = sum(1 for r in rows if not r.get("repo"))
        rows = [r for r in rows if r.get("repo") == applied["repo"]]
        if missing:
            extra["excluded_no_repo"] = missing
    if applied and not rows and unfiltered:
        extra["filter_matched_nothing"] = True
    return True, detail, rows, OK, applied, extra


def list_payload(detail: str, rows: List[Dict[str, Any]], applied: Dict[str, Any],
                 extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """THE payload — built ONCE, for the CLI and for the MCP server.

    ⛔ IT USED TO BE BUILT TWICE. `server.py` hand-copied this dict, and the only thing pinning the two
    copies together was `test_S11`, which compared three of the keys — so a drift in `running`/`expired`/
    `filters`/`source` shape was invisible while the copy's own docstring promised "identical shape". Two
    implementations of one answer is the duplication #3382 exists to remove; this is the one
    implementation, and the server calls it.
    """
    unfinished = [r for r in rows if r["state"] == "RUNNING"]
    expired = [r for r in rows if r["state"] == "EXPIRED"]
    extra = extra or {}
    reg_repo, reg_source = _display_registry_target()
    return {
        "measured_at": _now(),
        "source": detail,
        "readable": True,
        "coverage": coverage(str(extra.get("source") or "none")),
        "registry_repo": reg_repo,
        "registry_repo_source": reg_source,
        "schema": SCHEMA,
        "states": list(STATES),
        # ⛔ A FILTERED ANSWER IS LABELLED. `list --repo X` reporting `RUNNING=0` was indistinguishable
        # from a full-fleet measurement of zero — a filter-shaped false clean.
        "filters": applied,
        # ⛔ NAMED KEYS, NOT A SPLAT. `**extra` would silently overwrite `counts`/`lanes`/`filters`/
        # `coverage` the day a key name collides, and it is the same class of quiet shadowing that let the
        # two payload implementations drift apart in the first place.
        "excluded_no_host": extra.get("excluded_no_host", 0),
        "excluded_no_repo": extra.get("excluded_no_repo", 0),
        "filter_matched_nothing": bool(extra.get("filter_matched_nothing", False)),
        "counts": {s: sum(1 for r in rows if r["state"] == s) for s in STATES},
        "lanes": rows,
        # The two QUESTIONS the fleet could not ask tonight, answered directly and by name. Deriving
        # them here (once) rather than in each caller is what stops a caller inventing its own rule.
        "running": [{"lane_id": r["lane_id"], "kind": r.get("kind"), "tag": r.get("tag"),
                     "host": r.get("host"), "age_s": r["age_s"]} for r in unfinished],
        "expired": [{"lane_id": r["lane_id"], "kind": r.get("kind"), "tag": r.get("tag"),
                     "host": r.get("host"), "state_reason": r["state_reason"]} for r in expired],
        "oldest_unfinished": (None if not unfinished else {
            "lane_id": min(unfinished, key=lambda r: int(r.get("started_at") or 0))["lane_id"],
            "age_s": max(int(r["age_s"]) for r in unfinished),
        }),
    }


def cmd_list(args: argparse.Namespace) -> int:
    ok, detail, rows, code, applied, extra = collect(args)
    if not ok:
        if code == USAGE:
            sys.stderr.write("[lane-registry] %s\n" % detail)
            return code
        # ⛔ INVARIANT 1: unknown is not zero. `UNMEASURED(...)` on stdout AND a non-zero exit, so a
        # caller cannot read the absence of rows as "nothing is running". ⛔ AND WITH `--json` IT MUST
        # STILL BE JSON: the plain-text form made `list --json | jq` a PARSE ERROR instead of the
        # abstention — a documented "one object, the whole answer" surface that emitted a bare word.
        if args.json:
            sys.stdout.write(json.dumps({"readable": False, "unmeasured": "UNMEASURED(%s)" % detail,
                                         "source": detail}, indent=2, sort_keys=True) + "\n")
        else:
            sys.stdout.write("UNMEASURED(%s)\n" % detail)
        return code
    payload = list_payload(detail, rows, applied, extra)
    if args.json:
        sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        return OK
    c = payload["counts"]
    sys.stdout.write("lanes: RUNNING=%d DONE=%d FAILED=%d EXPIRED=%d  (%s)\n"
                     % (c["RUNNING"], c["DONE"], c["FAILED"], c["EXPIRED"], detail))
    for r in rows:
        arts = ",".join("%s:%s" % (a.get("kind"), a.get("value")) for a in (r.get("artifacts") or []))
        sys.stdout.write("  %-9s %-52s %-6s %-8s age=%-7ss %s%s\n"
                         % (r["state"], r["lane_id"], r.get("kind") or "-", r.get("tag") or "-",
                            r["age_s"], (r.get("reason") or ""),
                            (" artifacts=" + arts) if arts else ""))
    if payload["oldest_unfinished"]:
        sys.stdout.write("oldest unfinished: %s (%ds)\n"
                         % (payload["oldest_unfinished"]["lane_id"],
                            payload["oldest_unfinished"]["age_s"]))
    return OK


def cmd_show(args: argparse.Namespace) -> int:
    ok, detail, rows, code, _applied, extra = collect(args)
    if not ok:
        if code == USAGE:
            sys.stderr.write("[lane-registry] %s\n" % detail)
            return code
        if args.json:
            sys.stdout.write(json.dumps({"readable": False, "unmeasured": "UNMEASURED(%s)" % detail,
                                         "source": detail}, indent=2, sort_keys=True) + "\n")
        else:
            sys.stdout.write("UNMEASURED(%s)\n" % detail)
        return code
    for r in rows:
        if r["lane_id"] == args.lane_id:
            if args.json:
                out = dict(r)
                # ⛔ A FOUND ROW CARRIES ITS PROVENANCE TOO. A local-only read can report a lane as
                # present while every PEER lane is invisible; without this marker the caller cannot tell
                # a complete answer from a partial one.
                out["coverage"] = coverage(str(extra.get("source") or "none"))
                out["source"] = detail
                out["measured_at"] = _now()
                out["readable"] = True            # `list --json` always carries it; `show` must too
                sys.stdout.write(json.dumps(out, indent=2, sort_keys=True) + "\n")
            else:
                for k in ("lane_id", "state", "state_reason", "host", "pid", "kind", "tag", "repo",
                          "branch", "worktree", "started_at", "heartbeat_at", "heartbeat_age_s",
                          "budget_s", "lease_until", "age_s", "reason", "exit_code", "duration_s"):
                    if k in r:
                        sys.stdout.write("%-16s %s\n" % (k, r[k]))
                sys.stdout.write("%-16s %s\n" % ("artifacts", json.dumps(r.get("artifacts") or [])))
            return OK
    # ⛔ NOT-FOUND FROM A PARTIAL READ IS NOT A VERDICT. If only this box's witness answered, an absent id
    # may simply belong to a peer — so the honest answer is UNMEASURED, not "this lane never existed".
    # ⛔ AND BOTH OF THESE MUST HONOUR `--json`. They were plain text unconditionally, so `show --json`
    # — whose most common answer is NOT-FOUND — was a PARSE ERROR for every JSON consumer. Fixing `list`
    # and leaving its sibling is the same class of half-fix the list arm was written to close.
    if coverage(str(extra.get("source") or "none")) != "shared":
        msg = ("UNMEASURED(%s) — NOT-FOUND cannot be asserted from a read that did not reach the shared "
               "registry" % detail)
        if args.json:
            sys.stdout.write(json.dumps({"readable": False, "unmeasured": msg, "source": detail},
                                        indent=2, sort_keys=True) + "\n")
        else:
            sys.stdout.write(msg + "\n")
        return UNMEASURED
    if args.json:
        sys.stdout.write(json.dumps({"not_found": args.lane_id, "readable": True,
                                     "note": "NOT-FOUND is a lookup outcome, not one of the four states",
                                     "source": detail, "measured_at": _now(),
                                     "coverage": coverage(str(extra.get("source") or "none"))},
                                    indent=2, sort_keys=True) + "\n")
    else:
        sys.stdout.write("NOT-FOUND %s (a lookup outcome, not a state) — read: %s\n"
                         % (args.lane_id, detail))
    return NOT_FOUND


def _prune_ref_ts(row: Dict[str, Any]) -> int:
    """Coerced integer reference timestamp for pruning (`ended_at`/`lease_until`/`heartbeat_at`), else 0."""
    st = str(row.get("state") or "")
    if st in ("DONE", "FAILED"):
        ref_ts = row.get("ended_at") or row.get("heartbeat_at")
    else:
        ref_ts = row.get("lease_until") or row.get("heartbeat_at")
    if isinstance(ref_ts, bool):
        return 0
    if isinstance(ref_ts, float) and not math.isfinite(ref_ts):
        return 0
    try:
        ts_int = int(ref_ts) if ref_ts is not None else 0
    except (TypeError, ValueError, OverflowError):
        return 0
    return ts_int if ts_int > 0 else 0


def select_prunable(rows: Sequence[Dict[str, Any]], *, now: int, older_than_s: float,
                    states: Sequence[str] = PRUNE_ALLOWED_STATES
                    ) -> Tuple[List[Dict[str, Any]], Dict[str, int]]:
    """Select terminal/expired rows older than `older_than_s`. Never selects `RUNNING`."""
    allowed = set(states)
    if "RUNNING" in allowed or not allowed.issubset(set(PRUNE_ALLOWED_STATES)):
        raise ValueError("prune states must be a subset of %s (got %s)"
                         % (list(PRUNE_ALLOWED_STATES), list(states)))
    eligible: List[Dict[str, Any]] = []
    skipped = {"running": 0, "too_recent": 0, "state_excluded": 0, "no_timestamp": 0, "unsafe_id": 0}
    for row in rows:
        st = str(row.get("state") or "")
        if st == "RUNNING":
            skipped["running"] += 1
            continue
        if st not in allowed:
            skipped["state_excluded"] += 1
            continue
        lid = str(row.get("lane_id") or "")
        if not LANE_ID_RE.match(lid):
            skipped["unsafe_id"] += 1
            continue
        ts_int = _prune_ref_ts(row)
        if ts_int <= 0:
            skipped["no_timestamp"] += 1
            continue
        if (now - ts_int) < older_than_s:
            skipped["too_recent"] += 1
            continue
        eligible.append(row)
    return eligible, skipped


def cmd_prune(args: argparse.Namespace) -> int:
    """Prune old terminal/expired `refs/lanes/*` refs from the shared registry in bounded batches."""
    if not math.isfinite(args.older_than) or args.older_than < 0:
        return _die(USAGE, "--older-than must be a finite number >= 0 (got %r)" % args.older_than)
    if args.batch_size < 1:
        return _die(USAGE, "--batch-size must be >= 1 (got %r)" % args.batch_size)
    raw_states = [s.strip().upper() for s in str(args.states).split(",") if s.strip()]
    if not raw_states or "RUNNING" in raw_states or not set(raw_states).issubset(set(PRUNE_ALLOWED_STATES)):
        return _die(USAGE, "--states must be a non-empty subset of %s (refusing %r)"
                    % (",".join(PRUNE_ALLOWED_STATES), args.states))
    ok, detail, records, _source = read_registry(args.remote, args.timeout, allow_local_fallback=False)
    if not ok:
        msg = "UNMEASURED(%s) — refusing to prune without a readable shared registry" % detail
        if args.json:
            sys.stdout.write(json.dumps({"readable": False, "unmeasured": msg, "source": detail},
                                        indent=2, sort_keys=True) + "\n")
        else:
            sys.stdout.write(msg + "\n")
        return UNMEASURED

    now = _now()
    rows: List[Dict[str, Any]] = []
    for rec in records.values():
        state, why = _derived(rec, now)
        row = dict(rec)
        row["state"] = state
        row["state_reason"] = why
        rows.append(row)
    older_than_s = float(args.older_than) * 3600.0
    eligible, skipped = select_prunable(rows, now=now, older_than_s=older_than_s, states=raw_states)
    eligible.sort(key=lambda r: (_prune_ref_ts(r), r["lane_id"]))
    ids = [r["lane_id"] for r in eligible]
    dry_run = not bool(args.apply)
    payload: Dict[str, Any] = {
        "readable": True,
        "dry_run": dry_run,
        "measured_at": now,
        "source": detail,
        "older_than_hours": float(args.older_than),
        "states": raw_states,
        "total_refs": len(rows),
        "eligible_count": len(ids),
        "deleted_count": 0,
        "batches": 0,
        "skipped": skipped,
        "sample": ids[:20],
    }

    if dry_run or not ids:
        if args.json:
            sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        else:
            mode = "DRY-RUN" if dry_run else "PRUNE"
            sys.stdout.write("%s: %d/%d refs eligible (older_than=%.1fh states=%s); 0 deleted\n"
                             % (mode, len(ids), len(rows), args.older_than, ",".join(raw_states)))
        return OK

    repo = ""
    is_temp = False
    try:
        url = _remote_url(args.remote, args.timeout)
        repo, is_temp = _ensure_work_git()
        deleted = 0
        batches = 0
        for i in range(0, len(eligible), args.batch_size):
            chunk = eligible[i:i + args.batch_size]
            lease_args = ["--force-with-lease=%s/%s:%s" % (NS, r["lane_id"], str(r.get("_sha") or ""))
                          for r in chunk]
            refspecs = [":%s/%s" % (NS, r["lane_id"]) for r in chunk]
            rc, _o, err = _git(["-C", repo, "push", "--quiet", "--atomic"] + lease_args + [url] + refspecs,
                               args.timeout, check=False)
            if rc != 0:
                payload["deleted_count"] = deleted
                payload["batches"] = batches
                payload["error"] = "push delete batch %d rc=%d: %s" % (
                    batches + 1, rc, _redact_text(err.strip()))
                if args.json:
                    sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
                else:
                    sys.stderr.write("[lane-registry] %s\n" % payload["error"])
                return UNMEASURED
            deleted += len(chunk)
            batches += 1
            payload["deleted_count"] = deleted
            payload["batches"] = batches
        if args.json:
            sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        else:
            sys.stdout.write("PRUNE: deleted %d/%d refs in %d batch(es) (older_than=%.1fh states=%s)\n"
                             % (deleted, len(rows), batches, args.older_than, ",".join(raw_states)))
        return OK
    except (GitError, OSError) as exc:
        payload["error"] = _redact_text(str(exc))
        if args.json:
            sys.stdout.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        else:
            sys.stderr.write("[lane-registry] prune failed: %s\n" % payload["error"])
        return UNMEASURED
    finally:
        if is_temp and repo:
            shutil.rmtree(repo, ignore_errors=True)


# ── CLI ────────────────────────────────────────────────────────────────────────────────────────

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="lane_registry.py", description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="verb", required=True)

    def common(sp: argparse.ArgumentParser) -> None:
        sp.add_argument("--remote", default=None,
                        help="git remote name or URL (default: origin of the current checkout)")
        sp.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_S)
        sp.add_argument("--quiet", action="store_true")

    s = sub.add_parser("start", help="open a RUNNING record for a lane")
    common(s)
    s.add_argument("--kind", default="lane", help="lane|fix|chain|review|… (screened to [A-Za-z0-9-_])")
    s.add_argument("--tag", default="0", help="the issue/PR number or lane tag")
    s.add_argument("--lane-id", default=None, help="override the generated id (rarely right)")
    s.add_argument("--pid", type=int, default=None)
    s.add_argument("--repo", default=None, help="owner/name")
    s.add_argument("--branch", default=None)
    s.add_argument("--worktree", default=None)
    s.add_argument("--issue", type=int, default=None)
    s.add_argument("--attempt", type=int, default=1)
    s.add_argument("--budget", type=int, default=DEFAULT_BUDGET_S,
                   help="lease seconds (default %d = LANE_BACKSTOP_S)" % DEFAULT_BUDGET_S)
    s.set_defaults(func=cmd_start)

    b = sub.add_parser("beat", help="renew the lease (refuses a terminal record)")
    common(b)
    b.add_argument("--lane-id", required=True)
    b.add_argument("--push", action="store_true",
                   help="publish the renewed lease now (default: only when the lease is half spent)")
    b.set_defaults(func=cmd_beat)

    d = sub.add_parser("done", help="write the TERMINAL done record — artifacts REQUIRED")
    common(d)
    d.add_argument("--lane-id", required=True)
    d.add_argument("--artifact", action="append", metavar="KIND:VALUE")
    d.add_argument("--pr", default=None)
    d.add_argument("--sha", action="append")
    d.add_argument("--exit-code", type=int, default=None)
    d.set_defaults(func=cmd_done)

    f = sub.add_parser("fail", help="write the TERMINAL failed record — reason REQUIRED")
    common(f)
    f.add_argument("--lane-id", required=True)
    f.add_argument("--reason", required=True)
    f.add_argument("--artifact", action="append", metavar="KIND:VALUE")
    f.add_argument("--exit-code", type=int, default=None)
    f.set_defaults(func=cmd_fail)

    ls = sub.add_parser("list", help="every lane, with the four-state reading")
    common(ls)
    ls.add_argument("--json", action="store_true")
    ls.add_argument("--state", default=None,
                    # ⛔ NORMALISED, THEN CHECKED — the CLI used to reject `--state " RUNNING "` (no
                    # stdout, exit 2) while the MCP accepted the same value and answered, so the two
                    # surfaces disagreed on the very argument the shared `collect` was meant to unify.
                    type=lambda v: v.strip().upper(),
                    choices=list(STATES),
                    help="filter to one of the four states")
    ls.add_argument("--host", default=None)
    ls.add_argument("--repo", default=None)
    ls.set_defaults(func=cmd_list)

    sh = sub.add_parser("show", help="one lane")
    common(sh)
    sh.add_argument("--lane-id", required=True)
    sh.add_argument("--json", action="store_true")
    sh.set_defaults(func=cmd_show)

    rcp = sub.add_parser("reconcile", help="push pending LOCAL_ONLY lane records using CAS dominance")
    common(rcp)
    rcp.add_argument("--all", action="store_true",
                     help="sweep all local witness records (default: only lanes-pending/)")
    rcp.set_defaults(func=cmd_reconcile)

    pr = sub.add_parser("prune", help="delete old terminal/expired refs/lanes/* in bounded batches")
    common(pr)
    pr.add_argument("--older-than", type=float, default=PRUNE_DEFAULT_HOURS,
                    help="minimum age in hours since ended_at/lease_until (default %.0f = 7d)" % PRUNE_DEFAULT_HOURS)
    pr.add_argument("--states", default=",".join(PRUNE_ALLOWED_STATES),
                    help="comma-separated subset of DONE,FAILED,EXPIRED (RUNNING is always refused)")
    pr.add_argument("--batch-size", type=int, default=PRUNE_DEFAULT_BATCH,
                    help="max ref deletions per git push (default %d)" % PRUNE_DEFAULT_BATCH)
    pr.add_argument("--apply", action="store_true",
                    help="execute remote ref deletions (default is dry-run)")
    pr.add_argument("--json", action="store_true")
    pr.set_defaults(func=cmd_prune)
    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    for path in (local_dir(),):
        try:
            os.makedirs(path, exist_ok=True)
        except OSError as exc:
            if exc.errno != errno.EEXIST:
                sys.stderr.write("[lane-registry] WARN cannot create %s: %s\n" % (path, exc))
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
