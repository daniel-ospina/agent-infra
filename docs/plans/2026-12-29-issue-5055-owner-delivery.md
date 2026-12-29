<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5055#issuecomment-8173465438 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
### Scope + Plan — #5055

1. **Confirmed problem** — High confidence. Routing with a thread ID passes all three submission checks. A mixed criteria reminder silently loses both alternatives. A valid accepted brief carrying only a thread ID would falsify the proposed distinction.
2. **Alternatives considered** — Removing the thread test alone loses dispatcher holds and leaves old alerts active. Reposting on any digest change repeats valid questions. Separate blocking from delivery, and correct only provably premature entries.
3. **Complexity + domains** — Standard, category A. Python receipt lifecycle and Mac relay.
4. **Integration Surface Map** — Exercise predicates and rendering in memory, then run the watcher with synthetic local Git receipts, fake T3 and fake outbound transport.
5. **Research** — [Reproduction and sources](https://github.com/daniel-ospina/agent-infra/issues/5055#issuecomment-8173465438) support deduplication by submitted event and explicit reply boundaries.

### Wiring

| Surface | Consumers and check |
| --- | --- |
| question_triage.py open holds | list-open feeds pr-doctor, pr-repair-loop and refresh-candidates. Keep dispatch paused for human routing, and preserve last-open protection in status, receipt store and watcher. t3_completion retains its own unresolved routing check. |
| Submitted predicate | Restrict reminders, open briefs, turn-end audit, native pin reconciliation, Codex hook, fleet triage and watcher including its fallback. Preserve text and structured legacy briefs. |
| Watcher state and replies | Quarantine premature entries seen before submission. Recognize the old routing-only message on upgrade even if submission already happened. Retain other active entries and delivery markers. Check canonical submission on direct reply and keep inbox messages predating corrected delivery from answering it or another gate. |
| Brief and reminder | Enforce defined options with consequences alongside criteria and validation. Keep criteria approval distinct from option selection. Re-render from structured data over stale cache in remind and Mac delivery. |
| Deployment | Verify the launchd and bootstrap farm paths load the corrected module in an isolated layout. |

### Implementation steps

1. Write red synthetic tests for each risk below. Split routing holds and submission eligibility, then check same-ID submission and refusal.
2. Correct rendering, lint and stale cache handling. Exercise both mixed and pure criteria.
3. Repair watcher deduplication and reply boundaries. Check restart, ambiguity, offline and pin guards. Run affected suites and mutation checks.

### Review Scope Contract
**Class:** gate-enforcement

**Risk surface**
- R1 False delivery or lost hold → thread/no-thread controls, legacy evidence, dispatcher listing, native guard and same-ID transition tests.
- R2 Duplicate or missed submission → fake watcher scans with previously premature and valid entries, changed metadata and restart.
- R3 Inferred approval or unsafe unpin → stale inbox and direct reply refusals, unrelated peer and offline tests.
- R4 Invisible choices → pure and mixed criteria, missing definitions and implications, dangling recommendation and stale reminder tests.
- R5 Wrong installed module → isolated farm import and predicate check.

**Threat classes** — T1 routing mistaken for submission, T2 stale delivery or reply replay, T3 incomplete decision context.
**Out of scope** — Provider lifecycle changes, unrelated defects and style.
**Acceptance** — Every risk has a falsifiable passing check and no unresolved finding.

**Rounds:** 1 (verifiers: 1, class: gate-enforcement)
