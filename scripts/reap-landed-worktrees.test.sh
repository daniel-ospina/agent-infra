#!/usr/bin/env bash
# reap-landed-worktrees.test.sh — the four conditions of #4194, each with its OWN mutation.
#
# Run: bash scripts/reap-landed-worktrees.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ WHAT THIS SUITE EXISTS TO PROVE. #4194's acceptance list is a predicate, so green is not enough:
# "merged+clean -> removed; 0-ahead+clean -> removed; ahead>0 -> kept; dirty -> kept; detached ->
# reported, untouched; unreadable holder -> kept", plus "mutation-test each condition: deleting the
# guard reddens that specific arm". A suite that only asserts the happy path would stay green if a
# guard were deleted, so EVERY one of the four conditions is (a) asserted on a passing run and (b)
# re-run against a copy of the script with THAT guard's body replaced by `return 1` (never keep),
# where the case must FAIL. The markers `# >>> GUARD:<name>` … `# <<< GUARD:<name>` exist for that
# deletion — the mutant is produced mechanically, not by a hand-written second copy.
#
# ONE fixture carries all five classifications at once, which is deliberate: it also proves the
# counters are DISJOINT (one tree per bucket) and that the eligible tree is still reached with four
# keeps ahead of it in sort order.
#
# The process table is a SYNTHETIC `/proc` (the library's `LP_PROC_ROOT` seam) so the holder case is
# deterministic on every host: no `sleep` to race, no dependence on whether the box has `/proc`.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SUT="$HERE/reap-landed-worktrees.sh"
LIB="$HERE/lib/live-paths.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/reap-landed-test.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
cleanup() { rm -rf "$T"; }
trap cleanup EXIT INT TERM

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

assert_contains() { # <haystack> <needle> <label>
    case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 — wanted '$2' in output: $1" ;; esac
}
assert_absent() { # <haystack> <needle> <label>
    case "$1" in *"$2"*) bad "$3 — did NOT want '$2' in output: $1" ;; *) ok "$3" ;; esac
}
assert_eq() { # <actual> <expected> <label>
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 — got '$1', wanted '$2'"; fi
}

OUT=""; SUT_RC=0
# ⛔ THE SUT IS RUN WITH GIT'S REPO-DISCOVERY ENV SCRUBBED (#4258 review 3). A caller that exports
# `GIT_DIR` (a git hook, a lane shell, `git -C` wrappers) would otherwise retarget every probe INSIDE the
# script, and — before the script scrubbed it itself — flipped these arms' verdicts without a line of the
# tool changing. The script's own scrub is exercised deliberately by one arm below (GIT_DIR set on
# purpose), so this pin is about the OTHER arms measuring the tree rather than the caller's shell.
GITENV="-u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE"
run_sut() { # <base-dir|-> [args...]   base '-' means "no synthetic process table"
    local base="$1"; shift
    if [ "$base" = "-" ]; then
        # shellcheck disable=SC2086
        OUT="$(env $GITENV -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_STATE_DIR="$base" \
                    bash "$SUT" "$@" 2>&1)"
    else
        # shellcheck disable=SC2086
        OUT="$(env $GITENV -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_PROC_ROOT="$base/proc" \
                    REAP_LW_STATE_DIR="$base/state" bash "$SUT" "$@" 2>&1)"
    fi
    SUT_RC=$?
}

# ── fixture ─────────────────────────────────────────────────────────────────────────────────────
R=""
mkfixture() { # <base> -> $R is the fixture repo
    local base="$1"
    R="$base/repo"
    mkdir -p "$R" || return 1
    git init -q "$R" || return 1
    git -C "$R" config user.email "t@example.com"; git -C "$R" config user.name "t"
    printf '.worktrees/\n' >"$R/.gitignore"
    printf 'one\n' >"$R/a.txt"
    git -C "$R" add .gitignore a.txt && git -C "$R" commit -qm one || return 1
    # origin/main: the proof ref. No network, no remote — the ancestry question is local.
    git -C "$R" update-ref refs/remotes/origin/main HEAD || return 1

    # 0-ahead + clean (the ELIGIBLE row)
    git -C "$R" worktree add -q -b fix/landed "$R/.worktrees/landed" HEAD || return 1
    # ahead>0 + clean
    git -C "$R" worktree add -q -b feat/ahead "$R/.worktrees/ahead" HEAD || return 1
    printf 'two\n' >"$R/.worktrees/ahead/b.txt"
    git -C "$R/.worktrees/ahead" add b.txt && git -C "$R/.worktrees/ahead" commit -qm ahead || return 1
    # dirty (untracked only — `git worktree remove` refuses tracked changes too, but untracked is the
    # case `git status --porcelain` must catch before git ever refuses)
    git -C "$R" worktree add -q -b fix/dirty "$R/.worktrees/dirty" HEAD || return 1
    printf 'wip\n' >"$R/.worktrees/dirty/untracked.txt"
    # detached
    git -C "$R" worktree add -q --detach "$R/.worktrees/detached" HEAD || return 1
    # held by a live process (synthetic /proc: pid 11 has its cwd inside the tree)
    git -C "$R" worktree add -q -b fix/held "$R/.worktrees/held" HEAD || return 1
    mkdir -p "$base/proc/11" "$base/proc/self" || return 1
    ln -s "$R/.worktrees/held" "$base/proc/11/cwd"
    ln -s / "$base/proc/11/exe"
    ln -s / "$base/proc/self/cwd"
    printf 'sh\0-c\0:\0' >"$base/proc/11/cmdline"
    # a plain directory that is NOT a linked worktree: never a candidate
    mkdir -p "$R/.worktrees/notaworktree"
    printf 'data\n' >"$R/.worktrees/notaworktree/keep.txt"
    return 0
}

newbase() { mktemp -d "$T/$1.XXXXXX"; }

# ── A. classification: one tree per bucket, disjoint counters, eligible reached ─────────────────
A="$(newbase A)"; mkfixture "$A" || { echo "fixture failed" >&2; exit 1; }
run_sut "$A" --repo "$R"
assert_eq "$SUT_RC" 0 "A: a dry-run pass exits 0"
assert_contains "$OUT" "kept-held=1"   "A: live holder -> kept-held"
assert_contains "$OUT" "kept-dirty=1"  "A: dirty tree -> kept-dirty"
assert_contains "$OUT" "kept-detached=1" "A: detached tree -> kept-detached"
assert_contains "$OUT" "kept-ahead=1"  "A: branch with commits -> kept-ahead"
assert_contains "$OUT" "kept-unprovable=0" "A: every tree was decidable"
assert_contains "$OUT" "eligible=1"    "A: exactly the landed tree is eligible"
assert_contains "$OUT" "removed=0"     "A: a dry-run removes nothing"
assert_contains "$OUT" "skipped=1"     "A: the non-worktree directory is skipped, not examined"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/landed" "A: the 0-ahead tree is named"
assert_contains "$OUT" "reading repo=" "A: the pass prints the reading it used"
assert_contains "$OUT" "main=origin/main@" "A: the reading names the main ref AND its sha"
assert_contains "$OUT" "reason=detached path=$R/.worktrees/detached head=" "A: a detached tree is REPORTED WITH ITS SHA"
assert_contains "$OUT" "reason=held"   "A: the holder reason names the witness"
assert_contains "$OUT" "reason=ahead branch=feat/ahead ahead=1 ancestor=no" "A: an ahead row prints both readings"

# ── B. the default is dry-run (no flag, and REAP_LW_DRY_RUN unset) ──────────────────────────────
B="$(newbase B)"; mkfixture "$B" || exit 1
run_sut "$B" --repo "$R"
assert_contains "$OUT" "mode=dry-run" "B: no mode flag means dry-run"
[ -d "$R/.worktrees/landed" ] && ok "B: the eligible tree is still on disk" || bad "B: dry-run removed a tree"

# ── C. --apply: the checkout goes, the BRANCH REF STAYS, the admin record goes ──────────────────
C="$(newbase C)"; mkfixture "$C" || exit 1
run_sut "$C" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "C: an apply pass exits 0"
assert_contains "$OUT" "REMOVED path=$R/.worktrees/landed" "C: the landed checkout is removed"
assert_contains "$OUT" "removed=1" "C: the pass ledger says 1"
[ -d "$R/.worktrees/landed" ] && bad "C: the directory survived --apply" || ok "C: the checkout directory is gone"
git -C "$R" rev-parse --verify --quiet refs/heads/fix/landed >/dev/null \
    && ok "C: the branch ref is KEPT (#4194: removing a worktree must not delete a ref)" \
    || bad "C: the branch ref was deleted"
git -C "$R" worktree list --porcelain | grep -qxF "worktree $R/.worktrees/landed" \
    && bad "C: a stale admin record survived (a bare prune would now be owed)" \
    || ok "C: the admin record went with the checkout"
[ -d "$R/.worktrees/ahead" ] && ok "C: the ahead tree is untouched by --apply" || bad "C: the ahead tree was removed"
[ -d "$R/.worktrees/held" ] && ok "C: the held tree is untouched by --apply" || bad "C: the held tree was removed"
[ -d "$R/.worktrees/notaworktree" ] && ok "C: the non-worktree directory is untouched" || bad "C: the plain directory was removed"

# ── D. fail-closed: an unreadable census reaps NOTHING (even with --apply) ──────────────────────
D="$(newbase D)"; mkfixture "$D" || exit 1
run_sut "$D" --repo "$R" --apply --print-config >/dev/null 2>&1   # sanity: config path is wired
OUT="$(env -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_PROC_ROOT="$D/does-not-exist" \
       REAP_LW_STATE_DIR="$D/state" bash "$SUT" --repo "$R" --apply 2>&1)"; SUT_RC=$?
assert_eq "$SUT_RC" 3 "D: an unreadable census is FAIL-CLOSED (exit 3)"
assert_contains "$OUT" "SKIP reason=census-unreadable" "D: the refusal names the cause"
[ -d "$R/.worktrees/landed" ] && ok "D: nothing was removed" || bad "D: a tree was removed on an unreadable census"

# ── E. fail-closed: an unresolvable main ref reaps NOTHING ──────────────────────────────────────
E="$(newbase E)"; mkfixture "$E" || exit 1
run_sut "$E" --repo "$R" --apply --main origin/no-such-ref
assert_eq "$SUT_RC" 3 "E: an unresolvable main ref is FAIL-CLOSED (exit 3)"
assert_contains "$OUT" "SKIP reason=main-unresolved" "E: the refusal names the cause"
[ -d "$R/.worktrees/landed" ] && ok "E: nothing was removed without the proof" || bad "E: a tree was removed without a main ref"

# ── F. fail-closed: no repo at all ──────────────────────────────────────────────────────────────
run_sut - --print-config >/dev/null 2>&1
OUT="$(env -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT bash "$SUT" 2>&1)"; SUT_RC=$?
assert_eq "$SUT_RC" 3 "F: no repo is FAIL-CLOSED (exit 3)"
assert_contains "$OUT" "SKIP reason=no-repo" "F: the refusal names the cause"

# ── F2. a repo with NOTHING to reap is SWEPT, never refused ────────────────────────────────────
# ⛔ MEASURED as 7 of the 16 red assertions in `disk-reaper.test.sh`'s chronic 756/772 on main (T14×4,
# T41c, T61×2 — every fixture `mk_repo` builds has no `.worktrees`). `sweep_repo` returned 0 for such a
# repo WITHOUT counting it as swept, so the tail guard answered `SKIP reason=no-sweepable-repo` (exit 3)
# for a pass that had swept every configured repo and found nothing — and the entry point folds that 3
# into `class=worktree verdict=fail-closed` on a healthy box with a young checkout, every hour. The
# documented exit-0 wording is "(including 'nothing qualified')"; the guard is for a repo that cannot be
# swept AT ALL, which is why the not-a-directory case below must still refuse.
# ⚠️ These arms call the SUT DIRECTLY (not through `run_sut`): `run_sut` points `REAP_LW_PROC_ROOT` at
# `<base>/proc`, and with no synthetic table created the pass correctly forces the census fail-closed
# (exit 3, `reason=census-unreadable`) — which would mask the thing under test. The synthetic table is
# built here so the census answers without reading the host's real one.
f2_table() { # f2_table <base> — a synthetic /proc with one holder-free pid, as mkfixture builds
    mkdir -p "$1/proc/11" "$1/proc/self"
    ln -s / "$1/proc/11/cwd"; ln -s / "$1/proc/11/exe"; ln -s / "$1/proc/self/cwd"
    printf 'sh\0-c\0:\0' >"$1/proc/11/cmdline"
}
f2_run() { # f2_run <base> <args…>
    # shellcheck disable=SC2086
    OUT="$(env $GITENV -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_PROC_ROOT="$1/proc" \
                REAP_LW_STATE_DIR="$1/state" bash "$SUT" "${@:2}" 2>&1)"; SUT_RC=$?
}
F2="$(newbase F2)"; mkdir -p "$F2/repo" || exit 1
f2_table "$F2"
git init -q "$F2/repo" || exit 1
git -C "$F2/repo" config user.email "t@example.com"; git -C "$F2/repo" config user.name "t"
printf 'one\n' >"$F2/repo/a.txt"; git -C "$F2/repo" add a.txt && git -C "$F2/repo" commit -qm one || exit 1
git -C "$F2/repo" update-ref refs/remotes/origin/main HEAD || exit 1
f2_run "$F2" --repo "$F2/repo"
assert_eq "$SUT_RC" 0 "F2: a repo with no .worktrees exits 0 — 'nothing to reap' is not a refusal"
assert_contains "$OUT" "worktrees=none" "F2: the pass prints the reading it used"
assert_absent "$OUT" "SKIP reason=no-sweepable-repo" "F2: …and does not claim no repo could be swept"
assert_contains "$OUT" "pass complete" "F2: the pass still prints its completion line"
# …and the guard is NOT weakened: a repo path that cannot be swept at all still refuses.
f2_run "$F2" --repo "$F2/not-a-repo"
assert_eq "$SUT_RC" 3 "F2: a repo that is not a directory is STILL fail-closed (the fix is not a blanket yes)"
# ⛔ AND THE CASE THE NEW PROOF EXISTS FOR — a directory that EXISTS but is not a checkout (#4258
# review 2, P2). Without this arm the `git rev-parse` proof could be deleted with the suite green: a
# nonexistent path is refused one line earlier by `cd`, so it never reaches the new branch.
mkdir -p "$F2/plain"
f2_run "$F2" --repo "$F2/plain"
assert_eq "$SUT_RC" 3 "F2: an EXISTING directory that is not a git checkout is fail-closed, not a completed sweep"
# ⛔ AND THE TAIL GUARD'S LINE IS PINNED AS A WHOLE LINE (#4258 review 8, P2). The per-repo branch emits
# `SKIP reason=no-sweepable-repo repo=<path>` and the tail guard emits the same string BARE, so
# `assert_contains` with the bare needle passes on the per-repo line too — it pinned nothing, while its
# label claimed the tail guard fired. Counting the exact line pins the tail guard's own emit.
assert_eq "$(printf '%s\n' "$OUT" | grep -cx 'SKIP reason=no-sweepable-repo')" 1 \
    "F2: …and the tail guard's OWN refusal line is present exactly once (bare — no repo= suffix)"
assert_absent "$OUT" "pass complete" "F2: …and never reports a sweep it did not perform"
# ⛔ A SUBDIRECTORY OF A CHECKOUT IS NOT THE REPO (#4258 review 2, P2): `rev-parse --git-dir` succeeds
# there and returns the PARENT's git dir, so a `--repo`/`REAP_LW_REPOS` entry that resolved one level
# too deep read as a completed sweep. Only the top level itself is swept.
mkdir -p "$F2/repo/scripts"
f2_run "$F2" --repo "$F2/repo/scripts"
assert_eq "$SUT_RC" 3 "F2: a SUBDIRECTORY of a checkout is refused (it is not the repo the caller named)"
assert_absent "$OUT" "pass complete" "F2: …and it is not reported as a sweep"
assert_contains "$OUT" "SKIP reason=no-sweepable-repo repo=" "F2: …and it names WHICH fail-closed branch fired — the PER-REPO branch (repo= suffix), not the tail guard's bare SKIP line with no suffix, which also fires on the 'not a directory' path and would satisfy a shorter needle"
# ⛔ AND THE INHERITED-`GIT_DIR` SHAPE IS SCRUBBED, NOT TRUSTED (#4258 review 3, MEASURED). With
# `GIT_DIR` exported, `rev-parse --show-toplevel` answers the DIRECTORY it is given and
# `--is-bare-repository` answers false — so the pass would read a plain directory as a swept repo and the
# proof above could never fire. The arm sets it on purpose (bypassing `$GITENV`) and requires the refusal;
# it reddens if the script's own scrub is removed.
# shellcheck disable=SC2086
OUT="$(env -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT -u GIT_WORK_TREE -u GIT_COMMON_DIR \
            GIT_DIR="$F2/repo/.git" REAP_LW_PROC_ROOT="$F2/proc" REAP_LW_STATE_DIR="$F2/state" \
            bash "$SUT" --repo "$F2/plain" 2>&1)"; SUT_RC=$?
assert_eq "$SUT_RC" 3 "F2: an inherited GIT_DIR cannot turn a plain directory into a swept repo (the scrub is what refuses it)"
assert_absent "$OUT" "pass complete" "F2: …and still no completion line"
# ⛔ AND A BARE REPO IS ITS OWN SHAPE (#4258 mutation pass, review 6). `rev-parse --git-dir` SUCCEEDS on
# a bare repo, so the round-1 proof read it as a sweep — this arm pins the refusal, and it reddens for
# the round-1 revert. ⚠️ WHAT IT DOES NOT PIN: `_bare`. MEASURED — `--show-toplevel` fails on a bare repo
# (`fatal: this operation must be run in a work tree`), so the top-level test alone refuses; deleting a
# separate bare term reddened NO arm, which is why the SUT carries only the top-level test. `|| exit 1`
# (not `|| true`): if the fixture cannot be created the SUT would refuse one line earlier at `cd`, and
# BOTH assertions below would be satisfied by that path — green while asserting nothing.
git init -q --bare "$F2/bare.git" || exit 1
# shellcheck disable=SC2086
OUT="$(env $GITENV -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_PROC_ROOT="$F2/proc" \
            REAP_LW_STATE_DIR="$F2/state" bash "$SUT" --repo "$F2/bare.git" 2>&1)"; SUT_RC=$?
assert_eq "$SUT_RC" 3 "F2: a BARE repo is refused — it has no work tree, so there is nothing to prove landed"
assert_absent "$OUT" "pass complete" "F2: …and it is not reported as a sweep"
assert_contains "$OUT" "SKIP reason=no-sweepable-repo repo=" "F2: …and it names WHICH fail-closed branch fired — the PER-REPO branch (repo= suffix), not the tail guard's bare SKIP line with no suffix, which also fires on the 'not a directory' path and would satisfy a shorter needle"
# ⛔ AND THE ZERO-CANDIDATE CASE INSIDE A `.worktrees` THAT EXISTS — the state every repo is in the
# pass AFTER it has been fully reaped. This is where `CANDS` was declared `""` (a SCALAR) and
# `${#CANDS[@]}` under `set -u` aborted the whole arm with `CANDS: unbound variable`, i.e. a repo that
# this pass had just cleaned crashed it on the next tick. Two shapes, both measured 0 candidates: an
# EMPTY `.worktrees`, and one holding only a plain directory (not a linked worktree).
F2B="$(newbase F2B)"; mkdir -p "$F2B/repo/.worktrees" || exit 1
f2_table "$F2B"
git init -q "$F2B/repo" || exit 1
git -C "$F2B/repo" config user.email "t@example.com"; git -C "$F2B/repo" config user.name "t"
printf 'one\n' >"$F2B/repo/a.txt"; git -C "$F2B/repo" add a.txt && git -C "$F2B/repo" commit -qm one || exit 1
git -C "$F2B/repo" update-ref refs/remotes/origin/main HEAD || exit 1
f2_run "$F2B" --repo "$F2B/repo"
assert_eq "$SUT_RC" 0 "F2b: an EMPTY .worktrees is 0 candidates, not a crash (nothing to reap is a pass)"
assert_contains "$OUT" "pass complete" "F2b: …and the pass still completes (not an aborted shell)"
assert_absent "$OUT" "unbound variable" "F2b: …no arithmetic walked off an unset array"
mkdir -p "$F2B/repo/.worktrees/notaworktree"; printf 'data\n' >"$F2B/repo/.worktrees/notaworktree/keep.txt"
f2_run "$F2B" --repo "$F2B/repo"
assert_eq "$SUT_RC" 0 "F2b: a .worktrees holding ONLY a plain directory is 0 candidates too"
assert_contains "$OUT" "skipped=1" "F2b: …and the plain directory is SKIPPED, never examined"
# THE CONTROL: the pre-fix `CANDS=""` declaration really does abort this pass, so F2b is not vacuous.
F2M="$(newbase F2M)"; f2_table "$F2M"; mkdir -p "$F2M/repo/.worktrees" || exit 1
git init -q "$F2M/repo" || exit 1
git -C "$F2M/repo" config user.email "t@example.com"; git -C "$F2M/repo" config user.name "t"
printf 'one\n' >"$F2M/repo/a.txt"; git -C "$F2M/repo" add a.txt && git -C "$F2M/repo" commit -qm one || exit 1
git -C "$F2M/repo" update-ref refs/remotes/origin/main HEAD || exit 1
sed 's/^    local CANDS=() n_cands=0/    local CANDS="" n_cands=0/' "$SUT" >"$F2M/scalar-cands.sh"
assert_contains "$(grep -c 'local CANDS="" n_cands=0' "$F2M/scalar-cands.sh")" "1" \
    "F2b control: the mutant really restored the scalar declaration (a mutation that did nothing proves nothing)"
OUT="$(env $GITENV -u HOME -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_LIVE_PATHS="$LIB" \
        REAP_LW_PROC_ROOT="$F2M/proc" REAP_LW_STATE_DIR="$F2M/state" \
        bash "$F2M/scalar-cands.sh" --repo "$F2M/repo" 2>&1)"; SUT_RC=$?
assert_contains "$OUT" "CANDS: unbound variable" "F2b control: the SCALAR form aborts on an empty candidate set"
assert_absent "$OUT" "pass complete" "F2b control: …so the pass never completes (this is the crash F2b pins)"
# ⛔ THE MUTANT LIVES IN A TEMP DIR, SO IT MUST BE GIVEN THE LIBRARY (#4258 review 2, P1). The
# `-u HOME` + `REAP_LW_LIVE_PATHS` pair is the same discipline `mutrun` documents at length — without it
# the mutant resolves `$SELF_DIR/lib/live-paths.sh` (absent), then `$HOME/.pi/agent/scripts/lib/…`
# (present on a dev box, absent on a clean runner), and a runner exits 3 at
# `SKIP reason=census-library-missing` BEFORE `${#CANDS[@]}` ever runs — so the control above would RED
# on CI while being green here, which is the very dev-box/runner split this PR removes.

# ── G. --print-config reports the effective config, and changes nothing ─────────────────────────
G="$(newbase G)"; mkfixture "$G" || exit 1
run_sut "$G" --repo "$R" --print-config
assert_eq "$SUT_RC" 0 "G: --print-config exits 0"
assert_contains "$OUT" "main=origin/main" "G: it names the main ref"
assert_contains "$OUT" "mode=dry-run" "G: it names the mode"
assert_contains "$OUT" "budget_seconds=300" "G: it names the time bound"

# ── G2. THE TIME BOUND stops the pass and every unprobed tree is a KEEP ─────────────────────────
# ⛔ MEASURED 2026-11-22 on cmux: an UNBOUNDED pass over 42 trees did not finish in 240 s, because one
# tree's `git status` walks a `.venv` of a hundred thousand files. A bound that only shortens the
# REPORT would still spend the wall clock, so the assertion is on the counters: spent budget ⇒
# deferred==examined, eligible==0, and the one eligible tree is still on disk after `--apply`.
G2="$(newbase G2)"; mkfixture "$G2" || exit 1
OUT="$(env -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT REAP_LW_PROC_ROOT="$G2/proc" REAP_LW_STATE_DIR="$G2/state" REAP_LW_BUDGET_SECONDS=0 \
       REAP_LW_STATE_DIR="$D/state" bash "$SUT" --repo "$R" --apply 2>&1)"; SUT_RC=$?
assert_eq "$SUT_RC" 0 "G2: a budget-exhausted pass still exits 0 (nothing failed)"
assert_contains "$OUT" "deferred=5" "G2: every linked tree is deferred, not classified"
assert_contains "$OUT" "eligible=0" "G2: a spent budget proves nothing eligible"
assert_contains "$OUT" "reason=budget" "G2: the deferral names the bound that stopped it"
[ -d "$R/.worktrees/landed" ] && ok "G2: the eligible tree survives a spent budget" || bad "G2: a tree was removed past the budget"

# ── H. THE MUTATION ARMS: delete ONE guard, and THAT arm must redden ────────────────────────────
# mutant <guard> <function-name> <out-file> — replace the guarded function's body with `return 1`
# (never keep), leaving a parseable script.
mutant() {
    awk -v g="$1" -v fn="$2" '
        index($0, "# >>> GUARD:" g) == 1 { print; print fn "() { GUARD_REASON=mutant; return 1; }"; skip = 1; next }
        skip == 1 { if (index($0, "# <<< GUARD:" g) == 1) { skip = 0; print }; next }
        { print }
    ' "$SUT" >"$3"
}

mutrun() { # <base> <mutant-script> [args...]
    local base="$1" m="$2"; shift 2
    # ⛔ THE MUTANT LIVES IN $T, NOT BESIDE lib/ — so it can only find the census library through the
    # documented seam. Without this line the H arms read the AMBIENT `$HOME/.pi/agent/scripts/lib`
    # copy: green on a box that carries the vendored install, and `FAIL-CLOSED — lib/live-paths.sh not
    # found … (exit 3)` on a clean CI runner, where the H1-H4 assertions then fail for a reason that
    # has nothing to do with the guard being deleted (#3131's class — an ambient-ref reader).
    # Measured on main b526f3c79: 48 passed, 8 failed on the runner; the same suite is green on a
    # developer box purely because that directory exists there. Pin it to the tree UNDER TEST.
    # ⛔ AND `-u HOME`, OR THE PIN IS A NO-OP ON THE HOSTS IT EXISTS FOR. `REAP_LW_LIVE_PATHS` is the
    # LAST candidate the script tries (SELF_DIR/lib, then `$HOME/.pi/agent/scripts/lib`, then the
    # seam), so on a box WITH the vendored install the ambient copy still wins and `$LIB` is never
    # read — the H arms would exercise a STALE library on exactly the machine whose local green the
    # pin is supposed to make trustworthy (measured: pointing the seam at a marker library produced
    # no marker while `$HOME/.pi/agent/scripts/lib` was readable, i.e. the ambient copy was sourced).
    # Unsetting HOME inside `env` makes `$LIB` unambiguously the source. Verified safe for the suite:
    # the state dir is supplied explicitly below and the fixture repos carry their own git config
    # (`env -u HOME bash scripts/reap-landed-worktrees.test.sh` → 56 passed, 0 failed).
    OUT="$(env -u HOME -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT \
                REAP_LW_LIVE_PATHS="$LIB" \
                REAP_LW_PROC_ROOT="$base/proc" \
                REAP_LW_STATE_DIR="$base/state" bash "$m" "$@" 2>&1)"
    SUT_RC=$?
}

# H1 held: without the guard the HELD tree becomes eligible.
M="$(newbase H1)"; mkfixture "$M" || exit 1
mutant held guard_held "$T/m_held.sh"
bash -n "$T/m_held.sh" && ok "H1: the held mutant parses" || bad "H1: the held mutant does not parse"
mutrun "$M" "$T/m_held.sh" --repo "$R"
assert_contains "$OUT" "kept-held=0" "H1: deleting GUARD:held removes the held bucket"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/held" "H1: …and the guarded tree becomes eligible"
assert_absent  "$OUT" "reason=held"  "H1: …with no holder row left"

# H2 detached: without the guard the detached tree becomes eligible.
M="$(newbase H2)"; mkfixture "$M" || exit 1
mutant detached guard_detached "$T/m_detached.sh"
bash -n "$T/m_detached.sh" && ok "H2: the detached mutant parses" || bad "H2: the detached mutant does not parse"
mutrun "$M" "$T/m_detached.sh" --repo "$R"
assert_contains "$OUT" "kept-detached=0" "H2: deleting GUARD:detached removes the detached bucket"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/detached" "H2: …and the detached tree becomes eligible"

# H3 dirty: without the guard the dirty tree becomes eligible.
M="$(newbase H3)"; mkfixture "$M" || exit 1
mutant dirty guard_dirty "$T/m_dirty.sh"
bash -n "$T/m_dirty.sh" && ok "H3: the dirty mutant parses" || bad "H3: the dirty mutant does not parse"
mutrun "$M" "$T/m_dirty.sh" --repo "$R"
assert_contains "$OUT" "kept-dirty=0" "H3: deleting GUARD:dirty removes the dirty bucket"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/dirty" "H3: …and the dirty tree becomes eligible"

# H4 ahead: without the guard a tree carrying UNMERGED COMMITS becomes eligible. This is the one
# whose failure would destroy work if it ever shipped, so its mutation is the suite's sharpest test.
M="$(newbase H4)"; mkfixture "$M" || exit 1
mutant ahead guard_ahead "$T/m_ahead.sh"
bash -n "$T/m_ahead.sh" && ok "H4: the ahead mutant parses" || bad "H4: the ahead mutant does not parse"
mutrun "$M" "$T/m_ahead.sh" --repo "$R"
assert_contains "$OUT" "kept-ahead=0" "H4: deleting GUARD:ahead removes the ahead bucket"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/ahead" "H4: …and a tree 1 commit ahead becomes eligible"

# ── summary ─────────────────────────────────────────────────────────────────────────────────────
printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
