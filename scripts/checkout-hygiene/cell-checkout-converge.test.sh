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
  if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3 (missing: $2)"; fi
}
assert_not_contains() {
  if grep -qF -- "$2" <<<"$1"; then bad "$3 (unexpected: $2)"; else ok "$3"; fi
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
assert_contains "$OUT" "converge=would-advance repo=" "B1 report-only names the advance it would make"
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


printf '\n── M. a `master` base is converged too, not refused as unreadable ─────────\n'

# ⛔ THIS ARM EXISTS BECAUSE THE DEFECT IT PINS SHIPPED GREEN. The distance was measured against the
# literal `origin/main` while the base selector deliberately accepts `master`, so a `master` box was
# refused as `why=rev-list-unreadable` — a label describing broken git plumbing — and retried forever by
# any unattended loop. G6 only covered "no main AND no master", which is why nothing caught it.
MOSPACE="$REAL/master-fixture"
git init -q --bare -b master "$MOSPACE-o.git"
git init -q -b master "$MOSPACE"
git -C "$MOSPACE" config user.email t@t; git -C "$MOSPACE" config user.name t
printf 'm\n' >"$MOSPACE/m.txt"; git -C "$MOSPACE" add . >/dev/null; git -C "$MOSPACE" commit -qm i
git -C "$MOSPACE" remote add origin "$MOSPACE-o.git"; git -C "$MOSPACE" push -q origin master
git clone -q "$MOSPACE-o.git" "$MOSPACE-c"
git -C "$MOSPACE-c" config user.email t@t; git -C "$MOSPACE-c" config user.name t
printf 'm2\n' >"$MOSPACE-c/m2.txt"; git -C "$MOSPACE-c" add . >/dev/null; git -C "$MOSPACE-c" commit -qm ii
git -C "$MOSPACE-c" push -q origin master
converge --repo "$MOSPACE" --apply
assert_contains "$OUT" "converge=advanced" "M1 a master-based checkout is ADVANCED"
assert_contains "$OUT" "branch=master" "M2 …and the base it used is named"
assert_not_contains "$OUT" "rev-list-unreadable" "M3 …and is never mislabelled as unreadable git plumbing"
assert_eq "$(git -C "$MOSPACE" rev-list --count HEAD..origin/master)" "0" "M4 …and the tree really is current"

printf '\n── N. a capture that DECLINES ends the run, with the work still in place ───\n'

# ⛔ THE HEADLINE SAFETY CLAIM OF THIS PASS ("a capture that declines ends the run") HAD NO ARM. Every
# dirty-path assertion proved the SUCCESS case, so deleting the `if ! run_salvage` block and falling
# through to the advance would have left the suite fully green — a non-discriminating test over the one
# property the design rests on. The stub makes `salvage` fail WITHOUT producing a ref: the
# "nothing was captured" branch.
STUB="$REAL/passdir"
mkdir -p "$STUB"
cp "$PASS_SH" "$STUB/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$STUB/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/ignored-collision.sh" "$STUB/ignored-collision.sh"
cat >"$STUB/hub-worktree.sh" <<'STUBEOF'
#!/usr/bin/env bash
# The pass ASKS `precheck` before it plans (so report mode refuses what apply refuses). This stub models
# a delegated path whose pre-mutation guards are happy and whose CAPTURE declines — the branch under
# test. A stub that refused precheck too would test the wrong arm.
[ "${1:-}" = "precheck" ] && { echo "precheck=ok path=$2"; exit 0; }
echo "hub-worktree: stub: refusing (fixture)" >&2
exit 1
STUBEOF
chmod +x "$STUB/hub-worktree.sh"
NDIR="$REAL/nfixture"
git init -q --bare -b main "$NDIR-o.git"
git init -q -b main "$NDIR"
git -C "$NDIR" config user.email t@t; git -C "$NDIR" config user.name t
printf '.worktrees/\n' >"$NDIR/.gitignore"; printf 'n\n' >"$NDIR/n.txt"
git -C "$NDIR" add . >/dev/null; git -C "$NDIR" commit -qm i
git -C "$NDIR" remote add origin "$NDIR-o.git"; git -C "$NDIR" push -q origin main
git clone -q "$NDIR-o.git" "$NDIR-c"
git -C "$NDIR-c" config user.email t@t; git -C "$NDIR-c" config user.name t
printf 'n2\n' >"$NDIR-c/n2.txt"; git -C "$NDIR-c" add . >/dev/null; git -C "$NDIR-c" commit -qm ii
git -C "$NDIR-c" push -q origin main
git -C "$NDIR" fetch -q origin
printf 'precious\n' >"$NDIR/only-copy.txt"
printf 'edited\n' >>"$NDIR/n.txt"
BEFORE="$(git -C "$NDIR" rev-parse HEAD)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$STUB/cell-checkout-converge.sh" --repo "$NDIR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "why=salvage-refused" "N1 a declined capture is reported as salvage-refused"
assert_eq "$RC" "3" "N2 …exit 3"
assert_eq "$(git -C "$NDIR" rev-parse HEAD)" "$BEFORE" "N3 …and NOTHING moved (the advance never ran)"
assert_contains "$(git -C "$NDIR" status --porcelain)" "only-copy.txt" "N4 …and the work is still on disk"
assert_eq "$(git -C "$NDIR" rev-list --count HEAD..origin/main)" "1" "N5 …and the repo is still behind, as reported"

printf '\n── O. a report-only run must never RECORD an effect it did not have ──────\n'

# ⛔ THE DEFAULT MODE USED TO WRITE `ok=1 verdict=converged` for a stale box. `history.jsonl` is what a
# monitor reads to answer "is this box converged", so that record is the false PASS this family exists to
# remove — and the default mode is the one nobody watches.
rm -rf "$STATE"
converge --repo "$NDIR"
assert_contains "$OUT" "converge=would-salvage" "O1 the report names what it would do"
assert_eq "$(sed -n 's/^verdict=//p' "$STATE/last-pass.env")" "reported" "O2 the record says REPORTED, never converged"
assert_eq "$(sed -n 's/^applied=//p' "$STATE/last-pass.env")" "0" "O3 …with applied=0"
assert_eq "$(sed -n 's/^ok=//p' "$STATE/last-pass.env")" "unknown" "O4 …and ok is not 1"

printf '\n── P. a lock that CANNOT be created is a failure, not "another pass" ───────\n'

# ⛔ ENOSPC or an unwritable state dir was reported as `why=lock-held` exit 4 — "wait for a pass that
# does not exist" — with nothing on stderr. The #3268 confinement, applied to the lock itself.
BADSTATE="$REAL/badstate"
rm -rf "$BADSTATE"; mkdir -p "$BADSTATE"
: >"$BADSTATE/lock"          # a FILE where the lock DIRECTORY belongs: mkdir can never succeed
OUT="$(CELL_CONVERGE_STATE_DIR="$BADSTATE" bash "$PASS_SH" --repo "$REPO" 2>&1)"; RC=$?
assert_eq "$RC" "1" "P1 an uncreatable lock exits 1 (operational failure)"
assert_contains "$OUT" "cannot create the lock" "P2 …and says so"
assert_not_contains "$OUT" "why=lock-held" "P3 …and never claims another pass holds it"

printf '\n── Q. --verify RECORDS the gate'"'"'s own verdict, in the artifact ─────────\n'

# A stub instrument with a known answer. The seam names the INSTRUMENT; the verdict published is still the
# instrument's own line, which is the only thing `--verify` is allowed to report.
PFDIR="$REAL/pfstub"; mkdir -p "$PFDIR"
cp "$PASS_SH" "$PFDIR/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$PFDIR/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/ignored-collision.sh" "$PFDIR/ignored-collision.sh"
cp "$SCRIPT_DIR/hub-worktree.sh" "$PFDIR/hub-worktree.sh"
cat >"$PFDIR/stub-preflight.sh" <<'PFEOF'
#!/usr/bin/env bash
echo "[cell-lane-preflight] LANE_CAPABILITY=ok host=fixture pi=stub answered_ms=1 repo=fixture behind=0 role=base"
exit 0
PFEOF
chmod +x "$PFDIR/stub-preflight.sh"
rm -rf "$STATE"
OUT="$(CELL_CONVERGE_PREFLIGHT_SH="$PFDIR/stub-preflight.sh" CELL_CONVERGE_STATE_DIR="$STATE" bash "$PFDIR/cell-checkout-converge.sh" --repo "$REPO" --apply --verify 2>&1)"; RC=$?
assert_eq "$RC" "0" "Q1 a verified run exits 0"
assert_contains "$OUT" "LANE_CAPABILITY=ok" "Q2 …and prints the gate's verdict"
assert_contains "$(cat "$STATE/last-pass.env")" "LANE_CAPABILITY=ok" "Q3 …and the RECORD carries it (it used to be stdout-only)"

# ⛔ AND A VERIFY THAT CANNOT RUN IS AN OPERATIONAL FAILURE, NOT A REFUSAL BY THE BOX (finding: it was
# mapped to 3, so a caller published a checkout remedy for a box whose preflight was simply not deployed).
NOPF="$REAL/nopf"; mkdir -p "$NOPF"
cp "$PASS_SH" "$NOPF/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$NOPF/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/ignored-collision.sh" "$NOPF/ignored-collision.sh"
cp "$SCRIPT_DIR/hub-worktree.sh" "$NOPF/hub-worktree.sh"
rm -rf "$STATE"
OUT="$(CELL_CONVERGE_PREFLIGHT_SH="$NOPF/absent.sh" CELL_CONVERGE_STATE_DIR="$STATE" bash "$NOPF/cell-checkout-converge.sh" --repo "$REPO" --apply --verify 2>&1)"; RC=$?
assert_eq "$RC" "1" "Q4 a missing verify instrument exits 1"
assert_contains "$OUT" "reason=preflight-absent" "Q5 …and names the absence rather than the box"

printf '\n── R. detached AND dirty: the CAPTURE precedes the attach ─────────────────\n'

# ⛔ THE FIXTURE IS c2's MEASURED SHAPE: detached HEAD with a dirty set on top (#3932, comment
# 7283387776 — 2 of 4 cells were detached, 2 carried large dirty sets, and at least one was both).
# The pass used to attach BEFORE capturing, and an attach refuses a dirty tree, so this shape printed
# `would-attach` in report mode and `why=attach-failed` in apply mode: the report advertised a plan its
# own apply run could not execute, and NO ref was captured. Both halves are asserted here — the ref on
# the ORIGIN carrying the captured content, and the report naming the same verdict apply produces.
RDIR="$REAL/rfixture"
git init -q --bare -b main "$RDIR-o.git"
git init -q -b main "$RDIR"
git -C "$RDIR" config user.email t@t; git -C "$RDIR" config user.name t
printf '.worktrees/\n' >"$RDIR/.gitignore"; printf 'r\n' >"$RDIR/r.txt"
git -C "$RDIR" add . >/dev/null; git -C "$RDIR" commit -qm i
git -C "$RDIR" remote add origin "$RDIR-o.git"; git -C "$RDIR" push -q origin main
git clone -q "$RDIR-o.git" "$RDIR-c"
git -C "$RDIR-c" config user.email t@t; git -C "$RDIR-c" config user.name t
printf 'r2\n' >"$RDIR-c/r2.txt"; git -C "$RDIR-c" add . >/dev/null; git -C "$RDIR-c" commit -qm ii
git -C "$RDIR-c" push -q origin main
git -C "$RDIR" fetch -q origin
git -C "$RDIR" checkout -q --detach HEAD
printf 'only-copy\n' >"$RDIR/detached-wip.txt"
printf 'edited\n' >>"$RDIR/r.txt"
assert_eq "$(git -C "$RDIR" branch --show-current)" "" "R0 the fixture really is DETACHED"
assert_eq "$(git -C "$RDIR" status --porcelain | wc -l | tr -d ' ')" "2" "R0b …and DIRTY (the shape that could never converge)"
RHEAD="$(git -C "$RDIR" rev-parse HEAD)"

converge --repo "$RDIR"
assert_contains "$OUT" "converge=would-salvage repo=" "R1 report mode PREDICTS the capture"
assert_not_contains "$OUT" "would-attach" "R2 …and never advertises an attach that apply refuses"
assert_eq "$(git -C "$RDIR" rev-parse HEAD)" "$RHEAD" "R3 report-only moved nothing"
assert_eq "$(git -C "$RDIR" branch --show-current)" "" "R4 …and left the head detached"
REPORT_KIND="$(printf '%s' "$OUT" | sed -n 's/^converge=would-\([a-z-]*\).*/\1/p' | head -1)"

converge --repo "$RDIR" --apply
assert_contains "$OUT" "converge=salvaged" "R5 apply CAPTURES first, then converges"
assert_contains "$OUT" "salvaged_ref=salvage/" "R6 …and NAMES the ref the dirty set went to"
APPLY_KIND="$(printf '%s' "$OUT" | sed -n 's/^converge=\([a-z-]*\).*/\1/p' | head -1)"
# The report form of a KIND is the known vocabulary (`would-salvage`), the apply form is the KIND — so
# the two are compared through that mapping rather than by string equality.
case "$REPORT_KIND" in
  advance) REPORTED_AS=advanced ;;
  salvage) REPORTED_AS=salvaged ;;
  attach)  REPORTED_AS=attached ;;
  *)       REPORTED_AS="$REPORT_KIND" ;;
esac
assert_eq "$APPLY_KIND" "$REPORTED_AS" "R7 report and apply name the SAME verdict (a report that lies is the defect)"
RSREF="$(printf '%s' "$OUT" | sed -n 's/.*salvaged_ref=\([^ ]*\).*/\1/p' | head -1)"
assert_contains "$(git -C "$RDIR-o.git" branch --list 'salvage/*')" "salvage/" "R8 the captured ref EXISTS ON THE ORIGIN"
assert_contains "$(git -C "$RDIR" show "origin/$RSREF:detached-wip.txt" 2>/dev/null)" "only-copy" "R9 …carrying the captured CONTENT, not just a name"
assert_eq "$(git -C "$RDIR" branch --show-current)" "main" "R10 …and the head is now ATTACHED"
assert_eq "$(git -C "$RDIR" rev-list --count HEAD..origin/main)" "0" "R11 …and current"
assert_eq "$(git -C "$RDIR" status --porcelain | wc -l | tr -d ' ')" "0" "R12 …and clean"

printf '\n── S. a /tmp CELL checkout: a DECLARED root converges, a scratch copy still refuses ─────\n'

# ⛔ THE CELL TOPOLOGY, which is why the PR could not be verified on a cell at all. A cell's lane base
# lives under /tmp — `cloud-cell-bringup.sh:2810` (\"a cell's checkout lives under /tmp (`/tmp/cell-ai`)\")
# and `docs/ops/disk-consumers.md`, which measures `/tmp/cell-ai` and `/tmp/cell-t3` — while
# `hub-worktree.sh` refused EVERY /tmp main repo before mode dispatch, so both mutating verbs refused and
# no cell could be converged. The guard is now IDENTITY-based, so BOTH halves are asserted: an undeclared
# /tmp copy is still refused (the class it was written for), and a DECLARED durable root converges.
# A fixture-only path, so a host without a /tmp-backed mktemp says so instead of passing vacuously.
SSPACE="$(mktemp -d 2>/dev/null || true)"
case "$SSPACE" in
  /tmp/*|/private/tmp/*)
    mk() { # <root> — a dirty+behind main checkout, NOT detached (a cell's other dominant shape)
      git init -q --bare -b main "$1-o.git" >/dev/null 2>&1
      git init -q -b main "$1" >/dev/null 2>&1
      git -C "$1" config user.email t@t; git -C "$1" config user.name t
      printf '.worktrees/\n' >"$1/.gitignore"; printf 's\n' >"$1/s.txt"
      git -C "$1" add . >/dev/null; git -C "$1" commit -qm i
      git -C "$1" remote add origin "$1-o.git"; git -C "$1" push -q origin main
      git clone -q "$1-o.git" "$1-c"
      git -C "$1-c" config user.email t@t; git -C "$1-c" config user.name t
      printf 's2\n' >"$1-c/s2.txt"; git -C "$1-c" add . >/dev/null; git -C "$1-c" commit -qm ii
      git -C "$1-c" push -q origin main
      git -C "$1" fetch -q origin
      printf 'wip\n' >"$1/cell-wip.txt"; printf 'mod\n' >>"$1/s.txt"
    }
    SREPO="$SSPACE/repo"; mk "$SREPO"
    SBEFORE="$(git -C "$SREPO" rev-parse HEAD)"

    # (1) UNDECLARED — the scratch-copy class the guard exists for. Still refused, and the refusal names
    # the one-line seam that declares it, so the operator is not left to guess.
    OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$SREPO" --apply 2>&1)"; RC=$?
    assert_contains "$OUT" "why=tmp-repo-refused" "S1 an UNDECLARED /tmp checkout is still REFUSED"
    assert_contains "$OUT" "CELL_DURABLE_ROOTS" "S2 …and the refusal names the seam that declares it"
    assert_eq "$RC" "3" "S3 …as a refusal, exit 3"
    assert_eq "$(git -C "$SREPO" rev-parse HEAD)" "$SBEFORE" "S4 …with nothing moved"
    assert_contains "$(git -C "$SREPO" status --porcelain)" "cell-wip.txt" "S5 …and the work still on disk"

    # (1b) REPORT MODE MUST REFUSE IT TOO. Found in live output on pi-cell-4, not by reasoning: an
    # undeclared /tmp checkout reported `converge=would-salvage` rc 0 while apply refused — because the
    # /tmp guard lives one level down, in the delegated verb that report mode never reaches. Same class
    # as `would-attach` over a dirty tree, one level further out, so it gets its own arm.
    OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$SREPO" 2>&1)"; RC=$?
    assert_contains "$OUT" "why=tmp-repo-refused" "S5b REPORT mode refuses exactly what apply refuses"
    assert_not_contains "$OUT" "would-salvage" "S5c …and never advertises the capture over it"
    assert_eq "$RC" "3" "S5d …as a refusal, exit 3 (a report is not a success here)"

    # (2) DECLARED as the box's own layer root — the `/tmp/cell-ai` case, the value
    # `cloud-cell-bringup.sh:2817` actually passes. It must converge, capture included.
    OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" AGENT_INFRA_PATH="$SREPO" bash "$PASS_SH" --repo "$SREPO" --apply 2>&1)"; RC=$?
    assert_contains "$OUT" "converge=salvaged" "S6 a DECLARED /tmp root (AGENT_INFRA_PATH) converges"
    assert_contains "$OUT" "salvaged_ref=salvage/" "S7 …capturing the dirty set first and naming the ref"
    assert_eq "$RC" "0" "S8 …exit 0"
    assert_eq "$(git -C "$SREPO" rev-list --count HEAD..origin/main)" "0" "S9 …and the checkout is really current"
    assert_eq "$(git -C "$SREPO" status --porcelain | wc -l | tr -d ' ')" "0" "S10 …and clean"
    SSREF="$(printf '%s' "$OUT" | sed -n 's/.*salvaged_ref=\([^ ]*\).*/\1/p' | head -1)"
    assert_contains "$(git -C "$SREPO" show "origin/$SSREF:cell-wip.txt" 2>/dev/null)" "wip" "S11 …and the captured content is ON THE ORIGIN"

    # (3) DECLARED through the OTHER seam (CELL_DURABLE_ROOTS) — the second repo of a cell, e.g.
    # `/tmp/cell-t3`, which is neither AGENT_INFRA_PATH nor under CELL_HOME. One line, no code edit.
    SREPO2="$SSPACE/repo2"; mk "$SREPO2"
    OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" CELL_DURABLE_ROOTS="$SREPO2" bash "$PASS_SH" --repo "$SREPO2" --apply 2>&1)"; RC=$?
    assert_contains "$OUT" "converge=salvaged" "S12 CELL_DURABLE_ROOTS admits a second /tmp primary clone"
    assert_eq "$RC" "0" "S13 …exit 0"
    assert_eq "$(git -C "$SREPO2" rev-list --count HEAD..origin/main)" "0" "S14 …and it is current"

    # (4) DECLARED through `INFRA_ROOT` — the variable a cell's UNITS actually carry. Measured on
    # pi-cell-4: `systemctl show eldato-orchestrator -p Environment` carries `INFRA_ROOT=` and NO
    # `AGENT_INFRA_PATH` (that one is a profile variable AGENTS.md asks a human to add). Without this
    # arm a later edit could drop the only source that works on a real cell's unit and stay green.
    SREPO3="$SSPACE/repo3"; mk "$SREPO3"
    OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" INFRA_ROOT="$SREPO3" bash "$PASS_SH" --repo "$SREPO3" --apply 2>&1)"; RC=$?
    assert_contains "$OUT" "converge=salvaged" "S15 INFRA_ROOT (what a cell's units carry) admits a /tmp clone"
    assert_eq "$RC" "0" "S16 …exit 0"
    assert_eq "$(git -C "$SREPO3" rev-list --count HEAD..origin/main)" "0" "S17 …and it is current"
    ;;
  *) printf '  ⏭  S skipped: no /tmp-backed fixture root available on this host\n' ;;
esac
[ -n "$SSPACE" ] && rm -rf "$SSPACE"

printf '\n── T. a STALE paired hub-worktree.sh must not make a report-only run MOVE the hub ───\n'

# ⛔ THE P1 THIS PINS. `precheck` is answered by a paired copy of `hub-worktree.sh`. An OLDER copy parses
# `precheck <path>` as CREATE mode — branch `precheck`, exit 0, a NEW WORKTREE — so a pass that keyed its
# "did precheck answer?" test on the EXIT CODE read that as a clean pass, and a REPORT-ONLY run (the
# contract: "nothing touched", applied=0) created a branch and a worktree on the hub and reported success.
# Measured by review; nothing in the suite would have noticed. So: no verdict line ⇒ refuse, whatever rc.
TDIR="$REAL/tstale"; mkdir -p "$TDIR"
cp "$PASS_SH" "$TDIR/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$TDIR/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/ignored-collision.sh" "$TDIR/ignored-collision.sh"
cat >"$TDIR/hub-worktree.sh" <<'STUBEOF'
#!/usr/bin/env bash
# A pre-`precheck` copy, FAITHFUL about the consequence: CREATE mode really does this to `precheck <path>`,
# so the stub really does it too. A stub that only PRINTED the line would leave T4/T5 vacuous.
# A faithful pre-`precheck` copy: CREATE mode parsing, exactly as the old file does it.
if [ "$1" = "precheck" ]; then
  REPO_ARG="${2:-$PWD}"
  if [ ! -d "$REPO_ARG" ]; then echo "hub-worktree: '$REPO_ARG' is not a directory" >&2; exit 2; fi
  echo "hub-worktree: creating $REPO_ARG/.worktrees/precheck (-b precheck, never detached)…"
  git -C "$REPO_ARG" worktree add -q "$REPO_ARG/.worktrees/precheck" -b precheck HEAD 2>/dev/null
  echo "hub-worktree: creating done"
  exit 0
fi
echo "hub-worktree: stub: refusing (fixture)" >&2
exit 1
STUBEOF
chmod +x "$TDIR/hub-worktree.sh"
TDREPO="$REAL/tfixture"
git init -q --bare -b main "$TDREPO-o.git"
git init -q -b main "$TDREPO"
git -C "$TDREPO" config user.email t@t; git -C "$TDREPO" config user.name t
printf '.worktrees/\n' >"$TDREPO/.gitignore"; printf 't\n' >"$TDREPO/t.txt"
git -C "$TDREPO" add . >/dev/null; git -C "$TDREPO" commit -qm i
git -C "$TDREPO" remote add origin "$TDREPO-o.git"; git -C "$TDREPO" push -q origin main
git clone -q "$TDREPO-o.git" "$TDREPO-c"
git -C "$TDREPO-c" config user.email t@t; git -C "$TDREPO-c" config user.name t
printf 't2\n' >"$TDREPO-c/t2.txt"; git -C "$TDREPO-c" add . >/dev/null; git -C "$TDREPO-c" commit -qm ii
git -C "$TDREPO-c" push -q origin main
git -C "$TDREPO" fetch -q origin
TBEFORE="$(git -C "$TDREPO" rev-parse HEAD)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$TDIR/cell-checkout-converge.sh" --repo "$TDREPO" 2>&1)"; RC=$?
assert_contains "$OUT" "why=precheck-unreadable" "T1 an unanswerable precheck is a REFUSAL, not a pass"
assert_eq "$RC" "3" "T2 …exit 3"
assert_eq "$(git -C "$TDREPO" rev-parse HEAD)" "$TBEFORE" "T3 …and REPORT mode moved no HEAD"
assert_eq "$(git -C "$TDREPO" branch --list 'precheck' | wc -l | tr -d ' ')" "0" "T4 …and created NO branch (the stale pair would have)"
assert_eq "$(git -C "$TDREPO" worktree list | wc -l | tr -d ' ')" "1" "T5 …and NO worktree (the mutation a report must never make)"

# ── T2. the OTHER half: NO VERDICT LINE and rc 0 ────────────────────────────────────────────────
# ⛔ ARM T ALONE DOES NOT PIN THIS. Its stub exits 2, so T only ever exercises "no verdict line **and**
# rc != 0" — which the old rc-keyed arm refused too, and reverting the `*)` arm to `if [ "$pc_rc" -ne 0 ]`
# left the whole suite green (measured by review). This stub is the surviving shape: a copy of a FUTURE
# hub-worktree.sh whose output format changed — it answers, cheerfully, with something nobody parses, and
# exits 0. That must refuse: an unknown verdict is not "the delegated path will accept this".
UIDIR="$REAL/tunknown"; mkdir -p "$UIDIR"
cp "$PASS_SH" "$UIDIR/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$UIDIR/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/ignored-collision.sh" "$UIDIR/ignored-collision.sh"
cat >"$UIDIR/hub-worktree.sh" <<'STUBEOF'
#!/usr/bin/env bash
# A future copy: a new verdict format, exit 0. Nothing here is a line the caller knows.
echo "hub-worktree: precheck: {verdict: probably-fine}"
exit 0
STUBEOF
chmod +x "$UIDIR/hub-worktree.sh"
UBEFORE="$(git -C "$TDREPO" rev-parse HEAD)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$UIDIR/cell-checkout-converge.sh" --repo "$TDREPO" 2>&1)"; RC=$?
assert_contains "$OUT" "why=precheck-unreadable" "T2-1 an UNRECOGNISED precheck answer with rc 0 is a REFUSAL"
assert_eq "$RC" "3" "T2-2 …exit 3"
assert_eq "$(git -C "$TDREPO" rev-parse HEAD)" "$UBEFORE" "T2-3 …and nothing moved"

printf '\n── U. the ATTACH own predicate gates report mode too ──────────────────────\n'

# ⛔ `attach.sh` refuses when HEAD carries commits `refs/heads/<base>` does NOT have, and that is a
# DIFFERENT relation from `origin/<base>..HEAD`. A detached HEAD parked exactly ON the upstream tip
# while the LOCAL base branch trails it reads `ahead=0` on the upstream relation — so the plan said
# `KIND=attached` and report printed `would-attach` rc 0 — while apply refused `why=attach-failed`,
# the one false PASS this pass must never emit (agent-infra#4283 review, F1). Both arms are asserted
# here, and the two relation counts are asserted FIRST so a fixture that stops reproducing the shape
# reddens this arm instead of passing it vacuously.
UO="$REAL/uo.git"; UR="$REAL/urepo"; US="$REAL/useed"
git init -q --bare -b main "$UO" || exit 1
git init -q -b main "$UR" || exit 1
git -C "$UR" config user.email t@t; git -C "$UR" config user.name t
printf 'u\n' >"$UR/u.txt"; git -C "$UR" add . >/dev/null; git -C "$UR" commit -qm uinit
git -C "$UR" remote add origin "$UO"; git -C "$UR" push -q origin main
git clone -q "$UO" "$US"
git -C "$US" config user.email t@t; git -C "$US" config user.name t
printf 'u2\n' >"$US/u2.txt"; git -C "$US" add . >/dev/null; git -C "$US" commit -qm u2
printf 'u3\n' >"$US/u3.txt"; git -C "$US" add . >/dev/null; git -C "$US" commit -qm u3
git -C "$US" push -q origin main
git -C "$UR" fetch -q origin
git -C "$UR" checkout -q --detach origin/main
assert_eq "$(git -C "$UR" rev-list --count origin/main..HEAD)" "0" "U0 HEAD is level with the UPSTREAM (ahead=0 — the old plan said 'attached')"
assert_eq "$(git -C "$UR" rev-list --count refs/heads/main..HEAD)" "2" "U0b …yet the LOCAL base is 2 behind, which is what attach refuses on"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$UR" 2>&1)"; RC=$?
assert_contains "$OUT" "why=attach-failed" "U1 report mode REFUSES the shape apply refuses"
assert_not_contains "$OUT" "would-attach" "U2 …and never advertises would-attach for it"
assert_contains "$OUT" "base_ahead=2" "U2b …naming the LOCAL-base relation, not the upstream ahead="
assert_contains "$OUT" "dirty=0" "U2c …and carrying dirty= so an un-captured dirty set is never invisible"
assert_eq "$RC" "3" "U3 …exit 3 in report mode"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$UR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "why=attach-failed" "U4 apply mode refuses the same way"
assert_eq "$RC" "3" "U5 …exit 3"
assert_eq "$(git -C "$UR" rev-list --count origin/main..HEAD)" "0" "U6 …and the tree did not move"

printf '\n── W. the ATTACH never overwrites a hub-local IGNORED file ────────────────\n'

# ⛔ THE P1 THIS PINS (agent-infra#4283 review at d0c6ba2d1). `git checkout` refuses to overwrite an
# UNTRACKED file and **silently overwrites an IGNORED one** — measured directly: a detached tree with
# `.gitignore`d `secret.txt` present locally, `main` tracking the same path, `git checkout main` → rc 0,
# no warning, local content GONE. Every plan-stage gate passes BY CONSTRUCTION (the file is ignored, so
# `git status --porcelain -uall` is empty; and the detached HEAD is an ancestor of the local base, so the
# attach's own `refs/heads/main..HEAD` predicate is 0) and `salvage` deliberately captures no ignored
# junk, so there is no ref to recover from — while the pass record says `applied=1 ok=1 verdict=converged`.
# The ADVANCE arm refuses the identical collision (`why=sanctioned-path-refuses`, measured); this is the
# attach's missing guard, and the arms below assert the OUTCOME (the content survives) rather than the
# pass's own claim, because a refusal that still moved the file is the same defect with a nicer line.
WO="$REAL/wo.git"; WR="$REAL/wrepo"; WS="$REAL/wseed"
git init -q --bare -b main "$WO" || exit 1
git init -q -b main "$WR" || exit 1
git -C "$WR" config user.email t@t; git -C "$WR" config user.name t
printf '.worktrees/\nsecret.txt\nlocal-only.env\n' >"$WR/.gitignore"
printf 'base\n' >"$WR/a.txt"
git -C "$WR" add . >/dev/null; git -C "$WR" commit -qm winit
git -C "$WR" remote add origin "$WO"; git -C "$WR" push -q origin main
git clone -q "$WO" "$WS"; git -C "$WS" config user.email t@t; git -C "$WS" config user.name t
printf 'w2\n' >"$WS/w2.txt"; git -C "$WS" add w2.txt; git -C "$WS" commit -qm w2
printf 'UPSTREAM-OWNED\n' >"$WS/secret.txt"; git -C "$WS" add -f secret.txt; git -C "$WS" commit -qm w3
git -C "$WS" push -q origin main
git -C "$WR" fetch -q origin
WC1="$(git -C "$WR" rev-parse HEAD)"
# The LOCAL base carries the commit that writes secret.txt; the hub is parked on the ORIGINAL commit, so
# the move is allowed by every existing gate while it writes that path.
git -C "$WR" reset -q --hard origin/main
git -C "$WR" checkout -q --detach "$WC1"
printf 'PRECIOUS-LOCAL-ONLY\n' >"$WR/secret.txt"
assert_eq "$(git -C "$WR" status --porcelain=v1 -uall)" "" "W0a the hub-local ignored file is INVISIBLE to git status (why no gate saw it)"
assert_eq "$(git -C "$WR" check-ignore secret.txt)" "secret.txt" "W0b …it is IGNORED, not merely untracked (checkout protects only the latter)"
assert_eq "$(git -C "$WR" rev-list --count refs/heads/main..HEAD)" "0" "W0c …and the attach's own predicate ALLOWS the move"
assert_eq "$(git -C "$WR" rev-list --count HEAD..origin/main)" "2" "W0d …which is 2 commits behind the upstream"

# The STANDALONE failsafe first: the outer file's plan gate must not be the only protection, because
# `attach.sh` is the file that runs at the point of mutation.
OUT="$(bash "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$WR" main 2>&1)"; RC=$?
assert_contains "$OUT" "IGNORES" "W1 the ATTACH refuses the collision in its own words (point-of-mutation failsafe)"
assert_eq "$RC" "1" "W2 …exit 1"
assert_eq "$(cat "$WR/secret.txt")" "PRECIOUS-LOCAL-ONLY" "W3 …and the hub-local content SURVIVES (git checkout alone overwrites it silently)"
assert_eq "$(git -C "$WR" branch --show-current)" "" "W4 …nothing was attached (still detached)"

OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$WR" 2>&1)"; RC=$?
assert_contains "$OUT" "why=ignored-collision" "W5 report mode REFUSES the shape apply refuses"
assert_not_contains "$OUT" "would-attach" "W6 …and never advertises would-attach for it"
assert_eq "$RC" "3" "W7 …exit 3 in report mode"

OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$WR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "why=ignored-collision" "W8 apply mode refuses the same way"
assert_eq "$RC" "3" "W9 …exit 3"
assert_eq "$(cat "$WR/secret.txt")" "PRECIOUS-LOCAL-ONLY" "W10 …and the hub-local content is INTACT (the defect: it was overwritten)"
assert_eq "$(git -C "$WR" rev-parse HEAD)" "$WC1" "W11 …the detached HEAD did not move"
assert_eq "$(git -C "$WO" for-each-ref refs/salvage --format='%(refname)' | wc -l | tr -d ' ')" "0" "W12 …and no salvage ref exists — which is WHY losing it was unrecoverable"

# ⛔ THE GUARD IS PATH-AWARE, NOT "refuse anything ignored". An ignored file the move does NOT write must
# not block the attach: a blanket refusal is a false block on every hub carrying a `.env` the upstream
# never touches (the shape `hub-worktree.test.sh` 8n already pins for the advance arm).
rm -f "$WR/secret.txt"
printf 'still-local\n' >"$WR/local-only.env"
assert_eq "$(git -C "$WR" check-ignore local-only.env)" "local-only.env" "W13 the control file is IGNORED too"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$WR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "converge=attached" "W14 an ignored file the move does NOT write still attaches"
assert_eq "$RC" "0" "W15 …exit 0"
assert_eq "$(cat "$WR/local-only.env")" "still-local" "W16 …and that file is untouched"

printf '\n── X. the ADVANCE arm collision is REFUSED IN REPORT MODE TOO ────────────\n'

# ⛔ THE SAME CLASS, ONE ARM OVER (review F1's ignored half). The advance's point-of-mutation guard is
# real, so apply refuses — but report mode answered `would-advance` rc 0 over the identical box, which is
# the false PASS the file's own header says this pass must never emit. The gate is ASKED, from the same
# shared predicate the attach uses, so the two cannot drift.
XR="$REAL/xrepo"
git clone -q "$WO" "$XR"; git -C "$XR" config user.email t@t; git -C "$XR" config user.name t
git -C "$XR" checkout -q main
git -C "$XR" reset -q --hard "$WC1"
# Move the branch forward WITHOUT moving the work tree's secret.txt aside: the hub-local ignored content
# is present and the advance writes it.
printf 'PRECIOUS-ADVANCE\n' >"$XR/secret.txt"
git -C "$XR" fetch -q origin
assert_eq "$(git -C "$XR" status --porcelain=v1 -uall)" "" "X0 the advance fixture is clean-but-ignored-content-bearing"
assert_eq "$(git -C "$XR" rev-list --count HEAD..origin/main)" "2" "X0b …and 2 behind the upstream"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$XR" 2>&1)"; RC=$?
assert_contains "$OUT" "why=ignored-collision" "X1 report mode refuses instead of advertising would-advance"
assert_not_contains "$OUT" "would-advance" "X2 …and never advertises the advance it cannot make"
assert_eq "$RC" "3" "X3 …exit 3"
assert_eq "$(cat "$XR/secret.txt")" "PRECIOUS-ADVANCE" "X4 …the ignored content survives the report run"

printf '\n── Y. the SHARED predicate directly, and its fail-closed arm ──────────────\n'

# ⛔ ONE PREDICATE, ASKED BY BOTH MOVES, so it is tested as a unit as well as through them. Y1-Y3 pin
# the three exit codes; Y4-Y11 pin the direction that matters most — an UNREADABLE predicate must never
# read as "clear", which is the whole reason the helper distinguishes 3 (collision) from 1 (indeterminate)
# instead of exiting 1 for both. Measured mutants: `*) : ;;` in the pass's ask loop reddens Y5-Y6; the
# same edit in the ATTACH's arm reddens Y8-Y11 (Y11 only because the fixture detaches at a commit the
# branch does NOT point at — with the detach point AT the tip, a completed attach leaves the same sha and
# Y11 could never fail; measured by two reviewers). (An earlier note named Y4 — wrong: Y4 calls the helper
# directly and cannot be reached by a mutant in any caller.)
YO="$REAL/yo.git"; YR="$REAL/yrepo"; YS="$REAL/yseed"
git init -q --bare -b main "$YO" || exit 1
git init -q -b main "$YR" || exit 1
git -C "$YR" config user.email t@t; git -C "$YR" config user.name t
printf '.worktrees/\nysecret.txt\n' >"$YR/.gitignore"; printf 'y\n' >"$YR/y.txt"
git -C "$YR" add . >/dev/null; git -C "$YR" commit -qm yinit
git -C "$YR" remote add origin "$YO"; git -C "$YR" push -q origin main
git clone -q "$YO" "$YS"; git -C "$YS" config user.email t@t; git -C "$YS" config user.name t
printf 'YSECRET-UPSTREAM\n' >"$YS/ysecret.txt"; git -C "$YS" add -f ysecret.txt; git -C "$YS" commit -qm y2
git -C "$YS" push -q origin main
git -C "$YR" fetch -q origin
git -C "$YR" branch --no-track -f ybase origin/main
git -C "$YR" checkout -q --detach origin/main~1
printf 'YSECRET-LOCAL\n' >"$YR/ysecret.txt"
OUT="$(bash "$SCRIPT_DIR/ignored-collision.sh" "$YR" refs/heads/ybase 2>&1)"; RC=$?
assert_eq "$RC" "3" "Y1 a collision is exit 3 (distinct from 'could not determine')"
assert_contains "$OUT" "ysecret.txt" "Y2 …and it NAMES the path that would be overwritten"
rm -f "$YR/ysecret.txt"
OUT="$(bash "$SCRIPT_DIR/ignored-collision.sh" "$YR" refs/heads/ybase 2>&1)"; RC=$?
assert_eq "$RC" "0" "Y3 no hub-local content at a written path is exit 0 (the question was answered)"
OUT="$(bash "$SCRIPT_DIR/ignored-collision.sh" "$YR" refs/heads/does-not-exist 2>&1)"; RC=$?
assert_eq "$RC" "1" "Y4 an unresolvable target is exit 1 — INDETERMINATE, not 'clear'"

# Y5-Y7: and the pass refuses on that indeterminate answer rather than assuming the move is safe. The
# paired copy is missing the helper (a partial deployment is the realistic shape).
YPART="$REAL/ypartial"; mkdir -p "$YPART"
cp "$PASS_SH" "$YPART/cell-checkout-converge.sh"
cp "$SCRIPT_DIR/cell-checkout-converge-attach.sh" "$YPART/cell-checkout-converge-attach.sh"
cp "$SCRIPT_DIR/hub-worktree.sh" "$YPART/hub-worktree.sh"
YREPO="$REAL/yfixture"
git init -q --bare -b main "$YREPO-o.git"
git init -q -b main "$YREPO"
git -C "$YREPO" config user.email t@t; git -C "$YREPO" config user.name t
printf '.worktrees/\n' >"$YREPO/.gitignore"; printf 'y\n' >"$YREPO/y.txt"
git -C "$YREPO" add . >/dev/null; git -C "$YREPO" commit -qm yi
git -C "$YREPO" remote add origin "$YREPO-o.git"; git -C "$YREPO" push -q origin main
YREPO_C="$REAL/yfixture-c"
git clone -q "$YREPO-o.git" "$YREPO_C"; git -C "$YREPO_C" config user.email t@t; git -C "$YREPO_C" config user.name t
printf 'y2\n' >"$YREPO_C/y2.txt"; git -C "$YREPO_C" add . >/dev/null; git -C "$YREPO_C" commit -qm yii
git -C "$YREPO_C" push -q origin main
git -C "$YREPO" fetch -q origin
YBEFORE="$(git -C "$YREPO" rev-parse HEAD)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$YPART/cell-checkout-converge.sh" --repo "$YREPO" 2>&1)"; RC=$?
assert_contains "$OUT" "why=ignored-collision-unreadable" "Y5 an UNREADABLE collision predicate REFUSES (never reads as clear)"
assert_eq "$RC" "3" "Y6 …exit 3"
assert_eq "$(git -C "$YREPO" rev-parse HEAD)" "$YBEFORE" "Y7 …and nothing moved"

# Y8-Y11: the ATTACH's own fail-closed arm. It is the last thing between "the helper could not answer"
# (rc 127 on a partial deployment) and a `git checkout` that overwrites an ignored path. Measured
# mutant: reverting the attach's `*)` arm to `: ;;` left the whole suite GREEN before this arm existed.
# The fixture must detach at a commit the BRANCH DOES NOT POINT AT, or "HEAD did not move" is true for
# a successful attach too and the assertion cannot fail (measured by two reviewers: a mutant that let the
# attach proceed left Y11 green when the detach point WAS the branch tip).
printf 'y3\n' >"$YREPO/y3.txt"; git -C "$YREPO" add . >/dev/null; git -C "$YREPO" commit -qm y3
git -C "$YREPO" checkout -q --detach main~1
YADETACHED="$(git -C "$YREPO" rev-parse HEAD)"
if [ "$(git -C "$YREPO" rev-parse refs/heads/main)" != "$(git -C "$YREPO" rev-parse HEAD)" ]; then
  ok "Y7b the detach point is NOT the branch tip (or Y11 could never fail)"
else
  bad "Y7b fixture is wrong: HEAD is AT the branch tip, so Y11 cannot discriminate"
fi
OUT="$(bash "$YPART/cell-checkout-converge-attach.sh" "$YREPO" main 2>&1)"; RC=$?
assert_contains "$OUT" "could not determine" "Y8 the ATTACH refuses when the predicate cannot answer"
assert_eq "$RC" "1" "Y9 …exit 1 (not 0)"
assert_eq "$(git -C "$YREPO" branch --show-current)" "" "Y10 …nothing was attached"
assert_eq "$(git -C "$YREPO" rev-parse HEAD)" "$YADETACHED" "Y11 …and HEAD did not move"
git -C "$YREPO" checkout -q main

# Y12-Y13: the scratch-space boundary. With no usable $TMPDIR the helper cannot build its candidate
# lists, and "could not build the list" must be INDETERMINATE (exit 1) — not "no collision" (exit 0),
# which is what a `mktemp` failure with an unchecked variable becomes. Mutant: the mktemp guard's
# `exit 1` reverted to `exit 0` reddens Y12.
OUT="$(TMPDIR="$REAL/does-not-exist-fx1" bash "$SCRIPT_DIR/ignored-collision.sh" "$WR" refs/heads/main 2>&1)"; RC=$?
assert_eq "$RC" "1" "Y12 no usable scratch space is exit 1 (never a silent 'clear')"
assert_contains "$OUT" "could not" "Y13 …and it says it could not"

# Y14-Y15: a sweep of the guard's OWN scratch files must not turn a real collision into a clean answer.
# ⛔ MEASURED FAIL-OPEN THIS PINS: an earlier cut re-opened the scratch files BY PATH per candidate and
# decided with `[ -s "$COLLIDE_FILE" ]`, so unlinking either one mid-run made a real collision read as
# `rc 0`. `$TMPDIR` on a cell is the durable root every lane shares, so a sweep is not hypothetical — and
# the window is the whole run — seconds, not milliseconds, on a stale hub's diff. The arm runs a private scratch dir (so it
# cannot disturb another run) with a big enough diff to give the sweeper a real chance; whichever side
# wins, the assertion is the same and is NOT flaky: a collision exists, so `0` is wrong.
YSCR="$REAL/yscratch"; mkdir -p "$YSCR"
YQO="$REAL/yq.git"; YQ="$REAL/yqrepo"
git init -q --bare -b main "$YQO" || exit 1
git init -q -b main "$YQ" || exit 1
git -C "$YQ" config user.email t@t; git -C "$YQ" config user.name t
printf '.worktrees/\nysecret.txt\n' >"$YQ/.gitignore"
i=1; while [ "$i" -le 300 ]; do printf 'f%s\n' "$i" >"$YQ/f$i.txt"; i=$((i + 1)); done
git -C "$YQ" add . >/dev/null; git -C "$YQ" commit -qm yq0
git -C "$YQ" remote add origin "$YQO"; git -C "$YQ" push -q origin main
YQC0="$(git -C "$YQ" rev-parse HEAD)"
git -C "$YQ" branch --no-track yqbase
git -C "$YQ" checkout -q yqbase
i=1; while [ "$i" -le 300 ]; do printf 'g%s\n' "$i" >"$YQ/f$i.txt"; i=$((i + 1)); done
printf 'UPSTREAM-OWNED\n' >"$YQ/ysecret.txt"; git -C "$YQ" add -f ysecret.txt
# ⛔ A COMMAND-NAMED CHANGED PATH, DELIBERATELY. When bash's own script-reader fd is clobbered it parses
# the rest of the "program" out of the DIFF'S PATH BYTES; a path named `true` makes that exit 0, while
# ordinary names make it `command not found` (127). With only ordinary names the arm's "never 0" holds
# even with the mechanism removed — measured by two reviewers, which is why this file is here.
printf 'x\n' >"$YQ/true"; git -C "$YQ" add true
git -C "$YQ" add . >/dev/null; git -C "$YQ" commit -qm yq1
git -C "$YQ" checkout -q --detach "$YQC0"
printf 'PRECIOUS-SWEEP\n' >"$YQ/ysecret.txt"
# ⛔ THE PRECONDITION IS ASSERTED FIRST. Without it a fixture that stops colliding still passes: the
# sweep alone makes the helper refuse, so the `*)` branch (which accepts any refusal wording) is green on
# a box with NOTHING to collide with — measured by review round 6, Reviewer A, and the arm was then
# reporting 189 passed over a fixture whose collision had been removed.
OUT="$(TMPDIR="$YSCR" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase 2>&1)"; RC=$?
assert_eq "$RC" "3" "Y14a the fixture really collides (an UNSWEPT run is exit 3)"
assert_contains "$OUT" "ysecret.txt" "Y14b …and the unswept run NAMES the path"
( i=0; while [ "$i" -lt 3000 ]; do
    for f in "$YSCR"/ignored-collision-*; do [ -e "$f" ] && rm -f "$f"; done
    i=$((i + 1))
  done ) &
YSWEEPER=$!
OUT="$(TMPDIR="$YSCR" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase 2>&1)"; RC=$?
wait "$YSWEEPER" 2>/dev/null || true
if [ "$RC" -ne 0 ]; then
  ok "Y14 a swept scratch file is NEVER a clean answer (rc=$RC)"
else
  bad "Y14 a swept scratch file read as 'no collision' (rc=0) — the fail-open is back"
fi
case "$RC" in
  3) assert_contains "$OUT" "ysecret.txt" "Y15 …and a collision that was seen is still NAMED";;
  # Which scratch file the sweep wins decides which read refuses ("could not …" for the changed-path or
  # candidate list, "no longer resolves" for the read-back), so both refusal wordings are accepted —
  # what is asserted is that the refusal is EXPLICIT (never a silent 1, and never a 0).
  *) case "$OUT" in
       *"could not"*|*"no longer resolves"*) ok "Y15 …or the vanished list is a REFUSAL in words";;
       *) bad "Y15 …rc=$RC with no refusal reason: [${OUT:-<empty>}]";;
     esac;;
esac
assert_eq "$(cat "$YQ/ysecret.txt")" "PRECIOUS-SWEEP" "Y15b …and the hub-local content is untouched"

# Y16: FD PRESSURE — the fixed-fd reservation must never be clobbered. Three distinct fail-opens lived
# here: at `ulimit -n 9` a failed `<&8` install returns status 1, which is also check-ignore's "no path is
# ignored"; at `ulimit -n 8` bash's OWN script-reader fd is 7, so `exec 7< "$DIFF_LIST"` replaced it and
# the rest of the "program" was parsed out of the DIFF'S PATH BYTES (a changed path named `true` exits 0);
# and — the reason a limit floor was the WRONG check — bash takes the HIGHEST FREE fd, so an inherited fd
# block lands that reader on a fixed fd at limits a floor calls safe. The helper now refuses below a small
# floor, refuses when the fd-table probe cannot see (`/dev/fd` unreadable), and refuses when any fixed fd
# is already in use. The sweep below is a SAMPLE of limits plus the inherited-block shapes; it asserts the
# property (never a silent "clear"), not every value in the range.
YSCR2="$REAL/yscratch2"; mkdir -p "$YSCR2"
Y16_BAD=""
for y16n in 6 7 8 9 10 12 16 20 40; do
  RC=0
  ( ulimit -n "$y16n" 2>/dev/null; TMPDIR="$YSCR2" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase >/dev/null 2>&1 ) || RC=$?
  [ "$RC" -eq 0 ] && Y16_BAD="$Y16_BAD limit$y16n"
done
# ⛔ AND THE SHAPE A LIMIT FLOOR CANNOT EXPRESS: bash takes the HIGHEST FREE fd for its script reader, so
# an inherited fd block lands that reader on a fixed fd (4-8) at limits the floor calls safe — measured
# rc 0 over a real collision, end-to-end through the attach (the ignored file was overwritten). This
# needs its OWN fixture: when the clobber happens bash parses the rest of the "program" out of the diff's
# path bytes, so only a diff whose single changed path IS a command name yields `0` — with a 300-path
# list the outcome is `command not found` (127), which the "never 0" assertion would pass over.
YC="$REAL/ycmdrepo"; YCO="$REAL/yc.git"
git init -q --bare -b main "$YCO" || exit 1
git init -q -b main "$YC" || exit 1
git -C "$YC" config user.email t@t; git -C "$YC" config user.name t
printf '.worktrees/\ntrue\n' >"$YC/.gitignore"; printf 'a\n' >"$YC/a.txt"
git -C "$YC" add . >/dev/null; git -C "$YC" commit -qm yc0
git -C "$YC" remote add origin "$YCO"; git -C "$YC" push -q origin main
YC0="$(git -C "$YC" rev-parse HEAD)"
git -C "$YC" branch --no-track ycbase; git -C "$YC" checkout -q ycbase
printf 'UPSTREAM\n' >"$YC/true"; git -C "$YC" add -f true; git -C "$YC" commit -qm yc1
git -C "$YC" checkout -q --detach "$YC0"
printf 'PRECIOUS-CMD\n' >"$YC/true"
assert_eq "$(git -C "$YC" diff --name-only HEAD refs/heads/ycbase | tr '\n' ' ')" "true " "Y16a the fixture's ONLY changed path is a command name (or the clobber cannot answer 0)"
for y16shape in "16 8 15" "16 9 15" "64 8 63"; do
  set -- $y16shape; y16lim="$1"; y16lo="$2"; y16hi="$3"
  RC=0
  ( ulimit -n "$y16lim" 2>/dev/null
    y16i="$y16lo"; while [ "$y16i" -le "$y16hi" ]; do eval "exec $y16i</dev/null"; y16i=$((y16i + 1)); done
    TMPDIR="$YSCR2" bash "$SCRIPT_DIR/ignored-collision.sh" "$YC" refs/heads/ycbase >/dev/null 2>&1 ) || RC=$?
  [ "$RC" -eq 0 ] && Y16_BAD="$Y16_BAD inherited${y16lo}-${y16hi}@limit${y16lim}"
done
assert_eq "$(cat "$YC/true")" "PRECIOUS-CMD" "Y16b …and the hub-local ignored content is untouched by every shape above"
if [ -z "$Y16_BAD" ]; then
  ok "Y16 under FD PRESSURE (limits 6-40, plus inherited-fd blocks) the guard never says 'clear'"
else
  bad "Y16 under FD PRESSURE a real collision read as 'no collision' at:$Y16_BAD"
fi

# Y20: THE SUBTREE SCAN, DIRECTLY. It is verdict-critical and it only fires in one shape: a TRACKED
# directory the target replaces with a NON-directory, whose ignored entries no changed path names. Nothing
# in this suite covered it (measured by review round 9, Reviewer B: disabling it left 200/0 green while a
# real collision flipped rc 3 -> 0; the hub suite pins it through the advance, this pins the predicate).
YSUBO="$REAL/ysub.git"; YSUB="$REAL/ysubrepo"
git init -q --bare -b main "$YSUBO" || exit 1
git init -q -b main "$YSUB" || exit 1
git -C "$YSUB" config user.email t@t; git -C "$YSUB" config user.name t
printf '.worktrees/\n*.bin\n' >"$YSUB/.gitignore"
mkdir -p "$YSUB/sub"; printf 'kept\n' >"$YSUB/sub/keep.txt"
git -C "$YSUB" add . >/dev/null; git -C "$YSUB" commit -qm ys0
git -C "$YSUB" remote add origin "$YSUBO"; git -C "$YSUB" push -q origin main
YS0="$(git -C "$YSUB" rev-parse HEAD)"
git -C "$YSUB" branch --no-track ysub
git -C "$YSUB" checkout -q ysub
git -C "$YSUB" rm -q -r sub; printf 'now a file\n' >"$YSUB/sub"
git -C "$YSUB" add -f sub; git -C "$YSUB" commit -qm ys1
git -C "$YSUB" checkout -q --detach "$YS0"
printf 'PRECIOUS-SUBTREE\n' >"$YSUB/sub/junk.bin"
assert_eq "$(git -C "$YSUB" check-ignore sub/junk.bin)" "sub/junk.bin" "Y20a the entry inside the replaced directory IS ignored"
YSCHANGED="$(git -C "$YSUB" diff --name-only HEAD refs/heads/ysub | tr '\n' ' ')"
assert_contains "$YSCHANGED" "sub " "Y20b the replaced directory IS in the diff"
case "$YSCHANGED" in
  *"junk.bin"*) bad "Y20b2 …but the ignored entry must NOT be named, or the subtree scan is not what fires";;
  *)            ok "Y20b2 …and no changed path NAMES the ignored entry inside it";;
esac
OUT="$(bash "$SCRIPT_DIR/ignored-collision.sh" "$YSUB" refs/heads/ysub 2>&1)"; RC=$?
assert_eq "$RC" "3" "Y20 the subtree scan finds an ignored entry inside a directory the move replaces"
assert_contains "$OUT" "sub/junk.bin" "Y20c …and names the entry, not just the directory"

# Y19: `ulimit -n` prints the WORD `unlimited` when RLIMIT_NOFILE is infinity — the MOST headroom there
# is, so treating it as "unreadable" refused every move on such a box forever (over-block, fail-closed).
# The value cannot be produced on this host (raising the hard limit is EPERM), so the branch is driven by
# a shell function that shadows the builtin — the honest form of "this input reaches the code".
YSHADOW="$REAL/yshadow"; mkdir -p "$YSHADOW"
cat >"$YSHADOW/ulimit.sh" <<'SHADOWEOF'
ulimit() { if [ "${1:-}" = "-n" ]; then echo unlimited; else builtin ulimit "$@"; fi; }
export -f ulimit
SHADOWEOF
RC=0
OUT="$( . "$YSHADOW/ulimit.sh"; TMPDIR="$YSCR2" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase 2>&1 )" || RC=$?
assert_eq "$RC" "3" "Y19 an 'unlimited' fd table is NOT read as unreadable (the collision is still reported)"
assert_contains "$OUT" "ysecret.txt" "Y19b …and the path is named"

# Y17: A BROKEN `tr`. Taking check-ignore's status through a pipeline (`git … | tr …`) makes a failing
# `tr` (status 1) indistinguishable from check-ignore's "no path is ignored", so a REAL collision read as
# clean (measured by review round 6, Reviewer B). The status is now the command's alone and the names
# conversion has its own `||` arm. ⛔ ASSERT THE REASON, NOT JUST "NON-ZERO": with the names arm deleted
# the run is still rc 3 with an EMPTY list, so a `!= 0` assertion would pass over the deleted guard
# (measured, and it is why this arm pins the code and the wording separately).
YFAKE="$REAL/yfaketr"; mkdir -p "$YFAKE"
printf '#!/usr/bin/env bash\nexit 1\n' >"$YFAKE/tr"; chmod +x "$YFAKE/tr"
OUT="$( ( PATH="$YFAKE:$PATH" TMPDIR="$YSCR2" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase ) 2>&1 )"; RC=$?
assert_eq "$RC" "1" "Y17 a failed names conversion REFUSES (never reports a collision with no paths)"
assert_contains "$OUT" "could not read the ignored-path names" "Y17b …naming what it could not read"

# Y18: A BROKEN FORMATTER (`sort`). A collision WAS found, so the verdict legitimately stays 3 — but a
# failing `sort` used to print the caller's "writes path(s) this hub IGNORES — refusing:" with NOTHING
# after the colon and no explanation (measured), i.e. the message lost the only remedy it carries. The
# verdict must stand and the loss must be SAID.
YFAKES="$REAL/yfakesort"; mkdir -p "$YFAKES"
printf '#!/usr/bin/env bash\nexit 1\n' >"$YFAKES/sort"; chmod +x "$YFAKES/sort"
OUT="$( ( PATH="$YFAKES:$PATH" TMPDIR="$YSCR2" bash "$SCRIPT_DIR/ignored-collision.sh" "$YQ" refs/heads/yqbase ) 2>&1 )"; RC=$?
assert_eq "$RC" "3" "Y18 a broken formatter still REFUSES (the collision is real; only the list is lost)"
assert_contains "$OUT" "could not be formatted" "Y18b …and it says so instead of ending in a bare colon"

printf '\n── ZB. the success line reads `ahead=` AFTER the attach, not before ──────\n'

# ⛔ A DETACHED hub standing AT the upstream tip whose LOCAL base carries an unpushed commit: behind=0, so
# no gate fires and the pass attaches — a real move. `ahead` was read against the detached HEAD, i.e. 0,
# and the success line then reported `ahead=0` about a base that is 1 ahead (measured by review round 5).
# One line mixing a pre-move reading with a post-move `head=` misdescribes the box — the same family as
# `head_before=` being rewritten, and the reason `ahead=` exists on this line at all.
ZBO="$REAL/zbo.git"; ZBR="$REAL/zbrepo"
git init -q --bare -b main "$ZBO" || exit 1
git init -q -b main "$ZBR" || exit 1
git -C "$ZBR" config user.email t@t; git -C "$ZBR" config user.name t
printf '.worktrees/\n' >"$ZBR/.gitignore"; printf 'zb\n' >"$ZBR/zb.txt"
git -C "$ZBR" add . >/dev/null; git -C "$ZBR" commit -qm zb0
git -C "$ZBR" remote add origin "$ZBO"; git -C "$ZBR" push -q origin main
printf 'zb1\n' >"$ZBR/zb1.txt"; git -C "$ZBR" add . >/dev/null; git -C "$ZBR" commit -qm zb1
git -C "$ZBR" checkout -q --detach origin/main
assert_eq "$(git -C "$ZBR" rev-list --count HEAD..origin/main)" "0" "ZB0a the hub is AT the upstream tip (nothing to advance)"
assert_eq "$(git -C "$ZBR" rev-list --count origin/main..refs/heads/main)" "1" "ZB0b …yet the LOCAL base carries an unpushed commit"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$ZBR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "converge=attached" "ZB1 the pass attaches (a real move, no advance to make)"
assert_eq "$RC" "0" "ZB2 …exit 0"
assert_contains "$OUT" "ahead=1" "ZB3 …and the line reports the POST-attach ahead=, not the pre-attach 0"
assert_eq "$(git -C "$ZBR" rev-list --count origin/main..HEAD)" "1" "ZB4 …which is TRUE of the tree, not just of the line"

printf '\n── Z. a DETACHED hub whose local base is diverged is refused in BOTH modes ────\n'

# ⛔ THE POST-ATTACH DIVERGENCE (review round 4, Reviewer B, measured). The pass attaches FIRST and advances
# SECOND, so the divergent relation is `origin/<base>..refs/heads/<base>` — INVISIBLE to a plan that reads
# `origin/<base>..HEAD` on a detached HEAD. Measured before the fix: report `converge=would-attach` rc 0,
# while `--apply` attached and then refused `why=diverged ahead=1 behind=1` rc 3 — the false PASS this pass
# exists to remove, plus a half-move (the hub was left standing on the base branch by a run that reports a
# refusal). Z0a/Z0b assert the shape FIRST so a fixture that stops reproducing it reddens the arm.
ZO="$REAL/zo.git"; ZR="$REAL/zrepo"; ZS="$REAL/zseed"
git init -q --bare -b main "$ZO" || exit 1
git init -q -b main "$ZR" || exit 1
git -C "$ZR" config user.email t@t; git -C "$ZR" config user.name t
printf '.worktrees/\n' >"$ZR/.gitignore"; printf 'z\n' >"$ZR/z.txt"
git -C "$ZR" add . >/dev/null; git -C "$ZR" commit -qm z0
git -C "$ZR" remote add origin "$ZO"; git -C "$ZR" push -q origin main
ZC0="$(git -C "$ZR" rev-parse HEAD)"
git clone -q "$ZO" "$ZS"; git -C "$ZS" config user.email t@t; git -C "$ZS" config user.name t
printf 'zu\n' >"$ZS/zu1.txt"; git -C "$ZS" add . >/dev/null; git -C "$ZS" commit -qm zu1
git -C "$ZS" push -q origin main
git -C "$ZR" fetch -q origin
printf 'zb\n' >"$ZR/zb1.txt"; git -C "$ZR" add . >/dev/null; git -C "$ZR" commit -qm zb1
git -C "$ZR" checkout -q --detach "$ZC0"
assert_eq "$(git -C "$ZR" rev-list --count refs/heads/main..HEAD)" "0" "Z0a the attach's own predicate ALLOWS the move"
assert_eq "$(git -C "$ZR" rev-list --count origin/main..HEAD)" "0" "Z0b …and the detached HEAD carries nothing the upstream lacks"
assert_eq "$(git -C "$ZR" rev-list --count HEAD..origin/main)" "1" "Z0c …yet the upstream has moved (behind=1)"
assert_eq "$(git -C "$ZR" rev-list --count origin/main..refs/heads/main)" "1" "Z0d …and the LOCAL base carries a commit the upstream lacks (the divergence)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$ZR" 2>&1)"; RC=$?
assert_contains "$OUT" "why=diverged" "Z1 report mode REFUSES the post-attach divergence"
assert_not_contains "$OUT" "would-attach" "Z2 …and never advertises an attach apply cannot complete"
assert_contains "$OUT" "local_base_ahead=1" "Z3 …naming the relation the post-attach advance measures"
assert_eq "$RC" "3" "Z4 …exit 3 in report mode"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$ZR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "why=diverged" "Z5 apply mode refuses the same way"
assert_eq "$RC" "3" "Z6 …exit 3"
assert_eq "$(git -C "$ZR" branch --show-current)" "" "Z7 …and it refuses BEFORE the move (no half-moved hub)"
assert_eq "$(git -C "$ZR" rev-parse HEAD)" "$ZC0" "Z8 …HEAD is still the detached commit"

printf '\n──────────────────────────────────────────────────────────────────────────\n'
printf 'cell-checkout-converge: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
