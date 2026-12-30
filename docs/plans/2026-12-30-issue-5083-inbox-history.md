---
title: "Verify sparse Mac inbox history across bounded T3 reads"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-30
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-5083, owner-question-watch
---

<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5083#issuecomment-8209642232 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
# Sparse inbox history implementation plan for #5083

**Retrospective recovery, 2026-12-30.** This records the scope of [PR #5087](https://github.com/daniel-ospina/agent-infra/pull/5087) after implementation at `55942792f2effa3bd3d75477a2f561a001c3c275`. [Compliance](https://github.com/daniel-ospina/agent-infra/actions/runs/52679858646/job/163031055889) found no separate scope comment, plan or current-head review. This plan supplements the original research. It cannot establish pre-code completion or substitute for harness review.

**Goal** — Resume intake in order from a proven checkpoint while keeping uncertain intake visibly failed.

**Confirmed problem (high confidence in the fixture).** Polling receipts can succeed while the latest CLI window cannot place the previous reply boundary. At [a79434064, lines 1738–1745](https://github.com/daniel-ospina/agent-infra/blob/a79434064/tools/fleet/owner_question_watch.py#L1738-L1745), the watcher avoids breaking ties with streaming assistant text. [Lines 1858–1863](https://github.com/daniel-ospina/agent-infra/blob/a79434064/tools/fleet/owner_question_watch.py#L1858-L1863) reject both multiple placements and a potentially displaced ID-less checkpoint. In the reproduction, 1,127 more activity items include only 132 messages. Six placements in the same run survive normalization. The 500-row checkpoint stays fixed.

**FALSIFIER:** If the original latest-only reader uniquely placed that checkpoint and resumed in order on the same fixture, the case for a separate position read would fail. The fixture asserts the gap before injecting the reader.

**Alternatives considered** — A longer timeout cannot distinguish equal placements. Choosing the last match or resetting the cursor can skip replies. Use the old activity count to verify the CLI tail, then reread one known boundary on every forward page. Keep the CLI path for ordinary intake.

**Complexity + domains** — Standard task, complicated diagnosis, category A risk of silent loss. Python, T3 message history, local state and macOS launchd. Team organisation-design-team. No change to the routing agreement in [owner-question operations](../ops/owner-question.md).

### Integration Surface Map

| Boundary | Failure to detect | Test layer |
| --- | --- | --- |
| CLI checkpoint to T3 messages | Misplaced cut or a skipped first reply | Isolated fake CLI and exclusive-position service |
| Page to saved cursor to restarted watcher | Lost suffix, duplicate or impossible continuation | File-backed Python integration tests with changed pages |
| Inbox to submitted brief and reply transport | Agent text, stale address, withdrawn or out-of-order answer | Synthetic entries and recorded send attempts |
| launchd environment to reader, watch log and health | Missing access, leaked text or a healthy poll masking failed intake | Isolated home, mocked MCP, watch and health tests. Scheduler capability remains a rollout gate |

### Research

[Original findings at 04:17 UTC](https://github.com/daniel-ospina/agent-infra/issues/5083#issuecomment-8209642232) identify the CLI ceiling and the position contract. That outline lacked a separate scope, quoted evidence, explicit falsifier and raw notes. The following checks are retrospective. Source lines below refer to 55942792f unless a different revision is given.

- **2026-12-30, internal.** `scripts/test_owner_question_watch.py:2426` reads `assert b.tick()["error"] == "inbox history gap" and b.cursor() == cursor`. Lines 2419–2424 set up the saturated checkpoint and six placements. [The earlier runbook](../ops/headed-cloud-lanes.md#L205-L219) describes the #5066/#5068 CLI limit.
- **2026-12-30, internal.** `tools/fleet/owner_question_watch.py:1698` reads `prefix, previous, has_newer = fetch(n, beforePosition=previous)`. Line 1736 reads `rows, count, more = fetch(INBOX_MESSAGES_LIMIT + 1, afterPosition=pos - 1)`. The fake service uses strict inequalities at `scripts/test_owner_question_watch.py:2449–2451`. These are assumptions to verify against the scheduled reader.
- **2026-12-30, external.** Search tool: direct web fetch via web.open, rung 3 by assignment, 3 attempted / 3 returned. [Kafka manual offsets](https://kafka.apache.org/41/javadoc/org/apache/kafka/clients/consumer/KafkaConsumer.html#manual-offset-control) illustrate committing processed progress. [MCP transports](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports) describe the HTTP client boundary. [Python timeouts](https://docs.python.org/3/library/subprocess.html#subprocess.run) explain why a process timeout alone cannot prove a total wall-clock bound. None specifies T3 page semantics.
- **Decision check.** Hosted WorkItem `1a2c5259cd4-8f6684c2c101` links reproduction `1a2c52ea0bf-7575e36a0a59` and workflow `1a294e96eda-1024b2c55163`. Event `1a294e94198-1c6a5c82d098` has an end time and selected that workflow but still says pending. Its linked evidence of unavailable MCP access supports visible degradation. No superseding paging instruction surfaced on those links. This is no authorization to change access.
- **Gaps.** The [04:35 UTC report](https://github.com/daniel-ospina/agent-infra/issues/5083#issuecomment-8210019488) found neither MCP setting available to the scheduled Mac job. No live loss, recovery or latency cause is established. The earlier review concerns about scheduled access, exclusive bounds and withdrawal are addressed below. The original reviewer transcript was unavailable for independent verification.

### Wiring

Watcher lines refer to [tools/fleet/owner_question_watch.py](../../tools/fleet/owner_question_watch.py).

| Producer or caller | Consumer and effect |
| --- | --- |
| [launchd template](../../templates/launchd/com.eldato.owner-question-watch.plist#L24-L28) → CLI (2653–2677) | `watch` reconciles under lock and calls `ingest_inbox_replies` unless polling abstains (2281–2295). Existing post and withdrawal state comes from lines 1297 and 1410. |
| Intake (1842–1864) → `_history_reader` (1626–1640) | A saved timeline requires a reader. CLI recovery can bridge only with a through key, known count, zero remaining, no retry routes and a saturated minimum or recorded gap. Otherwise retain CLI verification. Injected tests replace the call. Production uses the environment pair, or trusted file only for default state and both variables absent. |
| Intake → `_history_page` (1642–1771) → [question_triage._t3_mcp_tool_call](../../mcp-servers/orchestrator/question_triage.py#L3058-L3070) via the reader | Share the default 15-second budget (93, 1644) across up to two reads on transition, one thereafter. Check 1–3 prior messages against the overlap and unique through key. Recheck the boundary and at most 50 later messages (79, 1736). Validate thread, IDs, order, text completeness, continuation and pending suffix before routing. |
| Verified rows → `_match_reply_target` → `reply` or existing clarification (2080–2226) | Check post visibility and human origin (1682–1688). Below the initial native count require a leading exact receipt reference and answer text (2150–2158). Keep ordinary matching for fresh replies. Stop at a retry and compare the route before resending. |
| Intake → persisted state → next tick (1714–1732, 2235–2266) | Save processed boundary, recent IDs, pending identities and user hashes (884–887, 1750–1751, 2269–2270). Carry the first observed withdrawal cutoff across short pages (2166–2172, 2252–2262). A missing reader after transition fails without a CLI reset. |
| `watch` → log and `last_inbox` → `_inbox_status` and health (2294–2305, 2329, 2490–2505, 2525–2549) | Count unaddressed history without logging its text. Incomplete intake keeps health failed even if the poll succeeded. |

### Implementation and test mapping

All tasks describe the existing Python diff. **Files for each task** — implementation in `tools/fleet/owner_question_watch.py`, tests in `scripts/test_owner_question_watch.py`. Test names below omit the common `test_5083_` prefix.

1. **Intent — restore continuity.** Verify the old tail, then page by stable identity. **Acceptance** — `sparse_history_recovers_only_ordered_human_answers` (2470) completes in three ticks and an idle tick sends nothing. `beyond_cli_window_with_restart_and_deadline` (2667) drains 632 messages in 13 processing ticks after an expired attempt.
2. **Intent — reject damaged history.** Check overlap, IDs, suffix and continuation before dispatch. **Acceptance** — `unverified_page_has_no_effects` (2491), `observed_backlog_cannot_disappear` (2690) and `promise_past_last_position_cannot_commit` (2746) reject damage without advancing the checkpoint.
3. **Intent — preserve answer order and recipient.** Filter provenance and addresses, check visibility, retain retries and withdrawal cutoffs. **Acceptance** — `history_requires_exact_receipt` (2728), `early_reply_before_later_page_post` (2651), `failed_send_blocks_later_replies` (2534) and `short_pages_withdrawal_and_steady_reply` (2565) reject unsafe routing and allow the fresh reply.
4. **Intent — preserve operational limits.** Restrict configuration fallback to reads and report incomplete intake. **Acceptance** — `default_config_only_reads_with_one_deadline` (2596) checks shared deadline and unavailable organizer. The short-page test checks failed status and redaction. `test_5064_timeout_poll_restart_and_recovery` (2253) checks health.

### Outstanding proof from PLAN-VERIFY

Round 1 found that task 2 damages the old cut or later rows (2497–2528, 2647), and task 3 varies the receipt token (2727–2732). Neither isolates these two refusals. The following are **required checks still to prove**, outside this documentation patch.

- **R1** — Return a copy of the first forward row with only its itemId changed, retaining a valid addressed reply behind it. Require failed intake, unchanged cursor and zero sends. Removing the boundary comparison (1737) must turn that test red. For suffix loss, drop an observed pending row on retry and require the same refusal relative to the prior tick.
- **R2** — With one visible active receipt, separately replay historical `Ref: oq-test` and `context Ref: oq-test accept`. Require zero sends and an unaddressed count for each. Use `Ref: oq-test accept` as the positive control. Dropping the answer requirement or switching from [match to search](https://docs.python.org/3/library/re.html#search-vs-match) at 2153 must fail the respective assertion. The fallback matcher accepts an active ID anywhere (915–920). This extra Python reference was checked during round 1 repair by direct fetch (rung 3, 1 attempted / 1 returned).

### Operational precondition and verification

Local verification transcript, 55942792f, 2026-12-30 UTC. The fixture isolates HOME and removes connection settings (54–70). Lines 2425–2426 assert failed CLI intake and an intact cursor. Lines 2479–2483 check the third mock-connected tick and idle read. These runs do not exercise launchd.

```sh
# Run once with each filter below, repeating the sparse case three times.
env -i PATH="$PATH" HOME="$PWD" PYTHONPATH="$(python3 -m site --user-site)" PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -q -p no:cacheprovider scripts/test_owner_question_watch.py -k "$filter"
```

```text
filter=test_5083_sparse_history_recovers_only_ordered_human_answers
1 passed, 185 deselected in 0.27s
1 passed, 185 deselected in 0.26s
1 passed, 185 deselected in 0.26s
filter='test_5083 or test_5064'
49 passed, 137 deselected in 0.71s
```

The fixture stubs reply (2460). Production sends before recording delivery (2424–2437). A send cannot be undone. Do not infer exactly-once delivery after a crash between those steps. Reconcile any uncertain send before replay.

Before any rollout, the Mac operator must verify an already authorized history reader in the scheduled environment with synthetic data and isolated state. Confirm strict bounds, identity, author fields, shortened pages and restart continuity. Replay without the reader and require the gap to preserve the checkpoint. After any separately authorized activation, require fresh successful poll **and** inbox health plus ordered, nonduplicated synthetic deliveries before declaring recovery. If capability is absent or results disagree, hold rollout, preserve state and reconcile through the operator. Never reset, rebaseline, borrow interactive credentials, expand permissions or assume older code can consume a native cursor. Keep #5088 origin delivery and all pinning, notification and deployment changes separate.

### Review Scope Contract
**Class:** ops-infra

- R1 — Silent skip or replay. Require the forward-boundary check above in addition to the disappearing-backlog and continuation checks in task 2. Task 1 checks progress and idle deduplication.
- R2 — Wrong recipient or order. Dropping the exact address, visible post, retry or withdrawal guard must violate the two address checks above or task 3's send sequence or cutoff assertions.
- R3 — Excess work, disclosure or false health. Separate deadlines, committing after expiry, logging unrelated chat or marking partial intake healthy must fail tasks 1 and 4.
- R4 — Access expansion or unavailable reader. Allowing custom-state fallback or organizer access must fail task 4. The offline case in task 3 must preserve the native cursor. Scheduled capability remains unverified.

**Out of scope** — Unrelated defects, style preferences, alternate architectures and incidental fixture shape. Any regression caused by this change or defeating its purpose remains blocking.

**Acceptance** — Require evidence for R1–R4 and no unresolved risk on that surface. Formal code review and refusal mutation evidence belong to PROVE. This retrospective plan does not attest either or clear the operational hold.
