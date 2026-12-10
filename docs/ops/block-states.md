# Block states — a block that is not a claim about the change must not behave like one

**Issue:** agent-infra#4275 · **Status:** §1 (the classification) is the deliverable; the fixes it
implicates are listed in §5 and are NOT all landed here.

## 0. The rule this document makes checkable

A PR is `BLOCKED`, and every surface an operator reads says the same two things — a state
(`BLOCKED`) and a failure count (`0 failing`). Those two things are not enough to say **what the
block is asserting**. Four different assertions collapse into them:

```
FAILED                      a claim about the CODE       blocking is correct, keep it
NOT-CLEAN                   a claim about the CODE       blocking is correct, keep it
UNMEASURED                  a claim about the MACHINE    must not read or behave like a failure
STALE RECORD                a claim about the RECORD     re-bind if the diff is provably unchanged
```

The first two are the gate working. The last two are **not statements about the change at all**, and
today they are indistinguishable from the first in every surface an operator reads: `gh pr checks`
prints **no failure** when a required context never reported, so a PR missing its largest suite reads
exactly like a PR whose suite passed.

⇒ *A block that is not a claim about the change must SAY so, from the artifact, without a human
reading prose — and the harness must resolve the ones it can resolve itself instead of waiting for a
human to admin-merge them.*

## 1. The classification table

`asserts` is what the block is a claim ABOUT. `named today` is whether any artifact an operator or a
script reads distinguishes this state from the others.

| # | State | What the block asserts | About the CODE? | Blocking is… | Named today? | Resolvable by the harness? |
|---|---|---|---|---|---|---|
| 1 | **FAILED** | a check ran and failed at this head | yes | correct | yes — the check name + `fail` in `gh pr checks` | no, and it must not be |
| 2 | **NOT-CLEAN** | a reviewer read this diff and left open findings | yes | correct | partly — `ai-review-gate` accepts only `clean\|clean-micro\|clean-low`, so a `not-clean` marker turns the required context RED; the PR surface then says "a check failed" without saying the failure **is** the review verdict | no, and it must not be |
| 3 | **UNMEASURED — never reported** | a REQUIRED context has no run at this head, because none was scheduled (a workflow filtered out of the run, or its only run was never created) | **no — the machine** | **wrong to read as failure; wrong to read as green** | **no.** `gh pr checks` lists nothing and prints no failure; branch protection prints only `BLOCKED` | partly — re-trigger the workflow; the rail refuses by name after its bound |
| 4 | **UNMEASURED — still in flight** | a REQUIRED context's dependency set has not finished (the aggregate gate cannot post yet) | **no — the machine** | not yet a verdict | **no.** Same two-state surface | yes — wait, bounded; the rail's `check-unresolved` bound names it |
| 5 | **UNMEASURED — wedged** | a run was cancelled/superseded and the required context will never post a conclusion | **no — the machine** | a throughput wedge, not a failure | **no** on the GitHub surface; YES in the rail (`check-unresolved:<name>:<status>/<conclusion>`, `ADMIN_MERGE_CHECK_UNRESOLVED_BOUND`, default 3600 s) | yes — re-trigger or rerun the run at the head |
| 6 | **STALE RECORD — diff provably unchanged** | the attestation is bound to an older head; the diff that would merge is byte-identical (a base move / rebase) | **no — the record** | wrong to read as "needs review" | partly — `record-review.sh --check-carry` answers `carry` (exit 0) or `carry-patch` (exit 6) | **yes, already** — `carry-patch` explicitly means *re-record at the current head and do NOT run a review cycle* |
| 7 | **STALE RECORD — diff changed** | the attestation is bound to an older head, and the diff genuinely moved | **yes** (the new hunks are unreviewed) | correct | yes — `--check-carry` answers `fresh` and prints BOTH digests | no — a fresh review is genuinely owed |
| 8 | **RECORD ABSENT** | no attestation exists for this PR | depends on whether one ever existed | correct until one exists | yes — `--check-carry` answers `norecord` (exit 4) / `nodigest` (exit 5) | no |
| 9 | **SURFACE UNREADABLE** | the judged sha's checks could not be read (refused/ratelimited read) | **no — the machine** | must never be read as green | yes — `--check-carry` answers `surface-unknown` (exit 8) / `unreadable` (exit 3) | yes — retry, do NOT re-review |
| 10 | **RED, BASE-OWNED** | the head is red, but every red group reproduces on the PR's base | **no — the base** | not this PR's claim | yes — `red-base-owned` (exit 0), groups named on stderr | yes — nothing to do on this PR |
| 11 | **CONFLICT (DIRTY)** | the branch does not merge into its base | **yes** — the composed tree is undefined | correct | yes — `mergeStateStatus=DIRTY` | no — a human or lane must resolve it |

**The rows that are not claims about the code at all: 3, 4, 5, 6, 9, 10.** Rows 3–5 are one state
(`UNMEASURED`) with three causes; rows 6 and 7 are one *cause* (`STALE RECORD`) with two outcomes,
only one of which is a code claim.

> ⛔ **Row 3 is not "skip-gated".** A required job that is `if:`-gated OUT of a run reports **Success**,
> not absence — it is the fail-open twin of row 3, not row 3 itself, and it is why `ci.yml` gives its
> five required jobs no `if:` at all (§2). A skip-gated required context silently passes a required
> check; it does not block. Only a context that produces **no conclusion at all** is UNMEASURED.

### 1.1 Measured population — `daniel-ospina/tortoise`, 2026-11-30

Sweep of every open PR (`REQ` = the seven required contexts; `req_absent` = required contexts with no
run/result on the surface at that head):

```
PR      mergeState  fails  pending  required-context absent        ⇒ §1 state
14913   BLOCKED     3      1        python-ci-gate                 FAILED (rows 1+4)
14912   BLOCKED     2      24       python-ci-gate                 FAILED (rows 1+4)
14909   BLOCKED     1      0        python-ci-gate                 FAILED (row 1); aggregate absent
                                                                 with nothing pending — row 3 or 5,
                                                                 not distinguished by this sweep
14902   BLOCKED     0      1        python-ci-gate                 UNMEASURED (row 4)
14891   BLOCKED     2      0        —                              FAILED (row 1)
14889   BLOCKED     2      2        python-ci-gate                 FAILED (rows 1+4)
14832   BLOCKED     0      4        python-ci-gate                 UNMEASURED (row 4)
14707   BLOCKED     9      0        —                              FAILED (row 1)
14370   DIRTY       0      0        ALL SEVEN                      CONFLICT (row 11), 0 checks at all
```

**2 of 9 open PRs are the exact shape the issue names**: `mergeStateStatus=BLOCKED`, **zero failing
checks**, and a required context with no result — `#14902` and `#14832`. They are indistinguishable
from a green PR on every surface except `mergeStateStatus`, which says `BLOCKED` and nothing else.

The dominant cause is **row 4, not row 3**: `python-ci-gate` is an *aggregate* — it declares
`if: always()` over thirteen `needs:` (`.github/workflows/python-ci.yml`) — so it cannot post a
conclusion until its last shard concludes. While one shard is `pending`, the required context simply
does not exist on the surface. Row 3 (never scheduled) and row 5 (wedged: a cancelled run leaves the
aggregate permanently `queued`, tortoise#10911) are the pathological variants of the same absence.

`#14855`, measured earlier the same night, is the trap in the other direction: it read
*"gate SUCCESS · 0 failing checks · armed"* for hours, then `python-ci-gate` finally reported and the
PR had **four real failures**. **A missing check is neither green nor red. It is unmeasured, and a
two-state surface has no way to say so.**

`#14370` is the fourth surface: `DIRTY` with **no check surface at all** — nothing ever ran, so
`fails=0 pending=0` and all seven required contexts are absent. A reader that treats `0 failing` as
health reads the worst PR in the queue as the cleanest.

## 2. The required contexts, and which of them can be path-filtered out

**A required context that can be filtered out of a run is a permanent blocking hazard**: on any PR
whose diff does not match the filter, the job never starts, the context never reports, and the PR sits
`BLOCKED` with zero failures — row 3 — for as long as it stays open.

Read from the live branch protection (`GET /repos/<owner>/<repo>/branches/main/protection`) and each
producing workflow at `origin/main`:

### `daniel-ospina/tortoise` — 7 required contexts

| required context | producing workflow | workflow trigger | job `if:` / `needs:` | path-filterable out? |
|---|---|---|---|---|
| `pricing-artifact` | `ci.yml` | `pull_request:` (no `paths:`) | **none / none** | **no** — deliberate, see below |
| `docs` | `ci.yml` | `pull_request:` | **none / none** | **no** — deliberate |
| `test-isolation` | `ci.yml` | `pull_request:` | **none / none** | **no** — deliberate |
| `license-surface` | `ci.yml` | `pull_request:` | **none / none** | **no** — deliberate |
| `legal-e2e` | `ci.yml` | `pull_request:` | **none / none** | **no** — deliberate |
| `python-ci-gate` | `python-ci.yml` | `push: [main]` + `pull_request:` (no `paths:`) | `if: always()` / 13 `needs:` | **no** — but it is *absent* until its last dependency concludes |
| `ai-review-gate` | `ai-review-gate.yml` | `pull_request_target:` `[opened, synchronize, reopened, edited]` | none / none | **no** |

### `daniel-ospina/agent-infra` — 1 required context

| required context | producing workflow | workflow trigger | job `if:` / `needs:` | path-filterable out? |
|---|---|---|---|---|
| `pipeline-compliance` | `pipeline-compliance.yml` | `pull_request:` `[opened, synchronize, reopened, edited]` + `workflow_call` + `issue_comment` | `if: github.event_name != 'issue_comment'` / none | **no** for a PR (the `pull_request` `edited` type already re-runs the gate on a PR body edit, so the `issue_comment` skip costs nothing; `revalidate-on-issue-comment` covers issue — non-PR — comments only, `github.event.issue.pull_request == null`) |

### ⇒ Path-filterable required contexts: **0 of 8**.

The hazard is **not** currently realised at the workflow level — and `ci.yml` says so explicitly, in
a comment that is load-bearing:

> "The 5 branch-protection REQUIRED checks (pricing-artifact, docs, test-isolation, license-surface,
> legal-e2e) deliberately keep NO needs/if — a SKIPPED required job reports as Success and would
> silently pass a required check (the trap #2055 named)."

That is the correct shape and it must stay: the required set is the part of the workflow that may
never be gated, because **a skipped required job reports Success**, which is the fail-open twin of
row 3's fail-closed block. Two named residuals remain, and they are *event-type* gaps rather than
path gaps:

* **No `ready_for_review` activity type** in any of the four PR-triggered workflows above. A PR whose
  only event were draft→ready would get no run. Measured as **harmless today**: `opened` fires for a
  draft PR, and `ready_for_review` does not move the head, so the contexts emitted at the draft head
  still bind the head that merges. Named, not silent — if a future change makes a required job
  `if: github.event.pull_request.draft == false`, this becomes row 3 immediately.
* **`python-ci-gate`'s absence window is structural** (§1.1). It is a required check that, by
  construction, does not exist until thirteen other jobs finish. Any surface that reads required
  contexts as a *set* must treat "present and non-red" and "absent" as different answers.

## 3. Mechanism (a) — a required context that never reports

**Measured** (`#14832`: required context absent, **zero** failing checks, and its review record present
and clean at the head — so the only thing standing between it and `main` is a context that never
reported):

```
$ gh pr checks 14832 --repo daniel-ospina/tortoise | grep -c 'python-ci-gate'
0                                        # the required context does not appear AT ALL
$ gh pr checks 14832 ... | awk -F'\t' '$2=="fail"' | wc -l
0                                        # and no failure is printed
$ gh pr view 14832 --json mergeStateStatus --jq .mergeStateStatus
BLOCKED
```

So the two facts an operator can read are *"0 failures"* and *"BLOCKED"*, and neither names the
machine. The reconciliation is arithmetic the operator has to do by hand: **required set − reported
set = the unmeasured set**, and if that set is non-empty with no failures, the block is row 3/4/5.

**Is re-trigger, retry, or a distinct state the right answer?** All three, for different causes:

| cause | right answer |
|---|---|
| row 4 — dependencies still running | **wait**, bounded. Nothing is broken. |
| row 5 — run cancelled/superseded, aggregate wedged (tortoise#10911) | **re-trigger** the workflow at the head (`gh run rerun`), then re-read |
| row 3 — never scheduled (a workflow filtered out of the run) | **a bug in the required set or its triggers** — fix what stopped the run. ⛔ NOT the remedy for a skip-gated job: that reports Success, which is the fail-open twin (§1, note after the table) |
| operator surface | **a third state.** `0 failing` must become `UNMEASURED (python-ci-gate: no run)` |

The rail already refuses this shape **by name** rather than waiting forever:
`check-unresolved:<name>:<status>/<conclusion>` at `ADMIN_MERGE_CHECK_UNRESOLVED_BOUND` (default
3600 s, `scripts/admin-merge.sh`). That is the correct behaviour and it is why the rail is not the
defect — **the defect is that the operator-facing surfaces have no vocabulary for what the rail
already knows.**

## 4. Mechanism (b) — a valid attestation at an older head

**Verified, and the premise does not hold on re-measure.** The two carries were attempted and both were
refused — and the third case (`#14890`, the one the owner admin-merged by hand) measures the same way:

```
$ record-review.sh --check-carry 14780 daniel-ospina/tortoise
⛔ reviewed NOT CLEAN at f538b1897877… — 6 open finding(s)
fresh    0dc0e2c6fbdd…  a49e367848e2…      ⇒ the DIFF CHANGED. A claim about the CODE (row 7).

$ record-review.sh --check-carry 14889 daniel-ospina/tortoise
red-surface  173aca9aff7e…  173aca9aff7e…  ⇒ same digest; the head is RED and not base-owned
                                            (test (d), test (h)). Fix or re-run — NOT a re-review.

$ record-review.sh --check-carry 14890 daniel-ospina/tortoise
fresh    d7d0418db40e…  cea6f66a8938…      ⇒ the DIFF CHANGED. A claim about the CODE (row 7).
```

Every refusal names its reason **and both digests** — the reason is already machine-actionable. What
the measurement says is that these three blocks were claims about the **code**, not about the
**record**: `#14780`'s record was *not-clean with six open findings*, `#14889`'s tree was red, and
`#14890`'s diff had moved. A carry was not available for any of them, and re-binding would have been
a false PASS.

**The genuinely stale-record case is already resolved by the harness.** `record-review.sh` decides
content identity with the same `diff_hash_for_pr` the merge gate uses, and answers:

```
head         0   the record is bound to the CURRENT head
carry        0   the reviewed DIFF is unchanged → carry it, do NOT re-review
carry-patch  6   the RENDERED diff moved, the reviewed PATCH is byte-identical (rebase/base-move)
                 → RE-RECORD at the current head and do NOT run a review cycle (#1377)
carry-code   6   only the COMMENT/DOCSTRING surface moved (.py/.sh); the executable code is
                 identical → RE-RECORD at the current head, do NOT re-review (#4384)
fresh        1   the DIFF changed → a fresh review is genuinely owed
red-surface  7   the judged sha is red and not base-owned → fix/re-run, NOT a re-review
red-base-owned 0 the reds all reproduce on the base → nothing owed
surface-unknown 8 / unreadable 3 → RETRY, do NOT re-review
norecord 4 / nodigest 5 → mint, do not review
```

So row 6 has **no human in its normal path already**. The cost the owner is paying is real, but its
cause is **row 7**: our own conflict resolutions author content, and authored content is unreviewed
content. That is a correct block, and the honest fix is to stop *generating* diff-changing
resolutions — not to teach the recorder to carry them.

## 5. Resolution matrix — what the harness can resolve itself

| §1 state | who must act today | can the harness act instead? | landed where |
|---|---|---|---|
| 1 FAILED | a lane | no (correct) | — |
| 2 NOT-CLEAN | a lane (fix + re-review) | no (correct) | — |
| 3 UNMEASURED·never | **a human, by noticing** | **yes** — name it, then re-trigger or fix the trigger | **§1 table (this PR)**; the reporter and the re-trigger are follow-ups §6.1–6.2 |
| 4 UNMEASURED·in flight | nobody — wait | **yes** — bounded wait, then `check-unresolved` by name | rail already (`check-unresolved`, 3600 s); the surface does not say it |
| 5 UNMEASURED·wedged | **a human, by admin merge** | **yes** — `gh run rerun` at the head | follow-up (§6) |
| 6 STALE·unchanged | nobody | **yes, already** (`carry` / `carry-patch`) | `scripts/record-review.sh` |
| 7 STALE·changed | a lane (re-review) | no (correct) | — |
| 8 RECORD ABSENT | a lane (review + record) | no (correct) | — |
| 9 SURFACE UNREADABLE | nobody | **yes** — retry | `--check-carry` exit 8/3 |
| 10 RED·base-owned | nobody | **yes, already** | `--check-carry` exit 0 + groups named |
| 11 CONFLICT | a lane | no (correct) | — |

**What this PR lands:** §1 (this document) — the vocabulary, and the arithmetic that produces it from
live data: `required set − reported set`, read together with the failure count, over the population
(§1.1 is that arithmetic applied to all 9 open PRs; the sweep is reproduced in the PR body). **What it
deliberately does not land:** any change to what
blocks. `NOT-CLEAN` and a failing check stay blocking; no required context is removed; no record is
accepted that the recorder would refuse. A `block_state` reporter that emits this vocabulary from the
live PR is follow-up §6.2, and it is a REPORTER — it may never be read by the rail as a merge gate.

## 6. Follow-ups this classification makes actionable (not landed here)

1. **UNMEASURED re-trigger** (rows 3, 5): when a required context is absent and its workflow has a
   terminal-but-unmeasured run at the head, `gh run rerun` at the head — and only then, never on a
   live run, never on a red one.
2. **The operator surface** (row 3–5): `0 failing` must not be printed for a head with an absent
   required context. The rail already has the reason; the fleet report does not read it.
3. **Conflict resolutions author content** (row 7): the cost driver behind the owner's admin merges.
   Adjacent to #4272 (a lane that never starts leaves no record) and #4088 (convergence, not blocking
   state) — **not** a duplicate of either.

## 7. Refused, restated

```
✗ making the review gate accept a not-clean record, or any diff-changing push
✗ removing a required context to unblock
✗ a fix whose normal path needs a human admin merge
✗ closing this by improving the REPORTER's checks — the block is real
```
