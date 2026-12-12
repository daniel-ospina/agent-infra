---
title: "Process scope — preventing orphans, and what a scan can never cover (#1142)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-03
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, builtin-tools, fleet
---

# Process scope — preventing orphans, and what a scan can never cover

One place that pins **how a test or lane invocation is contained**, what the containment can actually
promise on each platform, and where detection still has to carry the load. Delivered by
agent-infra#1142.

## The measured defect

Not "the reaper missed one process". Three children of `tests/review-pr/run.sh` runners were alive
**sixteen days** at ~50 % of a core each (~1.5 cores), inside a *nested* fixture tree
(`.worktrees/…/.worktrees/…`), and they **respawning whenever a child was killed because the parent
loop survived**. Host load **379 → 81** after killing the children *and* their drivers. The original
report is the same shape at 4.5 h / 135 CPU-minutes, with one addition: its `cwd` had already been
deleted — the tell that the harness finished and cleaned up while its child kept running.

## Verdict: prevention is load-bearing, detection is the backstop

| | what it does | completeness |
|---|---|---|
| **Prevention** (`scripts/lib/exec-scope.sh`) | creates a scope *before* the work starts and tears it down when the invocation ends, **including on abnormal exit** | complete on Linux (cgroup v2), **escapable** on macOS (process group) |
| **Detection** (`scripts/orphan-reap.py`) | walks `ps`, classifies, and signals what has no owner | a scan: recognises an orphan by its symptoms, so it can miss |

**Prevention is load-bearing because detection cannot be complete on macOS.** There is no
`PR_SET_CHILD_SUBREAPER` and no cgroup there, so a scan must decide from symptoms — and a process that
keeps a live `cwd`, a plausible argv and a quiet CPU looks exactly like work. That is how a 16-day leak
hides from every census we have. Prevention does not need to recognise anything.

## The two backends are NOT equivalent — stated, not glossed

| backend | platform | what it collects | limit |
|---|---|---|---|
| **cgroup v2 subtree**, torn down with `cgroup.kill` | Linux | every process in the subtree, **including one that called `setsid()`** — membership is inherited and cannot be shed | needs a delegated subtree; absent on every macOS host |
| **process group** (`setpgrp`/`setsid` before `exec`, `kill -- -PGID`) | POSIX, incl. macOS | every ordinary descendant — which is the measured leak class, because a suite's children do not call `setsid` | **escapable**: a child that creates its own session/group leaves ours, and on macOS nothing can follow it |

`exec-scope.sh` prefers the cgroup arm wherever it exists and **says which one it used**
(`EXEC-SCOPE mechanism=…`). `EXEC_SCOPE_MECHANISM=cgroup` makes the complete arm *required*: on a host
without it the tool exits 2 rather than silently degrading. That distinction is the whole point —
nobody should believe they are on the complete arm when they are on the escapable one.

## The prevention that already ships, and the one gap it leaves

Two of this repo's own runners already do group teardown, and both were verified rather than assumed:

- `scripts/run-bash-shards.sh` — `shard_kill_group "$shard_bg_group"` on the **normal-completion** path
  (a shard that backgrounds a child and exits 0 leaves it collected), and the same call on the timeout
  path.
- `scripts/lib/bounded.sh` — `tb_watchdog` puts the bounded command in its own group under `set -m` and
  signals `-pgid`.

What neither covers is the case `exec-scope.sh` exists for: an invocation started **without** either of
them, which on macOS is what a `tests/…/run.sh` driver started by hand, by a lane, or by another suite
actually is.

### ⛔ `exec-scope.sh` is shipped as a PRIMITIVE, and NOTHING INVOKES IT YET

Stated plainly because it was implied otherwise until #4307's review: **no runner, dispatch path or
suite in this repo calls `scripts/lib/exec-scope.sh`.** `git grep -n exec-scope` outside the wrapper and
its own suite returns prose and one unit-file marker (that marker has since been corrected). Nothing
sets `EXEC_SCOPE_MECHANISM`, so **nothing is on the complete arm**, and the measured 16-day class is
unchanged in practice by this file's existence. It is not "prevention deployed"; it is prevention
**available**, with real arms and mutations proving the tool, and no adopter.

Its adoption is tracked on **issue #4329**. It is deliberately not wired into
`scripts/orchestrator-harness/nonblocking-dispatch.sh`: that path `disown`s its workers so they outlive
the pass, and wrapping it in a scope that tears down at the end of the invocation is the behaviour
#2716's `KillMode=process` exists to prevent. The first real adoption has to be an invocation whose
descendants are meant to die with it.

## The runner host: a third-party leaker, so prevention AND detection are both needed (#4428)

Everything above is about orphans **our** invocations create. `actions/runner` creates its own, and it
does it in a way that is worse than a plain orphan, because **both of its cleanup paths run inside the
process it kills**.

- `Runner.Listener` hits its cancellation timeout and `SIGKILL`s `Runner.Worker` (`exit code 137`).
  The `RUNNER_TRACKING_ID` orphan sweep AND `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` both execute **inside**
  `Runner.Worker` at clean exit, so an `exit 137` skips both: the job's descendants (`actions/cache`'s
  `save-only` node process, `_work/_temp/*.sh`, a test server) are reparented to PID 1 and keep running.
- `svc.sh` ships **`KillMode=process`**, so even when the unit stops or is OOM-killed, systemd collects
  nothing and the processes keep running **inside the dead unit's cgroup**. Measured: dozens of
  CPU-spinning `save-only` processes, up to **16 days**, on a runner host whose peers then starved.

So this class needs three layers, and they answer three different questions:

| layer | artifact | what it answers | why the others cannot |
|---|---|---|---|
| **cgroup containment** | a drop-in (`Slice=`, `KillMode=mixed`, `TimeoutStopSec=90s`) installed on each `actions.runner.*.service` | "when the unit stops, does the kernel collect what it leaked?" | `KillMode=control-group` would `SIGTERM` an in-flight job and a self-update; `mixed` signals `MainPID` first and `SIGKILL`s the remaining cgroup on exit/timeout |
| **periodic reaper** | `scripts/reap-runner-orphans.py` on a 5-minute timer | "what was reparented while the unit was still RUNNING?" | containment is a teardown, and a leak that never stops the unit is never torn down |
| **workflow fix** | the workflow's own `if:` on cache-save steps (`tortoise#15856`) | "why is a cancelled job saving a cache at all?" | it removes the trigger, not the class |

⛔ **The reaper is NOT an ancestry walk, and reading it as one will get a supervisor killed.** A
reparented runner descendant has no ancestry left — `ppid==1` is the *normal* state of the runner's own
supervisor chain (`runsvc.sh` → `run-helper.sh` → `safe_sleep.sh` → `node RunnerService.js`). So the
load-bearing gate is a **job-descendant proof** (the slot's cgroup segment, a path under `<slot>/_work`
or `_tmp`, or `RUNNER_TRACKING_ID=` plus a workspace under that slot), and every runner supervisor is
protected **together with all of its ancestors up to PID 1**, computed **before** any candidate is
chosen. Root selection then additionally requires `PPID == 1`, a monotonic age floor, and either no
active `Runner.Worker` in that slot or a `starttime` older than the active worker's — so a job that is
merely quiet is never mistaken for a leak.

**Ownership boundaries, stated because two reapers on one population is how a kill becomes a
mystery.** Docker **CI containers** (`falkordb-6673-*`) are `lane-container-reap.sh`'s (#3372, #4435);
this reaper carries **zero** container-reaping code and applies the `CONTAINER_CGROUP` pattern as an
**exclusion**, byte-for-byte the same predicate `orphan-reap.py` uses as its Gate 2/6. The drop-in is
`20-orphan-containment.conf` and declares only its own three keys, so it cannot silently override
`10-restart-and-memory.conf` (owned by `tortoise/tools/install-ci-runner-x64.sh`, #15861) or a box's
`10-tmpdir.conf`.

## `KillMode=process` — audited, not banned

`KillMode=process` is systemd's documented anti-pattern (`control-group` is the default *because* it
collects the whole cgroup, and cgroup membership survives `setsid`). Four shipped units nevertheless
set it, and each does so for a **recorded** reason (#2402: the unit's cgroup holds the *shared* tmux
server, so a cgroup teardown would kill every lane on the box; #2716: the unit backgrounds workers and
returns, so a cgroup teardown would kill the work it just dispatched; #4454: `eldato-ai-drainer.service`
is a `Type=oneshot` tick whose `ai-drainer.sh` backgrounds detached lanes through
`nonblocking-dispatch.sh` and RETURNS, so `control-group` SIGTERMed every lane it had just dispatched —
measured live as lanes vanishing with `exit 143` and no `.rc` after 1–3 model turns, 24 hours a day, on
all five cells). Reversing any of them is a **reopen** on its issue, never a tidy-up.

⛔ `#4454` ALSO SHOWED THE AUDIT'S OWN BLIND SPOT, WHICH IS WHY THE INSTALLER IS NOW IN IT. The unit
existed and passed because it carried **no** `KillMode=` at all — "absence is the correct state" is
true for a `Type=simple` unit and false for a oneshot that backgrounds its work — and
`pr-repair-loop.test.sh`'s harness-wide guard missed it too, because that guard keyed on the
DISPATCHER's filename (`nonblocking-dispatch.sh`) rather than on the tick that calls it. So:
`install-drainer-timer.sh` now REFUSES to render a unit whose effective `KillMode=` is not `process`,
and it is audited by this script as a renderer in its own right.

What was missing on all three is the other half: `process` leaves the unit's cgroup accumulating every
worker it ever detached, and nothing in systemd will ever collect them. So every `process` unit must now
carry **two** markers, in its own file, within reach of the directive:

```
# KILLMODE-PROCESS-JUSTIFIED(#<issue>): <the failure control-group causes here>
# KILLMODE-CONTAINMENT(#<issue>): <the mechanism that collects what this unit detaches>
```

`scripts/check-killmode-audit.sh` fails any unit that has one without the other, fails a duplicate
`KillMode=` (systemd takes the last, so the mode read first may not be in force), fails an unrecognised
mode, and refuses to certify an empty population (rc 2) rather than passing vacuously.
`scripts/check-killmode-audit.test.sh` is its suite, and its mutations prove each rule is load-bearing.

**What the audit measures, and what it cannot.** It measures that a containment is *named*, in the
unit's own file, in a form an operator can grep. It cannot verify that the named mechanism *runs* — and
a marker that named an unwired wrapper was certified exactly that way. So a marker may only name a
mechanism something invokes and a test asserts, or say plainly that it does not yet (#4329). Two
spellings are also handled explicitly: whitespace around `=` is ignored by systemd (`KillMode = process`
is the same directive as `KillMode=process`), so the audit tolerates it rather than reading the unit as
carrying no directive at all.

**macOS is already correct, measured rather than assumed:** launchd's analogue is
`AbandonProcessGroup`, and the audit reads the plists it can **see** and requires that none of them
sets it **true** (19 top-level plists read, 0 set. The four NESTED plist directories are not read
yet — that gap is #4329, and it is a population gap, not a measurement one). There is nothing to fix
there; the count is printed so the claim is a reading rather than a belief.

The audit reads the **value**, not the key: `<key>AbandonProcessGroup</key><false/>` is launchd's safe
default spelled out, so failing it would refuse a correct file while asserting it disables group
teardown.

## Detection: what the reaper now refuses, and what it still cannot see

`scripts/orphan-reap.py`'s orphan pool gates, in this order (safety first):

1. **a human's terminal wins everything** — any `Terminal.app`/`iTerm`/login-shell ancestor means
   `KEEP-HUMAN`, never signalled. This is the property that has nearly killed a human's session twice.
2. **container-owned** (`#1142`) — a process whose cgroup or ancestry names a container runtime is
   `CONTAINER-OWNED`: classified, **never signalled**, and never reported as reaped. Measured: four kills
   → eight processes within seconds, because the container restarts what we kill. **The container is the
   unit, not the process.**
3. registered launchd job; 4. designed daemon; 5. parked CPU (tolerance 0.10 s, stated); 6. age against
   this class's own distribution (2 h).

The apply path signals the **process group** when the candidate leads one, and the reading says which
primitive ran (`SIGTERM -> group N` vs `SIGTERM -> pid N`) — because the measured leak *respawning* after
a pid-only kill is exactly why a bare `SIGTERM -> pid` line is not evidence of a reap.

**Declared blind spots, and they are not abstentions of the same kind:**

- **macOS has no `/proc`**, so only the ancestry read is available for the container gate; a container
  there runs inside a VM this process cannot see into at all. The census can neither reap nor
  definitively exclude a VM's processes.
- a process inside a VM's PID namespace is invisible to any host-side scan.
- an interactive host missing from the `HUMAN` allowlist is a real gap (a list of owners is an
  allowlist, so a new terminal is a hole until added).

## One line to carry forward

> A pid is not a scope. Signal the group, own the cgroup, and if you cannot, say which one you did not
> get — a reaper that acts without printing the numbers it used is indistinguishable from one that
> guessed.
