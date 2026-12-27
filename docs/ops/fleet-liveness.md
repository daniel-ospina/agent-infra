---
title: "Fleet session liveness — the five states, the identity rule, and the abstention doctrine (#1178)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-09-20
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-1178, issue-1254, issue-4046, issue-1317, session-liveness, pid-identity, lane-liveness, successor-dispatch, pi-idle-repl-reaper-policy, fleet-inventory, orchestrator-bringup, workspace-ownership, dispatch-target, lane-dispatch
---

# Fleet session liveness (#1178)

One place that says **how the fleet decides whether a lane is alive**, so the answer does not
have to be reconstructed from five scripts. Delivered by #1178; the open-turn rule inside it was
fixed on #1254 (merged as #1271).

The verdict is a pure function, `evaluate(Evidence) -> Verdict`, in
[`tools/fleet/liveness.py`](../../tools/fleet/liveness.py). It emits **exactly one** of five
states and always names the evidence that decided it:

```
dead | running-quiet | wedged | idle | unknown
```

The artifacts, one authority:

| surface | role |
|---|---|
| `tools/fleet/liveness.py` | the verdict function (pure over evidence) and the evidence acquisition (`gather`) |
| `tools/fleet/lane_liveness.py` | the **scheduled** driver: enumerates lanes, calls `gather`+`evaluate`, escalates a `dead` lane to a deduped issue. A driver, never a second opinion |
| `tools/fleet/claim_lanes.py` | the **ref-claim registry reader** (#1777): reads `refs/claims/<pr>-<sha12>` from a remote (or a `claim_snapshot` file) into `liveness.ClaimRead`, and renders `liveness.evaluate` at its CLI. Acquisition only — it emits **no state** of its own |
| `scripts/pr-doctor.py` | the **per-HEAD repair claimant** (#2557): acquires `refs/claims/<pr>-<sha12>` through `claims.sh` **before** it spawns a `prd-…` lane, so two boxes cannot repair one head (measured 2026-11-17: PR 13126 was repaired by two live lanes on two cells at once). Every failure to acquire is **skipped and reported** with its §4 token — `claims-unreadable`, `claim-owner-unparseable`, `holder-on-foreign-box`, `claim-holder-unverifiable`, `claim-held` — because a verdict its own CAS refused on is never freedom. `no-claim-visible` is deliberately NOT among them: that is what a **free** head reads on the reader side (§4), and this gate is only ever asked about a head its CAS already refused. It reads the verdict from the **acquisition call site** (`claim_acquire` + `claim_head_preflight`, the pair `orch-loop.sh` uses), not from `claim_lanes.py`, and maps it onto the same six words (§4) — one vocabulary, and the set is pinned to `liveness.CLAIM_REASONS` by a test, so a seventh word cannot be spelled here. The lease is the worker's own backstop plus the post-claim pad (37200 s at the defaults), which sits **under** `claims.sh`'s `CLAIM_TTL_MAX` (43200 s) — so it covers the worker without being clamped. ⛔ **AND THE WINDOW IS NOT THE LEASE** (measured 2026-11-18, agent-infra#4136): the claim is minted by a short-lived bridge child, so its stamped `owner=<host>:<pid>` names a pid that is gone by design — this box's own **hourly** `claim_prune` reads that as ORPHANED and deletes the ref (`claims.sh:844` off `:2405`, run from `orch-loop.sh:6133`), so a peer can acquire the same head **inside the hour** while the worker is still running. Read the exclusion as **“until this box's next `claim_prune`” (≤1 h), never as the lease term**; a claim whose stamped pid is alive does survive the same pass, so the defect is the minting path, not the keying. The settlement — a live-holder pid, or a reaper abstention for a dispatcher mint that keeps the OWNER's own reclaim working — is scoped in agent-infra#4136 and must land before #2557 is called closed. A worker that PUSHES re-keys the head free immediately. **OVERRIDES:** the throughput-first default for a dispatch loop — when the box cannot see the registry, or sees no claim, the safe reading of a shared queue is *work it anyway* — we choose idle capacity over duplicate writers (owner decision, 2026-11-17, tortoise#13360 § *skip-and-report*) |
| `scripts/lib/pid-identity.sh` | the one **process-identity rule** — sourced by the kill-path reaper (Bash), forked as a CLI by the classifier (Python) |
| `scripts/orphan-reap.py` | the `pi` **pool's owner**: enumerates it, binds pid↔transcript with the fence above, and authorises only the canon's `idle` (24 h). Four states, dry-run by default; `AUTHORISE_HOSTLESS_CHAINS` keeps a hostless chain report-only (#1207/#1297 option A) |
| `scripts/orchestrator-harness/pi-done-not-exited.py` | a **launcher-contract** reaper, not a liveness verdict: it asks whether a `pi` FINISHED its turn and never exited, leaving its launcher blocked so `<tag>.rc` was never written (#2163). It imports `turn_from_jsonl`/`jsonl_state`, the pool owner's session binding, gate 2, and CPU gate/tolerance READ AT RUNTIME; the one predicate it adds is launcher ownership in two named rungs — `tag` (the launcher names the `TAG` in the process's `environ`: as a whole argument on its OWN ARGV — the shipped `lane.sh <N>` shape — by assigning it, writing `<tag>.rc`, or redirecting to the log this process holds) and `launcher` (no TAG, launcher text redirects into the held log). It also requires PRINT MODE in the launcher's text (`pi -p`/`--print`/`run_agent`), because an agent at a human's prompt reaches the same turn-ended/frozen-CPU state; a TAG neither rung ties is `weak-owner` and report-only. `/proc` is Linux-only, and every read abstains elsewhere. ⚠️ It SIGNALS nothing by default: a cell lane's chain is `hostless`, which #1207/#1297 option A keeps report-only, and the reopen agent-infra#2391 is still open — a pass that finds DONE rows without `--authorise-hostless` exits 4 |
| `mcp-servers/orchestrator/server.py` (`lane.list {pool:true}`) | the **typed reader of the `pi` pool** (#2921): a WRAPPER over `orphan-reap.py --pool pi --json`, so the population no session store can contain is *asked* for instead of hand-measured (measured 2026-10-27: 29 such processes, 2.64 GB, an hour of hand-measurement). It adds no predicate, no state name and no store; `counts: null` renders as `UNMEASURED`, never `0 to reap`, and an unanswered pool is `UNMEASURED(pool + not requested)` rather than an absent key |

The kill path (`scripts/pi-reap-idle.sh`) is a *consumer of the same identity rule*, not a second
liveness rule: it is documented in `docs/ops/pi-idle-repl-reaper-policy.md`. **A wrong verdict
here cannot kill anything** — `lane_liveness.py` never calls `os.kill`. The kill path is the separate,
own-account reaper `scripts/orchestrator-harness/pi-done-not-exited.py` (see the table above): it is
gated on the recorded host decision and signals nothing unless `--authorise-hostless` is passed.

**Whose session is it? (§2a).** Liveness is not the same question as **ownership**: a lane can be
provably alive and still be the OWNER's, which is what decides whether a dispatcher may type into
it. That rule lives in its own section (§2a) because getting it wrong does not produce a wrong
label — it produces a dispatch into the owner's own work.

---

## 0. Scope — this document is ONE liveness surface, not all of them

### 0z. A liveness verdict is not a ROUTE — and `wedged` means two different things (#4046)

A verdict answers *what state is this lane in*. A **route** answers *what do I DO with it*. They are
different questions with different failure modes, and #4046 is exactly the cost of conflating them: one
verdict — "looks idle" — was the answer to three different situations, one of which (a lane waiting on
the owner) is actively harmed by it. "Continue" sent to a lane whose last turn is a QUESTION tells it
to proceed on a premise the owner has not decided.

So there is now a router, [`tools/fleet/triage.py`](../../tools/fleet/triage.py), publishing

```
user-question | wedged | idle-continue | none        (in that PRECEDENCE, which is the safety property)
and, for wedged, a named SUBCASE: child-stuck · child-overdue · boot-prompt · model-retry ·
tool-in-flight · open-turn-never-closes · wedged-unverified
```

Three things about it are load-bearing here, because each is a way a second classifier could creep in:

1. **It publishes no liveness state.** `triage.STATES_DISJOINT` is the intersection of its route names
   with `liveness.STATES` and a test pins it to exactly `{"wedged"}` — a route `dead` would be a second
   verdict function, and this document (§"one verdict function") refuses that. The overlap is
   deliberately not empty: inventing a second word for a state the fleet already decided on is worse.
2. **It consumes, never re-derives.** `liveness.Turn` (the #1254 open-turn contract) is its only
   source of "positively open", and `scripts/lane-status.py`'s verdict is its only source of
   `CHILD-STUCK` / `CHILD-OVERDUE` / `LONG-TOOL` / `WEDGED`. Both directions of that borrowing are
   pinned: if `Turn` loses `stalled`/`reason`/`abstain`, the router's suite fails rather than silently
   misrouting every lane.
3. **`wedged` in this document and `wedged` as a route are DIFFERENT NAMES THAT HAPPEN TO MATCH.**
   The state asserts *the transcript shows an open turn* (#1254) and prescribes *check the process*.
   The route names a REMEDY FAMILY, and one of its subcases — `wedged-unverified` — is precisely the
   case where the STATE was asserted and the turn does not support it; its remedy is `inspect`, never
   a kill. A reader who treats the two as the same thing will read `wedged-unverified` as a stronger
   `wedged`, which is the opposite of what it is.

The router's arms are [`tools/fleet/triage_arms.py`](../../tools/fleet/triage_arms.py) — one per route,
and **each owes a proof taken at its artifact**: a `SENT` marker is a claim, not an effect. The continue
arm proves *transcript growth inside a bound*; the question arm re-lists the workspaces and requires
the question lane at index 0, then reads the PANE back and requires it to carry the research mandate
(the move's return code and the text the arm typed are not artifacts); the child arms WRITE a
hand-off record and re-read it, and signal nothing (the reaping rule is three gates, and *"report,
do not reap"* when a read is unclear); the boot-prompt arm reuses `cmux_dispatch.py`'s own
dismiss-and-resend and reads the pane, deciding the prompt by ORDER — a satisfied marker stays in
scrollback for the life of the session, so presence alone reports a repaired lane as blocked.
Every route carries `Route.proof`, and an arm naming no artifact is refused before it can run.

**Where it is wired.** `scripts/turn-end.py` gates its WIP nudge on `triage.may_continue()` — the lane
it used to nudge was one whose question was asked in a PANE and therefore never carried the
`owner-decision` label its old guard read. `scripts/lane-route.py` is the operator CLI (`--apply` runs
the arms and records the verdict of each). Both are stated here because a router with no consumer is
indistinguishable, in review, from a working one.

Before any state name is compared across tools: the vocabulary on this page
(`dead | running-quiet | wedged | idle | unknown`) belongs to
`tools/fleet/liveness.py`. A **second** liveness surface exists with its own,
*different* vocabulary — the task tool's `task_status` / `Alive state:` wedge
report, whose states are `alive | wedged | not-started | gone | done | failed |
cut | unknown` (§0a). The two must never be reconciled by hand: neither is a
second opinion on the other, and a name that appears in both (`wedged`) does not
mean the same thing in both.

### 0a. The task-tool surface, and the two verdicts it must never confuse (#2105)

The task tool's report is false in both directions if either rule below is lost
— measured on eight cut children across two lanes in one session:

| condition | verdict | correct response |
|---|---|---|
| nothing was **ever** in flight (no turn, no tool, no message) **and the child is emitting markers**, with the elapsed time past a bound | **`not-started`** | wait, or reassign the work — killing it loses the dispatch and burns the fleet further |
| something **was** in flight (or a turn was open) and it stopped | `wedged` | kill / re-dispatch |
| nothing was **ever** in flight **and the child emits nothing at all** | `wedged` (silence class) | watchdog `tier-1 zero-output` parity — this is not excused as "not started" |

`not-started` is a latch-based STATE (`isNotYetStarted`), never a duration: a
stall requires something to be in flight and then stop, so a child that has not
begun cannot have stalled. It is still **bounded** — the `no-progress` window
owns it (a longer bound than the stream-stall wedge), and `silence-threshold`
owns a child that emits nothing at all — so the separation changes *which*
response is correct, never whether the run is bounded.

**⛔ `not-started` DOES NOT SWALLOW THE SILENCE CLASS.** The state is reachable
only on the marker-bearing arm (`markers > 0`); a child that emitted nothing at
all falls through to the `noMarkerYet`/`staleLog` arm and reads **`wedged`**, so
the three rows above are exhaustive rather than the first two being a summary of
the third. **And the suppression is conditional on its substitute being armed**:
the `no-progress` window is gated on `TASK_PROGRESS_AGE_MS > 0`, so with an
explicit `TASK_PROGRESS_AGE_MS=0` the `stream-stall` bound still cuts a
not-started child. Pulling that valve therefore cannot move the class from S
to the 6 h hard cap.

**And the report's tree fields are read AT REPORT TIME.** A spawn-time snapshot
rendered as current state is not a weak reading, it is a false one: it stated
`dirty=false dirtyPaths=0` on a worktree holding seven uncommitted commits. The
report now re-reads `git status --porcelain -z` / `rev-parse HEAD` /
`branch --show-current`, stamps `repoStateAt=`, and — when the head moved after
the probe — **withholds the verdict** (`verdictWithheld=stale-snapshot`, plus
`commitsSinceSnapshot=`) instead of reporting "nothing happened".

**And the report's `tool_age_max` is only readable as a PAIR.** The child's own age is
what answers *"did its current action finish?"* — but one reading cannot tell "still
running" from "just started", and `liveness.py` took no such input at all, so readers
inferred a state from mtime and pid presence instead (#4106: one working child called
`wedged` three times in one session). The verdict now takes the readings and requires
two of them: **§15**.

---

## 1. The five states and what each rests on

Every state is read from the same three inputs — the **cmux hook store**
(`~/.cmuxterm/pi-hook-sessions.json`), the **session JSONL** (`~/.pi/agent/sessions/…`), and a
**fresh `ps` read** (through the probe CLI). The whole point of #1178 is that a frozen
session-file `mtime` alone renders *dead*, *running-quiet* and *wedged* identical, so the doc
states per state what is actually being read.

**#1777 added a FOURTH input, and it is a different KIND of input.** The three above answer
*"what is the state of this session's process?"* and all three require a **transcript** to
exist: an orchestrator lane runs `pi -p --no-session` (`lane.sh` / `fix-one.sh` /
`merge-one.sh`), so it has no session id, no JSONL, and no cmux record. It is in **no**
population built from those three, however wide the escalation policy — measured 2026-10-15:
the scheduled report listed `lanes=22` and the live `fix-<pr>` lane was not among them, while
a controller read the empty session grep as CLEAN over a live writer.

The fourth input is the **ref-claim registry** (§7): `refs/claims/<pr>-<sha12>`, a durable
root commit whose message carries `owner=<host>:<pid>` (or the non-PID T3 owner `<host>:t3:<id>`,
agent-infra#4995) and `lease_until=<digits>`, written by `scripts/orchestrator-harness/claims.sh`. It answers *"which lanes exist at all?"* — the
population question — where the other three answer the *state* question. It is consulted
**only** where the session ladder had nothing to go on (§4), so it can never override session
evidence, and **every claim verdict is `unknown`**: a claim asserts **ownership** (a declared
lease window), never **incarnation**.

| state | what is read | evidence required |
|---|---|---|
| **`dead`** | process identity **+** transcript mtime | a **non-empty** candidate set **and** every candidate positively `absent` or `zombie` in a fresh `ps` read **and** the JSONL did not grow inside the window — non-growth **positively known** |
| **`running-quiet`** | transcript growth / record freshness / turn boundary / (tool veto) | any of: JSONL **grew** inside the window (even with no fenced holder), a fresh non-idle record, an in-flight tool whose watchdog bound has not expired, JSONL frozen *within* the stream bound, or a transcript whose last turn **ended** |
| **`wedged`** | fenced holder **+** frozen transcript **+** a **positively OPEN turn** | JSONL frozen **past the stream bound** (`STREAM_STALL_MS`, 20 min; strict `>`) **and** the transcript's last message-bearing entry shows an **unfinished** turn **and** no un-expired tool veto **and** no fresh non-idle record |
| **`idle`** | fenced holder **+** JSONL age | a fenced holder, no vetoes, and JSONL age **past the retirement proof** (`IDLE_MS`, 24 h — the reaper's own idle proof) |
| **`unknown`** | — | a **named abstention**. Never a dumping ground, never a weaker `wedged` (see §4) |

### Ordering is the safety property

`evaluate` decides in this order (each step is a return; nothing later can override an earlier
verdict):

0. **Evidence availability** — a failed `ps` or an unreadable store abstains (`ps-unreadable` /
   `store-unreadable`). A failed read is never `dead`.
1. **Growth** — a JSONL that grew inside the window is **positive liveness evidence**, decided
   *before* identity, so a growing lane can never read `dead` (`jsonl-grew`, reporting
   `writer-unidentified` when there is no fenced holder).
2. **Identity** — the **only** source of `dead`. Non-empty candidate set, every candidate a
   positive `absent`/`zombie` witness (`is_dead_evidence`), non-growth positively known (the
   separate `jsonl_grew is False` guard).
3. **The vetoes** — a fenced holder exists; every "still working" signal is a **veto against
   `wedged`**, never a reason to escalate: un-expired tool veto, then fresh non-idle record.
4. **Age** — past the `IDLE_MS` proof (24 h) ⇒ `idle`; within the `STREAM_STALL_MS` bound (20 min)
   ⇒ `running-quiet`.
5. **The turn boundary** — frozen past the bound and short of the proof: `wedged` only on a
   positively open turn, else `running-quiet` (turn ended) or a named abstention.

### `wedged` requires POSITIVE evidence of an OPEN turn

Before the #1254 fix, `wedged` fired on *any* frozen transcript — and a merely-idle interactive
lane read `wedged` 47 minutes after its turn had completed (the incident is recorded in
`lane_liveness.py`'s header). A session file stops growing for two opposite reasons: the lane is
**at a prompt**, or it is **stuck mid-turn**. "Quiet for 20 minutes" is the fleet's normal resting
state, so a frozen file alone is not a stall.

`wedged` therefore requires one of these shapes in the transcript's **last message-bearing
entry** (read backwards from EOF; the boundary is always at the end):

| open shape | transcript evidence |
|---|---|
| `turn-open:pending-tool-call` | an assistant message **carrying tool calls** whose `stopReason` is not one under which pi discards them (`error` / `aborted`); or `stopReason: toolUse` |
| `turn-open:awaiting-assistant` | a `toolResult` with no assistant reply after it |
| `turn-open:awaiting-response` | a user prompt with no assistant reply after it |
| `turn-open:no-terminal-stop` | the last assistant message carries no `stopReason` **and no tool calls** (a call-carrying message with no `stopReason` is `turn-open:pending-tool-call`) |

A transcript whose last turn ended with a terminal `stopReason` on a message carrying **no** tool
calls (`stop` / `length` / `error` / `aborted`), or with `error` / `aborted` on a message
**carrying** tool calls, is **RESTING**: it reads `running-quiet`, never `wedged`, short of the
24 h retirement proof — and the `reason` names the path that returned that state
(`quiet-within-bound` inside the 20 min bound, `turn-ended` past it, `record-non-idle-fresh` or
`tool-in-flight` while those vetoes hold).

Terminality is an **explicit set**, never a fall-through: on a message carrying **no** tool calls, a
`stopReason` outside it — including one pi has not emitted yet — **abstains** (`unknown` /
`turn-unknown:<stopReason>`) rather than asserting the lane is resting. A message **carrying**
calls is decided by the rule above first, so an unrecognized reason with calls is an OPEN turn,
not an abstention. `turn-ended` is RESTING (unescalatable, never `wedged`), so a
default that lands there would read a genuinely suspended lane as merely quiet — the fail-open
direction this classifier exists to remove (#1272).

> **pi behaviour, and how it was established.** The stop-reason rule rests on pi's own semantics.
> Measured by the #1254 unit over **426 live session files**: of assistant messages carrying tool
> calls, `toolUse` 147,466 with 147,431 `resultFollows`; `error` 115 with **0**; `length` 78 with
> **78**; `aborted` 16 with **0**. `resultFollows` is **not** `executed`: pi's own source
> (`pi-agent-core` `dist/agent-loop.js`, `failToolCallsFromTruncatedMessage`) routes a `length`
> message's calls to a failure path — every result after a `length`+calls message carries
> `isError: true` ("Tool call … was not executed") — and then **continues the turn**. So
> `length`+calls is an OPEN turn awaiting the turn's next step, while `error` / `aborted`
> **discard** their calls and end the turn. (An earlier reading of the same 78/78 count called
> those calls "executed"; a count of results is not evidence of work.) This is third-party
> behaviour, not our contract — if pi changes it, the measurement and the source are what must be
> re-checked. The classifier's verdict is unaffected either way: `length`+calls is OPEN.

---

## 2. Why `dead` needs a process check

This is the core finding. `dead` is not a state any of the fleet's older detectors could emit,
and the failure mode is worse than a wrong label:

| detector | population | can it say `dead`? |
|---|---|---|
| `~/.pi/agent/state/map-sessions.py` | session files (`glob` + `st_mtime`); **no process read at all** | **no** — a dead lane and a quiet lane are the **same row** |
| `~/.pi/agent/state/stall-sweep.py` | `cmux top --processes` → chats with a **live pi pid** | **no** — a dead lane is **absent from the report**, not reported as dead |
| `~/.pi/agent/state/stale-stuck.py` | cmux process rows, then `if not pis: continue` | **no** — also **absent** from the population |

So a lane whose process is gone either reads as an ordinary quiet row (the file-derived detector)
or **disappears** (the two process-derived detectors). **Absence is the one failure mode a report
cannot show** — and it is the five-hour loss on #1178: nothing reported the lane as gone, so
nothing prompted anyone to look, and the lane had to be respawned rather than nudged.

The scheduled driver closes this by deriving its **population from the durable store**, which
outlives the process: a lane whose process is gone stays *enumerated* and can be *reported* as
`dead`. The store answers *which lanes exist and what incarnation they had*, the session JSONL
answers *whether it is still growing*, and the probe CLI answers *whether that incarnation is
still alive*.

The mirror failure is real too: a working child was once declared `wedged` with
`toolsInFlight=1` / `toolAgeMaxMs ≈ 1.19M ms` while it was still working. That is why every
"still working" signal is a veto (§1).

> **Tracked vs untracked.** None of the three detectors above is in this repository, and nothing
> tracked installs them — they live in `~/.pi/agent/state/` on the host. The thing that decides
> liveness must therefore be the tracked, tested, reviewed artifact
> (`tools/fleet/liveness.py`), not a lone state-directory script. Unit 4 (rewiring the three
> consumers) is blocked on a decision about their repo home and is **not** done.

---

### 2a. Ownership — whose workspace is it? (identity is EVIDENCE, not a name list)

> **The rule:** a workspace is a **fleet lane** only when that is *demonstrable*. Everything else is
> the **owner's**, and the owner's is protected by default. Owner ruling, 2026-10-20: *"we shouldn't
> use a stale list of workspaces [...] we use a decision tree that was designed to know what lane has
> WIP and which not."*

This is a different question from liveness: a lane can be provably alive (§1) and still not be ours
to dispatch into. There are two demonstrable forms:

| evidence | where it comes from |
|---|---|
| the session cwd is a **fleet worktree** — a **real linked** worktree under `.../.worktrees/<name>` (a `.git` FILE whose `gitdir:` points at `<main>/.git/worktrees/<name>`, which is what `git worktree add` writes), or `<$FLEET_HOME>/wt-<slug>` | `lane-status.py` publishes cmux's own `current_directory` on every snapshot row |
| the cwd carries a **fleet spawn marker** — `$O/bg/<name>.started` naming its `worktree=`, where that path is itself a **real linked worktree** (a `.git` FILE pointing at `<main>/.git/worktrees/<name>`) | `nonblocking-dispatch.sh`, when it backgrounds a worker; a marker whose directory no longer exists is ignored, and so is one naming a plain directory or a main checkout (`.git` as a DIR) — the writer only checks `-d`, so a marker is evidence about a *worktree*, never about a container |

The cwd is **resolved** (`realpath`: `..` collapsed, symlinks followed) before it is judged, so a
path that only *spells* like a lane is not one — and being *named* is never enough on its own. The
path must be inside a real linked worktree, which means its `.git` is a **file pointing at
`<main>/.git/worktrees/<name>`** — the pointer `git worktree add` writes. A plain directory of that
name is not a lane, and neither is a `.git` file written by `git submodule` or `git init
--separate-git-dir` (they point at `…/.git/modules/<name>` or a custom dir).

**The `wt-<slug>` shape is anchored to the roots the fleet actually writes in**, not to a list of
homes: `$FLEET_HOME` / `$CELL_HOME` / `$FLEET_CELL_HOME`, `$HOME`, the cell home, **and the temp
root**. The temp root is measured, not a convenience: the fleet's own recipe is
`git worktree add /tmp/wt-<slug>`, and the reap log (`state/pi-reap-worktrees.log`) records `/tmp/wt-*`
lanes whose `.git` file points at a cell checkout (`gitdir: /tmp/cell-t3/.git/worktrees/wt-9204`) —
every one of them read as the owner's under the first version of this rule, which listed only
`$HOME` and `/tmp/cell-home`: a home whitelist re-creating the very defect the shape was introduced
to fix. The digit-only rule the shape replaced had the same problem in the other direction: it
classified this box's own `wt-lane-identity` worktree as the owner's.

**A `wt-` NAME is not the evidence either.** The path must be a real linked worktree (a `.git`
FILE pointing at `<main>/.git/worktrees/<name>`) inside one of those roots: `/tmp` is world-writable, so a bare `/tmp/wt-anything` directory
would otherwise be a dispatch target — acceptance without evidence. Measured, the `/tmp/wt-*` lanes
in the reap log are real linked worktrees, so nothing real is lost.

⛔ **Stated boundary: the name is also a GATE, and unknown provenance resolves to the OWNER.** The
`wt-<slug>` arm requires both the anchored name *and* the worktree artifact. So a **real** linked
worktree directly under a fleet root whose name is anything else — `/tmp/w9516`, `/tmp/p9660-resid`,
`/tmp/l9400` — does **not** match, and is PROTECTED. Measured on this box: **25 of the 33** real
linked `/tmp` worktrees in `state/pi-reap-worktrees.log` are classified that way. Those lanes are not
dispatchable, and a report line for one says "not a fleet worktree — PROTECTED as the owner's own
work", which is the fail-closed answer, not a measurement of ownership.

This is deliberate, and the tempting repair is the defect. Dropping the name and accepting any real
linked worktree at depth 1 would re-open exactly what this section exists to close: `git worktree add
~/tortoise-wip fix/x` produces that shape, so the owner's own scratch work would become a dispatch
target, a pr-doctor `reset --hard` target, and a heartbeat typing target — the `Personal website`
incident re-created. Pinned by
`test_a_real_worktree_in_a_fleet_root_is_still_not_a_lane_without_the_NAME`; do not flip that test.

Neither spelling is the real question, in *either* direction. Both need **provenance** — a durable
record of which worktrees the *fleet* created — which is **agent-infra#2213**. The only such record
today is `$O/bg/<name>.started`, and measurement shows it names only `<repo>/.worktrees/prd-*`, so it
cannot yet adjudicate these. Until that registry exists, an unprovenanced worktree is the owner's: a
wrong refusal costs a lane one dispatch cycle, a wrong acceptance types into someone's uncommitted
work. Loud in the report, safe in the direction that matters.

**A bare cell checkout is not a lane.** `/tmp/cell-ai`, `/tmp/cell-t3` (a main checkout, `.git` a
DIR) are PROTECTED: work is dispatched into *worktrees*, never into a cell's main checkout.

**Unreadable is PROTECTED, never "idle lane".** An absent cwd is not evidence of idleness; it is the
absence of evidence, and the fail-closed direction for *may I type into this?* is **no**. The
predicate is `_is_fleet_worktree()` in `scripts/lane-actions.py`, unit-tested against both
directions: a worktree `git worktree add` created under a fleet root (a `.git` FILE pointing at
`<main>/.git/worktrees/<name>`) → fleet; the same name with no such pointer, or the owner's project
path → owner. A path carrying an embedded NUL is **rejected before resolution**, not caught after it:
`realpath` only raises for a NUL from Python 3.10, while the 3.9 interpreter the orchestrator scripts
run returns the poisoned string — so a cwd nobody could read would otherwise decide its own
classification from its own first segment (`agent-infra#2219`, review round 11).

**Deploy order.** Identity reads the `cwd` field that `lane-status.py` publishes, and the two
files deploy independently. `lane-status.py` must land first: until it does, every row carries no
`cwd`, every lane reads PROTECTED, and the beat says `IDENTITY-UNREAD->N (… NOT a quiet fleet)`
rather than going silent — loud, but still a fleet with no dispatch list.

**A blind instrument says so.** Because the rule is fail-closed, a fleet-wide loss of the cwd
evidence would otherwise present as a *quiet* fleet: every lane PROTECTED, LIST 1 empty, beat line
`NOTHING-ACTIONABLE`. `build()` therefore counts `n_protected` / `n_identity_unread` (both published
in `--json` next to `dispatch_targets`); the beat says `IDENTITY-UNREAD->N (… NOT a quiet fleet)`
when no lane's cwd was readable, and `PROTECTED->N` whenever the identity rule is what emptied the
list (no lane offered, and at least one PROTECTED) — a lane excluded by a wrong *identity* rule has
a readable cwd, so it raises no unread counter and would otherwise vanish silently. A list emptied
by the **mechanical** tree instead (every lane WORKING, nothing protected, nothing unread) is a
genuinely quiet fleet and carries neither clause. `lane-status.workspace_cwds()` writes a
failure to stderr instead of swallowing it, per row as well as for the whole roster.

**The defect this replaced, with its evidence.** Protection used to be
`PROTECTED = ("DMeer", "DMer", "HANG")` matched by **substring** against the workspace *name*. The
owner's workspace is titled **"Personal website"**, so it matched nothing: the roster classified it
as an idle fleet lane and the PR doctor dispatched a tortoise PR brief **into it** — twice, reported
by the owner. A name list protects the names somebody remembered; every name it misses fails toward
*idle: dispatch it*. The historical names survive only as an additional **union**.

**A dispatch target is EVIDENCED idle, not "quiet".** `scripts/lane-actions.py` publishes
`dispatch_targets` (== LIST 1 in `state/NEEDS-ACTION.md`), and only a lane that passes
`is_dispatch_target()` is in it: fleet identity, not already nudged, **DONE-IDLE**, a **completed**
last turn (`last == "assistant"`), no child and no tool in flight, and a confident `DONE_READY` from
the words layer. `WORKING` / `TOOL-IN-FLIGHT` / `CHILD-*` / `UNBOUND` / `WEDGED` are never targets,
however quiet they look and whatever their words say.

**The dispatcher that acts on this never uses a cmux pane.** `scripts/pr-doctor.py` retired the
lane-table send (#1874) and **spawns** a background worker in a worktree it created
(`<repo>/.worktrees/prd-<n>`) via `nonblocking-dispatch.sh`. Two gates stand in front of that spawn,
and they are not in the same place: the `WORKTREE_ROOT` shape refusal happens **before any git
call**, while the adopt-arm refusal (the one arm that reaches a directory *this job did not create*)
happens **after** `git worktree list` and the liveness probe, and **before** the path is returned for
`dispatch()` / `reset --hard` — which is the property that actually protects the directory.

**Stated boundaries** (each is filed, not forgotten):

1. **Provenance is inferred from shape.** An owner who runs `git worktree add` inside their own
   project (`~/Personal website/.worktrees/preview`), or puts a `wt-<slug>` directory in a fleet
   home, produces a path this rule accepts. Closing it needs a durable **fleet-created-worktree
   registry** (#2213); it is not narrowed to a registry *now* because on the box the directive was
   written on there are 0 spawn markers and 40+ live lanes under `.worktrees`, so a registry-only
   rule would empty LIST 1 — the silent failure the same file legislates against. Pinned by
   `test_an_owners_own_real_worktree_is_the_documented_boundary`.
   **The same root has a second, opposite symptom, and it is NOT a reason to widen the rule:** a real
   linked worktree under a fleet root whose name is not `wt-<slug>` reads PROTECTED (§2a, measured
   **25 of 33** in the reap log), so those lanes are not dispatchable. Widening to "any real linked
   worktree at depth 1" would fix that by accepting the owner's own scratch work instead — the
   failure in the paragraph above, which is the more expensive one. Both are #2213.
2. **Three senders still decide by name** (#2214): `turn-classify.py`'s `NEVER_NUDGE`,
   `orchestrator-heartbeat.sh`'s `free=`/`wip=` capacity list, and `orch-send.sh`'s map-row
   refusal. They predate this rule and each holds a *different* datum (a session file, a Bash
   snapshot row, a generated map), so applying it there is its own change — one of them
   (`turn-classify`) would go fleet-wide silent if the rule were copied in naively, because a
   session without a `cwd` record yields no evidence. **The guarantee in this section is the
   dispatcher's** (`lane_actions` + `pr-doctor`), not the fleet's.

---

## 3. The identity ordering

> **One rule, two languages, one process boundary.** The rule is
> `scripts/lib/pid-identity.sh`; the Python classifier cannot source a Bash function, so the
> library exposes a guarded-main **CLI** (`probe` / `probe-argv` / `argv-candidates`) and the
> classifier forks it. Adding a second identity probe anywhere is the "two contracts for one
> safety rule" defect #1178 exists to remove.

**Four consumers, still one rule.** `scripts/lane-watchdog.py` (the wedge reaper) forks the same
CLI **at signal time**, immediately before each `os.kill`: it supplies the incarnation it recorded
when it measured the subtree, and signals only on `holder`. It derives no identity of its own — an
earlier version signalled by pid alone, which is the superseded form recorded in §6.

**A fourth consumer: the `pi` POOL's owner** (`scripts/orphan-reap.py --pool pi`, 2026-10-22). The
`ppid=1` orphan class above could not see a lane's `pi` at all — bare argv, reparented to launchd
or sitting under tmux — so the session pool had no owner and grew without bound. That reaper
derives the session **from the pid** (the JSONL whose name-stamp is within the canon's
`FENCE_TOLERANCE_SECONDS` of `now - etime`; an argv `--session` form is left to
`scripts/lib/pid-identity.sh`, never re-parsed), then calls **`liveness.gather`** — so the store is
read and its vetoes apply — appends the live pid it is holding as a `HOLDER` candidate (the C2
direction), and acts **only** when `evaluate` returns `idle`. ⛔ **And in the shipped default it
does not act AT ALL**: the canon verdict is necessary, not sufficient. The chain must also pass the
recorded HOST DECISION (§`#1207`, owner-approved as option A on `#1297`): a human terminal or
login shell is `KEEP-HUMAN`, and a chain that is **unparseable OR carries no host app at all** is
`unknown` — *report only, never reap*. A `pi` reparented to launchd has no ancestry left to show a
host, which is exactly this pool's target population, so its reapable set is **empty by decision**:
the census ships, arming it is a reopen (one named constant), never a flag flip. Three process
gates sit in front of
that verdict — CPU delta < 0.10 s over the printed window, ancestry walked to the top (a
Terminal/iTerm/login-shell/tmux ancestor is `KEEP-HUMAN`), and progress judged against the
process's **own** median inter-entry gap (age ≥ max(`IDLE_MS`, 100× the gap)) — and the four
reported states are `LIVE`, `PARKED-REAPABLE`, `KEEP-HUMAN`, `UNVERIFIABLE`. Its declared blind
spots are the ones §1 leaves it: a `pi` that leaves no bindable session file (a print-mode / `task`
child, or a resumed session keeping its original name-stamp) has **no progress channel**, so one
of the three gates cannot be evaluated on it — a PARKED one abstains as `UNVERIFIABLE`
(`no-progress-channel:<binding>`), never as "nothing to reap", while a BUSY one still reads `LIVE`
off gate 1 (the CPU delta). That asymmetry is deliberate, not a gap: `PARKED-REAPABLE` is only
reachable by a row that HAS a transcript (the abstention on a missing one sits on the same path),
so nothing is reaped either way, and collapsing a busy unbound lane into an abstention would
destroy the census's one diagnostic job — telling progress from parked. The guarantee is the
abstention on the PARKED row, not a promise that an unbound row can never read `LIVE`. A **second**
declared blind spot is the SWITCHED session (`/new`, `/fork`, `/clone`): pi writes a fresh stamped
file and leaves the abandoned one behind, so the fence binds the dead transcript and the row can
read `PARKED-REAPABLE` for a lane that was writing seconds ago — masked to `UNVERIFIABLE` under the
shipped host decision, and a wrong kill only where that decision is reopened (#2475). A **third** is
the HOST ALLOWLIST: an interactive host that is not listed in `HUMAN` is invisible to gate 2
(WezTerm/Ghostty/Zed are covered; a VS Code `Code Helper` cannot be matched at all, because
`ps -Ao comm=` is space-split, so such a session is caught only through a shell/terminal ancestor,
or not at all). That list is an allowlist of owners, so a NEW host is a real gap rather than a bug.
On a box where the hook store is unreadable every
row that **reaches** the canon abstains as `store-unreadable`, because that is what §1 requires of
the verdict it consumes — a row under a terminal/login-shell/tmux ancestor is `KEEP-HUMAN` from
gate 2 **before** the canon verdict is consulted and so does not abstain (the canon is still read;
gate 2 supersedes its answer). The safe property holds either way — nothing is reaped — but
`counts.UNVERIFIABLE == pool size` is **not** a store-health probe, and 0 UNVERIFIABLE does not
mean the store was readable. Beyond those three, the pool inherits §1's remaining blind spots
verbatim: a same-fence start in the same cwd (`ambiguous-binding`), another uid's processes (the
pid-side cwd filter is skipped and `binding_detail` shows it), memory/fd pressure, and a live child
of a parked parent it does not enumerate — the runtime `declared blind spots:` line prints the same
list, so the header, the report and this section name one set.

The shared rule, in the reaper's own vocabulary (`scripts/lib/pid-identity.sh`,
`scripts/pi-reap-idle.sh`):

1. **Candidates are a UNION.** The candidate set for a session id is the current store record,
   **every** `priorProcessGenerations` entry, every pid whose **argv names the session** in a
   resume form (`pi --session <id>`, `-r <id>`, `--resume <id>`, or `--session=<id>`), and — for
   the `pi` pool below — the pid that pool's reaper is itself holding (a *positive* observation
   from a fresh `ps` read; a bare-argv `pi` is invisible to the argv source). The union —
   not the newest, not the first — is what stops a resumed session's stale tag from calling a live
   lane dead. Without the argv source, "the record's incarnation is gone" would be silently
   equated with "the lane is dead".

2. **A pid holds the session its store record names only if the fence matches.** A fresh `ps`
   read must show it present, **not a zombie**, and its `lstart` must be within
   **±`FENCE_TOLERANCE_SECONDS`** (default 3 s) of the recorded `pidStartSeconds`. ⚠️ The `pi`
   pool below fences against a DIFFERENT datum on the SAME bound: the session JSONL's
   **name-stamp** (UTC, ms) against `now - etime`. Same tolerance, different evidence — stated
   here so the two are not read as one reading. The fence
   exists because second-granularity rounding differs by up to ~1 s; its whole purpose is to make
   an identity *uncertainty* fail safe. An unrelated process that inherits a dead session's pid
   fails the fence and is **not** its holder. A pid whose **argv** names the session is a *direct*
   identity claim instead (`probe-argv`): a live, non-zombie argv-claiming pid is the holder with
   **no fence applied** — there is no recorded start to fence against.

3. **A zombie is a corpse, not a holder.** `stat` `Z*` (`<defunct>`) is excluded from the holder
   set: the probe returns `zombie` at exit 1, and the reaper's classify loop skips it. Without
   this rule a zombie pi would satisfy a naive existence probe, `dead` would become unreachable,
   and a dead lane would be reported `wedged` — a dead lane called alive.

4. **Non-vacuity is load-bearing.** Two guards keep "every candidate is gone" from being
   *vacuously* true:
   - `is_dead_evidence` requires a **NON-EMPTY** candidate set. An empty set is `unknown`
     (`no-holder-record`) — exactly where the reviewed kill path abstains
     (`SKIP incarnation-unmatched`); a live lane with a session file and no store record must never
     read `dead`.
   - `pid_table_nonempty` treats a read that *succeeds* but prints no table as **UNREADABLE**
     (exit 2), never as "no such process": the probing process itself must appear in any real
     table.

5. **An unresolvable read ABSTAINS.** Exit codes are the contract: **1** = positively `absent` or
   `zombie` (the only shapes that may witness `dead`); **2** = `unknown`/`unreadable`/`off-fence`
   (**never** a death witness); **0** = `holder`. A **live process whose recorded start is
   off-fence** (stale, wrong, or unparseable) is `unknown`, never `dead` — this is the direction
   the reaper already takes (`stale sibling: no vote`; `SKIP incarnation-unmatched`). A read that
   failed, or a missing/unrunnable probe CLI, is exit 2 and must never be collapsed into exit 1 —
   a probe that did would manufacture `dead` out of a failed `ps` invocation.

6. **Fail-closed abort.** The reaper aborts with exit 3 rather than acting on an unverified
   premise: identity library missing, `ps` enumeration failed, descendant map unavailable, store
   missing/corrupt with candidates present, lock held, log unwritable. The classifier's CLI
   returns **3** for `unknown` and **2** for a usage error — an env/usage failure decides nothing.

> The fence, the zombie rule, non-vacuity, incarnation matching, and the abstention direction are
> all pinned by `tools/fleet/liveness.test.py` (**57 tests with 112 paired mutations**: the
> #1178/#5389 verdict suite is **T1–T24**, the #1777 claim evidence is **T25–T31**, and the log-axis
> suite is **T32–T57**. The ids are
> unique — the #5389 in-flight-tool tests are T21–T24 and simply *defined last*, appended after the
> #1777 block, so definition order is not label order) and by the
> reaper's own suite (`scripts/pi-reap-idle.test.sh`).

---

## 4. The abstention doctrine

**`unknown` is a first-class answer.** It always carries a **named reason** — never a bare
`unknown`, never a weaker `wedged` — and exit code 3 marks it at the CLI. Absence of evidence is
not a stall.

| reason | meaning |
|---|---|
| `ps-unreadable` | the `ps` read failed; nothing was decided |
| `store-unreadable` | the hook store is missing, corrupt, or shape-drifted |
| `jsonl-age-unknown` | the session file could not be aged, so non-growth cannot be proven |
| `no-holder-record` | the candidate set is empty (the non-vacuity guard) |
| `off-fence` | a live process whose recorded start could not be matched |
| `incarnation-unmatched` | no fenced holder and at least one candidate abstained (not all abstainers `off-fence`) |
| `turn-state-unknown` | the transcript tail could not be read as a turn boundary |
| `turn-unknown:<stopReason>` | on a message carrying **no** tool calls, the last assistant message's `stopReason` is outside `TERMINAL_STOP_REASONS` — unrecognized is not terminal (#1272) |
| `tail-after-compaction` | a compaction entry is the last entry (see below) |
| `tool-age-single-sample` | ONE `tool_age_max` reading was supplied; ``still running`` and ``just started`` are the same number (§15) |
| `tool-age-open-pending` | two readings, no drop, and the same call is still UNDER the watchdog's age backstop (§15) — pending, never a stall |
| `heartbeat-unreadable` | the heartbeat source could not be read, or carried no `tool_age` token — never read as `0 ms` |
| `heartbeat-on-session-query` | the heartbeat axis was supplied TOGETHER with session/claim/CPU evidence; the axis is one query wide, so it refuses rather than masking (§15) |
| `heartbeat-stale` | the heartbeat SOURCE is older than the watchdog's own heartbeat bound, so it is a reading of something that stopped emitting (§15) |
| `heartbeat-session-ended` | the source carries the run's own end (`session_end` / `"alive": false`) — a finished run's tool age is history, not a state (§15) |
| `heartbeat-ambiguous-nonce` | the source carries markers from several dispatches and the caller named no nonce; the axis cannot judge that contest (§15) |

**The six claim reasons (#1777)** — emitted only by `liveness.claim_verdict`, from
`tools/fleet/claim_lanes.py`'s read. Every one of them is `unknown`, so a claim can neither
escalate nor be rendered as a green light by an exit-code consumer:

| reason | asserts | does **not** assert |
|---|---|---|
| `claims-unreadable` | the namespace could not be consulted at all (git failed / timed out / git absent; or a snapshot that is missing, stale, or shape-drifted) | anything at all about any holder — **never** "no claims" |
| `no-claim-visible` | this HEAD's key is absent from a **successfully read** registry | that the head is free: the key is HEAD-scoped and the registry is transient (refs are deleted on release and pruned on expiry, and `fix-one.sh` releases before `merge-one.sh` re-claims a new head — a designed no-claim window *inside* a live lane) |
| `claim-owner-unparseable` | a claim exists and its owner string is unusable (`?`) | who owns it; any liveness — presence alone refutes freedom |
| `claim-held` | **ownership** liveness: the declared lease window is open, read exactly as `claims.sh`'s `claim_acquire` and `orch-loop.sh`'s `claim_live` read it | that any process is alive |
| `holder-on-foreign-box` | a claim exists whose owner host is not this host (provenance) | the foreign holder's process liveness — it is **never** probed (a local pid collision could read `absent`, and `absent` is a death witness) |
| `claim-holder-unverifiable` | no open lease and no probeable incarnation | that the holder is gone or dead |

The cascade is **ordered and total**: `claims-unreadable` → `no-claim-visible` →
`claim-owner-unparseable` → `claim-held` → `holder-on-foreign-box` →
`claim-holder-unverifiable`. The first matching rung wins and the last is a catch-all, so the
six partition the input space, and L15 pins that with a nine-fixture ordered table whose
completeness is **asserted** (the test fails unless every rung is exercised — a partition, not a
sample) plus an order-independence check over every permutation of the holders. T28 walks the full
{readable}×{present}×{scope}×{lease} cross-product (36 cells) and asserts every verdict there is
`unknown`, named, and `holder_pid`-free. An unusable owner therefore outranks an open lease, and an
unreadable read outranks everything.

**A trailing compaction tail abstains rather than asserting `wedged`.** pi writes a
`compaction` entry **between** turns and immediately starts the next call — measured by the #1254
unit over the same 426 live session files: 483 compaction entries exist, 477 are followed by a
message entry, and 357 of those are an open `assistant/toolUse`. A frozen transcript whose last
entry is a compaction is therefore **not** evidence that the turn before it ended, and reading it
that way would classify an OPEN turn as resting. The classifier returns
`unknown`/`tail-after-compaction` instead — a **deliberate, disclosed under-report**: the cost is a
lane left unnamed in the diagnostic band rather than one mislabelled. The decision and its revisit
condition are documented in `liveness.py` (`turn_from_jsonl`).

---

## 5. Known boundaries — stated as boundaries

These are **limits of the mechanism**, not bugs. Each is stated so a reader does not over-read a
verdict.

1. **The CPU-provenance field is inert for fleet (interactive) sessions.** `cpu_advanced` /
   `cpu_stall_ms` are tick fields produced by `extensions/task-heartbeat.ts`, which is gated to
   **task children** (`TASK_HEARTBEAT=1 AND PI_MODE=print`; silent in interactive sessions). The
   cmux hook store does not carry them. So the `CPU_LIVENESS_TOOL_NAMES = {"bash"}` refinement
   (`task` deliberately absent, so a CPU-flat nested sub-agent is not mislabelled) is correct and
   tested, but **unreachable for a fleet lane today**. Consequence: **for fleet sessions `wedged`
   rests on JSONL freeze + no un-expired tool veto + no fresh record + a positively OPEN turn in
   the transcript tail** (the only open-turn signal — boundary 2 below) — nothing more. This was
   flagged, not hidden, by the unit-1 report. Since #5389 the tool veto IS fed from the transcript
   (item 2), but the CPU pair is still absent there, so a fleet lane's in-flight tool reads
   `"unknown"` and is bounded by the AGE backstop rather than by `tool-silence`'s 20 min. The
   attribution refinement remains correct — and remains unfed.

2. **The tool-veto layer is LIVE for fleet lanes, fed from the lane's own transcript (#5389).**
   `_tool_from_record` builds a `Tool` from the store record's `toolsInFlight` / `toolAgeMaxMs` /
   `streamAgeMs` / `toolUpdates` fields — and **no record in the fleet store carries them**
   (measured 2026-09-20: **0 of 1409**; re-measured 2026-09-29: **0 of 1011**; the unit report
   recorded 0 of 701). That route is still inert, and **no `ps` child scan was added to make it
   live**. Instead `gather` falls back to `tool_from_jsonl`, which derives the in-flight tool from
   the transcript this module **already reads** for its turn boundary: an assistant message carrying
   tool calls with no `toolResult` after it **is** a tool in flight, and its entry timestamp dates
   the call. The one OPEN shape that is NOT in flight is a `length`-truncated message: pi FAILS
   its calls (`failToolCallsFromTruncatedMessage`, all 78 measured results `isError: true`), so
   the derivation abstains there and the lane keeps the honest `wedged` verdict rather than being
   held quiet to the 4 h backstop by a phantom tool (#5389 review P2). Positive control over the
   **300 most recently modified** lane transcripts: **31–37
   carried a derivable in-flight tool** across repeated runs (`bash` and `task` dominate; `write`
   and `subagent` appear occasionally) where the record path supplies nothing. The corpus is live
   and written to continuously, so the exact integer moves run to run — the durable claim is the
   one that reproduces: the check FIRES, on real transcripts, in the tens.
   The store route stays authoritative when a producer supplies it — it carries two fields the
   transcript cannot (`toolUpdates`, and the `cpuAdvanced`/`cpuStallMs` pair from the task-child
   heartbeat, gated to `TASK_HEARTBEAT=1 AND PI_MODE=print`).

   **What is disclosed rather than implied:** because a derived tool HAS no CPU channel, its
   `in_flight_progress` is `"unknown"` by construction, so on today's fleet inputs the
   `progressing` / `no-progress` arms of the mirrored tri-state do no production work. The live
   behaviour change is (a) itself plus the `unknown` fall-through — the classifier no longer lets an
   unreadable channel expire the veto at S. The tri-state is mirrored so the rule has ONE definition
   for the day a producer supplies the fields, which is what §6 requires; it is not claimed to be
   exercised by fleet lanes today.

   **The derived tool leaves both of those at their fail-closed default**, so `tool_veto_expired`
   takes the AGE backstop (4 h; the derived tool sets `turn_active=True`, the fail-closed choice, so
   the 30 min branch is not reachable from it) rather than `tool-silence`'s 20 min. That is a
   reprieve from S, not an exemption from the ceiling: the watchdog's own `tool-stall` backstop is
   **progress-blind** (no CPU conjunct), so for a tool with no readable CPU channel the watchdog's
   cut and this veto land on the SAME bound. The classifier therefore does not stand quiet where
   the watchdog had already cut — it holds LONGER than `tool-silence` would, and exactly as long as
   `tool-stall` does — and every shape with a readable tool age is bounded (T9: never forever), because a clause that does not fire falls through to the backstop rather than holding the veto open. §5 item 2's
   pre-authorisation ("a consumer supplying the fields ... would make it live — that is a wiring
   change, not a new rule") is discharged by a READER change, not a new writer; the other clause it
   offered — "a `ps` child scan" — was not needed and was not built.

3. **The turn boundary is a bounded, backwards read.** The scan reads at most 256 KiB from EOF
   (growing to a 16 MiB cap only if no message entry is found — a shape pi does not write). The
   bound is safe because the boundary is always at the end; over the 426 live session files every
   one had a message entry inside the first 256 KiB.

4. **The population comes from the durable store; closed panes are filtered out when the cmux
   layout is readable.** The store retains workspaces whose pane has since been closed (measured
   on this host: 8 of 34), so they can appear only on the fallback path. The driver filters
   to the set of workspace ids cmux currently has open (read from cmux's persisted layout — the
   `cmux` CLI is **unusable from launchd**, which refuses non-cmux callers), and falls back to the
   store's own workspace set, **saying so in the report**, if that file is unreadable. It never
   falls back to an empty population.

5. **Escalation is `dead`-only, and only for a still-active lane.** `wedged` / `idle` /
   `running-quiet` / `unknown` are **reported** with their evidence but do not file an issue — a
   reporting fix is not a licence to escalate a diagnostic state. A `dead` lane files only while
   its last activity is within the reaper's 24 h idle proof; older ones are still *listed* as dead
   but withheld from escalation (retirement, not a stuck lane).

6. **No liveness input is read from a PR or issue body.** The verdict's inputs are the store, the
   session JSONL, a fresh `ps` read, and — since #1777 — the ref-claim registry (§7). Other
   tooling on the merge rail does read PR bodies — the
   compliance gate (`scripts/check-pipeline-compliance.sh`) and `scripts/record-review.sh` — but
   none of that output is an input to a liveness verdict. Where this doc cites an
   issue or PR number, the citation is a **pointer**; the substantive claim is cited to code, a
   test, or a stated measurement.

7. **The population is the cmux population, and orchestrator lanes are absent from it BY
   CONSTRUCTION (#1777).** This boundary is the defect the section above closes, and it is stated
   here so a reader does not over-read the report's silence: a lane missing from
   `lane_liveness.py`'s report is **not** a lane that is not running. `lane_liveness.py` renders
   this gap as a paragraph in every report and carries it in `--json` (`coverage_gaps`), so the
   declaration travels with the verdict instead of living in a doc the reader may not have open.
   Widening *this* population is deliberately not the remedy (adding the process table is the
   defect #1178 removes, and the scheduled job sits behind launchd's `~/Documents` wall where a
   network read is not available every pass). Two further gaps travel in the same paragraph:
   the harness's own local durable state (`~/orchestrator/state/mergeclaim-<PR>.lock`,
   `fixbail-<PR>-<sha40>`, the tmux `lane-*` / `fix-<PR>` sessions) is unversioned (#1552) and
   not read; and a claim names an **owner box**, not a branch (a `sha12`→branch resolution is
   deliberately not derived).

   Corollary: `claim_lanes.py` and `lane_liveness.py` are **two read sets, one verdict
   function**. Neither may grow its own state vocabulary — `claim_lanes.py` is pinned by test to
   export no state name and to construct no `Verdict`, and its CLI *renders* `liveness.evaluate`.

---

## 6. What is superseded

A reader must not trust two contracts for one rule. Concretely:

- **The pre-#1254 rule "a frozen transcript ⇒ `wedged`" is retired.** `wedged` now requires
  positive per-case evidence of an **open turn** (§1). The retired rule mislabelled the fleet's
  normal resting state as a stall.
- **The pre-#5389 rule "silence alone expires the tool veto" is retired.** `tool_veto_expired`'s
  `tool_updates` branch required only `silence_age_ms > S`, while the watchdog's `tool-silence`
  clause now requires output silence **AND** positive no-progress evidence
  (`inFlightProgress === "no-progress"`, `extensions/builtin-tools/index.ts`). Two contracts for
  one rule — the defect this section exists to name — so the classifier was updated in the SAME
  change: `progressing` SUPPRESSES the expiry, `no-progress` expires it at S, and `unknown` falls
  through to the AGE backstop. A streamed-then-silent tool with no CPU channel reads
  `running-quiet` until that backstop, never `wedged` on silence alone.
- **The three `~/.pi/agent/state/` detectors are not the liveness authority** and never were a
  tracked one: `map-sessions.py` reads no process, and `stall-sweep.py` / `stale-stuck.py` derive
  their population from live processes, so none can emit `dead`. They also **disagree with each
  other** — `stale-stuck.py` vetoes `STALE-STUCK` behind a live tool child, while
  `stall-sweep.py`'s tool-child branch sits **after** two `STUCK` branches — the same evidence,
  opposite effect. That divergence is the "two contracts for one rule" defect; the fix is to route
  them through this verdict (unit 4), not to trust their output.
- **A bare existence check is not an identity rule.** `os.kill(pid, 0)` (the `kill -0` class)
  cannot distinguish a reused pid from a live holder and has no zombie rule. The #1178 amendment
  required promoting the existing `PID DEAD` predicate (`fleet-health.py`'s `_alive()`) through the
  shared library rather than adding a fourth opinion. **What shipped is the tracked, scheduled
  driver** (`lane_liveness.py`) using the **fenced** probe; `fleet-health.py` itself lives in an
  untracked state directory and was **not** rewired (unit 4 is blocked on its repo-home decision).
  It remains a second, weaker opinion on this host — treat its `PID DEAD` as a weaker form of
  `unknown`, not as this verdict.
- **`lane-watchdog.py` signalling by pid alone — retired (#1696).** The wedge reaper derived
  identity from its own `ps` table and never re-checked it between the measurement and the
  `os.kill`, so a pid recycled inside that window received a SIGTERM meant for a corpse. It now
  forks the rule above at signal time and withholds the signal on anything but `holder` — including
  a victim it cannot fence at all, because an unrunnable rule is `unknown` and `unknown` never
  authorises a kill.
- **"Grep the sessions directory for the branch" is not a liveness test (#1777).** Searching
  `~/.pi/agent/sessions/*/*.jsonl` for a branch name finds only lanes that have a transcript —
  and an orchestrator lane runs `pi -p --no-session`, so it has none. The emptiness is the
  blind spot, not the answer: on 2026-10-15 it read as CLEAN over a live `fix-<pr>` lane that was
  committing to the branch. The session store answers *what a session's process is doing*; it
  cannot answer *which lanes exist*. For the population question, read the ref-claim registry
  (§7) — and treat any of its six abstentions as "not known to be free", never as freedom.

---

## 7. The ref-claim registry (#1777)

**What it is.** `scripts/orchestrator-harness/claims.sh` pushes an atomic git ref per PR head —
`refs/claims/<pr>-<sha12>` — whose root commit's message is the payload:
`claim owner=<host>:<pid> lease_until=<unix-seconds> nonce=…`. A T3 Code thread lease uses the
non-PID owner `<host>:t3:<id>` (agent-infra#4995); it is never judged as a dead local PID, so its
TTL or its owner's fenced release/renew is the only expiry. The ref is the **compare-and-swap**:
creating it is one atomic push, so two boxes racing the same PR head cannot both win, and the
record survives the process that made it.

**⛔ The namespace carries THREE key shapes, and only one is HEAD-scoped.** Besides the HEAD key,
`claims.sh` mints `refs/claims/issue-<N>` (`claim_issue_key`, for issue dispatch via
`claim_issue_preflight` / `claim_acquire_issue`) and `refs/claims/pr-<N>` (`claim_pr_key`, the
**landing** key, #1952, minted by `claim_pr_ref`) into the *same* namespace. Neither names a head,
so the reader classifies every ref's shape explicitly (`parse_key` → `head` | `issue` | `foreign`):
an `issue-<N>` or `pr-<N>` row is still reported (presence is presence) but it is **never** matched
by `--sha`, never returned for `--pr`, and never disclosed as a PR's sibling — and the read's
`detail` names the excluded keys. They are NOT both `foreign`: `kind` is `issue` for
`issue-<N>` and `foreign` for `pr-<N>`; what they share is being not HEAD-scoped. So a live
LANDING claim reads `no-claim-visible` for the head it is landing: fail-closed (exit 3), and the
read-level `detail` names the excluded key — but a consumer reading only `--json`'s
`verdict.reason` sees the abstention and not the caveat, which is why the shape is enumerated
here. Without the matched split, `<pr>-<sha12>`
parsing reads `issue-1850` as `pr="issue", sha12="1850"`, so a short `--sha 1850` (or `18`)
prefix-matched it and the CLI exited **0** — "a claim IS VISIBLE for the queried head" — for a head
nobody holds. A key of no known shape is `foreign`, declared rather than guessed into an invented
`pr`/`sha12` pair.

**⛔ `ref-claim` is not "claim".** The fleet carries a second, unrelated sense: the
**comment-claim** — a GitHub issue comment a lane takes ownership with, read by the product
repo's pre-flight (`collision_preflight.py`'s JEV `claim-ownership-v1` surface). This section,
and `claim_lanes.py`, are about the **ref** sense only. Do not unify them.

**How to read it, ad hoc:**

```bash
# who holds PR 1525? (exit 0 = a claim IS visible for this head · 3 = nothing established,
# which includes "no claim visible" — never read 3 as freedom · 2 = usage)
python3 tools/fleet/claim_lanes.py --repo . --pr 1525
python3 tools/fleet/claim_lanes.py --repo . --pr 1525 --json

# a caller-stated staleness bound is REQUIRED for a snapshot — there is no invented default
python3 tools/fleet/claim_lanes.py --snapshot ~/orchestrator/state/claims-snapshot \
    --max-age-s 600 --pr 1525
```

**Automatic claims for ordinary interactive T3 threads (#4995).** A T3 Code thread started outside
the fleet dispatcher (no `--claim-key`) is represented by the host-side publisher
`tools/fleet/t3_claim_sync.py`: it reads `t3 thread list --json` with the target checkout as its
cwd (the CLI scopes its project to the current directory, which is not the checkout when the
controller runs) plus `t3 thread show <id> --json` when T3 0.1.16's list omits
`branch`/`archived`, extracts only
EXPLICIT structured keys — `linkedPullRequest`/`pullRequests` → `pr-<N>`, plus `<N>-<sha12>` when
structured metadata carries a 40-hex head sha or the repo's origin exposes GitHub's
`refs/pull/<N>/head`; structured issue fields when supplied (`issue`/`issueRef`/`linkedIssue`/
`linkedIssues`/`issues`) → `issue-<N>`; branch `fix/<N>*`/`feat/<N>*` → `issue-<N>`; branch `pr-<N>` →
`pr-<N>`; title `#<N>` → `issue-<N>` — and acquires/renews/releases each key as
`<host>:t3:<thread_id>` through `claims.sh`. If the agent already minted the key itself through
`claim.acquire` for the same `<host>:t3:<thread_id>`, the publisher adopts that live claim (its
commit and lease) into state instead of treating it as peer contention, so it is renewed and
fenced-released normally. It renews only when the lease enters its renewal window
(`max(60, min(ttl/2, 900))` seconds remaining), so the agent's own commit token stays usable
between renewals; once the publisher renews, the thread's settle/archive is the authoritative
fenced release. State is one local `0600` JSON file (`--state`, default
`$O/state/t3-claims.json`), so release fences the exact owner and claim commit; each record also
names its project and a shared state file does not release another project's claims. A stored
claim is released fenced immediately on `settled=true`, `archived=true`, a disappeared thread, or a
dropped key; a never-seen immediate same-owner claim on a settled/archived thread is also
adopted+released when its key is derivable from list/show metadata. T3 0.1.16's list omits archived
threads entirely, so they take the disappeared-from-list path; a thread deleted/archived before the
first tick — or a claim whose key cannot be derived from metadata — has no thread record left to act
on and relies on TTL expiry. An unreadable `t3 thread list` (or non-JSON/wrong-shape/duplicate/invalid thread id)
exits 2 BEFORE any claim write — it mints nothing and releases nothing; corrupt top-level OR nested
state records are rejected the same way. A per-thread `t3 thread show` failure mints/drops nothing
for that row: it still renews stored claims for a list-active row and releases stored claims for a
list-inactive row (unseen keys cannot be discovered from partial metadata). A failed
`refs/pull/<N>/head` lookup likewise preserves stored per-head claims for that PR rather than
releasing them. The host controller (`orch-loop.sh`) runs the publisher in the background each cycle when
both `t3` (resolved through `T3_BIN`, PATH, or `~/.local/bin/t3` fallbacks) and the helper (including
the farmed `scripts/fleet` and `$T3_CLAIM_SYNC`) are present; the state lock is non-blocking so a
concurrent tick skips with `sync-in-progress` instead of queueing behind a slow pass. The interactive
agent itself can narrow the pre-sync window by calling `claim.acquire` on `T3CODE_THREAD_ID`
immediately (AGENTS.md); a same-owner `claim.acquire` is idempotent.

*Stated host boundaries:* the window before a thread first names an issue/PR, or before the first
sync tick, is unclaimed by construction; the helper is repo-scoped per invocation (all claims are
anchored to the invocation's `--repo` checkout, never a disposable `worktreePath`) so a multi-repo
host runs one tick per repo; when the origin slug is parseable, structured PR/issue metadata naming a
different repository is ignored (a local-path origin has no slug to compare against); and a per-head
PR key cannot be derived when T3 exposes only a PR number without a head sha AND the origin's
`refs/pull/<N>/head` is unreadable (the coarse `pr-<N>` key is still minted, and branch `fix/<N>*`
still mints `issue-<N>`). A crashed/offline host
stops renewing, and the bounded TTL lets normal `claims.sh` reclaim on another box.
`claim_orphan_reason` never treats `<host>:t3:<id>` as a dead local PID while the lease is live.

**The two drivers, one contract.** The normalized record is exactly the three fields the body of
`claim_snapshot` writes — `<ref>\t<owner>\t<lease_until>` — and it is preceded by a **header line**
(`#2534`):

```
#claim-snapshot\t<read_at>\t<ok|failed>\t<refs>
<ref>\t<owner>\t<lease_until>
…
```

The header is what makes "the registry answered and holds nothing" distinguishable from "the registry
was never read": `<read_at>` is the read instant, `ok|failed` is the **fetch**'s own answer, and
`<refs>` is how many claims that read returned. Both FILE readers (`claims.sh`'s
`claim_snapshot_verdict` and this driver's `read_snapshot`) honour it with the same polarity:

- `<read_at>` — **not the file's mtime** — is the snapshot's age, so a fresh header on a copied file is
  believed while an old header on a just-written file is refused.
- `failed` — refused at **any** age: its rows are the *last good* read, so a claim published or released
  since then is invisible.
- a `read_at` **ahead** of the reader's clock is refused, never clamped to fresh — the age test is
  one-sided, so trusting a future stamp believes it for ever.
- a malformed header (wrong field count, non-numeric instant, not on line 1) is `claims-unreadable`, not
  an old writer. The **mtime** fallback belongs only to a first line that is not a header at all, which
  is what a writer predating the header produces.

- **PULL** — `git ls-remote <remote> "<ns>/*"` is the authority on **presence**. A non-zero rc is
  `claims-unreadable` and is **never** "no claims"; rc 0 with zero refs is a *readable* empty
  read (`no-claim-visible`). Claim commits are fetched into an **isolated temp bare repo** and
  read with `cat-file`, so a hostile registry can neither write nor delete a local ref. A
  per-claim metadata failure keeps `present=True` with `owner="?"` — presence alone refutes
  freedom.
- **FILE** — `--snapshot PATH` with a caller-stated `--max-age-s`. Missing, unreadable, stale, a
  `failed`-fetch header, or shape-drifted is `claims-unreadable`; a header stating `…\tok\t0` is a
  *readable* empty read. `L27`/`L28` pin both readers to the shape the writer actually produces —
  `L28` by running the shipped `claim_snapshot` and reading its output back, so the two drivers
  cannot diverge again (a hand-written fixture can drift; the writer's bytes cannot).

The read is bound to the target: `--repo PATH` (its `origin`) or `--remote-url URL`, never the
current directory (the controller runs from launchd with cwd `$HOME`, which is how `claim_snapshot`
once came back empty while the origin held three live claims). That target is then made **absolute**:
a *relative* `origin` (an ordinary sibling clone, `../origin.git`) would otherwise be resolved against
the caller's cwd by `ls-remote` but against the temp bare repo by `fetch` — one argument, two reads —
so a relative ref is resolved once against the repo it came from, and refused outright when there is
no repo to resolve it against. `GIT_TERMINAL_PROMPT=0` and a timeout on every `git` call, with
`--max-age-s` and `--timeout` validated **finite and positive at the door** (argparse accepts `nan`,
and every comparison against a non-finite bound is False — an unvalidated `nan` certified a stale
snapshot as fresh). A remote URL is echoed **redacted** (`user:token@` stripped) because `source`
rides into both renderings and from there into an issue body. **Local refs are never read** — a stale
`refs/claims/*` in the caller's own repo cannot become a verdict.

**The head key is matched, not assumed.** Given `--sha`, the reader finds the matching head across
the whole registry and binds the PR from **what matched** — never from the order `git ls-remote`
emitted, which is lexicographic and therefore attacker-influencable (a box that pushed
`refs/claims/0-…` would otherwise make every `--sha`-only read look in the wrong PR, report the
live holder as absent, and name the wrong PR's heads as the disclosure). The sha is compared
case-insensitively, since the key is hex. Two consequences are load-bearing and tested:

- A sha **shorter than 12 characters is a PREFIX UNION**, not a fallback: a decoy whose whole
  `sha12` happens to equal the short query would otherwise consume it and hide the real head.
- When several PRs carry the same head sha, **every match is returned and the ambiguity is
  declared** (`detail` names the PRs); no match is dropped (that would be a false absence) and no
  sibling list is invented, because "this PR's other heads" is undefined across PRs. Naming the PR
  resolves it.
- Only `head`-shaped keys take part in either rule. An `issue-<N>` key shares the namespace but is
  not HEAD-scoped, so a short `--sha` can no longer bind one (see the two-key-shapes note above);
  the excluded keys are named in `detail` so a head-scoped absence is never silently narrowed to a
  head-only registry.

**Exit codes are fail-closed:** `0` = a claim **IS VISIBLE** for the queried head (the positive
answer to "is anyone on this?" — the opposite of freedom) · `3` = **nothing was established** —
unreadable, **or no claim visible for this head** — and must never be read as freedom · `2` =
usage/env. A flat "0 = the read worked" would make the incident's exact input (`no-claim-visible`)
a machine-visible success.

**The polarity is `claims.sh`'s own, and that is not an accident.** `lease_state ∈ {live, expired,
unknown}` where **absent / `0` / non-digit / more than 18 digits ⇒ `unknown`, and `unknown` is NOT
expired**. `claim_acquire`, `claim_prune` and `claim_live` all treat that class as NOT EXPIRED
(`claim_acquire`/`claim_live` never steal it; since agent-infra#3203 `claim_prune` reaps it only once
its own commit passes `CLAIM_UNREADABLE_LEASE_MAX_AGE`, and every reader REPORTS it as an abstention
rather than as live); a tighter
reading here would re-create the two-readers-disagree defect those call sites document (a
controller re-spawning a fixer that `claim_acquire` refuses, and un-parking the PR every cycle so
the attempt cap never trips). The 18-digit bound is the precise magnitude guard: `lease_until` is
an epoch second (10 digits today), and 2<sup>63</sup>-1 is 19 digits, so 18 is the largest value
that cannot overflow the shell comparison. **Leases are read, never renewed** — adopting renewal
would turn the lease into a process signal and contradict the recorded decision #1709 rec 3
(`claims.sh`: *"LEASE = DATA, NOT LIVENESS"*); that is a reopen, not a change to make here.

**Why a claim is never probed.** A claim records no process **start**, so `probe <pid> ""` returns
rc 2 `unusable-start-seconds` and `probe-argv` returns `holder` for *any* live pid (presence
only, no identity). A presence-only probe mode would be a **second identity rule** — the defect
#1178 exists to remove (§3). So a claim never sets `Verdict.holder_pid`; the owner identity,
lease and scope ride in the **detail** string instead, which answers "who holds this?" without any
consumer reading it as a verified incarnation. `holder-on-foreign-box` is the same rule from the
other side: a foreign pid is not probeable here, and probing one is actively wrong.

---

## 8. Where it runs, and how to run it

**Scheduled.** `templates/launchd/com.eldato.lane-liveness.plist` installs the job
`com.eldato.lane-liveness` (`StartInterval` **1800 s**). It runs with no orchestrator alive —
which is the point: a pull tool is silent in exactly the scenario the owner requirement names
("a way to check which lanes are stuck, independent of the orchestrator being dead"). Farmed
copies live under `~/.pi/agent/scripts/fleet/` and `~/.pi/agent/scripts/lib/`, outside launchd's
`~/Documents` wall; the plist pins `PI_PID_IDENTITY_LIB` explicitly so the resolution is
auditable.

**Exit discipline** (mirrors `scripts/fleet-cost-weekly.sh`): `0` clean · `1` escalation (a dead
lane; a deduped issue unless `--dry-run`) · `2` env/usage error, nothing decided, no issue filed.
The report is appended to a capped durable log (`~/.pi/agent/state/lane-liveness.log`).

**Ad hoc:**

```bash
# one session, one verdict (exit 0 for a named state, 3 for a named abstention)
python3 tools/fleet/liveness.py --sid <session-id>
python3 tools/fleet/liveness.py --sid <session-id> --json

# one TASK CHILD's own action, from its heartbeat — TWO samples minimum (§15)
python3 tools/fleet/liveness.py --tool-age-ms 6961576 --tool-age-ms 18052
python3 tools/fleet/liveness.py --heartbeat ~/.pi/agent/task-runs/<run_id>.log

# the whole fleet; no GitHub side effects (it still appends to the durable log)
python3 tools/fleet/lane_liveness.py --dry-run
```

**After any change to the rule, re-run the pinned suites** (the mutation suite proves each test
fails without its fix):

```bash
python3 tools/fleet/liveness.test.py               # 64 tests
python3 tools/fleet/liveness.test.py --mutations   # every mutation must go RED (137)
python3 tools/fleet/lane_liveness.test.py          # the scheduled report + its RED control (10)
python3 tools/fleet/claim_lanes.test.py            # 28 reader tests
python3 tools/fleet/claim_lanes.test.py --mutations  # 33 mutations, each must go RED
bash scripts/pi-reap-idle.test.sh                  # the reaper's regression gate
python3 scripts/orphan-reap.test.py --mutations    # the `pi` pool's gates + the fence-default pin
```

⛔ **QUOTE THE `--mutations` SUMMARY WITH ITS HOST: the line now carries one**
(`MUTATIONS=132 CAUGHT=132 MISSED=0 (linux/python3.12.3)`). A mutation count is a measurement of
**a box**, never a property of the source: measured 2026-11-17 at the same commit, Linux read
`132/132/0` under both `python3.12.3` and `python3.9.25`, while a macOS host read `131/1`. The one
declared **host-coupled** mutant is the `/proc`→`ps` fallback: `t54()` proves the fallback by
asserting that pid 1 gets **no** number, which only a host whose `ps` answers in the parsed
Linux shape can distinguish — so its miss on macOS is a fact about macOS, and it now prints that
requirement instead of implicating the code (T62 pins both halves). Two readings of the same bytes
were argued as a contradiction about the code once already; the host in the line is what stops it.

⛔ **EVERY MUTANT RUN IS BOUNDED — stdin is `/dev/null` and the wait has a timeout, because a
mutant can reach a READ** (#4110 round 5). `T61(5)` deliberately calls `gather_heartbeat("-")` on
the real stdin (that is how the row proves the refusal happens *before* the read), so its paired
mutant — the source-age gate deleted — reaches `sys.stdin.read()`. A child spawned without `stdin=`
inherits the CALLER's stdin, so on a tty (or any live pipe) that read never returns: the mutant is
neither RED nor MISSED, `--mutations` never finishes, and the command above cannot produce its own
evidence locally. CI passed only because the runner hands the step a non-tty stdin, which reads EOF.
`_run_mutant()` now passes `stdin=subprocess.DEVNULL` and `timeout=MUTATION_TIMEOUT_S` (60 s), and a
run cut off by that bound prints `⚠️ TIMED OUT` and counts as **not** caught — a hang is not a
catch. `T63` pins both halves by BEHAVIOUR (a blocking fd 0, and a child that never exits), and
three `harness` mutants revert each half, so the guarantee is mutation-proven like the rest.

The last suite is also the only place the fence default is pinned against
`scripts/lib/pid-identity.sh` (`fence_matches_canon`), so a change to the identity rule that skips
it leaves that divergence unpinned.

---

## 9. Claim provenance

This doc's value is being **true**. Claims are labelled by how they were established:

- **Code-verified** — file/symbol references above (`tools/fleet/liveness.py`,
  `tools/fleet/lane_liveness.py`, `tools/fleet/claim_lanes.py`,
  `scripts/orchestrator-harness/claims.sh`, `scripts/lib/pid-identity.sh`,
  `scripts/pi-reap-idle.sh`, `extensions/task-heartbeat.ts`). Line numbers were current at
  `origin/main` `7b8335e`; cite symbols on drift.
- **Measured, and where** — the stop-reason table and the compaction-tail statistic (426 live
  session files, recorded in `liveness.py` by the #1254 unit); the store field count (**0 of 1409**
  records carry any heartbeat/tool field, this host, 2026-09-20); closed-pane count (8 of 34);
  every session file having a message entry within 256 KiB.
  **#1777, this host, 2026-10-15:** `refs/claims/*` held **2** refs in `agent-infra` (both
  `owner=cmux:<pid>`, i.e. a **foreign** host, both leases expired) and **1** in `tortoise`
  (`owner=<this-host>:<pid>`, lease live — the live analogue the incident read as free); the
  incident's own ref `8697-f5282009634e` was already **gone** (released/pruned), which is why the
  incident's read came back empty rather than wrong. The scheduled report listed **`lanes=22`**
  with the live `fix-<pr>` lane absent. Reproduce the read with
  `python3 tools/fleet/claim_lanes.py --repo <repo> --pr <n>`.
- **pi behaviour (third-party)** — the meaning of `stopReason` (`length` **fails** the truncated
  calls and continues the turn; `error` / `aborted` discard them), where pi writes a compaction entry, the session JSONL layout,
  and the `--session <id>` resume form. These are established by the measurements named above and
  by the classifier's own parsing tests, **not** by a documented pi contract. If pi changes them,
  the measurement is what must be re-run.

**Not claimed here:** anything about how the reaper decides to kill (see
`docs/ops/pi-idle-repl-reaper-policy.md`), the merge rail's wait bound (#1167, a different
target), or the compaction clamp (#1213 / #1214 / #1215).

---

## 10. Successor dispatch must carry a liveness proof (#1317)

Everything above answers *"is this lane alive?"* for a lane you already know about. This section
answers the dispatch-time question that the 2026-09-21 incident turned on: **may a successor lane be
sent to this worktree?**

**The rule.** A dispatch that says *"the predecessor is gone / is out of context"* is a **state
assertion**, and it must carry the reading that shows it. Before a successor is written, run:

```bash
python3 tools/fleet/successor_preflight.py --worktree <the successor's worktree> \
    --emit "$O/logs/prompt-<N>.txt"      # appends the proof to the dispatch file
```

and put the proof block in the dispatch file. Its exit code is the dispatch decision:

| exit | verdict | action |
|---|---|---|
| 0 | `PREDECESSOR-GONE` | dispatch the successor — the unit is free |
| 3 | `PREDECESSOR-LIVE` | do **not** dispatch a successor; **nudge the live lane, or wait** |
| 4 | `UNKNOWN` | could not verify — fail closed, do not dispatch |
| 2 | usage / environment error | **nothing was decided** — a bad argument, an `--emit` that could not be written, or a `--worktree` that is not a readable directory. A target that does not exist is **never** reported `GONE`: *"there is no directory here"* and *"I proved no predecessor holds it"* are different facts, and a dispatcher switching on the exit code must be able to tell them apart |

**Why the proof goes in the dispatch file.** The incident's defect was not a wrong reading — there
was **no reading**. A brief that carries `verdict: PREDECESSOR-LIVE` and its `read-at` timestamp lets
a later reader (and the successor itself) tell *"the predecessor is gone"* from *"the predecessor was
assumed gone"*. `--emit` **appends**, so the proof sits beside the brief it justifies and re-running
never rewrites history.

### 10.1 The three reads, and which two decide

The issue proposed two inexpensive reads plus a cmux reading. They are not equally strong, and the
tool encodes the difference rather than treating them alike:

| # | read | weight |
|---|---|---|
| 1 | a live `pi` whose **cwd is the target worktree** (`pgrep -x pi` + `lsof -a -d cwd -Fn`, `/proc/<pid>/cwd` on Linux) | **authoritative** — a `pi` rooted in the worktree is its owner, whether it is mid-tool or at a prompt (*idle is not available*) |
| 2 | every **lane record** whose `cwd` is the worktree, verdicted by the ONE predicate (§1–§4: `liveness.gather` + `liveness.evaluate`) | **authoritative** — catches a predecessor whose transcript stopped growing (a record outlives its process) |
| 3 | the cmux workspace's `latest_submitted_at` / `updated_at` | **corroborating only** — see below |

⛔ **Read 3 is `INBOUND` activity, not liveness.** `scripts/lane-status.py` states this in
`_inbound_message`: `latest_submitted_at` is what someone *sent* the lane, and it *"is not evidence
of liveness and must never be read as such"*. The preflight therefore uses it in the **safe**
direction only — recent activity is a *sufficiency* signal for "do not dispatch a successor" (the
issue's intent), never a reason to call a predecessor alive against reads 1 and 2. Its
**unavailability never decides the verdict alone**: on a box where the `cmux` CLI is unreachable
(launchd: *"Access denied — only processes started inside cmux can connect"*) a gate that required
it could never open, which is the no-op-gate class this fleet has already paid for. An unreadable
cmux is stated in the proof (`cmux: unread (corroborating only …)`); it does not force `UNKNOWN`.

**No second liveness rule.** The preflight imports `lane_liveness` and calls
`lane_liveness.verdict_for` — the same predicate the scheduled report and the kill-path reaper
consume. A local re-implementation of "is the lane alive" is the exact defect #1178 exists to
remove. The preflight adds only the **worktree-scoped question** (which lanes/processes are rooted
*here*) and the decision ladder.

⛔ **A read is complete, or it is not a reading.** `readable` does not mean "the command returned" —
it means **every pid we asked about was answered**. The two ways a read can fail to cover the list
are different facts, and only one of them is evidence:

- a pid the reader could not stat/read — `lsof` exits `1` and **omits** it (another uid's process);
  `EACCES`/`EPERM` on `/proc/<pid>/cwd` under `hidepid`; `EINVAL` on a non-symlink — is a
  **refused** read → `UNKNOWN`;
- a pid that is provably **gone** (`ENOENT`: it exited between `pgrep` and the read) **is** an
  answer — it holds no worktree — which is why the `/proc` fallback can *complete* a partial `lsof`
  read rather than abstaining. That reading holds **only against a root that is a procfs**
  (`<root>/self` exists): against a path that is merely some directory, `ENOENT` says nothing about
  the process table, so the read is refused instead.

**Absence of an answer is never evidence of absence.** Scoring a partial read as a complete one is
how a live predecessor owned by another uid reads as *"no agent in this worktree"* and the tool
emits the very `PREDECESSOR-GONE` the incident is about.

⛔ **AND THAT INCLUDES THE LANE ARTIFACT.** For a multi-turn cell lane (one `pi -p` per turn), an
artifact holding only *no* work-files is not a death and a 0-byte artifact is not a verdict — the
reader rules live in `docs/ops/lane-launch-record.md` (#4272): an **absent or 0-byte** artifact
carrying neither `LANE-LAUNCH` nor `LANE-LOOP-ENTER` means **never started** (a NON-EMPTY artifact
with no header was rewritten and is ambiguous, not "never started"), `lane-state between-turns` means
**between turns** (no pid probe), and `LANE-EXIT rc=<n>` is the terminal record. A between-turns
`alive=0` is the reporter's classic false death.

**The proof names its readers.** The block carries `readers: pgrep=… lsof=… cmux=… proc-root=…
store=…`, because an inherited `SUCCESSOR_LSOF_BIN` or a non-default `--store` changes what was read
— and a proof that reads as though the default tool had answered is exactly the *"was assumed gone"*
shape this section exists to eliminate.

**The target is never rewritten.** ` (deleted)` is the *kernel's* spelling of a cwd, so it is
unwrapped where the kernel emits it (the cwd comparison, `live_pids_in_worktree`), never inside the
path normaliser: a `--worktree` that itself ends in ` (deleted)` must stay byte-identical to what the
caller asked about, or the tool decides about a directory nobody named. (Same class as the read-side
bug: one path silently acquiring another's identity.)

### 10.2 The decision ladder — order is the safety property

Each step is a return; nothing later can override an earlier verdict:

```
0. a live pi rooted in the worktree                          -> PREDECESSOR-LIVE
1. the lane store is unreadable                              -> UNKNOWN
2. any lane record on the worktree that is not `dead`        -> PREDECESSOR-LIVE
3. recent cmux activity on the worktree                      -> PREDECESSOR-LIVE
4. the process read could not be COMPLETED                    -> UNKNOWN
5. both authoritative reads ran and found no live witness    -> PREDECESSOR-GONE
```

**LIVE beats GONE at every step, and `UNKNOWN` is not a weaker `GONE`** — a reading we could not take
is never a predecessor we proved absent. This is the same direction the kill path already runs on
(*"no proof ⇒ not idle ⇒ never kill"*, `pi-idle-repl-reaper-policy.md`), applied to dispatch. The
failure directions are deliberately asymmetric:

- a false `PREDECESSOR-GONE` puts a **second lane on a live unit** — the #1317 incident;
- a false `PREDECESSOR-LIVE` **delays** a dispatch, and the proof block says why — friction a human
  can read past.

⛔ **No open-workspace filter.** The scheduled report drops closed cmux panes from its population so
a retired workspace is not reported on. The preflight does **not** use that filter to shrink the set
of lanes it will refuse for: a lane record for this worktree that is not provably `dead` blocks the
dispatch whether or not cmux still lists the pane. Over-blocking is friction; under-blocking is the
incident.

### 10.3 What is NOT wired, stated plainly

There is no automated successor-dispatch hook point today: a successor is dispatched by an
orchestrator session writing a brief, not by a script. `successor_preflight.py` therefore ships
**standalone + documented**, exactly like `scripts/check-handoff-size.sh`
(`session-lifecycle-contract.md` §2) — the check is the enforcement, the rule is this section.

The neighbourhood was checked before leaving it unwired: `dispatch-merge.sh` starts a lane and a
chain for an issue but its `tmux new-session -s lane-<N>` already refuses a duplicate session name;
`scripts/orch-send.sh` dispatches to a **live** lane (its guards are about the *target*), not to a
successor; and `scripts/queue-dispatch.py` fed idle lanes — **retired 2026-10-17** (agent-infra#1874):
the beat's only dispatch entry point is now `scripts/pr-doctor.py`, and the retired source is kept at
`scripts/orchestrator-harness/retired/queue-dispatch.py`, wired to nothing. None of them is the
successor path.
The ported `scripts/orchestrator-harness/` is held by concurrent lanes and pinned to a tortoise sync
point (`port-provenance.txt`), so wiring a new hard gate into it is a separate change with its own
review.

⚠️ **The existing PR-rail idempotence check would NOT have caught the incident.** `scripts/pr-loop.py`
skips a PR whose lane id still appears in `cmux list-workspaces` output — but in the incident the
predecessor's workspace `D77AC55C` **did** exist (it had a submitted message at 22:01:58Z). Workspace
*presence* is not worktree *occupancy*; the worktree-scoped process read is the missing piece.

The lane store path defaults to the fleet's canonical `~/.cmuxterm/pi-hook-sessions.json` (#1178) and
is overridable with `--store` (as are the sessions, task-session and cmux-state roots); a dispatcher
on a non-standard home names them explicitly, and an unreadable store is `UNKNOWN` — never `GONE`.

Run the pinned suites after any change to the preflight (the red control proves each leg fails
without its fix):

```bash
python3 tools/fleet/successor_preflight.test.py               # 22 legs
python3 tools/fleet/successor_preflight.test.py --red-control # 15 mutations, each must go RED
python3 tools/fleet/liveness.test.py                          # the predicate it consumes
```

The procfs is a **hermetic fixture** in the suite (`--proc-root`), so the `/proc` fallback is
exercised by a leg rather than assumed — including the two shapes that must abstain (a refused
`cwd`) and the one that is a real answer (a pid that is gone).

### 10.4 The dispatch-yield preflight — is there anything to LAND? (#2747)

§10 asks *"is the predecessor still ALIVE"*. The complementary question is about the WORKTREE:
*"does a dispatch there have anything to land?"* Measured 2026-10-18: 14 live `pi` lanes, **12 with
+0 commits**, and every one of those 12 sat on a HEAD `origin/main` already contained. The lane ran
to completion, stood down, and the fleet read as "busy but unproductive" — so the expensive thing is
the DISPATCH, not the lane.

`tools/fleet/dispatch_preflight.py <worktree>` answers it locally (no network, no ref moved):

| exit | verdict | meaning |
|---|---|---|
| `0` | `HAS-WORK` | dispatch may proceed |
| `3` | `NO-WORK` | refuse — landing HEAD would not change the base |
| `4` | `UNREADABLE` | refuse — the git state could not be read, **or the invocation was malformed** |

The predicate is a **three-way merge**, not a tree comparison: `would_change_base` is
`merge-tree --write-tree <base> <head>` compared against `tree(base)` (git **≥ 2.38**; an older git
is `UNREADABLE` with the version named, never a guess). A tree comparison answers this wrongly in
the most common lifecycle shape of all — branch squash-merged, base then advanced: `tree(HEAD) !=
tree(base)` while every byte HEAD carries is already in the base.

And the merge is **not trusted on its own**: a repo-declared merge driver
(`.gitattributes: *.lock merge=ours`) makes the merge keep the BASE side, so it reports "nothing
changes" for a branch that really does carry unlanded work. Whenever the merge says nothing changes,
the tool also asks the path-level question — for every path HEAD changed, is the base's content
identical? — and a disagreement is `UNREADABLE` ("already landed" cannot be certified), never
`NO-WORK`. **Dirty worktrees are `HAS-WORK` unconditionally** (uncommitted/untracked content is work
to land, and a false refusal destroys it — the dirty read short-circuits before anything that needs
the base), and the target must be **its own work-tree root** — `git -C` walks upward, so a stale
`.worktrees/x/` would otherwise be answered from the main checkout.

**Boundary, stated:** squash-merged and then the base **rewrote the same path**. HEAD's bytes are not
the base's bytes, so every read available here says "this path differs" and the verdict is
`HAS-WORK` — conservative (a wasted lane at worst). The `NO-WORK` rule is about an advance on
**other** paths.

⛔ **What is NOT wired, stated plainly (#1890).** Nothing calls this today: not `lane.sh`,
`fix-one.sh`, `spawn-gate.sh`, `nonblocking-dispatch.sh`, `pr-doctor.py` or `merge-one.sh`. Merging
the tool does **not** by itself stop a lane being spawned into a `NO-WORK` worktree — it is
**operator-run** until the call site lands, and issue #2747 stays open for it (the call site belongs
beside the gates in §10, honouring exit `3` as *refuse and yield* and exit `4` as *refuse, different
reason* — a gate that changes fleet-wide dispatch behaviour gets its own change and its own review).

Run the pinned suite after any change (the red control proves each leg fails without its fix):

```bash
python3 tools/fleet/dispatch_preflight.test.py               # 31 legs
python3 tools/fleet/dispatch_preflight.test.py --red-control # 16 mutations, each must go RED
```

The suite is hermetic by pinning **this process's** git environment (`GIT_CONFIG_GLOBAL`/`SYSTEM`
neutralised, and `GIT_DIR`/`GIT_WORK_TREE`/`GIT_INDEX_FILE`/`GIT_OBJECT_DIRECTORY` **cleared** — a
leaked one redirects every fixture git call into the caller's repo; measured: an exported `GIT_DIR`
not only errored 26 setUps, it WROTE into the ambient checkout). Every verdict is computed
in-process, so pinning only the fixtures leaves the result depending on the box (a global
`core.excludesFile` matching `*.md` reddened the untracked-file leg). `--red-control` runs the
unmutated suite FIRST and refuses if it is red: otherwise a broken suite reports every mutation as
"caught by its paired leg" and certifies itself.

---

## 11. `idle` must pass through Step 2, and a stale binding is never verified (#1867)

§10's rule — *liveness must be proven from an artifact, not from a record* — has a second surface: the
**lane classifier** (`scripts/lane-status.py` → `scripts/lane-actions.py`), whose verdicts and
`NEEDS-ACTION.md` lists the beat, `queue-dispatch.py` and a human act on. Measured 2026-10-16 20:47Z: a
lane whose `ps -o time` advanced **+4.93s over 25s** (pane showing an active spinner, transcript mtime
current) was published as `DONE_READY` (the words-layer label, over the mechanical
`DONE-IDLE — no session write for 13h34m`), and the beat prescribed *"hand each the next unheld
item"* — into a lane at 85% context, mid-turn. Two independent causes, both of them **a record
standing in for a proof**:

**Scope, stated so this section is not read as closing more than it does.** It covers the
`lane-status.py` verdict, the `lane-actions.py` lists, and one in-repo consumer of the verdict that
the first draft of this section left out: `scripts/turn-classify.py` reads `lane-status.py --json`
and its busy guard was a BLACKLIST, so the new label arrived there as *not busy* — a lane proven to be
consuming CPU was still messageable, falsifying the "never dispatched" property the label is minted
for. That guard is now the explicit pair `BUSY_VERDICTS` / `PROCEEDS_VERDICTS` (re-review,
2026-10-20), asserted to partition `lane-status.PUBLISHED_VERDICTS`, so a verdict this section has
not thought of cannot arrive as "not busy" either. It does **not** cover the beat's `CAPACITY`
clause, which `orchestrator-heartbeat.sh` takes from `lane-triage.py` (a `$HOME/.pi/agent/state/` tool,
not a repo file), nor `queue-dispatch.py`'s own `DONE-IDLE` gate, nor `pr-doctor`: all read
`lane-status.py --json` **directly** and none was changed here, so a false-capacity line from those
paths is not closed by this section.

| # | cause | rule now enforced |
|---|---|---|
| **a** | `lane_cpu_busy()` answers only with **exactly one lane ↔ exactly one pid**. A `task` **child is a second pi in the lane's own cwd**, so every lane waiting on a child got `None` from Step 2 — and `None` is *unread*, not *parked*. Step 2 was then skipped, and the verdict was taken from the transcript mtime alone. | `lane_cpu_progress()` answers the weaker question — *did a pi in this lane's own directory consume CPU?* — and returns **only `True` or `None`, never `False`** ("no pid I could see moved" is not "parked"). In a one-lane directory the work counted is this lane's or its child's. It yields `UNATTRIBUTED-WORKING`: **reported, never dispatched, never unblocked**. Deliberately not `WORKING`, which would short-circuit a real `WEDGED`/`CHILD-STUCK` on a child spinning under a stalled parent. It vetoes **only the idle family**: it is asked *below* the child branches (a `cpu_any` read cannot say WHICH pi burned the CPU, so it may not overrule a diagnosis of the child) and *above* every idle proxy. |
| **b** | the pane's resume record was **stale**. `resolve_session_ex()` treated a pane-provided id as authoritative even when the bound file had been quiet for 13h while *another* session file in the same directory was written in the same minute — a hand relaunch (`pi --session <id>`) leaves cmux carrying the old id. | a quiet bound file **plus a fresh sibling writer in the same directory that names no other registered lane** is an *unconfirmed* binding: `verified=False`, which makes the consumer abstain (`UNVERIFIED-SESSION`) — never `idle`, never `dead`. **"NAMES" MEANS THE WHOLE NAME** (re-review, 2026-10-20): a writer whose first user message names a co-located lane is that lane working, not evidence about this one, and the exclusion requires **every** token of the label (`need="all"`); a match landing only on ordinary words — or a label built only from them — is not a name at all (`GENERIC_LABEL_TOKENS`). The half-token rule was inert for the writer shape this rule exists for: a `task` child shares the lane's cwd, so its transcript *is* the fresh sibling, and its prompt is prose containing "test", "compile", "cloud" — measured lane names `Test substrate`, `2c Pack compile`, `cmux cloud` were all "named" by one ordinary word, which left the 13h binding `verified` and `DONE-IDLE` dispatchable. |

**How narrow that exclusion is, stated because an earlier draft of this row over-claimed it.** It
fires only for a writer whose transcript carries *every distinctive token* of *some roster label*. It
therefore does **not** rescue the measured nine-lanes-one-cwd case in general: a co-located lane
relaunched by hand writes whatever the operator typed, so a writer that names nobody (this section's
own premise for the stale-binding case), one that names only its label's ordinary words, or one whose
label is built only from ordinary words (`2c Pack compile`, `1 Capture`) is an UNEXPLAINED writer —
and every quiet lane sharing that directory then reads `UNVERIFIED-SESSION` for as long as the
writer's file stays fresh. The consequence is concrete: `lane-actions.py` returns
`UNVERIFIED-SESSION` with `action="report"` at Step 0, *before* the `DEAD` test (`:496`) and before
the child branches, so for those lanes `DEAD` / `WEDGED` / `CHILD-STUCK` are withdrawn and the lane
is never offered. That is the fail-closed direction this rule already chooses (report-only: no
dispatch and no relaunch), and it is recorded as a residual below rather than left implicit.

**Ordering — the two halves rank differently, and that is the rule.** Only the **strict** `cpu` read
(exactly one lane ↔ exactly one pid) is asked *before* the Step-0 identity abstentions: it names the
lane's own pi, so it is evidence about the **lane**, not about which session file the pane was
launched with, and it settles the question the binding was going to answer. The **weaker** `cpu_any`
read ranks *below* identity, existence and child evidence — it cannot say WHICH pi advanced, so
ranking it higher would short-circuit a real `CHILD-STUCK`/`WAITING-CHILD` (a lost unblock, and one
this change reproduced before the ordering was fixed) — and it vetoes only the **idle family**.
Consequence, stated so it is not mistaken for a gap: on the measured lane (stale binding **and**
unattributed progress) `lane-actions` publishes `UNVERIFIED-SESSION`, not `UNATTRIBUTED-WORKING`;
both are report-only, and neither dispatches nor unblocks. Every one of these rankings can only move
a lane *out* of an action list.

**Polarity.** Both answers fail toward `UNKNOWN`/report-only. Positive progress can only *suppress* an
offer of work; it never invents one, and it never prescribes a relaunch. `UNATTRIBUTED-WORKING` is
printed by `lane-status.py` (the human table's VERDICT column is sized for its 20 characters),
carried in `--json`, listed in `lane-actions`' **report** section, treated as **busy** by
`scripts/turn-classify.py` (no classifier call, no CONTINUE), and — since it *is* proven CPU
progress — counted as **active** by `orchestrator-heartbeat.sh`, which deliberately neither alerts on
it (it prescribes nothing) nor, before this change, counted it at all.

The suites that pin it: `python3 -m pytest scripts/test_lane_status.py scripts/test_lane_actions.py
scripts/test_turn_classify_state.py` (all three are in the `python-ci` `test-command` in
`.github/workflows/ci-main.yml`; no new test file is added, so there is no surface to register).
Measured non-vacuity, on both baselines: **23 of the 27 added pytest legs fail on `origin/main`**
(pre-feature) and **10 fail on this change's earlier reviewed head `a5a66d8ee`**. The re-review's
five, all of them matching the fail-open direction the strictness closes: a child's prompt containing
one ordinary token of another lane's label; a match landing only on ordinary words; a label built
only from ordinary words; the same looseness in `_content_session` (the lane bound to its CHILD's
transcript); and the sibling transcript re-parsed once per excluded label instead of once per file.
Two earlier five-leg groups are also in that set: the veto's reach over `CHILD-STUCK`, a writer that
names nobody, the v3 session-envelope parse, the table's verdict width, and the CPU veto's rank.
This round added six: two that pin the **narrowness** of the exclusion as behaviour (a co-located lane
whose label is built only from ordinary words still does not explain a writer, and such a label has no
`_content_session` recovery), and four that close the consumer gap — a lane published
`UNATTRIBUTED-WORKING` must never reach `turn-classify.py`'s classifier, its control proves that gate
is otherwise live by letting `WEDGED` through, every `BUSY_VERDICTS` member must be wired to it, and
the busy/proceeds pair must partition `lane-status.PUBLISHED_VERDICTS` so the next new verdict cannot
arrive as "not busy".

Four legs pass on every baseline **by design**, each paired with a leg that fails on `origin/main`:
the controls `test_a_stale_binding_with_no_live_writer_stays_verified`,
`test_a_fresh_writer_that_names_another_lane_does_not_unverify_this_binding` and
`test_the_classifier_gate_still_lets_a_stopped_lane_through` (the `control:` assertions inside the
new legs — a writer that really names the lane still explains itself — are of the same kind), plus
`test_the_cpu_veto_is_consulted_at_the_decision_not_only_in_a_comment`, which replaces a
source-substring assertion with a behavioural one over behaviour no round changed.

**Residual, stated rather than implied:** the exclusion list is the whole roster, not the roster's
lanes on this cwd, because `registry()` carries no cwd (label, workspace uuid, issue label) and the
sessions dir name is a mangling, not a reversible path. A distant lane's FULL distinctive name still
explains a writer here; that can only suppress an abstention, never invent one, and it is bounded by
the whole-name requirement above.

**Residual 2 — the exclusion is narrower than "a shared dir is handled", and the narrowing costs a
diagnosis.** A writer is excluded only when its transcript carries every distinctive token of a
roster label, so a shared sessions dir can still go `UNVERIFIED-SESSION` for every quiet lane in it
(see *How narrow that exclusion is* above), and the same requirement is what `_content_session`
uses — so a label built only from ordinary words (`2c Pack compile`, `1 Capture`) has **no**
manual-relaunch recovery at all: its relaunched session is never adopted and the lane stays bound to
the stale file it was bound to before. Both are fail-closed (`report`-only, never a dispatch, never
a relaunch) and both are pinned by tests rather than asserted. The discriminator that would close
them is an identity signal stronger than the first user message — e.g. skipping sibling files that
resolve to this lane's own `task` child (`pending_children` / `find_child_session` ids) so the
abstention is aimed at writers that are demonstrably a child of *this* lane rather than at writers
nobody can name. Deliberately not attempted here: it swaps a proven-safe over-block for a new
fail-open surface, which is not a trade this section makes without measurement.

---

## 12. Process-level liveness — the fleet's COMPONENTS

§§1-11 answer "is this LANE alive". They deliberately cannot answer *"is every fleet PROCESS alive,
exactly once, and on this box at all"* — the question the owner asked on 2026-10-18 after four silent
failures in one night: a second controller running beside launchd's, controllers absent on two of
three cells, `pr-doctor` exiting 2 on every run for hours, `cmux-tui` OOM-killed with the boxes
reporting "no controller", and landers expiring so green PRs waited for a human.

That question has its own inventory, and it is a DECLARATION, not a discovery: `start` can only bring
up what is declared, so an undeclared component can never be started OR checked — which is why the
boundary below is stated rather than implied. It lives in **`scripts/lib/fleet-inventory.sh`**, and it is reached through the fleet's ONE entry
point — `scripts/orchestrator-bringup.sh` (`check | start | stop | restart | status`), the same script
that owns the per-`(machine, repo)` redundancy guard. No fourth launcher.

### The same doctrine on the CELL DOCTOR loop (#2306)

`scripts/orchestrator-harness/cloud-cell-doctor.sh status` derives every role row from ONE three-valued
read of the loop's record — `alive` / `dead:<reason>` / `unknown:<reason>` / `absent:<reason>` — because
its predecessor answered yes/no, so `return 1` folded "the recorded incarnation is GONE" and "I could
not read the record" into one no, and the rows ignored it entirely: `loop: NOT RUNNING` printed *beside*
four `WAITING … 274s ago` rows that quoted the dead loop's start time as if it were progressing. The
states are this document's, not a new vocabulary — identity decides first and is the only source of
`dead`; an unreadable read is a NAMED abstention (`UNKNOWN`, exit 3), never a death witness; `absent`
(no record at all) is neither, because nothing was unreadable *and* there is no incarnation whose death
could be witnessed. `WAITING` — a promise that something is in progress — is only printed under an
`alive` loop with a transcript that moved inside the worst-case pass window: a live pid is a process,
not a scheduler. `DEAD` never falls through to a clean last pass: a dead scheduler means no further
pass, whatever the last one said.

**`status` prints one table and its exit code is the worst row:**

```
COMPONENT   EXPECTED   ACTUAL   STATE
```

| state | meaning | exit |
|---|---|---|
| `OK` | the component's own signal says alive + fresh | 0 |
| `LATE` | alive, its own freshness signal is older than its own bound | 1 |
| `MISSING` | expected here and absent | 1 |
| `DUPLICATE` | more than one live instance | 1 |
| `FAILING` | present but reporting failure (non-zero last exit, a pidfile naming the wrong process) | 1 |
| `SKIPPED` | NOT APPLICABLE here — always with a reason; never rendered as `OK` | 0 |
| `WAITING` | it ran, and its verdict is "no room right now, nothing was consumed **and the axis that refused self-clears**" (`pr-doctor`'s own exit 6 on the LOAD axis only) — never rendered as `OK` | 0 |
| `UNKNOWN` | the check itself could not run (unreadable `ps`, unparseable job) | 2 |

`SKIPPED` is a PASS for the exit code *and* a distinct state, because "not checked" and "checked and
healthy" are different answers, and a Mac is not broken for having no cell supervisor. `WAITING` is the
same shape for the opposite reason: the instrument ran and answered *"there is no room; nothing was
consumed and it clears by itself"*, which is neither a failure (the pre-#2291 reading, and the false
alarm that teaches operators to ignore this screen) nor `OK` (the queue is not moving while it waits).
⛔ **Only the LOAD axis qualifies, and the row reads the axis** (`refusal_bound` in
`pr-doctor.status.json`, whose grammar is **`<axis>=<count>[,…]`** — `load=1`, `disk=2,load=1` — NOT a
bare axis name; a consumer written from a bare-name reading matches nothing): `spawn-gate.sh` gives
four refusal codes because their remedies differ, and it
states per axis whether waiting clears it — load does (`:1399` *"the controller re-dispatches when load
falls"*), while disk (`:1392` *"This is NOT a load refusal: waiting does not clear it"*), fork (`:1344`
*"a fork refusal does NOT clear by waiting"*) and land-backlog (`:1461`) explicitly do not. Counting
those as a pass would turn a full disk or fork exhaustion from `FAILING`/exit 1 into `WAITING`/exit **0**
— the machine-readable signal `orchestrator-bringup.sh` reads would go green on a stall that can never
clear itself. So a **non-clearing** bound is `FAILING` (with the axis named in the detail), and a
`6` whose bound cannot be read is `UNKNOWN` — because "cannot tell whether it clears" is an abstention,
never a pass. `UNKNOWN` is the abstention doctrine of §4 applied to this surface: an unreadable read is
never a pass.

**Each predicate is derived from the component's OWN behaviour** — never "pid exists":

| component | predicate |
|---|---|
| `controller` | lock owner cross-checked against an `orch-loop.sh` invocation, plus `$O/heartbeat` age (a live pid with a frozen heartbeat is *wedged*, not healthy) |
| `controller-watchdog` | at least one of the launchd watchdog job / `watchdog-loop.sh` is live, and if the JOB is present its last exit is still read: a failing job is `FAILING` ("the plain loop is still covering, which is why this is not fatal") even though the pair is fine. **The pair is NOT a duplicate**, and the reason is not the one this line used to give. Before #2303 BOTH mechanisms ran the same idempotent `watchdog.sh` (check → load → log → exit) and could not disagree about the desired state; the TRACKED launchd job (`com.eldato.controller-watchdog`) now runs `watchdog-loop.sh`, whose restart is a NON-idempotent `launchctl kickstart -k`. What bounds the pair is therefore the SHARED ON-DISK RESTART BUDGET (`$HOME/.pi/agent/state/controller-watchdog.streak`): both runners spend the same cap, so the restarts per episode stay within `MAX_CONSEC` — never a tight loop. ⛔ The one job that COULD disagree — the hand-provisioned `com.eldato.orchestrator-watchdog`, a *different* script (`~/orchestrator/watchdog.sh`) on its own 20 s timer — is listed in `templates/launchd/RETIRED`, so the installer unloads it and **this watchdog's restarts disabled**: the pair is never two mutating watchdogs (see `docs/ops/ACTIVATION-MATRIX.md` row 8). The row says so in its ACTUAL column ("redundant by design"). `DUPLICATE` is reserved for the same mechanism twice — two `watchdog-loop.sh` processes, which really do run every action twice |
| `heartbeat-loop`, `cadence-timer` | the pid its OWN pidfile names, cross-checked against a process whose argv is that script (a recycled pid is `FAILING`, not alive), plus that loop's **own** freshness signal — and "own" is load-bearing: the cadence timer used to be judged by `orchestrator-heartbeat.log`, which the *heartbeat loop* appends to every pass, so its `LATE` branch could only fire if BOTH loops stopped. It now writes `cadence-timer.beat` per tick, and that beacon is what the row reads. A copy of the script installed **before** the beacon (farmed copies lag the repo) logs `CADENCE-TIMER started pid=…` and no beacon, and the row says so — `LATE`, with the stale copy named and the re-sync named, rather than a permanent red whose reason blames a healthy loop |
| `pr-doctor`, the reapers | **loaded** in the domain + **last exit 0** + a freshness file within 2× their OWN `StartInterval` (a 6 h reaper is not judged by a 20-min reaper's clock). Between runs `pid` is legitimately `-`, so "pid exists" is the wrong predicate — and "last exit status" is the readable datum nobody was reading. The freshness file is the job's declared `StandardOutPath`/`StandardErrorPath` when it declares one, otherwise **the log the component's own script writes** (the four reaper templates deliberately declare no output path, so for them it is always the own-log) (`pi-reap-worktrees.sh:662`, `cleanup-stale-branches.sh:2415`, and the session reaper's/lane-liveness's own logs). A job with NEITHER is `UNKNOWN`, never `OK` — a job launchd stops scheduling is otherwise indistinguishable from a healthy one. ⛔ **`pr-doctor`'s OWN exit 6 is `WAITING` on the LOAD axis, and `FAILING` on the other three** (#2291): that code is the dispatcher saying *the box's own gate refused every order and nothing was consumed*, and only a load refusal clears by itself. The row reads `refusal_bound` from `$STATE/pr-doctor.status.json` — **grammar `<axis>=<count>[,…]`, e.g. `load=1` or `disk=2,load=1`**, alongside `verdict` and the `capacity.sh probe` record in `room` — and decides from it: every axis named is `load` → `WAITING` (a pass for the table's exit code, never `OK` — the queue is not moving while it waits), any other axis present → `FAILING` with that axis named, an unreadable bound → `UNKNOWN`. ⛔ **And a `WAITING` row is still subject to this row's freshness arms** (#2291 review): a stale `6` is `LATE`, not a pass, and a record whose own `rc`/`verdict` do not describe the exit being explained is `UNKNOWN` — both launchers write the one status file, so the axis must be read from the pass it explains |
| `cell-supervisor` | applicable on a cell ONLY (`SKIPPED` on a Mac with the reason; `UNKNOWN` when the platform is *unset*, because "cannot answer" is not a pass); the process plus its tmux session, because an OOM-killed `cmux-tui` leaves a live supervisor with a gone session. A **cell** is a box that carries a cell's identity that was **provisioned**, not defaulted: an explicit `$STATE/.cell` marker, or a cell home that actually holds one (`keys.env`, `.harness-path`). `bringup` defaults `CELL_HOME=/tmp/cell-home`, so "the variable is set" is not evidence — and the kernel alone certainly is not, since `uname -s = Linux` is what `bringup` maps to `PLATFORM=cell`; keying on either would make every Linux dev box and CI runner permanently red for a supervisor it does not have |
| `landers` | demand-driven, so 0 live is normal — the failure is a waiter OLDER than its own bound (90 min wait plus the rail), which is the "expired silently" state |

**Three states, and "not installed" is not one of them when the code is here.** A component whose
**job definition is absent** has two very different causes, and rendering both as `SKIPPED` (a pass) is
how the component that motivated this file stayed green by absence: `com.tortoise.pr-doctor` and
`com.eldato.orchestrator-watchdog` were installed by **no surface in this repo** (they were
hand-provisioned), so on a box built by the repo's own installers both rows hit `SKIPPED` *and* `start`
could not act on them (`fleet_component_has_start` needs the plist). That measurement is now history and
is what forced the fix: both ship a template (`templates/launchd/com.tortoise.pr-doctor.plist`; and
`com.eldato.controller-watchdog.plist` as the TRACKED replacement for the hand-provisioned
`com.eldato.orchestrator-watchdog`, which moved to `templates/launchd/RETIRED`). The rule it produced
stands: **if the
component's own code exists on the box, something is expected to run it**, and a missing job is
`MISSING` (actionable, and it fails the table). `SKIPPED` is reserved for a component whose code is
absent too — it genuinely does not exist here — and it always carries its reason.

**Two scopes, one verdict (the controller row).** The controller is counted from THIS state dir's own
`orch-loop.sh` plus the pid `$O/.orch.lock` names (verified alive AND an `orch-loop.sh` invocation, so
a recycled pid contributes nobody). Processes matching the **shared harness** path are reported and
never counted: that path is one directory per cell home, so on a box running two repos it returns repo
A's controller to repo B — counting it would report `DUPLICATE` for a healthy two-repo box (#1761
supports exactly that) and tell an operator to stop the other repo's live controller. When a
harness-path controller exists and no lock owner attributes it, the row is `UNKNOWN` ("declaring the
population it could not consult") rather than a false `MISSING`.

**Self-match safety is structural.** A component matches only when a process's argv is
`<interpreter> <EXACT path>`; descendants of a match are excluded (`orch-loop.sh` spawns children that
match too), and the checker's own pid is excluded (`q == self`). **Ancestors are deliberately KEPT** —
a health read that runs beneath the controller (a tick added to `orch-loop.sh`, a lane child) must
still count it; excluding ancestors was measured to read a live, fresh controller as `MISSING`. That is what makes
`bash -c 'pkill -f pr-doctor.py'`, a `tail -f …/orch-loop.log`, and the checking script itself
non-matches — the `pgrep -f` self-match that "bit us repeatedly".

**The verbs, and what each exit code means.**

- `start` brings up the controller through the platform verb (with the per-`(machine, repo)` redundancy
  guard), then every `MISSING` component **this box has a mechanism for**, and `kickstart`s a
  `FAILING` launchd job (a job that ran and failed is repaired by a re-run). A component with no
  mechanism here is NAMED and not attempted. An unreadable process table makes `start` return **2**
  ("cannot determine") — it never reports "every component is already OK" from a read it could not
  perform.
- `stop` stops the controller through the platform verb, then every other present component, with
  `bootout` for launchd jobs (never `unload -w`/`enable`: **no persistent disable is written**, so
  `start` always puts them back) and a bounded wait + a domain re-read after each stop — a stop that
  did not happen is reported as not stopped. `landers` and the `cell-supervisor` are deliberately left
  running (one is per-change work in flight; the other owns the controller's session).
  ⛔ **`stop` is MACHINE-WIDE**, while this entry point's identity is the pair `(machine, repo)`: the
  heartbeat loop, the cadence timer, `pr-doctor` and the reapers are shared by every repo on the box,
  so stopping from repo B also silences them for repo A. The controller's own agent is still stopped
  by the pre-existing platform path (`launchctl unload -w` in `stop_mac`), which is NOT covered by the
  inventory's `bootout` discipline — `orchestrator-harness/launchd-cycle.sh` is the repo's one
  implementation that never writes a disable (#1975), and routing the controller through it is open.
- **One answer per question.** When a read the operator's controller line depends on abstains (an
  undatable lock owner, an unreadable process table), `status` says `CANNOT DETERMINE` **once**, still
  prints the fleet table, and exits 2. It does not fall through to a confident `RUNNING` line built from
  the same unreadable data — that line is where a healthy box's own controller got reported as
  "another repo's" (#1856's misattribution class).
- **A row it diagnoses, it can repair.** A pidfile loop whose pidfile names a live pid that is not the
  loop is `FAILING`, and `start` clears that record (the row has already proven it stale by the same
  argv-shape predicate) before launching — otherwise the shipped launcher's own pidfile guard refuses,
  the verb reports a failure, and the operator is pointed at the launcher instead of the pidfile.
- `start` reports **what it did** (`started`, or `already running — … left alone`), so a caller can never
  print "started" for a no-op.
- `restart` is stop → **bounded wait for the stopped processes to actually go** → start → verify.
- A `DUPLICATE` is never resolved automatically: a kill driven by a process read is how a healthy
  peer's work is destroyed.

**Two other surfaces write the same launchd domain, and this file does not replace them.** `scripts/
install-launchd.sh` is the installer (it owns `templates/launchd/`), and `scripts/orchestrator-harness/
launchd-cycle.sh` is the repo's one implementation of stop/enable/(re)start that never writes a
disable (#1975). The inventory's `start` deliberately writes **nothing durable** (`bootstrap` /
`kickstart` / `bootout` only), so it is not a convergence trigger: after a `stop`, the installer's
byte-identical-plist skip means a re-install will NOT reload the jobs — **`start` is the undo**.
Neither surface is downgraded by this one; both remain the authority for their own verbs.

**The declaration is hand-maintained, and that is a stated boundary.** A component that is not
declared here is invisible to the table — measured on the box that built this: `com.tortoise.
embedded-reaper` and `com.tortoise.queue-reconcile` are loaded and have no row. Nothing yet compares
the declaration against the launchd domain; adding that comparison is the obvious next seam.

Regression contract: `bash scripts/fleet-inventory.test.sh` (its header carries the mutation
recipe that proves each arm goes red when its predicate is neutered — including the read paths, the
`stop`/`start` verb paths, and the exit-code contract). It is registered in
`scripts/run-bash-shards.sh`, so both CI lanes run it.

---

## 11. A FINISHED lane is a distinct state — and it is reaped from EVIDENCE (#2163)

§§1–10 decide whether a lane's **process incarnation** is alive. They deliberately do not answer the
next question: *the incarnation is alive, the turn is over, so why is it still resident?* Measured
2026-10-19 while orchestrating the fleet: the Mac carried ~76 `pi`-shaped processes; the truth was
**14 working lanes and ~60 finished/blocked zombies**. The counting command
(`ps -eo command | grep -c 'pi --model'`) counted the **wrapper bash**, not `pi` — a number wrong in
both directions, and cells were filled on it (agent-infra#2159: cell-2 OOM-killed 37 processes and
its tmux server).

### 11.1 The state, in the vocabulary of §1

A lane is **finished** when its turn ended and its process tree is still resident. That is not one of
§1's five states: `dead` is "every incarnation gone", `running-quiet` is "a live holder with no open
turn". A finished lane is `running-quiet` **that should not be running at all** — and the fix has two
halves, because a reaper alone turns a leak into a nightly sweep:

1. **The launch leaves nothing behind.** `lane-exec.sh` `exec`s `pi`, so the launcher's pid *is* the
   agent and a completed turn leaves no wrapper. Where a wrapper must persist (`lane.sh`: teardown
   trap, post-run status) it `wait`s and exits on child exit, and `spawn-gate.sh::run_agent` runs the
   agent in its own process group and reaps the group after the turn — so a tool child cannot be
   orphaned by a finished agent.
2. **What already leaked is reaped from evidence.** `scripts/orchestrator-harness/lane-reap.sh`.

### 11.2 The three gates (all required), and the one that is a rule about ABSENCE

A lane is reaped only when ALL hold:

| gate | reading | why it is the gate |
|---|---|---|
| 1. zero CPU | cumulative CPU summed over the **whole tree** (wrapper + `pi` + descendants), two samples a real window apart, tolerance stated (`LANE_REAP_CPU_TOL_CS`, 0.10 s) | a sub-0.1 s twitch is indistinguishable from a parked fork child, a human's prompt redraw, or a timer wake |
| 2. **positive fleet ancestry** | ancestry walked nearest-first; the FIRST recognised host application decides (`Terminal.app`/`iTerm`/`Warp`/`kitty`/`Alacritty`/`WezTerm`/`Ghostty`/`xterm`/`gnome-terminal`/`konsole`/`foot`/VS Code ⇒ human, never touched; `cmux.app` ⇒ fleet). **`unknown` REFUSES**, and so does an ancestry the walk could not COMPLETE (a missing ppid row). `login`/`zsh` alone are NOT human — every cmux lane is `pi → -zsh → login → cmux.app`, so treating them as human makes the reaper inert. `ppid 1` proves nothing. ⛔ **A MULTIPLEXER (`tmux`, `screen`) IS NOT A HUMAN**: it is the fleet's own LAUNCH SURFACE (`worker-terminal.sh` selects tmux as THE launcher on macOS whenever `cmux tree --json` cannot answer), so the walk goes **through** the server — to the human terminal above it, or to `unknown`, which refuses | the near-miss in #1244's own history: a correct-as-written rule pointed at a human's shell — and its inverse, which shipped: `unknown` used to PERMIT, so every host app outside the marker set, and every truncated process table, sent TERM to a live tree. In the other direction, naming `tmux` human made the armed reaper **inert on the fleet's own macOS launcher** (every tmux-hosted lane ⇒ `human-ancestor`, every `tmux: server` root ⇒ `unknown`) while the declared consequence named only Linux cells |
| 3. staleness | the log **THIS LANE's own `pi`** holds open (stdout/stderr, read from the kernel — never a slug parsed out of a command line; a `tee` beside it counts as its writer **only when that tee's stdin IS that `pi`'s stdout** — one kernel fact, compared as a **per-pipe** identity: `/proc`'s `pipe:[N]`, or an lsof address `->0x…` that BOTH sides reproduce. Where the platform prints only a **generic** pipe name (`lsof 4.95` prints the literal `pipe` for both ends of every anonymous pipe; `->0x0` is its unresolved placeholder) there is no identity to compare, so the pass **ABSTAINS** — `pipe-identity-unusable` / `unidentifiable=`, exit 3 — it neither accepts the tee nor refuses the lane, and it is never reported as a failed read): untouched ≥ 2 h (`LANE_REAP_IDLE_MIN`), OR resolved-but-gone AND **the process holding it** has been up ≥ 12 h (`LANE_REAP_NO_LOG_H`). **Two distinct lane logs in one tree ⇒ `ambiguous-log-evidence`, refused** | a lane's silence is not proof; a stale ARTEFACT is — and an artefact borrowed from a SIBLING is a trap (below). The age bound is read from the HOLDER, not the wrapper: a wrapper up 28 h around a `pi` started 10 minutes ago must not make a freshly-rotated log "old" |

**⛔ GATE 3 IS ALSO A RULE ABOUT ABSENCE: `no-log-evidence` IS A REFUSAL, NEVER STALENESS.** The first
dry run flagged 69 lanes and would have killed one that was **7 minutes old**: the worktree slug was
parsed from the shell command text, which contains escapes (`ciwatch\012[`), the slug matched no log,
and "no log found" was read as "stale". The population and the log are therefore derived from the
kernel (the process table, and the file descriptors the process holds) — and when no log can be
resolved at all, the lane is *reported*, never reaped.

**⛔ AND THE ARTEFACT MUST BELONG TO THE LANE IT JUDGES — not to a sibling.** Measured: root 500
`bash lane.sh`, child 501 a backgrounded `tee` holding a 3 h-old `fix-9.log`, child 502 the LIVE `pi`
holding `L-live.log` written 30 s ago. Taking "the first fd in the tree whose basename matches" judged
the lane on 501's file and `--apply` TERMed 502 — the working agent. The evidence set is now the
lane's `pi` (the root when it is `pi`, else the root's direct `pi` child) plus a `tee` child **whose
stdin is that `pi`'s stdout**; nothing else, and two distinct lane logs is ambiguity, not a choice.

**⛔ "ITS STDIN IS A PIPE" IS NOT "IT IS THIS LANE'S WRITER".** Measured on this review: root 500,
child 501 `tee …/fix-9.log` fed by child 503 `cat brief`, child 502 the LIVE 5-minute-old `pi` with
fd 1 on `/dev/null` ⇒ `REAP root=500 log-idle=10800s` + `-TERM 502` + `-KILL 502`. The tee was
accepted because its stdin was *some* pipe. It is accepted now only when its stdin **is** this
lane's `pi`'s stdout.

**⛔ AND THAT COMPARISON NEEDS A PER-PIPE NAME, WHICH NOT EVERY PLATFORM PRINTS.** The r3 fix
compared (kind, name) and assumed the name identified a pipe; it does not. `/proc` gives
`pipe:[<inode>]` — the pipe itself, identical at both ends — but **lsof 4.95 prints the literal
`pipe` for both ends of every anonymous pipe** (measured), and `->0x0` is lsof's placeholder when it
cannot resolve an address. Comparing that spelling re-ran the r3 kill on the lsof branch: root 500,
child 501 `tee …/fix-9.log` fed by 503 `cat brief` (pipe B), child 502 the LIVE 5-minute-old `pi`
piped to a logger (pipe A) ⇒ `REAP root=500`, `-TERM 502`, `-KILL 502` — and lsof is the ONLY branch
macOS has, the only platform where `fleet` ancestry exists. So a name is accepted only when it is an
identity (`pipe:[N]`, or an address both sides must reproduce — two live pipes never share one); a
generic spelling makes the tee **unidentifiable**, and the tree abstains. Both wrong answers are
closed: accepting the generic spelling borrows another pipe's file, while *refusing* it outright
would drop the documented `pi | tee L-x.log` shape on a generic-spelling platform — the
`no-log-evidence` ⇒ census `lanes=0/N` capacity fail-open this file closes elsewhere.

**Residual it states rather than hides:** if macOS's `->0x…` is a **peer** address (the far end's,
not the pipe's own), the two ends of ONE pipe print two different strings, so the documented
`pi | tee L-x.log` shape would resolve `no-log-evidence` there — an under-count of capacity, never a
kill. That is the conservative side of the trade (borrowing another pipe's file is what kills a live
lane), it is undetermined without a macOS measurement, and the abstention path above is where a
platform that cannot name a pipe at all lands. **That abstention has its own name and its own
counter** — it is `pipe-identity-unusable` and it counts into `unidentifiable=`, never into
`abstained=` and never as `log-evidence-unreadable`: the reads succeeded, so reporting a failed read
would send an operator after an lsof/permissions fault that does not exist.

### 11.3 Reading it

```text
lane-reap.sh count                  lanes=<live>/<total> zombie=<n>     # the `[cap]` census
lane-reap.sh reap [--dry-run]       report what WOULD be reaped (the default)
lane-reap.sh reap --apply           signal the lanes that pass all three gates
```

**live** = the tree exists AND its log advanced inside `LANE_REAP_LIVE_MIN` (601 min since
agent-infra#4034, 125 min before it — above the
lane's wall BACKSTOP (`LANE_BACKSTOP_S` = 36000 s since #4034, 7200 s before it), so a long silent
tool call is not read as death;
when the wall was the PRIMARY bound of a lane this window followed the wall, and `agent-infra#2888`
demoted the wall to a backstop without demoting the window's reason), OR its log was
deleted while the tree lives (a prune can do that to a working lane; a possibly-live lane must not
count `0` against a capacity gate). The `[cap]` line also carries `lanes_src=census|terminals|unknown`,
so a lower-bound terminal count (a `$O` that predates the tool) is never printed as a census. **total** = every
resident tree the census can ATTRIBUTE: a `pi` tree whose **own `pi`** (or a pipe-fed `tee` beside
it) holds a fleet-namespace log open. The namespace is the files the shipped writers actually create
— `lane-<n>.log` (`lane.sh`), `L-<slug>.log` (the launcher), `chain-<n>.log` (`chain-merge.sh`),
`fix-<n>.log` (`fix-one.sh`) and `merge-<n>.log` (`merge-one.sh`); a `fix-`/`merge-`/`chain-` wrapper
is a WORKER and is counted by `workers=`, not by `lanes=`. `count` and `reap` share that population
predicate and the same evidence set; `reap` alone adds the ancestry gate. `lanes=?/?` means the
census could not be read and is never rendered as `0/0`; a `?` live numerator with readable totals is
the same abstention one lane at a time. An unreadable census makes the controller REFUSE to add work
(`lanes_unknown`) — the gate is capacity, so an under-count must not dispatch more — on **both**
add-work paths: the issue batch's dispatch gate AND the PR path's `merge-`/`fix-`/review spawns,
whose `can_spawn()` carries the same abstention beside the load gate. (It used to close only the
ISSUE batch, so a box whose census was `?/?` was still handed workers on the PR side; a merge lane is
a `pi` like any other, so abstaining on one path is abstaining on neither.) `--apply` is the
operator's decision, like every other deletion tool in this tree.

**⛔ A CENSUS WITH NO EYES SAYS `?`, NOT `0/0`.** The POPULATION comes from the process table; every
lane's LIVENESS comes from a descriptor it holds. When the box cannot read descriptors at all (no
`/proc` and no `lsof`, `lsof -p` denied), every tree used to fall out of BOTH `live` and `total` and
the census printed `lanes=0/0 zombie=<n>` with exit 0 — which `orch-loop.sh` reads as a clean `0`:
`LANES_UNKNOWN` stays 0, the `lanes_unknown` refusal never fires, `MAX_LANES` is never reached, and
the controller **dispatches more** onto a box whose capacity it cannot see (the #2163/#2159 OOM
direction). Two distinct facts are now kept apart: a tree whose descriptors **could not be read** may
be a lane, so the census abstains (`?/?`, exit 3); a tree whose descriptors **were read** and hold no
fleet log is simply not a lane, and `0/0` is then a real answer. A third cause abstains for the same
reason: the reads **succeeded** but the platform prints no per-pipe name (`pipe`, `->0x0`), so a `tee`
beside the tree cannot be shown to be its own writer — it is counted in `unidentifiable=` and the
census abstains (exit 3), which is *not* a failed read.

The reap summary is `trees=<working>/<judged> zombie=<n> candidates=<n> reaped=<n> refused=<n>
inert=<n> unidentifiable=<n> abstained=<n> mode=…`. `trees=` accounts for **every** judged tree
(working = judged −
candidates, so an idle-but-not-stale lane is never lost), `refused=` is the trees never judged
(no/unreadable/ambiguous/unidentifiable evidence, a human or unknown ancestry), and **`abstained=` is the trees where
a SAFETY read failed** (descriptors, ancestry, CPU delta, log age) — the field that makes `reaped=0
refused=0` over an unreadable box distinguishable from an idle one. **`inert=` is the subset of
`refused=` that is a POLICY decision over a REAL lane** (a resolved lane log under a human or
unclassifiable ancestry): it is the field that makes *"this reaper judged nothing"* sayable, because
`trees=0/0 … refused=1 abstained=0` used to be a clean pass. **`unidentifiable=` is the subset of
`refused=` whose descriptors were READ SUCCESSFULLY but whose pipe has no per-pipe name on this
platform** (`pipe-identity-unusable`: `lsof 4.95` prints the literal `pipe`, and `->0x0` is its
unresolved placeholder), so a `tee` beside the tree can be neither accepted (that borrows another
pipe's file) nor refused (that drops a real lane's own writer). It is an **abstention — exit 3 — but
NOT `abstained=`**: it shares rc 2 with a blind read no longer, because a readable tree reported as
"the descriptors could not be read" sends the operator after an lsof/permissions fault that does not
exist, and the two causes need different fixes. A pass with any abstention **exits 3**,
and **a pass that judged no tree while refusing lanes by policy exits 4** — an instrument that is
inert (a cell, by design; §11.4) must not record itself as healthy, but neither is its refusal a
READ FAILURE. Those are the reaper's TWO broken shapes, and `inert=` alone is neither of them: a pass
that judged lanes and refused a human-owned one beside them is CLEAN (exit 0), because the refusal is
a policy decision and not a failure to look. `cloud-cell-doctor.sh` therefore records the **inert-pass
SHAPE** — `inert` non-zero **together with `trees=0/0`**, the same `total == 0` the reaper tests — as
its own verdict (`rc=4`, printed as `INERT`), and not the field on its own; it counts an abstention
the same way — including `unidentifiable=`, which it escalates on its own field and whose logged cause
line names identity, not a blind read — and logs the **first** per-tree refusal beside the summary, so
`[reap]` names a cause. (Escalating every non-zero `inert=` wrote `reap FAILED`
every pass over a pass the reaper calls clean, on any box with one human-owned or
`ancestry-unknown` lane; escalating the inert PASS to `3` did the same for the cell's health verb —
see §11.4.)

### 11.4 Boundaries, stated

- **The armed reaper is INERT on a Linux cell — a product decision, not a silent behaviour.** Gate 2
  now requires POSITIVE fleet evidence, and the only host application this tool recognises as the
  fleet is `cmux.app`, a Mac application. A cell lane's ancestry is `pi → bash → systemd → init`:
  `unknown`, refused, every time. `--apply` therefore judges nothing on a cell; the census and
  `--dry-run` are its instruments, and every refusal is named (`ancestry-unknown`). Making it act on a
  cell needs an evidence source a cell can actually supply — the supervisor's unit/cgroup
  (`/proc/<pid>/cgroup` naming e.g. `cloud-cell-supervisor.service`) or a marker the supervisor writes
  into `/proc/<pid>/environ` at spawn — which is a design change with a cell-side component. It is
  recorded here as a DECISION FOR THE PR AUTHOR, deliberately not inferred, because the alternative
  (accepting `unknown`) is the fail-open that TERMed live trees. Because such a pass judges NOTHING
  while refusing every lane, it carries `inert=<n>` and **exits 4 — a POLICY verdict, not `3`
  (cannot-verify)**: the pass COMPLETED and judged nothing, which on a cell is the steady state, not
  a read that failed. The distinction is load-bearing in both directions:
  * `cloud-cell-doctor.sh` records it as `rc=4`, and the `status` verb prints the role as
    **`INERT`** — NAMED, never a silent green — while the verb stays **green** (the staleness bound
    still applies, so a reaper that stopped passing reads `STALE`). Recording it as `3` made
    `cloud-cell-supervisor.sh status`, the operator's health verb, exit 1 on every healthy cell
    carrying a lane, and an alarm that can never clear is trained-to-be-ignored.
  * a supervision FAILURE keeps its own rc: "the controller is away and the restart FAILED" is
    `doctor` **rc=1** whatever the nested reap recorded. It used to be `rrc=3` beside a
    cannot-verify reap, which made "controller is down" inexpressible.
  The inertness is therefore visible to the doctor and named on the cell's own health line, not
  recorded as a healthy reaper and not reported as a fault nobody can act on.
  **Residual, stated:** on a cell the armed reaper still judges nothing, so a wedged cell lane is
  ended by the operator or by the session pass, not by this gate, until the evidence source above
  exists.
- **A lane whose launcher has EXITED is never reaped — the orphan boundary, stated.** When the
  `bash -c '… nohup pi … &'` wrapper finishes (or is killed), the surviving `pi` is reparented to
  `init`: its only ancestor is `/sbin/init`, `host_verdict` reads `unknown`, and `cmd_reap` refuses it
  as `ancestry-unknown` for ever, however stale its log and however long its zero CPU window. **This
  is the residue #2163 exists to remove**, and it survives on any box without a fleet marker above the
  orphan — including a Mac whose `cmux.app` pane died with the wrapper. Reaping it needs a positive
  fleet marker that SURVIVES reparenting — the supervisor's unit/cgroup (`/proc/<pid>/cgroup`), a
  marker written into `/proc/<pid>/environ` at spawn, or a lane-written identity file — which is the
  same design change the cell bullet above names, NOT a loosened gate: letting `unknown` permit is the
  fail-open that TERMed live trees. Until that marker exists the orphan is counted (`lanes=<live>/<total>`)
  and refused by name. Pinned by `lane-reap.test.sh`'s `ORPHAN-PARENTLESS` leg.
- **`tmux`/`screen` are NOT human markers — a product decision, stated.** They are the fleet's own
  launch surface: `worker-terminal.sh` selects tmux as THE launcher on macOS whenever
  `cmux tree --json` cannot answer (the launchd controller, measured in
  `tools/fleet/lane_liveness.py`), and a pane's processes descend from the tmux server. Listing them
  as humans made the armed reaper inert on every tmux-hosted lane on that surface — a consequence the
  earlier text did not declare, and the test suite asserted as correct. The walk now continues
  through the server: it refuses on the human terminal above it, or reaches `unknown`, which refuses.
  **Residual it widens, stated:** a human's interactive `pi` inside a cmux pane has a tmux server under
  `cmux.app` and therefore reads `fleet` — the SAME #1207/#1244 residual already named below (a human
  `pi` inside cmux with a lane-shaped log), bounded by the zero-CPU window and the 2 h idle proof and
  named per candidate in the dry run.
- The owner's own interactive `pi` **inside cmux** with stdout redirected to a lane-shaped log is not
  separated from a fleet lane by ancestry alone (the residual #1207 and #1244 both name). The
  zero-CPU window and the 2 h idle proof bound it, and the dry run names every candidate so a human
  sees it before arming.
- A lane whose log was deleted and whose age is under 12 h is **reported, not reaped** — the
  conservative side of the trap above. On the measured box that is the 1 h 20 m cluster, which is
  why the reap population is old lanes.
- A leaked lane whose stdout is a **pty or pipe** and whose log name is outside the fleet namespace
  is outside the population entirely (no artefact to judge): it is invisible to both `lanes=` and the
  reaper by the same rule that makes `no-log-evidence` a refusal. Terminating such a tree is the
  operator's call, from the process table.
- The human marker set is matched on the ancestor's **argv** (anywhere for the distinctive names —
  `Terminal.app`, WezTerm, Ghostty, `gnome-terminal`, `konsole`, `code-server`, `sshd`) and on the
  executable **basename** for the names that are also `TERM=` spellings (`xterm`, `uxterm`, `foot`),
  so a mere mention over-refuses — which is the safe direction, because `unknown` now refuses too. A
  terminal missing from the list costs a refusal, not a kill. `tmux`/`screen` are deliberately absent
  (see the multiplexer boundary above).
- `lane-reap.sh` is **not** `lane-watchdog.py`: that one reaps a *frozen dispatched child* so a
  lane's tool call returns; this one reaps a *finished lane*. They share the identity fence and the
  ancestry vocabulary, not the population.

Regression contract: `bash scripts/orchestrator-harness/lane-reap.test.sh` (hermetic: fake
`ps`/`kill`/`sleep`, fake `/proc`, pinned clock). It pins LIVE-never-reaped and FINISHED-always-reaped
in both directions (TERM then KILL), the `no-log-evidence` refusal, the deleted-log 12 h bound (**measured
on the log's HOLDER, not the wrapper**), the human refusal
(`HUMAN`/`HUMAN-WIDENED`/`HUMAN-UNKNOWN`/`ANCESTRY-INCOMPLETE`) and the multiplexer exception
(`SURFACE-TMUX`: the tmux launcher is walked THROUGH, never refused as human), the evidence scope
(`EVIDENCE-SIBLING`/`EVIDENCE-AMBIGUOUS`/`EVIDENCE-TEE`/`EVIDENCE-TEE-ALIEN`/`EVIDENCE-TEE-LSOF`/
`EVIDENCE-TEE-LSOF-ALIEN`/`EVIDENCE-TEE-LSOF-GENERIC`), the
working-subtree skip, the evidence census and its blind-box abstention (`COUNT`/`COUNT-NO-EVIDENCE`),
the abstention counter (`ABSTAINED`), the policy-refusal counter and its zero-judged exit
(`INERT`/`INERT-MIXED`), and the `?`/exit-3 unreadable read.

## 13. The LOG-LANE axis — a lane that writes a log and no transcript

§§1–12 decide a **transcript-bearing** lane. An orchestrator lane runs `pi -p --no-session`
(`lane.sh` / `fix-one.sh` / `merge-one.sh`), so it writes no transcript and no cmux store record — the
population gap §7 declares. The only artefact it leaves is its **log**. Every reader that judged such
a lane keyed on that file's **mtime**, and mtime is not a liveness signal.

### 13.1 The measured defect (2026-11-03)

Across one orchestration session, ~50 % of dispatches *looked* dead and only ~8 % were:

| "dead" lane | what the log actually showed | the truth |
|---|---|---|
| `land-10762` (frozen 18:46, called dead 19:07) | `session (27 turns, 2 PRs) saved`, reflect-hook ran | **finished** |
| `harness-provision-cells` (210 B, called dead 19:00) | `[verification-gate] ✅ 7 files verified`, `[review-enforcer] ✅ 3 reviewer dispatches` | **finished** (200–400 B artefact) |
| `p0-10537`, `p0-5064` | nothing moving | genuinely frozen — the re-dispatch was necessary |

Three mechanisms, and mtime models only the third:

1. **A `pi -p` lane writes NOTHING to its log while a tool call runs.** The mtime freezes while the
   lane is working hard.
2. **A lane that finished without a verdict any reader recognised was indistinguishable from a
   crash.** `lane-bound.sh` had been writing one all along — see 13.3.
3. **Real death** — a mid-work crash, OOM-kill, provider stall, or true hang. *(Note: the sub-agent
   completion watchdog's `[task] sub-agent (pid N) completed but did not exit within 15s — killing
   (completion watchdog — session_end already emitted; reaping post-completion cleanup hang)` line in
   `extensions/builtin-tools/index.ts` fires ONLY after `session_end` has been emitted to reap a
   post-completion cleanup hang, so it is **not** a mid-work real death; #4415.)*

### 13.2 The states, in the vocabulary of §1

`LOG_STATES = ("working", "frozen", "finished", "no-verdict", "dead", "unknown")` — deliberately a
**second tuple**, not an extension of §1's `STATES`. `STATES` is frozen by a test (the five
transcript-derived states, unchanged since #1178) and a log lane has no transcript to derive any of
them from. The tuples overlap on `dead` and `unknown` on purpose and are otherwise disjoint, so no
reader can mistake `finished` for a transcript state.

| state | what it asserts | what it requires |
|---|---|---|
| `working` **(`progress:<signal>`)** | the tree is alive **and** work was OBSERVED | at least one progress signal advanced inside the sample window |
| `working` **(`within-window`)** | the tree is alive and nothing is happening **yet** | every signal flat, but for less than `LOG_FREEZE_MS`. This is NOT positive liveness evidence — it is the fleet's normal resting state — so a consumer must not read `working` as "something happened" without looking at `reason` |
| `frozen` | the tree is alive **and nothing is happening** | **ZERO progress on EVERY signal** — the log's silence for the full `LOG_FREEZE_MS` window, CPU over the `LOG_WINDOW_MS` sample — with the freeze window echoed in `detail` as `freeze_ms=` and named SEPARATELY from `window_ms=`, the sample span the deltas were taken over, so a machine reader can always tell which window it received |
| `finished` | the tree is **gone** and the lane **completed** | positive identity evidence of absence + `verdict=finished` **with `rc=0`**, **or** `rc=na` corroborated by the launcher's own `[timeout] agent pid=<pid> … rc=0` line |
| `no-verdict` | the tree is **gone** and the lane's turn is **not established as complete** — either **no recognisable bound verdict** was written (the launcher's own `rc=` may still be readable and is then reported in `detail`), or a `verdict=finished` **was** written and an `rc=` — on the bound line or on the corroborating launcher line — shows the turn did **not** complete | positive identity evidence of absence + (**no** bound verdict, **or** a `verdict=finished` whose `rc=` is non-zero, **on the bound line or on the launcher line** — the `rc=na` + launcher `rc=<non-zero>` shape is `bound-finished-runner-rc:<n>`) |
| `dead` | the tree is gone **because the bound killed it** | `verdict=stalled` / `verdict=exceeded-wallclock` |
| `unknown` | abstention, reason named | an unreadable log, an unreadable signal, or an unfenceable process |

**⛔ A PROCESS THAT HAS EXITED IS TERMINAL — never `working`, never `frozen`.** `frozen` is a
statement about a *live* tree that stopped progressing. Calling an exited lane frozen invites a
re-dispatch that re-does finished work, which is exactly the 2026-11-03 false-negative.

**⛔ AND ABSENCE IS NEVER DEATH.** No log, no readable log, or an unfenceable pid is `unknown` with a
named reason. This is the same `no-log-evidence`-is-a-refusal rule the reaper already states (§11.2
gate 3), applied to the diagnostic.

**A LOG IS `readable` ONLY IF IT CAN BE OPENED.** `S_ISREG` says what the inode IS; it never says we
may read it. Deciding readability from `stat` alone made a **mode-000** regular file a readable log
whose byte channel was never read — and the second sample then computed
`size_delta = st_size - st_size = 0` from that unread channel, publishing it as a positively FLAT
reading, so a LIVE lane read `frozen/no-progress bytes_delta=0` (measured). The readability claim is
therefore **proved with the open it depends on** (`S_ISREG` first, so a fifo/socket/device is never
opened at all, then a single `open(…, "rb")`), and the two facts stay NAMED apart —
`not-a-regular-file:` and `unreadable:` — because a reader routes on the reason. Pinned by T40 (both
reasons) and T41 (the census arm).

### 13.3 The signals, and their measured resolution

The progress contract is **copied from `scripts/orchestrator-harness/lane-bound.sh`, not invented**.
That file's header already states it: *"TWO INDEPENDENT SIGNALS, AND BOTH MUST BE QUIET — THAT IS THE
DISTINCTION. A lane is killed only when it has shown NO OUTPUT GROWTH **and** NO CPU DELTA for the
idle window. Either signal advancing keeps it alive however long it runs … a single 11 h test against
a 26 m slowest shard is SLOW (its subtree burns CPU) and is never touched; a `pi` parked in `ep_poll`
is STALLED (both signals flat)"*.

| signal | reading | why it is the signal |
|---|---|---|
| **S2 — CPU delta on the lane's process TREE** (load-bearing) | cumulative CPU of the pid **and every descendant**, two readings `LOG_WINDOW_MS` apart, compared strictly above `LOG_CPU_TOL_CS`. Read from **`/proc`** (Linux) at `SC_CLK_TCK`, with `ps -axo pid=,ppid=,time=` as the BSD/macOS fallback | **this is the one that survives a long silent tool call**: a tool that prints nothing still burns CPU. Measured, tortoise #5387: 1203 s of silence at `toolCpuAdvanced=true`, **154 CPU-seconds burned**. A `pi` parked in `ep_poll` reads exactly 0 |
| **S1 — log BYTE size** (corroborating veto) | `wc -c` delta across the window | `lane-bound.sh` contracts on it, so it is kept — but it is *insufficient alone*, which is the whole defect. It can only ever turn flat→working, never working→flat |
| **S1b — TRANSCRIPT growth** | the session JSONL's size delta, when the lane has one (`--no-session` lanes do not) | the signal a session-bearing lane already gets (§3); `None` here is "no transcript". It can never *supply* the flat reading and never *blocks* it — `frozen` is decided on the log's silence plus CPU alone, which is what makes it reachable for the axis's whole `--no-session` target population |

**Resolution, measured — TWO floors, both stated because they differ by 10x:**

| source | floor | measured |
|---|---|---|
| `/proc/<pid>/stat` `utime`+`stime` (Linux) | **1 cs** (`SC_CLK_TCK` = 100 Hz) | a 0.65 s CPU burn reads 65 cs |
| GNU `ps -o time=` | **whole seconds** | procps-ng 4.0.4: 0.65 s of CPU prints `00:00:00`, 1.2 s prints `00:00:01` |
| BSD/macOS `ps -o time=` | `MM:SS.cc` | `0:00.50` |

So on Linux, `LOG_WINDOW_MS` = 30 s (`LANE_REAP_WINDOW`) with `LOG_CPU_TOL_CS` = 10 cs
(`LANE_REAP_CPU_TOL_CS`) resolves S2 to **0.10 CPU-seconds per 30 s (about 3.3 mCPU)**. Where only a
whole-second `ps` is available the floor is **1.0 CPU-s per window (about 33 mCPU)** — a lane burning
under ~3 % of a core reads flat there, which is why `/proc` is preferred and why the tolerance alone
is never treated as proof of idleness. `LOG_FREEZE_MS` = 45 min is the fleet's **already declared
no-progress allowance**, copied rather than invented: `lane-bound.sh`'s `--idle` default
(`LANE_BOUND_IDLE_S` = 2700 s, `scripts/orchestrator-harness/lane-bound.sh`) and
`DEFAULT_PROGRESS_AGE_MS` = 2_700_000 ms (`extensions/shared/heartbeat-progress-edges.ts`). `frozen`
**borrows that DURATION, not that measurement**: the allowance is taken because the fleet already
declared it, not because the two agree — `--idle` resets its clock on EITHER signal, so the two
instruments CAN disagree (the consequence is stated below), and `frozen` is not a licence to kill.

**It is NOT `LANE_REAP_LIVE_MIN`** (601 min since `agent-infra#4034`; 125 min since `#2888`), and an
earlier revision of this
paragraph said it was. That window is decided on log **mtime alone**, so it must sit *above* the wall
backstop (10 h since #4034) or a live lane inside one silent tool call reads as dead. This axis is decided on CPU as
well, so its analogue is the **progress** bound; re-pointing it at that mtime window (601 min since agent-infra#4034) would make `frozen`
unreachable on exactly the wedge class it exists to name. **And it sits below the wall clock on
purpose:** `--wall` (`LANE_BACKSTOP_S` = 36000 s since agent-infra#4034, 7200 s before it) is a BACKSTOP, and since `agent-infra#2888` the
progress bound is PRIMARY — it must fire first, otherwise the wall pre-empts it and a lane that is
still working is killed by elapsed time, which is the measured defect #2888 fixes. (That earlier
revision called this ordering a defect and cited stale literals — `lane.sh`'s `3300`, a `--wall`
default of `3300`, and a 1200 s `--idle` bound. `lane.sh` now passes
`run_agent "${LANE_TIMEOUT:-$LANE_BACKSTOP_S}"`.)

**A NEGATIVE DELTA IS A BROKEN READING, NOT A FLAT ONE.** A stable subtree cannot *lose* CPU, so a
negative delta means one of the two reads was incomplete (a child exited between the samples, a
truncated read, a root row that vanished mid-stream). It ABSTAINS (`no-progress-signal-readable`) —
the identical rule `lane-reap.sh` states for its own two-sample CPU gate. Measured with real `ps`: a
silent tool loop spawning short-lived CPU children read -200 cs on 2 of 5 trials; read as "flat", that
freezes a lane that is working.
⛔ **THE SAME RULE COVERS THE LOG AGE.** `age_ms < 0` is a broken reading — the acquisition path
clamps it to `max(0, …)`, so only a caller-supplied `--log-census` row can carry one — and it abstains
as `log-age-unreadable` rather than being read as "less than the freeze window", which published
`working/within-window` for a parked lane whose freeze check could then never fire.


**Stated boundary, not hidden:** `lane-bound.sh` requires TWO CONSECUTIVE CONFIRMING samples before it
will KILL; this axis decides `frozen` on one sample pair plus the mtime age. The two signals therefore
carry different evidence DURATIONS — the log's silence spans the full 45-minute window, the CPU pair
spans 30 s — and `frozen` means "45 minutes of no output AND no CPU in the last 30 seconds", not "45
minutes of no CPU". That is deliberate and it
is safe here for two reasons: `frozen` is **advisory** (no kill path consumes it), and the *duration*
half of the evidence — nothing written for the full 45-minute window — is itself the long confirmation
sample. An unparseable `time=` row anywhere inside the subtree abstains the WHOLE total
(`subtree_cpu_cs` → `None`) rather than shrinking it, because a smaller total is how a busy tree reads
flat.

⛔ **AND THE CONSEQUENCE OF THAT ASYMMETRY, SAID PLAINLY — the two instruments can DISAGREE.**
`lane-bound.sh` resets its own no-progress clock on **EITHER** signal (`_lb_dbytes > 0 ||
_lb_dcpu > TOL_CS`), so a lane whose CPU advanced 10 minutes ago is still *progressing* to the
supervisor for another ~35 minutes; this axis sees a 50-minute-old log, a flat 30 s CPU delta, and
answers `frozen`. **That is not a defect in either tool — they measure different spans — but it does
mean `frozen` is NOT a licence to kill.** Anyone wiring a kill path to it must first close this gap
(by sampling CPU across `LOG_FREEZE_MS` rather than `LOG_WINDOW_MS`), or they will kill a lane the
supervisor still considers alive. `frozen` is a diagnosis for a human and for the re-dispatch
question, and it is the same reason the state is not named `dead`.

### 13.4 The verdict the supervisor already writes

`lane-bound.sh` emits **one** line per lane — to the log, to stdout, and to `--verdict-file`:

```text
[lane-bound] VERDICT verdict=finished|stalled|exceeded-wallclock tag=… pid=… rc=… elapsed=…s
             wall_bound=…s idle_bound=…s silent=…s bytes=… bytes_delta=… cpu_cs=… cpu_delta_cs=…
             tol_cs=… cpu_unreadable=… signal=… log=…
```

Measured 2026-11-03: **nothing under `tools/fleet/` read it.** The evidence for mechanism 2 existed
and the instrument ignored it. `parse_bound_verdict` now parses it (last line wins — the producer
contracts on "one status line" that an operator reads with `tail -1`), and an **unrecognised** verdict
token is *not* adopted: it returns `""` = "no verdict", never "some verdict", because adopting it
would let a future producer's new spelling decide a state this module has never reasoned about.

⛔ **`verdict=finished` IS NOT "the turn completed".** `lane-bound.sh` writes it whenever *no bound
fired*, and it puts the child's **real exit status** in `rc=` on the same line. Measured:
`lane-bound.sh run --log L -- sh -c 'exit 7'` emits `verdict=finished … rc=7` — a **crashed** lane.
Reading that as `finished` is a false PASS over lost work: nobody re-dispatches it. So `finished`
requires `rc=0`, a non-zero numeric `rc` publishes **`no-verdict`** (`bound-finished-rc:<rc>`), and a
verdict whose `rc=` is missing or unparseable **abstains** (`finished-rc-unreadable`) rather than
assuming success.

⛔ **`rc=na` IS NOT COMPLETION EVIDENCE — IT IS THE *ABSENCE* OF EXIT-STATUS EVIDENCE, AND IT MUST BE
CORROBORATED.** `lane-bound.sh` sets `V_RC=na` **unconditionally** in `watch` mode (its own
`V_RC=na` assignment), and `watch` is the mode `spawn-gate.sh`'s `run_agent` uses for **every**
lane/fixer/worker; `run` mode — the only one that puts the child's real status on the bound line —
is never used by the fleet. In `watch` mode a lane that **completed** and a lane that **crashed / was
OOM-killed / died to an external signal** write the *identical*
`verdict=finished rc=na`. Accepting `na` on its own therefore makes the `rc` conjunct **inert for the
axis's entire production population** and publishes `finished` for a crashed lane.

The real status *is* in the same log, one line later, from the caller:
`[timeout] agent pid=<pid> … rc=<n>` (`spawn-gate.sh`'s launcher line). `na` is therefore corroborated against
that line (`parse_runner_line` → `LogRead.runner_rc`):

| bound line | launcher line (`[timeout] agent pid=<same pid> … rc=<n>`) | result |
|---|---|---|
| `rc=0` | `rc=0`, or **absent** | `finished` — `run` mode's own success witness (nothing contradicts it) |
| `rc=0` | `rc=<non-zero>` | **`no-verdict`** (`bound-finished-runner-rc:<n>`) — the CALLER reaped the child and says it did not complete, so the two lines disagree and **completion is not established**. `rc=0` reaches this row only from `run` mode (production is `watch`, where `V_RC=na`), a hand-edited `$log.lanebound`, or a foreign producer — exactly the population where a disagreement must resolve fail-closed |
| `rc=na` | `rc=0` | `finished` — corroborated completion |
| `rc=na` | `rc=<non-zero>` | **`no-verdict`** (`bound-finished-runner-rc:<n>`) — the bound fired nothing, yet the child did NOT complete |
| `rc=na` | **absent** | **`unknown`** (`finished-rc-uncorroborated`) — an abstention, never an assumed success |
| `rc=na` | **present, but naming another incarnation** | **`unknown`** — the witness is not this lane's (`runner-rc-unbound` in `detail`) |
| `rc=na` | **present, but its `pid=` is unusable** (`0x1f`, `?`, empty, over-long) | **`unknown`** — a line EXISTS but names no incarnation (`runner-pid-unreadable` in `detail`), and it is never adopted |
| `rc=na` | **a `[timeout] agent` line with NO `pid=` token at all** (a truncated or garbled write) | **not a launcher report** — it is skipped, so an earlier readable line still corroborates; it never shadows the witness and never claims a pid token existed |
| `rc=na` | the sub-agent COMPLETION WATCHDOG's line — `[task] sub-agent (pid N) completed but did not exit within 15s — killing (completion watchdog — session_end already emitted; reaping post-completion cleanup hang)` (`extensions/builtin-tools/index.ts`, a post-`session_end` cleanup reap, not a mid-work crash) | **absent to this parser, for a different reason**: it carries no `[timeout] agent` marker at all, so it is never a candidate. (An earlier revision of this row quoted that line with a `[timeout] agent` prefix — a shape **no producer writes** — and attributed its skip to the missing `pid=`, which is the wrong guard) |
| `rc=na` | present but its `rc` is **unreadable** (not a 1–3 digit status, e.g. `0x0`, `exit:0`, a runaway token) | **`unknown`** (`finished-rc-uncorroborated`, and `detail` names `runner-rc-unreadable`) — an unreadable status is not a negative fact, and it is **not** the same fact as an absent line |
| `rc=7` | (not consulted) | **`no-verdict`** (`bound-finished-rc:7`) |
| `rc=` **present but unreadable** (`0x0`, a runaway token, …) | (not consulted) | **`unknown`** (`finished-rc-unreadable`, `detail` says the `rc=` was **PRESENT and UNREADABLE**) |
| **no `rc=` at all** | (not consulted) | **`unknown`** (`finished-rc-unreadable`, `detail` says no readable `rc=` was **supplied**) |

⛔ **THE LAUNCHER LINE IS CONSULTED FOR EVERY ACCEPTED `rc=`, NOT ONLY `na`.** An earlier revision
left this table saying `(not consulted)` for `rc=0`, while the `no-verdict` row above it said a
non-zero `rc=` "**on the bound line or on the launcher line**" is `no-verdict`. The two rules differ
exactly when the bound line says `rc=0` and the caller's own line says otherwise, and the code
implemented the narrower one — measured: `LogRead(verdict="finished", rc="0", runner_rc="7")`
returned `finished`, a false PASS of precisely the class this axis exists to remove. Both the code
and this row now follow the fail-closed reading, and T37 pins the disagreement.

`test-gates.sh` already uses `NO-VERDICT` for exactly this shape (a review that ended and produced no
usable verdict), so `no-verdict` reuses that name rather than inventing a parallel one.

**The launcher line is read for EVERY readable log, not only for `rc=na`.** That restriction was a real
false negative for the population that has **no bound at all**: `merge-one.sh`'s reviewer run is its own
plain sleep watchdog which never invokes `lane-bound.sh` (that file says so itself), so it writes
`[timeout] agent … rc=<n>` and **no** `[lane-bound] VERDICT` line — and `merge-one.sh` is named in this
axis's population (§13's first paragraph). Under the `rc=na`-only gate that witness was discarded, and
a reviewer run that had finished sat there as `no-verdict` whose `detail` asserted *"the process ended
and told us nothing"* over a log that plainly said `rc=0`. It now reports what the launcher said, e.g.
`… (the process ended and wrote NO bound verdict; the launcher reported rc=0 — so it did NOT tell us
nothing, but completion stays undecidable without a bound verdict)`. ⛔ **The state stays `no-verdict`:**
without a bound verdict there is no assertion that the bound fired nothing, so a launcher `rc=0` is
EVIDENCE, never a completion — promoting it to `finished` is a separate claim this axis does not make.

⛔ **THE LAST STATUS LINE WINS, EVEN WHEN ITS TOKEN IS UNRECOGNISED.** Keeping the last *recognised*
verdict would adopt a STALE earlier one when a future producer appends `verdict=needs-review` — read
as `finished`, which is the false-PASS class this axis exists to remove. An unrecognised final token
is `("", None)` = no verdict, never "the previous one".

⛔ **AND THE *LINE* IS LOCATED, NOT THE TOKEN.** The rule above is only true if the parser finds the
last `[lane-bound] VERDICT` **marker**; if it instead finds the last *token-matching* line, a final line
whose token it cannot match — uppercase, empty, or spaced (`verdict = stalled`) — simply does not exist,
and an earlier `finished` is silently returned. Measured before the fix: all three shapes returned
`('finished', '0')`. `parse_bound_line` and `parse_bound_pid` share ONE locator (`_last_bound_line`),
so the two parsers cannot disagree about which line is "the line".

**⛔ A VERDICT MUST NAME THE INCARNATION IT DESCRIBES.** The lane log is **appended to**
across dispatches — `lane.sh` writes it with `tee -a` / `>>` and nothing truncates or
prunes it — so an earlier run's `[lane-bound] VERDICT verdict=finished … rc=0` stays in
the 8 KiB tail until new output pushes it out. Adopting that publishes a **previous
dispatch's** outcome as this lane's: a false PASS over work nobody re-dispatches, in the
one state whose whole job is to stop exactly that. (A `--verdict-file` left behind by an
earlier run has the same shape — **and it is bound by the identical rule**, because it is read
FIRST: an unbound file arm made the stale file a false PASS that also *outranked* the fresh,
correctly-bound line in the log's own tail. A dropped file verdict now falls through to the tail.) So the line's own `pid=` is parsed
(`parse_bound_pid` → `LogRead.verdict_line_pid`) and the verdict is adopted only when it
is **this** incarnation:

| the line's `pid=` | binding | result |
|---|---|---|
| equals the queried pid | **adopted by PID EQUALITY — this is NOT an incarnation fence** | the verdict is adopted; a RECYCLED pid can therefore carry a previous dispatch's verdict (see the named residual under this table) |
| inside the queried pid's tree | verified (the ppid chain is walked) — **only while that tree is LIVE**; after it exits the chain is unreadable, so a genuine descendant degrades to `unbound-bound-verdict` → `no-verdict` (an abstention, never a false PASS) | adopted |
| a live pid outside that tree | `stale-bound-verdict` | **dropped** → `no-verdict` |
| a pid that cannot be resolved, **or the `?` "present but unusable" token** | `unbound-bound-verdict` | **dropped** → `no-verdict` |
| absent from the line | `bound-verdict-without-pid` | adopted, and said so |
| (the same five rules apply to `--verdict-file`, and to column 11 of `--log-census`) | | |

`lane-bound.sh` writes **its own** `${PID}`, which in `run` mode is the child it
supervised — not necessarily the tree root a caller asks about — which is why the test is
"equal **or** verified inside the tree" rather than equality. Dropping yields
`no-verdict`, never `finished` and never `dead`: an unverifiable binding over-refuses,
which is the only acceptable direction for this state. §13.6 states the caller-side
consequence: pass the pid `lane-bound.sh` itself supervised when you have it.

⛔ **NAMED RESIDUAL — PID EQUALITY IS NOT AN INCARNATION FENCE.** The first row above is
the WEAKEST arm and it is the one that survives a lane's exit (`_pid_within` returns `None`
once the tree is gone, so only `child == root` remains). It proves the verdict came from a
process with that PID NUMBER, not from THIS dispatch: `lane.sh` appends
(`logs/lane-$N.log`, `tee -a`, never truncated), so a re-dispatched lane leaves the
previous dispatch's `VERDICT … pid=` in the tail, and if the new dispatch draws a recycled
pid and is killed hard (no bound line, no launcher line — an OOM-kill or external SIGKILL of
the kind §13.1 ranks as mechanism 3) the lane publishes **`finished` with work lost and nobody
re-dispatching it**. The surface already holds the one fact that would settle it — the
caller's `--start-seconds` — but it is used only to fence the LIVE `probe`, never the bound
line, and no producer writes an incarnation or a start time onto that line. The launcher's
`pid=`-carrying `[timeout] agent` line does not help: it carries the SAME bare pid and is
consumed only for `runner_rc`. The real fix is an incarnation id (or `pid_start=`) on the
produced line, bound together with the pid — a producer change, filed separately rather
than half-built here. Until then, read this row as *"the same pid number reported it"*, never
as *"this dispatch reported it"*.

The verdict token and the `rc=` are parsed **separately** — the token alone, then that line's head
(everything before ` log=`) scanned for `rc=` with the LAST occurrence winning — because one regex
produced three wrong states: requiring `rc=` inside the match turned a recognised verdict with no
`rc=` into "no verdict" instead of the documented abstention; a greedy match let
`log=/tmp/L-rc=5.log` supply the exit status; and a non-greedy one let an earlier `rc=`-shaped field
(`tag=rc=7`) out-vote the real `rc=`.

**`log_lane_verdict` ALSO validates the token against `BOUND_VERDICTS`**, not only the two parsers: an
unmodelled token from a direct caller yields `no-verdict`, never `dead/bound-verdict:<it>`. Both the
parser and the function filter, so a future reader cannot reach `dead` by constructing a `LogRead` by
hand.

### 13.5 ONE verdict function — where the axis lives and what it is not

The axis is an **evidence field of `evaluate`** (`Evidence.log_read`), exactly like `claim_read`, and
`log_lane_verdict` is reached **only** from `evaluate`. It is **inert when `log_read is None`** (pinned
by T36 and by the mutation that degenerates its `if ev.log_read is not None:` guard), and supplying
`log_read` on a query that ALSO carries session or claim evidence (`sid`, `claim_read`, `candidates`,
`record`, `jsonl_grew`, `jsonl_age_ms`, `tool`, `jsonl_turn`, the tree's `cpu`/`child` slots, the
heartbeat axis's `heartbeat` (§15), and the **failed-read flags** `ps_ok` /
`store_ok`) is **refused by name** (`log-read-on-session-query`) rather than resolved by whichever axis
is checked first — that would be the #1777 B7 defect (an added axis masking other evidence) rebuilt on
a new axis.

⛔ **AN ABSTENTION IS EVIDENCE TOO** (T55). `ps_ok=False` / `store_ok=False` are the session axis
answering `unknown/ps-unreadable` / `unknown/store-unreadable`, so a log read resolving over them
discards that answer — and when the log read is `frozen` it does worse than mask: it **convicts** a
lane on evidence it threw away. The guard listed only *positive* session fields once; the two
failed-read flags are in it for that reason. **T55, not T50**: the #3404 train re-landed this guard
into the code without its test, and the log axis's own T50 is the `LOG_STATES` vocabulary pin — so
the guard was unpinned and deleting it left the suite at `PASS/FAIL=0`. T55 is the re-landed test.

Considered and rejected: a new `tools/fleet/log_liveness.py` (that **is** the second verdict function
the rule forbids), and widening `lane_liveness.py`'s population (§8/§11) to log lanes (its population
and every escalation policy around it are cmux-keyed; a different change with a different blast
radius).

**What this PR does NOT do: change any live lane's disposition.** It changes the instrument. Wiring a
*reader* — the `[cap]` census's per-lane liveness decision is the obvious one — needs a two-sample
window on an every-cycle path, which is a separate design change with its own blast radius; it is
filed as a follow-up rather than bolted on here.

### 13.6 Reading it

```text
liveness.py --log L-x.log --pid 1234 --start-seconds <epoch> [--verdict-file F] [--transcript T]
            [--window-ms N] [--no-sample] [--json]
liveness.py --log-census  < pid\tlog\tsize_delta\tcpu_delta_cs\tverdict\talive\tage_ms\tbytes\ttranscript_grew\trc[\tverdict_pid]
```

`--start-seconds` is the process's start **epoch** (the same field the store's `pidStartSeconds`
carries), and it is not optional in practice: the identity probe is the FENCED `probe` subcommand, so
without a start time every live lane reads `unknown/process-identity-unreadable` (rc 3) rather than a
presence-only guess. **Pass the pid `lane-bound.sh` ITSELF supervised when you have it** (§13.4): in
`run` mode that is the child it supervised, in `watch` mode the `--pid` you gave it — not necessarily
the tree root a caller asks about. Passing anything else does not produce a false answer, it makes the
binding over-refuse (`no-verdict`), which is the only acceptable direction for this state.
`--no-sample` skips the 30 s second reading (deltas then stay `None`, so a fresh
call abstains instead of claiming a state), and `--window-ms` below 1 is REFUSED: a zero-length window
collapses both readings into one instant, making both signals trivially flat, so a live working lane
would read `frozen`.

⛔ **THE CPU TOLERANCE IS A RATE, AND IT SCALES WITH THE WINDOW (T56).** `LOG_CPU_TOL_CS` is quoted
for a `LOG_WINDOW_MS` span, so applying the raw constant at a SHORTER window silently raised the bar:
measured on one CPU burner at one instant, `--window-ms 30000` read `working progress:cpu cpu+2891cs`
while `--window-ms 50` read `frozen no-progress … cpu_delta_cs=9` — a live, working lane convicted at
every window under ~10 s (the break-even is `window <= 0.1 / f` seconds, i.e. 10 s for a lane at 1 %
of a core). The tolerance is now `max(1, cpu_tol_cs * window_ms // LOG_WINDOW_MS)`, which restores the
rate the constant states; a genuinely flat lane still reads `frozen` at every window. `window_ms=` in
the detail is the span **actually sampled** (the tree walk plus the sleep), not the number requested.

⛔ **`--log-census` REFUSES every per-lane flag rather than ignoring it** (`--log`, `--pid`,
`--verdict-file`, `--transcript`, `--start-seconds`, `--json`, `--no-sample`, `--window-ms`, exit 2). Accepting and
dropping one is not harmless: a `--verdict-file` that makes the single-lane arm say `finished` was
ignored, so the census published `no-verdict` for that lane and exited 0 — the §13.1 false-negative
class with no signal that a flag had been discarded.

`--log-census` takes the deltas **from the caller** (`?` = unread, which abstains) because a census
that judged 76 lanes must not sleep 30 s per lane — the caller owns the two samples. Because the
census therefore never measures a sample span of its own, its rows publish `window_ms=?` (the same
"NOT READ" convention as every other unread cell) rather than the module default, and a `?` CPU cell
is reported as `cpu_unreadable=1` — never as `0` beside the `?` that contradicts it. It also takes
**no** `--window-ms`: a flag that cannot change a delta the census does not take is refused with the
other per-lane flags. Both shapes
publish the same states from the same function; there is no state decided at the seam that
`log_lane_verdict` does not decide.

The census row's **10th column is `rc`, and its optional 11th is `verdict_pid`** — the `pid=` on the
line the verdict came from. Without it the census was the fail-open door for the very class the
binding exists to close: a caller that had just parsed `verdict=finished` out of an APPENDED log could
hand the token over and have a previous dispatch's outcome published on the surface §13.5 names as the
fleet reader's home. A row whose `verdict_pid` does not resolve inside the queried tree is dropped to
`no-verdict` exactly as in `gather_log_lane`.

⛔ **"COLUMN ABSENT" AND "COLUMN PRESENT BUT UNREADABLE" ARE DIFFERENT FACTS.** The adopting arm is
reserved for a **10-column** row; a row that *has* column 11 but whose value is unusable — `?` (the
census's own documented "NOT READ" token), a non-numeric token, or an over-long one — is dropped, not
adopted. Collapsing the two published a previous dispatch's `finished` while `gather_log_lane` dropped
the identical token.

⛔ **AN IMPLAUSIBLE NUMBER IS NOT A READING.** The census's numeric columns (`size_delta`,
`cpu_delta_cs`, `age_ms`, `bytes`) are bounded at decode (10 digits). `int()` accepts a 40-digit
cell happily, so an out-of-range value used to become a STATE — `size_delta=9…` published
`working/progress:bytes`, a 40-digit `age_ms` published `frozen/no-progress` — and was interpolated
whole. An implausible value now reads as NOT READ and abstains, exactly like an unread one.

⛔ **AN UNREADABLE `rc` IS NOT A NEGATIVE FACT — ON EVERY SURFACE, FROM ONE DOOR.** The `rc` token is
an exit *status*: a 1–10 digit number, or `na`. Anything else (`0x0`, `exit:0`, a non-ASCII digit, or a
runaway token) is **not read**, and `rc` becomes `None` → `finished-rc-unreadable` → `unknown`. The
bound line's own `rc=` applies this in its parser (a bounded `[0-9]{1,10}|na` match), and
`log_lane_verdict` applies it again for every `LogRead` a caller builds directly — which is what covers
the census's 10th column, where an unreadable token used to publish
`no-verdict/bound-finished-rc:0x0`, the positive claim "the child did NOT complete" from nothing
readable. The allow-list is deliberately **not** re-implemented at the census seam: a second copy would
be a second definition of one rule (and would mask its own mutation, since either copy alone produces
the same observable state). A runaway token was also interpolated whole into `reason`; it is not read,
so it never is.

⛔ **A CENSUS `rc=na` ROW IS `unknown`, NOT `finished`.** The census carries no launcher line, so it has
no corroboration for `na` (see §13.4) — and an uncorroborated `na` cannot witness completion.

Regression contract: `python3 tools/fleet/liveness.test.py` (57 tests) and
`python3 tools/fleet/liveness.test.py --mutations` (110 mutations, each of which must make its paired
test RED). T32–T38 are the log axis's VERDICT; T39–T42 are its ACQUISITION (`_cpu_time_cs` /
`subtree_cpu_cs` over both platforms' `ps` spellings, `gather_log_lane`'s every failure path, and the
`--log-census` decoder); T43–T54 are the 2026-11-04 binding / corroboration / abstention rounds;
T55 is the masking-abstention guard re-landed after the #3404 train merge dropped its test;
T56 is the CPU tolerance pinned as a RATE across `--window-ms` (a short window froze a working
lane); T57 pins every conjunct of the masking refusal ALONE, because T36 exercised them only in
aggregate and eight of the ten could be deleted with the suite still green. Their paired mutations re-introduce the exact pre-fix behaviours — the
dropped progress veto, the exited process falling into the freeze ladder, the missing window, the
absent log as a death witness, the log axis masking a session query, every bound verdict reading
`finished`, the dropped `rc` conjunct, the `or`-conjunct turned back into `and`, the dropped
fractional seconds, a skipped unparseable CPU row, the census's loose `alive` decode, the census's
unfiltered verdict token, a `?` CPU channel counting as read, the inverted sample delta, a
non-regular file read as a readable log, a negative CPU delta read as flat, an unvalidated verdict
token reaching `dead`, an `rc=` swallowed from `log=`, the census asserting a log is readable, a
verdict adopted from an earlier dispatch's line, an UNBOUND `--verdict-file`, a dropped file verdict
blocking the lane's own log line, a drop reason clobbering the absence it should accompany, and a
census that ignores `verdict_pid`.

---

## 14. What liveness does NOT answer — host media devices (#2249)

Liveness answers *"is this lane alive?"*. It does **not** answer *"does this lane's
child own the host's camera or microphone?"* — and those are different questions. A
lane can be `running-quiet`, reporting progress, and still make the owner's machine
unable to take a call. That happened on 2026-10-21: a lane's `npm exec electron .`
held `AVCaptureDevice`, Meet said the camera was "in use", and the app **relaunched
itself every time it was killed** because the lane behind it was still alive.

**The rule: kill the LANE, not the app.** Killing the app frees the device for
~15 seconds and then it is back. Only the lane's process tree stops it.

**The fallback when no read can say who holds the device:** the macOS *privileged
app list* —
`osascript -e 'tell application "System Events" to get name of every process whose background only is false'`
— because `ps | grep electron` does not match an Electron app's argv
(`…/Electron.app/Contents/MacOS/Electron`). That was the only read that identified the
holder. It needs Automation (TCC) permission, which a headless lane cannot grant, so
the verb reports the denial rather than an empty list.

Two artifacts, both shipped by #2249:

| surface | answers |
|---|---|
| `scripts/orchestrator-harness/media-holders.sh` | *who holds the camera/mic now* — `HELD-BY` / `FREE` / `ABSENT` / `UNVERIFIABLE(<why>)`, exit `2` for cannot-verify. `--apps` is the fallback list; `--ancestry <pid>` walks to the LANE root (acquisition only — it pronounces no liveness verdict, deliberately) |
| `extensions/gui-device-guard/` | records every host GUI-app launch by an unattended run (`~/.pi/agent/state/host-app-launches.jsonl`) and refuses a media-capturing launch that did not ask for a fake device |

⛔ The abstention rule of §4 applies verbatim here: a partial `/proc` census is
`UNVERIFIABLE`, never `FREE`. "I cannot tell you who holds the camera" is an
acceptable answer; silence, and a guess, are not.

Full runbook, evidence table and the six diagnostic rounds:
[`media-devices.md`](media-devices.md).

---

## 15. The task child's OWN action — `tool_age_max`, two samples or nothing (#4106)

§0a separates `not-started` from `wedged`; this section answers the question a reader holding a
`task_status` row actually has: **did this child's current action finish?**

Neither of the session signals can answer it. A child's `edit` tool writes files **in-process**, so
"no child process" is the expected shape of thinking-then-writing; and a running test suite, or a
child that has already **committed** and kept working, produces no file change at all. #3987 called
**one** working child `wedged` **three times** on exactly those three readings, in one session.

The signal that does answer it is the child's own `tool_age_max` — how long its oldest in-flight
tool call has been open (`extensions/task-heartbeat.ts`, surfaced by `task_status` as
`heartbeat.tool_age_max_ms`). **One reading of it is not evidence in either direction:** 116 minutes
means *still running* if the previous reading was 90 minutes and *just started* if it was 130. The
discriminator is the **change between two samples**.

| two samples (the last pair) | verdict | why |
|---|---|---|
| the last sample says **no call in flight** (`tools=0` / `"tools_in_flight": 0`) | `running-quiet` / `tool-age-no-call-open` | the age is a **stale maximum**, not an open call: the parent does not reset `toolAgeMaxMs` at `tool_end` and is safe only because its own clause requires `toolsInFlight > 0` (`extensions/builtin-tools/index.ts:2765-2772`) |
| the age **drops** (6,961,576 → 18,052) | `running-quiet` / `tool-age-reset` | the call that was open ENDED and the child moved on — positive liveness evidence |
| no drop, and the age is **past** the watchdog's age backstop | `wedged` / `tool-age-open-stable` | the SAME call is still open past the point at which the watchdog itself would cut it |
| no drop, still **under** the backstop | `unknown` / `tool-age-open-pending` | pending, not a stall: a long tool call is what a working child looks like |
| **one** sample | `unknown` / `tool-age-single-sample` | "still running" and "just started" are the same number |
| nothing readable | `unknown` / `heartbeat-unreadable` | an absent reading is not a reading of zero |

⛔ **AND THE SOURCE MUST BE FRESH, LIVE AND SINGLE-DISPATCH BEFORE ANY AGE IS BELIEVED.** The axis
reads a FILE, so believing it about *now* needs three facts the numbers themselves cannot carry —
each of the three was measured producing a wrong state before it was gated:

| the source's own fact | verdict | what it stops |
|---|---|---|
| it carries the run's **end** — the child's `[task-heartbeat] session_end` marker, or a `task_status` view saying `"session_ended": true` / `"alive": false` | `unknown` / `heartbeat-session-ended` | `wedged` for a run whose own bytes said it was **over** (a finished run's tool age is history) |
| its **mtime age** is past the watchdog's own heartbeat bound (`HEARTBEAT_TIMEOUT_MS`, 30 min) | `unknown` / `heartbeat-stale` | `running-quiet` rc 0 from a **29-day-old** log of a long-gone child — a reading of something that stopped emitting |
| it carries markers from **several** `nonce=` values and the caller named none | `unknown` / `heartbeat-ambiguous-nonce` | one appended `nonce=FORGED … tool_age_max_ms=0` line flipping `wedged` → `running-quiet` (a forged life sign on the child's inherited fd 2 — the case `task-heartbeat.ts` puts the nonce there for) |

**Every read also needs an AGE, or it does not decide.** A file's age is its mtime;
`--source-age-ms` overrides it (a log **copied** off a cell has the copy's mtime, not the child's
last emission), and a **pipe** has no mtime at all — so `--heartbeat -` requires `--source-age-ms`
and is an abstention naming the flag without it. An unknown age used to skip the gate silently,
which is how a 29-day-old log piped in published `running-quiet` rc 0.

⛔ **The same flag arms the gate on the STATED-PAIR door (`--tool-age-ms`) — a number on a command
line has no mtime, so the caller's statement is the only age that shape can carry.** Accepting it
there and discarding it was measured: `--tool-age-ms 6961576 --tool-age-ms 18052 --source-age-ms
2592000000` (29 days) published `running-quiet` rc 0 for readings the caller had just said were old
— the freshness gate requestable and never armable, which is precisely the inert-flag failure
`--nonce` is refused for. Stating the age ARMS the gate: stale ⇒ `unknown` / `heartbeat-stale` rc 3,
fresh ⇒ the pair decides as usual. On a `--sid` query it is a **usage error** (`rc 2`), refused by
name like `--nonce`: the session ladder never reads a heartbeat source, so honouring it there is
impossible and accepting it would claim it was.

`--nonce <n>` is that fence, honoured rather than re-invented: **every** line is fenced once a
nonce is given, not only marker-shaped ones (the reverse does not hold: only `[task-heartbeat]`
lines are SCANNED for the nonce, so a child that merely prints a `nonce=` token in its own output
does not make its log look like several dispatches) — the capture log is raw stdout+stderr
(`extensions/shared/task-runs.ts:83`), so a `task_status`-shaped line is exactly what a forged
append would look like (measured: `samples=18000000,18010000,3,4`, `running-quiet` rc 0). Without
`--nonce` the source is **unfenced** and trusted — which is right for a log you own and wrong for a
file another writer can append to, so pass the nonce whenever that is possible. A nonce that matches
nothing is `heartbeat-unreadable`, never an empty read.

⛔ **The fence drops nonce-less TERMINAL facts as well, and the primary end marker is why that is
safe.** A `task_status` line names no dispatch, so a `--nonce` read drops its `"alive": false` /
`"session_ended": true` with the rest — on a source mixing the two shapes the JSON terminal gate can
go dark and a finished run's frozen age can decide. That is **deliberately not relaxed**: the same
looseness in the other direction lets one appended `"session_ended": true` turn a *wedged* lane into
a finished one, which is the false PASS over lost work this axis exists to remove. It stays safe
because every real capture log carries the marker that **does** show the nonce — measured over the
1,416 logs in `~/.pi/agent/task-runs/` on this box, 1,369 carry `[task-heartbeat] session_end` and
**all 1,369 carry `nonce=`**. Passing `--nonce` is the caller asserting "only this dispatch's markers
count", so a different dispatch's JSON view is precisely what must not decide.

The end marker is recognised only as a LINE that **is** the marker
(`^[task-heartbeat] session_end`), because the same log carries the child's raw stdout: a child that
prints the words (a child editing `extensions/task-heartbeat.ts`, a child quoting this document) must
not abstain its own diagnosis.

The bound is **cited, not invented**: `tool_stall_ms()` (the watchdog's `tool-stall` age backstop,
4 h at the 6 h cap; `tool_veto_expired`), compared with the same strict `>`. Both pairs in the
#3987 sequence — `6,961,576 → 18,052` and `18,052 → 0` — are **drops**, so that lane reads
`tool-age-reset`; the 116-minute reading alone is what was read as a stall, and one sample can only
ever be `tool-age-single-sample`. A pair that genuinely sits open under the backstop is
`6,961,576 → 7,100,000` ⇒ `tool-age-open-pending`.

```bash
# the pair is the evidence, so the flag REPEATS (one flag holding one reading would make the
# pre-fix error the only expressible query)
python3 tools/fleet/liveness.py --tool-age-ms 6961576 --tool-age-ms 18052
python3 tools/fleet/liveness.py --tool-age-ms 6961576          # rc 3: tool-age-single-sample

# …or point it at the child's own log. ONE pattern reads the three shapes the fleet really writes:
# the `[task-heartbeat] tick … tool_age_max_ms=` marker, the `task_status` JSON
# ("tool_age_max_ms": N), and the watchdog's `Alive state: … toolAgeMaxMs=`.
python3 tools/fleet/liveness.py --heartbeat ~/.pi/agent/task-runs/<run_id>.log

# ⛔ ONE `task_status` DUMP IS ONE SAMPLE, so a single view CANNOT answer (§15's table, row 5):
#    it reads `unknown tool-age-single-sample`, rc 3. Two polls in one file do.
cat status1.json status2.json > both.json
python3 tools/fleet/liveness.py --heartbeat both.json

# …and, when the source may carry more than one dispatch's markers, the fleet's own fence. Given a
# nonce, a line that cannot show it is DROPPED — marker-shaped or not.
python3 tools/fleet/liveness.py --heartbeat <run_id>.log --nonce <TASK_HEARTBEAT_NONCE>

# ⛔ THE `Alive state:` SHAPE CARRIES NO FENCE, so point it at ONE child's line (or two polls of
#    one). Nothing on that line names the dispatch, so a parent/watchdog log holding two children's
#    renders is read as one series and the LAST PAIR combines two children — measured 2026-11-17:
#    two `Alive state:` lines, pids 111 and 222, 18,000,000 then 18,001,000 ⇒ `wedged /
#    tool-age-open-stable`, a false wedge from two different children. The marker shape does not
#    have this hole (`--nonce`), and a JSON poll carries its dispatch's fields.

# A PIPE has no mtime, so it must be told its age (`--heartbeat-json` is an accepted alias):
cat <run_id>.log | python3 tools/fleet/liveness.py --heartbeat - --source-age-ms 12000

# A STATED PAIR has no mtime either — the same flag arms the freshness gate on that door (a copied
# log's numbers are history). Stale ⇒ `unknown heartbeat-stale` rc 3; fresh ⇒ the pair decides:
python3 tools/fleet/liveness.py --tool-age-ms 6961576 --tool-age-ms 18052 \
    --source-age-ms 2592000000        # 29 days old ⇒ rc 3, NOT a published state
python3 tools/fleet/liveness.py --tool-age-ms 6961576 --tool-age-ms 18052 \
    --source-age-ms 12000             # rc 0, running-quiet/tool-age-reset
python3 tools/fleet/liveness.py --source-age-ms 12000 --sid <session-id>   # rc 2: never applies
```

A **two-axis query is a usage error (rc `2`)**, not an abstention: `--sid` together with a heartbeat
source can never be answered by this axis, and rc `3` would tell a caller to retry it.

⛔ **ONE AXIS PER QUERY.** The heartbeat is an evidence field of `evaluate`
(`Evidence.heartbeat`), reached from nowhere else, and it is **refused by name**
(`heartbeat-on-session-query`) when the query also carries session, claim, CPU or child evidence —
the same rule the log axis follows (§13.5), because an added axis that resolves such a query
DISCARDS what the query carried (#1777 B7). The refusal is symmetric: a log query that also carries
a heartbeat is refused by the log arm. A caller with both questions asks them separately.

**What this does NOT do: change any live lane's disposition, and feed itself.** It adds the input
and the two-sample rule; wiring a *reader* that polls `task_status` twice and hands the pair in is a
separate change (the same boundary §13.5 states for the log axis), and `lane_liveness.py`'s
population does not consult heartbeats today. Declared, not silently assumed: a lane is still read
by the scheduled report exactly as it was before this input existed.


## Bounded MCP liveness probes (agent-infra#4699)

`tools/fleet/liveness.py` exposes `default_probe_timeout()`: 3.0 s by default, overridden to any
positive finite number by `PI_PID_IDENTITY_TIMEOUT_S`. Every `probe_pid`/`probe_argv`/`argv_candidates`
call is bounded by it, and a timeout returns `ProbeResult(2, "unknown", "probe-launch-failed:<Exc>")`
which maps to `unreadable`/abstention — never `absent`, `zombie` or `dead`. `gather(..., deadline=...)`
shares a caller's monotonic deadline: probes get `min(default_probe_timeout(), remaining)` and an
exhausted budget skips the subprocess and sets `ps_ok=False` so `evaluate` abstains (`unknown`).

The orchestrator MCP liveness axis applies these bounds as one **work** deadline per tool call:
`LIVENESS_BUDGET_S = 8.0` covers `lane-status.py --json --sample 2` (`fleet_rows`, timeout capped at
8 s and skipped when no budget remains) plus all per-row probes and child `gather` calls. A timed-out
subprocess can add up to `RUN_TEARDOWN_ALLOWANCE_S = 30.0` s of kill/drain teardown, so the documented
worst-case wall for a stalled `fleet_rows` is budget + allowance. Registry rows whose state is
`DONE`, `FAILED` or `EXPIRED` are **terminal/archived**: the MCP spawns zero process probes for them
(including `tree: true`, checked before the fleet-sample branch) and their `evidence_source.process`
names the skip (`observed: "skipped"` with the existing pid-present dict keys; the pid-less terminal
row keeps the string shape). Terminal rows leave `verdict: null`; recursive child skips use the
existing `unknown` state vocabulary.

Independently, `mcp-servers/orchestrator/server.py` dispatches known MCP `tools/call` requests on
daemon workers with a per-tool deadline (`ORCH_MCP_TOOL_DEADLINE_S`, default 1035 s, clamped to 2×;
the default covers `_box_exec`'s two sequential channel calls + `_resolve_box` + teardown allowances,
with unbounded multi-item loops in `_closure_audit`, `fleet.census` and `claim.check`'s saved-work
lookup documented as residuals where the outer deadline is a safety net). Mutation tools serialize on
a deadline-bounded write lock; cancellation is atomic with starting execution; all stdout writes go
through one emitter so one slow tool cannot wedge subsequent MCP calls.
