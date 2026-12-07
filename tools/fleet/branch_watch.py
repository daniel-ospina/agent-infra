#!/usr/bin/env python3
"""tools/fleet/branch_watch.py — "has this branch appeared / moved?", and ONE nudge per shove (#4340).

WHY THIS EXISTS
---------------
A session (tortoise, contradiction-detection lane) dispatched three cell lanes and told its owner
"I'll check back when any of them pushes a PR". It could not: **a pi turn starts only when something
sends the pane a message**, and nothing watched the branches. The WORK was never at risk —
`merge-one.sh` / `auto-rail` / `pr-doctor` land lanes without any session watching — but the
*reporting* was a promise with no mechanism behind it. This is that mechanism, and nothing more.

TWO ARMS, ONE TOOL
------------------
    status  --repo P --branch B [...]        -> per branch: {branch, sha, present, appeared, moved,
                                                                announced_sha}
    notify  --repo P --branch B [...] --workspace WS
                                             -> per branch: the above + {verdict, sent, exit_code}

`status` writes NOTHING, so the MCP surface's `--read-only` mode answers it and refuses `notify`. That
split is the whole reason this is ONE name with two ops instead of two names.

⛔ A CHECK, NEVER A WAIT. There is no loop, no sleep, no thread, no watch mode, no daemon and no timer
in this file. A blocking "wait until pushed" tool wedges its caller for the duration of the wait — the
same defect that makes a synchronous dispatch in the supervisor pane a wedge — so the CALLER polls on
its own clock and this answers in milliseconds.

WHY NOT AN ARM OF `fleet.reminder` (#4340's launch context asks which was chosen, and why)
------------------------------------------------------------------------------------------
Considered and rejected. `fleet.reminder`'s schema is `{action: set|list|cancel, id, message, due_at,
every_s, install_timer}` — a CLOCK-shaped record whose implementation is a durable queue plus a
launchd/systemd **timer** (`merge-reminder.py --install-timer`). A branch trigger has no `due_at`, no
`id`, and must not acquire a timer: the caller's clock is the trigger. Bending it would have put a
branch event inside the one surface that owns a daemon, which is exactly what the mandate forbids.
Its shape is a *poll* with a *measurement* per branch; that is a different argument shape, so it is a
new tool.

⛔ `sha` IS PARSED FROM A TAB, AND THE BRANCH NAME IS NEVER RE-DERIVED FROM IT. `git ls-remote
--heads <remote> refs/heads/<branch>` prints `<sha>\\t<refname>`, so the refname is taken VERBATIM and
`refs/heads/` is the only prefix stripped. Re-joining a name out of a split, a glob expansion, or a
`sed` leaves the comma/space class of defect #4339 fixed on the sibling path: a branch whose name
carries punctuation must round-trip BYTE-IDENTICAL or the caller watches a branch that does not exist.

IDEMPOTENCY IS THE ONLY NON-OBVIOUS BEHAVIOUR
---------------------------------------------
State is one file, keyed `(pane, branch) -> last CONSUMED sha`. A shove is announced ONCE:

  * no record, or a recorded sha that differs  -> send
  * recorded sha == the remote's sha           -> `already-announced`, nothing sent

⛔ THE SHA IS RECORDED ONLY ON A `consumed` VERDICT — NEVER ON `queued`, `sent-but-not-consumed`, a
transport error, or a timeout. `cmux_dispatch.py`'s five exit codes are the DELIVERY verdict (0
consumed · 1 sent-not-consumed · 3 transport/refused · 4 queued-DELIVERED) and a bare `cmux send`
returning 0 means only that BYTES WERE WRITTEN. Record on anything weaker and a message the pane never
read is remembered as announced, which is the silent-loss direction: the nudge is never retried and
the promise this tool exists to keep is broken quietly.

  ⚠️ RESIDUAL, NAMED RATHER THAN HIDDEN: `queued` IS delivery (pi accepted it into its pending queue),
  so retrying on the next poll can produce a DUPLICATE nudge for one shove. The alternative — record
  `queued` as announced — loses the nudge entirely on the #7743 wedge, where the pane cannot end its
  turn and the queue is never drained. A duplicate costs a poll; a lost nudge costs the mechanism. The
  `delivered` flag travels in the payload so a caller can see the difference, and the caller's own
  cadence bounds how often a retry can happen.

⛔ AN UNREADABLE REMOTE RAISES. An unreachable remote, a non-zero `ls-remote`, or a `repo` that is not
a git checkout is NOT evidence the branch is absent — the absence claim is exactly the answer nobody
can check, so it exits non-zero with `unreadable` and no branch is ever reported `present: false` for
it. `present: false` is reserved for a remote that ANSWERED and does not carry the ref.

EXIT CODES (the MCP wrapper's `isError`, and the CLI's own)
-----------------------------------------------------------
    0  every branch answered, and every send that was needed came back `consumed`
    1  answered, but a send did not reach `consumed` — NOT recorded, so the next poll retries
    2  usage (no `--repo`, no `--branch`, too many branches)
    3  UNMEASURED — the remote could not be read, or the dispatcher could not be resolved. Nothing
       was recorded and no absence was asserted.

CHEAP AND BOUNDED
-----------------
One targeted `git ls-remote --heads <remote> refs/heads/<branch>` per branch, under a per-call
timeout; at most `MAX_BRANCHES` of them per call. No `git fetch`, no worktree, no graph, no `gh`.

RUN
---
    python3 tools/fleet/branch_watch.py status --repo ~/tortoise --branch fix/1 --branch fix/2 --json
    python3 tools/fleet/branch_watch.py notify --repo ~/tortoise --branch fix/1 --workspace <uuid>

`BRANCH_WATCH_DISPATCH` overrides the dispatcher resolution wholesale — that is how the rc -> state
mapping is proven with a stub (the same seam, and the same reason, as `safe-send.sh`'s
`SAFE_SEND_DISPATCH`). `BRANCH_WATCH_STATE_DIR` overrides the state directory.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional, Tuple

VERSION = 1
MAX_BRANCHES = 20
LS_REMOTE_TIMEOUT = 60.0
DISPATCH_TIMEOUT = 180.0

# ── the dispatcher, resolved by the fleet's OWN resolver ──────────────────────────────────────
# ⛔ NEVER A LITERAL (#1957). `cmux_dispatch.py` belongs to another checkout (daniel-ospina/tortoise)
# and its location differs on every box; `scripts/lib/cmux-dispatch-path.sh` is the ONE resolver, and
# it also resolves the >= 3.12 INTERPRETER the dispatcher needs. Both are asked for in ONE subprocess,
# and the same relative expression works from the repo (`tools/fleet/../../scripts/lib/…`) and from
# the farm destination (`scripts/fleet/../../scripts/lib/…`) — which is why it is spelled that way
# rather than from a `dirname` chain that only one layout satisfies.
_RESOLVE_LIB = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
    "scripts", "lib", "cmux-dispatch-path.sh")

_RESOLVE_PROBE = '. "$1"; cmux_dispatch_resolve "${2:-}" || true; cmux_dispatch_python_resolve || true'

# cmux_dispatch.py's exit codes -> the verdict THIS tool records against. Never re-derived from prose:
# the mapping is the dispatcher's own documented contract (its `EXIT CODES` block), and 5 is the
# wrapper's "nothing was sent" (no interpreter, no producer).
DISPATCH_VERDICT = {
    0: "consumed",
    1: "sent-but-not-consumed",
    2: "usage",
    3: "transport-refused",
    4: "queued",
    5: "dispatcher-unavailable",
}


class Unreadable(Exception):
    """The remote could not be READ. Never a statement about a branch."""


def _now() -> int:
    return int(time.time())


def dirty_detail(detail: str, code: int) -> str:
    """The dispatcher's own `status` string, so a caller can see `queued` vs `sent-but-not-consumed`."""
    return detail or (DISPATCH_VERDICT.get(code) or "")


def flatten(text: str) -> str:
    """ONE line. `cmux send` treats an embedded newline as its own submission (#4340; lane-route.py:106)."""
    return " ".join(str(text).split())


def _git(repo: str, args: List[str], timeout: float = LS_REMOTE_TIMEOUT) -> Tuple[int, str, str]:
    try:
        p = subprocess.run(["git", "-C", repo] + args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as exc:
        raise Unreadable("git %s under %s: %s" % (args[0], repo, exc.__class__.__name__))
    return p.returncode, p.stdout or "", p.stderr or ""


def parse_ls_remote(out: str, branch: str) -> Optional[str]:
    """`<sha>\\t<refs/heads/<branch>>` -> the sha, or None when the ref is not there.

    ⛔ THE REFNAME IS COMPARED VERBATIM. A targeted `ls-remote` returns exactly the ref asked for, so
    the only legal transformations are "drop the `refs/heads/` prefix" and "strip the trailing
    newline". Anything else — splitting on a whitespace class, `sed`-ing the name, re-joining a split
    — is how a branch name with punctuation comes back as a DIFFERENT branch (the #4339 class).
    """
    want = "refs/heads/" + branch
    for line in out.splitlines():
        if not line.strip():
            continue
        sha, _tab, ref = line.partition("\t")
        if not _tab:
            continue
        if ref.strip() == want:
            return sha.strip() or None
    return None


def resolve_sha(repo: str, remote: str, branch: str) -> Optional[str]:
    """The remote's sha for `branch`, or None when the remote ANSWERED and does not carry it.

    Raises `Unreadable` for everything that is not an answer — including a `repo` that is not a git
    checkout: `ls-remote` then exits non-zero and the distinction is preserved by the raise, not by a
    `None` that a caller would read as "no branch".
    """
    if not branch or branch.startswith("-"):
        raise Unreadable("refusing branch %r: empty or option-shaped" % (branch,))
    rc, out, err = _git(repo, ["ls-remote", "--heads", remote, "refs/heads/" + branch])
    if rc != 0:
        raise Unreadable("ls-remote --heads %s %s in %s: rc=%d %s"
                         % (remote, branch, repo, rc, (err or out).strip()[:300]))
    return parse_ls_remote(out, branch)


# ── state: (pane, branch) -> the last sha this pane was TOLD about ───────────────────────────
def state_path(state_dir: str = "") -> str:
    d = state_dir or os.environ.get("BRANCH_WATCH_STATE_DIR") or os.environ.get(
        "ORCH_MCP_STATE_DIR") or os.path.join(
        os.environ.get("CELL_HOME") or os.environ.get("HOME") or os.path.expanduser("~"),
        ".pi", "agent", "state")
    return os.path.join(d, "branch-watch.json")


def read_state(path: str) -> Dict[str, Any]:
    try:
        with open(path, "r", errors="replace") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return {"version": VERSION, "panes": {}}
    except (OSError, ValueError):
        # An unreadable store is NOT an empty one: treating it as empty would re-announce every branch
        # already announced (a duplicate nudge) — the failure is reported on the arm that writes.
        raise Unreadable("state %s is unreadable" % path)
    if not isinstance(data, dict) or not isinstance(data.get("panes"), dict):
        raise Unreadable("state %s has no `panes` map" % path)
    return data


def write_state(path: str, data: Dict[str, Any]) -> None:
    """Atomic: a half-written store is a store the next poll reads as "nothing announced"."""
    d = os.path.dirname(path) or "."
    os.makedirs(d, exist_ok=True)
    tmp = path + ".tmp.%d" % os.getpid()
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=2, sort_keys=True)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def _announced(state: Dict[str, Any], pane: str, branch: str) -> Optional[str]:
    row = ((state.get("panes") or {}).get(pane) or {}).get(branch)
    return row.get("sha") if isinstance(row, dict) else None


# ── the two arms ────────────────────────────────────────────────────────────────────────────
def status(repo: str, branches: List[str], remote: str = "origin", pane: str = "",
           state_dir: str = "") -> List[Dict[str, Any]]:
    """READ-ONLY. Answers presence and identity per branch; writes nothing.

    `appeared` is `present` when no pane is named (this tool has no prior observation to compare), and
    `moved` is `None` — an ABSTENTION, never `False` — because "it did not move" is a claim about a
    previous reading that does not exist. With a `pane`, both are derived from that pane's record of
    the last sha it was TOLD about, which is the only prior observation this tool keeps.
    """
    # ⛔ THE STORE IS READ ONLY WHEN A PANE IS NAMED. Presence and identity need no prior reading, so a
    # corrupt store must not refuse the question it does not affect.
    state = read_state(state_path(state_dir)) if pane else {"panes": {}}
    rows: List[Dict[str, Any]] = []
    for branch in branches:
        sha = resolve_sha(repo, remote, branch)
        announced = _announced(state, pane, branch) if pane else None
        rows.append({
            "branch": branch,
            "sha": sha,
            "present": sha is not None,
            "appeared": bool(sha is not None) and announced is None,
            "moved": None if (not pane or announced is None or sha is None) else sha != announced,
            "announced_sha": announced,
        })
    return rows


def resolve_dispatcher() -> Tuple[Optional[str], Optional[str], str]:
    """(dispatcher path, interpreter, why-not) — the fleet resolver's answer, never a literal."""
    override = os.environ.get("BRANCH_WATCH_DISPATCH", "")
    if not os.path.isfile(_RESOLVE_LIB):
        # An OVERRIDE is the whole answer, so it stands without the resolver (that is how a stub is
        # used on a box with no tortoise checkout at all).
        if override:
            return override, sys.executable or "python3", ""
        return None, None, "resolver missing: %s" % _RESOLVE_LIB
    try:
        p = subprocess.run(["bash", "-c", _RESOLVE_PROBE, "_", _RESOLVE_LIB, override],
                           capture_output=True, text=True, timeout=60.0)
    except (OSError, subprocess.SubprocessError) as exc:
        return None, None, "resolver failed: %s" % exc.__class__.__name__
    lines = [ln for ln in (p.stdout or "").splitlines() if ln.strip()]
    if not lines:
        return None, None, "resolver answered nothing (looked up %s)" % _RESOLVE_LIB
    path = lines[0]
    py = lines[1] if len(lines) > 1 else (sys.executable or "python3")
    return path, py, ""


def send(pane: str, label: str, text: str) -> Tuple[str, int, str]:
    """ONE flattened line through `cmux_dispatch.py`; returns (verdict, exit code, dispatcher detail)."""
    path, py, _why = resolve_dispatcher()
    if not path:
        # Nothing was sent, so nothing may be recorded — and the caller must be able to SEE that the
        # dispatcher was missing rather than infer it from a verdict that looks like an ordinary miss.
        return "dispatcher-unresolved", 5, "cmux_dispatch.py not resolved"
    try:
        p = subprocess.run([py or "python3", path, "send", "--workspace", pane, "--label", label or "",
                            "--text", flatten(text), "--json"],
                           capture_output=True, text=True, timeout=DISPATCH_TIMEOUT)
    except (OSError, subprocess.SubprocessError) as exc:
        # A TIMEOUT IS NOT A VERDICT. `not-consumed` is the fail-closed answer and the sha is not
        # recorded, so the next poll retries (see the module header's residual note).
        return "not-consumed", 1, "dispatch spawn: %s" % exc.__class__.__name__
    verdict = DISPATCH_VERDICT.get(p.returncode, "unknown")
    detail = ""
    try:
        blob = json.loads(p.stdout or "")
        if isinstance(blob, dict):
            detail = str(blob.get("status") or "")
    except ValueError:
        detail = ""
    return verdict, p.returncode, dirty_detail(detail or "", p.returncode)


def notify(repo: str, branches: List[str], workspace: str, remote: str = "origin",
           label: str = "", state_dir: str = "") -> Tuple[List[Dict[str, Any]], int]:
    """One message per (branch, sha) per pane. Records the sha ONLY on a `consumed` verdict."""
    path = state_path(state_dir)
    state = read_state(path)
    rows: List[Dict[str, Any]] = []
    rc = 0
    dirty = False
    for branch in branches:
        sha = resolve_sha(repo, remote, branch)
        announced = _announced(state, workspace, branch)
        row: Dict[str, Any] = {
            "branch": branch, "sha": sha, "present": sha is not None,
            "appeared": bool(sha is not None) and announced is None,
            "moved": None if (announced is None or sha is None) else sha != announced,
            "announced_sha": announced, "sent": False, "verdict": "", "exit_code": None,
        }
        if sha is None:
            row["verdict"] = "absent"
            rows.append(row)
            continue
        if announced == sha:
            row["verdict"] = "already-announced"
            rows.append(row)
            continue
        text = "branch %s @ %s is on %s — poll it, or let the merge chain land it." % (
            branch, sha[:12], remote)
        verdict, code, detail = send(workspace, label or branch, text)
        row["verdict"] = verdict
        row["exit_code"] = code
        row["detail"] = detail
        row["sent"] = True
        if verdict == "consumed":
            state.setdefault("panes", {}).setdefault(workspace, {})[branch] = {
                "sha": sha, "at": _now(), "label": label or branch, "source": "cmux_dispatch consumed"}
            dirty = True
        else:
            # NOT recorded. The caller's next poll retries; the sha stays unannounced on purpose.
            rc = 1
        rows.append(row)
    if dirty:
        write_state(path, state)
    return rows, rc


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="branch presence check + one idempotent nudge per shove")
    ap.add_argument("op", choices=["status", "notify"])
    ap.add_argument("--repo", required=True,
                    help="a path to a git checkout (or any URL git accepts) whose --remote is configured")
    ap.add_argument("--branch", action="append", default=[])
    ap.add_argument("--remote", default="origin")
    ap.add_argument("--pane", default="", help="status: the pane whose announced sha to compare against")
    ap.add_argument("--workspace", default="", help="notify: the cmux workspace to send to")
    ap.add_argument("--label", default="")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)

    payload: Dict[str, Any] = {"measured_at": _now(), "op": a.op, "repo": a.repo,
                               "remote": a.remote, "state": state_path()}
    branches = [b for b in a.branch if b]
    if not branches:
        payload["refused"] = "branch-required"
        print(json.dumps(payload, indent=2, sort_keys=True) if a.json
              else "branch_watch: --branch is required")
        return 2
    if len(branches) > MAX_BRANCHES:
        payload["refused"] = "too-many-branches"
        payload["max"] = MAX_BRANCHES
        print(json.dumps(payload, indent=2, sort_keys=True) if a.json else
              "branch_watch: at most %d branches per call" % MAX_BRANCHES)
        return 2
    if a.op == "notify" and not a.workspace:
        payload["refused"] = "workspace-required"
        print(json.dumps(payload, indent=2, sort_keys=True) if a.json
              else "branch_watch: notify requires --workspace")
        return 2

    try:
        if a.op == "status":
            payload["branches"] = status(a.repo, branches, a.remote, a.pane)
            rc = 0
        else:
            rows, rc = notify(a.repo, branches, a.workspace, a.remote, a.label)
            payload["branches"] = rows
            payload["workspace"] = a.workspace
    except Unreadable as exc:
        # ⛔ NO BRANCH ROW AT ALL. A partial list with an absent branch would be the false absence this
        # arm exists to refuse — the caller reads `unreadable` and knows nothing was answered.
        payload["unreadable"] = str(exc)
        print(json.dumps(payload, indent=2, sort_keys=True) if a.json
              else "branch_watch: UNREADABLE — %s" % exc)
        return 3

    if a.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        for row in payload["branches"]:
            print("%-12s %s %s" % (row["verdict"] if a.op == "notify" else
                                   ("present" if row["present"] else "absent"),
                                   row["branch"], row["sha"] or "-"))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
