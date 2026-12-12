#!/usr/bin/env python3
"""reap-runner-orphans.py — reap JOB DESCENDANTS that a self-hosted Actions runner leaked.

WHAT IT REAPS, AND ONLY THIS
  A process tree whose ROOT (a) has been reparented to PID 1, (b) can PROVE that a runner slot owns
  it, and (c) could not be a descendant of any `Runner.Worker` alive in that slot right now. The root
  plus its whole slot-owned, non-protected descendant subtree is signalled: SIGTERM, a RE-WALK of the
  still-alive targets' children, then SIGKILL. Nothing outside that set is ever touched.

WHY THE CLASS EXISTS — the three mechanisms verified on agent-infra#4428
  1. `actions/cache/save@v4` keeps running on a job GitHub has ALREADY CANCELLED, so nothing upstream
     is waiting for it and no timeout will ever collect it.
  2. `Runner.Listener` hits its cancellation timeout and SIGKILLs `Runner.Worker` (`exit code 137`).
     The runner's own orphan sweep — the one keyed on `RUNNER_TRACKING_ID` — runs INSIDE
     `Runner.Worker` on a CLEAN exit, and `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` fires after it. A SIGKILL
     therefore bypasses BOTH cleanup paths at once, which is why the leak is systematic rather than a
     rare race.
  3. `svc.sh` writes `KillMode=process` into the unit it generates, so systemd never collects the dead
     unit's cgroup. Survivors outlive unit stop AND OOM-kill, and were measured burning 550% CPU for
     7–16 days — long enough that the next dozen CI runs were blamed before the orphans were.
  Every one of the three is a *mechanism*, not a symptom: nothing here reaps "a high-CPU process".

THE 3-TIER OWNERSHIP PROOF — a process is SLOT-OWNED only with evidence
  A candidate must show POSITIVE evidence that a runner slot owns it, by one of three independent
  readings. "Looked like a job" is never enough; PID 1 is where every unowned process ends up, and a
  daemonising service lands there BY DESIGN.
    tier 1  `/proc/<pid>/cgroup` carries a segment matching `^actions\\.runner\\..+\\.service$`. This is
            the DECISIVE read: cgroup membership is inherited and cannot be shed. It is matched on ANY
            slice — never hardcoded to `/system.slice/`, because the runner may be a `--user` unit or
            a slice name this tool has never seen.
    tier 2  `cmdline` / `cwd` / `exe` lies under `<slot>/_work` or `<slot>/_tmp`. The two directories
            the vendor resolves for job I/O (`HostContext.GetDirectory`), so a process in one of them
            is doing a job's work.
    tier 3  `environ` carries `RUNNER_TRACKING_ID=` AND one of `RUNNER_TEMP=` / `RUNNER_WORKSPACE=` /
            `GITHUB_WORKSPACE=` whose value lies under THAT SAME slot's `_work`. The tracking id alone
            is not ownership (it survives in a shell a human opened from a leaked job), so it is
            paired with a path that names the slot.
  Ownership is tracked PER SLOT. Tier 1 names a UNIT, not a directory, so it is resolved through the
  installed unit's `WorkingDirectory=`/`ExecStart=`; when that mapping is unavailable the process is
  still owned but owned by "some slot", and every worker on the box then has to clear it (see
  `blocks_reap`, which is deliberately the conservative direction).

WHY THE PROTECTED SET IS COMPUTED BEFORE ANY ORPHAN IS SELECTED
  The two directions of this tool are not symmetric. Sparing a real orphan wastes a CPU core for a
  day; signalling a live `Runner.Worker` — or the `run.sh` → `RunnerService.js` chain above it —
  destroys a RUNNING JOB and, because the listener survives, looks like a flaky test to whoever reads
  CI next. So the protected set is a census-wide function of PROCESS IDENTITY, computed ONCE and used
  as a FENCE:
    * PID 1, this process, and every ancestor of this process up to PID 1;
    * EVERY live `Runner.Worker`, `Runner.Listener` and `RunnerService.js` **plus every ancestor of
      each, up to PID 1**. The ancestor half is the load-bearing part and it is not optional: a
      detached `run.sh` / `run-helper.sh` / `runsvc.sh` / `safe_sleep.sh` sits at `PPID == 1` with a
      live `RunnerService.js` beneath it, so it looks EXACTLY like a leaked job root. It is not — it
      is the runner's own supervision chain, and the only thing that distinguishes it is that
      something below it is alive;
    * (there is no `MainPID=` arm: it is a runtime property, not a directive — see `protected_pids`);
    * `config.sh` / `svc.sh` / `update.sh` (a registration or self-update in flight) and anything
      under a slot's `_update`;
    * `Runner.PluginHost` ONLY while its own `Runner.Worker` is alive (an ancestor of it is a live
      worker). An ORPHANED `Runner.PluginHost` at `PPID == 1` is reapable — that is the #4428 leak.
  A protected node is a FENCE, not a filter: the descendant walk does not continue THROUGH it. Its
  children belong to the process we just decided not to touch.

WHY `pidfd` IS USED FOR DELIVERY
  Between the decision and the signal there is a `--term-grace` window, and a pid can be RECYCLED in
  it — the classic pid-reuse kill, where a `kill -9` lands on an unrelated process that merely got
  the same number. `os.pidfd_open()` pins the INCARNATION: the fd refers to one process object, and
  `signal.pidfd_send_signal()` cannot be redirected to a later one. Two independent checks are still
  made before delivery, because pidfd is opened BY pid: the `/proc/<pid>/stat` `starttime` is re-read
  immediately before the open (TOCTOU re-verify), and a changed value skips the pid entirely. Where
  `pidfd` is unavailable (macOS, a kernel below 5.1) `--apply` REFUSES rather than falling back to a
  racy `kill`: a reaper that can kill the wrong process is worse than one that does not run.

DISJOINT OWNERSHIP BOUNDARIES — stated so nobody merges two owners into one tool
  * `falkordb-6673-*` Docker CI CONTAINERS are owned by `lane-container-reap.sh` (#3372 / #4435) and
    are STRICTLY OUT OF SCOPE here. That is why this file contains ZERO Docker container code: no
    `docker ps`, no `docker rm`, no container id parsing, no container lifecycle. A container is the
    unit there; a process is the unit here.
  * What this file DOES do about containers is EXCLUDE them (Gate-6 parity with
    `scripts/orphan-reap.py`): any process whose `/proc/<pid>/cgroup` matches `CONTAINER_CGROUP` is
    removed from the census BEFORE the worker census and BEFORE orphan selection. A container-managed
    process is restarted by its supervisor, so reaping it is a treadmill that reports a RESPAWN as a
    reap.
  * Runner `_work` CHECKOUTS on disk are `reap-runner-work.sh`'s class (agent-infra#3057); this file
    removes no files at all.

BLIND SPOTS — a green run is not "the box is clean"
  * A `Runner.Worker` whose `exe`, `cmdline` AND `cgroup` are all unreadable is invisible to both the
    protected set and the "could a live worker own this" test. The ordinary cases are covered (the
    cmdline fallback reaches a cross-UID worker, and tier 1 reaches a worker whose binary is gone),
    and a worker that CAN be identified but not PLACED is a hard refusal — but a `hidepid=2` mount
    hides all three at once. On such a box run this as the runner's UID, or from the unit that does.
  * A process whose `/proc/<pid>/stat` cannot be read is not in the census at all: there is no ppid
    and no starttime to reason from, so it can neither be reaped nor counted.
  * A unit whose text cannot be read or parsed is SKIPPED, and the skip is counted and printed. The
    protective consequence is nil (every live listener/worker is protected by process identity
    regardless), but that unit's slot is unknown, which can only cause SPARING.
  * macOS has no `/proc`, so this tool is Linux-only in its live form. The `--signal-log` seam exists
    so the whole decision path can still be exercised (and tested) on a host with no `/proc`.

USAGE
    reap-runner-orphans.py                      # dry run (default): print the plan, signal nothing
    reap-runner-orphans.py --apply              # SIGTERM / re-walk / SIGKILL the plan
    reap-runner-orphans.py --json               # the same decision as one machine-readable object
    reap-runner-orphans.py --apply --signal-log /tmp/sig.log   # hermetic: record, never deliver

  --dry-run is the DEFAULT and it is the mode the timer does NOT use: the shipped unit passes
  `--apply`, so the header's promises are what runs unattended.

  --min-age SECS        floor before a reparented process is a candidate (default 60). It is a floor,
                        not a detector: the ownership proof and the worker test are what make a
                        candidate, and an orphan that is younger than this simply waits one pass.
  --term-grace SECS     how long SIGTERM gets before the re-walk and SIGKILL (default 5)
  --proc-root DIR       the `/proc` to read (hermetic seam)
  --now SECONDS         override the `/proc/uptime` reading used for ages (hermetic seam)
  --clock-ticks N       override `os.sysconf('SC_CLK_TCK')` for `starttime` (hermetic seam)
  --signal-log PATH     append `pid<TAB>signal<TAB>starttime` and DELIVER NOTHING (hermetic seam)
  --simulate-survivors  comma-separated pids to report as survivors (exercises the exit-4 arm)
  --simulate-rewalk-failure  pretend the post-TERM re-walk census failed (exercises the exit-3 arm)
  --unit-dir DIR        where `actions.runner.*.service` lives (default `/etc/systemd/system`)
  --state-dir DIR       also `REAP_RO_STATE_DIR` (default `$HOME/.pi/agent/state`)
  --json                machine-readable object on stdout instead of prose

  ⛔ `--signal-log` is a SEAM, and it is declared as one: nothing is delivered, so the post-SIGKILL
  verification cannot run and is skipped. A survivor can then only be reported through
  `--simulate-survivors`, which is exactly what that flag is for.

EXIT CODES (the family's vocabulary, so a caller can map it without parsing prose)
  0   clean, or `--apply` completed with every signalled pid verified dead
  2   usage
  3   COULD NOT CENSUS — fail closed: the proc root or its `uptime` is unreadable, a live
      `Runner.Worker` cannot be attributed to a slot, `--apply` was asked for on a platform without
      `pidfd`, or the POST-TERM re-walk census could not be taken (`outcome=rewalk-failed`, which also
      means a child respawned during `--term-grace` may still be running and is not in the report).
      A census that cannot see cannot decide, so it refuses instead of reporting 0.
  4   survivors after SIGKILL, or EPERM on a PROVEN orphan (a UID mismatch to fix, not a wider reaper)
  5   `--dry-run` found at least one orphan root
  78  this interpreter is older than Python 3.12
"""

from __future__ import annotations

import sys

# ⛔ REFUSE A <3.12 INTERPRETER BEFORE THE IMPORTS BELOW, so the refusal names the interpreter instead
# of surfacing as an unattributed ImportError/TypeError traceback (`X | None` in a signature is a
# parse error on 3.9). A lane that reads "the reaper is broken" hand-reaps, which is the habit this
# file exists to end. 78 is EX_CONFIG (`sysexits.h`), not 2, so a caller can tell a wrong interpreter
# from a wrong flag.
if sys.version_info < (3, 12):  # noqa: UP036 — intentional RUNTIME guard
    print(
        "reap-runner-orphans.py requires Python >= 3.12 (got "
        f"{sys.version_info[0]}.{sys.version_info[1]}) — run it with python3.12",
        file=sys.stderr,
    )
    raise SystemExit(78)

import argparse
import glob as globmod
import json
import os
import re
import signal
import time
from dataclasses import dataclass, field

# ── exit codes, in ONE place (the docstring's table points here) ────────────────────────────────
EXIT_OK = 0
EXIT_USAGE = 2
EXIT_CENSUS = 3
EXIT_SURVIVORS = 4
EXIT_ORPHANS = 5
# 78 (EX_CONFIG) is the interpreter guard's exit above — it is spelled as a literal there because
# that guard runs BEFORE this module has finished importing.

DEFAULT_MIN_AGE = 60.0
DEFAULT_TERM_GRACE = 5.0
STATE_LOG_NAME = "runner-orphans-reap.log"

# ⛔ BYTE-IDENTICAL SEMANTICS TO `scripts/orphan-reap.py`'s Gate 6. Two different container patterns
# would be two different answers to "is this process ours", and the reapers would disagree about the
# same pid on the same box — which is the one thing a second reaper must never do (#1178).
CONTAINER_CGROUP = re.compile(r"docker[-/]|docker\.service|containerd|kubepods|lxc[./]|libpod|"
                              r"crio[-/]|garden[-/]", re.I)

UNIT_GLOB = "actions.runner.*.service"
RUNNER_UNIT_SEGMENT = re.compile(r"^actions\.runner\..+\.service$")

# The binaries that ARE the runner, and the ONE normalized kind each maps to. A raw basename would
# have to be re-compared at every site (and a `kind in ("worker", ...)` test against
# `"Runner.Worker"` silently protects nothing), so the name is translated here, once.
KIND_BY_NAME = {
    "Runner.Worker": "worker",
    "Runner.Listener": "listener",
    "Runner.PluginHost": "plugin-host",
}
RUNNER_NAMES = tuple(KIND_BY_NAME)
SERVICE_JS = "RunnerService.js"
# A registration, a service install, or a self-update in flight is never a leaked job descendant.
ADMIN_SCRIPTS = ("config.sh", "svc.sh", "update.sh")

# Slot discovery: the install layouts this fleet actually creates (`ci_runner_pool.sh` nests one level
# under `$RUNNER_ROOT`, `svc.sh` installs flat). Discovery is by GLOB, never a walk of the whole
# filesystem — measured: an ignore-blind walk from a repo root descends into `.worktrees/*/node_modules`
# and cost one box 80 minutes at load 18.
STATIC_SLOT_GLOBS = (
    "/opt/gh-runner*",
    "/opt/actions-runner*",
    "/opt/actions-runner/*",
    "/home/*/actions-runner*",
    "/home/*/actions-runner/*",
    "/root/actions-runner*",
    "/root/actions-runner/*",
    "/tmp/actions-runner*",
    "/tmp/actions-runner/*",
)
# A directory is a SLOT only if it carries one of these. A bare install template or a download cache
# sits in the same parent and is not a slot, so the marker is what separates them.
SLOT_MARKERS = (".runner", os.path.join("bin", "Runner.Listener"))
SLOT_EXCLUDED_BASENAMES = ("_template", "_cache")
SLOT_EXCLUDED_MARK = ".retired-"


class CensusError(RuntimeError):
    """A read the decision cannot be made without. NEVER caught and turned into a zero."""


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SMALL PRIMITIVES — each one abstains on failure and never implies an answer
# ═══════════════════════════════════════════════════════════════════════════════════════════════
def under(path: str, root: str) -> bool:
    """True iff `path` is `root` or inside it — on WHOLE path components.

    ⛔ `str.startswith` IS NOT THIS TEST. `/opt/gh-runner-1` is a prefix of `/opt/gh-runner-10`, so a
    prefix test makes ten slots share one owner's `_work`, and a reap of the one is a reap of the
    other. The separator is what makes the boundary real, and `root + os.sep` is why a root spelled
    with a trailing slash must be normalised BEFORE it reaches here (every caller passes a realpath).
    """
    if not path or not root:
        return False
    return path == root or path.startswith(root + os.sep)


def real(path: str) -> str:
    """The realpath, tolerant of a path whose leaf no longer exists (a deleted binary)."""
    return os.path.realpath(path)


def _read_text(path: str) -> str | None:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def read_stat(proc_root: str, pid: int) -> tuple[str, int, int] | None:
    """(state, ppid, starttime) from `<proc_root>/<pid>/stat`, or None when it cannot be read.

    ⛔ THE FIELDS ARE READ FROM THE LAST `)`, NOT BY SPLITTING THE LINE. Field 2 (`comm`) is
    parenthesised and may itself contain spaces AND parentheses (`(node (x))`), so a whole-line split
    puts every later field in the wrong column — which silently yields a WRONG `starttime`, the exact
    field the TOCTOU re-verify trusts. Field 22 (`starttime`) is index 19 of the remainder.
    """
    text = _read_text(os.path.join(proc_root, str(pid), "stat"))
    if text is None:
        return None
    close = text.rfind(")")
    if close < 0:
        return None
    parts = text[close + 1:].split()
    if len(parts) < 20:
        return None
    try:
        return parts[0], int(parts[1]), int(parts[19])
    except ValueError:
        return None


def read_cmdline(proc_root: str, pid: int) -> list[str]:
    """argv as a list, or [] when the read is refused/empty (a kernel thread has an empty one)."""
    text = _read_text(os.path.join(proc_root, str(pid), "cmdline"))
    if not text:
        return []
    return [tok for tok in text.split("\0") if tok]


def read_link(proc_root: str, pid: int, name: str) -> str | None:
    """`exe` / `cwd` as the kernel reports them, or None where the read is refused."""
    try:
        return os.readlink(os.path.join(proc_root, str(pid), name))
    except OSError:
        return None


def read_cgroup(proc_root: str, pid: int) -> str | None:
    """The process's cgroup text, or None where there is none to read.

    ⛔ None IS AN ABSTENTION, NOT "NOT A CONTAINER". A refused read must never be quoted later as
    evidence that the process was host-owned.
    """
    return _read_text(os.path.join(proc_root, str(pid), "cgroup"))


def read_environ(proc_root: str, pid: int) -> dict[str, str] | None:
    """The process's environment as a dict, or None where the read is refused (another uid).

    Read LAZILY — only for pids that already survived every cheap gate — because it is the largest
    per-process read in `/proc` and most pids never need it.
    """
    text = _read_text(os.path.join(proc_root, str(pid), "environ"))
    if text is None:
        return None
    env: dict[str, str] = {}
    for entry in text.split("\0"):
        if "=" in entry:
            key, _, value = entry.partition("=")
            env[key] = value
    return env


def owner_uid(proc_root: str, pid: int) -> str:
    """The uid owning `/proc/<pid>`, for the EPERM message.

    ⛔ IT READS THE DIRECTORY'S OWNER, NOT `/proc/<pid>/status`. The status file carries `Uid:` too,
    but the directory's owner IS the process uid on a real `/proc` and needs no parser — which keeps
    the hermetic fixture able to be status-free, so a suite can build a whole fake `/proc` from four
    plain files and two symlinks.
    """
    try:
        return str(os.stat(os.path.join(proc_root, str(pid))).st_uid)
    except OSError:
        return "?"


def read_uptime(proc_root: str) -> float:
    """Seconds since boot, from `<proc_root>/uptime`.

    ⛔ A CUSTOM `--proc-root` MUST CARRY ITS OWN `uptime`. Falling back to the host's `/proc/uptime`
    under a fixture would mix two clocks — the fixture's `starttime` values against the real boot time
    — and produce an age, and therefore a decision, that is entirely an artefact of the seam. So a
    missing file is a REFUSAL (exit 3), never a fallback.
    """
    text = _read_text(os.path.join(proc_root, "uptime"))
    if text is None:
        raise CensusError(f"cannot read {os.path.join(proc_root, 'uptime')} (the clock every age "
                          f"is measured against); a custom --proc-root must provide it")
    try:
        return float(text.split()[0])
    except (IndexError, ValueError) as exc:
        raise CensusError(f"unparseable {os.path.join(proc_root, 'uptime')}: {exc}") from exc


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# THE CENSUS
# ═══════════════════════════════════════════════════════════════════════════════════════════════
@dataclass
class Proc:
    """One live process, as far as `/proc` will say."""

    pid: int
    ppid: int
    state: str
    starttime: int
    cmdline: list[str]
    exe: str | None
    cwd: str | None
    cgroup: str | None

    @property
    def dead(self) -> bool:
        """A zombie has exited; only its parent has not reaped it. It is never signalled."""
        return self.state == "Z"

    def abs_paths(self) -> list[str]:
        """Every ABSOLUTE path this process offers: `exe`, `cwd`, and its absolute argv tokens.

        ⛔ RELATIVE ARGV TOKENS ARE DROPPED, NEVER RESOLVED. `os.path.realpath("job.sh")` resolves
        against THIS process's working directory, so a relative token would be judged against the
        reaper's own cwd — and if the reaper were ever run from inside a slot's `_work`, every
        process on the box would look slot-owned. Absolute-only is the conservative read.
        """
        out = [tok for tok in self.cmdline if os.path.isabs(tok)]
        for path in (self.exe, self.cwd):
            if path and os.path.isabs(path):
                out.append(path)
        return out


@dataclass
class Census:
    procs: dict[int, Proc]
    container_excluded: int
    now: float
    clock_ticks: int


def census(ctx: "Context") -> Census:
    """Read every pid under the proc root, EXCLUDING container-owned processes FIRST.

    ⛔ THE CONTAINER EXCLUSION IS BEFORE THE WORKER CENSUS, NOT AFTER IT (#4428 review). If a
    container-managed `Runner.Worker` reached the worker census it would both vote on slot idleness
    and be eligible for protection — i.e. a process another owner manages would change this tool's
    decision about OUR runner. Excluding first means the two owners never negotiate.
    """
    root = ctx.proc_root
    try:
        names = os.listdir(root)
    except OSError as exc:
        raise CensusError(f"cannot list {root}: {exc.strerror or exc}") from exc
    procs: dict[int, Proc] = {}
    container_excluded = 0
    for name in names:
        if not name.isdigit():
            continue
        pid = int(name)
        if pid <= 0:
            continue
        stat = read_stat(root, pid)
        if stat is None:
            # No ppid and no starttime: nothing here can be reasoned about. Declared, not silent.
            continue
        state, ppid, starttime = stat
        cgroup = read_cgroup(root, pid)
        if cgroup and CONTAINER_CGROUP.search(cgroup):
            container_excluded += 1
            continue
        procs[pid] = Proc(
            pid=pid,
            ppid=ppid,
            state=state,
            starttime=starttime,
            cmdline=read_cmdline(root, pid),
            exe=read_link(root, pid, "exe"),
            cwd=read_link(root, pid, "cwd"),
            cgroup=cgroup,
        )
    return Census(procs=procs, container_excluded=container_excluded, now=ctx.now_resolved,
                  clock_ticks=ctx.clock_ticks)


def children_of(procs: dict[int, Proc]) -> dict[int, list[int]]:
    """ppid -> children, built once per census (the subtree walk is asked this repeatedly)."""
    kids: dict[int, list[int]] = {}
    for pid, p in procs.items():
        if p.ppid and p.ppid != pid:
            kids.setdefault(p.ppid, []).append(pid)
    return kids


def ancestors(pid: int, procs: dict[int, Proc]) -> list[int]:
    """The parent chain above `pid`, nearest first. Cycle- and gap-safe.

    A gap is where the parent is not in the census (it exited between two reads, or another uid hides
    it). The walk STOPS there and says so by ending — it never guesses a hop, because a guessed chain
    is what would let a protected runner chain look unprotected.
    """
    out: list[int] = []
    seen: set[int] = set()
    cur = procs[pid].ppid if pid in procs else 0
    while cur and cur not in seen:
        seen.add(cur)
        out.append(cur)
        nxt = procs.get(cur)
        if nxt is None:
            break
        cur = nxt.ppid
    return out


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# RUNNER SLOTS — the directories that can OWN a job process
# ═══════════════════════════════════════════════════════════════════════════════════════════════
@dataclass
class Unit:
    """One installed `actions.runner.*.service`, reduced to the two facts this tool needs.

    `slot` is None when neither `WorkingDirectory=` nor `ExecStart=` names an absolute path — the unit
    then cannot map a cgroup segment to a directory, which can only cause SPARING (an unmapped slot is
    never reaped). ⛔ There is deliberately no `main_pid` here: `MainPID` is a systemd RUNTIME property,
    never a `[Service]` directive, so reading it out of the unit file is a dead arm — see
    `protected_pids`'s group (b) note.
    """

    name: str
    slot: str | None


def slot_globs(home: str | None) -> list[str]:
    """Every place a runner install is known to live, including a `$HOME` that is not `/home`/`/root`.

    ⛔ THE `$HOME` PAIR IS NOT REDUNDANT. A cell keeps its home under a scratch root, so a glob list
    made only of `/home/*` and `/root/*` discovers NOTHING there — the population it would report is a
    measured zero over a box with twelve runners on it, which is the inert-enforcer shape.
    """
    globs = list(STATIC_SLOT_GLOBS)
    if home and not under(real(home), "/home") and not under(real(home), "/root") \
            and real(home) != "/home" and real(home) != "/root":
        globs.append(os.path.join(home, "actions-runner*"))
        globs.append(os.path.join(home, "actions-runner", "*"))
    return globs


def _strip_directive(value: str) -> str:
    """One unit directive's payload, unquoted and whitespace-trimmed."""
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1]
    return value


def parse_unit_text(text: str) -> tuple[str | None, str | None]:
    """(WorkingDirectory, first ExecStart argv token) from a unit's text.

    Deliberately a tiny parser rather than a dependency on the bash unit helpers: this runs from a
    systemd timer on a cell with no harness checkout, and one `key=value` line scan covers every unit
    `svc.sh` generates. A continuation line (`WorkingDirectory` never needs one) is not followed.
    """
    workdir = None
    first_argv = None
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        if line.startswith("WorkingDirectory="):
            value = _strip_directive(line[len("WorkingDirectory="):])
            if value:
                workdir = value
        elif line.startswith("ExecStart="):
            payload = line[len("ExecStart="):].strip()
            # An ExecStart may carry `-`, `@`, `+`, `!` prefixes (ignore-failure, argv[0], privilege).
            payload = payload.lstrip("-@+!")
            token = payload.split()[0] if payload.split() else ""
            token = _strip_directive(token)
            if token:
                first_argv = token
    return workdir, first_argv


def load_units(ctx: "Context") -> tuple[list[Unit], list[str]]:
    """Every `actions.runner.*.service` in `--unit-dir`, plus the notes for those that were skipped.

    ⛔ AN UNREADABLE UNIT IS SKIPPED AND COUNTED, NEVER FATAL — and the reason is a property of the
    protection, not a concession: every live listener and worker is protected by PROCESS IDENTITY
    (`protected_pids`) whether or not any unit was read at all. A skipped unit can therefore only
    cause SPARING (an unmapped slot is not reaped), which is the safe direction. It is still printed,
    because "which slots did you actually read" is the question an operator asks after a quiet pass.
    """
    notes: list[str] = []
    units: list[Unit] = []
    try:
        names = sorted(os.listdir(ctx.unit_dir))
    except OSError as exc:
        notes.append(f"unit-dir={ctx.unit_dir} unreadable ({exc.strerror or exc}) — no unit→slot "
                     f"mapping from it this pass")
        return units, notes
    pattern = re.compile("^" + re.escape(UNIT_GLOB).replace(r"\*", ".*") + "$")
    for name in names:
        if not pattern.match(name):
            continue
        path = os.path.join(ctx.unit_dir, name)
        text = _read_text(path)
        if text is None:
            notes.append(f"unit={name} unreadable — skipped (its slot is unknown)")
            continue
        workdir, argv0 = parse_unit_text(text)
        slot = None
        for candidate in (workdir, os.path.dirname(argv0) if argv0 else None):
            if not candidate or not os.path.isabs(candidate):
                continue
            slot = real(candidate)
            break
        if slot is None:
            notes.append(f"unit={name} has no usable WorkingDirectory=/ExecStart= — its cgroup is "
                         f"attributable to no slot (tier 1 then means 'some slot')")
        units.append(Unit(name=name, slot=slot))
    return units, notes


def discover_slots(ctx: "Context", units: list[Unit]) -> tuple[set[str], list[str]]:
    """Every realpath that is a runner install. Marker-checked, exclusion-checked, deduped.

    ⛔ THE MARKER IS THE TEST, NOT THE NAME. `_work`, `_actions` and a partially-copied install
    template all sit at the same depth as a real slot; only `.runner` (a configured runner) or
    `bin/Runner.Listener` (an installed one) proves the directory can own a job. And `_template`,
    `_cache` and any `*.retired-*` are named exclusions on top, because a template carries both
    markers and would otherwise be a slot that can never be live.
    """
    notes: list[str] = []
    slots: set[str] = set()
    for pattern in slot_globs(os.environ.get("HOME")):
        for cand in globmod.glob(pattern):
            base = os.path.basename(cand.rstrip(os.sep))
            if base in SLOT_EXCLUDED_BASENAMES or SLOT_EXCLUDED_MARK in base:
                continue
            if not any(os.path.isfile(os.path.join(cand, m)) for m in SLOT_MARKERS):
                continue
            slots.add(real(cand))
    for unit in units:
        if unit.slot:
            slots.add(unit.slot)
    return slots, notes


def strip_deleted(path: str | None) -> str | None:
    """The path without `/proc`'s ` (deleted)` suffix.

    ⛔ A SELF-UPDATED INSTALL UNLINKS THE OLD BINARY, and a worker that keeps running from it has
    `…/bin.2.321.0/Runner.Worker (deleted)` as its `exe` for ever. Without this strip the process
    matches nothing, so a long-lived worker would be invisible to BOTH the protected set and the
    idle test — which is the one blindness that could get a live job signalled.
    """
    if path and path.endswith(" (deleted)"):
        return path[: -len(" (deleted)")]
    return path


def install_root(path: str | None) -> str | None:
    """The slot directory a runner-binary path belongs to, or None when the shape is not ours.

    `bin` and `bin.<ver>` are both accepted because a self-updated install keeps the version in the
    directory name; the `(deleted)` suffix is stripped first, for the reason given there.
    """
    path = strip_deleted(path)
    if not path or not os.path.isabs(path):
        return None
    if os.path.basename(path) not in RUNNER_NAMES:
        return None
    parent = os.path.basename(os.path.dirname(path))
    if parent != "bin" and not parent.startswith("bin."):
        return None
    return os.path.dirname(os.path.dirname(path))


def kind_of_path(path: str | None) -> tuple[str | None, str | None]:
    """(normalized kind, install root) for one candidate path — (None, None) when it is not a runner."""
    root = install_root(path)
    if root is None:
        return None, None
    return KIND_BY_NAME.get(os.path.basename(strip_deleted(path) or "")), root


def match_slot(path: str | None, slots: set[str]) -> str | None:
    """Which discovered slot `path` lies in, on whole components. None when it lies in none.

    ⛔ THE **MOST SPECIFIC** MATCH WINS, AND THAT IS A SAFETY PROPERTY, NOT TIDINESS (#4428 review).
    `slots` is a SET, so "the first slot that contains this path" was decided by hash iteration order:
    `STATIC_SLOT_GLOBS` deliberately discovers both `<root>*` and `<root>/*`, so a nested install
    (`/opt/actions-runner` plus `/opt/actions-runner/runner-1`) has TWO slots that contain a worker's
    binary. Which one was returned then depended on `PYTHONHASHSEED` — measured: the identical fake
    `/proc` and unit map produced `0 root(s) … clean` on seeds 0/1/3 and `1 root(s) … reaped` on seed
    7, i.e. the same input spared or destroyed the same pids depending on an interpreter detail.
    The mechanism is that `identify()` keys a worker under the answer, while ownership keys the
    CANDIDATE by its unit's slot or its exact `_work` root — so a worker filed under the OUTER slot is
    invisible to `blocks_reap`'s "an older active worker spares this root" test, which then silently
    does not fire.

    Longest prefix is the only answer that makes the two agree: a worker physically inside `<inner>`
    is filed under `<inner>`, which is the slot the unit and the `_work` path also name.
    """
    if not path:
        return None
    rp = real(path)
    hits = [slot for slot in slots if under(rp, slot)]
    if not hits:
        return None
    return max(hits, key=len)


@dataclass(frozen=True)
class Identity:
    """What a process IS, as far as its own identity says — independent of ownership."""

    kind: str | None          # worker | listener | plugin-host | service-js | None
    slot: str | None          # resolved against the discovered slots


def identify(proc: Proc, slots: set[str], unit_slot: dict[str, str | None]) -> Identity:
    """Classify one process by ANY of the four attribution routes, in order of decisiveness.

      1. `exe` (a deleted binary included) — the kernel's own answer to "what is this process running"
      2. `cmdline[0]` — covers a cross-UID process whose `exe` read is EACCES; argv is world-readable
         on a normal mount, and the runner is always exec'd by absolute path
      3. `cwd` — the last resort for a slot attribution (no kind can be read from it)
      4. the `actions.runner.<n>.service` cgroup segment, resolved through the installed unit
         ACROSS ANY SLICE — never `/system.slice/` only, because a `--user` unit or a custom slice
         would then be invisible and the process would look unowned
    """
    kind = None
    root = None
    # The order is the order of decisiveness: the kernel's own answer, then argv (world-readable where
    # `exe` is not), and only then the cwd/cgroup routes below, which carry no kind at all.
    for candidate in (proc.exe,
                      proc.cmdline[0] if proc.cmdline and os.path.isabs(proc.cmdline[0]) else None):
        found, found_root = kind_of_path(candidate)
        if found:
            kind, root = found, found_root
            break
    if kind is None:
        for token in proc.cmdline:
            if os.path.basename(token) == SERVICE_JS:
                kind = "service-js"
                break

    slot = match_slot(root, slots)
    if slot is None:
        slot = match_slot(proc.cwd, slots) if proc.cwd else None
    if slot is None and proc.cgroup:
        for segment in cgroup_segments(proc.cgroup):
            if RUNNER_UNIT_SEGMENT.match(segment):
                slot = unit_slot.get(segment) or None
                break
    return Identity(kind=kind, slot=slot)


def cgroup_segments(text: str) -> list[str]:
    """Every segment of a cgroup file, across all hierarchies.

    ⛔ SPLIT ON BOTH `/` AND NEWLINES, over the WHOLE file. A cgroup file has one line per hierarchy
    (`0::/system.slice/<unit>`) and the same unit can appear in several; reading only the first line,
    or only the last path component of one, is how a `--user` runner's segment goes missing.
    """
    return [seg for seg in re.split(r"[/\n]", text) if seg]


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# THE PROTECTED SET — computed ONCE, before any orphan is selected
# ═══════════════════════════════════════════════════════════════════════════════════════════════
def protected_pids(ctx: "Context", cen: Census,
                   idents: dict[int, Identity]) -> frozenset[int]:
    """Every pid this tool must never signal, however orphaned it looks.

    The ORDER of the groups is the order of their measured cost when wrong: the runner's own
    supervision chain first (killing it destroys a live job AND the runner), then the admin scripts,
    then this process's own ancestry (self-preservation, so the tool cannot be the first thing it
    kills).

    ⛔ THE ANCESTOR HALF IS NOT A REFINEMENT. A detached `run.sh` at `PPID == 1` is byte-for-byte the
    shape of a leaked job root — same parent, same age direction, same slot-owned paths. What
    distinguishes it is that its child `RunnerService.js` (or the worker under it) is ALIVE, which is
    only visible by walking UP from the live process, never by inspecting the candidate.
    """
    procs = cen.procs
    protected: set[int] = {1}

    # (a) every live worker / listener / RunnerService.js, PLUS every ancestor of each
    for pid, ident in idents.items():
        if ident.kind in ("worker", "listener", "service-js"):
            protected.add(pid)
            protected.update(ancestors(pid, procs))

    # (b) the units' own MainPIDs — REMOVED, and the removal is the fix (#4428 review). A `MainPID=`
    # scan of the unit FILE can never find one: `MainPID` is a systemd RUNTIME property, reported by
    # `systemctl show`, and is not a valid `[Service]` directive — measured against the four live
    # `actions.runner.*.service` units on a runner host, whose text carries only Description/After/
    # ExecStart/User/WorkingDirectory/KillMode/KillSignal/TimeoutStopSec/WantedBy. The arm was therefore
    # DEAD, while the header and the carrier table advertised it as the fallback for a listener this uid
    # cannot read — an inert protection claim, which is worse than no claim because a later reader would
    # widen the ownership rules believing it was covered. ⛔ Do NOT re-add it from the file: if such a
    # fallback is ever needed, read it with `systemctl show -p MainPID --value <unit>` and abstain on a
    # failed read. What actually protects a listener is group (a) — its own process identity plus every
    # ancestor to PID 1.

    # (c) a registration / service-install / self-update in flight, and anything staging an update
    for pid, proc in procs.items():
        if any(os.path.basename(tok) in ADMIN_SCRIPTS for tok in proc.cmdline):
            protected.add(pid)
            continue
        if any(under(real(tok), stage) for tok in proc.abs_paths() for stage in ctx.update_dirs):
            protected.add(pid)

    # (d) Runner.PluginHost — protected ONLY while its own Runner.Worker is alive. The #4428 leak is
    # exactly an ORPHANED plugin host at PPID 1, so protecting the name unconditionally would keep
    # one of the leak's own members for ever.
    live_workers = {pid for pid, ident in idents.items() if ident.kind == "worker"}
    for pid, ident in idents.items():
        if ident.kind == "plugin-host" and live_workers.intersection(ancestors(pid, procs)):
            protected.add(pid)

    # (e) this process and every ancestor of it, up to PID 1
    me = os.getpid()
    protected.add(me)
    protected.update(ancestors(me, procs))
    return frozenset(protected)


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# OWNERSHIP — the 3 tiers, and the one rule that makes a root reapable
# ═══════════════════════════════════════════════════════════════════════════════════════════════
def ownership(ctx: "Context", proc: Proc, unit_slot: dict[str, str | None]
              ) -> tuple[str | None, str] | None:
    """(slot realpath | None for "some slot", tier) when a slot OWNS this process, else None.

    Tier 1 is checked first because it is the only tier that cannot be shed: cgroup membership is
    inherited from the unit. Tiers 2 and 3 are path/env evidence, which a process can acquire by
    accident (a human's shell cd'd into `_work`), so they are checked only when tier 1 is absent.
    """
    if proc.cgroup:
        for segment in cgroup_segments(proc.cgroup):
            if RUNNER_UNIT_SEGMENT.match(segment):
                return (unit_slot.get(segment) or None), "tier1"

    job_dirs = list(ctx.job_dirs)
    for token in proc.abs_paths():
        rp = real(token)
        for root, slot in job_dirs:
            if under(rp, root):
                return slot, "tier2"

    env = read_environ(ctx.proc_root, proc.pid)
    if env and env.get("RUNNER_TRACKING_ID"):
        for key in ("RUNNER_TEMP", "RUNNER_WORKSPACE", "GITHUB_WORKSPACE"):
            value = env.get(key)
            if not value:
                continue
            rp = real(value)
            for root, slot in ctx.work_dirs:
                if under(rp, root):
                    return slot, "tier3"
    return None


def blocks_reap(root_start: int, slot: str | None, workers: dict[str | None, list[int]]) -> bool:
    """True when a live worker of the owning slot could be this candidate's ancestor.

    ⛔ THE TEST IS "STARTED BEFORE", AND THAT IS THE WHOLE INSIGHT. A descendant cannot predate its
    ancestor, so a candidate that started BEFORE every live worker of its slot cannot belong to any of
    them — that is the proof, and it is why the floor alone is not enough. The converse is the
    protection: a worker that started BEFORE the candidate could own it, so the candidate is spared.
    A slot with no live worker has nothing to clear and the candidate is reapable.

    ⚠️ A worker read as slot `None` (tier-1 ownership whose unit maps to no directory) still votes,
    because "some slot" is exactly the case where we cannot narrow the question.
    """
    relevant = list(workers.get(slot, [])) if slot is not None else []
    if slot is not None:
        relevant += workers.get(None, [])
    else:
        for starts in workers.values():
            relevant += starts
    return any(start < root_start for start in relevant)


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# THE PLAN
# ═══════════════════════════════════════════════════════════════════════════════════════════════
@dataclass
class Root:
    pid: int
    slot: str | None
    tier: str
    age_s: float
    starttime: int


@dataclass
class Plan:
    roots: list[Root] = field(default_factory=list)
    descendants: list[int] = field(default_factory=list)

    @property
    def targets(self) -> list[int]:
        return [r.pid for r in self.roots] + list(self.descendants)


def plan_reap(ctx: "Context", cen: Census, idents: dict[int, Identity],
              protected: frozenset[int], unit_slot: dict[str, str | None]) -> Plan:
    """Select the orphan ROOTS, then the non-protected subtree under each.

    The five conditions on a root are cumulative and each is a different failure: `PPID == 1` says it
    was reparented, the protected set says nobody claims it, the zombie check says it is not already
    dead, ownership says a runner slot made it, and the age/worker test says no live worker could
    still be its ancestor.
    """
    procs = cen.procs
    workers: dict[str | None, list[int]] = {}
    for pid, ident in idents.items():
        if ident.kind == "worker":
            workers.setdefault(ident.slot, []).append(procs[pid].starttime)

    plan = Plan()
    for pid, proc in sorted(procs.items()):
        if proc.ppid != 1 or pid in protected or proc.dead:
            continue
        owned = ownership(ctx, proc, unit_slot)
        if owned is None:
            continue
        slot, tier = owned
        age_s = cen.now - (proc.starttime / cen.clock_ticks)
        if age_s < ctx.min_age:
            continue
        if blocks_reap(proc.starttime, slot, workers):
            continue
        plan.roots.append(Root(pid=pid, slot=slot, tier=tier, age_s=age_s,
                               starttime=proc.starttime))

    kids = children_of(procs)
    seen: set[int] = set()
    for root in plan.roots:
        for pid in walk_subtree(root.pid, kids, procs, protected, seen):
            plan.descendants.append(pid)
    return plan


def walk_subtree(root_pid: int, kids: dict[int, list[int]], procs: dict[int, Proc],
                 protected: frozenset[int], seen: set[int]) -> list[int]:
    """Every reapable descendant of `root_pid`, depth-first.

    ⛔ A PROTECTED NODE IS A FENCE: the walk stops there and does not continue through it. Continuing
    would collect the children of a process we just decided belongs to somebody else — the runner's
    own supervision chain is mostly children of protected nodes, so "filter protected, keep walking"
    is how a reaper reaches a live job.
    """
    out: list[int] = []
    stack = list(kids.get(root_pid, []))
    while stack:
        pid = stack.pop()
        if pid in protected or pid in seen:
            continue
        proc = procs.get(pid)
        if proc is None or proc.dead:
            continue
        seen.add(pid)
        out.append(pid)
        stack.extend(kids.get(pid, []))
    return out


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# DELIVERY — pidfd, two re-verifications, and a hermetic seam
# ═══════════════════════════════════════════════════════════════════════════════════════════════
def pidfd_available() -> tuple[object, object] | None:
    """(pidfd_open, pidfd_send_signal) when this platform has them, else None.

    Probed DYNAMICALLY at the point of use, not caught from a failed call: `signal.pidfd_send_signal`
    is absent (not raising) on a host without it, and an `AttributeError` raised mid-reap would leave
    a half-TERMed subtree with no decision recorded.
    """
    opener = getattr(os, "pidfd_open", None)
    sender = getattr(signal, "pidfd_send_signal", None)
    if opener is None or sender is None:
        return None
    return opener, sender


class Delivered:
    """What was actually signalled, so verification asks about the right incarnations only."""

    def __init__(self) -> None:
        self.sent: list[tuple[int, int, int]] = []   # (pid, starttime, signal)
        self.changed: list[int] = []
        self.gone: list[int] = []
        self.denied: list[int] = []
        # True when the post-TERM re-walk could not be taken: see `reap`. It is a field of the DELIVERY
        # because it is a fact about what this pass did and could not verify, not about the census.
        self.rewalk_failed = False


def send_one(ctx: "Context", pid: int, expect_start: int, sig: int) -> str:
    """Signal one pid, or say why not. Returns `sent` | `gone` | `changed`; raises PermissionError.

    ⛔ THE STARTTIME IS RE-READ IMMEDIATELY BEFORE THE DELIVERY. The census is minutes old by the time
    the TERM wave runs, and a pid recycled in that window would be a wrong kill — the failure this
    whole design exists to prevent. `pidfd` closes the remaining window (it pins the incarnation the
    fd was opened against), but it is opened BY PID, so this read is what makes the open safe.
    """
    stat = read_stat(ctx.proc_root, pid)
    if stat is None:
        return "gone"
    _state, _ppid, starttime = stat
    if starttime != expect_start:
        return "changed"
    if ctx.signal_log:
        with open(ctx.signal_log, "a", encoding="utf-8") as f:
            f.write(f"{pid}\t{sig}\t{starttime}\n")
        return "sent"
    pair = pidfd_available()
    if pair is None:                      # unreachable: main() refuses --apply without them
        raise CensusError("pidfd is unavailable but --apply was armed")
    opener, sender = pair
    fd = opener(pid)                      # ProcessLookupError = gone; PermissionError = EPERM
    try:
        sender(fd, sig)
    finally:
        os.close(fd)
    return "sent"


def still_alive(ctx: "Context", pid: int, expect_start: int) -> bool:
    """True when `pid` is the SAME incarnation and has not exited or become a zombie.

    ⛔ A ZOMBIE IS DEAD. It holds a pid and a stat line but runs nothing, so counting it as a survivor
    would make every pass that killed a child of a live shell report failure for ever.
    """
    stat = read_stat(ctx.proc_root, pid)
    if stat is None:
        return False
    state, _ppid, starttime = stat
    if starttime != expect_start:
        return False                      # recycled: ours is gone
    return state != "Z"


def reap(ctx: "Context", cen: Census, plan: Plan) -> tuple[Delivered, list[int]]:
    """TERM the plan, RE-WALK what survived, KILL, and verify. Returns (deliveries, survivors)."""
    procs = cen.procs
    delivered = Delivered()

    def _hit(pid: int, starttime: int, sig: int) -> None:
        try:
            outcome = send_one(ctx, pid, starttime, sig)
        except PermissionError:
            delivered.denied.append(pid)
            return
        except ProcessLookupError:
            delivered.gone.append(pid)
            return
        if outcome == "sent":
            delivered.sent.append((pid, starttime, sig))
        elif outcome == "gone":
            delivered.gone.append(pid)
        else:
            delivered.changed.append(pid)

    wave = [(pid, procs[pid].starttime) for pid in plan.targets if pid in procs]
    for pid, starttime in wave:
        _hit(pid, starttime, signal.SIGTERM)

    # ⛔ THE RE-WALK IS NOT PARANOIA (#4428). A leaked job descendant is very often a SHELL whose
    # children respawn on demand: between the TERM and the KILL the tree can grow, and a plan frozen
    # at TERM time leaves the new children behind — the reap then reports success over a population
    # that is still running. So the census is taken AGAIN and the survivors' CURRENT children are
    # re-collected under the same ownership rules.
    if ctx.term_grace > 0 and wave:
        time.sleep(ctx.term_grace)
    fresh = None
    if wave:
        try:
            if ctx.simulate_rewalk_failure:
                raise CensusError("simulated re-walk census failure (--simulate-rewalk-failure)")
            fresh = census(ctx)
        except CensusError:
            # ⛔ THE RE-WALK IS THE ONLY THING THAT CATCHES A CHILD RESPAWNED DURING `--term-grace`, so
            # "it raised, carry on" is not a benign degradation: the TERM wave has ALREADY been
            # delivered, a new child may now be running, and `survivors` below only asks about pids we
            # signalled — the child is neither signalled nor reported. The earlier comment here claimed
            # "the verification below still runs on the OLD census", which is false: the OLD census
            # cannot contain a process that did not exist when it was taken. So the pass records the
            # fact and can no longer certify itself clean (see `rewalk_failed` in `main`).
            fresh = None
            # ⛔ ON `delivered`, NOT ON A LOCAL (`main` reads only this field). A first cut set a local
            # here, so the whole exit-3 arm below was INERT and a pass whose re-walk raised still
            # printed `outcome=reaped` and exited 0 — the same false PASS the arm exists to remove,
            # reintroduced by the fix for it (caught by review cycle 3).
            delivered.rewalk_failed = True
    if fresh is not None and delivered.sent:
        fresh_procs = fresh.procs
        fresh_idents = {pid: identify(p, ctx.slots, ctx.unit_slot) for pid, p in fresh_procs.items()}
        fresh_protected = protected_pids(ctx, fresh, fresh_idents)
        kids = children_of(fresh_procs)
        seen: set[int] = set()
        for pid, starttime, _sig in list(delivered.sent):
            if not still_alive(ctx, pid, starttime):
                continue
            for child in walk_subtree(pid, kids, fresh_procs, fresh_protected, seen):
                if child in [t for t, _s, _g in delivered.sent]:
                    continue
                _hit(child, fresh_procs[child].starttime, signal.SIGKILL)

    # A TERM'd pid that is still alive is not a failure on its own — it is exactly what the KILL
    # wave is for. Only the TERM entries are killed: a child already KILLed in the re-walk above
    # must not be signalled twice, because the second delivery would be to a pid this process has
    # already proved dead-and-recycled.
    kill_wave = [(pid, starttime) for pid, starttime, sig in delivered.sent if sig == signal.SIGTERM]
    for pid, starttime in kill_wave:
        _hit(pid, starttime, signal.SIGKILL)

    # ⛔ VERIFICATION ONLY ASKS ABOUT PIDS WE ACTUALLY SIGNALLED. In `--signal-log` mode nothing was
    # delivered, so every target is trivially "alive" and a verification that ran anyway would report
    # the seam as a mass failure. That asymmetry is declared in the docstring; `--simulate-survivors`
    # is the only way to reach this arm hermetically.
    survivors: list[int] = []
    if not ctx.signal_log:
        for pid, starttime, _sig in delivered.sent:
            if still_alive(ctx, pid, starttime):
                survivors.append(pid)
    for pid in ctx.simulate_survivors:
        if pid not in survivors:
            survivors.append(pid)
    return delivered, survivors


# ═══════════════════════════════════════════════════════════════════════════════════════════════
# CONTEXT, REPORT, AND THE EXITS
# ═══════════════════════════════════════════════════════════════════════════════════════════════
@dataclass
class Context:
    proc_root: str = "/proc"
    unit_dir: str = "/etc/systemd/system"
    min_age: float = DEFAULT_MIN_AGE
    term_grace: float = DEFAULT_TERM_GRACE
    apply: bool = False
    as_json: bool = False
    signal_log: str | None = None
    simulate_survivors: tuple[int, ...] = ()
    # Hermetic seam: exercise the exit-3 re-walk arm (see `--simulate-rewalk-failure`).
    simulate_rewalk_failure: bool = False
    state_dir: str = ""
    slots: set[str] = field(default_factory=set)
    unit_slot: dict[str, str | None] = field(default_factory=dict)
    # Derived ONCE from `slots` (see `derive_slot_dirs`): both are asked per-process, and rebuilding
    # them inside those loops would re-stat every slot for every pid on the box.
    job_dirs: tuple[tuple[str, str], ...] = ()
    work_dirs: tuple[tuple[str, str], ...] = ()
    update_dirs: tuple[str, ...] = ()
    now_resolved: float = 0.0
    clock_ticks: int = 100

    @property
    def dry_run(self) -> bool:
        return not self.apply


def derive_slot_dirs(ctx: Context) -> None:
    """The two per-slot directories the job-path tiers ask about, resolved once.

    `_work` and `_tmp` are the directories the VENDOR uses for job I/O (`HostContext.GetDirectory`
    resolves `Work` and `Temp` under the install root), so they are what tier 2 and tier 3 name.
    `_update` is the self-update staging directory, and it is the one protected path: a process
    staging an update is the runner rewriting itself, never a leaked job.
    """
    job: list[tuple[str, str]] = []
    work: list[tuple[str, str]] = []
    update: list[str] = []
    for slot in sorted(ctx.slots):
        work.append((real(os.path.join(slot, "_work")), slot))
        job.append((real(os.path.join(slot, "_work")), slot))
        job.append((real(os.path.join(slot, "_tmp")), slot))
        stage = os.path.join(slot, "_update")
        if os.path.isdir(stage):
            update.append(real(stage))
    ctx.job_dirs = tuple(job)
    ctx.work_dirs = tuple(work)
    ctx.update_dirs = tuple(update)


def state_log_path(ctx: Context) -> str:
    return os.path.join(ctx.state_dir, STATE_LOG_NAME)


def write_state_log(ctx: Context, summary: str) -> str | None:
    """Append ONE structured line. Returns a note when the write could not happen, else None.

    ⛔ A DRY RUN NEVER CREATES THE STATE DIRECTORY. Creating it would make a read-only question leave
    a trace on the box — and the timer's first pass on a fresh host is a dry run, so the tool would
    create the very directory it then reports having written to. An EXISTING directory is appended to,
    because a dry run's summary is the evidence an operator asks for.
    """
    path = state_log_path(ctx)
    try:
        if ctx.dry_run and not os.path.isdir(ctx.state_dir):
            return f"state-log not written: {ctx.state_dir} does not exist and a dry run does not create it"
        os.makedirs(ctx.state_dir, exist_ok=True)
        with open(path, "a", encoding="utf-8") as f:
            f.write(summary + "\n")
    except OSError as exc:
        return f"state-log not written ({path}): {exc.strerror or exc}"
    return None


def summarise(ctx: Context, plan: Plan, delivered: Delivered, survivors: list[int],
              outcome: str, code: int, notes: list[str], container_excluded: int) -> dict:
    """The one object both `--json` and the state log are derived from — one shape, not two."""
    return {
        "tool": "reap-runner-orphans",
        "mode": "apply" if ctx.apply else "dry-run",
        "proc_root": ctx.proc_root,
        "slots": sorted(ctx.slots),
        "container_excluded": container_excluded,
        "min_age_s": ctx.min_age,
        "term_grace_s": ctx.term_grace,
        "signal_log": ctx.signal_log,
        "roots": [{"pid": r.pid, "slot": r.slot, "tier": r.tier, "age_s": round(r.age_s, 3)}
                  for r in plan.roots],
        "descendants": list(plan.descendants),
        "signalled": [{"pid": pid, "signal": sig} for pid, _st, sig in delivered.sent],
        "gone_before_signal": list(delivered.gone),
        "recycled_before_signal": list(delivered.changed),
        "permission_denied": list(delivered.denied),
        "survivors": list(survivors),
        "outcome": outcome,
        "exit": code,
        "notes": list(notes),
    }


def state_line(ctx: Context, plan: Plan, delivered: Delivered, survivors: list[int],
               outcome: str, code: int) -> str:
    """The append-only summary. Structured `key=value`, no prose, one line per pass."""
    return (
        "{ts} tool=reap-runner-orphans mode={mode} roots={roots} descendants={descendants} "
        "signalled={signalled} survivors={survivors} denied={denied} outcome={outcome} exit={code}"
    ).format(
        ts=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        mode="apply" if ctx.apply else "dry-run",
        roots=len(plan.roots),
        descendants=len(plan.descendants),
        signalled=len(delivered.sent),
        survivors=len(survivors),
        denied=len(delivered.denied),
        outcome=outcome,
        code=code,
    )


def emit(ctx: Context, plan: Plan, delivered: Delivered, survivors: list[int],
         container_excluded: int, notes: list[str], outcome: str, code: int) -> None:
    """Print the decision: one machine-readable object, or the prose an operator reads."""
    summary = summarise(ctx, plan, delivered, survivors, outcome, code, notes, container_excluded)
    if ctx.as_json:
        print(json.dumps(summary, indent=2, sort_keys=True))
        return
    print(f"reap-runner-orphans: mode={'apply' if ctx.apply else 'dry-run'} "
          f"proc-root={ctx.proc_root} slots={len(ctx.slots)} min-age={ctx.min_age:g}s "
          f"container-excluded={container_excluded}")
    if not ctx.slots:
        print("  ⚠️  NO RUNNER SLOT WAS DISCOVERED — a measured empty population, not a clean box: "
              "nothing can be proven slot-owned, so nothing can be reaped. Check the install layout "
              "against the globs in this file's header.")
    for root in plan.roots:
        print(f"  ROOT   pid={root.pid} slot={root.slot or '<some slot>'} tier={root.tier} "
              f"age={root.age_s:.0f}s starttime={root.starttime}")
    for pid in plan.descendants:
        print(f"  CHILD  pid={pid}")
    if delivered.sent:
        for pid, _start, sig in delivered.sent:
            print(f"  SIGNAL pid={pid} sig={sig}")
    for pid in delivered.changed:
        print(f"  SKIP   pid={pid} reason=starttime-changed (the pid was recycled before we signalled it)")
    for pid in delivered.gone:
        print(f"  SKIP   pid={pid} reason=already-gone")
    for pid in delivered.denied:
        print(f"  PERM   pid={pid} owner_uid={owner_uid(ctx.proc_root, pid)} ours={os.getuid()} "
              f"— a PROVEN orphan this uid may not signal (fix the UID, not the reaper)")
    for pid in survivors:
        print(f"  SURVIVOR pid={pid} reason=alive-after-SIGKILL")
    for note in notes:
        print(f"  NOTE   {note}")
    print(f"  => {len(plan.roots)} root(s), {len(plan.descendants)} descendant(s), "
          f"{len(delivered.sent)} signal(s), {len(survivors)} survivor(s) — outcome={outcome} "
          f"(exit {code})")


def main() -> int:
    ap = argparse.ArgumentParser(
        prog="reap-runner-orphans.py",
        description="Reap job descendants a self-hosted Actions runner leaked to PID 1.",
    )
    ap.add_argument("--apply", action="store_true",
                    help="deliver the signals (default is a dry run that only prints the plan)")
    # `--dry-run` exists as an EXPLICIT flag even though it is the default: a timer or a caller that
    # wants to be unambiguous should not have to omit a flag to get the safe mode, and an operator
    # reading a unit file should see the mode spelled out.
    ap.add_argument("--dry-run", action="store_true",
                    help="print the plan and signal nothing (the default)")
    ap.add_argument("--min-age", type=float, default=DEFAULT_MIN_AGE,
                    help=f"seconds a reparented process must be old before it is a candidate "
                         f"(default {DEFAULT_MIN_AGE:g})")
    ap.add_argument("--term-grace", type=float, default=DEFAULT_TERM_GRACE,
                    help=f"seconds SIGTERM gets before the re-walk and SIGKILL (default "
                         f"{DEFAULT_TERM_GRACE:g})")
    ap.add_argument("--proc-root", default="/proc", help="the proc tree to read (hermetic seam)")
    ap.add_argument("--unit-dir", default="/etc/systemd/system",
                    help="where actions.runner.*.service lives")
    ap.add_argument("--now", type=float, default=None,
                    help="override the /proc/uptime reading used for ages (hermetic seam)")
    ap.add_argument("--clock-ticks", type=int, default=None,
                    help="override os.sysconf('SC_CLK_TCK') for starttime (hermetic seam)")
    ap.add_argument("--signal-log", default=None,
                    help="append `pid<TAB>signal<TAB>starttime` and deliver NOTHING (hermetic seam)")
    ap.add_argument("--simulate-survivors", default="",
                    help="comma-separated pids to report as survivors (exercises the exit-4 arm)")
    # Same precedent as `--simulate-survivors`: the arm it exercises has no fixture that can reach it
    # (a census that succeeds and then fails needs a hook between the two calls), and an exit path
    # nothing can execute is an exit path that rots — this one DID rot: the first version set its flag
    # on a local, and no test could notice.
    ap.add_argument("--simulate-rewalk-failure", action="store_true",
                    help="pretend the post-TERM re-walk census failed (exercises the exit-3 arm)")
    ap.add_argument("--state-dir", default=None,
                    help="state log directory (also REAP_RO_STATE_DIR; "
                         "default $HOME/.pi/agent/state)")
    ap.add_argument("--json", action="store_true", help="machine-readable object on stdout")
    args = ap.parse_args()

    if args.apply and args.dry_run:
        print("reap-runner-orphans: --apply and --dry-run are mutually exclusive", file=sys.stderr)
        return EXIT_USAGE

    state_dir = args.state_dir or os.environ.get("REAP_RO_STATE_DIR") or os.path.join(
        os.environ.get("HOME") or os.path.expanduser("~"), ".pi", "agent", "state")
    try:
        simulated = tuple(int(tok) for tok in args.simulate_survivors.split(",") if tok.strip())
    except ValueError:
        print("reap-runner-orphans: --simulate-survivors takes comma-separated pids", file=sys.stderr)
        return EXIT_USAGE

    clock = args.clock_ticks
    if clock is None:
        try:
            clock = int(os.sysconf("SC_CLK_TCK"))
        except (ValueError, OSError, AttributeError):
            clock = 100
    if clock <= 0:
        print(f"reap-runner-orphans: --clock-ticks must be positive (got {clock})", file=sys.stderr)
        return EXIT_USAGE

    ctx = Context(proc_root=args.proc_root, unit_dir=args.unit_dir, min_age=args.min_age,
                  term_grace=args.term_grace, apply=args.apply, as_json=args.json,
                  signal_log=args.signal_log, simulate_survivors=simulated, state_dir=state_dir,
                  clock_ticks=clock, simulate_rewalk_failure=args.simulate_rewalk_failure)

    # ── gate 1: the platform can deliver at all ────────────────────────────────────────────────
    # ⛔ REFUSE, DO NOT FALL BACK TO `kill`. Without pidfd the delivery cannot be pinned to the
    # incarnation the starttime check saw, and a reaper that can signal the wrong process on a pid
    # recycle is worse than one that does not run on that host. `--signal-log` is exempt by design:
    # it delivers nothing.
    if ctx.apply and ctx.signal_log is None and pidfd_available() is None:
        print("reap-runner-orphans: REFUSED — --apply needs os.pidfd_open + "
              "signal.pidfd_send_signal to pin a pid to its incarnation, and this platform has "
              "neither. Run with --signal-log to record the decision without delivering it.",
              file=sys.stderr)
        return EXIT_CENSUS

    # ── gate 2: the census ─────────────────────────────────────────────────────────────────────
    try:
        now = args.now if args.now is not None else read_uptime(ctx.proc_root)
    except CensusError as exc:
        print(f"reap-runner-orphans: CENSUS REFUSED — {exc}", file=sys.stderr)
        return EXIT_CENSUS
    ctx.now_resolved = now
    try:
        cen = census(ctx)
    except CensusError as exc:
        print(f"reap-runner-orphans: CENSUS REFUSED — {exc}", file=sys.stderr)
        return EXIT_CENSUS

    units, notes = load_units(ctx)
    ctx.unit_slot = {u.name: u.slot for u in units}
    ctx.slots, slot_notes = discover_slots(ctx, units)
    notes.extend(slot_notes)
    derive_slot_dirs(ctx)

    idents = {pid: identify(proc, ctx.slots, ctx.unit_slot) for pid, proc in cen.procs.items()}

    # ⛔ FAIL CLOSED ON AN UNPLACEABLE WORKER. A live worker we cannot place means the census cannot
    # say which slot is busy — so it cannot say which slot is idle either, and every candidate in the
    # run would be selected on a blindness. Refusing is the only honest answer: exit 3 names the pid.
    orphans_kind = [pid for pid, ident in idents.items()
                    if ident.kind == "worker" and ident.slot is None]
    if orphans_kind:
        named = ", ".join(str(pid) for pid in sorted(orphans_kind)[:10])
        print(f"reap-runner-orphans: CENSUS REFUSED — {len(orphans_kind)} live Runner.Worker "
              f"process(es) cannot be attributed to any runner slot (pid {named}). Its slot cannot "
              f"be known to be idle, so no orphan can be safely selected.", file=sys.stderr)
        return EXIT_CENSUS

    protected = protected_pids(ctx, cen, idents)
    plan = plan_reap(ctx, cen, idents, protected, ctx.unit_slot)

    if ctx.dry_run:
        code = EXIT_ORPHANS if plan.roots else EXIT_OK
        outcome = "orphans-found" if plan.roots else "clean"
        note = write_state_log(ctx, state_line(ctx, plan, Delivered(), [], outcome, code))
        if note:
            notes.append(note)
        emit(ctx, plan, Delivered(), [], cen.container_excluded, notes, outcome, code)
        return code

    delivered, survivors = reap(ctx, cen, plan)
    if delivered.rewalk_failed:
        notes.append(
            "re-walk census FAILED after the TERM wave — a child that respawned during "
            "--term-grace may be running and is NOT in this report, so this pass cannot certify "
            "the tree clean")
    if survivors or delivered.denied:
        code = EXIT_SURVIVORS
        outcome = "survivors" if survivors else "permission-denied"
    elif delivered.rewalk_failed:
        # A census we could not take is exit 3, not 0: "could not measure" and "clean" are different
        # answers, and the second is the one that gets a leak left in place for another 5 minutes.
        code = EXIT_CENSUS
        outcome = "rewalk-failed"
    else:
        code = EXIT_OK
        outcome = "reaped" if delivered.sent else "clean"
    note = write_state_log(ctx, state_line(ctx, plan, delivered, survivors, outcome, code))
    if note:
        notes.append(note)
    emit(ctx, plan, delivered, survivors, cen.container_excluded, notes, outcome, code)
    return code


if __name__ == "__main__":
    sys.exit(main())
