#!/usr/bin/env bash
# reap-abandoned-worktrees.test.sh — the GITLESS arm's BOUND (#3278).
#
# Run: bash scripts/reap-abandoned-worktrees.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ WHAT THIS SUITE EXISTS TO PROVE, AND WHY IT DID NOT EXIST BEFORE. #3278's residual list said it
# plainly: "No test covers this arm. There is no scripts/reap-abandoned-worktrees.test.sh, and
# disk-reaper-classes.test.sh builds only *linked* worktrees — which is how a fatal first-cut defect
# reached the box." So the arm that deletes trees nothing can recover now has a suite of its own.
#
# The judgement under test is the BOUND — not the deletion predicate, whose gates the sibling suites
# own one at a time. Eight things are asserted, and each has its own mutation:
#
#   (a) THE UNIT IS CHARGED TO CANDIDATES, NOT CLASSIFICATIONS. The fixture from #3278: twelve YOUNG
#       gitless trees, then the AGED thirteenth in sort order. Under the pre-#3278 code the cap unit was
#       charged BEFORE the age floor, so the twelve young trees spent ten slots and the thirteenth
#       printed `gitless-cap` and could never be reached — the permanent starvation measured on a real
#       box (a dry run over 3,314 top-level entries classified 10 and printed `gitless-cap` for 3,137).
#   (b) AND THE CEILING ITSELF IS UNCHANGED — still 10 AGED trees per root. Removing or raising it is
#       #3278's P3, which the issue's plan comment reserves as an OWNER decision ("destructive against
#       trees a `rm -rf` cannot recover … the owner's call"), and P3 is sequenced after P2, which has
#       not landed. So case C pins the ceiling at the operator-calibrated 10 AND pins that the young
#       trees ahead of them spend none of it: under the old order the ceiling reached ZERO aged trees.
#   (c) THE TIME BOUND IS THE REAL GUARD. A pass whose budget is already spent PRESERVES every
#       candidate, removes nothing, and says `reason=budget` — asserted in `--apply` too, because a
#       bound that stops only the reporting is not a bound.
#   (d) THE ORDERING IS PART OF THE BOUND. A tree the age floor rejects must cost NOTHING — no count
#       unit, no budget unit. `REAP_AW_GITLESS_MAX=1` with twelve young trees ahead of the aged one is
#       the sharpest form: under the old order the single unit went to the first young tree.
#   (e) AND THE TIME BOUND PRECEDES THE CENSUS FOR *BOTH* ARMS, not only the gitless one. That reorder
#       is the one behaviour change the LINKED arm receives, and it is observable only on a pass that
#       has already spent its budget — so it needs a LINKED fixture, which no other suite supplies
#       (`disk-reaper.test.sh` drives this delegate through a `/nonexistent` stub).
#   (f) AN EXHAUSTED CEILING SHORT-CIRCUITS THE *SCAN*, not only the census (round 11, P1). Case I
#       places a tree the scan would classify DIFFERENTLY (a nested `.git` → `reason=git-below`) AFTER
#       the ceiling is spent: the O(1) refusal reports `gitless-cap`, a refusal downstream of the scan
#       reports `git-below`. The cost that makes this matter was measured, not assumed: 8.98 s vs
#       0.60 s over 300 entries with the census isolated, for a byte-identical pass record.
#   (g) THE BUDGET GATES THE REMOVAL, not only the census. Case J's census costs two seconds under a
#       one-second budget, so the tree passes the PRE-census gate and meets the gate above the
#       destructive call. Deleting that second gate left all 20 shipped cases green (measured, round
#       11) — every other fixture either dry-runs, where the gate is skipped, or runs `BUDGET=0`,
#       where the first gate has already fired.
#   (h) THE CEILING *AND* THE BUDGET ARE PER ROOT. Case K runs a two-root pass: 2 × 12 aged trees → 20
#       candidates and 4 capped (one ceiling per root), and a two-root budget pass where BOTH roots
#       spend their own budget on their own census. Hoisting either counter to pass scope changed no
#       shipped assertion (measured, round 11) — every other fixture builds one root.
#
# Plus: the ceiling is honoured EXACTLY (10 aged candidates, then `gitless-cap` — an operator ceiling
# that silently stopped working would be the same defect in mirror image), a non-numeric seam is
# REFUSED rather than read as "unbounded" or as "cap reached", and every safety gate this arm carries is re-asserted as a
# regression: the symlink refusal, `preserved:main-checkout`, `preserved:home-or-state` (each of the
# guard's THREE references — HOME, CELL_HOME, the pass state dir), the keep list, `git-below`, the
# bare-repo refusal, the young floor, the `--dry-run` default, and `--include-gitless` being OPT-IN.
#
# ⛔ ALL ELEVEN CASES (A–K) ARE MUTATION-CHECKED (`expect_pass` then `expect_fail` against a mutated
# copy). B was the exception until review round 10, on the reasoning that "its subject (the `--apply`
# removal) is asserted directly and a mutation of it would only reproduce the same assertion" — that
# reasoning was wrong in the way agent-infra#3442 exists to catch: it left B's young-tree guarantee
# GREEN on pre-#3278 code and under every mutation here, so nothing showed it could fail. `MUT_AGEFLOOR`
# is B's mutant, and it is a REGRESSION mutant rather than a #3278 one (the age floor predates this PR,
# and the LINKED arm's own floor backstops a deleted gitless one — which is why no mutant of the #3278
# reorder could ever have reddened B). G IS checked, and
# round 7 is why an earlier "B, F and G are not" was wrong: emptying the variable (`MUT_CELLHOME`) and
# reverting its USE SITE (`MUT_CELLHOME_REF`) are DIFFERENT edits, and only the use-site one shows the
# FALLBACK protects anything. F IS checked by `MUT_NUMBOUND`, because "a bad seam is refused" is true of
# a digit-shape check while the ceiling is still DELETABLE by an all-digit value it cannot compare.
# Round 10 also touched FOUR rows that NO mutation could move — measured GREEN under every mutant,
# every probe AND pre-#3278 code. Two were REPLACED and two DELETED: a vacuous row is REPLACED wherever
# a falsifiable form of the same property exists, and DELETED only where it cannot exist at all.
#   • REPLACED — B's "all twelve young trees SURVIVED": the count is identical whether the unit is
#     charged before or after the floor, so it attributed nothing to this fix. It is now "preserved ON
#     AGE, not on a spent slot", which `MUT_AGEFLOOR` reddens (12/12 → 0/12).
#   • REPLACED — D's `^remove ` row, which could NEVER match: case D runs `--apply`, and `remove ` is
#     printed only under `DRY_RUN=1`, so it was GREEN in the very `MUT_BUDGET` run that reaped the tree.
#     It is now "the record says candidates=0 reaped=0", which `MUT_BUDGET` reddens.
#   • DELETED — case H's "and NOT on the age floor (no reason=young)": the fixture's tree is YOUNG **and
#     HELD**, and `reason=young` is unreachable for that PAIR — the census reports `live-cwd` when it runs
#     first, the bound reports `budget` when it does not. The HOLDER is what makes the two orders disagree,
#     not the age (see `case_h`'s fixture comment for the measured reason this must not be "simplified").
#   • DELETED — case H's "the bound is REAL in --apply": the fixture REQUIRES a live holder (that is what
#     makes the census observable) and the holder preserves the tree under every order, so it could not
#     tell a working bound from an absent one. H's ordering is carried instead by `reason=budget` WITH
#     the holder present and `reason=live-cwd` absent — the pair a census-first order cannot produce.
# Round 12 found a FIFTH: G's "the directory it points to OUTSIDE the root survived" was `[ -d "$outside" ]`
# inside a DRY-RUN pass, so nothing there deletes and the target survived under every mutant — INCLUDING
# one with the `-L` gate removed (agent-infra#3442). REPLACED by three rows: the dry-run RECORD must never
# name the outside target for removal (`remove <outside>` is what a followed link would print, since the row
# prints `canon` = `pwd -P`), and an `--apply` pass must leave the target — CONTENTS included — while the
# aged unprotected tree in that SAME pass is gone (the non-vacuity companion; without it a crash before any
# deletion would satisfy the survival row). ⛔ The property has TWO independent gates (`-L` and the
# `_lp_rel` containment re-check), so no single-line regression reddens those rows: `MUT_SYMLINK` proves
# the `reason=symlink` row, and `MUT_SYMLINK_OUTSIDE` removes BOTH gates and reddens all three. Both depend
# on `age_link`: `file_mtime` is lstat, so with only the TARGET aged the link reads YOUNG and the age floor
# masks the gates (measured — with both gates removed the row still read `reason=young (age=0m)`).
# A test that passes against a script with the bound
# DELETED proves nothing, and a mutation that cannot be applied is counted a FAILURE — a stale mutation
# is a case that has silently stopped checking.
#
# Hermetic: every fixture is under $T; HOME, CELL_HOME, the state dir and the log are redirected there;
# the process table is a SYNTHETIC `/proc` (the library's documented `LP_PROC_ROOT` seam, driven the
# way its own suite drives it), except for the explicit real process fixtures in N and R.
# Run R with AW_FULL_PROC=1 inside an isolated Linux container to scan the full kernel table. The census's own correctness is owned by `scripts/disk-reaper-classes.test.sh`
# (cases M and O) — this suite assumes it answers, and measures what the bound does with the answer.
# Both suites need the probe's actual PID in each synthetic procfs. The
# wrapper execs Python in place, so its numeric entry survives the exec.
mkproc() {
    local proc="$1" bin="$1/bin"
    mkdir -p "$proc/11/fd" "$proc/11/task/11" "$proc/self" "$bin" || return 1
    printf '11 (sh) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 1\n' >"$proc/11/stat" || return 1
    printf '1 0 0:1 / / rw - tmpfs tmpfs rw\n' >"$proc/self/mountinfo" || return 1
    printf 'CapPrm:\t0000000000000000\n' >"$proc/self/status" || return 1
    ln -s / "$proc/11/cwd" && ln -s / "$proc/11/exe" && ln -s / "$proc/self/cwd" || return 1
    printf 'sh\0-c\0:\0' >"$proc/11/cmdline" || return 1
    AW_BASE_PATH="${AW_BASE_PATH:-$PATH}"
    AW_PYTHON="${AW_PYTHON:-$(command -v python3)}" || return 1
    export AW_BASE_PATH AW_PYTHON
    cat >"$bin/python3" <<'PROBE'
#!/bin/sh
set -eu
proc=${0%/bin/python3}
if [ "${LP_PROC_ROOT:-}" = "$proc" ] && [ ! -e "$proc/omit-self" ]; then
    base="$proc/$$"
    mkdir -p "$base/fd" "$base/task/$$"
    printf '%s (python) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 1\n' "$$" >"$base/stat"
    printf 'python\0' >"$base/cmdline"
    ln -sfn / "$base/exe"
    ln -sfn / "$base/cwd"
fi
exec "$AW_PYTHON" "$@"
PROBE
    chmod +x "$bin/python3" || return 1
    export PATH="$bin:$AW_BASE_PATH"
}
if [ "${BASH_SOURCE[0]:-}" != "$0" ]; then return 0; fi

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNER="${AW_OWNER:-$HERE/reap-abandoned-worktrees.sh}"
LIVE_LIB="$HERE/lib/live-paths.sh"

for f in "$OWNER" "$LIVE_LIB"; do
    [ -f "$f" ] || { printf 'FATAL: %s missing — this suite tests the #3278 gitless bound\n' "$f"; exit 1; }
done

T="$(mktemp -d "${TMPDIR:-/tmp}/reap-aw-test.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
# ⛔ HOW THIS SUITE CAN CREATE A FIXTURE OWNED BY ANOTHER UID (case L4's real-owner arm): root, or a
# passwordless sudo. Declared when absent — the seam arm (L1–L3) carries the preserve branch there.
FOREIGN_MECH=""
if [ "$(id -u)" = 0 ]; then FOREIGN_MECH=root
elif sudo -n true 2>/dev/null; then FOREIGN_MECH=sudo; fi
as_priv() { if [ "$FOREIGN_MECH" = root ]; then "$@"; else sudo -n "$@"; fi; }
priv_age() { # <path> <minutes> — age a fixture we may not own (chown'ed fixtures in case L4)
    local when=$(( $(date +%s) - $2 * 60 ))
    as_priv touch -d "@$when" "$1" 2>/dev/null \
        || as_priv touch -t "$(date -u -d "@$when" +%Y%m%d%H%M 2>/dev/null || date -u -r "$when" +%Y%m%d%H%M 2>/dev/null || printf 202001010000)" "$1" 2>/dev/null \
        || true
}
cleanup_T() {
    chmod -R u+rwX "$T" 2>/dev/null
    rm -rf "$T" 2>/dev/null || true
    if [ -n "$FOREIGN_MECH" ]; then
        if [ "$FOREIGN_MECH" = root ]; then rm -rf "$T" 2>/dev/null || true
        else sudo -n rm -rf "$T" 2>/dev/null || true; fi
    fi
}
trap cleanup_T EXIT
# ⛔ THE BOX'S OWN HARNESS ENV MUST NOT LEAK IN: a cell exports CELL_HOME, and a present-but-unparseable
# stamp makes the owner REFUSE (exit 3) — the trap its sibling suite documents. A case must fail for
# the code's reason, never the box's.
# ⛔ EVERY SEAM THE OWNER — AND THE `lib/live-paths.sh` IT SOURCES — READS IS UNSET, not merely the
# ones this suite pokes. The `REAP_AW_*`/`CELL_HOME` names are derived from
# `grep -oE '\$\{(REAP_AW_[A-Z_]+|CELL_HOME|LP_[A-Z_]+)'` over the owner, so a seam added later shows
# up as a diff here. The library's four READ seams are not in that spelling (it reads them bare, e.g.
# `${LP_LS_PROBE:-ls}` at `scripts/lib/live-paths.sh:95`), so they are named explicitly below: a
# forced-unavailable census or a probe that cannot run makes the whole suite fail for the BOX's reason
# (measured: `LP_CENSUS_UNAVAILABLE=1` → 6 passed, 9 failed) while the mutation assertions still read
# "caught" — i.e. the mutants look proven and prove nothing. The mode seam is the sharp one: `REAP_AW_DRY_RUN=0` — a DOCUMENTED arming
# path — supplies the default mode, so on a box armed through it every case that relies on the dry-run
# default would run as an APPLY and fail for the box's reason (review of #3278, measured: A, C, E and
# G red with `REAP_AW_DRY_RUN=0` against a correct implementation). `REAP_AW_LOG` and
# `REAP_AW_STATE_DIR` are set per-invocation by `pass()`, so they are listed here too and re-set there.
unset AW_TARGET RUNNER_ROOT RUNNER_TEMP RUNNER_WORKSPACE GITHUB_WORKSPACE \
      CELL_HOME REAP_AW_STAMP REAP_AW_DIRTY REAP_AW_ROOTS REAP_AW_AGED_MINUTES \
      REAP_AW_BUDGET_SECONDS REAP_AW_GITLESS_MAX REAP_AW_GITLESS_KEEP REAP_AW_PROC_ROOT \
      REAP_AW_TEST_NOT_OWNED \
      REAP_AW_DRY_RUN REAP_AW_GIT_TIMEOUT REAP_AW_LIVE_PATHS REAP_AW_LOCK_STALE_SECONDS \
      REAP_AW_LOG REAP_AW_STATE_DIR LP_PROC_ROOT LP_CENSUS_MECH \
      REAP_AW_CELL_HOME_DEFAULT LP_CENSUS_UNAVAILABLE LP_LS_PROBE LP_LSOF_PROBE LP_PS_PROBE 2>/dev/null || true

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
# `case_check` runs inside a case (a subshell): it prints and counts there, and the case's own exit
# status is what the outer runner records — one line per case, so a mutant run cannot inflate the tally.
case_check() { # <0|1> <message>
    if [ "$1" = 0 ]; then printf '     · %s\n' "$2"; return 0; fi
    printf '     ✗ %s\n' "$2"; CASE_FAIL=$((CASE_FAIL + 1)); return 1
}
expect_pass() { # <label> <fn> [args...]
    local label="$1"; shift
    if ( CASE_FAIL=0; "$@" ); then ok "$label"; else bad "$label"; fi
}
expect_fail() { # <label> <fn> [args...] — the mutant MUST be caught
    local label="$1"; shift
    if ( CASE_FAIL=0; "$@" ); then
        bad "$label — MUTANT SURVIVED: the bound is not covered by this case"
    else
        ok "$label"
    fi
}

# ── fixtures ────────────────────────────────────────────────────────────────────────────────────
OUT=""; OUT_RC=0
UNDER_TEST="$OWNER"
newbase() { mktemp -d "$T/$1.XXXXXX"; }

# age_path <path> <minutes> — set an mtime N minutes in the past (GNU and BSD `date`).
# ⛔ AGE LAST, ALWAYS: creating a file inside a directory updates the DIRECTORY's mtime, so an earlier
# `age_path` is silently undone — which is also the ctime-feedback question answered in the PR body.
age_path() {
    local when=$(( $(date +%s) - $2 * 60 ))
    touch -d "@$when" "$1" 2>/dev/null \
        || touch -t "$(date -r "$when" +%Y%m%d%H%M 2>/dev/null || printf 202001010000)" "$1" 2>/dev/null \
        || true
}

# age_link <path> <minutes> — set a SYMLINK's OWN mtime (`touch -h`). `file_mtime` runs `stat` WITHOUT
# `-L`, i.e. lstat, so the age floor reads the LINK's times and NOT its target's. Ageing only the target
# therefore leaves the link YOUNG, and the age floor then keeps it for a reason that has nothing to do
# with the gate under test — measured in review round 12: with both containment gates removed the row
# still read `reason=young (age=0m)`, so case G's new rows could not be reddened at all.
age_link() {
    local when=$(( $(date +%s) - $2 * 60 ))
    touch -h -d "@$when" "$1" 2>/dev/null \
        || touch -h -t "$(date -r "$when" +%Y%m%d%H%M 2>/dev/null || printf 202001010000)" "$1" 2>/dev/null \
        || true
}

# mk_gitless <root> <name> — a scratch tree with NO `.git` at all (the class this arm exists for).
mk_gitless() {
    mkdir -p "$1/$2"
    printf '%s' "$1/$2"
}

# pass <base> <args...> — run the owner in a fresh fixture dir. `$base` supplies root/, state/, proc/.
pass() {
    local base="$1"; shift
    OUT="$(HOME="$base/home" CELL_HOME="" REAP_AW_STATE_DIR="$base/state" REAP_AW_LOG="$base/state/log" \
           REAP_AW_PROC_ROOT="$base/proc" bash "$UNDER_TEST" --root "$base/root" "$@" 2>&1)"
    OUT_RC=$?
}

# pass_roots <base> <root:root[:root]> [args...] — a pass over MORE THAN ONE root. The ceiling and the
# time bound are documented as PER-ROOT (each `sweep_root` resets them), and with a single root that
# claim is unfalsifiable: a whole-pass counter and a per-root one produce identical output (measured,
# review round 11 — hoisting `GITLESS_DONE` to pass scope left all 20 cases green). This helper is what
# makes the scoping observable.
pass_roots() {
    local base="$1" roots="$2"; shift 2
    local _r _args=""
    local IFS=':'
    for _r in $roots; do _args="$_args --root $_r"; done
    unset IFS
    # shellcheck disable=SC2086 # _args is a list of already-quoted --root/value pairs, not one word
    OUT="$(HOME="$base/home" CELL_HOME="" REAP_AW_STATE_DIR="$base/state" REAP_AW_LOG="$base/state/log" \
           REAP_AW_PROC_ROOT="$base/proc" bash "$UNDER_TEST" $_args "$@" 2>&1)"
    OUT_RC=$?
}

# Advance only the fixture clock during the per-candidate query. Real wall-clock
# seconds can tick between the deadline calculation and the first gate.
slow_held() {
    local dest="$1" real="$2"
    {
        printf '. "%s"\n' "$real"
        printf 'fixture_now=%s\n' "$(date +%s)"
        printf 'date() { if [ "$1" = +%%s ]; then echo "$fixture_now"; else command date "$@"; fi; }\n'
        printf 'lp_path_held() { fixture_now=$((fixture_now + 2)); return 1; }\n'
    } >"$dest" || return 1
    bash -n "$dest" || return 1
    return 0
}

# newfixture <letter> — sets FB to a fixture base with root/ state/ proc/ home/.
newfixture() {
    FB="$(newbase "$1")" || return 1
    mkdir -p "$FB/state" "$FB/root" "$FB/home" || return 1
    mkproc "$FB/proc" || return 1
}

# build_12_young_1_aged <root> — the #3278 fixture: twelve YOUNG gitless trees, then the AGED
# thirteenth in sort order (`b13` sorts after `a01..a12`, and the sweep walks `"$root"/*/` in that same
# order, so "the first twelve" is a property of the fixture and not of the filesystem).
build_12_young_1_aged() {
    local root="$1" i
    for i in 01 02 03 04 05 06 07 08 09 10 11 12; do mk_gitless "$root" "a$i-young" >/dev/null; done
    mk_gitless "$root" "b13-aged" >/dev/null
    for i in 01 02 03 04 05 06 07 08 09 10 11 12; do age_path "$root/a$i-young" 0; done
    age_path "$root/b13-aged" 400
}

# build_12_young_13_aged <root> — the DEFAULT-ceiling fixture: the twelve young trees that used to
# consume the whole ceiling, followed by thirteen AGED ones. Under the pre-#3278 order the ten slots
# went to the young trees and NO aged tree was reachable; under the fixed order all ten slots go to
# aged trees (and three remain `gitless-cap`). It is the only fixture that sees both halves at once.
build_12_young_13_aged() {
    local root="$1" i
    for i in 01 02 03 04 05 06 07 08 09 10 11 12; do mk_gitless "$root" "a$i-young" >/dev/null; done
    for i in 01 02 03 04 05 06 07 08 09 10 11 12 13; do
        mk_gitless "$root" "b$i-aged" >/dev/null
        age_path "$root/b$i-aged" 400
    done
    for i in 01 02 03 04 05 06 07 08 09 10 11 12; do age_path "$root/a$i-young" 0; done
}

apply_mutation() { # <src> <dest> <sed-args...> — FAIL LOUDLY when the mutation changed nothing
    local src="$1" dest="$2"; shift 2
    mkdir -p "$(dirname "$dest")"
    ln -sfn "$HERE/lib" "$(dirname "$dest")/lib"
    sed "$@" "$src" >"$dest" 2>/dev/null || return 1
    cmp -s "$src" "$dest" && return 1              # the expression matched nothing: a STALE mutation
    [ -s "$dest" ] || return 1                     # an EMPTY mutant passes cmp + bash -n — the false PASS #4907 review measured
    bash -n "$dest" 2>/dev/null || return 1        # a syntax error is not a mutation of behaviour
    chmod +x "$dest"
    return 0
}

# ── A: the #3278 fixture — the AGED thirteenth is classified, not capped ──────────────────────
case_a() { # <owner-script>
    local owner="$1" cfg
    UNDER_TEST="$owner"
    newfixture a || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_1_aged "$FB/root"
    pass "$FB" --include-gitless
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the dry-run pass exits 0 (rc=$OUT_RC)"
    # ⛔ THE NON-VACUITY ASSERTION. Under the pre-#3278 order this line is `gitless-cap`.
    case_check "$(grep -qF "remove $FB/root/b13-aged" <<<"$OUT" && echo 0 || echo 1)" \
               "the THIRTEENTH (aged) tree is CLASSIFIED as removable"
    case_check "$(grep -q 'reason=gitless-cap' <<<"$OUT" && echo 1 || echo 0)" \
               "and no tree is reported gitless-cap — the twelve young trees spent no slot"
    case_check "$([ "$(grep -c 'reason=young' <<<"$OUT")" = 12 ] && echo 0 || echo 1)" \
               "all twelve young trees are classified young (got $(grep -c 'reason=young' <<<"$OUT"))"
    case_check "$(grep -qF "         age=400m kind=gitless" <<<"$OUT" && echo 0 || echo 1)" \
               "the removable line carries the gitless kind and its age (the report names what it is)"
    case_check "$(grep -q '^SUMMARY .*candidates=1 reaped=0 kept=12 ' <<<"$OUT" && echo 0 || echo 1)" \
               "the SUMMARY accounts for exactly one candidate and twelve keeps"
    # ⛔ AND THE BOUND IS REPORTED, so a pass record cannot hide which bound it ran under.
    cfg="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" bash "$owner" --print-config 2>&1)"
    case_check "$(grep -q '^budget_seconds=300$' <<<"$cfg" && echo 0 || echo 1)" \
               "print-config reports the time bound (budget_seconds=300)"
    case_check "$(grep -q '^gitless_max=10$' <<<"$cfg" && echo 0 || echo 1)" \
               "and that the operator ceiling is UNCHANGED at 10 aged candidates per root (gitless_max=10)"
    # ⛔ THE CELL HOME THE GUARD WILL PROTECT is an EFFECTIVE BOUND too, and it is the one the measured
    # `rm -rf /tmp/cell-home` defect turned on. With `CELL_HOME` unset/empty (the unit's shape) it must
    # resolve to the cell home, not to nothing — a guard reference of `""` is skipped by
    # `[ -n "$_ref" ] || continue`, i.e. a guard that looks present and protects nothing.
    case_check "$(grep -qxF 'cell_home_default=/tmp/cell-home' <<<"$cfg" && echo 0 || echo 1)" \
               "with CELL_HOME unset the guard still has a cell home to protect (cell_home_default=/tmp/cell-home)"
    cfg="$(HOME="$FB/home" CELL_HOME="$FB/a-custom-home" REAP_AW_STATE_DIR="$FB/state" \
           bash "$owner" --print-config 2>&1)"
    case_check "$(grep -qxF "cell_home_default=$FB/a-custom-home" <<<"$cfg" && echo 0 || echo 1)" \
               "and an exported CELL_HOME still WINS over that default"
    return $((CASE_FAIL > 0))
}

# ── B: --apply removes the thirteenth and NOTHING else ───────────────────────────────────────
case_b() { # <owner-script>
    local owner="$1"
    UNDER_TEST="$owner"
    newfixture b || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_1_aged "$FB/root"
    pass "$FB" --include-gitless --apply
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the armed pass exits 0 (rc=$OUT_RC)"
    case_check "$([ ! -d "$FB/root/b13-aged" ] && echo 0 || echo 1)" "the AGED thirteenth tree WAS removed"
    case_check "$(grep -qF "REAPED $FB/root/b13-aged how=rm-gitless" <<<"$OUT" && echo 0 || echo 1)" \
               "and the report names the arm that removed it (how=rm-gitless)"
    # ⛔ NOT `all twelve survived`. That assertion was measured GREEN under every mutation of this
    # diff AND on pre-#3278 code (review round 10, agent-infra#3442 rule 3): the twelve young trees
    # survive whether the unit is charged before or after the floor, so it attributed nothing to the
    # fix. THIS is the falsifiable form of the same safety property — they must be preserved ON AGE,
    # not because a spent slot happened to keep them: under `MUT_CAPPRE` (the pre-fix order) ten of
    # them print `gitless-cap` and this count is 10, and a mutation that made a young tree removable
    # removes it AND drops this count. It still catches the failure the survival check was written
    # for, because a removed tree is not reported `young`.
    case_check "$([ "$(grep -c 'reason=young' <<<"$OUT")" = 12 ] && echo 0 || echo 1)" \
               "and the twelve YOUNG trees were preserved ON AGE, not on a spent slot ($(grep -c 'reason=young' <<<"$OUT")/12 reasons=young)"
    return $((CASE_FAIL > 0))
}

# ── C: the DEFAULT ceiling — 10 AGED candidates per root; young trees spend none of it ─────────
case_c() { # <owner-script>
    local owner="$1" n capped
    UNDER_TEST="$owner"
    newfixture c || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_13_aged "$FB/root"
    pass "$FB" --include-gitless
    n="$(grep -c '^remove ' <<<"$OUT")"
    capped="$(grep -c 'reason=gitless-cap' <<<"$OUT")"
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    # ⛔ THE NON-VACUITY ASSERTION FOR THE CEILING. Under the pre-#3278 order the twelve young trees
    # spend the ten slots here and this count is ZERO; under the fixed order they spend none and it is 10.
    case_check "$([ "$n" = 10 ] && echo 0 || echo 1)" \
               "the default ceiling of 10 is spent on AGED trees (got $n removable) — the old order reached none"
    case_check "$([ "$capped" = 3 ] && echo 0 || echo 1)" \
               "and the three aged trees past it are REPORTED as gitless-cap, not silently dropped (got $capped)"
    case_check "$([ "$(grep -c 'reason=young' <<<"$OUT")" = 12 ] && echo 0 || echo 1)" \
               "the twelve young trees are classified young, at no cost to the ceiling"
    case_check "$(grep -q '^SUMMARY .*candidates=10 reaped=0 kept=15 ' <<<"$OUT" && echo 0 || echo 1)" \
               "the SUMMARY accounts for ten candidates and fifteen keeps (12 young + 3 capped)"
    case_check "$(grep -q 'gitless_max=10' <<<"$OUT" && echo 0 || echo 1)" \
               "and it states the ceiling it ran under (gitless_max=10)"
    return $((CASE_FAIL > 0))
}

# ── D: the TIME bound is the real guard — a spent budget preserves everything, even under --apply ─
case_d() { # <owner-script>
    local owner="$1"
    UNDER_TEST="$owner"
    newfixture d || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_1_aged "$FB/root"
    # BUDGET=0 makes the deadline the pass's own start: every candidate that reaches the bound is over
    # it. This is the documented seam, so the assertion contains no timing sleep and cannot flake.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_BUDGET_SECONDS=0 \
           bash "$owner" --root "$FB/root" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "a spent-budget pass still exits 0 (rc=$OUT_RC)"
    case_check "$(grep -qF "KEPT   $FB/root/b13-aged reason=budget" <<<"$OUT" && echo 0 || echo 1)" \
               "it stops ON THE TIME BUDGET (reason=budget, named per candidate)"
    case_check "$([ -d "$FB/root/b13-aged" ] && echo 0 || echo 1)" \
               "and the bound is REAL in --apply: the aged tree is still there"
    # ⛔ NOT `no line starts with \`remove \``: case D runs `--apply`, and `remove` is printed ONLY under
    # `DRY_RUN=1`, so that grep could never match and the assertion was measured GREEN in the very
    # `MUT_BUDGET` run that reaped the tree (review round 10, agent-infra#3442 rule 3). The record is
    # what a bounded pass must be held to instead, and it DOES vary: with the bound the aged tree never
    # reaches candidacy, so `candidates=0 reaped=0`; with the bound gone the same pass reports
    # `candidates=1 reaped=1`.
    case_check "$(grep -q '^SUMMARY .*candidates=0 reaped=0 kept=13 ' <<<"$OUT" && echo 0 || echo 1)" \
               "and the bound stopped the pass BEFORE candidacy: the record says candidates=0 reaped=0 (the report is bounded too)"
    case_check "$([ "$(grep -c 'reason=young' <<<"$OUT")" = 12 ] && echo 0 || echo 1)" \
               "the twelve young trees are STILL classified: cheap eligibility is not starved by the bound"
    case_check "$(grep -q 'budget=0s' <<<"$OUT" && echo 0 || echo 1)" \
               "the SUMMARY states the bound it ran under (budget=0s)"
    return $((CASE_FAIL > 0))
}

# ── E: a young tree costs NOTHING — the ordering half of the bound ───────────────────────────
case_e() { # <owner-script>
    local owner="$1"
    UNDER_TEST="$owner"
    newfixture e || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_1_aged "$FB/root"
    # ⛔ ONE cap unit. Under the pre-#3278 order it was spent on the FIRST YOUNG tree and the aged
    # thirteenth reported `gitless-cap`; under the fixed order the young trees are free.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_MAX=1 \
           bash "$owner" --root "$FB/root" --include-gitless 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$(grep -qF "remove $FB/root/b13-aged" <<<"$OUT" && echo 0 || echo 1)" \
               "with a cap of ONE the aged thirteenth is still classified (a young tree spent no unit)"
    case_check "$(grep -q 'reason=gitless-cap' <<<"$OUT" && echo 1 || echo 0)" \
               "and nothing hit the cap, because nothing young charges it"
    return $((CASE_FAIL > 0))
}

# ── F: the count cap still works when an operator sets it; a bad seam is refused ─────────────
case_f() { # <owner-script>
    local owner="$1"
    UNDER_TEST="$owner"
    newfixture f || { case_check 1 "fixture could not be built"; return 1; }
    build_12_young_1_aged "$FB/root"
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_MAX=0 \
           bash "$owner" --root "$FB/root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the pass exits 0 under an operator ceiling (rc=$OUT_RC)"
    case_check "$(grep -qF "KEPT   $FB/root/b13-aged reason=gitless-cap (0/0" <<<"$OUT" && echo 0 || echo 1)" \
               "REAP_AW_GITLESS_MAX=0 re-imposes the ceiling (the override is honoured)"
    case_check "$(grep -q '^remove ' <<<"$OUT" && echo 1 || echo 0)" "and nothing is reported removable"
    # A NON-NUMERIC SEAM IS A REFUSAL, never "unbounded" and never "cap reached".
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_MAX=abc \
           bash "$owner" --root "$FB/root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$([ "$OUT_RC" = 2 ] && echo 0 || echo 1)" "a non-numeric REAP_AW_GITLESS_MAX is refused with exit 2 (rc=$OUT_RC)"
    case_check "$(grep -q 'REAP_AW_GITLESS_MAX' <<<"$OUT" && echo 0 || echo 1)" \
               "and the refusal NAMES the seam (not a bare usage dump)"
    # ⛔ AND AN ALL-DIGIT BUT UNREPRESENTABLE SEAM IS A REFUSAL TOO. `[ 0 -ge 99999999999999999999 ]`
    #    exits 2 ("integer expression expected"), and a `[ ]` failure inside an `if` reads as FALSE — so
    #    a 19-digit ceiling did not clamp, it DISABLED the ceiling (measured round 8: 12 removable,
    #    0 capped, rc=0, green SUMMARY — #3278's P3 shape shipped by a typo). A digit-shape check alone
    #    cannot catch it, because every character of it IS a digit.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_MAX=99999999999999999999 \
           bash "$owner" --root "$FB/root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$([ "$OUT_RC" = 2 ] && echo 0 || echo 1)" \
               "a 19+ digit REAP_AW_GITLESS_MAX is REFUSED (rc=$OUT_RC) — it cannot fit the shell's integer, so it would silently DISABLE the ceiling"
    case_check "$(grep -q 'REAP_AW_GITLESS_MAX' <<<"$OUT" && echo 0 || echo 1)" \
               "and that refusal names the seam rather than reading as 'unbounded'"
    return $((CASE_FAIL > 0))
}

# ── G: the safety gates this arm carries, re-asserted as regressions ─────────────────────────
case_g() { # <owner-script>
    local owner="$1" outside
    UNDER_TEST="$owner"
    newfixture g || { case_check 1 "fixture could not be built"; return 1; }
    local root="$FB/root"
    # G1 symlink: never followed, and its TARGET (outside the root) is never even a candidate.
    outside="$(mk_gitless "$FB" outside-target)"
    # a sentinel file, so the `--apply` survival row below proves the TARGET'S CONTENTS survived and not
    # merely that a directory of some name still exists.
    printf 'must survive\n' >"$outside/keep-me"
    age_path "$outside/keep-me" 400
    ln -s "$outside" "$root/a-link"
    # ⛔ AGE THE LINK, not only the target — see `age_link`. Ageing the target alone leaves the LINK young
    # (lstat), and the age floor then keeps it for an unrelated reason, masking both gates.
    age_path "$outside" 400
    age_link "$root/a-link" 400
    # G2 a primary checkout (`.git` is a DIRECTORY) is never a candidate.
    mkdir -p "$root/a-maincheckout/.git"
    age_path "$root/a-maincheckout" 400
    # G3 a nested `.git` inside a gitless tree belongs to a git arm.
    mkdir -p "$root/a-gitbelow/inner/.git"
    age_path "$root/a-gitbelow" 400
    # G4 a bare repo (`HEAD` + `objects/` + `refs/`, no `.git`) is a repository, not scratch.
    mkdir -p "$root/a-barerepo/objects" "$root/a-barerepo/refs"
    printf 'ref: refs/heads/main\n' >"$root/a-barerepo/HEAD"
    age_path "$root/a-barerepo" 400
    # G5 the keep list, compared on the canonical path.
    mk_gitless "$root" a-keeplist >/dev/null
    age_path "$root/a-keeplist" 400
    # G6 an AGED, unprotected gitless tree — the one thing that IS removable here.
    mk_gitless "$root" b-reapable >/dev/null
    age_path "$root/b-reapable" 400
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_KEEP="$root/a-keeplist" \
           bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$(grep -qF "KEPT   $root/a-link reason=symlink" <<<"$OUT" && echo 0 || echo 1)" \
               "a SYMLINK in the root is never followed (reason=symlink)"
    # ⛔ THIS ROW USED TO BE `[ -d "$outside" ]`, AND IT COULD NOT FAIL: that pass is a DRY RUN (no
    # `--apply`), so nothing there deletes anything and the target survived under every implementation,
    # every mutant and pre-#3278 code alike (review round 12, agent-infra#3442). What IS observable in a
    # dry run is the RECORD: the removal row prints `$canon` (`log_line "remove $canon"`), and `canon`
    # is `pwd -P` — so a followed symlink names the OUTSIDE target in its remove row. The survival half
    # is asserted separately, on the pass that actually DELETES (see the --apply run below).
    # ⛔ THIS IS THE BACKSTOP ROW, AND IT IS HONESTLY A BACKSTOP: TWO independent gates defend the
    # outside target (`-L`, and the `_lp_rel` containment re-check), so no SINGLE-line regression reddens
    # this row or the two below — either gate alone still keeps the tree out. `MUT_SYMLINK_OUTSIDE`
    # removes BOTH, which is what proves these rows can go RED (`remove <outside>` appears, and `--apply`
    # really deletes the target). `MUT_SYMLINK` alone reddens the `reason=symlink` row ABOVE, not these.
    case_check "$(grep -qF "remove $outside" <<<"$OUT" && echo 1 || echo 0)" \
               "and it is NEVER named as a removal candidate — following it would resolve to a path OUTSIDE the root"
    case_check "$(grep -qF "PRESERVED($root/a-maincheckout, main-checkout)" <<<"$OUT" && echo 0 || echo 1)" \
               "a primary checkout (.git is a DIRECTORY) is preserved BY NAME (preserved:main-checkout)"
    case_check "$(grep -qF "KEPT   $root/a-gitbelow reason=git-below" <<<"$OUT" && echo 0 || echo 1)" \
               "a tree with a .git INSIDE it is left to a git arm (reason=git-below)"
    case_check "$(grep -qF "PRESERVED($root/a-barerepo, bare-repo)" <<<"$OUT" && echo 0 || echo 1)" \
               "a BARE repo is a repository, not scratch (preserved:bare-repo)"
    case_check "$(grep -qF "PRESERVED($root/a-keeplist, keep-list)" <<<"$OUT" && echo 0 || echo 1)" \
               "a keep-listed tree is preserved BY NAME (preserved:keep-list)"
    case_check "$(grep -qF "remove $root/b-reapable" <<<"$OUT" && echo 0 || echo 1)" \
               "the one aged, unprotected tree IS a candidate (these gates are not a blanket refusal)"
    case_check "$([ -d "$root/b-reapable" ] && echo 0 || echo 1)" \
               "and with NO mode flag the pass was a DRY RUN — nothing was removed"
    # ── G1b THE SURVIVAL HALF, ON A PASS THAT REALLY DELETES ───────────────────────────────────────
    # Everything above is a dry run, so nothing there can prove a directory is protected from deletion.
    # This is the arm that DELETES: the symlink's OUTSIDE target must still exist afterwards, and — the
    # non-vacuity half — the aged unprotected tree in the SAME pass must be gone, proving the `rm -rf`
    # really ran. Without that second row a crash before any deletion would satisfy the first.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_KEEP="$root/a-keeplist" \
           bash "$owner" --root "$root" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the ARMED pass exits 0 (rc=$OUT_RC)"
    case_check "$([ -d "$outside" ] && [ -f "$outside/keep-me" ] && echo 0 || echo 1)" \
               "the directory the symlink points to, OUTSIDE the root, is UNTOUCHED after --apply — its contents included"
    # ⛔ NON-VACUITY: `--apply` really deleted something in this same pass. A pass that removed nothing
    # would make the row above true for the trivial reason.
    case_check "$([ -e "$root/b-reapable" ] && echo 1 || echo 0)" \
               "and the aged unprotected tree in the SAME pass WAS removed, so the row above is not trivially true"
    # G7 --include-gitless is still OPT-IN: every existing caller keeps its exact behaviour.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" 2>&1)"; OUT_RC=$?
    case_check "$(grep -q 'reason=not-a-worktree (no .git; --include-gitless is off)' <<<"$OUT" && echo 0 || echo 1)" \
               "without --include-gitless the whole arm is OFF"
    # G8 the home/state guard — the one gate whose absence was MEASURED to be catastrophic (a
    #    non-canonical `--root /tmp/` spelling reaped `/tmp//cell-home`, ~9.8 GB of `.pi`/`.venvs`).
    #    The guard loops THREE references — `${HOME}`, `${CELL_HOME}`, `${REAP_AW_STATE_DIR}` — and a
    #    cell runs `CELL_HOME=/tmp/cell-home` with `HOME=/home/cmux`, i.e. the two are DIFFERENT
    #    directories, so one fixture can only ever exercise one of them. Each reference therefore gets
    #    its own invocation, with the other two pointed away: a case that only ever sets `HOME` would
    #    stay green if `${CELL_HOME}` were deleted from the loop (review of #3278 round 2).
    for _gref in home cellhome statedir; do mk_gitless "$root" "a-$_gref" >/dev/null; age_path "$root/a-$_gref" 400; done
    OUT="$(HOME="$root/a-home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$(grep -qF "PRESERVED($root/a-home, home-or-state)" <<<"$OUT" && echo 0 || echo 1)" \
               "HOME (the reference, NOT CELL_HOME) is never a candidate, even AGED and inside the root (preserved:home-or-state)"
    case_check "$(grep -q '^remove .*a-home' <<<"$OUT" && echo 1 || echo 0)" \
               "and it is not reported removable either"
    OUT="$(HOME="$FB/home" CELL_HOME="$root/a-cellhome" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$(grep -qF "PRESERVED($root/a-cellhome, home-or-state)" <<<"$OUT" && echo 0 || echo 1)" \
               "and so is CELL_HOME — a SEPARATE reference from HOME on a real cell (preserved:home-or-state)"
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$root/a-statedir" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$(grep -qF "PRESERVED($root/a-statedir, home-or-state)" <<<"$OUT" && echo 0 || echo 1)" \
               "and the pass's own STATE DIR (the third reference of the same guard)"
    # G9 the FALLBACK itself — `CELL_HOME` unset AND empty is the systemd unit's shape (measured in
    #    #3278: the unit renders `Environment=HOME=/home/cmux`, a real directory, so
    #    `disk-reaper-run.sh`'s fallback never substituted). `REAP_AW_CELL_HOME_DEFAULT` points the
    #    fallback at a fixture because a fixture cannot live at `/tmp/cell-home`; WITHOUT it this
    #    reference had no behavioural test, and reverting the loop to a raw `${CELL_HOME:-}` kept every
    #    case green while the real cell home became reapable (review round 7, measured).
    mk_gitless "$root" a-fallback >/dev/null; age_path "$root/a-fallback" 400
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_CELL_HOME_DEFAULT="$root/a-fallback" \
           REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    case_check "$(grep -qF "PRESERVED($root/a-fallback, home-or-state)" <<<"$OUT" && echo 0 || echo 1)" \
               "the guard's FALLBACK protects a cell home when nothing exports CELL_HOME (the unit's shape)"
    return $((CASE_FAIL > 0))
}

# ── H: the LINKED arm's TIME bound — checked BEFORE the census, for BOTH arms ────────────────
# `budget_spent` sits above the census for both arms; the body calls that "the only change to the linked
# arm's order". It is observable ONLY on a pass that has already spent its budget (`reason=budget`
# instead of the `reason=young` / `reason=live-cwd` the old order reported), and NO other suite can see
# it: `disk-reaper.test.sh` drives this delegate through a `/nonexistent` stub (`:2931`), and every
# other case in this file builds GITLESS trees (review of #3278 round 4, P2).
case_h() { # <owner-script>
    local owner="$1"
    UNDER_TEST="$owner"
    newfixture h || { case_check 1 "fixture could not be built"; return 1; }
    # `.git` is a FILE ⇒ a LINKED worktree, so the gitless arm never sees it and the linked arm owns it.
    # ⛔ THE FIXTURE IS YOUNG **AND HELD**, and the HOLDER — not the age — is what makes the two orders
    # disagree. Under the fixed order the bound fires before anything else and the tree reports `budget`;
    # under the pre-#3278 order the CENSUS runs first, finds the live pid planted below, and reports
    # `live-cwd`. NEITHER order can reach `reason=young` here while that holder is present, so
    # `reason=young` is unreachable for the CENSUS's reason, not an age reason (the mtime is deliberately
    # 0, i.e. YOUNG — `age_path … 0`; the tree is never aged into the floor).
    # ⛔ DO NOT DELETE THE HOLDER to "simplify": with nothing holding the tree a census-first order finds
    # nobody and the bound fires anyway, so `reason=budget` holds under BOTH orders and
    # `MUT_CENSUS_FIRST` survives the whole suite (measured — review round 7).
    mkdir -p "$FB/root/a-linked"
    printf 'gitdir: %s\n' "$FB/gitdir" >"$FB/root/a-linked/.git"
    age_path "$FB/root/a-linked" 0
    # ⛔ AND THE CENSUS MUST BE ABLE TO ANSWER "HELD", or this case cannot tell bound-before-CENSUS from
    # bound-before-age-floor. With nothing holding the tree, a census run FIRST finds nobody and the
    # budget check then fires anyway, so `reason=budget` holds under BOTH orders — a mutant that moves
    # the bound below the census survived the whole suite (review round 7, measured). A pid whose cwd IS
    # the tree makes the two orders disagree: census-first reports `live-cwd`, bound-first reports
    # `budget`. No `cmdline`: an argv token would take the `argv-named` branch first and re-hide it.
    mkdir -p "$FB/proc/12"
    ln -s "$FB/root/a-linked" "$FB/proc/12/cwd"
    ln -s / "$FB/proc/12/exe"
    # ⛔ BUDGET=0, NOT A SLEEP: the deadline is the pass's own start, so the bound is already spent when
    # the first candidate arrives. Nothing here reads the wall clock, so the case cannot flake.
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_BUDGET_SECONDS=0 \
           bash "$owner" --root "$FB/root" --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" \
               "a spent-budget pass over a LINKED worktree exits 0 (rc=$OUT_RC)"
    case_check "$(grep -qF "KEPT   $FB/root/a-linked reason=budget" <<<"$OUT" && echo 0 || echo 1)" \
               "the LINKED arm stops on the TIME bound (reason=budget)"
    # ⛔ REMOVED at review round 10 (agent-infra#3442 rule 3): `and NOT on the age floor (no
    # reason=young)`. The fixture's tree is YOUNG **and HELD**, and `reason=young` is unreachable because
    # the CENSUS reports `live-cwd` when it runs first while the bound reports `budget` when it does not —
    # the HOLDER is what makes the two orders disagree, never the age (see the fixture comment above). It
    # was MEASURED GREEN under all eight shipped mutants, four probes and pre-#3278 code: it claimed an
    # ordering it could not observe. The ordering is proven by the next assertion instead, which is
    # falsifiable because the holder is present.
    # ⛔ THE ORDER ITSELF: the tree IS held by a live pid, so a census that ran first would have reported
    #    the witness. `budget` with the holder present is what proves the bound went FIRST.
    case_check "$(grep -q 'reason=live-cwd' <<<"$OUT" && echo 1 || echo 0)" \
               "and the CENSUS never ran: the pid holding this tree is not reported (no reason=live-cwd)"
    # ⛔ REMOVED at review round 10 (agent-infra#3442 rule 3): `the bound is REAL in --apply: the linked
    # worktree is still there`. This fixture REQUIRES a live holder (it is what makes the census
    # observable), and that holder preserves the tree under every order — so the assertion stayed GREEN
    # under `MUT_CENSUS_FIRST`, `MUT_LINKED_BUDGET` and both budget probes, i.e. it could not tell a
    # working bound from an absent one. The tree's survival is still covered, as a gate rather than as a
    # bound: case G asserts the live-pid preservation directly for the gitless arm.
    case_check "$(grep -q 'budget=0s' <<<"$OUT" && echo 0 || echo 1)" \
               "the SUMMARY states the bound it ran under (budget=0s)"
    return $((CASE_FAIL > 0))
}

# ── I: an EXHAUSTED ceiling short-circuits the SCAN, not just the census ──────────
# Round 11 measured the P1 this case exists for: with the refusal downstream of the eligibility scan, a
# capped pass still paid ~6 forks per entry (`git_below`'s two-level walk, `lp_canon`, the home-or-state
# loop, the keep list, `pinned`) to print rows that say `gitless-cap` either way. On a 300-entry fixture
# with the census isolated that was 8.98 s versus 0.60 s on `2c18ff89a`, for a byte-identical record.
# ⛔ COST IS NOT DIRECTLY ASSERTABLE without a wall-clock assertion (flaky by construction), so the case
# asserts the only thing that is OBSERVABLE and attributable: past the ceiling the arm does not LOOK.
# The discriminating fixture is a tree the scan would classify DIFFERENTLY — a nested `.git` (which the
# scan reports as `reason=git-below`, i.e. "a git arm owns this") — placed after the ceiling is spent.
# The O(1) refusal reports `gitless-cap`; a refusal that ran after the scan reports `git-below`.
case_i() { # <owner-script>
    local owner="$1" root n
    UNDER_TEST="$owner"
    newfixture i || { case_check 1 "fixture could not be built"; return 1; }
    root="$FB/root"
    # ten AGED trees spend the default ceiling of 10 …
    for n in 01 02 03 04 05 06 07 08 09 10; do
        mk_gitless "$root" "a$n-aged" >/dev/null
        age_path "$root/a$n-aged" 400
    done
    # … and this one sorts LAST, so it is only ever reached with the ceiling already exhausted.
    mkdir -p "$root/z-gitbelow/inner/.git"
    age_path "$root/z-gitbelow" 400
    pass "$FB" --include-gitless
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$OUT_RC)"
    case_check "$(grep -qF "KEPT   $root/z-gitbelow reason=gitless-cap" <<<"$OUT" && echo 0 || echo 1)" \
               "past the ceiling the row names the CEILING — this arm did not look at the tree"
    # ⛔ THE NON-VACUITY ASSERTION. `git-below` here would mean the scan ran for a tree the ceiling had
    # already refused: the exact cost regression this case exists to prevent.
    case_check "$(grep -q 'reason=git-below' <<<"$OUT" && echo 1 || echo 0)" \
               "and the SCAN never ran for it (no reason=git-below) — the refusal is O(1)"
    case_check "$(grep -q '^SUMMARY .*candidates=10 reaped=0 kept=1 ' <<<"$OUT" && echo 0 || echo 1)" \
               "the ceiling still classifies exactly ten, and the eleventh is a keep (candidates=10 kept=1)"
    return $((CASE_FAIL > 0))
}

# ── J: the budget gates the REMOVAL, not only the census ─────────────────────────────────
# The gate above `toctou_preserve`/`remove_*` is what stops a 20–60 s `rm -rf` from starting after the
# census consumed the budget (the census measures 3.6 s + 8.1 s per candidate on a loaded box). Every
# other case here reaches the PRE-census gate first (BUDGET=0, or an over-budget pass), so deleting the
# second gate left all 20 cases green (review round 11, measured) — it was a documented guard with a
# surviving mutant. This case makes the budget expire in the ONE window where the second gate matters:
# a census that costs two seconds under a one-second budget, so the pre-census gate is passed and the
# pre-removal gate is spent.
case_j() { # <owner-script>
    local owner="$1" root
    UNDER_TEST="$owner"
    newfixture j || { case_check 1 "fixture could not be built"; return 1; }
    root="$FB/root"
    mk_gitless "$root" a-aged >/dev/null
    age_path "$root/a-aged" 400
    slow_held "$FB/slow-lib.sh" "$LIVE_LIB" || { case_check 1 "the slow census library could not be written"; return 1; }
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_LIVE_PATHS="$FB/slow-lib.sh" REAP_AW_BUDGET_SECONDS=1 \
           bash "$owner" --root "$root" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "a budget spent BY THE CENSUS still exits 0 (rc=$OUT_RC)"
    # ⛔ THE TWO SITES SAY DIFFERENT THINGS on purpose — `unprocessed trees` is the pre-census gate,
    # `unprocessed worktrees` is the one above the destructive call. Asserting the second string is what
    # makes the catch attributable: with only the first gate present, this row cannot be produced here.
    case_check "$(grep -q 'unprocessed worktrees are PRESERVED' <<<"$OUT" && echo 0 || echo 1)" \
               "the gate ABOVE THE REMOVAL fired (the row names unprocessed worktrees)"
    case_check "$(grep -q 'unprocessed trees are PRESERVED' <<<"$OUT" && echo 1 || echo 0)" \
               "and it was NOT the pre-census gate — that one was still affordable when the tree arrived"
    case_check "$([ -d "$root/a-aged" ] && echo 0 || echo 1)" \
               "the aged tree is STILL THERE: a census that ate the budget must not be followed by an rm -rf"
    # ⛔ THE RECORD, which varies independently of the row text: the tree reached CANDIDACY (the census
    # ran for it) and was not reaped. With the gate deleted the same pass reports reaped=1 and the tree
    # is gone.
    case_check "$(grep -q '^SUMMARY .*candidates=1 reaped=0 ' <<<"$OUT" && echo 0 || echo 1)" \
               "the record says it reached candidacy and was NOT reaped (candidates=1 reaped=0)"
    return $((CASE_FAIL > 0))
}

# ── K: the ceiling AND the time bound are PER ROOT ─────────────────────────────────────
# Four places state the scoping (the script header twice, `docs/ops/disk-reaper.md:709`,
# `docs/ops/disk-consumers.md`), and with one root it is unfalsifiable: hoisting either counter to pass
# scope changed no shipped assertion (review round 11, measured). Each half gets a fixture that makes
# the two scopings disagree.
case_k() { # <owner-script>
    local owner="$1" n r1 r2
    UNDER_TEST="$owner"
    newfixture k || { case_check 1 "fixture could not be built"; return 1; }
    r1="$FB/root"; r2="$FB/root2"
    for n in 01 02 03 04 05 06 07 08 09 10 11 12; do
        mk_gitless "$r1" "a$n-aged" >/dev/null; age_path "$r1/a$n-aged" 400
        mk_gitless "$r2" "a$n-aged" >/dev/null; age_path "$r2/a$n-aged" 400
    done
    pass_roots "$FB" "$r1:$r2" --include-gitless
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    # (a) THE CEILING IS PER ROOT: two roots × 10 = 20 aged candidates, and two remainders of 2 trees.
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "a two-root pass exits 0 (rc=$OUT_RC)"
    case_check "$([ "$(grep -c '^remove ' <<<"$OUT")" = 20 ] && echo 0 || echo 1)" \
               "each root gets its OWN ceiling of ten (got $(grep -c '^remove ' <<<"$OUT") removable, expected 20)"
    case_check "$([ "$(grep -c 'reason=gitless-cap' <<<"$OUT")" = 4 ] && echo 0 || echo 1)" \
               "and each root's remainder is capped separately (got $(grep -c 'reason=gitless-cap' <<<"$OUT") capped, expected 4 = 2 + 2)"
    # (b) THE TIME BOUND IS PER ROOT. Two roots, one aged tree each, a one-second budget and a census
    #     that costs two: under PER-ROOT deadlines both roots spend their own budget on their own census
    #     and BOTH report the gate above the removal; under ONE pass-wide deadline the second root's
    #     first candidate is already over budget and stops at the PRE-census gate instead.
    r1="$FB/root3"; r2="$FB/root4"
    mkdir -p "$r1" "$r2"
    mk_gitless "$r1" a-aged >/dev/null; age_path "$r1/a-aged" 400
    mk_gitless "$r2" a-aged >/dev/null; age_path "$r2/a-aged" 400
    slow_held "$FB/slow-lib.sh" "$LIVE_LIB" || { case_check 1 "the slow census library could not be written"; return 1; }
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_LIVE_PATHS="$FB/slow-lib.sh" REAP_AW_BUDGET_SECONDS=1 \
           bash "$owner" --root "$r1" --root "$r2" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "the two-root budget pass exits 0 (rc=$OUT_RC)"
    case_check "$([ "$(grep -c 'unprocessed worktrees are PRESERVED' <<<"$OUT")" = 2 ] && echo 0 || echo 1)" \
               "BOTH roots spent their OWN budget on their OWN census (got $(grep -c 'unprocessed worktrees are PRESERVED' <<<"$OUT") of 2 — one pass-wide deadline would stop the second root's first candidate before its census)"
    case_check "$([ -d "$r1/a-aged" ] && [ -d "$r2/a-aged" ] && echo 0 || echo 1)" \
               "and neither aged tree was removed"
    return $((CASE_FAIL > 0))
}

# ── L: a directory this pass does NOT OWN is preserved, never attempted, never failed (#4907) ──
# THE MEASURED DEFECT: on macOS /private/tmp (sticky, owned by root) the hourly pass logged
# `REMOVAL FAILED /private/tmp/Centauri age=1853m` (uid=0, mode 0777) and exited 4 every hour.
# POSIX unlink(2): with S_ISVTX on the containing directory a non-owner can never unlink a foreign
# entry whatever its mode — so the old `chmod -R` + `rm -rf` could only destroy the user-owned
# children of a 0777 foreign tree and then fail the rmdir (measured 2026-12-22). L1–L3 use the
# preserve-only seam (`REAP_AW_TEST_NOT_OWNED`, any single-user box); L4 uses a REAL chown'ed
# fixture where privilege exists and exercises `[ -O ]` itself.
case_l() { # <owner-script>
    local owner="$1" root seam
    UNDER_TEST="$owner"
    # ── L1 (seam): every entry is AGED, so only the ownership gate can preserve the foreign ones ──
    newfixture l || { case_check 1 "fixture could not be built"; return 1; }
    root="$FB/root"
    mk_gitless "$root" a-foreign >/dev/null
    printf 'user data\n' >"$root/a-foreign/child-user-file"
    mkdir -p "$root/b-foreign-linked"
    printf 'gitdir: %s\n' "$FB/no-such-gitdir/.git/worktrees/x" >"$root/b-foreign-linked/.git"
    printf 'linked content\n' >"$root/b-foreign-linked/keep-me"
    mkdir -p "$root/c-foreign-gitbelow/inner/.git"
    mk_gitless "$root" d-owned >/dev/null
    printf 'owned content\n' >"$root/d-owned/content.txt"
    age_path "$root/a-foreign/child-user-file" 400
    age_path "$root/d-owned/content.txt" 400
    age_path "$root/a-foreign" 400
    age_path "$root/b-foreign-linked" 400
    age_path "$root/c-foreign-gitbelow" 400
    age_path "$root/d-owned" 400
    seam="$root/a-foreign:$root/b-foreign-linked:$root/c-foreign-gitbelow"
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_TEST_NOT_OWNED="$seam" \
           bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "L1 the dry-run pass exits 0 (rc=$OUT_RC)"
    case_check "$(grep -qF "KEPT   $root/a-foreign reason=not-owned" <<<"$OUT" && echo 0 || echo 1)" \
               "L1 a foreign gitless tree is KEPT BY NAME as not-owned (reason=not-owned)"
    case_check "$(grep -qF "KEPT   $root/b-foreign-linked reason=not-owned" <<<"$OUT" && echo 0 || echo 1)" \
               "L1 a foreign LINKED worktree (.git file) is KEPT BY NAME too — the gate covers both arms"
    case_check "$(grep -qF "KEPT   $root/c-foreign-gitbelow reason=not-owned" <<<"$OUT" && echo 0 || echo 1)" \
               "L1 a foreign tree with a nested .git says not-owned, NOT git-below (the gate precedes git_below)"
    case_check "$(grep -q 'reason=git-below' <<<"$OUT" && echo 1 || echo 0)" \
               "L1 git_below never ran on the foreign tree (no reason=git-below)"
    case_check "$(grep -qF "remove $root/a-foreign" <<<"$OUT" && echo 1 || echo 0)" \
               "L1 a foreign tree is never advertised as removable in dry-run"
    case_check "$(grep -qF "remove $root/b-foreign-linked" <<<"$OUT" && echo 1 || echo 0)" \
               "L1 nor is the foreign linked worktree"
    case_check "$(grep -qF "remove $root/d-owned" <<<"$OUT" && echo 0 || echo 1)" \
               "L1 the aged OWNED sibling IS a candidate (non-vacuity)"
    case_check "$(grep -q '^SUMMARY .*failed=0 not_owned=3 ' <<<"$OUT" && echo 0 || echo 1)" \
               "L1 the dry-run SUMMARY reports not_owned=3 and failed=0"
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_TEST_NOT_OWNED="$seam" \
           bash "$owner" --root "$root" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "L1 the armed pass exits 0 with foreign entries present (rc=$OUT_RC)"
    case_check "$([ -d "$root/a-foreign" ] && [ -f "$root/a-foreign/child-user-file" ] && echo 0 || echo 1)" \
               "L1 --apply leaves the foreign gitless tree AND its child content untouched"
    case_check "$([ -d "$root/b-foreign-linked" ] && [ -f "$root/b-foreign-linked/keep-me" ] && echo 0 || echo 1)" \
               "L1 --apply leaves the foreign linked worktree untouched"
    case_check "$([ -d "$root/c-foreign-gitbelow" ] && echo 0 || echo 1)" \
               "L1 --apply leaves the foreign nested-git tree untouched"
    case_check "$([ ! -e "$root/d-owned" ] && echo 0 || echo 1)" \
               "L1 --apply reaped the aged owned sibling (non-vacuity)"
    case_check "$(grep -q '^SUMMARY .*reaped=1 kept=3 failed=0 not_owned=3 ' <<<"$OUT" && echo 0 || echo 1)" \
               "L1 the record credits 1 reap, 3 keeps, 0 failures and not_owned=3"
    case_check "$(grep -q 'REMOVAL FAILED' <<<"$OUT" && echo 1 || echo 0)" \
               "L1 no REMOVAL FAILED row was printed for a foreign directory"
    case_check "$(grep -q 'REMOVAL FAILED' "$FB/state/log" && echo 1 || echo 0)" \
               "L1 and the persistent pass log carries no REMOVAL FAILED either"
    # ── L2: ownership costs NO gitless ceiling unit, in either sort order (both entries AGED) ────
    newfixture l2 || { case_check 1 "l2 fixture could not be built"; return 1; }
    root="$FB/root"
    mk_gitless "$root" a-foreign-before >/dev/null
    mk_gitless "$root" b-owned >/dev/null
    mk_gitless "$root" z-foreign-after >/dev/null
    age_path "$root/a-foreign-before" 400; age_path "$root/b-owned" 400; age_path "$root/z-foreign-after" 400
    OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" REAP_AW_GITLESS_MAX=1 \
           REAP_AW_TEST_NOT_OWNED="$root/a-foreign-before:$root/z-foreign-after" \
           bash "$owner" --root "$root" --include-gitless 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "L2 the GITLESS_MAX=1 pass exits 0 (rc=$OUT_RC)"
    case_check "$(grep -qF "remove $root/b-owned" <<<"$OUT" && echo 0 || echo 1)" \
               "L2 with GITLESS_MAX=1 the owned tree is still classified — a foreign entry costs no ceiling unit"
    case_check "$(grep -q 'reason=gitless-cap' <<<"$OUT" && echo 1 || echo 0)" \
               "L2 and no entry is refused by the ceiling (order-independent)"
    case_check "$([ "$(grep -c 'reason=not-owned' <<<"$OUT")" = 2 ] && echo 0 || echo 1)" \
               "L2 both foreign entries are reported not-owned (one before and one after the owned tree)"
    # ── L3: the ownership guard does not swallow a REAL removal failure (positive control) ───────
    # ⛔ THE FAILURE IS INDUCED UID-INDEPENDENTLY. `chmod 555 "$root"` rests on directory write
    # permission denying removal — a NON-ROOT property (root's CAP_DAC_OVERRIDE bypasses it), so on a
    # uid-0 host (the fleet's container cells) the removal succeeded and the case false-REDDED while
    # its mutant passed BECAUSE the case was already red (agent-infra#3442 inverted mutation; the
    # same trap reap-runner-cache.test.sh measures). `gb rm` resolves through PATH, so an `rm` that
    # fails only for THIS fixture delegating everything else to the real rm makes every uid see the
    # same removal failure.
    newfixture l3 || { case_check 1 "l3 fixture could not be built"; return 1; }
    root="$FB/root"
    mkdir -p "$FB/bin" "$FB/tmp"
    REAL_RM="$(command -v rm)"
    printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *"/a-owned") exit 1 ;; esac; done\nexec "%s" "$@"\n' "$REAL_RM" >"$FB/bin/rm"
    chmod +x "$FB/bin/rm"
    mk_gitless "$root" a-owned >/dev/null
    age_path "$root/a-owned" 400
    chmod 0555 "$root/a-owned" || return 1
    OUT="$(PATH="$FB/bin:$PATH" TMPDIR="$FB/tmp" HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
           REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless --apply 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$([ "$OUT_RC" = 4 ] && echo 0 || echo 1)" "L3 an unremovable OWNED tree still exits 4 (rc=$OUT_RC)"
    case_check "$(grep -qF "ERR    $root/a-owned reason=remove-failed" <<<"$OUT" && echo 0 || echo 1)" \
               "L3 and names reason=remove-failed for it"
    case_check "$(grep -q '^SUMMARY .*failed=1 not_owned=0 ' <<<"$OUT" && echo 0 || echo 1)" \
               "L3 failed=1 stays a removal failure; not_owned=0 (the two are distinct)"
    case_check "$(grep -q 'REMOVAL FAILED' "$FB/state/log" && echo 0 || echo 1)" \
               "L3 the real failure still reaches the REMOVAL FAILED ledger"
    original_mode "$root/a-owned"
    case_check "$?" "L3 a failed rm restores the surviving directory mode"
    # ── L4 (real ownership): NO seam — a chown'ed fixture exercises `[ -O ]` itself ──────────────
    if [ -z "$FOREIGN_MECH" ]; then
        printf '     ⏭️  note L4: not uid 0 and no passwordless sudo — the REAL foreign-owner arm is NOT asserted here (L1-L3 carry the preserve branch)\n'
    else
        newfixture l4 || { case_check 1 "l4 fixture could not be built"; return 1; }
        root="$FB/root"
        mkdir -p "$root/ForeignDir"
        printf 'user data\n' >"$root/ForeignDir/child-user-file"
        mkdir -p "$root/OwnedDir"
        printf 'owned data\n' >"$root/OwnedDir/owned-file"
        local foreign_uid=0
        [ "$(id -u)" = 0 ] && foreign_uid=65534
        as_priv chown root:root "$root" || { case_check 1 "l4 chown root failed"; return 1; }
        as_priv chown "$foreign_uid" "$root/ForeignDir" || { case_check 1 "l4 chown foreign failed"; return 1; }
        as_priv chmod 1777 "$root"; as_priv chmod 0777 "$root/ForeignDir"
        priv_age "$root/ForeignDir" 400
        priv_age "$root/OwnedDir" 400
        priv_age "$root/ForeignDir/child-user-file" 400
        priv_age "$root/OwnedDir/owned-file" 400
        OUT="$(HOME="$FB/home" CELL_HOME="" REAP_AW_STATE_DIR="$FB/state" REAP_AW_LOG="$FB/state/log" \
               REAP_AW_PROC_ROOT="$FB/proc" bash "$owner" --root "$root" --include-gitless --apply 2>&1)"; OUT_RC=$?
        [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
        case_check "$([ "$OUT_RC" = 0 ] && echo 0 || echo 1)" "L4 the armed pass exits 0 with a REAL foreign-owned tree (rc=$OUT_RC)"
        case_check "$([ -d "$root/ForeignDir" ] && [ -f "$root/ForeignDir/child-user-file" ] && echo 0 || echo 1)" \
                   "L4 the REAL foreign-owned tree AND its user-owned child survive (the measured partial-destruction hazard)"
        case_check "$(grep -qF "KEPT   $root/ForeignDir reason=not-owned (owner uid=$foreign_uid," <<<"$OUT" && echo 0 || echo 1)" \
                   "L4 the row names the REAL foreign owner uid ($foreign_uid) read through stat"
        case_check "$(grep -q '^SUMMARY .*reaped=1 kept=1 failed=0 not_owned=1 ' <<<"$OUT" && echo 0 || echo 1)" \
                   "L4 the owned sibling was reaped and the foreign one counted not_owned=1, failed=0"
    fi
    return $((CASE_FAIL > 0))
}

# ── the suite ────────────────────────────────────────────────────────────────────────────────────────────────
printf '\nreap-abandoned-worktrees.test.sh — the gitless BOUND (#3278)\n\n'

case_scratch() {
    local root path
    UNDER_TEST="$1"
    newfixture scratch || return 1
    root="$FB/root"
    mkdir -p "$root/a-copy/.hidden" "$root/b-179" "$root/c-180" "$root/d-181" "$root/e-old/readonly" \
        "$root/actions-runner-2" "$root/pool/slot/_work" "$root/custom" "$root/repo/.hidden/x/y/.git"
    printf 'fresh\n' >"$root/a-copy/.hidden/output"
    mkdir "$root/mounted" "$root/venv"; touch "$root/venv/pyvenv.cfg"
    age_path "$root/venv/pyvenv.cfg" 400
    printf '2 1 0:1 / %s rw - tmpfs tmpfs rw\n' "$root/mounted" >>"$FB/proc/self/mountinfo"
    touch "$root/e-old/sibling" "$root/e-old/readonly/file"
    for path in "$root/e-old/sibling" "$root/e-old/readonly/file" "$root/e-old/readonly"; do age_path "$path" 400; done
    chmod 0555 "$root/e-old/readonly" || return 1
    for path in "$root"/* "$root/a-copy/.hidden" "$root/pool/slot" "$root/pool/slot/_work" \
                "$root/repo/.hidden" "$root/repo/.hidden/x" "$root/repo/.hidden/x/y" "$root/repo/.hidden/x/y/.git"; do
        age_path "$path" 400
    done
    age_path "$root/b-179" 179
    age_path "$root/c-180" 180
    age_path "$root/d-181" 181
    RUNNER_ROOT="$root/custom" REAP_AW_GITLESS_KEEP="$root/unrelated" pass "$FB" --include-gitless --apply
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$OUT_RC" "the gitless pass succeeds"
    [ -f "$root/a-copy/.hidden/output" ] && grep -qF "$root/a-copy reason=young" <<<"$OUT"
    case_check "$?" "a recent hidden descendant protects an old parent"
    [ -d "$root/b-179" ] && [ ! -e "$root/c-180" ] && [ ! -e "$root/d-181" ]
    case_check "$?" "default floor keeps 179 minutes and admits 180 and 181"
    [ ! -e "$root/e-old" ] && grep -qF "REAPED $root/e-old how=rm-gitless(chmod)" <<<"$OUT"
    case_check "$?" "an old mixed writable and read-only tree is fully removed"
    [ -d "$root/actions-runner-2" ] && [ -d "$root/pool/slot/_work" ] && [ -d "$root/custom" ]
    case_check "$?" "flat, pooled and configured runner roots survive a custom keep list"
    [ -d "$root/repo/.hidden/x/y/.git" ]
    case_check "$?" "hidden deep checkouts are never scratch"
    [ -d "$root/mounted" ] && [ -f "$root/venv/pyvenv.cfg" ] && grep -q 'reason=mount' <<<"$OUT"
    case_check "$?" "mounts and virtualenv roots are preserved"
    return $((CASE_FAIL > 0))
}

case_holders() {
    local root path
    newfixture holders || return 1
    root="$FB/root"
    mkdir -p "$root/cwd/sub" "$root/fd only" "$root/fd only-copy"
    printf 'held\n' >"$root/fd only/open"
    for path in "$root"/* "$root/cwd/sub" "$root/fd only/open"; do age_path "$path" 400; done
    # Expose the real holder's kernel links in an otherwise controlled census. Neither
    # candidate is an argv element, and the similarly named sibling must be reaped.
    OUT="$(HOME="$FB/home" REAP_AW_STATE_DIR="$FB/state" REAP_AW_PROC_ROOT="$FB/proc" \
        bash -c '
            cd "$1/root/cwd/sub" && exec 9<"$1/root/fd only/open" || exit 1
            if [ -d "/proc/$$/fd" ]; then
                ln -s "/proc/$$" "$1/proc/$$" || exit 1
            else
                unlink "$1/proc/11/cwd" && ln -s "$PWD" "$1/proc/11/cwd" || exit 1
                ln -s "$1/root/fd only/open" "$1/proc/11/fd/9" || exit 1
            fi
            exec bash "$2" --root "$1/root" --include-gitless --apply
        ' holder "$FB" "$1" 2>&1)"; OUT_RC=$?
    [ -n "${AW_DEBUG:-}" ] && printf '%s\n' "$OUT" >&2
    case_check "$OUT_RC" "the pass can inspect the live holder"
    [ -d "$root/cwd/sub" ] && grep -qF "$root/cwd reason=live-cwd" <<<"$OUT"
    case_check "$?" "a live process in a subdirectory protects its tree"
    [ -f "$root/fd only/open" ] && grep -qF "$root/fd only reason=live-fd" <<<"$OUT"
    case_check "$?" "an open descriptor alone protects its tree"
    [ ! -e "$root/fd only-copy" ]
    case_check "$?" "a common prefix does not protect the abandoned sibling"
    return $((CASE_FAIL > 0))
}

case_unknown() {
    UNDER_TEST="$1"
    newfixture unknown || return 1
    mkdir "$FB/root/old"; age_path "$FB/root/old" 400
    mkdir -p "$FB/proc/12/task/12"
    sed 's/^11 /12 /' "$FB/proc/11/stat" >"$FB/proc/12/stat"
    ln -s / "$FB/proc/12/cwd"; ln -s / "$FB/proc/12/exe"
    : >"$FB/proc/12/cmdline"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$FB/root/old" ] && grep -q 'reason=census-unreadable' <<<"$OUT" &&
        grep -q 'SUMMARY .*census=unreadable' <<<"$OUT"
    case_check "$?" "a missing fd table for one visible pid invalidates the clearance"
    mkdir -p "$FB/root/old"; age_path "$FB/root/old" 400
    REAP_AW_PROC_ROOT="$FB/missing" HOME="$FB/home" REAP_AW_STATE_DIR="$FB/state" \
        bash "$1" --root "$FB/root" --include-gitless --apply >/dev/null 2>&1
    [ "$?" = 3 ] && [ -d "$FB/root/old" ]
    case_check "$?" "an unavailable process table preserves everything"
    mkdir "$FB/proc/12/fd" "$FB/bin"
    printf '#!/bin/sh\necho 1\nexit 1\n' >"$FB/bin/stat"; chmod +x "$FB/bin/stat"
    PATH="$FB/bin:$PATH" pass "$FB" --include-gitless --apply
    [ -d "$FB/root/old" ] && grep -q 'reason=no-mtime' <<<"$OUT"
    case_check "$?" "unknown age is never old"
    return $((CASE_FAIL > 0))
}

case_recheck() {
    local path
    UNDER_TEST="$1"
    newfixture recheck || return 1
    for path in "$FB/root/entered" "$FB/root/changed"; do
        mkdir "$path" && touch "$path/file" || return 1
        age_path "$path/file" 400; age_path "$path" 400
    done
    # Inject only after the initial classification, during the fresh census.
    printf '. "%s"\n' "$LIVE_LIB" >"$FB/recheck.sh"
    cat >>"$FB/recheck.sh" <<'LIB'
lp_path_held() {
    if [ "$1" != "$CENSUS" ]; then
        case "$2" in
            */entered) ln -s "$2/file" "$LP_PROC_ROOT/11/fd/8" ;;
            */changed) printf 'new\n' >"$2/file" ;;
        esac
    fi
    return 1
}
LIB
    REAP_AW_LIVE_PATHS="$FB/recheck.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -f "$FB/root/entered/file" ] && grep -q 'reason=toctou (live-fd)' <<<"$OUT"
    case_check "$?" "a newly opened descriptor stops removal"
    [ -s "$FB/root/changed/file" ] && grep -q 'reason=toctou (young)' <<<"$OUT"
    case_check "$?" "writing an existing file after classification stops removal"

    newfixture prep || return 1
    path="$FB/root/readonly"
    mkdir "$path" && touch "$path/file" || return 1
    age_path "$path/file" 400; age_path "$path" 400
    chmod 0555 "$path" || return 1
    # The fresh argv census sources the library after permission preparation.
    printf '. "%s"\n' "$LIVE_LIB" >"$FB/late.sh"
    cat >>"$FB/late.sh" <<'LIB'
if [ "$LATE" = budget ]; then
    # The shell gates see an unexpired fixture clock. The kernel clock in
    # the final probe is already past the resulting deadline.
    date() {
        if [ "$1" = +%s ]; then echo "$(( $(command date +%s) - 600 ))"; else command date "$@"; fi
    }
fi
if [ -n "${AW_TARGET:-}" ]; then
    case "$LATE" in
        fd) ln -s "$AW_TARGET/file" "$LP_PROC_ROOT/11/fd/8" ;;
        argv) printf 'agent\0--repo\0%s\0' "$AW_TARGET" >"$LP_PROC_ROOT/11/cmdline" ;;
        census) rmdir "$LP_PROC_ROOT/11/fd" ;;
        replace) mv "$AW_TARGET" "$LP_PROC_ROOT/saved" && mkdir -m 0700 "$AW_TARGET" ;;
    esac
fi
LIB
    LATE=fd REAP_AW_LIVE_PATHS="$FB/late.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -f "$path/file" ] && grep -q 'reason=toctou (live-fd)' <<<"$OUT" &&
        grep -q 'reaped=0 kept=1 failed=0' <<<"$OUT"
    case_check "$?" "a descriptor opened during permission repair is a keep, never a removal failure"
    original_mode "$path"
    case_check "$?" "the late fd leaves the original 0555 mode intact"
    [ -L "$FB/proc/11/fd/8" ] || return 1
    unlink "$FB/proc/11/fd/8" || return 1
    chmod 0555 "$path" || return 1
    LATE=argv REAP_AW_LIVE_PATHS="$FB/late.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -f "$path/file" ] && grep -q 'reason=toctou (argv-named-during-pass' <<<"$OUT"
    case_check "$?" "argv first naming the tree during permission repair stops deletion"
    original_mode "$path"
    case_check "$?" "the late argv witness leaves the original 0555 mode intact"
    [ -d "$path" ] || return 1
    printf 'sh\0' >"$FB/proc/11/cmdline"
    chmod 0555 "$path" || return 1
    LATE=census REAP_AW_LIVE_PATHS="$FB/late.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && grep -q 'reason=toctou (census-unreadable)' <<<"$OUT" && original_mode "$path"
    case_check "$?" "a failed final probe also restores the original mode"
    mkdir "$FB/proc/11/fd" || return 1
    chmod 0555 "$path" || return 1
    LATE=budget REAP_AW_LIVE_PATHS="$FB/late.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && grep -q 'reason=budget' <<<"$OUT" && original_mode "$path"
    case_check "$?" "expiry during permission repair restores the original mode"
    chmod 0555 "$path" || return 1
    LATE=replace REAP_AW_LIVE_PATHS="$FB/late.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && grep -q 'reason=toctou (tree-changed)' <<<"$OUT" &&
        python3 -I -c 'import os, stat, sys; sys.exit(stat.S_IMODE(os.lstat(sys.argv[1]).st_mode) != 0o700)' "$path"
    case_check "$?" "rollback never changes a replacement directory at the same path"
    original_mode "$FB/proc/saved"
    case_check "$?" "rollback restores the original directory even after it moves"
    return $((CASE_FAIL > 0))
}

original_mode() {
    [ -d "$1" ] && python3 -I -c 'import os, stat, sys; sys.exit(stat.S_IMODE(os.lstat(sys.argv[1]).st_mode) != int(sys.argv[2], 8))' "$1" "${2:-555}"
}

case_kthreads() {
    local path pid
    UNDER_TEST="$1"
    newfixture kthreads || return 1
    path="$FB/root/old"; pid="$FB/proc/12"
    mkdir "$path" "$pid" || return 1
    age_path "$path" 400
    : >"$pid/cmdline"
    printf '12 (kworker) S 2 0 0 0 -1 2129984 0 0 0 0 0 0 0 0 20 0 1\n' >"$pid/stat"
    pass "$FB" --include-gitless --dry-run
    [ "$OUT_RC" = 0 ] && grep -qF "remove $path" <<<"$OUT" && grep -q 'kthreads=1' <<<"$OUT"
    case_check "$?" "a verified kernel thread needs no executable"
    for row in '2 32832' '1 2129984' '2 2129984'; do
        printf '12 (worker) S %s 0 0 0 -1 %s 0 0 0 0 0 0 0 0 20 0 1\n' "${row% *}" "${row#* }" >"$pid/stat"
        if [ "$row" = '2 2129984' ]; then printf 'agent\0' >"$pid/cmdline"; fi
        pass "$FB" --include-gitless --apply
        [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
        case_check "$?" "missing exe needs the flag, kernel parent and empty cmdline ($row)"
    done
    return $((CASE_FAIL > 0))
}

case_restricted() {
    local path pid
    UNDER_TEST="$1"
    newfixture restricted || return 1
    path="$FB/root/old"; pid="$FB/proc/12"
    mkdir -p "$path" "$pid/fd" "$pid/task/12" || return 1
    age_path "$path" 400
    sed 's/^11 /12 /' "$FB/proc/11/stat" >"$pid/stat" || return 1
    ln -s / "$pid/exe" && ln -s / "$pid/cwd" || return 1
    printf 'agent\0' >"$pid/cmdline"
    printf 'CapPrm:\t0000000000000000\n' >"$pid/status"
    chmod 000 "$pid/fd" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "same-UID unreadable fd fails closed"
    printf 'CapPrm:\t0000000800000000\n' >"$pid/status"
    pass "$FB" --include-gitless --dry-run
    [ "$OUT_RC" = 0 ] && grep -qF "remove $path" <<<"$OUT" && grep -q 'privileged=1' <<<"$OUT"
    case_check "$?" "a denied higher-capability PID is counted"
    if [ "$FOREIGN_MECH" = sudo ]; then
        printf 'CapPrm:\t0000000000000000\n' >"$pid/status"
        as_priv chown 0 "$pid/fd" || return 1
        pass "$FB" --include-gitless --dry-run
        [ "$OUT_RC" = 0 ] && grep -qF "remove $path" <<<"$OUT" && grep -q 'privileged=1' <<<"$OUT"
        case_check "$?" "a root-owned fd directory counts even for a same-UID process"
        as_priv chown 0 "$pid" || return 1
        pass "$FB" --include-gitless --dry-run
        [ "$OUT_RC" = 0 ] && grep -qF "remove $path" <<<"$OUT" && grep -q 'other_uid=1' <<<"$OUT"
        case_check "$?" "a denied foreign PID is counted once"
    fi
    printf 'agent\0--repo=%s\0' "$path" >"$pid/cmdline"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && grep -q 'reason=argv-named' <<<"$OUT"
    case_check "$?" "restricted argv still protects a tree"
    chmod 000 "$pid/cmdline" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a restricted PID still requires readable cmdline"
    return $((CASE_FAIL > 0))
}

case_visibility() {
    UNDER_TEST="$1"
    newfixture visibility || return 1
    mkdir "$FB/root/old" || return 1
    age_path "$FB/root/old" 400
    touch "$FB/proc/omit-self"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$FB/root/old" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a census without the probe PID is incomplete"
    rm "$FB/proc/omit-self"
    printf '2 1 0:2 / /proc rw,hidepid=0 - proc proc rw,hidepid=2\n' >>"$FB/proc/self/mountinfo"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$FB/root/old" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a zero hidepid option cannot mask a nonzero one"
    return $((CASE_FAIL > 0))
}

case_tasks() {
    local path
    UNDER_TEST="$1"
    newfixture tasks || return 1
    path="$FB/root/old"
    mkdir -p "$path" "$FB/proc/12/task/12" || return 1
    age_path "$path" 400
    printf '12 (leader) Z 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 1\n' >"$FB/proc/12/stat"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "an unreadable task stat cannot clear an exited leader"
    mkdir -p "$path"; age_path "$path" 400
    cp "$FB/proc/12/stat" "$FB/proc/12/task/12/stat"
    sed 's/ 1$/ 2/' "$FB/proc/12/task/12/stat" >"$FB/proc/12/stat"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a missing worker entry invalidates the task count"
    mkdir -p "$path"; age_path "$path" 400
    cp "$FB/proc/12/task/12/stat" "$FB/proc/12/stat"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && grep -qF "REAPED $path " <<<"$OUT"
    case_check "$?" "a lone zombie does not block collection"

    mkdir -p "$path" "$FB/proc/11/task/13/fd" || return 1
    age_path "$path" 400
    rmdir "$FB/proc/11/task/11" || return 1
    ln -s / "$FB/proc/11/task/13/cwd"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a live group without its leader entry cannot clear the tree"
    mkdir -p "$path" "$FB/proc/11/task/11"; age_path "$path" 400
    sed 's/ 1$/ 2/' "$FB/proc/11/stat" >"$FB/two"
    mv "$FB/two" "$FB/proc/11/stat"
    rmdir "$FB/proc/11/task/13/fd" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "an unreadable worker fd table prevents removal"
    mkdir -p "$path" "$FB/proc/11/task/13/fd"; age_path "$path" 400
    unlink "$FB/proc/11/task/13/cwd" && ln -s "$path" "$FB/proc/11/task/13/cwd" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && grep -q 'reason=live-cwd' <<<"$OUT"
    case_check "$?" "a worker's private cwd protects the tree"
    return $((CASE_FAIL > 0))
}

# Make the worker vanish after enumeration but before its cwd read. A fresh
# enumeration must see the replacement worker, including its private holds.
case_task_churn() {
    local path pid
    newfixture churn || return 1
    UNDER_TEST="$FB/reaper"
    ln -s "$HERE/lib" "$FB/lib" || return 1
    awk '
        /^    tids = os.listdir\(tasks\)/ {
            print "    pending = os.path.join(base, \"new-worker\")"
            print "    if os.path.isdir(pending):"
            print "        os.rename(pending, os.path.join(tasks, \"15\"))"
            print "        os.replace(os.path.join(base, \"updated\"), os.path.join(base, \"stat\"))"
        }
        /^def check_task\(base, pid\):/ {
            print
            print "    if base.endswith(\"/task/13\") and (mode == \"final\" or not os.path.exists(os.path.join(proc, \"twice\"))):"
            print "        os.rename(base, os.path.join(os.path.dirname(base), \"14\"))"
            next
        }
        /^            target = os.readlink\(os.path.join\(table, fd\)\)/ {
            print "            if mode == \"final\" and base.endswith(\"/task/14\") and os.path.exists(os.path.join(proc, \"twice\")):"
            print "                replacement = os.path.join(os.path.dirname(base), \"16\")"
            print "                os.rename(base, replacement)"
            print "                os.symlink(os.path.join(root, \"held\"), os.path.join(replacement, \"fd\", \"8\"))"
        }
        {print}
    ' "$1" >"$UNDER_TEST" || return 1
    path="$FB/root/old"; pid="$FB/proc/11"
    mkdir -p "$path" "$pid/task/13/fd" || return 1
    age_path "$path" 400
    sed 's/ 1$/ 2/' "$pid/stat" >"$FB/two" && mv "$FB/two" "$pid/stat" || return 1
    ln -s / "$pid/task/13/cwd" && ln -s "$path/held" "$pid/task/13/fd/7" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && [ -d "$pid/task/14" ] && grep -q 'reason=live-fd' <<<"$OUT"
    case_check "$?" "a replacement worker's private fd still vetoes removal"
    unlink "$pid/task/14/fd/7" && mv "$pid/task/14" "$pid/task/13" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ ! -d "$path" ] && [ -d "$pid/task/14" ] && grep -qF "REAPED $path " <<<"$OUT"
    case_check "$?" "a complete clean retry recovers from worker exit"
    mkdir "$path" && mv "$pid/task/14" "$pid/task/13" || return 1
    age_path "$path" 400
    touch "$FB/proc/twice" && ln -s / "$pid/task/13/fd/7" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && [ -L "$pid/task/16/fd/8" ] &&
        grep -qF 'reason=toctou (live-fd)' <<<"$OUT"
    case_check "$?" "successive worker exits during the final census expose the replacement fd"
    rm "$FB/proc/twice" "$pid/task/16/fd/8" || return 1
    mkdir -p "$path" "$pid/new-worker/fd" || return 1
    age_path "$path" 400
    ln -s "$path" "$pid/new-worker/cwd" || return 1
    sed 's/ 2$/ 3/' "$pid/stat" >"$pid/updated" || return 1
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && [ -d "$pid/task/15" ] && grep -q 'reason=live-cwd' <<<"$OUT"
    case_check "$?" "a thread-count mismatch requires a fresh scan including the new worker"
    return $((CASE_FAIL > 0))
}

# Interleave changes with the final census, without relying on process timing.
case_fd_handoff() {
    local race path pid
    for race in handoff join reuse swap churn stable; do
        newfixture "$race" || return 1
        UNDER_TEST="$FB/reaper"
        ln -s "$HERE/lib" "$FB/lib" || return 1
        path="$FB/root/old"; pid="$FB/proc/11"
        mkdir -p "$path" "$pid/task/13/fd" || return 1
        touch "$path/held" || return 1
        age_path "$path/held" 400; age_path "$path" 400
        sed 's/ 1$/ 2/' "$pid/stat" >"$FB/two" && mv "$FB/two" "$pid/stat" || return 1
        ln -s / "$pid/task/13/cwd" && ln -s / "$pid/task/13/fd/7" || return 1
        python3 - "$1" "$race" >"$UNDER_TEST" <<'PY' || return 1
from pathlib import Path
from textwrap import indent
import sys

source = Path(sys.argv[1]).read_text()
start = "def check_task(base, pid):"
read = "            target = os.readlink(os.path.join(table, fd))"
if source.count(start) != 1 or source.count(read) != 1:
    sys.exit("missing census injection point")
before_task = """
from pathlib import Path
worker = Path(base)
changing = mode == "final" and worker.name in ("13", "14")
if changing:
    with (Path(proc) / "attempts").open("a") as log:
        log.write("x")
    if race == "reuse" and not (worker / "fd/9").exists():
        (worker / "fd/9").symlink_to(Path(root) / "held")
    if race == "handoff" and worker.name == "13":
        replacement = worker.with_name("14")
        worker.rename(replacement)
        link = replacement / "fd/7"
        link.unlink()
        link.symlink_to(Path(root) / "held")
"""
before_read = """
if changing and race == "reuse" and fd == "9" and not (worker / "fd/8").exists():
    (worker / "fd/9").rename(worker / "fd/8")
    (worker / "fd/9").symlink_to("/dev/null")
elif changing and race not in ("reuse", "swap"):
    new = worker.with_name("16")
    if race in ("handoff", "join") and not new.exists():
        (new / "fd").mkdir(parents=True)
        (new / "cwd").symlink_to("/")
        (new / "fd/8").symlink_to(Path(root) / "held")
        status = Path(proc) / pid / "stat"
        status.write_text(status.read_text().rsplit(" ", 1)[0] + " 3\\n")
    if race != "join":
        (Path(table) / fd).unlink()
    if race == "churn":
        (Path(table) / str(int(fd) + 1)).symlink_to("/")
"""
source = source.replace(start, start + f"\n    race = {sys.argv[2]!r}" + indent(before_task, "    "))
after_read = """
if changing and race == "swap":
    (worker / "fd/7").unlink()
    (worker / "fd/7").symlink_to(Path(root) / "held")
"""
print(source.replace(read, indent(before_read, " " * 12) + read + indent(after_read, " " * 12)))
PY
        pass "$FB" --include-gitless --apply
        case "$race" in
            handoff|join)
                [ "$OUT_RC" = 0 ] && [ -f "$path/held" ] && [ -L "$pid/task/16/fd/8" ] &&
                    grep -qF 'reason=toctou (live-fd)' <<<"$OUT"
                case_check "$?" "$race exposes the new worker holding fd 8"
                if [ "$race" = handoff ]; then
                    [ -d "$pid/task/14/fd" ] && [ ! -L "$pid/task/14/fd/7" ]
                    case_check "$?" "worker 14 stayed alive after closing fd 7"
                fi ;;
            reuse)
                [ "$OUT_RC" = 0 ] && [ -f "$path/held" ] && [ "$(cat "$FB/proc/attempts")" = xx ] &&
                    [ "$(readlink "$pid/task/13/fd/8")" = "$path/held" ] &&
                    [ "$(readlink "$pid/task/13/fd/9")" = /dev/null ] &&
                    grep -qF 'reason=toctou (live-fd)' <<<"$OUT"
                case_check "$?" "worker fd 8 protects the checkout after immediate reuse of fd 9" ;;
            swap)
                [ "$OUT_RC" = 0 ] && [ -f "$path/held" ] && grep -qF 'reason=toctou (live-fd)' <<<"$OUT"
                case_check "$?" "a changed target with the same descriptor number protects the checkout" ;;
            churn)
                [ "$OUT_RC" = 3 ] && [ -f "$path/held" ] && [ "$(cat "$FB/proc/attempts")" = xxx ] &&
                    grep -qF 'reason=toctou (census-unreadable)' <<<"$OUT"
                case_check "$?" "three unstable descriptor scans fail closed" ;;
            stable)
                [ "$OUT_RC" = 0 ] && [ ! -d "$path" ] && [ "$(cat "$FB/proc/attempts")" = xx ] &&
                    grep -qF "REAPED $path " <<<"$OUT"
                case_check "$?" "a stable second scan clears the checkout" ;;
        esac
    done
    return $((CASE_FAIL > 0))
}

# pthread_exit ends only the leader. Keep the worker and its actual kernel fd
# alive until the delegate has returned, with no tree path in the holder's argv.
case_worker() {
    UNDER_TEST="$1"
    newfixture worker || return 1
    mkdir "$FB/root/old" && touch "$FB/root/old/file" || return 1
    age_path "$FB/root/old/file" 400; age_path "$FB/root/old" 400
    HOME="$FB/home" REAP_AW_STATE_DIR="$FB/state" REAP_AW_PROC_ROOT="$FB/proc" \
        python3 -I - "$FB" "$UNDER_TEST" <<'WORKER'
import os, pathlib, subprocess, sys, time
base = pathlib.Path(sys.argv[1])
target = base / "root/old/file"
code = """
import ctypes, os, threading, time
def worker():
    with open(os.environ["HOLDER_FILE"]) as f:
        time.sleep(60)
threading.Thread(target=worker).start()
ctypes.CDLL(None).pthread_exit(None)
"""
holder = subprocess.Popen([sys.executable, "-I", "-c", code],
                          env=dict(os.environ, HOLDER_FILE=str(target)))
try:
    pid = str(holder.pid)
    proc = pathlib.Path("/proc") / pid
    for _ in range(500):
        tasks = list((proc / "task").iterdir())
        if (proc / "stat").read_bytes().rpartition(b") ")[2].startswith(b"Z "):
            links = [fd for t in tasks if t.name != pid for fd in (t / "fd").iterdir()
                     if os.readlink(fd) == str(target)]
            if links:
                break
        time.sleep(.01)
    else:
        sys.exit("worker never held the file under a zombie leader")
    print("     · real /proc leader Z, tasks", [t.name for t in tasks], "worker fd", links[0].name)
    alias = base / "proc" / pid
    if os.getenv("AW_FULL_PROC") == "1":
        os.environ["REAP_AW_PROC_ROOT"] = "/proc"
    else:
        alias.symlink_to(proc)
    command = ["bash", sys.argv[2], "--root", str(base / "root"), "--include-gitless", "--apply"]
    result = subprocess.run(command, stdout=subprocess.PIPE)
    if (result.returncode != 3 or b"reason=census-unreadable" not in result.stdout
            or os.readlink(links[0]) != str(target)):
        sys.exit(result.stdout.decode())
finally:
    holder.kill()
    holder.wait()
if alias.is_symlink():
    alias.unlink()
result = subprocess.run(command, stdout=subprocess.PIPE)
if result.returncode or target.exists() or b"reaped=1 " not in result.stdout:
    sys.exit(result.stdout.decode())
WORKER
}

# The leader stays alive and runs the delegate while the worker holds both files.
case_live_worker() {
    local path
    newfixture live-worker || return 1
    for path in "$FB/root/writable" "$FB/root/readonly"; do
        mkdir "$path" && touch "$path/file" || return 1
        age_path "$path/file" 400; age_path "$path" 400
    done
    chmod 0555 "$FB/root/readonly" || return 1
    HOME="$FB/home" REAP_AW_STATE_DIR="$FB/state" REAP_AW_PROC_ROOT="$FB/proc" \
        python3 -I - "$FB" "$1" <<'WORKER'
import ctypes, os, pathlib, subprocess, sys, threading
base = pathlib.Path(sys.argv[1])
proc = pathlib.Path("/proc") / str(os.getpid())
targets = [base / "root" / name / "file" for name in ("writable", "readonly")]
if os.getenv("AW_FULL_PROC") == "1":
    os.environ["REAP_AW_PROC_ROOT"] = "/proc"
else:
    if proc.name == "11":
        (base / "proc/11").rename(base / "synthetic-leader")
    (base / "proc" / proc.name).symlink_to(proc)
command = ["bash", sys.argv[2], "--root", str(base / "root"), "--include-gitless", "--apply"]

def worker(private):
    if private:
        libc = ctypes.CDLL(None, use_errno=True)
        # CLOSE_RANGE_UNSHARE also works when the container disallows unshare(2).
        CLONE_FILES, CLOSE_RANGE_UNSHARE = 0x400, 2
        if libc.unshare(CLONE_FILES) and libc.close_range(3, -1, CLOSE_RANGE_UNSHARE):
            raise OSError(ctypes.get_errno(), "cannot unshare worker fd table")
    with targets[0].open() as first, targets[1].open() as second:
        ready.set()
        done.wait()

def links(directory):
    return {os.readlink(fd) for fd in directory.iterdir() if fd.is_symlink()}

for private in (False, True):
    ready, done = threading.Event(), threading.Event()
    thread = threading.Thread(target=worker, args=(private,))
    thread.start()
    try:
        if not ready.wait(5):
            sys.exit("worker failed to open files")
        task, = (t for t in (proc / "task").iterdir() if t.name != proc.name)
        expected = set(map(str, targets))
        if expected & links(proc / "fd") != (set() if private else expected):
            sys.exit("unexpected leader descriptors")
        if not expected <= links(task / "fd"):
            sys.exit("missing worker descriptors")
        result = subprocess.run(command, stdout=subprocess.PIPE)
        if (result.returncode or result.stdout.count(b"reason=live-fd") != 2
                or not expected <= links(task / "fd") or not all(p.exists() for p in targets)):
            sys.exit(result.stdout.decode())
        print("     · live leader, %s fd table protects writable and read-only trees" %
              ("independent" if private else "shared"))
    finally:
        done.set()
        thread.join()
result = subprocess.run(command, stdout=subprocess.PIPE)
if result.returncode or b"reaped=2 " not in result.stdout or any(p.parent.exists() for p in targets):
    sys.exit(result.stdout.decode())
WORKER
}

case_mountinfo() {
    local path row
    UNDER_TEST="$1"
    newfixture mounts || return 1
    path="$FB/root/"$'carriage\rreturn'
    mkdir "$path" "$FB/root/space dir" "$FB/root/plain" || return 1
    age_path "$path" 400; age_path "$FB/root/space dir" 400; age_path "$FB/root/plain" 400
    printf '425 28 0:4 net:[4026532722] /run/docker/netns/d803f88a8ced rw shared:219 - nsfs nsfs rw\n' >>"$FB/proc/self/mountinfo" || return 1
    printf '2 1 0:1 / %s rw - tmpfs tmpfs rw\n' "$path" "$FB/root/space\040dir" >>"$FB/proc/self/mountinfo"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ ! -e "$FB/root/plain" ] && grep -qF "REAPED $FB/root/plain how=rm-gitless" <<<"$OUT"
    case_check "$?" "a Docker nsfs root permits reaping unrelated aged scratch"
    [ "$OUT_RC" = 0 ] && [ -d "$path" ] && [ -d "$FB/root/space dir" ] && [ "$(grep -c 'reason=mount' <<<"$OUT")" = 2 ]
    case_check "$?" "literal CR and octal-escaped space both survive mountinfo parsing"
    printf '2 1 0:1 / %s\n' "$path" >"$FB/proc/self/mountinfo"
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$path" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
    case_check "$?" "a truncated mount table fails closed"
    for row in '0:1 / / rw - tmpfs tmpfs \n' '0:1 / / rw x tmpfs tmpfs rw\n' \
               '0:1 / / rw - tmpfs - rw\n' '0:1 / / rw - tmpfs tmpfs rw' \
               '0:1 / / rw - - tmpfs tmpfs rw\n' 'x:y / / rw - tmpfs tmpfs rw\n'; do
        printf '2 1 %b' "$row" >"$FB/proc/self/mountinfo"
        mkdir -p "$FB/root/plain"; age_path "$FB/root/plain" 400
        pass "$FB" --include-gitless --apply
        [ "$OUT_RC" = 3 ] && [ -d "$FB/root/plain" ] && grep -q 'reason=census-unreadable' <<<"$OUT"
        case_check "$?" "an incomplete or malformed mount record fails closed [$row]"
    done
    return $((CASE_FAIL > 0))
}

case_links() {
    local path
    UNDER_TEST="$1"
    newfixture links || return 1
    git init -q "$FB/outside" || return 1
    mkdir -p "$FB/root/direct" "$FB/root/deep/sub" || return 1
    for path in "$FB/root/direct" "$FB/root/deep/sub"; do
        ln -s "$FB/outside" "$path/link" || return 1
        age_link "$path/link" 400; age_path "$path" 400
    done
    age_path "$FB/root/deep" 400
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ -d "$FB/outside/.git" ] && [ ! -e "$FB/root/direct" ] && [ ! -e "$FB/root/deep" ] &&
        grep -q 'reaped=2 ' <<<"$OUT"
    case_check "$?" "neither shallow level treats a symlink target as a nested checkout"
    return $((CASE_FAIL > 0))
}

case_bare_markers() {
    local root path repo marker
    UNDER_TEST="$1"
    newfixture markers || return 1
    root="$FB/root"
    repo="$root/genuine/a/b/c"
    git init -q --bare "$repo" || return 1
    mkdir -p "$root/files" "$root/links" "$root/nested/sub" || return 1
    touch "$root/files/HEAD" "$root/files/objects" "$root/files/refs"
    for path in "$root/links" "$root/nested/sub"; do
        printf 'ordinary file\n' >"$path/HEAD"
        ln -s "$repo/objects" "$path/objects" && ln -s "$repo/refs" "$path/refs" || return 1
    done
    for marker in objects refs; do
        path="$root/git-$marker"
        git init -q --bare "$path" && mv "$path/$marker" "$FB/$marker" &&
            ln -s "$FB/$marker" "$path/$marker" || return 1
    done
    python3 -I - "$root" <<'AGE' || return 1
import os, sys
for directory, dirs, files in os.walk(sys.argv[1]):
    for name in dirs + files:
        os.utime(os.path.join(directory, name), (1, 1), follow_symlinks=False)
AGE
    pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 0 ] && [ ! -e "$root/files" ] && grep -qF "REAPED $root/files " <<<"$OUT"
    case_check "$?" "three regular marker files do not make a bare repository"
    [ ! -e "$root/links" ] && [ ! -e "$root/nested" ] && grep -q 'reaped=3 ' <<<"$OUT"
    case_check "$?" "symlinked objects and refs do not count as directories"
    [ -f "$repo/HEAD" ] && [ -d "$repo/objects" ] && [ -d "$repo/refs" ] &&
        grep -qF "$root/genuine reason=bare-repo" <<<"$OUT"
    case_check "$?" "a genuine deeply nested bare repository survives"
    for marker in objects refs; do
        path="$root/git-$marker"
        [ -f "$path/HEAD" ] && [ -L "$path/$marker" ] && grep -qF "$path reason=bare-repo" <<<"$OUT"
        case_check "$?" "a genuine Git HEAD protects a repository with external $marker"
    done
    return $((CASE_FAIL > 0))
}

case_special_mode() {
    local path uid gid foreign_gid
    newfixture special || return 1
    uid="$(id -u)"; gid="$(id -g)"; foreign_gid=0
    # Run the delegate without CAP_FSETID even in a root test container.
    if [ "$uid" = 0 ]; then
        uid=65534; gid=65534
    else
        foreign_gid="$(python3 -I -c 'import os; print(max(os.getgroups() + [os.getegid()]) + 1)')" || return 1
    fi
    mkdir "$FB/lib" "$FB/root/foreign" "$FB/root/member" || return 1
    cp "$1" "$FB/owner.sh" && cp "$HERE/lib/cell-home.sh" "$FB/lib/" || return 1
    cp "$LIVE_LIB" "$FB/late.sh" || return 1
    cat >>"$FB/late.sh" <<'LIB'
if [ -n "${AW_TARGET:-}" ]; then
    printf 'agent\0--repo\0%s\0' "$AW_TARGET" >"$LP_PROC_ROOT/11/cmdline"
fi
LIB
    for path in "$FB/root/foreign" "$FB/root/member"; do
        touch "$path/file"; age_path "$path/file" 400; age_path "$path" 400
    done
    if [ "$FOREIGN_MECH" = root ]; then
        chown -hR "$uid:$gid" "$FB" || return 1
    fi
    as_priv chgrp "$foreign_gid" "$FB/root/foreign" && as_priv chmod 2555 "$FB/root/foreign" "$FB/root/member" || return 1
    if [ "$FOREIGN_MECH" = root ]; then chmod 0711 "$T" || return 1; fi
    OUT="$(HOME="$FB/home" REAP_AW_STATE_DIR="$FB/state" REAP_AW_PROC_ROOT="$FB/proc" \
        REAP_AW_LIVE_PATHS="$FB/late.sh" python3 -I - "$FB" "$uid" "$gid" <<'DROP'
import os, sys
base = sys.argv[1]
if os.geteuid() == 0:
    os.setgroups([])
    os.setgid(int(sys.argv[3]))
    os.setuid(int(sys.argv[2]))
os.execlp("bash", "bash", base + "/owner.sh", "--root", base + "/root", "--include-gitless", "--apply")
DROP
    )"; OUT_RC=$?
    if [ "$FOREIGN_MECH" = root ]; then chmod 0700 "$T" || return 1; fi
    [ "$OUT_RC" = 0 ] && [ -f "$FB/root/foreign/file" ] && original_mode "$FB/root/foreign" 2555 &&
        grep -qF "$FB/root/foreign reason=toctou (readonly-special-mode)" <<<"$OUT"
    case_check "$?" "a foreign-group 02555 directory is preserved before chmod"
    [ -f "$FB/root/member/file" ] && original_mode "$FB/root/member" 2555 &&
        grep -qF "$FB/root/member reason=toctou (argv-named-during-pass)" <<<"$OUT"
    case_check "$?" "a late argv witness restores 02555 for a group member"
    return $((CASE_FAIL > 0))
}

case_reprobe_error() {
    UNDER_TEST="$1"
    newfixture reprobe || return 1
    mkdir "$FB/root/old"; age_path "$FB/root/old" 400
    printf '. "%s"\nlp_path_held() { LP_CENSUS_UNAVAILABLE=1; return 1; }\n' "$LIVE_LIB" >"$FB/fail.sh"
    REAP_AW_LIVE_PATHS="$FB/fail.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$FB/root/old" ] && grep -q 'reason=toctou (re-probe-census-unreadable' <<<"$OUT" &&
        grep -q 'SUMMARY .*census=unreadable' <<<"$OUT"
    case_check "$?" "a failed second census preserves and exits 3 with an unreadable summary"
    printf '. "%s"\n' "$LIVE_LIB" >"$FB/fail.sh"
    cat >>"$FB/fail.sh" <<'LIB'
mktemp() {
    case "$*" in *reap-aw-reprobe.*) return 1 ;; esac
    command mktemp "$@"
}
LIB
    REAP_AW_LIVE_PATHS="$FB/fail.sh" pass "$FB" --include-gitless --apply
    [ "$OUT_RC" = 3 ] && [ -d "$FB/root/old" ] && grep -q 'reason=toctou (re-probe-unavailable' <<<"$OUT" &&
        grep -q 'SUMMARY .*census=unreadable' <<<"$OUT"
    case_check "$?" "no temporary census directory also fails closed"
    return $((CASE_FAIL > 0))
}

expect_pass "M scratch age, runner and repository boundaries" case_scratch "$OWNER"
expect_pass "N real cwd and descriptor holders" case_holders "$OWNER"
expect_pass "O incomplete process and age evidence" case_unknown "$OWNER"
expect_pass "P live changes during the re-probe" case_recheck "$OWNER"

expect_pass "Q kernel thread identification" case_kthreads "$OWNER"
expect_pass "Q census visibility" case_visibility "$OWNER"
if [ "$(id -u)" != 0 ]; then
    expect_pass "Q unprivileged restrictions" case_restricted "$OWNER"
fi
expect_pass "Q worker churn" case_task_churn "$OWNER"
expect_pass "Q worker descriptor handoff" case_fd_handoff "$OWNER"
expect_pass "Q incomplete and fully exited task groups" case_tasks "$OWNER"
if [ -d /proc/self/task ]; then
    expect_pass "R an exited leader with a live worker holding a file" case_worker "$OWNER"
    expect_pass "R live leader and independent worker descriptors" case_live_worker "$OWNER"
fi
expect_pass "S mount paths and incomplete rows" case_mountinfo "$OWNER"
expect_pass "T symlinks to external repositories" case_links "$OWNER"
expect_pass "U second census failure" case_reprobe_error "$OWNER"
expect_pass "V bare repository marker types" case_bare_markers "$OWNER"
if [ -n "$FOREIGN_MECH" ] && [ -d /proc/self/task ]; then
    expect_pass "W setgid preparation and cancellation" case_special_mode "$OWNER"
fi

scratch_mutation() {
    local dest="$T/$1/reap-abandoned-worktrees.sh"
    if apply_mutation "$OWNER" "$dest" -e "$3"; then
        expect_fail "$1 must make $2 fail" "$2" "$dest"
    else
        bad "$1 could not be applied"
    fi
}
scratch_mutation MUT_KTHREAD case_kthreads 's/if kernel_thread:/if False:/'
scratch_mutation MUT_MISSING_EXE case_kthreads 's/if kernel_thread:/if kernel_thread or pid == "12":/'
if [ "$(id -u)" != 0 ]; then
    scratch_mutation MUT_PERMISSION case_restricted 's/if permitted(base) \& ~permitted(os.path.join(proc, "self")):/if True:/'
fi
scratch_mutation MUT_FD case_holders 's/for fd in fds_before:/for fd in ():/'
scratch_mutation MUT_DESCENDANT case_scratch 's/if info.st_mtime_ns > cutoff:/if False:/'
scratch_mutation MUT_PARTIAL case_unknown 's/if pid not in os.listdir(proc):/if True:/'
scratch_mutation MUT_RECHECK case_recheck 's/if ! gitless_safe final /if false \&\& ! gitless_safe final /'
scratch_mutation MUT_TASK_STAT case_tasks 's/check_exited_group(os.path.join(proc, pid), fields)/pass/'
scratch_mutation MUT_LONE_ZOMBIE case_tasks 's/if fields\[:1\] == \[b"Z"\]:/if False:/'
scratch_mutation MUT_TASKS case_tasks 's/if len(fields) < 18 .*:/if False:/'
if [ -d /proc/self/task ]; then
    scratch_mutation MUT_WORKER case_worker 's/if not status.read().rpartition.*:/if False:/'
    scratch_mutation MUT_LIVE_WORKER case_live_worker 's/vanished |= check_task(task, pid)/pass/'
fi
scratch_mutation MUT_MOUNT_CR case_mountinfo 's/\.split(b" ")/.split()/'
scratch_mutation MUT_MOUNT_ESCAPE case_mountinfo 's/target = re.sub(.*fields\[4\])/target = fields[4]/'
scratch_mutation MUT_MOUNT_SHORT case_mountinfo 's/if len(fields) < 10 .*:/if False:/'
scratch_mutation MUT_MOUNT_SEPARATOR case_mountinfo 's/ or fields\[-4\] != b"-"//'
scratch_mutation MUT_MOUNT_EMPTY case_mountinfo 's/not all(mandatory) or //'
scratch_mutation MUT_BARE_FILES case_bare_markers 's/<= dir_names:/<= names:/'
scratch_mutation MUT_EXTERNAL_METADATA case_bare_markers 's/and git_head(path)/and False/'
if [ -n "$FOREIGN_MECH" ] && [ -d /proc/self/task ]; then
    scratch_mutation MUT_SETGID case_special_mode 's/original.st_mode \& stat.S_ISGID/False/'
fi
scratch_mutation MUT_LATE_ARGV case_recheck 's/if lp_path_named "\$2\/live-paths.tsv" "\$AW_TARGET";/if false;/'
scratch_mutation MUT_RESTORE case_recheck 's/cleanup.callback(restore, fd, original)/pass/'
scratch_mutation MUT_RM_RESTORE case_l 's/cleanup.callback(restore, fd, original)/pass/'
scratch_mutation MUT_REPROBE_RC case_reprobe_error '/^reprobe_unreadable()/,/^}/s/SWEEP_RC=3/:/'
scratch_mutation MUT_LINK_X case_links '/\[ -L "\$x" \] \&\& continue/d'
scratch_mutation MUT_LINK_Y case_links '/\[ -L "\$y" \] \&\& continue/d'
expect_pass "A the #3278 fixture: the 13th (aged) tree is classified, not capped" case_a "$OWNER"
expect_pass "B --apply removes the 13th and leaves all twelve young trees" case_b "$OWNER"
expect_pass "C the default ceiling of 10 reaches AGED trees (the young ones spend no slot)" case_c "$OWNER"
expect_pass "D the TIME bound stops the pass and preserves everything" case_d "$OWNER"
expect_pass "E a young tree costs no cap unit (the ordering half of the bound)" case_e "$OWNER"
expect_pass "F the count cap survives as an operator override; a bad seam is refused" case_f "$OWNER"
expect_pass "G the safety gates this arm carries are unchanged" case_g "$OWNER"
expect_pass "H the LINKED arm's time bound precedes its census, not just the gitless arm's" case_h "$OWNER"
expect_pass "I an exhausted ceiling short-circuits the SCAN, not just the census" case_i "$OWNER"
expect_pass "J the budget gates the REMOVAL, not only the census" case_j "$OWNER"
expect_pass "K the ceiling AND the time bound are per root" case_k "$OWNER"
expect_pass "L a directory this pass does not OWN is preserved, never attempted, never failed (#4907)" case_l "$OWNER"

# ═══ mutations — one per half of the change ══════════════════════════════════════════════════
# MUT_CAP removes the ceiling entirely (the #3278 P3 shape this PR deliberately does NOT ship). If case
# C survives it, the suite is not checking that the ceiling still exists.
MUT_CAP='s|^GITLESS_MAX="${REAP_AW_GITLESS_MAX:-10}"|GITLESS_MAX="${REAP_AW_GITLESS_MAX:-}"|'
if apply_mutation "$OWNER" "$T/mut-cap/reap-abandoned-worktrees.sh" -e "$MUT_CAP"; then
    expect_fail "MUT_CAP the ceiling removed — case C must go RED" case_c "$T/mut-cap/reap-abandoned-worktrees.sh"
else
    bad "MUT_CAP could not be applied — the ceiling is not being checked any more"
fi

# MUT_ORDER restores the unit's PRE-#3278 position: charged before the age floor, i.e. it counts
# CLASSIFICATIONS. With the unchanged default of 10 that IS the pre-#3278 shape exactly, so both
# fixtures must see it — the #3278 one (case A) and the default-ceiling one (case C).
MUT_ORDER='s|^            gitless=1$|            gitless=1; GITLESS_DONE=$((GITLESS_DONE + 1))|'
if apply_mutation "$OWNER" "$T/mut-cappre/reap-abandoned-worktrees.sh" -e "$MUT_ORDER"; then
    expect_fail "MUT_CAPPRE unit charged before the age floor (the pre-fix shape) — case A must go RED" case_a "$T/mut-cappre/reap-abandoned-worktrees.sh"
    expect_fail "MUT_CAPPRE pre-fix shape — case C must go RED too (the ceiling reaches no aged tree)" case_c "$T/mut-cappre/reap-abandoned-worktrees.sh"
else
    bad "MUT_CAPPRE could not be applied — the #3278 fixture is not checking the pre-fix shape"
fi

# MUT_AGEFLOOR removes the AGE FLOOR's protective value, so a YOUNG tree becomes a candidate. It is the
# mutant case B needs and the suite did not carry one: `all twelve young trees SURVIVED` was measured
# GREEN on pre-#3278 code and under every other mutation here (review round 10, agent-infra#3442 rule 3),
# so it attributed nothing to any fix. With the floor at 0 the twelve young trees reach candidacy, the
# ten-slot ceiling removes TEN of them, and case B's `preserved ON AGE` row counts 0 instead of 12.
# ⛔ THIS IS A REGRESSION MUTANT, not a #3278 mutant: the floor predates this PR, and the young-tree
# survival property it protects is backstopped by the LINKED arm's own floor when the gitless one is
# deleted — which is exactly why no mutant of the #3278 reorder alone could ever have reddened case B.
MUT_AGEFLOOR='s|^AGED_MINUTES=.*|AGED_MINUTES=0|'
if apply_mutation "$OWNER" "$T/mut-agefloor/reap-abandoned-worktrees.sh" -e "$MUT_AGEFLOOR"; then
    expect_fail "MUT_AGEFLOOR the age floor preserves nothing — case B must go RED (young trees removed)" case_b "$T/mut-agefloor/reap-abandoned-worktrees.sh"
else
    bad "MUT_AGEFLOOR could not be applied — case B's young-tree guarantee is not being checked"
fi

# MUT_BUDGET makes the time bound never fire: the pass is then bounded by nothing at all.
MUT_BUDGET='s|^budget_spent() {.*|budget_spent() { return 1; }|'
if apply_mutation "$OWNER" "$T/mut-budget/reap-abandoned-worktrees.sh" -e "$MUT_BUDGET"; then
    expect_fail "MUT_BUDGET the time bound never fires — case D must go RED" case_d "$T/mut-budget/reap-abandoned-worktrees.sh"
else
    bad "MUT_BUDGET could not be applied — the time bound is not being checked any more"
fi

# MUT_ORDER alone (the ordering half) must be caught by the cap-of-one fixture.
if apply_mutation "$OWNER" "$T/mut-order/reap-abandoned-worktrees.sh" -e "$MUT_ORDER"; then
    expect_fail "MUT_ORDER the unit charged before the age floor — case E must go RED" case_e "$T/mut-order/reap-abandoned-worktrees.sh"
else
    bad "MUT_ORDER could not be applied — the ordering is not being checked any more"
fi

# MUT_CELLHOME removes the guard's cell-home fallback — the value that protects /tmp/cell-home on the
# unit's path, where nothing exports CELL_HOME. It is a single assignment, so the mutation is exact and
# case A sees it in `--print-config` (and, behaviourally, the guard reference becomes empty and is
# skipped — the `rm -rf /tmp/cell-home` shape).
MUT_CELLHOME='s|^CELL_HOME_DEFAULT=.*|CELL_HOME_DEFAULT="${CELL_HOME:-}"|'
if apply_mutation "$OWNER" "$T/mut-cellhome/reap-abandoned-worktrees.sh" -e "$MUT_CELLHOME"; then
    expect_fail "MUT_CELLHOME the guard's cell-home fallback removed — case A must go RED" case_a "$T/mut-cellhome/reap-abandoned-worktrees.sh"
else
    bad "MUT_CELLHOME could not be applied — the guard's fallback is not being checked any more"
fi

# MUT_CELLHOME_REF reverts the GUARD LOOP's reference to the pre-fix raw expansion. This is the use
# site, not the assignment: MUT_CELLHOME empties the value and case A sees it in `--print-config`, which
# proves the variable is USED but never that the FALLBACK protects anything. Under this mutant every
# case except G's fallback invocation stays green — which is how the fallback went untested until round 7.
MUT_CELLHOME_REF='s|for _ref in "${HOME:-}" "$CELL_HOME_DEFAULT"|for _ref in "${HOME:-}" "${CELL_HOME:-}"|'
if apply_mutation "$OWNER" "$T/mut-cellhome-ref/reap-abandoned-worktrees.sh" -e "$MUT_CELLHOME_REF"; then
    expect_fail "MUT_CELLHOME_REF the guard reads the raw CELL_HOME, not the fallback — case G must go RED" case_g "$T/mut-cellhome-ref/reap-abandoned-worktrees.sh"
else
    bad "MUT_CELLHOME_REF could not be applied — the guard's use site is not being checked any more"
fi

# MUT_SYMLINK removes the `-L` gate at the top of `sweep_root`, so a symlink sitting in the scratch root
# is no longer refused there. It is what proves case G's `reason=symlink` row can fail.
# ⚠️ By ITSELF it does NOT turn the target into a candidate: the independent `_lp_rel` containment
# re-check still refuses it (`reason=outside-root`, measured in review round 12). That is defence in
# depth working, not a weak mutation — the mutation for case G's OUTSIDE-target rows is the two-gate one
# below.
MUT_SYMLINK='s|^        if \[ -L "\$d" \]; then$|        if false; then|'
if apply_mutation "$OWNER" "$T/mut-symlink/reap-abandoned-worktrees.sh" -e "$MUT_SYMLINK"; then
    expect_fail "MUT_SYMLINK the symlink gate removed — case G must go RED (reason=symlink is gone)" case_g "$T/mut-symlink/reap-abandoned-worktrees.sh"
else
    bad "MUT_SYMLINK could not be applied — the symlink refusal is not being checked any more"
fi

# MUT_SYMLINK_OUTSIDE removes BOTH gates that keep a directory outside the scratch root out of reach: the
# `-L` refusal and the `_lp_rel` containment re-check. Neither alone is enough to reach the target (the
# survivor still refuses it), so this is the only edit that makes the property observable — and it is
# what makes case G's three outside-target rows falsifiable rather than decorative. Measured (review
# round 12): the dry run then prints `remove <outside-target>`, and `--apply` prints
# `REAPED <outside-target> how=rm-gitless` and the target is actually gone.
# ⛔ IT ALSO DEPENDS ON `age_link`: `file_mtime` is lstat, so with only the TARGET aged the link reads
# YOUNG and the age floor keeps it — the rows stay green for a reason unrelated to either gate.
MUT_SYMLINK_OUTSIDE_A="$MUT_SYMLINK"
MUT_SYMLINK_OUTSIDE_B='s|^        if ! _lp_rel "\$canon" "\$root_canon"; then$|        if false; then|'
if apply_mutation "$OWNER" "$T/mut-symlink-outside/reap-abandoned-worktrees.sh" \
        -e "$MUT_SYMLINK_OUTSIDE_A" -e "$MUT_SYMLINK_OUTSIDE_B"; then
    expect_fail "MUT_SYMLINK_OUTSIDE both containment gates removed — case G must go RED (a target outside the root becomes a candidate, and is deleted)" case_g "$T/mut-symlink-outside/reap-abandoned-worktrees.sh"
else
    bad "MUT_SYMLINK_OUTSIDE could not be applied — the outside-root containment is not being checked any more"
fi

# MUT_CENSUS_FIRST makes the bound's DECISION depend on the census, i.e. the census runs first — the
# pre-#3278 order whose overrun this PR exists to remove (one FULL census per remaining candidate).
# ⛔ IT IS ONE sed EXPRESSION OVER BOTH `budget_spent` CALL SITES, and the comment used to say "a single
# line": the anchor matches the shared PRE-CENSUS check (the one that reddens case H) and the shared
# PRE-REPROBE check (already past the census, so it is a no-op under this edit). ⛔ NEITHER SITE IS
# ARM-SPECIFIC — the pre-census check is reached by BOTH arms, which is exactly why case H (the LINKED
# arm's test) can detect the reorder at all. It is caught only because case H now holds its fixture:
# without the holder the bound fires either way and the mutant survives.
MUT_CENSUS_FIRST='s|^        if budget_spent "$deadline"; then$|        if budget_spent "$deadline" \&\& ! lp_path_held "$CENSUS" "$canon"; then|'
if apply_mutation "$OWNER" "$T/mut-census-first/reap-abandoned-worktrees.sh" -e "$MUT_CENSUS_FIRST"; then
    expect_fail "MUT_CENSUS_FIRST the census runs before the bound — case H must go RED" case_h "$T/mut-census-first/reap-abandoned-worktrees.sh"
else
    bad "MUT_CENSUS_FIRST could not be applied — the bound's POSITION relative to the census is not checked"
fi

# MUT_NUMBOUND reverts `num`'s INTEGER-RANGE bound to a digit-shape check only — the exact state
# round 8 measured. The seam is all digits, so the shape check passes; the COMPARISON is what fails,
# and a `[ ]` failure inside an `if` reads as FALSE, so the destructive ceiling silently stops existing
# rather than refusing. Case F must go RED: a ceiling that a typo can delete is not a ceiling.
MUT_NUMBOUND='s|^    \[ "${#1}" -le 18 \]$|    return 0|'
if apply_mutation "$OWNER" "$T/mut-numbound/reap-abandoned-worktrees.sh" -e "$MUT_NUMBOUND"; then
    expect_fail "MUT_NUMBOUND num() loses its integer-range bound — case F must go RED" case_f "$T/mut-numbound/reap-abandoned-worktrees.sh"
else
    bad "MUT_NUMBOUND could not be applied — the ceiling's RANGE bound is not being checked any more"
fi

# MUT_LINKED_BUDGET confines the time bound to the GITLESS arm: the linked arm is then unbounded before
# its census again, which is the overrun this PR exists to remove. Case D must stay GREEN (the gitless
# bound still fires) and case H must go RED — that pairing is what makes H the linked arm's test rather
# than a second copy of D.
MUT_LINKED_BUDGET='s|^budget_spent() {.*|budget_spent() { [ "${gitless:-0}" = 1 ] \&\& [ "$(now)" -ge "$1" ]; }|'
if apply_mutation "$OWNER" "$T/mut-linked-budget/reap-abandoned-worktrees.sh" -e "$MUT_LINKED_BUDGET"; then
    expect_pass "MUT_LINKED_BUDGET still green for the GITLESS arm — case D is not what H tests" case_d "$T/mut-linked-budget/reap-abandoned-worktrees.sh"
    expect_fail "MUT_LINKED_BUDGET bound confined to gitless — case H must go RED" case_h "$T/mut-linked-budget/reap-abandoned-worktrees.sh"
else
    bad "MUT_LINKED_BUDGET could not be applied — the linked arm's bound is not being checked any more"
fi

# MUT_SCAN_SHORTCIRCUIT restores round 10's ORDER: the ceiling still refuses, but only AFTER the
# eligibility scan. Two single-line edits: the O(1) gate is replaced by a condition that is never true
# (a variable nothing sets), and the refusal is RE-ADDED on the `git_below` line — the first step of the
# scan — as a compound condition. Case C stays GREEN (an AGED tree still reaches a refusal and is still
# capped, so the ceiling is not what this mutant breaks) and case I goes RED (`z-gitbelow` returns at
# `git_below` with `reason=git-below`, i.e. the arm LOOKED at a tree the ceiling had already refused).
# That pairing is what makes I the test of the ORDER rather than a second copy of C.
MUT_SCAN_SHORTCIRCUIT_A='s|if \[ -n "$GITLESS_MAX" \] && \[ "$GITLESS_DONE" -ge "$GITLESS_MAX" \]; then|if [ -n "${MUTANT_NEVER_SET:-}" ]; then|'
MUT_SCAN_SHORTCIRCUIT_B='s|^            if git_below "$d"; then$|            if git_below "$d" \|\| { [ -n "$GITLESS_MAX" ] \&\& [ "$GITLESS_DONE" -ge "$GITLESS_MAX" ] \&\& { KEPT=$((KEPT + 1)); log_line "KEPT   $d reason=gitless-cap (MUTANT: refusal moved below the scan)"; continue; }; }; then|'
if apply_mutation "$OWNER" "$T/mut-scan-shortcircuit/reap-abandoned-worktrees.sh" \
        -e "$MUT_SCAN_SHORTCIRCUIT_A" -e "$MUT_SCAN_SHORTCIRCUIT_B"; then
    expect_pass "MUT_SCAN_SHORTCIRCUIT the ceiling still refuses a SCANNED tree — case C is not what I tests" \
        case_c "$T/mut-scan-shortcircuit/reap-abandoned-worktrees.sh"
    expect_fail "MUT_SCAN_SHORTCIRCUIT refusal moved BELOW the scan — case I must go RED" \
        case_i "$T/mut-scan-shortcircuit/reap-abandoned-worktrees.sh"
else
    bad "MUT_SCAN_SHORTCIRCUIT could not be applied — the order of the refusal is not being checked"
fi

# MUT_REMOVAL_BUDGET deletes the gate ABOVE the destructive call (leaving the pre-census one intact).
# Round 11 measured that this exact edit left all 20 shipped cases green: every fixture either
# dry-runs (where the gate is skipped) or runs BUDGET=0 (where the pre-census gate has already fired).
# Case J must go RED — the tree is reaped although the census consumed the budget.
MUT_REMOVAL_BUDGET='s|^budget_before_removal() { budget_spent "$1"; }|budget_before_removal() { return 1; }|'
if apply_mutation "$OWNER" "$T/mut-removal-budget/reap-abandoned-worktrees.sh" -e "$MUT_REMOVAL_BUDGET"; then
    expect_fail "MUT_REMOVAL_BUDGET the budget no longer gates the removal — case J must go RED" \
        case_j "$T/mut-removal-budget/reap-abandoned-worktrees.sh"
else
    bad "MUT_REMOVAL_BUDGET could not be applied — the gate above the destructive call is not being checked"
fi

# MUT_ROOT_CEILING hoists `GITLESS_DONE` to PASS scope: one ceiling for the whole pass instead of one per
# root. Round 11 measured that it left all 20 shipped cases green (every fixture builds ONE root).
# Case K's first half must go RED: 20 removable becomes 10, and 4 capped becomes 14.
MUT_ROOT_CEILING_A='s| _refc GITLESS_DONE=0$| _refc|'
MUT_ROOT_CEILING_B='s|^CAND=0; REAPED=0;|GITLESS_DONE=0; CAND=0; REAPED=0;|'
if apply_mutation "$OWNER" "$T/mut-root-ceiling/reap-abandoned-worktrees.sh" \
        -e "$MUT_ROOT_CEILING_A" -e "$MUT_ROOT_CEILING_B"; then
    expect_fail "MUT_ROOT_CEILING one ceiling for the whole pass — case K must go RED" \
        case_k "$T/mut-root-ceiling/reap-abandoned-worktrees.sh"
else
    bad "MUT_ROOT_CEILING could not be applied — the ceiling's per-root scoping is not being checked"
fi

# MUT_ROOT_BUDGET hoists `deadline` to PASS scope: one budget for the whole pass instead of one per root.
# Same story — unfalsifiable with a single root (measured, review round 11). Case K's second half must go
# RED: the second root's first candidate stops at the PRE-census gate (its row says `unprocessed trees`),
# so the count of `unprocessed worktrees` rows falls from 2 to 1.
MUT_ROOT_BUDGET_A='s|^    deadline=\$(( \$(now) + BUDGET ))$|    deadline="$PASS_DEADLINE"|'
MUT_ROOT_BUDGET_B='s|^CAND=0; REAPED=0;|PASS_DEADLINE=$(( $(now) + BUDGET )); CAND=0; REAPED=0;|'
if apply_mutation "$OWNER" "$T/mut-root-budget/reap-abandoned-worktrees.sh" \
        -e "$MUT_ROOT_BUDGET_A" -e "$MUT_ROOT_BUDGET_B"; then
    expect_fail "MUT_ROOT_BUDGET one budget for the whole pass — case K must go RED" \
        case_k "$T/mut-root-budget/reap-abandoned-worktrees.sh"
else
    bad "MUT_ROOT_BUDGET could not be applied — the budget's per-root scoping is not being checked"
fi

# MUT_NOT_OWNED removes the ownership preserve branch: a not-owned entry falls through to the
# normal classification and (for the aged fixtures) to removal — case L must go RED.
MUT_NOT_OWNED='s|^        if ! owned_by_pass "\$d"; then$|        if false; then|'
if apply_mutation "$OWNER" "$T/mut-not-owned/reap-abandoned-worktrees.sh" -e "$MUT_NOT_OWNED"; then
    expect_fail "MUT_NOT_OWNED the ownership gate removed — case L must go RED" case_l "$T/mut-not-owned/reap-abandoned-worktrees.sh"
else
    bad "MUT_NOT_OWNED could not be applied — the ownership gate is not being checked any more"
fi

# MUT_NOT_OWNED_ARMS confines the gate to the gitless arm (skips .git-file entries): the foreign
# LINKED worktree fixture in case L must go RED.
MUT_NOT_OWNED_ARMS='s|^        if ! owned_by_pass "\$d"; then$|        if ! owned_by_pass "$d" \&\& [ ! -f "$d/.git" ]; then|'
if apply_mutation "$OWNER" "$T/mut-not-owned-arms/reap-abandoned-worktrees.sh" -e "$MUT_NOT_OWNED_ARMS"; then
    expect_fail "MUT_NOT_OWNED_ARMS the gate covers only the gitless arm — case L must go RED (foreign linked worktree)" case_l "$T/mut-not-owned-arms/reap-abandoned-worktrees.sh"
else
    bad "MUT_NOT_OWNED_ARMS could not be applied — the both-arms coverage is not being checked"
fi

# MUT_NOT_OWNED_PRED replaces the builtin ownership test with an always-true one: the seam arm
# cannot see it (a seam-listed path is refused before [ -O ]), so this is caught by the REAL-OWNER
# arm (L4), which runs where the harness can chown a fixture to another uid (here and ubuntu-latest
# CI). Where no privilege exists the arm is declared as skipped — as are the sibling uid-0 arms.
MUT_NOT_OWNED_PRED='s|^    \[ -O "\$1" \]$|    [ -n "$1" ]|'
if apply_mutation "$OWNER" "$T/mut-not-owned-pred/reap-abandoned-worktrees.sh" -e "$MUT_NOT_OWNED_PRED"; then
    if [ -n "$FOREIGN_MECH" ]; then
        expect_fail "MUT_NOT_OWNED_PRED [ -O ] neutered — the real-owner arm (L4) must go RED" case_l "$T/mut-not-owned-pred/reap-abandoned-worktrees.sh"
    else
        printf '  ⏭️  MUT_NOT_OWNED_PRED not asserted: no privilege to make a real foreign-owned fixture (declared; L1-L3 + MUT_NOT_OWNED carry the gate)\n'
    fi
else
    bad "MUT_NOT_OWNED_PRED could not be applied — the ownership predicate is not being checked"
fi

# MUT_NOT_OWNED_PLACEMENT leaves the gate after the gitless ceiling short-circuit (and before
# git_below): with GITLESS_MAX=1 the aged foreign entry sorted AFTER the owned one is refused as
# `gitless-cap` before the gate looks at it — case L2 must go RED.
MUT_NOT_OWNED_PLACEMENT_A='s|^        if ! owned_by_pass "\$d"; then$|        if false; then|'
MUT_NOT_OWNED_PLACEMENT_B='s|^            if git_below "\$d"; then$|            if ! owned_by_pass "$d"; then KEPT=$((KEPT + 1)); NOT_OWNED=$((NOT_OWNED + 1)); log_line "KEPT   $d reason=not-owned (placed after the ceiling)"; continue; fi\n            if git_below "$d"; then|'
if apply_mutation "$OWNER" "$T/mut-not-owned-placement/reap-abandoned-worktrees.sh" \
        -e "$MUT_NOT_OWNED_PLACEMENT_A" -e "$MUT_NOT_OWNED_PLACEMENT_B"; then
    expect_fail "MUT_NOT_OWNED_PLACEMENT gate moved after the ceiling short-circuit — case L must go RED" case_l "$T/mut-not-owned-placement/reap-abandoned-worktrees.sh"
else
    bad "MUT_NOT_OWNED_PLACEMENT could not be applied — the gate's placement before the ceiling is not being checked"
fi

# MUT_FAILED_RC drops the rc-4 exit: a REAL removal failure reads as a green pass — case L3 must go
# RED (the ownership guard must not make `failed=`/rc 4 unreachable).
MUT_FAILED_RC='s|^\[ "\$FAILED" -gt 0 \] && exit 4$|true|'
if apply_mutation "$OWNER" "$T/mut-failed-rc/reap-abandoned-worktrees.sh" -e "$MUT_FAILED_RC"; then
    expect_fail "MUT_FAILED_RC the rc-4 exit dropped — case L3 must go RED (a real failure must still fail)" case_l "$T/mut-failed-rc/reap-abandoned-worktrees.sh"
else
    bad "MUT_FAILED_RC could not be applied — the rc-4 positive control is not being checked"
fi

printf '\n  %d passed, %d failed\n\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
