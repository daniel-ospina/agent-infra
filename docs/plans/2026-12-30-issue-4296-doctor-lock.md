<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4296#issuecomment-8212602694 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
# Doctor role exclusion implementation plan

> **For Pi:** Use `executing-plans` to implement this plan task-by-task.

**Goal:** Admit one live doctor per role and recover a dead owner safely.
**Team:** organisation-design-team
**Scope:** Standard task #4296, the doctor part of #4404 row 16 only. Bash 3.2, Linux and Darwin local filesystems.

### Confirmed problem

The [independent-process experiment](https://github.com/daniel-ospina/agent-infra/issues/4296#issuecomment-8212436044)
measured overlap on both fresh and dead-owner paths. I reproduced the [GNU stale deletion](https://github.com/daniel-ospina/agent-infra/issues/4404#issuecomment-8212445230).
Confidence is high. A test-only change leaves both failures. Switching mkdir implementations leaves the stale deletion.

### Research and design

[Research and falsifier](https://github.com/daniel-ospina/agent-infra/issues/4296#issuecomment-8212602694) covers the syscall, descriptor lifetime and baseline evidence.
Reject this design if a competing opener can enter after the helper exits while the shell still holds the descriptor.

**Architecture:** Serialize fresh claim, recovery and release on a persistent per-role sibling guard file,
never renamed or removed. Use native Perl flock on an inherited descriptor scoped to a Bash subshell.
Use nonblocking acquisition and a bounded wait for unlock so a checking contender cannot casually strand the owner.
Return cannot-verify (3) from run_role_pass on guard errors, reserving a successful skip for contention.
On an unlock error, report failure and retain a pending release per role in the loop's memory. Retry that
ownership-checked release before the next pass for that role. A one-shot caller exits, allowing dead-owner recovery. The kernel releases the guard on last close.
Keep the role record for the duration of the pass, with no open guard descriptor passed to role work.
Keep the existing standalone extraction set and PID plus start identity format.

Under the guard, validate the caller and re-read the holder. Only ESRCH or a confirmed different incarnation
with comparable identities proves death. Reject malformed, unreadable or ambiguous data.
Compare numeric proc ticks only with proc ticks. A calendar lstart difference can reflect timezone alone.
For differing calendar identities require independent elapsed-time evidence that the PID started after
the owner file, including the five-second margin used in service_controller_present (doctor lines 2922–2942).
Refuse mixed sources. Keep the 60-second grace for absent owner files and empty legacy reclaim directories.
Validate both timestamps before arithmetic. Never recursively delete lock state.
Publish by same-directory rename, clean failed staging and only a freshly created empty directory on failure.
Unlock only the matching record under the same guard. Assume cooperating updated callers and stable local state.
Old records remain readable. Simultaneous unpatched writers cannot be fenced by a new protocol.

### Integration Surface Map

| Surface | Observable test |
| --- | --- |
| Loop and manual verbs | Full doctor suite, skip and recycled-PID arms |
| Extracted functions | Six independent processes, real identities, bounded ready and hold barriers, checked exits |
| Legacy state | Ancient, recent and unknown ages, dead, live and unreadable identities |
| Platform and cleanup | GNU stale ordering, Ubuntu uutils, failed publication and replacement protection |

### Wiring

| Consumer at a79434064 | Change |
| --- | --- |
| `scripts/orchestrator-harness/cloud-cell-doctor.sh:3594,3606,3609` | Handle guard errors and retry pending release in run_role_pass |
| Same file lines 3021, 3645–3647 | Test nested reap error propagation and persistent owner retry |
| Same file lines 577–659, 664 and 876 | Guard lock_claim and reclaim_lock using mtime_epoch and pid_ident |
| `scripts/orchestrator-harness/cloud-cell-doctor.test.sh:1938,2537` | Exercise standalone extraction and preserve the positional-argument audit |

### Implementation steps

1. Replace the counting fixture with held independent contenders. Require all results and one live winner.
   Demonstrate a broken control and reproduce stale recovery before the fix.
2. Guard transitions in the doctor. Check exclusion while a real stale read is paused, recovery after death,
   ownership on unlock, failed writes and all refusal paths in synthetic directories.
3. Run Bash syntax checks, the doctor suite and isolated Ubuntu trials. Mutate the refusals and record failures.
   Verify staged paths independently and deliver a ready PR for harness review.

### Review Scope Contract
**Class:** ops-infra

- R1 Concurrent owners or incomplete races → checked starts, outcomes, liveness, winner identity and broken control for fresh and dead locks.
- R2 Stale observation deletes a successor or unlock steals → GNU paused stale read, held transition and foreign unlock checks.
- R3 Unknown data treated as death → bad age, malformed record, identity failure, same and recycled PID cases with like sources, timezone-only mismatch and mixed sources.
- R4 Failed or dead claimant wedges role → failed publication cleanup, actual owner exit, ancient legacy recovery and a persistent caller retry after forced unlock failure.
- R5 Compatibility → standalone extraction, Bash 3.2 syntax review, native lock probe, missing helper through manual and nested calls, and full doctor suite.

**Threat classes:** (not adversarial). Cooperative local role callers.
**Out of scope:** other reapers, deployment, unrelated existing defects, prose preferences and alternative architectures.
**Acceptance:** evidence for every risk, exactly one winner per healthy round, no live overlap or destruction on unknown evidence.
