<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5103#issuecomment-8245129563 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
<!-- aboutSubjects: organisation-design-team | aboutObjects: agent-infra #5103 -->
# Joint review checkpoint

### Scope + Plan — #5103
**Confirmed problem.** On 11d6e33e9 a High blocker after three completed fixes returns `continue` without evidence. Reproducing an escalation here would falsify the diagnosis and require tracing the active caller. High confidence from direct reproduction and the two nested guards in the [research record](https://github.com/daniel-ospina/agent-infra/issues/5103#issuecomment-8245129563).

**Alternatives considered.** Lowering only the diagnosis threshold misses early High repairs. A hard stop at three discards demonstrated progress. Require independent review and class research together before another repair.

**Complexity + domains.** Standard task, enforcement and executable protocol. No new dependencies or UX.

### Integration Surface Map
| Boundary | Verification |
| --- | --- |
| Fresh reviewer → controller → fixer | Round examples and negative mutations, including absent, stale and blank evidence |
| Fixer reference → next dispatch | Exact L1 pin and exercise the approved shell logic against the same examples |
| Skill guidance → consumers | Protocol, skill lint, generated instructions and research parity |

**Research.** [Internal reproduction and external sources](https://github.com/daniel-ospina/agent-infra/issues/5103#issuecomment-8245129563) support independent review, current evidence and a measurable exit.

### Wiring
| Surface | Consumer and decision |
| --- | --- |
| 1. `review-scale.ts` → `review-scale.test.ts` and fixer reference L6/L7 → L1/L2 | TypeScript owns the contract. Mirror it in the byte-pinned Bash gate, comparing trusted test literals without executing Markdown. Keep reviewer fields separate from findings. Require current integer cycle, `sound` or `whack-a-mole-reframe`, defect class and structural evidence. Match the fixer's class and cycle, require cause, reason, class research source and alternative. A flagged `continue` needs a refutation with evidence. A `change-direction` needs a target and testable stopping invariant for that class. Stop, unknown or incomplete inputs escalate. Carry the decision into the next brief, log it and clear it. |
| 2. Code-review checkpoints → continuation | Unify diagnosis from three completed fixes, including ten and later. Preserve the previous repair's primary source, direction, verified progress, changed files, known class, actionable blockers and independent stops. L1 checks the previous cycle after increment. No blocker means no joint gate. |
| 3. Review discipline → code review | Keep cycles one and two scoped. From three, give a fresh reviewer a compact class history without prior conclusions. Allow only evidence about the recurring class. Preserve internal annotation and executable instruction dispositions. |
| 4. Proportional gates → scoping, task workflow and shared agent instructions | Keep Low's first repair and all earlier checkpoints, including declared threats by two. Low-Medium reaches three at its existing checkpoint. Pre-code caps stay separate. Regenerate AGENTS.md. |
| 5. Parity tests → CI | Change only the L1 pin and related tests in tier-config-parity. Avoid #5101's pre-code rules and #5037's closure section. Check both diffs for merge conflicts and verify no sanctioned script or workflow changed. |

### Task 1 — Gate and prove continuation
**Intent:** Prevent unexamined repairs while permitting bounded progress.
**Files:** The two review-scale files, tier-config-parity.test.ts and skills/code-review/references/fixer-loop.md.
**Acceptance:** First reproduce missing proof, then implement both gates and run the loop-enforcer suites and mutations.

### Task 2 — Align instructions
**Intent:** Ensure the participants produce and use the same evidence.
**Files:** SKILL.md in code-review, review-discipline, proportional-gates, issue-scoping and task-workflow-standard, templates/AGENTS.base.md and AGENTS.md.
**Acceptance:** Update contracts and run the checks in R4.

### Review Scope Contract
**Class:** gate-enforcement
- R1 Missing or stale evidence permits a repair at three or later → negative round matrix and mutations across tiers.
- R2 A flagged patch bypasses refutation or a reframe lacks a stop → conditional action tests and mutations, plus shell parity.
- R3 Earlier or clean outcomes regress → Low, High, declared threat, malformed blocker, P3 and clean fixtures.
**Threat classes** T1 omitted or mismatched review and research, T2 invalid action or missing conditional proof, T3 checkpoint drift.
**Out of scope** Unrelated loop limits, style and speculative redesign.
**Acceptance:** Every risk and threat has passing checks and fresh review. Threat-based acceptance also requires green CI and disclosure.

### Review Scope Contract
**Class:** protocol
- R4 Conflicting instructions or lost pins → tier parity, skill lint, materialization, protocol-table and research-first parity. Pin the scoped cycle 1–2 exclusion and cycle ≥3 APPROACH_CHECK in review-discipline. Extend the existing scan and brief replay with a valid L6 finding, separate reviewer fields, L7 log, trusted canonical L1 test fixture and L2 dispatch. Delete the exception and drop the target in negative controls to prove detection.
**Out of scope** Unrelated pre-code policies, closure proof and wording preferences.
**Acceptance:** All named checks pass and no instructions weaken existing gates.
