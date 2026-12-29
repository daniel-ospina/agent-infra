<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5064#issuecomment-8175843977 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
### Scope + Plan — #5064

1. **Confirmed problem** — Four synthetic timeouts with successful polls all yielded healthy results. High confidence. A separate persisted failure already invalidating health would refute the diagnosis.
2. **Alternatives considered** — Replacing poll success with a failure obscures which step worked. Inferring success from a cursor misses failed attempts after a good read. Track the latest inbox result separately in existing atomic state under the watcher lock.
3. **Complexity + domains** — Standard, category A. Python CLI and Mac relay operations.
4. **Integration Surface Map** — Exercise state through watch, poll, restart and health CLI with fake T3 and isolated receipt fixtures. Cover retries in the existing synthetic delivery suite.
5. **Research** — [Reproduction and sources](https://github.com/daniel-ospina/agent-infra/issues/5064#issuecomment-8175843977) support checking configured dependencies separately.

### Wiring

| Surface | Behavior and consumers |
| --- | --- |
| Scheduled watch and reconciliation | launchd runs watch every 60 seconds. Mark configured intake unmeasured with the poll before starting the read. Record its result under lock after reloading state so nested reply reconciliation and cursor changes survive. Busy and platform skips never refresh evidence. |
| T3 inbox | Validate the show result before baselining or moving the cursor. Keep the 50-message read and 15-second timeout. Limit failure diagnostics to safe categories and return codes. Preserve submitted-brief, retry, ordering and last-open guards. |
| Health | Resolve configuration with the watcher rules and respect persisted evidence across separate invocations. Require a fresh poll and, when configured, a fresh successful read for that inbox. Poll and direct reply cannot clear or refresh intake. Keep a no-inbox mode and document the exit behavior in headed-cloud-lanes. |

### Implementation steps

1. Reproduce false health in a test and check failure across poll and restart, then successful recovery.
2. Persist intake independently. Exercise stale, missing, invalid, interrupted, reconfigured and disabled inboxes plus poll abstention.
3. Check redaction, bounded calls, cursor stability and exactly-once retry. Re-run watcher tests including #5055.

### Review Scope Contract
**Class:** ops-infra

- R1 False healthy or stuck failure → timeout, poll-only masking, restart, interrupted intake, stale and recovered measurements.
- R2 Configuration or poll regressions → missing and changed inbox evidence, no-inbox mode, busy skips and stale or abstained poll controls.
- R3 Disclosure or unbounded retry → synthetic diagnostics, malformed responses and per-tick call count plus timeout assertions.
- R4 Lost or duplicated reply → cursor snapshots and existing retry, ordering, routing, deduplication and pin tests.

**Out of scope** — Live diagnosis, changes to deployment, cadence, timeout, transport or owner approval rules.
**Acceptance** — Each risk has a falsifiable passing check, with no open findings on the changed behavior.

**Rounds:** 1 (verifiers: 1, class: ops-infra)
