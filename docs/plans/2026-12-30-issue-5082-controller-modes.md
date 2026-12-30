---
title: Preserve deployed script modes during controller startup
type: engineering
domain: platform
created: 2026-12-30
ownedBy: organisation-design-team
subjects.team: organisation-design-team
aboutSubjects: organisation-design-team
aboutObjects: daniel-ospina/agent-infra, agent-infra#5082
doc_status: draft
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5082#issuecomment-8213780768 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->

# Preserve deployed script modes during controller startup

Owned by organisation-design-team under the [self-healing contract](../ops/self-healing-contract.md#314-deployment-provenance--check-deployed-driftsh-deploy-harnesssh-check-single-sourcesh).

### Scope + Plan — #5082

1. **Confirmed problem** — High confidence. The startup wildcard at `scripts/orchestrator-harness/orch-loop.sh:793` runs before the probe at line 2660 and lock at line 2708 on eab1581af. A restart between copy and comparison can change 0644 to 0755. A required direct program losing executability in a clean deployment would falsify the proposed fix.
2. **Alternatives** — Moving chmod behind the lock still widens modes on holder startup. Ignoring mode changes would hide real drift. Remove the startup chmod and retain installer checks.
3. **Complexity and domains** — Standard task, shell startup and deployment.
4. **Integration Surface Map** — Drive a synthetic runtime with the controller startup code, the real deploy helper and provenance writer. Use the existing shell CI suites for refusal, installer and drift coverage.
5. **Research** — [Evidence on #5082](https://github.com/daniel-ospina/agent-infra/issues/5082#issuecomment-8213780768) covers the ordering, direct versus sourced callers, and the #4003 contract.

### Wiring

| Caller | Behavior under test |
| --- | --- |
| Supervisor or manual controller start | Source worker modules, acquire or refuse the singleton and release only the holder's record. Stop the fixture before dispatch. |
| Monitor using `--check-refresh` | Preserve the seed verdict and skip lock acquisition and permission changes. |
| `deploy-harness.sh --repo` | Interleave a refused start at the first verification comparison after copy. Verify modes before the writer updates both identities. |
| `stall-fix.sh` | Keep the direct dispatcher executable via its Git mode and the existing #4003 checks. |

### Implementation steps

1. Extend the deployment suite with a synthetic Git checkout. Use a synchronous cmp wrapper to run a losing startup during verification. Also drive successful startup and refresh. Show the original mode drift before editing the controller.
2. Remove the wildcard and correct the probe documentation. Re-run the deployment, singleton and executable-bit tests, then review the exact change.

### Review Scope Contract

**Class:** code

- R1 A refused controller changes script permissions or steals ownership. Run a contender during deployment, require exit 75, the same live PID and unchanged modes. Retain the lock suite for exit 74 and reclaim safeguards.
- R2 Startup of a holder or a refresh probe changes modes, or a required dispatcher loses execute permission. Exercise startup through the last line before the cycle, assert acquisition and release, check refresh status and modes, and run install-exec-bit.test.sh.
- R3 Deployment falsely passes or leaves stale identity. Require the exact verified count, source modes, manifest and refreshed legacy payload and commit. Keep the negative mode-drift cases in deploy-harness.test.sh.

**Threat classes** (not adversarial).

**Out of scope** — Live operations, installer policies, unrelated defects, alternate architectures and cosmetic preferences.

**Acceptance** requires evidence for R1–R3 at the reviewed head with no unresolved finding on that surface.
