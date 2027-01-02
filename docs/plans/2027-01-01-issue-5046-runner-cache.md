---
title: Protect active runner caches before ownership remediation
type: engineering
domain: capability
doc_status: live
subjects.team: organisation-design-team
created: 2027-01-01
aboutSubjects: organisation-design-team
aboutObjects: issue-5046, issue-4944, runner-cache, disk-reaper
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5046#issuecomment-8291732950 -->
# Protect active runner caches

<!-- issue-scoping: merged scope+plan -->
### Scope + Plan — #5046

1. **Confirmed problem** — High confidence. The versioned worker in #5046 evades the literal path at scripts/reap-runner-cache.sh:773 (fd1d180bf). The fallback at lines 739–755 can read inaccessible work as empty. If the service cannot see an active worker in wide all-user output, block rollout.
2. **Alternatives** — Resolving only today's bin link misses old workers. A global busy flag blocks cleanup of independent idle slots. Attribute by exact installation and defer on uncertainty.
3. **Complexity and domains** — Standard task covering shell, provisioning and operations. No host changes.
4. **Integration Surface Map** — Exercise the cache owner under pressure with disposable files, the entry point with an unwritable log, and the adapter with a fixture pool.
5. **Research** — [Process selection and managed cache safety](https://github.com/daniel-ospina/agent-infra/issues/5046#issuecomment-8291732950). The ownership evidence is in #4944.

### Wiring

| Caller | Boundary | Check |
|---|---|---|
| Linux timers and hourly launchd (templates/launchd/reaper/com.eldato.disk-reaper.plist:102–103,147–148, no extra pressure timer per scripts/install-disk-reaper-timer.sh:1462) | templates/systemd/eldato-disk-reaper-cache.service:47,58 and eldato-disk-reaper.service:18,63 | Verify loaded account and delegate after deployment |
| Cache owner | install_live, sweep_install, any_live_now, sweep_shared, reap_one and prune_walk | Run scripts/reap-runner-cache.test.sh with mutations |
| Size trigger | scripts/disk-reaper.sh:1550,4268–4291 | Exercise default log handling in scripts/disk-reaper.test.sh |
| Autoscaler | tools/install-ci-runner-x64.sh delegates to the pool | Verify existing and new slots in tests/install-ci-runner-x64/run.sh |

Discover every invocation matching `^[[:space:]]*(reap_one|atomic_free)[[:space:]]` in scripts/reap-runner-cache.sh. Compare the complete sorted call list against the six classified sites at fd1d180bf. Fail on empty, missing, duplicate or additional rows. Inject an unclassified invocation as a negative control. The four reap_one callers (cache, scratch, diag and shared-cache) and its atomic_free require proven idle at selection and refresh. Only prune_walk may call atomic_free on bounded live entries. Unknown installs cannot enter the prune. Check aged scratch and both aged and newest diagnostic survival, explicit unknown results at selection and refresh, and the live cap independently.

### Implementation steps

First reproduce the false idle under an all-user ps fixture, fix both observations and prove an idle neighbor can recover. Preserve uv roots. Then refuse mismatched provisioning, handle the default log as the service user and document the separate, gated cutover. Run scripts/disk-reaper-classes.test.sh and the suites above.

### Plan review log

1. Added zero-install protection and separate launchd and VM verification.
2. Added removal-site inventory and negative control, diagnostic and unknown assertions and the hourly plist source.

3. Explicitly include the deleted executable during an update at both observations. Escalated at the plan limit. Verify this required scenario in the test and code reviews.

**Rounds:** 3 (verifiers: 1, class: ops-infra)

### Review Scope Contract
**Class:** ops-infra

**Risk surface**
- R1 A live worker loses its cache or scratch → versioned, old (including `bin.2.330.0/Runner.Worker (deleted)` at selection and refresh while bin points to 2.338.2), DLL and cross-account fixtures, initial and late starts, mutation back to literal matching.
- R2 Unknown consumers authorize local or shared removal → malformed census, unreadable work and unmatched worker cases before and during removal. Require every shared consumer idle twice. Exercise explicit and derived roots and a populated explicit root on a host without runners. Removing the population gate must fail the no-runner test.
- R3 Cleanup stalls or damages uv → idle neighbor, repeat pass, live cap and uv preservation fixtures.
- R4 Installer accepts a mismatched owner or a root-owned default log blocks status → refusal and log write tests.
- R5 Premature ownership changes → runbook requires merged artifact identity, active schedule, observed worker and drain before a separate cutover. Check both Linux schedules and hourly launchd separately on each host and runner VM, repeating after reapply and restart.

**Threat classes** (not adversarial).
**Out of scope** Host mutation, fleet deployment, concurrent job exclusion beyond a final process observation, unrelated defects and style preferences.
**Acceptance** Each risk has its stated check. Fleet measurements remain gated on deployment.
