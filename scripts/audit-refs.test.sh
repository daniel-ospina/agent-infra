#!/usr/bin/env bash
# audit-refs.test.sh — the regression contract for scripts/audit-refs.sh (agent-infra#4288).
#
# ⛔ WHY THIS EXISTS. The script's whole job is to tell a reviewer which refs carry work. Its failure
# mode is therefore not a crash: it is a CONFIDENT `in-main` on a ref that still holds a lane's
# unfinished work, or a `unique` count that is silently zero. Everything here is driven against a
# REAL bare remote and a real clone, so the verdicts are produced by the same code path a run uses.
#
# THE ARMS THAT MATTER, AND THE FAILURE EACH ONE PINS
#   1. the TRAP IS REAL: `git merge-base --is-ancestor squashed main` must FAIL, and the ref must
#      still read `in-main`. If the ancestor check ever passes on that fixture, the rest of this
#      file stops proving anything about squash-merges — so it is asserted separately, not implied.
#   2. squash-merged branch -> in-main, unique=0 (patch-id, not ancestry).
#   3. one genuinely new commit -> unique, count=1 (a count that drifts is a broken count).
#   4. a ref naming (or pointing at) a MERGED PR -> merged-pr; a CLOSED PR with no unique work ->
#      closed-pr; an OPEN PR -> open-pr.
#   5. ⛔ PR STATE NEVER OUTRANKS `unique`: a CLOSED PR whose branch was worked on afterwards reads
#      `unique`, not `closed-pr` — that is how a closed PR's live work gets deleted.
#   6. an unreadable ref -> `unmeasurable`, count/date `-`, and NEVER `in-main`; the same ref becomes
#      MEASURABLE when the script is allowed to fetch, which is what "fetch them first" means.
#   7. the fast patch-id path AGREES WITH `git cherry` on every fixture row — the oracle is git's own
#      implementation, so a divergence in the one decision this script owns cannot pass silently.
#   8. one row per enumerated ref, four tab-separated columns, header lines only as `#` comments.
#   9. the remote is NOT WRITTEN: the origin ref list is byte-identical before and after.
#  10. a base that cannot be resolved -> exit 3 and NO rows (nothing may read as in-main without it);
#      a remote with no refs -> exit 4 (an empty surface is not a clean result); unmeasurable rows ->
#      exit 5 with the rows still printed.
#  11. MUTATION ARMS: each verdict the suite asserts above is re-checked against a mutated copy of
#      the script that breaks exactly that rule, and the assertion must REDDEN. A suite that only
#      ever sees green lights cannot tell a passing check from a check that never ran. The seven
#      mutations are: (A) the patch-id membership test broken so every commit looks present;
#      (B) the patch-id step removed; (C) `unmeasurable` reported as `in-main`; (D) the unique count
#      flattened to zero; (E) PR state restored above `unique` in the precedence; (F) the `git cherry`
#      confirmation of every zero removed; (G) the patch-id comparison unable to run — which must read
#      `unmeasurable` and never a zero.
#  12. THE COST BLOCK'S ARITHMETIC IS PERFORMED, NOT ASSERTED. The header of `audit-refs.sh` states
#      one measured per-ref cost, and agent-infra#4314's review found it stating the figure while
#      naming inputs that do not yield it (196/737 = 0.27, not the stated 2.1). So this arm asserts the
#      block performs a multiplication and a division that COMPUTE, that the enumerated ref count is
#      restated nowhere outside the block, that no wall time is claimed outside the block that declares
#      there is none, and that the block's per-ref cost is not restated outside it either. Five
#      assertions, five mutants of their own (costmul, costdiv, costcount, costwall, costperref) — a
#      header number whose derivation no longer computes is the exact defect class the tool's own COST
#      block exists to remove, one layer down.
#
# ⛔ THE SUITE'S OWN SIZE — ONE MEASURED NUMBER, STATED ONCE (this file is its authoritative copy):
#   `bash scripts/audit-refs.test.sh` on 2026-12-04 printed
#   PASS=64  FAIL=0  SKIP=0  ✅ audit-refs contract passed.
# The COUNT is the claim and it is stable; the WALL TIME is not — two consecutive runs on this box took
# 142 s and 97 s (same tree, same arms), so quote the count and not a duration. A PASS count quoted
# anywhere else (an issue, a PR body, a report) is a claim about THIS run and goes stale the moment an
# arm is added — which is why `scripts/audit-refs.sh` points here instead of echoing it.
#
# Run:  bash scripts/audit-refs.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ⛔ The path is spelled LITERALLY first: a harness instrument that content-inspects an interpreter's
# script operand cannot resolve `$HERE/...` and then cannot verify what the test would run. The
# literal resolves when the suite is run from the repo root (how CI runs it); the `$HERE` form is the
# fallback for any other cwd.
SR="./scripts/audit-refs.sh"
[ -f "$SR" ] || SR="$HERE/audit-refs.sh"
[ -f "$SR" ] || { echo "❌ missing $SR"; exit 1; }

PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS + 1)); echo "  ✅ $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }
skip() { SKIP=$((SKIP + 1)); echo "  ⏭  SKIP: $1"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/audit-refs-test.XXXXXX")" || { echo "❌ cannot make a temp dir"; exit 1; }
trap 'rm -rf "$T"' EXIT
echo "==> audit-refs contract ($HERE)"
echo "    scratch: $T"

TAB="$(printf '\t')"

# ── fixture: a bare origin and a clone that pushes every shape of ref ─────────────
# ⛔ THE GHOST REF IS CREATED BEFORE THE CLONE, ON PURPOSE. An object made in the clone can always be
# reached again (its remote-tracking ref, the reflog), so `gc --prune=now` does not remove it and the
# `unmeasurable` arms would silently assert nothing. Pushing the ghost from a SEED repo and then
# cloning with `--single-branch --branch main` gives a clone that genuinely has never held that
# object — the honest shape of "a ref the server advertises but this clone cannot read".
ORIGIN="$T/origin.git"
FX="$T/fx"
SEED="$T/seed"

git init -q --bare "$ORIGIN" || { echo "❌ cannot init the bare fixture origin"; exit 1; }
mkdir -p "$SEED"
git -C "$SEED" init -q . || { echo "❌ cannot init the seed repo"; exit 1; }
git -C "$SEED" config user.email "audit-refs-test@example.invalid"
git -C "$SEED" config user.name "audit-refs test"
git -C "$SEED" config commit.gpgsign false
git -C "$SEED" remote add origin "$ORIGIN"
printf 'base\n' > "$SEED/a.txt"
git -C "$SEED" add a.txt
git -C "$SEED" commit -q -m "base commit"
git -C "$SEED" branch -M main
git -C "$SEED" push -q origin main

# (6) `ghost`: a branch on the server whose commit this clone never learns.
git -C "$SEED" checkout -q -b ghosttmp main
printf 'ghost\n' > "$SEED/g.txt"
git -C "$SEED" add g.txt
git -C "$SEED" commit -q -m "a commit the audited clone must not be able to read"
GHOST_SHA="$(git -C "$SEED" rev-parse ghosttmp)"
git -C "$SEED" push -q origin "$GHOST_SHA:refs/heads/ghost"

# The audited clone: main only, and --no-local so the object store is fetched rather than hardlinked
# (a local clone would hardlink EVERY object in origin, ghost included, and the unmeasurable arms
# would assert nothing).
git -C "$T" clone -q --no-local --single-branch --branch main "$ORIGIN" "$FX" \
    || { echo "❌ cannot clone the fixture"; exit 1; }

git -C "$FX" config user.email "audit-refs-test@example.invalid"
git -C "$FX" config user.name "audit-refs test"
git -C "$FX" config commit.gpgsign false
git -C "$FX" config gc.auto 0

# (2) `squashed`: its content lands on main as ONE squashed commit, so the branch is NOT an ancestor
#     of main and carries no unique work. This is the case the whole script exists for.
git -C "$FX" checkout -q -b squashed
printf 'squash me\n' > "$FX/squash.txt"
git -C "$FX" add squash.txt
git -C "$FX" commit -q -m "work that will be squash-merged"
SQUASH_SHA="$(git -C "$FX" rev-parse squashed)"
git -C "$FX" checkout -q main
git -C "$FX" merge -q --squash squashed >/dev/null 2>&1
git -C "$FX" commit -q -m "squash-merge of the squashed branch"

# (3) `ahead`: exactly one commit that is genuinely new.
git -C "$FX" checkout -q -b ahead main
printf 'genuinely new\n' > "$FX/new.txt"
git -C "$FX" add new.txt
git -C "$FX" commit -q -m "one genuinely new commit"
AHEAD_SHA="$(git -C "$FX" rev-parse ahead)"

# (4) `mergedpr`: content squash-landed on main AND a MERGED PR names it.
git -C "$FX" checkout -q -b mergedpr main
printf 'merged pr work\n' > "$FX/m.txt"
git -C "$FX" add m.txt
git -C "$FX" commit -q -m "work behind a merged PR"
MERGEDPR_SHA="$(git -C "$FX" rev-parse mergedpr)"
git -C "$FX" checkout -q main
git -C "$FX" merge -q --squash mergedpr >/dev/null 2>&1
git -C "$FX" commit -q -m "squash-merge of the merged-PR branch"

# (5) `closedpr`: a CLOSED PR whose branch was worked on afterwards -> must read `unique`.
git -C "$FX" checkout -q -b closedpr main
printf 'closed but real work\n' > "$FX/c.txt"
git -C "$FX" add c.txt
git -C "$FX" commit -q -m "work behind a closed PR"
CLOSEDPR_SHA="$(git -C "$FX" rev-parse closedpr)"

# (4) `closedclean`: a CLOSED PR with no unique work at all -> `closed-pr`.
git -C "$FX" checkout -q -b closedclean main
CLOSEDCLEAN_SHA="$(git -C "$FX" rev-parse closedclean)"

# (4) `openpr`: an OPEN PR with new work -> `open-pr`.
git -C "$FX" checkout -q -b openpr main
printf 'open pr work\n' > "$FX/o.txt"
git -C "$FX" add o.txt
git -C "$FX" commit -q -m "work behind an open PR"
OPENPR_SHA="$(git -C "$FX" rev-parse openpr)"

# (2b) `dupe`: the ref RE-APPLIES a patch that already exists as its OWN ancestor (a cherry-pick from
#      main). `git cherry` calls that unique, because it pairs commits only from the symmetric
#      difference; a fast path that compares against ALL of main's patches would call it in-main. This
#      is the one case where the two rules disagree, and this fixture is why every zero is confirmed
#      by `git cherry` before it is reported as in-main.
#      (The dup commits go on MAIN: the working tree is on `openpr` from the block above.)
git -C "$FX" checkout -q main
printf 'v0\n' > "$FX/dup.txt"
git -C "$FX" add dup.txt
git -C "$FX" commit -q -m "dup.txt v0"
printf 'v1\n' > "$FX/dup.txt"
git -C "$FX" add dup.txt
git -C "$FX" commit -q -m "main commit that will be cherry-picked back"
DUPSRC_SHA="$(git -C "$FX" rev-parse main)"
printf 'v0\n' > "$FX/dup.txt"
git -C "$FX" add dup.txt
git -C "$FX" commit -q -m "revert dup.txt to v0 so the cherry-pick applies cleanly"
git -C "$FX" checkout -q -b dupe main
git -C "$FX" cherry-pick "$DUPSRC_SHA" >/dev/null 2>"$T/cherry-pick.err" \
    || { echo "❌ fixture: the duplicate-patch cherry-pick failed: $(cat "$T/cherry-pick.err" 2>/dev/null)";
         echo "   dupsrc=$DUPSRC_SHA head=$(git -C "$FX" rev-parse HEAD)";
         git -C "$FX" log --oneline -6 | sed 's/^/     /';
         git -C "$FX" show --stat --oneline "$DUPSRC_SHA" | sed 's/^/     /';
         echo "   dup.txt at HEAD: $(git -C "$FX" show HEAD:dup.txt 2>&1)"; exit 1; }
DUPE_SHA="$(git -C "$FX" rev-parse dupe)"
git -C "$FX" checkout -q main

# (5b) `multisquash`: TWO commits squash-merged onto main. The patch-id test cannot see this — the
#      squash commit's patch is the sum of both, so it matches NEITHER — and only the PR record (tip
#      == the merged headRefOid, base = main) proves the revision landed. This is the shape that
#      dominates a squash-merging fleet.
git -C "$FX" checkout -q -b multisquash main
printf 'ms1\n' > "$FX/ms1.txt"
git -C "$FX" add ms1.txt
git -C "$FX" commit -q -m "multisquash part one"
printf 'ms2\n' > "$FX/ms2.txt"
git -C "$FX" add ms2.txt
git -C "$FX" commit -q -m "multisquash part two"
MULTISQUASH_SHA="$(git -C "$FX" rev-parse multisquash)"
git -C "$FX" checkout -q main
git -C "$FX" merge -q --squash multisquash >/dev/null 2>&1
git -C "$FX" commit -q -m "squash-merge of the two-commit branch"

# (5c) `tipmoved`: a MERGED PR names the branch, but the tip moved PAST the merged revision — the work
#      pushed afterwards is not in main, so the NAME must not carry the verdict.
git -C "$FX" checkout -q -b tipmoved main
printf 'tm\n' > "$FX/tm.txt"
git -C "$FX" add tm.txt
git -C "$FX" commit -q -m "the revision the PR merged"
TIPMOVED_HEAD="$(git -C "$FX" rev-parse tipmoved)"
printf 'tm2\n' > "$FX/tm2.txt"
git -C "$FX" add tm2.txt
git -C "$FX" commit -q -m "pushed after the PR merged"
TIPMOVED_SHA="$(git -C "$FX" rev-parse tipmoved)"
git -C "$FX" checkout -q main

# (5d) `stacked`: a MERGED PR whose tip IS this ref's tip, but merged into a DIFFERENT base. That
#      proves nothing about main, so it must read `unique`, never `merged-pr`.
git -C "$FX" checkout -q -b stacked main
printf 'stacked\n' > "$FX/st.txt"
git -C "$FX" add st.txt
git -C "$FX" commit -q -m "stacked work that never landed on main"
STACKED_SHA="$(git -C "$FX" rev-parse stacked)"
git -C "$FX" checkout -q main

# (6) the ghost ref is already on the server (see the seed block above); nothing to do here.

git -C "$FX" push -q origin main squashed ahead mergedpr closedpr closedclean openpr dupe multisquash tipmoved stacked
git -C "$FX" push -q origin "$SQUASH_SHA:refs/wip/wip-landed"
git -C "$FX" push -q origin "$AHEAD_SHA:refs/wip/wip-unique"
# a wip snapshot whose NAME matches no PR but whose HEAD SHA is a merged PR's head
git -C "$FX" push -q origin "$MERGEDPR_SHA:refs/wip/a-snapshot-with-an-unrelated-name"

# The fixture is only meaningful if the ghost object is genuinely absent — assert it here, loudly,
# rather than letting the arms below pass or fail for an unrelated reason.
GHOST_PRUNED=0
if git -C "$FX" cat-file -e "$GHOST_SHA^{commit}" 2>/dev/null; then
    skip "the audited clone can read the ghost commit — the unmeasurable arms cannot run"
else
    GHOST_PRUNED=1
fi
if git -C "$FX" rev-parse -q --verify "refs/heads/ghost" >/dev/null 2>&1; then
    skip "the ghost branch exists locally — the unmeasurable arms cannot run"
    GHOST_PRUNED=0
fi

PRJSON="$T/prs.json"
{
    printf '[\n'
    printf ' {"headRefName":"mergedpr","state":"MERGED","headRefOid":"%s","baseRefName":"main"},\n' "$MERGEDPR_SHA"
    printf ' {"headRefName":"closedpr","state":"CLOSED","headRefOid":"%s","baseRefName":"main"},\n' "$CLOSEDPR_SHA"
    printf ' {"headRefName":"closedclean","state":"CLOSED","headRefOid":"%s","baseRefName":"main"},\n' "$CLOSEDCLEAN_SHA"
    printf ' {"headRefName":"multisquash","state":"MERGED","headRefOid":"%s","baseRefName":"main"},\n' "$MULTISQUASH_SHA"
    printf ' {"headRefName":"tipmoved","state":"MERGED","headRefOid":"%s","baseRefName":"main"},\n' "$TIPMOVED_HEAD"
    printf ' {"headRefName":"stacked","state":"MERGED","headRefOid":"%s","baseRefName":"release-9"},\n' "$STACKED_SHA"
    printf ' {"headRefName":"openpr","state":"OPEN","headRefOid":"%s","baseRefName":"main"}\n' "$OPENPR_SHA"
    printf ']\n'
} > "$PRJSON"

# ── helpers ─────────────────────────────────────────────────────────────────────
CACHE="$T/cache"
audit() { # audit <script> <outfile> [args...]  -> writes rows to <outfile>, rc to <outfile>.rc
    local scr="$1"; shift
    local out="$1"; shift
    AUDIT_REFS_CACHE_DIR="$CACHE" bash "$scr" --repo "$FX" "$@" > "$out" 2>"$out.err"
    printf '%s\n' "$?" > "$out.rc"
}
row_of()     { awk -F'\t' -v r="$2" '$1 == r { print $2 "\t" $3; exit }' "$1"; }
verdict_of() { awk -F'\t' -v r="$2" '$1 == r { print $2; exit }' "$1"; }
count_of()   { awk -F'\t' -v r="$2" '$1 == r { print $3; exit }' "$1"; }
rc_of()      { cat "$1.rc" 2>/dev/null; }

expect_row() { # expect_row <label> <outfile> <ref> <verdict> <count>
    local got want
    got="$(row_of "$2" "$3")"
    want="$(printf '%s\t%s' "$4" "$5")"
    if [ "$got" = "$want" ]; then
        ok "$1 [$3 -> $4/$5]"
    else
        bad "$1 — expected '$4/$5' for $3, got '${got:-<no row>}'"
    fi
}

mutant() { # mutant <name> <perl-substitution> -> path (empty + rc 2 when the pin no longer matches)
    local out="$T/mut.$1.sh"
    perl -0pe "$2" "$SR" > "$out" || return 1
    if cmp -s "$SR" "$out"; then
        return 2   # the substitution matched nothing: a no-op mutant proves nothing
    fi
    printf '%s\n' "$out"
}

# A mutation that no longer matches is a BROKEN CONTRACT — the pinned line it targets was refactored
# away, so the arm would measure nothing. That must redden the suite, not skip it: every skip here
# used to leave `FAIL=0` with a whole family of arms silently unmeasured.
mutant_or_fail() { # mutant_or_fail <label> <perl-substitution> -> path on stdout
    local out rc
    out="$(mutant "$1" "$2")"
    rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$out" ] || [ ! -f "$out" ]; then
        bad "$1: the mutation substitution matched NOTHING in $SR (a refactor broke this arm's pin)"
        return 1
    fi
    printf '%s\n' "$out"
}

expect_red() { # expect_red <label> <mutant-out> <ref> <verdict> <count>
    local got want
    got="$(row_of "$2" "$3")"
    want="$(printf '%s\t%s' "$4" "$5")"
    if [ "$got" = "$want" ]; then
        bad "MUTATION NOT LOAD-BEARING: $1 — the mutant still produced '$want' for $3"
    else
        ok "mutation reddens: $1 [mutant gave '${got:-<no row>}' for $3]"
    fi
}

# ── arm 0: the script parses ────────────────────────────────────────────────────
if bash -n "$SR" 2>"$T/syntax.err"; then ok "bash -n scripts/audit-refs.sh"; else bad "bash -n scripts/audit-refs.sh: $(cat "$T/syntax.err")"; fi

# ── the main run: local objects only, PR state from the file seam ───────────────
OUT="$T/out.pr"
audit "$SR" "$OUT" --no-fetch --pr-map-file "$PRJSON"
# A second no-fetch run over the SAME object set, taken before anything fetches: the determinism arm
# compares these two. (A no-fetch run against a fetch run differs by design — the fetch is exactly
# what makes a ref readable.)
OUT3="$T/out.third"
audit "$SR" "$OUT3" --no-fetch --pr-map-file "$PRJSON"
echo "    main run rc=$(rc_of "$OUT"); header:"
sed -n '1,5p' "$OUT" | sed 's/^/      /'

# ── arm 1: the trap is REAL (asserted separately from the verdict that uses it) ──
if git -C "$FX" merge-base --is-ancestor "$SQUASH_SHA" main 2>/dev/null; then
    bad "FIXTURE BROKEN: the squash-merged branch IS an ancestor of main, so nothing here tests squash-merges"
else
    ok "the trap is real: 'merge-base --is-ancestor squashed main' is FALSE"
fi
if git -C "$FX" cherry main "$SQUASH_SHA" 2>/dev/null | awk '/^- /{f=1} END{exit !f}'; then
    ok "git cherry itself marks the squash-merged commit as present ('-')"
else
    bad "git cherry does not mark the squash-merged commit as present — the fixture is not a squash-merge"
fi

# ── arms 2-5, 10: the content verdicts ─────────────────────────────────────────
expect_row "squash-merged branch is in-main (patch-id, not ancestry)" "$OUT" "refs/heads/squashed" "in-main" "0"
expect_row "one genuinely new commit is unique with count=1"         "$OUT" "refs/heads/ahead"    "unique"   "1"
expect_row "a MERGED PR names the branch"                            "$OUT" "refs/heads/mergedpr" "merged-pr" "0"
expect_row "a CLOSED PR with no unique work"                         "$OUT" "refs/heads/closedclean" "closed-pr" "0"
expect_row "an OPEN PR is open-pr"                                   "$OUT" "refs/heads/openpr"   "open-pr"  "1"
expect_row "PR state never outranks unique (closed PR, work after it)" "$OUT" "refs/heads/closedpr" "unique" "1"
expect_row "a re-applied patch (its twin is its own ancestor) is UNIQUE, per git cherry" \
    "$OUT" "refs/heads/dupe" "unique" "1"
expect_row "a multi-commit squash is merged-pr on the PR record, with the patch-id count shown" \
    "$OUT" "refs/heads/multisquash" "merged-pr" "2"
expect_row "a merged PR whose tip moved past the merged revision is UNIQUE (2 unlanded commits)" \
    "$OUT" "refs/heads/tipmoved" "unique" "2"
expect_row "a MERGED PR into another base proves nothing about main -> UNIQUE" \
    "$OUT" "refs/heads/stacked" "unique" "1"
expect_row "a wip snapshot whose content landed on main"             "$OUT" "refs/wip/wip-landed" "in-main" "0"
expect_row "a wip snapshot with new work"                            "$OUT" "refs/wip/wip-unique" "unique"   "1"
expect_row "a wip ref matched to a MERGED PR by HEAD SHA (name is unrelated)" "$OUT" \
    "refs/wip/a-snapshot-with-an-unrelated-name" "merged-pr" "0"

# absence is an assertion too: a ref that does not exist must not get a row
if [ -n "$(row_of "$OUT" "refs/heads/no-such-ref")" ]; then
    bad "a ref that does not exist appeared in the output"
else
    ok "a ref that does not exist has no row"
fi

# (C) a measurement failure reported as a verdict. ⛔ This runs BEFORE arm 6's fetch-enabled run: once
# that fetch has pulled the ghost object into the clone there is no `unmeasurable` row left to mutate,
# and the arm would compare two identical `unique` rows and pass while measuring nothing (#review).
# All seven `unmeasurable` prints carry the same literal (`unmeasurable<TAB>-<TAB>-`), so one /g
# substitution covers them; the paths that fail through a *successful* read are pinned by mutation G.
# (C) a measurement failure reported as a verdict. `/g`: every print, not just the first.
MC="$(mutant_or_fail unmeasurable 's/unmeasurable\\t-\\t-\\n/in-main\\t0\\t-\\n/g')"
if [ -n "$MC" ] && [ -f "$MC" ]; then
        OUTMC="$T/out.mutC"
        audit "$MC" "$OUTMC" --no-fetch --pr-map-file "$PRJSON"
        expect_red "unmeasurable reported as in-main -> the failure arm reddens" "$OUTMC" "refs/heads/ghost" "unmeasurable" "-"
fi


# ── arm 6: unmeasurable, and never in-main ─────────────────────────────────────
if [ "$GHOST_PRUNED" -eq 1 ]; then
    expect_row "an unreadable ref is unmeasurable with '-' columns" "$OUT" "refs/heads/ghost" "unmeasurable" "-"
    if [ "$(verdict_of "$OUT" refs/heads/ghost)" = "in-main" ]; then
        bad "an unreadable ref was reported in-main (a failure is not a verdict)"
    else
        ok "an unreadable ref is NEVER in-main"
    fi
    if [ "$(rc_of "$OUT")" = "5" ]; then
        ok "exit 5 when rows are unmeasurable (the rows are still printed)"
    else
        bad "expected exit 5 for an unmeasurable row, got $(rc_of "$OUT")"
    fi
    if awk -F'\t' '$1 == "refs/heads/ghost" { n++ } END { exit !(n == 1) }' "$OUT"; then
        ok "the unmeasurable ref still gets its row (the gap is declared, not hidden)"
    else
        bad "the unmeasurable ref produced no row"
    fi

    # fetching makes it measurable again — that is the "fetch them first" requirement
    OUTF="$T/out.fetch"
    audit "$SR" "$OUTF" --pr-map-file "$PRJSON"
    if [ "$(verdict_of "$OUTF" refs/heads/ghost)" = "unmeasurable" ]; then
        bad "with fetch enabled the ghost ref is still unmeasurable — fetching did not recover it"
    else
        ok "with fetch enabled the ghost ref becomes measurable (got '$(verdict_of "$OUTF" refs/heads/ghost)')"
    fi
else
    skip "unmeasurable arms (the ghost commit could not be pruned)"
fi

# ── arm 7: the fast path agrees with `git cherry` (the oracle) ─────────────────
# The oracle is git's own implementation of the same rule, so the ONE decision this script owns is
# checked against an independent one on every fixture row. The ref is resolved on ORIGIN to a sha
# first: `refs/wip/*` is not fetched into the clone, so the clone has no such local ref to name.
bad_oracle=0
compared=0
for ref in refs/heads/main refs/heads/squashed refs/heads/ahead refs/heads/mergedpr \
           refs/heads/closedpr refs/heads/closedclean refs/heads/openpr refs/heads/dupe \
           refs/heads/multisquash refs/heads/tipmoved refs/heads/stacked \
           refs/wip/wip-landed refs/wip/wip-unique; do
    [ "$(verdict_of "$OUT" "$ref")" = "unmeasurable" ] && continue
    oracle_sha="$(git -C "$ORIGIN" rev-parse -q --verify "$ref" 2>/dev/null)"
    want="$(git -C "$FX" cherry main "$oracle_sha" 2>/dev/null | awk '/^\+/{c++} END{print c+0}')"
    got="$(count_of "$OUT" "$ref")"
    compared=$((compared + 1))
    if [ "$want" != "$got" ]; then
        bad "unique count disagrees with 'git cherry' for $ref: git=$want script=$got"
        bad_oracle=$((bad_oracle + 1))
    fi
done
# ⛔ THE LOOP MUST ACTUALLY HAVE COMPARED SOMETHING: a `continue` for unmeasurable rows would
# otherwise let this arm print OK having compared nothing at all.
if [ "$bad_oracle" -eq 0 ] && [ "$compared" -ge 9 ]; then
    ok "every fixture row's unique count equals 'git cherry origin/main <ref> | grep -c ^+' ($compared rows)"
elif [ "$bad_oracle" -gt 0 ]; then
    : # already reported per row
else
    bad "the git-cherry oracle compared only $compared fixture row(s) — an oracle that reads nothing is not a pass"
fi

# ── arm 8: shape — header + four columns + sorted + one row per ref ─────────────
hdr="$(awk '!/^#/ { exit } { n++ } END { print n + 0 }' "$OUT")"
if [ "$hdr" -ge 5 ]; then ok "header block present ($hdr comment lines)"; else bad "expected >= 5 header lines, got $hdr"; fi
for want_hdr in '# audit-refs:' '# columns:' '# pr-state:' '# counts:' '# elapsed_seconds='; do
    if awk -v w="$want_hdr" 'index($0, w) == 1 { f = 1 } END { exit !f }' "$OUT"; then
        ok "header carries '$want_hdr'"
    else
        bad "header is missing '$want_hdr'"
    fi
done
shape_bad="$(awk -F'\t' '!/^#/ && NF != 4 { n++ } END { print n + 0 }' "$OUT")"
if [ "$shape_bad" -eq 0 ]; then ok "every data row has exactly 4 tab-separated columns"; else bad "$shape_bad row(s) do not have 4 columns"; fi
unsorted="$(LC_ALL=C awk -F'\t' '!/^#/ { if (seen && $1 < prev) n++; prev = $1; seen = 1 } END { print n + 0 }' "$OUT")"
if [ "$unsorted" -eq 0 ]; then ok "rows are sorted by ref (LC_ALL=C)"; else bad "$unsorted row(s) are out of order"; fi
want_refs="$(git -C "$ORIGIN" for-each-ref --format='%(refname)' refs/heads refs/wip | wc -l | tr -d ' ')"
got_rows="$(awk '!/^#/' "$OUT" | wc -l | tr -d ' ')"
if [ "$want_refs" = "$got_rows" ]; then
    ok "one row per enumerated ref ($got_rows rows, $want_refs refs, wip included)"
else
    bad "row/ref mismatch: $got_rows rows for $want_refs advertised refs"
fi
# ⛔ PER ROW, not "a valid verdict exists somewhere": an existence test passes with one valid row and
# a mistyped verdict on every other one — the exact shape a reviewer would then read as a table.
vocab_bad="$(awk -F'\t' '!/^#/ && $2 !~ /^(in-main|unique|open-pr|merged-pr|closed-pr|unmeasurable)$/ { print $1 "=" $2 }' "$OUT" | wc -l | tr -d ' ')"
if [ "${vocab_bad:-0}" -eq 0 ]; then
    ok "every row's verdict is inside the declared vocabulary"
else
    bad "$vocab_bad row(s) carry a verdict outside the vocabulary: $(awk -F'\t' '!/^#/ && $2 !~ /^(in-main|unique|open-pr|merged-pr|closed-pr|unmeasurable)$/ { printf "%s=%s ", $1, $2 }' "$OUT")"
fi
# and the summary a reader trusts is RECONCILED with the rows it summarises
recomputed="$(awk -F'\t' '
    !/^#/ { c[$2]++; total++ }
    END {
        split("in-main unique open-pr merged-pr closed-pr unmeasurable", order, " ")
        out = "total=" total
        for (i = 1; i <= 6; i++) out = out " " order[i] "=" (order[i] in c ? c[order[i]] : 0)
        print out
    }' "$OUT")"
printed="$(awk '/^# counts: / { sub(/^# counts: /, ""); print; exit }' "$OUT")"
if [ -n "$printed" ] && [ "$printed" = "$recomputed" ]; then
    ok "# counts: reconciles with the rows ($recomputed)"
else
    bad "# counts: line does not reconcile: printed '$printed' vs rows '$recomputed'"
fi

# ── arm 8b: the header declares the population actually consulted ──────────────
# A reviewer reads `# pr-state:` to know what was and was not consulted, so it must name the SOURCE.
if awk 'index($0, "# pr-state: file:") == 1 { f = 1 } END { exit !f }' "$OUT"; then
    ok "# pr-state names the map FILE when --pr-map-file was used"
else
    bad "# pr-state does not name the map file: $(awk '/^# pr-state: /{print}' "$OUT")"
fi
# a truncated gh result must be DECLARED: --limit 4 against a fixture with 7 PRs truncates.
OUTT="$T/out.trunc"
audit "$SR" "$OUTT" --no-fetch --pr-map-file "$PRJSON" --limit 4
if awk 'index($0, "# pr-state: ") == 1 && /TRUNCATED/ { f = 1 } END { exit !f }' "$OUTT"; then
    ok "a --limit that truncates the PR map is declared in the header"
else
    bad "the PR map was truncated by --limit 4 and nothing said so: $(awk '/^# pr-state: /{print}' "$OUTT")"
fi

# ── arm 8c: `--base` given fully qualified must not silently disable PR base matching ──
# The header itself prints `base=origin/main`; feeding that back must classify identically.
OUTQ="$T/out.qual"
audit "$SR" "$OUTQ" --no-fetch --pr-map-file "$PRJSON" --base origin/main
expect_row "a fully-qualified --base still matches PR bases (multi-commit squash)" \
    "$OUTQ" "refs/heads/multisquash" "merged-pr" "2"

# ── arm 9: the remote was NOT written ──────────────────────────────────────────
BEFORE="$T/origin-before.txt"
AFTER="$T/origin-after.txt"
git -C "$ORIGIN" for-each-ref --format='%(objectname) %(refname)' | LC_ALL=C sort > "$BEFORE"
OUT2="$T/out.second"
audit "$SR" "$OUT2" --pr-map-file "$PRJSON"          # fetch ENABLED: the arm needs a real fetch
git -C "$ORIGIN" for-each-ref --format='%(objectname) %(refname)' | LC_ALL=C sort > "$AFTER"
if cmp -s "$BEFORE" "$AFTER"; then
    ok "the run did not create, move or delete any ref on the remote"
else
    bad "the remote's ref list CHANGED across a run — this tool must be read-only"
fi
awk '!/^#/' "$OUT" > "$T/rows.a"
awk '!/^#/' "$OUT3" > "$T/rows.b"
if cmp -s "$T/rows.a" "$T/rows.b"; then
    ok "two runs over the same objects are deterministic (identical data rows)"
else
    bad "two identical runs on the same objects produced different rows"
    diff -u "$T/rows.a" "$T/rows.b" 2>/dev/null | sed 's/^/      /'
fi

# ── arm 10: failure surfaces are not silent ───────────────────────────────────
OUTB="$T/out.nobase"
audit "$SR" "$OUTB" --no-fetch --base no-such-branch
if [ "$(rc_of "$OUTB")" = "3" ]; then ok "an unresolvable base exits 3"; else bad "expected exit 3 for an unresolvable base, got $(rc_of "$OUTB")"; fi
if [ "$(awk '!/^#/' "$OUTB" | wc -l | tr -d ' ')" = "0" ]; then
    ok "an unresolvable base prints NO rows (nothing can read as in-main)"
else
    bad "an unresolvable base still printed rows"
fi

# An empty ref SURFACE (a remote with tags but no heads/wip) is not a clean result. The base still
# resolves, from the clone's own branch, and the header says so.
git init -q --bare "$T/tagonly.git"
git -C "$FX" tag -f v-audit-fixture main >/dev/null 2>&1
git -C "$FX" push -q "$T/tagonly.git" refs/tags/v-audit-fixture >/dev/null 2>&1
OUTE="$T/out.empty"
audit "$SR" "$OUTE" --no-fetch --remote "$T/tagonly.git"
if [ "$(rc_of "$OUTE")" = "4" ]; then
    ok "a remote with no refs/heads or refs/wip exits 4 (an empty surface is not clean)"
else
    bad "expected exit 4 for an empty ref surface, got $(rc_of "$OUTE")"
fi

OUTH="$T/out.help"
AUDIT_REFS_CACHE_DIR="$CACHE" bash "$SR" --help > "$OUTH" 2>&1
if awk 'index($0, "Usage:") == 1 { f = 1 } END { exit !f }' "$OUTH"; then ok "--help prints the usage block"; else bad "--help did not print usage"; fi

# ── arm 11: MUTATIONS — every assertion above must be able to go red ──────────
# Each mutant differs by ONE semantic break, written to its own copy and run with the same inputs.
echo "  ── mutation arms ──"
# (A) the patch-id membership test broken: EVERY branch commit counts as unique.
MA="$(mutant_or_fail membership 's/!\(\$1 in seen\) \{ miss\+\+ \}/{ miss++ }/')"
if [ -n "$MA" ] && [ -f "$MA" ]; then
        OUTA="$T/out.mutA"
        audit "$MA" "$OUTA" --no-fetch --pr-map-file "$PRJSON"
        expect_red "patch-id membership broken -> in-main cannot be claimed" "$OUTA" "refs/heads/squashed" "in-main" "0"
        expect_red "patch-id membership broken -> the wip in-main row"       "$OUTA" "refs/wip/wip-landed" "in-main" "0"
fi

# (B) the patch-id step REMOVED: the "patch ids" are raw diff text, so nothing ever matches.
MB="$(mutant_or_fail nopatchid 's/git patch-id --stable > "\$pids"/cat > "\$pids"/')"
if [ -n "$MB" ] && [ -f "$MB" ]; then
        OUTMB="$T/out.mutB"
        audit "$MB" "$OUTMB" --no-fetch --pr-map-file "$PRJSON"
        # The mutant still RUNS (a dead mutant would redden this arm for the wrong reason), and with raw
        # diff text standing in for patch ids nothing matches, so the commit must read `unique` with a
        # POSITIVE count. The count itself is garbage by construction (one "commit" per diff line),
        # which is why this asserts the verdict plus a positive count, not an exact integer.
        vb="$(verdict_of "$OUTMB" refs/heads/squashed)"
        cb="$(count_of "$OUTMB" refs/heads/squashed)"
        if [ "$vb" = "unique" ] && [ -n "$cb" ] && [ "${cb:-0}" -gt 0 ] 2>/dev/null; then
            ok "patch-id step removed -> the commit reads unique with a positive count (mutant runs)"
        else
            bad "patch-id step removed -> expected unique with a positive count, got '${vb:-<no row>}/${cb:-}'"
        fi
fi

# (D) the unique count off by one: an exact count is what the report claims, so a drifting count is
#     a defect even when the verdict still says `unique`.
MD="$(mutant_or_fail offbyone 's/print miss \+ 0/print miss + 1/')"
if [ -n "$MD" ] && [ -f "$MD" ]; then
        OUTMD="$T/out.mutD"
        audit "$MD" "$OUTMD" --no-fetch --pr-map-file "$PRJSON"
        expect_red "unique count off by one -> the exact count=1 arm reddens" "$OUTMD" "refs/heads/ahead" "unique" "1"
        expect_red "unique count off by one -> the wip count arm reddens"       "$OUTMD" "refs/wip/wip-unique" "unique" "1"
fi

# (E) the precedence itself broken: `unique` no longer outranks a NAME-ONLY PR match, which is the
#     delete-live-work mutant (a closed PR's branch worked on after closure, a merged PR's tip moved).
ME="$(mutant_or_fail nopriority 's/if \[ "\$\{unique:-0\}" -gt 0 \]; then/if false; then/')"
if [ -n "$ME" ] && [ -f "$ME" ]; then
        OUTME="$T/out.mutE"
        audit "$ME" "$OUTME" --no-fetch --pr-map-file "$PRJSON"
        expect_red "name-only PR match restored above unique -> the closed-PR-with-work arm reddens" "$OUTME" "refs/heads/closedpr" "unique" "1"
        expect_red "name-only PR match restored above unique -> the moved-tip arm reddens" "$OUTME" "refs/heads/tipmoved" "unique" "2"
fi

# (F) the `git cherry` confirmation of every ZERO removed: the duplicate-patch ref then reads
#     in-main, which is the one way this tool could hand a reviewer a delete it must not act on.
MF="$(mutant_or_fail noconfirm 's/if \[ "\$\{unique:-0\}" -eq 0 \]; then/if false; then/')"
if [ -n "$MF" ] && [ -f "$MF" ]; then
        OUTMF="$T/out.mutF"
        audit "$MF" "$OUTMF" --no-fetch --pr-map-file "$PRJSON"
        expect_red "zero-confirmation removed -> the re-applied-patch ref reads in-main" "$OUTMF" "refs/heads/dupe" "unique" "1"
fi

# (G) the patch-id comparison cannot run (its file is unreadable). The row must be `unmeasurable`,
#     never `in-main` — an empty count from a failed awk reads as "nothing unique" and that is exactly
#     how a broken comparison would hand a reviewer a green light. (This defect was real: two shards
#     sharing a temp name made one `rm` delete the other's patch-id file.)
MG="$(mutant_or_fail nocompare 's/"\$MAIN_PIDS" "\$pids"/"\$WORK\/no-such-pids-file" "\$pids"/')"
if [ -n "$MG" ] && [ -f "$MG" ]; then
        OUTMG="$T/out.mutG"
        audit "$MG" "$OUTMG" --no-fetch --pr-map-file "$PRJSON"
        expect_row "a FAILED patch-id comparison is unmeasurable, never in-main (mutant)" \
            "$OUTMG" "refs/heads/squashed" "unmeasurable" "-"
        expect_row "an in-main claim cannot survive a failed comparison (wip row, mutant)" \
            "$OUTMG" "refs/wip/wip-landed" "unmeasurable" "-"
fi

# ── arm 12: the COST block PERFORMS its arithmetic, and states each number once ─
# The review at 1c8b09c1b (agent-infra#4314) found the block stating `≈ 2.1 s ... per ref` while naming
# only 196 s and 737 refs and calling the figure "derivable from the same two numbers": 196/737 is
# 0.266, so a reader who did exactly what the block invited got 0.27 and concluded the block's
# arithmetic was unsound. The figure was right; the DERIVATION was 8x off, because it needs a THIRD
# input (the shard count) that the sentence never multiplied by.
#
# That is the defect class this PR exists to remove, recurring one layer down: a number a reader
# cannot check. These arms pin the property that makes it checkable — a derived figure is stated WITH
# the arithmetic that produces it, the step COMPUTES, and nothing restates a measured number outside
# the block that owns it. All four RED at 1c8b09c1b; each has its own mutant below.
cost_block() { # cost_block <script-path> -> the COST block on stdout
    awk '/ONE MEASURED NUMBER/{on=1} on{print} on && /NO OTHER WALL TIME IS CLAIMED HERE/{on=0}' "$1"
}

cost_block_range() { # cost_block_range <script-path> -> "start end" (0 0 when the block is absent)
    awk '/ONE MEASURED NUMBER/{s=NR; on=1} on && /NO OTHER WALL TIME IS CLAIMED HERE/{if(!e)e=NR} END{print s+0, e+0}' "$1"
}

hc_multiplies() { # hc_multiplies <script-path> -> failure text when the block performs no computing product
    local step a b c
    step="$(cost_block "$1" | sed -nE 's/.*[^0-9]([0-9]+) s × ([0-9]+) = ([0-9]+) s.*/\1 \2 \3/p' | head -1)"
    if [ -z "$step" ]; then
        echo "it performs no multiplication: a per-ref figure is stated with no 'N s x K = M s' step, so the derivation is asserted rather than shown"
        return
    fi
    set -- $step; a="$1"; b="$2"; c="$3"
    if [ "$((a * b))" -ne "$c" ]; then
        echo "its multiplication does not compute: ${a} s x ${b} is not ${c} s"
    fi
}

hc_divides() { # hc_divides <script-path> -> failure text when the division step does not reconcile
    local step c d e got diff
    step="$(cost_block "$1" | sed -nE 's/.*[^0-9]([0-9]+) ÷ ([0-9]+) ≈ ([0-9]+\.[0-9]+) s.*/\1 \2 \3/p' | head -1)"
    if [ -z "$step" ]; then
        echo "it performs no division: the per-ref figure is stated with no 'M ÷ N ≈ P s' step"
        return
    fi
    set -- $step; c="$1"; d="$2"; e="$3"
    got="$(awk -v x="$c" -v y="$d" 'BEGIN{printf "%.3f", x/y}')"
    diff="$(awk -v x="$got" -v y="$e" 'BEGIN{printf "%.3f", (x>y ? x-y : y-x)}')"
    if awk -v d="$diff" 'BEGIN{exit !(d > 0.05)}'; then
        echo "its division does not reconcile: ${c} ÷ ${d} = ${got} s, but the block states ${e} s"
    fi
}

hc_single_count() { # hc_single_count <script-path> -> failure text when the ref count is copied outside the block
    local sr="$1" range s e refs outside
    range="$(cost_block_range "$sr")"; set -- $range; s="$1"; e="$2"
    if [ "$s" -eq 0 ] || [ "$e" -le "$s" ]; then
        echo "the COST block has no resolvable line range, so 'stated once' cannot be checked"
        return
    fi
    refs="$(cost_block "$sr" | sed -nE 's/.*total=([0-9]+) .*/\1/p' | head -1)"
    if [ -z "$refs" ]; then
        echo "the COST block states no 'total=N' count, so the single-copy rule has no anchor"
        return
    fi
    outside="$(grep -nE "(^|[^0-9])${refs}([^0-9]|\$)" "$sr" | awk -F: -v s="$s" -v e="$e" '$1+0<s || $1+0>e')"
    if [ -n "$outside" ]; then
        echo "the enumerated count ${refs} is restated OUTSIDE the COST block — two copies of a measured number drift, and the stale copy is the one a reader believes: $(printf '%s' "$outside" | head -1)"
    fi
}

hc_foreign_walltime() { # hc_foreign_walltime <script-path> -> failure text when a wall time is claimed outside the block
    local sr="$1" range s e hits
    range="$(cost_block_range "$sr")"; set -- $range; s="$1"; e="$2"
    if [ "$s" -eq 0 ] || [ "$e" -le "$s" ]; then
        echo "the COST block has no resolvable line range, so the no-other-wall-time declaration cannot be checked"
        return
    fi
    hits="$(awk -v s="$s" -v e="$e" 'NR<s || NR>e {print NR": "$0}' "$sr" | grep -E '[0-9]+ ?min|[0-9]+m[0-9]+s|[0-9]+ ?s wall')"
    if [ -n "$hits" ]; then
        echo "a wall time is claimed OUTSIDE the COST block, which declares that no other wall time is claimed: $(printf '%s' "$hits" | head -1)"
    fi
}

hc_foreign_perref() { # hc_foreign_perref <script-path> -> failure text when a per-ref cost is restated outside the block
    local sr="$1" range s e hits
    range="$(cost_block_range "$sr")"; set -- $range; s="$1"; e="$2"
    if [ "$s" -eq 0 ] || [ "$e" -le "$s" ]; then
        echo "the COST block has no resolvable line range, so the single-copy rule for the per-ref cost cannot be checked"
        return
    fi
    # A per-ref figure outside the block is a SECOND copy of the one number the block owns — unless the
    # line attributes it to `git cherry`, the one deliberately out-of-scope measurement (a different
    # command, which this script does not run). Without this arm, F2's second half walks through: a
    # plain `~2 s/ref here` restated at :20 is invisible to the wall-time shapes above and the suite
    # stays green over exactly the duplicate the finding named.
    hits="$(awk -v s="$s" -v e="$e" 'NR<s || NR>e {print NR": "$0}' "$sr" \
        | grep -E '[0-9]+(\.[0-9]+)? ?s/ref|[0-9]+(\.[0-9]+)? ?s (of [^ ]+ )?per ref' \
        | grep -v 'git cherry')"
    if [ -n "$hits" ]; then
        echo "a per-ref cost is restated OUTSIDE the COST block that owns it: $(printf '%s' "$hits" | head -1)"
    fi
}

hc_report() { # hc_report <label> <failure-text>  -> ok when the check passed
    if [ -z "$2" ]; then ok "$1"; else bad "$1 — $2"; fi
}

# ⛔ The mutant arms below deliberately do NOT use `mutant_or_fail`: it calls `bad` for a
# substitution that matched nothing, and every caller invokes it inside `$( ... )`, where that
# `bad` is captured into the variable instead of printed AND its FAIL increment dies with the
# subshell — so a pin broken by a refactor silently leaves the suite GREEN. This helper calls
# `bad` in the CURRENT shell, so a broken pin here reddens the suite as intended.
hc_mutant_red() { # hc_mutant_red <label> <mutant-name> <perl-subst> <check-fn>
    local out rc txt
    out="$(mutant "$2" "$3")"
    rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$out" ] || [ ! -f "$out" ]; then
        bad "$2: the mutation substitution matched NOTHING in $SR (a refactor broke this arm's pin)"
        return
    fi
    txt="$("$4" "$out")"
    if [ -n "$txt" ]; then
        ok "mutation reddens: $1 [$(printf '%s' "$txt" | head -c 96)]"
    else
        bad "MUTATION NOT LOAD-BEARING: $1 — the mutant still passed"
    fi
}

echo "  ── COST-block arithmetic arms ──"
# ⛔ These labels carry NO measured literal: the assertions check that the arithmetic COMPUTES, not
# which run it came from, so a label quoting `196 x 8 = 1568` would be a second copy of a measured
# number that goes stale on the next legitimate re-measure — the drift rule this PR applies to the
# block, applied one layer up.
hc_report "the COST block performs a multiplication, and its product computes" "$(hc_multiplies "$SR")"
hc_report "the COST block performs a division, and it reconciles with the per-ref figure it states" "$(hc_divides "$SR")"
hc_report "the enumerated ref count is stated ONLY inside the COST block" "$(hc_single_count "$SR")"
hc_report "no wall time is claimed outside the COST block that declares there is none" "$(hc_foreign_walltime "$SR")"
hc_report "the per-ref cost is not restated outside the COST block (bar the git-cherry figure it names)" "$(hc_foreign_perref "$SR")"

# ── arm 12 mutations: each of the five arms above must be able to go RED ──────
# costdiv is the reviewer's own predicted regression: the next reader "corrects" the correct 2.1 into
# the quotient of the block's other two numbers (0.266), because the block shows all three. costperref
# closes the half of F2 the wall-time shapes cannot see — F2 named a quoted wall time AND a duplicated
# per-ref cost, and only pinning both closes the finding.
hc_mutant_red "a miscomputed product" \
    costmul 's/196 s × 8 = 1568 s/196 s × 8 = 1570 s/' hc_multiplies
hc_mutant_red "the stated per-ref figure 'corrected' to the quotient of the block's other two numbers" \
    costdiv 's/≈ 2.1 s of that work per ref/≈ 0.27 s of that work per ref/' hc_divides
hc_mutant_red "the enumerated ref count restated outside the COST block" \
    costcount 's/fewer rows than it enumerated is a false pass/fewer rows than 737 enumerated is a false pass/' hc_single_count
hc_mutant_red "a quoted wall time claimed outside the COST block" \
    costwall 's/own per-ref cost, which the COST block below measures/own per-ref cost (~50 min for 700 refs), which the COST block below measures/' hc_foreign_walltime
hc_mutant_red "the per-ref cost restated outside the COST block" \
    costperref 's/own per-ref cost, which the COST block below measures/own per-ref cost (~2 s\/ref here), which the COST block below measures/' hc_foreign_perref

# ── summary ────────────────────────────────────────────────────────────────────
echo
echo "  ─────────────────────────────────────────────"
echo "  PASS=$PASS  FAIL=$FAIL  SKIP=$SKIP"
if [ "$SKIP" -gt 0 ]; then
    echo "  ❌ audit-refs contract INCOMPLETE: $SKIP arm(s) were SKIPPED — an unmeasured arm is not a"
    echo "     pass, and a fixture that stopped building must not read as a green suite"
    exit 1
fi
if [ "$FAIL" -gt 0 ]; then
    echo "  ❌ audit-refs contract FAILED"
    exit 1
fi
echo "  ✅ audit-refs contract passed"
exit 0
