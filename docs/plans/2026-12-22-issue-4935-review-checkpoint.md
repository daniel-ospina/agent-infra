<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4935#issuecomment-7955682596 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
<!-- aboutSubjects: organisation-design-team | aboutObjects: agent-infra #4935 -->
# Code review research checkpoint

Path: decided-ruling ([#4935](https://github.com/daniel-ospina/agent-infra/issues/4935), Daniel’s 2026-12-22 decision).

Run the research skill each code-review cycle. At ten and thereafter, reassess the approach against current sources and concrete progress. Carry forward only a verified behavioral blocker with a current research record and a demonstrated improvement. Shorten or remove repetitive internal comments. Preserve the smaller budgets, real stall signals, independent review and exact-commit approval. Raising a global number would affect unrelated tasks. Editing prose alone would leave the executable stop in place.

### Review Scope Contract
**Class:** protocol

- R1. A productive fix stops at ten. Test rounds 10, 11 and later in TypeScript. Pin the corresponding reference text per #838.
- R2. A stale or empty record, undocumented outcome, or lack of progress enables repeated work. Test missing evidence, wrong round, malformed findings and no improvement.
- R3. Wording or existing limits change the result. Replay internal commentary, a wrong operator instruction, tighter budgets, unknown class and adversarial cases. Run termination and parity tests.

**Threat classes** (not adversarial). This changes when a reviewer continues. Merge authorization remains unchanged.
**Out of scope** General-purpose loops, other skills’ limits, unrelated formatting and new dependencies.
**Acceptance** All three risks have passing checks and a fresh review of the resulting commit.

### Wiring
| Surface | Consumer | Check |
|---|---|---|
| Proportional rules and agent instructions | Code-review skill and its fixer reference | Resolve High at ten only for code review |
| Fixer decision and cycle record | Reviewer and cycle log | Exact-text parity and mutation tests |
| Review-scale decision | TypeScript mirror tests | Round and mutation cases |

### Task 1 — Review protocol
**Intent** Keep each code-repair cycle accountable to the defect.
**Acceptance** Reproduce R1–R3 before and after the fix, then remove the progress check in a disposable mutation to verify the tests catch it.
**Files** Update the code-review skill and fixer reference, proportional-gates, AGENTS.md and its base template, and review-scale.ts. Run review-scale.test.ts, tier-config-parity.test.ts and termination.test.ts under extensions/loop-enforcer with npx tsx.
