#!/bin/bash
# auto-rail.batch.test.sh — the BATCH path is the DEFAULT (#4176), and it fails closed.
#
# WHAT IS PINNED, AND HOW — the same discipline as auto-rail.accounting.test.sh: everything that can be
# DRIVEN is extracted from the shipped script and driven here; the loop's own call sites are GREPPED and
# declared as text, because driving the pass loop means stub-driving the whole actuator (a live `gh`,
# `ps`, supervisor and clock). What each kind can and cannot see is stated at the arm that uses it.
#
# The question this file answers, in the order #4176 asks it:
#   1. is the BATCHED path the default, with nothing supplied?            (A — shipped knob, evaluated)
#   2. does the deployed copy RESOLVE, and is existence not capability?   (B — the driver ladder)
#   3. does the group's LOCK actually expire, so a lost driver cannot
#      pin the green queue for ever — without expiring a live group?     (C — the #8175 class)
#   4. is a group dispatched as ONE round, with its cooldown rows
#      written before the launch and rolled back if nothing started?      (D — driven)
#   5. does the pass loop actually USE it, and is the per-PR path the
#      declared FALLBACK for the cases batching does not cover?           (E — text pins)
#
# Exit 0 = every assertion passed.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
SUT=${AUTO_RAIL_SCRIPT:-$HERE/auto-rail.sh}
[ -r "$SUT" ] || { echo "FATAL: auto-rail.sh not found beside this test ($SUT)" >&2; exit 2; }

T="$(mktemp -d "${TMPDIR:-/tmp}/auto-rail-batch.XXXXXX")"
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok()  { printf '  ✅ %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  ❌ %s\n' "$1"; fail=$((fail + 1)); }
ck()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (want '$2', got '$1')"; fi; }

# ── the shipped functions, extracted one literal at a time (multi-line ones run to the column-0 `}`) ──
eval "$(sed -n '/^batch_land_path() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_repo_dir() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_lock_file() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_lock_live() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^cooldown_for() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_tried_young() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^in_batch_group() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^dispatch_batch() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^forget_tried() {/,/^}$/p' "$SUT")"
log_line() { :; }                       # the sink, not the subject
interruptible_sleep() { sleep "${1:-1}"; }
TRIED="$T/tried.tsv"; : > "$TRIED"
RAIL_DIR="$T/rails"; mkdir -p "$RAIL_DIR"
LAUNCH_VERIFY_S=1
BATCH_RAIL_MAX_S=7

echo "── A. the DEFAULT path is batched: the shipped knob, evaluated with nothing supplied ──"
LINE="$(grep -m1 '^BATCH_LAND=' "$SUT")"
if [ -z "$LINE" ]; then bad "A: the shipped script has no BATCH_LAND= line at all"
else
  eval "$LINE"
  ck "$BATCH_LAND" 1 "A: BATCH_LAND defaults to 1 — batching is the default, not an opt-in ($LINE)"
fi
DERIVED="$(grep -m1 '^BATCH_RAIL_MAX_S=' "$SUT")"
if [ -n "$DERIVED" ]; then
  ( unset BATCH_RAIL_MAX_S; RAIL_MAX_S=3600; eval "$DERIVED"; [ "$BATCH_RAIL_MAX_S" = 3600 ] ) \
    && ok "A: the batch bound derives from RAIL_MAX_S when it is unset ($DERIVED)" \
    || bad "A: the batch bound does not derive from RAIL_MAX_S"
else bad "A: no BATCH_RAIL_MAX_S= line — the batched rail would have no bound"; fi
# ⛔ A ZERO/UNPARSEABLE BOUND IS A STALL, NOT A BOUND, and the guard must be a STARTUP refusal: `exit 3`
# on the same line. Pinned as text because evaluating it exits THIS shell.
grep -q 'REFUSED: BATCH_RAIL_MAX_S=.*is not a POSITIVE integer' "$SUT" \
  && ok "A: a zero/unparseable batch bound is refused at startup, not silently unbounded" \
  || bad "A: no startup refusal for a zero/unparseable BATCH_RAIL_MAX_S"
grep -q 'REFUSED: BATCH_LAND=' "$SUT" \
  && ok "A: an unparseable BATCH_LAND is refused (an unknown value must not read as 'off')" \
  || bad "A: an unparseable BATCH_LAND is not refused"

echo "── A·2. the GROUP BUILDER takes only rows the driver can dispatch (at-head) ──"
# ⛔ `batch-land.py` dispatches a lane only when `bulk.plan` answers AT/CARRY, which needs a CLEAN
# attestation AT THE HEAD. The per-candidate loop defers every `in_batch_group` candidate BEFORE its
# attestation arm, so a `needs-review`/`stale`/`absent` row written into the group is NEITHER landed NOR
# reviewed, every pass. The guard is driven here (its own condition, extracted from the shipped line) so
# the mutant that reddens it is the one that matters: DELETING the guard, or widening it to `green`
# alone — either re-admits a row the driver cannot dispatch.
GUARD_LINE=$(grep -m1 -F 'if [ "${_att:-}" != at-head ]; then' "$SUT")
GUARD_COND=${GUARD_LINE##*if }   # drop the leading indent and the `if ` — the line holds exactly one
GUARD_COND=${GUARD_COND%; then}
skips_row() {  # $1 = the candidate's attestation; rc 0 = the builder REFUSES it (branches off)
  local _att=$1
  eval "$GUARD_COND"
}
if [ -z "$GUARD_COND" ]; then
  bad "A·2: the group builder has no at-head guard at all — a green row with no attestation at the head is batched, and the driver prints action=REVIEW for it while the loop defers it to that group (neither landed nor reviewed)"
else
  skips_row at-head && bad "A·2: the guard refuses an AT-HEAD row — the group would always be empty ($GUARD_COND)" \
    || ok "A·2: an at-head row is admitted to the group ($GUARD_COND)"
  for _a in needs-review stale absent rejected ''; do
    skips_row "$_a" && ok "A·2: a '${_a:-empty}' row is NOT admitted to the group (it falls through to the arm that owns it)" \
      || bad "A·2: a '${_a:-empty}' row can be written into the group — the driver will not dispatch it, and its review arm is unreachable behind the group deferral"
  done
fi


echo "── B. the deployed copy RESOLVES, and existence is not capability ──"
# The FARM is what a deployed box has: `$HOME/.pi/agent/scripts/landing/batch-land.py`, no checkout.
FARMHOME="$T/home"
mkdir -p "$FARMHOME/.pi/agent/scripts/landing" "$FARMHOME/.pi/agent/scripts/lib"
cat > "$FARMHOME/.pi/agent/scripts/landing/batch-land.py" <<'PY'
print("stub")
PY
: > "$FARMHOME/.pi/agent/scripts/lib/diff-normalize.py"
got="$(HOME="$FARMHOME" AGENT_INFRA_PATH= bash -c "$(declare -f batch_land_path); batch_land_path "$T/nowhere"" 2>/dev/null)"
ck "$got" "$FARMHOME/.pi/agent/scripts/landing/batch-land.py" "B: the ladder resolves the FARM copy from a controller that is not a checkout"
got="$(HOME="$FARMHOME" bash -c "$(declare -f batch_repo_dir); batch_repo_dir "$FARMHOME/.pi/agent/scripts/landing/batch-land.py"" 2>/dev/null)"
ck "$got" "$FARMHOME/.pi/agent" "B: the normalizer tree is found by walking up (the farm's scripts/lib/diff-normalize.py)"
# ZERO BYTES IS NOT A DRIVER: a valid bash/python-named file that cannot run would make every dispatch a
# silent no-op with a clean log ("existence is not capability", gate-policy.sh).
: > "$FARMHOME/.pi/agent/scripts/landing/batch-land.py"
HOME="$FARMHOME" AGENT_INFRA_PATH= bash -c "$(declare -f batch_land_path); batch_land_path "$T/nowhere"" >/dev/null 2>&1
ck "$?" 1 "B: a zero-byte driver is REJECTED (the ladder does not fall through to a file it cannot run)"
printf 'def f(:\n' > "$FARMHOME/.pi/agent/scripts/landing/batch-land.py"
HOME="$FARMHOME" AGENT_INFRA_PATH= bash -c "$(declare -f batch_land_path); batch_land_path "$T/nowhere"" >/dev/null 2>&1
ck "$?" 1 "B: an unparseable driver is REJECTED (a .py that cannot compile is not a driver)"

echo "── C. the group LOCK: liveness first, identity-fenced, age as the backstop ──"
# The bound is deliberately tiny so an age comparison is one edit away from being observable.
BATCH_LOCK_MAX_S=60
# ⛔ (C1) THE ABSTENTION ARM. A fresh pid that we cannot IDENTIFY as our driver (a `sleep`, whose argv
# does not name batch-land.py) must still HOLD the population. MUTANT it reddens: requiring BOTH
# `kill -0` AND an argv match (i.e. treating every unidentified pid as DEAD), which re-plans a second
# group whenever the driver is a wrapper, a subshell, or a pid we simply failed to read.
sleep 300 & LIVE=$!
printf '%s %s\n' "$LIVE" "$(date +%s)" > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && ok "C: a fresh, live-but-unidentified pid HOLDS the green population (abstention blocks)" \
  || bad "C: a fresh lock with a live pid did not read as live"
# ⛔ (C2) THE AGE BACKSTOP. MUTANT it reddens: dropping the epoch comparison entirely (a `kill -0`-only
# liveness test), which lets a recycled pid pin the green queue for ever — #8175, whose only exit used to
# be a human.
printf '%s %s\n' "$LIVE" "$(( $(date +%s) - 3600 ))" > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && bad "C: an EXPIRED unidentified lock still blocked the queue — a lost driver's lock must expire by itself (#8175)" \
  || ok "C: a lock past the bound whose pid is NOT our driver is DEAD (the age backstop still works)"
kill -9 "$LIVE" 2>/dev/null
# ⛔ (C3) THE ORDERING. MUTANT it reddens: putting the age test FIRST
# (`[ $(( now - at )) -lt BATCH_LOCK_MAX_S ] || return 1`, the shipped pre-fix body) — a driver that is
# demonstrably ALIVE and demonstrably OURS then reads DEAD once its group runs past the bound, and the
# next pass plans a SECOND group over the PRs it is still landing. Needs a real process whose argv names
# batch-land.py, because that identity is exactly what the fix reads.
cat > "$T/batch-land.py" <<'PY'
import time
time.sleep(300)
PY
python3 "$T/batch-land.py" & OURS=$!
sleep 0.3   # let exec+argv land before the identity read
printf '%s %s\n' "$OURS" "$(( $(date +%s) - 3600 ))" > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && ok "C: a LIVE driver (argv names batch-land.py) is LIVE regardless of age — identity outranks the bound" \
  || bad "C: a LIVE, IDENTIFIED driver past the bound read DEAD — the age test is being evaluated before the identity"
kill -9 "$OURS" 2>/dev/null
# ⛔ (C4) A RECYCLED PID: alive, but its argv does NOT name our driver (this shell, which is the shape a
# recycled pid actually takes), past the bound -> DEAD. Not the ordinary driver, not our lock.
printf '%s %s\n' "$$" "$(( $(date +%s) - 3600 ))" > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && bad "C: a recycled pid (this shell) past the bound still blocked the queue" \
  || ok "C: a recycled pid — alive, argv is not batch-land.py, past the bound — is DEAD"
# ⛔ (C5) a pid that is GONE, and an unreadable lock. Absence is not a verdict, and noise is not one
# either: both must leave the queue unnblocked once the age backstop has expired them.
printf '%s %s\n' 999999 "$(( $(date +%s) - 3600 ))" > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && bad "C: a dead pid past the bound still blocked the queue" \
  || ok "C: a dead pid past the bound is DEAD"
printf 'garbage\n' > "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && bad "C: an unparseable lock blocked the queue (an unreadable value read as true)" \
  || ok "C: an unparseable lock does not block (absence is not a verdict, and neither is noise)"
rm -f "$(batch_lock_file owner/repo)"
batch_lock_live owner/repo && bad "C: a missing lock blocked the queue" \
  || ok "C: no lock file at all is not a live batch"

echo "── C·2. the derived LOCK bound: declared after its base, and never below the real ceiling ──"
# ⛔ MUTANT this arm reddens: moving the derivation ABOVE the knob it reads (`MAX`, `BATCH_RAIL_MAX_S`).
# That is not tidiness — it expands an unset name under `set -u` and kills the actuator at startup on EVERY
# invocation, which is the crash this file already records once (a derived default read before its base).
_ln() { grep -n "^$1=" "$SUT" | head -1 | cut -d: -f1; }
_LMAX=$(_ln MAX); _LBRM=$(_ln BATCH_RAIL_MAX_S); _LCEIL=$(_ln BATCH_LOCK_CEILING_S); _LLOCK=$(_ln BATCH_LOCK_MAX_S)
if [ -z "$_LCEIL" ] || [ -z "$_LLOCK" ]; then
  bad "C·2: no derived lock bound in the shipped script — the default is a literal again, and a literal cannot be checked against the real ceiling"
elif [ "$_LMAX" -lt "$_LBRM" ] && [ "$_LBRM" -lt "$_LCEIL" ] && [ "$_LCEIL" -le "$_LLOCK" ]; then
  ok "C·2: the lock bound is declared AFTER the knobs it derives from (MAX:$_LMAX < BATCH_RAIL_MAX_S:$_LBRM < ceiling:$_LCEIL <= lock:$_LLOCK)"
else
  bad "C·2: the lock bound (or its ceiling) is declared BEFORE a knob it derives from (MAX:$_LMAX BATCH_RAIL_MAX_S:$_LBRM ceiling:$_LCEIL lock:$_LLOCK) — under 'set -u' that is a startup crash"
fi
# The SHIPPED derivation, evaluated with nothing supplied: a group is at most MAX rails, each bounded by
# BATCH_RAIL_MAX_S, so anything below MAX x BATCH_RAIL_MAX_S expires a LIVE group mid-round.
read -r _bl _bc _bceil <<< "$(
  unset MAX RAIL_MAX_S BATCH_RAIL_MAX_S BATCH_LOCK_CEILING_S BATCH_LOCK_MAX_S
  eval "$(grep -m1 '^MAX=' "$SUT")"
  eval "$(grep -m1 '^RAIL_MAX_S=' "$SUT")"
  eval "$(grep -m1 '^BATCH_RAIL_MAX_S=' "$SUT")"
  eval "$(grep -m1 '^BATCH_LOCK_CEILING_S=' "$SUT")"
  eval "$(grep -m1 '^BATCH_LOCK_MAX_S=' "$SUT")"
  printf '%s %s %s\n' "$BATCH_LOCK_MAX_S" "$BATCH_LOCK_CEILING_S" "$(( MAX * BATCH_RAIL_MAX_S ))"
)"
# ⛔ MUTANT this arm reddens: shipping a literal again — the pre-fix 21600s was SMALLER than the real
# ceiling (8 x 3600 = 28800) while its comment claimed 6 h was "far beyond any group".
[ "${_bc:-0}" -eq "$(( ${_bceil:-0} + 1800 ))" ] && ok "C·2: the ceiling is MAX x BATCH_RAIL_MAX_S + 1800s slack (${_bc}s), not a round number" \
  || bad "C·2: the ceiling (${_bc:-none}) is not MAX x BATCH_RAIL_MAX_S + 1800s (${_bceil:-none} + 1800)"
[ "${_bl:-0}" -ge "$(( ${_bceil:-0} + 1800 ))" ] && ok "C·2: the shipped lock bound (${_bl}s) is at least MAX x BATCH_RAIL_MAX_S + 1800s slack ($(( ${_bceil:-0} + 1800 ))s)" \
  || bad "C·2: the shipped lock bound (${_bl:-none}s) is below the real ceiling + 1800s slack ($(( ${_bceil:-0} + 1800 ))s) — it expires a live group mid-round"
# An operator value BELOW the ceiling is RAISED, loudly and exactly once (driven, not pinned as text).
RAISE_BLOCK=$(sed -n '/^if \[ "\$BATCH_LOCK_MAX_S" -lt "\$BATCH_LOCK_CEILING_S" \]; then/,/^fi$/p' "$SUT")
RAISE_LOG="$T/raise.log"; : > "$RAISE_LOG"
( MAX=8 BATCH_RAIL_MAX_S=3600 BATCH_LOCK_CEILING_S=30600 BATCH_LOCK_MAX_S=60 LOG="$RAISE_LOG"; eval "$RAISE_BLOCK"; [ "$BATCH_LOCK_MAX_S" = 30600 ] ) 2>/dev/null \
  && ok "C·2: a below-ceiling operator value is RAISED to the derived ceiling" \
  || bad "C·2: a below-ceiling operator value is obeyed (a live group's lock then reads DEAD) — block: '${RAISE_BLOCK:-none}'"
ck "$(wc -l < "$RAISE_LOG" | tr -d ' ')" 1 "C·2: the raise is said ONCE and out loud (a silent raise is a knob the operator cannot see)"


# ⛔ (C6) THE FINISHED GROUP RELEASES THE REPO AT ONCE, AT THE SHIPPED DEFAULT BOUND (#4176 review round
# 2, P1 — three reviewers). A pid that has EXITED is POSITIVE evidence the group is over, but the pre-fix
# body fell through to the age branch and answered LIVE for BATCH_LOCK_MAX_S (30600s = 8.5 h on the default
# path), and the pass loop then deferred EVERY green candidate as BATCH-IN-FLIGHT: one group per 8.5 h.
# MUTANT it reddens: any `batch_lock_live` that resolves `kill -0`-fails through the age comparison
# instead of returning DEAD — at the SHIPPED bound (not the 60 s above) a fresh epoch is the whole point.
_shipped_lock_bound() {
  ( unset MAX RAIL_MAX_S BATCH_RAIL_MAX_S BATCH_LOCK_CEILING_S BATCH_LOCK_MAX_S
    eval "$(grep -m1 '^MAX=' "$SUT")"
    eval "$(grep -m1 '^RAIL_MAX_S=' "$SUT")"
    eval "$(grep -m1 '^BATCH_RAIL_MAX_S=' "$SUT")"
    eval "$(grep -m1 '^BATCH_LOCK_CEILING_S=' "$SUT")"
    eval "$(grep -m1 '^BATCH_LOCK_MAX_S=' "$SUT")"
    printf '%s\n' "$BATCH_LOCK_MAX_S" )
}
_SHIPPED_LOCK=$(_shipped_lock_bound)
case "${_SHIPPED_LOCK:-}" in ''|*[!0-9]*) bad "C·6: the shipped BATCH_LOCK_MAX_S is not a number (got '${_SHIPPED_LOCK:-none}')" ;; esac
sleep 0.05 & EXITED_PID=$!
wait "$EXITED_PID" 2>/dev/null || true
kill -0 "$EXITED_PID" 2>/dev/null \
  && bad "C·6: the fixture pid $EXITED_PID is still alive, so this arm would prove nothing" \
  || ok "C·6: the fixture pid $EXITED_PID has EXITED (kill -0 fails — positive evidence, not uncertainty)"
printf '%s %s\n' "$EXITED_PID" "$(date +%s)" > "$(batch_lock_file owner/repo)"
_held_bound=$BATCH_LOCK_MAX_S; BATCH_LOCK_MAX_S=$_SHIPPED_LOCK
batch_lock_live owner/repo \
  && bad "C·6: a lock naming an EXITED pid still held the green population at the shipped ${_SHIPPED_LOCK}s bound — a finished group freezes the repo for that long (MUTANT: age branch answering for a dead pid)" \
  || ok "C·6: a lock naming an EXITED pid is DEAD IMMEDIATELY at the shipped ${_SHIPPED_LOCK}s bound (the AGE is fresh; only the pid proves the group is over)"
BATCH_LOCK_MAX_S=$_held_bound
rm -f "$(batch_lock_file owner/repo)"

# ⛔ (C7) THE GROUP BUILDER READS THE LEDGER IT WRITES (#4176 review round 2, P2). A TRIED row inside the
# cooldown means the group must NOT take that (pr, head) again — otherwise a green at-head PR whose rail
# refuses quickly is re-grouped and re-railed every pass (INTERVAL=180 s) instead of on the cooldown.
# MUTANT it reddens: `batch_tried_young` always returning 1 (the pre-fix body: no reader at all), which
# re-rails the head on the very next pass.
COOLDOWN_S=21600; COOLDOWN_TRANSIENT_S=1800
_vy_out="$RAIL_DIR/auto-owner-repo-77.out"
: > "$TRIED"
printf '77\t%040d\t%s\n' 0 "$(( $(date +%s) - 60 ))" > "$TRIED"
batch_tried_young 77 "$(printf '%040d' 0)" "$_vy_out" \
  && ok "C·7: a TRIED row YOUNGER than the cooldown keeps the head out of the group" \
  || bad "C·7: a TRIED row written 60 s ago did NOT keep the head out of the group — the group re-rails it every pass (MUTANT: no reader for the ledger)"
printf '77\t%040d\t%s\n' 0 "$(( $(date +%s) - 4000 ))" > "$TRIED"
batch_tried_young 77 "$(printf '%040d' 0)" "$_vy_out" \
  && bad "C·7: a TRIED row OLDER than the cooldown still blocked the head (the group would never re-take a refused PR)" \
  || ok "C·7: a TRIED row OLDER than the cooldown lets the head into the group again"
# …and the cooldown it applies is the DRIVEN one: a CONFLICTED verdict buys the LONG window, so a row 4000 s
# old is still inside it. MUTANT it reddens: hardcoding COOLDOWN_TRANSIENT_S in the reader.
printf 'CONFLICTED — the base moved\n' > "$_vy_out"
printf '77\t%040d\t%s\n' 0 "$(( $(date +%s) - 4000 ))" > "$TRIED"
batch_tried_young 77 "$(printf '%040d' 0)" "$_vy_out" \
  && ok "C·7: a CONFLICTED verdict buys the LONG cooldown in the group builder too (one driven policy, not two)" \
  || bad "C·7: a 4000 s old row was let through over a CONFLICTED verdict — the reader hardcodes the transient window"
rm -f "$_vy_out"; : > "$TRIED"

# ⛔ (C8) THE BATCH-SKIPPED DIAGNOSTIC NAMES A STATUS IT ACTUALLY READ (#4176 review round 2, P2). `$?`
# inside the `else` of `gh … && [ -s … ]` is the status of the COMPOUND, so the line named a status
# nothing had read, and "gh failed" was indistinguishable from "gh succeeded and listed nothing".
# Pinned as TEXT: driving it needs a stubbed `gh` inside the whole pass loop. MUTANT it reddens: reverting
# to `rc=$?` in the log line (the capture disappears and both messages collapse to one).
grep -qF '2>> "$LOG"; _ghrc=$?' "$SUT" \
  && ok "C·8: the ONE head read CAPTURES gh's own status before the test (_ghrc, then an explicit rc test)" \
  || bad "C·8: gh's status is not captured — the diagnostic reads the compound's status, not gh's"
grep -qF 'the ONE head read for the group FAILED (gh rc=$_ghrc)' "$SUT" \
  && ok "C·8: a FAILED head read says so, naming the captured rc" \
  || bad "C·8: no FAILED branch naming \$_ghrc"
grep -qF 'SUCCEEDED (gh rc=0) but listed no open PR' "$SUT" \
  && ok "C·8: a SUCCESSFUL-but-empty head read is a DIFFERENT line (repo state, not an outage)" \
  || bad "C·8: an empty map is reported as a failure — the two facts are still collapsed"
# Scoped to the BATCH-SKIPPED lines: a bare `$?` is legitimate in an `|| { … }` RHS (it IS the failed
# command's status there), so only the compound-test site is the defect this arm pins.
grep -n 'BATCH-SKIPPED' "$SUT" | grep -q 'rc=\$?' \
  && bad "C·8: a BATCH-SKIPPED line still interpolates a bare \$? (a status nothing read)" \
  || ok "C·8: no BATCH-SKIPPED line interpolates a bare \$? for gh's status"

# ⛔ (C·9) THE GROUP BUILDER CONSULTS THE LEDGER BEFORE IT WRITES A ROW (text, same reason as C·8: the
# builder is inline in the pass loop). MUTANT: deleting the `batch_tried_young` call leaves every assertion
# above green, because those drive the predicate and not its only caller.
grep -qF 'if batch_tried_young "$pr" "$_bhead"' "$SUT" \
  && ok "C·9: the group builder ASKS batch_tried_young before writing the row (a predicate nobody calls bounds nothing)" \
  || bad "C·9: the group builder never reads \$TRIED — the predicate is dead code"
_bt_line=$(grep -n 'if batch_tried_young "$pr" "$_bhead"' "$SUT" | cut -d: -f1)
_pw_line=$(grep -n 'printf .%s\\t%s\\t%s\\n. "$pr" "$_bhead"' "$SUT" | cut -d: -f1)
if [ -n "${_bt_line:-}" ] && [ -n "${_pw_line:-}" ] && [ "$_bt_line" -lt "$_pw_line" ]; then
  ok "C·9: the cooldown test runs BEFORE the group row is written (line $_bt_line < $_pw_line)"
else
  bad "C·9: the cooldown test does not precede the row write (tried=$_bt_line write=$_pw_line)"
fi

echo "── D. ONE group dispatch: the lock, the cooldown rows, and the rollback ──"
GROUP="$T/group.tsv"
printf '11\t%s\t%s\n22\t%s\t%s\n' "$(printf 'a%.0s' {1..40})" "$RAIL_DIR/auto-o-r-11.out" \
  "$(printf 'b%.0s' {1..40})" "$RAIL_DIR/auto-o-r-22.out" > "$GROUP"

# (D1) a driver that STARTS proves the batch: lock written, rows written, one launch.
# ⛔ THE FIXTURE DRIVER MUST STILL BE ALIVE AT THE IDENTITY READ (`LAUNCH_VERIFY_S`, 1 s here) — that IS
# the production shape (a group driver lives for the whole round) and it is what makes the launch proof a
# proof of the DRIVER rather than of a line of its output. It is killed below.
BATCH_REPO_DIR="$T"
BATCH_DRIVER="$T/driver-ok.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys, time
print("BATCH-PLAN repo=owner/repo n=2 land=2 refused=0 unverifiable=0 head-mismatch=0")
print("ARGV " + " ".join(sys.argv[1:]))
sys.stdout.flush()
time.sleep(30)
PY
: > "$TRIED"; rm -f "$(batch_lock_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g1.log" && ok "D: a started group is reported as started" \
  || bad "D: dispatch_batch reported failure over a driver that started"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 2 "D: one cooldown row per PR was written BEFORE the launch (so a duplicate pass is bounded)"
[ -s "$(batch_lock_file owner/repo)" ] && ok "D: the group LOCK was written on proof of a live child" \
  || bad "D: no lock was written"
lock_pid="$(awk '{print $1}' "$(batch_lock_file owner/repo)")"
case "${lock_pid:-}" in ''|*[!0-9]*) bad "D: the lock does not name a numeric pid (got '${lock_pid:-none}')";; *) ok "D: the lock names the driver's own pid";; esac
# The proof is the live argv, so the fixture driver is reaped here rather than lingering for the suite.
kill -9 "${lock_pid:-0}" 2>/dev/null || true
# ⛔ MUTANT this arm reddens: dropping `--out-dir "$RAIL_DIR"` from the launch. The driver then writes its
# kill ledger (`batch-bound-kills-…`) and any out file under `.` — the actuator's CWD, which under
# launchd/systemd is NOT guaranteed writable, so the record that stops a deterministic wedge being retried
# for ever lands nowhere anyone reads (or does not land at all). Driven from the driver's OWN argv, not
# pinned as text.
grep -qF -- "--out-dir $RAIL_DIR" "$T/g1.log" \
  && ok "D: the driver is passed --out-dir \"\$RAIL_DIR\" (its kill ledger does not land in the actuator's CWD)" \
  || bad "D: --out-dir was NOT passed to the driver — its kill ledger and out files land in the actuator's CWD"
grep -q 'BATCH-PLAN' "$T/g1.log" && ok "D: the driver's own log carries the plan (the operator's evidence)" \
  || bad "D: the group log does not carry the driver's output"

# (D2) a driver that DIES WITHOUT OUTPUT must roll the rows back — otherwise two PRs are suppressed for a
# cooldown over a batch that never ran (`nohup … &` returns 0 whether or not anything ran).
BATCH_DRIVER="$T/driver-dead.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys
sys.exit(1)
PY
: > "$TRIED"; rm -f "$(batch_lock_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g2.log" && bad "D: a dead driver was reported as a started batch" \
  || ok "D: a driver that produced no output is a FAILED launch"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 0 "D: its cooldown rows were ROLLED BACK (the PRs are retried next pass)"
[ -s "$(batch_lock_file owner/repo)" ] && bad "D: a lock was left by a batch that never started" \
  || ok "D: no lock is left behind by a failed launch"

# (D3) ⛔ OUTPUT IS NOT A LIVE DRIVER (#4176 review round 2, P2). This stub PRINTS (exactly what
# `nohup: failed to run command 'python3'` or an ImportError from a partial farm looks like in `$glog`) and
# then exits. The pre-fix proof was `kill -0 "$pid" || [ -s "$glog" ]`, so `-s` alone carried it: the lock
# was written, the cooldown rows were kept, and two PRs were deferred for hours to a driver that is not
# running. MUTANT it reddens: restoring `[ -s "$glog" ]` as the (or a) proof of a launch.
BATCH_DRIVER="$T/driver-noisy.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys
print("Traceback (most recent call last): ModuleNotFoundError: No module named 'bulk'", file=sys.stderr)
sys.exit(2)
PY
: > "$TRIED"; rm -f "$(batch_lock_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g3.log" \
  && bad "D·3: a driver that wrote output and then EXITED was reported as a started batch (output is not a live driver)" \
  || ok "D·3: a driver that wrote output and then EXITED is a FAILED launch (the proof is the live argv, not \$glog)"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 0 "D·3: its cooldown rows were ROLLED BACK — the PRs are retried next pass"
[ -s "$(batch_lock_file owner/repo)" ] && bad "D·3: a lock was written for a driver whose argv was never proven" \
  || ok "D·3: no lock is left by a launch that was not proven"
[ "$(wc -c < "$T/g3.log" | tr -d ' ')" -gt 0 ] \
  && ok "D·3: …and the group log WAS non-empty at the read, so the old \`-s \$glog\` proof would have carried it" \
  || bad "D·3: the stub wrote nothing to \$glog, so this arm does not exercise the output-driven proof at all"

echo "── D·2. the group FILE outlives the detached driver, and only an UNHANDED file is deleted ──"
# ⛔ MUTANT (name): a per-actuator group name (`batch-group-$$.tsv`, constant for the process's whole
# life) plus the `rm -f` ~3 s after launch — a slow-starting driver then opens a MISSING file (rc 2,
# BATCH-REFUSED) or the NEXT pass's plan.
grep -qF 'batch-group-$$-$(date +%s)-$RANDOM.tsv' "$SUT" \
  && ok "D·2: the group file name is unique per DISPATCH (pid + epoch + RANDOM), so no later pass can reuse it" \
  || bad "D·2: the group file name is not unique per dispatch — a detached driver can open the next pass's plan"
n_rm=$(grep -cF 'rm -f "$_batch_group"' "$SUT")
ck "$n_rm" 1 "D·2: exactly ONE deletion of a group file remains, and it is the zero-row branch (a file handed to a detached driver is never deleted)"
grep -qF "find \"\$RAIL_DIR\" -maxdepth 1 -name 'batch-group-*.tsv' -mmin +360 -delete" "$SUT" \
  && ok "D·2: group files are reaped by an AGE sweep at the creation site (disk hygiene, not correctness)" \
  || bad "D·2: nothing reaps old group files, and the hand-off deletion is gone — the directory grows without bound"


echo "── E. the pass loop USES the group, and the per-PR path is the declared fallback (text) ──"
grep -qF 'if batch_lock_live "$repo"; then' "$SUT" \
  && ok "E: the pass consults the group LOCK before planning another group" \
  || bad "E: the pass never consults the batch lock"
grep -qF 'if ! dispatch_batch "$repo" "$_batch_group" "$_glog"; then' "$SUT" \
  && ok "E: the pass dispatches the group ONCE per repo per pass" \
  || bad "E: the pass does not call dispatch_batch"
grep -qF 'if in_batch_group "$_batch_group" "$pr"; then' "$SUT" \
  && ok "E: the per-candidate loop DEFERS the PRs the group owns (says why, instead of silently skipping)" \
  || bad "E: the per-candidate loop does not consult the group"
grep -qF 'BATCH-UNAVAILABLE' "$SUT" \
  && ok "E: a missing driver is LOUD and falls back to the per-PR path (a throughput regression, never a gate one)" \
  || bad "E: a missing driver would be silent"
grep -qF 'launch_rail "$repo" "$pr" "$head" "$_out" || continue' "$SUT" \
  && ok "E: the per-PR rail path is still there for every candidate the group does not take" \
  || bad "E: the per-PR rail path was removed — the fallback is gone"
# ⛔ THE GROUP MUST NOT BE BUILT WHILE THE REPO HAS NO SLOT (MAX/MAX_TOTAL are unchanged by batching).
grep -qF 'elif candidate_deferred "$repo" $REPOS; then' "$SUT" \
  && ok "E: a full repo does not build a group (the existing slot accounting still governs)" \
  || bad "E: the group is built without consulting the slot accounting"

echo "───────────────────────────────────────────────────────────────────"
if [ "$fail" -eq 0 ]; then echo "✅ auto-rail batch suite: all $pass assertions passed"
else echo "❌ auto-rail batch suite: $fail failure(s), $pass passed"; fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
