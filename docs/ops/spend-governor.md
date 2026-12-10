# The spend governor (`#4336` Part C)

`scripts/orchestrator-harness/spend-governor.sh` — a **pre-dispatch gate** for remediation spend.
Given a prospective dispatch it emits one line and its **exit code is the verdict**:

```
allowed pr=4350 class=remediation reason=under-budget remaining=2718136 ceiling=2718136 remediation=0 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
denied  pr=4336 class=remediation reason=frozen-budget-exhausted remaining=-11110784 ceiling=2718136 remediation=13828920 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
held    pr=4350 class=remediation reason=throttled-low-budget remaining=2718136 ceiling=2718136 remediation=0 product=13590681 unattributed=0 unmeasured=0 attempts=0/3 breaker=closed attribution=declared window=24h coverage=ledger-OK
```

All three of those lines were produced by reading **real transcripts** on this box (13,590,681 product
+ 13,828,920 remediation tokens; `settle --transcript <real task-session>`), not fixtures.

| verdict | exit | meaning |
|---|---|---|
| `allowed` | 0 | dispatch it |
| `held` | 3 | budget is LOW, or the meter could not be read — do not dispatch, label the blocked PR |
| `denied` | 4 | FREEZE / breaker open / attempt cap / **unreadable ledger** / **ledger that will not accept a row** — do not dispatch |
| usage error | 2 | a typo, never a verdict (so a bad flag can never look like a denial) |

⛔ A gate that only prints is advisory. The exit code is the enforcement.

## Why it exists

`#4336` records that a red has four meanings and the loop only repairs one, so every fix can
manufacture the next red. The governor is the **spend bound on that loop**: remediation dispatches
must never dominate the runway *by construction*, not by anyone remembering to look.

It enforces **spend and attempt caps only**. It relaxes nothing: review stays mandatory (T3's
attestation gate is `record-review.sh`, untouched), T4 stays an owner gate, T4b stays prohibited.
The tier classifier is a different change.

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

So the governor **reads the existing token meter** (the transcript, joined by a row's
`transcriptPath`) and **appends its rows to the existing ledger** (`provider-failover.jsonl`,
`#783`'s one-file rule). No second sink, no second token store.

The attribution gap is answered at decision time: a pre-dispatch gate is *told* `--pr` and `--class`,
so it records what the ledger never had. The honest consequence: **it cannot measure the past**, only
forward from its own first row — and `report` prints the coverage denominator beside the number with
a `NOTE` whenever a remediation dispatch has no resolvable token sum, so a thin window cannot read as
a good one.

### `dispatchClass`: **OUT of this change** — and the ceiling's limit said plainly

`#4336`'s decision (`7576841116`) puts **populating `dispatchClass` at the dispatch site IN SCOPE**.
**This change does NOT do that.** It was not touched: no lane script, no `spawn-gate.sh`, and no
dispatch path sets `TASK_DISPATCH_CLASS`, so every `dispatch-outcome` row still reads `"task"`.

What this change does instead is take the class as a **declared argument at decision time**
(`--class`), and print how it knows (`attribution=declared` on every line). A name/prefix heuristic
is **not** implemented and must not be added as the primary classifier; if one is ever added it is a
*logged* fallback for rows predating the field and the line must read `attribution=heuristic(<rule>)`, so
the number can be discounted.

⛔ **The consequence, stated so no reader infers a working fleet-wide number:** the 20 %-of-product
ceiling is computed **only over dispatches that call this governor** (`settle --class product`), and
today that population is whatever a lane explicitly records. **It is not computable over the
dispatch population until `dispatchClass` is populated at the dispatch site** — a lane that never
calls the governor is invisible, and its spend does not appear in either the numerator or the
denominator. Every settle row with no usable class is **excluded from both and counted**
(`unattributed=N`), and `report` prints a `NOTE` saying so.

## The two nested caps

Tokens are the unit. Wall-clock is never the unit — *"minutes are recoverable, tokens end the runway."*

**(a) Attempts per PR — `--max-attempts`, default 3, per-PR lifetime.**
`lane-merge.sh` already holds a 3 FIX-round cap for one PR's merge loop. This widens that discipline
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

⛔ Never "alert and continue" — that is what spends the runway.

## The breaker

**3 consecutive remediation failures ⇒ OPEN ⇒ every remediation dispatch denied.** No auto-recovery
exists and none may be added: an auto-closing breaker is a loop that never ends. The manual reset is
the only way it closes:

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

## Using it (the call site)

```bash
if bash scripts/orchestrator-harness/spend-governor.sh decide \
        --pr "$PR" --class remediation --quiet; then
  dispatch                    # exit 0
else
  case $? in
    3) label_pr_held  "$PR" ;;   # throttled
    4) label_pr_denied "$PR" ;;  # frozen / breaker / cap / unreadable
  esac
fi
# after the dispatch settles:
bash scripts/orchestrator-harness/spend-governor.sh settle \
     --dispatch-id "$DISPATCH_ID" --pr "$PR" --class remediation \
     --outcome landed|failed|abandoned --transcript "$TRANSCRIPT" --quiet
# ...or, when the dispatch never reached a model call (spawn-error / zero-output):
bash scripts/orchestrator-harness/spend-governor.sh settle \
     --dispatch-id "$DISPATCH_ID" --pr "$PR" --class remediation \
     --outcome failed --no-model-call --quiet
```

**Not yet wired into `spawn-gate.sh`.** Wiring it there needs the harness to pass `--pr` and
`--class`, which no lane does today (measured: no script sets `TASK_DISPATCH_CLASS`, and PR identity
is not in the child env). Env-gating it off by default would be a bypass — `AGENTS.md` names
"disable it by ambient env" as the fail-open class — so the governor stays an explicit call until the
harness declares the class at the dispatch site. And auto-rail is **not** re-enabled here: that is the
owner's line, taken after this exists and after its first measurements.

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
below went unnoticed). At this writing: **57 assertions across 18 arms**, and **12 mutation rows —
11 source mutations plus 1 mode mutation — all RED**.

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
