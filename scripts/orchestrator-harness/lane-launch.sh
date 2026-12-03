#!/usr/bin/env bash
# lane-launch.sh — the LAUNCHER for a lane-loop turn loop: it writes the launch record BEFORE any
# work, then execs the loop (#4272).
#
# WHY A SEPARATE LAUNCHER, and why the record cannot be the loop's own first line.
# The measured population in #4272 is lanes that leave NO artifact at all or a 0-byte one. Reproduced
# against the real loop (see docs/ops/lane-launch-record.md §1):
#   (a) the launcher died before the loop executed   → artifact 0 bytes (redirection created it) or
#                                                      artifact ABSENT (the exec session never ran)
#   (b) the premise check refused                    → 66 bytes: `LANE-DONE: BLOCKED`   ⇒ writes bytes
#   (c) the brief was not readable on the box        → 151 bytes: `turn 1 started` first ⇒ writes bytes
#   (d) the binary was missing                       → 133 bytes: `LANE-DONE: BLOCKED`  ⇒ writes bytes
# So (b), (c) and (d) are EXCLUDED by the 0-byte signature, and what remains is (a) — plus two paths
# the issue's list did not have, both of which wrote nothing at all: the `set -u` argv crash, and an
# unwritable artifact with every turn still running. All of them have one property in common: nothing
# was written before the loop's first act, so "never started" and "started and died" were the same
# observation. A record written by the LOOP cannot separate those; only a record written by the thing
# that execs the loop can. Hence this file, and the state table in the doc:
#
#   no LANE-LAUNCH and no LANE-LOOP-ENTER  →  NEVER STARTED  (absent or 0-byte artifact)
#   LANE-LAUNCH, no LANE-LOOP-ENTER        →  LAUNCHED, the loop never got to its first act
#   LANE-LOOP-ENTER, no `turn 1 started`   →  ENTERED, no turn ever ran (named refusal or a kill)
#   `lane-state between-turns …`           →  BETWEEN TURNS (no pid probe; the line is the answer)
#   `LANE-EXIT rc=<n>`                     →  TERMINAL, with the lane's real exit status
#
# ⛔ IT DOES NOT TOUCH THE TURN LOOP'S BUDGET OR RETRY SHAPE (#4272 §5) — it passes both through
# untouched — and it is not a liveness CHECK: it adds no reporter, it writes one record.
# ⛔ AND IT NEVER ASKS THE PROCESS TABLE ANYTHING. `ps` appears once, only to classify THIS process's
# pid as a group leader or not, which is a property of the launcher written into the record rather
# than a question asked of a later reader.
#
# USAGE
#   lane-launch.sh --brief <file> --artifact <file> [--turns 6] [--turn-budget 2700] [--tag <name>]
#                  [--loop <path>] [--dry-run]
#   lane-launch.sh <brief> <artifact> [max_turns] [turn_budget]      # ll2.sh's positional form
# EXIT: the loop's own status (this shell is replaced by it), or
#       2 = refused before any work (usage, unwritable artifact) — in which case NOTHING ran and no
#           `LANE-EXIT` is claimed, because a refused launch never started.
set -u
PROG="lane-launch"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
B=""; A=""; M="6"; TURN_BUDGET="2700"; TAG=""; LOOP=""; DRY=0
NPOS=0; P1=""; P2=""; P3=""; P4=""

usage() {
  cat <<'EOF'
usage: lane-launch.sh --brief <file> --artifact <file> [--turns 6] [--turn-budget 2700] [--tag <name>]
                      [--loop <path>] [--dry-run]
       lane-launch.sh <brief> <artifact> [max_turns] [turn_budget]

Writes ONE `LANE-LAUNCH …` line into the artifact as its first act (before any work), then execs the
turn loop (lane-loop.sh, ll2.sh's successor). An ABSENT or 0-BYTE artifact means the lane never
started; one carrying `LANE-LAUNCH` but no `LANE-LOOP-ENTER` was launched and the loop never reached
its first act. ⛔ A NON-EMPTY artifact whose header is missing is a REWRITTEN artifact, not proof that
nothing ran (docs/ops/lane-launch-record.md §2.2).
Exit: the loop's own status · 2 = refused before any work (usage, unwritable artifact).
EOF
}
die_usage() { printf '%s: %s\n\n' "$PROG" "$*" >&2; usage >&2; exit 2; }
# Positional capture without an array: `sh -n` (and the portability gate) refuse `POS=()`, and `eval`
# would word-split a brief path containing a space.
take_pos() {
  NPOS=$((NPOS+1))
  case "$NPOS" in
    1) P1="$1" ;; 2) P2="$1" ;; 3) P3="$1" ;; 4) P4="$1" ;;
    *) die_usage "too many positional arguments (the ll2.sh form takes at most 4)" ;;
  esac
}
# ⛔ NO CONTROL CHARACTER MAY ENTER AN ARGV VALUE THAT LANDS IN THE RECORD (review, P2). The record
# is line-oriented, so a `--tag $'rev1\nLANE-EXIT rc=0 …'` forged a SECOND, complete line — a false
# `rc=0` terminal record above the real one, readable by any `grep -m1`/`head` consumer. The lane can
# already append anything it likes to $A, but argv injection needs no cooperation from the model, so
# it is refused here rather than left to the reader.
no_ctrl() {   # <field-name> <value>
  # Only a LINE BREAK can forge a record line; a tab cannot, and refusing one would be a false block
  # on a legal path (review cycle 2). Both are built with printf so the test is portable to POSIX sh.
  local _nl _cr
  _nl="$(printf '\nx')"; _nl="${_nl%x}"
  _cr="$(printf '\rx')"; _cr="${_cr%x}"
  case "$2" in
    *"$_nl"*|*"$_cr"*) die_usage "$1 must not contain a line break (the record is line-oriented; a newline would forge a record line)" ;;
  esac
}
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

while [ $# -gt 0 ]; do
  case "$1" in
    --brief)       [ $# -ge 2 ] || die_usage "--brief needs a file"; B="$2"; shift 2 ;;
    --artifact)    [ $# -ge 2 ] || die_usage "--artifact needs a file"; A="$2"; shift 2 ;;
    --turns)       [ $# -ge 2 ] || die_usage "--turns needs a number"; M="$2"; shift 2 ;;
    --turn-budget) [ $# -ge 2 ] || die_usage "--turn-budget needs seconds"; TURN_BUDGET="$2"; shift 2 ;;
    --tag)         [ $# -ge 2 ] || die_usage "--tag needs a name"; TAG="$2"; shift 2 ;;
    --loop)        [ $# -ge 2 ] || die_usage "--loop needs a path"; LOOP="$2"; shift 2 ;;
    --dry-run)     DRY=1; shift ;;
    --)            shift; break ;;
    -h|--help)     usage; exit 0 ;;
    -*)            die_usage "unknown option: $1" ;;
    # ll2.sh's positional form, kept so a migration is a one-token change and no operator's muscle
    # memory silently becomes a usage error.
    *)             take_pos "$1"; shift ;;
  esac
done
# Anything after `--` is the same positional form (an argv with a brief whose path starts with `-`).
while [ $# -gt 0 ]; do take_pos "$1"; shift; done
if [ "$NPOS" -gt 0 ]; then
  [ -n "$B" ] || B="$P1"
  [ -n "$A" ] || A="$P2"
  [ -z "$P3" ] || M="$P3"
  [ -z "$P4" ] || TURN_BUDGET="$P4"
fi

# The ARTIFACT is checked first, deliberately: it is the file whose absence has to mean "never
# started", so a launch that cannot name one is refused before the brief is even considered (the loop's
# own refusal order says the same thing).
[ -n "$A" ] || die_usage "an artifact path is required — without it nothing can answer 'did this lane start?'"
[ -n "$B" ] || die_usage "a brief is required"
case "$A" in /*) ;; *) die_usage "the artifact must be an ABSOLUTE path (the lane's cwd is the checkout it runs in)" ;; esac
case "$M" in ''|*[!0-9]*) die_usage "--turns must be a positive integer, got '$M'" ;; esac
case "$TURN_BUDGET" in ''|*[!0-9]*) die_usage "--turn-budget must be whole seconds, got '$TURN_BUDGET'" ;; esac
# ⛔ THE RANGE IS CHECKED HERE TOO, not only in the loop (review pass 1, P2). The loop refuses
# `--turns 0` and `--turn-budget 0` (0 means UNBOUNDED to tb_timeout), and it refuses BEFORE its own
# first write — so an unvalidated launcher would leave `LANE-LAUNCH` with no `LANE-LOOP-ENTER` and no
# `LANE-EXIT`, which is the exact byte signature the doc assigns to a launch killed between the
# record and the loop. A bad argv is not that: it must refuse HERE, before the record is written.
[ "$M" -ge 1 ] || die_usage "--turns must be at least 1, got '$M'"
[ "$TURN_BUDGET" -ge 1 ] || die_usage "--turn-budget must be at least 1 second, got '$TURN_BUDGET' (0 means unbounded)"
[ -n "$LOOP" ] || LOOP="$HERE/lane-loop.sh"
[ -f "$LOOP" ] || die_usage "no turn loop at $LOOP"
no_ctrl "--brief"     "$B"
no_ctrl "--artifact"  "$A"
no_ctrl "--tag"       "$TAG"
no_ctrl "--loop"      "$LOOP"

lane="${TAG:-$(basename "$A" .md)}"
host="$(uname -n 2>/dev/null || echo unknown)"
# pid_class: a group LEADER is what a `kill -- -PGID` reaper sees; a child is what a session teardown
# takes with it. Recorded rather than inferred later, because by then the ancestor is gone.
pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')"
if [ -n "$pgid" ] && [ "$pgid" = "$$" ]; then pid_class="pgrp-leader"; else pid_class="child-of-${PPID:-?}"; fi
brief_sha=""
if [ -r "$B" ]; then
  brief_sha="$(sha256sum "$B" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$brief_sha" ] || brief_sha="$(shasum -a 256 "$B" 2>/dev/null | cut -d' ' -f1)"
fi
record="LANE-LAUNCH v1 ts=$(now) lane=$lane host=$host tag=${TAG:-<none>} pid=$$ ppid=${PPID:-?} pid_class=$pid_class brief=$B brief_sha256=${brief_sha:-<none>} artifact=$A turns=$M turn_budget=${TURN_BUDGET}s loop=$LOOP"

if [ "$DRY" = "1" ]; then
  printf '%s\n' "$record"
  printf 'would exec: bash %s %s %s %s %s\n' "$LOOP" "$B" "$A" "$M" "$TURN_BUDGET"
  exit 0
fi

# ⛔ THE RECORD IS THE FIRST ACT, AND ITS WRITE IS VERIFIED. `mkdir -p` first: the measured cause (f)
# was an artifact whose directory did not exist, where every write failed silently and the lane ran
# all its turns with nothing recorded. A launch whose record cannot be written is REFUSED (2) rather
# than run unsupervised — an absent record must mean "never started", so it must not be claimable by
# a lane that starts anyway.
mkdir -p "$(dirname "$A")" 2>/dev/null || true
# ⛔ RESTORE THE LINE BOUNDARY FIRST (review cycle 2, P1). An artifact whose last line has no trailing
# newline would GLUE the launch record onto it: `grep -qxF` then fails (correctly), so the launch was
# refused with a false "cannot write" for a perfectly writable file — while having already left a
# merged `LANE-DONE: DONELANE-LAUNCH …` line behind, which a `grep -m1 '^LANE-DONE: '` consumer reads
# as a verdict for a lane that never ran a turn.
if [ -s "$A" ] && [ -n "$(tail -c1 "$A" 2>/dev/null)" ]; then printf '\n' >>"$A" 2>/dev/null || true; fi
printf '%s\n' "$record" >>"$A" 2>/dev/null
# ⛔ LINE-ANCHORED, SINGLE-PATTERN verification: `grep -qF` treats an embedded newline as ALTERNATIVES,
# so a multi-line `$record` would "verify" on a partial match (review, P2 — the forging route above).
if ! grep -qxF "$record" "$A" 2>/dev/null; then
  printf '%s: cannot write the launch record to %s — refusing to launch a lane nothing could supervise\n' "$PROG" "$A" >&2
  exit 2
fi

# ⛔ `exec`, so no wrapper survives the loop and the exit status a supervisor sees is the loop's own.
exec bash "$LOOP" "$B" "$A" "$M" "$TURN_BUDGET"
