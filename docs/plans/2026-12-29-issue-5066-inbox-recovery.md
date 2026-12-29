<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5066#issuecomment-8176606684 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
### Scope + Plan — #5066

1. **Confirmed problem** — At 530aeae38, after three timeouts the latest 50 can omit both unseen and retryable replies. High confidence from two isolated reproductions. If the CLI cannot return an unambiguous prior boundary and pending work, abstain from advancing.
2. **Alternatives considered** — More time cannot close a transcript gap. Always requesting 500 increases work. Use a small steady read and one bounded expansion only after a successful but insufficient read.
3. **Complexity + domains** — Standard, category A. Mac operations and Python watcher.
4. **Integration Surface Map** — Synthetic CLI at the process boundary, scripted chronological tails through fresh watcher instances and existing fake-store delivery tests.
5. **Research** — [Reproduction and primary sources](https://github.com/daniel-ospina/agent-infra/issues/5066#issuecomment-8176606684). At `tools/fleet/owner_question_watch.py:1602` the CLI gets the latest 50. At line 1744 retry routes are replaced from that view. The installed CLI returns role, run ID and text, without a paging flag.

### Wiring

| Consumer | Change and check |
| --- | --- |
| Scheduled watch → ingest_inbox_replies → runner | Keep first baseline at 50. Read eight on steady ticks. If overlap or pending work is missing, save a thread-specific recovery hint outside the cursor. Request 500 on the next tick with the entire unchanged 15s timeout. Keep the hint across failures and unfinished batches. Test that a restart after a slow short read and a wide timeout still starts wide. One CLI call per tick. |
| Local atomic cursor → subsequent watch, including restart | Store a transcript boundary separate from processed-key insertion order. Persist baseline post visibility, testing a post, seven intervening records and a reply across restart. Read a wide window to reconstruct legacy visibility before advancing, or fail closed if evidence is missing. Ignore newly exposed older history. Require pending retry identities. Stop on missing or ambiguous continuity, preserving state. |
| Existing reply and clarification paths | Process at most 50 new records in order. Preserve submitted-post visibility, pending clears and retry target checks. Never allow a later reply to overtake a failed one. Return failed intake while catching up. Preserve #5065 health ownership. |

### Implementation steps

1. Reproduce a dropped reply and pending retry, overflow, and bounded runner behavior with isolated fake reads and counters.
2. Implement the read budget and cursor checks. Test historical and empty baselines, ambiguous overlap, migration, changed targets, repeated failures, redaction and restart.
3. Run the watcher and triage suites, check integration with #5065 separately and document the recovery limit.

### Review Scope Contract
**Class:** ops-infra

- R1 Silent gaps or replay → rolling windows, duplicate identities, restart, legacy state and overflow tests.
- R2 Misrouting or duplicate effects → ordered retries, disambiguation and submitted-brief regression tests.
- R3 Excess work or false progress → call count, shared timeout, batch cap and malformed response tests.
- R4 Privacy and integration → synthetic marker checks, watch exit and combined #5065 regression tests.

**Out of scope** — Live access, deployment, health redesign, arbitrary history paging and unrelated pre-existing defects. No new operational authority.
**Acceptance** — All four risks covered with no unresolved findings on this surface.
