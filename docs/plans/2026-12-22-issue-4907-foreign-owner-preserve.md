<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4907#issuecomment-7934352537 -->
<!-- plan-review: cycles=0, status=pending, version=2.3.0 -->

# Issue #4907 — preserve foreign-owned scratch entries in `reap-abandoned-worktrees.sh`

**Issue:** agent-infra#4907 (bug, complexity:standard)
**Components:** `scripts/reap-abandoned-worktrees.sh`, `docs/ops/disk-reaper.md`, `docs/ops/disk-consumers.md`
**Research:** <https://github.com/daniel-ospina/agent-infra/issues/4907#issuecomment-7934352537>

**Goal:** A scratch entry owned by another uid is classified explicitly as preserved (`KEPT reason=foreign-owner`), never attempted and never counted as a removal failure, so the hourly pass no longer exits 4 on `/private/tmp` root-owned directories.

**Team:** organisation-design-team
**Architecture:** One ownership gate in the candidate classifier, before every walk/chmod/removal, using a portable numeric uid probe compared to the pass's effective uid; the outcome is a KEEP with its own reason and SUMMARY counter, so `failed=` and exit 4 keep meaning "a removal actually failed".

### Integration Surface Map

| Surface | Consumer | Test layer |
|---|---|---|
| `scripts/reap-abandoned-worktrees.sh` classifier + SUMMARY | `disk-reaper.sh` `reap_abandoned_arm` (rc + log output), operator log | unit/integration: `scripts/reap-abandoned-worktrees.test.sh` |
| delegate exit code + SUMMARY in the entry point | `disk-reaper.sh --only worktree` class verdict | integration: `scripts/disk-reaper-classes.test.sh` |
| documented abandoned-arm contract | operators / next lane | docs: `docs/ops/disk-reaper.md`, `docs/ops/disk-consumers.md` |

## Problem

The delegate sweeps every top-level entry of each scratch root (`reap-abandoned-worktrees.sh:731`) and never reads its owner. `remove_gitless` (`:705`, `:713`) runs `chmod -R u+rwX` and `rm -rf` unconditionally. Under a sticky scratch root (`/tmp`, macOS `/private/tmp`), `unlink(2)` returns EPERM for an entry owned by another uid no matter its mode, so a uid=0 entry can never be removed by a user pass; the sweep nevertheless attempts it, counts `FAILED` (`:945`) and exits 4 (`:1010`), which `disk-reaper.sh` maps to a red `worktree` class (`disk-reaper.sh:2026`). On a mode-0777 root-owned tree the `rm -rf` additionally unlinks its user-owned children before the final `rmdir` fails — partial destruction of another user's directory that is guaranteed to leave the tree in place.

## Design

1. Add `file_owner_uid <path>` (portable BSD `stat -f %u` → GNU `stat -c %u`, numeric-validated, unreadable = non-zero) and `owned_by_pass <path>` (compares against `SELF_UID="${EUID:-$(id -u)}"`).
2. In `sweep_root`, right after the `.git` classification block (before `lp_canon`, the keep/home/pin guards, the census, and the gitless ceiling charge) and for both arms, preserve any entry `owned_by_pass` refuses:
   - numeric owner ≠ euid → `KEPT   $d reason=foreign-owner (owner uid=<u>, this pass is uid=<euid> — another user's directory; never removed and never descended into)`
   - owner unreadable → `KEPT   $d reason=owner-unreadable (...)` (fail-closed: cannot prove ownership).
   Both count under `KEPT` (not `FAILED`), increment `FOREIGN`/`UNREADABLE`, and `continue` — so no `chmod`, no `rm`, no child enumeration, no censused/charged ceiling slot.
3. `SUMMARY` gains `foreign_owner=<n> owner_unreadable=<n>` on both the pass log line and the persistent log line (and zeros on the census-unreadable skip line), so permanent ownership skips are reported separately from transient `failed=`.
4. No `disk-reaper.sh` rc mapping change: the class exits 0 when only foreign entries were preserved (the issue's indicator). Its `reap_abandoned_arm` already logs the delegate output, including the SUMMARY counts.
5. Test seam `REAP_AW_TEST_FOREIGN_PATHS` (colon-separated exact paths → `file_owner_uid` reports synthetic `SELF_UID+1`): preserve-only by construction, so it can never turn a foreign path into an owned one and never weakens the production guard; production never sets it. A real-owner arm (a `chown`-ed uid=0 fixture) is added where the harness can change ownership (this box and ubuntu-latest CI), declared when it cannot.

### Answers to #4907 Research Needed

1. **Skip vs allowlist:** skip at classification with an explicit named reason (`reason=foreign-owner`) and a SUMMARY count — the condition is a filesystem fact, so a per-box allowlist would add config to hide a permission fact and would not stop the attempted `rm -rf`.
2. **Mode 0777 foreign trees with user-owned children:** leave untouched; never check or descend into children. Ownership of the top-level entry is the exact `rmdir` feasibility gate under a sticky root; descending only destroys data inside a directory that stays.
3. **`disk-reaper.sh` rollup:** the skip is now a KEEP and the delegate exits 0, so `failed=`/rc 4 stay reserved for real removal failures; the delegate SUMMARY reports `foreign_owner=` so permanent skips remain visible in the pass log without a new rc vocabulary.

## Rejected Alternatives

- **Operator-managed exclusion/allowlist:** config to encode a filesystem fact; silent if the list drifts and still no protection against the partial `rm -rf`.
- **Escalate with `sudo -n rm -rf`:** the unit runs as the user (no passwordless sudo on macOS), deleting another user's tree is outside the reaper's mandate, and it contradicts the preserve-what-you-cannot-prove-removable posture of the family.
- **Descend into a foreign 0777 tree to reclaim user-owned children:** guaranteed-EPERM top-level rmdir makes it pure destruction of another user's data.
- **New delegate rc for permanent permission skips:** would need a `disk-reaper.sh` mapping and would still hold the class red unless mapped to green — a counter on the existing KEEP path is the smaller, clearer contract.

## Implementation steps

1. `scripts/reap-abandoned-worktrees.sh`: `SELF_UID`, `file_owner_uid`, `owned_by_pass`, `TEST_FOREIGN_PATHS`; ownership gate after classification; `FOREIGN`/`UNREADABLE` counters + SUMMARY fields. Test: case L in `reap-abandoned-worktrees.test.sh`.
2. `scripts/reap-abandoned-worktrees.test.sh`: add case L — aged foreign entry (via seam) plus aged owned entry in one `--apply` pass: foreign preserved with `reason=foreign-owner`, contents untouched, owned entry reaped, rc 0, `foreign_owner=1`, no `REMOVAL FAILED`; dry-run does not advertise `remove` for it; gitless ceiling not charged (`GITLESS_MAX=1` still classifies the owned tree); `owner-unreadable` arm via a vanished/unreadable path? (documented via seam only if reachable); real-owner arm via `chown` when privilege is available; mutations: remove the ownership gate (MUT_FOREIGN) and neuter the uid comparison (MUT_FOREIGN_CMP).
3. `scripts/disk-reaper-classes.test.sh`: end-to-end case that a pass with an aged foreign entry (seam) AND an aged owned linked worktree exits 0, reaps the owned tree, leaves the foreign entry untouched, and reports the class rc=0 (no rc=4 from the foreign entry).
4. Docs: add the ownership preserve class to `docs/ops/disk-reaper.md` (abandoned arm contract) and `docs/ops/disk-consumers.md` (gitless sweep paragraph).

## Wiring

| Touch Point | Type | Covered By | Status |
|---|---|---|---|
| `disk-reaper.sh::reap_abandoned_arm` → delegate rc + output | consumer | `disk-reaper-classes.test.sh` end-to-end case | planned |
| `disk-reaper.sh` `delegate_rc` rc 4 mapping | unchanged | existing `disk-reaper.test.sh` T23-family mappings | planned |
| SUMMARY line consumers | operator log / `reap-abandoned-worktrees.test.sh` greps | unchanged prefix + new trailing fields | planned |
| `docs/ops/disk-reaper.md` abandoned-arm contract | operator runbook | doc update in step 4 | planned |

### Review Scope Contract
**Class:** code

**Risk surface** — what this change can break, each with the check that would catch it:
- R1 a foreign-owned entry is still removed (or its children deleted) → case L asserts the tree and its contents survive `--apply`; mutant removing the ownership gate fails case L.
- R2 the ownership guard is a no-op because the uid comparison is wrong/always-true → case L's seam reports a uid different from the pass's real euid; MUT_FOREIGN_CMP neuters the comparison and case L goes red; the "unreadable owner is preserved" arm covers the fail-closed branch.
- R3 an owned entry stops being reaped (over-block / regression of the sweep) → existing cases A–K non-vacuity plus case L's owned sibling reaped in the same pass.
- R4 a foreign entry is counted as a removal failure / keeps the hourly pass red → case L asserts rc=0 and `failed=0` with `foreign_owner=1`; end-to-end `disk-reaper-classes` case asserts class rc=0.
- R5 a foreign entry consumes the per-root gitless ceiling or is advertised as `remove` in dry-run → case L asserts no `remove` row for it and that an owned aged tree still reaches candidacy with `GITLESS_MAX=1`.
- R6 the preserve-only test seam becomes a way to weaken the guard → seam has no value input (always synthetic `SELF_UID+1`), is documented test-only, unset by both suites, and cannot mark a foreign path owned (only the reverse).

**Threat classes** (gate-enforcement only) — `(not adversarial)`.

**Out of scope — must NOT be raised** (note, file, do not chase):
- foreign-owned children inside a pass-owned tree still able to cause a partial `rm -rf` failure (residual named in plan, separate class);
- root-run passes preserving non-root-owned debris (deliberate `uid != euid` trade);
- changing the #3278 ceiling, budget, age floor, or the #2542 ruling;
- pre-existing test-fixture shape and prose style.

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.

### Review Scope Contract
**Class:** ops-infra

**Risk surface** — what this change can break, each with the check that would catch it:
- R7 the runbook's abandoned-arm contract disagrees with the code (docs/ops is executable guidance) → the doc states the ownership preserve class and its counters; reviewed against `docs/ops/disk-reaper.md` abandoned-arm section.
- R8 fail-closed polarity when the tool cannot answer (owner unreadable / stat failure) → `reason=owner-unreadable` preserve arm in code + test; the pass never reads "cannot tell" as "delete".
- R9 effect on a peer lane's or another user's worktree is destructive/irreversible → foreign entries are never touched; case L asserts contents survive.

**Threat classes** (gate-enforcement only) — `(not adversarial)`.

**Out of scope — must NOT be raised** (note, file, do not chase):
- product UX, prose taste, whether the box should exist;
- pre-existing runbook debt outside the amended abandoned-arm contract.

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.
