<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5061#issuecomment-8175345554 -->
<!-- plan-review: cycles=2, status=threat-surface-covered, version=2.3.0 -->
# Keep owner decisions active in older linked worktrees

**Team:** organisation-design-team · **aboutSubjects:** organisation-design-team · **aboutObjects:** agent-infra, issue-5061, owner-question
**doc_status:** live

**Confirmed problem** — On 51fff888a, a detached checkout outside a managed primary missed both hooks with absent or old instructions. Both recognized current instructions. Confidence is high. The target is zero skipped managed cases and zero unrelated activations in the fixture matrix.

**Alternatives considered** — Walking above the Git boundary misses external trees and imports unrelated instructions. Listing the whole fleet on every hook call scales with fleet size. Instead, verify just the current checkout against Git’s reciprocal registration and the primary’s management evidence. Leave decisions and the shared template unchanged.

**Complexity + domains** — Standard, Python and bootstrap. Architecture medium, UX, ontology and accessibility low.

### Integration Surface Map

| Surface | Test layer | Observable contract |
| --- | --- | --- |
| Local Git metadata and instructions | Real synthetic worktrees | Missing or stale text cannot hide registration. Independent repositories, unreadable records and copied pointers stay isolated. |
| Codex and Antigravity events | Handler integration | Prompt and SessionStart reminders follow each host’s rules. Both Stop handlers intervene once. Child and continuation guards remain active. |
| Installed scripts | Isolated launch | Both scripts can find the shared helper beside them within the five-second startup budget. |

### Verification Plan

Exercise both sides of conditional guards and silent skips with pytest. Keep state in synthetic homes and allow only file Git transport. Compare checkout and receipt contents before and after. Run the existing hook suites, shell syntax and Python compilation. No UI, database, notification or live installation.

**Research** — [Findings and falsifier](https://github.com/daniel-ospina/agent-infra/issues/5061#issuecomment-8175345554). The standard task’s research replaces the library pass. A missed registered tree or inherited policy from an unrelated repository falsifies this approach.

### Wiring

| Consumer | Change |
| --- | --- |
| `tools/fleet/owner_question_workspace.py` | Walk from physical cwd to the nearest Git boundary. Keep the nearest instruction bytes for visibility separately from any local protocol marker. For marker-free linked trees require a regular Git file, private record under the common Git directory, matching commondir and reciprocal gitdir back to this checkout. Require the primary’s protocol marker or managed consumer evidence under the configured sync root. Reject malformed or nonregular metadata. Bound reads and avoid subprocesses and fleet-wide Git queries. For a version-only primary outside the physical sync root, inspect up to 256 immediate root entries for a nonhidden symlink to its exact directory. |
| `tools/fleet/codex_owner_question_hook.py` | Use the sibling helper for prompt and Stop via is_managed_repo. Keep receipt filtering separate from #5059. |
| `tools/fleet/antigravity_owner_question_hook.py` | Use the same evidence for SessionStart, PreInvocation and Stop via _agents_status. Only the nearest local first 16 KiB can suppress SessionStart. |
| `pi-bootstrap/setup.sh` | Ship the helper beside both scripts in fleet_tools. |
| `.github/workflows/ci.yml` and `.github/workflows/ci-main.yml` | Add this regression suite to both explicit pytest lists and regenerate the corresponding test and python-ci job digests under `scripts/workflow-lock.d/`. |

### Task 1 — Implement and verify discovery

**Intent:** Enforce the existing protocol in registered historical checkouts without modifying them.
**Acceptance:** All risks below have passing tests and attributable failing controls.
**Files:** The paths in Wiring and `scripts/test_owner_question_workspace.py`.

1. Add synthetic regression fixtures and demonstrate failure on the base.
2. Implement shared local detection and wire both hosts and bootstrap.
3. Run `python -m pytest -q scripts/test_*owner_question_hook.py scripts/test_owner_question_workspace.py`, repeat with #5059 in an isolated copy and verify mutations before commit.

### Review Scope Contract
**Class:** gate-enforcement

**Risk surface**

- R1 Missed or redundant reminders → test missing, marker-free, stale nested, visible and late instructions inside and outside the hub. Include version-only primary under sync root and through an alias, and reject a version-only primary outside it.
- R2 Unrelated activation → test foreign linked and nested repositories, copied registration, missing or inaccessible metadata and ambient Git overrides.
- R3 Silent PreInvocation or Stop or looping → check first pending action on Antigravity PreInvocation with repeat and child negatives. Replay an unbriefed ask, repeat, child and continuation controls, and verify no checkout or receipt changes.
- R4 Incomplete distribution or slow discovery → run both copied scripts with a five-second timeout and check the bootstrap list.

**Threat classes** — T1 stale local instructions mask membership. T2 unrelated or invalid membership imports policy. T3 event handling or packaging defeats enforcement.

**Out of scope** — Receipt eligibility, decision content, bulk sync, live installation, other hosts and unrelated pre-existing defects.
**Acceptance:** Every risk has its named evidence and no open item on this surface.

Plan review is limited to two rounds. Require THREAT SURFACE COVERED, passing threat tests and green CI for closure. Disclose coverage and residuals in the PR.

[ADVERSARIAL-BOUND] cycles=2 threats=3 covered=3 residuals=none

Round 1 added version-only alias and PreInvocation coverage. Round 2 returned THREAT SURFACE COVERED. Alias-only membership outside the first 256 entries is beyond this bounded lookup.
