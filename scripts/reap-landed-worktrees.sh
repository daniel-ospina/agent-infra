#!/usr/bin/env bash
# reap-landed-worktrees.sh — reclaim a repo's OWN `.worktrees/*` trees whose work has LANDED (#4194).
#
# WHY THIS EXISTS (the measured defect, and the one thing it is NOT).
# #4168's leak inventory has seven classes; class 7 — "a repo's own `.worktrees` tree" — was measured
# at 48.3 GB / 78 trees on pi-cell-4 and 13.3 GB / 391 trees on the Mac, and it was the one row with no
# owner able to answer without a network round trip. `scripts/pi-reap-worktrees.sh` DOES own the
# registered-checkout policy, and it is not weakened or replaced here. What it cannot do is decide a row
# whose answer needs no PR surface: its `pr_state_load` is a BATCHED `gh pr list` for the whole repo, and
# when that call fails the pass ABORTS THE REPO (`SKIPPED-REPO … reason=gh-timeout(rc=124)`, exit 3) —
# correctly, by its own policy (#2443/#2756: an unknown PR state is never read as "no open PR").
#
# MEASURED 2026-11-22 on cmux, `/home/cmux/agent-infra`, 42 trees, volume at 90% used (26 GB free):
#     $ scripts/pi-reap-worktrees.sh --repo /home/cmux/agent-infra --dry-run
#     FAIL-CLOSED abort: the PR-state gate cannot be verified for this repo (exit 3)
#     SKIPPED-REPO: skipped=/home/cmux/agent-infra reason=gh-timeout(rc=124)
#   → 0 trees decided, 0 reclaimed, while a plain reading of the same trees found 3 whose branch is
#   ZERO commits ahead of `origin/main`. Those 3 are provably safe to remove and were left in place.
# That is the gap this arm fills, and it is deliberately the NARROWEST possible one: a tree whose HEAD
# commit is already ON `origin/main` cannot hold work that an unverifiable PR surface would protect. The
# commits survive on main; the branch ref is retained (`git worktree remove` never deletes a ref); only
# the checkout directory goes.
#
# THE RULE — a tree is removable ONLY when ALL FOUR hold (#4194):
#   1. CLEAN        `git status --porcelain` is empty.
#   2. NO UNIQUE WORK its HEAD is an ancestor of the main ref, i.e. `git rev-list --count <main>..<head>`
#                   is `0`. (0-ahead IS ancestry — a head with no commit main lacks is an ancestor — and
#                   both readings are PRINTED so the pass says which it used.)
#   3. NO LIVE HOLDER no process's cwd/exe resolves inside it and no process's argv names it, read from
#                   the ONE census (`lib/live-paths.sh`) that this family shares. An UNREADABLE census
#                   is "unknown", never "nothing is live": the pass aborts (exit 3).
#   4. NOT DETACHED  a detached HEAD is REPORTED with its sha and never touched — it can be a reviewer's
#                   checkout of a PR head, and nothing here can prove what holds it.
# Anything else is reported, never removed: `kept-ahead=<n>`, `kept-dirty=<n>`, `kept-held=<n>`,
# `kept-detached=<n>`, `kept-unprovable=<n>` (git could not answer for that tree).
#
# ⛔ WHAT IT NEVER DOES. No `--force`. No branch deletion (`git update-ref -d` is not on this path at
# all). No `git worktree prune` — NEVER a bare prune: it takes no path argument and deregisters every
# record whose directory is momentarily unstat-able. No recursive walk: candidates are the LINKED
# worktrees (`<dir>/.git` exists) at TWO levels under `<repo>/.worktrees` — `<name>` and the
# `<type>/<name>` layout the fleet's durable-paths rule prescribes (`<repo>/.worktrees/<type>/<name>`) —
# enumerated with plain globs, one `readdir` per level. Depth 3+ is not traversed. MEASURED (#4194,
# 2026-12-01, one cmux repo): 161 linked trees at depth 1 and 39 at depth 2, so a depth-1-only walk
# could not see the layout its own instruction file mandates, and the lane's own checkout was one of
# the 39.
#
# ⛔ WHY IT IS NOT A SECOND POLICY AUTHORITY. Every row this pass can remove is a row the incumbent also
# classifies `refs=merged` with a 0-day floor (`merge-base --is-ancestor HEAD <main>` → merged → exempt
# from the 7-day aged floor), so when the incumbent CAN run, this arm's removal surface is a SUBSET of
# it. What this arm adds is only the ability to DECIDE THE PROVABLE SUBSET when the PR surface is
# unverifiable, which the incumbent refuses wholesale. It never widens a removal and never overrides an
# open-PR veto: it simply does not need one for a row whose commits are already on main.
#
# THE FOUR GUARDS ARE SEPARATELY ADDRESSABLE (`# >>> GUARD:<name>` … `# <<< GUARD:<name>`), because the
# acceptance criterion is a MUTATION test: deleting one guard must redden that specific arm and no
# other. `reap-landed-worktrees.test.sh` performs that deletion literally and asserts the flip.
#
# FAIL-CLOSED, the family's vocabulary:
#   * census unreadable        -> SKIP reason=census-unreadable, exit 3, nothing removed
#   * main ref unresolvable    -> SKIP reason=main-unresolved,  exit 3, nothing removed
#   * no repo                  -> SKIP reason=no-repo,          exit 3, nothing removed
#   * worktree list unreadable -> SKIP reason=member-list-unreadable, exit 3, nothing removed (no
#                                 candidate can then be PROVEN to belong to this repo, and a foreign
#                                 repo's worktree must never reach `worktree remove`)
#   * a tree git cannot answer -> kept-unprovable, reported, never removed
#
# Usage:
#   reap-landed-worktrees.sh [--dry-run|--apply] [--repo PATH]... [--main REF] [--print-config] [--help]
#
#   (no mode flag)          dry-run — report what WOULD be removed, remove NOTHING
#   --dry-run               explicit dry-run (wins over REAP_LW_DRY_RUN=0)
#   --apply                 armed pass
#   --repo PATH             repo whose `<PATH>/.worktrees/*` is swept (repeatable; or REAP_LW_REPOS,
#                           colon-separated, or $REPO)
#   --main REF              the main ref the ancestry proof is taken against (default origin/main)
#   --print-config          effective config, for a caller's df accounting
#
# Env seams:
#   REAP_LW_REPOS           colon-separated repos (same as --repo)
#   REAP_LW_MAIN            the main ref (default origin/main)
#   REAP_LW_DRY_RUN         0 supplies the default mode only (an explicit flag always wins)
#   REAP_LW_LIVE_PATHS      the census library (default: lib/live-paths.sh beside this script, then
#                           $HOME/.pi/agent/scripts/lib/); a SET-but-missing value is a refusal
#   REAP_LW_PROC_ROOT       the process table root (default /proc; a test seam)
#   REAP_LW_GIT_TIMEOUT     watchdog per git probe (default 30)
#   REAP_LW_BUDGET_SECONDS  the per-repo TIME bound (default 300): past it nothing more is probed and
#                           the remainder is reported `DEFERRED reason=budget` (a KEEP by construction)
#
# Exit codes (so `disk-reaper.sh` maps them unchanged):
#   0 the sweep ran and every action it took succeeded (including "nothing qualified")
#   1 the sweep ran and a removal it attempted FAILED (reported by name)
#   2 usage
#   3 FAIL-CLOSED — census unreadable, main ref unresolvable, no repo, or the census library is missing.
#     Nothing was reaped.

set -uo pipefail

# ⛔ GIT'S REPO-DISCOVERY ENVIRONMENT IS SCRUBBED, FOR THE WHOLE SCRIPT (#4258 review 3, MEASURED).
# Every decision below is a git probe against an EXPLICIT repo path (`--repo`, `REAP_LW_REPOS`), so an
# ambient `GIT_DIR` can only misdirect it. MEASURED on this box: with `GIT_DIR=<some repo>/.git`,
# `git -C <a plain non-repo dir> rev-parse --show-toplevel` answers THAT DIRECTORY and
# `--is-bare-repository` answers `false` — so the "is this path really the repo's top level" proof below
# could never fire, and a plain directory was again recorded as a completed sweep (exit 0,
# `examined=0`) with `rev-list`/`merge-base`/`worktree remove` all aimed at the OTHER repo. A git hook,
# a lane shell or a `git -C … `-wrapped caller exports exactly that. The scrub is the same discipline
# `REAP_LW_LIVE_PATHS` and the state-dir pins already carry: the tool decides which repo it looks at.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCRIPT_NAME="reap-landed-worktrees"

DRY_RUN=1; MODE_EXPLICIT=0
REPOS=""; MAIN_REF="${REAP_LW_MAIN:-origin/main}"
PRINT_CONFIG=0
GIT_TIMEOUT="${REAP_LW_GIT_TIMEOUT:-30}"
# ⛔ THE TIME BUDGET IS THE REAL GUARD (the family's shape: REAP_WT_BUDGET_SECONDS,
# REAP_AW_BUDGET_SECONDS). MEASURED 2026-11-22 on cmux: an unbounded pass over 42 trees did not finish
# in 240 s, because ONE tree's `git status` walks a `.venv` of a hundred thousand files — so without
# this bound the scheduled pass would never print a ledger and would overlap itself on the next tick.
# Past the budget nothing more is PROBED: each remaining entry costs one integer compare and is
# reported `DEFERRED reason=budget`, which is a KEEP by construction.
BUDGET_SECONDS="${REAP_LW_BUDGET_SECONDS:-300}"
case "$BUDGET_SECONDS" in ''|*[!0-9]*) BUDGET_SECONDS=300 ;; esac

die()  { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }
emit() { printf '%s\n' "$*"; }
note() { printf '%s\n' "$*" >&2; }

usage() { sed -n '3,90p' "${BASH_SOURCE[0]:-$0}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)   DRY_RUN=1; MODE_EXPLICIT=1; shift ;;
        --apply)     DRY_RUN=0; MODE_EXPLICIT=1; shift ;;
        --repo)      [ $# -ge 2 ] || die "--repo needs a path"
                     REPOS="${REPOS}${REPOS:+:}$2"; shift 2 ;;
        --main)      [ $# -ge 2 ] || die "--main needs a ref"
                     MAIN_REF="$2"; shift 2 ;;
        --print-config) PRINT_CONFIG=1; shift ;;
        --help|-h)   usage ;;
        *)           die "unknown argument: $1 (see --help)" ;;
    esac
done
if [ "$MODE_EXPLICIT" = 0 ]; then
    case "${REAP_LW_DRY_RUN:-1}" in 0) DRY_RUN=0 ;; *) DRY_RUN=1 ;; esac
fi
[ -n "$REPOS" ] || REPOS="${REAP_LW_REPOS:-${REPO:-}}"
MODE_TEXT="dry-run"; [ "$DRY_RUN" = 0 ] && MODE_TEXT="apply"

if [ "$PRINT_CONFIG" = 1 ]; then
    printf 'repos=%s\n' "$REPOS"
    printf 'main=%s\n' "$MAIN_REF"
    printf 'mode=%s\n' "$MODE_TEXT"
    printf 'budget_seconds=%s\n' "$BUDGET_SECONDS"
    printf 'git_timeout=%s\n' "$GIT_TIMEOUT"
    exit 0
fi

# ── the ONE census (never a second liveness implementation) ───────────────────────────────────────
LP_LIB=""
for cand in ${SELF_DIR:+"$SELF_DIR/lib/live-paths.sh"} \
            ${HOME:+"$HOME/.pi/agent/scripts/lib/live-paths.sh"} \
            ${REAP_LW_LIVE_PATHS:-}; do
    [ -n "$cand" ] && [ -r "$cand" ] && { LP_LIB="$cand"; break; }
done
if [ -z "$LP_LIB" ]; then
    if [ -n "${REAP_LW_LIVE_PATHS:-}" ]; then
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — REAP_LW_LIVE_PATHS is set to '$REAP_LW_LIVE_PATHS' and is not readable; nothing was reaped (exit 3)"
    else
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — lib/live-paths.sh not found (looked beside this script and in \$HOME/.pi/agent/scripts/lib); nothing was reaped (exit 3)"
    fi
    emit "SKIP reason=census-library-missing"
    exit 3
fi
# shellcheck source=lib/live-paths.sh
. "$LP_LIB"

# ⛔ THE DOCUMENTED SEAM MUST REACH THE LIBRARY. `REAP_LW_PROC_ROOT` drives the fail-closed arm here and
# in the suite, but the census reads `LP_PROC_ROOT`; unmapped, the documented way to simulate an
# unreadable table would silently read the REAL one (the defect #3278 fixed in the sibling arm).
# A value that is not a process table forces the fail-closed arm rather than reading a different one.
if [ -n "${REAP_LW_PROC_ROOT:-}" ] && [ ! -e "${REAP_LW_PROC_ROOT}/self/cwd" ] && ! ls "${REAP_LW_PROC_ROOT}"/[0-9]*/cwd >/dev/null 2>&1; then
    note "$SCRIPT_NAME: note: REAP_LW_PROC_ROOT=$REAP_LW_PROC_ROOT is not a process table — forcing the fail-closed arm rather than reading a different one"
    LP_CENSUS_UNAVAILABLE=1
fi
export LP_PROC_ROOT="${LP_PROC_ROOT:-${REAP_LW_PROC_ROOT:-/proc}}"

# ── bounded git probe ─────────────────────────────────────────────────────────────────────────────
# ⛔ A HUNG GIT MUST NEVER READ AS AN ANSWER. An empty result from a killed probe would look exactly
# like "clean" or "0 ahead", which are the two readings that permit a removal.
GIT_BIN="${GIT_BIN:-git}"
git_at() { # <dir> <args...> -> stdout; rc from git (124 on timeout/absent)
    local dir="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$GIT_TIMEOUT" "$GIT_BIN" -C "$dir" "$@" 2>/dev/null
    else
        "$GIT_BIN" -C "$dir" "$@" 2>/dev/null
    fi
}

# ── THE FOUR GUARDS (each returns 0 = KEEP, setting GUARD_REASON; 1 = this condition passes) ──────
GUARD_REASON=""

# >>> GUARD:held  (condition 3 — no live holder; the FIRST guard, so a live tree is never even probed)
guard_held() { # <census-file> <canonical-path>
    if lp_path_held "$1" "$2"; then GUARD_REASON="held detail=${LP_HOLD_WHY:-live}"; return 0; fi
    if lp_path_named "$1" "$2"; then GUARD_REASON="held detail=${LP_NAME_WHY:-argv}"; return 0; fi
    return 1
}
# <<< GUARD:held

# >>> GUARD:detached  (condition 4 — a detached HEAD is reported with its sha, never touched)
guard_detached() { # <branch>
    if [ -z "$1" ] || [ "$1" = "HEAD" ]; then GUARD_REASON="detached"; return 0; fi
    return 1
}
# <<< GUARD:detached

# >>> GUARD:dirty  (condition 1 — uncommitted work is the one thing a scheduler must never destroy)
guard_dirty() { # <dirty-entry-count>  ("" = the status probe could not answer)
    case "${1:-}" in
        ''|*[!0-9]*) GUARD_REASON="unprovable detail=status-unreadable"; return 0 ;;
        0) return 1 ;;
        *) GUARD_REASON="dirty entries=$1"; return 0 ;;
    esac
}
# <<< GUARD:dirty

# >>> GUARD:ahead  (condition 2 — no unique work: 0 commits ahead AND provably an ancestor)
guard_ahead() { # <ahead-count> <ancestor:yes|no> <branch>
    case "${1:-}" in
        ''|*[!0-9]*) GUARD_REASON="unprovable detail=ahead-unreadable"; return 0 ;;
        0) : ;;
        *) GUARD_REASON="ahead branch=$3 ahead=$1 ancestor=${2:-?}"; return 0 ;;
    esac
    # 0 ahead but not an ancestor is a contradiction the proof cannot resolve: keep, and say so.
    if [ "${2:-no}" != "yes" ]; then GUARD_REASON="ahead branch=$3 ahead=0 ancestor=no"; return 0; fi
    return 1
}
# <<< GUARD:ahead

printf 'reap-landed-worktrees: pass start mode=%s repos=%s main=%s pid=%s\n' \
    "$MODE_TEXT" "$(printf '%s' "$REPOS" | tr ':' ',')" "$MAIN_REF" "$$"

TOTAL_EXAMINED=0; TOTAL_ELIGIBLE=0; TOTAL_REMOVED=0; TOTAL_FAILED=0; TOTAL_SKIPPED=0; TOTAL_DEFERRED=0
CENSUS_TOTAL=0; REPO_N=0; RC=0
# The rotation offset's home. `REAP_LW_STATE_DIR` is the test seam (a state dir under $HOME is what the
# scheduled pass uses, so a fixture never writes the operator's real offset).
STATEDIR="${REAP_LW_STATE_DIR:-${HOME:-/tmp}/.pi/agent/state}"
OFFSET_FILE="$STATEDIR/reap-landed-worktrees.offset"

# is_member_of <member-list> <path> — 0 when <path> is registered as a worktree OF the repo whose
# `git worktree list --porcelain` output is <member-list>.
# ⛔ `-f <dir>/.git` PROVES A *LINKED* WORKTREE, NOT THAT IT BELONGS TO THIS REPO. A DIFFERENT repo's
# clean, 0-ahead worktree placed under `.worktrees/` therefore passed all four guards (they run
# `git -C <that tree>`, so they answer about ITS origin/main), reached the removal, and had it refused —
# `failed=1`, rc=1, on EVERY pass, which `disk-reaper.sh` folds into the class verdict for ever.
# Pre-existing at depth 1 and NEWLY REACHABLE at depth 2 by this change, so it is closed here.
# ⛔ THE LIST IS READ ONCE PER REPO, BEFORE THE SWEEP, and the test runs in BOTH MODES. A first cut put
# it after the dry-run branch: measured, the DEFAULT mode then printed `WOULD-REMOVE` for a foreign
# worktree and `kept-foreign=0` while `--apply` correctly kept it — a record that advertises a removal it
# will never perform, on the mode the hourly pass actually runs (round-3 review, P3). One read also
# costs less than the per-eligible-candidate probe it replaces.
is_member_of() { # <member-list> <path>
    local want="$2" line
    while IFS= read -r line; do
        [ "$line" = "worktree $want" ] && return 0
    done <<<"$1"
    return 1
}

# is_locked_member <member-list> <path> — 0 when <path>'s record in the `git worktree list --porcelain`
# output <member-list> carries a `locked` attribute; sets IS_LOCKED_REASON to that attribute's value
# ("" when the attribute carries no reason).
# ⛔ THE ATTRIBUTE IS PER RECORD, NOT PER LIST (#4289 review finding 1). A porcelain record is a run of
# `label [value]` lines terminated by a BLANK line, and `locked` is a boolean attribute printed either as
# the bare label or as `locked <reason>` — `git-worktree(1)`, LIST OUTPUT FORMAT: "Some attributes (like
# locked) can be listed as a label only or with a value depending upon whether a reason is available."
# So the scan has to know WHICH record it is in: `grep -qx locked` over the whole list would report EVERY
# candidate locked as soon as one tree on the box is, which would silently stop the pass reaping anything
# — the mirror-image failure of the one this fixes.
# ⛔ IT SETS ITS RESULT IN A GLOBAL, so it must be called DIRECTLY, never in `$( … )`: a subshell throws
# the assignment away and leaves `IS_LOCKED_REASON` empty, which would put a lie in the log rather than
# raise an error.
# ⛔ AND IT IS FAIL-CLOSED IN THE ONLY DIRECTION THAT MATTERS: it answers 0 only for a record it FOUND
# and read a `locked` line on, so a parse that cannot see the attribute can never REMOVE a locked tree.
# It can only fail to protect one, which is exactly the pre-fix behaviour — no regression — and `N8-CONTROL`
# pins that either way.
is_locked_member() { # <member-list> <path>
    local want="$2" line in_record=0
    IS_LOCKED_REASON=""
    while IFS= read -r line; do
        case "$line" in
            '') in_record=0 ;;
            'worktree '*) if [ "${line#worktree }" = "$want" ]; then in_record=1; else in_record=0; fi ;;
            'locked') if [ "$in_record" = 1 ]; then return 0; fi ;;
            'locked '*) if [ "$in_record" = 1 ]; then IS_LOCKED_REASON="${line#locked }"; return 0; fi ;;
        esac
    done <<<"$1"
    return 1
}

# ── per-repo sweep ───────────────────────────────────────────────────────────────────────────────
sweep_repo() { # <repo-path>
    local repo="$1" canon main_sha censusdir census c path br head_ref head_sha head12 ahead anc dirty_n
    local examined=0 eligible=0 removed=0 failed=0 skipped=0 deferred=0 deadline now
    # ⛔ `CANDS` IS DECLARED AS AN ARRAY, NOT AS `""` (measured at the #4258 fix). Under `set -u`,
    # `${#CANDS[@]}` on a SCALAR that was only ever assigned the empty string is `CANDS: unbound
    # variable` — bash 5.2 aborts the whole pass — so a repo whose `.worktrees` exists but holds no
    # LINKED worktree (i.e. a repo this pass has just finished reaping, or one with only plain
    # directories under it) crashed the arm instead of reporting "nothing to do". The empty-array
    # declaration makes the zero case a measured 0. `reap-landed-worktrees.test.sh` F2 now pins it.
    local CANDS=() n_cands=0 off=0 i=0 new_off=0
    local kept_ahead=0 kept_dirty=0 kept_held=0 kept_detached=0 kept_unprovable=0
    local self_pwd now_sha now_dirty why _top _container_had _n nested=0 kept_outside=0 kept_foreign=0 worktrees_canon="" member_list=""
    local kept_locked=0 IS_LOCKED_REASON=""

    canon="$(cd "$repo" 2>/dev/null && pwd -P)" || { note "$SCRIPT_NAME: repo '$repo' is not a directory — skipped"; RC=3; return 1; }
    # ⛔ A REPO WITH NO `.worktrees` IS *SWEPT*, NOT UNSWEEPABLE. The early return below answers the
    # question completely — there is nothing in this repo to decide — and the documented verdict for
    # "nothing qualified" is exit 0, not a refusal. Counting it as unswept made the tail guard report
    # `SKIP reason=no-sweepable-repo` (exit 3) whenever EVERY configured repo happened to have no
    # `.worktrees` directory, which is a healthy box with a young checkout: MEASURED as 7 of the 16 red
    # assertions in `disk-reaper.test.sh`'s chronic 756/772 on main (T14×4, T41c, T61×2 — every fixture
    # `mk_repo` builds has no `.worktrees`), where the entry point folded those 7 into
    # `class=worktree verdict=fail-closed` on passes that had nothing to fail at. The guard still exists
    # for the case it was written for: a repo that cannot be SWEPT at all (not a directory, or a
    # fail-closed arm below).
    # ⛔ `emit`, NOT `say` — this branch also carries the #2910 rename (the `say` helper is /usr/bin/say
    # on macOS, i.e. TTS on the speaker; `tests/no-tts/run.sh` forbids the name). Resolved by hand at the
    # consolidation merge, not by picking a side of the conflict.
    # ⛔ BUT "HAS NO `.worktrees`" IS ONLY A SWEEP IF THE PATH IS A REPO AT ALL (#4258 review, P1).
    # `REPO_N` is the tail guard's datum (`none of the configured repos could be swept` → exit 3), so
    # counting ANY directory that merely lacks `.worktrees` re-opens the false PASS this arm exists to
    # close: a stale `--repo`/`REAP_LW_REPOS` entry pointing at a real directory (a repo whose `.git`
    # was removed, a scratch parent, a typo that resolves), or a repo the reaper was misconfigured for,
    # would report `pass complete … examined=0 REMOVED=0` and exit 0 — a completed sweep over something
    # that was never examined, folded by `disk-reaper.sh` into `verdict_worktree=ok`. Nothing is
    # deleted there, but the RECORD lies about a deletion tool, which is the one thing a deletion
    # tool's record may not do. So the repo is PROVED first: a git checkout with no `.worktrees` is a
    # healthy young checkout (swept, exit 0); a path that is not a checkout keeps the refusal.
    if [ ! -d "$canon/.worktrees" ]; then
        # ⛔ AND `rev-parse --git-dir` ALONE IS NOT ENOUGH (#4258 review 2, P2). It SUCCEEDS in three
        # shapes that are not the named repo: a SUBDIRECTORY of a checkout (it returns the parent's git
        # dir), a BARE repo (nothing to sweep, no work tree), and any directory when `GIT_DIR` is
        # inherited from the environment. All three would print `pass complete … examined=0` and exit 0 —
        # the same "completed sweep over something that was never examined" this block exists to close.
        # ⛔ TWO OF THE THREE ARE DECIDED HERE: the path must BE the top level. MEASURED (#4258 review 7,
        # git 2.43): `--is-bare-repository` is NOT a second condition here, because git couples the two —
        # a bare repo has no work tree, so `--show-toplevel` dies on it (`fatal: this operation must be
        # run in a work tree`) and `_top` is empty. Probed: bare, bare+`core.worktree`, `.git`-FILE
        # pointing at a bare gitdir, a directory INSIDE a bare repo, and `GIT_CEILING_DIRECTORIES` all
        # fail `--show-toplevel`; and `GIT_DIR=<non-bare>/.git` gives `_top == canon` with bare=false.
        # NO shape yields `_top == canon` AND bare == true, so a separate bare term was dead code that
        # read as protection — deleting it reddened no arm, which is why it is gone. ⚠️ AND THIS TEST IS
        # NOT WHAT COVERS AN INHERITED `GIT_DIR`, whatever the shape looks like: MEASURED, with
        # `GIT_DIR=<a repo>/.git` pointed at a PLAIN directory, `--show-toplevel` answers THAT DIRECTORY
        # (i.e. `_top == canon`) and `--is-bare-repository` answers `false`, so this test PASSES for a
        # directory that is not a checkout at all. The `unset GIT_DIR …` scrub at the top of the script is
        # the SOLE defence for that shape (and the test's own arm exports `GIT_DIR` precisely because no
        # probe here can see it) — see the measured note beside the scrub.
        _top="$(git_at "$canon" rev-parse --show-toplevel 2>/dev/null || true)"
        if [ "$_top" != "$canon" ]; then
            note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — '$canon' is not a git checkout's top level (not a checkout, a subdirectory of one, or bare); nothing was reaped (exit 3)"
            emit "SKIP reason=no-sweepable-repo repo=$canon"
            RC=3; return 1
        fi
        emit "reading repo=$canon worktrees=none (no .worktrees directory — nothing to reap)"
        REPO_N=$((REPO_N + 1))
        return 0
    fi

    # ⛔ THE MAIN REF IS THE PROOF. If it cannot be resolved, NOTHING in this repo can be shown to have
    # landed, so the pass refuses the repo instead of degrading to a per-row guess.
    main_sha="$(git_at "$canon" rev-parse --verify --quiet "$MAIN_REF^{commit}")" || main_sha=""
    if [ -z "$main_sha" ]; then
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — main ref '$MAIN_REF' does not resolve in $canon; nothing in this repo was reaped (exit 3)"
        emit "SKIP reason=main-unresolved repo=$canon main=$MAIN_REF"
        RC=3; return 1
    fi

    # Indicator 3 (#4194): each pass prints the reading it used.
    emit "reading repo=$canon main=$MAIN_REF@$(printf '%s' "$main_sha" | cut -c1-12) mode=$MODE_TEXT"

    censusdir="$(mktemp -d "${TMPDIR:-/tmp}/reap-landed.XXXXXX")" || {
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — no scratch dir under ${TMPDIR:-/tmp}; nothing was reaped (exit 3)"
        emit "SKIP reason=scratch-unwritable repo=$canon"; RC=3; return 1; }
    census="$censusdir/live-paths.tsv"
    if ! lp_census "$censusdir" >/dev/null 2>&1; then
        rm -rf "$censusdir" 2>/dev/null
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — the process census is unreadable (mechanism=${LP_CENSUS_MECH:-none}); no tree can be proven holder-free, so nothing was reaped (exit 3)"
        emit "SKIP reason=census-unreadable repo=$canon"
        RC=3; return 1
    fi
    CENSUS_TOTAL=$((CENSUS_TOTAL + ${LP_CENSUS_ROWS:-0}))
    # ⛔ MEMBERSHIP IS PROVEN ONCE, FOR THE WHOLE REPO, IN BOTH MODES (see `is_member_of`). An unreadable
    # list cannot prove a SINGLE candidate belongs here, so the repo is refused rather than swept — the
    # same fail-closed shape as the census and the main ref.
    if ! member_list="$(git_at "$canon" worktree list --porcelain)" || [ -z "$member_list" ]; then
        rm -rf "$censusdir" 2>/dev/null
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — 'git worktree list' answered nothing for $canon, so no candidate can be shown to belong to this repo; nothing was reaped (exit 3)"
        emit "SKIP reason=member-list-unreadable repo=$canon"
        RC=3; return 1
    fi
    self_pwd="$(pwd -P)"
    deadline=$(( $(date +%s) + BUDGET_SECONDS ))

    # ── CANDIDATES: TWO LEVELS, BECAUSE THE FLEET'S OWN RULE PRESCRIBES THE SECOND ─────────────
    # ⛔ `**/.worktrees/*` IS NOT ONE LEVEL (#4194, MEASURED 2026-12-01 on cmux). The directory this arm
    # exists for holds TWO layouts, and the fleet's own durable-paths rule prescribes the SECOND:
    #
    #   <repo>/.worktrees/<name>          the older shape                            161 linked on one repo
    #   <repo>/.worktrees/<type>/<name>   `<repo>/.worktrees/<type>/<name>` (AGENTS.md)  39 on that repo
    #
    # A DEPTH-1-ONLY WALK CANNOT SEE THE SECOND, and this was measured rather than reasoned: `<type>`
    # (`fix/`, `feat/`, `docs/`, `chore/` …) is not itself a linked worktree, so it fell through to
    # `skipped` and EVERY tree beneath it was invisible — including this lane's own checkout
    # (`agent-infra/.worktrees/fix/worktree-4194`) — while the pass reported a clean `examined=` over the
    # trees it could see. A reaper blind to the layout its own instruction file mandates is the
    # inert-enforcer shape this family exists to remove.
    #
    # ⛔ THE WALK IS BOUNDED AT TWO AND BUILT FROM PLAIN GLOBS — one `readdir` per level, no `find` (the
    # sibling arm measured `find -maxdepth` over a scratch tree at ~450 forks per pass, and the class blew
    # its bound). DEPTH 3+ IS NOT TRAVERSED — a DECLARED BOUND, not a claim about the fleet: I measured
    # two layouts on one checkout, not that no box ever creates a third, and an unbounded descent is how
    # a reaper stops being able to say what it examined. `skipped` counts entries that YIELDED NOTHING —
    # a container that produced a candidate was swept and is not counted, so the figure is not "entries
    # that are not checkouts" (measured: this checkout has 9 non-checkout entries under `.worktrees` and
    # the pass prints `skipped=4`, because five of them yielded candidates).
    #
    # ⛔ A CANDIDATE IS A **LINKED** WORKTREE — `<dir>/.git` is a FILE. That test is what the family
    # already uses, and `-e` (any `.git`) is WRONG in a way that costs a permanent class failure: a nested
    # CLONE under `.worktrees/data/` has `.git` as a DIRECTORY, so it passed every guard (its own
    # `origin/main`, clean, 0 ahead) and then `git worktree remove` refused it (rc=128, "not a working
    # tree") — MEASURED: `failed=1 … rc=1` on EVERY pass for a healthy repo, which `disk-reaper.sh`
    # folds into `verdict_worktree` for ever. Reviewer finding, confirmed by re-running it.
    #
    # ⛔ AND A SYMLINKED ENTRY IS SKIPPED AT BOTH LEVELS. `[ -d ]` follows symlinks, so
    # `.worktrees/tmplink -> /tmp` made the descent enumerate `/tmp`'s children and an `--apply` pass
    # REMOVED a worktree that lived outside this repo (MEASURED by the reviewer; `-L` is the fix). The
    # containment check in the probe loop is a belt for a directory REPLACED BY A SYMLINK between the
    # readdir and the probe — a race, and ONLY a race: `pwd -P` reports a MOUNT POINT as itself, so a bind
    # mount at `.worktrees/<type>` stays under `worktrees_canon` and that test cannot see it.
    for c in "$canon"/.worktrees/*; do
        [ -d "$c" ] || continue
        if [ -L "$c" ]; then skipped=$((skipped + 1)); continue; fi
        if [ -f "$c/.git" ]; then
            CANDS=(${CANDS[@]:+"${CANDS[@]}"} "$c")
            continue
        fi
        _container_had=0
        for _n in "$c"/*/; do
            _n="${_n%/}"
            [ -L "$_n" ] && continue
            [ -f "$_n/.git" ] || continue
            CANDS=(${CANDS[@]:+"${CANDS[@]}"} "$_n")
            _container_had=1; nested=$((nested + 1))
        done
        if [ "$_container_had" = 0 ]; then
            # ⛔ AN UNENUMERABLE ENTRY IS NOT A BENIGN ONE (#4289 review F2, MEASURED). The `-r`/`-x`
            # refusal below covers `$canon/.worktrees` itself, but a SECOND-LEVEL container that
            # cannot be listed — a level this very change introduced as TRAVERSED — makes its own
            # `for _n in "$c"/*/` yield nothing, leaves `_container_had=0`, and was folded into
            # `skipped`, which cannot distinguish it from a plain data directory (`skipped` is "entries
            # that YIELDED no candidate", by this block's own definition). MEASURED on a repo holding
            # `.worktrees/fix/deep` and `.worktrees/shallow`: baseline `examined=2`; after
            # `chmod 000 .worktrees/fix` → `examined=1 skipped=1 … pass complete`, rc=0, and `fix/deep`
            # is never named — a completed sweep over a population the pass never saw, which
            # `disk-reaper.sh` folds into `verdict_worktree=ok` because it reads `REMOVED=`/rc, not
            # `skipped=`. Nothing is destroyed on this path (nothing unseen can be removed); the RECORD
            # lies, and that is the one thing a deletion tool's record may not do. So it REFUSES — the
            # same fail-closed answer as an unreadable `.worktrees`, and the test is the same access
            # test: `-r` to list, `-x` to descend (under uid 0 both are true because uid 0 really can
            # enumerate, so this never becomes a false block there).
            if [ ! -r "$c" ] || [ ! -x "$c" ]; then
                rm -rf "$censusdir" 2>/dev/null
                note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — '$c' under $canon cannot be enumerated (listing needs read, descending needs search), so no candidate under it can be proved; nothing was reaped (exit 3)"
                emit "SKIP reason=container-unreadable repo=$canon path=$c"
                RC=3; return 1
            fi
            skipped=$((skipped + 1))
        fi
    done
    # ⛔ THE CONTAINMENT BELT MUST NOT BE DISABLEABLE BY AN UNPROVABLE CANONICAL PATH (#4289 review
    # finding 2) — this is the recorded `#3268` decision applied to the belt: FAIL CLOSED ON UNREADABLE
    # STATE, NEVER GUESS. The belt below is `case "$path/" in "$worktrees_canon"/*)`, and with an EMPTY
    # `worktrees_canon` that pattern degenerates to `/*`, which matches EVERY path: an unset canonical
    # path does not make the belt refuse, it stops the belt being a belt. The pre-fix code therefore
    # gated the belt on `[ -n "$worktrees_canon" ]`, which turned an unestablishable canon into a SILENT
    # no-op — a `cd` failure (mode bits, or `.worktrees` replaced between the readdir and this line)
    # removed the arm's second line of defence against the P1 path escape, with no SKIP line, and
    # `kept-outside=` merely stopped appearing in the SUMMARY. Nothing said anything.
    # ⛔ THE TWO HALVES ARE FIXED TOGETHER AND THAT PAIRING IS THE FIX: an empty canon is refused HERE,
    # before a single candidate is examined, and the belt below is UNCONDITIONAL — so there is no code
    # path on which the belt can be skipped, and no pattern on which it can degenerate to `/*`.
    #
    # ⛔ AND THE SAME FAIL-CLOSED TREATMENT FOR A `.worktrees` THAT CANNOT BE ENUMERATED. A directory
    # without search (`--x`) or without read (`r--`) permission makes the readdir above yield NOTHING,
    # and the pass then prints `examined=0 … pass complete` and exits 0 — a completed sweep over a
    # population it never saw, which is the false PASS the `#4258` review-2 block above exists to close.
    # The test is `-r`/`-x` — what LISTING and TRAVERSING actually need — not a mode comparison, and
    # under uid 0 both are true because uid 0 really can enumerate, so this is not a false block there.
    if [ ! -r "$canon/.worktrees" ] || [ ! -x "$canon/.worktrees" ]; then
        rm -rf "$censusdir" 2>/dev/null
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — '$canon/.worktrees' cannot be enumerated (listing needs read, descending needs search); no candidate population can be proved, so nothing was reaped (exit 3)"
        emit "SKIP reason=worktrees-unreadable repo=$canon"
        RC=3; return 1
    fi
    worktrees_canon="$(cd "$canon/.worktrees" 2>/dev/null && pwd -P)" || worktrees_canon=""
    # >>> BELT:canon-refusal  (the sentinel is for `N7`'s revert mutant: the PRE-FIX shape of this fix is
    #     exactly these lines ABSENT plus the `-n` gate back on the belt, and a mutant that had to be
    #     hand-written would be a second implementation of the thing under test)
    if [ -z "$worktrees_canon" ]; then
        rm -rf "$censusdir" 2>/dev/null
        note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — '$canon/.worktrees' has no canonical path, so containment cannot be proved for any candidate; nothing was reaped (exit 3)"
        emit "SKIP reason=worktrees-canon-unprovable repo=$canon"
        RC=3; return 1
    fi
    # <<< BELT:canon-refusal
    n_cands=${#CANDS[@]}

    # ── ROTATION (#4194: "runs on the cell cadence") ─────────────────────────────────────────────
    # ⛔ A TIME BUDGET WITH A FIXED START ORDER STARVES ITS TAIL FOR EVER: the same entries are examined
    # first on every pass and the same tail is deferred on every pass, so the trees that most need a
    # decision are the ones that never get one. The pass therefore resumes WHERE THE LAST ONE STOPPED —
    # the shape `pi-reap-worktrees.sh` already prints as `ROTATE on=1 offset=N total=M` — and the offset
    # advances by the number examined, so a full cycle covers every tree in `ceil(n / per-pass)` passes.
    # The offset file is best-effort: an unwritable state dir loses rotation (the pass still runs), it
    # never blocks a sweep.
    off=0
    if [ -n "$OFFSET_FILE" ] && [ -r "$OFFSET_FILE" ]; then
        off="$(head -1 "$OFFSET_FILE" 2>/dev/null)"
        case "$off" in ''|*[!0-9]*) off=0 ;; esac
    fi
    [ "$n_cands" -gt 0 ] && off=$(( off % n_cands )) || off=0
    [ "$n_cands" -gt 0 ] && emit "ROTATE on=1 offset=$off total=$n_cands offset-file=${OFFSET_FILE:-none}"

    i=0
    while [ "$i" -lt "$n_cands" ]; do
        c="${CANDS[$(( (off + i) % n_cands ))]}"
        i=$((i + 1))
        examined=$((examined + 1))
        # ⛔ THE BUDGET IS CHECKED BEFORE ANY PROBE, so a spent pass costs O(1) per remaining entry.
        now=$(date +%s)
        if [ "$now" -ge "$deadline" ]; then
            deferred=$((deferred + 1)); emit "DEFERRED path=$c reason=budget (the pass spent its ${BUDGET_SECONDS}s)"; continue
        fi
        path="$(cd "$c" 2>/dev/null && pwd -P)" || { kept_unprovable=$((kept_unprovable + 1)); emit "KEPT reason=unprovable path=$c detail=no-canonical-path"; continue; }

        # ⛔ CONTAINMENT, BEFORE ANY PROBE: the candidate's PHYSICAL path must sit inside THIS repo's
        # `.worktrees`. `-L` already refuses a symlinked entry, so this is the belt for a directory
        # REPLACED BY A SYMLINK between the readdir and this line — a race, and ONLY a race: `pwd -P`
        # reports a MOUNT POINT as itself, so a bind mount at `.worktrees/<type>` is still under
        # `worktrees_canon` and this test cannot see it (a reviewer measured the semantics; the first
        # draft of this comment claimed the mount case and was wrong). It is a KEEP, and `kept-outside`
        # reports it, because a removal here is a removal from somebody else's tree.
        # ⛔ UNCONDITIONAL — the `[ -n "$worktrees_canon" ]` gate is GONE (#4289 review finding 2).
        # `worktrees_canon` is PROVED non-empty before this loop starts (see `reason=worktrees-canon-
        # unprovable` above), so the pattern below cannot degenerate to `/*`, and a gate — any gate — is
        # a code path on which the belt does not run. A `cd` failure used to take it silently; it now
        # refuses the repo instead.
        case "$path/" in
            "$worktrees_canon"/*) : ;;
            *) kept_outside=$((kept_outside + 1)); emit "KEPT reason=outside-worktrees path=$path"; continue ;;
        esac

        # Self-protection: never this pass's own tree.
        case "$self_pwd/" in
            "$path/"*) emit "KEPT reason=self path=$path"; continue ;;
        esac

        # ⛔ A LOCKED WORKTREE IS EXPLICITLY NOT-REAPABLE — ITS OWN NAMED STATE, NOT A FAILURE (#4289
        # review finding 1). `git worktree lock` is the operator's signal that a tree must not be pruned,
        # moved or deleted: git-worktree(1) — "This also prevents it from being moved or deleted" — and
        # removal needs `--force` TWICE. `git worktree list --porcelain` already carries that signal as a
        # `locked` / `locked <reason>` line on the record this pass read ONCE, for the whole repo, at
        # `:399` (`member_list="$(git_at "$canon" worktree list --porcelain)"`). The membership gate at
        # the bottom of this loop discarded it, so an otherwise eligible
        # locked tree reached `git worktree remove` — which is NEVER `--force` here — was REFUSED
        # (MEASURED, git 2.43.0: rc=128, "cannot remove a locked working tree"), and produced
        # `failed=1`, rc=1 on EVERY pass; `disk-reaper.sh`'s `delegate_rc worktree 1`→`3` then pins
        # `class=worktree` fail-closed FOR EVER, which blocks the very lane progress this arm exists to
        # serve. A clean, 0-ahead, ancestor, holder-free locked tree is the only way to reach that
        # refusal, so the classification below is the whole fix.
        # ⛔ THREE STATES, THREE DIFFERENT ANSWERS — they are not the same question:
        #   record says `locked`        ⇒ DO NOT REAP. A deliberate operator decision, so it is a KEEP in
        #                                 its own bucket (`kept-locked`) and it does not fail the pass.
        #   record is ours, no `locked` ⇒ normal classification: the four guards decide.
        #   no record at all            ⇒ NOT OURS — kept, named `reason=foreign-worktree`, below.
        # "locked ⇒ do not reap" and "cannot classify ⇒ refuse" are therefore never conflated: the first
        # is a decision this pass can state, the second is the fail-closed default it falls back to.
        # ⛔ CHECKED HERE, BEFORE THE PROBES, on purpose: a locked tree is not reapable by definition, so
        # paying `rev-list`/`merge-base`/`status` (hundreds of thousands of files in a lane's `.venv`) for
        # it is work whose answer is already known — and it is checked BEFORE the dry-run branch for the
        # reason N6 records: a mode-dependent classification is a record that lies in one of the modes.
        if is_locked_member "$member_list" "$path"; then
            kept_locked=$((kept_locked + 1))
            emit "KEPT reason=locked-worktree path=$path detail=${IS_LOCKED_REASON:-none}"
            continue
        fi

        if guard_held "$census" "$path"; then
            kept_held=$((kept_held + 1)); emit "KEPT reason=$GUARD_REASON path=$path"; continue
        fi

        head_ref="$(git_at "$path" rev-parse --symbolic-full-name HEAD)" || head_ref=""
        case "$head_ref" in
            refs/heads/*) br="${head_ref#refs/heads/}" ;;
            HEAD) br=HEAD ;;
            *) kept_unprovable=$((kept_unprovable + 1)); emit "KEPT reason=unprovable path=$path detail=no-ref"; continue ;;
        esac
        head_sha="$(git_at "$path" rev-parse --verify --quiet 'HEAD^{commit}')" || head_sha=""
        if [ -z "$head_sha" ]; then
            kept_unprovable=$((kept_unprovable + 1)); emit "KEPT reason=unprovable path=$path detail=no-head"; continue
        fi
        head12="${head_sha:0:12}"

        if guard_detached "$br"; then
            kept_detached=$((kept_detached + 1)); emit "KEPT reason=detached path=$path head=$head12 owner=pi-reap-worktrees"; continue
        fi

        dirty_n=""   # assigned by the expensive guard below

        # THE CHEAP PROOF RUNS FIRST. `rev-list --count` + `merge-base` are index-free and cost
        # milliseconds, while `git status` walks every untracked directory (a lane's `.venv` is a
        # hundred thousand files). MEASURED 2026-11-22 on cmux: with `status` in front of both proofs a
        # 39-tree pass exhausted its 300 s budget after 20 rows; 13 of the 20 kept rows were `ahead`,
        # which the status probe could not have changed. Ordering condition 2 before condition 1 costs
        # nothing in safety — both are KEEPs, and the counters stay disjoint (an ahead tree is counted
        # `kept-ahead` whatever its working-tree state).
        # BOTH readings are taken and printed: the count is the reading #4194 names, ancestry is the
        # proof the incumbent uses. Anything unreadable is NOT zero.
        ahead="$(git_at "$path" rev-list --count "$MAIN_REF..$head_ref")" || ahead=""
        anc="no"
        if git_at "$path" merge-base --is-ancestor "$head_sha" "$MAIN_REF" >/dev/null 2>&1; then anc="yes"; fi
        if guard_ahead "$ahead" "$anc" "$br"; then
            kept_ahead=$((kept_ahead + 1)); emit "KEPT reason=$GUARD_REASON path=$path"
            continue
        fi

        dirty_n="$(git_at "$path" status --porcelain | head -100 | wc -l | tr -d ' ')" || dirty_n=""
        if guard_dirty "$dirty_n"; then
            kept_dirty=$((kept_dirty + 1)); emit "KEPT reason=$GUARD_REASON path=$path"
            continue
        fi

        # ⛔ BEFORE the dry-run branch: a mode-dependent classification is a record that lies in the
        # DEFAULT mode (round-3 review).
        if ! is_member_of "$member_list" "$path"; then
            kept_foreign=$((kept_foreign + 1))
            emit "KEPT reason=foreign-worktree path=$path (not registered to $canon as a worktree — worktree remove would be refused on every pass)"
            continue
        fi

        eligible=$((eligible + 1))
        if [ "$DRY_RUN" = 1 ]; then
            emit "WOULD-REMOVE path=$path branch=$br head=$head12 ahead=0 ancestor=yes"
            continue
        fi

        # ── RE-PROBE IMMEDIATELY BEFORE THE FORK (TOCTOU) ──────────────────────────────────────
        # The classification can be minutes old by the time a late row is removed, and the properties
        # that make removal safe are exactly the ones a lane can change in that window.
        why=""
        now_dirty="$(git_at "$path" status --porcelain | head -100 | wc -l | tr -d ' ')" || now_dirty=""
        case "${now_dirty:-}" in ''|*[!0-9]*) why="re-probe-unreadable" ;; esac
        if [ -z "$why" ] && [ "$now_dirty" -gt 0 ]; then why="became-dirty(entries=$now_dirty)"; fi
        if [ -z "$why" ]; then
            if ! lp_census "$censusdir" >/dev/null 2>&1; then
                why="census-unreadable-at-fork"
            elif lp_path_held "$census" "$path" || lp_path_named "$census" "$path"; then
                why="held-at-fork"
            fi
        fi
        if [ -z "$why" ]; then
            # A reviewer can detach at the same commit. Only the registered
            # reaper can verify that a detached head has no open PR.
            now_sha="$(git_at "$path" rev-parse HEAD --symbolic-full-name HEAD)" || now_sha=""
            case "$now_sha" in
                '') why="head-unreadable-at-fork" ;;
                "$head_sha"$'\n'"$head_ref") : ;;
                *) why="head-moved" ;;
            esac
        fi
        if [ -n "$why" ]; then
            kept_dirty=$((kept_dirty + 1)); emit "KEPT reason=re-probe path=$path detail=$why"; continue
        fi

        # `git worktree remove` — NEVER `--force`. It refuses a dirty tree a second time (belt and
        # braces: the guard above already answered), and it removes the admin record with the
        # directory, so no `git worktree prune` is ever owed. The BRANCH REF IS KEPT.
        if git_at "$canon" worktree remove "$path" >/dev/null 2>&1; then
            removed=$((removed + 1)); emit "REMOVED path=$path branch=$br head=$head12 ahead=0"
        else
            failed=$((failed + 1)); emit "FAILED path=$path branch=$br detail=worktree-remove-refused"; RC=1
        fi
    done
    # The next pass starts where this one stopped: the entries that were PROBED, not the deferred tail.
    if [ -n "$OFFSET_FILE" ] && [ "$n_cands" -gt 0 ]; then
        new_off=$(( (off + examined - deferred) % n_cands ))
        mkdir -p "$(dirname "$OFFSET_FILE")" 2>/dev/null
        if printf '%s\n' "$new_off" >"$OFFSET_FILE.tmp.$$" 2>/dev/null; then
            mv -f "$OFFSET_FILE.tmp.$$" "$OFFSET_FILE" 2>/dev/null || rm -f "$OFFSET_FILE.tmp.$$"
        fi
    fi
    rm -rf "$censusdir" 2>/dev/null

    TOTAL_EXAMINED=$((TOTAL_EXAMINED + examined)); TOTAL_ELIGIBLE=$((TOTAL_ELIGIBLE + eligible))
    TOTAL_REMOVED=$((TOTAL_REMOVED + removed)); TOTAL_FAILED=$((TOTAL_FAILED + failed))
    TOTAL_SKIPPED=$((TOTAL_SKIPPED + skipped)); REPO_N=$((REPO_N + 1)); TOTAL_DEFERRED=$((TOTAL_DEFERRED + deferred))

    emit "SUMMARY class=landed-worktree repo=$canon mode=$MODE_TEXT examined=$examined eligible=$eligible removed=$removed kept=$((examined - removed - failed - deferred)) kept-ahead=$kept_ahead kept-dirty=$kept_dirty kept-held=$kept_held kept-detached=$kept_detached kept-unprovable=$kept_unprovable skipped=$skipped deferred=$deferred failed=$failed budget=${BUDGET_SECONDS}s main=$MAIN_REF@$(printf '%s' "$main_sha" | cut -c1-12) nested=$nested kept-outside=$kept_outside kept-foreign=$kept_foreign kept-locked=$kept_locked"
    [ "$failed" -gt 0 ] && RC=1
    return 0
}

if [ -z "$REPOS" ]; then
    note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — no repo to scan (pass --repo PATH, or set REAP_LW_REPOS); nothing was reaped (exit 3)"
    emit "SKIP reason=no-repo"
    exit 3
fi

OLDIFS="$IFS"; IFS=':'
for r in $REPOS; do
    [ -n "$r" ] || continue
    sweep_repo "$r"
done
IFS="$OLDIFS"

if [ "$REPO_N" = 0 ]; then
    note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — none of the configured repos could be swept; nothing was reaped (exit 3)"
    emit "SKIP reason=no-sweepable-repo"
    exit 3
fi

# The caller's attribution datum (disk-reaper reads `REMOVED=<n>` beside its df reading), and the
# per-condition counters #4194 asks for, on one line a log reader can grep.
emit "reap-landed-worktrees: pass complete mode=$MODE_TEXT REMOVED=$TOTAL_REMOVED eligible=$TOTAL_ELIGIBLE examined=$TOTAL_EXAMINED failed=$TOTAL_FAILED skipped=$TOTAL_SKIPPED deferred=$TOTAL_DEFERRED census_rows=$CENSUS_TOTAL budget=${BUDGET_SECONDS}s"
exit "$RC"
