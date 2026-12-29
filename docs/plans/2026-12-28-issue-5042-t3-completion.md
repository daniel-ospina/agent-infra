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
