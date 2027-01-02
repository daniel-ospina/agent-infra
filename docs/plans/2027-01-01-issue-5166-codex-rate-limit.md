---
title: Check Codex quota before OAuth lane dispatch
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2027-01-01
aboutObjects: agent-infra, issue-5166
---

<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5166#issuecomment-8291739816 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
### Scope + Plan — #5166

**Confirmed problem** — High confidence. Authentication can succeed without available quota. If login guaranteed spare quota, the original preflight and dispatch paths would already reject a logged-in stub with an exhausted window. [Research](https://github.com/daniel-ospina/agent-infra/issues/5166#issuecomment-8291739816) covers both paths and the wire format.

**Alternatives considered** — Live execution consumes quota. Replaying provider errors alone misses recovery. Share one bounded stdlib reader and atomic state transitions across both OAuth callers. Use HOME for the login account and an explicit state override for isolated instances. Keep API balances separate. Standard complexity across architecture and configuration.

### Wiring
| Producer | Consumer | Integration check |
| --- | --- | --- |
| Codex stdio | Fleet CLI and per-user latch | Fake app-server unit suite exercises probe, sync, status, clear and latch. |
| Fleet sync | Cell preflight and spawn gate | Check the refusal fields, reset remedy and absence of an exec call. |
| Fleet sync | T3 eligibility | Verify nullable quota fields and authentication independently. |
| Bootstrap fleet_tools | Cell installation | Test single-line registration and farm parity. |

**Implementation steps** — Test the RPC and state machine, then wire both login paths and test with stub binaries. Inspect the two harness scripts for every login and exec call. Run setup parity and verify the farm list still parses. On unknown quota, keep existing behavior. A valid reading below 100% clears the automatic quota hold. The [separate account permission field](https://github.com/openai/codex/blob/main/codex-rs/app-server-protocol/schema/typescript/v2/GetAccountRateLimitsResponse.ts) does not change the percentage threshold or establish call capability.

**Rounds:** 1 (verifiers: 1, class: ops-infra)

### Review Scope Contract
**Class:** ops-infra

- R1 Incorrect quota or leaked process → exercise ordered RPC, both windows, missing and malformed data, partial reads, deadlines and reaping with a fake executable.
- R2 Stale errors or lost holds → replay historical errors at and below the success and clear watermarks, recover, then re-exhaust. Check manual holds and unrelated state.
- R3 Wrong eligibility or paid call → test OAuth exhaustion before execution (exit 3) and headed refusal (exit 78), healthy and unknown readings, skip and API-key routes.
- R4 Missing deployment → check the one-line farm list, setup parity and the spawn remedy.

**Threat classes** (not adversarial). **Out of scope** API balance handling, private routing and unrelated launch modes. **Acceptance** All four suites pass and each risk has direct evidence.
