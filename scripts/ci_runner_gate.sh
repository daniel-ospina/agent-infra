#!/usr/bin/env bash
# ci_runner_gate.sh — route CI to GitHub-hosted runners, fall back to the local pool
# when GitHub-hosted is unhealthy, and notify on a transition (rate-limited).
#
# WHY THIS EXISTS
#   The self-hosted pool (`pi-runner-vm-*`) originally advertised the `ubuntu-latest`
#   label, so the 77 `runs-on: ubuntu-latest` jobs in daniel-ospina/tortoise raced
#   between GitHub-hosted and this Mac — and jobs landing here compete with the pi
#   fleet and the Tortoise graph (a local pytest run crashed FalkorDB at
#   src/reply.rs:655, 178 restarts, 2026-10-12).
#
#   The pool's CUSTOM label is now `self-hosted-arm64` (distinct), so `ubuntu-latest`
#   resolves to GitHub-hosted ONLY and CI runs on GitHub "where possible". This script
#   is the FALLBACK: when GitHub-hosted is unhealthy it re-adds `ubuntu-latest` to the
#   pool so the same workflows can land locally instead of queueing forever.
#
# ⛔ THE FALLBACK-ONLY DECISION ABOVE IS AMENDED ON ITS TIMING LEG — deliberately, by owner ruling
#   (daniel-ospina/tortoise#9878 — the issue that OWNS the fallback-only decision — 2026-11-02), and
#   NOT by an accident of tidying. One consistent reading, because the marker below cites two
#   artefacts and a reader must not have to guess which decided what: THE RULE BEING OVERRIDDEN IS
#   THIS HEADER'S OWN fallback-only timing clause ("the pool is offered only while GitHub-hosted is
#   unhealthy"); `#2327` — cited in the marker below, and the issue that constrained WHICH LABEL each
#   runner may carry — left `WHEN` untouched. The ruling below moves `WHEN`, so it is recorded as an
#   override rather than absorbed silently:
#     OVERRIDES: the fallback-only timing rule (#2327 owns WHICH LABEL; this header owns WHEN) — the
#       pool is offered only while
#       GitHub-hosted is unhealthy — because the owner has ruled the pool is capacity BEYOND the
#       40-job hosted cap (self-hosted jobs do not consume it), so a queue depth that observably
#       stalls work, not an outage, is the correct trigger. The incident that rule protected against
#       (fleet/FalkorDB contention, `src/reply.rs:655`, 178 restarts, 2026-10-12) is bounded instead
#       by the capped arm below and by the memory floor, not by withholding the pool.
#   The arch fix below changes WHICH LABEL each runner accepts. When the pool gained a second
#   architecture the marker became per-runner (`self-hosted-arm64` / `self-hosted-x64`), because
#   one pool-wide body deleted the x86 marker and the capacity silently stopped matching jobs.
#   The invariant the label code holds: A RUNNER'S LABELS MUST DESCRIBE THAT RUNNER, NOT THE POOL
#   IT JOINED FIRST.
#
# WHY IT RUNS OUTSIDE ACTIONS
#   If GitHub Actions itself is degraded, anything scheduled INSIDE Actions is dead
#   exactly when it is needed. This runs from launchd on the Mac. It only helps for
#   GitHub-hosted CAPACITY/queue problems — a full Actions control-plane outage also
#   disables self-hosted job dispatch (GitHub's scheduler is the same one).
#
# THE CAPACITY INSTRUMENT (agent-infra#2904 · #2897 · #2931)
#   This script is also the fleet's only CAPACITY instrument for the self-hosted pool, and it used
#   to report a COUNT of registrations. A count cannot tell `online-idle` from `online-busy` from
#   `registered-but-offline`, so the fleet read 9 busy runners while 7 were idle, and read
#   "healthy" while running at 2 of 8. The census below reads `status` and `busy` PER RUNNER and
#   says which of the three states each runner is in, and which of them can accept the queue's own
#   demand (`jobs[].labels`, readable without admin).
#
# ⛔ THE TOKEN IS NEVER WIDENED TO MAKE A GATE WORK (the constraint this fix is built on). The fleet
#   token is `gist, read:org, repo, workflow`; on the cell boxes the runner inventory answers
#   `403 Resource not accessible by personal access token`, and the billing endpoint answers 404
#   without `user` scope. Each unreadable endpoint therefore gets exactly one of two answers:
#     * the MODE question has a readable substitute — recent jobs' `runner_group_name`, which
#       `actions:read` DOES expose — so an inventory-blind box still knows who is serving;
#     * the CAPACITY question has no substitute, so it becomes `capacity=unknown` and the pass is
#       REFUSED (exit 2) with the missing capability and the 403 body named, plus an alarm.
#   A gate that cannot see capacity may not certify it. UNKNOWN is a verdict; "green" is a guess,
#   and guessing green is the whole defect: nothing pages, nothing reddens, and a human rediscovers
#   the shortage by hand every few hours.
#
# USAGE
#   ci_runner_gate.sh            # evaluate + act + notify
#   ci_runner_gate.sh --dry-run  # evaluate and report, change nothing
#   ci_runner_gate.sh --status   # print mode + capacity census, exit 0 (2 when either is unmeasured)
#
# EXIT: 0 ok · 1 usage · 2 could-not-measure / could-not-act. On exit 2 NO mode DECISION is taken
# (the pool is neither engaged nor released on a value that was not read), and since #4085's second leg
# a pass that could not measure the QUEUE'S DEMAND CONVERGES the pool to the mode the state file records
# WHERE THE POOL DIFFERS FROM IT — a repair of an earlier pass's decision, never a new one. That is ONE
# narrow arm of several: with nothing recorded, with the pool already in that mode, with an empty managed
# set, when the write does not land, and on a re-read that does not answer, the pass changes nothing (or
# says exactly what it did change) and names it in BOTH the log and the verdict. No count is stated here
# on purpose — the arm list is the rc 3 block in `main`, and a number in this header has already drifted
# once (#4085 review P3).

#
# OUTPUT A SCHEDULER CAN BRANCH ON: `$STATE_DIR/ci-runner-gate.verdict`, one `key=value` line per
# run — `verdict=`, `capacity=`, the per-runner counts, `capability=`, `reason=` (last). The mode
# file (`ci-runner-gate.state`) keeps its single-word shape, so existing readers are unaffected.
set -uo pipefail

REPO="${CI_GATE_REPO:-daniel-ospina/tortoise}"
STATE_DIR="${CI_GATE_STATE_DIR:-$HOME/.pi/agent/state}"
STATE_FILE="$STATE_DIR/ci-runner-gate.state"
VERDICT_FILE="$STATE_DIR/ci-runner-gate.verdict"
LOG_FILE="$STATE_DIR/ci-runner-gate.log"
# ⛔ THE THREE DECISION KEYS A NON-DECIDING PASS REPORTS AS `unmeasured` (review P3, #3002 P2's rule:
# `missing != unmeasured`). `write_verdict` always emits `held=`/`streak=`/`engagement_lost=` — they are
# the ones a scheduler reads to answer "is the gate holding, and has engagement been lost?" — so a
# strict parser must never see them ABSENT on a pass that took no hold decision and read no durability.
# `0` would be a number that pass never measured. ONE literal, referenced by every non-deciding writer:
# the blind writer was fixed first and the two `could not measure` writers still omitted these keys
# while their own comment claimed "same keys, same order, in both writers" — duplication is how a key
# set drifts, so the text lives here and nowhere else.
VERDICT_NO_DECISION_KV="held=unmeasured streak=unmeasured engagement_lost=unmeasured"
# ⛔ gh ITSELF WRITES DIAGNOSTICS TO STDERR, AND THIS SCRIPT READS gh's OUTPUT AS VALUES (agent-infra#2897,
# measured on this box). A wrapper on PATH printed
#   `gh-gate: the gate mutex is unavailable (lock_acquire spent 2000ms) — running this call UNGATED (announced)`
# on stderr while the call SUCCEEDED. Captured with `2>&1` — the pre-existing shape — that line joins the
# numeric read, the count fails its shape check, and the mode resolves `unknown`; against the CENSUS it
# is worse, because a non-row line reads as an unreadable inventory and raises a FALSE blind alarm. A
# diagnostic is not a measurement: stdout is read as data, stderr goes here and is quoted only when the
# call FAILED.
GH_ERR="$STATE_DIR/ci-runner-gate.gh.err"
# queued runs = GitHub-hosted backlog. 60 -> 10: OWNER RULING, 2026-11-02 (daniel-ospina/tortoise#9878).
# The number is a TRIGGER, not a target. At the shipped 60 the pool stayed shut through a 46-run
# queue whose head had waited 6,355 s (measured 2026-11-02T03:57Z), and the repo's own 21-sample
# reading shows the queue head at 3,943-12,583 s old WHILE hosted served 2..14 runs — so a depth
# that observably stalls work is an order of magnitude below 60, and the reason 60 was chosen
# ("not a stampede") no longer holds once the arm is capped: what lands on the pool is bounded by
# FALLBACK_ARM_MAX, so queue length alone no longer decides how much contention a fallback creates.
QUEUE_THRESHOLD="${CI_GATE_QUEUE_THRESHOLD:-10}"
# The runs endpoint's maximum page size, and therefore the deepest queue one read can measure. The
# throughput leg's age is only the HEAD's age when the page held the WHOLE queue; a saturated page
# turns it into a lower bound (review P2 — see the saturated-page refusal inside `evaluate`).
QUEUE_PAGE=100
# ⛔ THE CANDIDATE LIST MUST COVER THE QUEUE (agent-infra#4113). The runs endpoint is NEWEST-FIRST, so
# one page is the NEWEST $QUEUE_PAGE queued runs — not the queue. Measured on daniel-ospina/tortoise
# 2026-11-17T11:16Z: 201 runs queued, the oldest row of page 1 was 2026-11-11T20:47Z, and the queue's
# genuinely oldest demanding run (42064937107, 2026-11-05T16:29Z, 1 of its 22 jobs queued) was on
# page 2 and therefore INVISIBLE to the walk. The walk's question is "which queued run is the
# OLDEST with a queued job", and it cannot be answered from the newest page. Reading the extra pages
# costs one list call per $QUEUE_PAGE runs (2 for the queue above) and the length leg's own threshold
# bounds how much of it can ever matter, so the read is cheap; the bound below exists only so a
# pathological queue cannot turn one pass into an unbounded walk.
QUEUE_MAX_PAGES="${CI_GATE_QUEUE_READ_MAX_PAGES:-5}"
# ⛔ THE GHOST LEDGER (agent-infra#4113) — WHY THE SCAN BOUND CANNOT SIMPLY BE RAISED AGAIN.
# `QUEUE_HEAD_SCAN_MAX` bounds READS PER PASS, but the population it must walk is PERMANENT and
# MONOTONICALLY GROWING: GitHub keeps a run whose jobs were never created in `status=queued` forever
# (such a run cannot be cancelled — 409 — or deleted, and it can never occupy a runner, so no pass
# will ever clear it). Measured 2026-11-17: 43 consecutive passes each proved the 25 oldest of a
# ~190-deep queue were ghosts and then refused, so `mode=local` was pinned from 2026-11-06T01:30Z on
# — the gate could not reach a verdict in either direction, and the pool stayed armed on a repo whose
# hosted runners were demonstrably serving (in_progress=7). The bound was already raised once for
# this exact reason (5 -> 25, agent-infra#3995, landed 2026-11-11) and the population outgrew it
# within six days: a raise is an EXPIRY DATE, not a fix, because any fixed count over a growing
# population is exceeded eventually by construction.
# So the proof is REMEMBERED: a run that a readable jobs read showed to have ZERO JOBS AT ALL — and
# that was already older than GHOST_TRUST_AFTER_S when it was read — is a ghost for good, and the next
# pass discounts it without a read. The bound then bounds API cost (reads per pass) instead of bounding
# how much of the queue the gate can ever see, and the walk completes CUMULATIVELY: a 200-deep ghost
# population resolves in ceil(200/25) passes instead of never.
# ⛔ THE TWO CONDITIONS ARE THE SOUNDNESS ARGUMENT, NOT DECORATION. (a) ZERO TOTAL JOBS, not merely
# "no job in `queued` status": a run whose jobs exist but are `waiting` (concurrency group, environment
# approval) or executing is TIME-LOCAL evidence — it can become demand later, so it is re-read on every
# pass and never remembered. (b) AN AGE FLOOR, for the case where the run's jobs have not been created
# yet at all: GitHub creates a run's jobs progressively, and the #2344 comment in this file records
# 8-11 h old runs whose job set was still filling in.
# ⛔ (a) AND (b) ARE NOT REDUNDANT, AND THE DIFFERENCE IS EXACTLY THE #2344 MEASUREMENT (agent-infra#4113
# review, P1). The 8-11 h population the #2344 comment names had ZERO QUEUED jobs, not zero TOTAL jobs —
# those runs' job sets were fully created. They are excluded here by (a), which is the strict predicate,
# and NO age rule could separate them (the #2344 comment says so). The age floor exists only for the
# narrower case (a) cannot express: a run created minutes ago whose job set is still being created, where
# "zero jobs so far" really can become "jobs" a moment later. One hour is far past that window (jobs
# appear within seconds-to-minutes of a run's creation) while remaining well below the multi-day ages of
# the population actually measured live: the ghosts on the pinned repo were created 2026-11-05…11-11, read
# on 2026-11-17.
# ⛔ AND THE PROOF EXPIRES, WHICH IS WHAT MAKES THE 8-11 h AMBIGUITY NOT LOAD-BEARING (agent-infra#4113
# cycle 2, P1 — an earlier draft left two paragraphs that disagreed about it, one of which would have made
# a 3600 s floor unsatisfiable). Whichever reading of that note holds, an entry is re-read within
# GHOST_REPROVE_AFTER_S, which is set ABOVE 11 h, so a job set that is still filling in is re-read after
# the window closes instead of being trusted for the life of the queue.
# ⛔ THE FAIL-OPEN DIRECTION THIS MUST NEVER TAKE: discounting a run that could still become demand
# would understate `queued_demanding` and certify "nothing is waiting" over a real stall — the exact
# defect #2344 exists to remove, one cache layer down. Hence: an UNREADABLE ledger is discarded whole
# (never partially trusted), an unreadable jobs read remembers nothing, and an entry is dropped the
# moment the run leaves the queued candidates.
# ⛔ AND A PROOF EXPIRES (agent-infra#4113 review cycle 2, P0 — measured). A reading is a fact about ONE
# MOMENT, and a run can gain jobs WHILE STAYING `queued` (a progressive job set finishing, a new
# attempt), so "it never leaves the queue" does NOT invalidate the entry. Without an expiry the entry is
# re-written on every pass, the run is never re-read, and the gate certifies "nothing is waiting" over
# live demand and STRIPS the pool — reproduced: pass 1 sees `.jobs: []`, pass 2 answers a queued job for
# the same run, and the pass logged `ghost_cached=1`, `jobs reads: 0`, `nothing is waiting for a runner`.
# So every entry carries the EPOCH AT WHICH IT WAS PROVEN, a hit does NOT refresh it, and an entry older
# than GHOST_REPROVE_AFTER_S is dropped at load — i.e. re-read and re-proven by this pass. The staleness
# of a discount is therefore bounded by that interval instead of by GitHub's behaviour.
GHOST_LEDGER_FILE="$STATE_DIR/ci-runner-gate.ghosts"
# 3600 s is a floor on TRUST only: a younger ghost is re-read, which costs a read and never costs a
# claim. It is NOT what excludes the 8-11 h population the #2344 comment cites — those runs had zero
# QUEUED jobs, not zero TOTAL jobs, and are excluded by the zero-total predicate itself (see above).
GHOST_TRUST_AFTER_S="${CI_GATE_GHOST_TRUST_AFTER_S:-3600}"
# ⛔ HOW LONG A PROOF IS TRUSTED (agent-infra#4113 cycle 2, P0). 43200 s = 12 h — ABOVE the widest
# progressive-creation reading anywhere in this file (the #2344 comment's 8-11 h runs), so under EITHER
# reading of that measurement a re-prove happens before a job set could still be filling in — and it also
# bounds the cost: a proven population of a few hundred ghosts costs a handful of re-reads per DAY.
# 0 is allowed and means "never trust a remembered proof", i.e. exactly the pre-ledger behaviour
# (every pass re-reads): safe, just expensive. It is NOT refused like the other zeros, because here the
# zero is the fail-CLOSED end of the scale, not a disarmed bound.
GHOST_REPROVE_AFTER_S="${CI_GATE_GHOST_REPROVE_AFTER_S:-43200}"
#   (12 h: above the 11 h progressive-creation reading, and ~18x the 40 min a 200-deep population needs to
#    be swept at the shipped 25-read budget and 5 min cadence — a sweep must finish well inside the
#   interval, or expired entries would keep restarting it and the walk could never certify anything.)
# ⛔ HOW MANY QUEUED RUNS THE HEAD SCAN MAY READ (agent-infra#2344), and why a bound is enough.
# A run in `status=queued` is NOT evidence that anything is waiting for a runner. GitHub leaves a run
# whose jobs were never created in that state FOREVER, and such a run cannot be cancelled (409
# "Cannot cancel a workflow run that has not been queued yet") or deleted. Measured 2026-11-06:
# daniel-ospina/agent-infra carried three runs created 2026-10-07 that were still `queued` 30 days
# later with ZERO jobs, and they sat at the HEAD of the queue — so `oldest_queued_s` read 2,612,687 s
# (30.2 days) on a repo whose real demand was hours old. That number is not a measurement of the
# queue: it makes the throughput leg's age clause true on EVERY pass for the rest of the repo's life,
# i.e. it turns the fallback ON whenever nothing happens to be executing (the live gate logged
# `demand: the queue HEAD (run 41278300739) has no QUEUED job` on 2026-11-01), and what that costs is
# the 2026-10-12 harm the fallback-only rule exists to prevent — CI competing with the agent fleet on
# the same box.
# A run is discounted as a GHOST only when a READABLE jobs read shows ZERO jobs in `queued` status:
# positive evidence, never an age guess. ⛔ THE READ PROVES "NOTHING OF THIS RUN IS WAITING FOR A
# RUNNER", which is all the discount needs — it does NOT prove the cause. Measured, the cause on these
# records was never-created jobs (0 total jobs on all three); a job held in a pre-queue state
# (`waiting` on a concurrency group or an environment approval) answers identically, and is correctly
# discounted for the same reason (it cannot take a pool slot) while being a different diagnosis — so
# the messages below say "nothing in a schedulable state", not "the jobs were never created".
# ⛔ AGE IS NOT THE PREDICATE, and the measurement says so —
# the same day, tortoise's real demand head was 28 h old WITH a queued job (run 42064937107, 1 of its
# 22 jobs queued), so an "ignore runs older than a day" rule would discard genuine backlog; while
# 8-11 h old runs with zero queued jobs also exist (GitHub creates a run's jobs progressively), which
# no age rule can separate from the 30-day ones. "Has a queued job" is also exactly the property that
# makes the fallback ABLE to help: a run with no queued job has nothing to schedule onto the pool.
# The scan is BOUNDED because each candidate costs one jobs read on the repo's `actions:read` surface.
# Ghosts accumulate at the OLD end (they never start while newer runs come and go), which is both
# where they are and where the age comes from — so the bound must exceed the LIVE ghost population or
# every pass refuses. ⛔ IT WAS 5, ON THE MEASUREMENT "3 on agent-infra, 3 on tortoise with headroom",
# AND THAT MEASUREMENT DID NOT HOLD (agent-infra#3995, measured 2026-11-12T03:43–03:47Z). Two readings of
# the SAME queue head, kept separate because they are different measurements:
#   * a walk of page 1 of `status=queued` (oldest-first, this gate's own `jobs[].status == "queued"`
#     predicate) found **14 consecutive rows with ZERO jobs created at all**, 2026-11-11
#     20:49:45Z…20:53:24Z, with real demand at index 15 (run 43130574723, 30 jobs, 1 queued);
#   * the gate's own 25-row pass one minute earlier discounted **10** ghosts before reaching demand
#     (`probe: … ghost_runs=10 … oldest_queued_s=11178 in_progress=9` — quoted with an elision: the
#     line in the log carries `threshold=` between those fields, so it cannot be grepped contiguously)
#     — the head moves as new runs arrive, so the two counts differ by WHEN they were taken, not by
#     method.
# Either way a 5-run window cannot reach demand, and the pass refuses: measured twice by hand on
# 2026-11-12 (`beyond the 5-run scan window`, exit 2 — and `--dry-run` writes no verdict, so a box
# that only ever hand-runs this gate keeps an arbitrarily old verdict file; this box's said
# `queued=83`). 25 is the 14 with ~1.8x headroom; the cost is one jobs read per skipped ghost, on a
# pass whose cadence is minutes. WHICH COPY ACTUALLY RUNS ON THE OWNER'S MAC IS NOT MEASURED HERE
# (agent-infra#3936: the farm/plist chain can sit behind the repo) — this constant is what the repo
# ships, and the fix reaches an executed copy by sync, not by an env var (see the next paragraph).
# ⛔ THE POPULATION GROWS (3 a week earlier → 14), so if this refuses again the answer is to raise the
# bound HERE — the default — and never to treat the refusal as "no demand". ⛔ AND NOT BY SETTING THE
# ENV KNOB ON THE DEPLOYED COPY: the farmed `~/.pi/agent/scripts/ci_runner_gate.sh` is overwritten by
# `pi-bootstrap/setup.sh` on sync, and the launchd job carries only HOME and PATH by design (an added
# key is a red assertion in `ci_runner_gate.test.sh`), so the only durable route is this default; a
# hand run with the env override raises the bound for THAT pass alone.
# A queue whose whole scan window is ghosts while MORE runs are still queued behind it is refused
# rather than guessed at (see the scan in `evaluate`).
QUEUE_HEAD_SCAN_MAX="${CI_GATE_QUEUE_HEAD_SCAN_MAX:-25}"
# ── the THROUGHPUT (absorption) leg — agent-infra#2904 ─────────────────────────────────────────
# ⛔ LENGTH IS NOT ABSORPTION. `queued` below the length threshold says "not a stampede"; it cannot
# say "work is moving".
# Measured 2026-10-27, daniel-ospina/tortoise: a run sat QUEUED from 10:26Z to 13:28Z — 3 h — while
# all three existing legs read healthy (component operational, no incident, queue < 60), and every
# `runs-on: ubuntu-latest` job in the repo had no runner that could accept it. A CI stop the gate
# itself certifies as healthy is worse than a red check: nothing pages, nothing reddens.
#
# What the leg measures, and WHY IT IS NOT "oldest queued run age" ALONE. Measured on this repo,
# a long wait is NORMAL: over 13 sampled days (1,000 runs per day, 2026-10-14…27) the longest
# run-level queue wait was 388,923 s on 2026-10-15, 63,052 s on 2026-10-24 and 40,687 s on 2026-10-23,
# and a live sample of 21 consecutive readings (13:56-14:12Z on 2026-10-27) found the queue HEAD
# 3,943-12,583 s old WHILE HOSTED WAS SERVING (in_progress 2..14, queue draining 86 -> 25). A stale
# entry sits at the head while newer runs are dispatched, so a leg keyed on that age would have fired
# CONTINUOUSLY through a period in which hosted was demonstrably absorbing. So the leg is a
# CONJUNCTION: work is queued, the oldest queued run has waited past the floor, AND nothing at all
# is executing.
#
# ⛔ IN mode=github THIS IS A HOSTED READING. The pool's custom labels are `self-hosted-*`, so it
# never advertises `ubuntu-latest` in that mode, and no workflow in the repo asks for a
# `self-hosted` label (measured 2026-10-27: 0 of 39 files in .github/workflows name `self-hosted`
# in a `runs-on:`). So `in_progress > 0` in mode=github means hosted is executing.
#
# ⛔ IN FALLBACK MODE `in_progress > 0` IS NOT A HOSTED READING (review P1). The pool the gate has
# just engaged is the thing executing, and its jobs hold `in_progress` above zero, so counting them
# as "hosted is absorbing" is a claim this script cannot support. Two consequences, and the code
# only ever asserts what it can prove:
#   * the DENY direction stays valid in BOTH modes: `in_progress == 0` with a stuck head means
#     NOTHING at all is executing — hosted or pool — so the gate stays on the pool;
#   * the CERTIFY direction is suppressed in fallback mode: the reason line reports the absorption
#     numbers but says they are NOT ATTRIBUTABLE, and the healthy verdict is the pre-existing legs'
#     (the pool is re-tested every tick by design — this header's fallback-only decision (moved on its
#     timing leg by tortoise#9878); #2327 constrained WHICH LABEL, never WHEN — and the length
#     leg, not this one, is what restores `github` once the queue has drained below QUEUE_THRESHOLD).
#
# THE FLOOR, AND THE CLOCK IT IS MEASURED ON — because queue time is not run time, and this repo
# has already burned that distinction (#3239). The number below is the age of a QUEUED run, i.e.
# `now - created_at` of a run that has never been assigned a runner: the queue-wait clock. It is
# NOT wall-clock duration of a run, and `run_started_at` is NOT usable as a dispatch marker — for a
# queued run GitHub sets it equal to `created_at` at queue entry (measured: run 40508520800 created
# 2026-10-27T13:01:55Z, `run_started_at` 13:01:55Z, first job dispatched 13:23:59Z on
# `GitHub Actions 1000636018`), so a run-level "wait" of hours reads identically to a run that
# started instantly.
#
# 1800 s = 2x the largest measured healthy silence. Measured across 13 days / 1,000 runs per day:
#   * dispatch is normally INSTANT: 12,624 of the 13,000 sampled runs had a zero-second queue wait
#     (only 376, 2.9%, waited at all) — a repo with work queued and NOTHING executing is nothing
#     like its own normal state, however old its queue head happens to be;
#   * the longest gap between consecutive run starts WHILE runs were still being created (so a
#     queue existed) was 920 s (2026-10-15), 830 s (2026-10-16), 598 s (2026-10-25), 492 s
#     (2026-10-14), 407 s (2026-10-27);
#   * the incident itself: the run created 2026-10-27T10:26:21Z was still queued 10,899 s later at
#     the issue's 13:28Z reading (and 12,583 s at a 13:56Z reading taken for this change), with
#     in_progress = 0.
# 1800 s is above every measured healthy gap and detects the recorded stall ~1/6th of the way
# through it. It is a health floor, not a target: a deep-but-serving queue (the 2..14 in_progress
# samples above) never trips it, because the leg requires NOTHING to be executing.
# ⛔ THE NAME IS DELIBERATE — do NOT rename it to `*_STALL_THRESHOLD` (agent-infra#2904, review).
# #847/#1068 make `stall_threshold` a SINGLE authority: the tier-config vocabulary owns that name,
# and `extensions/shared/heartbeat-progress-edges.ts`'s registry refuses a second term carrying
# `/stall_?threshold/i` AND a value (`extensions/shared/heartbeat-progress-edges.test.ts` §4). A
# queue-wait floor for CI health is a different bound from the agent stall threshold, so naming it
# `QUEUE_STALL_THRESHOLD` would either claim a `value: null` pointer to #847 (false — this value is
# owned here) or collide with that boundary. `STUCK` is a declared family token and `_S` a declared
# bound suffix, so the #1068 reverse scan SEES this declaration and its registry row is enforced
# (see `QUEUE_STUCK_AFTER_S` there) rather than escaping both scan directions.
QUEUE_STUCK_AFTER_S="${CI_GATE_QUEUE_STUCK_AFTER_S:-1800}"   # seconds of queue wait, see above
# How often the blind alarm may repeat while the capacity census stays unreadable. The gate runs
# every ~5 min from launchd; alarming every tick is noise nobody reads, alarming once and never
# again is the failure #2897 measured (`launchctl list` showed last exit status 2, silently, for as
# long as the state existed). 1800 s = at most one alarm per half hour, and it REPEATS.
BLIND_ALARM_EVERY_S="${CI_GATE_BLIND_ALARM_EVERY_S:-1800}"
# ⛔ A RECURRING ALARM IS NOT AN ALARM (agent-infra#4085). The blind alarm repeats every
# BLIND_ALARM_EVERY_S by design, and on 2026-11-16 the inbox held 43 identical records spanning a
# month while the pool served 3 of 24 runners. Repetition created no action, so past this many
# CONSECUTIVE blind passes the condition stops being reported as a blip and is recorded as a DEFECT
# at most once per BLIND_DEFECT_EVERY_S (default 21600 s): the threshold decides WHEN escalation
# starts, the time bound decides how often it is WRITTEN. 6 x 300 s = 30 min of continuous blindness.
BLIND_DEFECT_AFTER="${CI_GATE_BLIND_DEFECT_AFTER:-6}"
# ⛔ THE STREAK'S EXPIRY IS ITS OWN BOUND, NOT THE ALARM'S (agent-infra#4085, caught by arm r2). The
# first draft expired the streak after 2 x BLIND_ALARM_EVERY_S, which collapses to "any gap at all"
# the moment an operator (or a test) sets the alarm interval to 0 to stop the suppression — so the
# streak could never grow and the escalation this issue exists for would never fire. Coupling two
# independent intervals is how a guard silently disables itself: 3600 s = 12 x the 300 s tick, i.e. a
# blind episode an hour apart is a NEW episode, and one that keeps ticking is the same one.
BLIND_STREAK_RESET_S="${CI_GATE_BLIND_STREAK_RESET_S:-3600}"
# ⛔ THE DEFECT FILE IS RATE-LIMITED IN TIME, NOT IN PASSES (#4085 review P2). One record per
# `BLIND_DEFECT_AFTER` passes is one record per 1800 s at the shipped cadence — exactly the inbox rate
# this replaced, i.e. ~48/day and unbounded growth with no rotation. One record per 6 h states the
# volume claim the comment makes, and the streak keeps the severity in the wording.
BLIND_DEFECT_EVERY_S="${CI_GATE_BLIND_DEFECT_EVERY_S:-21600}"
# ⛔ THE CAPACITY READ IS THE ONE READ THAT CANCELS THE WRITE IT GATES (agent-infra#4085). Measured:
# 183 failed enumerations and 245 relabel failures between 2026-10-18 and 2026-11-14, with
# `API rate limit exceeded` (125) and `net/http: TLS handshake timeout` as the causes — both
# TRANSIENT. One attempt per 300 s pass threw the whole pass away on a blip, so retry in-pass.
CENSUS_READ_ATTEMPTS="${CI_GATE_CENSUS_READ_ATTEMPTS:-3}"
CENSUS_READ_BACKOFF_S="${CI_GATE_CENSUS_READ_BACKOFF_S:-2}"
# How many in-progress runs the mode substitute inspects. Bounded, and the bound is stated: an
# idle repo has none, which is the hole this substitute cannot fill — it says `unknown` there.
MODE_INFER_RUNS="${CI_GATE_MODE_INFER_RUNS:-3}"
# The custom label that makes a job land on the LOCAL pool.
FALLBACK_LABEL="ubuntu-latest"
# ⛔ THE BLAST RADIUS OF A FALLBACK, IN RUNNERS. Until this cap existed, `set_labels on` PUT
# `ubuntu-latest` to EVERY managed runner, so the pool took the whole queue at once: measured
# 2026-11-02T03:58:09Z, `set_labels ok=12` armed all 12 registrations in a single pass while one of
# the boxes carrying them (pi-cell-4) sat at load 38.6. That is the contention the fallback-only rule
# existed to prevent, reproduced by the mechanism meant to relieve the queue.
# 3 is the first BOUNDED step, not a claim about the ceiling, and it is a named variable so the bound
# is greppable instead of implied. The reading that justifies RAISING it is the containment pair
# measured ON THE ARMED BOX WHILE IT WORKS — (a) its 1-minute load average below its core count, (b)
# the FalkorDB restart count flat — the 2026-10-12 incident moved both together. Raise it only with
# those two readings attached to daniel-ospina/tortoise#9878; drop it if either regresses. A value of 0 (or any
# cap that resolves to no runner on a non-empty pool) means the fallback is DISARMED: the pool is
# released and the engaging pass refuses, rather than reporting a successful engage carrying nothing.
# ⛔ DEFAULT `all`, NOT 3 (owner ruling 2026-11-18, agent-infra#4085). The fleet runs 23 runners across
# machines as PAID CAPACITY; a default of 3 barred 20 idle x64 runners from `ubuntu-latest` by CAP
# rather than by capability — the #2589 symptom reproduced by design (measured:
# `set_labels runner=28/29/30`, the three lowest ids, all ARM64, while 20 x64 sat idle and ~250 runs
# queued). The containment pair this block used to require before raising the bound now gates a
# CHANGE TO THE BOUND, not the shipped default.
# OVERRIDES: the #2327 blast-radius cap of 3 — a fallback pulls CI onto boxes that then contend with
# their other work, and this fleet accepts that trade to use the hardware it pays for. The
# strip-in-`mode=github` half of #2327 is untouched.
FALLBACK_ARM_MAX="${CI_GATE_FALLBACK_ARM_MAX:-all}"
# ⛔ THERE IS NO LONGER A SINGLE "pool label" (agent-infra#2327). The pool holds two
# architectures, and each runner carries the marker for ITS OWN: `ARM64` runners keep
# `self-hosted-arm64`, `X64` runners keep `self-hosted-x64`. Writing one pool-wide body to every
# runner was harmless only while the pool was homogeneous; it now stamps the ARM64 marker onto an
# x86 runner AND (because this endpoint REPLACES the custom label set) deletes the x86 marker, so
# the extra capacity stops matching anything and simply never picks a job — no error, no alert.
POOL_LABEL_ARM64="self-hosted-arm64"
POOL_LABEL_X64="self-hosted-x64"
# GitHub derives these from the HOST at registration; they are not part of the custom label set and
# cannot be set or removed through it. They are the ONLY trustworthy statement of a runner's arch.
HOST_LABEL_ARM64="ARM64"
HOST_LABEL_X64="X64"
# Never managed here: the scheduler's own automatic labels, and the one label this gate owns.
AUTO_LABELS=" self-hosted Linux $FALLBACK_LABEL "

# Set by `evaluate` for the reason line (a leg that fails must be NAMED, not just counted).
UNHEALTHY_LEG=""
ABSORPTION_OLDEST_S=""
ABSORPTION_IN_PROGRESS=""
ABSORPTION_QUEUED=""
# ⛔ THE DISCOUNTED COUNT AND THE GHOST COUNT ARE GLOBALS TOO (#2344), and for the same reason
# `ABSORPTION_QUEUED` is (see below): `queued_demanding`/`QUEUE_GHOSTS` are `local` to `evaluate`, but
# the healthy reason line — built in `main` — has to quote the operand the LENGTH LEG actually tested
# AND the number of records it discounted, so `demand_runs=…`/`ghost_runs=…` are published rather
# than left in the log. Without them the reason said "queue < 10" while the same verdict line
# published `queued=10`, i.e. a verdict contradicting itself on any ghost-discounted pass
# (cycle-4 review, finding 1). ⛔ BOTH ARE READ, by that reason — a global written and never read is
# dead state with a comment claiming a consumer (cycle-6 review, finding 2).
ABSORPTION_DEMANDING=""
ABSORPTION_GHOSTS=""
# ⛔ THE DEMAND READ CAN BE UNMEASURED WITHOUT THE PASS BEING UNMEASURABLE (agent-infra#4085, second
# leg). `DEMAND_BLIND` is the FOURTH evaluate answer (rc 3, after 0 ok / 1 unhealthy / 2 cannot-measure): the queue's DEPTH was read, the census was
# read, and the ONE thing that could not be measured is which label set the head of real demand asks
# for — because the head scan's window ran out on ghost runs (see the scan).
#   * It is NOT `queued_demanding=0` and NOT "no demand": treating a refusal as no demand is the
#     fail-open the #2344 scan exists to prevent (`queued_demanding` is left EMPTY, and every surface
#     renders it `unmeasured`, never `0`).
#   * It is NOT a licence to decide: a pass that could not measure demand takes NO new mode decision
#     (the length and throughput legs are DISARMED, so it can neither engage nor release on a value it
#     did not read). What it CAN do is honour the decision an EARLIER pass took and recorded — the
#     pool is converged to `ci-runner-gate.state`, which is a repair, not a decision (see `main`).
#   * It is NOT a silent exit: `main` writes `verdict=unknown` naming the unmeasured leg and the log
#     line names what stopped the scan. It does NOT notify/alarm — the alarm set is scoped to the
#     CAPACITY read on purpose (#2897), and that scope is a recorded decision this change keeps.
DEMAND_BLIND=0

# ── capacity census state (agent-infra#2904 · #2897 · #2931) ───────────────────────────────────
# CENSUS_VERDICT is the CAPACITY question's answer, kept separate from the MODE answer on purpose:
# "is the pool able to take this work" and "which pool should take it" are different questions with
# different fallbacks (see the header), and collapsing them is how "9 busy" got read while 7 were
# idle.
#   absorbing    nothing is queued, so capacity is not the question this pass
#   saturated    work is waiting and every ONLINE runner is busy — the busy reading is real
#   idle-unused  work is waiting and at least one ONLINE runner is IDLE — capacity exists and is
#                not being used. REPORTED, never certified as healthy.
#   all-offline  registrations exist, NONE is online (the third state the fleet needs)
#   stranded     mode=local, the POOL CLAIMS the queue's demand, and NOT ONE online runner can
#                accept it (see `pool_claims_demand` — a demand the pool never advertised is never
#                a fault of the pool, so it narrows instead of denying)
#   unknown      the inventory could not be read — no capacity claim is made at all
# `--status` prints ONE more word, `unmeasured`, for the same `capacity=` key: it is the manual read
# verb and computes no verdict, so it says so in the SAME vocabulary rather than inventing a seventh
# word (`measured`, which named neither a verdict nor an absence) that a scheduler would have to
# special-case (#3002 review P2).
CENSUS_VERDICT=""
CENSUS_BLIND=0         # 1 only when the CAPACITY read failed (the condition the alarm is about)
# ⛔ A LABEL'S CONTENT IS NOT ROW STRUCTURE (#3002 review P1). The census reads EVERY runner attached
# to the repo, so one runner labelled `my gpu box` — a name this gate can neither emit nor forbid —
# used to make the whole inventory UNREADABLE, i.e. exit 2 forever: the fleet's only CI routing
# instrument frozen, with an alarm blaming a permission problem on a read that answered perfectly.
# So labels are no longer character-policed at all; only the ROW shape is. The one thing label
# content can still spoil is the match, and it is DETECTED instead of refused: the inventory reports
# each runner's own label COUNT, and if the count disagrees with the comma-split we performed, a
# label contains the delimiter and `offers_all` cannot be trusted — `CENSUS_LABEL_AMBIGUOUS=1`, which
# NARROWS the claim (never a `stranded` deny) rather than voiding the pass.
CENSUS_LABEL_AMBIGUOUS=0
# ⛔ WHAT THE POOL CLAIMS TO OFFER, and why it is not the same question as what is ONLINE (#3002
# review P1). The queue's demand is the OLDEST queued run's label set, which can ask for something this
# pool never advertised — `macos-latest`, a `gpu` label, a matrix axis nobody registered. "No online
# runner can accept it" is then not a fault of the pool: it is work the pool was never supposed to
# serve, and denying on it pinned mode=local forever on a healthy repo (the pool keeps `ubuntu-latest`
# while hosted sits idle) with a reason line that read "GitHub-hosted UNHEALTHY". A registration —
# online OR offline — carrying the label IS a claim the pool makes, so an offline `gpu` runner plus a
# `gpu` demand still denies: that is #2931's mechanism, and it is the case this must keep.
CENSUS_OFFERED=""      # union of every label on every registration, comma-joined (as the API spelled them)
CENSUS_KV=""           # the measured counts, machine-readable
CENSUS_DETAIL=""       # the same counts as "2 of 8 online (idle=0 busy=2 offline=6)"
# The same eight census keys, for the writer that runs when the census could NOT be read (#3002 review
# P2): the 403 path used to emit a DIFFERENT key set, so a strict parser saw absent keys instead of an
# explicit `unmeasured` — the same defect that comment claimed to have fixed. Order matches CENSUS_KV.
CENSUS_KV_UNMEASURED="runners=unmeasured online_idle=unmeasured online_busy=unmeasured offline=unmeasured demanding_idle=unmeasured demanding_busy=unmeasured label_ambiguity=unmeasured demand=unmeasured"
CENSUS_ON_IDLE=0
CENSUS_ON_BUSY=0
CENSUS_OFFLINE=0
CENSUS_DEMAND_IDLE=0
CENSUS_DEMAND_BUSY=0
DEMAND_LABELS=""       # ONE LABEL SET PER LINE — one per QUEUED JOB ("" = not measured)
DEMAND_SHOWN=""        # the same sets on ONE line (`;`-joined), for the key=value surfaces
# ⛔ ONE SET PER JOB, NEVER THE UNION OF A RUN'S JOBS (#3002 review P2, round 3). A matrix run's queued
# jobs ask for DIFFERENT runners (`self-hosted-x64`, `self-hosted-arm64`), and `offers_all` implements
# GitHub's AND semantics — ONE runner must carry a whole set. Joined into a single set, no runner can
# ever match it, so a run nobody is stranded for read as `stranded` while both arch runners sat ONLINE
# AND IDLE. The union is a fine THING TO REPORT and a wrong thing to MATCH.
CAPABILITY=""          # which permission the inventory read needed, when it could not be read
# ⛔ HOW MANY RUNNERS THE LAST `set_labels` ACTUALLY WROTE (agent-infra#4085 review P1, measured). Its exit
# status means "no failures", NOT "something was written": an EMPTY managed set (no runner carries the
# pool marker — an empty pool, or a pool whose registrations lost the marker) leaves `WANTED_BODY` empty,
# so `ok=0 fail=0 unverified=0` and the function returns 0. A caller that reads only the exit code then
# reports a convergence NO PUT PERFORMED. Never infer a write from the status; read this.
SET_LABELS_OK=0
MODE_SOURCE="runners"  # runners | jobs-inference | none — how `mode` was obtained
CAP_DENY=0             # set by capacity_verdict: 1 = this pass may not certify capacity

DRY=0; STATUS_ONLY=0
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    --status)  STATUS_ONLY=1 ;;
    *) echo "usage: $0 [--dry-run|--status]" >&2; exit 1 ;;
  esac
done

mkdir -p "$STATE_DIR"
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE" >&2; }

need() { command -v "$1" >/dev/null 2>&1 || { log "FATAL: '$1' not on PATH"; exit 2; }; }
need gh; need curl; need python3

# ── runner capacity census ──────────────────────────────────────────────────────
# ONE paginated read of the runner inventory, reduced to the three fields that carry the answer.
# `<status> TAB <busy> TAB <labels,comma>`. ⛔ THE COMMA IS NOT ASSERTED SAFE (#3002 review P2): labels
# are no longer character-policed (policing them froze the fleet on somebody else's label
# name), so one CAN contain the delimiter, and the split is then untrustworthy. That is not ignored: it
# is DETECTED (`CENSUS_LABEL_AMBIGUOUS`) and it narrows every demand claim below. Do not restore a
# "can never contain one" claim here — it would re-justify deleting the only guard against a false
# `stranded` deny.
#
# ⛔ THIS READ IS THE ONE THAT NEEDS `Administration: read` (classic: `repo` on an owned repo), and
# the fleet token does not have it on every box (agent-infra#2897: `403 Resource not accessible by
# personal access token` from `launchctl`-run copies). The call is made anyway, because on the boxes
# that CAN read it, it is the only surface that distinguishes the three states — and on the boxes
# that cannot, the caller turns the failure into `capacity=unknown` rather than into a count of zero.
RUNNER_LIST_PATH="repos/$REPO/actions/runners"
runner_census() {
  # ⛔ TWO KINDS OF ROW, and the FIRST kind is what makes the read READABLE AT ALL (#3002 review P1).
  #
  #   <#page> TAB <type> TAB <count>                                    — one per page, FIRST on the page
  #   <status> TAB <busy> TAB <labels,comma> TAB <label count>          — one per registration
  #
  # The registration row's last field is OPTIONAL (see CENSUS_LABEL_AMBIGUOUS): the count is what lets
  # the reader tell a 3-label set from a 2-label set whose second label contains a comma, which the
  # join cannot distinguish.
  #
  # ⛔ WHY THE PAGE ROW EXISTS: `jq` over an EMPTY input stream emits NOTHING and exits 0, so "the pool
  # has no runners" and "the response body contained nothing at all" used to be BYTE-IDENTICAL output
  # (empty stdout, rc 0) — and this script resolved that ambiguity toward "measured zero". A blank 200
  # then read as `runners=0`, which in mode=local with a measured demand is a `stranded` DENY, i.e. a
  # relabel taken on a read with no value in it — while `current_mode` refuses the identical
  # body. A page row is emitted by JQ ITSELF the moment it parses a body whose `.runners` is an array,
  # so its presence distinguishes "answered, with N runners" (N may be 0) from "produced nothing"
  # without a second read. `.runners|type` is carried rather than assumed: a body that answers with
  # `.runners: null` is a SCHEMA change, not an empty pool, and must not be counted as one either.
  #
  # ⛔ `\(` IS THE INTERPOLATION TOKEN AND A BARE `\` IS NOT A jq TOKEN (#3002 review P1). Written as
  # `\(\.runners|type)` the whole program is a COMPILE error — jq exits 3 having read no input, so the
  # read produced NOTHING on every box and this gate could never relabel again, while reporting a
  # `runner_inventory:unreadable` alarm that blamed the token for our own grammar. Any edit here must
  # be COMPILED, not eyeballed: `scripts/ci_runner_gate.test.sh` now runs every `--jq` this script ships
  # through real `jq` (stub, "does not COMPILE"), so a recurrence reddens the suite instead of production.
  # ⛔ RETRY IN-PASS, ON THE EXIT CODE ONLY (agent-infra#4085). A SUCCESSFUL read emits at least the
  # page row, so on rc 0 the output is ours to classify — emptiness included, and classification (not
  # a retry) is what decides it. The jq program below is byte-identical to the one the
  # suite compiles; any edit to it must still compile (`scripts/ci_runner_gate.test.sh` runs every
  # shipped `--jq` through real jq).
  local attempt=1 out rc wait_s="$CENSUS_READ_BACKOFF_S"
  # ⛔ OUT-OF-RANGE VALUES ARE BOUNDED, LIKE EVERY OTHER BOUND IN THIS FILE (#4085, review P2). A
  # shape check alone is not enough: `CI_GATE_CENSUS_READ_ATTEMPTS=99999999999999999999` makes both the
  # floor test and the `-ge $max` terminate test fail on an integer-expression error, so the loop never
  # returns — MEASURED: 81 census calls in 8 s. The backoff is clamped for the same class of reason: a
  # doubling chain is unbounded, and a 10-attempt value would sleep ~17 min inside a pass whose
  # `StartInterval` is 300 s.
  case "$CENSUS_READ_ATTEMPTS" in ''|*[!0-9]*) local max=3 ;; ??????????*) local max=3; log "census read attempts OUT OF RANGE (${#CENSUS_READ_ATTEMPTS} digits) — using 3" ;; *) local max="$CENSUS_READ_ATTEMPTS" ;; esac
  [ "$max" -lt 1 ] && max=1
  [ "$max" -gt 5 ] && max=5
  # …and the backoff gets the same out-of-range branch: a 20-digit value passes the shape check, the
  # `-gt 30` clamp then errors on the integer comparison and `sleep` fires with no delay at all.
  case "$wait_s" in ''|*[!0-9]*) wait_s=2 ;; ??????????*) wait_s=2 ;; esac
  [ "$wait_s" -gt 30 ] && wait_s=30
  while : ; do
    out="$(gh api --paginate "$RUNNER_LIST_PATH" \
      --jq '("#page\t\(.runners|type)\t\(.runners|length)"), (.runners[] | "\(.status)\t\(.busy)\t\([.labels[].name]|join(","))\t\(.labels|length)")' 2>"$GH_ERR")"
    rc=$?
    # ⛔ RETRY ON THE EXIT CODE, NOT ON AN EMPTY BODY (agent-infra#4085; caught by this suite's 7b/m9).
    # A blank 200 is a MEASURED schema failure that `census_classify` must name as UNREADABLE — folding
    # it into "transport failed" would retry it, then report it as a transport failure and skip the
    # schema verdict entirely, which is how a blank body starts reading as a zero pool. The transient
    # causes are `TLS handshake timeout` and rate-limit 403s, and both exit NON-ZERO.
    if [ "$rc" -eq 0 ]; then
      [ "$attempt" -gt 1 ] && log "runner census READ RECOVERED on attempt $attempt/$max — a transient failure is no longer a lost pass"
      printf '%s\n' "$out"
      return 0
    fi
    # ⛔ RETRY TRANSIENT CLASSES ONLY (#4085, and #2931's "name the missing capability"). A permission
    # or auth failure is DETERMINISTIC: retrying it spends the pass's budget to learn the same answer,
    # and the capability it names is the actionable part. `API rate limit exceeded` is deliberately NOT
    # in this list — a rate-limit 403 IS transient, and it is 125 of the measured failures.
    _gerr="$(head -c 400 "$GH_ERR" 2>/dev/null)"
    case "$_gerr" in
      *"Resource not accessible"*|*"needs-admin"*|*"Bad credentials"*|*"HTTP 401"*|*"HTTP 404"*|*"Not Found"*)
        log "runner census READ FAILED (rc=$rc) with a NON-TRANSIENT error — NOT retried, capability=$(census_capability "$_gerr"): ${_gerr:0:200}"
        return 1 ;;
    esac
    if [ "$attempt" -ge "$max" ]; then
      [ "$attempt" -gt 1 ] && log "runner census READ FAILED after $attempt attempt(s) — reporting the LAST error (earlier attempts discarded)"
      return 1
    fi
    log "runner census READ attempt $attempt/$max failed (rc=$rc) — retrying in ${wait_s}s; gh said: $(head -c 200 "$GH_ERR" 2>/dev/null)"
    sleep "$wait_s"
    attempt=$((attempt + 1))
    # ⛔ THE CLAMP IS INSIDE THE CHAIN, not only on the first wait (#4085 review round 4). Clamping the
    # initial value alone leaves 30+60+120+240 = 450 s of sleep inside a pass whose StartInterval is
    # 300 s — the overrun the clamp claims to prevent.
    wait_s=$((wait_s * 2))
    [ "$wait_s" -gt 30 ] && wait_s=30
  done
}

# census_capability <body> — WHICH permission the read needed, named from the response itself.
# #2931's indicator 2: `cannot read runner labels` alone names our symptom, not the capability, so
# nobody can tell a scope problem from an outage from a schema change. Never used to demand a wider
# token — the token is not widened anywhere in this script (see the header).
census_capability() {
  case "$1" in
    *403*|*"not accessible"*)                      printf 'runner_inventory:needs-admin(read) http=403' ;;
    *404*|*"Not Found"*)                           printf 'runner_inventory:absent http=404' ;;
    *401*|*"Bad credentials"*)                     printf 'runner_inventory:unauthenticated http=401' ;;
    *5[0-9][0-9]*|*"upstream error"*|*"HTTP 500"*) printf 'runner_inventory:upstream http=5xx' ;;
    '')                                            printf 'runner_inventory:empty-response' ;;
    *)                                             printf 'runner_inventory:unreadable' ;;
  esac
}

# offers_all <runner-label-set> <job-label-set> — GitHub's semantics are AND: a job runs on a runner
# that carries EVERY label the job requires. Empty demand is NOT a match (it would claim a match this
# function never checked).
# ⛔ GITHUB'S LABEL MATCHING IS CASE-INSENSITIVE, so this is too (#3002 review P2). Compared literally,
# a workflow writing `runs-on: Ubuntu-Latest` selected exactly the runners this function said offered
# nothing: `demanding_idle=0 demanding_busy=0`, and in mode=local a FALSE `stranded` deny whose reason
# claimed "not one online runner can accept the queue's demand" about runners that would have taken it.
# `tr` rather than `${x,,}`, because the harness still runs on macOS bash 3.2 (#2976).
offers_all() {
  local have want l
  have=",$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]'),"
  want="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  [ -n "$want" ] || return 1
  for l in ${want//,/ }; do
    case "$have" in *",$l,"*) ;; *) return 1 ;; esac
  done
  return 0
}

# census_classify <rows> — the three states, PER RUNNER, and the demand match.
# rc 0 = measured, and that includes a pool of ZERO runners — but ONLY when a page row said so.
# rc 1 = unreadable: a schema change, a truncated body, gh's own error text — or a stream with NO page
# row in it at all, which is what an empty response body produces. Never counted as zero runners.
# offers_any <runner-label-set> <newline-separated job label sets> — does this runner satisfy ANY one
# queued job's whole set? (Per job, never per union — see DEMAND_LABELS.)
offers_any() {
  local have="$1" set
  while IFS= read -r set; do
    [ -n "$set" ] || continue
    offers_all "$have" "$set" && return 0
  done <<<"$2"
  return 1
}

census_classify() {
  local rows="$1" row st busy rest labels lcount nl commas n=0
  local pages=0 declared=0 ptype pcount
  CENSUS_ON_IDLE=0; CENSUS_ON_BUSY=0; CENSUS_OFFLINE=0; CENSUS_DEMAND_IDLE=0; CENSUS_DEMAND_BUSY=0
  CENSUS_LABEL_AMBIGUOUS=0
  # ⛔ THE DERIVED FIELDS ARE CLEARED AT ENTRY, not only written on success (#3002 review P2): after an
  # early `return 1` the counters were half-counted and the KV still described the PREVIOUS body — an
  # artifact that does not match its measurement, which is the shape this change removes elsewhere.
  CENSUS_KV=""; CENSUS_DETAIL=""
  # The per-registration label sets are built here, from the same rows, so a CLAIM can be a statement
  # about ONE machine and can never drift into a second read that disagrees (CENSUS_REGISTRATIONS).
  CENSUS_REGISTRATIONS=""
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    # ⛔ A PAGE ROW IS THE PROOF THE BODY ANSWERED (#3002 review P1) — see runner_census. It is
    # consumed here and never counted as a registration; without at least one of them the stream is a
    # read that produced nothing, and "nothing" is NOT "no runners" (the row shape check below).
    case "$row" in
      '#'*)
        case "$row" in '#page'$'\t'*$'\t'*) ;; *) return 1 ;; esac
        ptype="${row#*$'\t'}"; pcount="${ptype#*$'\t'}"; ptype="${ptype%%$'\t'*}"
        [ "$ptype" = array ] || return 1
        case "$pcount" in ''|*[!0-9]*) return 1 ;; esac
        pages=$((pages+1)); declared=$((declared+pcount))
        continue ;;
    esac
    case "$row" in *$'\t'*) ;; *) return 1 ;; esac
    st="${row%%$'\t'*}"; rest="${row#*$'\t'}"
    case "$rest" in *$'\t'*) ;; *) return 1 ;; esac
    busy="${rest%%$'\t'*}"; labels="${rest#*$'\t'}"
    case "$st" in online|offline) ;; *) return 1 ;; esac
    case "$busy" in true|false) ;; *) return 1 ;; esac
    # The 4th field is OPTIONAL so a body that has only ever carried three still parses (#3002): an
    # absent count leaves the ambiguity check with nothing to compare and it is simply not run.
    lcount=""
    case "$labels" in
      *$'\t'*) lcount="${labels#*$'\t'}"; labels="${labels%%$'\t'*}"
               case "$lcount" in ''|*[!0-9]*) return 1 ;; esac ;;
    esac
    # A TAB left in the label field is still a broken ROW (it means a label carries the row separator
    # and the columns after it are lost). Every OTHER character is allowed — see CENSUS_LABEL_AMBIGUOUS.
    case "$labels" in *$'\t'*) return 1 ;; esac
    if [ -n "$lcount" ]; then
      # Count the labels we actually split out: 0 for an empty field, else commas + 1. Pure bash, so
      # no per-runner subprocess and no dependence on anything the harness may not ship.
      nl=0
      if [ -n "$labels" ]; then commas="${labels//[!,]/}"; nl=$(( ${#commas} + 1 )); fi
      [ "$nl" = "$lcount" ] || CENSUS_LABEL_AMBIGUOUS=1
    fi
    # Every registration contributes its OWN label set — an offline runner's labels are still something
    # the pool says it serves, and that is what makes a stranded deny meaningful.
    if [ -n "$labels" ]; then
      case "$CENSUS_REGISTRATIONS" in
        '') CENSUS_REGISTRATIONS="$labels" ;;
        *)  CENSUS_REGISTRATIONS="$CENSUS_REGISTRATIONS
$labels" ;;
      esac
    fi
    n=$((n+1))
    if [ "$st" = online ]; then
      # ⛔ THE THREE STATES COME FROM THE API, PER RUNNER — never from a count of registrations.
      if [ "$busy" = true ]; then CENSUS_ON_BUSY=$((CENSUS_ON_BUSY+1)); else CENSUS_ON_IDLE=$((CENSUS_ON_IDLE+1)); fi
      if offers_any "$labels" "$DEMAND_LABELS"; then
        if [ "$busy" = true ]; then CENSUS_DEMAND_BUSY=$((CENSUS_DEMAND_BUSY+1)); else CENSUS_DEMAND_IDLE=$((CENSUS_DEMAND_IDLE+1)); fi
      fi
    else
      # ⛔ `offline` IS THE FACT; "never online" IS NOT (#3002 review P2). The runner object carries
      # `id os status busy labels` and NOTHING that says a registration has EVER connected — `status`
      # is validated to be `online|offline`. Measured 2026-10-28 on this repo: 5 of 8 offline,
      # and they are long-standing pool members (cell3-x64-4, cell4-1), i.e. runners that were online
      # earlier and dropped. Reporting those as "never came online" states a fact the read cannot
      # establish, and it was used as the operational diagnosis in the PR body.
      CENSUS_OFFLINE=$((CENSUS_OFFLINE+1))
    fi
  done <<<"$rows"
  # ⛔ NO PAGE ROW ⇒ THE READ PRODUCED NOTHING ⇒ UNREADABLE (#3002 review P1). This is the arm that
  # used to fall through to `runners=0`: one blank 200 body became a measured zero, and in mode=local
  # with a demand that is a `stranded` DENY — a relabel taken on a read with no value in it. An empty
  # POOL still reads as a readable zero, because a body carrying `"runners": []` makes jq emit the page
  # row with count 0; a body carrying nothing makes jq emit nothing at all.
  [ "$pages" -gt 0 ] || return 1
  # …and the registrations COUNTED must be the registrations the pages DECLARED. Every page row and
  # every registration row are emitted by the same jq run, so a mismatch can only mean the stream was
  # TRUNCATED between them (a proxy cutting the body, a partial read) — i.e. an UNDERCOUNT, which is
  # the failure shape that reads as a healthy pool. Refused, not counted.
  [ "$n" = "$declared" ] || return 1
  CENSUS_KV="runners=$n online_idle=$CENSUS_ON_IDLE online_busy=$CENSUS_ON_BUSY offline=$CENSUS_OFFLINE demanding_idle=$CENSUS_DEMAND_IDLE demanding_busy=$CENSUS_DEMAND_BUSY label_ambiguity=$CENSUS_LABEL_AMBIGUOUS demand=${DEMAND_SHOWN:-unknown}"
  CENSUS_DETAIL="$((CENSUS_ON_IDLE+CENSUS_ON_BUSY)) of $n online (idle=$CENSUS_ON_IDLE busy=$CENSUS_ON_BUSY offline=$CENSUS_OFFLINE)"
  return 0
}

# run_queued_demand <run id> — WHAT THE QUEUE IS ASKING FOR, from the jobs endpoint.
# ⛔ THIS IS THE READABLE SUBSTITUTE, and it is readable on the boxes where the inventory is not:
# `GET /repos/{o}/{r}/actions/runs/{id}/jobs` needs `actions:read` (measured 200 with the fleet
# token), and each job carries the `labels` it requires. Measured 2026-10-28: the head job of
# daniel-ospina/tortoise's 74-deep queue asked for exactly `ubuntu-latest`.
# BOUND, stated: the demand is the label set of the QUEUED jobs of ONE run — the head of REAL
# demand (the oldest run that has at least one job in `queued` status, the one that decides whether
# the queue can move at all). ⛔ It used to fall back to the NEWEST queued run when the head had no
# queued job; the head scan now walks the page oldest-first and stops at the first run that HAS one,
# which answers the same question (a ghost head is skipped, not overruled by an arbitrary newer run)
# and also fixes the AGE, which the newest-fallback never did (#2344).
# A queue whose other runs ask for something else is not measured here, and the KV says `demand=`
# per run, not "the whole queue".
#
# ⛔ A QUEUED RUN IS NOT A QUEUED JOB (agent-infra#2344) — the primitive the head scan is built on.
# rc 0 with NO output means the read SUCCEEDED and this run has no job in `queued` status: the GHOST
# shape. rc 1 means the read could not be made. ⛔ rc 2 is a THIRD fact (cycle-4 review, finding 3):
# the read ANSWERED and this run HAS queued jobs, but a label set it returned cannot be spelled, so the
# run cannot be used as demand. Both non-zero statuses are "no discount" to the caller, but they are
# different diagnoses and the scan's log names which happened — collapsing them printed "jobs read
# FAILED" for a read that succeeded, beside an empty error buffer. `gh` propagates jq's failure, and
# an empty array (`[]`) is a successful read that emits nothing, so the status alone carries the
# ghost/not-ghost distinction (measured against the live API 2026-11-06: the ghost run 37642335832 →
# rc 0, no output; a run with queued jobs → rc 0, `ubuntu-latest`; an unknown run id → rc 1).
run_queued_demand() {
  local rid="$1" out l sets=0 labels_out="" page_jobs jobs_measured=0 jobs_total=0
  case "$rid" in ''|*[!0-9]*) return 1 ;; esac
  # ⛔ `--paginate` IS REQUIRED, NOT TIDINESS (review P1). GitHub's list endpoints default to 30 per
  # page, and a RUN'S JOBS ARE LISTED IN CREATION ORDER — so on a run with more than 30 jobs the ones
  # still in `queued` status are exactly the ones on a LATER page (this repo's own matrix runs create
  # them progressively; the gate's own census read carries the same rule — see `runner_rows`, and
  # `scripts/atomic-land.sh` measured 30-of-47 on a real check-runs response). Without it the first
  # page answers "no queued job" on a run that HAS one, which is the GHOST shape — and since #2344
  # made that shape load-bearing evidence, the under-read would silently DISCOUNT real demand and
  # strip the pool during a stall. `per_page=100` keeps the ordinary run at one call; `--paginate`
  # covers the rest, and gh applies `--jq` per page so the per-line output concatenates.
  # ⛔ AN ABSENT `.jobs` IS NOT A MEASURED ZERO (agent-infra#4113 review, P1), which is why the page row
  # is guarded by `type == "array"` and the queued-job selection reads `(.jobs // [])[]`: a 200 body that
  # parses but carries no job array (a schema change, a proxy body — the #1704 class this file cites
  # twice) must produce NO page row, so the caller's `jobs_measured` stays 0 and NOTHING is remembered.
  # `(.jobs // []) | length` — the first cut — coerced that absence to 0, i.e. it minted the exact claim
  # ("zero total jobs") that makes a ghost PERMANENT, from a read that measured nothing.
  # ⛔ THE `#jobs` PAGE ROW IS THE LEDGER'S EVIDENCE (agent-infra#4113): it reports how many jobs the
  # page carried, so the caller can tell "this run has NO jobs at all" (permanent) from "this run has
  # jobs, none of them queued" (time-local). It is a page row rather than a return-code arm because
  # rc carries the ghost/failed/unspellable distinction the scan already depends on, and it is emitted
  # for EVERY page and SUMMED (a run's job set may span pages). `#` and TAB cannot appear in a
  # job label — the label shape check below admits only `A-Za-z0-9._,+-` — so a page row can never be
  # confused with a label set, which is the same protocol the census's page row uses.
  # ⛔ IT IS CARRIED ON STDOUT AND REPARSED BY THE CALLER, DELIBERATELY (agent-infra#4113). A first cut
  # set two globals here; the caller reads the demand through `$( … )`, i.e. in a SUBSHELL, so both
  # were gone by the time the ledger decision ran and `set -u` killed the pass with "unbound variable".
  # A side channel that a subshell silently drops is the same class of defect as a value nobody read:
  # the output IS the channel, and the caller strips the row it recognises.
  out="$(gh api "repos/$REPO/actions/runs/$rid/jobs?per_page=100" --paginate \
        --jq '(if ((.jobs|type) == "array") then "#jobs\t\(.jobs|length)" else empty end), ([(.jobs // [])[]|select(.status=="queued")|.labels|sort|join(",")]|unique|.[])' 2>"$GH_ERR")" || return 1
  [ -n "$out" ] || return 0
  # Every OTHER line is one QUEUED JOB's set, and each must be spellable on its own: a job whose set
  # cannot be spelled is an UNMEASURED demand, never a claim about matching (checked per line, because
  # a multi-job run is now several lines — see DEMAND_LABELS).
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    case "$l" in
      '#jobs'$'\t'*)
        page_jobs="${l#*$'\t'}"
        case "$page_jobs" in ''|*[!0-9]*) return 2 ;; esac
        jobs_measured=1
        jobs_total=$((jobs_total + page_jobs))
        continue ;;
    esac
    case "$l" in *[!A-Za-z0-9._,+-]*) return 2 ;; esac
    sets=$((sets+1))
    labels_out="$labels_out$l
"
  done <<<"$out"
  # The measured total rides out on ONE row (never one per page: the caller compares it as a number,
  # and a per-page row would make a multi-page run look like N readings). It is absent — not zero —
  # when the body carried no page row at all, because an ABSENT reading must never be read as "zero
  # jobs": zero is the claim that makes a ghost permanent.
  [ "$jobs_measured" = 1 ] && printf '#jobs\t%s\n' "$jobs_total"
  # ⛔ A BODY CARRYING ONLY A `#jobs` ROW IS A GHOST, NOT A FAILURE (agent-infra#4113): the pre-ledger
  # function returned 2 here because a non-empty body always meant at least one label line. With the
  # page row a readable zero is spelled explicitly, so rc 0 with NO label output keeps its #2344
  # meaning — "readable, nothing queued" — while the total rides along in the page row above.
  [ "$sets" -gt 0 ] || return 0
  printf '%s' "${labels_out%$'\n'}"
}

# ts_age <RFC-3339 UTC stamp> — seconds since that stamp, on stdout.
# rc 1 when the stamp does not parse or is in the FUTURE (a clock skew no reading can resolve). Pure
# extraction of the one computation this file already did inline for the queue head, so the ghost
# ledger's age floor and the throughput leg's age can never be measured on two different clocks.
ts_age() {
  [ -n "$1" ] || return 1
  python3 -c '
import datetime, sys
t = sys.argv[1]
try:
    d = datetime.datetime.strptime(t, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
except ValueError:
    sys.exit(1)
age = int(datetime.datetime.now(datetime.timezone.utc).timestamp() - d.timestamp())
if age < 0:
    sys.exit(1)
print(age)
' "$1" 2>/dev/null
}

# ts_is_old <stamp> — is this run OLD ENOUGH for its zero-job reading to be terminal?
# rc 0 = yes (age >= GHOST_TRUST_AFTER_S), rc 1 = no / unparseable (so it is NEVER remembered).
ts_is_old() {
  local age
  age="$(ts_age "$1")" || return 1
  case "$age" in ''|*[!0-9]*) return 1 ;; esac
  [ "$age" -ge "$GHOST_TRUST_AFTER_S" ]
}

# ghost_ledger_load — the remembered ghost ids, SPACE-WRAPPED on GHOST_LEDGER (`" 4001 4002 "`) so a
# membership test is one `case` glob and no per-candidate subprocess.
# ⛔ AN UNPARSEABLE LEDGER IS DISCARDED WHOLE, AND THAT IS THE FAIL-CLOSED DIRECTION: a partially
# trusted ledger could discount a run nobody proved, which understates demand and strips the pool
# during a real stall. Discarding costs reads; trusting costs a false "nothing is waiting".
ghost_ledger_load() {
  local line id stamp age fresh=0 stale=0 skewed=0 now bad=0
  GHOST_LEDGER=""
  [ -f "$GHOST_LEDGER_FILE" ] || return 0
  now="$(date +%s)"
  while IFS=' ' read -r id stamp line; do
    [ -n "$id" ] || continue
    # ⛔ TWO FIELDS, BOTH CHECKED (agent-infra#4113 cycle 2, P1). `id` and `epoch` must each be digits and
    # NOTHING else may follow (a third field traps a row with extra columns, which an older format or a
    # hand edit would produce; a row with NO stamp is a proof nobody dated — exactly the shape that must
    # not be trusted). A file that does not parse is discarded WHOLE — see the header.
    bad=0
    case "$id" in ''|*[!0-9]*) bad=1 ;; esac
    case "$stamp" in ''|*[!0-9]*) bad=1 ;; esac
    # ⛔ A STAMP THAT CANNOT BE AN EPOCH IS NOT A DATEABLE PROOF (review cycle 4, P2 — measured). `date +%s`
    # writes 10 digits until 2286, so 11+ digits is already a format violation; it must be REFUSED here
    # rather than left to the arithmetic below, because bash's `$(( ))` is 64-bit and WRAPS. Measured with
    # now=1700000000: a 20-digit stamp gave `age = now - stamp` = -7766279629752241919, i.e. NEGATIVE, so
    # the expiry test read FALSE; and `[ "$stamp" -gt "$now" ]` ERRORS on an operand beyond intmax, so the
    # future-stamp arm never fired either. Both tests false is "not stale" — the entry is trusted, the run
    # is never re-read, and the cycle-2 P0 (a run that gains jobs while staying `queued`, discounted
    # forever, certifying "nothing is waiting") re-opens through the parse instead of through the clock.
    # The bound is the length, not the value: 10 digits fits int64 with room to spare, so no accepted row
    # can wrap, and the `??????????`-plus-one idiom matches the knob guards above.
    case "$stamp" in ???????????*) bad=1 ;; esac
    case "$line" in '') ;; *) bad=1 ;; esac
    if [ "$bad" = 1 ]; then
      log "ghost ledger UNREADABLE (bad line: '${id} ${stamp} ${line}') — DISCARDING the whole ledger: a run may be discounted only from a ledger that parsed, so every candidate is re-read this pass"
      GHOST_LEDGER=""; return 1
    fi
    age=$(( now - stamp ))
    # ⛔ A PROOF OLDER THAN GHOST_REPROVE_AFTER_S IS DROPPED HERE, not read around (cycle-2 P0): it
    # simply is not a ghost this pass, so the run is re-read and, if still zero-job, re-proven and
    # re-stamped. A FUTURE stamp (clock skew) is treated the same way — it is not a proof this pass can
    # date, and trusting it would make the entry immortal.
    if [ "$stamp" -gt "$now" ]; then
      skewed=$((skewed + 1)); continue
    fi
    if [ "$age" -ge "$GHOST_REPROVE_AFTER_S" ]; then
      stale=$((stale + 1)); continue
    fi
    GHOST_LEDGER="$GHOST_LEDGER $id"
    fresh=$((fresh + 1))
  done < "$GHOST_LEDGER_FILE"
  GHOST_LEDGER="$GHOST_LEDGER "
  [ "$stale" -gt 0 ] && log "ghost ledger: $stale of $((fresh + stale + skewed)) proof(s) EXPIRED (older than ${GHOST_REPROVE_AFTER_S}s) — those runs are re-read this pass and re-proven"
  # ⛔ SKEW IS NAMED SEPARATELY (review cycle 3, P2): a future-dated stamp is dropped for a DIFFERENT
  # reason than age, and reporting it as "older than Ns" tells an operator debugging a clock the opposite
  # of what happened.
  [ "$skewed" -gt 0 ] && log "ghost ledger: $skewed of $((fresh + stale + skewed)) proof(s) SKEWED (stamped in the FUTURE) — those runs are re-read this pass and re-proven"
  return 0
}

# ghost_ledger_stamp <id> — the epoch at which this run's proof was made, or empty.
# A HIT WHOSE STAMP CANNOT BE READ IS NOT A HIT: the caller re-reads the run. That is the fail-closed
# direction and it costs one read, where guessing would cost a claim.
ghost_ledger_stamp() {
  awk -v id="$1" '$1 == id { print $2; exit }' "$GHOST_LEDGER_FILE" 2>/dev/null
}

# ghost_ledger_write <id:stamp pairs> — persist "<id> <epoch>" rows (deduped by id, first stamp wins).
# ⛔ WRITTEN VIA A TEMP FILE AND `mv`, so a pass killed mid-write cannot leave a half-written ledger
# that the next pass must discard (a discard is safe, but it throws away proofs and costs reads).
# ⛔ A READ VERB DOES NOT WRITE IT (--dry-run): the ledger is a cache of read results like the verdict
# file, but a read-out-loud verb must leave the box exactly as it found it, and losing one pass of
# proofs is free — the next scheduled pass re-proves them.
ghost_ledger_write() {
  local pairs="$1" pair id stamp out="" seen=""
  [ "$DRY" = 1 ] && return 0
  for pair in $pairs; do
    id="${pair%%:*}"; stamp="${pair#*:}"
    case "$id" in ''|*[!0-9]*) continue ;; esac
    case "$stamp" in ''|*[!0-9]*) continue ;; esac
    # ⛔ DEDUPE ON THE **ID**, NOT ON THE PAIR (agent-infra#4113 cycle 2, found while pinning the stamp
    # rule). The first cut kept ` out ` as a list of `id:stamp` PAIRS and tested `*" $id "*` against it —
    # which can never match "4001:1794…", so the SAME run entering twice with two different stamps (the
    # hit path and the carry-forward path both append it) produced TWO rows. A second row is not harmless:
    # each row is a proof claim about the same run, and the loader trusts whichever it reads, so the file
    # would grow one row per pass and re-assert a stale stamp beside a fresh one.
    case " $seen " in *" $id "*) continue ;; esac
    seen="$seen $id"
    out="$out $id:$stamp"
  done
  if [ -z "$out" ]; then
    # ⛔ THE FILE IS WRITTEN EVEN WHEN IT IS EMPTY, DELIBERATELY: "the ledger says nothing is remembered"
    # and "there is no ledger" must not be the same reading to an operator (this suite asserts the first,
    # and a `wc -l` on an absent file is an error, not a zero). It is one byte-zero write on a pass that
    # already wrote a verdict file.
    { : > "$GHOST_LEDGER_FILE"; } \
      || log "ghost ledger WRITE FAILED -> ${GHOST_LEDGER_FILE} — the ledger could not be cleared; prove-or-remember is degraded for the passes that follow"
    return 0
  fi
  { printf '%s\n' $out | while IFS= read -r _row; do printf '%s %s\n' "${_row%%:*}" "${_row#*:}"; done > "$GHOST_LEDGER_FILE.tmp" && mv -f "$GHOST_LEDGER_FILE.tmp" "$GHOST_LEDGER_FILE"; } \
    || log "ghost ledger WRITE FAILED -> ${GHOST_LEDGER_FILE} — the proved ghosts are NOT remembered; every pass re-reads them (cost, not a wrong claim)"
}

# ⛔ `queue_demand()` IS GONE (agent-infra#2344), and with it a contract that had no caller left: the
# "any empty answer is unmeasured" wrapper existed for the pre-#2344 head/newest read, which the head
# scan replaced with `run_queued_demand` — the caller that MUST tell a ghost from a failed read. A
# retained wrapper would have been dead code whose docstring claimed a live contract; the one thing
# worth keeping from it is its old rule, stated here: to anything that only wants LABELS, a ghost
# run, an unspellable set and a failed read are indistinguishable, so all three are "unmeasured".

# capacity_verdict <mode> — the CAPACITY answer from the counts above.
# rc 0 = no capacity deny · rc 1 = DENY (this pass may not certify healthy capacity).
# ⛔ THE MODE GATES THE DENY, and that is not incidental — it is what keeps the gate from fighting
# the recorded #2327 decision. In mode=github the pool is STRIPPED ON PURPOSE, so "no online runner
# offers ubuntu-latest" is the CORRECT state and denying on it would re-engage the fallback on every
# healthy tick, forever. Only in mode=local is the pool supposed to serve, and only there is
# "nothing online can take the demand" a conclusive fault.
# pool_claims_demand — is there ONE registration that could serve ONE queued job's whole label set?
# rc 0 = yes, the pool claims this work (so "nobody online can take it" is a fault of the pool).
# rc 1 = no / cannot tell, so the deny must NOT be made.
# ⛔ THE CLAIM AND THE MATCH ARE STATEMENTS ABOUT THE SAME MACHINE (#3002 review P2, round 3). Testing
# the demand against the UNION of every registration's labels made a demand that NO SINGLE machine could
# ever take read as claimed — `gpu,ubuntu-latest` "covered" by an idle `ubuntu-latest` runner plus an
# offline `gpu` one — so the deny fired for work the pool could never serve. That is the same defect the
# claim rule was carved out to prevent, re-entered through the union. Both sides are now per set.
# ⛔ A MATCH WE CANNOT TRUST IS NOT A CLAIM (#3002 review P1): an ambiguous label set makes the split
# untrustworthy, and a truncated label must never be read as "the pool does not offer this" — refuse
# rather than guess.
# ⛔ THE FALLBACK LABEL is the one label the gate ITSELF stamps, so a POOL MEMBER (a registration
# carrying a pool marker — the only kind `managed_ids` will relabel) may claim a job that asks for it
# before the relabel lands, and must, or a just-engaged fallback would read as `stranded` in the window
# before the PUTs land. A registration with NO marker is never relabelled, so it gets no such credit.
pool_claims_demand() {
  local set have
  [ -n "$DEMAND_LABELS" ] || return 1
  [ "$CENSUS_LABEL_AMBIGUOUS" = 0 ] || return 1
  [ -n "$CENSUS_REGISTRATIONS" ] || return 1
  while IFS= read -r set; do
    [ -n "$set" ] || continue
    while IFS= read -r have; do
      [ -n "$have" ] || continue
      if offers_all "$have" "$set"; then return 0; fi
      case "$have" in
        *"$POOL_LABEL_ARM64"*|*"$POOL_LABEL_X64"*)
          offers_all "$have,$FALLBACK_LABEL" "$set" && return 0 ;;
      esac
    done <<<"$CENSUS_REGISTRATIONS"
  done <<<"$DEMAND_LABELS"
  return 1
}

capacity_verdict() {
  local m="$1" online demand_usable demand_usable_early
  online=$((CENSUS_ON_IDLE + CENSUS_ON_BUSY))
  # A demand is usable as EVIDENCE only when it was measured AND the split that matched it is sound
  # (an ambiguous label set makes every MATCH untrustworthy — never the deny's evidence).
  demand_usable_early=0
  [ -n "$DEMAND_LABELS" ] && [ "$CENSUS_LABEL_AMBIGUOUS" = 0 ] && demand_usable_early=1
  if [ "$queued" -eq 0 ]; then CENSUS_VERDICT=absorbing; return 0; fi
  if [ "$online" -eq 0 ]; then
    # Registrations that never came online. This is the third state, and it is the one a count of
    # registrations hides: measured 2026-10-28 12:54Z, daniel-ospina/agent-infra held 8
    # registrations with 2 online and 6 offline, and every reading the gate made was compatible
    # with healthy.
    # ⛔ THE CLAIM RULE APPLIES TO THIS ARM TOO (#3002 review P1, third round): a demand the pool never
    # advertised (a `macos-latest` head, say) is not "registration exists, nothing online can serve the
    # work" — it is work this pool was never supposed to serve, and denying on it pins mode=local on a
    # healthy repo for as long as that run heads the queue. One rule, both deny candidates.
    if [ "$m" = local ] && [ "$demand_usable_early" = 1 ] && pool_claims_demand; then CENSUS_VERDICT=stranded; return 1; fi
    CENSUS_VERDICT=all-offline; return 0
  fi
  # ⛔ AN AMBIGUOUS LABEL SET NEVER DENIES (#3002 review P1). `label_ambiguity=1` means a label carried
  # the comma this pass splits on, so the split — and therefore every demand MATCH and every claim made
  # from the OFFERED union — is untrustworthy. A match we cannot trust must not become the evidence for
  # a `stranded` deny; it NARROWS the claim to the runner STATES instead, which is exactly the reading
  # the mode=github arm below already takes for a demand that could not be measured. Fail-closed here
  # means "make no deny", not "refuse the pass".
  demand_usable="$demand_usable_early"
  # ── THE ONE DENY ARM, and its scope is two conditions, not one ────────────────────────────────
  # mode=local: the pool is SUPPOSED to serve. And `pool_claims_demand`: the work it is supposed to
  # serve is THIS work. "Not one online runner can accept the queue's demand" is a fault of the pool
  # only when the pool advertised that demand; otherwise it is a `macos-latest`/`gpu`/matrix job the
  # pool never claimed, and denying on it pinned mode=local on a healthy repo forever (#3002 review
  # P1). When the deny does not apply the reading narrows to the runner STATES, which is exactly the
  # narrowing the unmeasurable-demand arm already takes — no claim is invented, and none is dropped.
  # This is #2931's mechanism, made measurable without admin.
  if [ "$m" = local ] && [ "$demand_usable" = 1 ]; then
    if [ "$CENSUS_DEMAND_IDLE" -eq 0 ] && [ "$CENSUS_DEMAND_BUSY" -eq 0 ] && pool_claims_demand; then
      CENSUS_VERDICT=stranded; return 1
    fi
  fi
  # ── THE STATE READING, ONE ARMSET FOR EVERY ARM THAT DOES NOT DENY ────────────────────────────
  # mode=github (pool stripped by design, #2327), an unmeasurable/untrustworthy demand, or mode=local
  # with a demand the pool never claimed: the pool's LABEL SET is not evidence, so the verdict is the
  # pool's own state.
  # ⛔ IDLE IS TESTED BEFORE BUSY (#3002 review P1, and again in round 3). `saturated` means EVERY
  # ONLINE runner is busy, so a pool with idle runners must never be labelled with it — and `saturated`
  # is a CERTIFYING word (the success writer routes it to "GitHub Actions healthy"), so the mislabel is not
  # cosmetic: it restores the very "9 busy while 7 idle" reading this instrument exists to remove.
  # ⛔ THE TWO ARMS USED TO READ THE STATES SEPARATELY, and that divergence produced the same defect
  # twice: the demand arm returned `saturated` whenever no DEMAND-matching runner was idle, even with
  # other online runners idle — so 1 busy + 7 idle printed `capacity=saturated` and certified. There is
  # now ONE state reading for every non-denying arm, so the two cannot disagree again. `DEMAND_IDLE`
  # needs no test of its own: a demand-matching idle runner IS an idle runner (census_classify only
  # counts it for `online` rows), so it is a SUBSET of `ON_IDLE`, and `demand_usable && DEMAND_IDLE>0`
  # was subsumed rather than kept as dead code.
  if [ "$CENSUS_ON_IDLE" -gt 0 ]; then CENSUS_VERDICT=idle-unused; return 0; fi
  if [ "$CENSUS_ON_BUSY" -gt 0 ]; then CENSUS_VERDICT=saturated; return 0; fi
  # Unreachable while online>0 (idle+busy == online), and deliberately NON-CERTIFYING: if a future
  # count ever became inconsistent, the one thing this default must never do is certify.
  CENSUS_VERDICT=idle-unused; return 0
}

# ── health probe ────────────────────────────────────────────────────────────────
# Unhealthy if: the Actions component is not operational, OR an incident mentions
# Actions, OR the queued backlog exceeds the threshold, OR the queue is NOT BEING
# ABSORBED (agent-infra#2904 — work queued past the stall floor while nothing at all
# is executing). The component alone is NOT sufficient — a live Actions incident has
# been observed with the component still reading "operational" — and neither are
# length-and-status alone: a run sat queued 3 h against an operational component, no
# incident and a queue under the length threshold, with no runner able to take it.
probe_status() {
  curl -fsS --max-time 20 https://www.githubstatus.com/api/v2/summary.json 2>/dev/null || return 1
}

evaluate() {
  local summary queued comp incident parsed
  # ⛔ DECLARED AT THE TOP, not where they are first assigned (agent-infra#2344). The head scan runs
  # BEFORE the census and sets these; a `local X=0` further down would RESET the count the scan had
  # already computed — a global re-declared mid-function is still a re-initialisation.
  local QUEUE_GHOSTS=0 queued_demanding=${queued:-0} candidates scanned scan_exhausted cand cand_id cand_created cand_demand cand_rc
  local demand_head_id demand_head_created oldest_created head_run_id

  summary="$(probe_status)" || { log "status probe FAILED (network/status api)"; return 2; }

  parsed="$(printf '%s' "$summary" | python3 -c '
import json,sys
d=json.load(sys.stdin)
comp="?"
for c in d.get("components",[]):
    if c.get("name")=="Actions":
        comp=c.get("status","?")
inc=[i for i in d.get("incidents",[]) if "actions" in (i.get("name","")+i.get("impact","")).lower()]
print(comp, len(inc))
' 2>/dev/null)" || { log "status summary parse FAILED (python)"; return 2; }
  # ⛔ SHAPE-CHECK THE CAPTURED VALUE. `read -r a b <<<""` returns 0 for an empty here-string, so the
  # guard that used to hang off `read` could never fire: a json.load failure left comp="" — which
  # is NOT "operational", so the gate returned 1 (unhealthy) and ACTED on it, relabelling the pool
  # and routing CI onto this box. That is the opposite of what the header promises (`2
  # could-not-measure (fail-closed: changing nothing)`). It also catches python's `comp="?"`
  # fallback, so a githubstatus schema change is unreadable rather than "not operational".
  #
  # ⛔ `[:blank:]`, NOT `[:space:]` (review B1). The inline python prints `comp` and the incident
  # count SPACE-separated, so a status that is `null`/`""` yields `" 0"` — and `read`, which strips
  # leading IFS whitespace, turns that into `comp="0"`, not `""`. Admitting a newline let a status
  # containing one truncate the line so the incident field vanished. Neither is a readable summary.
  case "$parsed" in ''|*[!A-Za-z0-9_[:blank:]]*) log "status summary unreadable: ${parsed:0:120}"; return 2 ;; esac
  read -r comp incident <<<"$parsed"

  # ⛔ BOTH FIELDS MUST BE STRICTLY READABLE (review B1). `comp` was compared verbatim and
  # `incident` was never checked at all — `${incident:-0}` read an EMPTY count as "0 incidents", so
  # a summary whose second field did not parse reported HEALTHY while an Actions incident was live
  # (`fallback_off` would then relabel the pool off `ubuntu-latest` exactly when GitHub-hosted is
  # degraded). A component status outside GitHub's documented set — `None`, `""`, `"?"`, or any
  # future value — is a schema change, i.e. could-not-measure (2), never "unhealthy" (1): acting on
  # an unread status relabels the pool. Only the four non-operational statuses fall through to 1.
  # `comp` is checked FIRST: when the status is unreadable the space-separated print leaves the
  # incident field empty too, and naming the status is the more useful of the two reasons.
  case "$comp" in
    operational|degraded_performance|partial_outage|major_outage|under_maintenance) ;;
    *) log "actions component UNREADABLE ('${comp}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  case "$incident" in '' | *[!0-9]*) log "incident count UNREADABLE ('${incident}') — FAIL-CLOSED, changing nothing"; return 2 ;; esac
  # ⛔ ONE READ CARRIES BOTH QUEUE FACTS (agent-infra#2904): the count the existing leg already
  # used, and the `created_at` of the OLDEST queued run the throughput leg needs. `per_page=$QUEUE_PAGE`
  # rather than 1 so the page holds the whole queue and `min(created_at)` is the true head of it.
  # ⛔ AND THE ROW ORDER, so the head scan (agent-infra#2344) can walk the queue oldest-first from
  # ONE read instead of a second page fetch: `id,created_at` pairs, `;`-joined, oldest first. The
  # whole page is emitted and the SCAN bound is applied in the shell, so the read has one shape and
  # the bound has one home (a jq-level slice would put the same number in two places).
  # ⛔ THE PAGE CAP CAN HIDE THE OLDEST RUN (review P2 — this used to be asserted in prose only).
  # The runs endpoint is newest-first, so a queue LARGER than the page yields the newest page's min,
  # i.e. a LOWER BOUND on the head age. That was previously claimed to be harmless because "such a
  # queue is already >= QUEUE_THRESHOLD" — TRUE AT THE OLD DEFAULT 60 (the `QUEUE_THRESHOLD` declaration now ships 10 on the
  # 2026-11-02 owner ruling), FALSE whenever an operator raises QUEUE_THRESHOLD above the page size,
  # and the operator-invisible result was a gate that read a 150-deep queue as healthy on a 60 s head. The length leg still decides first (it returns 1 on
  # `queued >= QUEUE_THRESHOLD`), so the saturated page only matters where NOTHING can decide —
  # that case is now refused by name, before the throughput leg, further down.
  queue_row="$(gh api "repos/$REPO/actions/runs?status=queued&per_page=$QUEUE_PAGE" \
      --jq '[.total_count, (([.workflow_runs[]]|min_by(.created_at)|.created_at)//""), (([.workflow_runs[]]|min_by(.created_at)|.id)//""), (([.workflow_runs[]]|sort_by(.created_at)|map("\(.id),\(.created_at)"))|join(";"))]|@tsv' 2>"$GH_ERR")" \
    || { log "queue probe FAILED (gh api) — FAIL-CLOSED, changing nothing; $(head -c 300 "$GH_ERR" 2>/dev/null)"; return 2; }
  # ⛔ gh's stderr IS CAPTURED HERE, for the reason the in-progress read nine lines below states and
  # this read was the STRAGGLER on (agent-infra#1704's class, which fixed the sibling and left this
  # one): "a failure reported without what the API said is a failure nobody can act on". This read
  # shipped `2>/dev/null` and logged exactly `queue probe FAILED (gh api)` — no reason — while being
  # the gate's SINGLE MOST IMPORTANT read, the one every leg below depends on. MEASURED
  # 2026-11-17T12:25:27Z: the fleet was handed that reasonless line on a pass that failed at the queue
  # read while the shared REST pool sat at `core=0/5000`. `API rate limit exceeded` (wait for the
  # reset, change nothing) and a TLS/network fault (repair the host) call for OPPOSITE actions, and
  # the log could not tell an operator which one it was looking at. The failure is FAIL-CLOSED either
  # way (`return 2`, changing nothing); only its REASON is now published, so the next pass that cannot
  # measure says why. Bounded to 300 bytes like every other captured reason in this file.
  # FOUR fields from one read: the count the length leg uses, the oldest run's `created_at`, the
  # oldest run's id, and the whole page ORDERED OLDEST-FIRST (`id,created_at` pairs). The order is
  # what the head scan walks (agent-infra#2344), and the id/age are what it falls back to when a
  # proxy drops the new field. ⛔ THE RUN ID IS ALSO THE DEMAND READ's handle (agent-infra#2931 —
  # "which label is the queue asking for" is answerable with `actions:read`, which the fleet token
  # HAS, even where the runner inventory is 403). Extra fields are optional: a two-field body still
  # parses, and an absent field leaves one question unmeasured instead of failing a pass that needs
  # nothing else from it.
  local q1 q2 q3 q4 queue_rows all_rows _p _need _got _more _more_rows _first _cand_ids _led _led_stamp reads cand_raw cand_jobs_measured cand_jobs_total queue_covered queue_rows_count cand_stamp
  IFS=$'\t' read -r q1 q2 q3 q4 <<<"$queue_row"
  queued="${q1:-}"; oldest_created="${q2:-}"; head_run_id="${q3:-}"; queue_rows="${q4:-}"
  # ⛔ THE SECOND READ IS THE ABSORPTION FIELD, and it is the ONLY input the throughput leg adds
  # (#2904). `in_progress` is the count of runs GitHub is currently executing for this repo; in
  # mode=github that is hosted executing, because the pool does not advertise `ubuntu-latest` and no
  # workflow asks for a `self-hosted` label. One extra API call per scheduled pass. gh's stderr is
  # captured so a failed read CARRIES ITS REASON (the #1704 enumeration lesson: a failure reported
  # without what the API said is a failure nobody can act on).
  in_progress_raw="$(gh api "repos/$REPO/actions/runs?status=in_progress&per_page=1" --jq '.total_count' 2>"$GH_ERR")" \
    || { log "in-progress probe FAILED (gh api) — FAIL-CLOSED, changing nothing; $(head -c 300 "$GH_ERR" 2>/dev/null)"; return 2; }
  in_progress="${in_progress_raw%%$'\n'*}"

  # ⛔ THE SHAPE CHECK NOW PRINTS THE VALUE AS `queued=<value>` (agent-infra#2344): the probe line
  # below carries the SCAN's result and can only be written once `queued` is a number, so this
  # message is what an unreadable count is reported by — and it names the value the same way the
  # probe line does, so "the gate printed the value it could not read" stays true on both paths.
  # ⛔ SHAPE-CHECK THE COUNT TOO (agent-infra#1704). `comp` was shape-checked; `queued` was not, so
  # a successful probe that yielded `null`/empty (a schema change, a proxy body, a truncated read)
  # made `[ "$queued" -ge "$QUEUE_THRESHOLD" ]` ERROR (status 2) — and the `||` chain reads a failed
  # test as FALSE, i.e. HEALTHY. "Healthy" means want=github -> `fallback_off`, which RELABELS the
  # local pool: a state change taken on a value that was never read. A count that is not a
  # non-negative integer is unreadable, so this is could-not-measure (return 2) — never healthy.
  case "$queued" in
    '' | *[!0-9]*) log "queued count UNREADABLE (queued=${queued}) — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac

  # ⛔ THE THRESHOLD IS THE OTHER OPERAND OF THE SAME NUMERIC TEST (review D1), so an unreadable
  # value makes `[ "$queued" -ge "$QUEUE_THRESHOLD" ]` ERROR — and the `||` chain reads that as
  # false, i.e. HEALTHY — relabelling the pool, advancing the state file and notifying on a value
  # that was never read. The launchd job never sets CI_GATE_QUEUE_THRESHOLD (the plist carries only
  # PATH/HOME), so this is reachable from an env-overriding caller rather than from the schedule;
  # the read is refused either way.
  #
  # ⛔ DIGITS ALONE IS NOT THE PREDICATE `[ -ge ]` NEEDS (review B2-2). A digit string longer than
  # `intmax` passes a character-class guard and STILL errors the comparison, which the `||` chain
  # reads as false — the same fail-open one step later (measured: a 26-digit threshold relabelled
  # the pool, advanced the state file and notified, exit 0). So the bound is the number of digits,
  # on BOTH operands: 9 digits cannot exceed intmax on any platform bash's `[` supports, and no real
  # queued-run count approaches it. Anything larger is out of range, not a measurement.
  case "$queued" in ??????????*) log "queued count OUT OF RANGE ('${queued}') — FAIL-CLOSED, changing nothing"; return 2 ;; esac
  case "$QUEUE_THRESHOLD" in
    '' | *[!0-9]*) log "queue threshold UNREADABLE ('${QUEUE_THRESHOLD}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*) log "queue threshold OUT OF RANGE ('${QUEUE_THRESHOLD}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac

  # ── THE CANDIDATE LIST MUST COVER THE QUEUE (agent-infra#4113) ────────────────────────────────
  # ⛔ THE WALK CANNOT FIND A HEAD IT CANNOT SEE. The runs endpoint is newest-first, so the single
  # read above is the NEWEST $QUEUE_PAGE queued runs, and the question the scan asks ("which queued run
  # is the OLDEST with a queued job?") is exactly the one that page cannot answer. Measured
  # 2026-11-17T11:16Z on daniel-ospina/tortoise: 201 queued, and the queue's genuinely oldest demanding
  # run (2026-11-05T16:29Z) sat on page 2 — so the pre-fix scan walked a newest-100 window whose oldest
  # row was 2026-11-11T20:47Z, all ghosts, and refused on EVERY pass.
  # The extra pages cost one list call per $QUEUE_PAGE runs (2 for that queue) and nothing is read that
  # the legs could not use: the length leg's threshold bounds how many demanding runs can matter. The
  # rows are assembled into ONE list of DISTINCT runs (deduped by id — the pages are separate snapshots
  # of a live newest-first list, so a run can be served twice as the window shifts), re-sorted GLOBALLY
  # (a per-page sort only orders within a page) and never trimmed: a count greater than the reported
  # depth is refused as contradictory, because the alternative — slicing to fit — drops rows, and the
  # row it drops can be the head (agent-infra#4113 review, P0).
  # ⛔ `queue_covered` IS WHAT THE PASS LATER OWES AN ANSWER FOR (see the saturated-page refusal): it is
  # the statement "this pass read a row for every run the count reported", and it is the ONE thing that
  # separates a measured head from a lower bound. It is cleared at entry, so the degraded bodies (no
  # row order) cannot inherit it.
  queue_covered=0
  if [ -n "$queue_rows" ] && [ "$queued" -gt "$QUEUE_PAGE" ]; then
    case "$QUEUE_MAX_PAGES" in
      '' | *[!0-9]*) log "queue read page cap UNREADABLE ('${QUEUE_MAX_PAGES}') — FAIL-CLOSED, changing nothing"; return 2 ;;
      ??????????*)  log "queue read page cap OUT OF RANGE ('${QUEUE_MAX_PAGES}') — FAIL-CLOSED, changing nothing"; return 2 ;;
      0)            log "queue read page cap is ZERO ('${QUEUE_MAX_PAGES}') — the queue could never be covered, so this would disarm the read rather than bound it; FAIL-CLOSED, changing nothing"; return 2 ;;
    esac
    all_rows="$queue_rows"
    _got="$(printf '%s' "$queue_rows" | tr ';' '\n' | grep -c .)"
    _need=$(( (queued + QUEUE_PAGE - 1) / QUEUE_PAGE ))
    if [ "$_need" -gt "$QUEUE_MAX_PAGES" ]; then
      log "queue ($queued) needs $_need page(s) of $QUEUE_PAGE runs to be covered, beyond the ${QUEUE_MAX_PAGES}-page read cap — FAIL-CLOSED, changing nothing; raise QUEUE_MAX_PAGES' default in this file, and only with a measurement of the queue's real depth, because each page is one more list call on every pass"
      return 2
    fi
    _p=1
    while [ "$_p" -lt "$_need" ] && [ "$_got" -lt "$queued" ]; do
      _p=$((_p + 1))
      # ⛔ ONE SHAPE PER FIELD, AS ABOVE: this read asks only for the row order, because the count and
      # the oldest stamp belong to the FIRST page (a later page's min is not the queue's oldest).
      # ⛔ THE SORT IS OVER THE ARRAY, NOT INSIDE IT (#4116 review, P0 — a one-token edit that made
      # the ENTIRE multi-page read impossible). `sort_by` is `map([f])|sort` over its INPUT, so
      # `[.workflow_runs[] | sort_by(.created_at)]` sorts EACH RUN — and a run object indexed by a
      # string field of a NUMBER is a RUNTIME error, so `gh` exited non-zero on EVERY non-empty page.
      # On any queue deeper than $QUEUE_PAGE (tortoise's measured 178-216 is exactly the case this leg
      # exists for) that fired the `read FAILED` arm below and the gate refused every pass — the
      # pinned state of #4113 re-worded, not fixed. The bracket closes BEFORE `sort_by`, exactly as
      # the first page's program above does it. Verified against jq itself: the pre-fix program exits
      # 5 with `Cannot index number with string "created_at"` on a real two-row body, this one exits 0.
      _more="$(gh api "repos/$REPO/actions/runs?status=queued&per_page=$QUEUE_PAGE&page=$_p" \
          --jq '([.workflow_runs[]]|sort_by(.created_at)|map("\(.id),\(.created_at)"))|join(";")' 2>"$GH_ERR")" \
        || { log "queue page $_p read FAILED (gh api) — FAIL-CLOSED, changing nothing; $(head -c 300 "$GH_ERR" 2>/dev/null)"; return 2; }
      _more_rows="$(printf '%s' "$_more" | tr ';' '\n' | grep -c .)"
      # A page that answers nothing ENDS the list: the truncation it implies is refused below, by the
      # branch that already owns that diagnosis — never read as "the queue ends here".
      [ "$_more_rows" -gt 0 ] || break
      all_rows="$all_rows;$_more"
      _got=$((_got + _more_rows))
    done
    # ⛔ DEDUPED AND COUNTED, NEVER TRIMMED (agent-infra#4113 review, P0 — this was a SLICE, and the
    # slice was a FAIL-OPEN). Pages are fetched seconds apart from a live, newest-first list, so the
    # window SHIFTS between calls and one run can be served twice — deduping by run id is what makes
    # the assembled list a set of runs. The first cut instead did `awk 'NR<=queued'`, i.e. it TRIMMED the
    # extra rows to the reported depth to keep "scanned <= queued" true. That clamp silenced the
    # contradiction check BELOW (which can never fire on a list that cannot exceed the depth) and, far
    # worse, it DROPPED rows — and a dropped row is exactly where the head can be: MEASURED against this
    # very code, a queue reported 150 deep with 151 rows assembled (page 2 one row longer than it should
    # be, that row being the one with a queued job) logged "nothing is waiting for a runner",
    # `ghost_runs=150`, and never read that run. So the assembled list must never be trimmed, and a
    # count GREATER than the reported depth is refused as the contradiction it is.
    queue_rows="$(printf '%s' "$all_rows" | tr ';' '\n' | awk -F, 'NF && !seen[$1]++' | LC_ALL=C sort -t, -k2,2 -k1,1n | paste -sd';' -)"
    queue_rows_count="$(printf '%s' "$queue_rows" | tr ';' '\n' | grep -c .)"
    if [ "$queue_rows_count" -gt "$queued" ]; then
      log "queue reading INCONSISTENT: the covered read assembled $queue_rows_count distinct run(s) for a queue the API reports as $queued deep — FAIL-CLOSED, changing nothing; a page longer than its own depth is REFUSED here, never trimmed, because trimming drops rows and a dropped row is exactly where the head can be"
      return 2
    fi
    # The oldest row of the COVERED list is the head the degraded-body fallback ages — recomputed here
    # so fields 2/3 and field 4 cannot disagree about which run is oldest (the single-page body's
    # `min_by` is the same statement over the same rows, so this only ever sharpens it).
    _first="${queue_rows%%;*}"
    case "$_first" in
      *,*) oldest_created="${_first#*,}"; head_run_id="${_first%%,*}" ;;
    esac
  fi
  queue_rows_count="$(printf '%s' "$queue_rows" | tr ';' '\n' | grep -c .)"
  [ "$queue_rows_count" -ge "$queued" ] && queue_covered=1
  # ── THE HEAD SCAN: WHICH QUEUED RUN IS THE QUEUE'S ACTUAL HEAD? (agent-infra#2344) ──────────────
  # ⛔ THE QUESTION THIS ANSWERS, and why the answer was wrong before it existed. The throughput
  # leg's age came from `min(created_at)` over `status=queued`, i.e. from the oldest run that is
  # REPORTED as queued — and GitHub keeps a run whose jobs were never created in that state
  # permanently (measured 2026-11-06: three runs on daniel-ospina/agent-infra created 2026-10-07
  # were still `queued` 30 days later with zero jobs, so the leg measured 2,612,687 s of "queue
  # wait" on a repo whose real demand was hours old). A run is demand for a RUNNER only if it has a
  # job in `queued` status; nothing else can be scheduled, and nothing else is evidence that a
  # runner is missing. So the head is the OLDEST run that has one, and each run in front of it that
  # provably has none is a ghost — counted, reported, and excluded from the length leg too (it is a
  # run that will never occupy a slot).
  # ⛔ EVERY EXIT BELOW IS THE FILE'S OWN DOCTRINE: a ghost is discounted on POSITIVE evidence (a
  # readable read showing zero queued jobs), never on an age guess, and an UNREADABLE read is not
  # evidence of anything — it keeps the run as the head, which is exactly the pre-#2344 behaviour,
  # rather than discounting real demand on a failed call.
  case "$QUEUE_HEAD_SCAN_MAX" in
    '' | *[!0-9]*) log "queue head scan bound UNREADABLE ('${QUEUE_HEAD_SCAN_MAX}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "queue head scan bound OUT OF RANGE ('${QUEUE_HEAD_SCAN_MAX}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    0)            log "queue head scan bound is ZERO ('${QUEUE_HEAD_SCAN_MAX}') — a non-empty queue could never be measured, so this would disarm the leg rather than bound it; FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  # The ledger's trust floor is an operand of a numeric test like every other bound here: a non-numeric
  # value makes `[ "$age" -ge "$GHOST_TRUST_AFTER_S" ]` ERROR, and the `&&` chain reads that as FALSE —
  # which would silently stop remembering anything (cost), or, if a later edit inverted the comparison,
  # remember a run too young to be terminal (a false discount).
  case "$GHOST_TRUST_AFTER_S" in
    '' | *[!0-9]*) log "ghost ledger trust floor UNREADABLE ('${GHOST_TRUST_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "ghost ledger trust floor OUT OF RANGE ('${GHOST_TRUST_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  # ⛔ THE TRUST FLOOR REFUSES ZERO BY NAME, like the two sibling bounds (cycle-2 review, P2): a zero floor
  # disables the age condition entirely, so a run read seconds after creation with no jobs yet — the one
  # case the condition exists for — becomes a PERMANENT ghost. That is the fail-OPEN direction, which is a
  # stronger reason to refuse than the siblings' "could never measure".
  # ⛔ ALL ZEROS, NOT THE LITERAL `0` (review cycle 3, P1): `00`/`000` are the same number and passed every
  # arm above, so the knob disarmed the age condition while the comment claimed it was refused — measured
  # with the three arms copied verbatim: floor=0 → ZERO-REFUSED, floor=00 → ACCEPTED, and `ts_is_old` then
  # answers OLD for a 5 s old run. The test is therefore on the VALUE, not on its spelling.
  case "$GHOST_TRUST_AFTER_S" in
    *[!0]*) ;;  # has a non-zero digit → a real floor
    *) log "ghost ledger trust floor is ZERO ('${GHOST_TRUST_AFTER_S}') — it would disarm the age condition rather than bound it, so a run read seconds after creation (no jobs yet) would be remembered forever; FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  # The re-prove interval is a bound too, but its zero is the SAFE end (re-read every pass), so only its
  # shape is checked — a non-numeric value would make the `-ge` test error and trust an entry forever.
  case "$GHOST_REPROVE_AFTER_S" in
    '' | *[!0-9]*) log "ghost proof re-prove interval UNREADABLE ('${GHOST_REPROVE_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "ghost proof re-prove interval OUT OF RANGE ('${GHOST_REPROVE_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  QUEUE_GHOSTS=0
  # ⛔ `scanned` IS INITIALISED BESIDE THE SCAN, NOT HERE (agent-infra#3995 review, F3 — the line that
  # sat here is gone, removed by 4304f70c4). It was DEAD: every read of `$scanned` is inside the `else`
  # block below, which assigns it (`scanned=0; scan_exhausted=1`) before its first use, and the degraded
  # no-candidate path never expands it. The reason recorded for ADDING it — "so the degraded
  # no-candidate path cannot hit `set -u`" — was false, and the half of that reason a reader is most
  # likely to carry away is the DANGEROUS half: a `local` declaration gives a name no VALUE, so it is
  # no defence against `set -u` at all (measured on bash 5.2: `set -u; f(){ local b; echo "${b}"; }`
  # aborts with `b: unbound variable`, rc 1 — an exit code this gate never emits deliberately). What
  # actually protects the path is that NOTHING READS IT THERE, and that `scanned=0` below precedes the
  # first read. The durable record is corrected HERE, where the next reader looks, because that commit
  # message is append-only.
  GHOST_CACHED=0     # how many of those ghosts were REMEMBERED (no read spent this pass)
  GHOST_KEEP=""      # ids to persist: this pass's proofs, plus prior entries still in the queue
  reads=0            # jobs reads SPENT this pass — what QUEUE_HEAD_SCAN_MAX actually bounds
  queued_demanding="$queued"
  DEMAND_LABELS=""
  demand_head_id=""; demand_head_created=""
  if [ "$queued" -gt 0 ]; then
    # Oldest-first candidates. A body that carries the oldest run's id but not the row order degrades
    # to that single candidate, so the scan still runs on the one run it can name.
    candidates="$queue_rows"
    if [ -z "$candidates" ] && [ -n "$head_run_id" ]; then
      candidates="$head_run_id,$oldest_created"
    fi
    if [ -z "$candidates" ] && [ -z "$oldest_created" ]; then
      log "queue HEAD UNIDENTIFIABLE: queued=$queued but the read carried none of the row order, a head run id, or the oldest run's timestamp — FAIL-CLOSED, changing nothing"; return 2
    fi
    # ⛔ A BODY WITH NEITHER THE ROW ORDER NOR A RUN ID STILL GETS A VERDICT, WITH PRE-#2344 SEMANTICS
    # (review #3, cycle 3). The field-tolerance paragraph above the queue read promises that extra
    # fields are "optional" and that an absent field "leaves one question unmeasured instead of
    # failing a pass that needs nothing else from it" — and before this change a `count TAB
    # created_at` body DID produce a verdict: the age came from that timestamp and the demand read
    # simply found no id. Now
    # the discount is impossible on such a body (there is nothing to read jobs for), so the pass says
    # so and falls back to the run-level age — which may include a record with nothing in a
    # schedulable state. The alternative, refusing, would let a shape change turn the fleet's only
    # CI-routing instrument into a silent `exit 2` before the census even runs (no blind alarm).
    if [ -z "$candidates" ]; then
      log "queue rows UNIDENTIFIABLE (the read carried no run id and no row order): the ghost discount is UNAVAILABLE for this pass, so oldest_queued_s below is the oldest QUEUED RUN's age and may include a record with nothing in a schedulable state; demand stays unmeasured"
      demand_head_created="$oldest_created"
      queued_demanding="$queued"
    else
    # ⛔ `scan_exhausted` IS THE COMPLETENESS EVIDENCE, NOT `scanned == queued` (review #2, blocking).
    # `scanned` is ALSO capped by the probe bound, so on a page carrying more rows than `total_count`
    # with `queued == QUEUE_HEAD_SCAN_MAX` the bound break left `scanned == queued` and the
    # "the WHOLE queue was read" branch below certified "nothing is waiting" over a page it had not
    # read — the same fail-open direction as the clamp, one condition over. Only running OUT OF ROWS
    # proves the scan reached the end of the page.
    scanned=0; scan_exhausted=1
    # ⛔ THE LEDGER IS LOADED BEFORE THE WALK, AND AN UNPARSEABLE ONE IS DISCARDED BY ITS OWN FUNCTION
    # (see `ghost_ledger_load`): the pass then re-reads every candidate, which is the pre-ledger
    # behaviour and costs reads rather than making a claim.
    ghost_ledger_load
    while IFS= read -r cand; do
      [ -n "$cand" ] || continue
      case "$cand" in
        *,*) cand_id="${cand%%,*}"; cand_created="${cand#*,}" ;;
        *)   cand_id="$cand"; cand_created="" ;;
      esac
      case "$cand_id" in '' | *[!0-9]*) log "queue candidate row UNREADABLE ('${cand}') — FAIL-CLOSED, changing nothing"; return 2 ;; esac
      # ⛔ A REMEMBERED GHOST COSTS NO READ (agent-infra#4113). It has already been proven, by a readable
      # jobs read, to have ZERO JOBS AT ALL while older than the trust floor — and the proof is not older
      # than GHOST_REPROVE_AFTER_S, because `ghost_ledger_load` DROPS expired entries into a re-read
      # (cycle-2 P0: without that, a run that gains jobs while staying `queued` was discounted forever).
      # THIS IS THE LINE THAT MAKES THE BOUND A COST BOUND: with the proof remembered, a 200-deep ghost
      # population is walked in ceil(200/QUEUE_HEAD_SCAN_MAX) passes instead of never, and a fully-proven
      # population costs one read per pass (the head) however deep the queue is.
      # ⛔ AND THE HIT CARRIES THE OLD STAMP FORWARD, IT DOES NOT REFRESH IT: stamping `now` on every hit
      # would make the entry immortal and re-open the P0 one layer down.
      case "$GHOST_LEDGER" in
        *" $cand_id "*)
          cand_stamp="$(ghost_ledger_stamp "$cand_id")"
          case "$cand_stamp" in
            ''|*[!0-9]*)
              # NO USABLE STAMP IS NOT A HIT (fail-closed): fall through and READ the run.
              log "ghost ledger: run $cand_id is listed but its proof stamp could not be read — treating it as UNPROVEN and reading it (one read, not a claim)" ;;
            *)
              scanned=$((scanned + 1))
              QUEUE_GHOSTS=$((QUEUE_GHOSTS + 1)); GHOST_CACHED=$((GHOST_CACHED + 1))
              GHOST_KEEP="$GHOST_KEEP $cand_id:$cand_stamp"
              continue ;;
          esac ;;
      esac
      # ⛔ THE BOUND IS NOW ON READS, NOT ON CANDIDATES SKIPPED OVER (agent-infra#4113), and the
      # difference is the whole fix: `scanned` counts only candidates this pass ACTUALLY EXAMINED (a
      # ledger hit or a read), while a ledger hit above spends no read — so the budget cannot be eaten
      # by runs whose answer is already known. A cap on candidates examined would re-pin the gate the
      # moment the ghost population exceeded it, which is the defect, not a bound. ⛔ AND THE COUNT IS
      # INCREMENTED AFTER THIS TEST, not before it (measured): counting the candidate that the budget
      # refused to read made `scanned` exceed `queued` on a page that merely had one row more than its
      # depth, so the pass refused INCONSISTENT — a contradiction it had not observed — instead of the
      # bound it genuinely ran out of.
      if [ "$reads" -ge "$QUEUE_HEAD_SCAN_MAX" ]; then scan_exhausted=0; break; fi
      scanned=$((scanned + 1))
      reads=$((reads + 1))
      cand_raw="$(run_queued_demand "$cand_id")"; cand_rc=$?
      # ⛔ THE PAGE ROW IS STRIPPED HERE (see `run_queued_demand` for why it is on stdout): what is
      # left is the label sets, so the ghost/head distinction below is unchanged, and the job total is
      # only ever read as measured when the row was actually there.
      cand_jobs_measured=0; cand_jobs_total=0; cand_demand="$cand_raw"
      case "$cand_raw" in
        '#jobs'$'\t'*)
          cand_jobs_measured=1
          cand_jobs_total="${cand_raw%%$'\n'*}"; cand_jobs_total="${cand_jobs_total#*$'\t'}"
          case "$cand_raw" in *$'\n'*) cand_demand="${cand_raw#*$'\n'}" ;; *) cand_demand="" ;; esac ;;
      esac
      if [ "$cand_rc" -eq 0 ]; then
        if [ -n "$cand_demand" ]; then
          demand_head_id="$cand_id"; demand_head_created="$cand_created"; DEMAND_LABELS="$cand_demand"
          break
        fi
        QUEUE_GHOSTS=$((QUEUE_GHOSTS + 1))
        # ⛔ REMEMBERED ONLY ON THE TWO CONDITIONS THAT MAKE THE READING TERMINAL (see the ledger block
        # in the header): ZERO JOBS AT ALL — a measured zero, never an absent reading — and OLD ENOUGH
        # that progressive job creation cannot still be filling the run in. A run with jobs but none
        # queued (concurrency-held, or executing) fails the first condition and is re-read on EVERY pass,
        # because it can become demand; that is the fail-open direction this must never take.
        if [ "$cand_jobs_measured" = 1 ] && [ "$cand_jobs_total" -eq 0 ] && ts_is_old "$cand_created"; then
          GHOST_KEEP="$GHOST_KEEP $cand_id:$(date +%s)"
        fi
      else
        if [ "$cand_rc" -eq 2 ]; then
          log "queue candidate run $cand_id: the jobs read ANSWERED with a label set this read cannot spell — cannot prove it is a ghost, so it STAYS the queue head (no discount)"
        else
          log "queue candidate run $cand_id: jobs read FAILED — cannot prove it is a ghost, so it STAYS the queue head (no discount); $(head -c 200 "$GH_ERR" 2>/dev/null)"
        fi
        demand_head_id="$cand_id"; demand_head_created="$cand_created"
        break
      fi
    done <<< "$(printf '%s' "$candidates" | tr ';' '\n')"
    # ⛔ THE LEDGER IS PERSISTED HERE — BEFORE BOTH REFUSALS BELOW (agent-infra#4113). The refusing pass
    # is the COMMON one while a ghost population is being walked, so persisting only on the paths that
    # reach a verdict would throw away every proof and the walk could never finish (that is the pin, with
    # extra steps). An entry is kept when this pass proved it (stamped NOW) OR when it was already known
    # and the run is still among this pass's candidates (stamped with ITS ORIGINAL proof time, so it
    # expires on schedule rather than on use); anything else is dropped. That bounds the file by the
    # current queue depth, and it forgets a ghost as soon as a pass with candidates no longer lists it.
    _cand_ids=" $(printf '%s' "$candidates" | tr ';' '\n' | awk -F, 'NF {printf "%s ", $1}')"
    for _led in $GHOST_LEDGER; do
      case "$_cand_ids" in
        *" $_led "*)
          _led_stamp="$(ghost_ledger_stamp "$_led")"
          case "$_led_stamp" in ''|*[!0-9]*) ;; *) GHOST_KEEP="$GHOST_KEEP $_led:$_led_stamp" ;; esac ;;
      esac
    done
    ghost_ledger_write "$GHOST_KEEP"
    # ⛔ THE CONTRADICTION CHECK APPLIES TO BOTH OUTCOMES, AND THAT ORDER IS THE POINT (cycle-5 review,
    # finding 1). It used to sit INSIDE the "no demand found" branch, so on the path that DID measure
    # a head the check never ran: a page one row longer than its own depth, with the extra row being
    # the one that HAS demand, booked `QUEUE_GHOSTS = scanned - 1 = queued` and the arithmetic below
    # zeroed `queued_demanding` while `queue_head_run` named a run that had waited 9000 s with nothing
    # executing — the pass then read HEALTHY and STRIPPED the fallback label. That is the same
    # fail-open direction the branch-local check was added to close, one path over: an invariant
    # enforced only where no head exists does not protect the case where a head exists.
    if [ "$scanned" -gt "$queued" ]; then
      log "queue reading INCONSISTENT: $scanned run(s) read from a page the API reports as $queued deep — FAIL-CLOSED, changing nothing"; return 2
    fi
    if [ -z "$demand_head_id" ]; then
      if [ "$scan_exhausted" = 1 ] && [ "$scanned" -eq "$queued" ]; then
        # The scan ran out of rows with every reported run read, and not one of them has a queued
        # job: a COMPLETE measurement whose answer is "nothing is waiting for a runner". Not a
        # refusal — there is nothing unread.
        log "queue: all $queued queued run(s) report ZERO jobs in 'queued' status — nothing is waiting for a runner (a run GitHub reports as queued with nothing in a schedulable state)"
        QUEUE_GHOSTS="$queued"
      elif [ "$scan_exhausted" = 1 ]; then
        # The candidate list ENDED before the queue did: a truncated read, not an empty one. The
        # wording is "readable run row(s)" because the list may be the PAGE's rows or the single
        # candidate synthesised from a body that carried only a head id.
        log "queue: only $scanned run row(s) were readable for a queue reported $queued deep, and all $scanned report ZERO jobs in 'queued' status — the read is TRUNCATED, so the head of real demand cannot be measured; FAIL-CLOSED, changing nothing; the walk covers up to CI_GATE_QUEUE_READ_MAX_PAGES pages of ${QUEUE_PAGE} runs, so a short read here means the list answered fewer rows than it reported depth (a truncated body, or a page that answered nothing), not that the queue is deeper than the read can ever reach"; return 2
      else
        # ⛔ THE WINDOW RAN OUT ON GHOSTS: DEMAND IS UNMEASURED, NOT ZERO AND NOT A DEAD PASS
        # (agent-infra#4085, second leg — measured 2026-11-17T04:35:15Z: `the 25 oldest of 184 queued
        # run(s) ALL report ZERO jobs in 'queued' status … FAIL-CLOSED, changing nothing`, for days).
        # The refusal to treat this as "no demand" is CORRECT and is kept (#2344/#3995): the scan proved
        # the 25 runs in front of it have nothing schedulable, and proved NOTHING about the 159 behind
        # them. What was WRONG is the blast radius of the refusal: `return 2` here also threw away the
        # CENSUS and the repair below, so a pool whose recorded mode was `local` stayed stripped until a
        # human relabelled it by hand — three times (2026-11-14, -16, -17). A measurement the pass may
        # never get must not decide whether the pass can keep a promise an earlier pass already made.
        # So: the queue legs that need demand are DISARMED (no new mode decision either way), the pass
        # continues to the census, and `main` converges the pool to the RECORDED mode. rc 3.
        # ⛔ THE TWO THINGS AN OPERATOR CAN DO ARE STILL NAMED, because the demand question itself is
        # unchanged by this fix: the bound, and a hand pass. A bound at or above ${QUEUE_PAGE} cannot
        # reach past the one page this read carries — that is a code change, not a knob.
        # ⛔ THIS LINE PREDICTS NO OUTCOME — IT IS WRITTEN BEFORE THE STATE FILE IS READ (review P1,
        # measured). It used to end "…and the pool is converged to the mode the state file records",
        # the SAME sentence the verdict no longer carries: here the state file has not been read yet
        # (`recorded="$(cat "$STATE_FILE"…)"` is ~900 lines below) and no repair has been attempted,
        # so on the no-recorded-mode arm (no state file exists at all, no PUT is sent), on the
        # repair-FAILED arm and on every rc 2 exit the scan can still reach, the durable LOG asserted a
        # convergence that never happened. The repair step below logs what it actually did; this line
        # names the disposition and the two operator levers, and nothing else.
        # ⛔ AND IT LEARNS FROM #4113, WHICH LANDED ON main WHILE THIS BRANCH WAS OPEN: the proofs this
        # pass made are PERSISTED (the ledger write is above, before every refusal), so the NEXT pass
        # resumes where this one stopped and a proof is never re-bought. That is the fact the operator
        # needs here — the read budget is a COST bound, not a reach bound — and the older wording this
        # line carried ("the candidate list is ONE page … a bound at or above ${QUEUE_PAGE} cannot see
        # past it") is NO LONGER TRUE: the walk assembles candidates from up to
        # CI_GATE_QUEUE_READ_MAX_PAGES pages, so a budget at or above QUEUE_PAGE can reach past one
        # page. A stale TRUE-sounding sentence in a log is the defect class this PR removes, so it is
        # deleted rather than reworded.
        DEMAND_BLIND=1
        log "queue: the $scanned oldest of $queued queued run(s) ALL report ZERO jobs in 'queued' status, so the head of real demand is beyond the ${QUEUE_HEAD_SCAN_MAX}-run scan window ($reads jobs read(s) spent, $GHOST_CACHED discounted from the ledger) — DEMAND UNMEASURED for this pass: the legs that need it are DISARMED (this pass takes NO new mode decision and does NOT read the refusal as 'no demand'); WHEN THE OPERANDS BELOW ARE READABLE the pass continues to the census, so a mode an EARLIER pass recorded can still be repaired, and the repair step logs what it actually did — THIS line predicts no outcome; this pass REMEMBERED what it proved, so a LATER pass resumes where this one stopped and a proof is never re-bought (agent-infra#4113) — CI_GATE_QUEUE_HEAD_SCAN_MAX is a per-pass READ budget, not a bound on the region the scan can ever reach, so raising it buys reads, not reach; raise QUEUE_HEAD_SCAN_MAX's default in this file, or run ONE pass by hand (a farmed copy is overwritten on sync and the launchd job carries only HOME/PATH, so the env knob is a hand-run stopgap)"
      fi
    fi
    # No ghost/depth re-check here: the contradiction was refused above for both outcomes, and the
    # arithmetic below cannot go negative once it has been (a head found ⇒ ghosts ≤ scanned-1 <
    # queued; no head ⇒ ghosts == queued exactly).
    # ⛔ LEFT EMPTY WHEN DEMAND IS BLIND (#4085): `queued - ghosts` is NOT a demanding count when the
    # window never reached the runs behind the ghosts — it would book the WHOLE tail as demand, which
    # is a number this read never measured. Empty is rendered `unmeasured` on every surface and is
    # excluded from every numeric test below, so it cannot be read as 0 and cannot be read as demand.
    # ⛔ AND IT MUST BE CLEARED, NOT MERELY SKIPPED (measured while writing this, and again under
    # review — the mechanism is NOT the seed): leaving the assignment to the `else` would leave
    # `queued_demanding` as the value the queue parse RE-SEEDS (its `local` declaration + the raw-depth
    # assignment), i.e. the RAW depth, so a pass
    # whose scan window never reached the runs behind the ghosts would publish the WHOLE tail as
    # demand and the LENGTH LEG would arm the pool on it. That is the fail-open direction — the refusal
    # read as demand, the one thing #2344/#3995 forbid — and it is why the clear is explicit. Arm (d1)
    # reddens on it.
    if [ "$DEMAND_BLIND" = 0 ]; then queued_demanding=$((queued - QUEUE_GHOSTS)); else queued_demanding=""; fi
    fi
  fi

  # THE QUEUE-WAIT CLOCK, computed here so the log line can carry seconds rather than a timestamp.
  # ⛔ IT IS THE AGE OF THE HEAD OF REAL DEMAND (#2344), i.e. of the oldest run that HAS a queued job
  # — `demand_head_created` from the head scan above, not `min(created_at)` over every run GitHub
  # calls queued (a ghost run's age is unbounded and means nothing). Empty when there is no such run
  # to age (a readable zero, not a failed read); a timestamp that cannot be parsed, or one in the
  # FUTURE (a clock skew no reading can resolve), leaves it empty and the shape check below refuses
  # the whole pass — it is never rounded down to "recently queued" and never rounded up to "stalled".
  oldest_queued_s=""
  case "$demand_head_created" in
    '') : ;;
    *)  oldest_queued_s="$(ts_age "$demand_head_created")" || oldest_queued_s="" ;;
  esac

  # A queue with NOTHING DEMANDING in it has no head to age — either nothing is queued (an idle repo)
  # or everything in the queue is a ghost run (#2344: read, proved, and reported separately). Both are
  # readable zeros, not failed reads: they leave the leg inert instead of refusing the pass. Guarded
  # as a STRING compare so it cannot run before `queued_demanding` has been shape-checked as a number.
  if [ "$queued_demanding" = "0" ] && [ -z "$oldest_queued_s" ]; then oldest_queued_s=0; fi

  # ⛔ `${x:-unmeasured}`, NEVER `$x`, ON BOTH VALUES (#4085). On a demand-blind pass both are empty by
  # construction, and printing `queued_demanding=` / `oldest_queued_s=` would put an EMPTY value on the
  # line a scheduler splits on — indistinguishable from a key that was never written, and one `-eq`
  # test away from being read as zero. `unmeasured` is the vocabulary the census KV already uses.
  # ⛔ AND `ghost_cached=` IS KEPT FROM #4113 (main): it says how many ghosts cost NO read this pass,
  # which is the fact that makes the remembered proofs visible on the probe line rather than only in the
  # ledger file.
  log "probe: actions_component=$comp actions_incidents=$incident queued=$queued queued_demanding=${queued_demanding:-unmeasured} ghost_runs=$QUEUE_GHOSTS ghost_cached=$GHOST_CACHED queue_head_run=${demand_head_id:-none} threshold=$QUEUE_THRESHOLD oldest_queued_s=${oldest_queued_s:-unmeasured} in_progress=$in_progress queue_stuck_after_s=$QUEUE_STUCK_AFTER_S"
  ABSORPTION_OLDEST_S="${oldest_queued_s:-unmeasured}"; ABSORPTION_IN_PROGRESS="$in_progress"; ABSORPTION_QUEUED="$queued"
  ABSORPTION_DEMANDING="${queued_demanding:-unmeasured}"; ABSORPTION_GHOSTS="$QUEUE_GHOSTS"

  # ⛔ THE THROUGHPUT LEG'S OPERANDS ARE SHAPE-CHECKED EXACTLY AS THE EXISTING ONES ARE, for the
  # same reason (agent-infra#1704): an unreadable number makes `[ … -gt … ]` ERROR, and the `||`
  # chain reads a failed test as FALSE — i.e. HEALTHY — which RELABELS the pool off `ubuntu-latest`
  # on a value that was never read. A leg that errors is could-not-measure (2): here that means the
  # gate takes NO action at all, neither "healthy" nor "unhealthy-but-act" (#2904's fail-closed
  # requirement).
  case "$in_progress" in
    '' | *[!0-9]*) log "in_progress count UNREADABLE ('${in_progress}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "in_progress count OUT OF RANGE ('${in_progress}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  # A run WITH A QUEUED JOB exists, so its age MUST be a measurement: empty here means the timestamp
  # did not parse (or was in the future), which is a failed read of the queue head, not "young
  # queue".
  # ⛔ BOTH AGE CHECKS ARE SKIPPED WHEN DEMAND IS BLIND (#4085) — and `[ "" -gt 0 ]` is exactly why the
  # guard is explicit rather than left to the arithmetic: an empty operand ERRORS, and an errored test
  # in this file reads as FALSE, which here would silently accept an age that was never read. The age is
  # empty because there is no head to age, which is already asserted by `DEMAND_BLIND`; rc 3 is
  # returned below, before any leg could use it.
  if [ "$DEMAND_BLIND" = 0 ]; then
    if [ "$queued_demanding" -gt 0 ] && [ -z "$oldest_queued_s" ]; then
      log "oldest queued timestamp UNREADABLE ('${demand_head_created}') — FAIL-CLOSED, changing nothing"; return 2
    fi
    case "$oldest_queued_s" in
      '' | *[!0-9]*) log "oldest queued age UNREADABLE ('${oldest_queued_s}') — FAIL-CLOSED, changing nothing"; return 2 ;;
      ??????????*)  log "oldest queued age OUT OF RANGE ('${oldest_queued_s}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    esac
  fi
  case "$QUEUE_STUCK_AFTER_S" in
    '' | *[!0-9]*) log "queue stuck-after floor UNREADABLE ('${QUEUE_STUCK_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "queue stuck-after floor OUT OF RANGE ('${QUEUE_STUCK_AFTER_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac
  # ⛔ THE ALARM'S OWN FLOOR IS A BOUND LIKE ANY OTHER, and it was the one operand in this script never
  # shape-checked (#3002 review P2). `[ "$((now-last))" -lt "$BLIND_ALARM_EVERY_S" ]` on a non-numeric
  # value ERRORS, the `if` reads that as FALSE, and the alarm fires on EVERY pass — the exact unbounded
  # alarm the bound exists to prevent, with a diagnostic that renders as `one per abcs`. Reachable from
  # an env-overriding caller, which is the same reachability class every other bound here guards.
  case "$BLIND_ALARM_EVERY_S" in
    '' | *[!0-9]*) log "blind-alarm floor UNREADABLE ('${BLIND_ALARM_EVERY_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
    ??????????*)  log "blind-alarm floor OUT OF RANGE ('${BLIND_ALARM_EVERY_S}') — FAIL-CLOSED, changing nothing"; return 2 ;;
  esac

  # ⛔ THE CAPACITY CENSUS IS READ BEFORE ANY LEG DECIDES, AND ITS FAILURE IS A VERDICT (#2897).
  # The healthy verdict now DEPENDS on a per-runner capacity reading, so a pass that cannot read it
  # has no capacity claim to make — and the answer to "I cannot see" is UNKNOWN + an alarm, never
  # the silent `exit 2` with one log line that the fleet read as "nothing to say" for hours.
  # ⛔ THE PASS IS REFUSED EVEN WHEN THE QUEUE LEGS WOULD DENY: the read and the WRITE are the same
  # admin-only endpoint, so a blind box cannot relabel anything either — refusing loses no capability
  # and gains no false claim. Uniform with every other unread operand in this script.
  local census_rows census_err
  if census_rows="$(runner_census)"; then
    if ! census_classify "$census_rows"; then
      CAPABILITY="$(census_capability "$census_rows")"
      log "runner census UNREADABLE (schema/body): ${census_rows:0:300} — capacity=unknown capability=${CAPABILITY} — FAIL-CLOSED, changing nothing"
      CENSUS_VERDICT=unknown; CENSUS_BLIND=1
      return 2
    fi
    # ⛔ A MEASURABLE POOL CLEARS THE STREAK (agent-infra#4085). The alarm's self-expiry covers the
    # gap case; this covers the fast one — the gate saw the pool, so the next blindness is a new
    # episode and must not inherit a count from the last one.
    # ⛔ A READ VERB CHANGES NOTHING (#3002, and #4085 review P2). `evaluate` runs BEFORE the DRY gate,
    # so an unguarded clear here made `--dry-run` reset the escalation counter the gate exists to make
    # trustworthy — MEASURED: a seeded streak was gone after a dry run.
    [ "${DRY:-0}" = 0 ] && rm -f "$STATE_DIR/ci-runner-gate.blind-streak" 2>/dev/null || true
  else
    census_err="$(cat "$GH_ERR" 2>/dev/null)"
    CAPABILITY="$(census_capability "$census_err")"
    census_rows="$census_err"
    log "runner census FAILED endpoint=$RUNNER_LIST_PATH capability=${CAPABILITY} — capacity=unknown; probe: queued=$queued in_progress=$in_progress; FAIL-CLOSED, changing nothing; gh said: ${census_rows:0:300}"
    CENSUS_VERDICT=unknown; CENSUS_BLIND=1
    return 2
  fi
  # ⛔ THE DEMAND READ NEEDS `actions:read`, NOT `Administration: read` — that asymmetry is the whole
  # reason the queue's side of the question stays measurable on a box whose inventory is 403. It does
  # NOT fail the pass: an unmeasured demand narrows the capacity claim (`demand=unknown`) instead of
  # erasing it, because the three STATES are still measured and are still worth reporting.
  # ⛔ THE READ ITSELF HAPPENS IN THE HEAD SCAN above (agent-infra#2344): the first run in oldest-first
  # order that HAS a queued job gave BOTH the demand (`DEMAND_LABELS`) and the age, so the labels are
  # never read from a run whose age is not the one the throughput leg uses — the two used to come from
  # different runs (the age from `min(created_at)`, the labels from the head or the newest one).
  [ -z "$DEMAND_LABELS" ] && [ "$queued" -gt 0 ] && \
    log "demand: UNMEASURED for queued=$queued (no scanned run reported a queued job's labels) — the capacity claim is narrowed to the runner states only"
  # ONE LINE FOR THE KEY=VALUE SURFACES (`demand=` in the census KV, the log, the deny's reason), because
  # DEMAND_LABELS is one set per line now. `;` between sets, so the union that is WRONG to match is still
  # READABLE to a human: a matrix run reads `self-hosted-arm64;self-hosted-x64`.
  DEMAND_SHOWN=""
  [ -n "$DEMAND_LABELS" ] && DEMAND_SHOWN="${DEMAND_LABELS//$'\n'/;}"
  # ⛔ RE-CLASSIFY BECAUSE `demand=` IS DERIVED IN BETWEEN, NOT BECAUSE THE FIRST PASS LACKED DEMAND
  # (review #2, cycle 2 — the previous wording described the pre-#2344 order and was false after it).
  # Since the head scan (#2344) `DEMAND_LABELS` is known BEFORE the census read, so the first
  # `census_classify` already counts `demanding_idle`/`demanding_busy` correctly; the ONE thing that
  # changes between the two calls is `DEMAND_SHOWN` (built just above from `DEMAND_LABELS`), which
  # only reaches the KV. Keeping the second call is therefore about the KV's `demand=` field, and a
  # lane that deletes it as "redundant" silently reverts `demand=` to `unknown` — which is why this
  # comment names the reason rather than the sequence.
  # ⛔ THIS CANNOT FAIL INDEPENDENTLY: the same rows passed `census_classify` at the top of this leg and
  # returned 2 there, and nothing about them changes in between — the only inputs that move are
  # DEMAND_SHOWN/DEMAND_LABELS, which affect the MATCH counts and the KV and never the shapes. The
  # guard stays so a future caller cannot reach the deny arms having skipped a classification, but it
  # is a guard, not a second check — it does not make the unreadable-body arm more proven than the one
  # above (#3002 review P2).
  census_classify "$census_rows" || { log "runner census UNREADABLE on re-classify — FAIL-CLOSED, changing nothing"; CENSUS_VERDICT=unknown; CENSUS_BLIND=1; return 2; }
  # The counts AND the verdict are computed on EVERY pass, before any leg decides: this line is the
  # instrument's raw reading, so "why did it say that" is answerable from the durable log alone —
  # including on the paths where a QUEUE leg denies first and the capacity verdict is only reported.
  CAP_DENY=0
  capacity_verdict "${mode:-unknown}" || CAP_DENY=1
  log "capacity: verdict=${CENSUS_VERDICT} ${CENSUS_KV} (${CENSUS_DETAIL})"
  # ⛔ DEMAND-BLIND IS ITS OWN ANSWER (agent-infra#4085, rc 3), AND IT IS RETURNED HERE — AFTER the
  # census and the capacity reading (so the pass still publishes what it COULD see) and BEFORE every leg
  # that would turn an unmeasured demand into a mode DECISION (the length leg, the saturated-page
  # refusal, the throughput leg, the capacity deny). ⛔ THE RULE THIS ENCODES: a pass may not ENGAGE or
  # RELEASE the pool on a value it did not read — the direction that must never happen is arming the
  # pool for a queue nobody measured (#2327's strip stays intact). What `main` does with rc 3 is
  # deliberately narrower than a decision: converge the pool to the RECORDED mode WHERE IT DIFFERS
  # (repair) — or change nothing, naming why, when nothing is recorded, the pool is already in that mode,
  # or the write does not land — report `verdict=unknown` naming this leg, and exit 2. Not 0 —
  # "could not measure demand" is never "healthy" (#2344/#3995: never treat the refusal as no demand).
  # ⛔ THE COMPONENT/INCIDENT DISJUNCTS OF THE LENGTH LEG ARE SKIPPED TOO, AND THAT IS A CHOICE, NOT AN
  # OVERSIGHT (a reviewer will ask). They do not need demand: an Actions outage is a conclusive, MEASURED
  # signal, and the normal path denies on it unconditionally. Arming the pool on it during a demand-blind
  # pass would still be a NEW mode decision taken on a box that cannot subsequently RELEASE — the release
  # needs the same measurement — so it would trade one indefinite label for another on evidence that says
  # nothing about whether this pool can serve the queue. The outlier is left to the measuring path.
  if [ "$DEMAND_BLIND" = 1 ]; then return 3; fi

  # ⛔ THE LENGTH LEG COUNTS RUNS THAT COULD OCCUPY A RUNNER (#2344): `queued_demanding`, i.e. the
  # queue minus the runs a READABLE read proved have no job in `queued` status. A ghost run will never
  # take a slot, so counting it as backlog engages the pool early; the raw count is still logged and
  # still bounds the saturated-page refusal below, where being over-cautious costs a refusal and not
  # an unwanted relabel.
  # ⛔ THE REASON LINE NEVER SPELLS THE DISCOUNTED COUNT AS `queued=` (review P3): `write_verdict`
  # publishes `queued=` from the RAW depth on the same line, so a second `queued=` in ANY reason would
  # give one line two values for one key and break any `grep -o 'queued=[0-9]*'` reader (cycle-5
  # review, finding 2 — the deny lines spell it `raw depth` for exactly this reason, and the capacity
  # leg's `while queued=` had to change with them).
  if [ "$comp" != "operational" ] || [ "$incident" != "0" ] || [ "$queued_demanding" -ge "$QUEUE_THRESHOLD" ]; then
    UNHEALTHY_LEG="queue/component/incident leg: demand_runs=$queued_demanding (threshold $QUEUE_THRESHOLD; raw depth $queued, ghost_runs=$QUEUE_GHOSTS), component=$comp, incidents=$incident"
    return 1   # unhealthy -> prefer local
  fi
  # ⛔ A QUEUE THIS PASS COULD NOT COVER LEAVES NO TRUSTWORTHY READING, so the pass is REFUSED rather
  # than certified (review P2, amended by agent-infra#4113). Reaching here means the LENGTH leg did NOT
  # fire (`queued_demanding < QUEUE_THRESHOLD` — the operand that leg tests since #2344; the RAW
  # `queued` may be at or above the threshold here, which is precisely what a ghost discount does),
  # yet the queue is deeper than one page. ⛔ THE CONDITION IS NOW "COULD NOT COVER", NOT "DEEPER THAN A
  # PAGE": the read above walks as many pages as the depth needs, so a deep queue is normally FULLY
  # COVERED and the head it yields is a measurement, not a lower bound — refusing those passes was how
  # a 150-deep queue on a served repo was refused every tick. What still cannot be covered is named:
  # a degraded body that carried no row order at all, a short page, or a queue past the read cap. There
  # `oldest_queued_s` IS only a LOWER BOUND on the head's age (the page is newest-first), so a stalled
  # queue could read young and the gate would certify healthy and strip the pool during a full stop.
  # Could-not-measure (2) is this script's answer for every other unread operand; it is the answer here
  # too, and the message names BOTH values so the misconfiguration is visible instead of silent.
  if [ "$queued" -gt "$QUEUE_PAGE" ] && [ "$queue_covered" != 1 ]; then
    log "queue ($queued) is DEEPER than the read page ($QUEUE_PAGE) while the length leg did not decide (threshold $QUEUE_THRESHOLD) and this pass could not cover it (${queue_rows_count:-0} run row(s) read) — the queue head cannot be measured (the page is newest-first, so its min is only a lower bound); FAIL-CLOSED, changing nothing"
    return 2
  fi

  # ⛔ THE THROUGHPUT LEG (agent-infra#2904). Work is queued, the oldest queued run has waited past
  # the floor, AND nothing is executing. The conjunction is the point: measured on this repo, a
  # queue head 12,583 s (3 h 29 m) old coexists with 14 runs executing (hosted serving normally), so
  # an age clause alone would fire continuously on a healthy repo; and `in_progress == 0` alone fires
  # for the few seconds between a push and its first dispatch, so it needs the age floor. Fail ⇒
  # "hosted is not absorbing", which is precisely the state whose sanctioned exit is this script's
  # own fallback path — NOT a change to when the pool is offered (see the header's decision).
  # ⛔ ALL THREE OPERANDS ARE NOW ABOUT THE SAME WORK (#2344): `queued_demanding` counts runs that have
  # a queued job, and `oldest_queued_s` is the age of the oldest such run. Before, the age was the age
  # of the oldest run GitHub CALLS queued — which a permanently-stuck ghost record made true forever.
  # ⛔ IT IS A DENY-ONLY LEG, and the deny holds in BOTH modes: `in_progress == 0` with a stuck head
  # says nothing at all is executing (hosted or pool), so the pool stays engaged. It never CERTIFIES
  # absorption — falling through to `return 0` is the other legs' verdict, and the reason line says
  # the absorption figures are not attributable while the pool is the thing executing (review P1).
  if [ "$queued_demanding" -gt 0 ] && [ "$in_progress" -eq 0 ] && [ "$oldest_queued_s" -gt "$QUEUE_STUCK_AFTER_S" ]; then
    UNHEALTHY_LEG="throughput leg: demand_runs=$queued_demanding and NO run executing while the oldest queued run has waited ${oldest_queued_s}s > ${QUEUE_STUCK_AFTER_S}s — GitHub-hosted is not absorbing the queue"
    return 1   # not absorbing -> prefer local
  fi

  # ⛔ THE CAPACITY LEG (agent-infra#2904 · #2931). The legs above read the QUEUE and the PLATFORM;
  # none of them can see the POOL — which is how a fleet ran at 2 of 8 while every reading said
  # healthy. This leg answers from per-runner state plus the queue's own demand, and it denies only
  # where the deny is conclusive AND mode-appropriate (`capacity_verdict` documents the mode gate:
  # in mode=github the pool is stripped by design, so "nothing offers ubuntu-latest" is CORRECT
  # there and denying on it would re-engage the fallback on every healthy tick).
  if [ "$CAP_DENY" = 1 ]; then
    UNHEALTHY_LEG="capacity leg: mode=${mode:-unknown} and ${CENSUS_DETAIL}, not one online runner can accept the queue's demand (${DEMAND_SHOWN:-unknown}) while demand_runs=$queued_demanding — the pool cannot take the work it is supposed to be serving"
    return 1
  fi
  return 0     # healthy   -> prefer GitHub
}

# ── label control ───────────────────────────────────────────────────────────────
# ⛔ --paginate is REQUIRED: `gh api` returns at most 30 runners per page, so a pool larger than
# that was relabelled only in part, and `set_labels` reported ok=N over a truncated set.
#
# One `<id> TAB <label>` line per label, not just the ids: the label body is now derived PER RUNNER
# (agent-infra#2327), so the read has to carry each runner's own labels. TAB is the delimiter
# because a runner label cannot contain one, so `id<TAB>label` can never be ambiguous; and a
# newline-separated pair list keeps every field checkable on its own line, unlike a joined string.
runner_rows() {
  gh api --paginate "repos/$REPO/actions/runners" \
    --jq '.runners[] | .id as $id | .labels[] | "\($id)\t\(.name)"'
}

# managed_ids <rows> — the runners this gate owns: those carrying a pool marker.
#
# ⛔ SELECT THE POOL, NOT "EVERY RUNNER IN THE REPO" (agent-infra#2327). The old code PUT to every
# id it could enumerate, so any self-hosted runner — this pool's or not — was rewritten. A runner
# carrying neither marker is not ours to relabel, and leaving it untouched is the conservative
# reading. (A runner the legacy gate already stamped ARM64 onto carries a marker, so this still
# selects it and the derivation below repairs it.)
managed_ids() { # $1 = rows (newline-separated `<id>TAB<label>`)
  local rid name
  while IFS=$'\t' read -r rid name; do
    case "$name" in
      "$POOL_LABEL_ARM64"|"$POOL_LABEL_X64") printf '%s\n' "$rid" ;;
    esac
  done <<<"$1" | awk '!seen[$0]++'
}

# arm_ids <rows> <on|off> — the runners a label pass may touch, and the BOUND on it.
#
# ON  -> at most FALLBACK_ARM_MAX runners, in registration order (lowest id first). Deterministic
#        order rather than API order, because a cap whose members change between passes arms a
#        different box every 5 minutes and no containment reading can then be attributed to it.
# OFF -> EVERY managed runner, uncapped. The bound is on WHAT THE POOL MAY TAKE, never on what it may
#        give back: a capped disarm would strand `ubuntu-latest` on the runners outside the arm,
#        where it outlives the fallback and keeps accepting CI onto a box the gate believes it has
#        released. That asymmetry is the safety property of the pair.
#
# ⛔ ARCH IS DELIBERATELY NOT A FILTER HERE. An earlier draft armed X64 only (because `ubuntu-latest`
# is x86_64 on GitHub-hosted); the suite's fixtures are ARM64 pool members and the fleet's ARM64
# runners have carried `ubuntu-latest` since before #2327, so filtering the arm by arch would have
# silently armed NOTHING on a fixture-shaped pool — a cap that bounds the blast radius by bounding it
# to zero, which reads as success and delivers no capacity. If an arch-restricted arm is wanted, it
# is a separate change with its own evidence, not a silent narrowing inside this one.
arm_ids() { # $1 = rows, $2 = on|off
  local rows="$1" eng="$2" rid name ids=""
  if [ "$eng" = off ]; then
    managed_ids "$rows"
    return 0
  fi
  while IFS=$'\t' read -r rid name; do
    case "$name" in
      "$POOL_LABEL_ARM64"|"$POOL_LABEL_X64") ids="$ids $rid" ;;
    esac
  done <<<"$rows"
  # A cap that is not a number would make the cap read as no cap — the bound fail-OPEN, the one
  # direction a blast-radius cap must never fail. Refuse the pass instead.
  # ⛔ `all` IS AN EXPLICIT VALUE, NOT "THE CAP COULD NOT BE READ" (owner ruling 2026-11-18). The
  # fail-closed rule that mattered is preserved: anything that is neither `all` nor a number is still
  # REFUSED, so a typo can never silently mean "no cap". The DISARM direction (`arm_ids <rows> off`)
  # is unrelated and still uncapped by design.
  case "$FALLBACK_ARM_MAX" in
    all) printf '%s\n' $ids | awk '!seen[$0]++' | sort -n; return $? ;;
    ''|*[!0-9]*) return 1 ;;
  esac
  # ⛔ `awk NR<=n`, NOT `head -n n` (review P1). `head` exits the pipeline early, so on the launchd
  # host's BSD `head` a cap of 0 exits 1 and — under `set -uo pipefail` — reports "bound UNREADABLE"
  # for a LEGAL value, while on GNU `head` the same 0 yields an empty arm and a SUCCESSFUL "engage"
  # with zero carriers; a payload past the pipe buffer also returns 141 (SIGPIPE) and is mis-reported
  # as unreadable. `awk` consumes its whole input, so 0 is empty-with-rc-0 and a large pool is not a
  # false failure.
  printf '%s\n' $ids | awk '!seen[$0]++' | sort -n | awk -v n="$FALLBACK_ARM_MAX" 'NR<=n'
}

# labels_for <rows> <id> <on|off> — the label body for ONE runner, derived from ITS OWN HOST.
#
# ⛔ **A RUNNER'S LABELS MUST DESCRIBE THAT RUNNER, NOT THE POOL IT JOINED FIRST.** That is the
# invariant this function exists to hold. The architecture is not an opinion the caller supplies:
# it is the `ARM64` / `X64` label GitHub stamps from the host at registration, and it is the only
# per-runner fact available here. So:
#   own = the marker for THIS host's arch  +  any other custom label the runner already carries
#         (never dropped: a label the gate did not add is not the gate's to remove)
#   body = own (+ `ubuntu-latest` when the fallback is engaged)
# The one label this gate owns is `ubuntu-latest`; it is added on fallback and omitted otherwise,
# so both states are byte-identical to the pre-#2327 body for an ARM64 runner.
#
# Returns 1 (and changes nothing) when the runner cannot be classified from its own host label, or
# carries a custom label that cannot be emitted safely into JSON: an unclassifiable runner is a
# named failure the caller counts, never a guess. Note the `self-hosted-arm64` marker on an x64 box
# (what the old code stamped) is NOT consulted — the host label wins, so a stamped runner heals.
labels_for() { # $1 = rows, $2 = runner id, $3 = on|off
  local rows="$1" id="$2" eng="$3" rid name arch="" extra="" out="" l json=""
  while IFS=$'\t' read -r rid name; do
    [ "$rid" = "$id" ] || continue
    case "$name" in
      "$HOST_LABEL_ARM64"|"$HOST_LABEL_X64") arch="$name" ;;      # the host, not the pool
      "$POOL_LABEL_ARM64"|"$POOL_LABEL_X64") ;;                    # a marker: the host decides which
      *) case "$AUTO_LABELS" in *" $name "*) ;;                    # automatic label this gate owns
         *) case "$name" in
              ''|*[!A-Za-z0-9._-]*) return 1 ;;                      # cannot be emitted safely
              *) extra="$extra $name" ;;
            esac ;;
         esac ;;
    esac
  done <<<"$rows"
  case "$arch" in
    "$HOST_LABEL_ARM64") out="$POOL_LABEL_ARM64" ;;
    "$HOST_LABEL_X64")   out="$POOL_LABEL_X64" ;;
    *) return 1 ;;                                                    # no host arch label: refuse
  esac
  for l in $extra; do out="$out $l"; done
  [ "$eng" = on ] && out="$out $FALLBACK_LABEL"
  for l in $out; do
    if [ -z "$json" ]; then json="\"$l\""; else json="$json,\"$l\""; fi
  done
  printf '{"labels":[%s]}' "$json"
}

# set_labels <on|off> — engage or disengage the fallback label, PER RUNNER.
#
# ⛔ THE ENUMERATION'S FAILURE MUST SURVIVE TO THE RETURN VALUE (agent-infra#1704). The shape
# `for id in $(runner_ids)` DISCARDED the command-substitution status, so a failed `gh api` iterated
# zero ids, left ok=0 fail=0, and `[ "$fail" -eq 0 ]` reported SUCCESS. `main` then wrote the new
# mode to the state file and sent a TRANSITION notification — as if the pool had been relabelled.
# So the read is captured FIRST: a non-zero status is a named failure and NOTHING is relabelled,
# and a payload that is not a list of `<id>TAB<label>` rows (gh's error text, an API error body) is
# refused the same way rather than iterated as a runner id. "The pool has zero runners" is still a
# success — that is a readable zero, not a failed read.
set_labels() { # $1 = on|off
  local eng="$1" id row rid name ok=0 fail=0 rows body bad=0
  local WANTED_BODY="" verified=0 unverified=0
  SET_LABELS_OK=0
  if ! rows="$(runner_rows 2>"$GH_ERR")"; then
    rows="$(cat "$GH_ERR" 2>/dev/null)"
    CAPABILITY="$(census_capability "$rows")"
    log "WARNING: runner enumeration FAILED endpoint=repos/$REPO/actions/runners capability=${CAPABILITY} — no labels changed; ${rows:0:300}"
    return 1
  fi
  # SHAPE-CHECK EVERY ROW before anything is PUT: `<digits> TAB <label>`. A row without a tab has no
  # readable runner id (`${row%%$'\t'*}` is then the whole line); a label outside the charset a
  # runner label can hold would emit a broken JSON body. Either is unreadable, not a runner.
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    case "$row" in *$'\t'*) ;; *) bad=1 ;; esac
    rid="${row%%$'\t'*}"; name="${row#*$'\t'}"
    case "$rid" in ''|*[!0-9]*) bad=1 ;; esac
    case "$name" in ''|*[!A-Za-z0-9._-]*) bad=1 ;; esac
  done <<<"$rows"
  if [ "$bad" -eq 1 ]; then
    log "WARNING: runner enumeration unreadable — no labels changed; ${rows:0:300}"
    return 1
  fi
  # ⛔ THE ARM IS CAPPED ON ENGAGE AND UNCAPPED ON DISENGAGE — `arm_ids` documents why the asymmetry
  # is the safety property. A bound that cannot be computed REFUSES the pass rather than falling back
  # to the full pool, so a bad variable can never silently widen the blast radius.
  local ARM_IDS ARM_BOUND ARM_COMPLEMENT ARM_EMPTY
  ARM_EMPTY=0
  if ! ARM_IDS="$(arm_ids "$rows" "$eng")"; then
    log "WARNING: fallback arm bound UNREADABLE (CI_GATE_FALLBACK_ARM_MAX='${FALLBACK_ARM_MAX}') — no labels changed"
    return 1
  fi
  # ⛔ THE CAP MUST BOUND THE POOL'S ARMED SET, NOT JUST THE IDS THIS PASS TOUCHES (review P1). A pool
  # that is ALREADY armed past the cap — the measured 2026-11-02T03:58:09Z `set_labels ok=12` — would
  # otherwise keep taking the whole queue while the log read `bound=3`: the cap would change the
  # sentence and not the load. So an ENGAGE disarms every managed runner OUTSIDE the arm, making the
  # arm the pool's armed set. A DISARM bounds nothing (arm_ids returns the full managed set), so this
  # complement is empty there and every managed runner is still swept.
  ARM_BOUND="$FALLBACK_ARM_MAX"
  if [ "$eng" = on ]; then
    ARM_COMPLEMENT="$(printf '%s\n' $(managed_ids "$rows") | awk -v a=" $(printf '%s' "$ARM_IDS" | tr '\n' ' ') " 'index(a, " " $0 " ")==0')"
    # A cap that leaves the pool with NO carrier is refused rather than reported as a successful
    # engage with nothing on it (the GNU-`head` failure mode the `awk` above removes structurally).
    # ⛔ THE REFUSAL IS DEFERRED TO BELOW THE COMPLEMENT SWEEP (agent-infra#3261 review P1). It used
    # to `return 1` HERE, before the loop at "The complement is disarmed FIRST", while the message
    # claimed "the complement was disarmed above" — a log line asserting an action that had not run.
    # The `FALLBACK_ARM_MAX=0` contract (stated in this script's own configuration block) is exactly "the pool is RELEASED and the engaging
    # pass refuses", so the release is the part that must happen first; measured before this fix,
    # cap=0 produced `rc=1` with **0** PUTs, stranding `ubuntu-latest` on every pool member where it
    # keeps accepting CI and is never swept, because every later pass refuses for the same reason.
    # With the refusal below the loop, an EMPTY arm's complement is the WHOLE managed set and the
    # claim is true by construction — the message can no longer outrun the loop.
    if [ -z "$ARM_IDS" ] && [ -n "$(managed_ids "$rows")" ]; then
      ARM_EMPTY=1
    fi
  else
    ARM_BOUND="uncapped"
    ARM_COMPLEMENT=""
  fi
  log "set_labels arm engagement=$eng bound=${ARM_BOUND} armed_ids=[$(printf '%s' "$ARM_IDS" | tr '\n' ',' )] disarming=[$(printf '%s' "$ARM_COMPLEMENT" | tr '\n' ',' )]"
  # The complement is disarmed FIRST: if this pass dies half-way, the pool is SMALLER than promised
  # (a shortage that the next tick repairs) rather than larger than the cap claims.
  for id in $ARM_COMPLEMENT; do
    if ! body="$(labels_for "$rows" "$id" off)"; then
      log "WARNING: runner $id is not classifiable from its own host label — left as-is"
      fail=$((fail+1)); continue
    fi
    log "set_labels runner=$id body=$body (outside the arm)"
    if printf '%s' "$body" | gh api -X PUT "repos/$REPO/actions/runners/$id/labels" --input - >/dev/null 2>&1; then
      ok=$((ok+1))
      WANTED_BODY="$id=$body"$'\n'"$WANTED_BODY"
    else
      fail=$((fail+1))
    fi
  done
  # ⛔ REFUSED ONLY NOW, BECAUSE THE CONTRACT IS "DISARMED, THEN REFUSED" (agent-infra#3261 P1).
  # See the ARM_EMPTY assignment above: the pool has been released by the loop immediately preceding
  # this, so "the complement was disarmed above" names an action that actually ran, and an operator's
  # "switch the fallback off" gesture fails closed with the label swept instead of stranded.
  # The refusal still precedes the ARM_IDS loop, so a zero-carrier arm never engages anything.
  # ⛔ "TRUE BY CONSTRUCTION" IS ONLY TRUE WHEN THE SWEEP FULLY SUCCEEDED (review P2, #3261). A managed
  # runner that cannot be classified from its own host label logs `left as-is`, raises `fail`, and KEEPS
  # the label — measured on such a fixture: 103 left as-is, ok=2 fail=1, PUTs=2. A bare "the complement
  # was disarmed above" would then name an action that did not complete, which is the same defect class
  # at reduced scope. So the clause is conditioned on `fail=0`, and the failing branch quotes its counts
  # rather than dropping the claim silently.
  if [ "$ARM_EMPTY" -eq 1 ]; then
    if [ "$fail" -eq 0 ]; then
      log "WARNING: fallback arm resolved EMPTY against a non-empty pool (CI_GATE_FALLBACK_ARM_MAX='${FALLBACK_ARM_MAX}') — the fallback is DISARMED by configuration, the complement was disarmed above, and the engaging pass refuses"
    else
      log "WARNING: fallback arm resolved EMPTY against a non-empty pool (CI_GATE_FALLBACK_ARM_MAX='${FALLBACK_ARM_MAX}') — the fallback is DISARMED by configuration and the engaging pass refuses; but the complement sweep above left $fail runner(s) NOT disarmed (ok=$ok fail=$fail), so those runners still carry the label"
    fi
    return 1
  fi
  for id in $ARM_IDS; do
    if ! body="$(labels_for "$rows" "$id" "$eng")"; then
      log "WARNING: runner $id is not classifiable from its own host label — left as-is"
      fail=$((fail+1)); continue
    fi
    # ⛔ log the DERIVED body per runner: this is what makes "which labels did the gate write to
    # which runner" answerable from the log, instead of one pool-wide `body=` line that claimed the
    # same thing about every runner (#2327).
    log "set_labels runner=$id body=$body"
    if printf '%s' "$body" | gh api -X PUT "repos/$REPO/actions/runners/$id/labels" --input - >/dev/null 2>&1; then
      ok=$((ok+1))
      WANTED_BODY="$id=$body"$'\n'"$WANTED_BODY"
    else
      fail=$((fail+1))
    fi
  done
  log "set_labels ok=$ok fail=$fail engagement=$eng"
  # ⛔ A PUT THAT RETURNED 0 IS NOT AN ATTACHED LABEL — VERIFY BY RE-READING. The runner agent owns
  # its label set and re-asserts it: a server-side addition lives 60-120s (measured 2026-10-29 on the
  # live pool, both directions). Reporting `ok` from the exit status let the gate record a transition
  # to `local` while ZERO runners carried the fallback label, so the queue kept queueing and the
  # instrument said the pool was routed. Re-read once and compare.
  verified=0 unverified=0
  if [ -n "$WANTED_BODY" ]; then
    local after_rows
    if after_rows="$(runner_rows 2>/dev/null)"; then
      while IFS= read -r wantline; do
        [ -n "$wantline" ] || continue
        local wid="${wantline%%=*}" wbody="${wantline#*=}" have wl expected
        have="$(printf '%s\n' "$after_rows" | awk -F'\t' -v i="$wid" '$1==i{print $2}' | tr '\n' ',')"
        # the body is a JSON label array; the host-owned labels the body deliberately omits are added
        # back by GitHub, so compare only the labels the gate claims to write.
        expected="$(printf '%s' "$wbody" | sed 's/^.*\[//; s/\].*$//' | tr ',' '\n' | tr -d '" ' | sort | tr '\n' ',')"
        wl="$(printf '%s' "$have" | tr ',' '\n' | grep -v '^\(self-hosted\|Linux\|macOS\|Windows\|X64\|ARM64\|ARM\)$' | sort | tr '\n' ',')"
        if [ "$expected" = "$wl" ]; then
          verified=$((verified+1))
        else
          unverified=$((unverified+1))
          log "set_labels REJECTED runner=$wid wanted=[$expected] observed=[$wl] — the API did not take the body we sent (agent-infra#3060)"
        fi
      done <<<"$WANTED_BODY"
    else
      log "set_labels verify SKIPPED: runner re-read failed — the write is UNCONFIRMED"
      unverified=$((unverified+1))
    fi
  fi
  log "set_labels accepted=$verified rejected=$unverified engagement=$eng (SYNCHRONOUS: what the API took on this call — durability is checked on the NEXT pass, because the runner agent re-asserts its own set 60-120s later)"
  # ⛔ PUBLISH WHAT WAS WRITTEN (#4085 review P1, measured): `ok=0 fail=0` is a SUCCESSFUL no-op (an empty
  # managed set), and a caller told only the exit status cannot tell it from a pool that was relabelled.
  SET_LABELS_OK="$ok"
  # Unverified writes are a FAILURE for the caller: recording the transition on them is what produced
  # a state file claiming `local` with no carrier.
  [ "$fail" -eq 0 ] && [ "$unverified" -eq 0 ]
}

fallback_on()  { set_labels on; }
fallback_off() { set_labels off; }

current_mode() {  # github | local | unknown
  # ⛔ PER-PAGE COUNTS, SUMMED. Without --paginate the read stops at the default 30 runners, so a
  # fallback-labelled runner that lands on a later page is invisible and the mode resolves `github`
  # while the fallback is still attached — the gate then leaves the stale fallback in place and
  # reports the wrong mode. `--jq` cannot aggregate across pages (a `length` emits one number PER
  # PAGE, which the numeric guard below would reject rather than sum), and gh 2.97 refuses `--slurp`
  # together with `--jq` (verified: "the `--slurp` option is not supported with `--jq`"), so the
  # per-page counts are summed here instead. The failure signal is unchanged: a failed or
  # non-numeric read still returns 1 (unknown), never a guessed mode.
  local n pages
  pages="$(gh api --paginate "repos/$REPO/actions/runners" \
        --jq "[.runners[] | select([.labels[].name] | index(\"$FALLBACK_LABEL\"))] | length" 2>"$GH_ERR")" || {
    # ⛔ NAME THE MISSING CAPABILITY, NOT JUST OUR SYMPTOM (agent-infra#2931 indicator 2). `gh api
    # failed: …` left the reader unable to tell a scope problem from an outage, and the token is
    # NEVER widened to fix it — the caller narrows the claim instead (see the header).
    local mode_err; mode_err="$(cat "$GH_ERR" 2>/dev/null)"
    log "gh api failed endpoint=repos/$REPO/actions/runners capability=$(census_capability "$mode_err"): ${mode_err:0:300}"
    return 1
  }
  # ⛔ SHAPE-CHECK, AND REQUIRE A DIGIT (review B2-1). `[:space:]` alone admits a read that contains
  # NO number at all (a blank/whitespace body from a proxy or a gh change) — the `awk` reduction then
  # sums nothing to 0 and the mode resolves `github` at exit 0, i.e. a verdict AND a recorded
  # transition from a read with no value in it. The line below it promises the opposite ("a failed or
  # non-numeric read still returns 1 (unknown), never a guessed mode"). The `awk` SUBSTITUTION's
  # status is captured too: a broken/absent `awk` left `${n:-0}` to read as `0`.
  case "$pages" in ''|*[!0-9[:space:]]*) log "gh api returned non-numeric: ${pages:0:300}"; return 1 ;; esac
  case "$pages" in *[0-9]*) : ;; *) log "gh api returned NO COUNT: ${pages:0:300}"; return 1 ;; esac
  n="$(printf '%s\n' "$pages" | awk '{s+=$1} END{printf "%d", s+0}')" || { log "runner-count reduction FAILED (awk)"; return 1; }
  case "$n" in ''|*[!0-9]*) log "runner-count reduction unreadable: '${n}'"; return 1 ;; esac
  if [ "$n" -gt 0 ]; then echo local; else echo github; fi
}

# mode_from_jobs — the READABLE SUBSTITUTE for the MODE question (agent-infra#2897 option B).
# ⛔ WHAT IT CANNOT DO, stated where it is used: it answers "which pool is serving", NOT "how much
# capacity is online". `runner_group_name` is populated from `actions:read` (measured 200 with the
# fleet token) where the runner INVENTORY is 403, so an inventory-blind box can still SAY which mode
# it is in — but it cannot count idle/busy/offline runners, so the capacity verdict stays
# `unknown` and the pass stays refused. Narrow the claim; do not widen the token.
# GitHub's hosted group is named exactly `GitHub Actions` — WITH A SPACE — so the group list is joined
# on `|` and split on IFS: a space-separated list splits that name into `GitHub` + `Actions` and reads
# every hosted group as "not hosted". (Caught by the suite's github arm, which is why that arm exists.)
# ANY other group name is not hosted. A job with no group yet (`-`, `""`) is ambiguous and is skipped
# rather than guessed.
# BOUND: at most MODE_INFER_RUNS in-progress runs are inspected (one jobs read each). An IDLE repo
# has no in-progress run, which is the hole this substitute cannot fill — it returns 1 (unknown).
mode_from_jobs() {
  local ids id groups out="" g IFS_SAVE
  ids="$(gh api "repos/$REPO/actions/runs?per_page=20" \
        --jq '[.workflow_runs[]|select(.status=="in_progress")|.id]|.[0:'"$MODE_INFER_RUNS"']|map(tostring)|join(" ")' 2>/dev/null)" || return 1
  [ -n "${ids// /}" ] || return 1          # nothing executing ⇒ nothing to infer from
  for id in $ids; do
    case "$id" in ''|*[!0-9]*) return 1 ;; esac
    groups="$(gh api "repos/$REPO/actions/runs/$id/jobs" \
          --jq '[.jobs[]|select(.status=="in_progress")|(.runner_group_name // "-")]|join("|")' 2>/dev/null)" || return 1
    out="$out|$groups"
  done
  IFS_SAVE="$IFS"; IFS='|'
  for g in $out; do
    case "$g" in 'GitHub Actions'|'-'|'') ;; *) IFS="$IFS_SAVE"; echo local; return 0 ;; esac
  done
  IFS="$IFS_SAVE"
  case "|$out|" in *"|GitHub Actions|"*) echo github; return 0 ;; esac
  return 1
}

# ── notify ──────────────────────────────────────────────────────────────────────
# NO external service (Slack is deprecated — it was a maintenance burden). Two
# transports, both already in the fleet, neither needs a credential we do not have:
#   1. the orchestrator inbox  — durable, append-only, read by the fleet (always works)
#   2. the cmux orchestrator lane — immediate, where the owner actually is (best-effort)
ORCH_WS="${CI_GATE_ORCH_WS-C2C97E96-0CBC-4DFE-BC91-FEF44F09B5BD}"   # ORCHESTRATOR (never dispatch here)
# ⛔ `${VAR-…}`, NOT `${VAR:-…}` (review E1): with `:-` an explicitly EMPTY value is replaced by the
# default, so `CI_GATE_ORCH_WS=""` — the obvious way to switch the cmux leg off, and what the test
# suite sets to keep the leg out of the picture — actually SENT messages to the live orchestrator
# lane. Empty now means disabled.

notify() { # $1 = text
  local text="$1"
  # 1. durable local inbox — no dependencies, cannot fail silently.
  printf '[%s] [ci-runner-gate] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$text" \
    >> "$STATE_DIR/orchestrator-inbox.log"
  log "notified -> orchestrator-inbox.log"

  # 2. cmux — best effort. A message that is not delivered must NOT fail the gate.
  #    AGENTS.md: never a bare `cmux send`; confirm the artifact, and a queued
  #    (delivered-but-not-consumed) message still counts as delivered.
  if command -v cmux >/dev/null 2>&1 && [ -n "${ORCH_WS:-}" ]; then
    if cmux agent message "$ORCH_WS" --from ci-runner-gate "$text" >/dev/null 2>&1; then
      log "notified -> cmux orchestrator lane"
    else
      log "cmux notify unavailable (inbox record stands)"
    fi
  fi
  return 0
}

# alarm_blind — THE GATE MUST SAY SO ON EVERY CYCLE IT CANNOT MEASURE (agent-infra#2897).
# ⛔ The defect was not the fail-closed exit; it was that the failure never left the log. `launchctl
# list` showed the job at last exit status 2 for as long as the state existed, and nobody knew,
# because a gate that cannot measure looked identical to a gate with nothing to say. So a blind pass
# ALARMS: through `notify()` (the durable inbox + the orchestrator lane), at most once per
# BLIND_ALARM_EVERY_S — repeating, because a one-shot alarm on a condition that lasts hours is the
# same silence one step later. The stamp file means a restarting job cannot spam the lane.
alarm_blind() { # $1 = the signature (what could not be measured, and why)
  local sig="$1" now last=0 stamp="$STATE_DIR/ci-runner-gate.blind"
  local streak_file="$STATE_DIR/ci-runner-gate.blind-streak"
  local defect_file="$STATE_DIR/ci-runner-gate.DEFECT"
  local streak=0 prev_now=0 defect_after="$BLIND_DEFECT_AFTER"
  now="$(date -u +%s)"
  # ⛔ THE STREAK IS SELF-EXPIRING, SO NO SUCCESS HOOK IS NEEDED (agent-infra#4085). Each pass is its
  # own process, so "consecutive" can only be counted across passes in a file. A gap longer than
  # BLIND_STREAK_RESET_S (default 3600 s) means the condition ENDED and this is a NEW episode, so the
  # count restarts without any pass having to remember to clear it — a reset hook is a second thing
  # that can be forgotten, and the direction it fails in is the silent one. The window is deliberately
  # NOT the alarm interval: coupling them collapses it to "any gap" as soon as that interval is 0.
  # ⛔ OUT-OF-RANGE REJECTS TOO, LIKE EVERY SIBLING KNOB (#4085 review P3). A shape check alone is not
  # enough: an out-of-intmax value makes BOTH `[ "$defect_after" -lt 1 ]` and `[ "$streak" -ge
  # "$defect_after" ]` error, and an errored arithmetic test reads as FALSE — so the DEFECT escalation
  # this function exists to add would be silently disabled by an unvalidated operand (MEASURED:
  # `[ 5 -ge 99999999999999999999 ]` -> `integer expression expected`, false). This was the one #4085
  # knob that never got the >=10-digit arm that CENSUS_READ_ATTEMPTS, CENSUS_READ_BACKOFF_S,
  # BLIND_STREAK_RESET_S and BLIND_DEFECT_EVERY_S all carry.
  case "$defect_after" in ''|*[!0-9]*) defect_after=6 ;; ??????????*) defect_after=6 ;; esac
  if [ "$defect_after" -lt 1 ]; then defect_after=1; fi
  if [ -f "$streak_file" ]; then
    read -r streak prev_now < "$streak_file" 2>/dev/null || true
    case "$streak" in ''|*[!0-9]*) streak=0 ;; esac
    case "$prev_now" in ''|*[!0-9]*) prev_now=0 ;; esac
    # ⛔ OUT-OF-RANGE IS REJECTED TO THE DEFAULT, NOT LEFT TO ERROR (#4085 review round 2). An
    # out-of-intmax value errors inside the arithmetic test, which reads as FALSE — i.e. it silently
    # DISABLES the very record this issue adds, decided by nothing but an unvalidated operand.
    case "$BLIND_STREAK_RESET_S" in ''|*[!0-9]*) local reset_s=3600 ;; ??????????*) local reset_s=3600 ;; *) local reset_s="$BLIND_STREAK_RESET_S" ;; esac
    [ "$reset_s" -lt 1 ] && reset_s=3600
    if [ "$prev_now" -gt 0 ] && [ "$((now - prev_now))" -gt "$reset_s" ]; then
      streak=0
    fi
  fi
  streak=$((streak + 1))
  # ⛔ AN UNWRITABLE STREAK IS NAMED, NOT ABSORBED (#4085 review P3, same class as the DEFECT write).
  # Without `set -e` a failed write here leaves the count advancing nowhere, so the escalation silently
  # never fires — the exact silent-disarm this change removes.
  printf '%s %s\n' "$streak" "$now" > "$streak_file" 2>/dev/null \
    || log "BLIND streak WRITE FAILED -> ${streak_file} (streak=${streak}) — the escalation counter is NOT being persisted; unwritable or blocked STATE_DIR=${STATE_DIR}"
  # ⛔ ESCALATION IS THE PART THAT WAS MISSING (#4085): 43 identical alarms produced no action. Past
  # `BLIND_DEFECT_AFTER` consecutive blind passes a durable DEFECT record is appended — and the
  # `BLIND_DEFECT_EVERY_S` time floor, not the threshold, decides how OFTEN it is written (one record
  # per 6 h at the shipped values), so a month-long condition leaves a readable handful of records
  # instead of a wall of repeats. ⛔ THIS RUNS BEFORE THE ALARM WINDOW IS CONSULTED, on purpose: a
  # suppressed NOTIFICATION is not a suppressed CONDITION, and a record that depends on the notify
  # interval disappears exactly when the pass rate outruns the interval — the long outage.
  local escalation=""
  if [ "$streak" -ge "$defect_after" ]; then
    escalation=" This is now a RECURRING DEFECT: ${streak} consecutive blind passes."
    local defect_stamp="${defect_file}.stamp" last_defect=0
    case "$BLIND_DEFECT_EVERY_S" in ''|*[!0-9]*) local every_s=21600 ;; ??????????*) local every_s=21600 ;; *) local every_s="$BLIND_DEFECT_EVERY_S" ;; esac
    [ "$every_s" -lt 1 ] && every_s=1
    [ -f "$defect_stamp" ] && last_defect="$(sed -n 1p "$defect_stamp" 2>/dev/null)"
    case "$last_defect" in ''|*[!0-9]*) last_defect=0 ;; esac
    if [ "$last_defect" -eq 0 ] || [ "$((now - last_defect))" -ge "$every_s" ]; then
      # ⛔ THE LOG LINE REPORTS THE WRITE'S OUTCOME (#4085 review P3). There is no `set -e` here, so an
      # unconditional "recorded" log asserted a durable record on an unwritable STATE_DIR — a claim of
      # a write that did not land, which is the same silence-as-reassurance shape #4085 removes. The
      # throttle stamp is written ONLY on success: stamping a FAILED write would suppress the retry for
      # a full `BLIND_DEFECT_EVERY_S` while nothing at all is on record.
      if printf '%s\tstreak=%s\t%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$streak" "$sig" >> "$defect_file" 2>/dev/null; then
        printf '%s\n' "$now" > "$defect_stamp" 2>/dev/null \
          || log "BLIND DEFECT throttle-stamp WRITE FAILED -> ${defect_stamp} — the next pass may re-record"
        log "BLIND DEFECT recorded -> ${defect_file} (streak=$streak, at most one per ${every_s}s)"
      else
        log "BLIND DEFECT WRITE FAILED -> ${defect_file} (streak=$streak) — the CONDITION IS UNRECORDED, not absent; unwritable or blocked STATE_DIR=${STATE_DIR}"
      fi
    fi
  fi
  if [ -f "$stamp" ]; then
    last="$(sed -n 1p "$stamp" 2>/dev/null)"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
  fi
  if [ "$last" -gt 0 ] && [ "$((now - last))" -lt "$BLIND_ALARM_EVERY_S" ]; then
    log "BLIND alarm SUPPRESSED (sent $((now - last))s ago, floor ${BLIND_ALARM_EVERY_S}s) — ${sig}${escalation}"
    return 0
  fi
  printf '%s\n' "$now" > "$stamp"
  notify ":warning: CI runner gate is BLIND — ${sig}. It is refusing to certify capacity (exit 2, changing nothing). Repo: ${REPO}.${escalation}"
  log "BLIND alarm SENT (at most one per ${BLIND_ALARM_EVERY_S}s while the condition lasts; streak=${streak}${escalation})"
}

# ── main ────────────────────────────────────────────────────────────────────────
# ⛔ THE MODE READ HAS A SUBSTITUTE; THE CAPACITY READ DOES NOT (agent-infra#2897). `current_mode()`
# needs the admin-only inventory. When that 403s, the gate does NOT fall back to `unknown` and stop
# talking — it reads WHO IS SERVING from the jobs endpoint (`actions:read`, which the token has) and
# labels the answer as a NARROWED claim (`source=jobs-inference`), so an inventory-blind box still
# reports a real mode instead of `cannot read runner labels` forever. The capacity question is left
# UNKNOWN on purpose: no substitute can see per-runner idle/busy, and a guessed capacity is the
# defect this change exists to remove.
mode=""
if mode="$(current_mode)"; then
  MODE_SOURCE="runners"
else
  if mode="$(mode_from_jobs)"; then
    MODE_SOURCE="jobs-inference"
    log "runner inventory UNREADABLE — mode INFERRED from recent jobs: mode=$mode source=jobs-inference (narrowed claim: the inventory was not read, so capacity is not claimed from it)"
  else
    mode="unknown"; MODE_SOURCE="none"
    log "runner inventory UNREADABLE and no in-progress job to infer from — mode=unknown source=none"
  fi
fi

if [ "$STATUS_ONLY" = 1 ]; then
  # The census is the three states, PER RUNNER, and `--status` reports them — but a manual read verb
  # does not ALARM (the scheduled pass does). Exit 2 whenever either answer required a substitute or
  # could not be read: a narrowed claim is never exit 0.
  status_rc=0
  [ "$MODE_SOURCE" = runners ] || status_rc=2
  # ⛔ "THE READ FAILED" AND "THE READ ANSWERED WITH A BODY THIS PASS CANNOT CLASSIFY" ARE TWO
  # DIFFERENT FAILURES, and collapsing them threw away the body (#3002 review P2). The old `&&` sent
  # BOTH into a branch that then read `$GH_ERR` — which the SUCCESSFUL call had just truncated to empty
  # — so the operator's diagnostic verb reported `capability=runner_inventory:empty-response` with no
  # body, inventing a cause for a read that answered. `evaluate` gets this right; this surface did not.
  if census_rows="$(runner_census)"; then
    if ! census_classify "$census_rows"; then
      CAPABILITY="$(census_capability "$census_rows")"
      # ⛔ THE EIGHT CENSUS KEYS ARE CARRIED AS `unmeasured`, NOT DROPPED (#3002 review P2). Both
      # unreadable branches used to set `CENSUS_KV=""`, so this surface printed
      # `capacity=unknown  capability=…` — a key set NO other writer emits, which a parser reads as
      # "this writer does not report those" instead of "they were not measured". `CENSUS_KV_UNMEASURED`
      # exists for exactly this and the success/blind writers already use it.
      CENSUS_VERDICT=unknown; CENSUS_KV="$CENSUS_KV_UNMEASURED"; CENSUS_DETAIL="(unread)"
      status_rc=2
      log "runner census UNREADABLE endpoint=$RUNNER_LIST_PATH capability=${CAPABILITY}; body said: ${census_rows:0:300}"
    fi
  else
    census_rows="$(cat "$GH_ERR" 2>/dev/null)"
    CAPABILITY="$(census_capability "$census_rows")"
    CENSUS_VERDICT=unknown; CENSUS_KV="$CENSUS_KV_UNMEASURED"; CENSUS_DETAIL="(unread)"
    status_rc=2
    log "runner census FAILED endpoint=$RUNNER_LIST_PATH capability=${CAPABILITY}; gh said: ${census_rows:0:300}"
  fi
  # `unmeasured`, not `measured`: this verb reports the STATES and computes no verdict, and inventing a
  # word outside the documented vocabulary made the two schedulable surfaces disagree about `capacity=`.
  echo "mode=$mode repo=$REPO source=$MODE_SOURCE capacity=${CENSUS_VERDICT:-unmeasured} ${CENSUS_KV} capability=${CAPABILITY:-none} detail=\"${CENSUS_DETAIL}\""
  exit "$status_rc"
fi

evaluate; healthy=$?          # 0 = github, 1 = unhealthy, 2 = cannot measure, 3 = demand unmeasured
if [ "$healthy" = 2 ]; then
  # ⛔ A BLIND PASS ALARMS (#2897): the fail-closed exit is right and it is also INVISIBLE, so the
  # one thing that must not happen again is a gate that spends a morning at exit 2 while the fleet
  # reads the absence of a complaint as health.
  # ⛔ SCOPED TO THE CAPACITY READ, deliberately: every other could-not-measure path in this script
  # already refuses correctly and must keep writing no inbox record and sending no notification
  # (the suite pins that, e.g. an unreadable queue count). "BLIND" means *cannot see capacity*, which
  # is the condition nobody could see; it is not a synonym for "could not measure something".
  # ⛔ THE MEASURED FIGURES COME FROM THE ABSORPTION GLOBALS, NOT FROM `queued` (#3002 review P1).
  # `queued` is declared `local` INSIDE `evaluate`, so out here it is unset and `${queued:-unmeasured}`
  # structurally ALWAYS took the default: the alarm and the verdict file — the two artifacts this pass
  # exists to produce — could not tell a 0-deep queue from an 80-deep one, and the scheduler key §5
  # advertises was a constant on exactly the path that needs it. `ABSORPTION_*` are globals set by the
  # probe, and they are what the success path already reads, so both paths now speak from one source.
  blind_queued="${ABSORPTION_QUEUED:-unmeasured}"
  blind_in_progress="${ABSORPTION_IN_PROGRESS:-unmeasured}"
  blind_oldest="${ABSORPTION_OLDEST_S:-unmeasured}"
  if [ "$CENSUS_BLIND" = 1 ]; then
    if [ "$DRY" = 1 ]; then
      # ⛔ A READ VERB CHANGES NOTHING (#3002 review P1): `--dry-run` is documented as "evaluate and
      # report, change nothing", and it used to send a real alarm, create the stamp file and overwrite
      # the verdict file — because `evaluate` runs before the DRY gate below. The consequence was worse
      # than untidy: the next SCHEDULED pass then logged `BLIND alarm SUPPRESSED (sent 1s ago)`, so an
      # operator triaging a blind box silenced the alarm for up to BLIND_ALARM_EVERY_S — the #2897
      # silence, reintroduced by a human poking the gate. `--status`, the sibling read verb, already
      # exits before this branch; the two now agree.
      log "BLIND alarm SUPPRESSED: --dry-run reports and changes nothing (capacity=unknown capability=${CAPABILITY:-runner_inventory:unreadable} queued=$blind_queued) — a read verb must not consume the ${BLIND_ALARM_EVERY_S}s alarm window the scheduled pass needs"
    else
      alarm_blind "capacity=unknown capability=${CAPABILITY:-runner_inventory:unreadable} endpoint=$RUNNER_LIST_PATH queued=$blind_queued in_progress=$blind_in_progress oldest_queued_s=$blind_oldest (see ${LOG_FILE})"
      # ⛔ FIELD PARITY WITH `write_verdict` (#3002 review P1): the unknown verdict used to carry a
      # DIFFERENT key set than the success verdict, so a strict parser saw MISSING keys rather than an
      # explicit `unmeasured`. Same keys, same order, in both writers — INCLUDING the eight census
      # keys, which this writer used to omit outright (#3002 review P2, measured: the blind line
      # carried `verdict mode mode_source capacity queued in_progress oldest_queued_s capability
      # reason` while the success line also carried `runners online_idle online_busy offline
      # demanding_idle demanding_busy label_ambiguity demand`). A census that was not read is
      # `unmeasured` — recorded, never assumed, and never absent.
      printf 'verdict=unknown mode=%s mode_source=%s capacity=unknown %s queued=%s in_progress=%s oldest_queued_s=%s capability=%s %s reason=cannot measure — capacity was not read\n' \
        "$mode" "$MODE_SOURCE" "$CENSUS_KV_UNMEASURED" "$blind_queued" "$blind_in_progress" "$blind_oldest" "${CAPABILITY:-runner_inventory:unreadable}" "$VERDICT_NO_DECISION_KV" \
        > "$VERDICT_FILE" 2>/dev/null || true
    fi
  else
    # ⛔ A COULD-NOT-MEASURE PASS MUST NOT LEAVE THE PREVIOUS PASS'S ANSWER STANDING (#3002 review P2).
    # Only the CENSUS_BLIND branch wrote `verdict=unknown`; the script's other could-not-measure exits
    # (a failed queue probe, an unreadable queued/in_progress/age/threshold/floor operand, a saturated
    # page) wrote nothing and deleted nothing, so the file went on saying `verdict=github … queued=5
    # in_progress=2` after every pass since had failed to measure. This file's own contract is "the
    # CURRENT verdict, not a log", so a consumer could not tell a current green from a stale one.
    # The line is written on the same shape as the other two writers (same keys, same order), and the
    # capacity fields are the ones this pass actually reached — `CENSUS_KV_UNMEASURED` where the census
    # never ran, `unmeasured` where the probe never answered. `--dry-run` still changes nothing.
    if [ "$DRY" = 1 ]; then
      log "verdict NOT updated: --dry-run reports and changes nothing (the previous verdict file is left untouched; this pass measured nothing it could stand behind)"
    else
      printf 'verdict=unknown mode=%s mode_source=%s capacity=%s %s queued=%s in_progress=%s oldest_queued_s=%s capability=%s %s reason=cannot measure — a leg could not be read, so this pass changed nothing (the FAIL-CLOSED line in the log names which)\n' \
        "$mode" "$MODE_SOURCE" "${CENSUS_VERDICT:-unknown}" "${CENSUS_KV:-$CENSUS_KV_UNMEASURED}" \
        "$blind_queued" "$blind_in_progress" "$blind_oldest" "${CAPABILITY:-none}" "$VERDICT_NO_DECISION_KV" \
        > "$VERDICT_FILE" 2>/dev/null || true
    fi
  fi
  log "cannot measure — FAIL-CLOSED, changing nothing (leaving mode=$mode)"
  exit 2
fi

# ⛔ DEMAND UNMEASURED — HONOUR THE DECISION AN EARLIER PASS RECORDED (agent-infra#4085, rc 3).
# THE MEASURED DEFECT THIS CLOSES: 2026-11-17T04:35:15Z, "./ci_runner_gate.sh": the queue's head scan
# ran out on ghost runs, `evaluate` returned 2, and the pass said `leaving mode=local` while **no runner
# carried the label** — three separate times capacity came back only when a human relabelled the pool by
# hand (19 runners, `with_ul` 4/23 -> 23/23). A gate whose WRITE PATH is reachable only through a READ it
# may never get is the same defect as the single-attempt census (#4104), one leg over: the instrument can
# see what it should do and cannot do it.
# ⛔ WHAT THIS PASS DOES, AND WHAT IT REFUSES TO DO. It takes NO new mode decision — not engage, not
# release — because demand was not measured and #2327's strip is not weakened by guessing. What it does is
# REPAIR: the pool is converged to the mode `ci-runner-gate.state` records, which is the decision an
# EARLIER pass took when it COULD measure. That is idempotent (`set_labels` is arm-capped on engage and
# uncapped on release, and both are plain PUTs of the derived per-runner body), it never advances the state
# file, it never sends a transition, and it never touches the hysteresis streak — a blind pass must not
# count toward DISENGAGE_TICKS, or three blind passes could release a pool nobody measured.
# ⛔ IT ALSO PUBLISHES, WHICH THE OLD PATH DID NOT: `verdict=unknown` naming the leg that could not be read,
# so the file says `demand unmeasured` instead of the previous pass's answer standing.
# ⛔ IT DOES NOT ALARM, ON PURPOSE: the alarm set is scoped to the CAPACITY read (#2897's scope is a
# recorded decision — see the rc 2 block above), and widening it here would make `alarm_blind`'s streak and
# DEFECT records mean two different conditions at once.
if [ "$healthy" = 3 ]; then
  # ⛔ THE MEASURED FIGURES COME FROM THE ABSORPTION GLOBALS, NEVER FROM `$queued` (#3002 review P1 — the
  # same correction the rc 2 block carries): `queued` is `local` to `evaluate`, so out here it is unset and
  # a `${queued:-unmeasured}` would structurally ALWAYS take the default. These three are what the probe
  # actually read on this pass, and `unmeasured` is a fact, not a default.
  blind_queued="${ABSORPTION_QUEUED:-unmeasured}"
  blind_in_progress="${ABSORPTION_IN_PROGRESS:-unmeasured}"
  blind_oldest="${ABSORPTION_OLDEST_S:-unmeasured}"
  # ⛔ THE CAPABILITY IS CAPTURED HERE, NOT READ AT WRITE TIME (review P2, measured). `$CAPABILITY` is a
  # global that `set_labels` OVERWRITES when ITS OWN enumeration fails, and the repair runs BETWEEN this
  # point and the last verdict write — so a writer reading `${CAPABILITY:-none}` at call time published
  # the LABEL read's capability beside a `capacity=` the CENSUS measured. Measured on the
  # enumeration-failure shape: `capacity=saturated` (a certifying census verdict) next to
  # `capability=runner_inventory:upstream http=5xx` (the label read) on one durable line. `capability=`
  # is defined as the INVENTORY read's capability (the `CAPABILITY` declaration at the top), so the census value is the honest one; the
  # label read's failure is already named by `set_labels`' own log lines.
  blind_capability="${CAPABILITY:-none}"
  if [ "$DRY" = 1 ]; then
    # A READ VERB CHANGES NOTHING (#3002): no relabel, no verdict file, no state.
    log "verdict NOT updated and NO repair applied: --dry-run reports and changes nothing (demand is unmeasured: the head scan could not reach the head of real demand; the pool was NOT converged to $(cat "$STATE_FILE" 2>/dev/null || echo 'the recorded mode — none recorded'))"
    echo "dry-run: mode=$mode demand=unmeasured recorded=$(cat "$STATE_FILE" 2>/dev/null || echo unknown) — a demand-blind pass takes no mode decision and would only converge the pool to the recorded mode"
    exit 2
  fi
  # ⛔ ONE WRITER, AND ITS CLAIM IS THE PASS'S OUTCOME (review P1, measured). This line used to be a bare
  # `printf` written BEFORE the recorded-mode read and BEFORE the repair, with the claim hardcoded:
  # "the pool was converged to the mode the state file records". On the NO-RECORDED-MODE arm (nothing
  # existed to converge to — no PUT is sent at all) and on the REPAIR-FAILED arm (the labels are
  # unchanged) the durable verdict therefore asserted a convergence that did not happen and a state file
  # that does not exist — the exact defect class this file's #r2c arm pins for the DEFECT write ("a
  # FAILED defect write does NOT log 'recorded' — the log must not assert a durable record that does not
  # exist"); and `verdict=` is the surface a scheduler/operator reads to answer the one question this
  # branch exists to answer ("did the gate restore the pool?").
  # ⛔ TWO WRITES, BOTH TRUE AT THEIR MOMENT. The first says the repair is IN PROGRESS and claims no
  # outcome, so a pass killed mid-PUT cannot leave the PREVIOUS pass's answer standing (#3002); the
  # second replaces the claim with what actually happened on every terminal arm.
  # ⛔ FIELD PARITY WITH `write_verdict` (review P3): same keys, same order — including `held=`,
  # `streak=` and `engagement_lost=`, which a NON-DECIDING pass reports as `unmeasured` rather than
  # omitting (`$VERDICT_NO_DECISION_KV`, defined once at the top and used by every non-deciding writer).
  # This is the #3002 P2 rule ("missing != unmeasured") applied to the three keys the success writer
  # always carries: this pass takes no hold/disengage decision and reads no durability, so a `0` here
  # would be a number the pass never measured.
  write_blind_verdict() { # $1 = what happened to the pool, in this pass's own words
    printf 'verdict=unknown mode=%s mode_source=%s capacity=%s %s queued=%s in_progress=%s oldest_queued_s=%s capability=%s %s reason=cannot measure — DEMAND was not measured (the head scan ran out on runs with no queued job), so this pass took NO mode decision; %s\n' \
      "$mode" "$MODE_SOURCE" "${CENSUS_VERDICT:-unknown}" "${CENSUS_KV:-$CENSUS_KV_UNMEASURED}" \
      "$blind_queued" "$blind_in_progress" "$blind_oldest" "$blind_capability" "$VERDICT_NO_DECISION_KV" "$1" \
      > "$VERDICT_FILE" 2>/dev/null || true
  }
  # ⛔ THE FIRST WRITE NAMES NO UNREAD VALUE (review P3): it used to say "the repair to the RECORDED mode
  # is IN PROGRESS" BEFORE the state file is read (`recorded=` is four lines below), so on the
  # no-recorded-mode arm — where no repair ever begins — a pass killed inside this window left a durable
  # verdict claiming a repair in progress to a mode that does not exist. The POSITION is deliberate (#3002:
  # a killed pass must not leave the PREVIOUS pass's answer standing); only the claim is bounded.
  write_blind_verdict "any repair this pass attempts is IN PROGRESS — its outcome replaces this line when it completes, and is in the log"
  # ⛔ THE RECORDED MODE IS READ FROM THE STATE FILE, AND ONLY A MODE IT ACTUALLY RECORDS IS ACTED ON.
  # An absent/garbled state file means no earlier pass took a decision, and `prev`'s own convention is
  # `unknown` — so there is nothing to converge TO, and labelling the pool here would be exactly the
  # "label on an unmeasured signal" this direction refuses. Nothing is written and nothing is PUT.
  recorded="$(cat "$STATE_FILE" 2>/dev/null || true)"
  case "$recorded" in
    local|github) ;;
    *) log "repair SKIPPED: no recorded mode to converge to (state file says '${recorded:-absent}') — a demand-blind pass takes no new mode decision, and it will not label the pool on an unmeasured signal; nothing changed"
       write_blind_verdict "no mode is recorded in the state file ('${recorded:-absent}'), so there was NOTHING to converge to and the pool was NOT relabelled"
       log "cannot measure DEMAND — FAIL-CLOSED, changing nothing (leaving mode=$mode)"
       exit 2 ;;
  esac
  # The pool is already in the recorded mode: nothing to converge, and a blind pass must not PUT labels
  # it was not asked to change (a PUT storm on the runner agent's own label set is a real cost — the
  # agent re-asserts 60-120 s later, which is why the success path compares modes rather than re-writing).
  # ⛔ THE SKIP REQUIRES A LABEL READING, NOT A SUBSTITUTE — the same ruling this file already makes for
  # the hysteresis hold in `main` ("key the hold on `prev` … NOT on `mode`"), because a reading that
  # resolves from the JOBS INFERENCE is not the pool's label state). `current_mode` counts the runners
  # carrying the fallback label; `mode_from_jobs` answers "which pool is SERVING" — a NARROWED claim
  # (#2897) — and the two are NOT interchangeable at a write decision. Measured shape: recorded mode
  # `github`, the labels still ARMED, and ONE in-flight `ubuntu-latest` workflow makes the inference
  # answer `github`; the equality below then held, the repair the recorded decision demands was SKIPPED,
  # and the durable verdict told an operator the pool "ALREADY advertised" a mode this pass never read.
  # That is the fail-open direction this whole branch exists to close — a repair skipped AND reported as
  # unnecessary. It is reachable whenever the count read fails alone: `runner_census` RETRIES in-pass
  # (#4085) and this read does NOT, so a 5xx/rate-limit blip on this call lands the pass here with
  # `mode_source=jobs-inference` and a measured census. An UNREAD label state is not "already converged",
  # so the pass converges instead: one idempotent PUT of the RECORDED mode, which is exactly what it
  # does when the two modes differ. The cost that buys the safety is a redundant PUT against a pool that
  # may already be in that mode; the opposite costs a strip that never happens and is reported as done.
  if [ "$mode" = "$recorded" ] && [ "$MODE_SOURCE" = runners ]; then
    log "repair: the pool already advertises the recorded mode=$recorded (measured mode=$mode) — nothing to converge; the pass changed nothing"
    write_blind_verdict "the pool ALREADY advertised the recorded mode=$recorded, so nothing needed converging and no label was written"
    log "cannot measure DEMAND — the recorded mode was already in force (leaving mode=$mode)"
    exit 2
  fi
  # ⛔ THE REPAIR'S REASON IS STATED IN THIS PASS'S OWN TERMS — and `MODE_SOURCE` is THREE-valued
  # ("runners | jobs-inference | none"), not two (review P2, measured). Collapsing `none` into
  # `jobs-inference` asserted "mode is only INFERRED" on a pass where NO inference was taken either
  # (`main` logs `mode=unknown … no in-progress job to infer from`), i.e. an absent answer described as a
  # present one. `unknown` there is the ABSENCE of a reading, and that is what the sentence must say.
  if [ "$mode" = "$recorded" ]; then
    log "repair: mode=$mode equals the recorded mode=$recorded, but this pass could NOT read the runner labels (mode_source=$MODE_SOURCE) — a substituted reading says which pool is SERVING, not what the labels SAY, so it is not evidence the pool advertises the recorded mode and this pass does NOT skip the repair on it"
    repair_why="a reading equal to the recorded mode came from a SUBSTITUTE (mode_source=$MODE_SOURCE), and the pool's LABEL state is UNESTABLISHED"
  elif [ "$MODE_SOURCE" = runners ]; then
    repair_why="this pass measures mode=$mode"
  elif [ "$MODE_SOURCE" = jobs-inference ]; then
    repair_why="the label read did not answer, so mode=$mode is only INFERRED from which pool is SERVING (mode_source=jobs-inference) and the pool's LABEL state is UNESTABLISHED"
  else
    repair_why="NEITHER the label read NOR a job inference answered (mode_source=$MODE_SOURCE), so mode=$mode is the ABSENCE of a reading rather than a mode — the pool's LABEL state is UNESTABLISHED"
  fi
  log "repair: the state file records mode=$recorded but $repair_why — CONVERGING the pool to the RECORDED mode=$recorded (repair of an earlier pass's decision, not a new one; the state file is NOT advanced and no transition is notified)"
  repair_ok=1
  if [ "$recorded" = local ]; then fallback_on || repair_ok=0; else fallback_off || repair_ok=0; fi
  # ⛔ TWO PRECONDITIONS, NOT ONE (review P1, measured): `repair_ok` records that `set_labels` reported NO
  # FAILURE, which an EMPTY managed set also does (`set_labels` returns success on `fail=0` and leaves
  # `ok=0`) — so a
  # pass that wrote NOTHING and one that relabelled the pool were indistinguishable, and this arm
  # published a convergence for both. `SET_LABELS_OK` is the write COUNT the function now publishes; the
  # convergence verb requires ok>0, and the empty-set arm below claims no convergence at all.
  if [ "$repair_ok" = 1 ] && [ "${SET_LABELS_OK:-0}" -gt 0 ]; then
    # ⛔ THE CONVERGENCE IS RE-MEASURED, NOT INFERRED FROM THE WRITE (review P1, measured). `set_labels`
    # writes ONLY the runners carrying this gate's pool marker (`managed_ids`), while `mode`
    # counts EVERY runner carrying the fallback label (`current_mode`'s count read) — and this file's own
    # vocabulary defines "the pool advertises mode=X" as that COUNT (see the `carriers` line above
    # `write_verdict`: mode=local means AT LEAST ONE runner carries the fallback label). So a write that
    # lands on the managed set does NOT establish that the pool's count changed: a runner outside the
    # pool can still carry `ubuntu-latest` (the suite's (i) fixture — never relabelled, by design #2327),
    # and the line would then claim a pool-wide convergence the very next pass contradicts. Measured, on
    # the release-repair path with one such runner present: `repair OK … the pool now advertises github`
    # and the verdict `the pool was converged to the mode the state file records (github)`, while the
    # next pass read `mode=local`. The same line also published `mode=`, the PRE-write reading, beside a
    # post-write claim — one durable line disagreeing with itself. So the post-repair state is READ, and
    # the claim is only as wide as the re-read: the managed write is what this pass performed, and the
    # pool's advertised mode is what it measures afterwards.
    post_mode=""
    if post_mode="$(current_mode)"; then
      mode="$post_mode"; MODE_SOURCE="runners"
    else
      # ⛔ A RE-READ THAT DID NOT ANSWER LEAVES NO CURRENT POOL-WIDE VALUE, so the durable line may not
      # carry the pre-write one as if it were current. `unknown`/`none` is this file's vocabulary for
      # exactly that (and the claim text below says the managed write landed).
      post_mode=""; mode="unknown"; MODE_SOURCE="none"
    fi
    if [ "$post_mode" = "$recorded" ]; then
      log "repair OK: the pool was converged to the recorded mode=$recorded — CONFIRMED by a post-repair re-read (mode=$post_mode); ${SET_LABELS_OK} runner(s) were written, demand is still UNMEASURED, so no mode decision was taken and the state file still says $recorded"
      write_blind_verdict "the pool was converged to the mode the state file records ($recorded), and a post-repair re-read of the label state AGREES (mode=$recorded)"
      log "cannot measure DEMAND — no mode decision taken, pool converged to the recorded mode=$recorded where it differed — the pool now advertises $recorded and the recorded DECISION is unchanged (the state file still says $recorded)"
    elif [ -z "$post_mode" ]; then
      # The write landed on the managed set; the pool-wide question was not answerable afterwards.
      log "repair OK (MANAGED SET ONLY): ${SET_LABELS_OK} managed runner(s) were converged to the recorded mode=$recorded, but the post-repair re-read did not answer — the POOL-WIDE label state is UNMEASURED (mode=unknown on this line is the absence of a reading, not a pool state); the state file still says $recorded and this pass took no new decision"
      write_blind_verdict "the gate's MANAGED runners were converged to the mode the state file records ($recorded), but a post-repair re-read did NOT answer — the POOL-WIDE mode is unmeasured and $recorded is NOT confirmed — the recorded decision is unchanged"
      log "cannot measure DEMAND — no mode decision taken: the managed runners were converged to the recorded mode=$recorded, but the POOL-WIDE mode is unmeasured (the post-repair re-read did not answer) — the recorded DECISION is unchanged (the state file still says $recorded)"
    else
      # ⛔ THE CAUSE IS DIRECTION-DEPENDENT (review P1, measured). "A runner outside this gate's ownership
      # still carries the label" is only TRUE when a carrier exists; `mode=github` means ZERO carriers by
      # this file's own definition, so on the ENGAGE direction that sentence asserted the opposite of what
      # the re-read had just proved — one durable line contradicting itself (measured: recorded=local, an
      # EMPTY managed set, re-read github). So the cause names what THIS direction's disagreement means.
      if [ "$recorded" = local ]; then
        post_cause="no runner carries the fallback label AT ALL, so the write did NOT stick — the PUTs were accepted when they ran, and either the runner agent re-asserts its own label set 60-120 s later, or no runner the API reports still carries it (deregistered between the writes and this re-read, or a read that lags)"
      else
        post_cause="at least one runner still carries the fallback label: a carrier OUTSIDE this gate's managed set (set_labels writes only the managed set, #2327), or a PUT the runner agent has since re-asserted"
      fi
      log "repair OK (MANAGED SET ONLY): ${SET_LABELS_OK} managed runner(s) were converged to the recorded mode=$recorded, but the post-repair re-read does NOT agree — the pool-wide mode is $post_mode: ${post_cause}; the state file still says $recorded and this pass took no new decision"
      write_blind_verdict "the gate's MANAGED runners were converged to the mode the state file records ($recorded), but a post-repair re-read does NOT confirm the pool-wide mode — mode=$post_mode, i.e. ${post_cause} — the recorded decision is unchanged"
      log "cannot measure DEMAND — no mode decision taken: the managed runners were converged to the recorded mode=$recorded, but the POOL-WIDE mode is mode=$post_mode — the recorded DECISION is unchanged (the state file still says $recorded)"
    fi
  elif [ "$repair_ok" = 1 ]; then
    # ⛔ A REPAIR THAT WROTE NOTHING IS NOT A CONVERGENCE (review P1, measured). `ok=0` with `fail=0` means the
    # managed set is EMPTY: no runner carries this gate's pool marker, so `set_labels` had nothing to PUT and
    # its exit status still says success. Nothing was relabelled, so — unlike the arms above — there is no
    # write to observe and `mode` is still this pass's reading. No re-read.
    # ⛔ AND THAT READING IS ONLY A LABEL READING WHEN `mode_source=runners` (review P1, measured). `mode`
    # can be `mode_from_jobs`' answer ("which pool is SERVING, not what the labels SAY"), which the repair
    # reason three lines above already refused to call a label state — publishing it here as "the pool's
    # mode" reintroduced exactly that substitution on the newest path. Measured: the (d11) fixture's own
    # verdict read `mode=local mode_source=jobs-inference … the pool's mode is still local` while the pool
    # carried NO fallback label at all. So the claim follows the source, as the skip arm above does.
    # ⛔ THREE-VALUED, LIKE `repair_why` ABOVE (review P2, measured): `jobs-inference` is "only the SERVING
    # inference", but `none` is NO inference at all, and calling `mode=unknown` an inference there described
    # an absent answer as a present one — on the durable verdict file.
    if [ "$MODE_SOURCE" = runners ]; then
      no_write_mode="the pool's LABEL state is still mode=$mode (read on this pass, and no write changed it)"
    elif [ "$MODE_SOURCE" = jobs-inference ]; then
      no_write_mode="the pool's LABEL state is UNMEASURED — this pass never read it (mode_source=jobs-inference), and mode=$mode is only the SERVING inference, not what the labels say"
    else
      no_write_mode="the pool's LABEL state is UNMEASURED — NEITHER the label read NOR a job inference answered (mode_source=$MODE_SOURCE), so mode=$mode is the ABSENCE of a reading, not a mode"
    fi
    log "repair WROTE NOTHING: set_labels reported no failure but wrote NO runner (ok=0) — the managed set is EMPTY (no runner carries this gate's pool marker), so nothing was relabelled; ${no_write_mode}; the recorded mode=$recorded is NOT confirmed"
    write_blind_verdict "the repair wrote NOTHING — no runner carries this gate's pool marker, so there was nothing to relabel; ${no_write_mode} — the recorded mode ($recorded) is NOT confirmed"
    log "cannot measure DEMAND — no mode decision taken, and NO repair was performed: the managed set is EMPTY (nothing carries this gate's pool marker); ${no_write_mode}; the recorded DECISION is unchanged (the state file still says $recorded)"
  else
    # ⛔ A REPAIR THAT DID NOT LAND IS NAMED, NOT ABSORBED: this is the write path whose failure is
    # indistinguishable from success in the state file (which is not written here either way).
    # ⛔ "THE LABELS ARE UNCHANGED" WAS FALSE ON THE SHAPE THIS ARM MOST OFTEN SEES (review P2,
    # measured). `set_labels` fails a repair when ANY runner's PUT fails, and the suite's own d6 arm is
    # a PARTIAL write (`GH_PUT_FAIL_ID` fails one runner while the other lands → `set_labels ok=1
    # fail=1`, `accepted=1`): one managed runner IS relabelled. A second reachable shape is the
    # arm-capped engage (`CI_GATE_FALLBACK_ARM_MAX=0`): the refusal PRECEDES the arm loop, so no arm id
    # is armed — but the COMPLEMENT sweep has already run, so managed runners outside the arm ARE
    # disarmed. Either way the write did not complete and the pool may be partly changed.
    # So the durable line may not say the labels are unchanged, and it may not say the pool still
    # advertises `$mode` either — the pass measured `$mode` BEFORE the write. It names what it knows:
    # the write did not complete, and the recorded mode is NOT confirmed.
    log "repair FAILED: the pool could NOT be converged to the recorded mode=$recorded (mode was $mode before the write) — set_labels did NOT complete (see the set_labels lines above: the ok=/fail= count when runners were written, 'no labels changed' when the enumeration refused, 'fallback arm resolved EMPTY' when the engage arm carried nothing), so the labels are PARTIALLY changed AT BEST and mode=$recorded is NOT confirmed; this is the #4085 write path failing, not a decision"
    # ⛔ AND THE VERDICT'S OWN `mode=` KEY MAY NOT CARRY THAT READING EITHER (review P2, measured). The
    # sentence above forbids publishing "the pool still advertises $mode" because `mode` was read BEFORE a
    # write that may have PARTLY landed — but `write_blind_verdict` prints `mode=%s mode_source=%s` from
    # exactly that reading, so the durable line contradicted the claim sitting next to it. Measured on
    # (d6): `mode=github mode_source=runners` beside "the pool's labels may be PARTIALLY changed", while
    # that arm's partial ENGAGE (`set_labels ok=1 fail=1`) has just armed one of the two managed runners —
    # i.e. the pool may now advertise `local`, the OPPOSITE of the value the file published. A scheduler
    # branching on `mode=` read the pre-write pool as the current one, which is the fail-open direction
    # for the same reason a stale `verdict=` is (#3002). After an incomplete write this pass holds NO
    # pool-wide label reading, so the key carries this file's vocabulary for exactly that — `unknown`/
    # `none`, the same pair the "re-read did not answer" arm above uses. (Stated, not implied: the log line
    # above still NAMES the pre-write reading, in the past tense and labelled as such, which is a true
    # statement about what this pass measured; the durable key is not.)
    mode="unknown"; MODE_SOURCE="none"
    write_blind_verdict "the repair to the recorded mode=$recorded was ATTEMPTED AND FAILED — set_labels did NOT complete (see the set_labels lines in the log), so the pool's labels may be PARTIALLY changed and mode=$recorded is NOT confirmed"
    # The closing log line is arm-specific too: the shared one said "pool converged … where it differed",
    # which on this arm names an action that did not happen (same defect class, in the log this time).
    # ⛔ THE ARM'S TERMINAL LINE MAY NOT PUBLISH THE PRE-WRITE READING (review P2/P3, measured). `mode` is
    # `current_mode` taken BEFORE the write (up in `main`), so `(leaving mode=$mode)` reported a pre-repair
    # measurement as the pool's post-repair state — after a PARTIAL write that is false, and it contradicts
    # the line above it. What the pass knows: the repair did not land, and the labels may be partly changed.
    log "cannot measure DEMAND — no mode decision taken, and the repair to the recorded mode=$recorded did NOT land — the pool's labels may be PARTIALLY changed (see the set_labels lines above); mode=$recorded is NOT confirmed"
  fi
  exit 2
fi

if [ "$healthy" = 0 ]; then
  want="github"
  # ⛔ THE ABSORPTION FIGURES ARE QUOTED, THE CLAIM IS NOT (review P1). In fallback mode the
  # `in_progress` count includes the pool's own runs, so the reading cannot certify that HOSTED is
  # absorbing — the pre-existing legs are what decided, and the reason says so instead of borrowing
  # the absorption leg's authority for a verdict it did not reach.
  if [ "$mode" = github ]; then
    absorption="queue absorbing: oldest_queued_s=$ABSORPTION_OLDEST_S in_progress=$ABSORPTION_IN_PROGRESS"
  else
    absorption="absorption NOT attributable in mode=$mode (in_progress includes pool runs): oldest_queued_s=$ABSORPTION_OLDEST_S in_progress=$ABSORPTION_IN_PROGRESS"
  fi
  # ⛔ THE CAPACITY READING IS QUOTED IN EVERY VERDICT, AND IT CAN VETO THE WORD "healthy" (#2904).
  # The legs above can pass while the pool is at 2 of 8 with 6 registrations OFFLINE (and the read
  # cannot say whether any of them ever connected — see `offline` above),
  # and calling that "healthy" is what sent a human out to rediscover the shortage by hand. Where
  # capacity is IDLE while work waits — or where no registration is online at all — the verdict still
  # routes to GitHub (nothing a relabel could fix, and in mode=github the pool is stripped by design)
  # but it must NOT be certified, and the reason says so instead.
  case "$CENSUS_VERDICT" in
    idle-unused|all-offline|unknown)
      reason="GitHub-hosted legs pass BUT CAPACITY NOT CERTIFIED (capacity=$CENSUS_VERDICT: $CENSUS_DETAIL; $absorption)" ;;
    *)
      reason="GitHub Actions healthy (component operational, no Actions incident, demand_runs=${ABSORPTION_DEMANDING:-unmeasured} < $QUEUE_THRESHOLD (raw depth ${ABSORPTION_QUEUED:-unmeasured}, ghost_runs=${ABSORPTION_GHOSTS:-unmeasured}), $absorption; capacity=$CENSUS_VERDICT: $CENSUS_DETAIL)" ;;
  esac
else
  want="local"
  reason="GitHub-hosted UNHEALTHY — ${UNHEALTHY_LEG:-unknown leg}; routed CI to the local pool (capacity=$CENSUS_VERDICT: $CENSUS_DETAIL)"
fi

# ⛔ THE VERDICT FILE IS WHAT MAKES THE INSTRUMENT READABLE BY SOMETHING OTHER THAN A HUMAN (#2931):
# one `key=value` line per pass, so a scheduler or a fleet report can branch on `capacity=` and on the
# per-runner counts instead of parsing prose. `ci-runner-gate.state` keeps its single-word shape (its
# readers compare it verbatim), and this file is OVERWRITTEN — it is the CURRENT verdict, not a log;
# the log is the history.
write_verdict() { # $1 = the verdict word (want); $2 held, $3 streak, $4 engagement_lost
  printf 'verdict=%s mode=%s mode_source=%s capacity=%s %s queued=%s in_progress=%s oldest_queued_s=%s capability=%s held=%s streak=%s engagement_lost=%s reason=%s\n' \
    "$1" "$mode" "$MODE_SOURCE" "$CENSUS_VERDICT" "$CENSUS_KV" \
    "${ABSORPTION_QUEUED:-unmeasured}" "${ABSORPTION_IN_PROGRESS:-unmeasured}" "${ABSORPTION_OLDEST_S:-unmeasured}" \
    "${CAPABILITY:-none}" "${2:-0}" "${3:-0}" "${4:-0}" "$reason" > "$VERDICT_FILE" 2>/dev/null || true
}

prev="$(cat "$STATE_FILE" 2>/dev/null || echo unknown)"
# `carriers` is what the pool ADVERTISES right now (mode=local means at least one runner carries the
# fallback label). It is re-measured on every pass, so a label that evaporated after a previous tick's
# write is visible HERE and nowhere earlier.
DUR_FILE="$STATE_DIR/ci-runner-gate.engagement-durability"
ENGAGEMENT_LOST=0

# ⛔ LOG THE REASON ON THE PATH THAT ACTS, not only in --dry-run (#2904). The reason names the LEG
# that decided — "not absorbing" vs "queue over threshold" — and without it the durable log records
# what the gate did while the reader has to reconstruct why. The transition notification carries the
# same text; this is the copy that survives when the notification's transport does not.
log "reason=$reason"

if [ "$DRY" = 1 ]; then
  echo "dry-run: mode=$mode want=$want prev=$prev reason=$reason"
  echo "dry-run: capacity=${CENSUS_VERDICT} ${CENSUS_KV} mode_source=${MODE_SOURCE}"
  exit 0
fi

# ⛔ RE-CONVERGE UNTIL THE TRANSITION IS RECORDED (review B2-3). `mode != want` is a cheap
# approximation of "the pool matches the desired labels", and it is not equivalent: a PARTIAL relabel
# (one PUT failed) leaves one runner labelled, so the next pass reads `mode == want` and would skip
# the relabel entirely — recording the transition while the un-relabelled runner is never retried
# and never mentioned. The state file records convergence, so its absence is the trigger to converge:
# `prev != want` re-applies the (idempotent) labels until the transition is actually recorded.
# ⛔ SYMMETRIC HYSTERESIS + DEADBAND (agent-infra#4908). Measured live: 18+ github<->local flips in a
# day while demand hovered around the threshold — engage acted on ONE tick, and disengage released the
# pool while demand was still just under it. Both directions now need CI_GATE_ENGAGE_TICKS /
# CI_GATE_DISENGAGE_TICKS consecutive readings (a recorded mode is held; a fresh `unknown` box still
# converges on the first pass), and disengage additionally requires the queue to have drained below the
# RELEASE bound (threshold - CI_GATE_QUEUE_DEADBAND). Engage stays at QUEUE_THRESHOLD — the owner's
# 2026-11-02 ruling (tortoise#9878) sets WHEN the pool is offered, so the deadband is on the release
# side only.
STREAK_FILE="$STATE_DIR/ci-runner-gate.disengage-streak"
ENGAGE_STREAK_FILE="$STATE_DIR/ci-runner-gate.engage-streak"
DISENGAGE_TICKS="${CI_GATE_DISENGAGE_TICKS:-3}"
ENGAGE_TICKS="${CI_GATE_ENGAGE_TICKS:-3}"
QUEUE_DEADBAND="${CI_GATE_QUEUE_DEADBAND:-4}"
# ⛔ THE SAME RANGE BOUND EVERY OTHER `[ -ge ]` OPERAND IN THIS FILE CARRIES (#3060 review P2): a value
# with more than 9 digits (or a corrupt streak file) wraps, an errored comparison reads as FALSE, and
# FALSE here means RELEASE ON THE FIRST READING — the fail-open shape this whole block exists to stop.
case "$DISENGAGE_TICKS" in ''|*[!0-9]*|0?*) DISENGAGE_TICKS=3 ;; esac
if [ ${#DISENGAGE_TICKS} -gt 9 ] || [ "$DISENGAGE_TICKS" -lt 1 ]; then DISENGAGE_TICKS=3; fi
case "$ENGAGE_TICKS" in ''|*[!0-9]*|0?*) ENGAGE_TICKS=3 ;; esac
if [ ${#ENGAGE_TICKS} -gt 9 ] || [ "$ENGAGE_TICKS" -lt 1 ]; then ENGAGE_TICKS=3; fi
case "$QUEUE_DEADBAND" in ''|*[!0-9]*|0?*) QUEUE_DEADBAND=4 ;; esac
if [ ${#QUEUE_DEADBAND} -gt 9 ]; then QUEUE_DEADBAND=4; fi
# ⛔ KEY THE HOLD ON `prev` (the DURABLE "we engaged it" record), NOT ON `mode` (this pass's reading).
# Measured by review: with `prev=local` and a reading that resolves `mode=unknown` (or a jobs-inferred
# `github`), keying on `mode` skipped the hold, reset the streak, and the `prev != want` re-converge arm
# then stripped the pool — a single non-local reading stripping capacity, which is what hysteresis is
# for. `prev` cannot be moved by one hostile reading; that is the whole point of it.
if [ "$want" = "github" ] && [ "$prev" = "local" ]; then
  # ⛔ THE DEADBAND IS A HOLD, NOT A SKIP OF THE STREAK. A reading above the RELEASE bound is not an
  # eligible release reading, so the streak resets to 0 and the pool stays engaged — 9<->12 hovering
  # around a threshold of 10 releases only once demand has actually drained (<= 6 at the shipped
  # values). A non-numeric or out-of-range demand holds (the fail-closed direction: never strip on an
  # unvalidated operand).
  # 10# forces BASE-10: a leading-zero threshold (`08`) must not be read as octal or make the
  # arithmetic error (an errored branch would fall through and release the pool).
  release_bound=$((10#$QUEUE_THRESHOLD - 10#$QUEUE_DEADBAND))
  if [ "$release_bound" -lt 0 ]; then release_bound=0; fi
  band_demand="${ABSORPTION_DEMANDING:-}"
  case "$band_demand" in
    ''|*[!0-9]*|0?*) band_demand="$QUEUE_THRESHOLD" ;;
    ??????????*) band_demand="$QUEUE_THRESHOLD" ;;
  esac
  if [ "$band_demand" -gt "$release_bound" ]; then
    log "hysteresis: holding local (deadband: demand_runs=$band_demand > release bound $release_bound = threshold $QUEUE_THRESHOLD - deadband $QUEUE_DEADBAND) — disengage not taken"
    want="local"; HELD=1; STREAK=0
    printf '0' >"$STREAK_FILE" 2>/dev/null || true
  else
    streak="$(cat "$STREAK_FILE" 2>/dev/null)"; case "$streak" in ''|*[!0-9]*|0?*) streak=0 ;; esac
    if [ ${#streak} -gt 9 ]; then streak=0; fi
    streak=$((streak+1))
    if [ "$streak" -lt "$DISENGAGE_TICKS" ]; then
      log "hysteresis: holding local (github reading $streak/$DISENGAGE_TICKS) — disengage not taken"
      want="local"; HELD=1; STREAK="$streak"
    else
      log "hysteresis: disengage confirmed ($streak/$DISENGAGE_TICKS) — releasing the pool"
      HELD=0; STREAK="$streak"
    fi
    printf '%s' "$streak" >"$STREAK_FILE" 2>/dev/null || true
  fi
  printf '0' >"$ENGAGE_STREAK_FILE" 2>/dev/null || true
elif [ "$want" = "local" ] && [ "$prev" = "github" ]; then
  # ⛔ ENGAGE HYSTERESIS (#4908): the mirror of the disengage hold, keyed on `prev` the same way. A
  # recorded `github` mode holds against a transient local reading until ENGAGE_TICKS agree.
  streak="$(cat "$ENGAGE_STREAK_FILE" 2>/dev/null)"; case "$streak" in ''|*[!0-9]*|0?*) streak=0 ;; esac
  if [ ${#streak} -gt 9 ]; then streak=0; fi
  streak=$((streak+1))
  if [ "$streak" -lt "$ENGAGE_TICKS" ]; then
    log "hysteresis: holding github (local reading $streak/$ENGAGE_TICKS) — engage not taken"
    want="github"; HELD=1; STREAK="$streak"
  else
    log "hysteresis: engage confirmed ($streak/$ENGAGE_TICKS) — routing CI to the pool"
    HELD=0; STREAK="$streak"
  fi
  printf '%s' "$streak" >"$ENGAGE_STREAK_FILE" 2>/dev/null || true
  printf '0' >"$STREAK_FILE" 2>/dev/null || true
else
  printf '0' >"$STREAK_FILE" 2>/dev/null || true
  printf '0' >"$ENGAGE_STREAK_FILE" 2>/dev/null || true
fi

# ⛔ DID THE PREVIOUS ENGAGEMENT SURVIVE? (agent-infra#3060, VGATE P1). `prev=local` means a past pass
# wrote the labels and the state file recorded engagement. `mode` is re-measured from the API on THIS
# pass. If the pool now advertises nothing, the label evaporated between the two passes — the measured
# 60-120s re-assertion — and every synchronous check we can do on the writing pass will have said
# "accepted". Record it, count it, re-apply, and let the exit status carry the failure: a gate that
# reports `local` while the pool carries nothing is the exact instrument defect this issue is about.
if [ "$prev" = "local" ] && [ "$mode" != "local" ] && [ "$want" = "local" ]; then
  lost="$(cat "$DUR_FILE" 2>/dev/null)"; case "$lost" in ''|*[!0-9]*) lost=0 ;; esac
  if [ ${#lost} -gt 9 ]; then lost=0; fi
  lost=$((lost+1))
  printf '%s' "$lost" >"$DUR_FILE" 2>/dev/null || true
  ENGAGEMENT_LOST=1
  log "ENGAGEMENT LOST: the state file says mode=local but this pass measures NO carrier (mode=$mode) — the label did not survive the write; re-applying (lost=$lost)"
else
  printf '0' >"$DUR_FILE" 2>/dev/null || true
fi

# The current verdict is recorded BEFORE the action, so a relabel that fails still leaves the
# measurement it acted on visible to whoever reads the state next — but AFTER hysteresis, so the file
# carries the DECISION this pass took, not the reading it started from. `held=` and `streak=` are what
# separate "we chose to hold the pool" from "the strip was attempted and failed" (both used to look
# identical: verdict=github with the state file still saying local).
write_verdict "$want" "${HELD:-0}" "${STREAK:-0}" "${ENGAGEMENT_LOST:-0}"

if [ "$mode" != "$want" ] || [ "$prev" != "$want" ]; then
  relabel_ok=1
  if [ "$want" = local ]; then fallback_on || relabel_ok=0; else fallback_off || relabel_ok=0; fi
  # ⛔ DO NOT RECORD A TRANSITION THAT DID NOT HAPPEN (agent-infra#1704). The old code logged a
  # WARNING and CONTINUED, so a failed enumeration still wrote the new mode to $STATE_FILE and sent
  # the transition notification — a state file and an alert claiming the pool had been relabelled.
  # Stop here instead: mode not advanced, nothing notified, fail-closed.
  if [ "$relabel_ok" -ne 1 ]; then
    log "relabel FAILED — mode NOT advanced (mode=$mode want=$want prev=$prev), state file unchanged"
    exit 2
  fi
fi

# Notify only on TRANSITION into a new desired mode (dedupe by state file), and rate-limit the
# :rotating_light: ping itself (agent-infra#4908): a repeated alert inside CI_GATE_NOTIFY_COOLDOWN_S is
# suppressed and NAMED in the log, while the state file and the transition line are still recorded —
# suppressing the notification never suppresses the mode change.
ALERT_STAMP_FILE="$STATE_DIR/ci-runner-gate.transition-alert"
NOTIFY_COOLDOWN_S="${CI_GATE_NOTIFY_COOLDOWN_S:-900}"
case "$NOTIFY_COOLDOWN_S" in ''|*[!0-9]*|0?*) NOTIFY_COOLDOWN_S=900 ;; esac
if [ ${#NOTIFY_COOLDOWN_S} -gt 9 ]; then NOTIFY_COOLDOWN_S=900; fi
if [ "$prev" != "$want" ]; then
  alert_now="$(date -u +%s)"
  alert_last=0
  if [ -f "$ALERT_STAMP_FILE" ]; then alert_last="$(sed -n 1p "$ALERT_STAMP_FILE" 2>/dev/null)"; fi
  # An epoch is ~10 digits, so only an absurdly long (overflowing) value is rejected here — the future
  # check below is what rejects a plausible-looking stamp ahead of the clock.
  case "$alert_last" in ''|*[!0-9]*|0?*) alert_last=0 ;; esac
  case "$alert_last" in ???????????????*) alert_last=0 ;; esac
  # A future stamp (clock skew, corrupt file) is dropped rather than trusted — it would otherwise
  # silence every transition alert until the clock caught up.
  if [ "$alert_last" -gt "$alert_now" ]; then alert_last=0; fi
  alert_elapsed=$((alert_now - alert_last))
  if [ "$alert_last" -gt 0 ] && [ "$NOTIFY_COOLDOWN_S" -gt 0 ] && [ "$alert_elapsed" -lt "$NOTIFY_COOLDOWN_S" ]; then
    log "TRANSITION $prev -> $want (alert SUPPRESSED: ${NOTIFY_COOLDOWN_S}s cooldown, sent ${alert_elapsed}s ago — state recorded, notification not repeated)"
  else
    notify ":rotating_light: CI runner gate: mode *${mode}* -> *${want}*. ${reason}. Repo: ${REPO}."
    printf '%s\n' "$alert_now" > "$ALERT_STAMP_FILE" 2>/dev/null || true
    log "TRANSITION $prev -> $want"
  fi
  printf '%s\n' "$want" > "$STATE_FILE"
else
  log "no change (mode=$mode want=$want)"
fi
exit 0
