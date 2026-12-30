---
title: Verify T3 objective completion
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-28
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-5042, t3-completion
---

<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5042#issuecomment-8165233100 -->
# Verify the objective before reporting success

**Team** organisation-design-team · **Issue** #5042 · **Complexity** standard, one delivery boundary

A T3 turn can finish while the requested outcome remains unmet. At 9a853096 the launcher's status maps idle to completed (scripts/orchestrator-harness/t3-lane-dispatch.sh:798–799), launch copies the wait reply (1200), and send hands off to T3 (864–869). The existing preamble (1071) advises against early settlement without validating the reply. Confidence is high. A pre-existing check of current full-scope proof in these paths would falsify the diagnosis. [Research](https://github.com/daniel-ospina/agent-infra/issues/5042#issuecomment-8165233100).

A prompt alone cannot withhold a raw CLI success. A Stop hook alone cannot retract streamed text. Use one worker-invoked check before drafting success, plus a guard on the two managed wait paths. Native T3 streaming outside those paths remains provider-owned.

### Wiring
| Producer | Consumer | Check |
|---|---|---|
| Shared instructions and headed preamble | Worker before final reply or settlement | Run the check only for proposed completion. Continue only authorized gaps. |
| Local T3 thread show, receipt store, repository | scripts/t3_completion.py | Snapshot original request and all follow-ups, inspect native pending state and open receipts read-only. An independent read-only Codex verifier checks the effective scope, dependencies and each target against repository evidence. Require exact artifact citations, recheck scope, HEAD, native pending state and canonical receipts after review and again before wait delivery. Missing capability means unknown. |
| Worker check | T3 final reply | Return one concise outcome with verified evidence per objective revision, or concrete gaps. No send, approval, or settlement side effects. |
| T3 launch and send wait output | Launcher caller | Withhold unverified success, preserve waiting and failure. Report turn status separately. |
| Launcher --status | cell-dispatch-recv.sh:2330–2332 | Keep JSON status for receiver transport accounting, add explicit objective status unknown without verified evidence, label the human display as turn status. |
| Optional separate Codex Stop hook | Worker | Request one correction for unsupported terminal claims. Never re-ask or grant a decision. No hook installation during tests. |

Write synthetic replays first, implement the check, then connect both CLI paths and shared guidance. Run the launcher suite and isolated Python fixtures with fake T3 and verifier processes, real Git, local receipts and a bare Git canonical receipt store.

### Review Scope Contract
**Class:** gate-enforcement
- R1 Wrong objective or step mistaken for success → partial, missing citation, unresolved dependency and scope-change replays.
- R2 Unknown evidence or open question treated as clear → unreadable source, pending request, mid-review gate, remote-only open gate and unreadable remote with empty cache replays.
- R3 Repeated messages or a continuation loop → repeated check and Stop replay.
- R4 Raw wait result bypasses check → launcher and send wait replays, waiting control and idle status without proof.
**Threat classes** T1 stale or incomplete evidence, T2 unavailable dependencies and approvals, T3 replay and duplicate output, T4 unmanaged worker text on the managed CLI.
**Out of scope** Host compromise, deliberate modification of private state, T3 rendering before provider Stop, PR closure policy, other providers' hooks and owner-question mutation.
**Acceptance** Each risk has a falsifiable test and no known open in-scope defect.
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

## Long histories and terminal status (2026-12-30)

The [1,000-message refusal](https://github.com/daniel-ospina/agent-infra/issues/5042#issuecomment-8173058026) exposed a latest-window limit. With local T3 MCP configured, the verifier walks activity from position zero, follows split input text, and compares the latest state before and after the walk. It refuses inconsistent positions, mixed histories and unstable pages. A walk has a 45-second, 512-call and 10,000-item bound. The original delegation stays in scope. Subsequent agent posts provide dependency context. Only attributed human revisions can waive earlier requirements.

Without MCP, T3 0.1.16 internally pages the requested CLI window. Its projected inputs lack author metadata. They can introduce constraints but cannot prove permission or remove an earlier requirement. The verifier refuses ambiguous truncation, including a 1,000-message result with additional unaccounted items. When the worker had MCP access, the CLI can reuse its verified attribution record only for the same project, thread creation, run and ordered digest of every input role, run and text. The record contains identifiers and author metadata without message bodies. Goal-only changes cannot issue another success.

Workers may supply repeated `--workflow-run ID` and `--goal-id ID` options to `check`. Supply the full set together. The private state retains these references for the checkout, scope and commit. Each check, wait and status read fetches the named GitHub Actions runs again. An exact attempt on the current commit proves only that run succeeded. Goal references are unverified Tortoise provenance. Other operational claims without independent evidence remain gaps.

The launch record captures the original project, creation time and run. Managed `--status` reads current evidence for an inactive thread and matches the last assistant reply without consuming delivery. Transport status remains separate. Legacy records and unavailable evidence remain unverified. [#5085](https://github.com/daniel-ospina/agent-infra/issues/5085) owns conditional actions at the terminal transition, including the guard against answering a question that opens between inspection and a send. Status polling never sends, settles or changes visibility.
