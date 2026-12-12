---
title: "The AI drainer and the second controller — scheduled dispatch for a repo no controller drains"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-10-24
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-2281, ai-drainer, multi-repo-controller, fleet-inventory, orchestrator-bringup, systemd
---

# The AI drainer and the second controller

Two scheduled things that exist because **a repo with open PRs and no controller bound to it gets no
automatic dispatch at all** (agent-infra #2281). Both ship in this repo; both are **inert until an
operator activates them on a box**, and both are in the fleet inventory so their absence is visible.

| artefact | what it is | schedule |
|---|---|---|
| `scripts/orchestrator-harness/ai-drainer.sh` | fills the box to its **measured** lane capacity: each tick dispatches `target − alive` bounded lanes that make PRs mergeable and merge what goes green | 20 min (both platforms) |
| `scripts/orchestrator-harness/multi-repo-controller.sh` | a SECOND controller bound to another repo, with its own state dir and pin | 900 s **top-up** on macOS (it no-ops when the controller is alive); a **named SKIP on a cell** — the plist declares `FleetResident`, because its body never returns |
| `templates/launchd/com.eldato.ai-drainer.plist`, `com.eldato.ai-multi-repo.plist` | macOS jobs | rendered by `scripts/install-launchd.sh` |
| `templates/systemd/eldato-ai-drainer.{service,timer}` | the cell's clock | rendered by `scripts/orchestrator-harness/install-drainer-timer.sh` |

## What they are not

- **Not a second funnel.** The drainer does not pick candidates from the controller's queue; it walks
  a PR list and does the work. The real fix for #2281 (one dispatch that serves several repos) is
  still unbuilt, and this is the smallest thing that keeps a backlog moving while it is.
- **Not a second controller on the same state dir.** Two controllers on one `$O` fight over
  `.orch.lock`, `candidates.txt` and the lane registry; `multi-repo-controller.sh` refuses that by
  name (and refuses the primary's `HARNESS_PIN` for the same reason).
- **Not installed by the PR, and not installed by a plain `install-launchd.sh`.** Both plists render
  from **env-only** placeholders, so an unset variable makes the installer SKIP the template with a
  loud warning (the same convention `{{SWARM_ROOT}}` uses). That is deliberate: `install-launchd.sh`
  with no arguments installs *every* template, and `pi-bootstrap/setup.sh` runs exactly that on every
  Darwin box — a default here would put a lane **dispatcher** on the whole fleet and a **second
  controller** on every box.

## The target, the guards, and why the lock's scope changed

`ai-drainer.sh` dispatches nothing unless every guard holds, and each writes one line to
`$AI/logs/ai-drainer.log` saying **which** reading refused (a skip is the tick correctly doing
nothing, and it exits 0):

1. **the target is a measurement, not a number.** Per tick:

       target = min( cpu_ceiling , mem_ceiling , disk_ceiling )
       cpu_ceiling  = MAX_LANES = floor(ncpu × 5/2)         ← the fleet's 2026-10-17 lane ruling
       mem_ceiling  = floor( (MemAvailable − MIN_MEM_FREE_MB) × MEM_BUDGET_PCT/100 ÷ LANE_MEM_MB )
       disk_ceiling = floor( (free_disk − DISK_MIN_FREE_MB) ÷ DISK_LANE_NEED_MB )

   The **disk** term was missing until agent-infra#2159, and its absence is what a 100 %-full box
   looked like from inside this tick: `START: target=22 … dispatching 7` computed from memory and cores
   alone, then the spawn gate refused the first lane (`DISK-NOHEADROOM … free=1.7GB, need=2.0GB`) and
   the unit went RED — for a box fact, against a target the box could never reach. The per-lane
   requirement is not a new constant: it is `spawn-gate.sh`'s own `disk_lane_costs` /
   `disk_lane_need` classified against `SEED_REPO`, so the number that plans a lane and the number that
   refuses it are the SAME number (#3395's two-seams defect). It is repo-class dependent — 2,064 MB
   for a harness seed, 8,144 MB for a python one — and the `START:` line always prints `need=`.
   `DISK_MIN_FREE_MB` is that module's floor, not a second one, and it is resolved by the **same rules**:
   whole MB, at most 9 digits (the `is_limit` width cap — ≤999,999,999 MB ≈ 976 TB), and **no leading
   zero** (the module's `is_num` rejects every `0*` shape, so `007` is 500 MB to the gate; resolving it
   as 7 MB here would floor the plan on a number the gate disagrees with). An explicit
   `DISK_LANE_NEED_MB=0` disables the term and says so. ⛔ **TWO POLARITIES, AND THEY DIFFER ON PURPOSE** — a state
   directory with no usable module **DEGRADES**: one named `NOTE:`, `disk=off` on the line, and the
   tick plans from cores and memory, which is the pre-#2159 behaviour. It does **not** fail closed,
   because a new bound must not be able to take a box to ZERO because a file is missing (the
   inert-unit class, #3194) — a drainer that dispatches nothing is worse than one without a disk
   term. A **stated** `DISK_FREE_MB`/`DISK_LANE_NEED_MB` that is not whole megabytes, or is wider than
   9 digits (the cap `spawn-gate.sh`'s own `is_limit` applies — ≤999,999,999 MB ≈ 976 TB), **fails
   closed by name**: that is a fault in the reading the operator asserted, not an absent improvement.
   A module that *answers* a non-number is not that case — it is indistinguishable from "could not
   answer" and takes the degrade path above.
   The disk is also re-asked immediately before **each** `git worktree add`, because the target is
   computed once and the tick's own worktrees consume the free space it was planned from — a stop
   there is logged as `STOP: disk floor …` and exits **0**, since a full volume is a fact about the
   box, not a failed tick. ⚠️ **UNLESS `DISK_FREE_MB` IS STATED**: an injected reading IS the reading,
   so it is used for the re-ask too (that is what keeps a test hermetic), and the in-loop guard is
   then frozen at that value rather than measuring the shrinking volume. Say it plainly: setting
   `DISK_FREE_MB` trades the live guard for a fixed one.

   `MIN_MEM_FREE_MB` (512) is the **same** floor the controller's own spawn gate uses, so the two
   cannot disagree; `MEM_BUDGET_PCT` (75) stops the target at the boundary instead of consuming the
   last megabyte; `LANE_MEM_MB` (512) is the measured resident budget of one lane (a `pi -p` host idles
   at 77–85 MB; the fleet measures ~250–400 MB per working pass). Two arms refuse to *add* work on top
   of the target: **load ≥ 8 × ncpu** (`LPC_CEILING`, the fleet's "do not place here" line) and the
   **swap arm** — which is a *different gate on each platform*, because the two `free` numbers are
   different quantities:

   * **Linux** — swap is a fixed partition/volume, so `SwapFree` **is** headroom: `swap_free <
     MIN_SWAP_MB` (700) refuses. Only where swap EXISTS: a cell ships with no swap, so `SwapFree = 0`
     there means *absent*, never *exhausted*: folding the two made every tick on every cell skip, i.e.
     an installed job that dispatched nothing and exited 0.
   * **Darwin** — there is **no free-swap floor**, and the kernel's own verdict refuses instead:
     `kern.memorystatus_vm_pressure_level` (1 normal, 2 warning, 4 critical) at or above
     `MAX_MEM_PRESSURE_LEVEL` (default 2). Only 2, 3 and 4 are accepted: **`1` is rejected**, because
     it is the kernel's NORMAL level and the comparison is `>=`, so a threshold of 1 would refuse
     every box — for ever — while each tick exited 0. A deliberate stop is `MAX_LANES=0` /
     `TARGET_LANES=0`, never a threshold; an unusable value warns and falls back to the shipped
     default. macOS grows its swap files **on demand**, so `total` is the sum of
     the files the kernel has created so far and `free = total − used` is low *because the kernel grew
     the file*, not because the box cannot take a lane; `used` is a high-water mark it does not
     release. Measured 2026-10-29: `free = 412 MB of 3072 MB` refused every tick while the pressure
     level read **1 = normal** and `memory_pressure -Q` read **52 % free** — a latch that can never
     reopen. (Same root as agent-infra#2016, which corrected the identical reading in `orch-loop.sh`'s
     `[cap]` gate.)

   An unreadable **load / memory / swap / Darwin-pressure** probe **fails closed** — a guard that
   could not be evaluated must not look like an idle box. (**Disk** is the second exception, and for
   the opposite reason: its module can be absent on a box whose runtime dir was seeded without it, and
   an inert drainer there is worse than a missing bound — see §1's degrade rule.) A box whose platform
   cannot be identified is
   one of those cases: the two swap arms are different gates, so choosing one on a guess is refused by
   name (`DRAINER_OS` overrides `uname -s`; it is the suite's seam). The **cores**
   probe is the other exception, and it does not fail closed: it is the CPU *ceiling* only, so an
   unreadable one warns and assumes 4 cores, which under-reports the ceiling (the conservative
   direction) instead of stopping the job.
2. **top-up, not one-shot.** Each tick counts the lanes already alive and dispatches `target − alive`
   of them, so the number of lanes converges on the measured capacity instead of on one per 20
   minutes. Zero when already at target, and the line prints the same arithmetic either way:
   `target=… alive=… dispatching N`.
3. **the census counts both populations.** Dispatcher lanes (`$O/bg/*.pid`, matched by **argv shape**
   — both shipped dispatchers record the pid of a *backgrounded subshell* whose command line is
   `bash …/nonblocking-dispatch.sh …`, so a test for "the command line starts with `pi`" counts
   **zero**) **plus** the launcher's workers (`wt_table`/`wt_count` in `worker-terminal.sh`, which is
   the only census that sees **durable-terminal** lanes — no pidfile names them and `pgrep` cannot see
   them). A stale module is named (`launcher census unavailable: …`) rather than read as "no workers".
   ⛔ The launcher half is an **upper bound**, clamped to the lanes actually present
   (`launcher = min(wt_count, lane roots − the dispatcher's share of them)`), because `wt_count`
   counts the cmux daemon's
   `terminals[].running` — *a shell is running in that terminal*, i.e. UI liveness — so a `wt-*`
   terminal whose `pi` has exited counted as a live lane **for ever** and the tick stood down with exit
   0 on a box with idle capacity (measured 2026-11-10 on pi-cell-3: `alive=36 (dispatcher=2
   launcher=34)` against **9** live `pi` processes — agent-infra#3882). When the clamp fires it is its
   own line, `census-mismatch launcher=34 pi=9 clamped=9 disp=0`, so the drift is visible without reading
   code (`pi=` is the whole box's lane **roots**, not the launcher's share; `disp=` is the overlap
   removed). ⛔ `pi=` counts lane ROOTS, not lane-shaped processes: every lane this box runs contributes
   the `bash …/lane.sh` wrapper **and** the `pi` it execs, so only a lane process whose PARENT is not
   itself a lane process is counted — otherwise the reading is ~2× the lane count and the tick stands a
   10-lane cell down at 18 with a slot free (agent-infra#3886 review round 4; the same over-count
   direction the overlap subtraction below exists to remove, at twice the size). ⛔ The two halves are **disjoint**: the process count covers the dispatcher's own
   `bash …/nonblocking-dispatch.sh` subshells too, so `alive = dispatcher + launcher` is only a lane
   count because the launcher clamp subtracts the overlap — an unsubtracted sum counted every live
   dispatcher lane twice and stood a 10-lane cell down at 11 with a slot free (agent-infra#3886). The
   overlap is the INTERSECTION of the two halves and is measured with the predicate that actually counted
   the lane (`_counts_as_lane`, the narrower one): measured with the broader rule, a lane the dispatcher
   half rejected was subtracted from the launcher's share and added to neither — one live lane read as
   none. A dispatcher lane's own root is the dispatcher's half, so it is removed from the launcher's via
   that overlap; the child rule above is what keeps a lane's `pi` from adding a second lane anywhere.
   ⛔ When the **process** count is unreadable the clamp does **not** apply and `wt_count` stands
   unchanged: the fleet's polarity is *unknown is alive*, and the census is the only thing bounding the
   lane total, so an unreadable probe must never read as "no lanes" (that is the over-dispatch
   direction; it dispatched 7 lanes in the suite's mutant of exactly that change). "Unreadable" means
   `ps` **failed**, exited 0 having printed **no output at all**, or answered with something that is not
   a process table — the probe reads `ps -A -o pid=,ppid=,command=` and requires pid-prefixed rows, so
   usage/error text written to stdout (a real `ps` failure shape) reads UNREADABLE, not "no lanes". A
   table that IS a process table and contains no lane in it reads **0**, which is the direction this fix
   exists for.
   ⛔ The clamp is one-sided in the sense that it cannot **invent** a lane, but it **can lower a real
   count**, and that is the deliberate price of the fix: a probe that answers with a view omitting the
   lanes (`hidepid=2` for another uid, a PID namespace, a filtered `$PS` wrapper) reads 0 and the clamp
   then lowers a real count — the over-dispatch direction. The alternative, treating every answered
   probe as unreadable, restores the original bug.
4. **rotation advances per LANE, not per tick.** Each dispatched lane gets its own slice offset and its
   own brief; the cursor advances inside the loop (a tick killed mid-loop must not re-issue the slices
   it already handed out), and the count is clamped to `SLICE_TOTAL/SLICE_WIDTH` distinct windows so a
   large target can never put two lanes on the same PRs — **including across ticks**: a lane keeps its
   window for up to `LANE_TIMEOUT`, so the windows LIVE lanes hold are read from their records and
   skipped, and a tick whose ring is fully held dispatches nothing and says so. ⛔ Consequence an
   operator must know: the achievable concurrency is `min(target, distinct windows)`. At the shipped
   `SLICE_TOTAL=70` / `SLICE_WIDTH=10` that is **7** lanes, so a box whose memory would carry 12 tops up
   to 7 until it dies down. Widen the ring (`SLICE_WIDTH=5` on the same list is 14 windows) if the ring,
   rather than the box, is what binds.
5. **single instance — and the lock's scope is the TICK, not the LANE.** ⛔ This is the correction of
   #2639, which held the lock for the *lane's* lifetime because "the dispatcher returns immediately, so
   releasing here would let the next tick start a SECOND lane while the first still runs". That
   conflated two questions. *May two ticks compute `target − alive` at the same time?* **No** — each
   would dispatch the full remainder. That is what the lock is for, and it covers **one tick's critical
   section** (settle → census → target → dispatch), ending when the dispatch work ends. *May another
   lane exist beside this one?* **Yes**, up to the target — and the **census** answers it, so it needs
   no lock: the next tick counts the lane in `alive` and dispatches only the remainder. **The count is
   the guard.** Holding the lock for a lane's lifetime is precisely what let a 20-minute tick dispatch
   once an hour on a 34-PR backlog.

Two more properties are part of the same contract, because each is a way for a tick to look successful
while nothing happened:

- **the lane's exit status is the verdict — read by the NEXT tick.** The tick never waits for a lane,
  so each dispatch records `$AI/state/lanes/<name>.pid`; a later tick settles every record whose pid is
  dead: `DONE` for rc=0, `FAIL` for a non-zero rc, `FAIL` for a lane that vanished with no status and
  no dispatcher capable of writing one, `WARN` (not a failure) where the dispatcher records no `.rc` at
  all — `bg-dispatch.sh`, the first preference and the dispatcher in use on the box tonight, writes
  none. A record is deleted once settled, so a lane is reported exactly once. An unreadable lane
  pidfile at dispatch time is a **failure**, not a zero-length wait: a lane whose liveness can never be
  established is a lane that can never be counted or reaped.
- **the beat is written by every tick that ran**, including a skip — a skip is the normal steady state,
  and a beat written only after a dispatch would make a correctly-idle job read `LATE` for ever.
- **a worktree is removed only when its LANE is provably gone** — which is not the same question as
  "is the recorded pid gone", and conflating the two deleted live agents' checkouts (agent-infra#2800,
  agent-infra#2787). `$O/bg/<name>.pid` is the dispatcher's **backgrounded subshell** and `pi` is that
  subshell's **child**, so a subshell that dies alone (the OOM killer, an operator signalling the
  recorded pid, a parent shell exiting under a dispatcher that does not `exec`) leaves a live agent
  behind while `kill -0` reports the lane dead. A signal to the TICK says nothing about the lanes either
  (a `bootout`, a reboot, a Ctrl-C on a hand-run copy), and the tick backgrounds them before it returns
  — so the normal path is *leave*, and the next tick is what decides.

  Every removal therefore goes through **one gate**, `_release_wt`, and that gate asks **two witness
  families**, because they are not interchangeable and a tree is removed only when **both** clear it:

  * **no live holder of the checkout, asked two ways.** The witness is the **cwd**, not the parent
    chain: a reparented child's `ppid` is 1, so the event that strands an agent also erases the evidence
    of whose child it was, while its working directory survives (the dispatcher `cd`s into the lane's
    checkout before it forks, and the path is unique per lane).
    - `live-ownership.sh`'s `lo_cwd_rows` (`/proc` where the kernel exposes it, `lsof` otherwise) —
      never a second copy of that parse.
    - `wt_lifecycle.sh`'s `wt_live_holders`, resolved `$O` first and then beside the drainer, taking
      the first candidate that actually *defines* the verb (a stale `$O` copy no longer discards a good
      one beside the script); plus a `/proc/<pid>/cwd` witness where `/proc` exists, read as **one
      table** (`ls -l /proc/[0-9]*/cwd`, one pass) rather than a `readlink` per pid — measured 20 ms
      against 1.3 s over ~600 pids. This family is the one that sees an **argv-only** holder
      (`pytest <wt>/tests`, `rsync src <wt>`, `bash -c "cd <wt> && …"`), whose cwd is elsewhere: a
      module that cannot answer is therefore **not** readable as "no holders", even when the cwd
      witness says "none" — an unproven removal keeps the tree.
    Both probes exclude **this tick's own process chain** — and each witness is *also* run from the
    filesystem root, because the chain covers this process and its ancestors while a witness's own forks
    are its **descendants** (and descendants cannot be excluded wholesale: a dispatched lane is one).
    So a tick hand-run from inside a lane tree — an operator, or arm `(t12)` — does not read itself or its
    probe forks as that lane's live holder and latch every reap for ever. Measured at `5bdf7bafa`: the
    holder it named was `_proc_cwd_holder`'s own fork, not a lane.
  * **nothing that exists only on disk.** `git status --porcelain` empty, and a `git status` that could
    not run is CANNOT-VERIFY, never clean. This is the repo's recorded posture (cleanliness is the
    worktree safety property, #3888), and it is the conservative direction: a **dirty** checkout waits
    for an operator, so a hold costs **disk instead of work**. Two readings that look alike are kept
    apart on purpose: a directory with **no `.git`** at all holds no git state, so it is removed (that
    is what stops the #1095 accumulation), while a checkout that **carries a `.git` it cannot read
    through** — a re-cloned or moved seed repo, a pruned `worktrees/<id>` entry, an unmounted volume —
    is CANNOT-VERIFY and is HELD: there the work is on disk and only the metadata is gone.

  A held checkout is quarantined (`<wt>.lane-held`), named **once** on its transition (`HELD: …` with the
  reading that refused and the lane's `$O/bg/<name>.end` record), counted once per tick, and
  re-evaluated by every later tick — which removes it with `RELEASED: …` the moment every witness is
  clear. `RELEASED:` means the tree is **gone**, not that a removal was attempted: if both mechanisms
  fail (a busy mount, EPERM on a parent, a read-only fs) the tick logs
  `WARN: could not remove the worktree at …`, the quarantine **stays** (`<wt>.lane-held` is deleted only
  after the removal succeeded, and it is written even on a *first* sighting that failed to remove), and a
  later tick retries — so a hold cannot be reported as over while the checkout is still on disk (#2800
  review round 6).

  A lane whose tree is still held is **not settled**: the record stands (so the verdict is still reported
  exactly once, when the lane truly ends), it counts as **live** in the census
  (`held=N(pid-gone-checkout-held)`, its own named instrument beside `dispatcher=`/`launcher=`) and it
  keeps its slice window, so a second lane cannot be dispatched onto the same PRs. A tree with **no**
  sidecar is UNKNOWN and left alone.

  **Four outcomes, and the tick counts them separately**, because folding them together makes the summary
  name a cause it did not measure: **removed** (`REAPED:`); **held** — a holder or a `git status` that
  was actually *measured*, so `HELD:` and only `HELD:` means "an operator should look for the holder or
  the uncommitted tree"; **unverifiable** — the READING itself was refused (an unreadable `git status`, an
  unevaluable holder probe), where `UNVERIFIABLE: …` says explicitly that nothing was measured to hold
  them and the remedy is a re-seed / re-attach / mount, not a salvage; and **stuck** — the removal itself
  failed, which is a permission/mount problem, not a hold (`STUCK: N leftover worktree(s) could NOT be
  removed …`, #2800 review round 7).

  The declared residuals: a holder that starts between a probe and the `rm` is not seen (the window is
  one probe plus one `git status` wide — the process table is re-taken per removal, not once per settle
  pass, so a stalled lane's status grace cannot stale a later tree's reading); a **gitignored** file is
  not "work" for the cleanliness question, so a lane's `.venv`/`node_modules` cannot pin a checkout for
  ever; **over-attribution is possible and is not a defect** — the witness answers "some live process has
  this checkout as its cwd", which cannot distinguish a lane from anything else standing there (an
  operator's shell `cd`-ed in for a salvage, a reparented helper, another agent's stray child). Such a
  tree stays quarantined and the `KEEP:`/`HELD:` line names that pid as the holder, whose cwd is the
  evidence: the direction is keep-not-delete, so it costs **disk, not work**, and the pid is named so an
  operator can see it is not a lane; and a box on which **every** holder witness is unavailable removes
  on cleanliness alone — logged as `DEGRADED: the cwd witness is UNAVAILABLE`, never silently. A tree
  that is already quarantined and still dirty (or still unreadable) is HELD from the cheap reading alone
  and costs no probe, so the quarantine steady state does not pay a process-table scan per held tree per
  tick.

  A fresh checkout per lane with nothing removing it is ~72/day on a box that has been disk-bound, so the
  reaper is not optional — but **a reaper that guesses is worse than none**, which is what this gate is
  for.

- **the seed is a tick precondition, proven before the first lane.** `SEED_REPO` is checked once
  (`git rev-parse --git-dir`, then the `SEED_REF`), and a missing seed or ref refuses the tick **before**
  any brief, worktree, sidecar or record exists — so nothing is half-dispatched. The incident's tick
  both destroyed a live checkout and could not rebuild one, from a seed that was simply gone. The
  per-lane check remains: the seed can vanish between that line and the Nth lane, which is a race and a
  different fact.

`ai-drainer.test.sh` drives the shipped script against all of it, and every arm that matters is
asserted against a **mutation**: the top-up loop is re-run with `n=1` injected (`one lane per tick`, the
#2639 shape) and arm (a) — 0 alive + target 3 → 3 lanes — MUST fail there, or its three lanes are
proving nothing; the lock is re-run with the lock block deleted and two ticks must then BOTH dispatch.
A second lock arm drives the *reclaim* path directly (three ticks racing over one STALE lock dispatch
from exactly one), which is the arm that catches a non-atomic reclaim. The capacity formula is
asserted on injected probes (cpu binds / memory binds / load refuses / **no swap still dispatches** /
the **swap arm per platform** — the measured `412MB/3072MB` reading REFUSES on Linux and DISPATCHES on
Darwin at normal pressure while critical pressure refuses there too, and the threshold's own two bad
ends, `9` and the never-open `1`, are both rejected loudly / an unreadable probe fails closed), the
census is asserted against a stubbed launcher module and against
an unreadable `ps` (unknown is ALIVE), the generated brief is piped through the dispatcher's own
`brief-gate.sh` (plus a non-vacuity arm in which the stripped brief MUST be refused), a lane's window is
never re-issued while it is live (paired with a mutation that ignores the held set and must then
re-issue it), an aborted launcher table fails the tick instead of reading as zero workers, and a settled
lane's failure survives an at-target SKIP. Arm (t) drives the #2800 shape end to end — a lane whose
recorded pid is **killed while its child lives with the checkout as its cwd** — and asserts the checkout
survives, that the hold names the holder, that the same checkout IS released once the child exits, and
that a **dirty** checkout whose lane is gone is held until an operator clears it (each paired with the
release that proves the gate is not an inert keep-everything). Arm (t7) is the same class one layer out:
a checkout whose `.git` file points at a gitdir that is **gone** answers rc=128 to `rev-parse` and
`status` alike, and it is held (not `rm -rf`'d) because the work is still on disk.

Arm (i2) is the #2787 register: a live worker whose cwd is in the checkout, with a **dead** recorded pid.
The tick must keep the tree, keep the record, count the lane (`held=1`), keep its window, and reclaim it
once the holder exits — and the arm carries its own non-vacuity twin in which the holder gate is deleted
from a copy of the script, where the live worker's checkout MUST be removed. Arm (i3) pins the
fail-closed direction, and its polarity is easy to get wrong: a stale `wt-lifecycle.sh` on a Linux box
is **not** un-blocked by `/proc` answering "none", because one witness's *none* does not overrule the
other's *unknown* — the tree is kept and the gap is named. It is not a permanent block either: the same
record is reclaimed once the module answers again (the gate is fail-closed, not a latch). Arm (i3b)
runs the **argv** witness on its own (`/proc` unavailable, holder's cwd elsewhere), the shape only that
witness can see. Arm (i5) pins the opposite polarity — a lane whose checkout **cannot be deleted**
(a permission, a half-broken `$SEED_REPO`) has still ENDED: it is settled, its verdict is reported, and
it is not counted as alive. `_rm_wt`'s rc 2/3 mean "not finished"; rc 1 is a WARN and does not — and
that tree is **probed once per tick**, not again by the leftover reaper in the same tick, so the WARN is
logged once. Arm (i2)'s fixture records a **non-zero** status, so the row asserting "no FAILED lane for a
lane that is still running" can actually redden; the non-vacuity twin proves it does (gate deleted ⇒ the
tick reports `FAIL: lane …` and exits 1). Arm (i4) asserts the brief as well as the tree, the lane record
and the dispatch, because the brief is the first artifact a mis-ordered preflight would leave behind.

## Activate on macOS

```bash
# 1. the drainer (per repo, one box): where it dispatches, and where its own state lives
AI_DRAINER_O=$HOME/orchestrator AI_DRAINER_STATE=$HOME/orchestrator-ai \
  bash scripts/install-launchd.sh           # renders + bootstraps com.eldato.ai-drainer

# 2. the second controller: render the job, then create its identity ONCE
AI_MULTI_REPO_SLUG=daniel-ospina/agent-infra \
AI_MULTI_REPO_REPO=$HOME/agent-infra-main \
AI_MULTI_REPO_STATE=$HOME/orchestrator-ai \
  bash scripts/install-launchd.sh           # renders com.eldato.ai-multi-repo

OR=daniel-ospina/agent-infra REPO=$HOME/agent-infra-main O=$HOME/orchestrator-ai \
  HARNESS_PIN=$HOME/orchestrator-ai/state/HARNESS-PIN \
  bash scripts/orchestrator-harness/multi-repo-controller.sh --init     # state dir + own pin
launchctl kickstart gui/$(id -u)/com.eldato.ai-multi-repo                 # start it once
```

`install-launchd.sh --status` lists both jobs with their drift; `install-launchd.sh --uninstall`
boots them out. The installer never creates the state dir — `--init` is the one deliberate step that
does, and the launcher REFUSES to run without it.

## Activate on a cell

A cell has no launchd. **The choice: systemd, by the same installer pattern the disk reaper already
uses** (`scripts/install-disk-reaper-timer.sh` renders `templates/systemd/*` and
`systemctl enable --now`s them). It is NOT a fifth role of the cell doctor loop, for two reasons: a role
is ONE cell's controller and the backlog the drainer exists for may belong to a repo that controller is
not bound to; and the fleet already schedules a periodic one-shot this way. ⛔ The reason this section
used to give is **withdrawn**: "the drainer's lock must outlive its own pass (it waits up to
`LANE_TIMEOUT` for the lane it dispatched), so a role would block the loop for ~50 minutes" described
#2639's lock scope. The tick no longer waits for a lane — its critical section ends when dispatching
ends — so the drainer is not a long pass any more. The timer is kept because the *role/ownership*
reasons stand, not because the pass blocks.

```bash
# on the cell — user unit if a user manager answers, system unit with passwordless sudo otherwise
DRAINER_O=$HOME/orchestrator DRAINER_STATE=$HOME/orchestrator-ai \
  DRAINER_REPO_SLUG=daniel-ospina/agent-infra DRAINER_SEED_REPO=$HOME/agent-infra-main \
  bash scripts/orchestrator-harness/install-drainer-timer.sh          # --dry-run to preview
bash scripts/orchestrator-harness/install-drainer-timer.sh --status   # installed? active? next run?
```

The timer is `OnUnitActiveSec=20min` (not `OnCalendar`) so the next tick is a fixed distance from the
last real attempt instead of bunching skipped ticks. The installer **aborts** on
every failed pre-flight (a rendered unit is rejected if it is empty, has no `ExecStart`, or keeps a
`{{placeholder}}`), reads the timer's `is-active` back after enabling it, and refuses a **user** unit
whose manager will not linger — a user timer that stops with the last ssh session is an installed job
that schedules nothing. `cloud-cell-bringup.sh` does **not** install it: a lane dispatcher is per-repo
and costs model spend, so it is an explicit, per-cell operator step — the same shape as the disk
reaper's arming.

⛔ `--status` ALSO PRINTS THE INSTALLED `Environment=LANE_TIMEOUT` PIN beside the value this checkout
would render now, and its **exit code is the contract** an automated check reads:

| rc | meaning |
|---|---|
| 0 | armed, and the cap it dispatches at provably agrees with the seam |
| 3 | **STALE** — the installed pin (or the no-pin unit's own `ExecStart` script) disagrees with the seam |
| 4 | **NOT ARMED** — the service and/or the timer is MISSING, so the box dispatches nothing at any cap |
| 5 | **UNKNOWN** — installed, but the cap cannot be determined: no pin *and* an unreadable `ExecStart`, a pin whose value is not a number of seconds, a pin line systemd would REJECT, a directive/construct that moves the environment **behind** `Environment=` (see below), a section header **systemd rejects** (the whole unit fails to load: `UNLOADABLE UNIT`, which makes the POSITION of the bad header irrelevant — the directives above it being readable is not the question), or a **system** unit the manager could not report (`systemctl cat`) |
| 6 | **UNSAFE USER** — the effective `User=` would run every lane as ROOT (agent-infra#4450): an explicit `root`/`0`/`00`, a value the parser cannot resolve, or — on a `system`/`override` target — **no usable `User=` at all**, which `systemd.exec(5)` also resolves to root. See below. |
| 7 | **UNSAFE KILLMODE** — the effective `KillMode=` is not `process` (agent-infra#4454). This unit is a `Type=oneshot` tick that backgrounds detached lanes and returns, so the `control-group` default SIGTERMs every lane it dispatched the moment the tick exits. See below. |

⛔ **PRECEDENCE IS PART OF THE CONTRACT: `6` > `7` > `3`/`5`/`0`**, and `4`/`5`-before-grading are
decided first and win outright. Every applicable warning is printed **before** the function returns, so
one `--status` run tells an operator everything that is wrong — before this, each grading arm ended the
verb with its own `return`, so a unit with a stale cap *and* `User=root` printed one line and the second
problem only appeared after the first was fixed.

⛔ **rc 0 MEANS A CAP WAS ACTUALLY READ AND AGREES WITH THE SEAM — never that a pin was found in some
spelling** (round-2 re-review, P3: this sentence used to say "rc 0 MEANS THE PIN WAS ACTUALLY READ, IN
WHATEVER SPELLING systemd ACCEPTS", which the table three lines above contradicts — its own no-pin row
exits 0 without any pin existing, and rc 0 can therefore mean a *script's* default was read, not a pin).
**rc 0 has exactly two shapes, and BOTH of them were measured against a box systemd dispatches at 7200**
(round-2 re-review, F4: this paragraph used to claim the two shapes were *all* the ways to a clean exit,
which four measured fixtures falsified — the paragraph below is the third answer that closes them):

1. **A `LANE_TIMEOUT` pin was read** with the same parser as the disk reaper's read-back
   (`scripts/lib/systemd-unit-parse.sh`), over the unit **and** its drop-ins in
   systemd's order, in the `[Service]` section **only**, so all of these are graded, not skipped:
   `Environment="LANE_TIMEOUT=7200"` (quoted), `Environment=HOME=/x LANE_TIMEOUT=7200` (several
   assignments on one line), `Environment = LANE_TIMEOUT=7200` (whitespace around the key and the `=`), a
   pin written after a **backslash continuation** (systemd.syntax(7) joins those lines into ONE
   directive), and a drop-in that overrides the base file (a drop-in is parsed last, so it WINS — in both
   directions: a stale base overridden back to the seam reads clean). A bare `Environment=` RESET clears
   an earlier pin and reads as no-pin. Before that change each of the first three read as **"the unit
   carries no pin"** and exited **0**.
2. **No pin at all** — the unit carries no `LANE_TIMEOUT`, and the cap is graded against the
   `ExecStart=` script systemd would ACTUALLY run, i.e. the unit **plus its drop-ins**, in `[Service]`,
   with systemd's own list semantics (`ExecStart=` may be reset by a drop-in, which is how a unit is
   masked, and `Type=oneshot` may carry several commands — every one of them is graded, because a oneshot
   runs them all). That script's own compiled `LANE_TIMEOUT` default must agree with the seam, or the
   answer is 3; if it cannot be read, the answer is 5.

⛔ **AND A THIRD ANSWER, WHICH IS NEITHER: rc 5 when the environment moves BEHIND `Environment=`**
(round-2 re-review, F1/F2/F3 — four measured fixtures returned **rc 0** over a box at 7200, which is why
this page no longer claims total coverage). `systemd.exec(5)` compiles the environment from several
sources and *"the later source … wins"*: `Environment=`, then `EnvironmentFile=`, then
`PassEnvironment=`, with `UnsetEnvironment=` applied *"as the final step"*; a C-style escape
(`systemd.syntax(7)`: `\x4C` is `L`) or a `%`-specifier rewrites a NAME, not just a value. A unit that
carries one of those in `[Service]` is graded **UNKNOWN (5) and NAMED** (`UNREADABLE CAP`, quoting the
directive), because no value taken from the `Environment=` map can be certified — in *either* direction:
reporting STALE there would send an operator to re-render a unit that may already be right, and reporting
CLEAN is the false PASS this verb exists to remove. The list is the same family
`scripts/cell-self-pin.sh` refuses by name (`ENV_MUTATING_DIRECTIVES`), and it lives in the shared lib so
both installers read ONE definition. The same directives under `[Install]`/`[Unit]` are a **silent skip**
to systemd and are therefore NOT a refusal (a hazard scoped to a section systemd ignores would be the
section-blindness one over) — which is also why a stale `Environment=` left in `[Unit]` no longer reads as
STALE.

⛔ **AND THE UNIT TEXT COMES FROM THE SOURCE THAT IS TRUTHFUL FOR THE TARGET — not from
`$UNIT_DIR` alone** (round-2 re-review, P3; left open by the round-3 lane, closed here).
`$UNIT_DIR/<unit>.d/*.conf` is ONE directory in a PRIORITY-ORDERED list: systemd also merges
`/run/systemd/system/<unit>.d` and `/usr/lib/systemd/system/<unit>.d` (`systemd.unit(5)`: drop-ins are
read "from `<unit>.d/` directories in all the directories searched for unit files"), and a user unit
adds the higher-priority user directories too. A hand-placed drop-in in any of those is invisible to a
file read, so a file-only reader certifies a cap the box does not dispatch at — the same false PASS as
the drop-in this verb already learned to read, one directory over. The unit text therefore comes from
`systemctl cat` for a system unit (where an unreadable answer is **UNKNOWN, 5** — it cannot be told
apart from "no drop-in"), from `systemctl --user cat` for a user unit with the installed file as the
fallback (that directory *is* the one the manager failed to list), and from the files for the documented
`SYSTEMD_UNIT_DIR` test override. One definition, both callers: `unit_text_effective` in
`scripts/lib/systemd-unit-parse.sh`, the same resolver `install-disk-reaper-timer.sh`'s read-back uses,
so the two readers cannot disagree about one unit.

The unit is rendered ONCE, at install time, and an
installed pin WINS over `ai-drainer.sh`'s compiled default (`LANE_TIMEOUT="${LANE_TIMEOUT:-...}"`, passed
straight to the dispatcher): so a cell whose unit predates a seam change keeps dispatching lanes at the
OLD cap while the checkout, the docs and the tests all say the new one — verbatim #4034's defect one
layer out, in a rendered artifact. `--status` used to report only installed/MISSING + timer state, so
such a box read **healthy**. ⛔ AND THE SAME APPLIED TO A BOX WITH NO UNIT AT ALL: that printed `MISSING`
and exited **0**, so "the drainer is armed at the right cap" and "this box dispatches nothing" were
indistinguishable on a verb whose exit code is what a check reads — hence rcs 4 and 5 rather than a
named line and a zero. After any seam change, re-run the installer (no arguments) on every cell,
then `--status` to prove the pin actually moved.

The second controller on a cell is the cell supervisor's business (`cloud-cell-supervisor.sh start`
with `OR`/`O` for that repo); it needs no timer at all, and its inventory row says so
(`no launchctl` → SKIPPED on a cell) rather than pretending to check a launchd job. ⛔ That split is
ENFORCED, not described: the plist carries `FleetResident`, so `fleet-schedule.py` reports it as a
named SKIP on a cell even when an operator sets its three identity values there — the alternative was
the tick loop starting it and killing it at `FLEET_SCHEDULE_JOB_TIMEOUT`, every ceiling.

## Verify

```bash
bash scripts/orchestrator-bringup.sh status
```

Two rows matter, and both are calibrated against the failure they exist for:

| row | OK means | the state that is NOT OK |
|---|---|---|
| `ai-drainer` | job loaded, last exit 0, its own **beat** fresh within 2×1200s | `LATE` = installed and not running (nothing dispatches, nothing goes red); `MISSING` = the code is present and no job installs it |
| `second-controller` | job loaded, ONE `orch-loop.sh` for its own state dir, heartbeat fresh | `MISSING` = loaded with nothing cycling, or a controller identity with no job (hand-run, ends at reboot); `DUPLICATE` = two controllers on one dir |

Two details of that row are deliberate. Its state dir comes from the **job's own `O`**, not from the
seam (an operator who activated it elsewhere would otherwise be judged against a directory the job
does not use); and "a second controller was set up here" is evidenced by the `--init` artefact
(`state/HARNESS-PIN`), **not** by the directory existing — `$HOME/orchestrator-ai` is also the
drainer's default state dir, so the weaker test turned activating *only the drainer* into a red row
instructing the operator to install a second controller.

The drainer's freshness file is `$AI/state/ai-drainer.beat`, written as soon as the tick owns the lock
— including on every path that then skips — not its log, because the normal steady state on a full or
swap-bound box is a skip, and a beat written only after a dispatch would read `LATE` for ever. That is also why the plist declares **no**
`StandardOutPath`: the inventory prefers a plist's capture path over the row's own file, and this
script writes nothing to stdout on any normal path, so declaring one would date an untouched file and
mark a healthy drainer `LATE` for ever.

## The unit contract: `KillMode=process`, and who owns a non-root install

Two properties of `eldato-ai-drainer.service` are load-bearing, and both were missing until
agent-infra#4454 / #4450 — in the sense that nothing **graded** them, so a unit could be installed and
look healthy while doing the opposite of what it exists for.

**`KillMode=process`, with both markers (#4454).** The timer's job is a `Type=oneshot` tick that
backgrounds detached lanes (`nonblocking-dispatch.sh`) and RETURNS. systemd's default `KillMode=` is
`control-group`, so the instant the oneshot exits systemd tears down the whole cgroup and SIGTERMs every
lane it had just started: measured live on all five cells as lanes vanishing with `exit 143` and no
`.rc` after 1–3 model turns, 24 hours a day. `process` is the only mode that leaves them alone, and it is
defensible only because something *does* collect them — hence the two markers the audit requires in the
unit's own file:

```
# KILLMODE-PROCESS-JUSTIFIED(#4454): <why control-group is fatal here>
# KILLMODE-CONTAINMENT(#1142): <what actually collects what this unit detaches>
```

Three things now grade it, so a regression cannot arrive silently: the template carries both markers and
the directive, `install-drainer-timer.sh` **refuses to render** a service whose effective `KillMode=` is
not `process`, and `--status` exits **7** on one. `pr-repair-loop.test.sh`'s harness-wide guard was also
widened: it keyed on the dispatcher's filename, so the tick that *calls* the dispatcher matched nothing.

**A root install is refused, and so is a root tick (#4450).** The measured failure: an operator hit
`Permission denied` on `/etc/systemd/system` and ran `sudo bash install-drainer-timer.sh`, which rendered
`User=root` from `$(id -un)`. Every tick after that created root-owned `wt-drainer-*` checkouts inside
`/home/cmux/orchestrator-ai` that the non-root drainer could neither read (`git status` → *dubious
ownership*) nor delete — ~95 GB across the cells. So:

- every privileged mutation (`mkdir -p`, the unit write, `rm -f`) goes through one helper that prefixes
  `$SUDO` on the system target, and the unit is written with `install -m 0644` rather than `cp`;
- an install as uid 0 is refused **unless** the state dir, seed repo, `$O` and the nearest existing
  state-dir ancestor are *already* root-owned **and** `DRAINER_ALLOW_ROOT=1` is set — the environment
  variable can never paper over an ownership mismatch, because the mismatch is the defect;
- the drainer itself refuses, on stderr and before its first `mkdir -p`, to run as uid 0 against a state
  dir its own user does not own;
- `--status` exits **6** for a `User=` that would run as root — including the *absent* `User=` that
  `systemd.exec(5)` also resolves to root. `--status` and `--uninstall` are never gated by any of this:
  a read must always report, and removal must always work.

**A section header systemd rejects is never certified (#4454/#4450).** `systemd-analyze verify` is
unambiguous: `[Service] trailing-garbage` is `Invalid section header` and the unit `failed to load
properly` — an indented one is no different (systemd strips each line first), and a `\v` between a key
and its `=` is not stripped either, so `User<VT>=cmux` is an *unknown key* to systemd (an absent `User=`,
i.e. root). Both were certified clean by the readers here. So the normaliser emits `!unloadable:<line>`
for a rejected header (the same contract shape as `!unparseable:`), `--status` turns it into **5**
(`UNLOADABLE UNIT`) regardless of where in the unit it sits, and `render()` refuses. The whitespace class
is `[[:blank:]]` (space + tab) — NOT `[[:space:]]`, which also matches `\v`/`\f`/locale spaces that
systemd does not strip, so the two sides could disagree about the same line.

**A lane that never became a lane leaves nothing behind (#4450).** The dispatch loop writes its sidecars
only after `$DISPATCH` returns, so any failure in that window — a refused `git worktree add`, a dispatcher
that exits non-zero, a dispatcher that returns without a pid — used to leave a sidecarless checkout, which
is `UNKNOWN` by design and therefore reaped never (`#2800` arm (i)), plus an orphan
`drainer-brief-ai-drain-*.md`. The tick that made them now rolls them back through the same `_release_wt`
gate as every other removal, with one exception that is the whole point of the mode: a **partial**
`worktree add` (git created the directory and its `.git` link and then failed) had no lane in it, so the
cleanliness question is skipped there — both live-holder probes still run — while a PRE-EXISTING tree with
work in it keeps the full gate and is quarantined. Settled lanes drop their own brief, and
`_reap_leftovers` prunes orphan briefs and dangling `.lane-pid`/`.lane-held` sidecars under a distinct
`PRUNED:` token (never `REAPED:` — no worktree was removed), skipping anything whose lane record or live
dispatcher pid still exists. `_wt_clean`'s `git status` stderr is no longer discarded: a hold now reads
`its state could not be read (git status rc=128: fatal: detected dubious ownership …)`, which is the
difference between an operator re-seeding a repo and an operator hunting a holder that does not exist.

## Known remaining gap (owned elsewhere)

The second controller does see the backlog — 72 rows — but **spawns nothing**, with the reason
`no per-PR read this cycle (the open-PR listing w…)`. The drainer is what keeps work moving until that
funnel is fixed; it is not a fix for it.
