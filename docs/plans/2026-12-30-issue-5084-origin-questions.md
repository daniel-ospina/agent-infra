<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5084#issuecomment-8209677437 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
### Scope + Plan — #5084

1. **Confirmed problem** Unconditional fallback duplicates actionable origin briefs. The baseline also proves that sharing an issue and historical origin does not imply identical reply routes.
2. **Alternatives** A saved pin cannot prove delivery. A permanent suppression record can outlive visibility. Verify the origin on each poll before reserving any Mac post.
3. **Complexity** Standard, operations infrastructure. Preserve outbound-only access and the existing last-open guard.
4. **Integration surface** Use synthetic canonical receipts, CLI responses, a fake notifier, and restarts. Keep inbox history processing separate.
5. **Research** [Reproduction and sources](https://github.com/daniel-ospina/agent-infra/issues/5084#issuecomment-8209677437).

### Wiring

| Consumer | Change and verification |
| --- | --- |
| Scheduled watch, poll and reply reconciliation | Share one bounded CLI budget across all origin reads in a watch tick. Nested reply reconciliation only cleans up existing entries. Recheck the canonical receipt after probing and abstain on concurrent changes. Verify an existing accessible Mac link against the actual origin thread, its visibility flags and current assistant reminder. Unknown, conflicting, missing and later-lost proof must use fallback. |
| Mac inbox state and last-open cleanup | Treat verified origin-only questions as holds. Never reserve or pin for them. Keep prior inbox posts and queued replies. Exercise mixed groups, changes, supersessions and terminal transitions. |
| Outbound reply | Test two receipts for one issue with a shared historical origin but different actual targets. Never retarget a failed send or record an answer on failure. Queue a retry for a posted brief, then change its criteria or actual target under the same receipt ID. Reject the old answer before sending. Use the existing correction path for revised fallback text and hold conflicting routes for reconciliation. |

At base a79434064 the watcher reuses active entries at lines 1255–1258, tracks retry routes by message digest at lines 1978–1981 and reads the canonical target at line 2187. Submission can change both the brief and current thread at `mcp-servers/orchestrator/question_triage.py:6536–6555`. A successful reply can reconcile again at watcher line 2250.

### Review Scope Contract
**Class:** ops-infra

- R1 Silent loss or duplicate notification → exact message and route, access checks, retries and visibility loss.
- R2 Wrong answers or early cleanup → synthetic pending replies, changes, mixed holds and terminal tests.
- R3 Operational impact → bounded read calls, no persisted transcripts or errors, no new reverse access.

**Out of scope** Live data, deployment, link management, settings, inbox history changes and rewriting historical posts.

**Acceptance** All three risks covered by synthetic regressions with no unresolved in-scope findings.
