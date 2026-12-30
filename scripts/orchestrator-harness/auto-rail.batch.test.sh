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

# ── the shipped functions, extracted one literal at a time (multi-line ones run to the column-0 closing
# ── brace) ──
# ⛔ NO LITERAL BRACE IN A COMMENT (measured: CI `check-false-pass-shapes` treats this file as a PARTIAL
# scan when a comment carries one). Its brace counter is a heuristic and it does not strip comments, so a
# lone closing brace in prose drove the running depth negative and the scanner could no longer certify the tail of
# the file — `scripts/check-false-pass-shapes.test.sh` F1/F2 went red on a file that was fine.
eval "$(sed -n '/^batch_land_path() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_repo_dir() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_lock_file() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_lock_live() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^cooldown_for() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_tried_young() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^in_batch_group() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^dispatch_batch() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^forget_tried() {/,/^}$/p' "$SUT")"
# The pass loop's own `log_line` is CAPTURED rather than discarded: several arms below assert the WORDING
# that carries a verdict (a failure line that names a cause, or an abstention that says so), and a verdict a
# suite cannot read is a verdict nobody can regression-test.
: > "$T/act.log"
log_line() { printf '%s\n' "$*" >> "$T/act.log"; }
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
# ⛔ THE COMMENT'S CITATION MUST BE GREPPABLE (#4176 review cycle 3, P3). The paragraph above this guard
# justified it with "the driver prints `BATCH-ROW … action=REVIEW` and moves on" — a line that DOES NOT
# EXIST: `action=` is LAND, REFUSED (with `reason=<verdict>`) or UNVERIFIABLE. Evidence for a filter that
# cannot be found is not evidence, so the SUT is pinned on the form that actually exists.
SUT_ACTIONS=$(grep -o 'action=[A-Z]*' "$SUT" | sort -u | tr '\n' ' ')
grep -q 'action=REVIEW' "$SUT" \
  && bad "A·2: the SUT still cites 'action=REVIEW', which no driver line prints (the filter's evidence is ungreppable)" \
  || ok "A·2: the guard's rationale cites only actions the driver prints (the SUT names none of the non-existent 'action=REVIEW')"
grep -qF 'action=REFUSED reason=<verdict>' "$SUT" \
  && ok "A·2: …and it cites the form that DOES exist — BATCH-ROW pr=… action=REFUSED reason=<verdict> (e.g. reason=NEEDS-REVIEW)" \
  || bad "A·2: the rationale does not cite the REFUSED row shape the driver actually prints (found: ${SUT_ACTIONS:-none})"

# ── A·3. THE GUARD IS BEFORE THE APPEND — NOT MERELY PRESENT SOMEWHERE ────────────────────────────
# ⛔ PRESENCE IS NOT ORDER. A·2 above extracts the guard's CONDITION and evaluates it, which leaves one
# mutant fully green: MOVE the guard below the group append. The condition still exists and still
# classifies every attestation correctly, while a green row with no at-head record is written into
# `_batch_group` first and the guard then branches off a row that has already been shipped to the
# driver — the group takes it, the per-candidate loop defers it behind `in_batch_group`, and it is
# neither landed (the driver answers REFUSED/NEEDS-REVIEW) nor reviewed. Measured on the shipped file:
# that mutant reddened NOTHING before this arm existed. The four blocking findings a fresh-context
# review raised on #4292 were all stale on this head; this ordering hole was the one real residue the
# review's own falsifying observation pointed at, and it is a false PASS (category A), not a nit.
# WHAT IT PROVES, DECLARED SCOPE: in the SUT the `_att != at-head` guard line is EARLIER than the group
# append, so no row the guard refuses can reach the file. It does NOT prove the append is inside the
# group-builder loop — the ONE-writer assertion below only says there is exactly ONE writer, and the
# detector's own non-vacuity is asserted separately underneath it.
# ⛔ THE DETECTOR WAS ITSELF A FALSE PASS (review cycle 14, P2). It counted a single literal spelling
# (a fixed-string match on ONE spelling), so a second writer written in the repo's own brace-quoted
# style — the group variable wrapped in braces, the spelling auto-rail.sh uses for its other paths —
# stayed invisible while the assertion still reported "exactly ONE writer". Placed above
# the at-head guard that second writer restores the whole A·3 defect (every green row, including
# absent/stale, written into the group file, then deferred behind `in_batch_group`: neither landed nor
# reviewed) with this suite fully green. A comment carrying the literal satisfied it too. So the
# extractor below matches the REDIRECT OPERATOR AND a terminator class, not a bare string: it accepts
# every variable spelling (bare, double-quoted, brace-quoted) and every legal terminating character
# after the redirect target (`;`, `&`, `&&`, `)` or end of line) — a `;`-terminated append was a legal
# spelling the first version of this detector still read as "no writer" (review cycle 15) — and it skips
# comment lines. The fixtures underneath prove each of those, and it returns the OPERATOR as well as the
# line, so a truncation is distinguishable from an append.
# DECLARED SCOPE — WHAT IT COUNTS: `>`, `>>` and `>|` redirects whose target is the group variable, in the
# bare / double-quoted / brace-quoted spellings, with or without a `:-` / `:=` / `:?` default-value suffix
# inside the braces, terminated by whitespace, `;`, `&`, `|`, `)` or end of line.
# ⛔ WHAT IT DOES NOT SEE, STATED SO THE CLAIM IS BOUNDED: a write to the group file that is not one of those
# redirects — an `exec N>…` file descriptor reused with `>&N`, a `tee`/`cp`/`dd`, a helper function that does
# the writing, or a brace expansion outside those three suffixes that still names the SAME PATH: `#`, `%`, `/`,
# `:offset` and `^^` all do (`"${_batch_group#}"`, `"${_batch_group:0}"`, `"${_batch_group%.nope}"`,
# `"${_batch_group/zz/q}"` measure as the same file and are NOT counted). Those are a FOLLOW-UP class, not a
# claim this arm makes. Enumerating bash is not a thing a regex does; three attempts at widening this
# detector each left a legal spelling invisible while the assertion stayed green, which is why the residual is
# NAMED here instead of implied away, and why the closing move is the exhaustive-inventory assertion the
# review record proposes (every line naming the variable classified init / append / lock / log-only) rather
# than a fourth alternation (review cycles 14-17).
# ⛔ IT IS TESTED FOR WHAT IT CLAIMS: the SUT carries exactly one truncation (the init) and exactly one
# append, so the arm asserts BOTH counts rather than a single total.
group_writer_lines() {  # <file> → "<line>:<op>" for every NON-COMMENT redirect into the group file
  awk '
    BEGIN { RE = "(>>|>\\||>)[[:space:]]*\"?[$][{]?_batch_group([}]|:[-=?][^}]*[}])?\"?([[:space:];&|)]|$)" }
    { body = $0; sub(/^[[:space:]]+/, "", body) }
    body ~ /^#/ { next }
    match($0, RE) {
      seg = substr($0, RSTART, RLENGTH)
      op = (substr(seg, 1, 2) == ">>") ? ">>" : ">"
      print NR ":" op
    }
  ' "$1"
}
GUARD_LN=$(grep -n -F 'if [ "${_att:-}" != at-head ]; then' "$SUT" 2>/dev/null | head -1 | cut -d: -f1)
SUT_WRITERS=$(group_writer_lines "$SUT" 2>/dev/null || true)
APPEND_LN=$(printf '%s\n' "$SUT_WRITERS" | grep ':>>$' | head -1 | cut -d: -f1)
ck "$(printf '%s\n' "$SUT_WRITERS" | grep -c ':>>$' || true)" 1 \
  "A·3: the group file has exactly ONE APPENDER in the SUT (a second appender is a bypass this order check cannot see)"
ck "$(printf '%s\n' "$SUT_WRITERS" | grep -c ':>$' || true)" 1 \
  "A·3: …and exactly ONE truncation of it (the init) — a second truncation would erase group rows mid-run, which the appender count alone cannot see"
# ⛔ THE DETECTOR IS ITSELF TESTED: a spelling it cannot see reads as "exactly one appender".
printf '%s\n' 'printf "%s\n" "$pr" >> "${_batch_group}"' > "$T/gw-brace.sh"
printf '%s\n' 'printf "%s\n" "$pr" >>"$_batch_group"' > "$T/gw-bare.sh"
printf '%s\n' 'printf "%s\n" "$pr" >> "${_batch_group}";' > "$T/gw-term.sh"
printf '%s\n' ': > "$_batch_group"' > "$T/gw-trunc.sh"
printf '%s\n' ': >| "$_batch_group"' > "$T/gw-clobber.sh"
printf '%s\n' 'printf "%s\n" "$pr" >> "${_batch_group:-}"' > "$T/gw-defval.sh"
printf '%s\n' '# a comment mentioning >> "$_batch_group" is not a writer' > "$T/gw-cmt.sh"
printf '%s\n' 'printf "%s\n" "$pr" >> "$_batch_group2"' > "$T/gw-other.sh"
ck "$(group_writer_lines "$T/gw-brace.sh" | head -1)" "1:>>" "A·3: the writer detector SEES the brace-quoted append (the spelling that stayed invisible before cycle 14)"
ck "$(group_writer_lines "$T/gw-bare.sh" | head -1)" "1:>>" "A·3: …and the unspaced, unquoted variable spelling"
ck "$(group_writer_lines "$T/gw-term.sh" | head -1)" "1:>>" "A·3: …and an append TERMINATED by a semicolon (the legal spelling the first detector still missed, cycle 15)"
ck "$(group_writer_lines "$T/gw-trunc.sh" | head -1)" "1:>" "A·3: …and it distinguishes a TRUNCATION from an append, so the one-init-plus-one-append pair can be asserted"
ck "$(group_writer_lines "$T/gw-clobber.sh" | head -1)" "1:>" "A·3: …and a \`>|\` CLOBBER truncation is a truncation too (both truncating spellings count, cycle 16)"
ck "$(group_writer_lines "$T/gw-defval.sh" | head -1)" "1:>>" "A·3: …and a brace expansion carrying a \`:-\` default-value suffix is still the group variable (cycle 16)"
ck "$(group_writer_lines "$T/gw-cmt.sh" | grep -c . || true)" 0 "A·3: …and IGNORES a comment that merely mentions the redirect (a comment is not a writer)"
ck "$(group_writer_lines "$T/gw-other.sh" | grep -c . || true)" 0 "A·3: …and does NOT match a redirect to a DIFFERENTLY NAMED file that merely starts with the same characters"
if [ -z "${GUARD_LN:-}" ] || [ -z "${APPEND_LN:-}" ]; then
  bad "A·3: cannot locate BOTH the at-head guard and the group append (guard=${GUARD_LN:-none} append=${APPEND_LN:-none}) — the order this arm exists to pin is unmeasurable, so it must not be green"
elif [ "$GUARD_LN" -lt "$APPEND_LN" ]; then
  ok "A·3: the at-head guard (line $GUARD_LN) runs BEFORE the group append (line $APPEND_LN) — a row it refuses is never written into the group"
else
  bad "A·3: the at-head guard is at line $GUARD_LN, AFTER the group append at line $APPEND_LN — the row is written first and the guard branches off a candidate the driver already owns, so a green 'absent'/'stale' head is neither landed nor reviewed (MUTANT: move the guard below the append)"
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
_bskip_lines="$(grep -n 'BATCH-SKIPPED' "$SUT" || true)"
case "$_bskip_lines" in
  *'rc=$?'*) bad "C·8: a BATCH-SKIPPED line still interpolates a bare \$? (a status nothing read)" ;;
  *) ok "C·8: no BATCH-SKIPPED line interpolates a bare \$? for gh's status" ;;
esac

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

# ⛔ (D4) “THE PROCESS IS GONE” AND “THE ARGV IS NOT OURS” ARE DIFFERENT FACTS AND TAKE DIFFERENT REMEDIES
# (#4176 review cycle 3, P2). The pre-fix line was `_dargs=$(ps …) || _dargs=""`, folding "pid absent",
# "`ps` unreadable" and "argv does not match" into one destructive verdict (rollback + `rm lock`) while
# saying "no batch driver started". That same sentence was ALSO printed when the driver DID start and
# legitimately refused (exit 3) inside the probe window. This arm pins the pid-gone case: it rolls back
# AND folds the driver's own first `BATCH-` line into the message, so "started and refused" is
# distinguishable from "never started".
# MUTANT it reddens: reverting to the single collapsed arm (the message loses both "EXITED BEFORE THE
# PROOF" and the driver's own line), or dropping the `$glog` fold.
BATCH_DRIVER="$T/driver-refused.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys
print("BATCH-REFUSED pr=11 reason=unverifiable")
sys.stdout.flush()
sys.exit(3)
PY
: > "$TRIED"; : > "$T/act.log"; rm -f "$(batch_lock_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g4.log" \
  && bad "D·4: a driver that started and REFUSED (exit 3) was reported as a started batch" \
  || ok "D·4: a driver that exited inside the probe window is a FAILED launch (nothing is claimed as batched)"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 0 "D·4: the pid-gone arm ROLLS THE ROWS BACK (nothing landed, so nothing may be suppressed)"
[ -s "$(batch_lock_file owner/repo)" ] && bad "D·4: a lock was left by a launch whose process is gone" \
  || ok "D·4: no lock is left when the pid is gone"
grep -qF 'EXITED BEFORE THE PROOF' "$T/act.log" \
  && ok "D·4: the failure names what was MEASURED — the pid exited before the proof" \
  || bad "D·4: the pid-gone arm does not say the process exited: $(tail -1 "$T/act.log")"
grep -qF 'BATCH-REFUSED pr=11 reason=unverifiable' "$T/act.log" \
  && ok "D·4: …and it folds the driver's own first BATCH- line in, so 'started and refused' is not read as 'never started'" \
  || bad "D·4: the driver's first BATCH- line is not folded into the failure message"

# ⛔ (D5) `ps` UNREADABLE IS AN ABSTENTION, NOT A MEASUREMENT (#4176 review cycle 3, P2). The pid is
# ALIVE and its argv cannot be read, so the driver may well be landing these PRs — the rows are KEPT and
# the LOCK IS WRITTEN (the next pass must not plan a second group either), and the line says UNPROVEN.
# MUTANT it reddens: folding `ps`'s failure into the empty-argv case (the pre-fix `|| _dargs=""`) — the
# rows are then rolled back and the lock removed over a driver that is running, re-exposing the
# duplicate-group shape the lock exists for.
mkdir -p "$T/fakeps"
printf '#!/bin/sh\nexit 1\n' > "$T/fakeps/ps"; chmod +x "$T/fakeps/ps"
BATCH_DRIVER="$T/driver-ok.py"
: > "$TRIED"; : > "$T/act.log"; rm -f "$(batch_lock_file owner/repo)"
PATH="$T/fakeps:$PATH" dispatch_batch owner/repo "$GROUP" "$T/g5.log" \
  && ok "D·5: an UNPROVABLE launch is treated as dispatched (the abstention may not launch a second group)" \
  || bad "D·5: an unprovable launch fell through to the per-PR path, which can launch rails over PRs a live group may hold"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 2 "D·5: the TRIED rows are KEPT (kept, so a second group is not planned inside the cooldown)"
[ -s "$(batch_lock_file owner/repo)" ] \
  && ok "D·5: the LOCK IS WRITTEN — the next pass defers to it instead of re-planning these PRs" \
  || bad "D·5: no lock was written, so the very next pass plans a second group over the same PRs"
grep -qF 'BATCH-LAUNCH-UNPROVEN' "$T/act.log" \
  && ok "D·5: it is announced as UNPROVEN, not as 'no driver started'" \
  || bad "D·5: an unprovable launch is reported as a measurement: $(tail -1 "$T/act.log")"
grep -qF 'reason=ps-unreadable' "$T/act.log" \
  && ok "D·5: …with the cause named in greppable form (reason=ps-unreadable)" \
  || bad "D·5: the ps-unreadable arm does not name its cause"
grep -qF 'EXITED BEFORE THE PROOF' "$T/act.log" \
  && bad "D·5: the UNPROVEN arm claims the process exited — the two facts are still collapsed" \
  || ok "D·5: the UNPROVEN arm does not claim the process exited (the fact it could not read stays unresolved)"
# reap quietly: a bare `kill -9` on a background job prints a "Killed" job notice into the suite output
_kp=$(awk '{print $1}' "$(batch_lock_file owner/repo)")
kill -9 "${_kp:-0}" 2>/dev/null; wait "${_kp:-0}" 2>/dev/null || true

# ⛔ (D6) A LIVE PID WE CANNOT IDENTIFY IS AN ABSTENTION TOO (#4176 review cycle 3, P2). The argv is
# readable and does not name the driver, so nothing may be proven: NO lock (we hold nothing) and the rows
# are KEPT, so the next pass does not re-plan the same PRs inside the cooldown.
# MUTANT it reddens: rolling the rows back on an argv mismatch, which re-rails the same PRs every pass over
# a live process nobody has identified.
BATCH_DRIVER="$T/driver-exec.py"
cat > "$BATCH_DRIVER" <<'PY'
import os
os.execv("/bin/sleep", ["sleep", "30"])
PY
: > "$TRIED"; : > "$T/act.log"; rm -f "$(batch_lock_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g6.log" \
  && bad "D·6: a live process whose argv is not the driver was reported as a started batch" \
  || ok "D·6: an unidentifiable live pid is NOT a launched batch"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 2 "D·6: the rows are KEPT (the process is alive; a re-plan inside the cooldown is the duplicate-group shape)"
[ -s "$(batch_lock_file owner/repo)" ] && bad "D·6: a lock was written for a pid that was never proven to be the driver" \
  || ok "D·6: no lock is written when the argv cannot be fenced"
grep -qF 'reason=argv-mismatch' "$T/act.log" \
  && ok "D·6: the cause is named in greppable form (reason=argv-mismatch)" \
  || bad "D·6: the argv-mismatch arm does not name its cause: $(tail -1 "$T/act.log")"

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

echo "── E·2. the IN-FLIGHT deferral is scoped to the population a group actually OWNS (at-head green) ──"
# ⛔ THE DEFERRAL USED TO SHADOW THE REVIEW ARM (#4176 review cycle 3, P1 — two reviewers). The group
# builder admits only `_att = at-head` rows, so `green` + `at-head` is exactly what an in-flight group
# holds — but the deferral was `green` alone, and it sits BEFORE the attestation/review arm. A green row
# whose attestation is `absent`/`stale`/`rejected` was therefore neither grouped NOR reviewed, for the
# life of EVERY successive group (each pass with any at-head PR re-sets `_batch_inflight=1`), and nothing
# was published on the PR either — the awaiting-review publishers live in the arm it never reached.
# The condition is DRIVEN from the shipped line, so the mutant that reddens it is the real one.
DEFER_LINE=$(grep -m1 -F 'if [ "$_batch_inflight" = 1 ]' "$SUT")
DEFER_COND=${DEFER_LINE##*if }
DEFER_COND=${DEFER_COND%; then}
deferred_here() {  # $1 = kind, $2 = attestation; rc 0 = the loop DEFERS this candidate
  local _kind=$1 _att=$2 _batch_inflight=1
  eval "$DEFER_COND"
}
if [ -z "$DEFER_COND" ]; then
  bad "E·2: the loop has no in-flight deferral at all — a second group is planned over the PRs a live one owns"
else
  # MUTANT this arm reddens: dropping the `at-head` clause from the condition — a live group then suppresses
  # every green row, including the ones it refused to take, and their review arm is unreachable.
  deferred_here green at-head \
    && ok "E·2: a green AT-HEAD row IS deferred while a group is in flight — that is the row the group owns ($DEFER_COND)" \
    || bad "E·2: a green at-head row is NOT deferred while a group is in flight — a second group is planned over the same PRs"
  for _a in stale absent rejected needs-review ''; do
    deferred_here green "$_a" \
      && bad "E·2: a green '${_a:-empty}' row is DEFERRED to the in-flight group — it is not in that group (only at-head rows are), so its review arm is unreachable and nothing is published (MUTANT: the green-only condition)" \
      || ok "E·2: a green '${_a:-empty}' row reaches the arm that owns it (NOT deferred to the group)"
  done
  # MUTANT: widening the deferral to red rows — a red head has to change before an attestation can land it
  # and the group never takes one, so deferring it would stall the red arm behind a group that cannot plan it.
  deferred_here red at-head \
    && bad "E·2: a RED at-head row is deferred to the in-flight group, which never takes a red row" \
    || ok "E·2: a RED row is not deferred to the group (a group only lands AT/CARRY green rows)"
  # …and with NO group in flight nothing is deferred, whatever the row looks like (the clause is a GROUP
  # test, not a row filter that leaks into the ordinary pass).
  ( _kind=green; _att=at-head; _batch_inflight=0; eval "$DEFER_COND" ) \
    && bad "E·2: the deferral fires with NO group in flight" \
    || ok "E·2: with no group in flight no row is deferred by this clause"
fi

# ⛔ (E·3) THE IN-FLIGHT MESSAGE MUST SURVIVE ITS OWN EXPANSION (#4176 review CYCLE 4, P2 — measured). The
# BATCH-IN-FLIGHT line carried BARE backticks around `rail_already_running` inside a DOUBLE-QUOTED string, so
# bash ran it as COMMAND SUBSTITUTION: it CALLED the function with no arguments, died under `set -u` on `$1`,
# and deleted the clause at the exact word that explains the deferral — plus one `$1: unbound variable` on
# stderr on EVERY pass a group was in flight. A bare `BATCH-IN-FLIGHT` TOKEN match passes straight over that
# hole, which is how it survived three review cycles; so this arm EXPANDS the shipped line and matches the
# EXPLANATION FRAGMENT, the same way `auto-rail.accounting.test.sh` pins its refusal reasons rather than just
# `REFUSED: MAX_TOTAL=`. MUTANT it reddens: any re-bared backtick, or a deleted/truncated clause.
_inflight_line=$(grep -m1 'log_line "\$repo BATCH-IN-FLIGHT ' "$SUT")
if [ -z "$_inflight_line" ]; then
  bad "E·3: the pass loop has no BATCH-IN-FLIGHT message at all"
else
  # ⛔ THE STUBS LIVE IN A FILE, NOT INSIDE A `$( … )` BLOCK (#2096, measured 2026-12-02).
  # `scripts/check-false-pass-shapes.sh` counts braces with a HEURISTIC and does not strip comments, so a
  # one-line function body nested in a multi-line command substitution made it read this whole file as a
  # PARTIAL scan (its tail attributed to that block) and `check-false-pass-shapes.test.sh` went red — on a
  # file with no false-PASS shape at all. A heredoc'd stub script is scanned by neither reader, and it is
  # also the more faithful reproduction: the shipped line is `eval`d by bash under `set -u` in a REAL
  # subshell, exactly as it runs in `auto-rail.sh`, with `$1` from the grep just above.
  # ⛔ AND THE STUB'S OWN ARGV IS NOT THE FUNCTION'S (#4176 review cycle 7, P2 — measured): the shipped line
  # calls `batch_lock_file "$repo"` with ONE argument, so inside the function `$1` is the repo and `$2` does
  # not exist. A stub reading `$2` therefore DIED under `set -u` instead of returning the path — the arm
  # still passed on its pattern match while the pristine expansion was unfaithful (an empty lock and one
  # `unbound variable` per run), i.e. the arm could no longer tell a correct call from a dropped argument.
  # The path is hoisted to the stub's TOP LEVEL, where `$2` really is the script's second argument.
  cat >"$T/inflight-stub.sh" <<'STUB'
set -u
log_line() { printf '%s' "$1"; }
# The pre-fix string CALLS this with NO arguments; the stub takes `$1` exactly like the real one, so an
# unescaped backtick reproduces the `set -u` death instead of being rescued by a tolerant stub.
rail_already_running() { local _r=$1; printf 'RAIL'; }
# ⛔ THE STUB MUST ASSERT THE CALL IT ANSWERS (#4176 review cycles 8-9, P2 — measured): a stub that IGNORES
# its own arguments prints the same path whether the shipped line passes `"$repo"`, the wrong variable, or
# nothing at all — so a mutant SUT that drops the argument (and, before cycle 9, one that passed a WRONG
# ARGUMENT that happens to exist in the stub's scope) stayed 87/87 GREEN. The stub therefore DERIVES the path
# from its argument exactly as the shipped function does (`printf '%s' "$1" | tr '/' '-'`) and asserts arity:
# fewer than one argument is the `$1: unbound variable` death the real function dies.
LOCK_DIR=$2
batch_lock_file() {
  [ "$#" -ge 1 ] || { printf 'STUB-ARITY-0: batch_lock_file called with no argument\n' >&2; return 1; }
  printf '%s/batch-%s.lock' "$LOCK_DIR" "$(printf '%s' "$1" | tr '/' '-')"
}
repo=daniel-ospina/agent-infra
eval "$1"
STUB
  _inflight_out=$(bash "$T/inflight-stub.sh" "$_inflight_line" "$T" 2>"$T/inflight.err")
  case "$_inflight_out" in
    # ⛔ ONE PATTERN, SINGLE-QUOTED, WITH THE BACKTICKED NAME INSIDE IT — not two fragments joined by `*`.
    # The mutant does not delete the whole clause, it deletes exactly the BACKTICKED WORD (the command
    # substitution expands empty), so a two-fragment pattern with `*` between them matches the broken
    # message as happily as the fixed one and this arm would prove nothing (measured on the first draft).
    *'the duplicate-merge shape `rail_already_running` cannot see between two rails of the first'*)
      ok "E·3: the in-flight message keeps its EXPLANATION after expansion, backticked function name and all (${#_inflight_out} chars)" ;;
    *BATCH-IN-FLIGHT*)
      bad "E·3: BATCH-IN-FLIGHT is emitted but its EXPLANATION is TRUNCATED at 'the duplicate-merge shape' (${#_inflight_out} chars) — the backticked word was eaten by command substitution; escaping the backticks is the fix" ;;
    *)
      bad "E·3: the BATCH-IN-FLIGHT message does not survive expansion at all ('${_inflight_out:0:60}') — a bare backtick in a double-quoted log message runs the function as a command" ;;
  esac
  # ⛔ THE PRISTINE EXPANSION MUST BE SILENT ON STDERR. This is the half of the shipped bug that a token
  # match cannot see: the pre-fix string ALSO wrote `$1: unbound variable` on every pass. MEASURED ON THE FILE,
  # not on `$(cat …)` — command substitution DELETES all trailing newlines, so `${#_inflight_err}` reads 0 for
  # a stub that writes a bare newline (review cycle 8, P2 — measured). MUTANT it reddens: a stub that reads a
  # function argument the shipped line does not pass, and a stub whose function is called with no argument
  # (the stub's own arity assert writes the same `$1`-style death the real function produces).
  ck "$(wc -c < "$T/inflight.err" | tr -d ' ')" 0 "E·3: the pristine expansion writes NOTHING to stderr (a stub reading an argument the shipped line does not pass reddens here)"
  case "$_inflight_out" in
    *"lock $T/batch-daniel-ospina-agent-infra.lock"*) ok "E·3: the shipped line's own \$(batch_lock_file \"\$repo\") reached the stub as ITS argument — the path is the repo-keyed name \`auto-rail.sh\` builds (${#_inflight_out} chars)" ;;
    *) bad "E·3: the lock path did not reach the message in its repo-keyed form — the stub is not answering the call the shipped line makes ('${_inflight_out:0:80}')" ;;
  esac
fi

# ── F: #5095 — auto-rail candidate loops must read from fd 3 and detach stdin on surface_policy ────
if grep -Eq '^[[:space:]]*while IFS=.*read -r -u 3 _kind pr _att' "$SUT" \
   && grep -Eq '^[[:space:]]*done 3< "\$_cand"' "$SUT" \
   && ! grep -Eq '^[[:space:]]*done < "\$_cand"' "$SUT"; then
  ok "F·1: both auto-rail candidate loops read from fd 3 (no bare 'done < \"\$_cand\"' vulnerable to stdin drain, #5095)"
else
  bad "F·1: auto-rail still has a candidate loop reading from fd 0 ('done < \"\$_cand\"') — a stdin-reading child can drop all remaining candidates (#5095)"
fi

# Runtime check: auto_rail_surface_gate must NOT drain fd 0 even when called inside a bare fd-0 loop.
_f2_dir="$T/f2-stdin"
mkdir -p "$_f2_dir"
cat >"$_f2_dir/surface_policy.py" <<'EOF_F2_SP'
import sys
# Drain stdin if caller forgot </dev/null — simulates gh-shim eating fd 0.
_ = sys.stdin.read()
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "is-active":
    print("ACTIVE")
    sys.exit(0)
if cmd == "evaluate":
    pr = sys.argv[sys.argv.index("--pr") + 1]
    print("PARK_HUMAN_BASELINE" if pr == "17693" else "PASS")
    sys.exit(0)
if cmd == "ensure-auto-disabled":
    sys.exit(0)
if cmd == "resolve-park-state-dir":
    sys.exit(1)
EOF_F2_SP
printf 'green\t17693\tat-head\ngreen\t17724\tat-head\ngreen\t17727\tat-head\n' >"$_f2_dir/cand.tsv"
_f2_seen=$(bash -c '
  set -u
  LOG="/dev/null"
  log_line() { :; }
  _AR_HERE="'"$_f2_dir"'"
  eval "$(awk "/^auto_rail_surface_gate\(\) \{/,/^\}/" "'"$SUT"'")"
  seen=""
  while IFS=$'\''\t'\'' read -r _k _pr _a; do
    auto_rail_surface_gate "daniel-ospina/tortoise" "$_pr" "deadbeef" "main" || true
    seen="${seen}${_pr},"
  done < "'"$_f2_dir/cand.tsv"'"
  printf "%s" "$seen"
')
ck "$_f2_seen" "17693,17724,17727," "F·2: PARK_HUMAN_BASELINE on candidate #1 with stdin-draining surface_policy.py still visits all 3 candidates even on fd 0 (#5095)"

echo "───────────────────────────────────────────────────────────────────"
if [ "$fail" -eq 0 ]; then echo "✅ auto-rail batch suite: all $pass assertions passed"
else echo "❌ auto-rail batch suite: $fail failure(s), $pass passed"; fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
