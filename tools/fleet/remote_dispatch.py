#!/usr/bin/env python3
"""remote_dispatch.py — dispatch a lane onto a cmux cloud cell (agent-infra#4386).

This is the TRACKED host-side CLI that `mcp-servers/orchestrator` wraps for
`lane.dispatch(box=...)`. It is deliberately a repo CLI rather than logic living inside the MCP server:
the server's own invariant 5 (`WRAPPED`) requires every tool to wrap a tracked implementation whose
hash is pinned at startup, so a cloud-cell dispatch path that existed only in the server could drift
silently from the cell-side receiver.

THE SHAPE, AND WHY EACH PIECE EXISTS
────────────────────────────────────
* **No shell string anywhere.** Every `cmux vm exec` is an argv list ending in
  `-- bash <receiver> <subcommand> …`. Caller data only ever occupies a validated argv SLOT, never a
  token a shell re-parses — the OpenBSD `sshd(8)` forced-command bastion pattern. The alternative
  (`sh -c "cd … && …"`) is a shell-injection surface with an allowlist that cannot survive `sh`.
* **Four read-mostly phases, one mutating phase.** `probe` (capability + protocol handshake), then the
  brief transfer (`stage-chunk`* + `stage`), then `launch` — the ONLY non-idempotent call — then a
  SEPARATE `verify` after `launch`'s exec has closed.
* **`AMBIGUOUS` is a first-class answer.** A transport error, a timeout, or an unparseable answer on
  `launch` does not mean "nothing started": it means the answer is unknown. Retrying a non-idempotent
  launch blind is how one request becomes two lanes, so it is not retried here — the caller gets
  `outcome: AMBIGUOUS`, `retry_safe: false`, a minted `dispatch_id`, and the exact `verify` command
  that will settle it.
* **Exit 75 is not a verdict.** `nonblocking-dispatch.sh` multiplexes early gate refusals and non-gate
  start failures onto 75 and `#3161` pins that contract, so this CLI keeps it and DISAMBIGUATES:
  the worker's own `$O/bg/<name>.rc` plus `not agent_ran` (`[timeout] agent pid=` absent from the log)
  separates a shim refusal from a real agent that exited 75.
* **Every phase has its own wall budget**, and a monotonic `--deadline-s` guards the ONE call that
  cannot be taken back: `launch` is only attempted when at least `settle_s + 115 s` remain.

Python 3.9+, standard library only. No third-party dependency, no `requests`, no `cmux` import.
"""
from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time

# ── the canonical refusal vocabulary ────────────────────────────────────────────────────────────
# ⛔ KEPT BYTE-IDENTICAL WITH `mcp-servers/orchestrator/server.py::DISPATCH_REFUSALS`, and a parity test
# (`test_server.py`) reads BOTH and the five shell DECLARERS and asserts exact key equality. A code that
# exists in one and not the other is how a caller gets `None` where it expected a typed name.
DISPATCH_REFUSALS = {
    2: "usage",
    71: "capability-refused",
    72: "repo-target-refused",
    73: "fork-refused",
    74: "land-backlog",
    75: "load-ceiling",
    76: "capacity-refused",
    77: "disk-headroom",
    78: "cannot-verify",
    80: "brief-refused",
    81: "memory-refused",
    82: "key-refused",
    83: "harness-skew",
    84: "pi-gate-memory-refused",
    85: "stale-checkout",
    86: "not-a-pr",
    87: "network-refused",
}

# ── the link-refusal transport contract ─────────────────────────────────────────────────────────
# ⛔ ALSO MIRRORED FROM `server.py`, AND PINNED BY THE SAME PARITY TEST. A link refusal is a CHANNEL
# fact: the peer never ran the command, so the rc belongs to the transport. `#2345` measured the same
# `cmux: link to '<peer>' exited` line both when this box's pairing refused a healthy peer and when the
# peer had nothing listening, so neither class may tell the caller the peer is fine.
LINK_REFUSAL_CLASSES = (
    # FIRST MATCH WINS, AND THE ORDER IS LOAD-BEARING: a refusal can carry both the transport's link
    # line and the client's own words, and the transport's line is the one that names the PEER.
    ("daemon-binary-absent",
     re.compile(r"^(?:cmux: )?cmux-tui daemon binary not found at (?P<path>\S+)", re.M)),
    ("link-refused", re.compile(r"^cmux: link to ['\"](?P<peer>[^'\"]+)['\"] exited", re.M)),
    ("no-known-daemon", re.compile(r"^cmux-tui: no known daemon matches this route", re.M)),
)
LINK_REFUSAL_DETAIL = {
    "link-refused":
        "the client could not open the link to this peer, and TWO measured causes print this identical "
        "line: this box's route/identity pairing refused it (`vm exec` never spends the `--carrier` mode "
        "that does connect), or the peer has nothing accepting on its link port. This surface cannot tell "
        "them apart — probe the peer's `:1337` from the CALLING box to separate them (agent-infra#2345). "
        "The command itself was never run, so the rc is the transport's either way",
    "no-known-daemon":
        "this box's registry holds no daemon for this route: no pairing. Measured BOTH when the route was "
        "never paired AND when the peer's daemon is not listening at all (`:1337` closed, "
        "agent-infra#2345) — the line does not distinguish them, so probe the peer's `:1337` from the "
        "CALLING box before concluding which. The command was never run",
    "daemon-binary-absent":
        "THIS box has no usable cmux-tui, so every peer refuses — the remedy is on the calling box, "
        "not on the peer (agent-infra#3195)",
}
PEER_LOG_RE = re.compile(r"(?P<path>(?:~|/)[^\s]*peer-links/[^\s]+)")

# ── bounds. Every one of these is a resource the CELL pays for, on the box that is already the
# constrained one, so each is enforced on both sides of the wire. ─────────────────────────────
BRIEF_MAX_BYTES = 2_000_000
# 2800 base64 chars per chunk keeps every `cmux vm exec` argv under the ~4 KB socket-drop threshold
# measured in agent-infra#4721 (3500 succeeded 5/5; 5000 failed 2/5). `CHUNK_MAX_COUNT` stays 64 so
# older RECV_PROTOCOL_VERSION=1 cells (their `stage-chunk` enforces `total <= 64`, seq 0..63) remain
# compatible; the wire ceiling is 64 x 2800 = 179,200 base64 chars (~134 KB gzipped, roughly 500-650 KB
# of prose). A larger brief is refused before any chunk crosses the wire, naming that ceiling.
CHUNK_MAX_CHARS = 2_800
CHUNK_MAX_COUNT = 64
# ⛔ THE BRIEF CAP AND THE WIRE BOUND ARE TWO DIFFERENT NUMBERS, AND THEY DO NOT MEET. `BRIEF_MAX_BYTES`
# is the CELL's decompression cap (the receiver refuses anything larger once expanded). The wire bound is
# `CHUNK_MAX_CHARS * CHUNK_MAX_COUNT` base64 characters, and base64 inflates by 4/3 — so the largest
# incompressible brief that can actually be CARRIED is about 134 KB. An incompressible brief between
# that and the 2 MB cap used to be refused with a message blaming the chunk COUNT ("needs 67 chunks;
# the cap is 64"), which names the wrong limit and sends a caller to shrink a brief that already
# satisfies the documented cap. The transfer ceiling is therefore stated, named, and checked FIRST.
BRIEF_MAX_TRANSFER_CHARS = CHUNK_MAX_CHARS * CHUNK_MAX_COUNT
BRIEF_MAX_TRANSFER_BYTES = (BRIEF_MAX_TRANSFER_CHARS // 4) * 3
# Bounded retry for the IDEMPOTENT `stage-chunk` only (the receiver atomically overwrites the same
# per-seq file). `launch` is never retried; it stays AMBIGUOUS on a channel error.
STAGE_CHUNK_MAX_ATTEMPTS = 3
STAGE_CHUNK_RETRY_BACKOFF_S = 0.25
CHANNEL_ERROR_STDERR_MAX_CHARS = 200
DEFAULT_SETTLE_S = 5
DEFAULT_DEADLINE_S = 360

# per-phase `cmux vm exec --timeout` budgets (seconds). `stage` is the big one (a worktree provision
# runs `git worktree add` under a disk gate); `launch` is sized from settle_s inside `_dispatch_flow`.
PHASE_TIMEOUT_PROBE = 30
PHASE_TIMEOUT_CHUNK = 30
PHASE_TIMEOUT_STAGE = 90
PHASE_TIMEOUT_VERIFY = 30
LAUNCH_TAIL_S = 80        # the cell's own poll bound is settle_s + 45; this leaves the margin
PRE_LAUNCH_RESERVE_S = 115  # settle_s + 80 (launch) + 30 (verify) + 5 margin

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2
EXIT_PRE_LAUNCH = 3      # channel/box problems that provably started nothing
EXIT_AMBIGUOUS = 4       # the launch may or may not have happened — never retry blind
EXIT_REFUSED = 5         # a typed refusal that provably started nothing
EXIT_FINAL = 6           # reserved: terminal-but-unclassified

# ⛔ THE RECEIVER'S LOCATION IS COMPUTED ON THE CELL, NEVER SPELLED HERE. A literal path in this file
# would be a second source of truth for where the farm puts a script, and it would bake one cell's
# account home into every other box. `probe` is tried at a constant conventional path first (fast path);
# only when that is absent does the constant `CONST_LOCATE` program below run, and it CHECKS OWNERSHIP
# of the file and of every ancestor directory before printing a path.
RECV_BASENAME = "cell-dispatch-recv.sh"

CONST_LOCATE = (
    "import os,pwd,stat,sys\n"
    "def own(p):\n"
    "    try: st=os.lstat(p)\n"
    "    except OSError: return None\n"
    "    return st\n"
    "def chain_ok(home,p):\n"
    "    cur=os.path.dirname(p)\n"
    "    edges=[]\n"
    "    while cur and len(cur)>=len(home):\n"
    "        edges.append(cur)\n"
    "        if cur==home: break\n"
    "        nxt=os.path.dirname(cur)\n"
    "        if nxt==cur: break\n"
    "        cur=nxt\n"
    "    if not edges or edges[-1]!=home: return False\n"
    "    for e in edges:\n"
    "        st=own(e)\n"
    "        if st is None or not stat.S_ISDIR(st.st_mode): return False\n"
    "        if st.st_uid!=os.getuid(): return False\n"
    "        if (st.st_mode & 0o022)!=0: return False\n"
    "    return True\n"
    "# CELL_HOME IS AUTHORITATIVE WHEN SET (#4480). The canonical derivation (scripts/lib/cell-home.sh,\n"
    "# rule 1) already says an explicit override ALWAYS WINS: a cell has ONE home, the durable account\n"
    "# home, and CELL_HOME is that home's declared override -- '/tmp/cell-home' is the LEGACY volatile\n"
    "# home, so 'cells run HOME=/tmp/cell-home' is NOT the premise here. Two measured consequences of\n"
    "# the old order (passwd home first):\n"
    "#   (1) a cell whose CELL_HOME differed from its account home resolved the account home's script;\n"
    "#   (2) every hermetic fixture that set CELL_HOME resolved the host's script, so the test that pins\n"
    "#       the refusal classes went red on main.\n"
    "# So there is NO fallback while CELL_HOME is set -- a fallback re-introduces both. A refusal is the\n"
    "# correct answer there: the caller's message says to farm the harness onto the cell. chain_ok (ABOVE)\n"
    "# is unchanged. ASCII ONLY: this program travels as an argv element to a cell python whose locale\n"
    "# the host does not control, so one non-ASCII byte can fail to decode and read as 'not found'.\n"
    "homes=[]\n"
    "ch=os.environ.get('CELL_HOME')\n"
    "if ch:\n"
    "    homes.append(ch)\n"
    "else:\n"
    "    try: homes.append(pwd.getpwuid(os.getuid()).pw_dir)\n"
    "    except Exception: pass\n"
    "seen=set()\n"
    "for home in homes:\n"
    "    if not home or not os.path.isabs(home) or home=='/' or home in seen: continue\n"
    "    seen.add(home)\n"
    "    # NORMALISE before use (#4480 review, P1): chain_ok compares its walked ancestors against\n"
    "    # `home` as STRINGS while os.path.join() collapses a redundant trailing separator, so a\n"
    "    # CELL_HOME ending in '/' (or '//') could never reach equality and the only candidate was\n"
    "    # dropped -- a false 'receiver-not-found' on a healthy cell. The old passwd-home-first order\n"
    "    # masked this because that candidate never carries a trailing separator.\n"
    "    home=os.path.normpath(home)\n"
    "    p=os.path.join(home,'.pi','agent','scripts','%s')\n"
    "    st=own(p)\n"
    "    if st is None or not stat.S_ISREG(st.st_mode): continue\n"
    "    if st.st_uid!=os.getuid(): continue\n"
    "    if (st.st_mode & 0o022)!=0: continue\n"
    "    if not chain_ok(home,p): continue\n"
    "    sys.stdout.write(p+'\\n')\n"
    "    break\n"
) % RECV_BASENAME

# The path the FAST probe tries first. It is not a trust decision (the cell verifies its own script by
# executing it); it is the conventional farm destination, kept here so a healthy cell costs one exec.
FAST_RECV_PATH = "~/.pi/agent/scripts/" + RECV_BASENAME


# ── the receiver's outcome vocabulary, and how each one is CLASSIFIED ──────────────────────────
# ⛔ THIS IS ONE TABLE, AND IT EXISTS BECAUSE THE CLASS KEPT RECURRING. Two review cycles each found an
# outcome the receiver can answer that the host did not classify (`kind`'s argparse usage, then
# `worktree-path-missing`), and an unclassified outcome falls through to `AMBIGUOUS / retry_safe: false`
# — a false claim about the world that also tells the caller not to retry a one-line fix. `_classify`
# now reads THESE sets instead of inline tuples, and a test parses the receiver's own `s:outcome "…"`
# literals and asserts every one of them appears here (or in the two terminally-handled names below).
# Adding a receiver outcome without classifying it therefore reds the suite.
LAUNCH_REFUSALS = frozenset({
    "usage", "lane-already-running", "detach-unavailable", "key-refused", "cannot-verify",
    "branch-exists", "branch-existence-unmeasured", "disk-headroom", "repo-checkout-not-found",
    "repo-target-refused", "worktree-path-exists", "worktree-path-missing",
    "cannot-reuse-primary-checkout", "reuse-branch-not-found",
    "brief-checksum-mismatch", "brief-too-large",
    # `t3-lane-dispatch.sh` launch refusal outcomes emitted by `cell-dispatch-recv.sh launch --surface t3`.
    "brief-refused", "load-ceiling", "memory-refused", "t3-unavailable", "t3-launch-failed",
    # `probe`/`stage` can answer these two as well; both are pre-mutation refusals.
    "cell-skew", "repo-target-refused",
})
# Outcomes `launch` answers that are handled by name in `_classify` rather than by the refusal set.
LAUNCH_TERMINAL = frozenset({"launched", "dispatch_poll_timeout"})
# Outcomes the OTHER subcommands answer, listed so the parity test can see them deliberately.
OTHER_SUBCOMMAND_OUTCOMES = frozenset({
    "chunk-stored", "staged", "supervised", "run-live", "run-terminal", "inconclusive",
})


class Refusal(Exception):
    """A typed, pre-launch refusal: nothing was started, and the caller may retry after a fix."""

    def __init__(self, code: int, outcome: str, detail: str, **extra):
        Exception.__init__(self, detail)
        self.code = code
        self.outcome = outcome
        self.detail = detail
        self.extra = extra


# ── subprocess ─────────────────────────────────────────────────────────────────────────────────

def _run(argv, timeout):
    """Run argv with a wall bound. Never raises: a transport failure is an answer, not an exception."""
    started = time.time()
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"rc": None, "stdout": "", "stderr": "", "timed_out": True,
                "seconds": time.time() - started, "error": None}
    except (OSError, ValueError) as exc:
        return {"rc": None, "stdout": "", "stderr": "", "timed_out": False,
                "seconds": time.time() - started,
                "error": "%s: %s" % (type(exc).__name__, exc)}
    return {
        "rc": proc.returncode,
        "stdout": proc.stdout.decode("utf-8", "replace"),
        "stderr": proc.stderr.decode("utf-8", "replace"),
        "timed_out": False,
        "seconds": time.time() - started,
        "error": None,
    }


def _cmux():
    for seam in ("REMOTE_DISPATCH_CMUX", "ORCH_MCP_CMUX"):
        val = os.environ.get(seam)
        if val:
            return val
    return shutil.which("cmux")


def _link_refusal(rc, stdout, stderr):
    """Classify a `cmux vm exec` LINK REFUSAL, or None when the transport ran something.

    ⛔ `rc == 0` IS CHECKED TOO. `#2345` measured the transport exiting 0 while refusing the link, so a
    caller that branched on `rc` read a refusal as success. The `fail_open` flag is how that payload
    says so out loud.
    """
    text = "\n".join(part for part in (stderr or "", stdout or "") if part)
    if not text:
        return None
    for klass, rx in LINK_REFUSAL_CLASSES:
        match = rx.search(text)
        if not match:
            continue
        out = {
            "channel_refused": klass,
            "outcome": "CHANNEL-REFUSED",
            "refusal": text[match.start():].splitlines()[0].strip()[:300],
            "refusal_detail": LINK_REFUSAL_DETAIL[klass],
        }
        groups = match.groupdict()
        if groups.get("peer"):
            out["peer"] = groups["peer"]
        if groups.get("path"):
            out["binary_path"] = groups["path"]
        log = PEER_LOG_RE.search(text[match.start():].splitlines()[0])
        if log:
            out["peer_log"] = log.group("path")
        if rc == 0:
            out["fail_open"] = ("the transport exited 0 while refusing the link — a caller that checks "
                                "only `rc` reads this as success (agent-infra#2345)")
        return out
    return None


def _vm_exec(cmux, vm_id, argv, timeout):
    """One `cmux vm exec` with the link-refusal classification applied to EVERY answer."""
    ran = _run([cmux, "vm", "exec", "--timeout", str(timeout), vm_id, "--"] + list(argv), timeout + 30)
    refusal = _link_refusal(ran["rc"], ran["stdout"], ran["stderr"])
    ran["link_refusal"] = refusal
    return ran


# ── box resolution ─────────────────────────────────────────────────────────────────────────────

_VALID_BOX = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
# Status words a `cmux vm ls` row contains. They are NEVER a box name: a resolution that matched
# `running` would address a box called "running" and fail with an opaque transport error.
_STATUS_WORDS = frozenset({"running", "reachable", "linked", "stopped", "starting", "paused",
                           "unknown", "name", "vm", "id", "label", "state", "-"})


def valid_box(value):
    return bool(_VALID_BOX.match(value or ""))


def _resolve_box(cmux, box, timeout=45):
    """LABEL → VM NAME, HARDENED AND FAIL-CLOSED.

    `cmux vm <verb>` addresses the NAME column, so a label fails with an opaque error whose own advice
    ('start a new one') is a spend-flavoured remedy for a running box. The old lenient resolver fell
    back to `executing with the value as given`, which means a typo became a transport error and a
    STATUS WORD could become an address. This one refuses instead: `box-not-found` / `ambiguous-box`.
    """
    if not valid_box(box):
        raise Refusal(EXIT_PRE_LAUNCH, "box-invalid",
                      "box must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ and may not begin with '-'")
    ran = _run([cmux, "vm", "ls"], timeout)
    refusal = _link_refusal(ran["rc"], ran["stdout"], ran["stderr"])
    if refusal is not None:
        # The refusal dict carries its own `outcome`/`channel_refused`/`fail_open`, so it is passed as
        # ONE mapping rather than splatted over the constructor's named parameters.
        raise Refusal(EXIT_PRE_LAUNCH, refusal["outcome"],
                      "listing boxes was refused by the transport", link=refusal)
    if ran["rc"] != 0 or ran["error"]:
        raise Refusal(EXIT_PRE_LAUNCH, "channel-error",
                      "`cmux vm ls` failed, so the target box cannot be resolved: %s"
                      % (ran["error"] or ("rc=%s" % ran["rc"])))
    matches = []
    local_row = False
    for line in (ran["stdout"] or "").splitlines():
        parts = line.split()
        if not parts:
            continue
        # ⛔ A ROW MAY BEGIN WITH `*`, which marks THE MACHINE RUNNING THIS CLI. It is not part of the
        # name, and treating it as one made the resolver address a box literally called `*`.
        if parts[0] == "*":
            parts = parts[1:]
            if not parts:
                continue
        if not _VALID_BOX.match(parts[0]):
            continue                              # a separator, a header, or a decorated cell
        if set(parts[0]) <= set("-= "):
            continue                              # a separator row
        name = parts[0]
        if name.lower() == "name":
            continue                              # a header row
        is_local = any("this" in col for col in parts[1:])
        if name == box or (is_local and box == name):
            matches.append((name, "NAME"))
            if is_local:
                local_row = True
            continue
        # The LABEL column: any other cell that equals the requested value, where the cell is not a
        # status word (a state column must never resolve a box).
        for col in parts[1:]:
            if col == box and col.lower() not in _STATUS_WORDS:
                matches.append((name, "LABEL"))
                if is_local:
                    local_row = True
                break
    uniq = sorted({m[0] for m in matches})
    if not uniq:
        raise Refusal(EXIT_PRE_LAUNCH, "box-not-found",
                      "no box in `cmux vm ls` has that NAME or LABEL — refusing to exec against an "
                      "unresolved value")
    if len(uniq) > 1:
        raise Refusal(EXIT_PRE_LAUNCH, "ambiguous-box",
                      "that value matches more than one box (%s) — refusing to guess" % ", ".join(uniq))
    vm_id = uniq[0]
    if not valid_box(vm_id):                      # the resolved id must itself be addressable
        raise Refusal(EXIT_PRE_LAUNCH, "box-invalid",
                      "the resolved box id is not addressable: %r" % (vm_id,))
    return {"given": box, "vm_id": vm_id, "source": "cmux vm ls (%s column)" % matches[0][1],
            "is_local_row": local_row}


def _self_is_target(box, vm_id):
    """Refuse to dispatch a lane at the box that is already running this caller.

    A self-dispatch is never what the caller meant, and it presents as a lane that starts, cannot
    resolve its own registry, and hangs — the failure mode costs more than the check.
    """
    if os.environ.get("REMOTE_DISPATCH_SELF_HOST") == "1":
        return False                              # the test seam: a fixture host, deliberately not a box
    names = {n for n in (box, vm_id) if n}
    local = set()
    for seam in ("CELL_NAME", "CMUX_VM_ID", "HOSTNAME"):
        val = os.environ.get(seam)
        if val:
            local.add(val)
    try:
        local.add(os.uname().nodename)
    except Exception:
        pass
    try:
        local.add(os.uname().nodename.split(".")[0])
    except Exception:
        pass
    return bool(names & local)


# ── receiver discovery ────────────────────────────────────────────────────────────────────────

_HOST_PATH_OK = re.compile(r"^/[A-Za-z0-9._/@+-]+/" + re.escape(RECV_BASENAME) + r"$")


def _locate_receiver(cmux, vm_id, probe_timeout=PHASE_TIMEOUT_PROBE):
    """Find the receiver ON THE CELL, verifying ownership of the file and every ancestor.

    Attempt 1 is the conventional farm path and costs one exec. Attempt 2 runs the CONSTANT `CONST_LOCATE`
    program (no caller data in its argv at all) which joins under `CELL_HOME` when it is set — the cell's
    declared home, and AUTHORITATIVE: there is no fallback to the passwd home while it is set (#4480) — and
    otherwise under the passwd home. It `os.lstat`-checks regular-file / uid-owned / not
    group-or-world-writable for the file AND every ancestor directory — so an unowned shim, a symlink, or a
    world-writable parent is refused rather than executed.
    """
    override = os.environ.get("REMOTE_DISPATCH_RECV_PATH")
    if override:
        if not _HOST_PATH_OK.match(override) or ".." in override:
            raise Refusal(EXIT_PRE_LAUNCH, "recv-path-invalid",
                          "REMOTE_DISPATCH_RECV_PATH must be an absolute path ending in %s with no '..'"
                          % RECV_BASENAME)
        return override
    fast = os.path.expanduser(FAST_RECV_PATH)
    ran = _vm_exec(cmux, vm_id, ["bash", fast, "probe"], probe_timeout)
    payload = _parse_json(ran)
    if payload is not None:
        return fast
    located = _vm_exec(cmux, vm_id, ["python3", "-c", CONST_LOCATE], probe_timeout)
    for line in (located["stdout"] or "").splitlines():
        cand = line.strip()
        if _HOST_PATH_OK.match(cand) and ".." not in cand:
            return cand
    raise Refusal(EXIT_PRE_LAUNCH, "receiver-not-found",
                  "the cell has no reachable, uid-owned, non-writable %s (farm the harness onto the "
                  "cell first: cell-install.sh)" % RECV_BASENAME)


# ── answers ──────────────────────────────────────────────────────────────────────────────────

def _parse_json(ran):
    """The receiver's ONE-JSON-object answer, or None when the answer is not a usable object.

    A transport that timed out, refused the link, or printed anything but an object leaves the state
    UNKNOWN — never "nothing started". That is why this returns None rather than an empty dict.
    """
    if ran.get("timed_out"):
        return None
    if ran.get("link_refusal"):
        return None
    text = (ran.get("stdout") or "").strip()
    if not text:
        return None
    # The object is the LAST `{...}` in stdout: a cell that printed a warning before answering still
    # gives us the answer, and a truncated answer fails to parse (which is the honest result).
    start = text.find("{")
    if start < 0:
        return None
    try:
        value = json.loads(text[start:])
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _channel_error_detail(prefix, ran):
    """Detail for a response `_parse_json` could not read: rc plus a truncated stderr excerpt.

    The transport prints `Error: Socket closed before reply` on stderr; dropping it left only "no
    parseable answer" and hid the actual channel fault (agent-infra#4721).
    """
    bits = [f"rc={ran.get('rc')}"]
    if ran.get("timed_out"):
        bits.append("timed_out")
    if ran.get("error"):
        bits.append(f"error={ran['error']}")
    refusal = ran.get("link_refusal")
    if isinstance(refusal, dict) and refusal.get("channel_refused"):
        bits.append(f"channel_refused={refusal['channel_refused']}")
    stderr = " ".join((ran.get("stderr") or "").split())
    if stderr:
        if len(stderr) > CHANNEL_ERROR_STDERR_MAX_CHARS:
            stderr = stderr[:CHANNEL_ERROR_STDERR_MAX_CHARS] + "..."
        bits.append(f"stderr={stderr!r}")
    return f"{prefix} ({', '.join(bits)})"


def _bounded_read(path):
    """`S_ISREG` + a bounded read. A 10 GB "brief" must not become a 10 GB allocation."""
    try:
        st = os.stat(path)
    except OSError as exc:
        raise Refusal(EXIT_USAGE, "brief-unreadable", "cannot stat the brief: %s" % (exc,))
    if not stat.S_ISREG(st.st_mode):
        raise Refusal(EXIT_USAGE, "brief-not-a-file", "the brief is not a regular file")
    if st.st_size > BRIEF_MAX_BYTES:
        raise Refusal(EXIT_USAGE, "brief-too-large",
                      "the brief is %d bytes; the cap is %d" % (st.st_size, BRIEF_MAX_BYTES))
    with open(path, "rb") as fh:
        data = fh.read(BRIEF_MAX_BYTES + 1)
    if len(data) > BRIEF_MAX_BYTES:
        raise Refusal(EXIT_USAGE, "brief-too-large",
                      "the brief grew past the %d-byte cap while reading" % BRIEF_MAX_BYTES)
    return data


def _valid_name(value):
    return bool(re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$", value or ""))


def _valid_dispatch_id(value):
    return bool(re.match(r"^[a-f0-9]{8,32}$", value or ""))


def _valid_repo(value):
    if not value or value.count("/") != 1:
        return False
    seg = r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}"
    return bool(re.match(r"^%s/%s$" % (seg, seg), value))


def _valid_ref(value):
    """Branch/base: the regex, then the ONE authority — `git check-ref-format refs/heads/<ref>`.

    ⛔ NEVER `git rev-parse --branch`/`--verify` ON THIS VALUE. `git check-ref-format` is the function
    that refuses `@{`, `.lock`, `..`, a trailing `/`, and the leading-`-`/`$(…)` shapes; a hand-written
    regex alone admits `@{-1}` and `--upload-pack=…`.
    """
    if not value or not re.match(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$", value):
        return False
    if ".." in value or "//" in value or value.endswith("/") or value.endswith(".lock") or "@{" in value:
        return False
    ran = _run(["git", "check-ref-format", "refs/heads/%s" % value], 20)
    return ran["rc"] == 0


def _valid_provider(value):
    return bool(re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", value or ""))


def _valid_model(value):
    return bool(re.match(r"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$", value or ""))


# ── the exit-75 disambiguator ────────────────────────────────────────────────────────────────

def disambiguate_exit_75(nb_rc, worker_rc, agent_ran):
    """Separate a SHIM refusal from a real agent that exited 75.

    `nonblocking-dispatch.sh` returns 75 for an early gate refusal AND for a non-gate start failure,
    and `#3161`/`FA5` pin that, so the vocabulary is not changed here — it is READ correctly:

    * `worker_rc` in the refusal vocabulary and `not agent_ran` → the shim refused; report the shim's
      own code (this is how `76→75`, `84→81`, `78→73`, `83→83` survive the multiplexing).
    * `agent_ran` → a real `pi` ran and then exited 75; that is `failed-early`, not a load ceiling.
    * a bare `worker_rc != 0` outside the vocabulary → `failed-early` with both codes reported.
    * `worker_rc == 0`/absent → nothing started; `not-started`.

    ⛔ `agent_started` IS NOT `agent_ran`. spawn-gate prints `[agent] provider=` BEFORE a shim refusal,
    so a refusal can carry it; only the watchdog's `[timeout] agent pid=` proves a turn ran.
    """
    if nb_rc != 75:
        return None
    if agent_ran:
        return {"refused": "failed-early", "dispatcher_exit_code": 75,
                "worker_exit_code": worker_rc,
                "detail": "a real agent turn ran ([timeout] agent pid= present) and exited 75 — this is "
                          "a lane failure, NOT a load ceiling"}
    if worker_rc in DISPATCH_REFUSALS:
        return {"refused": DISPATCH_REFUSALS[worker_rc], "dispatcher_exit_code": 75,
                "worker_exit_code": worker_rc,
                "detail": "the shim refused before an agent turn ran; the launcher multiplexes this "
                          "onto 75 (#3161), and the worker's own .rc is the verdict"}
    if worker_rc:
        return {"refused": "failed-early", "dispatcher_exit_code": 75, "worker_exit_code": worker_rc,
                "detail": "the worker exited with a code outside the refusal vocabulary and no agent "
                          "turn ran"}
    return {"refused": "not-started", "dispatcher_exit_code": 75, "worker_exit_code": worker_rc,
            "detail": "the launcher reported 75 and left no exit record — nothing started"}


# ── the flow ─────────────────────────────────────────────────────────────────────────────────

def _emit(payload, as_json, code):
    if as_json:
        sys.stdout.write(json.dumps(payload, sort_keys=True) + "\n")
    else:
        for key in ("outcome", "refused", "dispatch_id", "box", "vm_id", "pid", "log", "worktree",
                    "detail"):
            if payload.get(key) not in (None, ""):
                sys.stdout.write("%s: %s\n" % (key, payload[key]))
    sys.stdout.flush()
    return code


def _next_action_verify(args, dispatch_id, box, name):
    return ("remote_dispatch.py verify --box %s --name %s --dispatch-id %s --json"
            % (box, name, dispatch_id))


def dispatch(args):
    """probe → stage → launch → verify(separate) with typed refusals at every step."""
    if not _valid_name(args.name):
        raise Refusal(EXIT_USAGE, "usage",
                      "name must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$")
    if args.dispatch_id and not _valid_dispatch_id(args.dispatch_id):
        raise Refusal(EXIT_USAGE, "usage", "dispatch-id must be 8..32 lowercase hex")
    if args.repo and not _valid_repo(args.repo):
        raise Refusal(EXIT_USAGE, "usage",
                      "repo must be <owner>/<name>, each segment alphanumeric-led")
    for label in ("branch", "base"):
        value = getattr(args, label)
        if value and not _valid_ref(value):
            raise Refusal(EXIT_USAGE, "usage",
                          "%s failed validation (regex + git check-ref-format refs/heads/…)" % label)
    if (args.provider is None) != (args.model is None):
        raise Refusal(EXIT_USAGE, "usage", "provider and model must be given together")
    if args.provider and not _valid_provider(args.provider):
        raise Refusal(EXIT_USAGE, "usage", "provider failed validation")
    if args.model and not _valid_model(args.model):
        raise Refusal(EXIT_USAGE, "usage", "model failed validation")
    if args.backstop_s is not None and (isinstance(args.backstop_s, bool) or args.backstop_s < 1):
        raise Refusal(EXIT_USAGE, "usage", "backstop-s must be an integer >= 1")
    if args.settle_s is not None and not (2 <= args.settle_s <= 30):
        raise Refusal(EXIT_USAGE, "usage", "settle-s must be 2..30")
    if args.worktree and not re.match(r"^/[A-Za-z0-9._/@+-]+$", args.worktree):
        raise Refusal(EXIT_USAGE, "usage",
                      "worktree must be an absolute path with no '..' and no shell metacharacters")
    if args.worktree and (args.create_worktree or args.reuse_worktree):
        raise Refusal(EXIT_USAGE, "usage",
                      "--worktree cannot be combined with --create-worktree/--reuse-worktree")
    if not args.worktree and not (args.repo and args.branch):
        raise Refusal(EXIT_USAGE, "usage",
                      "either --worktree, or --repo with --branch, is required")

    if (getattr(args, "surface", None) or "headless") == "t3":
        if args.worktree or args.reuse_worktree:
            raise Refusal(EXIT_USAGE, "usage",
                          "--surface t3 forbids --worktree/--reuse-worktree "
                          "(T3 creates the worktree from --base/--branch)")
        if not (args.repo and args.branch):
            raise Refusal(EXIT_USAGE, "usage",
                          "--surface t3 requires both --repo and --branch")

    settle_s = args.settle_s if args.settle_s is not None else DEFAULT_SETTLE_S
    deadline_at = time.monotonic() + (args.deadline_s or DEFAULT_DEADLINE_S)

    cmux = _cmux()
    if not cmux:
        raise Refusal(EXIT_PRE_LAUNCH, "cmux-absent",
                      "no `cmux` on PATH (and neither REMOTE_DISPATCH_CMUX nor ORCH_MCP_CMUX is set)")
    resolved = _resolve_box(cmux, args.box)
    vm_id = resolved["vm_id"]
    # The test seam wins: a fixture harness is deliberately not a real box, and a host that IS one of
    # the cells must still be able to exercise the flow. `is_local_row` comes from cmux's own `*` marker,
    # which is a stronger signal than a hostname comparison.
    if os.environ.get("REMOTE_DISPATCH_SELF_HOST") != "1" and (
            resolved.get("is_local_row") or _self_is_target(args.box, vm_id)):
        raise Refusal(EXIT_PRE_LAUNCH, "self-target-refused",
                      "that box is the machine running this CLI — a self-dispatch is never what you "
                      "meant, and it presents as a lane that hangs")

    recv = _locate_receiver(cmux, vm_id)
    dispatch_id = args.dispatch_id or secrets.token_hex(8)

    # ── phase 1: probe. A protocol/handshake mismatch fails closed BEFORE any mutation. ────────
    probe = _vm_exec(cmux, vm_id, ["bash", recv, "probe"], PHASE_TIMEOUT_PROBE)
    payload = _parse_json(probe)
    if payload is None:
        raise Refusal(EXIT_PRE_LAUNCH, "channel-error",
                      "the cell did not answer `probe` with a JSON object"
                      + (" (link refusal)" if probe.get("link_refusal") else ""))
    if payload.get("protocol_version") != 1:
        raise Refusal(EXIT_REFUSED, "cell-skew",
                      "the cell speaks receiver protocol %r, this client speaks 1 — refusing before any "
                      "mutation (re-farm the harness on that cell)"
                      % (payload.get("protocol_version"),))
    missing = [key for key in ("nonblocking_dispatch_path", "wt_lifecycle_path", "lane_env_path",
                              "key_gate_path", "repo_target_path") if not payload.get(key)]
    if missing:
        raise Refusal(EXIT_REFUSED, "cell-skew",
                      "the cell's harness is incomplete (missing: %s)" % ", ".join(missing))

    requested_surface = getattr(args, "surface", None) or "headless"
    effective_surface = "headless"
    t3_fallback_reason = None
    if requested_surface == "t3":
        if payload.get("t3_headed_ready") is not True:
            why = str(payload.get("t3_headed_reason") or "cell probe reported T3 headed lanes unavailable")
            raise Refusal(EXIT_REFUSED, "t3-unavailable", why)
        effective_surface = "t3"
    elif requested_surface == "auto":
        if payload.get("t3_headed_ready") is not True:
            t3_fallback_reason = str(payload.get("t3_headed_reason") or "t3_headed_ready is false")
        elif args.worktree or args.reuse_worktree:
            t3_fallback_reason = "existing/reused worktree requested (T3 CLI requires a new worktree)"
        elif not (args.repo and args.branch):
            t3_fallback_reason = "repo and branch are required for headed T3 launch"
        else:
            effective_surface = "t3"

    if effective_surface != "t3" and not (
            (payload.get("has_systemd_user") and payload.get("has_systemd_linger"))
            or payload.get("has_tmux")):
        raise Refusal(EXIT_REFUSED, "detach-unavailable",
                      "the cell has neither an active systemd user bus with Linger=yes nor tmux, so a "
                      "detached supervisor cannot survive the exec session closing")

    # ── phase 2: the brief. Bounded locally, verified on the cell. ────────────────────────────
    data = _bounded_read(os.path.expanduser(args.brief))
    sha = hashlib.sha256(data).hexdigest()
    blob = gzip.compress(data, 6)
    encoded = base64.b64encode(blob).decode("ascii")
    # The wire bound, checked before chunking so the refusal names the limit that actually bound it.
    if len(encoded) > BRIEF_MAX_TRANSFER_CHARS:
        raise Refusal(EXIT_USAGE, "brief-too-large",
                      "the gzipped brief base64-encodes to %d chars, over the transfer ceiling of %d "
                      "(%d chunks x %d chars), which carries about %d raw bytes. %d bytes is the CELL's "
                      "decompression cap, not the wire bound — a brief this large simply cannot be "
                      "staged over this transport; split it or trim it"
                      % (len(encoded), BRIEF_MAX_TRANSFER_CHARS, CHUNK_MAX_COUNT, CHUNK_MAX_CHARS,
                         BRIEF_MAX_TRANSFER_BYTES, BRIEF_MAX_BYTES))
    chunks = [encoded[i:i + CHUNK_MAX_CHARS] for i in range(0, len(encoded), CHUNK_MAX_CHARS)]

    stage_common = ["--dispatch-id", dispatch_id, "--name", args.name, "--brief-sha256", sha]
    if args.worktree:
        stage_common += ["--worktree", args.worktree]
    if args.repo:
        stage_common += ["--repo", args.repo]
    if args.branch:
        stage_common += ["--branch", args.branch]
    if args.base:
        stage_common += ["--base", args.base]
    if args.create_worktree:
        stage_common += ["--create-worktree"]
    if args.reuse_worktree:
        stage_common += ["--reuse-worktree"]
    if effective_surface == "t3":
        stage_common += ["--surface", "t3"]

    if len(chunks) == 1:
        staged = _vm_exec(cmux, vm_id,
                          ["bash", recv, "stage"] + stage_common + ["--brief-gz-b64", chunks[0]],
                          PHASE_TIMEOUT_STAGE)
    else:
        # The ceiling above makes this unreachable; it stays as the invariant's own guard, so the
        # chunk count can never disagree with the receiver's `total <= 64` bound.
        if len(chunks) > CHUNK_MAX_COUNT:
            raise Refusal(EXIT_USAGE, "brief-too-large",
                          "the compressed brief needs %d chunks; the transport bound is %d"
                          % (len(chunks), CHUNK_MAX_COUNT))
        total = len(chunks)
        for seq, chunk in enumerate(chunks):
            chunk_argv = ["bash", recv, "stage-chunk", "--dispatch-id", dispatch_id,
                          "--name", args.name, "--seq", str(seq),
                          "--total", str(total), "--brief-gz-b64", chunk]
            chunk_payload = None
            chunk_ran = {}
            for attempt in range(1, STAGE_CHUNK_MAX_ATTEMPTS + 1):
                chunk_ran = _vm_exec(cmux, vm_id, chunk_argv, PHASE_TIMEOUT_CHUNK)
                chunk_payload = _parse_json(chunk_ran)
                if chunk_payload is not None:
                    break
                if attempt < STAGE_CHUNK_MAX_ATTEMPTS and STAGE_CHUNK_RETRY_BACKOFF_S > 0:
                    time.sleep(STAGE_CHUNK_RETRY_BACKOFF_S * attempt)
            if chunk_payload is None:
                prefix = (f"chunk {seq + 1} of {total} was not stored after "
                          f"{STAGE_CHUNK_MAX_ATTEMPTS} attempt(s)")
                raise Refusal(EXIT_PRE_LAUNCH, "channel-error",
                              _channel_error_detail(prefix, chunk_ran))
            if chunk_payload.get("outcome") != "chunk-stored":
                why = chunk_payload.get("detail") or "receiver refused the chunk"
                raise Refusal(EXIT_PRE_LAUNCH,
                              str(chunk_payload.get("outcome") or "chunk-refused"),
                              f"chunk {seq + 1} of {total} was not stored: {why}")
        staged = _vm_exec(cmux, vm_id, ["bash", recv, "stage"] + stage_common, PHASE_TIMEOUT_STAGE)
    stage_payload = _parse_json(staged)
    if stage_payload is None:
        raise Refusal(EXIT_PRE_LAUNCH, "channel-error",
                      _channel_error_detail(
                          "`stage` returned no parseable answer; nothing was launched", staged))
    if stage_payload.get("outcome") != "staged":
        raise _refusal_from(stage_payload, "stage refused the brief/worktree")

    worktree = stage_payload.get("worktree") or args.worktree
    brief_remote = stage_payload.get("brief_path")
    if not worktree or not brief_remote:
        raise Refusal(EXIT_REFUSED, "cannot-verify",
                      "`stage` answered without a worktree and brief path")

    # ── the ONE call that cannot be taken back. Budget-guarded, never retried. ────────────────
    remaining = deadline_at - time.monotonic()
    if remaining < settle_s + PRE_LAUNCH_RESERVE_S:
        raise Refusal(EXIT_PRE_LAUNCH, "deadline-exhausted",
                      "only %.0fs of wall budget remain, and a launch plus its mandatory verification "
                      "needs %ds — refusing BEFORE the non-idempotent call" %
                      (remaining, settle_s + PRE_LAUNCH_RESERVE_S))

    launch_argv = ["bash", recv, "launch", "--dispatch-id", dispatch_id, "--name", args.name,
                   "--worktree", worktree, "--brief-path", brief_remote,
                   "--settle-s", str(settle_s)]
    if args.backstop_s is not None:
        launch_argv += ["--backstop-s", str(args.backstop_s)]
    launch_argv += ["--kind", args.kind or "bg"]
    if args.provider:
        launch_argv += ["--provider", args.provider, "--model", args.model]
    if effective_surface == "t3":
        launch_argv += ["--surface", "t3"]
    if payload.get("o"):
        launch_argv += ["--o", payload["o"]]
    if payload.get("o_work"):
        launch_argv += ["--o-work", payload["o_work"]]

    launch = _vm_exec(cmux, vm_id, launch_argv, settle_s + LAUNCH_TAIL_S)
    launch_payload = _parse_json(launch)

    # ── phase 4: ALWAYS a separate, dispatch-bound verify after launch's exec closed. ─────────
    # The separate RPC is mandatory because the exec session's close is itself a reaper
    # (`pt_49af267b…`): an in-session answer cannot certify post-close liveness.
    sleep_s = float(os.environ.get("REMOTE_DISPATCH_POST_CLOSE_SLEEP_S", "1") or 1)
    if sleep_s > 0:
        time.sleep(min(sleep_s, 10.0))
    verify_ran = _vm_exec(cmux, vm_id,
                          ["bash", recv, "verify", "--dispatch-id", dispatch_id,
                           "--name", args.name, "--o", payload.get("o") or ""],
                          PHASE_TIMEOUT_VERIFY)
    verify_payload = _parse_json(verify_ran)

    return _classify(args=args, dispatch_id=dispatch_id, resolved=resolved, worktree=worktree,
                     launch_payload=launch_payload, launch_ran=launch,
                     verify_payload=verify_payload, settle_s=settle_s,
                     effective_surface=effective_surface, t3_fallback_reason=t3_fallback_reason)


def _refusal_from(payload, fallback_detail):
    """Turn a cell-side refusal payload into the same typed Refusal the CLI raises locally."""
    outcome = str(payload.get("outcome") or "")
    code = EXIT_REFUSED
    mapping = {
        "usage": EXIT_USAGE,
        "brief-checksum-mismatch": EXIT_REFUSED,
        "brief-too-large": EXIT_USAGE,
        "disk-headroom": EXIT_REFUSED,
        "cannot-verify": EXIT_REFUSED,
        "cell-skew": EXIT_REFUSED,
        "detach-unavailable": EXIT_REFUSED,
        "branch-exists": EXIT_REFUSED,
        "branch-existence-unmeasured": EXIT_REFUSED,
        "repo-checkout-not-found": EXIT_REFUSED,
        "repo-target-refused": EXIT_REFUSED,
        "worktree-path-exists": EXIT_REFUSED,
        "cannot-reuse-primary-checkout": EXIT_REFUSED,
        "reuse-branch-not-found": EXIT_REFUSED,
    }
    code = mapping.get(outcome, EXIT_REFUSED)
    return Refusal(code, outcome or "cannot-verify",
                   str(payload.get("detail") or fallback_detail), cell=payload)


def _classify(args, dispatch_id, resolved, worktree, launch_payload, launch_ran,
              verify_payload, settle_s, effective_surface="headless", t3_fallback_reason=None):
    """The state machine from the plan, in code. One row per measured combination."""
    base = {
        "box": resolved["given"], "vm_id": resolved["vm_id"], "name": args.name,
        "dispatch_id": dispatch_id, "worktree": worktree,
        # `#4387` disclosure: the log path is the launcher's flat file, and `lane-artifacts.sh` has a
        # known defect reading `/tmp/<name>.log` instead — said here so a caller is not sent to a file
        # that does not exist.
        "log_artifact_note": ("the log path is the launcher's own $O/bg/<name>.log; "
                              "lane-artifacts.sh's miss on this path is tracked as "
                              "daniel-ospina/agent-infra#4387"),
        "refusal_vocabulary": {str(k): v for k, v in DISPATCH_REFUSALS.items()},
    }
    if effective_surface == "t3" or (isinstance(launch_payload, dict) and launch_payload.get("surface") == "t3"):
        base["surface"] = "t3"
    elif t3_fallback_reason:
        base["surface"] = "headless"
        base["t3_fallback_reason"] = t3_fallback_reason
    for src in (verify_payload, launch_payload):
        if isinstance(src, dict):
            for k in ("thread_id", "thread_link", "waiting_for_input", "t3_status"):
                if k in src and src[k] not in (None, "") and k not in base:
                    base[k] = src[k]

    if launch_payload is None:
        # ⛔ THE LAUNCH'S OWN ANSWER IS UNKNOWN — and that is not "nothing started".
        base.update({
            "outcome": "AMBIGUOUS",
            "started": "unknown",
            "retry_safe": False,
            "detail": ("the launch RPC produced no parseable answer (%s); it may or may not have "
                       "started, so it is NOT retried" %
                       ("transport timeout" if launch_ran.get("timed_out")
                        else "link refusal" if launch_ran.get("link_refusal")
                        else "unparseable/empty answer")),
            "next_action": _next_action_verify(args, dispatch_id, args.box, args.name),
        })
        if launch_ran.get("link_refusal"):
            base.update(launch_ran["link_refusal"])
        return base, EXIT_AMBIGUOUS

    outcome = launch_payload.get("outcome")
    # ⛔ EVERY OUTCOME `launch` CAN ANSWER IS CLASSIFIED HERE, and `worktree-path-missing` was the one
    # that fell through: it is emitted when `cd "$WORKTREE"` fails, i.e. BEFORE any spawn (the lock is
    # released by the EXIT trap) — so reporting it as `AMBIGUOUS / retry_safe: false` was the same false
    # claim about the world that a malformed `kind` used to make, with the same wrong instruction ("do
    # not retry" for a request that never reached the spawn).
    if outcome in LAUNCH_REFUSALS:
        base.update({key: launch_payload[key] for key in
                     ("detail", "worktree", "detail") if key in launch_payload})
        base["outcome"] = str(outcome)
        _unknown_start = ("cannot-verify", "t3-launch-failed")
        base["started"] = False if outcome not in _unknown_start else "unknown"
        base["retry_safe"] = bool(outcome not in _unknown_start)
        base["refused"] = str(outcome)
        base["cell"] = launch_payload
        if outcome == "t3-launch-failed":
            base["next_action"] = _next_action_verify(args, dispatch_id, args.box, args.name)
        code = EXIT_REFUSED if outcome != "usage" else EXIT_USAGE
        if outcome == "cannot-verify":
            code = EXIT_REFUSED
        return base, code

    if outcome == "dispatch_poll_timeout":
        base["outcome"] = "AMBIGUOUS"
        base["started"] = "unknown"
        base["retry_safe"] = False
        base["detach_alive"] = launch_payload.get("detach_alive")
        base["detail"] = ("the supervisor had not recorded its state inside the launch window; a "
                          "dispatch-bound verify is required and the launch must not be retried")
        base["next_action"] = _next_action_verify(args, dispatch_id, args.box, args.name)
        return base, EXIT_AMBIGUOUS

    if outcome != "launched":
        base.update({"outcome": "AMBIGUOUS", "started": "unknown", "retry_safe": False,
                     "detail": "the launch answered with an unrecognised outcome: %r" % (outcome,),
                     "next_action": _next_action_verify(args, dispatch_id, args.box, args.name)})
        return base, EXIT_AMBIGUOUS

    # ── a launch happened; the verdict comes from the dispatch-bound verify. ──────────────────
    if verify_payload is None:
        base.update({"outcome": "AMBIGUOUS", "started": "unknown", "retry_safe": False,
                     "detail": "the launch answered `launched` but the post-close verify did not "
                               "answer — liveness after exec close is unproven",
                     "next_action": _next_action_verify(args, dispatch_id, args.box, args.name)})
        return base, EXIT_AMBIGUOUS

    if verify_payload.get("manifest_found") is False:
        # ⛔ THE COLLISION CASE THE LOCK EXISTS FOR: launch said it spawned but no manifest exists for
        # THIS dispatch id. Never read the flat `.rc` here — it belongs to whoever ran last.
        base.update({"outcome": "AMBIGUOUS", "started": "unknown", "retry_safe": False,
                     "detail": "the receiver reports no manifest for this dispatch id after a "
                               "successful launch — the state is unknown, not 'nothing started'",
                     "next_action": _next_action_verify(args, dispatch_id, args.box, args.name)})
        return base, EXIT_AMBIGUOUS

    if verify_payload.get("in_settle"):
        base.update({"outcome": "AMBIGUOUS", "started": "unknown", "retry_safe": False,
                     "detail": "the supervisor has not written its terminal state yet",
                     "next_action": _next_action_verify(args, dispatch_id, args.box, args.name)})
        return base, EXIT_AMBIGUOUS

    if verify_payload.get("outcome") == "inconclusive":
        base.update({
            "outcome": "AMBIGUOUS",
            "started": "unknown",
            "retry_safe": False,
            "detail": str(verify_payload.get("detail")
                          or "the post-close verify answered inconclusive — liveness is unproven"),
            "next_action": _next_action_verify(args, dispatch_id, args.box, args.name),
        })
        return base, EXIT_AMBIGUOUS

    nbrc = verify_payload.get("nb_rc")
    worker_rc = verify_payload.get("worker_rc") or ""
    if isinstance(worker_rc, str) and worker_rc.isdigit():
        worker_rc = int(worker_rc)
    elif worker_rc == "":
        worker_rc = None
    agent_ran = bool(verify_payload.get("agent_ran"))
    agent_started = bool(verify_payload.get("agent_started"))

    if verify_payload.get("outcome") == "run-live":
        base.update({
            "outcome": "LAUNCHED",
            "pid": verify_payload.get("pid"),
            "log": verify_payload.get("log"),
            "detach_backend": verify_payload.get("detach_backend"),
            "unit_or_session": verify_payload.get("unit_or_session"),
            "agent_started": agent_started,
            "agent_ran": agent_ran,
            "log_bytes": verify_payload.get("log_bytes"),
        })
        if nbrc != 0:
            base["worker_exit_code"] = nbrc
        if not agent_started:
            # ⛔ THE CAPABILITY GATE'S 5–25 s WINDOW IS REAL AND IS NOT A FAILURE. spawn-gate probes the
            # model and prints `[agent] provider=` only once it answers, so a freshly launched lane can
            # legitimately not have printed it yet.
            base["capability_gate_note"] = (
                "the lane is RUNNING but `[agent] provider=` had not appeared yet. The capability "
                "probe takes 5–25 s on a cell, so this is expected for a fresh launch and is NOT a "
                "key refusal — re-verify in a minute before concluding anything")
        return base, EXIT_OK

    # terminal
    if nbrc == 0:
        if worker_rc == 0 and not verify_payload.get("pid_alive"):
            base.update({"outcome": "FINISHED-EARLY", "finished_early": True,
                         "worker_exit_code": 0, "log": verify_payload.get("log"),
                         "log_bytes": verify_payload.get("log_bytes"),
                         "detail": "the worker exited 0 and is no longer running"})
            return base, EXIT_OK
        if worker_rc not in (None, 0):
            if not agent_ran and worker_rc in DISPATCH_REFUSALS:
                base.update({"refused": DISPATCH_REFUSALS[worker_rc],
                             "worker_exit_code": worker_rc,
                             "outcome": DISPATCH_REFUSALS[worker_rc],
                             "detail": "the worker exited with a typed refusal after the dispatch "
                                       "completed; no agent turn ran"})
                return base, EXIT_REFUSED
            base.update({"refused": "failed-early", "worker_exit_code": worker_rc,
                         "outcome": "failed-early",
                         "agent_ran": agent_ran,
                         "detail": "the worker exited non-zero"})
            return base, EXIT_FAILED
        if verify_payload.get("pid") in (None, ""):
            base.update({"refused": "no-pid", "outcome": "no-pid",
                         "detail": "the launcher exited 0 without writing a pid file"})
            return base, EXIT_REFUSED
        base.update({"refused": "reaped-on-exec-close", "outcome": "reaped-on-exec-close",
                     "detail": "the worker's pid existed but is gone and no exit record was written — "
                               "the exec-close reaper is the measured cause"})
        return base, EXIT_REFUSED

    if nbrc == 75:
        verdict = disambiguate_exit_75(nbrc, worker_rc, agent_ran) or {}
        base.update(verdict)
        base["outcome"] = verdict.get("refused") or "failed-early"
        return base, (EXIT_REFUSED if verdict.get("refused") in DISPATCH_REFUSALS.values()
                      else EXIT_FAILED)

    # any other launcher status: a typed refusal when the code is in the vocabulary, else failed-early
    if isinstance(nbrc, int) and nbrc in DISPATCH_REFUSALS:
        base.update({"refused": DISPATCH_REFUSALS[nbrc], "outcome": DISPATCH_REFUSALS[nbrc],
                     "worker_exit_code": nbrc,
                     "detail": "the receiver's launcher exited with a typed refusal; nothing was "
                               "started"})
        return base, EXIT_REFUSED
    base.update({"refused": "failed-early", "outcome": "failed-early", "worker_exit_code": nbrc,
                 "detail": "the receiver's launcher exited with an unclassified status"})
    return base, EXIT_FAILED


def verify(args):
    """A dispatch-bound, READ-ONLY re-check. Refuses to read another run's flat records."""
    if not _valid_name(args.name):
        raise Refusal(EXIT_USAGE, "usage", "name must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$")
    if not args.dispatch_id:
        # An unbound verify is allowed for manual inspection, but it must SAY it is unbound: it may
        # never claim LAUNCHED/FINISHED-EARLY for a run it cannot tie to a dispatch.
        raise Refusal(EXIT_USAGE, "usage",
                      "dispatch-id is required: an unbound verify cannot tell one run from the last")
    if not _valid_dispatch_id(args.dispatch_id):
        raise Refusal(EXIT_USAGE, "usage", "dispatch-id must be 8..32 lowercase hex")
    # ⛔ THE FLAG GOES THROUGH THE SAME DOOR AS THE ENV SEAM. `--recv-path` became an executed path with
    # NO validation, which defeats the uid/ancestor-ownership chain that is this file's whole trust
    # anchor: any caller could point `verify` at an arbitrary file on the cell. Validate BEFORE looking
    # up `cmux` or resolving the box so bad usage fails fast even when `cmux` is absent.
    if args.recv_path and (not _HOST_PATH_OK.match(args.recv_path) or ".." in args.recv_path):
        raise Refusal(EXIT_USAGE, "usage",
                      "--recv-path must be an absolute path ending in %s with no '..'"
                      % RECV_BASENAME)
    cmux = _cmux()
    if not cmux:
        raise Refusal(EXIT_PRE_LAUNCH, "cmux-absent", "no `cmux` on PATH")
    resolved = _resolve_box(cmux, args.box)
    vm_id = resolved["vm_id"]
    recv = args.recv_path if args.recv_path else _locate_receiver(cmux, vm_id)
    extra = ["--o", args.o] if args.o else []
    ran = _vm_exec(cmux, vm_id,
                   ["bash", recv, "verify", "--dispatch-id", args.dispatch_id,
                    "--name", args.name] + extra, PHASE_TIMEOUT_VERIFY)
    payload = _parse_json(ran)
    if payload is None:
        out = {"outcome": "AMBIGUOUS", "started": "unknown", "retry_safe": False,
               "box": args.box, "vm_id": vm_id, "dispatch_id": args.dispatch_id,
               "detail": "the cell did not answer `verify` with a JSON object"}
        if ran.get("link_refusal"):
            out.update(ran["link_refusal"])
        return out, EXIT_AMBIGUOUS
    out = dict(payload)
    # ⛔ `dispatch_bound` IS THE RECEIVER'S VERDICT, NOT THIS CLI'S OPTIMISM. It is true only when the
    # receiver found the manifest AND the id/name it was asked about actually agree with it — otherwise a
    # mismatch (a renamed lane, a reused name, a directory copied between dispatches) would be stamped as
    # bound while describing another run's records.
    out.update({"box": args.box, "vm_id": vm_id,
                "dispatch_bound": bool(payload.get("manifest_found"))
                and not payload.get("name_mismatch") and not payload.get("dispatch_id_mismatch")})
    if payload.get("manifest_found") is False:
        out["outcome"] = "inconclusive"
        out["retry_safe"] = True
        return out, EXIT_REFUSED
    return out, EXIT_OK


# ── CLI ──────────────────────────────────────────────────────────────────────────────────────

def _parser():
    parser = argparse.ArgumentParser(
        prog="remote_dispatch.py",
        description="Dispatch a lane onto a cmux cloud cell (or verify one) — agent-infra#4386")
    sub = parser.add_subparsers(dest="cmd", required=True)

    disp = sub.add_parser("dispatch", help="probe, stage the brief, launch, and verify on a cell")
    disp.add_argument("--box", required=True)
    disp.add_argument("--name", required=True)
    disp.add_argument("--brief", required=True)
    disp.add_argument("--dispatch-id", dest="dispatch_id")
    disp.add_argument("--worktree")
    disp.add_argument("--repo")
    disp.add_argument("--branch")
    disp.add_argument("--base")
    disp.add_argument("--create-worktree", dest="create_worktree", action="store_true")
    disp.add_argument("--reuse-worktree", dest="reuse_worktree", action="store_true")
    disp.add_argument("--backstop-s", dest="backstop_s", type=int)
    disp.add_argument("--kind", choices=("bg", "prfix"))
    disp.add_argument("--provider")
    disp.add_argument("--model")
    disp.add_argument("--surface", choices=("headless", "t3", "auto"), default="headless")
    disp.add_argument("--settle-s", dest="settle_s", type=int)
    disp.add_argument("--deadline-s", dest="deadline_s", type=int, default=DEFAULT_DEADLINE_S)
    disp.add_argument("--json", action="store_true")

    ver = sub.add_parser("verify", help="read-only, dispatch-bound re-check")
    ver.add_argument("--box", required=True)
    ver.add_argument("--name", required=True)
    ver.add_argument("--dispatch-id", dest="dispatch_id", required=True)
    ver.add_argument("--o", dest="o", default="")
    ver.add_argument("--recv-path", dest="recv_path", default="")
    ver.add_argument("--json", action="store_true")
    return parser


def main(argv=None):
    parser = _parser()
    args = parser.parse_args(argv)
    as_json = bool(args.json)
    try:
        if args.cmd == "dispatch":
            payload, code = dispatch(args)
        else:
            payload, code = verify(args)
        return _emit(payload, as_json, code)
    except Refusal as exc:
        payload = {"outcome": exc.outcome, "refused": exc.outcome, "detail": exc.detail,
                   "started": False, "retry_safe": True}
        payload.update(exc.extra.pop("cell", {}) if isinstance(exc.extra.get("cell"), dict) else {})
        for key, value in exc.extra.items():
            if key != "cell":
                payload[key] = value
        return _emit(payload, as_json, exc.code)


if __name__ == "__main__":
    sys.exit(main())
