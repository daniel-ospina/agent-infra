---
title: "rail-run — running the merge rail without letting a tool call kill it (#2885)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-10-27
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-2885, issue-1167, merge-rail, admin-merge, rail-run, pid-identity, fleet-liveness, tool-timeout
---

# rail-run — running the merge rail without letting a tool call kill it

`scripts/rail-run.sh` starts the merge rail (`scripts/admin-merge.sh`) **detached** and gives a lane a
first-class verdict to poll. It exists because of a bound mismatch between two processes.

## The defect (measured, agent-infra#2885)

| bound | value | owner |
|---|---|---|
| a blocking tool call | **1800 s** | the harness (`pi`) — not settable from this repo |
| the rail's FIRST-CHECKS ceiling (`ADMIN_MERGE_FIRST_CHECKS_CEILING`) | **18064 s** | `scripts/admin-merge.sh` (#1167 is this one) |

A lane that ran `bash scripts/admin-merge.sh <PR>` inside a blocking tool call was SIGTERMed at
1800 s while the rail was legitimately still waiting on CI. Measured 2026-10-26 on PR #2873:

| event | timestamp |
|---|---|
| the lane's rail invocation started | `22:40:54Z` |
| the rail still logging `FIRST-CHECKS wait: still RUNNING and PROGRESSING` | `23:10:47Z` |
| the lane's bash call killed at its 1800 s cap | `23:10:47Z` |
| **#2873 merged** (head unchanged, attestation intact) | `03:56:04Z` |

So a *healthy* rail read as a failure, and **no rail verdict exists for that head at all** — the
lane could not tell "still running" from "refused" from "killed".

## Use

```bash
bash ~/.pi/agent/scripts/rail-run.sh start  <PR> ARGS...                              # returns at once
bash ~/.pi/agent/scripts/rail-run.sh status <PR> (--repo owner/repo) (--run <run-id>)        # poll
```

`start` launches the rail in its own session with its own log and its own recorded exit status,
prints the run id / log path / exact poll command, and exits. Nothing in this script waits on the
rail, so no tool call can be capped by it.

**This is the fleet's ONE background-rail verdict function.** The landing-lane CLI
`scripts/landing/rail-bg.sh` (`start` / `wait` / `poll`) delegates here — it drives
`scripts/atomic-land.sh` through `RAIL_RUN_RAIL`, polls `status`, and renames the resulting exit code;
it derives no state of its own (`scripts/landing/rail-bg.test.sh` fails if it starts to). A second
background-rail instrument with its own liveness rule and its own verdict words is what #2905 exists
to remove, and AGENTS.md's recorded rule forbids it: *one verdict function, never a second*.

State lives under `${RAIL_RUN_DIR:-${O:-$HOME/orchestrator}/state/rail-run}/<repo-key>/pr-<N>/<run-id>/`
(`pid`, `start`, `created`, `railpid`, `railstart`, `rc`, `log`, `repo`, `host`, `rail`, `args`,
`started`, and a `latest` pointer, which is written atomically and validated like `--run` because it is
joined into a
path; a directory with neither a `log` nor a `repo` — e.g. the `.starting` claim — is not a run). Knobs: `RAIL_RUN_DIR`, `RAIL_RUN_RAIL` (the rail, default `admin-merge.sh` beside
this script), `RAIL_RUN_REPO_SLUG` (pin the repo identity instead of resolving `origin`),
`RAIL_RUN_GH_HOST` (pin the **web host** the artifact URL must name — for a checkout whose `origin`
names a mirror, an ssh alias, or a transport port that the web URL never carries. The host is RECORDED
with the run at `start` and a poll only reads that record, so this knob takes effect on the NEXT run,
not on a re-poll of a live one. Precedence at `start`: the host comes from **the same value the slug
came from** — `--repo` when it is given, otherwise `RAIL_RUN_REPO_SLUG`, otherwise `origin`. A value that
names no host (a bare `owner/repo`) falls back to this knob, then `origin`; `github.com` when none of them
names one. ⛔ `--repo` PRE-EMPTS the pin, so a bare `--repo owner/repo` falls back to this knob (then
`origin`) even when `RAIL_RUN_REPO_SLUG` names a host — the pin is read only when it supplied the slug),
`RAIL_RUN_CLAIM_MAX` (60 s) and `RAIL_RUN_RECORD_MAX` (24 h). **Both must be positive integers**: an
unreadable value is refused at load (`exit 2`, naming the knob) rather than silently used, because an
erroring `[ -le ]` lands on "not measurable", which the **record** path does not block on (the claim
path refuses on it) — so an invalid `RAIL_RUN_RECORD_MAX` would fail open and let a second rail start
on the same PR.

**One rail per PR.** `start` takes an atomic `mkdir` claim *before* it probes, so two concurrent
starts for one PR cannot both launch a rail (two merge attempts on one head). The claim is released by
the `EXIT` trap on every exit path — after `latest` is published on the success path, and after a
failed launch or a FAILED publish on the error paths, so neither of those refusals is a dead end. The
ONE deliberate exception is the no-pid launch whose spawn SURVIVED SIGKILL: that claim is **kept and
re-pointed at the live spawn** (see below), because releasing it would let a second rail race a rail
nobody is tracking. A claim whose
launcher is positively gone, or one that is POSITIVELY older than `RAIL_RUN_CLAIM_MAX`, is cleared and
retried once **when the claim's own reads succeed**. While a forked file read is failing, a claim that has
written `created` or `pid` is REFUSED instead of cleared — the same read failure that would otherwise
clear a live claim is what refuses here (it is refused, not deleted, and it clears on the next run once
the reads work again). A claim that has not written its pid yet is **in flight, not dead** — reading that window
as "no owner" is how a guard deletes a live claim. **Clearing an abandoned claim is done by ATOMIC
RENAME of the claim directory that was judged** (`mv` to a per-launcher name), never by `rm -rf` on the
shared path: at most one racer can win a rename, and the node it then deletes is the node it moved.
Deleting the path instead removed whatever was there when the command ran — including a claim another
start had just created — and re-`mkdir`ing it afterwards left two live claims and two rails on one PR
(measured on this script: 18 of 40 iterations). **Before renaming, the claim is re-read with shell
builtins (`read` for the two files, `[` for the comparison)** — so the window between "this is still the
claim I judged" and the start of the rename is not stretched by a child process. The rename itself is
`mv`, i.e. one exec, and that is the residual window; the fingerprint verify below is what closes it. If
the re-read shows the node is no longer the one that was judged, this launcher re-enters its loop instead
of stealing it, so a start that took the claim while
another was still deciding keeps it — and the refusal that follows **judges the node that is there**
(printing its pid, `created` and age) before offering any removal, offering none while it looks young or
while its own pid probe says it is alive, because the likeliest node in that state is the rival's own
fresh claim. The moved node is then **verified against the fields the decision
read** (`created`, `pid`, `start`, mtime); a claim that does not match was created after the
decision, is put back **into a free path** — and because that restore is itself an exec, the outcome is
REPORTED with the path the node actually ended up at: left where the rename put it when the path is
occupied, or, if a fresh claim landed inside the restore's own window, named where it was buried in that
claim. It is never deleted, and that launcher refuses. **A rename that cannot happen at all** (an
unwritable run-state directory, a full or read-only file system, every per-launcher steal name taken)
refuses the same way but says so — with the file system's own message where there is one — and still
prints the removal that is the remedy, so the refusal is never mistakable for "another start is
running" when nobody else is. That residual path costs
**liveness, not safety**: both launchers may refuse (`rc=3`/`rc=3`, no rail) and the restored claim stays
pid-less until `RAIL_RUN_CLAIM_MAX` expires, whereas the `rm -rf` it replaces launched TWO rails. After
taking the claim the launcher **reads its own pid back out of it with `read`** (a forked read cannot tell
an empty answer from a failed one) and refuses if it is not there, so a launcher cannot launch a rail whose
claim it failed to verify. That is an instant, not a guarantee for the life of the run: a launcher that
stalls past `RAIL_RUN_CLAIM_MAX` AFTER that verification can still have its claim cleared by a rival (the
`created` stamp is written once and never refreshed), which is the deliberate "positively old + unverifiable
⇒ clear" trade this file has always made — measured, review round 5: a launcher stalled 5 s with
`RAIL_RUN_CLAIM_MAX=2` and an unreadable `ps` start got two rails, on `origin/main` too. The `EXIT` trap is installed BEFORE that read-back, so this refusal releases the
claim like every other exit path — and `release_claim` reads the pid it compares with `read` too, so a
failing fork cannot turn a RELEASE into a leaked claim (a read that failed is not a verdict, including
the one that decides the claim is no longer worth keeping).

## States (each one derived, never guessed)

| state | exit | meaning |
|---|---|---|
| `running` | 10 | no exit status yet, and the **recorder** is alive — or the **rail** is, when the recorder has been SIGKILLed out from under it |
| `landed` | 0 | the PR is MERGED. `verdict=rail` when the rail exited 0; `verdict=artifact` when the merge is real but the rail wrote **no verdict or a non-zero one** |
| `refused` | 20 | rc=2 (a **usage/configuration** refusal — about the invocation, not the head; a MERGED artifact still wins over it), or rc≠ 0 whose last `admin-merge: ✗ …` line is one of the **recognised head-verdict wordings** — `THE TREE THIS PR PRODUCES IS RED`, `CONFLICTED`, `PR #N is a DRAFT`, `… failure(s) SURVIVED the re-run`. Everything else is `unknown` (25), and the exclusions matter more than the list: the family-wide `THE BASE IS RED` is out (one of its three lines says the rail could not read the base parent); `… HAS NOT MEASURED IT` and `… EVALUATED AGAINST AN OLDER BASE` are out because `admin-merge.sh` calls that family a **re-measurement request, never a verdict on the PR** (its own remedy is "RE-MEASURE against the current base, then re-run the rail"); `never TESTED main` is out because the rail calls it a **misconfiguration** (`BASELINE-INAPPLICABLE`) whose remedies are an invocation/pairing change (`--workflow <spanning-lane>` alone for a lane that runs on both sides, or `--baseline-workflow <main-lane>` for two lanes) or — when nothing measures main — the flat statement that the rail cannot judge it; what it is never is `--any-workflow`, which admits bookkeeping runs as measurements; `--no-rerun` is out because it is the **caller's own flag**; and `no run of the lane actually TESTED head` is out because it is a precondition about CI having been dispatched rather than a judgement of the diff. The rule the list encodes is `scripts/orchestrator-harness/rail-refusal.sh`'s — *the trigger is a RED TREE, not "any refusal"*: a lane told `refused` abandons a PR, and a re-measurement or a config refusal must not do that. Any other `✗` line — the rail has ~117 templates, most of them "could not read", "no classification attempted", or "stopped mid-wait" — is `unknown`: a refusal is a claim about your head and needs positive support |
| `killed` | 21 | the rail died of a signal (rc ≥ 128), named (SIGTERM / SIGKILL / …) |
| `gone-without-verdict` | 22 | **no exit status, recorder gone, rail not alive, PR not MERGED: this run produced no verdict.** Never reported as a landing |
| `exited-zero` | 23 | rc=0 and the PR is not merged (a `--dry-run` / `--print-bounds` inspection run) |
| `unknown` | 25 | an evidence read abstained: `ps` unreadable, no recorded incarnation, an unusable recorded start, a corrupt status file, an **unreadable or unverified** PR state, a non-zero exit with no `admin-merge: ✗` line, or a `✗` line that is not a **recognised head verdict** (an ERROR / a no-verdict run — the rail's own words are always printed) |
| `no-run` | 24 | nothing was ever started for this PR |

Other codes: `2` usage — or an environment error, named in its line (a claim path that cannot be created
at all is one: the `mkdir` that failed and its own message are printed, and nothing is deleted). `3` a start was refused — READ the
line it printed: it names the cause, and prints the exact `rm -rf` only where removing a claim by hand
IS the remedy. The causes are deliberately not listed here: `rail-run.sh` gains a refusal whenever a
review finds a real one (its earlier list in this very sentence was accurate until review round 3 added
two), so a list in documentation goes stale while the tool's own line cannot. `5` the launch did not start — rail-run's line names the step
(no pid recorded, or `latest` could not be published), and when it leaves state behind it names the
exact removal to perform. `78` the identity library (`pid-identity.sh`) or worktree-trust library (`worktree-trust.sh`) is missing.

Every poll prints its evidence on one line — `pid`, `rail_pid`, `rc`, `pr_state`, `merged`,
`started`, `log_bytes`, `log_age_s`, `verdict` — followed by reason lines.

**Liveness is not `%CPU` and not a first-match `ps` grep.** Identity comes from
`scripts/lib/pid-identity.sh`, the fleet's one process-identity rule, whose `unknown` verdict is an
abstention and never a death witness; a live pid whose incarnation does not match is not "running".
Both the **recorder's** and the **rail's** incarnations are checked, which is what keeps the two
load-bearing distinctions honest:

- **"still running" vs "no verdict"**: `running` (10) needs positive evidence that the run is alive
  (recorder or rail); `gone-without-verdict` (22) needs positive evidence that neither is; anything
  else — including an absent or unreadable record — is `unknown` (25).
- **"a verdict" vs "a merge"**: `landed` needs the MERGED artifact; `rc=0` alone is `exited-zero`
  (23) unless the PR says MERGED, and a failed artifact read is `unknown` for every exit status **that
  classifies the head** — so `killed`/`refused` can never be printed over a merge the API failed to
  report. The one exception is `rc=2`, decided *before* that abstention by design: a usage/configuration
  refusal is a fact about the **invocation** (the rail never analysed this head, so there is no head
  verdict to protect), which is what keeps a run usable in a checkout whose PR read is unavailable —
  the `refused` row above states the same exception, and a MERGED artifact still wins over it.
- **"a merged PR" vs "a merged PR of the same number somewhere else"**: the artifact read is *about a
  PR number*, and `gh` resolves a bare number against ambient `GH_REPO` or the poller's cwd — the
  measured #2235 shape, where a cell-wide `GH_REPO` made the rail print `ALREADY MERGED` over an open
  PR. So the read always passes `--repo`, always asks for the PR's `url`, and **the url must name this
  repo, this PR, and the host recorded at `start`** (a path SUFFIX match is not an identity: the rail
  learned the same lesson in #2235) or the read abstains.
  The identity is **normalised** (`[HOST/]OWNER/REPO` and the `--repo=X` spelling both reduce to
  `owner/repo`, lower-cased because GitHub's names are case-insensitive while a `case` glob is not —
  un-lower-cased, a canonical URL never matched and `landed` was unreachable), it is forwarded to the
  rail as `--repo` when it did not come from argv (so the record and the rail's target are one value
  by construction), and it is **required to start**: `start` refuses (exit 2) when neither `--repo` nor
  `origin` names a repository, because a run that can never verify its own artifact could only ever
  report `unknown`. It is recorded in the run, and that record is authoritative: a poll whose
  `--repo` contradicts it abstains, because the state key maps `/` to `-` and is not injective
  (`a/b-c` and `a-b/c` share one).
  **The host comes from the same value as the slug.** When `--repo` — or the checkout-wide
  `RAIL_RUN_REPO_SLUG` pin, which is spelled the same way — is given as `[HOST/]OWNER/REPO`, the host
  it names is recorded; a value that names no host (a bare `owner/repo`, or no identity argument at
  all) falls back to `RAIL_RUN_GH_HOST` and then to `origin`. ⛔ **The pin's host is used only when the
  pin supplied the slug**: a bare `--repo owner/repo` takes the slug from argv, so the host falls back
  to the knob and then `origin` even when `RAIL_RUN_REPO_SLUG` names a host (`start`: `raw_slug` is not
  re-resolved from the pin once `--repo` is present).
  Reading the host from `origin` while the slug came from `--repo` (or from the pin, which is
  the seam for a checkout whose `origin` does *not* name its repo) recorded a `github.com/<slug>` pair
  for a target on another host, so the artifact check demanded a URL that host never serves and
  `landed` was unreachable — fail-closed, but a run nobody could land.
  **A transport port is not part of the host.** When the fallback reads `origin`, the `user@` prefix is
  stripped (validating before stripping degraded `git@host:owner/repo` to `github.com`) and an
  `ssh://`/`git://` port is dropped — those ports belong to the git transport, and the artifact URL
  compared is an https URL that never carries them, so recording `host:22` made `landed` unreachable.
  An `https://host:8443` port is **kept**: a GHE on a custom port really does serve URLs carrying it.

One live rail per PR: `start` takes an **atomic claim** (`mkdir`) *before* it probes the existing
run, so two racing starts cannot both launch a rail (two merge attempts on one PR). The state key is
the **canonical slug** (`start 5` and `start 5 --repo owner/repo` converge on one key), so the two
documented spellings cannot reach the rail twice either. The probe itself is on the previous run's
incarnation, so a stale run directory never blocks a start — only positive evidence of a live one
does.

⛔ **The record path's abstentions are BOUNDED; the claim path's unmeasurable case REFUSES.** Both
read the age from a `created` epoch written at creation (not from an mtime, which can be unreadable),
and an unbounded "may still be alive" is the stale-flag defect (#8175): a PR that can never be
started again without hand-editing state. A claim is stale after `RAIL_RUN_CLAIM_MAX` (60 s: its
launcher's whole life is the 5 s pid wait), and a run record whose liveness abstains stops blocking
after `RAIL_RUN_RECORD_MAX` (24 h: a real rail run is hours). The bound applies only to the
*admission* decision — `status` keeps saying `unknown` for that record, because "is it alive"
genuinely is unknown.

**The two blocking decisions take that age from ONE helper** (`younger_than`), which returns three
outcomes — young, positively stale, or **not measurable at all** — and they answer the third one
differently, deliberately, at their own call sites:

* the **record** path treats "not measurable" as *do not block*. A record outlives the run it
  describes, so a broken clock or `stat` read must not block the PR for ever (#8175). That path is
  the one the previous paragraph's bound covers.
* the **claim** path **REFUSES** on it, and that refusal is deliberately NOT bounded: what a claim
  protects is a LIVE LAUNCHER, and its absence has to be POSITIVE evidence. Deleting a claim the
  guard merely failed to measure is how two rails could run on one PR. **The CI witness** for shard
  (6) on 2026-12-01 shows the SYMPTOM (two run dirs, two `started` lines, and a `mv: cannot stat
  …/.latest.tmp` proving both writers were in the publish window); **the reproduction** is what
  established the mechanism: two launchers released together with `date +%s` and `stat` failing the
  way a starved runner's forks do defeated the claim in 6 of 6 iterations, with two run dirs and two
  rails, and the fixed tree is 0 of 6. A claim
  whose age cannot be read therefore blocks until someone acts — and it prints the exact `rm -rf`
  remedy, so the action it asks for is in band. That printed remedy is what #8175's stale flag
  lacked, and it is why this is a refusal rather than a second bound.

A *future* `created` stamp (clock skew, an NTP step-back) is **not measurable** either, so it refuses
on the claim path for the same reason rather than reading as stale.

When a launch is reported failed but its spawn is still alive, the claim is deliberately **kept and
re-pointed at that live spawn**, so the next start is refused by a probe that can see it instead of by
a launcher pid that has already exited.

## What is NOT fixed here (the honest half)

**The 1800 s tool cap is the harness's, not this repo's.** Changing it belongs in `pi` (a
per-dispatch tool timeout), and this script does not depend on that happening: the poll is the
interface, so a lane works identically with or without a longer cap. Until the cap moves, **do not
run the rail in a blocking tool call** — use `start` + `status`.

Three stated residuals:

- **`session=shared`.** Isolation is used when `setsid` (or `python3`) is available; when neither is,
  the rail shares the caller's process group and a process-*group* kill aimed at the caller reaches
  it. `start` measures this after the spawn and prints `session=own|shared|unknown` — it never claims
  isolation it did not get. The tool-cap collision is still removed in the `shared` case, because the
  caller's call has already returned.
- **A SIGKILL of the recorder** writes no exit status by construction. The rail can outlive it and
  still merge; the poll then reports `running` (the rail is what is alive), and once the rail is gone
  it reports `gone-without-verdict`. If the PR turns out MERGED, the state is `landed
  verdict=artifact`, which says the merge is real and that *this run* certified nothing.
- **A microsecond window**: the rail's pid is recorded immediately after the spawn, so a SIGKILL in
  that window leaves a run whose rail is unrecorded. It reads `gone-without-verdict`, and each
  subsequent poll re-reads the artifact — a merge that then happens is reported as
  `landed verdict=artifact`, never as a rail verdict.

## Tests

```bash
bash scripts/rail-run.test.sh      # no network, no real gh, no real rail
bash scripts/landing/rail-bg.test.sh   # the CLI over it: delegation + no second verdict rule (#2905)
```

**333 passed, 0 failed** on bash **4.2+** (`bash scripts/rail-run.test.sh`, no network; the only
number asserted anywhere is the pass/fail line). On bash 3.2 (macOS) the suite reports 327, because the
`CONCURRENT/STARVED` and `CLOCK` arms **skip themselves** there — the fork-free clock they grade
(`printf '%(…)T`) does not exist in that shell (the fallback there *is* `date`, so the defect `CLOCK`
grades is not one a bash-3.2 run can reproduce) — and a skip records neither a pass nor a failure. Note
what that means for the `CONCURRENT/STARVED` arm alone: it grades the **fail-closed** half (a loser that
cannot measure the claim refuses), NOT the fork-free write; `CLOCK` is the arm that reads the written
`created` back and reddens if the write goes through a fork again. The suite is mostly
negative — `running` must never read as landed or refused, `rc=0` is not a landing when the artifact
disagrees, `gone-without-verdict` is never a landing *or* claimed over an unread artifact, an
unreadable liveness or PR read abstains, a live pid with the wrong incarnation is not "running", a
claim in its `mkdir`→`pid` window is in flight rather than dead, `--repo`/`--run` cannot escape the
run root, an artifact read whose url names another repo is not a landing, a poll that contradicts
the run's recorded repo abstains instead of answering with it, a mixed-case slug is one key and one
identity, the identity reaches the rail exactly once even with a `--`, a flag in a flag's value slot is
refused by both verbs instead of silently dropping the pin (and the identity pin's host is recorded, so
a GHE pin can actually land), a `✗` line that could not
read something is not a refusal, an abstaining run record cannot block a PR forever, two racing
starts reach the rail exactly once (the recorder's own liveness blocks too, so the window before
the rail's pid exists is covered), two racing starts on an **abandoned** claim still reach it exactly
once (the clear path renames the claim it judged instead of deleting whatever is at that path, and
re-reads it with builtins before the rename) — never more than once in any of the 8 iterations, and
exactly one winner in every measured iteration — and the
claim's `created` epoch survives a failing `date +%s` (the fork-free clock is graded, not just used).
Every arm names the guard it discriminates, and each arm was mutation-checked while it was written — with
ONE stated exception: the abandoned-claim race (`STEAL`) is a **composite invariant** over the FOUR
mechanisms the clear path now has, and it does not discriminate them individually. Measured, each one
removed alone from a copy: the post-rename fingerprint verify, the self-pid read-back and
`rename`-instead-of-`rm` each left the suite green. The builtin re-read IS graded deterministically — by
the `MISMATCH` arm, not by `STEAL`: removed, its shape silently steals and `start` exits 0 instead of 3
(3 rows red) — and it additionally reddens `STEAL` on its **fail-closed liveness
row** (`rails=0`, both refused), never on the second-rail row; how often depends on how starved the box is
(measured: 1 of 20 suite runs idle, 13 of 16 at 2× CPU oversubscription), which is exactly why that row is
reported SEPARATELY from the second-rail row and why `MISMATCH` exists. What `STEAL` reds reliably is the FULL
pre-fix claim loop — no builtin re-read, no fingerprint verify, `rm -rf` on the shared path AND no pid
read-back: 4 of 8 racing pairs ran two rails, `rc=0`/`rc=0` (17–18 of 40 in a larger sample; a race window
is a sample, not a constant). That is why the
four are kept as separate mechanisms: they close different windows, and this arm can only see the
combination that loses the invariant.
`CLOCK` does individually discriminate its guard: reverting only the `created` write to `$(date +%s)` reds
it (`created=''`).
**One further gap, stated rather than hidden:** the claim's own pid read-back, and the `EXIT`-trap ordering
that releases the claim when that read-back refuses, are graded by NO arm — they are asserted by reading two
adjacent lines (`trap release_claim EXIT` must stay ABOVE the read-back) and by mutation on a copy, not by a
row. The `TR-RELEASE` arm pins the other half: `release_claim`'s own pid read is a builtin, so a failing
fork cannot turn a RELEASE into a leaked claim (reverting it to `file_or_empty` reds that arm). Not graded
either, and pinned only by measurement on a copy: the reads keep their value when `read` returns 1 (a last
line with no trailing newline still assigns), which is why they end in `|| true` rather than a fallback
that clears the variable.
