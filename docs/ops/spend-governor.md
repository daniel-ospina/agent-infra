---
title: Canonical changes, red triage and remediation spend
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-10
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4336, issue-5108
---

# The spend governor (`#4336` Part C)

`scripts/orchestrator-harness/spend-governor.sh` — a **pre-dispatch gate** for remediation spend.
For each dispatch, check both the exit code and the decision line.

```
allowed pr=4350 class=remediation reason=under-budget remaining=2718136 ceiling=2718136 remediation=0 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
denied  pr=4336 class=remediation reason=frozen-budget-exhausted remaining=-11110784 ceiling=2718136 remediation=13828920 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
held    pr=4350 class=remediation reason=throttled-low-budget remaining=2718136 ceiling=2718136 remediation=0 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
```

All three of those lines were produced by reading **real transcripts** on this box (13,590,681 product
+ 13,828,920 remediation tokens; `settle --transcript <real task-session>`), not fixtures.

| verdict | exit | meaning |
|---|---|---|
| `allowed` | 0 | dispatch only after validating the allowance for this PR and class |
| `held` | 3 | budget is LOW, or the meter could not be read — do not dispatch, label the blocked PR |
| `denied` | 4 | FREEZE / breaker open / attempt cap / **unreadable ledger** / **ledger that will not accept a row** — do not dispatch |
| usage error | 2 | a typo, never a verdict (so a bad flag can never look like a denial) |

Stop on empty, malformed or contradictory output, even with exit 0.

## Why it exists

`#4336` records that a red has four meanings and the loop only repairs one, so every fix can
manufacture the next red. The governor is the **spend bound on that loop**: remediation dispatches
must never dominate the runway *by construction*, not by anyone remembering to look.

It enforces **spend and attempt caps only**. It relaxes nothing: review stays mandatory (T3's
attestation gate is `record-review.sh`, untouched), T4 stays an owner gate, T4b stays prohibited.
For CI failures, [classify the red before spending an attempt](#canonical-changes-and-red-triage).

## The crux: which meter this reads, measured

`#4336` Part C claimed *"the meter already exists, build no new instrument"* and named
`~/.pi/agent/audit/provider-failover.jsonl` `event="dispatch-outcome"` rows "beside the usage rows".
**Measured 2026-12-10 — that is false in its specifics, true in its substance:**

| claim | measurement |
|---|---|
| `dispatch-outcome` rows carry tokens | **0** token-bearing fields across 64 rows (21 distinct keys) |
| `dispatch-usage` rows sit beside them | **0** — gated behind `TASK_USAGE_LEDGER=1`, unset on this box |
| tokens are recorded somewhere | **yes** — `message.usage.totalTokens` in the child transcript |
| coverage of dispatches that ran, 24 h | **541 / 541 = 100 %** (1,554,614,666 tokens), re-measured 2026-12-10 |
| `dispatch-outcome` rows in the same 24 h | **3 / 541 = 0.6 %** — it records abnormal settles only |
| a remediation dispatch is attributable | **no** — `dispatchClass` is constant; 43/64 rows have `branch: null` |

> ⚠️ The 0.6 % is a **`ts`-predicate** number. `dispatch-outcome` rows carry an ISO `ts` and **no
> `epoch` field**, so an epoch-window predicate reads **0** of them and would report coverage as
> 0.0 %. The governor writes an integer `epoch` on every row it appends for exactly this reason:
> window arithmetic never parses a timestamp.

So the governor **reads the existing token meter** (the transcript supplied by the caller
with `--transcript`) and **appends its rows to the existing ledger** (`provider-failover.jsonl`,
`#783`'s one-file rule). No second sink, no second token store.

The attribution gap is answered at decision time: a pre-dispatch gate is *told* `--pr` and `--class`,
so it records what the ledger never had. The honest consequence: **it cannot measure the past**, only
forward from its own first row — and `report` prints the coverage denominator beside the number with
a `NOTE` whenever a remediation dispatch has no resolvable token sum, so a thin window cannot read as
a good one.

### Dispatch attribution

The governor takes a declared class at decision time and prints `attribution=declared`.
The triage launcher exports `TASK_DISPATCH_CLASS=remediation` to the dispatcher.
Never infer it from a branch or lane name. The 20% ceiling covers only work that
calls the governor and reports spend. Both product and remediation callers must
settle for the fraction to describe the fleet. Unattributed rows are excluded
from both sums and counted separately.

## The two nested caps

Tokens are the unit. Wall-clock is never the unit — *"minutes are recoverable, tokens end the runway."*

**(a) Attempts per PR — `--max-attempts`, default 3, per-PR lifetime.**
`lane-merge.sh` already holds a 10 FIX-round cap (`LANE_MERGE_MAX_ROUNDS`, default 10) for one PR's merge loop. This widens that discipline
to the whole loop: after 3 allowed **remediation** dispatches for one PR, the PR is broken and further
dispatches are `denied pr-attempt-cap`. Not windowed — a count that reset every 24 h would be a loop
that restarts itself daily. ⛔ It counts remediation allowances **only**: product allowances are not
remediation attempts, and counting them starved remediation on any PR that had done ordinary work.

**(b) A rolling 24 h ceiling — `--ceiling-pct`, default 20.**
Remediation tokens ≤ 20 % of product-work tokens in the same window, so remediation can never
dominate by construction. The arithmetic is on the audit line (`ceiling=`, `remaining=`).

```
low        => held    (remaining < the one-dispatch estimate)
exhausted  => denied  (remaining <= 0; FREEZE until the window rolls)
```

Settle `tokens` values and window sums are bounded to `2^53-1` so Bash's signed 64-bit arithmetic
cannot wrap and jq sums stay exact; integer-valued number literals (e.g. `1.0`, `1e2`) normalize
to integers. The ceiling multiply saturates at `9007199254740991` (`2^53-1`) when
`product_tokens * pct` would exceed the safe numerator limit instead of wrapping negative.
The decide arithmetic knobs `--ceiling-pct` and `--est-tokens` are bounded by that safe uint
range and reject leading-zero forms, so those flags are usage errors (`exit 2`) instead of wrapped arithmetic or octal reads.
An oversized or non-integer settle sum from `--tokens`/transcript is recorded through the
unresolved-spend barrier below instead of writing a row the ledger reader would refuse.

⛔ Never "alert and continue" — that is what spends the runway.

## The breaker

**3 consecutive remediation failures ⇒ OPEN ⇒ every remediation dispatch denied.** No auto-recovery
exists and none may be added: an auto-closing breaker is a loop that never ends. Once open, the
breaker stays latched across unrelated `product` settlements (and across later remediation rows)
until the manual reset. Product settlements neither close an open breaker nor break the consecutive
remediation-failure count. The manual reset is the only way it closes:

```bash
bash scripts/orchestrator-harness/spend-governor.sh reset-breaker \
     --by <your-name> --reason '<why the loop is safe to resume>'
```

The reset appends a `spend-governor-reset` row (append-only: it adds the fact a human closed it, with
their name and reason; it never rewrites history). A reset written in the same epoch-second as the
failure it answers still closes it, because the breaker is read in **file order**, not by timestamp.

## Fail-closed, and "unreadable" is not "empty"

⛔ **There is no environment override for the ledger path.** A `SPEND_GOVERNOR_LEDGER` variable was
shipped and has been **removed**: pointing it at an empty file did not disable a gate, it **reset the
meter to zero** — `denied frozen-budget-exhausted` became `allowed no-spend-yet`. That is the
"disable it by ambient env" fail-open class `AGENTS.md` names, and it is worse than an off-switch
because the governor still reported itself as gating. Tests are hermetic through
`PI_CODING_AGENT_DIR` (the #783 contract, the same resolution order as the writer), so nothing needed
it and its removal cost no coverage.

| window state | verdict | why |
|---|---|---|
| **unreadable** (corrupt/missing inside an existing agent dir, permission denied) | `denied ledger-unreadable`, **for every class** | a meter that reads 0 when it cannot read is a false PASS — ⛔ a missing file inside an EXISTING `audit/` is **not** a fresh box (the writer creates the directory *and* the file together, so a surviving directory is the signature of a rotated or deleted ledger), and the denial writes **no row**, because recreating the file here would make the next read "fine" with the recorded spend gone — a one-call denial instead of a freeze |
| **unwritable ledger** (the audit append fails: permissions, a full disk, `audit/` not a directory) | `denied append-failed`, **for every class** | ⛔ the per-PR cap counts **rows**. If the row is never written, `attempts_for_pr` re-reads 0 forever and the ratchet is unbounded — six dispatches for one PR, measured. A cap that cannot count an attempt must not grant one; "alert and continue" is the arm the spec forbids |
| **readable, zero rows** | `allowed no-spend-yet` | genuinely zero spend; denying forever would be an **inert gate** that never fires while appearing to protect |
| **remediation with no product basis** | `denied no-product-basis` | remediation may never be the whole of the spend |
| **unmeasured** — a known class with **no resolvable token sum** (a transcript that exists and will not parse, or none recorded) | `held unmeasured-spend`, counted `unmeasured=N` | `#4336 7576841116`: *"a transcript that exists but cannot be parsed is `held`, never `allowed`"*. Spend we could not measure cannot be shown to be affordable |
| **no model call at all** (`settle --no-model-call`) | `tokens: 0` — a genuine zero | *"a row with no transcript and a no-model-call reason is a genuine 0, not a read failure"* — conflating it with *unmeasured* would hold the gate forever on spend that provably never happened |
| **class-less settle row** (no usable attribution) | excluded from numerator **and** denominator, counted `unattributed=N` | `#4336 7576841116`: excluded **and counted**, never folded into product (which would let unclassified spend widen the ceiling) |
| **invalid ledger row** (top-level non-object such as `null`/`NaN`/array/string/number, any non-finite number, a `spend-governor-settle` row whose numeric `tokens` is not a non-negative safe integer — non-integral float (e.g. `1.5`), negative, `1e308`, or above `2^53-1` — or a window token sum above `2^53-1` (outside the exact-integer sum bound) | `denied ledger-unreadable`, **for every class** | jq would normalize `NaN` to `null` and serialize `Infinity`, letting the aggregates read an empty stream as zero spend; a non-uint/negative/overflowing token value would crash or wrap downstream Bash arithmetic or subtract spend. A row that is not a finite JSON object with valid tokens is an unreadable ledger, never zero spend |
| **failed settle** (`settle` exits 2 on a non-integer or out-of-range token sum, e.g. an infinite transcript sum or `--tokens` above `2^53-1`) | appends an unresolved-spend marker (`event:spend-governor-settle`, `tokens:null`, `unresolved:true`, `reason:settle-failed`); the next `decide` returns `held unmeasured-spend` (exit 3) for every class | a failed settlement still means tokens were spent; without the append-only marker the next decision reads zero spend and allows. The marker is counted in the same rolling 24 h window and needs no separate unlatch |
| **row construction fails** (`jq -cn` fails or emits nothing in `settle` or `reset-breaker`) | exits 2 (`EXIT_USAGE`) with an explicit stderr error and appends **0 bytes / 0 blank lines** | ✅ command substitution discards `jq`'s exit status, so `append_row "$(jq -cn ...)"` would append a blank ledger line and return `0` while reporting success — making the ledger permanently unreadable and the settle/reset UNRECORDED. Both verbs capture `jq -cn`'s exit status and require non-empty JSON before `append_row` (same fail-closed shape as `append_unresolved_settle`) |

⛔ **`unmeasured` is a count, never a token amount.** An earlier iteration added the *count* of
unmeasured rows to the token total — one row charged as exactly one token. That is a units bug, it
is why the arm now HOLDs instead of guessing, and it is the reason the audit line separates
`unmeasured=` (rows) from `remediation=` (tokens).

## The deciding number

```bash
bash scripts/orchestrator-harness/spend-governor.sh report
# remediation-tokens-per-landed-pr=1300000 window=24h remediation_tokens=1300000 landed_prs=1
#   remediation_dispatches=3 token_measurable=3/3 unattributed=0
```

**Tokens on remediation per landed PR.** If it is not falling over two weeks, the answer is to
**throttle down, never to tune up.**

## Canonical changes and red triage

These standalone commands run from a **trusted checkout** with Git 2.38+ and full history for
both full commit IDs, Python 3.9+ with PyYAML, OpenSSH with SSH signature support,
Bash and jq. Use the trusted base copy of the code and its sibling governor.
Fetch the PR objects without checking out or executing the PR. Obtain repository,
PR number, base and head from the controller. Recheck them before acting and
discard stale results. Missing history, policy or required evidence stops work.

### Permission before merge

The workflow owner should require this command alongside pipeline compliance
before merge. Supply the detached signature and operator-controlled allowed
signers file only when requesting approval. Keep both the signer list and
private key out of PR control. Never put the private key on the runner.

```bash
gate=scripts/orchestrator-harness/red-triage.py
change=(--repo "$REPO" --pr "$PR" --base "$BASE" --head "$HEAD_SHA")
python3 -I "$gate" gate "${change[@]}" --signers "$SIGNERS" --signature "$SIGNATURE"
```

Exit 0 permits the change under this policy only. Exit 4 requires owner approval.
Treat every other failure as a stop. The owner reviews the exact diff, then
creates the marker locally with a dedicated key whose public half is listed as
`owner ssh-ed25519 …` in the trusted signers file.

```bash
printf 'canonical-approval-v1 %s %s %s %s\n' "$REPO" "$PR" "$BASE" "$HEAD_SHA" > approval
ssh-keygen -Y sign -f "$OWNER_KEY" -n canonical-paths approval
# Supply approval.sig to the runner.
```

The base's [manifest](../../scripts/orchestrator-harness/canonical-paths.tsv)
lists exact paths as a kind, a tab and a repository-relative name. Add a
`contract` row for each public contract. The gate and manifest protect themselves.
A rename counts as deletion plus addition. The gate checks changed paths for
top-level `canonical: true` in YAML frontmatter at the merge base, current base
and PR head. When branches diverge, it also compares the base to Git's merge
result, including edits carried across upstream renames. Resolve conflicts and
retry if Git cannot produce that tree. Removing a declaration or repairing
malformed prior frontmatter needs approval. Ordinary comments,
changelogs, decision records and prose are free unless explicitly designated.
Every edit to a designated path requires permission, including comment edits.

### Before a code fix

The CI controller should call `triage` after filtering inherited failures and
before booking a fixer in the CI-red and red-tree branches of `orch-loop.sh`
and the CI repair path in `pr-sickness.sh`. These hooks and the required workflow
are separate rollout work. Existing check status alone lacks the evidence below.
Use trusted observations for one failure at one head, never defaults from PR text.

| First applicable observation | Action | Exit |
|---|---|---|
| Same-head rerun differs | Quarantine the flake | 3 |
| Assertion targets shape, text, line, format or prose | Recommend deleting the change detector | 3 |
| Diff touches a canonical path | Stop for owner approval, even if the merge gate has a signature | 4 |
| Scoped mutant survives | Recommend deleting the vacuous test | 3 |
| Behavior assertion kills the mutant | Product defect, eligible for a fix | 0 |

Only `--test-kind incidental` permits a deletion recommendation. Product tests,
canonical anchors and unclassified tests are preserved. The command never
deletes tests. Explain any deletion in review. Classify promised textual output
as `behavior`. Stop collecting evidence at the first match. An absent or failed
mutation run cannot stand in for a kill.

## Governor calls and settlement

For a direct remediation launch, pass the dispatcher to `red-triage.py`.
This example assumes a consistent rerun, a behavior assertion and a killed
mutant. Supply the observed values for the current failure.

```bash
python3 -I scripts/orchestrator-harness/red-triage.py triage \
  --repo "$REPO" --pr "$PR" --base "$BASE" --head "$HEAD_SHA" \
  --rerun-head "$RERUN_SHA" --rerun consistent --assertion behavior --mutant killed \
  -- "$TRUSTED_DISPATCHER" "$PR" "$HEAD_SHA" || exit "$?"
```

Omit `--` and the command for classification alone. Only a product defect with
a command runs `decide --class remediation`. Launch requires exit 0 and one complete
`allowed` audit line for the requested PR and the `remediation` class. A silent or
invalid success stops triage with exit 2. Holds and denials retain their exit codes.
If the governor defaults change, update `valid_allowance` and its fixtures together.
It checks the attempt limit, window, ceiling, remaining balance and dispatch estimate.
The dispatcher inherits the class and must retain load, claim, review and other
gates. It owns exactly one settlement per launch, including failures, as below.
Do not call `decide` twice. A dispatcher's exit status propagates to the caller.
Run `bash scripts/orchestrator-harness/red-triage.test.sh` to exercise both commands.

In the dispatcher's completion callback, record one outcome (`landed`, `failed`
or `abandoned`). Set `NO_MODEL_CALL=1` only when verified independently. Empty
output alone proves nothing. An unavailable transcript records unmeasured spend.

```bash
meter=(--transcript "${TRANSCRIPT:-}")
if [ "${NO_MODEL_CALL:-0}" = 1 ]; then
  meter=(--no-model-call)
fi
bash scripts/orchestrator-harness/spend-governor.sh settle \
  --dispatch-id "$DISPATCH_ID" --pr "$PR" --class remediation \
  --outcome "$OUTCOME" "${meter[@]}" || exit "$?"
```

The generic `spawn-gate.sh` and auto-rail are unchanged. Keep existing
review, ownership and budget requirements in force.

⛔ **What is lost if this ever fails open:** an unreadable or unmeasured input would read as
*affordable*, so a remediation loop could spend the whole runway while the gate reported `allowed` —
the exact failure the governor exists to prevent, and the one no later measurement can undo.

## Tests

```bash
bash scripts/orchestrator-harness/spend-governor.test.sh              # every arm; prints its own counts
bash scripts/orchestrator-harness/spend-governor.test.sh --mutations  # every cap mutated, all must go RED
```

The suite prints its own `passing / failing` line and the table prints `N red-as-required`, so those
are the authority rather than a number copied here (a stale count in prose is how the mode defect
below went unnoticed). At this writing: **152 assertions across 24 arms**, and **29 mutation rows —
28 source mutations plus 1 mode mutation — all RED**.

⛔ **The file must be tracked `100755`.** This suite EXECs `"$G"` (it does not run `bash "$G"`), so a
`100644` tree object makes every arm die `rc=126 Permission denied` — measured: `0 passing / 39
failing` as committed, `41 passing / 0 failing` on a `chmod 755` **copy**. A copy proves nothing, and
on a box with `core.fileMode=false` a `chmod` cannot move the tree bit at all; the fix is
`git update-index --chmod=+x` and the proof is `git ls-tree HEAD` reading `100755`. This is the #4003
exec-bit class, and the mutation table now pins it: dropping the bit on a **copy** reds `arm_attempt_cap`.

The mutation table applies each cap's mutation to a copy of the script and **requires** the matching
arm to go red. A governor that allows everything passes every naive arm; the table is what proves the
arms actually test the caps.

## Related, and different

- `state/spendcount-<PR>-<head>` (`orch-loop.sh::spend_book`) is an **attempt** counter per
  (PR, head). The governor's attempt cap is per **PR** (not per head) and counts allowed
  **remediation** governor decisions.
- Auto-rail's "budget" is the shared **REST** bucket, not tokens.
- Neither was a token meter. That is the gap this fills.
