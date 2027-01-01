<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/3043#issuecomment-8291733343 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
### Scope + Plan — #3043

1. **Confirmed problem** — The worktree arm has no policy for closed files, and recursive scratch removal needs affirmative evidence that a tree is disposable. High confidence for the allowlist only. A live or mounted candidate reported as eligible falsifies the design.
2. **Alternatives considered** — A broad age sweep risks losing lane evidence. Per-file shell probes cannot keep up with thousands of entries. Use a bounded Bash delegate with a Python standard-library worker, as in the gitless probe.
3. **Complexity and domains** — Standard task, operational infrastructure, complicated but measurable. No UX or ontology change.
4. **Integration Surface Map** — Test file policy and process witnesses with real fixtures, integration through the pass and status reader, distribution via setup and deployment checks.
5. **Research** — [Producer names, existing policy and platform constraints](https://github.com/daniel-ospina/agent-infra/issues/3043#issuecomment-8291733343). No new deletion authority over arbitrary exports. Verification and test trees require an explicit disposable marker. Keep Git, runtime state, special files and fresh descendants. The original worktree arm must leave these trees alone.

Apply a 24-hour default minimum mtime age throughout each tree. Accept only owned regular files named pi-bash-*.log, uv-*.lock, gh-rest-read.*, pi-reap-git.*.ct and pi-reap-pr{,rows,seen,calls,err,dead,h,he,une-start,une-now}.* as produced at scripts/pi-reap-worktrees.sh:2885–2896,6989–6990. Reject pi-reap-presv and all unmatched names. Only an owned regular .pi-tmp-scratch marker placed by the creator in a pi-verify-*, vfy-* or pi-test-* directory makes the whole tree (including .venv) disposable. Reserve those prefixes from the default gitless arm even without the marker.

### Wiring

| Surface | Check |
|---|---|
| Bash delegate, bounded watchdog, shared live-paths census and Python worker | Fixture suite, real open descriptors, mappings, cwd, locks and negative controls |
| Default hourly list, --only, aggregate, status, print-status | Entry-point and class suites, including silent delegate |
| Scheduled artifacts, installer, deployed file inventory, bootstrap arrays | T67, deployment suite and no-nesting test |

### Implementation steps

- Serialize the worker with a nonblocking BSD lock on the open scratch root. Keep the existing canonical pass lock and tmpfs fallback. Refuse a failed pass lock or token write visibly before mutation.
- Scan only owned producer files and marked verification/test trees. Reuse the shared census and augment it with Linux process and mount evidence or macOS lsof and mounts. Use read-only noninteractive privilege for cross-user visibility only. Refuse incomplete probes. Check twice, refresh process and mount evidence separately immediately before each removal, and revalidate identities relative to pinned directories before unlinking.
- Propagate the class result, including unknown fields and df credit only for observed removals. Test real dry-run and apply only on isolated fixtures. Document scope, defaults and the residual race with a new user arriving after the final probe.

**Rounds:** 2 (verifiers: 1, class: ops-infra)

### Review Scope Contract
**Class:** ops-infra

- R1 Loss of evidence, runtime data or fresh content → allowlist, marker, ownership, special-file, age, link and Git fixtures. Compare discovered producer spellings to expected dispositions and exercise the default gitless exclusion.
- R2 Live or mounted paths removed → real holder fixtures, mount and incomplete-census controls, identity rechecks, a root-only reference, and a holder introduced between probes.
- R3 Concurrent or unlocked mutation → contention and simulated full-disk lock refusal tests.
- R4 Silent class loss or invented totals → status, df, selection, missing-summary and deployment tests.

**Threat classes** (not adversarial)

**Out of scope** — Pre-existing unrelated defects, style preferences, incidental fixture shape, alternate architectures, cache and container repairs, and a general policy for unmarked evidence.

**Acceptance** — Each risk has the named evidence and no open finding on that surface.
