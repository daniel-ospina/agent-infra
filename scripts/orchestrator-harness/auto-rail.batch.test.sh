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
#   3. does the group's claim actually expire, so a dead batch cannot
#      pin the green queue for ever?                                      (C — the #8175 class)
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
eval "$(sed -n '/^batch_claim_file() {/,/^}$/p' "$SUT")"
eval "$(sed -n '/^batch_claim_live() {/,/^}$/p' "$SUT")"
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

echo "── C. the group claim EXPIRES: a dead batch cannot pin the green queue for ever ──"
BATCH_CLAIM_MAX_S=60
sleep 300 & LIVE=$!
printf '%s %s\n' "$LIVE" "$(date +%s)" > "$(batch_claim_file owner/repo)"
batch_claim_live owner/repo && ok "C: a live pid with a fresh epoch HOLDS the green population" \
  || bad "C: a live claim did not read as live"
printf '%s %s\n' "$LIVE" "$(( $(date +%s) - 3600 ))" > "$(batch_claim_file owner/repo)"
batch_claim_live owner/repo && bad "C: an EXPIRED claim still blocked the queue (#8175: the only exit would be a human)" \
  || ok "C: a claim older than BATCH_CLAIM_MAX_S expires by itself"
printf '%s %s\n' 999999 "$(date +%s)" > "$(batch_claim_file owner/repo)"
batch_claim_live owner/repo && bad "C: a dead pid still blocked the queue" \
  || ok "C: a dead pid is not a live batch"
printf 'garbage\n' > "$(batch_claim_file owner/repo)"
batch_claim_live owner/repo && bad "C: an unparseable claim blocked the queue (an unreadable value read as true)" \
  || ok "C: an unparseable claim does not block (absence is not a verdict, and neither is noise)"
kill -9 "$LIVE" 2>/dev/null

echo "── D. ONE group dispatch: the claim, the cooldown rows, and the rollback ──"
GROUP="$T/group.tsv"
printf '11\t%s\t%s\n22\t%s\t%s\n' "$(printf 'a%.0s' {1..40})" "$RAIL_DIR/auto-o-r-11.out" \
  "$(printf 'b%.0s' {1..40})" "$RAIL_DIR/auto-o-r-22.out" > "$GROUP"

# (D1) a driver that STARTS proves the batch: claim written, rows written, one launch.
BATCH_REPO_DIR="$T"
BATCH_DRIVER="$T/driver-ok.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys, time
print("BATCH-PLAN repo=owner/repo n=2 land=2 refused=0 unverifiable=0 head-mismatch=0")
sys.stdout.flush()
time.sleep(0.2)
PY
: > "$TRIED"; rm -f "$(batch_claim_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g1.log" && ok "D: a started group is reported as started" \
  || bad "D: dispatch_batch reported failure over a driver that started"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 2 "D: one cooldown row per PR was written BEFORE the launch (so a duplicate pass is bounded)"
[ -s "$(batch_claim_file owner/repo)" ] && ok "D: the group claim was written on proof of a live child" \
  || bad "D: no claim was written"
claim_pid="$(awk '{print $1}' "$(batch_claim_file owner/repo)")"
case "${claim_pid:-}" in ''|*[!0-9]*) bad "D: the claim does not name a numeric pid (got '${claim_pid:-none}')";; *) ok "D: the claim names the driver's own pid";; esac
grep -q 'BATCH-PLAN' "$T/g1.log" && ok "D: the driver's own log carries the plan (the operator's evidence)" \
  || bad "D: the group log does not carry the driver's output"

# (D2) a driver that DIES WITHOUT OUTPUT must roll the rows back — otherwise two PRs are suppressed for a
# cooldown over a batch that never ran (`nohup … &` returns 0 whether or not anything ran).
BATCH_DRIVER="$T/driver-dead.py"
cat > "$BATCH_DRIVER" <<'PY'
import sys
sys.exit(1)
PY
: > "$TRIED"; rm -f "$(batch_claim_file owner/repo)"
dispatch_batch owner/repo "$GROUP" "$T/g2.log" && bad "D: a dead driver was reported as a started batch" \
  || ok "D: a driver that produced no output is a FAILED launch"
ck "$(wc -l < "$TRIED" | tr -d ' ')" 0 "D: its cooldown rows were ROLLED BACK (the PRs are retried next pass)"
[ -s "$(batch_claim_file owner/repo)" ] && bad "D: a claim was left by a batch that never started" \
  || ok "D: no claim is left behind by a failed launch"

echo "── E. the pass loop USES the group, and the per-PR path is the declared fallback (text) ──"
grep -qF 'if batch_claim_live "$repo"; then' "$SUT" \
  && ok "E: the pass consults the group claim before planning another group" \
  || bad "E: the pass never consults the batch claim"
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
