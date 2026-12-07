---
title: "PR state router — one command, one table, one action per PR (#2866)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-10-26
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-2866, issue-2540, issue-2725, issue-2706, pr-state, tools-fleet, tortoise
---

# PR state router (#2866)

`tools/fleet/pr_state.py` answers **one question, once, for every open PR**:

> *what does this PR need next, and should anything be running for it right now?*

Before it existed, every actor answered a slice of that question for itself — `admin-merge.sh` merges
one PR safely, `pr-doctor.py` pushes a fix, `refresh-candidates.sh` picks issues, `record-review.sh`
binds an attestation to a sha, `pr-sickness.sh` selects red PRs, `collision_preflight.py` says who
holds an issue — and *none* of them could say "do not spend CI on a head that cannot merge", so the
fleet substituted volume: run everything, cancel later. Measured on `daniel-ospina/tortoise`,
2026-10-26: 100 queued runs, **19 of them on PRs that could not merge**, while 7 fully merge-ready PRs
sat behind them and 5 runners were online of 16 advertised.

```
python3 tools/fleet/pr_state.py --repo owner/name            # the table
python3 tools/fleet/pr_state.py --repo owner/name --json     # the same rows, machine-readable
python3 tools/fleet/pr_state.py --repo owner/name --only 1234 --action   # the actor seam (one TSV row)
python3 tools/fleet/pr_state.py --repo owner/name --suppress # cancel queued CI on heads about to change
python3 tools/fleet/pr_state.py --repo owner/name --suppress --terminal-only   # MERGED/CLOSED arm only
python3 tools/fleet/pr_state.py --repo owner/name --cancelled            # what was cancelled + re-trigger
```

⛔ `--json` means **stdout is ONE JSON body for a table or `--suppress` pass** — those passes send their
per-run progress to stderr, so the JSON stays parseable. (The two OUTPUT modes are their own formats and
are not JSON: `--action --only <pr>` prints one TSV row, `--cancelled` prints the ledger table.) The
body's `terminal_arm` block carries `ran`, `not_applicable` and `disabled` alongside
`proven_dead`/`refused`: an empty `proven_dead` alone cannot distinguish "the arm examined the population
and proved nothing dead" from "the arm was skipped" or "it was DISABLED", and a machine consumer must
not read silence as a clean pass. `queue.known` / `queue.queued_runs` carry the inventory read itself
(`false`/`null` when it FAILED — including when there are no open PRs at all and the row set is empty),
so a consumer never answers "0 queued" from a read that never happened.

## The actions

| action | when | what it means |
|---|---|---|
| `CLOSE-STALE` | `changed_files == 0` | the diff is gone; nothing to run, nothing to merge |
| `WAIT:draft` | draft | a draft cannot merge, so nothing it runs can make it mergeable |
| `REPAIR-CONFLICT` | `mergeable == CONFLICTING` | no CI result can matter until the branch has main |
| `FIX-RED` | a real red caused by this tree | run the **failing job**, not the suite |
| `RERUN-FLAKE` | the same group **passed** (`success`/`neutral`/`skipped`) on an **earlier attempt at this same head** | `gh run rerun <id> --failed` once |
| `WAIT:inherited-red` | the same `(app, workflow, job)` is red at main's head | a fixer cannot fix main |
| `REVIEW` | nothing attested at this head (review-requiring repo) | dispatch a reviewer, cancel its queued CI |
| `WAIT:attested-elsewhere` | attested on the PR body, not in this box's store | the rail's gate reads the store |
| `WAIT:owes-review` | record at another head **and the diff changed** | re-review; both shas printed |
| `WAIT:diff-unreadable` | record at another head, live diff unreadable | **retry** the comparison, do not re-review |
| `WAIT:in-flight` | no red, ≥1 group running | it becomes an answer on its own; touching it is the waste |
| `WAIT:no-check-surface` | the surface is empty or unreadable | a missing check is not a green check |
| `WAIT:mergeable-unknown` | GitHub has not computed mergeability | re-read; never guessed into MERGEABLE |
| `WAIT:authority-unreadable` | branch protection unreadable | `repo-authority.sh`'s abstention, honoured |
| `LAND` | attested at this head (or carried) + mergeable + no real red | **the rail may run** — never "merge unseen" |

Precedence is *what must happen first in time*: reviewing a tree that is about to be rebased, or
running CI on a conflicting head, is not the next action.

## Two rules that decide whether CI is spent

**The verdict is by polarity, on the newest attempt per group.** Groups are
`(app.slug, workflow, job)` — the workflow is resolved from `details_url` through the head's run
listing, because a check-run payload does not carry it, and two workflows sharing a job name must
never mask one another. Newest attempt wins by check-run **id** (GitHub keeps every attempt).

* green — `success` / `neutral` / `skipped`
* **non-red — `cancelled` / `stale`** ⛔ most "red PRs" measured on 2026-10-26 were cancelled runs
* in flight — `queued` / `in_progress` / `waiting` / `requested` / `pending`
* **RED — everything else, including a conclusion GitHub has not documented and a null one**

⛔ **`cancelled`/`stale` are non-red for the VERDICT, and are NOT a pass for `RERUN-FLAKE`.** The two
uses are different questions: "may this attempt redden the PR?" (no) and "has this tree ever been
shown to pass this job?" (a cancelled attempt shows nothing). Only a green attempt is evidence for a
re-run, because the claim printed is "passed on an earlier attempt" — and both consumers act on it
(the fixer declines the head, the lander exits 11 WAITING), so a guess dressed as evidence withholds
a real red from repair.

**An unreadable read is never a zero.** A check surface that could not be read is
`WAIT:no-check-surface` with *that* reason (an empty-but-read surface keeps its own reason — the two
are reported differently), and a queued-run inventory that could not be read renders the `Q` column
as `?` with a header note, never `0`. ⛔ The `Q` column counts the queued runs **on the open PRs in the
table**; it is NOT `--suppress`'s `before=` figure, which is the WHOLE repo inventory (open PRs, `main`,
and the terminal branches of the merged/closed arm) and therefore reads higher than the `Q` total by
exactly the populations the table cannot hold. Only
`--action` + `--only <pr>` produces a row: a bare `--action` would answer with whichever PR sorts
first in the whole table. An **empty or truncated API body is a failed read**, not an empty surface:
`gh` exits 0 with no body when a token or a proxy eats the answer, and that used to arrive as `[]` —
indistinguishable from "this PR has no checks", which is the one reading the NOREAD arm exists to
prevent.

⛔ **A suppression pass that could enumerate nothing is not a pass that found nothing.** If the
queued-run inventory could not be read, no run id exists to cancel, so `--suppress` cancels nothing and
**exits 2** with that reason — never `cancelled=0` and exit 0, which is a success signal for a pass
that never ran.

**Suppression — two arms.** ARM 1: a row in `REVIEW`, `REPAIR-CONFLICT` or `FIX-RED` has a head that is
*about to change*, so `--suppress` cancels its **queued** runs before they are spent. A run is re-read
immediately before the cancel and is **never** cancelled if it is no longer `queued` (the
measurement-artifact rule: re-measure at the moment of action). Every cancelled id is appended to
`${O:-$HOME/orchestrator}/state/pr-state-suppressed.jsonl`, and `--cancelled` prints each one with the
`gh run rerun <id>` that re-triggers it. Re-trigger is otherwise automatic: a push starts the new
head's runs.

ARM 2 — the **MERGED/CLOSED** arm (`--terminal-only` restricts a pass to it). ARM 1's population is
the *open* PR listing, so it cannot see the largest dead population in the queue: a queued run whose
branch has **no open PR at all**. Measured on `daniel-ospina/tortoise` 2026-12-04 — 142 queued runs,
**75 on MERGED PRs**, 15 on superseded heads, 37 current, 12 on main, 3 unmatched: ≈63% could gate
nothing. `scripts/ci-queue-hygiene.sh` (the supersession reader) KEEPs the no-open-PR population on
purpose — absence of an open PR is not evidence of death — so **this module owns that arm**, and no
third queue reader is added.

The premise is different and stronger, not loosened: a run is dead when `(head repository full name,
branch)` resolves to a PR that is **affirmatively MERGED or CLOSED**. `refs/pull/<N>/head|merge` IS
PR N's own ref, so that class is read by number instead of by filter.

⛔ **A terminal PR proves a BRANCH NAME dead — which is not the same as proving a RUN dead.** Branch
names are reusable (`staging`, `release/2.0`, a `fix/x` pushed again after its merge), so the run is
bound to the proving PR by **data**: it is covered only when its head **IS** the PR's head (a
merge-flush or re-run of a known-dead head) or when it **PREDATES** the PR's close. A run that
postdates the close on a head that is not the PR's head is **fresh work with no PR yet** → KEPT (and
an unreadable `created_at` keeps it too, because the class cannot be excluded). Without that binding,
the arm would cancel live work and the ledger would then mark it `NEVER` re-triggered while nothing
re-creates it — the push already happened.

Every ARM 1 refusal is kept verbatim, and ARM 2 adds only refusals that cancel **nothing**: the
default branch (`main` validates what shipped), `in_progress`, a branch carrying an OPEN PR (matched
on its current head, on the keyed branch, **or on the bare branch name** — the last keeps the
abstention when `gh` returns no `headRepository`), a fork head repository, an **UNKEYABLE** key (no
branch, or a head repository that is not exactly `owner/name` — never aliased onto a key), **no PR in
any state** (absence is not evidence), a key **collision** (the REST `head=owner:ref` filter is
owner-scoped, so a same-owner fork's PR comes back and is dropped), a closed-PR read that **fails or
returns a full page**, a `workflow_dispatch` run (a human started it), a PR closed inside the **grace
window** (`PR_STATE_TERMINAL_GRACE_S`, 300 s), a run that postdates the close on another head, an
open-PR population that is not known **complete** (a listing that returned `--limit` rows, or an
unreadable default branch), and a **queued-run inventory the pass could not read completely** (a
`total_count` above the `PR_STATE_QUEUE_PAGES` budget of 1000 runs, or a missing/boolean
`total_count`: every one of those is a failed read, never a partial queue presented as the whole one).
⚠️ A queue that came back SHORTER than its own `total_count` for any other reason is **PARTIAL**, and it
is reported as such — the count renders `N+` (and `queue.partial`/`queue.total` in JSON) — because that
shape is ambiguous: a proxy clamping `per_page` (30 of 90 rows) and GitHub's own live churn (12 rows for
`total_count: 13` — measured, one run completing as the answer was built) are indistinguishable from one
page. Refusing both disabled the arms on a healthy queue; accepting both silently understated a 90-run
queue as 30. The runs that WERE read stay usable either way: a missing run is the safe direction, since
it stays queued for the next pass and nothing is cancelled on the strength of a run never read — then the arm is DISABLED, names why on stderr, and the pass **exits 2**,
because a pass that could not read the population is never "nothing to do". With `--only` the arm is
**not applicable** rather than failed: it is skipped, no error, it prints `NOT APPLICABLE` (never the
arm's own arithmetic — "0 proven dead of N read" would claim an examination that did not happen), and
`--terminal-only --only` is refused outright.

⛔ **A terminal run is never re-triggered** — ledger rows carry `arm=terminal` with the proving PR
number and state, and `--cancelled` prints `NEVER (PR #N MERGED|CLOSED)` in the re-trigger column
instead of a `gh run rerun` that would re-spend a runner on a conclusion nobody reads (#14658).

⛔ **A cancel GitHub refuses is a skip, not a failure.** Measured on tortoise 2026-12-07: runs created
2026-11-05 still read `status=queued` 32 days after their PR merged, and GitHub answers
`409 Cannot cancel a workflow run that is not in progress` (`gh run cancel`: *"Cannot cancel a
workflow run that is completed"*). The pass reports them as `NOT cancelled` with the API's own words
and completes; a 403/5xx/unreadable answer still fails it loudly, and every attempt lands in
`cancelled` or `not_cancelled` so the printed arithmetic closes.

## Fidelity: `attested_sha == head_sha`, with the carry the gate already has

`LAND` requires the attestation to bind this head — **in the shape the review gate itself decides
it**. A record whose head moved is still valid when the reviewed *diff* is byte-identical (the
`carried` arm of `extensions/review-enforcer/index.ts`; `record-review.sh --check-carry`). So:

| fidelity | meaning | land? |
|---|---|---|
| `at-head` | `attested_sha == head_sha` | yes |
| `carried` | head moved, `record.diff_sha256` == the live diff | yes (as the gate does) |
| `owes-review` | head moved, the diff differs, or no digest at all | **no** — the two shas are printed |
| `diff-unreadable` | the comparison could not be made | **no** — retry, never re-review |

The live diff comes from `record-review.sh --print-diff-hash`, the read-only seam that file documents
for exactly this comparison — there is ONE definition of "the diff is unchanged".

⛔ The issue's literal wording ("a mismatch is a refusal") would have refused every legitimate carry.
That is a recorded decision, so this module implements the decision — see the PR's contradiction test.

## The two actors

`scripts/orchestrator-harness/pr-state.sh` is the ONE seam (`prstate_row <repo> <pr>` →
`ACTION<TAB>run<TAB>reason`, or `unavailable<TAB>-<TAB>why`), sourced by:

* **the fixer** — `pr-sickness.sh` (`ps_decide`): a `WAIT:inherited-red` or `RERUN-FLAKE` head is
  **not** handed to a fixer; the re-run command is printed instead.
* **the lander** — `lane-merge.sh` (the RED branch): `RERUN-FLAKE` exits **11 WAITING** instead of
  spending a FIX round on a flake, so no new head is pushed and no attestation is stranded.

⛔ An unresolved router prints `unavailable` **and the actor behaves exactly as before**. A router that
did not run is never a reason to stop repairing reds, and never reads as "nothing to say".

## What it deliberately does not do

* It never merges, never writes a review record, and never cancels a **running** job.
* `admin-merge.sh` is unchanged: the rail remains the only merge path, and `LAND` only *permits* it.
* No automatic dispatch, no lane ceiling, no second landing path.
