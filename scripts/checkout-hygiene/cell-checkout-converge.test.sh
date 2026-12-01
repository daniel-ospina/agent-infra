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
cat >"$STUB/hub-worktree.sh" <<'STUBEOF'
#!/usr/bin/env bash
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
cp "$SCRIPT_DIR/hub-worktree.sh" "$NOPF/hub-worktree.sh"
rm -rf "$STATE"
OUT="$(CELL_CONVERGE_PREFLIGHT_SH="$NOPF/absent.sh" CELL_CONVERGE_STATE_DIR="$STATE" bash "$NOPF/cell-checkout-converge.sh" --repo "$REPO" --apply --verify 2>&1)"; RC=$?
assert_eq "$RC" "1" "Q4 a missing verify instrument exits 1"
assert_contains "$OUT" "reason=preflight-absent" "Q5 …and names the absence rather than the box"


printf '\n── R. a LANDED capture is never reported as a declined one ────────────────\n'

# ⛔ THIS ARM PINS THE ARTIFACT-BASED CLASSIFICATION (round-1 fix #5), WHICH HAD NO ARM: reverting it to the
# exit-code test left the whole suite green. `hub-worktree.sh salvage` COMMITS AND PUSHES and then exits 1
# when the hub still holds residue it leaves for a human — so the exit code says "declined" about a run
# that captured everything. The residue here is a `.worktrees/` directory the fixture does NOT gitignore
# (salvage's own run creates one), which is exactly the measured trigger.
RDIR="$REAL/rfixture"
git init -q --bare -b main "$RDIR-o.git"
git init -q -b main "$RDIR"
git -C "$RDIR" config user.email t@t; git -C "$RDIR" config user.name t
printf 'r\n' >"$RDIR/r.txt"          # deliberately NO .gitignore for .worktrees/
git -C "$RDIR" add . >/dev/null; git -C "$RDIR" commit -qm i1
git -C "$RDIR" remote add origin "$RDIR-o.git"; git -C "$RDIR" push -q origin main
git clone -q "$RDIR-o.git" "$RDIR-c"
git -C "$RDIR-c" config user.email t@t; git -C "$RDIR-c" config user.name t
printf 'r2\n' >"$RDIR-c/r2.txt"; git -C "$RDIR-c" add . >/dev/null; git -C "$RDIR-c" commit -qm i2
git -C "$RDIR-c" push -q origin main
git -C "$RDIR" fetch -q origin
printf 'captured\n' >"$RDIR/wip-only-copy.txt"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$RDIR" --apply 2>&1)"; RC=$?
assert_not_contains "$OUT" "why=salvage-refused" "R1 a capture that LANDED is not reported as declined"
assert_contains "$OUT" "salvaged_ref=salvage/" "R2 …it names the ref that holds the work"
assert_contains "$OUT" "residue=yes" "R3 …and flags the residue that stopped the advance"
SREF2="$(printf '%s' "$OUT" | sed -n 's/.*salvaged_ref=\([^ ]*\).*/\1/p' | head -1)"
assert_contains "$(git -C "$RDIR" show "origin/$SREF2:wip-only-copy.txt" 2>/dev/null)" "captured" \
  "R4 …and the ref on the ORIGIN really carries the captured content"

printf '\n── S. an IGNORED-file collision is refused, not silently overwritten ─────\n'

# ⛔ THE P1 OF ROUND 2. `git status --porcelain` OMITS ignored files, so a detached tree can read CLEAN
# while holding the only copy of an ignored local file that the base branch TRACKS — and a plain branch
# switch overwrites it. Measured before the fix: `status --porcelain` empty, and the file's content was
# replaced by the branch's with every reading saying clean. The attach must carry it (a modified file is
# then visible to the capture) rather than destroy it.
IDIR="$REAL/ifixture"
git init -q --bare -b main "$IDIR-o.git"
git init -q -b main "$IDIR"
git -C "$IDIR" config user.email t@t; git -C "$IDIR" config user.name t
printf 'local.conf\n' >"$IDIR/.gitignore"; printf 'i\n' >"$IDIR/i.txt"
git -C "$IDIR" add . >/dev/null; git -C "$IDIR" commit -qm i1
git -C "$IDIR" remote add origin "$IDIR-o.git"; git -C "$IDIR" push -q origin main
git clone -q "$IDIR-o.git" "$IDIR-c"
git -C "$IDIR-c" config user.email t@t; git -C "$IDIR-c" config user.name t
printf 'local.conf\n' >"$IDIR-c/.gitignore"; printf 'PROJECT-DEFAULT\n' >"$IDIR-c/local.conf"
git -C "$IDIR-c" add -f local.conf .gitignore >/dev/null; git -C "$IDIR-c" commit -qm i2
git -C "$IDIR-c" push -q origin main
git -C "$IDIR" fetch -q origin
git -C "$IDIR" checkout -q --detach origin/main~1 2>/dev/null || git -C "$IDIR" checkout -q --detach HEAD
printf 'THE-ONLY-COPY\n' >"$IDIR/local.conf"
assert_eq "$(git -C "$IDIR" status --porcelain | wc -l | tr -d ' ')" "0" \
  "S1 the ignored file is INVISIBLE to the dirty read (this is why the guard cannot be a status test)"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$IDIR" --apply 2>&1)"
assert_eq "$(cat "$IDIR/local.conf")" "THE-ONLY-COPY" "S2 the only copy SURVIVED the attach"
assert_not_contains "$OUT" "converge=attached" \
  "S3 …and the pass does not claim a clean attach over it (the file now reads as modified)"


printf '\n── T. DETACHED **and** DIRTY converges (the intersection of the two shapes) ─\n'

# ⛔ THE OTHER P1 OF ROUND 2. The attach used to refuse a dirty tree and the capture cannot run on a
# detached HEAD, so the intersection — 2 of 4 cells were detached and 2 carried 76/493 dirty files —
# could NEVER be converged: every run reported `why=attach-failed` and an unattended caller retried a
# precondition that never changes. The attach now CARRIES the modifications and the capture runs on the
# attached branch, which is the only order that works: `hub-worktree.sh salvage` refuses a hub that is
# not on main/master, so capture-before-attach is not available on a detached tree.
TDIR="$REAL/tfixture"
git init -q --bare -b main "$TDIR-o.git"
git init -q -b main "$TDIR"
git -C "$TDIR" config user.email t@t; git -C "$TDIR" config user.name t
printf '.worktrees/\n' >"$TDIR/.gitignore"; printf 't\n' >"$TDIR/t.txt"
git -C "$TDIR" add . >/dev/null; git -C "$TDIR" commit -qm i1
git -C "$TDIR" remote add origin "$TDIR-o.git"; git -C "$TDIR" push -q origin main
git clone -q "$TDIR-o.git" "$TDIR-c"
git -C "$TDIR-c" config user.email t@t; git -C "$TDIR-c" config user.name t
printf 't2\n' >"$TDIR-c/t2.txt"; git -C "$TDIR-c" add . >/dev/null; git -C "$TDIR-c" commit -qm i2
git -C "$TDIR-c" push -q origin main
git -C "$TDIR" fetch -q origin
git -C "$TDIR" checkout -q --detach origin/main~1 2>/dev/null || git -C "$TDIR" checkout -q --detach HEAD
printf 'detached-wip\n' >"$TDIR/wip.txt"
OUT="$(CELL_CONVERGE_STATE_DIR="$STATE" bash "$PASS_SH" --repo "$TDIR" --apply 2>&1)"; RC=$?
assert_contains "$OUT" "converge=salvaged" "T1 a detached AND dirty base is SALVAGED, not wedged on attach-failed"
assert_contains "$OUT" "salvaged_ref=salvage/" "T2 …with the captured ref named"
assert_eq "$(git -C "$TDIR" branch --show-current)" "main" "T3 …and it is on the base branch afterwards"
assert_eq "$(git -C "$TDIR" rev-list --count HEAD..origin/main)" "0" "T4 …and current"
SREF3="$(printf '%s' "$OUT" | sed -n 's/.*salvaged_ref=\([^ ]*\).*/\1/p' | head -1)"
assert_contains "$(git -C "$TDIR" show "origin/$SREF3:wip.txt" 2>/dev/null)" "detached-wip" \
  "T5 …and the detached tree's WIP is on the origin, not discarded"

printf '\n──────────────────────────────────────────────────────────────────────────\n'
printf 'cell-checkout-converge: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
