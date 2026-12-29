<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5041#issuecomment-8165219647 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
# Verify prior decisions in Tortoise (#5041)
Path: decided-ruling (Tortoise decision 1a2be97cd35-ba904a8caaab)

Verify asserted prior authority against the hosted decision graph at triage and again before submission. Require a live concluded decision, selected option, current supporting Point and a relevant assessment of assumptions and contrary evidence. Bind the receipt to the same references. Reject unsupported claims without surfacing or losing safety holds. Keep the pending decision ID separate. Align the shared template, research and dispatch guidance, regenerating only the hub.

### Wiring
| Input | Consumer | Check |
|---|---|---|
| owner_question schema | server.py → question_triage.py | conflict, approval, direct submit, revisit and receipt |
| Tortoise decision view | triage and submit_brief | selected role, directed support and contrary evidence, lifecycle and completeness |
| Shared template and dispatch block | materializer, lane brief, skills | byte parity, idempotence |

### Review Scope Contract
**Class:** gate-enforcement
- R1 False authority → offline graph fixtures with stale, wrong, missing and opposing evidence.
- R2 Lost holds or bypass → direct, receipt, degraded and guarded routing tests.
- R3 Guidance drift → parity suite and hub materialization.
**Threat classes** T1 fabricated or unrelated graph authority, T2 stale/incomplete evidence, T3 route or receipt substitution.
**Out of scope** provider delivery hooks, consumer sync, graph repair, general natural-language understanding and unrelated gates.
**Acceptance** All declared tests pass and a fresh reviewer confirms coverage.
