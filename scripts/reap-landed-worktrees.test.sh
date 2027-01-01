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

newbase() { # ⛔ THE BASE IS CANONICAL, AND THAT IS LOAD-BEARING (#4194). `mktemp -d` answers a path
    # under `${TMPDIR}`, which on macOS is `/var/folders/…` — a SYMLINK into `/private/var/…`. The SUT
    # canonicalises every candidate (`cd … && pwd -P`) because its census reports physical paths, so a
    # fixture that spelled its own trees through `/var` disagreed with the pass about every path: the
    # `held` tree's synthetic census row never matched, the holder arm read as "nothing holds it", and
    # an `--apply` pass REMOVED a live-held tree in the fixture (`C: the held tree was removed`).
    # MEASURED at origin/main on this box: A ×5, C ×3 red for exactly this reason, i.e. the suite's
    # only witness for the #2787/#2800 safety property DID NOT DISCRIMINATE on macOS. On Linux `/var`
    # is not a symlink, so `pwd -P` is a no-op there and this line changes nothing (that is why the reds
    # were never seen on CI).
    local _b; _b="$(mktemp -d "$T/$1.XXXXXX")" || return 1; ( cd "$_b" && pwd -P ); }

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
git -C "$R" tag fix/landed HEAD || exit 1
run_sut "$C" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "C: an apply pass exits 0"
assert_contains "$OUT" "REMOVED path=$R/.worktrees/landed branch=fix/landed " "C: the landed checkout is removed even with a same-name tag"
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

# A detached review checkout at the same commit still needs the registered
# reaper's PR veto, even if it detached after the first branch read.
C2="$(newbase C2)"; mkfixture "$C2" || exit 1
git -C "$R" worktree add -q --detach "$R/.worktrees/drainer/old" HEAD || exit 1
git -C "$R" worktree add -q --detach "$R/.worktrees/review-mut-42" HEAD || exit 1
cat >"$C2/move" <<'SHIM'
#!/bin/sh
case "$2:$3" in
    */.worktrees/landed:status) git -C "$2" checkout -q --detach || exit 1 ;;
esac
exec git "$@"
SHIM
chmod +x "$C2/move"
GIT_BIN="$C2/move" run_sut "$C2" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "C2: detaching during inspection is a preserve"
assert_contains "$OUT" "detail=head-moved" "C2: same-SHA detach invalidates the landed decision"
for name in drainer/old review-mut-42; do
    assert_contains "$OUT" "reason=detached path=$R/.worktrees/$name head=$(git -C "$R" rev-parse --short=12 HEAD) owner=pi-reap-worktrees" \
        "C2: $name requires the registered reaper's PR check"
done
for name in drainer/old review-mut-42 landed; do
    [ -d "$R/.worktrees/$name" ] && [ "$(git -C "$R/.worktrees/$name" rev-parse --abbrev-ref HEAD)" = HEAD ] \
        && ok "C2: $name left to the registered reaper" || bad "C2: missing detached $name"
done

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

# ── N. the `<type>/<name>` layout the fleet PRESCRIBES is a candidate level, bounded at two ─────
# ⛔ WHY THIS ARM EXISTS (MEASURED 2026-12-01 on cmux, one `agent-infra` checkout): 161 LINKED worktrees
# sat at depth 1 under `.worktrees` and **39 at depth 2** — and depth 2 is the shape the fleet's own
# durable-paths rule prescribes (`<repo>/.worktrees/<type>/<name>`). A depth-1-only walk saw only the
# 161: each `<type>` (`fix/`, `feat/`, `docs/` …) is not a linked worktree, so it fell through to
# `skipped` and every tree beneath it was INVISIBLE — including this lane's own checkout — while the
# pass reported a clean `examined=`. The engine was merged (#4205) with that hole; these arms close it.
mknested() { # <base> -> $R: the mkfixture repo PLUS `<type>/<name>` trees and a depth-3 tree
    mkfixture "$1" || return 1
    mkdir -p "$R/.worktrees/fix" "$R/.worktrees/feat" || return 1
    # 0-ahead + clean, at depth 2 (the ELIGIBLE nested row)
    git -C "$R" worktree add -q -b fix/nested-clean "$R/.worktrees/fix/nested-clean" HEAD || return 1
    # ahead>0, at depth 2 — depth must not bypass the ahead guard
    git -C "$R" worktree add -q -b feat/nested-ahead "$R/.worktrees/feat/nested-ahead" HEAD || return 1
    printf 'two\n' >"$R/.worktrees/feat/nested-ahead/b.txt"
    git -C "$R/.worktrees/feat/nested-ahead" add b.txt \
        && git -C "$R/.worktrees/feat/nested-ahead" commit -qm ahead || return 1
    # depth 3 — the bound. ⛔ A DECLARED BOUND, NOT A FACT ABOUT THE FLEET: I measured two layouts on one
    # checkout, not that no box ever creates a third. A fleet-wide universal here was a reviewer finding.
    mkdir -p "$R/.worktrees/outer/inner" || return 1
    git -C "$R" worktree add -q -b fix/deep-three "$R/.worktrees/outer/inner/deep-three" HEAD || return 1
    return 0
}

N="$(newbase N)"; mknested "$N" || { echo "nested fixture failed" >&2; exit 1; }
run_sut "$N" --repo "$R"
assert_eq "$SUT_RC" 0 "N: a repo with nested trees still exits 0 on a dry-run"
assert_contains "$OUT" "nested=2" "N: the pass REPORTS how many candidates came from the <type>/<name> level"
assert_contains "$OUT" "WOULD-REMOVE path=$R/.worktrees/fix/nested-clean" \
    "N: a nested 0-ahead clean tree is a CANDIDATE (depth 1 is not the whole population)"
assert_contains "$OUT" "KEPT reason=ahead branch=feat/nested-ahead ahead=1 ancestor=no" \
    "N: depth does NOT bypass the ahead guard — the nested tree with commits is kept and named"
assert_contains "$OUT" "kept-ahead=2" "N: the nested ahead row lands in the SAME bucket as the depth-1 one"
# ⛔ `skipped` MUST KEEP ONE MEANING — "entries that YIELDED no candidate". The two containers
# (`fix/`, `feat/`) yielded candidates, so they were SWEPT and are not counted; the plain directory and
# the depth-3 container were not. (This is NOT "entries that are not checkouts": measured on a real
# checkout, 9 non-checkout entries sat under `.worktrees` and the pass printed `skipped=4`, because five
# of them yielded candidates. Reviewer finding, corrected here and in the script's own comment.)
assert_contains "$OUT" "skipped=2" "N: a container that yields a candidate is SWEPT, not counted skipped"
assert_absent  "$OUT" "deep-three" "N: depth 3 is NOT traversed"
[ -d "$R/.worktrees/outer/inner/deep-three" ] && ok "N: the depth-3 tree is untouched" \
    || bad "N: the depth-3 tree was touched"

# N2. the ARMED pass removes a nested tree — and the BRANCH REF survives it (#4194's "never delete a ref").
N2="$(newbase N2)"; mknested "$N2" || exit 1
run_sut "$N2" --repo "$R" --apply
assert_contains "$OUT" "REMOVED path=$R/.worktrees/fix/nested-clean" \
    "N2: an --apply pass removes a nested landed tree (the automated pass #4194 asks for)"
[ -d "$R/.worktrees/fix/nested-clean" ] && bad "N2: the nested checkout survived --apply" \
    || ok "N2: the nested checkout directory is gone"
git -C "$R" rev-parse --verify --quiet refs/heads/fix/nested-clean >/dev/null \
    && ok "N2: the nested branch ref is KEPT (removing a worktree must not delete a ref)" \
    || bad "N2: the nested branch ref was deleted"
[ -d "$R/.worktrees/feat/nested-ahead" ] && ok "N2: the nested ahead tree is untouched by --apply" \
    || bad "N2: the nested ahead tree was removed"
git -C "$R" worktree list --porcelain | grep -qxF "worktree $R/.worktrees/fix/nested-clean" \
    && bad "N2: a stale admin record survived the nested removal" \
    || ok "N2: the nested admin record went with the checkout"

# N-CONTROL. The CONTAINER DESCENT is what finds them — not some other path. The mutant keeps every
# guard and every depth-1 candidate and only stops descending one level, so the ONLY rows that may
# change are the nested ones (a mechanical edit, like the GUARD mutants: no second implementation).
N3="$(newbase N3)"; mknested "$N3" || exit 1
python3 - "$SUT" >"$T/m_nested.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = 'for _n in "$c"/*/; do'
new = 'for _n in "$c/.no-such-container-level"/*/; do'
if src.count(old) != 1:
    sys.exit(f"the descent line appears {src.count(old)} times, expected 1 — the mutant would be vacuous")
sys.stdout.write(src.replace(old, new))
PY
# Non-vacuity of the mutant itself: the descent line must really have been rewritten. A mutant that
# edited nothing proves nothing (the F2b rule).
grep -qF 'for _n in "$c/.no-such-container-level"/*/; do' "$T/m_nested.sh" \
    && ok "N-CONTROL: the mutant really rewrote the container descent" \
    || bad "N-CONTROL: the mutant did not rewrite the descent — the arm would be vacuous"
bash -n "$T/m_nested.sh" && ok "N-CONTROL: the descent mutant parses" \
    || bad "N-CONTROL: the descent mutant does not parse"
mutrun "$N3" "$T/m_nested.sh" --repo "$R"
assert_contains "$OUT" "nested=0" "N-CONTROL: without the descent the pass reports ZERO nested candidates"
assert_absent  "$OUT" "WOULD-REMOVE path=$R/.worktrees/fix/nested-clean" \
    "N-CONTROL: …so the nested eligible tree is never reached (this is the hole the fix closes)"
assert_contains "$OUT" "skipped=4" \
    "N-CONTROL: …and the two swept containers fall back to skipped, which is what the pre-fix recorded"

# ── N4. PATH ESCAPE: a SYMLINKED container is never descended (round-1 P1) ──────────────────────
# ⛔ MEASURED BY THE REVIEWER, THEN REPRODUCED HERE. `[ -d "$c" ]` FOLLOWS symlinks, so
# `.worktrees/tmplink -> /tmp` made the new descent enumerate `/tmp`'s children as candidates, and an
# `--apply` pass REMOVED a worktree that lived OUTSIDE the repo. Two readdirs under `.worktrees` must be
# two readdirs under `.worktrees`. The primary fix is `-L` at both levels; the belt is the containment
# KEEP in the probe loop, which has its OWN arm below (N4b) because a guard no test can redden is the
# shape this family exists to remove (round-2 finding 1: deleting the belt left the suite fully green).
N4="$(newbase N4)"; mkfixture "$N4" || exit 1
mkdir -p "$N4/outside" || exit 1
git -C "$R" worktree add -q -b fix/outside "$N4/outside/wt-outside" HEAD || exit 1
ln -s "$N4/outside" "$R/.worktrees/link-outside" || exit 1
run_sut "$N4" --repo "$R"
assert_contains "$OUT" "nested=0" \
    "N4: a symlinked container contributes NO nested candidates (the escape is closed)"
assert_absent "$OUT" "wt-outside" \
    "N4: …so a worktree reached through it is never a candidate (depth 2 is confined to .worktrees)"
assert_absent "$OUT" "reason=outside-worktrees" \
    "N4: …and it never even reaches the containment KEEP — -L refuses the container first"
[ -d "$N4/outside/wt-outside" ] && ok "N4: the outside tree is untouched" || bad "N4: the outside tree was touched"
run_sut "$N4" --repo "$R" --apply
assert_absent "$OUT" "REMOVED path=$N4/outside" \
    "N4: an --apply pass removes NOTHING outside the repo (the reviewer's P1)"
[ -d "$N4/outside/wt-outside" ] && ok "N4: …the outside checkout survives --apply" \
    || bad "N4: --apply removed a tree outside the repo (the P1 is back)"

# ── N4b. THE BELT ITSELF: with `-L` out of the way, containment is what keeps the outside tree ────
# ⛔ ROUND-2 FINDING 1. The `-L` arm above REQUIRES the belt NOT to fire (it asserts
# `reason=outside-worktrees` absent), so deleting the belt left the suite at 119/0 — a P1's last line of
# defence that no test could redden. This mutant removes ONLY the `-L` container skip; the belt must
# then fire, and the outside tree must still survive.
N4B="$(newbase N4b)"; mkfixture "$N4B" || exit 1
mkdir -p "$N4B/outside" || exit 1
git -C "$R" worktree add -q -b fix/outside "$N4B/outside/wt-outside" HEAD || exit 1
ln -s "$N4B/outside" "$R/.worktrees/link-outside" || exit 1
python3 - "$SUT" >"$T/m_nobelt.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = '        if [ -L "$c" ]; then skipped=$((skipped + 1)); continue; fi\n'
if src.count(old) != 1:
    sys.exit(f"the -L container skip appears {src.count(old)} times, expected 1 — the mutant would be vacuous")
sys.stdout.write(src.replace(old, ''))
PY
grep -qF '[ -L "$c" ]' "$T/m_nobelt.sh" \
    && bad "N4b-CONTROL: the mutant did not remove the -L skip — the arm would be vacuous" \
    || ok "N4b-CONTROL: the mutant really removed the -L container skip (the belt is now the only guard)"
bash -n "$T/m_nobelt.sh" && ok "N4b-CONTROL: the belt-only mutant parses" \
    || bad "N4b-CONTROL: the belt-only mutant does not parse"
mutrun "$N4B" "$T/m_nobelt.sh" --repo "$R"
assert_contains "$OUT" "KEPT reason=outside-worktrees path=" \
    "N4b: with -L gone, the containment KEEP is what stops the outside tree"
assert_contains "$OUT" "kept-outside=1" "N4b: …and the SUMMARY reports it"
assert_absent "$OUT" "WOULD-REMOVE path=$N4B/outside" \
    "N4b: …so it is never eligible (this is the half of the P1 fix that had no arm)"
mutrun "$N4B" "$T/m_nobelt.sh" --repo "$R" --apply
[ -d "$N4B/outside/wt-outside" ] && ok "N4b: …and an --apply pass still leaves it on disk" \
    || bad "N4b: --apply removed it once -L was out of the way (the belt is not doing its job)"

# ── N6. a FOREIGN repo's linked worktree is not this repo's to remove (round-2 finding 2) ──────────
# ⛔ `-f <dir>/.git` proves a LINKED worktree; it cannot prove WHOSE. A different repo's clean, 0-ahead
# worktree placed under `.worktrees/` passed all four guards (they run `git -C <that tree>`, so they
# answer about ITS origin/main), reached the removal, and had it refused — `failed=1`, rc=1 on EVERY
# pass, which `disk-reaper.sh` folds into the class verdict for ever. Pre-existing at depth 1, newly
# reachable at depth 2. `is_member_of` is the membership proof.
N6="$(newbase N6)"; mkfixture "$N6" || exit 1
git init -q "$N6/foreign-src" || exit 1
git -C "$N6/foreign-src" config user.email t@example.com
git -C "$N6/foreign-src" config user.name t
printf 'y\n' >"$N6/foreign-src/y.txt"
git -C "$N6/foreign-src" add y.txt && git -C "$N6/foreign-src" commit -qm y || exit 1
git -C "$N6/foreign-src" update-ref refs/remotes/origin/main HEAD || exit 1
git -C "$N6/foreign-src" worktree add -q -b feat/foreign "$R/.worktrees/foreign" HEAD || exit 1
# ⛔ BOTH MODES. Round 3 measured the first cut classifying the foreign tree only on the APPLY path: the
# DEFAULT (dry-run) arm printed `WOULD-REMOVE` for it and `kept-foreign=0`, i.e. the hourly pass advertised
# a removal it would never perform. A mode-dependent decision is a lie in one of the two modes, so each is
# asserted separately.
run_sut "$N6" --repo "$R"
assert_absent "$OUT" "WOULD-REMOVE path=$R/.worktrees/foreign" \
    "N6: the DEFAULT (dry-run) mode does not advertise removing a foreign worktree"
assert_contains "$OUT" "KEPT reason=foreign-worktree path=" \
    "N6: …it keeps it by name in dry-run too (the classification is not mode-dependent)"
assert_contains "$OUT" "kept-foreign=1" "N6: …and reports it in dry-run"
run_sut "$N6" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "N6: a foreign worktree does not make the pass fail (rc=0, not rc=1)"
assert_absent "$OUT" "FAILED" "N6: …and no removal is attempted-and-refused for it"
assert_contains "$OUT" "KEPT reason=foreign-worktree path=" "N6: it is KEPT by name — not registered to this repo"
assert_contains "$OUT" "kept-foreign=1" "N6: …and the SUMMARY reports it"
[ -d "$R/.worktrees/foreign" ] && ok "N6: the foreign worktree is untouched" \
    || bad "N6: the foreign worktree was removed"

# ── N5. a nested CLONE is not a LINKED worktree — and must never become a permanent FAILED ──────
# ⛔ ALSO MEASURED BY THE REVIEWER. A plain directory under `.worktrees/` is "somebody's data", and the
# descent now looks inside it: a nested CLONE there has `.git` as a DIRECTORY (a linked worktree's is a
# FILE), so it passed all four guards about ITS OWN repo and then `git worktree remove` refused it
# (`not a working tree`) — `failed=1`, rc=1, on EVERY pass, which `disk-reaper.sh` folds into the class
# verdict for ever. The structural test is `-f` (the family's own linked-worktree test), at both levels.
N5="$(newbase N5)"; mkfixture "$N5" || exit 1
mkdir -p "$R/.worktrees/data" || exit 1
git init -q "$R/.worktrees/data/other-repo" || exit 1
git -C "$R/.worktrees/data/other-repo" config user.email t@example.com
git -C "$R/.worktrees/data/other-repo" config user.name t
printf 'x\n' >"$R/.worktrees/data/other-repo/x.txt"
git -C "$R/.worktrees/data/other-repo" add x.txt \
    && git -C "$R/.worktrees/data/other-repo" commit -qm x || exit 1
git -C "$R/.worktrees/data/other-repo" update-ref refs/remotes/origin/main HEAD || exit 1
run_sut "$N5" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "N5: a nested clone does not make the pass fail (rc=0, not the reviewer's rc=1)"
assert_absent "$OUT" "FAILED" "N5: …and no removal is attempted-and-refused for it"
assert_absent "$OUT" "other-repo" "N5: a .git DIRECTORY is not a linked worktree at any depth"
assert_contains "$OUT" "failed=0" "N5: the ledger says no failure"
[ -d "$R/.worktrees/data/other-repo/.git" ] && ok "N5: the nested clone is untouched" \
    || bad "N5: the nested clone was touched"

# ── C1. the CENSUS loop does not FORK PER ROW (#4194's reachability) ────────────────────────────
# ⛔ WHY A TEST AT ALL. `while IFS="$(printf '\t')" read …` re-forks a subshell for that substitution on
# EVERY ROW. MEASURED (cmux, 2,555-row census): 82 s with the per-row form, 2 s hoisted — and
# `lp_path_held` is the FIRST guard of every candidate in this arm, so the per-row fork alone made a
# 300 s pass examine ~2 trees. The assertion is a FORK COUNT, not a clock, so it is box-free: `printf`
# is shadowed by a function that appends one byte to a file (visible across the command-substitution
# subshell that would otherwise do the forking) and then calls the builtin.
C1F="$T/c1-census.tsv"
: >"$C1F"
_i=0
while [ "$_i" -lt 400 ]; do printf 'cwd\t%d\t/elsewhere/%d\n' "$_i" "$_i" >>"$C1F"; _i=$((_i + 1)); done
printf 'cwd\t9999\t%s\n' "$R/.worktrees/landed" >>"$C1F"
C1LOG="$T/c1-forks.log"
: >"$C1LOG"
c1_run() { # c1_run <library> — fork count + answer for one lp_path_held call over 401 rows
    ( . "$1"
      # ⛔ `builtin`, or this function calls ITSELF: a shadowed `printf` that reaches for `printf`
      # recurses until the subshell dies, and the arm then reads an EMPTY `.rc` file — a failure
      # that reports `got ''`, which is not the thing under test (measured while building this arm).
      # ⛔ THE MARKER NEEDS A NEWLINE: a bare `x` leaves every fork on ONE line, so `wc -l` reads 0
      # whether the loop forked 0 times or 401 (measured — the arm passed for the wrong reason).
      printf() { builtin printf 'x\n' >>"$C1LOG"; builtin printf "$@"; }
      lp_path_held "$C1F" "$R/.worktrees/landed"; _rc=$?
      # ⛔ `builtin` HERE TOO: the shadow counts every consumer of `printf` in this subshell, and the
      # arm's own rc write is not one of the loop's forks (it would otherwise read as 1, not 0).
      builtin printf '%s\n' "$_rc" >"$C1LOG.rc" )
}
c1_run "$LIB"
assert_eq "$(cat "$C1LOG.rc" 2>/dev/null)" "0" \
    "C1: the holder row at the END of a 401-row census is still found (the loop still reads every row)"
assert_eq "$(wc -l <"$C1LOG" | tr -d ' ')" "0" \
    "C1: lp_path_held invokes the separator builder ZERO times over 401 rows (built once, not per row)"
# …and the arm can REDDEN: the pre-fix spelling must show one fork per row, so a revert is caught.
python3 - "$LIB" >"$T/m_lib_rowfork.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = 'IFS="$LP_TAB" read -r kind pid p; do'
new = 'IFS="$(printf \'\\t\')" read -r kind pid p; do'
if src.count(old) != 2:
    sys.exit(f"the reader line appears {src.count(old)} times, expected 2 (lp_path_held AND lp_path_named) — the mutant would be vacuous")
sys.stdout.write(src.replace(old, new))
PY
grep -qF "IFS=\"\$(printf" "$T/m_lib_rowfork.sh" \
    && ok "C1-CONTROL: the mutant really restored the per-row substitution" \
    || bad "C1-CONTROL: the mutant did not rewrite the reader — the arm would be vacuous"
: >"$C1LOG"; : >"$C1LOG.rc"
c1_run "$T/m_lib_rowfork.sh"
assert_eq "$(cat "$C1LOG.rc" 2>/dev/null)" "0" "C1-CONTROL: the pre-fix form still finds the holder (only the cost changes)"
_c1mut="$(wc -l <"$C1LOG" | tr -d ' ')"
[ "${_c1mut:-0}" -gt 100 ] 2>/dev/null \
    && ok "C1-CONTROL: the pre-fix form invokes the builder once per row ($_c1mut over 401 rows) — the count discriminates" \
    || bad "C1-CONTROL: the pre-fix form invoked the builder only ${_c1mut:-?} times over 401 rows; the arm cannot discriminate"

# C1b — THE THIRD READER (`lp_path_named`'s relative-prefix pass) is pinned too (reviewer finding 4:
# the mutant above rewrites the two `read -r kind pid p` sites, so a revert of THIS one reddened
# nothing). Its rows are `relarg` (a token carrying a `/`), which is exactly what that pass consumes;
# none of them resolves to the candidate, so the answer is "not named" and the only thing asserted is
# the COST. 402 rows (1 `cwd` + 401 `relarg`), zero separator-builder invocations; the mutant restores one
# per row — measured 402 for a 402-row census, i.e. invocations == rows (a round-3 draft invented an
# "EOF read" that would have made it 403 and broken C1's own 401; measured on bash 3.2.57 and 5.3.20).
C1N="$T/c1n-census.tsv"
: >"$C1N"
# ⛔ THE `cwd` ROW COMES FIRST. The relative pass joins a token against ITS OWN pid's cwd in ONE awk
# pass, so a `cwd` row written AFTER the tokens is not yet in awk's table when they are read and the
# pass emits nothing — measured while building this arm (the mutant then showed 1 invocation instead of
# 401, i.e. the control was vacuous).
printf 'cwd\t1\t/elsewhere\n' >>"$C1N"
_i=0
while [ "$_i" -lt 401 ]; do printf 'relarg\t1\trel/elsewhere-%d\n' "$_i" >>"$C1N"; _i=$((_i + 1)); done
c1n_run() { # c1n_run <library> — separator-builder invocations for one lp_path_named call
    ( . "$1"
      printf() { builtin printf 'x\n' >>"$C1LOG"; builtin printf "$@"; }
      lp_path_named "$C1N" "$R/.worktrees/landed"; _rc=$?
      builtin printf '%s\n' "$_rc" >"$C1LOG.rc" )
}
: >"$C1LOG"; : >"$C1LOG.rc"
c1n_run "$LIB"
assert_eq "$(cat "$C1LOG.rc" 2>/dev/null)" "1" \
    "C1b: lp_path_named answers 'not named' over 401 relative rows (the pass really ran)"
assert_eq "$(wc -l <"$C1LOG" | tr -d ' ')" "0" \
    "C1b: …and the relative-prefix reader invokes the separator builder ZERO times (the third site)"
python3 - "$LIB" >"$T/m_lib_reader3.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = 'while IFS="$LP_TAB" read -r _rpid _rcwd _rcomp _rrest; do'
new = 'while IFS="$(printf \'\\t\')" read -r _rpid _rcwd _rcomp _rrest; do'
if src.count(old) != 1:
    sys.exit(f"reader-3 appears {src.count(old)} times, expected 1 — the mutant would be vacuous")
sys.stdout.write(src.replace(old, new))
PY
grep -qF 'IFS="$(printf' "$T/m_lib_reader3.sh" \
    && ok "C1b-CONTROL: the mutant really reverted the THIRD reader only" \
    || bad "C1b-CONTROL: the mutant did not rewrite reader-3 — the arm would be vacuous"
: >"$C1LOG"; : >"$C1LOG.rc"
c1n_run "$T/m_lib_reader3.sh"
assert_eq "$(cat "$C1LOG.rc" 2>/dev/null)" "1" \
    "C1b-CONTROL: the reverted reader answers the same (only the cost changes)"
_c1n="$(wc -l <"$C1LOG" | tr -d ' ')"
[ "${_c1n:-0}" -gt 100 ] 2>/dev/null \
    && ok "C1b-CONTROL: …and it invokes the builder once per row ($_c1n over the 402-row census) — reader-3 is pinned" \
    || bad "C1b-CONTROL: reader-3's revert was NOT detected (only ${_c1n:-?} invocations) — the third site is unguarded"

# ── N8. a LOCKED worktree is its own named KEEP, never a permanent FAILED (#4289 finding 1) ──────
# ⛔ THE DEFECT THIS PINS, MEASURED (git 2.43.0): `git worktree remove` — never `--force` in this
# arm — refuses a locked tree with rc=128 "cannot remove a locked working tree". `git-worktree(1)`
# says why that is correct and not a bug to work around: locking "prevents it from being moved or
# deleted", and removal "specify `--force` twice". A clean, 0-ahead, ancestor, holder-free locked tree
# is therefore the ONLY shape that reaches that refusal, and before this fix it produced `failed=1` /
# rc=1 on EVERY pass, which `disk-reaper.sh` folds into `class=worktree` fail-closed for ever.
# ⛔ BOTH LOCK FORMS ARE FIXTURED, because porcelain prints them DIFFERENTLY (git-worktree(1) LIST
# OUTPUT FORMAT): `locked` bare, and `locked <reason>`. A parser that only handled one of the two would
# silently fall back to the fail-closed path for the other — green on the arm that exists, red in
# production for the shape nobody tried.
N8="$(newbase N8)"; mkfixture "$N8" || exit 1
git -C "$R" worktree add -q -b fix/locked-reason "$R/.worktrees/locked-reason" HEAD || exit 1
git -C "$R" worktree lock --reason "held-by-operator" "$R/.worktrees/locked-reason" || exit 1
git -C "$R" worktree add -q -b fix/locked-bare "$R/.worktrees/locked-bare" HEAD || exit 1
git -C "$R" worktree lock "$R/.worktrees/locked-bare" || exit 1
# Non-vacuity of the FIXTURE, and of the reason this arm reads: the two lock forms really are distinct
# on this git, so the two `detail=` assertions below are not asserting the same bytes twice.
assert_eq "$(git -C "$R" worktree list --porcelain | grep -c '^locked ')" 1 \
    "N8: the fixture carries one lock WITH a reason (porcelain prints a locked line plus a value)"
assert_eq "$(git -C "$R" worktree list --porcelain | grep -cx 'locked')" 1 \
    "N8: …and one lock WITHOUT a reason (porcelain prints the bare label)"
run_sut "$N8" --repo "$R"
assert_eq "$SUT_RC" 0 "N8: a dry-run pass over locked trees exits 0"
assert_contains "$OUT" "KEPT reason=locked-worktree path=$R/.worktrees/locked-reason detail=held-by-operator" \
    "N8: a locked tree is KEPT BY NAME and the operator's reason is carried into the log"
assert_contains "$OUT" "KEPT reason=locked-worktree path=$R/.worktrees/locked-bare detail=none" \
    "N8: the BARE lock form classifies identically (a reasonless lock is still a lock)"
assert_contains "$OUT" "kept-locked=2" "N8: …in its own bucket, not folded into another counter"
assert_eq "$(printf '%s\n' "$OUT" | grep -c 'reason=locked-worktree')" 2 \
    "N8: exactly TWO rows — the reasonless tree is not double-counted or missed"
assert_absent "$OUT" "WOULD-REMOVE path=$R/.worktrees/locked" \
    "N8: the DRY-RUN mode never advertises removing a locked tree (the classification is not mode-dependent)"
assert_contains "$OUT" "eligible=1" "N8: a locked tree is not eligible — only the landed one is"
run_sut "$N8" --repo "$R" --apply
assert_eq "$SUT_RC" 0 "N8: an --apply pass over locked trees exits 0 (rc=0, NOT the pre-fix rc=1)"
assert_absent "$OUT" "FAILED" "N8: …and NO removal is attempted-and-refused for them"
assert_absent "$OUT" "detail=worktree-remove-refused" \
    "N8: …which is the exact pre-fix row (failed=1 on every pass) this finding reported"
assert_contains "$OUT" "failed=0" "N8: the ledger says no failure — the class verdict stays green"
[ -d "$R/.worktrees/locked-reason" ] && ok "N8: the reason-locked tree is untouched by --apply" \
    || bad "N8: the reason-locked tree was touched"
[ -d "$R/.worktrees/locked-bare" ] && ok "N8: the bare-locked tree is untouched by --apply" \
    || bad "N8: the bare-locked tree was touched"
# N8-CONTROL — THE REVERT. Delete ONLY the classification block (a mechanical cut, not a second
# implementation) and the pre-fix defect must reappear VERBATIM: the removal attempt, the refusal, the
# `failed=1`, and rc=1. Without this arm the fix could be deleted with the suite fully green.
N8C="$(newbase N8c)"; mkfixture "$N8C" || exit 1
git -C "$R" worktree add -q -b fix/locked-eq "$R/.worktrees/locked-eq" HEAD || exit 1
git -C "$R" worktree lock --reason "held-by-operator" "$R/.worktrees/locked-eq" || exit 1
python3 - "$SUT" >"$T/m_nolocked.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = '''        if is_locked_member "$member_list" "$path"; then
            kept_locked=$((kept_locked + 1))
            emit "KEPT reason=locked-worktree path=$path detail=${IS_LOCKED_REASON:-none}"
            continue
        fi
'''
if src.count(old) != 1:
    sys.exit(f"the locked classification block appears {src.count(old)} times, expected 1 — the mutant would be vacuous")
sys.stdout.write(src.replace(old, ''))
PY
grep -qF 'reason=locked-worktree' "$T/m_nolocked.sh" \
    && bad "N8-CONTROL: the mutant left an emit of the locked reason behind — the cut did not take" \
    || ok "N8-CONTROL: the mutant really removed the locked classification (the pre-fix shape)"
bash -n "$T/m_nolocked.sh" && ok "N8-CONTROL: the revert mutant parses" \
    || bad "N8-CONTROL: the revert mutant does not parse"
mutrun "$N8C" "$T/m_nolocked.sh" --repo "$R" --apply
assert_eq "$SUT_RC" 1 "N8-CONTROL: without the fix a locked tree makes the pass FAIL (rc=1, every pass)"
assert_contains "$OUT" "FAILED path=$R/.worktrees/locked-eq" \
    "N8-CONTROL: …the removal is attempted and refused — the reviewer's finding, reproduced"
assert_contains "$OUT" "failed=1" "N8-CONTROL: …and the ledger pins failed=1 (class=worktree fail-closed for ever)"
assert_absent "$OUT" "reason=locked-worktree" "N8-CONTROL: …with no named state to distinguish it from 'cannot classify'"
[ -d "$R/.worktrees/locked-eq" ] && ok "N8-CONTROL: …and the operator's locked tree survives, but at the cost of a permanent red" \
    || bad "N8-CONTROL: the locked tree was removed — the guard is not the only thing holding it"

# ── N7. the CONTAINMENT BELT refuses when the canonical path cannot be established (#4289 finding 2)
# ⛔ THE DEFECT THIS PINS. `worktrees_canon` came from `cd … && pwd -P`, and the belt was gated on
# `[ -n "$worktrees_canon" ]`. With an empty canon the belt's pattern `"$worktrees_canon"/*`
# degenerates to `/*`, which matches EVERY path — so a `cd` failure did not make the belt refuse, it
# removed the belt, with no SKIP line and `kept-outside=` merely absent from the SUMMARY. Every other
# unreadable surface in this script refuses with exit 3 (#3268: fail closed on unreadable state, never
# guess); this one now does too. THREE ARMS, because one of them alone can be satisfied for the wrong
# reason: (a) the REAL failure mode, (b) the same state INJECTED with a live candidate population, and
# (c) the REVERT, where the fail-open must actually destroy something outside the repo.
N7="$(newbase N7)"; mkfixture "$N7" || exit 1
mkdir -p "$N7/outside" || exit 1
git -C "$R" worktree add -q -b fix/n7-outside "$N7/outside/wt-outside" HEAD || exit 1
ln -s "$N7/outside" "$R/.worktrees/link-outside" || exit 1
# Non-vacuity: this fixture HAS a live population to decide, so a refusal on it is a refusal to sweep
# something real, not a refusal of an empty repo.
run_sut "$N7" --repo "$R"
assert_contains "$OUT" "examined=5" "N7: the fixture really has 5 candidates to decide (the refusal below is not vacuous)"
assert_absent "$OUT" "WOULD-REMOVE path=$N7/outside" \
    "N7: …and `-L` refuses the symlinked container, so the outside tree is never even a candidate (the belt itself is race-only and a static fixture cannot exercise it — N4b does, with `-L` cut)"
# (a) THE REAL FAILURE MODE: a `.worktrees` that cannot be enumerated. The glob in that state expands to
# nothing, so the pre-fix pass printed `examined=0 … pass complete` and exited 0 — a completed sweep over
# a population it never saw, the false PASS the #4258 review-2 block exists to close. MEASURED: stat on
# the directory still succeeds (the parent carries search), so this arm reaches the new guard rather than
# the `no .worktrees` early return.
# ⚠️ uid 0 bypasses mode bits entirely (`access(2)` answers yes for root), and it REALLY can enumerate,
# so the guard correctly does not fire there — the arm is only meaningful as a non-root user and is
# declared rather than faked.
if [ "$(id -u)" = 0 ]; then
    printf 'note N7a: running as uid 0, which bypasses mode bits — the unreadable-directory arm is NOT asserted here\n'
else
    chmod 000 "$R/.worktrees"
    run_sut "$N7" --repo "$R" --apply
    chmod 755 "$R/.worktrees"   # restore first, so a failure below cannot leave a 000 dir for the trap
    assert_eq "$SUT_RC" 3 "N7a: an unenumerable .worktrees is FAIL-CLOSED (exit 3, not a silent examined=0 sweep)"
    assert_contains "$OUT" "SKIP reason=worktrees-unreadable" "N7a: the refusal names the cause"
    assert_absent "$OUT" "pass complete" "N7a: …and never reports a sweep it did not perform"
    [ -d "$R/.worktrees/landed" ] && ok "N7a: nothing was removed" || bad "N7a: a tree was removed on an unreadable .worktrees"
fi
# (b) THE INJECTED STATE — `cd` failing while the candidate walk is untouched. A failed `cd` between the
# readdir and the canon line is a TOCTOU and cannot be constructed deterministically, so the state it
# produces (an empty canon, a populated `CANDS`) is injected MECHANICALLY: one line rewritten, every
# guard intact. The refusal is what must answer.
python3 - "$SUT" >"$T/m_canon_empty.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = 'worktrees_canon="$(cd "$canon/.worktrees" 2>/dev/null && pwd -P)" || worktrees_canon=""'
new = 'worktrees_canon=""   # MUTANT: a failed `cd` with the candidate walk untouched'
if src.count(old) != 1:
    sys.exit(f"the canon line appears {src.count(old)} times, expected 1 — the mutant would be vacuous")
sys.stdout.write(src.replace(old, new))
PY
grep -qF '# MUTANT: a failed `cd`' "$T/m_canon_empty.sh" \
    && ok "N7b-CONTROL: the mutant really forced the canon empty (the walk is untouched)" \
    || bad "N7b-CONTROL: the mutant did not rewrite the canon line — the arm would be vacuous"
bash -n "$T/m_canon_empty.sh" && ok "N7b-CONTROL: the canon-empty mutant parses" \
    || bad "N7b-CONTROL: the canon-empty mutant does not parse"
mutrun "$N7" "$T/m_canon_empty.sh" --repo "$R" --apply
assert_eq "$SUT_RC" 3 "N7b: an unprovable canonical path REFUSES the repo (exit 3)"
assert_contains "$OUT" "SKIP reason=worktrees-canon-unprovable" "N7b: the refusal names the cause"
assert_absent "$OUT" "pass complete" "N7b: …and does not sweep: an empty canon is not a licence to proceed"
assert_absent "$OUT" "SUMMARY" \
    "N7b: …and the refusal emits NO SUMMARY at all (so `kept-outside=` is absent because nothing ran, not because the belt ran silently)"
[ -d "$R/.worktrees/landed" ] && ok "N7b: nothing was removed while containment could not be proved" \
    || bad "N7b: a tree was removed without a proved containment root"
# (c) THE REVERT — the pre-fix shape, and what it costs. Three mechanical cuts, each asserted: the canon
# forced empty, the new refusal removed (the sentinel block), and the `-L` container skip removed so a
# candidate that lives OUTSIDE the repo can reach the belt at all. Nothing else is touched. With the
# belt gone, `/*` matches everything and the arm REMOVES a tree outside the repo — which is what makes
# (a) and (b) discriminate: they refuse where this mutant destroys.
N7C="$(newbase N7c)"; mkfixture "$N7C" || exit 1
mkdir -p "$N7C/outside" || exit 1
git -C "$R" worktree add -q -b fix/n7c-outside "$N7C/outside/wt-outside" HEAD || exit 1
ln -s "$N7C/outside" "$R/.worktrees/link-outside" || exit 1
python3 - "$SUT" >"$T/m_belt_revert.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = '    # >>> BELT:canon-refusal'
end = '    # <<< BELT:canon-refusal\n'
i = src.find(start)
j = src.find(end)
if i < 0 or j < 0 or src.count(start) != 1:
    sys.exit("the BELT:canon-refusal sentinels are missing or ambiguous — the revert mutant would be vacuous")
src = src[:i] + src[j + len(end):]
old = 'worktrees_canon="$(cd "$canon/.worktrees" 2>/dev/null && pwd -P)" || worktrees_canon=""'
if src.count(old) != 1:
    sys.exit(f"the canon line appears {src.count(old)} times after the cut, expected 1")
src = src.replace(old, 'worktrees_canon=""   # MUTANT: pre-fix state — a failed `cd`, belt gated/absent')
oldl = '        if [ -L "$c" ]; then skipped=$((skipped + 1)); continue; fi\n'
if src.count(oldl) != 1:
    sys.exit(f"the -L container skip appears {src.count(oldl)} times, expected 1")
src = src.replace(oldl, '')
sys.stdout.write(src)
PY
grep -qF 'BELT:canon-refusal' "$T/m_belt_revert.sh" \
    && bad "N7c-CONTROL: the refusal block survived the cut — the arm would be vacuous" \
    || ok "N7c-CONTROL: the mutant really removed the canon refusal (the pre-fix shape)"
grep -qF 'SKIP reason=worktrees-canon-unprovable' "$T/m_belt_revert.sh" \
    && bad "N7c-CONTROL: the refusal's own emit survived the cut — the revert is incomplete" \
    || ok "N7c-CONTROL: …and its SKIP emit with it, so nothing of the refusal remains"
bash -n "$T/m_belt_revert.sh" && ok "N7c-CONTROL: the revert mutant parses" \
    || bad "N7c-CONTROL: the revert mutant does not parse"
mutrun "$N7C" "$T/m_belt_revert.sh" --repo "$R"
assert_contains "$OUT" "WOULD-REMOVE path=$N7C/outside/wt-outside" \
    "N7c: with the canon unprovable and no refusal, the BELT IS GONE — an outside tree becomes eligible (❌ under the revert)"
assert_contains "$OUT" "pass complete" \
    "N7c: …and the pass reports a COMPLETED sweep with no containment belt — the silent fail-open the finding names"
assert_absent "$OUT" "SKIP reason=worktrees-canon-unprovable" \
    "N7c: …with no SKIP line, exactly as reported (nothing said anything)"
mutrun "$N7C" "$T/m_belt_revert.sh" --repo "$R" --apply
assert_contains "$OUT" "REMOVED path=$N7C/outside/wt-outside" \
    "N7c: …and the revert REMOVES it, which is why the refusal — not a warning — is the fix"
[ -d "$N7C/outside/wt-outside" ] \
    && bad "N7c: the pre-fix shape removed a worktree OUTSIDE the repo — this is the damage the refusal prevents" \
    || ok "N7c: the revert DESTROYS an outside checkout (nothing held it back but the belt that vanished)"

# ── C2. `LP_TAB` must BE the separator, not merely non-empty (#4289 review F1) ─────────────────
# ⛔ MEASURED FAIL-OPEN, DESTRUCTIVE, AND INTRODUCED BY THIS PR. The first cut validated EMPTINESS only
# (`[ -n "${LP_TAB:-}" ] || LP_TAB="$(printf '\t')"`), which made `LP_TAB` an IMPORTED SEAM: an ambient
# `LP_TAB=x` (or `' '`) splits nothing useful, every census row lands in `kind`, no `case` arm matches,
# and the tree a live process is working in reads HOLDER-FREE. Through the arm entry point that is a
# REMOVED live-held checkout with `removed=1 failed=0 rc=0` — the one direction the holder guard exists
# to make impossible. `origin/main` is immune (`IFS="$(printf '\t')"` reads no variable), so it is a
# regression, not a pre-existing shape.
C2F="$T/c2-census.tsv"
printf 'cwd\t111\t%s\n' "$R/.worktrees/landed" >"$C2F"
c2_held() { # c2_held <library> <value|unset> — does the census row naming the tree still read HELD?
    if [ "$2" = "unset" ]; then
        env -u LP_TAB bash -c '. "$1"; lp_path_held "$2" "$3"; printf "%s|%s\n" "$?" "$LP_HOLD_WHY"' _ "$1" "$C2F" "$R/.worktrees/landed"
    else
        LP_TAB="$2" bash -c '. "$1"; lp_path_held "$2" "$3"; printf "%s|%s\n" "$?" "$LP_HOLD_WHY"' _ "$1" "$C2F" "$R/.worktrees/landed"
    fi
}
assert_eq "$(c2_held "$LIB" unset)" "0|cwd pid 111" "C2: the control — an unset LP_TAB finds the holder"
assert_eq "$(c2_held "$LIB" '')" "0|cwd pid 111" "C2: an EMPTY LP_TAB falls back to the separator (the arm the first cut had)"
assert_eq "$(c2_held "$LIB" x)" "0|cwd pid 111" \
    "C2: a WRONG non-empty LP_TAB is corrected too — the destructive case (x is not a separator)"
assert_eq "$(c2_held "$LIB" ' ')" "0|cwd pid 111" "C2: …and a SPACE is no more a separator than a letter"
# The REVERT: restore the pre-fix non-emptiness test, and the wrong value must go back to reading
# HOLDER-FREE. Without this the arm could pass because the variable is ignored entirely.
N2LIB="$T/m_lib_lptab.sh"
python3 - "$LIB" >"$N2LIB" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = '''case "${LP_TAB-}" in
    $'\\t') : ;;                       # already the separator — nothing to do (also the double-source path)
    *)     LP_TAB=$'\\t' ;;             # unset, EMPTY, or WRONG: all three are the same answer
 esac'''
new = '[ -n "${LP_TAB:-}" ] || LP_TAB="$(printf \'\\t\')"   # PRE-FIX: emptiness only'
if src.count(old) != 1:
    sys.exit(f"the LP_TAB validation block appears {src.count(old)} times, expected 1 — the revert would be vacuous")
sys.stdout.write(src.replace(old, new))
PY
grep -qF 'PRE-FIX: emptiness only' "$N2LIB" \
    && ok "C2-CONTROL: the mutant really restored the emptiness-only test" \
    || bad "C2-CONTROL: the mutant did not restore the pre-fix line — the arm would be vacuous"
bash -n "$N2LIB" && ok "C2-CONTROL: the reverted library parses" || bad "C2-CONTROL: the reverted library does not parse"
assert_eq "$(c2_held "$N2LIB" x)" "1|" \
    "C2-CONTROL: with the pre-fix line an ambient LP_TAB=x reads a LIVE-HELD tree as holder-free (❌ the fail-open)"
assert_eq "$(c2_held "$N2LIB" '')" "0|cwd pid 111" \
    "C2-CONTROL: …while the EMPTY case it did handle still works (the fix is about the case nobody tested)"
# …and the destructive CONSEQUENCE through the arm entry point: a held tree survives `--apply` with a
# wrong `LP_TAB`. The fixture's `held` tree is pinned by the synthetic /proc row at pid 11, so this is
# the same witness the H1 mutation proves is load-bearing.
C2B="$(newbase C2b)"; mkfixture "$C2B" || exit 1
# shellcheck disable=SC2086
OUT="$(env $GITENV -u REPO -u REAP_LW_REPOS -u LP_PROC_ROOT LP_TAB=x REAP_LW_LIVE_PATHS="$LIB" \
            REAP_LW_PROC_ROOT="$C2B/proc" REAP_LW_STATE_DIR="$C2B/state" \
            bash "$SUT" --repo "$R" --apply 2>&1)"; SUT_RC=$?
assert_contains "$OUT" "KEPT reason=held detail=cwd pid 11 path=$R/.worktrees/held" \
    "C2: an --apply pass with a WRONG LP_TAB still sees the live holder and keeps its tree"
assert_absent "$OUT" "REMOVED path=$R/.worktrees/held" "C2: …so the held checkout is never removed"
[ -d "$R/.worktrees/held" ] && ok "C2: …and it is still on disk (the destructive case the finding measured)" \
    || bad "C2: --apply removed a LIVE-HELD tree because LP_TAB was wrong (the F1 fail-open is back)"

# ── N9. an UNENUMERABLE level-2 container is a refusal, not a `skipped=` (#4289 review F2) ──────
# ⛔ MEASURED FALSE PASS. The `-r`/`-x` refusal covers `$canon/.worktrees`, but a second-level container
# that cannot be listed — the level this PR introduced as TRAVERSED — yields no candidate, leaves
# `_container_had=0`, and was folded into `skipped`, which by this block's own definition cannot
# distinguish it from a plain data directory. MEASURED: baseline `examined=2`; after
# `chmod 000 .worktrees/fix` → `examined=1 skipped=1 … pass complete`, rc=0, the nested tree never named.
# Nothing is destroyed on that path (nothing unseen can be removed) — the RECORD lies, and
# `disk-reaper.sh` reads `REMOVED=`/rc, so it lands as `verdict_worktree=ok`.
N9="$(newbase N9)"; mknested "$N9" || exit 1
# Non-vacuity: the nested population is real and visible before the mode change.
run_sut "$N9" --repo "$R"
assert_contains "$OUT" "examined=7" "N9: the fixture really has 7 candidates (5 depth-1 + 2 depth-2) before the mode change"
if [ "$(id -u)" = 0 ]; then
    printf 'note N9: running as uid 0, which bypasses mode bits — the unenumerable-container arm is NOT asserted here\n'
else
    chmod 000 "$R/.worktrees/fix"
    run_sut "$N9" --repo "$R" --apply
    chmod 755 "$R/.worktrees/fix"
    assert_eq "$SUT_RC" 3 "N9: an unenumerable container is FAIL-CLOSED (exit 3, not a silent skipped=1 sweep)"
    assert_contains "$OUT" "SKIP reason=container-unreadable" "N9: the refusal names the cause and the container"
    assert_absent "$OUT" "pass complete" "N9: …and never reports a sweep it did not perform"
    [ -d "$R/.worktrees/fix/nested-clean" ] && ok "N9: nothing was removed" \
        || bad "N9: a tree was removed while its container could not be enumerated"
fi
# The REVERT: cut the container guard and the false PASS must come back verbatim.
N9C="$(newbase N9c)"; mknested "$N9C" || exit 1
python3 - "$SUT" >"$T/m_nocontainer.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = '''            if [ ! -r "$c" ] || [ ! -x "$c" ]; then
                rm -rf "$censusdir" 2>/dev/null
                note "$SCRIPT_NAME: ⛔ FAIL-CLOSED — '$c' under $canon cannot be enumerated".*?
                emit "SKIP reason=container-unreadable repo=$canon path=$c"
                RC=3; return 1
            fi
'''
import re
m = list(re.finditer(re.escape(old.split('\n')[0]), src))
if len(m) != 1:
    sys.exit(f"the container refusal appears {len(m)} times, expected 1 — the revert would be vacuous")
start = m[0].start()
end = src.index('            fi\n', src.index('emit "SKIP reason=container-unreadable')) + len('            fi\n')
sys.stdout.write(src[:start] + src[end:])
PY
grep -qF 'container-unreadable' "$T/m_nocontainer.sh" \
    && bad "N9-CONTROL: the container refusal survived the cut — the arm would be vacuous" \
    || ok "N9-CONTROL: the mutant really removed the container refusal (the pre-fix shape)"
bash -n "$T/m_nocontainer.sh" && ok "N9-CONTROL: the revert mutant parses" \
    || bad "N9-CONTROL: the revert mutant does not parse"
if [ "$(id -u)" = 0 ]; then
    printf 'note N9-CONTROL: uid 0 bypasses mode bits — the revert arm is NOT asserted here\n'
else
    chmod 000 "$R/.worktrees/fix"
    mutrun "$N9C" "$T/m_nocontainer.sh" --repo "$R"
    chmod 755 "$R/.worktrees/fix"
    assert_contains "$OUT" "pass complete" "N9-CONTROL: without the guard the pass COMPLETES over a population it never saw"
    assert_contains "$OUT" "skipped=" "N9-CONTROL: …folding the unenumerable container into skipped= (indistinguishable from a data dir)"
    assert_absent "$OUT" "container-unreadable" "N9-CONTROL: …with nothing said, which is the false PASS the finding measured"
fi

# ── summary ─────────────────────────────────────────────────────────────────────────────────────
printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
