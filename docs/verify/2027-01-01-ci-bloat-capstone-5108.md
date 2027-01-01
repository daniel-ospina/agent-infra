---
title: "CI bloat loop capstone (#5108): Parts A/B/C execution proof and Part D trend metrics"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2027-01-01
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4336, issue-5108
---

# CI bloat loop capstone (`#5108`, closes `#4336`)

Dated evidence artifact produced 2027-01-01 (UTC) on worktree
`chore/5108-capstone-4336-proof` at base `c9bb3606` (`origin/main` after PR `#5160`).
This capstone does not rewrite the merged implementations; it proves them end-to-end by
execution and publishes the Part D metrics honestly (including `UNMEASURED` sources).

## Merged children verified as present

| Part | PRs (merge commit, merged UTC) |
|---|---|
| Part C spend governor | `#4388` (`c381f84d`, 2026-12-10T13:49:48Z); `#5138` (`194e5e77`, 2027-01-01T05:07:36Z); `#5158` (`519d05ed`, 2027-01-01T14:47:37Z); `#5160` (`c9bb3606`, 2027-01-01T15:51:33Z) |
| Parts A & B canonical gate + red triage | `#5109` (`cce4ac48`, 2027-01-01T00:15:39Z); `#5153` (`8055bae8`, 2027-01-01T13:36:02Z) |

## Research first and contradiction test

- **Internal:** read `#5108`, `#4336` and all 10 comments, PRs `#4388`, `#5109`, `#5138`,
  `#5153`, `#5158`, `#5160`, `scripts/orchestrator-harness/red-triage.py`,
  `scripts/orchestrator-harness/spend-governor.sh`, `scripts/orchestrator-harness/canonical-paths.tsv`,
  `docs/ops/spend-governor.md`, and both harness test suites.
- **External:** `web_search` with model `sonar` (rung 2) on CI duration percentile methodology —
  WarpBuild *Tracking Build Duration Percentiles on GitHub Actions*, AWS Builder *When coding
  agents flood your CI*, and `ducktape/devinfra` `ci_latency/SKILL.md`. Takeaway applied below:
  report sample size, median and P90 over consistent windows, do not sum job P90s.
- **Contradiction test:** hosted Tortoise graph reads are unavailable by policy:
  `GRAPH-TOOL-ERROR(tortoise_read_tool): Reads are disabled by this credential's or request's graph policy`
  (`scripts/tortoise-graph.sh health` rc=4; `tortoise_search` same refusal). That is an unavailable
  lookup, not "no match". The lane brief reports WorkItem `#5108` is already wired under `#4336` and
  the Harness Goal in the hosted graph; this run could not independently verify it and makes no
  graph write. No hard rule, canonical gate, or spend-governor invariant was weakened.

## Scoping and compliance

Scoping comment posted on `#5108`:
<https://github.com/daniel-ospina/agent-infra/issues/5108#issuecomment-8285173187>

```
$ GH_REPO=daniel-ospina/agent-infra bash scripts/check-pipeline-compliance.sh --issue-only 5108
✅ [b] scoping comment present on issue #5108 (<!-- issue-scoping: marker)
✅ [d] plan evidence: Wiring section (wiring-check table) in scoping comment
✅ PIPELINE COMPLIANCE (issue-only preflight): PASS — (b) scoping comment present, (d) plan evidence via the Wiring table.
```

## Live execution proof (disposable `/tmp` copies, cleaned after the run)

A temporary driver copied `scripts/` to a `/tmp/capstone-5108.*` directory (with its own
git fixture repository, SSH key, and `PI_CODING_AGENT_DIR`), ran the probes and mutants below,
and removed the copy on exit. All mutated controls were applied only to copies of
`red-triage.py` / `spend-governor.sh` in that temporary tree.

### Part A — canonical-path permission gate

| Probe | Expected | Observed |
|---|---|---|
| Unapproved edit to canonical `docs/ONTOLOGY.md` | exit 4 `canonical` / `owner-approval` | PASS |
| Same diff with valid detached owner signature `canonical-approval-v1 acme/example 17 <base> <head>` | exit 0 `owner-approved` / `allow` | PASS |
| Signature replayed with wrong PR number (`18`) | exit 4 `canonical` / `owner-approval` | PASS |
| Non-canonical `docs/ordinary.md` + `docs/ONTOLOGY-CHANGELOG.md` edit | exit 0 `non-canonical` / `allow` | PASS |

Failing control: a mutant copy of `red-triage.py` with
`protected = set(protected_changes(paths, fork, head))` replaced by `protected = set()` was run
against the unapproved canonical diff; it returned `{"outcome": "non-canonical", "action": "allow"}`
and the fixture killed it (`MUT-KILLED`, 1/1).

### Part B — 4-question red triage (5 classifications)

All fixtures were run against one head/base pair; dispatcher sentinel line `LAUNCH:<class>`
appended to a temp file only when a dispatcher was actually launched.

| Class | Fixture | Expected outcome/action | Dispatched? |
|---|---|---|---|
| 1 flake | `--rerun inconsistent --assertion shape` | exit 3 `flake` / `quarantine` | no |
| 2 change-detector | `--assertion prose --test-kind incidental` | exit 3 `change-detector` / `delete-change-detector` | no |
| 3 canonical gate | canonical diff, `behavior` + `mutant killed` | exit 4 `canonical` / `owner-approval` | no |
| 4 surviving mutant | `behavior` + `mutant survived` + incidental | exit 3 `vacuous` / `delete-vacuous-test` | no |
| 5 product defect | non-canonical diff, `behavior` + `mutant killed` | exit 0 `product-defect` / `fix-product` | exactly once, `LAUNCH:remediation`, governor row `allowed` |

Failing controls (each applied to a `/tmp` copy of `red-triage.py`, each fixture expected the
unmutated classification and killed the mutant):

| Mutant | Observed mutation effect | Result |
|---|---|---|
| flake branch (`if args.rerun == "inconsistent":` → `"never"`) | outcome became `change-detector` / exit 3 | killed |
| change-detector branch (`if args.assertion != "behavior":` → `if False:`) | exit 2 `missing mutation result` | killed |
| surviving-mutant branch (`if args.mutant == "survived":` → `"never"`) | outcome became `product-defect` / exit 0 | killed |
| canonical triage branch (`if paths:` → `if False:`) | outcome became `product-defect` / exit 0 (`rc=4` from governor attempt) | killed |
| product-defect return (verdict changed to `change-detector` / exit 3) | fixture expecting exit 0/product-defect failed | killed |
| dispatch guard (`if status or not args.command:` → `if not args.command:`) | flake fixture exited 0 and launched instead of exit 3/no-launch | killed |

### Part C — spend governor

| Probe | Expected | Observed |
|---|---|---|
| `allowed` (product 1,000,000 landed; remediation 100,000 landed; est 1,000) | exit 0 `allowed ... reason=under-budget` | PASS |
| `held` (unparseable transcript settle → `tokens: null`; est 1) | exit 3 `held ... reason=unmeasured-spend` | PASS |
| `denied` (remediation spend 200,000 equals 20% ceiling; est 1) | exit 4 `denied ... reason=frozen-budget-exhausted` | PASS |
| `settle --no-model-call` | ledger row `tokens: 0`, `noModelCall: true`; next decide allowed with `unmeasured=0` | PASS |

Failing controls: mutant copies removing the unmeasured-held arm (`elif false;`), the
frozen-denied arm (`elif false;`), and the `--no-model-call` zero record (`tokens=""` → `null`)
were each killed by their fixture (3/3). The `--no-model-call` mutant recorded `tokens: null`.

### Official suites

```
$ bash scripts/orchestrator-harness/red-triage.test.sh        # on disposable /tmp copy
PASS 137 cases (Bash 5.2.21(1)-release)

$ bash scripts/orchestrator-harness/spend-governor.test.sh    # in checkout
=== passing: 152   failing: 0 ===
ALL GREEN

$ bash scripts/orchestrator-harness/spend-governor.test.sh --mutations
mutations: 29 red-as-required, 0 not-reproduced
```

(In the disposable `/tmp` copy the spend-governor suite reported 151 passing / 0 failing because
its git-tracked exec-bit assertion is skipped outside a git repository; the checkout run above
reported 152 / 0.)

**Capstone live summary:** 26/26 assertions PASS, **10/10 mutants killed, 0 survived**.

## Part D — measured baseline vs current (published on `#4336`)

Report comment: <https://github.com/daniel-ospina/agent-infra/issues/4336#issuecomment-8285181154>

**Windows (exact):**

- **Baseline:** `2026-12-01T00:00:00Z` .. `2026-12-10T13:49:48Z` (9.57 days; pre-Parts A/B merge, ends at `#4388` merge).
- **Current:** `2026-12-19T00:00:00Z` .. `2027-01-01T15:51:33Z` (13.66 days; post-Part-C steady state through `#5160` merge, including Parts A/B merged 2027-01-01T00:15:39Z).

| Metric | Baseline | Current | Source / status |
|---|---|---|---|
| Median / p90 feedback time | 270 s / 2,913 s (n=805; excl. cancelled 154 s / 3,345 s, n=617) | 518 s / 3,269 s (n=1,814; excl. cancelled 316 s / 3,452 s, n=1,400) | GitHub Actions `pull_request` runs, completed, `updated_at - created_at`, nearest-rank p90, collected day-by-day via `gh api .../actions/runs?event=pull_request&created=<day>` |
| Tests deleted vs added | added 22,134 / deleted 930 (ratio 0.042; net +21,204; 42 commits) | added 29,224 / deleted 4,317 (ratio 0.148; net +24,907; 197 commits) | `git log origin/main --no-merges --numstat --since=<start> --until=<end>`, filtered to test paths (`*.test.{sh,ts,js,mjs,cjs,py}`, `tests?/`, `*.spec.*`) |
| Diff mutant kill rate | `UNMEASURED` — no diff-scoped mutation job/artifact in CI history; baseline boundary tree `c381f84d^` has no `red-triage.py` / `spend-governor.sh` / `canonical-paths.tsv` (`git ls-tree` → ABSENT). CI runs fixed-tool mutation suites, not a diff-scoped rate. | 29/29 mutation-table rows red-as-required; 10/10 capstone mutant probes killed (both 100%) | `bash scripts/orchestrator-harness/spend-governor.test.sh --mutations`; live `/tmp` probes above |
| Remediation tokens per landed PR | `UNMEASURED` — `report --window-hours 800` → `n/a (0 landed PRs in window) remediation_dispatches=0 token_measurable=0/0 unattributed=0`; 13 ledger rows in window all `dispatch-outcome` (no token/class field); baseline predates governor | `UNMEASURED` — `report --window-hours 400` → same n/a line; 2 ledger rows in window (`provider-failover` 1, `dispatch-outcome` 1), zero `spend-governor*` rows; governor measures forward only | `bash scripts/orchestrator-harness/spend-governor.sh report --window-hours {800,400}` against `~/.pi/agent/audit/provider-failover.jsonl`; `jq -r '.event'` count → `dispatch-outcome` 69, `provider-failover` 6, total 75 rows |

**Honest reading:** the two measurable metrics do not show improvement in these windows
(median/p90 feedback time and net test-line addition both moved slightly in the wrong direction);
the current diff's mutation controls are 100% killed across both mutant sets; baseline mutant kill
rate and both windows' remediation tokens per landed PR are explicitly `UNMEASURED` with the exact
causes above. No number is estimated or fabricated.

## Static checks

Run from the worktree root after adding this artifact:

- `bash scripts/check-false-pass-shapes.sh` — PASS (`0 finding(s)`, 412 files scanned)
- `bash scripts/check-no-sigpipe-grep.sh` — PASS (487 files scanned)
- `bash scripts/check-portability-traps.sh` — PASS (`✅ no NEW cross-platform traps (524 grandfathered across 95 file/rule pairs)`, rc=0)
- `node scripts/check-doc-affiliation.cjs --files docs/verify/2027-01-01-ci-bloat-capstone-5108.md` — PASS (`✓ 1 file — all clean`)
