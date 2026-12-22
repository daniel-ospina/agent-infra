<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4907#issuecomment-7934352537 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

# Issue #4907 — preserve foreign-owned scratch entries in `reap-abandoned-worktrees.sh`

**Issue:** agent-infra#4907 (bug, complexity:standard)
**Components:** `scripts/reap-abandoned-worktrees.sh`, `docs/ops/disk-reaper.md`, `docs/ops/disk-consumers.md`
**Research:** <https://github.com/daniel-ospina/agent-infra/issues/4907#issuecomment-7934352537>

**Goal:** A scratch entry not owned by this pass is classified explicitly as preserved (`KEPT reason=not-owned`), never attempted and never counted as a removal failure, so the hourly pass no longer exits 4 on `/private/tmp` root-owned directories.

**Team:** organisation-design-team
**Architecture:** One ownership gate at the TOP of the candidate loop, right after the symlink guard — before the `.git` classification, the per-root gitless ceiling short-circuit, `git_below` (which walks two levels into the tree), the census and any removal — using the bash builtin `[ -O "$d" ]` (no fork, effective-uid test) for BOTH arms. The outcome is a KEEP with `reason=not-owned` and a SUMMARY counter `not_owned=`, so `failed=` and exit 4 keep meaning "a removal actually failed".

### Integration Surface Map

| Surface | Consumer | Test layer |
|---|---|---|
| `scripts/reap-abandoned-worktrees.sh` classifier + SUMMARY | `disk-reaper.sh` `reap_abandoned_arm` (rc + output via `log_line "$out"`, `disk-reaper.sh:2481`), operator log | unit/integration: `scripts/reap-abandoned-worktrees.test.sh` |
| delegate exit code + SUMMARY in the entry point | `disk-reaper.sh --only worktree` class verdict (`class_verdict` `disk-reaper.sh:1984`, `delegate_rc` `:2026`) | integration: `scripts/disk-reaper-classes.test.sh` (new cases Q/R) |
| documented abandoned-arm contract | operators / next lane | docs: `docs/ops/disk-reaper.md`, `docs/ops/disk-consumers.md` |

## Problem

The delegate sweeps every top-level entry of each scratch root (`reap-abandoned-worktrees.sh:731`) and never reads its owner. `remove_gitless` (`:705`, `:713`) runs `chmod -R u+rwX` and `rm -rf` unconditionally. Under a sticky scratch root (`/tmp`, macOS `/private/tmp`, owned by root), `unlink(2)` returns EPERM for an entry owned by another uid no matter its mode, so a uid=0 entry can never be removed by a user pass; the sweep nevertheless attempts it, counts `FAILED` (`:945`) and exits 4 (`:1010`), which `disk-reaper.sh` maps to a red `worktree` class (`class_verdict` `:1984` `        4) printf 'removal-failed' ;;`, `delegate_rc` `:2026` `        4) case "$1" in uv) printf '6' ;; *) printf '4' ;; esac ;;`, ranked red at `:4239`). On a root-owned mode-0777 tree the `rm -rf` additionally unlinks the user-owned children and then still fails the rmdir — **measured 2026-12-22 on pi-cell-1**: `rm -rf` removed the cmux-owned `child-user-file` inside a root-owned 0777 dir under a root-owned 1777 root, printed `rm: cannot remove '…/ForeignDir': Operation not permitted`, exit 1, and left the empty directory behind.

## Design

1. Add `SELF_UID="${EUID:-$(id -u)}"`, `TEST_NOT_OWNED="${REAP_AW_TEST_NOT_OWNED:-}"`, and `owned_by_pass <path>`:
   - preserve-only test seam first: a path listed in `REAP_AW_TEST_NOT_OWNED` is reported NOT owned (always with synthetic owner uid `SELF_UID+1`). It has no value input and can only cause preservation, never turn a foreign path into an owned one; production never sets it.
   - otherwise the bash builtin `[ -O "$p" ]` (effective-uid ownership, zero forks — this runs for every top-level entry including those past the gitless ceiling, so the #3278 short-circuit cost stays one compare).
2. In `sweep_root`, immediately after the symlink guard (`:739-741`) and before the `.git` classification block (`:744-805`), the ceiling short-circuit (`:787` `            if [ -n "$GITLESS_MAX" ] && [ "$GITLESS_DONE" -ge "$GITLESS_MAX" ]; then`) and `git_below` (`:790` `            if git_below "$d"; then`), preserve any entry `owned_by_pass` refuses, for BOTH arms:
   - `KEPT   $d reason=not-owned (owner uid=<u|?>, this pass is uid=<euid> — the directory is not owned by this pass; never removed, never descended into, never counted as a removal failure)`
   - `KEPT=$((KEPT + 1))`, `NOT_OWNED=$((NOT_OWNED + 1))`, `continue`.
   - The uid shown is `owner_uid_of "$d"` (GNU-first numeric-validated probe mirroring `file_mtime` at `:392-398`; read ONLY on the rare preserve path), falling back to `?` when unreadable. A path the seam reports returns `SELF_UID+1` so the row is coherent.
   - Because the gate precedes the `.git` classification, a foreign primary checkout reports `reason=not-owned` rather than `main-checkout` (ownership is the more fundamental preservation) and a foreign gitless tree never reaches `git_below`/the ceiling/census/`chmod`/`rm`.
3. `SUMMARY` gains `not_owned=<n>` on the pass log line (`:1007`), the persistent log line (`:1008`), and zeros on the census-unreadable skip line (`:993`), so permanent ownership skips are reported separately from transient `failed=`.
4. No `disk-reaper.sh` rc mapping change: the class exits 0 when only not-owned entries were preserved. `reap_abandoned_arm` already logs the delegate output including the SUMMARY (`disk-reaper.sh:2481`).
5. Tests (`scripts/reap-abandoned-worktrees.test.sh` case L; `scripts/disk-reaper-classes.test.sh` cases Q/R):
   - **seam arm (always runs):** a root where **every** entry is AGED past `--aged-minutes` (so a gate placed after the age floor/charge cannot keep a foreign entry for `reason=young`): a foreign gitless tree (`a-foreign`, with child content), a foreign LINKED worktree (`b-foreign-linked` — a REAL clean linked worktree via `git worktree add`, aged after creation, so the dirty dial cannot preserve it either), a foreign tree containing a nested `.git` (`c-foreign-gitbelow` — proves the gate precedes `git_below`), and an owned aged gitless tree (`d-owned`); the three foreign paths are in the seam:
     - dry-run: no `remove <foreign>` rows, `remove <owned>` present, SUMMARY `not_owned=3 failed=0`;
     - `--apply`: rc 0, all three foreign entries and their contents survive, owned tree reaped, SUMMARY `not_owned=3 reaped=1 failed=0`, no `REMOVAL FAILED` line in output or log;
     - ceiling non-charge and order independence: separate fixture with `REAP_AW_GITLESS_MAX=1`, two AGED foreign entries — one sorted BEFORE an owned aged entry and one sorted AFTER it (all aged, so only the gate can preserve the foreign ones) → owned entry still classified and `not_owned` counts both, no `gitless-cap` on the foreign rows;
     - positive control R4: read-only scratch root (`chmod 555`) with one aged owned gitless tree → `--apply` exits 4, prints `ERR … reason=remove-failed`, SUMMARY `failed=1 not_owned=0`, log carries `REMOVAL FAILED` (ownership guard does not swallow genuine failures).
   - **real-owner arm (runs where privilege exists — `id -u = 0` or `sudo -n true`, i.e. this box and ubuntu-latest CI; declared note where unavailable):** a root-owned 1777 scratch root containing an **aged** root-owned (or `nobody`-owned when euid=0) 0777 dir with a user-owned child; run the REAL script with NO seam → rc 0, entry preserved, child untouched, `reason=not-owned` shows the real foreign uid, `not_owned=1`. This exercises `[ -O ]` itself.
   - **mutations:** `MUT_NOT_OWNED` deletes the preserve branch (or makes `owned_by_pass` always true) → seam case L goes red portably; `MUT_NOT_OWNED_PRED` replaces `[ -O "$p" ]` with `true` → real-owner arm goes red where privilege exists (declared where not, like the suite's existing uid-0 arms); `MUT_NOT_OWNED_ARMS` restricts the gate to the gitless branch → the foreign linked-worktree fixture reddens.
   - **end-to-end (disk-reaper-classes):** case Q — scratch root with a seam-foreign aged gitless tree + an owned aged gitless tree, driven through `disk-reaper.sh --apply --only worktree --repo` with stubbed sibling owners → pass rc 0, `verdict_worktree=ok` in status, owned tree gone, foreign tree intact, output carries `reason=not-owned` and `not_owned=1`. Case R — read-only scratch root with an aged owned gitless tree → delegate rc 4 → `verdict_worktree=removal-failed` (pins the worktree rc-4 mapping the wiring table cites).

### Answers to #4907 Research Needed

1. **Skip vs allowlist:** skip at classification with an explicit named reason (`reason=not-owned`) and `not_owned=` in SUMMARY — the condition is a filesystem fact, so a per-box allowlist would add config to hide a permission fact and would not stop the attempted `rm -rf`.
2. **Mode 0777 foreign trees with user-owned children:** leave untouched; never check or descend into children. Ownership of the top-level entry is the exact `rmdir` feasibility gate under a sticky root; descending only destroys data inside a directory that stays (measured above).
3. **`disk-reaper.sh` rollup:** the skip is now a KEEP and the delegate exits 0, so `failed=`/rc 4 stay reserved for real removal failures; the delegate SUMMARY reports `not_owned=` so permanent skips remain visible in the pass log without a new rc vocabulary.

## Rejected Alternatives

- **Operator-managed exclusion/allowlist:** config to encode a filesystem fact; silent if the list drifts and still no protection against the partial `rm -rf`.
- **Escalate with `sudo -n rm -rf`:** the unit runs as the user (`templates/systemd/eldato-disk-reaper.service:18` `User={{USER}}`) and the installer refuses to install as root (`scripts/install-disk-reaper-timer.sh:1488`); deleting another user's tree is outside the reaper's mandate and contradicts the preserve-what-you-cannot-prove-removable posture of the family.
- **Descend into a foreign 0777 tree to reclaim user-owned children:** guaranteed-EPERM top-level rmdir makes it pure destruction of another user's data.
- **New delegate rc for permanent permission skips:** would need a `disk-reaper.sh` mapping and would still hold the class red unless mapped to green — a counter on the existing KEEP path is the smaller, clearer contract.
- **Stat-based uid comparison as the production predicate:** one fork per top-level entry, on the very scan path #3278 optimized; `[ -O ]` is a shell builtin with the same effective-uid semantics and zero forks (repo precedent `disk-reaper.sh:1467`).

## Implementation steps

1. `scripts/reap-abandoned-worktrees.sh`: `SELF_UID`, `TEST_NOT_OWNED`, `owned_by_pass`, `owner_uid_of`; ownership gate right after the symlink guard; `NOT_OWNED` counter + SUMMARY fields; header comment recording the measured partial-destruction repro and the preserve-only seam.
2. `scripts/reap-abandoned-worktrees.test.sh`: unset `REAP_AW_TEST_NOT_OWNED`; add case L with the seam arms (dry-run, apply, ceiling/order, nested-git, positive rc-4 control), the real-owner chown arm when privilege exists (declared note otherwise), and mutations `MUT_NOT_OWNED`, `MUT_NOT_OWNED_PRED` (privilege-gated), `MUT_NOT_OWNED_ARMS`.
3. `scripts/disk-reaper-classes.test.sh`: unset `REAP_AW_TEST_NOT_OWNED`; add cases Q (foreign preserved end-to-end, class ok) and R (owned removal failure still rc 4 / `verdict_worktree=removal-failed`).
4. Docs: add the ownership preserve class to `docs/ops/disk-reaper.md` (abandoned arm contract) and `docs/ops/disk-consumers.md` (gitless sweep paragraph).

## Wiring

| Touch Point | Type | Covered By | Status |
|---|---|---|---|
| `disk-reaper.sh::reap_abandoned_arm` → delegate rc + output (`log_line "$out"`, `:2481`) | consumer | `disk-reaper-classes.test.sh` cases Q/R | planned |
| `disk-reaper.sh` `delegate_rc` worktree rc-4 mapping (`:2026`) / `class_verdict` (`:1984`) | unchanged | `disk-reaper-classes.test.sh` case R | planned |
| SUMMARY line consumers | operator log / existing test greps | unchanged prefix + new trailing field | planned |
| `docs/ops/disk-reaper.md` abandoned-arm contract | operator runbook | doc update in step 4 | planned |

### Review Scope Contract
**Class:** code

**Risk surface** — what this change can break, each with the check that would catch it:
- R1 a foreign-owned entry is still removed (or its children deleted) on either arm → case L asserts three foreign entries (gitless, linked worktree, nested-git) and their contents survive `--apply`; real-owner arm asserts the uid-0 mode-0777 tree and its child survive with no seam; mutant removing the gate fails case L.
- R2 the ownership guard is a no-op because the predicate is always true / misplaced → seam arm fails if the gate is missing or gitless-only (`MUT_NOT_OWNED`, `MUT_NOT_OWNED_ARMS`); the real-owner arm fails if `[ -O ]` is neutered (`MUT_NOT_OWNED_PRED`, run where privilege exists and declared where not).
- R3 an owned entry stops being reaped (over-block / sweep regression) → existing cases A–K non-vacuity plus case L's owned sibling reaped in the same pass.
- R4 a foreign entry is counted as a removal failure / keeps the hourly pass red, OR a genuine failure is silently swallowed → case L asserts rc=0 and `failed=0 not_owned=3`; the read-only-root positive control asserts a real failure still yields rc=4, `reason=remove-failed`, `failed=1`, `REMOVAL FAILED`; disk-reaper cases Q (`verdict_worktree=ok`) and R (`verdict_worktree=removal-failed` on rc 4).
- R5 a foreign entry consumes the per-root gitless ceiling, is enumerated by `git_below`, or is advertised as `remove` in dry-run → gate sits before the ceiling short-circuit and before `git_below`; case L asserts no `remove` row, `not_owned` on nested-git foreign tree (not `git-below`), and `GITLESS_MAX=1` still classifies the owned tree in both sort orders.
- R6 the preserve-only test seam becomes a way to weaken the guard → seam has no value input (always synthetic `SELF_UID+1`), is test-only, unset by both suites, and can only cause preservation, never turn a foreign path owned.

**Threat classes** (gate-enforcement only) — `(not adversarial)`.

**Out of scope — must NOT be raised** (note, file, do not chase):
- foreign-owned children inside a pass-owned tree still able to cause a partial `rm -rf` failure (declared residual, separate class);
- root-run passes preserving non-root-owned debris (deliberate `uid != euid` trade);
- changing the #3278 ceiling, budget, age floor, or the #2542 ruling;
- pre-existing test-fixture shape and prose style.

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.

### Review Scope Contract
**Class:** ops-infra

**Risk surface** — what this change can break, each with the check that would catch it:
- R7 the runbooks' abandoned-arm contract disagrees with the code (docs/ops is executable guidance) → both `docs/ops/disk-reaper.md` (abandoned-arm section) and `docs/ops/disk-consumers.md` (gitless paragraph, `:302`) state the ownership preserve class and its `not_owned=` counter; reviewed against both docs.
- R8 fail-closed polarity when the tool cannot answer (owner unreadable / `stat` failure) → `owned_by_pass` returns not-owned whenever the test fails or the seam lists the path, and the preserve branch is the only consumer; `owner uid=?` is a display-only fallback for an unreadable uid (it carries no polarity: `[ -O ]` false / the seam already decided preservation); the preserve polarity itself is exercised by the seam arm and the real-owner arm.
- R9 effect on a peer lane's or another user's worktree is destructive/irreversible → foreign entries are never touched; case L and the real-owner arm assert contents survive.

**Threat classes** (gate-enforcement only) — `(not adversarial)`.

**Out of scope — must NOT be raised** (note, file, do not chase):
- product UX, prose taste, whether the box should exist;
- pre-existing runbook debt outside the amended abandoned-arm contract.

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.
