---
name: plan-review
description: Review implementation plans with risk-specific lenses, researched fixes and bounded fresh verification before execution.
subjects.team: organisation-design-team
version: 2.3.0
allowed-tools: read write edit bash grep find web_search web_fetch todo_write task
steps:
  - name: dispatch_reviewers
    type: parallel
    gate: verifier
    produces: [review_findings]
  - name: merge_and_dedup
    type: skill
    gate: auto
    requires: [dispatch_reviewers]
    produces: [merged_issues]
  - name: apply_fixes
    type: skill
    gate: auto
    requires: [merge_and_dedup]
    produces: [fixed_plan]
  - name: cycle_status
    type: skill
    gate: auto
    requires: [apply_fixes]
    produces: [status_report]
  - name: final_verification
    type: skill
    gate: verifier
    requires: [cycle_status]
    produces: [verified_plan]
---
> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

**Verifier gate:** dispatches AI reviewers. Pipeline auto-advances when clean.

> **Cold-class seam (#512):** reviewer/eval dispatches are cache-cold one-shot traffic — an operator who exports `COLD_CLASS_PROVIDER=venice` opts them into the venice leg (`--provider venice --model deepseek-v4-flash`; same model id — venice serves cold prompts with cache reads). **Unset (default) = inert.** Interactive/warm traffic never routes venice (docs/providers.md §8).
> **Canonical:** `agent-infra/skills/plan-review/SKILL.md` — git-tracked source of truth. Pi reads via `~/.pi/agent/skills`; consumers hard-link into `operations/skills`.
>

# Plan Review

Automated review-fix cycle for implementation plans. Ensures plan quality before execution begins.

<!-- contract:plan-entry:start -->
## When to Use

> **`task-workflow-standard` (agent-infra#2861): this skill is NOT dispatched.** `PLAN-VERIFY` writes the `<!-- plan-review: cycles=…, status=…, version=… -->` marker this skill defines, and dispatching it again would be the second blocking pre-code round the redesign removed. It stays mandatory for the epic/project pipelines that `writing-plans` drives.

- Invoked automatically by `writing-plans` after saving a Standard or Complex plan doc
- Can also be invoked manually: `plan-review docs/plans/<plan>.md`
- **Skip for Micro tier** — micro plans are inline issue comments, not docs
<!-- contract:plan-entry:end -->

## Arguments

`plan-review <plan-doc-path> [--issue <number>] [--epic <path>] [--tier standard|complex]`

<!-- contract:plan-dispatch:start -->
## Proportional Review Cycles

Use `issue-scoping` §Tier Scaling for pre-code dispatch and `proportional-gates` §Review Cycles for the cycle budget. Tier crosswalk: `micro` → Low, `standard` → Low-Medium, `complex` → High.

| Risk tier | Required review lenses |
|------|-----------|
| **Micro** | not applicable — `plan-review` does not run for Micro (see When to Use) |
| **Low-Medium** (small plan, existing patterns) | **#1 Structural & Efficiency**, **#2 Integration** |
| **Medium-High** (large plan, some novelty) | #1–#2 + **#3 UX Coherence** |
| **High** (novel architecture, first-of-kind) | #1–#3 + **#4 Failure Mode Auditor** |

**Reviewer #5 (Duplication & Architecture, #688)** is additive. Dispatch it when the plan introduces a new component, write path, shared-state owner or definition of an existing vocabulary, and always in Phase 5. It never replaces a required lens.

**Proportional dispatch.** One fresh frontier verifier covers all required lenses by default. If splitting the work, name the reason and assign distinct lenses or distinct model families. Preserve every required question, including High-risk failure modes. Record and validate any increase in risk tier.

**Adversarial domain — declared threat surface (plan review limit of 2 cycles).** When the change declares a threat surface — a `**Threat classes**` sub-block of a `### Review Scope Contract` (`task-workflow-standard`'s shape) or a scoping comment carrying a legacy `### Adversarial Threat Surface` declaration — for gate/enforcement code whose correctness is "an attacker cannot make it fail open" — the plan review is bounded by that surface, not by reviewer exhaustion: **cap 2 cycles**, acceptance = every declared threat class covered by a test + green CI, residuals **filed from cycle 1, not chased**. A fresh reviewer returning **`THREAT SURFACE COVERED`** (all declared classes covered, no in-scope bypass reproduced) is a **clean exit** for this domain — a literal `NO ISSUES FOUND` is not required, and when the merge rests on threat-list coverage the PR body must disclose it (`[ADVERSARIAL-BOUND] cycles=<N> threats=<K> covered=<K> residuals=<#N,…|none>`). Statement of record: `AGENTS.md` §Hard Cap. <!-- adversarial-bound: cap=2 -->
<!-- contract:plan-dispatch:end -->

## Input Resolution

Before starting the first cycle:

1. **Read the plan doc** in full
2. **If `--issue` provided:** fetch issue spec via `gh issue view <N>` and derive epic path from `**Epic:** docs/epics/...`
3. **If `--epic` provided:** read the epic doc
4. **Collect codebase context:** read key files referenced in the plan's `Files:` sections
5. **Resolve research brief:** derive path from epic or plan doc frontmatter
6. **Research Resolution Gate (#2092):** if research brief exists, pre-read content once. Inject as `## Verified Research Context (author-provided)` header into every reviewer sub-agent prompt. If no brief exists, omit the section.
7. **Tortoise — prior state and premises:** query the graph for what is already believed about the plan's subject (`tortoise_search_knowledge` for the topic, `tortoise_check_confidence` for what the graph already recalls and how prior decisions scored) and inject the result as `## Prior State (Tortoise)`. ADVISORY, never blocking: an empty or unreachable graph is not a finding, it means no priors (`how-to-use-tortoise`). When the plan rests on a genuinely contested design choice, deliberate it on the graph — options/criteria/findings → IMPL/NAND → `tortoise_check_confidence` — and review the ranking (`tortoise-decide`).

<!-- contract:plan-flow:start -->
## Review Cycle

```
Phase 1: Review (all required lenses)
    ↓
Phase 2: Merge & Dedup
    ↓
Phase 3: Fix (1 agent + research)
    ↓
Phase 4: Cycle Status → [clean|issues|stalled]
    ↓
Phase 5: Final Verification (fresh context)
```
<!-- contract:plan-flow:end -->


<!-- contract:plan-repairs:start -->
## Self-Healing Protocol (NEW in v3.1.0)

Apply these actions under Phase 4’s budget and stall rules. Escalate when no fresh verification fits.

| Issue severity | Action |
|---------------|--------|
| **P2** (improvement) | Fix inline immediately (surgical fix). Note in changelog. Re-review. Do NOT pause. |
| **P1** (important gap) | Research + fix inline. Note in changelog. Re-review. Do NOT pause. |
| **P0** (structural flaw), fixable in < 5 lines | Research, then fix inline. Note in changelog. Re-review. Do NOT pause. |
| **P0**, needs substantial work | Research, review carefully, run through issue-workflow, return to plan-review cycle. Do NOT pause unless the fix fails. |
| **P0**, requires human input (data loss, security, ontology choice, significant architectural change, cost >$10/mo, legal/compliance) | Research, then pause with a structured question: present context, options, analysis, and a recommendation in plain language. |

Follow Phase 4 for stall detection. Filing an issue does not authorize another round.
<!-- contract:plan-repairs:end -->


<!-- contract:plan-verdicts:start -->
### Phase 1 — Review

Dispatch via Pi `task` per §Proportional Review Cycles. Provide the plan, issue, epic and available research with every assigned lens below. Require an explicit verdict from each verifier. A missing response blocks.

Include `review-discipline` §Scoping and plan inventories in the prompt. Apply its discovery coverage rule. Keep covered illustrative omissions as separate `[P3]` notes outside `ISSUE:` blocks and the fix loop. Wrong executable instructions, public contracts and actual coverage gaps still block. Append this instruction to each assigned prompt for lenses #1–#4.

> Grade structural flaws P0, important gaps P1 and improvements P2. If no issues or only [P3] notes remain, return `NO ISSUES FOUND` verbatim.
<!-- contract:plan-verdicts:end -->

Every reviewer reads whichever of `## Verified Research Context` and `## Prior State (Tortoise)` are present **before** judging — an absent section means none was available, not a finding. Treat them as strong but fallible: where a reviewer doubts a finding it verifies the claim itself rather than inheriting it.

---

<!-- contract:plan-lenses:start -->
**Reviewer #1 — Structural & Efficiency** (merged, all 6 dimensions):

```
You are reviewing an implementation plan for structural correctness and efficiency. Your job is to find issues — NOT to fix them.

PLAN DOC: <full plan>
ISSUE SPEC: <body + issue-scoping comment, or "none">
EPIC DOC: <epic content, or "none">

CHECK THESE DIMENSIONS:

1. SPEC COVERAGE (skip if no issue spec):
   - Does the plan address every requirement in the issue spec?
   - Are there gaps — requirements in the issue but absent from the plan?
   - Are there extras — plan tasks that go beyond what the issue requested?
   - **Deferred/gated work:** if the plan (or its scope record) defers any task pending data, prove-out, approval, or a future event, a REAL re-check mechanism must exist — a scheduled job, a dated gate, an automated trip, or a named owner + concrete trigger. "Defer until X" with no mechanism = the work silently rots; flag it (P1).
 - Is the plan ultimately going to deliver the outcomes the issue/epic expects?

2. STEP COHERENCE:
   - Do any steps contradict each other?
   - Are dependencies between steps explicit and correctly ordered?
   - Does any step depend on something not yet built?
   - Are there circular dependencies?

3. EPIC ALIGNMENT (skip if no epic doc):
   - Does the plan's data model match the epic's?
   - Does the plan's migration approach match the epic's phases?
   - Does the plan respect the epic's component boundaries?
   - Are there any silent divergences from the epic architecture?

4. PARALLELIZABILITY (Complex tier emphasis but always checked):
   - Are there tasks sequenced that have no actual dependency?
   - Could any tasks be merged without losing clarity?
   - Are there unnecessary ordering constraints?

5. PLAN QUALITY (Complex tier emphasis but always checked):
   - YAGNI: does the plan build things not needed for the stated goal?
   - DRY: does the plan duplicate logic across tasks?
   - Are there redundant verification steps?
   - Is complexity proportional to the tier?
   - Does the plan cite its research inputs (research brief / Pattern Research) as the basis for its key decisions?

6. GOOD > EASY (design quality — always checked):
   - Does any design decision choose the EASY path over the GOOD one? Easy paths accumulate into brittle systems; good paths cost more upfront but pay back in reliability, extensibility, and user satisfaction.
   - Flag decisions that optimize for implementation convenience over outcome quality: shortcuts on error handling, schema changes that skip migrations, duplicated logic instead of a shared abstraction, hardcoded config instead of proper configuration, quick hacks over maintainable patterns.
   - Each GOOD > EASY flag MUST name the Good alternative AND its cost (effort, time, risk). If you cannot name the Good alternative, it is a preference — omit it.
   - System design: does the plan account for duplication, scalability, and where shared state lives? Check against Reviewer #5's D1–D9/A1–A6 rather than re-deriving them.

For each issue, return EXACTLY:
ISSUE:
  severity: P0|P1|P2
  dimension: spec-coverage|step-coherence|epic-alignment|parallelizability|plan-quality|good-easy
  location: [Task N, Step M] or [Header section name]
  description: <what's wrong>
  suggestion: <what to fix>
```

---

**Reviewer #2 — Integration:**

```
You are reviewing an implementation plan for integration completeness.

PLAN DOC: <full plan>
CODEBASE CONTEXT: <contents of key files referenced in the plan>

CHECK THESE DIMENSIONS:

1. INTERFACE & INTEGRATION IMPACT:
   - Does the plan identify ALL systems that touch or are touched by this change?
   - API contracts: if API shape changes, are all consumers accounted for?
   - Shared types: if TypeScript types change, are all importers updated?
   - Edge functions: if DB schema changes, are edge functions updated?
   - SSR pages: if data shape changes, are server-rendered pages updated?
   - RLS policies: if table access patterns change, are RLS policies updated?
   - Frontend consumers: if API responses change, are components updated?

2. EDGE CASE COVERAGE:
   - Are failure modes addressed (what happens when X fails)?
   - Are auth boundaries checked (who can access what)?
   - Are concurrency issues considered?
   - Are empty/null states handled?

3. TEST COVERAGE:
   - Does every integration surface have a test?
   - Do tests verify behavior, not just implementation?
   - Are edge cases covered by tests?

4. SURFACE MAP QUALITY (skip if no Integration Surface Map in plan):
   - Are all boundaries from the feature spec captured in the map?
   - Are test layers correctly assigned per surface? Specifically flag:
     * SQL business logic tested with TS mocks instead of pgTAP
     * External API calls without contract tests
     * Auth boundaries without integration tests
   - Are failure modes enumerated per surface (at least 2 per surface)?
   - Does the surface map cover the user journey steps (if Journey Test Map exists)?

For each issue, return EXACTLY:
ISSUE:
  severity: P0|P1|P2
  dimension: interface-impact|edge-cases|test-coverage|surface-map-quality
  location: [Task N, Step M] or [Header section name]
  description: <what's wrong>
  suggestion: <what to fix>
```

---

**Reviewer #3 — UX Coherence:**

```
You are reviewing an implementation PLAN TEXT for UX coherence issues. You are NOT reviewing HTML prototypes — you are reviewing the plan document itself.

PLAN DOC: <full plan>
ISSUE SPEC: <body, or "none">
EPIC DOC: <epic content, or "none">

CHECK THESE DIMENSIONS:

1. UX PATTERN CONSISTENCY:
   - Does the plan describe UI interactions consistently?
   - Are the same UX patterns named the same way across the plan?
   - Are there conflicting UX approaches described in different tasks?

2. UI STATE COVERAGE:
   - Does the plan account for loading, empty, error, and edge-case states?
   - Are transitions between states described?
   - Are there states mentioned in one task but forgotten in another?

3. USER FLOW GAPS:
   - Are there missing steps in user journeys described by the plan? Is the whole user journey considered?
   - Does the user have a clear path through every described flow?
   - Has information architecture been considered to provide what's needed without bloat/distractions?
   - Are there dead ends or unreachable states?

4. UX ASSUMPTIONS
   - Are UX decisions described without rationale?
   - Are accessibility considerations mentioned where relevant?

5. INFORMATION ARCHITECTURE:
   - Is information architecture considered across the user journey — is each screen or step showing the right information, in the right order?
   - Does any single step load more information than the user needs to act on it?

For each issue, return EXACTLY:
ISSUE:
  severity: P0|P1|P2
  dimension: ux-coherence|information-architecture
  location: [Task N, Step M] or [Header section name]
  description: <what's wrong>
  suggestion: <what to fix>
```

---

**Reviewer #4 — Failure Mode Auditor:**

```
You are conducting a failure-mode gap analysis on an implementation plan. Identify failure modes NOT caught by the plan's listed tests.

TESTING STRATEGY: <extracted from plan>
VERIFICATION PLAN: <extracted from plan>
ACCEPTANCE CRITERIA: <from issue body, or "none">

For each failure mode NOT covered, return:
- The failure scenario
- Why existing tests miss it
- What test would catch it

Consider these failure families:
1. Race conditions / concurrency
2. Partial failures (one system down, others up)
3. Data inconsistency (write succeeds, subsequent read fails)
4. Time-based failures (cron jobs, token expiry, TTL)
5. Auth boundary violations (wrong role accessing data)
6. Input edge cases (empty, oversized, malformed)
7. State corruption (interrupted multi-step operations)
8. Resource exhaustion (rate limits, memory, connections)

For each gap found, return:
ISSUE:
  severity: P0|P1|P2
  dimension: failure-mode-gap
  location: Testing Strategy
  description: <failure mode + why existing tests miss it>
  suggestion: <test that would catch it>
```
<!-- contract:plan-lenses:end -->

---

<!-- contract:advisory-verdict:start -->
**Reviewer #5 — Duplication & Whole-Architecture (#688) — CONDITIONAL, not proportional:**

Use the dispatch conditions in §Proportional Review Cycles.

Read `skills/reviewers/duplication-architecture/SKILL.md` in full and run checks **D1–D9** (duplication) and **A1–A6** (whole-architecture). Do not paraphrase those checks from memory — the skill is the specification. Condensed prompt:

```
You are reviewing an implementation plan for (a) duplication of something that
already exists and (b) whole-architecture soundness with this change in place.

PLAN: <full plan>
REPO: <repo root>   TORTOISE: <graph reachable? state which sources you checked>

DUPLICATION (D1–D9 — read the reviewer skill; do not work from memory):
- D2: discover writers BY FUNCTION, NOT BY NAME. Writers doing one job
  routinely share no vocabulary. Separate writers from drivers (a driver
  delegates; a writer emits the persistence statement). Read the whole family
  for the odd member — the sibling that does it differently is the defect.
  Check reader gates too: a reader querying a subset can mis-classify records
  every writer produced correctly.
- D3: if this adds a second writer of state already written, that is the
  finding. Enumerate the COMPLETE set and show your search predicate
  (`search:` / `excluded:` / `asserted:`). A number you assert is not evidence.
- D4: for each duplicated vocabulary/invariant, state whether a test asserts
  the definitions agree. If none does, THAT ABSENCE IS THE FINDING.
- D7: for silent divergence, invert the burden — name the exception, log, or
  test that would surface it. Any ABSENT → the divergence is silent → fires.
- D9: if divergence has already run, require the retrofit audit and name the
  owner (`retrofit_audit_required:`).
- Do NOT use "this adds no new component" as an escape. Extending an existing
  writer with a new field is exactly the shape of the defect (D6: recurrence).

ARCHITECTURE (A1–A6): is the WHOLE coherent with this component added, not
just this component internally sound? A6: any claimed invariant that is NOT
actually enforced is a finding.

VERDICT — required for every near-duplicate, three-valued:
  unify                        — consolidate into the existing implementation
  keep separate                — with a STATED reason (else it is an open issue)
  unify-contract-keep-drivers  — one shared contract, genuinely distinct drivers
A `keep separate` with no reason, or a duplication report with no verdict, is
an open finding. "No duplication found" is invalid if a source went unchecked.

ADVISORY, not blocking. Tortoise is ONE source among several — never the only
one, never required. Unreachable or stale sources lower confidence; they must
never be reported as "no duplicates found".

OUTPUT — use the block below. It carries the skill's required fields (Evidence /
Writers / Shared contract / Verdict / Confidence). `confidence: high|medium|low`
is required on **every** finding, not only some; the skill defines further
per-check fields — include them when present. A finding that is incomplete by
the skill's own definition is an open issue, not a pass.

ISSUE:
  severity: P0|P1|P2
  dimension: duplication-architecture
  location: <plan section>
  verdict: unify | keep separate | unify-contract-keep-drivers
  writers: <ALL writers of the state, path:line>                   # D3
  shared_contract: <the contract that must be declared, or ABSENT>  # D3
  evidence: <source — file path, component name, or graph query>    # required
  confidence: high|medium|low                                      # required
  description: <what duplicates what, or what is incoherent>
  suggestion: <what to fix, and which mechanism prevents recurrence>

If clean: NO ISSUES FOUND — CLEAN
If a source was unavailable: NO ISSUES FOUND — DEGRADED (<source>)
```

**Reviewer #5 disposition.** Match the full token. Keep these findings out of Phase 2, the fixer and convergence accounting. They never trigger another review round. Only `NO ISSUES FOUND — CLEAN` permits a clean signature. Carry all other results to final verification and report any remaining caveats or issues as an escalation.

| Result | Action |
|---|---|
| `NO ISSUES FOUND — CLEAN` | Record verdicts in the plan doc. |
| `NO ISSUES FOUND — DEGRADED (<source>)` | Record + name the unavailable source. **Not clean, not blocking.** |
| `ISSUES:` with a verdict | Record each verdict. `unify` → fold into the plan. `keep separate` / `unify-contract-keep-drivers` → record the **reason**. |
| Missing or malformed verdict | Retry the format once. If still invalid, record the missing verdict as a caveat and proceed to final verification or escalation. |
<!-- contract:advisory-verdict:end -->

<!-- contract:plan-confidence:start -->
### Phase 2 — Merge & Dedup

1. Parse all `ISSUE:` blocks from reviewer outputs
2. Dedup: same location + similar description → keep higher severity
3. Sort: P0 > P1 > P2, then structural > integration > UX > failure > good-easy
4. Check required verdicts and exit conditions in Phase 4, even with zero issue blocks.

### Phase 2.5 — Confidence Scoring (NEW — CPI-7)

After merge and deduplication, apply the Phase 7 confidence rule from `issue-scoping` before Phase 3.

**Rubric (same as code-review Step 5):**
```
Score on a scale from 0-100:
a. 0: Not confident. False positive or irrelevant.
b. 25: Somewhat confident. Might be real but could not verify.
c. 50: Moderately confident. Real issue but may be a nitpick.
d. 75: Highly confident. Very likely a real issue that matters.
e. 100: Absolutely certain. Confirmed by evidence.

Return ONLY the number.
```

Dispatch an isolated confidence scorer for each finding. Flag scores below 50 as `[LOW-CONFIDENCE]`. Resolve disputed findings against source evidence. Keep every verified blocker in the fixer loop and convergence accounting regardless of confidence score, including missing families, unchecked behavior, incorrect executable instructions and wrong public contracts.
<!-- contract:plan-confidence:end -->

<!-- contract:plan-fixer:start -->
### Phase 3 — Fix (1 Agent with Research)

Dispatch a fixer sub-agent via Pi `task`:

```
You are fixing issues found in an implementation plan. For each issue, apply the minimum change needed.

PLAN DOC: <full plan content>
ISSUES TO FIX (all severities): <merged issue list>

RULES:
1. RESEARCH FIRST (MANDATORY): if an issue involves external systems, library capabilities, or unfamiliar APIs → use web_search to verify the correct approach before writing the fix. This is NOT optional — skip only if the issue is purely internal (typo, formatting, in-repo convention). Research protocol: (a) context7 first for library docs, (b) Perplexity queries for best practices and pitfalls (as many as needed to verify the approach), (c) inject findings as context. No query cap — mistakes cost more than queries.
2. SURGICAL EDITS: change only what the issue requires. Do not improve surrounding text.
3. PRESERVE STRUCTURE: keep task numbering, step format, header structure intact.
4. LOG CHANGES: for each fix, note what changed and why. Include whether research was performed and what sources were consulted.
5. GOOD > EASY RESOLUTION (MANDATORY): For every `good-easy` flag, EITHER fix the plan to the Good alternative OR record an explicit deferral in the plan doc:
   `Deferred: <easy path chosen> — Good alternative: <name> — Cost: <effort/time/risk> — Rationale: <why deferred — time-box, external constraint, dependency>`
   A deferral without a named Good alternative + cost + rationale is not a deferral — it is an unresolved flag. Keep it open and surface it to the human.

Return the COMPLETE updated plan doc, followed by:

CHANGELOG:
| # | Issue | Severity | Location | Fix Applied | Research? |
|---|-------|----------|----------|-------------|-----------|

SUMMARY:
- Fixes applied: N
- Research queries: N
- New content introduced: yes/no
```

Write the updated plan to disk. Follow Phase 4 for rechecks.
<!-- contract:plan-fixer:end -->

<!-- contract:plan-loop:start -->
### Phase 4 — Gate Loop — MANDATORY

> **Not dispatched by `task-workflow-standard`** — its PLAN-VERIFY is the plan review and writes the marker (see §When to Use).

For each cycle:
1. Dispatch the Phase 1 verifier set in fresh `task` sessions. Apply §Proportional Review Cycles for Reviewer #5 and log `#5: not triggered` when absent.
2. Check all required verdicts against the exit conditions below. Apply the Phase 1 disposition table separately to #5. If only advisory findings remain or the round is clean, proceed to Phase 5. Missing required verdicts block advancement.
3. For blocking findings, run Phases 2–3 only if another round remains. Reserve the last available round for Phase 5. If only that round remains after a fix, use Phase 5 as the full fresh recheck. Otherwise repeat Phase 1 until ready for final verification.

**Exit conditions — ALL must be true to certify the final plan.** Use these checks in Phase 4 and again in Phase 5.

- [ ] All required reviewers for lenses #1–#4 in the last round returned "NO ISSUES FOUND" (verbatim, not paraphrased)
- [ ] Reviewer #5 (if dispatched) was parsed and handled per the Phase 1 disposition table. Only its clean token permits a clean signature.
- [ ] Every blocking fix has a fresh recheck
- [ ] Cycle log posted: each cycle's issues and fixes documented
- [ ] Adversarial domain only: a fresh reviewer returned `THREAT SURFACE COVERED` (every declared threat class test-covered, no in-scope bypass reproduced) — this substitutes for the first box

**Plan review limits.** Count the initial pass as cycle 1. Stop on final clean verification or escalate on convergence. Escalate unresolved plan issues at the tier's **Max Cycles** in `proportional-gates` §Review Cycles. For a declared threat surface use the two-cycle plan limit above. The subsequent `code-review` skill uses those thresholds as progress checkpoints.

**Half-budget research rule.** Once half the **governing budget**, rounded up, is spent — the tier's **Max Cycles** (`proportional-gates` §Review Cycles), or the adversarial domain's **2** when that domain applies (above) — every surviving issue needs research backing before the next fix: the fixer cites the source, or records `internal-only, no external source` when Phase 3's skip condition applies (purely internal: typo, formatting, in-repo convention). An unresearched re-fix does not count as a fix.

**Stuckness and convergence**

While blockers remain, escalate on any of these signals. Report remaining issues and attempted fixes for human acknowledgment before proceeding.

- **Fingerprint-stall** — Hash each issue’s location and severity with SHA256. Escalate when recurrence `|current ∩ prev| / |prev|` is at least `stall_threshold` (default `0.8`).
- **Honest-stuck** — Escalate when `issues_per_cycle` is non-decreasing for 3 consecutive cycles, regardless of recurrence. Use `honest-stuck` when both count and recurrence fire.
- **Zero-progress** — Escalate when the plan is unchanged for 2 consecutive cycles.
- **Convergence** — Escalate when remaining issues are a strict subset of the previous round’s issues with no new dimensions or locations.
<!-- contract:plan-loop:end -->

**Cycle-status YAML**: Write `operations/logs/cycle-status.yaml` on loop exit:

```yaml
exit_reason: <clean|fingerprint-stall|honest-stuck|zero-progress|cycle-cap|adversarial-capped|convergence>
cycles: <N>
issues_per_cycle: <json array>
plan_modified_per_cycle: <json array of booleans>
detector_fired: <fingerprint-stall|honest-stuck|zero-progress|''>   # which layer fired, or empty
fingerprint_recurrence_last_cycle: <0.0-1.0|null>   # the predicate's actual input; null on a zero-progress exit, which fires before the scan
```

> **Why `detector_fired` and `fingerprint_recurrence_last_cycle` are recorded:** without them, "why did this loop exit?" cannot be answered after the fact — the predicate's inputs are gone and only the verdict survives. That is what made a real non-convergent run undiagnosable.

**Progress report:** Log the cycle number, actual reviewer count, findings, fixes and remaining blockers separately.

<!-- contract:final-verification:start -->
### Phase 5 — Final Verification

Final verification counts against the same budget as Phase 4. Dispatch the full Phase 1 review in fresh context with #5. Check the Phase 4 exit conditions first. A fully verified clean result wins even on the last round. Apply stall and convergence checks only while blockers remain. Missing verdicts never count as clean. A final round may also verify the last fix.

If blockers remain, repair and repeat final verification only within the remaining budget. Escalate at the limit or on a stall. No additional recovery rounds.
<!-- contract:final-verification:end -->

For example, with a two-cycle limit, round 2 checks the final plan including any fixes from round 1.

Append a summary line to the plan comment when double-gate runs:
- `🔍 Final verification: found N residuals — resolved in M fix cycles`
- Or: `🔍 Final verification: clean`

<!-- contract:plan-exit:start -->
## Exit & Signature

On exit, append to the bottom of the plan doc:

```markdown
<!-- plan-review: cycles=N, status=clean|threat-surface-covered|capped|stalled, version=2.3.0 -->
```

**Clean exit:** Return control to writing-plans for Execution Handoff. **Do NOT pause or ask the user for confirmation.** The review cycle IS the quality gate — if it passed, proceed immediately.

**Capped/Stalled exit:** Report unresolved items and attempted fixes. Do not start a new review budget or sign the plan clean.
<!-- contract:plan-exit:end -->

```
## Plan Review — Requires Human Input

**Status:** capped after N cycles | stalled at cycle N
**Remaining:** P0: X, P1: Y, P2: Z

### Unresolved Issues
1. **[P0] [dimension]** — [location]
   [description]
   Fixer attempted: [what was tried]
```

## Announce

At invocation, name the plan, required lenses, verifier assignments and applicable cycle budget.
---
> Continue following the workflow as mandated by this skill. Do not skip steps.
