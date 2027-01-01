---
title: Recover remote issue dispatch receipts
type: engineering
domain: capability
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-31
aboutSubjects: organisation-design-team
aboutObjects: cell-remote-dispatch, dispatch-merge, remote-dispatch, receipt-recovery
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5124#issuecomment-8267846530 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

# Recover remote issue dispatch receipts

> **For Pi:** Use `executing-plans` after independent plan verification.

**Goal:** Count successful remote starts when the launch connection drops, without starting another copy.

**Team:** organisation-design-team

**Status:** PLAN-VERIFY clean — ready for execution

**Scope:** [WI-2](https://github.com/daniel-ospina/agent-infra/issues/5124#issuecomment-8267861055)

**Contradiction test:** Coordinator verified in `Agent Infra` graph `g_21f41bcd658a4886b6f4ba7939` that Decision `1a2ce5a494a-5f646c65d2ff` (`eventStatus=completed`, `T0` source `src_1a2ce5a1285-a33034c37f0c`) selects `core:rule` `1a2ce5c27dd-dc9a4b1e5397` and supports Goal `1a2ce5a374c-4064ebda4864`; WorkItem `1a2ce5b6845-29d3a38562ea` is wired to Program `1a2ce5a60e1-f1b42ff70ae9`. Zero contradicting or superseding decisions exist in the Agent Infra or historical product graph for receipt durability or `dm_exit=ABSENT` recovery. No Tortoise writes or default-graph access are performed by this lane.

**Architecture:** Keep the controller's existing recount contract. Give each remote issue-batch attempt a controller-generated unique ID and a private JSON receipt under the selected cell's `$O/state/crd-dispatch-receipts/`. Launch work is detached from the caller's command and output stream, and confirmed starts are published atomically before chain launch and the stagger sleep. The controller accepts a complete reply only when a final result marker validates, otherwise it polls only that attempt on the same cell within a bounded deadline. Validated full-reply and recovered results pass through one reconciliation function. Only a final positive pre-start refusal permits failover to another cell; uncertainty keeps claims and ledger rows. The precise cause of the live transport rc 1 remains unverified; the fix addresses the measured receipt-loss and descriptor paths and makes progress durable if transport still fails.

### Implementation design

- **Attempt identity and receipt:** `crd_dispatch_issues` generates a UUID attempt ID (validated filename-safe `[A-Za-z0-9._-]+`, never `/` or `..`) and forwards it with the ordered batch and slug. The remote wrapper creates `$CELL_O/state/crd-dispatch-receipts` (mode 0700) before its pre-exec checks, initializes a `pre-exec` record, and writes `{version:1, attempt, repo:<slug>, batch, stage, dm_ran, dm_exit?, started, dropped, writer, updated_at}` to `$CELL_O/state/crd-dispatch-receipts/<attempt>.json` by temp file in the same directory, `chmod 0600`, then `os.replace`. Stages are `pre-exec`, `running`, and `final`; `writer` is `wrapper` or `dispatch-merge`. Pre-exec refusals finalize as `stage=final, dm_ran=0, dm_exit=97, started=[], dropped=[]`; `dispatch-merge.sh` writes `writer=dispatch-merge`, `stage=running`, `dm_ran=1`, and the current `started` list immediately after each successful lane `wt_spawn`, before `wt_spawn chain-*` and before `sleep`. The wrapper writes the final record after dispatch-merge returns, taking `started` from matching `dispatch-merge` progress when present (else the legacy `$O/.dispatched-ids` fallback, filtered to the ordered batch) and `dropped` from the existing remote `dispatched.txt` delta. Standalone `dispatch-merge.sh` behavior is unchanged when the receipt env is unset.
- **Descriptor isolation:** `_crd_exec_b64` decodes the script into a mode-0600 temp file and runs Bash as a subprocess with the controller's `</dev/null` stdin instead of piping script text to Bash's stdin; it removes the temp file after the subprocess exits (and via trap handling where available), so a blackholed probe cannot accumulate temp files. The wrapper runs dispatch-merge with `</dev/null >> "$DISPATCH_LOG" 2>&1`, then prints the captured log (a failed `cat` must not suppress the final receipt marker). No child inherits the cmux command stream or output descriptor.
- **Reply and recovery validation:** The wrapper appends a base64-encoded final receipt and `CRD_DM_DONE=1` last; the controller parses markers from the tail / last occurrence so lane logs cannot spoof completion. The controller validates the result only with the done marker; missing/truncated/partial replies trigger a bounded same-cell read of the attempt receipt (`CRD_RECEIPT_TIMEOUT`, `CRD_RECEIPT_POLL`, `CRD_RECEIPT_CMD_TIMEOUT`). Validation requires exact version=1, filename-safe exact attempt, exact repo slug, exact ordered batch, allowed stage, integer `dm_ran` constrained to `0|1`, `writer` in `{wrapper,dispatch-merge}`, ordered unique `started` subset, unique `dropped` subset, and disjoint `started`/`dropped`, plus cross-field invariants: `stage=pre-exec` requires `dm_ran=0`, empty `started`/`dropped`, no `dm_exit`; `stage=running` requires `dm_ran=1`, empty `dropped`, no `dm_exit`; `stage=final, dm_ran=0` requires `dm_exit=97` and empty `started`/`dropped`; `stage=final, dm_ran=1` requires integer `dm_exit`, and terminal codes 3/72/78 require empty `started`. Any inconsistent receipt is invalid/ambiguous.
- **Reconciliation:** Only `stage=final, dm_ran=0, dm_exit=97, started=[], dropped=[]` is a positive pre-start refusal and the only failover signal; it tries the next eligible cell. A valid `stage=final, dm_ran=1` passes to one reconciliation path: codes 3/72/78 release/drop/remove and return the exact code; codes 0/1 atomically publish `.dispatched-ids` (including a proven empty final) and mirror dropped rows; unknown exits keep claims/rows, publish proven started IDs only when non-empty, and return nonzero. Every non-final valid receipt (`pre-exec` or `running`) polls bounded; at timeout it keeps claims/rows with no failover/release and returns nonzero, publishing only non-empty `started` from `running`. No valid receipt and no explicit positive pre-start refusal is ambiguous, keeps ownership, and returns nonzero.
- **Compatibility:** Existing sentinel lines remain for logs/tests; control decisions read only the validated final receipt. Legacy/stub dispatch-merge fixtures without progress still recover on a complete reply via the `.dispatched-ids` fallback. Production cells get `dispatch-merge.sh` from the normal harness deploy; a dropped reply on an un-updated cell remains ambiguous and safe.

### Integration Surface Map

| Boundary | Flow | Layer | Failure to detect |
| --- | --- | --- | --- |
| Controller and cmux | Launch once, query same VM by attempt ID | Shell integration | Blank, partial or delayed replies trigger another launch |
| Remote shell and dispatcher | Isolate stdin and logs, persist each confirmed spawn | Shell integration | Child consumes the wrapper or holds its channel open |
| Dispatcher and state directory | Publish per-attempt progress and final result by same-directory rename | Concurrent integration | Another batch overwrites IDs or an initial empty file looks final |
| Controller and ledger | Validate result before local publication or fenced cleanup | Shell integration | Stale claim, wrong exit, lost ledger row or silent zero count |

Race conditions, skipped calls and conditional guards require direct evidence. Count actual launcher calls on every cell and local fallback. Exercise absent, explicitly empty, one-ID and mixed results. Keep the real Git claim refs out of the test fixture.

### Wiring

| Producer | Consumer | Check |
| --- | --- | --- |
| `orch-loop.sh:10592` | `crd_dispatch_issues` | Forward ordered IDs and claim generations once; recount from `.dispatched-ids` |
| `cell-remote-dispatch.sh` remote wrapper | `dispatch-merge.sh` → `wt_spawn` → headed T3 hook and headless chain | Isolate stdin/stdout, record attempt receipt, count launches |
| `dispatch-merge.sh` progress writer | Same-cell receipt and wrapper final writer | Persist started IDs immediately after each successful lane spawn, before chain and stagger |
| Remote attempt receipt | Controller validation + same-cell bounded recovery | Verify attempt, repo, ordered batch, stage, exit, started/dropped sets |
| Controller reconciliation | `.dispatched-ids`, `dispatched.txt`, `issueclaim-*`, claim release, existing recount | Apply full and recovered final results through one path; preserve claims on uncertainty |

### Verification Plan

Use Bash and Python standard library fixtures. Run from `scripts/orchestrator-harness/`. No UI or database surfaces change. Live fleet verification belongs to #5128.

### Task 1. Reproduce the lost reply

**Intent:** Expose the three observed cut points and the separate stdin failure.

**Acceptance:** A test that simulates a cut reply after a successful stub launch fails on the pre-fix tree because local IDs are absent or fallback launches a second lane; proven pre-start refusal launches nothing.

**Files:** `scripts/orchestrator-harness/cell-remote-dispatch.test.sh`

1. Extend the headed fixture with independent per-cell launch counters and a headless-spawn counter. A second eligible cell is used to detect fallback. Add fake-exec cut modes for reply after startup, after exit, before any output, plus a child that drains stdin. Add a real `dispatch-merge.sh` receipt-publication fixture with stubbed module seams. Add an unreachable/blackholed receipt-probe deadline test with short timeout overrides asserting bounded probe count and retained claims, and update the R3.10 drop/timeout fixtures with short receipt timeouts and launcher-count assertions so they do not wait on the 45-second default or count probe execs as dispatch attempts.
2. Run `bash cell-remote-dispatch.test.sh`. Confirm the new drop tests fail before production edits and that full control still passes.

### Task 2. Publish attempt-specific evidence

**Intent:** Separate the lifetime of the remote dispatcher from the reply stream.

**Acceptance:** A reader can recover confirmed IDs during a delay and the exact terminal status after completion; an early empty progress record never counts as a final empty result.

**Files:** `scripts/orchestrator-harness/dispatch-merge.sh`, `scripts/orchestrator-harness/cell-remote-dispatch.sh`, `scripts/orchestrator-harness/cell-remote-dispatch.test.sh`

1. Add the optional receipt progress writer to `dispatch-merge.sh` (called after each successful lane spawn, before chain spawn and stagger) and the test-only stagger override with default 30 unchanged. Keep standalone behavior unchanged.
2. Add per-attempt receipt initialization, pre-exec refusal finalization, isolated dispatch-merge execution, final merge, and base64 final marker in the remote wrapper. Change `_crd_exec_b64` so the remote script is not on Bash's stdin.
3. Run the remote suite with overlapping attempts, a delayed final result, malformed/corrupt/stale receipts, and a premature running empty record.

### Task 3. Reconcile without replay

**Intent:** Preserve the original claim generation on ambiguous replies.

**Acceptance:** One launch survives each simulated drop; stale results cannot alter another batch; local IDs, ledger, claim records and controller recount agree; removing each refusal/validation guard reddens a named test.

**Files:** `scripts/orchestrator-harness/cell-remote-dispatch.sh`, `scripts/orchestrator-harness/cell-remote-dispatch.test.sh`

1. Implement one result validator and one final-result reconciliation path. Add bounded same-cell recovery with safe handling for final, running, pre-exec, absent, bad, delayed, and unreachable receipts. For mixed batches assert live/unrelated claim files (e.g. `issueclaim-101`, `issueclaim-103`) survive, not only their ledger rows.
2. Verify local IDs, ledger, claim records and recount behavior. Add mutation checks for the receipt validation, failover refusal, confirmation marker, and unknown-exit preservation guards.
3. Run `bash cell-remote-dispatch.test.sh`, `bash repo-target.test.sh`, `bash refresh-scout.test.sh`, `bash product-floor.test.sh`, `bash orch-loop-lock.test.sh`, `bash ci-queue.test.sh`, `bash dispatch-teardown.test.sh`, `bash disk-admission.test.sh`, `bash worker-terminal.test.sh`, `bash controller-state.test.sh`, and affected suites discovered during implementation. Require zero failures before staged verification.

### Review Scope Contract
**Class:** code

- R1 Lost starts or duplicate lanes → all three cuts must count one launch, one ID and zero fallback attempts.
- R2 Wrong attempt or partial data counted → mismatched, corrupt, stale, concurrent and premature empty results must never authorize cleanup or success.
- R3 Incorrect release → mixed batches preserve live claims and unrelated rows. Explicit pre-start failure produces zero launches. Genuine terminal refusals preserve exit codes and fenced cleanup.
- R4 Descriptor leaks or unbounded work → a stdin reader cannot consume the wrapper. Delayed or unreachable receipt probes respect the deadline and retain ambiguous claims.

**Out of scope** — Python receiver discovery (#4717 and #4482), sibling program work and live fleet verification (#5128).

**Acceptance** — Each risk has passing evidence, each refusal guard has a failing mutation, and no blocking review finding remains.
