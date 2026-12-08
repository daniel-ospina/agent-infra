#!/usr/bin/env bash
# ai-4301-lane-declared.test.sh — #4301: the LANE and the SHARD FAMILY are repo facts,
# resolved per repo from a declaration on the base branch — not global defaults.
#
# THE DEFECT. `scripts/admin-merge.sh` defaulted its lane (the workflow file the PR and
# base sides are read from) to `python-ci.yml` and its shard family (the job-name prefix
# the lane-coverage gate compares) to `test`. Both are TORTOISE layouts. A repo whose CI
# lives in `ci.yml` and whose only test job is named `Unit tests` therefore got TWO FALSE
# REFUSALS on a fully green tree (measured: DMeer #1697/#1702, 2026-12-03): an `HTTP 404`
# for a workflow it does not have, then `NOT COMPARABLE … the shard FAMILY selects
# nothing … NONE is named 'test*'`. ⛔ A THIRD LINE IS NOT A REFUSAL AND IS NOT FIXED
# HERE: once BOTH were named by hand that same tree merged, and its success path printed
# `vacuous comparison` — the CORRECT verdict when both sides execute the same family
# (arms (a) and (h) in tests/admin-merge/run.sh assert exactly that). Two guards
# disagreeing about the same tree, decided by whether the operator happened to remember
# two env vars.
#
# THE FIX, and what this file pins (each arm names the mechanism, not the symptom):
#
#   A. `rail_decl_parse` — `.agent-infra-rail.yml`, one `key: value` per line, keys
#      `lane:` (a workflow FILE) and `shard_prefix:` (a job-name prefix). INLINE `#` is
#      PRESERVED for an UNQUOTED `shard_prefix` (real test-job names carry `(#821)`),
#      while a trailing ` # …` on the `lane:` line — and anything after a QUOTED value's
#      closing quote — is a COMMENT, because that is where YAML ends a comment and where
#      it ends a quoted scalar. ⛔ THE COMMENT IS REMOVED BEFORE THE SHAPE ARMS RUN, not
#      as a fallback after they fail: as a fallback a comment containing `/` tripped the
#      traversal arm (both keys dropped) and a comment ENDING in `.yml` made the whole
#      line the lane (a silent value rewrite) — a16/a17/a18 pin all three shapes.
#      ⛔ This last part is a fix, not a nicety: the example this file's own header
#      documented put comments on both lines, was refused as `malformed`, and MALFORMED
#      drops BOTH keys (a12/a13 pin it). Whole-line comments are skipped, unknown keys are
#      ignored, and a MALFORMED value still drops BOTH keys.
#   B. `rail_decl_read` — the fetch is PINNED to the base ref (`-f ref=<base>`). ⛔ This
#      is the arm that matters most: the rail grades a PR, so a PR must not be able to
#      choose the lane that grades it. b1 asserts the pin is present in argv, b2 that an
#      unresolvable base ref reads NOTHING rather than falling back to the head, and b5
#      that the URL is the resolved repo (never an ambient one, never a guessed one).
#      ⛔ AND A FAILED READ IS NOT AN ABSENT DECLARATION (b3/b6/b7/b8): `absent` (a clean
#      404 — the ordinary repo) is a FACT about the repo, `unreadable` (a throttle, a 5xx,
#      a 404 ABOUT THE REF) is a fact about the READ. Both fail closed; only `absent` is
#      allowed to stay quiet.
#   C. `rail_lane_resolve` — the precedence, applied once and PRINTED: `--any-workflow`
#      > `--workflow` > `$CI_FAILURE_SET_WORKFLOW` > the repo's declaration > the built-in
#      default, with `$ADMIN_MERGE_LANE_JOB_PREFIX` above the declaration for the family.
#      c6 is the non-obvious one: `--any-workflow` drops the LANE filter but must NOT
#      lose the declared FAMILY — the family is what the coverage gate compares.
#      ⛔ c9/c9b/c10: an `unreadable` declaration is PRINTED on the happy path and its
#      source line claims nothing about the repo, while an `absent` one stays quiet and
#      there the claim "NOTHING declared" is TRUE.
#   D. `rail_decl_note` — ONE spelling, called by both refusals a wrong default can cause,
#      so the reader learns which value won and why the declaration did not supply it.
#   E. The WIRING: the resolution runs before the lane is used, reads the base ref (never
#      the head), and the help states the precedence.
#
# FAIL-CLOSED IS UNCHANGED and is asserted here, not assumed: no declaration, an
# unreadable one, a malformed one and an empty one all leave today's defaults and today's
# refusal in place (arms a7/a9/a10, b3, c1/c7, and the integration suite's absent-decl
# arm). Nothing in this file weakens the zero-unique gate, the flake re-run, the evidence
# requirement or the family's refusal — it only lets a repo NAME the two facts.
#
# TWELVE MUTATIONS, each proved RED on a named arm (a mutation that changes nothing proves
# nothing, so each is also asserted to have applied EXACTLY once and to still produce a
# lib carrying the code under test):
#   m1 the base-ref PIN dropped from the fetch            → b1 RED (a PR could pick its lane)
#   m2 the DECLARATION placed above `--workflow`          → c3 RED (operator input overruled)
#   m3 `$ADMIN_MERGE_LANE_JOB_PREFIX` placed BELOW the declaration → c5 RED
#   m4 `$CI_FAILURE_SET_WORKFLOW` dropped                 → c4 RED
#   m5 the "declaration NOT used" line removed            → c7 RED (a broken file goes silent)
#   m6 the value RESOLVED but never APPLIED               → c2 RED (prints the right answer)
#   m7 the lane's comment strip applied to the FAMILY too  → a15 RED (a real name truncated)
#   m8 the lane's comment INTERPRETATION removed      → a12/a16/a17 RED (refused, and the
#                                                        whole line becomes the lane)
#   m9 every failed read called `absent`                  → b3 RED (a throttle claims NOTHING)
#   m10 `unreadable` back in the SILENT arm                → c9 RED (a failed read goes quiet)
#   m11 the default's source text made unconditional      → c9b RED (it claims NOTHING declared)
#   m12 the lane's QUOTED-scalar boundary dropped          → a18 RED (a quoted lane + comment
#                                                        stops parsing at all)
#
# ✖ The rail's whole behaviour under the declaration is pinned by
# `tests/admin-merge/run.sh` §#4301 (a green DMeer-shaped tree MERGES with no env and no
# flag; an absent declaration still refuses; a head-only declaration is IGNORED; the two
# guards agree). This file pins the decisions that can be wrong on their own.
#
# Usage: bash tests/ai-4301-lane-declared/run.sh
#        ADMIN_MERGE_SRC=<path>  to point at a MUTANT
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SRC="${ADMIN_MERGE_SRC:-$ROOT/scripts/admin-merge.sh}"
[ -f "$SRC" ] || { echo "❌ no rail at $SRC" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/lane-decl.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
ck()  { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; }

# ── extraction (over the REAL source, never a copy) ─────────────────────────
# A helper's body is taken from `NAME() {` to the first line that is exactly `}`.
# A refactor that moves a seam therefore fails LOUDLY (an empty extraction is
# asserted against before any arm runs) instead of testing nothing.
extract_helper() { # <source> <name>
  awk -v head="$2() {" 'index($0,head)==1{o=1} o{print} o&&/^}$/{exit}' "$1"
}
# The declaration CONSTANTS are file-scope assignments, not part of a function, so
# they are extracted by their own pattern and COUNTED — a renamed constant must not
# leave the lib reading an empty path (which would silently make every arm pass).
extract_globals() { # <source>
  grep -E '^(RAIL_DECL_[A-Z_]+|LANE_SOURCE|SHARD_SOURCE)=' "$1" || true
}

GH_CALLS=""
# The fake `gh` seam. `$GH` is a command NAME in the rail, and a shell function is
# a command name, so the rail's own call resolves here with no PATH shim and no
# copy of the call site.
FAKE_RC=0; FAKE_BODY=""; FAKE_ERR=""
fake_gh() {
  printf '%s\n' "$*" >> "${GH_CALLS:-/dev/null}"
  [ -n "$FAKE_BODY" ] && printf '%s' "$FAKE_BODY"
  [ -n "$FAKE_ERR" ] && printf '%s\n' "$FAKE_ERR" >&2
  return "$FAKE_RC"
}
GH="fake_gh"

build_lib() { # <source> <out>
  local src="$1" out="$2"
  {
    printf '%s\n' 'info()     { printf "%s\n" "$*"; }'
    printf '%s\n' 'say_err()  { printf "%s\n" "$*" >&2; }'
    printf '%s\n' 'GH="fake_gh"'
    extract_globals "$src"
    extract_helper "$src" rail_decl_parse
    extract_helper "$src" rail_decl_read
    extract_helper "$src" rail_lane_resolve
    extract_helper "$src" rail_decl_note
  } > "$out"
}

LIB="$TMP/lib.sh"
build_lib "$SRC" "$LIB"
ck "the lib is non-empty (the extraction found the rail at $SRC)" \
   "$([ -s "$LIB" ] && echo 0 || echo 1)"
for f in rail_decl_parse rail_decl_read rail_lane_resolve rail_decl_note; do
  ck "the lib carries $f (a renamed helper must not leave this suite testing nothing)" \
     "$(grep -q "^$f() {" "$LIB" && echo 0 || echo 1)"
done
DECL_GLOBALS="$(grep -cE '^RAIL_DECL_PATH=' "$LIB" || true)"
ck "the lib carries the declaration constants ($DECL_GLOBALS assignment(s) — the path is assigned EXACTLY once)" \
   "$([ "$DECL_GLOBALS" = "1" ] && echo 0 || echo 1)"

# ── the arms ────────────────────────────────────────────────────────────────
# Each arm SOURCES a lib in a SUBSHELL, so no arm can pass on another arm's state
# (the stale-flag class the parser itself is asserted against in a11).

# ══ PHASE A — the parser ═════════════════════════════════════════════════════
a1() { ( . "$1"
  rail_decl_parse 'lane: ci.yml
shard_prefix: "Unit tests"'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ "$RAIL_DECL_SHARD" = "Unit tests" ] ); }

a2() { ( . "$1"
  # A PARTIAL declaration is legal: each key stands alone, and the one it does not
  # declare keeps its built-in default (said so in RAIL_DECL_WHY, printed on the
  # resolution line as `the built-in default (NOTHING declared this family)`).
  rail_decl_parse 'lane: ci.yml'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ -z "$RAIL_DECL_SHARD" ] \
    && case "$RAIL_DECL_WHY" in *shard_prefix=\<undeclared\>*) true ;; *) false ;; esac ); }

a3() { ( . "$1"
  # ONE layer of matching quotes is stripped (so a value with spaces or a leading
  # `#` can be written either way); inner whitespace is INTENTIONAL and kept.
  rail_decl_parse "shard_prefix: '  Unit tests  '"
  [ "$RAIL_DECL_SHARD" = "  Unit tests  " ] ); }

a4() { ( . "$1"
  # ⛔ INLINE `#` IS DATA. DMeer's real job names carry `(#821)` /
  # `#375 like-before-follow`; cutting at the first `#` would silently truncate the
  # family — the silent narrowing this whole file exists to prevent.
  rail_decl_parse 'shard_prefix: Regression guards — #375 like-before-follow'
  [ "$RAIL_DECL_SHARD" = "Regression guards — #375 like-before-follow" ] ); }

a5() { ( . "$1"
  rail_decl_parse '# a whole-line comment
   # an indented one
lane: ci.yml

shard_prefix: Unit tests'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ "$RAIL_DECL_SHARD" = "Unit tests" ] ); }

a6() { ( . "$1"
  # An UNKNOWN key is not this file's business (forward compatibility), and it must
  # not swallow the keys this rail does read.
  rail_decl_parse 'lane_jobs: [Unit, E2E]
lane: ci.yml
shard_prefix: Unit tests'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ "$RAIL_DECL_SHARD" = "Unit tests" ] ); }

a7() { ( . "$1"
  # ⛔ MALFORMED DROPS BOTH. A half-read declaration would grade with a mix of repo
  # fact (`shard_prefix` read fine) and built-in guess (lane refused) — the operator
  # would see a refusal over a family nobody declared and have no line to blame.
  rail_decl_parse 'lane: CI Suite
shard_prefix: Unit tests'
  [ "$RAIL_DECL_STATUS" = malformed ] && [ -z "$RAIL_DECL_LANE" ] && [ -z "$RAIL_DECL_SHARD" ] ); }

a8() { ( . "$1"
  # A lane that is not a workflow FILE is refused, not passed through: it is joined
  # into `.github/workflows/<lane>` and into a contents URL, so `--workflow`'s
  # display-name tolerance does not apply and a traversal must be UNREPRESENTABLE.
  local v rc=0
  for v in '../../evil.yml' '/etc/x.yml' 'ci/main.yml' 'CISuite' '-ci.yml'; do
    rail_decl_parse "lane: $v"
    [ "$RAIL_DECL_STATUS" = malformed ] && [ -z "$RAIL_DECL_LANE" ] || { rc=1; echo "   accepted '$v' (status=$RAIL_DECL_STATUS)" >&2; }
  done
  return $rc ); }

a9() { ( . "$1"
  rail_decl_parse 'lane:'
  [ "$RAIL_DECL_STATUS" = malformed ] \
    && case "$RAIL_DECL_WHY" in *"declares no value"*) true ;; *) false ;; esac ); }

a10() { ( . "$1"
  # READABLE but declares nothing is its OWN state — never `ok`, and never confused
  # with a failed read (the two have different remedies).
  rail_decl_parse '# only a comment
'
  [ "$RAIL_DECL_STATUS" = empty ] ); }

a11() { ( . "$1"
  # ⛔ A STALE VALUE CANNOT SURVIVE A RE-PARSE. Without the clear-first the second
  # call would answer with the first call's values — the stale-flag class — and every
  # malformed-declaration arm downstream would pass on leftovers.
  rail_decl_parse 'lane: ci.yml
shard_prefix: Unit tests'
  rail_decl_parse 'lane: CI Suite'
  [ "$RAIL_DECL_STATUS" = malformed ] && [ -z "$RAIL_DECL_LANE" ] && [ -z "$RAIL_DECL_SHARD" ] ); }

a12() { ( . "$1"
  # ⛔ THE EXAMPLE THIS FILE ITSELF DOCUMENTED WAS REFUSED (#4301 review, BLOCKING). It
  # wrote both values with a TRAILING INLINE COMMENT; the parser does not strip them, so
  # `lane:` became `ci.yml  # …`, failed the *.yml arm, set `bad`, and MALFORMED dropped
  # BOTH keys — `shard_prefix` included — restoring the two false refusals #4301 exists to
  # remove. This is the exact old header text, copied verbatim from it.
  rail_decl_parse 'lane: ci.yml                  # a workflow FILE name, not a display name
shard_prefix: "Unit tests"    # a job-NAME prefix; quote it if it has spaces'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ "$RAIL_DECL_SHARD" = "Unit tests" ] ); }

a13() { ( . "$1"
  # A COMMENT IS IGNORED, NEVER A RESCUE. What remains must still BE a workflow file, and
  # when it is not, the message must NAME the trailing comment as what it ignored — the
  # old message told the operator that a `.yml` value was not a `.yml` value, which is the
  # misleading-diagnostic class this PR exists to remove.
  rail_decl_parse 'lane: CI Suite  # the display name'
  [ "$RAIL_DECL_STATUS" = malformed ] && [ -z "$RAIL_DECL_LANE" ] \
    && case "$RAIL_DECL_WHY" in *"trailing comment ignored"*) true ;; *) false ;; esac ); }

a14() { ( . "$1"
  # A QUOTED FAMILY ENDS AT ITS CLOSING QUOTE — which is what lets a12's `"Unit tests"  #
  # note` be the family `Unit tests`. The other half of that rule: text after the closing
  # quote that is NOT a comment is neither part of the name nor a comment, so it is
  # DIAGNOSED instead of being silently folded into the family; and an unterminated quote
  # is not silently closed for the operator either.
  rail_decl_parse 'shard_prefix: "Unit tests" extra'
  [ "$RAIL_DECL_STATUS" = malformed ] \
    && case "$RAIL_DECL_WHY" in *"AFTER its closing"*) true ;; *) false ;; esac \
    && rail_decl_parse 'shard_prefix: "Unit tests'
  [ "$RAIL_DECL_STATUS" = malformed ] \
    && case "$RAIL_DECL_WHY" in *"never closes it"*) true ;; *) false ;; esac ); }

a15() { ( . "$1"
  # ⛔ THE COMMENT STRIP IS THE LANE'S, AND A QUOTED FAMILY'S — AN UNQUOTED FAMILY KEEPS
  # EVERY `#`. This is a4 seen from the other side, and it is the arm that stops someone
  # generalising "strip a trailing comment" to the family: a real job name may BE
  # `… #375 like-before-follow`, and cutting it would silently narrow the coverage family.
  rail_decl_parse 'shard_prefix: Regression guards   #375 like-before-follow'
  [ "$RAIL_DECL_STATUS" = ok ] \
    && [ "$RAIL_DECL_SHARD" = "Regression guards   #375 like-before-follow" ] ); }

a16() { ( . "$1"
  # ⛔ THE COMMENT IS REMOVED BEFORE THE SHAPE ARMS RUN, NOT AFTER THEY FAIL. As a
  # FALLBACK it was pre-empted by both arms above it: a comment containing `/` tripped the
  # traversal arm, so MALFORMED dropped BOTH keys — the documented spelling refused for a
  # reason about a character INSIDE a comment (review of 16125b2f3, P1).
  local rc=0
  rail_decl_parse 'lane: ci.yml  # see .github/workflows/ for runners'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] || rc=1
  rail_decl_parse 'lane: ci.yml  # C:\ci\lanes'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] || rc=1
  return $rc ); }

a17() { ( . "$1"
  # ⛔ THE DANGEROUS SHAPE, and the one that makes "interpret BEFORE validate"
  # load-bearing rather than tidy: a comment whose text ENDS in `.yml` made the WHOLE LINE
  # pass the `*.yml` arm, so the rail fetched `.github/workflows/ci.yml  # replaces
  # python-ci.yml` — a silent value rewrite with no diagnostic anywhere. Fail-closed is
  # not a defence here: nothing refused, nothing was said, and the lane simply vanished.
  rail_decl_parse 'lane: ci.yml  # replaces python-ci.yml'
  # ⛔ NO `! case "$RAIL_DECL_LANE" in *'#'*)` HERE ON PURPOSE. It looks like a second
  # assertion but it is a TAUTOLOGY under the equality above (`ci.yml` contains no `#`),
  # so it can never be the decider — an assertion that cannot vary, which is itself a
  # finding. The equality IS the discriminator: the pre-fix parser answered
  # `ci.yml  # replaces python-ci.yml` here, which fails it by construction.
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] ); }

a18() { ( . "$1"
  # A QUOTED LANE ENDS AT ITS CLOSING QUOTE, so a comment after it is a comment — the same
  # delimiter rule the family uses, applied to the key whose `#` THIS IS.
  rail_decl_parse 'lane: "ci.yml"  # the lane'
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] ); }

# ══ PHASE B — the reader (the grading-immunity pin) ══════════════════════════
b1() { ( . "$1"
  # ⛔ THE PIN THAT MATTERS MOST. The fetch MUST carry `ref=<base>`: the declaration is
  # a fact about the ref the merge LANDS INTO, never about the PR head that is graded.
  GH_CALLS="$TMP/b1.calls"; : > "$GH_CALLS"
  FAKE_BODY='lane: ci.yml'; FAKE_RC=0
  rail_decl_read repos/daniel-ospina/DMeer release
  grep -q -- '-f ref=release' "$GH_CALLS" \
    && grep -q 'contents/.agent-infra-rail.yml' "$GH_CALLS" \
    && [ "$RAIL_DECL_LANE" = "ci.yml" ] && [ "$RAIL_DECL_REF" = "release" ] ); }

b2() { ( . "$1"
  # An UNRESOLVABLE base ref reads NOTHING: `main` would be a guess, and the head is
  # the one ref the graded PR controls. Zero `gh` calls is the assertion.
  GH_CALLS="$TMP/b2.calls"; : > "$GH_CALLS"
  FAKE_BODY='lane: ci.yml'; FAKE_RC=0
  rail_decl_read repos/daniel-ospina/DMeer ""
  [ "$RAIL_DECL_STATUS" = unreadable ] && [ ! -s "$GH_CALLS" ] \
    && case "$RAIL_DECL_WHY" in *"NEVER read from the PR head"*) true ;; *) false ;; esac ); }

b3() { ( . "$1"
  # A FAILED read is `unreadable` (fail closed), and gh's own diagnostic is QUOTED.
  # ⛔ RE-POINTED (#4301 review): this arm used a `HTTP 404` fixture, which is the ABSENT
  # case (b6) — so the arm that exists to prove a FAILED read stays loud was itself
  # exercising the quiet one. A throttle/5xx is the failure class: nothing was learned
  # about the repo, so the declaration is unreadable and never "absent".
  GH_CALLS="$TMP/b3.calls"; : > "$GH_CALLS"
  FAKE_BODY=""; FAKE_RC=1; FAKE_ERR='gh: API rate limit exceeded for 1.2.3.4 (HTTP 403)'
  rail_decl_read repos/daniel-ospina/DMeer main
  [ "$RAIL_DECL_STATUS" = unreadable ] && [ -z "$RAIL_DECL_LANE" ] \
    && case "$RAIL_DECL_WHY" in *"ref 'main'"*) true ;; *) false ;; esac \
    && case "$RAIL_DECL_WHY" in *"HTTP 403"*) true ;; *) false ;; esac \
    && case "$RAIL_DECL_WHY" in *"NOT a statement that the repo declares nothing"*) true ;; *) false ;; esac ); }

b6() { ( . "$1"
  # ⛔ A CLEAN 404 IS AN ABSENT DECLARATION, NOT A FAILED READ. "Most repos need none", so
  # this is the ORDINARY answer — and it is a fact ABOUT THE REPO, which is why it is a
  # different state from b3's throttle. Both fail closed; only this one may stay quiet.
  GH_CALLS="$TMP/b6.calls"; : > "$GH_CALLS"
  FAKE_BODY=""; FAKE_RC=1; FAKE_ERR='gh: Not Found (HTTP 404)'
  rail_decl_read repos/daniel-ospina/DMeer main
  [ "$RAIL_DECL_STATUS" = absent ] && [ -z "$RAIL_DECL_LANE" ] \
    && case "$RAIL_DECL_WHY" in *"there is no .agent-infra-rail.yml"*) true ;; *) false ;; esac ); }

b7() { ( . "$1"
  # ⛔ A 404 ABOUT THE REF IS NOT AN ABSENT DECLARATION. gh answers `No commit found for
  # the ref` when the BASE REF is missing/deleted — nothing was learned about the FILE, so
  # reading it as "this repo declares nothing" would be a false statement about the repo
  # on the merging path, which is the defect (finding 2) in its other shape.
  GH_CALLS="$TMP/b7.calls"; : > "$GH_CALLS"
  FAKE_BODY=""; FAKE_RC=1; FAKE_ERR='gh: No commit found for the ref nope (HTTP 404)'
  rail_decl_read repos/daniel-ospina/DMeer nope
  [ "$RAIL_DECL_STATUS" = unreadable ] && [ -z "$RAIL_DECL_LANE" ] \
    && case "$RAIL_DECL_WHY" in *"FAILED"*) true ;; *) false ;; esac ); }

b8() { ( . "$1"
  # A READ THAT SUCCEEDED WITH AN EMPTY BODY IS A ZERO-BYTE FILE — it EXISTS and declares
  # nothing (`empty`), it is not a failed read. Routing it through the failure arm would
  # report a throttle that never happened.
  GH_CALLS="$TMP/b8.calls"; : > "$GH_CALLS"
  FAKE_BODY=""; FAKE_RC=0; FAKE_ERR=""
  rail_decl_read repos/daniel-ospina/DMeer main
  [ "$RAIL_DECL_STATUS" = empty ] && [ -z "$RAIL_DECL_LANE" ] \
    && case "$RAIL_DECL_WHY" in *"READABLE but declares neither"*) true ;; *) false ;; esac ); }

b4() { ( . "$1"
  # read → parse, end to end: a body the fake serves becomes the two repo facts.
  GH_CALLS="$TMP/b4.calls"; : > "$GH_CALLS"
  FAKE_BODY='# the repo rail facts
lane: ci.yml
shard_prefix: "Unit tests"
'; FAKE_RC=0
  rail_decl_read repos/daniel-ospina/DMeer main
  [ "$RAIL_DECL_STATUS" = ok ] && [ "$RAIL_DECL_LANE" = "ci.yml" ] \
    && [ "$RAIL_DECL_SHARD" = "Unit tests" ] ); }

b5() { ( . "$1"
  # ⛔ THE SLUG ARRIVES ALREADY PREFIXED (#1569) and an unset one must leave gh's OWN
  # `{owner}/{repo}` placeholder in place — never a guessed slug, which would read
  # ANOTHER repo's declaration and grade this one with it. The helper must not prefix
  # the slug a second time either: `repos/repos/…` 404s, and an empty body reads as
  # "no declaration", silently restoring the built-in defaults.
  GH_CALLS="$TMP/b5.calls"; : > "$GH_CALLS"
  FAKE_BODY=""; FAKE_RC=1
  rail_decl_read "" main
  grep -q 'repos/{owner}/{repo}/contents/.agent-infra-rail.yml' "$GH_CALLS" \
    && ! grep -q 'repos/daniel-ospina' "$GH_CALLS" ); }

# ══ PHASE C — the resolver (precedence + what it PRINTS) ════════════════════
# `resolve_state` is the common fixture: one env-only world, then the arm asks.
c1() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=unreadable RAIL_DECL_LANE="" RAIL_DECL_SHARD="" RAIL_DECL_WHY="no file"
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = python-ci.yml ] && [ "$LANE_JOB_PREFIX" = test ] \
    && [ "$LANE_SOURCE" = default ] && [ "$SHARD_SOURCE" = default ] \
    && case "$out" in *"lane from the built-in default"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the built-in default"*) true ;; *) false ;; esac ); }

c2() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="Unit tests" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = "ci.yml" ] && [ "$LANE_JOB_PREFIX" = "Unit tests" ] \
    && [ "$LANE_SOURCE" = declaration ] && [ "$SHARD_SOURCE" = declaration ] \
    && case "$out" in *"lane from the repo's declaration (main:.agent-infra-rail.yml"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the repo's declaration"*) true ;; *) false ;; esac ); }

c3() { ( . "$1"
  # An EXPLICIT selector outranks the declaration: the operator is looking at the repo
  # now, the declaration may be stale.
  WORKFLOW=other.yml LANE_WORKFLOW_EXPLICIT=1 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="Unit tests" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = other.yml ] && [ "$LANE_SOURCE" = flag ] \
    && case "$out" in *"--workflow (explicit)"*) true ;; *) false ;; esac ); }

c4() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW=env.yml ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="Unit tests" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve >/dev/null
  [ "$WORKFLOW" = env.yml ] && [ "$LANE_SOURCE" = env ] ); }

c5() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=zzz LANE_JOB_PREFIX_EXPLICIT=1
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=zzz
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="Unit tests" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve >/dev/null
  [ "$LANE_JOB_PREFIX" = zzz ] && [ "$SHARD_SOURCE" = env ] ); }

c6() { ( . "$1"
  # ⛔ `--any-workflow` DROPS THE LANE FILTER — IT DOES NOT DROP THE FAMILY. The family
  # is what the lane-coverage gate compares, so losing it here would turn the opt-out
  # into a silent widening of the coverage gate too.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=1
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="Unit tests" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$LANE_SOURCE" = any-workflow ] && [ "$LANE_JOB_PREFIX" = "Unit tests" ] \
    && case "$out" in *"filter dropped"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the repo's declaration"*) true ;; *) false ;; esac ); }

c7() { ( . "$1"
  # A declaration that was READ and NOT used is never silent: the repo owner would
  # otherwise believe a broken file is in force, and the fallback would look like a
  # working declaration until a green PR was refused.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=malformed RAIL_DECL_LANE="" RAIL_DECL_SHARD="" RAIL_DECL_REF=main \
    RAIL_DECL_WHY="'lane: CI Suite' is not a workflow FILE name"
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = python-ci.yml ] && [ "$LANE_JOB_PREFIX" = test ] \
    && case "$out" in *"the repo declaration was NOT used (malformed)"*) true ;; *) false ;; esac ); }

c8() { ( . "$1"
  # A PARTIAL declaration: the lane from the repo, the family from the built-in default,
  # and NO "not used" warning (the file was used). The source line is what makes the
  # default family visible rather than implied.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=ok RAIL_DECL_LANE=ci.yml RAIL_DECL_SHARD="" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = "ci.yml" ] && [ "$LANE_JOB_PREFIX" = test ] && [ "$SHARD_SOURCE" = default ] \
    && ! case "$out" in *"was NOT used"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the built-in default (NOTHING declared this family)"*) true ;; *) false ;; esac ); }

c9() { ( . "$1"
  # ⛔ A FAILED READ IS NOT SILENT ON THE HAPPY PATH (#4301 review, BLOCKING). A throttle /
  # 5xx / outage graded with the built-in default AND printed only "lane from the built-in
  # default (NOTHING declared this lane)" — so on the ONE path where a merge proceeds and
  # nobody re-examines it, the log made a false statement about the repo and the operator
  # could not tell a broken declaration from no declaration. The "NOT used" line carries
  # gh's diagnostic.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=unreadable RAIL_DECL_LANE="" RAIL_DECL_SHARD="" RAIL_DECL_REF=main \
    RAIL_DECL_WHY="the read of .agent-infra-rail.yml at ref 'main' (the base branch) FAILED — that is NOT a statement that the repo declares nothing (gh said: gh: API rate limit exceeded (HTTP 403))"
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  [ "$WORKFLOW" = python-ci.yml ] && [ "$LANE_SOURCE" = default ] \
    && case "$out" in *"the repo declaration was NOT used (unreadable)"*) true ;; *) false ;; esac \
    && case "$out" in *"HTTP 403"*) true ;; *) false ;; esac ); }

c9b() { ( . "$1"
  # ⛔ …AND IT MAKES NO CLAIM ABOUT THE REPO, in EITHER half. Printing the "NOT used" line
  # while the source line still says "(NOTHING declared this lane)" leaves the louder false
  # statement standing, and the source line is the one an operator quotes back.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=unreadable RAIL_DECL_LANE="" RAIL_DECL_SHARD="" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  ! case "$out" in *"NOTHING declared this lane"*) true ;; *) false ;; esac \
    && ! case "$out" in *"NOTHING declared this family"*) true ;; *) false ;; esac \
    && case "$out" in *"lane from the built-in default (the repo declaration could NOT be READ"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the built-in default (the repo declaration could NOT be READ"*) true ;; *) false ;; esac ); }

c10() { ( . "$1"
  # THE OTHER HALF, and the reason c9 is not just "print everything": an ABSENT
  # declaration — the ordinary repo — STAYS QUIET on the happy path, and there the source
  # line's "NOTHING declared" is TRUE. Making the failure loud must not make the routine
  # case noisy.
  WORKFLOW=python-ci.yml LANE_WORKFLOW_EXPLICIT=0 ANY_WORKFLOW=0
  LANE_JOB_PREFIX=test LANE_JOB_PREFIX_EXPLICIT=0
  CI_FAILURE_SET_WORKFLOW="" ADMIN_MERGE_LANE_JOB_PREFIX=""
  RAIL_DECL_STATUS=absent RAIL_DECL_LANE="" RAIL_DECL_SHARD="" RAIL_DECL_REF=main RAIL_DECL_WHY=x
  rail_lane_resolve > "$TMP/resolve.out" 2>&1
  out="$(cat "$TMP/resolve.out")"
  ! case "$out" in *"was NOT used"*) true ;; *) false ;; esac \
    && case "$out" in *"lane from the built-in default (NOTHING declared this lane)"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family from the built-in default (NOTHING declared this family)"*) true ;; *) false ;; esac ); }

# ══ PHASE D — the refusal note (ONE spelling) ═══════════════════════════════
d1() { ( . "$1"
  WORKFLOW=ci.yml LANE_SOURCE_TXT="the repo's declaration (main:.agent-infra-rail.yml, read from the base branch)"
  LANE_JOB_PREFIX="Unit tests" SHARD_SOURCE_TXT="the repo's declaration (main:.agent-infra-rail.yml, read from the base branch)"
  RAIL_DECL_STATUS=ok RAIL_DECL_WHY=x RAIL_DECL_REF=main RAIL_DECL_PATH=.agent-infra-rail.yml
  out="$(rail_decl_note 2>&1)"
  case "$out" in *"lane 'ci.yml'"*) true ;; *) false ;; esac \
    && case "$out" in *"shard family 'Unit tests*'"*) true ;; *) false ;; esac \
    && ! case "$out" in *"did NOT supply it"*) true ;; *) false ;; esac ); }

d2() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_SOURCE_TXT="the built-in default (NOTHING declared this lane)"
  LANE_JOB_PREFIX=test SHARD_SOURCE_TXT="the built-in default (NOTHING declared this family)"
  RAIL_DECL_STATUS=unreadable RAIL_DECL_REF=main RAIL_DECL_PATH=.agent-infra-rail.yml \
    RAIL_DECL_WHY="the read of .agent-infra-rail.yml at ref 'main' (the base branch) returned NOTHING (gh said: HTTP 404)"
  out="$(rail_decl_note 2>&1)"
  case "$out" in *"main:.agent-infra-rail.yml"*) true ;; *) false ;; esac \
    && case "$out" in *"did NOT supply it"*"returned NOTHING"*) true ;; *) false ;; esac ); }

d3() { ( . "$1"
  WORKFLOW=python-ci.yml LANE_SOURCE_TXT="the built-in default (NOTHING declared this lane)"
  LANE_JOB_PREFIX=test SHARD_SOURCE_TXT="the built-in default (NOTHING declared this family)"
  RAIL_DECL_STATUS=malformed RAIL_DECL_REF=main RAIL_DECL_PATH=.agent-infra-rail.yml \
    RAIL_DECL_WHY="the declaration is MALFORMED"
  out="$(rail_decl_note 2>&1)"
  case "$out" in *"MALFORMED"*) true ;; *) false ;; esac ); }

# ── run the real-lib arms ───────────────────────────────────────────────────
echo "── A. the declaration parser (rail_decl_parse)"
ck "(a1) a well-formed body yields both repo facts"                       "$(a1 "$LIB" && echo 0 || echo 1)"
ck "(a2) a PARTIAL body is legal — the undeclared key keeps its default"  "$(a2 "$LIB" && echo 0 || echo 1)"
ck "(a3) one layer of matching quotes is stripped, inner spaces kept"      "$(a3 "$LIB" && echo 0 || echo 1)"
ck "(a4) ⛔ an INLINE '#' is DATA (a real job name carries '#821')"        "$(a4 "$LIB" && echo 0 || echo 1)"
ck "(a5) comments and blank lines are skipped"                            "$(a5 "$LIB" && echo 0 || echo 1)"
ck "(a6) an UNKNOWN key is ignored and does not swallow the known ones"   "$(a6 "$LIB" && echo 0 || echo 1)"
ck "(a7) ⛔ a MALFORMED value drops BOTH keys (no repo-fact/guess mix)"    "$(a7 "$LIB" && echo 0 || echo 1)"
ck "(a8) a non-FILE lane (path, traversal, absolute, display name, dash) is refused — all five" \
   "$(a8 "$LIB" && echo 0 || echo 1)"
ck "(a9) an empty \`lane:\` value is malformed, and says so"                "$(a9 "$LIB" && echo 0 || echo 1)"
ck "(a10) a readable file that declares nothing is \`empty\`, never \`ok\`"  "$(a10 "$LIB" && echo 0 || echo 1)"
ck "(a11) ⛔ a previous parse cannot survive a re-parse (stale-value class)" "$(a11 "$LIB" && echo 0 || echo 1)"
ck "(a12) ⛔ the example this file DOCUMENTED (trailing comments on both lines) parses" "$(a12 "$LIB" && echo 0 || echo 1)"
ck "(a13) a comment is ignored, never a rescue — and the refusal NAMES it" "$(a13 "$LIB" && echo 0 || echo 1)"
ck "(a14) a quoted family ends at its closing quote; stray text / an unclosed quote are DIAGNOSED" "$(a14 "$LIB" && echo 0 || echo 1)"
ck "(a15) ⛔ an UNQUOTED family keeps every '#' (the strip is the lane's, never the family's)" "$(a15 "$LIB" && echo 0 || echo 1)"
ck "(a16) ⛔ a lane COMMENT containing '/' or '\\' does not trip the traversal arm" "$(a16 "$LIB" && echo 0 || echo 1)"
ck "(a17) ⛔ a lane comment ENDING in '.yml' is a comment, never the lane value" "$(a17 "$LIB" && echo 0 || echo 1)"
ck "(a18) a QUOTED lane ends at its closing quote (a comment after it is a comment)" "$(a18 "$LIB" && echo 0 || echo 1)"

echo "── B. the reader (rail_decl_read) — read from the BASE, never the head"
ck "(b1) ⛔ the fetch is PINNED to the base ref ('-f ref=release' in argv)" "$(b1 "$LIB" && echo 0 || echo 1)"
ck "(b2) ⛔ an unresolvable base ref reads NOTHING (ZERO gh calls)"        "$(b2 "$LIB" && echo 0 || echo 1)"
ck "(b3) a FAILED read (throttle/5xx) is \`unreadable\`, quotes gh, and claims nothing about the repo" "$(b3 "$LIB" && echo 0 || echo 1)"
ck "(b4) a served body reaches the parser end to end"                     "$(b4 "$LIB" && echo 0 || echo 1)"
ck "(b5) the URL names the RESOLVED repo — never a guessed one"           "$(b5 "$LIB" && echo 0 || echo 1)"
ck "(b6) ⛔ a CLEAN 404 is \`absent\` — the ordinary repo, a fact and not a failure" "$(b6 "$LIB" && echo 0 || echo 1)"
ck "(b7) ⛔ a 404 ABOUT THE REF (\`No commit found for the ref\`) is NOT absent" "$(b7 "$LIB" && echo 0 || echo 1)"
ck "(b8) a successful read with an EMPTY body is a zero-byte file → \`empty\`, not a failure" "$(b8 "$LIB" && echo 0 || echo 1)"

echo "── C. the resolution order (rail_lane_resolve)"
ck "(c1) no declaration → both built-in defaults, and BOTH sources say so" "$(c1 "$LIB" && echo 0 || echo 1)"
ck "(c2) a declaration → both values, printed with its ref and path"      "$(c2 "$LIB" && echo 0 || echo 1)"
ck "(c3) --workflow outranks the declaration"                             "$(c3 "$LIB" && echo 0 || echo 1)"
ck "(c4) \$CI_FAILURE_SET_WORKFLOW outranks the declaration"               "$(c4 "$LIB" && echo 0 || echo 1)"
ck "(c5) \$ADMIN_MERGE_LANE_JOB_PREFIX outranks the declaration"           "$(c5 "$LIB" && echo 0 || echo 1)"
ck "(c6) ⛔ --any-workflow drops the LANE filter but KEEPS the declared FAMILY" "$(c6 "$LIB" && echo 0 || echo 1)"
ck "(c7) ⛔ a malformed declaration falls back AND says it was NOT used"    "$(c7 "$LIB" && echo 0 || echo 1)"
ck "(c8) a partial declaration names the defaulted half on its source line" "$(c8 "$LIB" && echo 0 || echo 1)"
ck "(c9) ⛔ a FAILED read is NOT SILENT on the happy path (and quotes gh)"    "$(c9 "$LIB" && echo 0 || echo 1)"
ck "(c9b) ⛔ …and its source line never claims the repo declares nothing"    "$(c9b "$LIB" && echo 0 || echo 1)"
ck "(c10) ⛔ an ABSENT declaration still stays quiet, and there the claim is TRUE" "$(c10 "$LIB" && echo 0 || echo 1)"

echo "── D. the refusal note (rail_decl_note)"
ck "(d1) an \`ok\` declaration prints both provenances and no complaint"    "$(d1 "$LIB" && echo 0 || echo 1)"
ck "(d2) an \`unreadable\` one names the ref, the path and WHY"             "$(d2 "$LIB" && echo 0 || echo 1)"
ck "(d3) a \`malformed\` one names that state"                              "$(d3 "$LIB" && echo 0 || echo 1)"
# ⛔ ONE SPELLING, TWO CALL SITES. Both refusals a wrong default can cause must consult
# the SAME helper — a second, hand-rolled provenance line is how the two drift apart and
# the reader learns two different stories about one merge. The count is of BARE STATEMENT
# lines (the helper alone on its line), so a comment or a mention in a docstring cannot
# inflate it and a hand-rolled replacement cannot hide behind one.
N_NOTE_SITES="$(grep -cE '^[[:space:]]*rail_decl_note[[:space:]]*$' "$SRC" || true)"
ck "(d4) rail_decl_note is CALLED from exactly 2 refusal sites (found $N_NOTE_SITES)" \
   "$([ "$N_NOTE_SITES" = "2" ] && echo 0 || echo 1)"
ck "(d4b) …and it is DEFINED once (a second copy would let the two drift apart)" \
   "$([ "$(grep -cE '^rail_decl_note\(\) \{' "$SRC" || true)" = "1" ] && echo 0 || echo 1)"

echo "── E. the wiring (source-level pins)"
ck "(e1) RAIL_DECL_PATH is assigned exactly once (no second spelling of the path)" \
   "$([ "$(grep -cE '^RAIL_DECL_PATH=' "$SRC" || true)" = "1" ] && echo 0 || echo 1)"
LN_RESOLVE="$(grep -n '^  rail_lane_resolve$' "$SRC" | head -1 | cut -d: -f1)"
LN_WFARGS="$(grep -n '^  local wf_args=() lane=' "$SRC" | head -1 | cut -d: -f1)"
ck "(e2) the resolution runs BEFORE the lane is turned into wf_args (resolve=$LN_RESOLVE < wf_args=$LN_WFARGS)" \
   "$([ -n "$LN_RESOLVE" ] && [ -n "$LN_WFARGS" ] && [ "$LN_RESOLVE" -lt "$LN_WFARGS" ] && echo 0 || echo 1)"
LN_READ="$(grep -n '^  rail_decl_read ' "$SRC" | head -1 | cut -d: -f1)"
ck "(e3) the read happens BEFORE the resolution (read=$LN_READ < resolve=$LN_RESOLVE)" \
   "$([ -n "$LN_READ" ] && [ -n "$LN_RESOLVE" ] && [ "$LN_READ" -lt "$LN_RESOLVE" ] && echo 0 || echo 1)"
# ⛔ THIS PIN WAS VACUOUS AND IS NOW MEASURED (review finding, P1). It used to ask "is
# there a `resolve_base_ref` anywhere AFTER the `rail_decl_read` line" — which an
# unrelated later call site satisfies, so BOTH of these mutants passed the whole suite:
# a HARD-CODED base (a PR targeting `release` graded by main's declaration) and no base
# resolved at all. The pin now asserts the ASSIGNMENT itself, and the integration arm
# (d2) in tests/admin-merge/run.sh proves it end-to-end with a non-main base.
DECL_ASSIGN="$(grep -B8 '^  rail_decl_read ' "$SRC" | grep -E '^  decl_base=' | head -1)"
ck "(e4) ⛔ the base ref is resolved FOR the read — the declaration is never read from the head" \
   "$(printf '%s' "$DECL_ASSIGN" | grep -q 'resolve_base_ref "\$PR"' && echo 0 || echo 1)"
ck "(e4b) ⛔ …and decl_base is never a LITERAL (a hard-coded base grades other branches with this branch's file)" \
   "$(printf '%s' "$DECL_ASSIGN" | grep -qE 'decl_base="[^$]' && echo 1 || echo 0)"
ck "(e4c) ⛔ …and never the PR HEAD (no head-ref spelling is joined into decl_base)" \
   "$(printf '%s' "$DECL_ASSIGN" | grep -qE '(HEAD|headRefOid|head)' && echo 1 || echo 0)"
HELP="$(bash "$SRC" 2>&1 | head -1400)"
help_has() { case "$HELP" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
e5() { help_has '.agent-infra-rail.yml' && help_has 'baseRefName' && help_has 'DECLARATION on the BASE branch'; }
e6() { help_has 'shard_prefix:'; }
ck "(e5) --help states the resolution ORDER and the base-branch pin" \
   "$(e5 && echo 0 || echo 1)"
ck "(e6) --help names the shard declaration too (a repo can fix the family without env)" \
   "$(e6 && echo 0 || echo 1)"

# ── MUTATIONS ───────────────────────────────────────────────────────────────
# Each mutation is applied to a COPY of the real source with an awk edit that must
# match EXACTLY once (a silent no-op mutation would prove nothing), the mutant must
# still parse and still yield a lib carrying the code under test, and then a NAMED
# arm must go RED against it.
mutate() { # <out> <awk-file-that-must-edit-once>  (awk program given as $2)
  local out="$1" prog="$2"
  awk "$prog" "$SRC" > "$out"
}
mut_ok() { # <label> <mutant> <seam-grep>
  ck "$1 the mutation applies to a parseable mutant carrying the seam" \
     "$(bash -n "$2" 2>/dev/null && grep -q "$3" "$2" && echo 0 || echo 1)"
}
mut_red() { # <label> <arm-fn> <mutlib>  — the arm MUST fail there
  if "$2" "$3" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi
}

echo "── MUTATIONS (each proved RED on a named arm)"

# m1 — the base-ref PIN dropped from the fetch. This is the grading-immunity defect:
# without `-f ref=<base>` the contents API answers for the DEFAULT branch, so a branch
# whose head carries a declaration decides its own grade on other branches' PRs.
M1="$TMP/m1.sh"
awk '
  $0 ~ /-f "ref=\$ref"/ {
    # strip ONLY the ref pin, leaving the contents URL under test intact
    gsub(/-f "ref=\$ref" /, ""); n++; print; next
  }
  { print }
  END { exit (n == 1 ? 0 : 1) }
' "$SRC" > "$M1"
M1_RC=$?
ck "(m1) the mutation applied EXACTLY once (the ref pin was present to remove)" "$M1_RC"
M1LIB="$TMP/m1-lib.sh"; build_lib "$M1" "$M1LIB"
mut_ok "(m1)" "$M1" 'rail_decl_read() {'
mut_red "(m1) ⛔ the base-ref PIN removed → (b1) is RED (a PR could choose its own lane)" b1 "$M1LIB"

# m2 — the `--workflow` branch DISABLED, i.e. the declaration placed ABOVE the operator's
# explicit selector. That is the precedence backwards: a repo file would silently overrule
# a person looking at the repo now, and the printed source line would say so only to
# someone who read it.
M2="$TMP/m2.sh"
awk '
  $0 ~ /elif \[ "\$\{LANE_WORKFLOW_EXPLICIT:-0\}" -eq 1 \]; then/ { print "  elif false; then"; n++; next }
  { print }
  END { exit (n == 1 ? 0 : 1) }
' "$SRC" > "$M2"
M2_RC=$?
ck "(m2) the mutation applied EXACTLY once (the selector branch was present to disable)" "$M2_RC"
M2LIB="$TMP/m2-lib.sh"; build_lib "$M2" "$M2LIB"
mut_ok "(m2)" "$M2" 'rail_lane_resolve() {'
mut_red "(m2) the DECLARATION placed above --workflow → (c3) is RED (operator input overruled)" c3 "$M2LIB"

# m3 — the FAMILY's explicit env below the declaration.
M3="$TMP/m3.sh"
mutate "$M3" '{
  if (index($0, "if [ \"${LANE_JOB_PREFIX_EXPLICIT:-0}\" -eq 1 ]; then") > 0) { print "  if false; then"; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M3_RC=$?
ck "(m3) the mutation applied EXACTLY once (the family override was present to remove)" "$M3_RC"
M3LIB="$TMP/m3-lib.sh"; build_lib "$M3" "$M3LIB"
mut_ok "(m3)" "$M3" 'rail_lane_resolve() {'
mut_red "(m3) \$ADMIN_MERGE_LANE_JOB_PREFIX placed BELOW the declaration → (c5) is RED" c5 "$M3LIB"

# m4 — $CI_FAILURE_SET_WORKFLOW precedence dropped.
M4="$TMP/m4.sh"
mutate "$M4" '{
  if (index($0, "elif [ -n \"${CI_FAILURE_SET_WORKFLOW:-}\" ]; then") > 0) { print "  elif false; then"; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M4_RC=$?
ck "(m4) the mutation applied EXACTLY once" "$M4_RC"
M4LIB="$TMP/m4-lib.sh"; build_lib "$M4" "$M4LIB"
mut_ok "(m4)" "$M4" 'rail_lane_resolve() {'
mut_red "(m4) \$CI_FAILURE_SET_WORKFLOW dropped → (c4) is RED" c4 "$M4LIB"

# m5 — the "declaration NOT used" line removed: a broken declaration goes SILENT and
# the operator keeps believing it is in force.
M5="$TMP/m5.sh"
mutate "$M5" '{
  if (index($0, "the repo declaration was NOT used") > 0) { n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M5_RC=$?
ck "(m5) the mutation applied EXACTLY once" "$M5_RC"
M5LIB="$TMP/m5-lib.sh"; build_lib "$M5" "$M5LIB"
mut_ok "(m5)" "$M5" 'rail_lane_resolve() {'
mut_red "(m5) ⛔ the 'NOT used' line removed → (c7) is RED (a malformed file goes silent)" c7 "$M5LIB"

# m6 — the value RESOLVED but never APPLIED: the rail would PRINT the right lane and
# then read the old one — the worst shape, because the log agrees with nobody.
M6="$TMP/m6.sh"
mutate "$M6" '{
  if (index($0, "    WORKFLOW=\"$RAIL_DECL_LANE\"") > 0) { n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M6_RC=$?
ck "(m6) the mutation applied EXACTLY once" "$M6_RC"
M6LIB="$TMP/m6-lib.sh"; build_lib "$M6" "$M6LIB"
mut_ok "(m6)" "$M6" 'rail_lane_resolve() {'
mut_red "(m6) the declaration RESOLVED but not APPLIED → (c2) is RED" c2 "$M6LIB"

# m7 — the LANE's trailing-comment strip applied to the FAMILY as well. That is the
# "tidy up the asymmetry" edit, and it SILENTLY NARROWS the coverage family: a real job
# name may itself carry ` #375 …`, so the family would be cut where the name starts. a15
# pins the unquoted rule and a4 pins the same shape from the parser's side.
M7="$TMP/m7.sh"
mutate "$M7" '{
  if (index($0, "shard_v=\"${val}\"") > 0) { print "          shard_v=\"${val%%[[:space:]]#*}\""; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M7_RC=$?
ck "(m7) the mutation applied EXACTLY once (the shard's raw take was present)" "$M7_RC"
M7LIB="$TMP/m7-lib.sh"; build_lib "$M7" "$M7LIB"
mut_ok "(m7)" "$M7" 'rail_decl_parse() {'
mut_red "(m7) ⛔ the lane's comment strip applied to the FAMILY → (a15) is RED (a real name is truncated)" a15 "$M7LIB"

# m8 — the lane's comment INTERPRETATION removed (`lane_v` takes the raw value unchanged),
# i.e. the documented example is refused again AND the whole line becomes the lane. It
# reddens THREE arms because interpretation gates three shapes: a12 (the header's own
# example), a16 (a `/` inside a comment), a17 (a comment ending in `.yml` — the silent
# value rewrite).
M8="$TMP/m8.sh"
mutate "$M8" '{
  if (index($0, "lane_v=\"${val_raw%%[[:space:]]#*}\"") > 0) { print "            lane_v=\"$val_raw\""; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M8_RC=$?
ck "(m8) the mutation applied EXACTLY once (the lane's comment interpretation was present)" "$M8_RC"
M8LIB="$TMP/m8-lib.sh"; build_lib "$M8" "$M8LIB"
mut_ok "(m8)" "$M8" 'rail_decl_parse() {'
mut_red "(m8) ⛔ the lane's trailing-comment interpretation removed → (a12) is RED (the documented example is refused)" a12 "$M8LIB"
mut_red "(m8) ⛔ …and → (a16) is RED (a '/' inside a comment trips the traversal arm)" a16 "$M8LIB"
mut_red "(m8) ⛔ …and → (a17) is RED (the whole line becomes the lane)" a17 "$M8LIB"

# m9 — EVERY failed read classified `absent`. That is finding 2's exact before-state in
# its most dangerous shape: a throttle/5xx becomes "this repo declares nothing", which is
# both a false statement about the repo and the state that stays QUIET on the happy path.
M9="$TMP/m9.sh"
mutate "$M9" '{
  if (index($0, "*)                               RAIL_DECL_STATUS=\"unreadable\" ;;") > 0) {
    print "      *)                               RAIL_DECL_STATUS=\"absent\" ;;"; n++; next
  }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M9_RC=$?
ck "(m9) the mutation applied EXACTLY once (the failure arm was present)" "$M9_RC"
M9LIB="$TMP/m9-lib.sh"; build_lib "$M9" "$M9LIB"
mut_ok "(m9)" "$M9" 'rail_decl_read() {'
mut_red "(m9) ⛔ every failed read called \`absent\` → (b3) is RED (a throttle claims the repo declares nothing)" b3 "$M9LIB"

# m10 — `unreadable` put BACK into the silent arm. The merge still proceeds on the
# default (fail closed is untouched); what dies is the operator's ability to tell a broken
# read from an absent declaration on the path where nobody re-examines it.
M10="$TMP/m10.sh"
mutate "$M10" '{
  if (index($0, "    ok | absent) : ;;") > 0) { print "    ok | absent | unreadable) : ;;"; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M10_RC=$?
ck "(m10) the mutation applied EXACTLY once (the silent arm was present)" "$M10_RC"
M10LIB="$TMP/m10-lib.sh"; build_lib "$M10" "$M10LIB"
mut_ok "(m10)" "$M10" 'rail_lane_resolve() {'
mut_red "(m10) ⛔ \`unreadable\` back in the SILENT arm → (c9) is RED (a failed read goes quiet)" c9 "$M10LIB"

# m11 — the default's SOURCE text made unconditional. The "NOT used" line still prints,
# so c9 still passes; what returns is the FALSE CLAIM on the line an operator quotes back.
M11="$TMP/m11.sh"
mutate "$M11" '{
  if (index($0, "  if [ \"${RAIL_DECL_STATUS:-}\" = \"unreadable\" ]; then") > 0) { print "  if false; then"; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M11_RC=$?
ck "(m11) the mutation applied EXACTLY once (the read-failure source branch was present)" "$M11_RC"
M11LIB="$TMP/m11-lib.sh"; build_lib "$M11" "$M11LIB"
mut_ok "(m11)" "$M11" 'rail_lane_resolve() {'
mut_red "(m11) ⛔ the default source text made unconditional → (c9b) is RED (it claims the repo declares nothing)" c9b "$M11LIB"

# m12 — the lane's QUOTED-scalar boundary dropped (the value taken post-quote-strip instead
# of up to its closing quote). A quoted lane with a comment then stops being a lane at all,
# so the ONE spelling that works for both keys — a quoted scalar ends where its quote ends —
# is what makes `lane: "ci.yml"  # a note` mean `ci.yml`.
M12="$TMP/m12.sh"
mutate "$M12" '{
  if (index($0, "lane_v=\"${rest%%\"$q\"*}\"") > 0) { print "                lane_v=\"$val\""; n++; next }
  print
}
END { exit (n == 1 ? 0 : 1) }'
M12_RC=$?
ck "(m12) the mutation applied EXACTLY once (the quoted-lane boundary was present)" "$M12_RC"
M12LIB="$TMP/m12-lib.sh"; build_lib "$M12" "$M12LIB"
mut_ok "(m12)" "$M12" 'rail_decl_parse() {'
mut_red "(m12) ⛔ the quoted-lane boundary dropped → (a18) is RED (a quoted lane + comment stops parsing)" a18 "$M12LIB"

if [ "$FAIL" -gt 0 ]; then
  echo "❌ $FAIL of $PASS checks failed"
  exit 1
fi
echo "✅ all $PASS lane-declaration checks passed"
