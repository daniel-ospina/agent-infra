#!/usr/bin/env bash
# cell-checkout-converge.test.sh — self-check for scripts/checkout-hygiene/cell-checkout-converge.sh
# (agent-infra#3932 ask 2: a SANCTIONED fast-forward for a cell's lane-base checkout).
#
# Run: bash scripts/checkout-hygiene/cell-checkout-converge.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ THE FIXTURE ROOT IS NOT /tmp, AND THAT IS LOAD-BEARING RATHER THAN COSMETIC. The pass delegates its
# mutating moves to `hub-worktree.sh`, which REFUSES a main repo under `/tmp` — and on Linux `mktemp -d`
# returns `/tmp/…`, so a `/tmp` fixture would exercise only that refusal and every advance arm would
# "pass" vacuously by never running. (Same constraint, same remedy as `hub-worktree.test.sh`'s FIX_ROOT.)
# The `/tmp` refusal is itself asserted, once, at the end — as a REFUSAL, not as a crash.
#
# ⛔ NON-VACUITY IS THE POINT OF THE `--apply` ARMS. Each asserts the OUTCOME (behind_after=0, the tree
# clean, the captured ref ON THE ORIGIN) rather than the pass's own claim that it did something, because
# a pass that prints `converge=advanced` and moves nothing is the false PASS this whole feature exists
# to remove. Every dry-run arm asserts the NEGATIVE — the head did not move — for the same reason.
#
# Network: none. Every remote is a local bare repo.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS_SH="$SCRIPT_DIR/cell-checkout-converge.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }

assert_contains() { # <haystack> <needle> <label>
  if printf '%s' "$1" | grep -qF -- "$2"; then ok "$3"; else bad "$3 (missing: $2)"; fi
}
assert_not_contains() {
  if printf '%s' "$1" | grep -qF -- "$2"; then bad "$3 (unexpected: $2)"; else ok "$3"; fi
}
assert_eq() { # <actual> <expected> <label>
  if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi
}

# ── fixture ────────────────────────────────────────────────────────────────────────────────────
FIX_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
case "$FIX_ROOT" in
  /tmp|/tmp/*|/private/tmp|/private/tmp/*) FIX_ROOT="${HOME:-$PWD}/.ccc-fixtures" ;;
esac
mkdir -p "$FIX_ROOT" || exit 1
FIX="$(mktemp -d "$FIX_ROOT/ccc-XXXXXX")" || exit 1
trap 'rm -rf "$FIX"' EXIT
REAL="$(cd "$FIX" && pwd -P)"

ORIGIN="$REAL/origin.git"
REPO="$REAL/repo"
OTHER="$REAL/other"
STATE="$REAL/state"
ORIGIN_SEQ=0

git init -q --bare -b main "$ORIGIN" || exit 1
git init -q -b main "$REPO" || exit 1
git -C "$REPO" config user.email t@t
git -C "$REPO" config user.name t
printf '.worktrees/\n' >"$REPO/.gitignore"
printf 'base\n' >"$REPO/a.txt"
git -C "$REPO" add . >/dev/null
git -C "$REPO" commit -qm init
git -C "$REPO" remote add origin "$ORIGIN"
git -C "$REPO" push -q origin main
# A second clone advances the upstream, so "behind" is real rather than staged by a fake ref.
git clone -q "$ORIGIN" "$OTHER"
git -C "$OTHER" config user.email t@t
git -C "$OTHER" config user.name t

converge() { # <mode-args…> -> sets OUT, RC
  OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" "$@" 2>&1)"; RC=$?
}
advance_origin() { # <n> — a MONOTONIC counter, so a later call cannot write a file the earlier one
  # already committed with the same content (which made the commit a no-op and every downstream "behind"
  # assertion vacuous — measured while writing this suite).
  local i=1
  while [ "$i" -le "$1" ]; do
    ORIGIN_SEQ=$((ORIGIN_SEQ + 1))
    printf 'c%s\n' "$ORIGIN_SEQ" >"$OTHER/f$ORIGIN_SEQ.txt"
    git -C "$OTHER" add . >/dev/null
    git -C "$OTHER" commit -qm "up$ORIGIN_SEQ"
    i=$((i + 1))
  done
  git -C "$OTHER" push -q origin main
  git -C "$REPO" fetch -q origin
}
behind() { git -C "$REPO" rev-list --count HEAD..origin/main 2>/dev/null; }
head_sha() { git -C "$REPO" rev-parse HEAD 2>/dev/null; }

printf '\n── A. the reading, and the no-op gate ─────────────────────────────────────────\n'

converge --repo "$REPO"
assert_contains "$OUT" "converge=current" "A1 a checkout level with its upstream reports current"
assert_contains "$OUT" "behind=0" "A2 …and says so with behind=0"
assert_eq "$RC" "0" "A3 …and exits 0"

converge
assert_eq "$RC" "2" "A4 NO --repo is a usage refusal, never a silent no-op pass (#2198)"
assert_contains "$OUT" "no --repo given" "A5 …and names the refusal"

converge --status
assert_contains "$OUT" "converge-status=recorded" "A6 --status reads the pass record the earlier runs wrote"

printf '\n── B. advance: report-only must move NOTHING ─────────────────────────────────\n'

advance_origin 3
BEFORE="$(head_sha)"
converge --repo "$REPO"
assert_contains "$OUT" "converge=would-advance" "B1 report-only names the advance it would make"
assert_contains "$OUT" "behind=3" "B2 …with the real distance"
assert_eq "$(head_sha)" "$BEFORE" "B3 report-only moved no HEAD (the negative that makes --apply meaningful)"
assert_eq "$(behind)" "3" "B4 …and the tree is still behind"

printf '\n── C. advance: --apply actually converges ───────────────────────────────────\n'

converge --repo "$REPO" --apply
assert_contains "$OUT" "converge=advanced" "C1 --apply advances a clean base"
assert_contains "$OUT" "behind_after=0" "C2 …and reports behind_after=0"
assert_eq "$(behind)" "0" "C3 …which is TRUE of the tree, not just of the line"
assert_eq "$RC" "0" "C4 …exit 0"

printf '\n── D. dirty: captured to a pushed ref BEFORE anything moves ─────────────────\n'

advance_origin 1
printf 'wip\n' >"$REPO/untracked-wip.txt"
printf 'modified\n' >>"$REPO/a.txt"
BEFORE="$(head_sha)"
converge --repo "$REPO"
assert_contains "$OUT" "converge=would-salvage" "D1 report-only names the capture it would do"
assert_contains "$OUT" "dirty=2" "D2 …with the dirty-file count (untracked counts)"
assert_eq "$(head_sha)" "$BEFORE" "D3 report-only did not touch a dirty tree"
assert_contains "$(git -C "$REPO" status --porcelain)" "untracked-wip.txt" "D4 …and the work is still there"

converge --repo "$REPO" --apply
assert_contains "$OUT" "converge=salvaged" "D5 --apply captures then advances"
assert_contains "$OUT" "salvaged_ref=salvage/" "D6 …and NAMES the ref the work went to"
assert_eq "$(behind)" "0" "D7 …and the base is current"
assert_eq "$(git -C "$REPO" status --porcelain | wc -l | tr -d ' ')" "0" "D8 …and the tree is clean"
SREF="$(printf '%s' "$OUT" | sed -n 's/.*salvaged_ref=\([^ ]*\).*/\1/p' | head -1)"
assert_contains "$(git -C "$ORIGIN" branch --list "*${SREF##*/}*")" "salvage/" "D9 the captured ref EXISTS ON THE ORIGIN (recoverable from any box)"
assert_contains "$(git -C "$REPO" show "origin/$SREF:a.txt" 2>/dev/null)" "modified" "D10 …and it carries the captured CONTENT, not just a name"

printf '\n── E. detached HEAD: attach only when nothing is carried ────────────────────\n'

advance_origin 2
git -C "$REPO" checkout -q --detach HEAD~2
BEFORE="$(head_sha)"
converge --repo "$REPO"
assert_contains "$OUT" "converge=would-attach" "E1 report-only names the attach"
assert_eq "$(head_sha)" "$BEFORE" "E2 …and leaves the detached HEAD exactly where it was"
assert_eq "$(git -C "$REPO" branch --show-current)" "" "E3 …still detached"

converge --repo "$REPO" --apply
assert_contains "$OUT" "converge=attached" "E4 --apply attaches and advances"
assert_eq "$(git -C "$REPO" branch --show-current)" "main" "E5 …on main"
assert_eq "$(behind)" "0" "E6 …and current"

printf '\n── F. detached head CARRYING a commit is a refusal ─────────────────────────\n'

git -C "$REPO" checkout -q --detach origin/main
printf 'mine\n' >"$REPO/mine.txt"
git -C "$REPO" add . >/dev/null
git -C "$REPO" commit -qm "local-only commit"
advance_origin 1
BEFORE="$(head_sha)"
converge --repo "$REPO" --apply
assert_contains "$OUT" "converge=refused" "F1 a detached HEAD carrying a commit is refused"
assert_contains "$OUT" "why=detached-ahead" "F2 …named detached-ahead"
assert_eq "$RC" "3" "F3 …exit 3"
assert_eq "$(head_sha)" "$BEFORE" "F4 …and the commit is still there (nothing was discarded)"
git -C "$REPO" checkout -q main 2>/dev/null || true

printf '\n── G. divergence, off-base branch, no base branch ─────────────────────────\n'

printf 'local\n' >>"$REPO/a.txt"
git -C "$REPO" commit -qam "local divergence"
advance_origin 1
converge --repo "$REPO" --apply
assert_contains "$OUT" "why=diverged" "G1 a base carrying commits the upstream lacks is refused as diverged"
assert_eq "$RC" "3" "G2 …exit 3"
git -C "$REPO" reset -q --hard HEAD~1

git -C "$REPO" checkout -q -b feat/stranded
converge --repo "$REPO"
assert_contains "$OUT" "why=off-base-branch" "G3 a base standing on a feature branch is refused, never force-moved"
assert_contains "$OUT" "head_branch=feat/stranded" "G4 …and the branch it IS on is named"
assert_eq "$(git -C "$REPO" branch --show-current)" "feat/stranded" "G5 …and it was not moved"
git -C "$REPO" checkout -q main

NOMAIN="$REAL/nomain"
git init -q -b trunk "$NOMAIN"
git -C "$NOMAIN" config user.email t@t
git -C "$NOMAIN" config user.name t
printf 'x\n' >"$NOMAIN/x.txt"
git -C "$NOMAIN" add . >/dev/null
git -C "$NOMAIN" commit -qm init
converge --repo "$NOMAIN"
assert_contains "$OUT" "why=no-local-main" "G6 a checkout with no main/master names that instead of guessing a branch"

printf '\n── H. a linked worktree is a LANE tree and is never moved ──────────────────\n'

git -C "$REPO" worktree add -q --detach "$REAL/wt" origin/main
converge --repo "$REAL/wt" --apply
assert_contains "$OUT" "why=not-a-main-checkout" "H1 a linked worktree is refused, not advanced"
assert_eq "$RC" "3" "H2 …exit 3"

printf '\n── I. unreadable upstream is a refusal, never behind=0 ─────────────────────\n'

git -C "$REPO" remote set-url origin "$REAL/does-not-exist.git"
converge --repo "$REPO"
assert_contains "$OUT" "why=fetch-failed" "I1 an unreachable upstream is fetch-failed"
assert_not_contains "$OUT" "converge=current" "I2 …and never reads as current"
git -C "$REPO" remote set-url origin "$ORIGIN"

printf '\n── J. the lock: a live pass is not stomped, a dead one is reported ─────────\n'

mkdir -p "$STATE/lock"; printf '%s\n' "$$" >"$STATE/lock/pid"
converge --repo "$REPO"
assert_eq "$RC" "4" "J1 a lock held by a LIVE pid exits 4 rather than running a second pass"
assert_contains "$OUT" "why=lock-held" "J2 …and says so"
printf '%s\n' "999999" >"$STATE/lock/pid"
converge --repo "$REPO"
assert_eq "$RC" "4" "J3 a lock whose pid is GONE is reported, never silently stolen"
assert_contains "$OUT" "re-run with CELL_CONVERGE_BREAK_LOCK=1" "J4 …and names the operator's way through"
rm -rf "$STATE/lock"

printf '\n── K. the sanctioned path s own /tmp rule is surfaced, not swallowed ───────\n'

# hub-worktree.sh refuses a /tmp main repo (its worktrees would be reaped). Linux mktemp gives /tmp, so
# this arm is only meaningful where we can build one — and when we cannot, we say so rather than pass.
TMPSPACE="$(mktemp -d 2>/dev/null || true)"
case "$TMPSPACE" in
  /tmp/*|/private/tmp/*)
    TMPO="$TMPSPACE/o.git"
    TMPREPO="$TMPSPACE/repo"
    TMPCLONE="$TMPSPACE/clone"
    git init -q --bare -b main "$TMPO" >/dev/null 2>&1
    git init -q -b main "$TMPREPO" >/dev/null 2>&1
    git -C "$TMPREPO" config user.email t@t; git -C "$TMPREPO" config user.name t
    printf 'a\n' >"$TMPREPO/a.txt"; git -C "$TMPREPO" add . >/dev/null; git -C "$TMPREPO" commit -qm i
    git -C "$TMPREPO" remote add origin "$TMPO"; git -C "$TMPREPO" push -q origin main
    # The upstream must MOVE, so the pass reaches the ADVANCE — the arm that delegates to
    # hub-worktree.sh and therefore the one that meets its /tmp refusal. A repo merely detached at its
    # own tip never gets that far (measured while writing this suite).
    git clone -q "$TMPO" "$TMPCLONE"
    git -C "$TMPCLONE" config user.email t@t; git -C "$TMPCLONE" config user.name t
    printf 'b\n' >"$TMPCLONE/b.txt"; git -C "$TMPCLONE" add . >/dev/null; git -C "$TMPCLONE" commit -qm ii
    git -C "$TMPCLONE" push -q origin main
    git -C "$TMPREPO" checkout -q --detach HEAD
    converge --repo "$TMPREPO" --apply
    assert_contains "$OUT" "why=tmp-repo-refused" "K1 a /tmp-rooted base names the sanctioned path's own refusal"
    assert_eq "$RC" "3" "K2 …as a refusal (a human decides), not a crash"
    ;;
  *) printf '  ⏭  K skipped: no /tmp-backed fixture root available on this host\n' ;;
esac
[ -n "$TMPSPACE" ] && rm -rf "$TMPSPACE"

printf '\n── L. the record is durable and never claims a pass that did not run ──────\n'

rm -rf "$STATE"
converge --status
assert_eq "$RC" "1" "L1 an empty state dir reports never-ran (not healthy)"
assert_contains "$OUT" "converge-status=never" "L2 …and names it"
converge --repo "$REPO" --apply
assert_contains "$OUT" "converge-pass" "L3 a run writes its pass line"
assert_eq "$(grep -c 'verdict=' "$STATE/last-pass.env")" "1" "L4 the record carries the verdict"
assert_eq "$([ -s "$STATE/history.jsonl" ] && echo yes)" "yes" "L5 …and the append-only history the 'did it ever run' question needs"

printf '\n──────────────────────────────────────────────────────────────────────────\n'
printf 'cell-checkout-converge: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
