---
title: Owner-gate receipt and T3 claim-sync timeout resilience
type: engineering
domain: capability
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-31
aboutSubjects: organisation-design-team
aboutObjects: question_triage.py, t3_claim_sync.py, refresh-candidates.sh
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5125#issuecomment-8267865559 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
# Owner-gate receipt and T3 claim-sync timeout resilience

**Team:** organisation-design-team
**Goal:** Keep `question_triage.py list-open` and `t3_claim_sync` far below their
bounded outer deadlines under host load without weakening `#4993` fail-closed safety.
**Architecture:** Read the canonical receipt store as one fresh wildcard fetch plus a
final complete ref-map comparison inside a shared time budget; keep every existing
validation and error path. Bound the T3 claim publisher's list retry, concurrent
metadata fan-out and total sync budget while preserving incomplete-metadata safety.

### Scope + Plan — #5125

1. **Confirmed problem** — `list-open` spends 4.376 s of a 4.599 s run in three
   `ls-remote` + three `fetch` network operations (`question_triage.py:1817-1890`);
   two consecutive remote reads of the same store can exceed the 30 s outer deadline
   in `refresh-candidates.sh:4325` (reproduced at 30.65 s with 5.05 s/op). T3
   `thread list` has a single 30 s attempt with no transient retry
   (`t3_claim_sync.py:452-459`) and the per-thread `show` fan-out is serial
   (`:887-907`): 48 metadata reads measured 39.05 s serial, 14.75 s at concurrency 3. Falsifier: if a single fresh wildcard
   fetch plus complete final ref-map comparison cannot reproduce every existing
   `scan()` result across movement, archives, tombstones or corrupt data, reject it.
2. **Alternatives considered** — (a) Raise the 30 s ceiling: rejected, hides load
   spikes and still stalls the refresh loop. (b) Local cache as authoritative:
   rejected, fails closed freshness. (c) Fresh local rollout cache: rejected, loses
   cross-box writes. Chosen: one wildcard namespace fetch + complete final ref-map
   comparison inside a 20 s budget (fail closed as `unmeasured` on movement
   exhaustion/timeout), and bounded T3 sync budget with retry-once list recovery,
   3 concurrent `show --messages 0` readers, active threads first, deadline-bounded
   fallbacks that never infer disappearance.
3. **Complexity + domains** — Standard task; runtime code (`question_triage.py`,
   `t3_claim_sync.py`) with fail-closed gate behavior, tests and latency benchmarks.
4. **Integration Surface Map**

| Surface | Failure if wrong | Test layer |
|---|---|---|
| `ReceiptStore._canonical_snapshot` → `scan`, `list_open_receipts`, `lookup_find`, `last_open_guard` | Misses archived/active OPEN hold or reports measured on stale snapshot | Unit: archives, tombstones, ref movement, corrupt/missing refs, offline |
| `list_open_receipts` exit contract 0/3/10 → `refresh-candidates.sh:4281-4425` | Fail-open queueing of paused issue, or false UNMEASURED abort | Unit + existing `refresh-scout.test.sh` #4993 cases |
| `t3_claim_sync._sync_locked` list/show fan-out → claim publisher in `orch-loop.sh` | Unreadable population releases claims; stalled cycle | Unit: list timeout/retry, concurrency bound, show timeout fallback renew/release |
| `question_triage.py` local scan dedup → `list_open_receipts` | Drops local retry/rollout receipt visibility | Unit: retry/local-only/unmeasured cases |

5. **Research** — https://github.com/daniel-ospina/agent-infra/issues/5125#issuecomment-8267865559
   (rung 3 primary docs: Git fetch/cat-file, Python subprocess timeout, AIP-158
   pagination). Contradiction test: coordinator live read-back (2026-12-31 18:20 EST)
   of `Agent Infra` graph `g_21f41bcd658a4886b6f4ba7939`: governing Decision
   `1a2ce5a494a-5f646c65d2ff`, selected rule `1a2ce5c27dd-dc9a4b1e5397`, WorkItem
   `1a2ce5b844b-5aee9ecaab28`; zero superseding/contradicting decisions found for
   hardening these probes while keeping `#4993` fail-closed behavior.
6. **Wiring**

| Owner | Consumer and behavior |
|---|---|
| `_git_fetch_snapshot` (new) | Called by `ReceiptStore._canonical_snapshot`; one wildcard fetch of receipt/tombstone/archive namespaces + final complete `ls-remote` comparison |
| `ReceiptStore._canonical_snapshot` | Feeds `_canonical_all` → `scan()`/`list_open_receipts()`/`lookup_find()`/`last_open_guard()`; preserves tombstone validation, archive coverage, corrupt-JSON fail-closed, retry budget |
| `ReceiptStore._scan_bundle` (new) | Shared one-pass local+remote scan data for `scan()` and `list_open_receipts()`; avoids duplicate `_retry_entries`/`_local_scan_raw` reads while preserving identical local retry/rollout/unmeasured output |
| `t3_claim_sync.read_t3_list/read_t3_show` | Called by `_sync_locked`; `--messages 0`, bounded timeout, retry-once transient list failure, deadline-aware show |
| `t3_claim_sync._sync_locked` | Claims publisher in `orch-loop.sh` background; prioritized active rows, bounded 3-worker metadata fetch, no early row-loop break (cut-off rows behave exactly as `show_failed=True`), show failure renew/release behavior unchanged; `T3_CLAIM_*` internal env knobs (`T3_CLAIM_SYNC_BUDGET_S=25`, `T3_CLAIM_LIST_TIMEOUT_S=10`, `T3_CLAIM_LIST_ATTEMPTS=2`, `T3_CLAIM_SHOW_TIMEOUT_S=8`, `T3_CLAIM_SHOW_WORKERS=3`) documented in module docstring; CLI flags/`--help` and 0/3/10 + sync JSON contracts unchanged |
| `refresh-candidates.sh:4281-4425` | Unchanged outer 30 s refusal including UNMEASURED abort at 4421-4425; verified by existing #4993 refresh tests |

7. **Implementation steps**
   1. Add red regression tests in `test_question_triage.py` and `test_t3_claim_sync.py`:
      archive/tombstone parity, ref-movement retry/exhaustion fail-closed, offline/corrupt
      unmeasured, `_scan_bundle` retry/local-only/unmeasured output parity, op-count
      assertion (exactly 1 wildcard fetch + 1 final `ls-remote` on the no-archive path),
      injected-latency CLI benchmark vs 6-op baseline, list timeout bounded retry, show
      concurrency bound and deadline fallback with stored-claim renew and fenced release,
      plus no-early-break parity for budget-exhausted rows.
   2. Implement `_git_fetch_snapshot` + deadline-bounded `_canonical_snapshot`; add
      `_scan_bundle` to remove duplicate local reads; preserve 0/3/10 contract.
   3. Implement T3 list retry/timeout and concurrent prioritized `show --messages 0`
      with `T3_CLAIM_*` budgets; preserve unreadable-list refusal and show-failure
      renew/release semantics without breaking the row loop (cut-off rows behave
exactly as `show_failed=True`).
   4. Run affected Python suites, `refresh-scout.test.sh`, staged `[VGATE]`
      verification, before/after latency measurement, mutation proof for refusal
      branches, independent review and merge rail.

### Review Scope Contract
**Class:** code
**Risk surface** — what this change can break, each with the check that would catch it:
- R1 Snapshot optimization misses an archived receipt, tombstone or ref movement, or `_scan_bundle` drops local retry/rollout visibility → archive/tombstone/race tests + scan/list-open and retry/local-only/unmeasured parity assertions.
- R2 A timeout, corrupt store or unreadable list fails open (returns NONE/empty as measured) → fail-closed exit-code/error tests and mutation proof.
- R3 T3 metadata timeout or budget exhaustion drops/releases a live claim or infers disappearance → show-failure renew/release tests, unreadable-list fail-closed tests, bounded timeout tests.
- R4 `list-open` does not cut network operations to 2 (1 wildcard fetch + 1 final `ls-remote`) or does not complete in ≤50% of the 4.526 s CLI-inclusive baseline median on the same host/protocol (or still exceeds the 30 s outer deadline under injected latency) → op-count assertion, before/after latency benchmark and injected-latency test (baseline cited in issue comment 8267865559).
**Threat classes** — (not adversarial)
**Out of scope — must NOT be raised:**
- pre-existing defects outside the diff · style/prose preference with no behaviour change
- architectures the plan did not propose · incidental test/fixture shape
- WI-4 priority ordering/pool-filter block changes · WI-5 graph routing
**Acceptance:** every `R<n>` has its named evidence; no open item remains on the declared surface.
