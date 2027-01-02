---
title: Verifier scope and pre-code limits
type: engineering
domain: capability
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-31
aboutSubjects: organisation-design-team
aboutObjects: issue-scoping, plan-review, loop-enforcer
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5100#issuecomment-8244726169 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
# Verifier scope and pre-code limits

**Team:** organisation-design-team
**Goal:** Bound scoping reviews while preserving coverage.
**Architecture:** Keep pre-code defaults in issue-scoping and the existing risk table in proportional-gates. Use executing-plans for the implementation steps.

### Scope + Plan — #5100

**Confirmed problem** (#5100, high confidence). Complex scoping multiplies identical checks while an unbounded retry instruction rewards copying every route into prose. A shared runtime minimum of two would falsify a protocol-only repair. The sequence handler counts outstanding dispatches, and the runtime reviewer column belongs to a different panel.

**Alternatives considered** Keep two copies and shorten the loop, which retains duplication. Cut the proportional table, which loses code-review coverage. Instead, use one frontier verifier covering the required questions and split distinct lenses or model families only when justified.

**Complexity + domains** Standard task, organisation infrastructure and architecture.

### Integration Surface Map
| Boundary | Failure | Test layer |
|---|---|---|
| Skill tables → prompts | Duplicate work or skipped contract checks | Markdown parity and negative controls |
| Tier policy → loop mirror | Wrong limits or changed code panel | TypeScript parity |
| Dispatch → sequence advancement | Missing or extra verdict required | Existing sequence integration suite |

### Verification Plan
Run the tier and sequence suites, skill lint, research-first parity, materialization and protocol audit. Exercise a newly discovered route both inside and outside the stated buckets. No UI, database or deployment boundary changes.

### Research
https://github.com/daniel-ospina/agent-infra/issues/5100#issuecomment-8244726169 supports keeping counts separate, assigning distinct lenses and testing discovery. No applicable selected decision found for duplicate verification.

### Wiring
| Owner | Consumer and behavior |
|---|---|
| issue-scoping Tier Scaling | problem, solution and full-diamond verification, Phase 7 and task-workflow-standard PLAN-VERIFY retain applicable lenses |
| review-discipline | scope prompts, plan-review, PLAN-VERIFY and code-review distinguish illustrative catalogs from executable contracts |
| proportional-gates | plan and scoping limits follow Max Cycles including the initial pass. Keep the declared-threat limit from before problem verification. Code-review keeps its panel and checkpoints |
| termination.ts | tier-config-parity.test.ts compares the canonical table and checks the separate scoping defaults. No change to runtime values |
| sequence-enforcer and builtin-tools | Preserve dispatch accounting and refusal behavior |

### Implementation steps
1. Add parity regressions for duplicate defaults, budgets and the discovery boundary. Run them red on the original skills.
2. Amend the six skills together. Preserve every applicable lens, the Micro single pass, early threat classification, existing escalation and code-review safeguards. Test drift mutations and rerun both extension suites.
3. Check protocol lint and materialization, then submit the evidence with the PR.

**Rounds:** 1 (verifiers: 1, class: protocol)

The same verifier also checked gate-enforcement. Both blocks received `NO ISSUES FOUND`.

### Review Scope Contract
**Class:** protocol
**Risk surface** across the six skills
- R1 Duplicate pre-code dispatches or lost lenses → check Tier Scaling, both plan dispatch paths and High panel routing against parity tests.
- R2 A missing route becomes a prose loop or a real gap passes → review examples and pin discovery, blocking exceptions and advisory handling in the skill tests.
**Out of scope** Model benchmarks, provider selection and unrelated annotation style.
**Acceptance:** All required questions survive, and only illustrative omissions covered by a sound check are advisory.

### Review Scope Contract
**Class:** gate-enforcement
**Risk surface** across scoping, plan gates and loop-enforcer parity
- R3 A reset or late classification permits excess cycles or false success → check the budget against runtime tiers, threat ordering and stop rules.
- R4 Panel counts drift or a missing verdict advances → run tier parity and sequence-enforcer tests including refusal and single verdict cases.
**Threat classes** (not adversarial). This change governs dispatch instructions and regression checks, with no new untrusted input or runtime admission path.
**Out of scope** Merge policy, public surfaces and review attestation implementation.
**Acceptance:** Existing drift pins stay green. Mutating verifier counts, bounds or discovery safeguards fails parity.
