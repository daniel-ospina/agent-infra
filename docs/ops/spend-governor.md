# The spend governor (`#4336` Part C)

`scripts/orchestrator-harness/spend-governor.sh` — a **pre-dispatch gate** for remediation spend.
Given a prospective dispatch it emits one line and its **exit code is the verdict**:

```
allowed pr=2001 class=remediation reason=under-budget remaining=1487231 ceiling=2000000 remediation=512769 product=10000000 attempts=1/3 breaker=closed window=24h coverage=ledger-OK
```

| verdict | exit | meaning |
|---|---|---|
| `allowed` | 0 | dispatch it |
| `held` | 3 | budget is LOW for one more dispatch — do not dispatch, label the blocked PR |
| `denied` | 4 | FREEZE / breaker open / attempt cap / unreadable ledger — do not dispatch |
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
| coverage of dispatches that ran, 24 h | **505 / 505 = 100 %** (1,411,614,400 tokens) |
| `dispatch-outcome` rows in the same 24 h | **3** (0.6 % of the population — it records abnormal settles only) |
| a remediation dispatch is attributable | **no** — `dispatchClass` is caller-declared, no lane sets it; 43/64 rows have `branch: null` |

So the governor **reads the existing token meter** (the transcript, joined by a row's
`transcriptPath`) and **appends its rows to the existing ledger** (`provider-failover.jsonl`,
`#783`'s one-file rule). No second sink, no second token store.

The attribution gap is answered at decision time: a pre-dispatch gate is *told* `--pr` and `--class`,
so it records what the ledger never had. The honest consequence: **it cannot measure the past**, only
forward from its own first row — and `report` prints the coverage denominator beside the number with
a `NOTE` whenever a remediation dispatch has no resolvable token sum, so a thin window cannot read as
a good one.

## The two nested caps

Tokens are the unit. Wall-clock is never the unit — *"minutes are recoverable, tokens end the runway."*

**(a) Attempts per PR — `--max-attempts`, default 3, per-PR lifetime.**
`lane-merge.sh` already holds a 3 FIX-round cap for one PR's merge loop. This widens that discipline
to the whole loop: after 3 allowed remediation dispatches for one PR, the PR is broken and further
dispatches are `denied pr-attempt-cap`. Not windowed — a count that reset every 24 h would be a loop
that restarts itself daily.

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

| window state | verdict | why |
|---|---|---|
| **unreadable** (corrupt/missing inside an existing agent dir, permission denied) | `denied ledger-unreadable`, **for every class** | a meter that reads 0 when it cannot read is a false PASS |
| **readable, zero rows** | `allowed no-spend-yet` | genuinely zero spend; denying forever would be an **inert gate** that never fires while appearing to protect |
| **remediation with no product basis** | `denied no-product-basis` | remediation may never be the whole of the spend |
| unattributable spend (no numeric tokens) | counted toward **remediation** | counting it as product work would let unclassified spend *raise* the ceiling — fail-open |

## The deciding number

```bash
bash scripts/orchestrator-harness/spend-governor.sh report
# remediation-tokens-per-landed-pr=1300000 window=24h remediation_tokens=1300000 landed_prs=1
#   remediation_dispatches=3 token_measurable=3/3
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
```

**Not yet wired into `spawn-gate.sh`.** Wiring it there needs the harness to pass `--pr` and
`--class`, which no lane does today (measured: no script sets `TASK_DISPATCH_CLASS`, and PR identity
is not in the child env). Env-gating it off by default would be a bypass — `AGENTS.md` names
"disable it by ambient env" as the fail-open class — so the governor stays an explicit call until the
harness declares the class at the dispatch site. And auto-rail is **not** re-enabled here: that is the
owner's line, taken after this exists and after its first measurements.

## Tests

```bash
bash scripts/orchestrator-harness/spend-governor.test.sh              # 32 arms
bash scripts/orchestrator-harness/spend-governor.test.sh --mutations  # 6 caps mutated, all RED
```

The mutation table applies each cap's mutation to a copy of the script and **requires** the matching
arm to go red. A governor that allows everything passes every naive arm; the table is what proves the
arms actually test the caps.

## Related, and different

- `state/spendcount-<PR>-<head>` (`orch-loop.sh::spend_book`) is an **attempt** counter per
  (PR, head). The governor's attempt cap is per **PR** (not per head) and counts governor decisions.
- Auto-rail's "budget" is the shared **REST** bucket, not tokens.
- Neither was a token meter. That is the gap this fills.
