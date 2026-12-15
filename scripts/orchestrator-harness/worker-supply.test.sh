#!/bin/bash
# worker-supply.test.sh — the supply half of the repair pool, DRIVEN (agent-infra#2700).
#
# ⛔ WHAT THIS SUITE IS FOR. The defect is measured and it is not subtle: `pr-doctor` printed
# `capacity fix=16 review=12, inflight=0 (alive=0 unknown=0)` and
# `REFUSING: 16 order(s) no worker accepted and nothing was dispatched` on three consecutive passes
# while nothing in the fleet refilled the pool, because dispatch was the ONLY thing that had ever
# created a repair worker. A test that greps a log for `refilled` would pass on a supervisor that
# refills nothing. So every assertion here is BEHAVIOURAL: the shipped `worker-supply.sh` is RUN
# against a stub dispatcher that shares the real one's grammar (`name worktree prompt cap kind`,
# `--status`), and the assertions are on (a) what was actually spawned, (b) what the HARNESS's own
# reader says afterwards, and (c) whether the dangerous direction — two workers in one worktree — is
# possible.
#
# ⛔ THE ONE ASSERTION THAT IS NOT MINE TO INVENT is the doctor's own reader. `worker_live_for()` is
# imported from the shipped `pr-doctor.py` and asked, before and after a refill: `absent` is the state
# in which the doctor's next pass has no worker and must place the order again; `live` is the state in
# which the pool is supplied. Grading that against my own stub would be grading my own copy.
# (The literal `dispatched N of M` line cannot be produced offline: a real pass needs a `gh` fixture
# for the PR list, check-runs, changed files AND the classifier's attestation read. What is asserted
# instead is the precondition that line is computed from — and the honest gap is declared here rather
# than papered over with a stub that prints the sentence.)
#
# Cases (the brief's, in order):
#   (a) a dead worker is refilled, and the doctor's own reader flips absent -> live
#   (b) two supervisors: the second refuses (rc=4) and touches nothing
#   (c) the capacity budget is respected — never more than fix+review live
#   (d) a worker that dies mid-order is replaced and the order is re-offered EXACTLY ONCE
#   (e) mutation: replace the refill step with a no-op => (a) reddens
# plus the guards that keep the design honest: no merge authority, capacity pinned to pr-doctor's own
# reader, and the shipped unit/plist properties that make the supervisor supervised at all.
#
# Hermetic: no network, no gh, no real PRs, no sudo, no service manager. Run: bash worker-supply.test.sh
HERE="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
# Clear Git's repository-local selectors before any fixture Git action (git githooks guidance).
if ! _git_local_env="$(git rev-parse --local-env-vars 2>/dev/null)" || [ -z "$_git_local_env" ]; then
  echo "FATAL: cannot enumerate Git repository selectors" >&2
  exit 2
fi
unset $_git_local_env
unset _git_local_env
SUPPLY="$HERE/worker-supply.sh"
PRDOCTOR="$(cd "$HERE/.." 2>/dev/null && pwd)/pr-doctor.py"
INSTALLER="$(cd "$HERE/../.." 2>/dev/null && pwd)/scripts/install-worker-supply.sh"
UNIT_TPL="$(cd "$HERE/../.." 2>/dev/null && pwd)/templates/systemd/eldato-worker-supply.service"
PLIST_TPL="$(cd "$HERE/../.." 2>/dev/null && pwd)/templates/launchd/com.eldato.worker-supply.plist"

[ -f "$SUPPLY" ] || { echo "FATAL: $SUPPLY not found"; exit 1; }
[ -f "$PRDOCTOR" ] || { echo "FATAL: $PRDOCTOR not found (the doctor's own reader is asserted)"; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/worker-supply-test.XXXXXX")" || exit 1
PASS=0; FAIL=0
# ⛔ A FAKE WORKER'S LIFE IS A SUB-SECOND VARIABLE, NEVER A BARE `sleep 300` (measured 2026-10-27).
# This suite took >45 min and never finished, and the CAUSE WAS NOT THE SLEEP ITSELF — both halves are
# here, because fixing only one leaves the suite either slow or wrong:
#   * a stub worker `( sleep 300 ) &` INHERITS the stub dispatcher's stdout, which is the pipe the
#     supervisor's `out="$(bounded … bash "$DISPATCH" …)"` is reading — so the supervisor blocked on
#     EOF for the worker's ENTIRE life. This is not a stub quirk: `nonblocking-dispatch.sh` closes its
#     worker's stdout (`exec >/dev/null 2>&1`) and its own comment records the measurement (5.02 s
#     captured vs 0.03 s uncaptured) because of exactly this. The stub MUST mirror it, or it grades a
#     friendlier contract than the shipped dispatcher AND no lifetime short of zero finishes the suite.
#   * a 5-minute lifetime *also* made every case's floor 5 minutes by construction, so the fake worker
#     now PARKS on the case's sentinel in WORKER_STUB_LIFETIME slices instead of sleeping out a fixed
#     sentence: a case ends when the case ends, and a fake worker costs no wall-clock at all.
# The suite is timed at the end and must stay inside `SUITE_BOUND_S` (180 s — raised from 60 s by
# measurement, not preference: the suite takes ~100-120 s on a saturated 10-CPU box, printed beside the
# number so the next reader can tell saturation from an unbounded test).
WORKER_STUB_LIFETIME="${WORKER_STUB_LIFETIME:-0.3}"
case "$WORKER_STUB_LIFETIME" in ''|*[!0-9.]*) echo "FATAL: WORKER_STUB_LIFETIME='$WORKER_STUB_LIFETIME' is not a number"; exit 1 ;; esac
export WORKER_STUB_LIFETIME
SUITE_START=$(date +%s)
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }

# ── fixture ───────────────────────────────────────────────────────────────────────────────────
O="$TMP/O"; BG="$O/bg"; ST="$O/state"; SPAWNS="$TMP/spawns.tsv"; PIDS="$TMP/pids"
# The case sentinel: touching it ends every fake worker the case's fixture started (and `reset`
# removes it again), so a case can never be outlived by its own stubs. Exported because the stub
# DISPATCHER is a separate process and must be able to see it.
WORKER_STUB_STOP="$TMP/workers.stop"; export WORKER_STUB_STOP
# A fake worker: stdout closed FIRST (the load-bearing half — see the header), then a park that ends
# when the case does. Costs no wall-clock, and answers `running` for as long as the case needs it.
stub_worker() { # -> echoes the pid of a process that answers `running`
  ( exec >/dev/null 2>&1
    while [ ! -f "$WORKER_STUB_STOP" ]; do sleep "$WORKER_STUB_LIFETIME"; done ) &
  echo "$!"
}
cleanup() {
  : > "$WORKER_STUB_STOP" 2>/dev/null
  if [ -f "$PIDS" ]; then
    while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null; done < "$PIDS"
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# The stub dispatcher: the REAL grammar, no gates. `--status` answers exactly as
# `nonblocking-dispatch.sh` does (rc file first, then `kill -0` on the pid, else `lost`), because the
# supervisor must not be able to pass this suite against a friendlier contract than the shipped one.
mk_dispatcher() {
  mkdir -p "$BG" "$ST"
  cat > "$O/nonblocking-dispatch.sh" <<'EOS'
#!/usr/bin/env bash
O="$(cd "$(dirname "$0")" && pwd)"; D="$O/bg"
if [ "${1:-}" = "--status" ]; then
  NAME="${2:-}"
  RC="$(cat "$D/$NAME.rc" 2>/dev/null || true)"
  PID="$(cat "$D/$NAME.pid" 2>/dev/null || true)"
  if [ -n "$RC" ]; then
    if [ "$RC" = "0" ]; then echo "$NAME done rc=0"; else echo "$NAME failed rc=$RC"; fi
  elif [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    echo "$NAME running pid=$PID"
  else
    echo "$NAME lost (no exit status recorded and pid ${PID:-<unknown>} is gone)"
  fi
  exit 0
fi
NAME="$1"; WT="$2"; PROMPT="$3"; T="${4:-2400}"; WK="${5:-bg}"
[ -d "$WT" ]     || { echo "no worktree $WT" >&2; exit 2; }
[ -f "$PROMPT" ] || { echo "no prompt file $PROMPT" >&2; exit 2; }
printf '%s\t%s\t%s\t%s\t%s\n' "$NAME" "$WT" "$PROMPT" "$T" "$WK" >> "${SPAWNS:-$O/spawns.tsv}"
rm -f "$D/$NAME.rc"
printf 'name=%s\nworktree=%s\nbranch=%s\nkind=%s\nprompt=%s\nstarted=%s\ncap=%ss\n' \
  "$NAME" "$WT" "$(git -C "$WT" branch --show-current 2>/dev/null)" "$WK" "$PROMPT" \
  "$(date '+%Y-%m-%d %H:%M:%S')" "$T" > "$D/$NAME.started"
# the worker: `exec >/dev/null 2>&1` FIRST, exactly as `nonblocking-dispatch.sh` does it (a worker
# that holds the caller's captured pipe makes a "non-blocking" dispatcher block — measured 5.02 s vs
# 0.03 s in that script's own comment), then a park that ends with the CASE, not with a sleep.
( exec >/dev/null 2>&1
  while [ ! -f "${WORKER_STUB_STOP:-/nonexistent}" ]; do sleep "${WORKER_STUB_LIFETIME:-0.3}"; done ) &
echo "$!" > "$D/$NAME.pid"
echo "$!" >> "${SPAWNS:-$O/spawns.tsv}.pids"
exit 0
EOS
  chmod +x "$O/nonblocking-dispatch.sh"
}

reset() {
  # end every fake worker the PREVIOUS case started, then start the next case with a fresh sentinel
  : > "$WORKER_STUB_STOP" 2>/dev/null
  if [ -f "$PIDS" ]; then
    while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null; done < "$PIDS"
  fi
  [ -f "$SPAWNS.pids" ] && { while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null; done < "$SPAWNS.pids"; }
  rm -rf "$TMP/O" "$TMP/wt" "$SPAWNS" "$SPAWNS.pids" "$TMP/briefs" "$TMP/bin"
  rm -f "$WORKER_STUB_STOP"
  : > "$PIDS"
  mk_dispatcher
  mkdir -p "$TMP/briefs" "$TMP/wt" "$TMP/bin"
}

# a real git worktree on the branch the order names — the supervisor REFUSES a tree that moved
mkwt() { # <dir> <branch>
  mkdir -p "$1"
  git -C "$1" init -q 2>/dev/null
  git -C "$1" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m x 2>/dev/null
  git -C "$1" checkout -q -b "$2" 2>/dev/null
}

# an ACCEPTED order: the record `nonblocking-dispatch.sh` writes, and nothing else
mkorder() { # <name> <wt> <branch> <brief> <cap> [<started>]
  local name="$1" wt="$2" branch="$3" brief="$4" cap="${5:-2400}" stamp="${6:-$(date '+%Y-%m-%d %H:%M:%S')}"
  printf 'name=%s\nworktree=%s\nbranch=%s\nkind=%s\nprompt=%s\nstarted=%s\ncap=%ss\n' \
    "$name" "$wt" "$branch" prfix "$brief" "$stamp" "$cap" > "$BG/$name.started"
}

live_worker() { # <name> — a pid that answers `running`
  local p; p="$(stub_worker)"
  echo "$p" > "$BG/$1.pid"
  echo "$p" >> "$PIDS"
}

sup() { # <args...> — run the SHIPPED supervisor against the fixture
  O="$O" bash "$SUPPLY" "$@"
}

spawn_count() { [ -f "$SPAWNS" ] && wc -l < "$SPAWNS" | tr -d ' ' || echo 0; }
spawns_for() { # <name>
  [ -f "$SPAWNS" ] || { echo 0; return 0; }
  awk -F'\t' -v n="$1" '$1==n { c++ } END { printf "%d\n", c+0 }' "$SPAWNS"
}
spawn_worktree_for() { # <name> — field two of the matching spawn record
  [ -f "$SPAWNS" ] || return 0
  awk -F'\t' -v n="$1" '$1==n { print $2; exit }' "$SPAWNS"
}
phys_path() { ( cd -P -- "${1:-/nonexistent}" 2>/dev/null && pwd -P ) || true; }
record_field() { awk -F= -v k="$1" '$1==k { print $2; exit }' "$ST/worker-supply.state" 2>/dev/null; }

# the DOCTOR's own reader, imported from the shipped file (not re-implemented here)
py_live_for() { # <pr-number> -> live|absent|unknown
  O="$O" perl -e 'alarm shift; exec @ARGV' 60 python3 - "$PRDOCTOR" "$1" <<'PY' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("prdoctor", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
v = m.worker_live_for(int(sys.argv[2]))
print({True: "live", False: "absent", None: "unknown"}[v])
PY
}

py_capacity() { # <max_fix> <max_review> -> "fix review"  (pr-doctor's OWN capacity(), the one home)
  MAX_FIX="$1" MAX_REVIEW="$2" python3 - "$PRDOCTOR" <<'PY' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("prdoctor", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
c = m.capacity()
print(c["max_fix"], c["max_review"])
PY
}

echo "== worker-supply.test.sh =="

# ⛔ THE FIXTURE BRIEFS MUST SATISFY THE GATE THAT JUDGES THEM (agent-infra#3958). Every re-offer is
# REVALIDATED against `brief-gate.sh` now, so the old bare `echo brief > …` fixture is a brief the real
# gate REFUSES — a brief that could not be dispatched on any real box. Left as it was, every healthy-path
# case below would redden for the FIXTURE's sake instead of for the behaviour it grades, which is the
# "grading my own stub" trap this suite's header warns about in the other direction.
# The admitted brief is RENDERED BY THE SHIPPED GATE (`--section worker` — the same call `pr-doctor`
# splices into every worker brief, so a healthy fixture is byte-identical in kind to a real order) and
# cached ONCE: the gate costs ~0.2 s and the suite has a bounded wall clock (`SUITE_BOUND_S`, 180 s).
# Case (j) keeps a REFUSED brief on purpose, and asserts the gate really refuses it.
ADMITTED_BRIEF="$TMP/admitted-brief.txt"
bash "$HERE/brief-gate.sh" --section worker > "$ADMITTED_BRIEF" 2>/dev/null
if bash "$HERE/brief-gate.sh" --check "$ADMITTED_BRIEF" worker >/dev/null 2>&1; then
  ok "fixture: the shipped brief gate ADMITS its own rendered worker brief (a healthy re-offer is a real, dispatcheable order)"
else
  bad "fixture: \`brief-gate.sh --section worker\` renders a brief its own --check REFUSES — the healthy-path cases would grade the fixture, not the supervisor"
fi
mkbrief() { # <path> — an order brief the gate will ADMIT
  cp "$ADMITTED_BRIEF" "$1" 2>/dev/null || :
  return 0
}

# ── (a) a dead worker is refilled ─────────────────────────────────────────────────────────────
echo "-- (a) dead worker refilled"
reset
mkwt "$TMP/wt/prd-11" fix/11
mkbrief "$TMP/briefs/prd-11.txt"
mkorder prd-11 "$TMP/wt/prd-11" fix/11 "$TMP/briefs/prd-11.txt" 2400 "2026-10-27 01:00:00"
before="$(py_live_for 11)"
[ "$before" = "absent" ] && ok "precondition: the doctor's reader says the order has NO worker ($before) — the pool is empty" \
                         || bad "precondition: doctor's reader said '$before', expected absent"

O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1; rc=$?
[ "$rc" = "0" ] && ok "pass rc=0 (a refill happened)" || bad "pass rc=$rc, expected 0"
[ "$(spawn_count)" = "1" ] && ok "exactly ONE worker was spawned for the dead order" \
                           || bad "spawn count $(spawn_count), expected 1"
row="$(head -1 "$SPAWNS" 2>/dev/null)"
_r_nf="$(printf '%s\n' "$row" | awk -F'\t' 'NF { print NF }')"
_r_name="$(printf '%s\n' "$row" | awk -F'\t' '{print $1}')"
_r_wt="$(printf '%s\n' "$row" | awk -F'\t' '{print $2}')"
_r_prompt="$(printf '%s\n' "$row" | awk -F'\t' '{print $3}')"
_r_cap="$(printf '%s\n' "$row" | awk -F'\t' '{print $4}')"
_r_kind="$(printf '%s\n' "$row" | awk -F'\t' '{print $5}')"
_r_want_wt="$(phys_path "$TMP/wt/prd-11")"
_r_got_wt="$(phys_path "$_r_wt")"
if [ "$_r_nf" = "5" ] \
   && [ "$_r_name" = "prd-11" ] \
   && [ -n "$_r_want_wt" ] && [ -n "$_r_got_wt" ] && [ "$_r_got_wt" = "$_r_want_wt" ] \
   && [ "$_r_prompt" = "$TMP/briefs/prd-11.txt" ] \
   && [ "$_r_cap" = "2400" ] \
   && [ "$_r_kind" = "prfix" ]; then
  ok "the re-offer carried the order's OWN argv (physical worktree, brief, cap, kind=prfix) — the one dispatcher's grammar, replayed"
else
  bad "re-offer argv was '$row' — expected the recorded worktree/brief/cap/kind (physical worktree '$_r_want_wt')"
fi
after="$(py_live_for 11)"
[ "$after" = "live" ] && ok "the doctor's own reader now says the pool is supplied ($after)" \
                     || bad "doctor's reader said '$after' after the refill, expected live"
[ "$(record_field decision)" = "refilled" ] && ok "the pass record says decision=refilled" \
                                           || bad "pass record decision='$(record_field decision)', expected refilled"

# a second pass in the same state must NOT spawn again (the refilled worker is live)
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawn_count)" = "1" ] && ok "a second pass spawns NOTHING (the refilled worker holds the slot)" \
                          || bad "a second pass spawned again: $(spawn_count) total"
# the operator's verb is `heal` — the word you reach for when `status` shows dead orders. It is ONE
# alias for the one-shot pass, and a usage error in the moment that matters is how a runbook rots.
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup heal >"$TMP/heal.out" 2>&1; rch=$?
[ "$rch" = "0" ] && ! grep -q 'usage:' "$TMP/heal.out" \
  && ok "the \`heal\` verb is the same one-shot pass (rc=0, not a usage error)" \
  || bad "\`heal\` is not an accepted verb (rc=$rch: $(head -1 "$TMP/heal.out"))"
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/status.out" 2>&1; rcs=$?
[ "$rcs" = "0" ] && grep -q 'now:   orders=1' "$TMP/status.out" \
  && ok "\`status\` prints a FRESH count (orders=1, live=1) — the record is not the reading" \
  || bad "\`status\` did not report a fresh live count (rc=$rcs)"

# ── (b) two supervisors: one refuses, workers untouched ───────────────────────────────────────
echo "-- (b) single-instance guard (pid + lock)"
reset
mkwt "$TMP/wt/prd-12" fix/12
mkbrief "$TMP/briefs/prd-12.txt"
mkorder prd-12 "$TMP/wt/prd-12" fix/12 "$TMP/briefs/prd-12.txt"
# a REAL supervisor holds the lock for its lifetime; the second must refuse rather than drain alongside it
O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_INTERVAL_S=60 MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" --loop >"$TMP/loop.out" 2>&1 &
LOOP_PID=$!
echo "$LOOP_PID" >> "$PIDS"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -f "$ST/worker-supply.lock/pid" ] && break
  sleep 0.2
done
[ -f "$ST/worker-supply.lock/pid" ] && ok "the loop took the lock ($(cat "$ST/worker-supply.lock/pid" 2>/dev/null))" \
                                   || bad "the loop never took the lock"
# ⛔ THE LOOP'S OWN FIRST PASS MUST HAVE FINISHED BEFORE THE COUNT IS TAKEN. The lock file appears as
# soon as the loop takes it, which is BEFORE its first pass spawns anything, so capturing the count
# there races the very work this assertion tries to isolate (measured: 0 -> 1, a false failure, after
# a change that made the first pass slower). The pass record is written at the END of a pass — wait
# for it, bounded, then count.
for (( _w = 0; _w < 100; _w++ )); do
  [ -f "$ST/worker-supply.state" ] && break
  sleep 0.1
done
n_before="$(spawn_count)"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/second.out" 2>&1; rc2=$?
[ "$rc2" = "4" ] && ok "the second supervisor exits 4 (ALREADY-RUNNING)" \
                 || bad "the second supervisor exited $rc2, expected 4"
[ "$(spawn_count)" = "$n_before" ] && ok "the second supervisor spawned NOTHING ($n_before before, $(spawn_count) after)" \
                                   || bad "the second supervisor touched workers ($n_before -> $(spawn_count))"
grep -q 'ALREADY-RUNNING' "$TMP/second.out" 2>/dev/null && ok "the refusal NAMES itself on the record (ALREADY-RUNNING)" \
                                                        || bad "the refusal printed no ALREADY-RUNNING line"
# ⛔ A SUPERVISOR THAT IGNORES SIGTERM IS PINNED, NOT SUPERVISED. `trap 'lock_release' TERM` releases
# the lock and lets the loop CONTINUE (and bash defers a trapped signal until the foreground command --
# `sleep $INTERVAL_S` -- returns), so `systemctl stop` / a launchd unload waited a whole interval and
# then left the loop running WITHOUT its single-instance guard. `wait "$LOOP_PID"` is what hung the
# first attempt for ever, so the stop is now BOUNDED and ASSERTED rather than assumed.
kill -TERM "$LOOP_PID" 2>/dev/null
stopped=0
for (( _i = 0; _i < 50; _i++ )); do
  kill -0 "$LOOP_PID" 2>/dev/null || { stopped=1; break; }
  sleep 0.1
done
[ "$stopped" = 1 ] && ok "the supervisor STOPS on SIGTERM inside its interval (a --loop that never exits pins systemctl stop)" \
                   || bad "the supervisor ignored SIGTERM — a service that cannot be stopped is not supervised"
kill -9 "$LOOP_PID" 2>/dev/null; wait "$LOOP_PID" 2>/dev/null
# ⛔ AND THE LOCK IS RELEASED BY THE HOLDER: a guard that outlives its holder is an inert supervisor.
sleep 0.3
[ -d "$ST/worker-supply.lock" ] && bad "the lock survived its holder — the supervisor would be inert" \
                               || ok "the lock is released when its holder exits"

# a stale lock (holder gone) is TAKEN OVER rather than wedging the supervisor for ever
mkdir -p "$ST/worker-supply.lock"; echo 999999 > "$ST/worker-supply.lock/pid"
# ⛔ THE ASSERTION MUST BE ABOUT WHAT *THIS* PASS DID. The loop's own first pass already refilled
# prd-12, so an absolute `spawn_count = 1` is satisfied by work another pass did: it cannot fail,
# and it labelled itself "it refilled the order the wedged pass had left dead" while the takeover
# pass spawned nothing at all (reproduced: its record reads `live=1/7 dead=0 refilled=0`). Capture
# the count BEFORE the takeover and assert it is unchanged, plus the absence of a re-offer line.
n_stale="$(spawn_count)"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/stale.out" 2>&1; rc3=$?
[ "$rc3" = "0" ] && ok "a stale lock (dead holder pid) is taken over, the pass runs (rc=0)" \
                 || bad "a stale lock wedged the supervisor (rc=$rc3)"
[ "$(spawn_count)" = "$n_stale" ] && ok "…and that pass spawned NOTHING it did not need to ($n_stale before, $(spawn_count) after — the one order it inherited is already running)" \
                                  || bad "the takeover pass spawned $(spawn_count - n_stale) worker(s) of its own ($n_stale -> $(spawn_count))"
! grep -q 'RE-OFFERED' "$TMP/stale.out" 2>/dev/null && ok "…and it printed no RE-OFFERED line (a running order is not re-offered)" \
                                             || bad "the takeover pass re-offered a running order: $(grep 'RE-OFFERED' "$TMP/stale.out" | head -1)"

# ── (c) the capacity budget is respected ──────────────────────────────────────────────────────
echo "-- (c) capacity budget (never more than fix+review)"
reset
i=1
while [ "$i" -le 4 ]; do
  mkwt "$TMP/wt/prd-3$i" "fix/3$i"
mkbrief "$TMP/briefs/prd-3$i.txt"
  mkorder "prd-3$i" "$TMP/wt/prd-3$i" "fix/3$i" "$TMP/briefs/prd-3$i.txt"
  i=$(( i + 1 ))
done
O="$O" SPAWNS="$SPAWNS" MAX_FIX=1 MAX_REVIEW=1 sup refill >"$TMP/cap.out" 2>&1; rcc=$?
[ "$rcc" = "6" ] && ok "rc=6 DEFERRED — the pass did not claim a clean pass over the two it could not refill" \
                 || bad "rc=$rcc, expected 6 (deferred)"
[ "$(spawn_count)" = "2" ] && ok "exactly fix+review (1+1=2) workers spawned for 4 dead orders" \
                           || bad "spawned $(spawn_count) for a capacity of 2"
[ "$(record_field live)" = "2" ] && ok "the record reads live=2/2" || bad "record live='$(record_field live)'"
grep -q 'budget full' "$ST/worker-supply.state" 2>/dev/null && ok "the record NAMES the bound it hit (budget full)" \
                                                           || bad "the record does not name the budget"

# ── (d) a worker that dies mid-order is replaced exactly once ─────────────────────────────────
echo "-- (d) mid-order death: replaced, re-offered EXACTLY once"
reset
mkwt "$TMP/wt/prd-21" fix/21
mkbrief "$TMP/briefs/prd-21.txt"
mkorder prd-21 "$TMP/wt/prd-21" fix/21 "$TMP/briefs/prd-21.txt" 2400 "2026-10-27 01:00:00"
live_worker prd-21                                   # the order's ORIGINAL worker, alive
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawn_count)" = "0" ] && ok "a LIVE worker is never re-offered (one worker per PR)" \
                           || bad "a live worker was re-offered ($(spawn_count) spawns)"
# …killed mid-order: the pid file stays, the process is gone — the real shape
kill "$(cat "$BG/prd-21.pid" 2>/dev/null)" 2>/dev/null
sleep 0.2
[ "$(py_live_for 21)" = "absent" ] && ok "after the kill the order has no worker (doctor's reader: absent)" \
                                   || bad "doctor's reader did not see the death"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-21)" = "1" ] && ok "the dead order was re-offered ONCE" \
                                 || bad "re-offers after the death: $(spawns_for prd-21), expected 1"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-21)" = "1" ] && ok "a further pass does NOT re-offer it again (no duplicate execution)" \
                                 || bad "duplicate execution: $(spawns_for prd-21) re-offers"
[ "$(awk -F'\t' '$2=="prd-21"' "$ST/worker-supply-offers.tsv" 2>/dev/null | wc -l | tr -d ' ')" = "1" ] \
  && ok "the ledger holds exactly one offer row for that spawn instance" \
  || bad "ledger rows for prd-21: $(cat "$ST/worker-supply-offers.tsv" 2>/dev/null | tr '\n' ' ')"
# a SECOND death is a new spawn instance, so it may be re-offered again — up to the refill cap
sleep 1.1                                            # the stamp's resolution is one second
kill "$(cat "$BG/prd-21.pid" 2>/dev/null)" 2>/dev/null
sleep 0.2
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-21)" = "2" ] && ok "a SECOND death is re-offered too (new spawn instance, new ledger row)" \
                                 || bad "second death re-offers: $(spawns_for prd-21), expected 2"
sleep 1.1
kill "$(cat "$BG/prd-21.pid" 2>/dev/null)" 2>/dev/null
sleep 0.2
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-21)" = "2" ] && ok "at MAX_REFILLS=2 a third death STOPS the refills (a dying worker is a diagnosis, not supply)" \
                                 || bad "refill cap breached: $(spawns_for prd-21) re-offers at MAX_REFILLS=2"
grep -q 'spent its 2 refill' "$ST/worker-supply.log" 2>/dev/null && ok "…and the log names the exhausted order" \
                                                                 || bad "the exhausted order was not named"

# ── (d4) THE BOUND MUST NOT GO INERT FROM A TYPO ────────────────────────────────────
# ⛔ FOUND BY REVIEW (#2896 round 2, P2), and it failed OPEN: `[ "$(refills_of …)" -ge "$MAX_REFILLS" ]`
# with a non-numeric MAX_REFILLS does not fail the pass — it fails to PARSE, the `if` reads FALSE, and
# the order is re-offered for ever with nothing in the record saying the bound was never applied.
# `WORKER_SUPPLY_INTERVAL_S=abc` is the same class one knob over: `sleep` returns at once, so `--loop`
# re-passes with no cadence. Pinned BEHAVIOURALLY, not by grepping for the guard: `status` reports the
# knob it actually resolved, and the cap still HOLDS at the fallback.
reset
mkdir -p "$BG" 2>/dev/null
mkwt "$TMP/wt/prd-31" fix/31
mkbrief "$TMP/briefs/prd-31.txt"
mkorder prd-31 "$TMP/wt/prd-31" fix/31 "$TMP/briefs/prd-31.txt" 2400 "2026-10-27 01:00:00"
knob_line="$(O="$O" WORKER_SUPPLY_MAX_REFILLS=two WORKER_SUPPLY_INTERVAL_S=abc WORKER_SUPPLY_PREFIX='prd -' \
             bash "$SUPPLY" status 2>/dev/null | grep -o 'interval_s=[0-9]* max_refills=[0-9]* prefix=[^ ]*' | head -1)"
[ "$knob_line" = "interval_s=60 max_refills=2 prefix=prd-" ] \
  && ok "an UNREADABLE override falls back to the shipped default and SAYS so ($knob_line)" \
  || bad "the invalid overrides were not normalised: '$knob_line' (expected interval_s=60 max_refills=2 prefix=prd-)"
O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_MAX_REFILLS=two MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-31)" = "1" ] && ok "…and a pass still re-offers the dead order (the typo does not disable supply)" \
                                 || bad "the invalid override stopped the refill: $(spawns_for prd-31) spawns"
sleep 1.1
kill "$(cat "$BG/prd-31.pid" 2>/dev/null)" 2>/dev/null
sleep 0.2
O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_MAX_REFILLS=two MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-31)" = "2" ] && ok "…a second death is re-offered (2 of the fallback's 2)" \
                                 || bad "second death re-offers: $(spawns_for prd-31), expected 2"
sleep 1.1
kill "$(cat "$BG/prd-31.pid" 2>/dev/null)" 2>/dev/null
sleep 0.2
O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_MAX_REFILLS=two MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-31)" = "2" ] && ok "…and the cap HOLDS at the fallback: a third death stops the refills (the typo cannot make the bound inert)" \
                                 || bad "the crash-loop bound was INERT under a non-numeric override: $(spawns_for prd-31) re-offers"

# ── (d2) ONE WORKTREE, TWO NAMES — the guard that stops a second worker into a live tree ────────
# ⛔ FOUND BY REVIEW (#2896 round 1, P1), and it is the documented #2280 defect one layer down.
# `pr-doctor.worker_name()` is MODE-QUALIFIED (`prd-<tag>-42` in a multi-repo pass) while the
# WORKTREE is `prd-42` in BOTH modes, so two orders can name one directory. `worker_live_for`
# (pr-doctor.py:3526) probes BOTH names for exactly this reason; `nonblocking-dispatch.sh` performs
# NO liveness check itself, so a supervisor that asks only the order's own name re-offers into a
# tree whose other-named worker is RUNNING — a second agent on one git index, one branch, and the
# live worker's log/.rc/.pid destroyed. Each assertion below fails if the guard is removed.
echo "-- (d2) one worktree, two names: no second worker into a live tree"
# (i) the ALIAS arm: `prd-42` runs, and the DEAD order is the mode-qualified name for the SAME tree.
reset
mkwt "$TMP/wt/prd-42" fix/42
mkbrief "$TMP/briefs/prd-42.txt"
live_worker prd-42                                     # the single-repo pass's worker: LIVE, no order file
mkorder prd-daniel-ospina-tortoise-42 "$TMP/wt/prd-42" fix/42 "$TMP/briefs/prd-42.txt"
[ "$(py_live_for 42)" = "live" ] && ok "the doctor's own reader says PR 42 is LIVE ($(cat "$BG/prd-42.pid"))" \
                                || bad "fixture is wrong: the doctor's reader does not see a live worker"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/d2a.out" 2>&1; d2arc=$?
[ "$(spawns_for prd-daniel-ospina-tortoise-42)" = "0" ] \
  && ok "…so the DEAD order naming the same worktree is NOT re-offered under its other name (0 spawns)" \
  || bad "the alias guard is missing: $(spawns_for prd-daniel-ospina-tortoise-42) worker(s) spawned into a live tree"
grep -q 'another order holds its worktree' "$TMP/d2a.out" 2>/dev/null \
  && ok "…and it SAYS why (the holder is named, not silently skipped)" \
  || bad "the refusal did not name the worktree holder: $(head -3 "$TMP/d2a.out")"
[ "$(record_field live)" = "1" ] && ok "the pool census moves with it: the order reads live=1 (a held slot), not dead" \
                                 || bad "record live='$(record_field live)', expected 1 — a live holder is a held slot"
# (ii) the POPULATION arm: BOTH names have an order file, the second one DEAD, the first LIVE.
reset
mkwt "$TMP/wt/prd-43" fix/43
mkbrief "$TMP/briefs/prd-43.txt"
mkorder prd-43 "$TMP/wt/prd-43" fix/43 "$TMP/briefs/prd-43.txt"
live_worker prd-43
mkorder prd-daniel-ospina-tortoise-43 "$TMP/wt/prd-43" fix/43 "$TMP/briefs/prd-43.txt"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/d2b.out" 2>&1
[ "$(spawns_for prd-daniel-ospina-tortoise-43)" = "0" ] \
  && ok "two order FILES on one worktree: the dead one is not re-offered while the other runs (0 spawns)" \
  || bad "the population arm of the guard is missing: $(spawns_for prd-daniel-ospina-tortoise-43) spawn(s)"
# (iii) UNANSWERABLE wins over a negative: the holder's `running` is past its own cap+slack, so the
# harness cannot be trusted — the safe direction is still not to spawn.
reset
mkwt "$TMP/wt/prd-44" fix/44
mkbrief "$TMP/briefs/prd-44.txt"
mkorder prd-44 "$TMP/wt/prd-44" fix/44 "$TMP/briefs/prd-44.txt" 60 "2026-10-27 01:00:00"   # ancient stamp
# ⛔ THE STALE-CLAIM IS COMPUTED FROM THE RECORD'S MTIME, NOT ITS `started=` FIELD (`mtime_of "$stamp"`
# in ask_status), so the FILE must be aged: a fresh file holding an old stamp is NOT stale.
touch -d '3 hours ago' "$BG/prd-44.started" 2>/dev/null || touch -t 202601010101 "$BG/prd-44.started"
live_worker prd-44
mkorder prd-daniel-ospina-tortoise-44 "$TMP/wt/prd-44" fix/44 "$TMP/briefs/prd-44.txt"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/d2c.out" 2>&1
[ "$(spawns_for prd-daniel-ospina-tortoise-44)" = "0" ] \
  && ok "an UNANSWERABLE holder (stale claim) spawns NOTHING — the safe direction is not to spawn blind" \
  || bad "an unreadable holder was treated as freedom to spawn ($(spawns_for prd-daniel-ospina-tortoise-44) spawn(s))"
[ "$(record_field unknown)" -ge 1 ] 2>/dev/null \
  && ok "…and the census records it as unknown (not as dead, and not as a held slot)" \
  || bad "record unknown='$(record_field unknown)', expected >=1"
# (iv) the guard must NOT block a worktree nobody else holds — the same fixture, one name, refills.
reset
mkwt "$TMP/wt/prd-45" fix/45
mkbrief "$TMP/briefs/prd-45.txt"
mkorder prd-45 "$TMP/wt/prd-45" fix/45 "$TMP/briefs/prd-45.txt"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-45)" = "1" ] && ok "a worktree nobody holds is still refilled (the guard is not a blanket refusal)" \
                                 || bad "the guard blocked an unheld worktree ($(spawns_for prd-45) spawns)"

# ── (d5) A POOL THE PASS COULD NOT READ IS NOT A CLEAN PASS ───────────────────────────────────━
# ⛔ FOUND BY REVIEW (#2896 round 3, P2). Every UNKNOWN path fell through to the verdict's `clean`
# arm, so a pass whose only order was a stale claim printed `pass: clean — live=0/7 unknown=1` and
# exited 0: the doctor's `capacity … inflight=0` health theatre reproduced one layer down, and a direct
# contradiction of exit code 2 ("a read a pass needs could not be taken"). It also LOST the dead order
# from the census when a worktree holder was unreadable, which is why the assertion below is on the
# census too and not only on rc.
reset
mkwt "$TMP/wt/prd-46" fix/46
mkbrief "$TMP/briefs/prd-46.txt"
mkorder prd-46 "$TMP/wt/prd-46" fix/46 "$TMP/briefs/prd-46.txt" 60 "2026-10-27 01:00:00"
touch -d '3 hours ago' "$BG/prd-46.started" 2>/dev/null || touch -t 202601010101 "$BG/prd-46.started"
live_worker prd-46                                    # answers `running`, past its own cap+slack
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/d5.out" 2>&1; rc5=$?
[ "$rc5" = "2" ] && ok "a pass that supplied nothing because it could NOT READ the pool exits 2 (REFUSING), not 0" \
                 || bad "an unreadable pool reported rc=$rc5, expected 2 (a clean pass over a pool nobody could read)"
[ "$(record_field decision)" = "unreadable" ] && ok "…and the record says so (decision=unreadable), instead of `clean`" \
                                             || bad "record decision='$(record_field decision)', expected unreadable"
[ "$(record_field unknown)" -ge 1 ] 2>/dev/null && ok "…with the unreadable order counted (unknown=$(record_field unknown))" \
                                               || bad "the census lost the unknown: '$(record_field unknown)'"
[ "$(spawn_count)" = "0" ] && ok "…and nothing was spawned (an unreadable order is never read as free)" \
                          || bad "an unreadable order was spawned into ($(spawn_count) spawns)"

# ── (d6) A TYPO IN THE LOCK BOUND MUST NOT TURN A YOUNG LOCK INTO A STALE ONE ─────────────────━
# ⛔ FOUND BY REVIEW (#2896 round 3, P2) — the worst of the knob class, because its fail-open is the
# DOUBLE SUPERVISOR: `[ $((now - age)) -lt "$LOCK_MAX_S" ]` with a non-numeric bound does not parse,
# the `if` reads false, and a pid-less lock is TAKEN OVER while its holder is alive and between `mkdir`
# and its pid write. Round 2 guarded the render-time knobs only; the lock bound is the same rule.
reset
mkdir -p "$ST/worker-supply.lock" 2>/dev/null   # held, no pid yet, freshly created => YOUNG
O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_LOCK_MAX_S=abc MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/lockknob.out" 2>&1; rcl=$?
[ "$rcl" = "4" ] && ok "a non-numeric LOCK_MAX_S still refuses as ALREADY-RUNNING (rc=4) — the lock is not taken over" \
                 || bad "rc=$rcl with LOCK_MAX_S=abc: a young lock with no pid was taken over (fail-open, two supervisors)"
[ -d "$ST/worker-supply.lock" ] && ok "…and the lock directory is untouched (no takeover happened)" \
                                 || bad "the young lock was removed by an unreadable bound"
grep -q 'ALREADY-RUNNING' "$TMP/lockknob.out" 2>/dev/null && ok "…and it SAYS the lock is held (ALREADY-RUNNING), rather than classifying it stale" \
                                                           || bad "the refusal did not name the lock: $(head -2 "$TMP/lockknob.out")"

# ── (j) A BRIEF THE GATE REFUSES IS NEVER RE-OFFERED UNCHANGED (agent-infra#3958) ────────────────━
# ⛔ THE MEASURED DEFECT. A re-offer replays the argv `nonblocking-dispatch.sh` recorded at ACCEPT time,
# and one of those arguments is the brief PATH — so a brief written once during a bad window was handed
# to the gate on EVERY pass and refused `rc=80` for ever: `orders=100 live=0/18 dead=83 … 72
# re-offer(s) refused`, pass after pass, while the composer (`pr-doctor.py`) rewrites briefs correctly
# and its own passes were logging `research contract rendered … admitted by 1 validator(s)`.
# THE INVARIANT: a brief the gate refuses never reaches the dispatcher again, the skip is reported as a
# REGENERATION NEED (naming the composer) rather than as a dispatch attempt, and it spends none of the
# order's refills — so the order recovers the moment the composer rewrites the brief.
echo "-- (j) a refused (stale) brief is never re-offered: REGENERATION REQUIRED, no refill spent"
reset
mkwt "$TMP/wt/prd-71" fix/71
printf '## ORDER — re-run the checks on this head\n\n(the 18-day-old shape: no research contract)\n' > "$TMP/briefs/prd-71.txt"
cp "$TMP/briefs/prd-71.txt" "$TMP/briefs/prd-71.fossil"      # the bytes must survive the pass
mkorder prd-71 "$TMP/wt/prd-71" fix/71 "$TMP/briefs/prd-71.txt" 2400 "2026-10-24 23:03:00"
bash "$HERE/brief-gate.sh" --check "$TMP/briefs/prd-71.txt" worker >/dev/null 2>&1
[ "$?" = "80" ] && ok "fixture: the shipped gate REFUSES this brief (rc=80) — the fossil shape measured on the box" \
                || bad "fixture: the shipped gate did not refuse the stale brief, so case (j) would grade nothing"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/j.out" 2>&1; jrc=$?
[ "$(spawns_for prd-71)" = "0" ] && ok "the refused brief was NEVER handed to the dispatcher (0 spawns) — the fossil is not replayed" \
                                 || bad "the refused brief WAS re-offered $(spawns_for prd-71)x — the invariant is missing"
grep -q 'REFUSED by the brief gate (rc=80)' "$TMP/j.out" 2>/dev/null && grep -q 'REGENERATION REQUIRED' "$TMP/j.out" 2>/dev/null \
  && ok "…and the skip is REPORTED as a regeneration need, quoting the gate's own rc (REGENERATION REQUIRED)" \
  || bad "the skip was not logged as a regeneration need: $(head -3 "$TMP/j.out")"
grep -q 'pr-doctor' "$TMP/j.out" 2>/dev/null && ok "…and it names the one COMPOSER (pr-doctor.py) — this supervisor does not invent an order" \
                                            || bad "the regeneration line does not name the composer"
cmp -s "$TMP/briefs/prd-71.txt" "$TMP/briefs/prd-71.fossil" \
  && ok "…and the brief file is BYTE-IDENTICAL: the supervisor neither edits nor deletes a fossil" \
  || bad "the supervisor MODIFIED the cached brief — editing the symptom teaches the loop nothing"
[ -f "$ST/worker-supply-offers.tsv" ] && bad "a skip wrote a LEDGER row — it would spend one of the order's MAX_REFILLS" \
                                     || ok "…and no ledger row was written (a regeneration is not a failed worker, so no refill is spent)"
[ "$jrc" = "6" ] && ok "the pass is DEFERRED (rc=6) — it supplied nothing and did not call itself clean" \
                || bad "pass rc=$jrc, expected 6 (a pass that skipped its only dead order is not a clean pass)"
[ "$(record_field stale_briefs)" = "1" ] && ok "…and the RECORD names the bound (stale_briefs=1), so \`status\` reports it without the log" \
                                        || bad "record stale_briefs='$(record_field stale_briefs)', expected 1"
grep -q 'REGENERATION REQUIRED' "$ST/worker-supply.state" 2>/dev/null && ok "…and the record's reason says what has to happen (not a silent skip)" \
                                                                    || bad "the record does not name the regeneration"
# ⛔ AND THE SKIP IS NOT A PERMANENT WEDGE. `pr-doctor.py:4338-4340` rewrites the brief
# UNCONDITIONALLY on its next spawn for the PR, so the same PATH starts holding admitted bytes and the
# very next pass re-offers the order. Pinned here because a fix that skipped forever would turn a
# replay bug into a stranded order.
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
[ "$(spawns_for prd-71)" = "0" ] && ok "a second pass still offers nothing (the recorded brief is still the fossil)" \
                                 || bad "a second pass re-offered the refused brief ($(spawns_for prd-71) spawns)"
mkbrief "$TMP/briefs/prd-71.txt"            # the composer regenerates it — same PATH, admitted bytes
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/j2.out" 2>&1; j2rc=$?
[ "$(spawns_for prd-71)" = "1" ] && ok "…and once the brief is REGENERATED the order IS re-offered (no refill was spent on the skips)" \
                                 || bad "a regenerated brief was NOT re-offered ($(spawns_for prd-71) spawns) — the fix would strand the order"
[ "$j2rc" = "0" ] && ok "…and that pass is clean (rc=0): supply recovered the order the moment its brief became admissible" \
                  || bad "the recovering pass exited $j2rc, expected 0"

# ── (l) A GATE THAT CANNOT ANSWER IS NOT "STALE" ────────────────────────────────━─────━──━──━──━──━
# ⛔ THE POLARITY THAT MUST NOT FLIP. `brief-gate.sh` exits 78 when the VALIDATOR is missing and 142
# when the bound fires; neither says anything about the brief. Converting those into "this order needs a
# new brief" would report an INSTALL fault as a content fault — the `$O`-skew lesson (#2708). The offer
# must still reach the DISPATCHER, which owns that refusal and reports it loudly (rc=78).
echo "-- (l) a gate that cannot answer falls through to the dispatcher, not to a false 'stale' verdict"
reset
mkdir -p "$TMP/bin"
printf '#!/usr/bin/env bash\nexit 78\n' > "$TMP/bin/brief-gate-78.sh"; chmod +x "$TMP/bin/brief-gate-78.sh"
mkwt "$TMP/wt/prd-81" fix/81
printf '## ORDER — no contract here either\n' > "$TMP/briefs/prd-81.txt"
mkorder prd-81 "$TMP/wt/prd-81" fix/81 "$TMP/briefs/prd-81.txt" 2400 "2026-10-27 01:00:00"
WORKER_SUPPLY_BRIEF_GATE="$TMP/bin/brief-gate-78.sh" O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 \
  sup refill >"$TMP/l.out" 2>&1; lrc=$?
[ "$(spawns_for prd-81)" = "1" ] && ok "a gate that returns NO VERDICT (rc=78) does not suppress the offer — the dispatcher still receives it" \
                                 || bad "an unanswerable gate was read as 'stale brief' and swallowed the offer ($(spawns_for prd-81) spawns)"
grep -q 'could not be revalidated' "$TMP/l.out" 2>/dev/null && ok "…and the pass SAYS the revalidation could not be taken (rc named), instead of staying silent" \
                                                        || bad "the unanswerable gate was not reported: $(head -3 "$TMP/l.out")"
! grep -q 'REGENERATION REQUIRED' "$TMP/l.out" 2>/dev/null && ok "…and it does NOT claim the brief needs regenerating (the wrong fault, and the wrong remedy)" \
                                                   || bad "an install fault was reported as a stale brief"

# ── (d3) an accepted re-offer that ENDS AT ONCE holds no slot ───────────────────────────────━━
# ⛔ FOUND BY REVIEW (#2896 round 1, P2): the confirmation step treated "the worker already left a
# .rc" as ACCEPTANCE *and* as a LIVE slot, so a fast-failing worker (bad credentials, missing
# interpreter) consumed a budget slot that nobody occupies — the "bookkeeping is not the worker"
# class pr-doctor fixed on #2700 C5. With MAX_FIX=1 and two dead orders, the second was deferred
# while zero workers were alive.
echo "-- (d3) a re-offer that ends at once holds no slot"
reset
mkwt "$TMP/wt/prd-61" fix/61
mkwt "$TMP/wt/prd-62" fix/62
mkbrief "$TMP/briefs/prd-61.txt"
mkbrief "$TMP/briefs/prd-62.txt"
mkorder prd-61 "$TMP/wt/prd-61" fix/61 "$TMP/briefs/prd-61.txt" 60 "2026-10-27 01:00:00"
mkorder prd-62 "$TMP/wt/prd-62" fix/62 "$TMP/briefs/prd-62.txt" 60 "2026-10-27 01:00:00"
# a dispatcher whose worker dies instantly: it writes the spawn and a non-zero .rc at once.
# ⛔ IT MUST LIVE INSIDE `$O`: the stub derives its own state directory from `dirname "$0"`, so a copy
# in `$TMP` would write its `.started`/`.pid` into `$TMP/bg` while `--status` answers from `$TMP/bg`
# too — the supervisor's `$O/bg` would then see an order whose `--status` is `lost` and the fixture
# would test nothing (measured: that is exactly how the first version of this case passed vacuously).
DEAD_DISPATCH="$O/nonblocking-dispatch-dies.sh"
sed 's|^echo "\$!" > "\$D/\$NAME.pid"$|echo "$!" > "$D/$NAME.pid"; echo 1 > "$D/$NAME.rc"   # the worker dies at once|' \
  "$O/nonblocking-dispatch.sh" > "$DEAD_DISPATCH"
chmod +x "$DEAD_DISPATCH"
cmp -s "$O/nonblocking-dispatch.sh" "$DEAD_DISPATCH" \
  && bad "the dies-at-once dispatcher fixture did not apply — the case would test nothing" \
  || ok "the dies-at-once dispatcher fixture applied (it writes a non-zero .rc with the pid)"
WORKER_SUPPLY_DISPATCH="$DEAD_DISPATCH" O="$O" SPAWNS="$SPAWNS" MAX_FIX=1 MAX_REVIEW=0 \
  sup refill >"$TMP/d3.out" 2>&1; d3rc=$?
[ "$(spawn_count)" = "2" ] && ok "both dead orders were offered exactly once each pass (no phantom slot held the budget)" \
                            || bad "spawns=$(spawn_count) for two dead orders at fix=1 — a finished re-offer was counted as live"
grep -q 'ENDED at once' "$TMP/d3.out" 2>/dev/null && ok "…and the log says the re-offer ENDED at once instead of claiming a replacement" \
                                                 || bad "the log claimed a replacement for a worker that died at once: $(head -3 "$TMP/d3.out")"
[ "$(record_field live)" = "0" ] && ok "the record reads live=0 (no slot is held by a worker that has already exited)" \
                                 || bad "record live='$(record_field live)', expected 0"
[ "$d3rc" = "6" ] && ok "…and the pass is DEFERRED (rc=6), not clean: the orders are still dead" \
                  || bad "rc=$d3rc, expected 6 — a pass over workers that all died is not a clean pass"


# ── (e2) an order that COMPLETED is not re-offered, and a FAILED one is ──────────────────────────
# ⛔ FOUND BY REVIEW (P1), and it is the duplicate-execution direction the brief calls out one case
# over: the first version folded `--status`'s `done` into DEAD, so a worker that RAN ITS BRIEF TO
# COMPLETION was re-offered — re-executing finished work on the same worktree and bypassing the
# doctor's own re-grade (its next pass classifies the PR against its new head, checks and cooldown).
# Supply replaces workers that DIED; it never replays ones that finished.
echo "-- (e2) completed is not dead: no replay of a finished order"
reset
mkwt "$TMP/wt/prd-41" fix/41
mkwt "$TMP/wt/prd-42" fix/42
mkbrief "$TMP/briefs/prd-41.txt"
mkbrief "$TMP/briefs/prd-42.txt"
mkorder prd-41 "$TMP/wt/prd-41" fix/41 "$TMP/briefs/prd-41.txt"
mkorder prd-42 "$TMP/wt/prd-42" fix/42 "$TMP/briefs/prd-42.txt"
echo 0 > "$BG/prd-41.rc"          # the order RAN TO COMPLETION (the harness's own verdict)
echo 1 > "$BG/prd-42.rc"          # the order FAILED (a crashed worker: that IS supply's business)
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/e2.out" 2>&1
e2rc=$?
[ "$(spawns_for prd-41)" = "0" ] && ok "a COMPLETED order (done rc=0) is NOT re-offered — finished work is never replayed" \
                                  || bad "a completed order was re-offered $(spawns_for prd-41)x — duplicate execution of finished work"
[ "$(spawns_for prd-42)" = "1" ] && ok "…and a FAILED order (rc=1) IS re-offered once (that is what supply is for)" \
                                  || bad "a failed order was NOT re-offered ($(spawns_for prd-42)) — the pool would never recover"
[ "$e2rc" = "0" ] && ok "the pass is CLEAN (rc=0): a completed order is not work still waiting" \
                  || bad "pass rc=$e2rc — a completed order was reported as a deferred/dead one"
[ "$(record_field complete)" = "1" ] && ok "the record counts it as complete=1 (a state of its own, not a dead one)" \
                                      || bad "record complete='$(record_field complete)', expected 1"

# ── (e3) a DRY RUN writes NOTHING — the record is the last REAL pass's evidence ────────────────
echo "-- (e3) --dry-run is a rehearsal: no record, no ledger row, no spawn"
reset
mkwt "$TMP/wt/prd-51" fix/51
mkbrief "$TMP/briefs/prd-51.txt"
mkorder prd-51 "$TMP/wt/prd-51" fix/51 "$TMP/briefs/prd-51.txt"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup --dry-run >"$TMP/dry.out" 2>&1; dryrc=$?
[ "$dryrc" = "0" ] && ok "the dry run exits 0 (a rehearsal is not a pass verdict)" || bad "dry run rc=$dryrc"
[ "$(spawn_count)" = "0" ] && ok "the dry run spawned NOTHING" || bad "the dry run spawned $(spawn_count)"
[ -f "$ST/worker-supply.state" ] && bad "the dry run WROTE a pass record — it would overwrite the last real pass's evidence" \
                                || ok "the dry run wrote NO pass record (the last real pass stays readable)"
[ -f "$ST/worker-supply-offers.tsv" ] && bad "the dry run wrote a ledger row" \
                                      || ok "…and no offer ledger row"
grep -q 'DRY-RUN pass:' "$TMP/dry.out" 2>/dev/null && ok "…and it says what it WOULD have done (DRY-RUN pass: … would-refill=1)" \
                                                  || bad "the dry run printed no DRY-RUN verdict line"

# ── (f) safety and single-source guards ──────────────────────────────────────────────────────
echo "-- (f) guards: not a merge authority, capacity from ONE home, no second spawn path"
# ⛔ GRADE THE CODE, NOT THE PROSE. This file's own header PROMISES it never calls `admin-merge.sh` or
# `record-review.sh`, so a whole-file grep reddens on the promise that makes it auditable. A call can
# only live on a non-comment line, so comment lines are stripped first and the guard reads what is left.
CODE="$TMP/supply.code"
grep -v '^[[:space:]]*#' "$SUPPLY" > "$CODE" 2>/dev/null || : > "$CODE"
if grep -Eq 'admin-merge|record-review|gh pr merge|gh api|"gh"|(^|[^a-z])gh ' "$CODE" 2>/dev/null; then
  bad "worker-supply.sh contains a gh/merge/attestation call — a supervisor that can land a PR is a second merge path"
else
  ok "worker-supply.sh never calls gh, admin-merge.sh or record-review.sh (it supplies, it does not land)"
fi
grep -q 'bash "\$DISPATCH"' "$CODE" && ok "…and it INVOKES the ONE dispatcher (\`bash \"\$DISPATCH\" …\`), never 'pi' directly" \
                                       || bad "the one dispatcher is not the invocation path in worker-supply.sh"
grep -Eq '(^|[^_a-z])pi \$\{|exec pi|"\$PI"' "$SUPPLY" 2>/dev/null && bad "the supervisor invokes pi itself (a second spawn path)" \
                                                                 || ok "…no direct 'pi' invocation anywhere"

# capacity pinned to pr-doctor's OWN reader: three shapes where a hand-rolled second copy would drift
pl="$TMP/plist.plist"
MAX_FIX=9 MAX_REVIEW=7 python3 - "$pl" <<'PY' 2>/dev/null
import plistlib, sys
plistlib.dump({"EnvironmentVariables": {"MAX_FIX": "9", "MAX_REVIEW": "7"}}, open(sys.argv[1], "wb"))
PY
if [ -f "$pl" ]; then
  # the READER is graded through `status`, which prints exactly what it read
  stat_line="$(O="$O" WORKER_SUPPLY_ORCH_PLIST="$pl" env -u MAX_FIX -u MAX_REVIEW bash "$SUPPLY" status 2>/dev/null | grep -o 'fix=[0-9]* review=[0-9]*' | head -1)"
  [ "$stat_line" = "fix=9 review=7" ] && ok "capacity read from the orchestrator plist when the env is unset ($stat_line)" \
                                     || bad "plist capacity read '$stat_line', expected fix=9 review=7"
  want="$(py_capacity 9 7)"; [ "$stat_line" = "fix=${want%% *} review=${want##* }" ] \
    && ok "…and it equals pr-doctor.capacity() for the same source (ONE home for the budget)" \
    || bad "capacity diverged from pr-doctor's own reader ($stat_line vs '$want')"
  stat_line="$(O="$O" WORKER_SUPPLY_ORCH_PLIST="$pl" MAX_FIX=010 MAX_REVIEW= MAX_REVIEW= bash "$SUPPLY" status 2>/dev/null | grep -o 'fix=[0-9]* review=[0-9]*' | head -1)"
  want="$(py_capacity 010 "")"
  [ "$stat_line" = "fix=${want%% *} review=${want##* }" ] \
    && ok "an INVALID override ($stat_line) coerces exactly as pr-doctor does — no fail-open budget" \
    || bad "invalid-override divergence: '$stat_line' vs pr-doctor '$want'"
  stat_line="$(O="$O" WORKER_SUPPLY_ORCH_PLIST="$pl" MAX_FIX=2 MAX_REVIEW=5 bash "$SUPPLY" status 2>/dev/null | grep -o 'fix=[0-9]* review=[0-9]*' | head -1)"
  [ "$stat_line" = "fix=2 review=5" ] && ok "the environment WINS over the plist ($stat_line)" \
                                     || bad "env did not win: '$stat_line'"
else
  bad "could not write the fixture plist"
fi

# ── (g) the shipped supervision artifacts ───────────────────────────────────────────────────
echo "-- (g) the unit/plist that make the supervisor SUPERVISED"
[ -f "$UNIT_TPL" ] || bad "missing $UNIT_TPL"
if [ -f "$UNIT_TPL" ]; then
  grep -q '^ExecStart=/bin/bash {{SCRIPT}} --loop' "$UNIT_TPL" && ok "the systemd unit runs the supervisor's --loop" \
                                                              || bad "the unit's ExecStart does not name --loop"
  # ⛔ THE #2716 PROPERTY: a re-offer backgrounds a worker, so a cgroup teardown at the end of a pass
  # would SIGTERM the worker it just started. Asserted for the shipped unit rather than remembered.
  grep -q '^KillMode=process' "$UNIT_TPL" && ok "the unit carries KillMode=process (a worker outlives the pass)" \
                                          || bad "the unit lacks KillMode=process — it would kill the workers it spawns"
  grep -q '^Restart=always' "$UNIT_TPL" && ok "the unit carries Restart=always (an orderly exit must come back)" \
                                        || bad "the unit does not carry Restart=always"
  # ⛔ THE START LIMIT IS A [Unit] DIRECTIVE, AND ITS SECTION IS THE WHOLE POINT (#2896 review round
  # 1, P1). `StartLimitIntervalSec` in `[Service]` is IGNORED ("Unknown key name … ignoring.",
  # measured with `systemd-analyze verify`) while `StartLimitBurst` is not — so the pair looked
  # shipped, the window silently fell back to 10 s against RestartSec=15, and a configuration
  # failure restarted for ever with `is-active` reporting healthy. A whole-file grep passes that
  # broken unit, so this asserts the SECTION the directive lands in.
  section_of() { awk -v k="$1" '/^\[/{ s=$0 } index($0, k "=")==1 { print s; exit }' "$2"; }
  for _d in StartLimitIntervalSec StartLimitBurst; do
    _s="$(section_of "$_d" "$UNIT_TPL")"
    [ "$_s" = "[Unit]" ] && ok "the unit puts $_d in [Unit] (where systemd honours it), not in [Service]" \
                         || bad "$_d sits in '${_s:-<absent>}' — systemd ignores StartLimitIntervalSec outside [Unit], so the restart bound can never fire"
  done
  # ⛔ A SECOND COPY OF THE BUDGET WOULD BE A FAIL-OPEN BUDGET, so the guard grades the DIRECTIVES: the
  # unit's own comment names MAX_FIX/MAX_REVIEW to say it deliberately does not set them, and a
  # whole-file grep would redden on that explanation (the comment line is the OPPOSITE of the defect).
  unit_code="$(grep -v '^[[:space:]]*#' "$UNIT_TPL" 2>/dev/null || true)"
  case "$unit_code" in
    *MAX_FIX*|*MAX_REVIEW*) bad "the unit renders its own MAX_FIX/MAX_REVIEW — a second copy of the budget" ;;
    *) ok "the unit does NOT set MAX_FIX/MAX_REVIEW (one home for the budget: the orchestrator plist)" ;;
  esac
fi
[ -f "$PLIST_TPL" ] || bad "missing $PLIST_TPL"
if [ -f "$PLIST_TPL" ]; then
  grep -q 'worker-supply.sh' "$PLIST_TPL" && grep -q '<string>--loop</string>' "$PLIST_TPL" \
    && ok "the launchd job runs the same core (--loop)" || bad "the plist does not run the supervisor's --loop"
  awk '/<key>KeepAlive<\/key>/{ getline; print }' "$PLIST_TPL" | grep -q '<true/>' \
    && ok "the launchd job is KeepAlive (it comes back from a crash, a kill and an orderly exit)" \
    || bad "the plist is not KeepAlive"
fi

# the installer: one command, both platforms, fail-closed rendering
if [ -f "$INSTALLER" ]; then
  out="$(ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units" SYSTEMCTL=/bin/true WORKER_SUPPLY_SCRIPT="$SUPPLY" \
        bash "$INSTALLER" --dry-run 2>&1)"
  case "$out" in
    *'{{'*) bad "the installer's dry-run left a placeholder in the rendered unit" ;;
    *ExecStart*) ok "a Linux install renders the unit from one command (dry-run, no service manager touched)" ;;
    *) bad "the installer dry-run rendered no ExecStart: $(printf '%s' "$out" | head -3)" ;;
  esac
  case "$out" in
    *"$SUPPLY"*) ok "the rendered ExecStart names the resolved script ($SUPPLY)" ;;
    *) bad "the rendered unit does not name the resolved script" ;;
  esac
  ELDATO_PLATFORM=Darwin WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --dry-run >"$TMP/darwin.out" 2>&1
  rcd=$?
  [ "$rcd" != "0" ] && grep -q 'install-launchd.sh' "$TMP/darwin.out" \
    && ok "on macOS the Linux installer REFUSES and names the one launchd installer (no second launchd path)" \
    || bad "the installer did not refuse on Darwin with the launchd pointer (rc=$rcd)"
  # ⛔ THE BYTE-IDENTICAL NO-OP (found by review, P2). The installer's own comment promised "a no-op
  # must stay a no-op: restarting a healthy supervisor costs an interval of supply for nothing", and
  # the code restarted it anyway. Pinned here, against a stub manager that records every call.
  SC="$TMP/systemctl"; SC_CALLS="$TMP/sc.calls"; export SC_CALLS
  cat > "$SC" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SC_CALLS:?}"
case "$1" in is-active) exit 0 ;; *) exit 0 ;; esac
EOS
  chmod +x "$SC"
  : > "$SC_CALLS"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC" \
    WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --install >"$TMP/inst1.out" 2>&1
  first_restarts="$(grep -c '^restart' "$SC_CALLS" 2>/dev/null | tr -d ' ')"
  : > "$SC_CALLS"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC" \
    WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --install >"$TMP/inst2.out" 2>&1
  second_restarts="$(grep -c '^restart' "$SC_CALLS" 2>/dev/null | tr -d ' ')"
  [ -f "$TMP/units2/eldato-worker-supply.service" ] && ok "a first --install writes the unit" \
    || bad "a first --install wrote no unit: $(tail -2 "$TMP/inst1.out")"
  [ "${first_restarts:-0}" -ge 1 ] && ok "…and restarts it once ($first_restarts restart call(s))" \
    || bad "a first --install never restarted the unit (calls: $(tr '\n' ' ' < "$SC_CALLS"))"
  [ "${second_restarts:-1}" = "0" ] && ok "a re-install of the BYTE-IDENTICAL unit restarts NOTHING — a no-op stays a no-op" \
    || bad "an unchanged re-install restarted the supervisor ($second_restarts restart call(s)) — it costs an interval of supply for nothing"
  # ⛔ THE EXIT CODE MUST CARRY THE VERDICT (review #2896 round 3). `--status` printed `❌ enabled: no` /
  # `❌ active: no` and still exited 0 whenever the unit FILE existed, so any caller that reads the code
  # was told `healthy` about a unit that is not running — while this installer's own header promises
  # `0 installed/healthy`. Both directions are pinned, so the assertion cannot be satisfied by a
  # hard-coded 1.
  # ⛔ "HEALTHY" NOW INCLUDES A SUPERVISOR THAT IS ACTUALLY PASSING (agent-infra#4007). `ActiveState`
  # is true of a `--loop` that stopped passing — the measured supervisor was alive 16 days with a log
  # that had stopped 2 days earlier — so this verb folds in the supervisor's own heartbeat verdict.
  # Both directions are pinned here: a completed pass inside the bound is 0, and the SAME unit with a
  # record older than the bound is 1 with STALE named (a hard-coded verdict cannot satisfy both).
  reset
  O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
  SC_DEAD="$TMP/systemctl-dead"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$SC_DEAD"; chmod +x "$SC_DEAD"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC_DEAD" \
    WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --status >"$TMP/status-dead.out" 2>&1; rcs_dead=$?
  [ "$rcs_dead" = "1" ] && ok "--status exits 1 for a unit the manager reports enabled=no / active=no (the CODE carries the verdict, not the file's existence)" \
    || bad "--status exited $rcs_dead for a disabled, inactive unit — a false PASS from a status verb"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC" \
    WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --status >"$TMP/status-ok.out" 2>&1; rcs_ok=$?
  [ "$rcs_ok" = "0" ] && ok "…and 0 when it is installed, enabled, active AND its last pass is inside the bound (the assertion is not vacuous)" \
    || bad "--status exited $rcs_ok for a healthy unit: $(tail -2 "$TMP/status-ok.out")"
  # …and the measured failure: the unit is up, the record is old. `active: yes` must NOT outvote it.
  # …and ANY other non-zero supervisor verdict fails closed too (review P2 on #4017): a supervisor that
  # cannot run (126/127) or dies mid-`status` used to leave the verb at 0 — "healthy" over a supervisor
  # that answered nothing, the same false PASS the STALE arm removes, reached by a different code.
  printf '#!/usr/bin/env bash\nexit 7\n' > "$TMP/sup-broken.sh"; chmod +x "$TMP/sup-broken.sh"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC" \
    WORKER_SUPPLY_SCRIPT="$TMP/sup-broken.sh" bash "$INSTALLER" --status >"$TMP/status-broken.out" 2>&1; rcs_broken=$?
  [ "$rcs_broken" = "1" ] && ok "…and an UNREADABLE supervisor verdict (status exited 7) fails closed (rc=1), not healthy" \
    || bad "--status exited $rcs_broken for a supervisor whose own status could not be read (a false PASS): $(tail -2 "$TMP/status-broken.out")"
  # ⛔ TWO HOMES, ONE STATE DIR (review P1, round 2 on #4017). The installer resolves its OWN `O` from
  # `$CELL_HOME`, so if that is not EXPORTED the child it judges reads `$HOME/orchestrator` instead —
  # and on a cell `cmux vm exec` hands over a HOME the image does not create, so the child found no
  # record, said STALE, and the folded code turned a HEALTHY supervisor into `REFUSING`. This arm runs
  # the installer WITHOUT `O` in its environment, which is the shape that was broken.
  # ⛔ HOME AND CELL_HOME MUST DIFFER, or the arm proves nothing: with HOME == CELL_HOME both resolutions
  # land on the SAME path and the missing export is invisible (measured while building this case — the
  # first version passed on the buggy installer). A cell's `cmux vm exec` hands over HOME=/home/ubuntu,
  # which is the shape below.
  CELLD="$TMP/cellhome"; OTHER_HOME="$TMP/home-other"; mkdir -p "$CELLD" "$OTHER_HOME"
  O="$CELLD/orchestrator" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
  env -u O HOME="$OTHER_HOME" CELL_HOME="$CELLD" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" \
    SYSTEMCTL="$SC" WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --status >"$TMP/status-twohome.out" 2>&1; rcs_2h=$?
  [ "$rcs_2h" = "0" ] && grep -q 'beat:  ok' "$TMP/status-twohome.out" \
    && ok "…and a healthy supervisor is NOT refused when the installer resolves its state dir from \$CELL_HOME and the caller exported no O (the child reads the same dir)" \
    || bad "--status exited $rcs_2h for a healthy supervisor under a two-home shell (O unexported): $(grep -m1 'beat:' "$TMP/status-twohome.out")"
  touch -t 202601010000 "$ST/worker-supply.state" "$ST/worker-supply.pass-start"
  O="$O" SUDO=false ELDATO_PLATFORM=Linux UNIT_DIR="$TMP/units2" SYSTEMCTL="$SC" \
    WORKER_SUPPLY_SCRIPT="$SUPPLY" bash "$INSTALLER" --status >"$TMP/status-stale.out" 2>&1; rcs_stale=$?
  [ "$rcs_stale" = "1" ] && grep -q 'STALE' "$TMP/status-stale.out" \
    && ok "…and 1 (STALE named) for an ACTIVE unit whose supervisor has written no completed pass inside the bound — the 16-day-alive/2-day-silent shape" \
    || bad "--status exited $rcs_stale for an active-but-stale supervisor (a stopped log must not read as healthy): $(tail -2 "$TMP/status-stale.out")"
else
  bad "missing $INSTALLER"
fi

# ── (e) MUTATION: neuter the refill step, and (a) must redden ─────────────────────────────────
echo "-- (e) mutation: a no-op refill step must redden (a)"
MUT="$TMP/worker-supply.mutant.sh"
sed 's|^    out="\$(bounded "\$SPAWN_CALL_TIMEOUT" bash "\$DISPATCH".*|    out=""; rc=0   # MUTATION: the refill step does nothing|' \
  "$SUPPLY" > "$MUT"
if cmp -s "$SUPPLY" "$MUT"; then
  bad "the mutation did not apply (the refill call was not found) — a mutation test that cannot mutate proves nothing"
else
  reset
  mkwt "$TMP/wt/prd-11" fix/11
mkbrief "$TMP/briefs/prd-11.txt"
  mkorder prd-11 "$TMP/wt/prd-11" fix/11 "$TMP/briefs/prd-11.txt" 2400 "2026-10-27 01:00:00"
  O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 bash "$MUT" refill >/dev/null 2>&1
  n_mut="$(spawn_count)"; live_mut="$(py_live_for 11)"
  if [ "$n_mut" = "0" ] && [ "$live_mut" = "absent" ]; then
    ok "with the refill step neutered the (a) assertion REDDENS: spawns=$n_mut, doctor's reader=$live_mut — the test really tests the refill"
  else
    bad "the mutation did NOT redden (a): spawns=$n_mut reader=$live_mut — (a) would pass on a supervisor that refills nothing"
  fi
fi

# ── (j2) POSITIVE CONTROL: an ADMITTED brief reaches the inert dispatcher ──────────────────────
# Case (j) proves a refused brief never reaches the dispatcher; the existing gate seam must also
# show the refusal belongs to the gate, not to a blanket block: the same order is re-offered once
# the gate admits its brief.
echo "-- (j2) positive control: an admitted brief reaches the dispatcher"
reset
mkwt "$TMP/wt/prd-72" fix/72
printf '## ORDER — re-run the checks on this head\n' > "$TMP/briefs/prd-72.txt"
mkorder prd-72 "$TMP/wt/prd-72" fix/72 "$TMP/briefs/prd-72.txt" 2400 "2026-10-24 23:03:00"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/j2refuse.out" 2>&1; j2rrc=$?
[ "$(spawns_for prd-72)" = "0" ] && [ "$j2rrc" = "6" ] && [ "$(record_field stale_briefs)" = "1" ] \
  && ok "j2 refusal retained: the shipped gate refuses the fossil brief, the order is skipped (0 spawns, stale_briefs=1)" \
  || bad "j2 refusal changed (rc=$j2rrc spawns=$(spawns_for prd-72) stale='$(record_field stale_briefs)')"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/brief-gate-admit.sh"; chmod +x "$TMP/bin/brief-gate-admit.sh"
WORKER_SUPPLY_BRIEF_GATE="$TMP/bin/brief-gate-admit.sh" O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 \
  sup refill >"$TMP/j2admit.out" 2>&1; j2arc=$?
[ "$(spawns_for prd-72)" = "1" ] && [ "$j2arc" = "0" ] \
  && ok "j2 positive control: with an admitting gate the same order reaches the dispatcher (1 spawn) — the refusal is the gate's" \
  || bad "an admitted brief did not reach the dispatcher (rc=$j2arc spawns=$(spawns_for prd-72))"


# ── (i) MUTATION: remove the single-instance guard, and (b) must redden ────────────────────────
echo "-- (i) mutation: no single-instance guard must redden (b)"
MUT2="$TMP/worker-supply.nolock.sh"
sed 's|^lock_take() {|lock_take() { return 0   # MUTATION: the single-instance guard is gone|' \
  "$SUPPLY" > "$MUT2"
if cmp -s "$SUPPLY" "$MUT2"; then
  bad "the lock mutation did not apply (\`lock_take() {\` was not found) — a mutation that cannot mutate proves nothing"
else
  reset
  mkwt "$TMP/wt/prd-13" fix/13
mkbrief "$TMP/briefs/prd-13.txt"
  mkorder prd-13 "$TMP/wt/prd-13" fix/13 "$TMP/briefs/prd-13.txt"
  # the same shape as (b): a live supervisor holding the guard, then a second one against it
  O="$O" SPAWNS="$SPAWNS" WORKER_SUPPLY_INTERVAL_S=60 MAX_FIX=3 MAX_REVIEW=4 \
    bash "$MUT2" --loop >"$TMP/mut2loop.out" 2>&1 &
  M2_PID=$!
  echo "$M2_PID" >> "$PIDS"
  sleep 0.5
  O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 bash "$MUT2" refill >"$TMP/mut2.out" 2>&1; rc2m=$?
  [ "$rc2m" != "4" ] \
    && ok "with the lock neutered the (b) assertion REDDENS: the second supervisor exited $rc2m, not 4 — two supervisors would drain the same pool together" \
    || bad "the mutation did NOT redden (b): the second supervisor still refused with 4"
  kill -TERM "$M2_PID" 2>/dev/null
  for (( _i = 0; _i < 50; _i++ )); do kill -0 "$M2_PID" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$M2_PID" 2>/dev/null; wait "$M2_PID" 2>/dev/null
fi

echo "-- (g2) the shipped DEFAULT_MAX_REVIEW agrees with the loop (agent-infra#3441)"
# ⛔ THE THIRD READER OF ONE NUMBER, AND THE ONLY ONE NOTHING PINNED (round 2 review, P2).
# `MAX_REVIEW` is now BOTH the reviewer-concurrency cap and the per-PR review-ROUND ceiling, and it has
# three fallbacks: `orch-loop.sh`/`install.sh` (pinned equal by `selftest.sh`) and TWO consumer copies —
# `pr-doctor.py` (pinned by `test_pr_doctor.py`, which extracts the loop default) and THIS file. Every
# case above supplies `MAX_REVIEW` explicitly through the plist/env fixture, so reverting this fallback
# to the old 4 kept the whole suite green while a box with no plist silently throttled the drain against
# a documented 10 — the exact divergence the file's own comment forbids. This is the same extraction
# `test_pr_doctor.py` uses, so the two pins cannot disagree about what "the loop default" is.
WS_DEFAULT="$(sed -n 's/^DEFAULT_MAX_REVIEW=\([0-9][0-9]*\)$/\1/p' "$HERE/worker-supply.sh" | head -1)"
# the loop's assignment carries a trailing `# keep in sync …` comment, so the extraction cannot be
# anchored at end-of-line; take the `:-` default out of the first MAX_REVIEW assignment.
LOOP_DEFAULT="$(grep -m1 '^MAX_REVIEW=' "$HERE/orch-loop.sh" | sed -n 's/.*:-\([0-9][0-9]*\)}.*/\1/p')"
if [ -n "$WS_DEFAULT" ] && [ "$WS_DEFAULT" = "$LOOP_DEFAULT" ]; then
  ok "-- DEFAULT_MAX_REVIEW=$WS_DEFAULT matches orch-loop.sh's shipped default (one number, three readers)"
else
  bad "-- DEFAULT_MAX_REVIEW='${WS_DEFAULT:-<not found>}' != orch-loop.sh's '${LOOP_DEFAULT:-<not found>}' — a box with no plist would budget a different number than the loop runs"
fi

# ── (k) A FOSSIL IS RETIRED, NOT DEFERRED FOR EVER (agent-infra#4007) ────────────────────────────
# ⛔ THE DEFECT THIS GRADES, MEASURED 2026-12-04: the order population only ever grows, so a box held
# orders for PRs that had long since merged (105 distinct order PR numbers, 105 not open, 0 orders for
# the 18 live PRs). Every pass walked them, the gate refused 72 of them, and the pass ended `deferred`
# for ever -- so `live=` could never become non-zero and the pool could not say anything at all. The
# assertions are BEHAVIOURAL: what left the population, what was NOT spawned, and what a fresh order
# does on the very next pass (the composer un-retires it by rewriting its record).
echo "-- (k) an un-actionable fossil is RETIRED; new work is still supplied"
reset
fossil_fixture() { # two dead orders whose refills are spent; only prd-41 is older than the TTL
  for _n in 41 42; do
    mkwt "$TMP/wt/prd-$_n" "fix/$_n"
    mkbrief "$TMP/briefs/prd-$_n.txt"
    mkorder "prd-$_n" "$TMP/wt/prd-$_n" "fix/$_n" "$TMP/briefs/prd-$_n.txt" 2400 "2026-10-27 01:00:00"
    printf '%s\t%s\t%s\t%s\n' 1 "prd-$_n" s1 accepted >> "$ST/worker-supply-offers.tsv"
    printf '%s\t%s\t%s\t%s\n' 2 "prd-$_n" s2 accepted >> "$ST/worker-supply-offers.tsv"
  done
  touch -t 202601010000 "$BG/prd-41.started"      # the FOSSIL: older than the 7-day TTL
  # ⛔ AND THE DOMINANT REAL CASE: the repair tree the order names had been REAPED (measured 2026-12-04:
  # 80 orders, 0 worktrees present). Every pass logged "the worktree recorded for the order is gone" and
  # could never act, so this order is a fossil too — and it is old enough to be retired on that reason.
  mkorder prd-44 "$TMP/wt/prd-44-reaped" fix/44 "$TMP/briefs/prd-41.txt" 2400 "2026-10-27 01:00:00"
  touch -t 202601010000 "$BG/prd-44.started"
}
fossil_fixture
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/k1.out" 2>&1; rck=$?
[ "$(record_field retired)" = "2" ] && ok "both un-actionable FOSSILS are RETIRED (record retired=2: spent refills + a REAPED worktree) — they leave the pool instead of being deferred for ever" \
                                    || bad "record retired='$(record_field retired)', expected 2 (prd-41 spent refills, prd-44 reaped worktree)"
[ "$(awk -F'\t' '$2=="prd-44" { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null)" = "worktree-gone" ] \
  && ok "…and the reason is RECORDED (prd-44: worktree-gone — the measured 80-orders/0-worktrees shape)" \
  || bad "the reaped-worktree order's retirement reason is '$(awk -F'\t' '$2=="prd-44" { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null)', expected worktree-gone"
[ "$(spawns_for prd-41)" = "0" ] && ok "…and it was NOT re-offered (a retired order costs no spawn and no gate call)" \
                                  || bad "the retired order was re-offered: $(spawns_for prd-41) spawn(s)"
[ "$(awk -F'\t' '$2=="prd-41"' "$ST/worker-supply-retired.tsv" 2>/dev/null | wc -l | tr -d ' ')" = "1" ] \
  && ok "the retirement is a durable RECORD (one row in worker-supply-retired.tsv naming the order)" \
  || bad "the retired ledger does not hold exactly one row for prd-41"
[ "$(awk -F'\t' '$2=="prd-42"' "$ST/worker-supply-retired.tsv" 2>/dev/null | wc -l | tr -d ' ')" = "0" ] \
  && ok "…and the FRESH order of the same shape is NOT retired (the TTL is the discriminator, not the deadness)" \
  || bad "a fresh un-actionable order was retired — retirement would lose work the composer has not expired"
[ "$rck" = "6" ] && ok "rc=6 DEFERRED — the pass still refuses to call itself clean over the order it could not supply" \
                 || bad "rc=$rck, expected 6 (the fresh un-actionable order is still dead)"
# ⛔ THE COMPOSER UN-RETIRES WITHOUT A HUMAN: pr-doctor rewrites `.started` on every spawn, so a
# re-ordered PR produces a NEW record instance and the retirement row stops matching. Then NEW work
# appears — and that is the acceptance criterion this case exists for: `live` becomes non-zero.
mkorder prd-41 "$TMP/wt/prd-41" fix/41 "$TMP/briefs/prd-41.txt" 2400 "$(date '+%Y-%m-%d %H:%M:%S')"
mkwt "$TMP/wt/prd-44" fix/44          # the composer re-materialised the tree; its record is rewritten too
mkorder prd-44 "$TMP/wt/prd-44" fix/44 "$TMP/briefs/prd-41.txt" 2400 "$(date '+%Y-%m-%d %H:%M:%S')"
mkwt "$TMP/wt/prd-43" fix/43
mkbrief "$TMP/briefs/prd-43.txt"
mkorder prd-43 "$TMP/wt/prd-43" fix/43 "$TMP/briefs/prd-43.txt"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/k2.out" 2>&1
[ "$(record_field retired)" = "0" ] && ok "a RE-ORDERED record un-retires itself (retired=0) — retirement never shadows live work" \
                                    || bad "record retired='$(record_field retired)' after the composer re-ordered it, expected 0"
[ "$(spawns_for prd-43)" = "1" ] && ok "NEW work is supplied on the same pass (prd-43 spawned once)" \
                                  || bad "new work was not supplied: $(spawns_for prd-43) spawn(s)"
[ "$(record_field live)" = "2" ] && ok "…and the pool's live count becomes NON-ZERO with the new work (record live=2: the new order + the re-materialised one) — the reading that could not happen over a 100 %-fossil pool" \
                                  || bad "record live='$(record_field live)', expected 2"

# ── (k2) MUTATION: neuter retirement, and (k) must redden ──────────────────────────────────────
echo "-- (k2) mutation: no retirement must redden (k)"
MUT4="$TMP/worker-supply.noretire.sh"
sed 's|^retire_order() {|retire_order() { return 1   # MUTATION: retirement is gone|' "$SUPPLY" > "$MUT4"
if cmp -s "$SUPPLY" "$MUT4"; then
  bad "the retirement mutation did not apply (\`retire_order() {\` was not found) — a mutation that cannot mutate proves nothing"
else
  reset
  fossil_fixture
  O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 bash "$MUT4" refill >"$TMP/k2mut.out" 2>&1; rck2=$?
  # ⛔ THE PREDICATE MUST NAME THE DISCRIMINATING VALUE (review P2 on #4017, reproduced). `!= "1"` was
  # TRUE on the unmutated script too (it prints retired=2), so this arm reported `ok` even for a mutation
  # that changed no behaviour at all — the `cmp -s` guard above proves the FILE changed, never that the
  # BEHAVIOUR did. The mutant retires NOTHING, so `= "0"` is the value only it can produce.
  if [ "$(record_field retired)" = "0" ] && [ "$rck2" = "6" ]; then
    ok "with retirement neutered the (k) assertion REDDENS: retired='$(record_field retired)', rc=$rck2 — (k) really grades retirement and not the fixture"
  else
    bad "the mutation did NOT redden (k): retired='$(record_field retired)', rc=$rck2 — the case would pass on a supervisor that defers a fossil for ever"
  fi
fi

# ── (k3) A RETIREMENT MAY NOT LAUNDER AN UNREADABLE POOL (review P1 on #4017) ────────────────────
# ⛔ REPRODUCED BY REVIEW: the `retired` arm sat above the `unreadable` arm, so a pool of unanswerable
# probes plus ONE retirable fossil printed `decision=retired` and exited 0 — "nothing supplied, two reads
# not taken" reported as a healthy pass, which is the #2896 round-3 defect one decision arm over.
echo "-- (k3) retirement does not launder an unreadable pool"
reset
cat > "$O/nonblocking-dispatch.sh" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = "--status" ]; then
  case "${2:-}" in prd-61) echo "garbage-answer-that-parses-to-nothing"; exit 0 ;; esac
  echo "${2:-} lost (no process)"; exit 0
fi
exit 1
EOS
chmod +x "$O/nonblocking-dispatch.sh"
mkwt "$TMP/wt/prd-61" fix/61
mkbrief "$TMP/briefs/prd-61.txt"
mkorder prd-61 "$TMP/wt/prd-61" fix/61 "$TMP/briefs/prd-61.txt" 2400 "2026-10-27 01:00:00"
# the retirable one: its recorded worktree is gone, and it is older than the TTL
mkorder prd-62 "$TMP/wt/prd-62-reaped" fix/62 "$TMP/briefs/prd-61.txt" 2400 "2026-10-27 01:00:00"
touch -t 202601010000 "$BG/prd-61.started" "$BG/prd-62.started"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >"$TMP/k3.out" 2>&1; rck3=$?
[ "$(record_field retired)" = "1" ] && ok "the retirable fossil was still retired and counted (retired=1)" \
                                   || bad "record retired='$(record_field retired)', expected 1"
[ "$(record_field decision)" != "retired" ] && [ "$rck3" = "2" ] \
  && ok "…and the pass does NOT call itself clean over the read it could not take (decision=$(record_field decision), rc=$rck3)" \
  || bad "an unreadable pool was laundered by a retirement: decision='$(record_field decision)', rc=$rck3 (expected unreadable + 2)"

# ── (r3) RECORDED WORKTREE GOVERNS THE BRIEF CHECK AND RE-OFFER (agent-infra#4152) ──────────
# The supervisor grades the brief in its own cwd unless it names the order's worktree, and an empty
# branch probe after a local read failure used to look like a readable checkout. Two disposable origins
# with the same issue number make the difference observable; the ambient selectors point at the peer.
echo "-- (r3) recorded worktree governs brief validation, detached vs unreadable identity, branch mismatch"
WR_ROOT="$TMP/r4152"; rm -rf "$WR_ROOT"; mkdir -p "$WR_ROOT"
WR_TARGET="$WR_ROOT/target.git"; WR_PEER="$WR_ROOT/peer.git"
git init -q --bare "$WR_TARGET"; git init -q --bare "$WR_PEER"
wr_add_ref() { local sha; sha="$(printf '%s\n' "$2" | git -C "$1" hash-object -w --stdin)" || return 1; git -C "$1" update-ref "refs/wip/$2" "$sha"; }
wr_del_ref() { git -C "$1" update-ref -d "refs/wip/$2" 2>/dev/null || true; }
mkwt_origin() { # <dir> <branch> <origin.git>
  mkdir -p "$1"
  git -C "$1" init -q 2>/dev/null || true
  git -C "$1" checkout -q -b "$2" 2>/dev/null || true
  git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m x 2>/dev/null
  git -C "$1" remote add origin "$3" 2>/dev/null || true
}
mkbrief_keyed() { # <path>
  sed 's|^WIP:.*|WIP: issue-4152 -> none (measured: git ls-remote --refs origin refs/wip/* at 2026-12-15T05:00Z)|' \
    "$ADMITTED_BRIEF" > "$1"
}
WR_PEER_WT="$WR_ROOT/peer-wt"
mkwt_origin "$WR_PEER_WT" fix/4152 "$WR_PEER"

# ONE observer for every saved-ref lookup: a PATH shim logs each git call and, for every `ls-remote`,
# resolves the physical checkout git itself selects from that invocation's directory. That covers no
# `-C` (invocation cwd), sequential/relative `-C`, options before the subcommand and equivalent path
# aliases; an unresolvable lookup is logged as UNRESOLVED so it can never match a target.
WR_REAL_GIT="$(command -v git)"
WR_REAL_PY="$(command -v python3)"
WR_GITBIN="$TMP/wrgitbin"; WR_GITLOG="$TMP/wrgit.log"
mkdir -p "$WR_GITBIN"; : > "$WR_GITLOG"
cat > "$WR_GITBIN/trace_dest.py" <<'PYTRACE'
import json, os, shlex, sys

def upload_dest(argv):
    if not isinstance(argv, list) or not argv:
        return None
    if len(argv) == 1 and isinstance(argv[0], str):
        try:
            parts = shlex.split(argv[0])
        except ValueError:
            parts = argv[0].split()
    else:
        parts = [str(x) for x in argv]
    if len(parts) >= 2 and os.path.basename(parts[0]) == "git-upload-pack":
        return parts[1]
    if len(parts) >= 3 and os.path.basename(parts[0]) == "git" and parts[1] == "upload-pack":
        return parts[2]
    return None

dest = None
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("event") == "child_start" and ev.get("child_class") == "transport/file":
                d = upload_dest(ev.get("argv"))
                if d:
                    dest = d
                    break
            if ev.get("event") == "start":
                d = upload_dest(ev.get("argv"))
                if d:
                    dest = d
                    break
except OSError:
    pass
if dest:
    sys.stdout.write(dest)
PYTRACE
cat > "$WR_GITBIN/git" <<EOS
#!/usr/bin/env bash
{ printf 'GIT_CALL\t%s' "\$(pwd -P)"; for a in "\$@"; do printf '\t%s' "\$a"; done; printf '\n'; } >> "$WR_GITLOG"
real_git='$WR_REAL_GIT'
trace_py='$WR_GITBIN/trace_dest.py'
_ls=0; _resolution_only=0; _opts=()
for _a in "\$@"; do
  case "\$_a" in
    ls-remote) _ls=1; break ;;
  esac
  _opts+=("\$_a")
done
_fail_origin_read=0; _prev_arg=""; _sel="\$(pwd -P)"; _has_config=0; _has_origin_url=0
for _a in "\$@"; do
  if [ "\$_prev_arg" = "-C" ]; then
    case "\$_a" in /*) _p="\$_a" ;; *) _p="\$_sel/\$_a" ;; esac
    if [ -d "\$_p" ]; then _sel="\$(cd -P -- "\$_p" 2>/dev/null && pwd -P)"; else _sel="UNRESOLVED"; fi
  fi
  [ "\$_prev_arg" = "remote" ] && [ "\$_a" = "get-url" ] && _fail_origin_read=1
  [ "\$_a" = "config" ] && _has_config=1
  [ "\$_a" = "remote.origin.url" ] && _has_origin_url=1
  _prev_arg="\$_a"
done
[ "\$_has_config" = 1 ] && [ "\$_has_origin_url" = 1 ] && _fail_origin_read=1
if [ "\$_fail_origin_read" = 1 ] && [ -n "\${WR_FAIL_ORIGIN_READ_WT:-}" ] \
   && [ "\$_sel" = "\$(cd -P -- "\$WR_FAIL_ORIGIN_READ_WT" 2>/dev/null && pwd -P)" ]; then
  exit 128
fi
for _a in "\$@"; do
  case "\$_a" in
    --get-url|--help) _resolution_only=1 ;;
  esac
done
if [ "\$_ls" = 1 ] && [ "\$_resolution_only" = 0 ]; then
  if [ "\${#_opts[@]}" -gt 0 ]; then
    _top="\$("\$real_git" "\${_opts[@]}" rev-parse --show-toplevel 2>/dev/null)"
  else
    _top="\$("\$real_git" rev-parse --show-toplevel 2>/dev/null)"
  fi
  if [ -n "\$_top" ]; then
    _phys="\$(cd "\$_top" 2>/dev/null && pwd -P)" || _phys="UNRESOLVED"
  else
    _phys="UNRESOLVED"
  fi
  [ -n "\$_phys" ] || _phys="UNRESOLVED"
  _tf="\$(mktemp "\${TMPDIR:-/tmp}/wr-git-trace.XXXXXX")"
  GIT_TRACE2_EVENT="\$_tf" "\$real_git" "\$@"; rc=\$?
  _dest="\$(python3 "\$trace_py" "\$_tf" 2>/dev/null || true)"
  rm -f "\$_tf"
  printf 'GIT_LS_READ\t%s\t%s\t%s\n' "\$_phys" "\$_dest" "\$rc" >> "$WR_GITLOG"
  if [ "\$rc" -eq 0 ] && [ -n "\${LATE_RETRY_ORIGIN_TO:-}" ] && [ -n "\${LATE_RETRY_MARKER:-}" ] \
     && [ ! -f "\$LATE_RETRY_MARKER" ] && [ -n "\${LATE_RETRY_WT:-}" ] \
     && [ "\$_phys" = "\$(cd -P -- "\$LATE_RETRY_WT" 2>/dev/null && pwd -P)" ]; then
    "\$real_git" -C "\$_phys" remote set-url origin "\$LATE_RETRY_ORIGIN_TO"
    : > "\$LATE_RETRY_MARKER"
  fi
  exit "\$rc"
fi
exec "\$real_git" "\$@"
EOS
chmod 755 "$WR_GITBIN/git"
cat > "$WR_GITBIN/python3" <<EOS
#!/usr/bin/env bash
if [ -n "\${WR_ORIGIN_MARKER:-}" ]; then
  for _a in "\$@"; do
    case "\$_a" in *"\$WR_ORIGIN_MARKER"*) printf '%s\n' "\$_a" >> "\${WR_ORIGIN_LEAK:?}"; exit 97 ;; esac
  done
fi
exec '$WR_REAL_PY' "\$@"
EOS
chmod 755 "$WR_GITBIN/python3"
mkdir -p "$WR_GITBIN/hashguard"
cat > "$WR_GITBIN/hashguard/hashlib.py" <<'PYHASHGUARD'
# PYTHONPATH-shadowed stand-in: importing hashlib fails the origin hash exactly (a hash failure must
# be refused, never recorded as `none`). It is only ever on PYTHONPATH for the hash-failure test, so
# earlier python3 calls (order rows, plist reading) still import the real hashlib.
raise SystemExit(1)
PYHASHGUARD
wr_ls_remote_phys() { awk -F'\t' '$1=="GIT_LS_READ" { print $2 }' "$1" 2>/dev/null; }
wr_ls_remote_dest() { awk -F'\t' '$1=="GIT_LS_READ" { print $3 }' "$1" 2>/dev/null; }
# Exact observation: every saved-ref read resolved to the expected physical checkout, with the exact
# count expected (missing, extra, wrong-repository and UNRESOLVED observations all fail).
saved_ref_reads_ok() { # <log> <expected-count> <expected-worktree> [expected-destination] [expect_status=0|fail]
  local log="$1" want="$2" exp exp_dest expect rows_n bad
  exp="$(phys_path "$3")"
  [ -n "$exp" ] || return 1
  rows_n="$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$log" 2>/dev/null)" || return 1
  [ "$rows_n" = "$want" ] || return 1
  [ "$want" = 0 ] && return 0
  exp_dest="${4:-}"; expect="${5:-0}"
  [ -n "$exp_dest" ] || return 1
  bad="$(awk -F'\t' -v wp="$exp" -v wd="$exp_dest" -v want_status="$expect" '
    $1 != "GIT_LS_READ" { next }
    NF != 4 || $2 == "" || $3 == "" || $4 == "" { print "malformed"; exit }
    $2 != wp { print "repo:" $2; exit }
    $3 != wd { print "dest:" $3; exit }
    want_status == "0" && $4 != "0" { print "status:" $4; exit }
    want_status == "fail" && ($4 !~ /^[0-9]+$/ || $4 == "0") { print "status:" $4; exit }
  ' "$log" 2>/dev/null)" || return 1
  [ -z "$bad" ]
}
fetch_reads_ok() { # <log> <expected-count> <expected-worktree> <expected-effective-destination> [expect_status=0|fail]
  saved_ref_reads_ok "$1" "$2" "$3" "$4" "${5:-0}"
}
# Operator diagnostics are wording- and order-independent: require a line carrying the useful fault
# (an unreadable/cannot-read local identity or HEAD) or both actual and expected branch names.
diagnosed_unreadable_identity() { # <output-file>
  awk 'tolower($0) ~ /unreadab|unavailable|cannot be read|cannot read|could not be read|not readable|missing|invalid/ && tolower($0) ~ /identity|head/ { f=1 }
       END { exit(f ? 0 : 1) }' "$1" 2>/dev/null
}
diagnosed_branch_mismatch() { # <output-file> <actual-branch> <expected-branch>
  awk -v a="$2" -v e="$3" 'index($0, a) && index($0, e) { f=1 }
       END { exit(f ? 0 : 1) }' "$1" 2>/dev/null
}

# R3a/R3b: a ref held ONLY by the peer origin must not refuse or retire the target order, with either
# environment selector pointing at the peer, on an ordinary and on an expired record.
for _peer_case in ordinary expired; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  mkwt_origin "$TMP/wt/prd-4152-$_peer_case" fix/4152 "$WR_TARGET"
  mkbrief_keyed "$TMP/briefs/prd-4152-$_peer_case.txt"
  mkorder "prd-4152-$_peer_case" "$TMP/wt/prd-4152-$_peer_case" fix/4152 "$TMP/briefs/prd-4152-$_peer_case.txt" 2400 "2026-10-27 01:00:00"
  [ "$_peer_case" = expired ] && touch -t 202601010000 "$BG/prd-4152-$_peer_case.started"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" \
    MAX_FIX=3 MAX_REVIEW=4 bash "$SUPPLY" refill >"$TMP/r3-$_peer_case.out" 2>&1; _r3rc=$?
  if [ "$(spawns_for "prd-4152-$_peer_case")" = 1 ] && [ "$_r3rc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152-$_peer_case")")" = "$(phys_path "$TMP/wt/prd-4152-$_peer_case")" ] \
     && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152-$_peer_case" "$WR_TARGET" \
     && [ "$(awk -F'\t' '$2=="prd-4152-'$_peer_case'"' "$ST/worker-supply-retired.tsv" 2>/dev/null | wc -l | tr -d ' ')" = 0 ]; then
    ok "R3a/$_peer_case: peer-only saved ref is irrelevant; the target order is re-offered to the TARGET worktree read from the target and not retired"
  else
    bad "R3a/$_peer_case: peer data affected the target order (rc=$_r3rc spawns=$(spawns_for "prd-4152-$_peer_case") spawn_wt='$(spawn_worktree_for "prd-4152-$_peer_case")' ls_phys='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -2 "$TMP/r3-$_peer_case.out" | tr '\n' ' '))"
  fi
done

# R3c/R3d: a genuine saved ref in the TARGET origin refuses the brief; ordinary is skipped, expired is
# retired as brief-refused (the existing age/retirement contract preserved).
for _target_case in ordinary expired; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_TARGET" issue-4152-target
  mkwt_origin "$TMP/wt/prd-4152t-$_target_case" fix/4152 "$WR_TARGET"
  mkbrief_keyed "$TMP/briefs/prd-4152t-$_target_case.txt"
  mkorder "prd-4152t-$_target_case" "$TMP/wt/prd-4152t-$_target_case" fix/4152 "$TMP/briefs/prd-4152t-$_target_case.txt" 2400 "2026-10-27 01:00:00"
  [ "$_target_case" = expired ] && touch -t 202601010000 "$BG/prd-4152t-$_target_case.started"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" \
    MAX_FIX=3 MAX_REVIEW=4 bash "$SUPPLY" refill >"$TMP/r3t-$_target_case.out" 2>&1; _r3trc=$?
  _tgt_ok=0
  if [ "$_target_case" = ordinary ]; then
    [ "$(record_field stale_briefs)" = 1 ] && _tgt_ok=1
  else
    [ "$(record_field retired)" = 1 ] \
      && [ "$(awk -F'\t' '$2=="prd-4152t-expired" { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null)" = brief-refused ] \
      && _tgt_ok=1
  fi
  if [ "$(spawns_for "prd-4152t-$_target_case")" = 0 ] && [ "$_tgt_ok" = 1 ] \
     && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152t-$_target_case" "$WR_TARGET" \
     && grep -qE 'REGENERATION REQUIRED|RETIRED' "$TMP/r3t-$_target_case.out" 2>/dev/null; then
    ok "R3c/$_target_case: a genuine target contradiction ${_target_case} behaviour is preserved (no spawn; read from the target; $([ "$_target_case" = ordinary ] && echo 'skipped' || echo 'retired brief-refused'))"
  else
    bad "R3c/$_target_case: target contradiction handled wrongly (rc=$_r3trc spawns=$(spawns_for "prd-4152t-$_target_case") retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls_phys='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -c 300 "$TMP/r3t-$_target_case.out" 2>/dev/null)"
  fi
done

# R3link/R3link-target: prior records containing a directory link followed by `..` must be graded,
# held and re-offered through the physical checkout they actually name, in both saved-work directions
# and at both ages. The logical spelling points at the peer; the physical path is the target.
for _ldir in peer-only target-only; do
  for _lage in ordinary expired; do
    reset
    wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
    if [ "$_ldir" = peer-only ]; then wr_add_ref "$WR_PEER" issue-4152-peer; else wr_add_ref "$WR_TARGET" issue-4152-target; fi
    _lname="prd-4152link-$_ldir-$_lage"
    _lwt="$TMP/wt/$_lname"
    mkwt_origin "$_lwt" fix/4152 "$WR_TARGET"
    _lbase="$TMP/linkbase-$_lname"; mkdir -p "$_lbase" "$TMP/wt/link-sub"
    ln -s "$TMP/wt/link-sub" "$_lbase/link"
    ln -s "$WR_PEER_WT" "$_lbase/$_lname"
    _llogical="$_lbase/link/../$_lname"
    mkbrief_keyed "$TMP/briefs/$_lname.txt"
    mkorder "$_lname" "$_llogical" fix/4152 "$TMP/briefs/$_lname.txt" 2400 "2026-10-27 01:00:00"
    [ "$_lage" = expired ] && touch -t 202601010000 "$BG/$_lname.started"
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/link-$_ldir-$_lage.out" 2>&1; _lrc=$?
    _lls="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
    if [ "$_ldir" = peer-only ]; then
      if [ "$(spawns_for "$_lname")" = 1 ] && [ "$_lrc" = 0 ] \
         && [ "$(phys_path "$(spawn_worktree_for "$_lname")")" = "$(phys_path "$_lwt")" ] \
         && saved_ref_reads_ok "$WR_GITLOG" 1 "$_lwt" "$WR_TARGET" \
         && [ "$(awk -F'\t' '$2=="'"$_lname"'"' "$ST/worker-supply-retired.tsv" 2>/dev/null | wc -l | tr -d ' ')" = 0 ]; then
        ok "R3link/peer-only/$_lage: a link/.. record grades and re-offers the physical target when saved work exists only on the peer"
      else
        bad "R3link/peer-only/$_lage: link/.. record mishandled (rc=$_lrc spawns=$(spawns_for "$_lname") spawn_wt='$(spawn_worktree_for "$_lname")' ls_phys='$_lls' out=$(head -2 "$TMP/link-$_ldir-$_lage.out" | tr '\n' ' '))"
      fi
    else
      _ltgt_ok=0
      if [ "$_lage" = ordinary ]; then
        [ "$(record_field stale_briefs)" = 1 ] && _ltgt_ok=1
      else
        [ "$(record_field retired)" = 1 ] \
          && [ "$(awk -F'\t' '$2=="'"$_lname"'" { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null)" = brief-refused ] \
          && _ltgt_ok=1
      fi
      if [ "$(spawns_for "$_lname")" = 0 ] && [ "$_ltgt_ok" = 1 ] \
         && saved_ref_reads_ok "$WR_GITLOG" 1 "$_lwt" "$WR_TARGET" \
         && grep -qE 'REGENERATION REQUIRED|RETIRED' "$TMP/link-$_ldir-$_lage.out" 2>/dev/null; then
        ok "R3link/target-only/$_lage: a link/.. record reads the physical target contradiction and preserves age-dependent $([ "$_lage" = ordinary ] && echo skipped || echo retirement)"
      else
        bad "R3link/target-only/$_lage: link/.. target contradiction mishandled (rc=$_lrc spawns=$(spawns_for "$_lname") retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls_phys='$_lls' out=$(head -c 260 "$TMP/link-$_ldir-$_lage.out" 2>/dev/null)"
      fi
    fi
  done
done

# R2a: unreadable local HEAD is NOT a detached checkout and must stop BEFORE grading the brief.
# Keyed briefs would perform a real saved-ref read if grading ran first; the recorder proves none.
for _uage in ordinary expired; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  mkwt_origin "$TMP/wt/prd-4152u-$_uage" fix/4152 "$WR_TARGET"
  git -C "$TMP/wt/prd-4152u-$_uage" symbolic-ref HEAD refs/heads/missing-head 2>/dev/null
  mkbrief_keyed "$TMP/briefs/prd-4152u-$_uage.txt"
  mkorder "prd-4152u-$_uage" "$TMP/wt/prd-4152u-$_uage" "" "$TMP/briefs/prd-4152u-$_uage.txt" 2400 "2026-10-27 01:00:00"
  [ "$_uage" = expired ] && touch -t 202601010000 "$BG/prd-4152u-$_uage.started"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r2u-$_uage.out" 2>&1; _r2urc=$?
  _ur_ls="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
  if [ "$(spawns_for "prd-4152u-$_uage")" = 0 ] && [ "$_r2urc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && saved_ref_reads_ok "$WR_GITLOG" 0 "$TMP/wt/prd-4152u-$_uage" \
     && diagnosed_unreadable_identity "$TMP/r2u-$_uage.out" \
     && ! grep -q 'REGENERATION REQUIRED' "$TMP/r2u-$_uage.out" 2>/dev/null; then
    ok "R2a/$_uage: unreadable HEAD stops before any saved-ref read (keyed brief, peer origin): no re-offer, no retirement, brief not blamed"
  else
    bad "R2a/$_uage unreadable HEAD mishandled (rc=$_r2urc spawns=$(spawns_for "prd-4152u-$_uage") retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$_ur_ls' out=$(head -3 "$TMP/r2u-$_uage.out" | tr '\n' ' '))"
  fi
done
# malformed-brief control: the same unreadable checkout with a refused brief must still report the
# identity fault — no origin read, no blame, no retirement.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
mkwt_origin "$TMP/wt/prd-4152u-malformed" fix/4152 "$WR_TARGET"
git -C "$TMP/wt/prd-4152u-malformed" symbolic-ref HEAD refs/heads/missing-head 2>/dev/null
printf '## ORDER - fossil with no research contract\n' > "$TMP/briefs/prd-4152u-malformed.txt"
mkorder prd-4152u-malformed "$TMP/wt/prd-4152u-malformed" "" "$TMP/briefs/prd-4152u-malformed.txt" 2400 "2026-10-27 01:00:00"
touch -t 202601010000 "$BG/prd-4152u-malformed.started"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r2u-malformed.out" 2>&1; _r2malrc=$?
_mal_ls="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
if [ "$(spawns_for prd-4152u-malformed)" = 0 ] && [ "$_r2malrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && saved_ref_reads_ok "$WR_GITLOG" 0 "$TMP/wt/prd-4152u-malformed" \
   && diagnosed_unreadable_identity "$TMP/r2u-malformed.out" \
   && ! grep -q 'REGENERATION REQUIRED' "$TMP/r2u-malformed.out" 2>/dev/null; then
  ok "R2a/malformed-brief control: bad local identity still wins over a refused brief — no origin read, no blame, no retirement"
else
  bad "R2a/malformed-brief control mishandled (rc=$_r2malrc spawns=$(spawns_for prd-4152u-malformed) retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$_mal_ls' out=$(head -3 "$TMP/r2u-malformed.out" | tr '\n' ' '))"
fi

# R2b: a legitimate detached checkout on the correct origin IS permitted and re-offered with the
# recorded equivalent path. The peer holds a saved ref so a lookup that ignores the worktree is
# observable; the recorder proves the saved-ref read measured the target, not the peer.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
mkwt_origin "$TMP/wt/prd-4152d" fix/4152 "$WR_TARGET"
git -C "$TMP/wt/prd-4152d" checkout -q --detach HEAD
mkbrief_keyed "$TMP/briefs/prd-4152d.txt"
mkorder prd-4152d "$TMP/wt/prd-4152d/" "" "$TMP/briefs/prd-4152d.txt" 2400 "2026-10-27 01:00:00"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r2d.out" 2>&1; _r2drc=$?
_r2d_ls_phys="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
if [ "$(spawns_for prd-4152d)" = 1 ] && [ "$_r2drc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152d)")" = "$(phys_path "$TMP/wt/prd-4152d")" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152d" "$WR_TARGET" \
   && grep -qF "prd-4152d" "$SPAWNS" 2>/dev/null; then
  ok "R2b detached order's saved-ref read and physical re-offer both target the recorded worktree (peer contradiction ignored)"
else
  bad "R2b valid detached order was not re-offered correctly (rc=$_r2drc spawns=$(spawns_for prd-4152d) spawn_wt='$(spawn_worktree_for prd-4152d)' ls_phys='$_r2d_ls_phys' out=$(head -3 "$TMP/r2d.out" | tr '\n' ' '))"
fi

# R2d/R2e: a NESTED directory inside an enclosing repo (on the same branch, pointing at the peer
# origin), and a detached HEAD whose commit object is unresolvable, are both MISSING local identity.
# Both must stop before grading with no origin read, no re-offer and no retirement, both ages.
for _idcase in nested unresolved; do
  for _idage in ordinary expired; do
    reset
    wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
    wr_add_ref "$WR_PEER" issue-4152-peer
    _idwt="$TMP/wt/prd-4152id-$_idcase-$_idage"
    if [ "$_idcase" = nested ]; then
      mkwt_origin "$_idwt" fix/4152 "$WR_PEER"
      mkdir -p "$_idwt/nested"
      _idpath="$_idwt/nested"
    else
      mkwt_origin "$_idwt" fix/4152 "$WR_TARGET"
      _idgd="$(git -C "$_idwt" rev-parse --absolute-git-dir 2>/dev/null)"
      _idroot_phys="$(phys_path "$_idwt")"
      _idgd_phys="$(phys_path "$_idgd")"
      _idgd_ok=0
      if [ -n "$_idgd" ] && [ -n "$_idroot_phys" ] && [ -n "$_idgd_phys" ]; then
        case "$_idgd_phys" in
          "$_idroot_phys"/*) _idgd_ok=1 ;;
        esac
      fi
      if [ "$_idgd_ok" -ne 1 ]; then
        echo "FATAL: invalid-HEAD fixture Git directory '$_idgd' is not inside $_idwt" >&2
        exit 2
      fi
      printf '%040d\n' 1 > "$_idgd_phys/HEAD"
      _idpath="$_idwt"
    fi
    mkbrief_keyed "$TMP/briefs/prd-4152id-$_idcase-$_idage.txt"
    mkorder "prd-4152id-$_idcase-$_idage" "$_idpath" "" "$TMP/briefs/prd-4152id-$_idcase-$_idage.txt" 2400 "2026-10-27 01:00:00"
    [ "$_idage" = expired ] && touch -t 202601010000 "$BG/prd-4152id-$_idcase-$_idage.started"
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/id-$_idcase-$_idage.out" 2>&1; _idrc=$?
    _id_ls="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
    if [ "$(spawns_for "prd-4152id-$_idcase-$_idage")" = 0 ] && [ "$_idrc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && saved_ref_reads_ok "$WR_GITLOG" 0 "$_idwt" \
       && diagnosed_unreadable_identity "$TMP/id-$_idcase-$_idage.out" \
       && ! grep -q 'REGENERATION REQUIRED' "$TMP/id-$_idcase-$_idage.out" 2>/dev/null; then
      ok "R2d/$_idcase/$_idage: missing local identity stops before any saved-ref read (keyed brief): no re-offer, no retirement, brief not blamed"
    else
      bad "R2d/$_idcase/$_idage: missing local identity mishandled (rc=$_idrc spawns=$(spawns_for "prd-4152id-$_idcase-$_idage") retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$_id_ls' out=$(head -3 "$TMP/id-$_idcase-$_idage.out" | tr '\n' ' '))"
    fi
  done
done

# R2c: a recorded branch that disagrees with the local checkout refuses the re-offer without a read.
for _mage in ordinary expired; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  mkwt_origin "$TMP/wt/prd-4152m-$_mage" fix/4152 "$WR_TARGET"
  mkbrief_keyed "$TMP/briefs/prd-4152m-$_mage.txt"
  mkorder "prd-4152m-$_mage" "$TMP/wt/prd-4152m-$_mage" fix/other "$TMP/briefs/prd-4152m-$_mage.txt" 2400 "2026-10-27 01:00:00"
  [ "$_mage" = expired ] && touch -t 202601010000 "$BG/prd-4152m-$_mage.started"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r2m-$_mage.out" 2>&1; _r2mrc=$?
  _m_ls="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
  if [ "$(spawns_for "prd-4152m-$_mage")" = 0 ] && [ "$_r2mrc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && saved_ref_reads_ok "$WR_GITLOG" 0 "$TMP/wt/prd-4152m-$_mage" \
     && diagnosed_branch_mismatch "$TMP/r2m-$_mage.out" 'fix/4152' 'fix/other' \
     && ! grep -q 'REGENERATION REQUIRED' "$TMP/r2m-$_mage.out" 2>/dev/null; then
    ok "R2c/$_mage: mismatched recorded branch refused before any saved-ref read (keyed brief): branch named, no re-offer, no retirement, brief not blamed"
  else
    bad "R2c/$_mage branch mismatch mishandled (rc=$_r2mrc spawns=$(spawns_for "prd-4152m-$_mage") retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$_m_ls' out=$(head -3 "$TMP/r2m-$_mage.out" | tr '\n' ' '))"
  fi
done

# R3e: an unreachable remote on the correct checkout keeps its UNVERIFIED warning and admits, while
# a REACHABLE peer carrying a contradictory saved ref must neither be measured nor receive the
# re-offer (the remote-outage policy is unchanged).
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
mkwt_origin "$WR_PEER_WT" fix/4152 "$WR_PEER"
mkwt_origin "$TMP/wt/prd-4152o" fix/4152 "$WR_ROOT/does-not-exist.git"
mkbrief_keyed "$TMP/briefs/prd-4152o.txt"
mkorder prd-4152o "$TMP/wt/prd-4152o/" fix/4152 "$TMP/briefs/prd-4152o.txt" 2400 "2026-10-27 01:00:00"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 \
  PATH="$WR_GITBIN:$PATH" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" \
  bash "$SUPPLY" refill >"$TMP/r3o.out" 2>&1; _r3orc=$?
_r3_ls_phys="$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')"
if [ "$(spawns_for prd-4152o)" = 1 ] && [ "$_r3orc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152o)")" = "$(phys_path "$TMP/wt/prd-4152o")" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152o" "$WR_ROOT/does-not-exist.git" fail \
   && grep -q 'UNVERIFIED' "$TMP/r3o.out" 2>/dev/null; then
  ok "R3e an unreadable remote on the intended checkout (equivalent trailing-slash spelling) admits with the existing UNVERIFIED warning; the reachable peer is never measured and the re-offer goes to the target"
else
  bad "R3e remote-outage policy or target selection changed (rc=$_r3orc spawns=$(spawns_for prd-4152o) spawn_wt='$(spawn_worktree_for prd-4152o)' ls_phys='$_r3_ls_phys' out=$(head -4 "$TMP/r3o.out" | tr '\n' ' '))"
fi

# ── (r4) BRANCH SYMBOLIC NAME, HOLDER IDENTITY, GIT_ENV AND NEW-ORDER CONTINUITY ─────────────
echo "-- (r4) actual local branch names, physical holder identity, Git environment and recorded continuity"

# R4: a branch whose name collides with a tag must still be read as its actual local branch name.
for _symcase in tagprefix literalheads; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  if [ "$_symcase" = tagprefix ]; then _sbr="topic"; _stag="topic"; else _sbr="heads/topic"; _stag="heads/topic"; fi
  mkwt_origin "$TMP/wt/prd-4152sym-$_symcase" "$_sbr" "$WR_TARGET"
  git -C "$TMP/wt/prd-4152sym-$_symcase" tag "$_stag" 2>/dev/null || true
  mkbrief_keyed "$TMP/briefs/prd-4152sym-$_symcase.txt"
  mkorder "prd-4152sym-$_symcase" "$TMP/wt/prd-4152sym-$_symcase" "$_sbr" "$TMP/briefs/prd-4152sym-$_symcase.txt" 2400 "2026-10-27 01:00:00"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r4-$_symcase.out" 2>&1; _r4rc=$?
  if [ "$(spawns_for "prd-4152sym-$_symcase")" = 1 ] && [ "$_r4rc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152sym-$_symcase")")" = "$(phys_path "$TMP/wt/prd-4152sym-$_symcase")" ] \
     && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152sym-$_symcase" "$WR_TARGET" \
     && grep -qF "prd-4152sym-$_symcase" "$SPAWNS" 2>/dev/null; then
    ok "R4/$_symcase branch '$_sbr' with tag '$_stag' is read as its actual local branch and re-offered once to the physical target worktree"
  else
    bad "R4/$_symcase branch identity mishandled (rc=$_r4rc spawns=$(spawns_for "prd-4152sym-$_symcase") spawn_wt='$(spawn_worktree_for "prd-4152sym-$_symcase")' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r4-$_symcase.out" | tr '\n' ' '))"
  fi
done

# R5: worktree_holder compares equivalent physical directories, not only the legacy spelling. The
# live holder is one worker, so a second order on its worktree must not consume the other slot: at
# capacity two an unrelated eligible job still starts and no duplicate worker is launched.
reset
mkwt "$TMP/wt/prd-4152h" fix/4152
mkwt "$TMP/wt/prd-4152h-zz" fix/4152
mkbrief "$TMP/briefs/prd-4152h-old.txt"; mkbrief "$TMP/briefs/prd-4152h-new.txt"; mkbrief "$TMP/briefs/prd-4152h-zz.txt"
rm -f "$TMP/link-4152h"; ln -s "$TMP/wt" "$TMP/link-4152h"
mkorder prd-4152h-old "$TMP/link-4152h/prd-4152h" fix/4152 "$TMP/briefs/prd-4152h-old.txt" 2400 "2026-10-27 01:00:00"
live_worker prd-4152h-old
mkorder prd-4152h-new "$TMP/wt/prd-4152h" fix/4152 "$TMP/briefs/prd-4152h-new.txt" 2400 "2026-10-27 01:00:00"
mkorder prd-4152h-zz "$TMP/wt/prd-4152h-zz" fix/4152 "$TMP/briefs/prd-4152h-zz.txt" 2400 "2026-10-27 01:00:00"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=1 MAX_REVIEW=1 sup refill >"$TMP/r5.out" 2>&1; _r5rc=$?
_r5_old_pid="$(cat "$BG/prd-4152h-old.pid" 2>/dev/null || true)"
if [ "$(spawns_for prd-4152h-new)" = 0 ] && [ "$(spawns_for prd-4152h-zz)" = 1 ] && [ "$_r5rc" = 0 ] \
   && [ -n "$_r5_old_pid" ] && kill -0 "$_r5_old_pid" 2>/dev/null \
   && [ "$(record_field live)" = "2" ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152h-zz)")" = "$(phys_path "$TMP/wt/prd-4152h-zz")" ] \
   && grep -qF 'prd-4152h-old' "$TMP/r5.out" 2>/dev/null \
   && [ ! -f "$BG/prd-4152h-new.pid" ]; then
  ok "R5 one live holder across equivalent spellings counts once: the held duplicate is not spawned, an unrelated job still fills the second slot, and no duplicate worker is launched"
else
  bad "R5 physical holder identity or capacity count missed (rc=$_r5rc live='$(record_field live)' old_alive=$([ -n "$_r5_old_pid" ] && kill -0 "$_r5_old_pid" 2>/dev/null && echo yes || echo no) spawns_new=$(spawns_for prd-4152h-new) spawns_zz=$(spawns_for prd-4152h-zz) out=$(head -3 "$TMP/r5.out" | tr '\n' ' '))"
fi

# R6: an inherited GIT_DIR from the controller must not change either saved-ref read or the offer.
for _gcase in peer-only target-only; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  if [ "$_gcase" = peer-only ]; then wr_add_ref "$WR_PEER" issue-4152-peer; else wr_add_ref "$WR_TARGET" issue-4152-target; fi
  mkwt_origin "$TMP/wt/prd-4152g-$_gcase" fix/4152 "$WR_TARGET"
  mkbrief_keyed "$TMP/briefs/prd-4152g-$_gcase.txt"
  mkorder "prd-4152g-$_gcase" "$TMP/wt/prd-4152g-$_gcase" fix/4152 "$TMP/briefs/prd-4152g-$_gcase.txt" 2400 "2026-10-27 01:00:00"
  : > "$WR_GITLOG"; rm -f "$TMP/gsupply.trace"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    GIT_DIR="$WR_PEER_WT/.git" GIT_TRACE="$TMP/gsupply.trace" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r6-$_gcase.out" 2>&1; _r6rc=$?
  if [ "$_gcase" = peer-only ]; then
    _g_ok=0
    [ "$(spawns_for "prd-4152g-$_gcase")" = 1 ] && [ "$_r6rc" = 0 ] \
      && [ "$(phys_path "$(spawn_worktree_for "prd-4152g-$_gcase")")" = "$(phys_path "$TMP/wt/prd-4152g-$_gcase")" ] && _g_ok=1
  else
    _g_ok=0
    [ "$(spawns_for "prd-4152g-$_gcase")" = 0 ] && [ "$_r6rc" = 6 ] && [ "$(record_field stale_briefs)" = 1 ] && _g_ok=1
  fi
  if [ "$_g_ok" = 1 ] && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152g-$_gcase" "$WR_TARGET" \
     && [ -s "$TMP/gsupply.trace" ]; then
    ok "R6/$_gcase inherited GIT_DIR does not redirect the brief check; tracing is preserved"
  else
    bad "R6/$_gcase inherited GIT_DIR redirected the check (rc=$_r6rc spawns=$(spawns_for "prd-4152g-$_gcase") spawn_wt='$(spawn_worktree_for "prd-4152g-$_gcase")' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' trace=$([ -s "$TMP/gsupply.trace" ] && echo yes || echo no) out=$(head -3 "$TMP/r6-$_gcase.out" | tr '\n' ' '))"
  fi
done

# Real launcher fixture: the SHIPPED dispatcher writes a real accepted-order record with no agent.
mk_real_order() { # <name> <wt> <brief> -> record at $RO_REAL/bg/<name>.started
  local _n="$1" _w="$2" _b="$3"
  RO_REAL="$TMP/realO-$_n"; rm -rf "$RO_REAL"; mkdir -p "$RO_REAL/bg" "$RO_REAL/state"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$RO_REAL/brief-gate.sh"
  printf '#!/usr/bin/env bash\ncase "$1" in --section) echo "RESEARCH FIRST: stub" ;; esac\nexit 0\n' > "$RO_REAL/reviewer-preflight.sh"
  printf 'apply_gate_policy() { GP_MODE=bypassed; }\n' > "$RO_REAL/gate-policy.sh"
  cat > "$RO_REAL/spawn-gate.sh" <<EOS
#!/usr/bin/env bash
brief_gate_lib() { printf '%s/brief-gate.sh' "$RO_REAL"; }
brief_gate_run() { return 0; }
brief_gate_role() { printf worker; }
run_agent() { echo "[stub] ran" >> "\$2"; return 0; }
EOS
  O="$RO_REAL" O_WORK="$RO_REAL" NB_START_SETTLE=1 bash "$HERE/nonblocking-dispatch.sh" "$_n" "$_w" "$_b" 30 prfix >/dev/null 2>&1 || true
  printf '%s\n' "$RO_REAL/bg/$_n.started"
}

# R7: a newly recorded detached order keeps no raw origin; a branch switch is refused before any
# saved-ref lookup, and restoring that detached commit on the same order re-offers exactly once.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
mkwt_origin "$TMP/wt/prd-4152dr" fix/4152 "$WR_TARGET"
git -C "$TMP/wt/prd-4152dr" checkout -q --detach HEAD
_dr_head="$(git -C "$TMP/wt/prd-4152dr" rev-parse HEAD)"
mkbrief_keyed "$TMP/briefs/prd-4152dr.txt"
_rdr="$(mk_real_order prd-4152dr "$TMP/wt/prd-4152dr" "$TMP/briefs/prd-4152dr.txt")"
if ! grep -qF "$WR_TARGET" "$_rdr" 2>/dev/null; then
  ok "R7a a newly recorded detached order keeps no raw origin in the record"
else
  bad "R7a detached order record leaked the raw origin: $(tr '\n' ' ' < "$_rdr" 2>/dev/null)"
fi
cp "$_rdr" "$BG/prd-4152dr.started"
git -C "$TMP/wt/prd-4152dr" checkout -q -b switched-branch
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r7d.out" 2>&1; _r7drc=$?
if [ "$(spawns_for prd-4152dr)" = 0 ] && [ "$_r7drc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] \
   && saved_ref_reads_ok "$WR_GITLOG" 0 "$TMP/wt/prd-4152dr" \
   && diagnosed_branch_mismatch "$TMP/r7d.out" 'switched-branch' 'HEAD'; then
  ok "R7b a formerly detached order is not re-offered after the checkout switches to a named branch (no read, no retirement)"
else
  bad "R7b detached order branch change mishandled (rc=$_r7drc spawns=$(spawns_for prd-4152dr) retired='$(record_field retired)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r7d.out" | tr '\n' ' '))"
fi
git -C "$TMP/wt/prd-4152dr" checkout -q --detach "$_dr_head"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r7r.out" 2>&1; _r7rrc=$?
if [ "$(spawns_for prd-4152dr)" = 1 ] && [ "$_r7rrc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152dr)")" = "$(phys_path "$TMP/wt/prd-4152dr")" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152dr" "$WR_TARGET" \
   && [ "$(record_field retired)" = 0 ]; then
  ok "R7c restoring the detached commit on the same order yields exactly one target read and one physical offer with no retirement"
else
  bad "R7c restored detached order mishandled (rc=$_r7rrc spawns=$(spawns_for prd-4152dr) spawn_wt='$(spawn_worktree_for prd-4152dr)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r7r.out" | tr '\n' ' '))"
fi

# R8: a changed linked Git directory with the same origin, branch and commit, and independently
# divergent history on the same checkout, origin and branch, are both refused before any read,
# offer or retirement; restoring each original checkout recovers the re-offer.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
R8_WT="$TMP/wt/prd-4152gdir"
mkwt_origin "$R8_WT" fix/4152 "$WR_TARGET"
git -C "$R8_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m gdir-initial
_r8_head="$(git -C "$R8_WT" rev-parse HEAD)"
mkbrief_keyed "$TMP/briefs/prd-4152gdir.txt"
_r8="$(mk_real_order prd-4152gdir "$R8_WT" "$TMP/briefs/prd-4152gdir.txt")"
cp "$_r8" "$BG/prd-4152gdir.started"
touch -t 202601010000 "$BG/prd-4152gdir.started"
git -C "$R8_WT" push -q origin fix/4152
mv "$R8_WT" "$TMP/wt/prd-4152gdir.orig"
SEED_R8="$TMP/r8-replacement-seed"; rm -rf "$SEED_R8"
git init -q "$SEED_R8"
git -C "$SEED_R8" remote add origin "$WR_TARGET"
git -C "$SEED_R8" fetch -q origin fix/4152
git -C "$SEED_R8" branch fix/4152 "$_r8_head"
git -C "$SEED_R8" worktree add -q "$R8_WT" fix/4152
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r8g.out" 2>&1; _r8rc=$?
if [ "$(spawns_for prd-4152gdir)" = 0 ] && [ "$_r8rc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && saved_ref_reads_ok "$WR_GITLOG" 0 "$R8_WT" \
   && ! grep -qE 'REGENERATION REQUIRED|RETIRED' "$TMP/r8g.out" 2>/dev/null \
   && grep -qiE 'identity|checkout|gitdir|diverged|HEAD' "$TMP/r8g.out" 2>/dev/null; then
  ok "R8a a changed linked Git directory with the same origin, branch and commit is refused before any read, offer or retirement"
else
  bad "R8a changed linked Git directory mishandled (rc=$_r8rc spawns=$(spawns_for prd-4152gdir) retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8g.out" | tr '\n' ' '))"
fi
git -C "$SEED_R8" worktree remove --force "$R8_WT" >/dev/null 2>&1 || rm -rf "$R8_WT"
mv "$TMP/wt/prd-4152gdir.orig" "$R8_WT"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r8g-restored.out" 2>&1; _r8grc=$?
if [ "$(spawns_for prd-4152gdir)" = 1 ] && [ "$_r8grc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152gdir)")" = "$(phys_path "$R8_WT")" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$R8_WT" "$WR_TARGET"; then
  ok "R8b restoring the original linked Git directory recovers exactly one physical read and offer"
else
  bad "R8b restored linked Git directory mishandled (rc=$_r8grc spawns=$(spawns_for prd-4152gdir) spawn_wt='$(spawn_worktree_for prd-4152gdir)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8g-restored.out" | tr '\n' ' '))"
fi

reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
R8D_WT="$TMP/wt/prd-4152div"
mkwt_origin "$R8D_WT" fix/4152 "$WR_TARGET"
git -C "$R8D_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m div-initial
_r8d_head="$(git -C "$R8D_WT" rev-parse HEAD)"
mkbrief_keyed "$TMP/briefs/prd-4152div.txt"
_r8d="$(mk_real_order prd-4152div "$R8D_WT" "$TMP/briefs/prd-4152div.txt")"
cp "$_r8d" "$BG/prd-4152div.started"
touch -t 202601010000 "$BG/prd-4152div.started"
_r8d_tree="$(git -C "$R8D_WT" rev-parse 'HEAD^{tree}')"
_r8d_alt="$(printf 'divergent\n' | git -C "$R8D_WT" -c user.email=t@t -c user.name=t commit-tree "$_r8d_tree")"
git -C "$R8D_WT" reset -q --hard "$_r8d_alt"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r8d.out" 2>&1; _r8drc=$?
if [ "$(spawns_for prd-4152div)" = 0 ] && [ "$_r8drc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && saved_ref_reads_ok "$WR_GITLOG" 0 "$R8D_WT" \
   && ! grep -qE 'REGENERATION REQUIRED|RETIRED' "$TMP/r8d.out" 2>/dev/null \
   && grep -qiE 'identity|checkout|diverged|HEAD' "$TMP/r8d.out" 2>/dev/null; then
  ok "R8c independently divergent history on the same checkout, origin and branch is refused before any read, offer or retirement"
else
  bad "R8c divergent history mishandled (rc=$_r8drc spawns=$(spawns_for prd-4152div) retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8d.out" | tr '\n' ' '))"
fi
git -C "$R8D_WT" reset -q --hard "$_r8d_head"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r8d-restored.out" 2>&1; _r8dokrc=$?
if [ "$(spawns_for prd-4152div)" = 1 ] && [ "$_r8dokrc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152div)")" = "$(phys_path "$R8D_WT")" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$R8D_WT" "$WR_TARGET"; then
  ok "R8d restoring the recorded history recovers exactly one physical read and offer"
else
  bad "R8d restored history mishandled (rc=$_r8dokrc spawns=$(spawns_for prd-4152div) spawn_wt='$(spawn_worktree_for prd-4152div)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8d-restored.out" | tr '\n' ' '))"
fi

# R8origin: the SAME checkout, branch and commit with only its origin URL changed to the peer is
# refused before any saved-work read, offer, stale classification or retirement; restoring the
# original URL on the same order recovers exactly one target read and one physical offer.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
R8REP="$TMP/wt/prd-4152rep"
mkwt_origin "$R8REP" fix/4152 "$WR_TARGET"
git -C "$R8REP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m target-initial
mkbrief_keyed "$TMP/briefs/prd-4152rep.txt"
_rrep="$(mk_real_order prd-4152rep "$R8REP" "$TMP/briefs/prd-4152rep.txt")"
cp "$_rrep" "$BG/prd-4152rep.started"
touch -t 202601010000 "$BG/prd-4152rep.started"
_rrep_head="$(git -C "$R8REP" rev-parse HEAD)"
_rrep_gd="$(git -C "$R8REP" rev-parse --absolute-git-dir)"
_rrep_root="$(phys_path "$R8REP")"
_rrep_branch="$(git -C "$R8REP" symbolic-ref -q HEAD)"
git -C "$R8REP" remote set-url origin "$WR_PEER"
_rrep_setup_ok=1
[ -n "$_rrep_root" ] && [ "$(phys_path "$R8REP")" = "$_rrep_root" ] || _rrep_setup_ok=0
[ -n "$_rrep_gd" ] && [ "$(git -C "$R8REP" rev-parse --absolute-git-dir)" = "$_rrep_gd" ] || _rrep_setup_ok=0
[ "$_rrep_branch" = "refs/heads/fix/4152" ] && [ "$(git -C "$R8REP" symbolic-ref -q HEAD)" = "$_rrep_branch" ] || _rrep_setup_ok=0
[ -n "$_rrep_head" ] && [ "$(git -C "$R8REP" rev-parse HEAD)" = "$_rrep_head" ] || _rrep_setup_ok=0
[ "$(git -C "$R8REP" config --get remote.origin.url)" = "$WR_PEER" ] || _rrep_setup_ok=0
if [ "$_rrep_setup_ok" = 1 ]; then
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r8.out" 2>&1; _r8orc=$?
  if [ "$(spawns_for prd-4152rep)" = 0 ] && [ "$_r8orc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && saved_ref_reads_ok "$WR_GITLOG" 0 "$R8REP"; then
    ok "R8origin a same-branch peer origin on the same checkout identity is refused before any read, offer, stale classification or retirement"
  else
    bad "R8origin changed repository identity mishandled (rc=$_r8orc spawns=$(spawns_for prd-4152rep) retired='$(record_field retired)' stale='$(record_field stale_briefs)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8.out" | tr '\n' ' '))"
  fi
  git -C "$R8REP" remote set-url origin "$WR_TARGET"
  _rrep_restore_ok=1
  [ "$(phys_path "$R8REP")" = "$_rrep_root" ] || _rrep_restore_ok=0
  [ "$(git -C "$R8REP" rev-parse --absolute-git-dir)" = "$_rrep_gd" ] || _rrep_restore_ok=0
  [ "$(git -C "$R8REP" symbolic-ref -q HEAD)" = "$_rrep_branch" ] || _rrep_restore_ok=0
  [ "$(git -C "$R8REP" rev-parse HEAD)" = "$_rrep_head" ] || _rrep_restore_ok=0
  [ "$(git -C "$R8REP" config --get remote.origin.url)" = "$WR_TARGET" ] || _rrep_restore_ok=0
  if [ "$_rrep_restore_ok" = 1 ]; then
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r8-restored.out" 2>&1; _r8okrc=$?
    if [ "$(spawns_for prd-4152rep)" = 1 ] && [ "$_r8okrc" = 0 ] \
       && [ "$(phys_path "$(spawn_worktree_for prd-4152rep)")" = "$(phys_path "$R8REP")" ] \
       && saved_ref_reads_ok "$WR_GITLOG" 1 "$R8REP" "$WR_TARGET" \
       && [ "$(record_field retired)" = 0 ]; then
      ok "R8origin restoring the original origin URL on the same order yields one target read and one physical offer with no retirement"
    else
      bad "R8origin restored origin mishandled (rc=$_r8okrc spawns=$(spawns_for prd-4152rep) spawn_wt='$(spawn_worktree_for prd-4152rep)' retired='$(record_field retired)' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r8-restored.out" | tr '\n' ' '))"
    fi
  else
    bad "R8origin could not restore the original origin URL on the same checkout"
  fi
else
  bad "R8origin setup failed before refill (checkout identity or changed origin did not hold)"
fi

# R9: ordinary branch progress (new commits on the intended branch) is preserved.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
mkwt_origin "$TMP/wt/prd-4152pg" fix/4152 "$WR_TARGET"
_pg_expect="$(phys_path "$TMP/wt/prd-4152pg")"
mkbrief_keyed "$TMP/briefs/prd-4152pg.txt"
_rpg="$(mk_real_order prd-4152pg "$TMP/wt/prd-4152pg" "$TMP/briefs/prd-4152pg.txt")"
cp "$_rpg" "$BG/prd-4152pg.started"
git -C "$TMP/wt/prd-4152pg" -c user.email=t@t -c user.name=t commit -q --allow-empty -m progress
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r9.out" 2>&1; _r9rc=$?
if [ "$(spawns_for prd-4152pg)" = 1 ] && [ "$_r9rc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152pg)")" = "$_pg_expect" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$TMP/wt/prd-4152pg" "$WR_TARGET"; then
  ok "R9 ordinary progress on the intended branch (recorded HEAD is an ancestor) still re-offers to the physical target"
else
  bad "R9 ordinary branch progress blocked (rc=$_r9rc spawns=$(spawns_for prd-4152pg) spawn_wt='$(spawn_worktree_for prd-4152pg)' expected='$_pg_expect' ls='$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')' out=$(head -3 "$TMP/r9.out" | tr '\n' ' '))"
fi

# ── (r5) EFFECTIVE FETCH TARGET: FIRST URL + LOCAL REWRITE AGREE ACROSS WRITER AND RETRY ─────
# The writer and the re-offer reader must agree on what `git fetch`/`git ls-remote` actually contact:
# the FIRST remote.origin.url value with url.<base>.insteadOf applied. Re-read options and ages.
echo "-- (r5) effective fetch destination across recorded order and retry (both ages)"
WR_EXTRA="$WR_ROOT/extra.git"; git init -q --bare "$WR_EXTRA" 2>/dev/null || true
wr_add_ref "$WR_EXTRA" issue-4152-extra
wr_set_origin_urls() { # <wt> <url>...
  local _wt="$1" _u; shift
  git -C "$_wt" config --unset-all remote.origin.url 2>/dev/null || true
  for _u in "$@"; do git -C "$_wt" config --add remote.origin.url "$_u"; done
}
use_real_order() { # <template_started_file> <new_name>
  sed "s|^name=.*|name=$2|" "$1" > "$BG/$2.started"
}
mkbrief_keyed "$WR_ROOT/r5-brief.txt"
R5_TARGET_WT="$WR_ROOT/r5-target-wt"; mkwt_origin "$R5_TARGET_WT" fix/4152 "$WR_TARGET"
R5_TARGET_ORD="$(mk_real_order "prd-4152-r5target" "$R5_TARGET_WT" "$WR_ROOT/r5-brief.txt")"
cp "$R5_TARGET_WT/.git/config" "$WR_ROOT/r5-target.config.orig"
r5_reset_target_wt() {
  cp "$WR_ROOT/r5-target.config.orig" "$R5_TARGET_WT/.git/config"
  rm -f "$R5_TARGET_WT/.git/config.worktree" "$R5_TARGET_WT/.git/remotes/origin" "$R5_TARGET_WT/.git/branches/origin"
}
R5_MULTI_WT="$WR_ROOT/r5-multi-wt"; mkwt_origin "$R5_MULTI_WT" fix/4152 "$WR_TARGET"
git -C "$R5_MULTI_WT" config --add remote.origin.url "$WR_EXTRA"
R5_MULTI_ORD="$(mk_real_order "prd-4152-r5multi" "$R5_MULTI_WT" "$WR_ROOT/r5-brief.txt")"
cp "$R5_MULTI_WT/.git/config" "$WR_ROOT/r5-multi.config.orig"
r5_reset_multi_wt() {
  cp "$WR_ROOT/r5-multi.config.orig" "$R5_MULTI_WT/.git/config"
  rm -f "$R5_MULTI_WT/.git/config.worktree" "$R5_MULTI_WT/.git/remotes/origin" "$R5_MULTI_WT/.git/branches/origin"
}
R5_NONE_WT="$WR_ROOT/r5-none-wt"; mkwt "$R5_NONE_WT" fix/4152
R5_NONE_ORD="$(mk_real_order "prd-4152-r5none" "$R5_NONE_WT" "$WR_ROOT/r5-brief.txt")"
cp "$R5_NONE_WT/.git/config" "$WR_ROOT/r5-none.config.orig"
r5_reset_none_wt() {
  cp "$WR_ROOT/r5-none.config.orig" "$R5_NONE_WT/.git/config"
  rm -f "$R5_NONE_WT/.git/config.worktree" "$R5_NONE_WT/.git/remotes/origin" "$R5_NONE_WT/.git/branches/origin"
}
for _fage in ordinary expired; do
  # (f1) single destination changed, then restored: refusal without read/offer/stale/retire, then offer.
  reset; r5_reset_target_wt
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  _fwt="$R5_TARGET_WT"
  use_real_order "$R5_TARGET_ORD" "prd-4152f1-$_fage"
  [ "$_fage" = expired ] && touch -t 202601010000 "$BG/prd-4152f1-$_fage.started"
  git -C "$_fwt" remote set-url origin "$WR_PEER"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f1-$_fage.out" 2>&1; _f1rc=$?
  if [ "$(spawns_for "prd-4152f1-$_fage")" = 0 ] && [ "$_f1rc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && fetch_reads_ok "$WR_GITLOG" 0 "$_fwt" "$WR_TARGET"; then
    ok "R5f1/$_fage changed single destination: no read, offer, stale classification or retirement"
  else
    bad "R5f1/$_fage changed single destination mishandled (rc=$_f1rc spawns=$(spawns_for "prd-4152f1-$_fage") retired=$(record_field retired) stale=$(record_field stale_briefs) reads=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi
  git -C "$_fwt" remote set-url origin "$WR_TARGET"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f1r-$_fage.out" 2>&1; _f1rrc=$?
  if [ "$(spawns_for "prd-4152f1-$_fage")" = 1 ] && [ "$_f1rrc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152f1-$_fage")")" = "$(phys_path "$_fwt")" ] \
     && [ "$(record_field retired)" = 0 ] && fetch_reads_ok "$WR_GITLOG" 1 "$_fwt" "$WR_TARGET"; then
    ok "R5f1/$_fage restoring the original destination resumes one target read and one offer"
  else
    bad "R5f1/$_fage restored destination mishandled (rc=$_f1rrc spawns=$(spawns_for "prd-4152f1-$_fage") spawn_wt='$(spawn_worktree_for "prd-4152f1-$_fage")' expected='$(phys_path "$_fwt")' retired=$(record_field retired) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi

  # (f2) first address changed while a later address stays the same: fetch target changed -> refuse.
  reset; r5_reset_multi_wt
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  _fwt="$R5_MULTI_WT"
  use_real_order "$R5_MULTI_ORD" "prd-4152f2-$_fage"
  [ "$_fage" = expired ] && touch -t 202601010000 "$BG/prd-4152f2-$_fage.started"
  wr_set_origin_urls "$_fwt" "$WR_PEER" "$WR_EXTRA"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f2-$_fage.out" 2>&1; _f2rc=$?
  if [ "$(spawns_for "prd-4152f2-$_fage")" = 0 ] && [ "$_f2rc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && fetch_reads_ok "$WR_GITLOG" 0 "$_fwt" "$WR_TARGET"; then
    ok "R5f2/$_fage first address changed, last unchanged: no read, offer, stale classification or retirement"
  else
    bad "R5f2/$_fage first-address change mishandled (rc=$_f2rc spawns=$(spawns_for "prd-4152f2-$_fage") retired=$(record_field retired) stale=$(record_field stale_briefs) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi
  wr_set_origin_urls "$_fwt" "$WR_TARGET" "$WR_EXTRA"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f2r-$_fage.out" 2>&1; _f2rrc=$?
  if [ "$(spawns_for "prd-4152f2-$_fage")" = 1 ] && [ "$_f2rrc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152f2-$_fage")")" = "$(phys_path "$_fwt")" ] \
     && [ "$(record_field retired)" = 0 ] && fetch_reads_ok "$WR_GITLOG" 1 "$_fwt" "$WR_TARGET"; then
    ok "R5f2/$_fage restoring the first address resumes one target read and one offer"
  else
    bad "R5f2/$_fage restored first address mishandled (rc=$_f2rrc spawns=$(spawns_for "prd-4152f2-$_fage") spawn_wt='$(spawn_worktree_for "prd-4152f2-$_fage")' expected='$(phys_path "$_fwt")' retired=$(record_field retired) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi

  # (f3) only a secondary address changed: effective fetch target unchanged -> offer stays eligible.
  reset; r5_reset_multi_wt
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  _fwt="$R5_MULTI_WT"
  use_real_order "$R5_MULTI_ORD" "prd-4152f3-$_fage"
  [ "$_fage" = expired ] && touch -t 202601010000 "$BG/prd-4152f3-$_fage.started"
  wr_set_origin_urls "$_fwt" "$WR_TARGET" "$WR_PEER"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f3-$_fage.out" 2>&1; _f3rc=$?
  if [ "$(spawns_for "prd-4152f3-$_fage")" = 1 ] && [ "$_f3rc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152f3-$_fage")")" = "$(phys_path "$_fwt")" ] \
     && [ "$(record_field retired)" = 0 ] && fetch_reads_ok "$WR_GITLOG" 1 "$_fwt" "$WR_TARGET"; then
    ok "R5f3/$_fage only a secondary address changed: effective target unchanged, one target read and one offer"
  else
    bad "R5f3/$_fage secondary-address-only change suppressed the offer (rc=$_f3rc spawns=$(spawns_for "prd-4152f3-$_fage") spawn_wt='$(spawn_worktree_for "prd-4152f3-$_fage")' expected='$(phys_path "$_fwt")' retired=$(record_field retired) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi

  # (f4) only local URL rewriting changed: raw address intact, fetch target changed -> refuse; restore -> offer.
  reset; r5_reset_target_wt
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  _fwt="$R5_TARGET_WT"
  use_real_order "$R5_TARGET_ORD" "prd-4152f4-$_fage"
  [ "$_fage" = expired ] && touch -t 202601010000 "$BG/prd-4152f4-$_fage.started"
  git -C "$_fwt" config "url.$WR_PEER.insteadOf" "$WR_TARGET"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f4-$_fage.out" 2>&1; _f4rc=$?
  if [ "$(spawns_for "prd-4152f4-$_fage")" = 0 ] && [ "$_f4rc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && fetch_reads_ok "$WR_GITLOG" 0 "$_fwt" "$WR_TARGET"; then
    ok "R5f4/$_fage local URL rewrite changed the fetch destination: no read, offer, stale classification or retirement"
  else
    bad "R5f4/$_fage local rewrite change mishandled (rc=$_f4rc spawns=$(spawns_for "prd-4152f4-$_fage") retired=$(record_field retired) stale=$(record_field stale_briefs) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi
  git -C "$_fwt" config --unset-all "url.$WR_PEER.insteadOf"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5f4r-$_fage.out" 2>&1; _f4rrc=$?
  if [ "$(spawns_for "prd-4152f4-$_fage")" = 1 ] && [ "$_f4rrc" = 0 ] \
     && [ "$(phys_path "$(spawn_worktree_for "prd-4152f4-$_fage")")" = "$(phys_path "$_fwt")" ] \
     && [ "$(record_field retired)" = 0 ] && fetch_reads_ok "$WR_GITLOG" 1 "$_fwt" "$WR_TARGET"; then
    ok "R5f4/$_fage removing the rewrite restores the original fetch target: one target read and one offer"
  else
    bad "R5f4/$_fage restored rewrite mishandled (rc=$_f4rrc spawns=$(spawns_for "prd-4152f4-$_fage") spawn_wt='$(spawn_worktree_for "prd-4152f4-$_fage")' expected='$(phys_path "$_fwt")' retired=$(record_field retired) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')])"
  fi
done

# R5g: a destination change immediately AFTER a real retry read, before its result is acted upon,
# must yield one target read with no offer, stale classification or retirement; restoring the
# destination yields the age-appropriate outcome for admissible and contradictory briefs.
for _gmode in admissible contradictory; do
  for _gage in ordinary expired; do
    reset; r5_reset_target_wt
    wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
    wr_add_ref "$WR_PEER" issue-4152-peer
    if [ "$_gmode" = contradictory ]; then wr_add_ref "$WR_TARGET" issue-4152-target; fi
    _gname="prd-4152late-$_gmode-$_gage"
    _gwt="$R5_TARGET_WT"
    _gwt_phys="$(phys_path "$_gwt")"
    use_real_order "$R5_TARGET_ORD" "$_gname"
    [ "$_gage" = expired ] && touch -t 202601010000 "$BG/$_gname.started"
    _gmarker="$TMP/$_gname.latechanged"
    : > "$WR_GITLOG"; rm -f "$_gmarker"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      LATE_RETRY_ORIGIN_TO="$WR_PEER" LATE_RETRY_WT="$_gwt_phys" LATE_RETRY_MARKER="$_gmarker" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5g-$_gmode-$_gage.out" 2>&1; _grc=$?
    if [ "$(spawns_for "$_gname")" = 0 ] && [ "$_grc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && [ -f "$_gmarker" ] \
       && [ "$(git -C "$_gwt" remote get-url origin 2>/dev/null)" = "$WR_PEER" ] \
       && fetch_reads_ok "$WR_GITLOG" 1 "$_gwt" "$WR_TARGET"; then
      ok "R5g/$_gmode/$_gage a destination change immediately after the real retry read: one target read, no offer, stale classification or retirement"
    else
      bad "R5g/$_gmode/$_gage late retry destination change mishandled (rc=$_grc spawns=$(spawns_for "$_gname") retired=$(record_field retired) stale=$(record_field stale_briefs) marker=$([ -f "$_gmarker" ] && echo yes || echo no) origin=$(git -C "$_gwt" remote get-url origin 2>/dev/null) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5g-$_gmode-$_gage.out" | tr '\n' ' '))"
    fi
    git -C "$_gwt" remote set-url origin "$WR_TARGET"
    : > "$WR_GITLOG"; rm -f "$_gmarker"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5g-$_gmode-$_gage-restored.out" 2>&1; _grestore_rc=$?
    if [ "$_gmode" = admissible ]; then
      if [ "$(spawns_for "$_gname")" = 1 ] && [ "$_grestore_rc" = 0 ] \
         && [ "$(phys_path "$(spawn_worktree_for "$_gname")")" = "$_gwt_phys" ] \
         && [ "$(record_field retired)" = 0 ] \
         && fetch_reads_ok "$WR_GITLOG" 1 "$_gwt" "$WR_TARGET"; then
        ok "R5g/$_gmode/$_gage restoring the destination re-offers to the physical target with one target read"
      else
        bad "R5g/$_gmode/$_gage restored admissible outcome mishandled (rc=$_grestore_rc spawns=$(spawns_for "$_gname") spawn_wt='$(spawn_worktree_for "$_gname")' expected='$_gwt_phys' retired=$(record_field retired) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5g-$_gmode-$_gage-restored.out" | tr '\n' ' '))"
      fi
    elif [ "$_gage" = ordinary ]; then
      if [ "$(spawns_for "$_gname")" = 0 ] && [ "$(record_field stale_briefs)" = 1 ] \
         && [ "$(record_field retired)" = 0 ] \
         && fetch_reads_ok "$WR_GITLOG" 1 "$_gwt" "$WR_TARGET" \
         && grep -q 'REGENERATION REQUIRED' "$TMP/r5g-$_gmode-$_gage-restored.out" 2>/dev/null; then
        ok "R5g/$_gmode/$_gage restoring the destination grades the contradictory brief stale without retirement at the ordinary age"
      else
        bad "R5g/$_gmode/$_gage restored ordinary contradictory outcome mishandled (rc=$_grestore_rc spawns=$(spawns_for "$_gname") stale=$(record_field stale_briefs) retired=$(record_field retired) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5g-$_gmode-$_gage-restored.out" | tr '\n' ' '))"
      fi
    else
      if [ "$(spawns_for "$_gname")" = 0 ] && [ "$(record_field retired)" = 1 ] \
         && [ "$(awk -F'\t' -v n="$_gname" '$2==n { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null)" = "brief-refused" ] \
         && fetch_reads_ok "$WR_GITLOG" 1 "$_gwt" "$WR_TARGET" \
         && grep -qE 'REGENERATION REQUIRED|RETIRED' "$TMP/r5g-$_gmode-$_gage-restored.out" 2>/dev/null; then
        ok "R5g/$_gmode/$_gage restoring the destination retires the expired contradictory brief as brief-refused"
      else
        bad "R5g/$_gmode/$_gage restored expired contradictory outcome mishandled (rc=$_grestore_rc spawns=$(spawns_for "$_gname") retired=$(record_field retired) why=$(awk -F'\t' -v n="$_gname" '$2==n { print $3 }' "$ST/worker-supply-retired.tsv" 2>/dev/null) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5g-$_gmode-$_gage-restored.out" | tr '\n' ' '))"
      fi
    fi
  done
done

# R5h: an order recorded with no configured origin (origin_hash=none) keeps that stable local
# state: adding an origin is refused before grading, removing it restores the offer. A local read or
# hash failure is an explicit refusal, never absence.
for _hcase in noorigin readfail hashfail; do
  reset
  wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
  wr_add_ref "$WR_PEER" issue-4152-peer
  _hwt="$TMP/wt/prd-4152h-$_hcase"; mkwt "$_hwt" fix/4152
  if [ "$_hcase" != noorigin ]; then git -C "$_hwt" remote add origin "$WR_TARGET"; fi
  mkbrief_keyed "$TMP/briefs/prd-4152h-$_hcase.txt"
  _ho="$(mk_real_order "prd-4152h-$_hcase" "$_hwt" "$TMP/briefs/prd-4152h-$_hcase.txt")"
  cp "$_ho" "$BG/prd-4152h-$_hcase.started"
  if [ "$_hcase" = noorigin ]; then
    git -C "$_hwt" remote add origin "$WR_TARGET"
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5h-add.out" 2>&1; _hadd_rc=$?
    if [ "$(spawns_for "prd-4152h-$_hcase")" = 0 ] && [ "$_hadd_rc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && [ "$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$WR_GITLOG")" = 0 ] \
       && grep -qiE 'different repository destination' "$TMP/r5h-add.out" 2>/dev/null; then
      ok "R5h/noorigin adding an origin to a no-origin order is refused before grading, with no offer, stale classification or retirement"
    else
      bad "R5h/noorigin added origin mishandled (rc=$_hadd_rc spawns=$(spawns_for "prd-4152h-$_hcase") retired=$(record_field retired) stale=$(record_field stale_briefs) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5h-add.out" | tr '\n' ' '))"
    fi
    git -C "$_hwt" remote remove origin
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5h-restored.out" 2>&1; _hres_rc=$?
    if [ "$(spawns_for "prd-4152h-$_hcase")" = 1 ] && [ "$_hres_rc" = 0 ] \
       && [ "$(phys_path "$(spawn_worktree_for "prd-4152h-$_hcase")")" = "$(phys_path "$_hwt")" ] \
       && [ "$(record_field retired)" = 0 ] \
       && [ "$(awk -F'\t' -v t="$WR_TARGET" -v p="$WR_PEER" '$1=="GIT_LS_READ" && ($3==t || $3==p) {n++} END{print n+0}' "$WR_GITLOG")" = 0 ]; then
      ok "R5h/noorigin removing the added origin restores the legitimate no-origin offer"
    else
      bad "R5h/noorigin restored offer mishandled (rc=$_hres_rc spawns=$(spawns_for "prd-4152h-$_hcase") spawn_wt='$(spawn_worktree_for "prd-4152h-$_hcase")' retired=$(record_field retired) ls=[$(wr_ls_remote_phys "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5h-restored.out" | tr '\n' ' '))"
    fi
  elif [ "$_hcase" = readfail ]; then
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      WR_FAIL_ORIGIN_READ_WT="$_hwt" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5h-readfail.out" 2>&1; _hrf_rc=$?
    if [ "$(spawns_for "prd-4152h-$_hcase")" = 0 ] && [ "$_hrf_rc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && [ "$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$WR_GITLOG")" = 0 ] \
       && grep -qiE 'repository destination.*unreadable' "$TMP/r5h-readfail.out" 2>/dev/null \
       && ! grep -qi 'different repository destination' "$TMP/r5h-readfail.out" 2>/dev/null; then
      ok "R5h/readfail a local origin read failure stops retry before grading with an unreadable-destination diagnosis and no offer or retirement"
    else
      bad "R5h/readfail origin read failure mishandled (rc=$_hrf_rc spawns=$(spawns_for "prd-4152h-$_hcase") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5h-readfail.out" | tr '\n' ' '))"
    fi
  else
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      PYTHONPATH="$WR_GITBIN/hashguard" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5h-hashfail.out" 2>&1; _hhf_rc=$?
    if [ "$(spawns_for "prd-4152h-$_hcase")" = 0 ] && [ "$_hhf_rc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && [ "$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$WR_GITLOG")" = 0 ] \
       && grep -qiE 'repository destination.*unreadable' "$TMP/r5h-hashfail.out" 2>/dev/null \
       && ! grep -qi 'different repository destination' "$TMP/r5h-hashfail.out" 2>/dev/null; then
      ok "R5h/hashfail a local origin hash failure stops retry before grading with an unreadable-destination diagnosis and no offer or retirement"
    else
      bad "R5h/hashfail origin hash failure mishandled (rc=$_hhf_rc spawns=$(spawns_for "prd-4152h-$_hcase") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5h-hashfail.out" | tr '\n' ' '))"
    fi
  fi
done

# A local read failure on a no-origin order must be refused as unreadable, never re-offered as `none`.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
_hwt0="$TMP/wt/prd-4152h-readfail-none"; mkwt "$_hwt0" fix/4152
mkbrief_keyed "$TMP/briefs/prd-4152h-readfail-none.txt"
_ho0="$(mk_real_order "prd-4152h-readfail-none" "$_hwt0" "$TMP/briefs/prd-4152h-readfail-none.txt")"
cp "$_ho0" "$BG/prd-4152h-readfail-none.started"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  WR_FAIL_ORIGIN_READ_WT="$_hwt0" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5h-readfail-none.out" 2>&1; _hrfn_rc=$?
if [ "$(spawns_for "prd-4152h-readfail-none")" = 0 ] && [ "$_hrfn_rc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && [ "$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$WR_GITLOG")" = 0 ] \
   && grep -qiE 'repository destination.*unreadable' "$TMP/r5h-readfail-none.out" 2>/dev/null \
   && ! grep -qi 'different repository destination' "$TMP/r5h-readfail-none.out" 2>/dev/null; then
  ok "R5h/readfail-none a local origin read failure on a no-origin order is refused (not re-offered) with an unreadable-destination diagnosis and no offer or retirement"
else
  bad "R5h/readfail-none origin read failure mishandled (rc=$_hrfn_rc spawns=$(spawns_for "prd-4152h-readfail-none") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5h-readfail-none.out" | tr '\n' ' '))"
fi

# R5i: the retry's own origin hash is exact for an address with spaces and non-ASCII characters and
# never passes that address as an argv value to the hash helper.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
ODD_WR_ORIGIN="$WR_ROOT/target with space-ñ.git"; ln -sfn "$WR_TARGET" "$ODD_WR_ORIGIN"
_owe="$TMP/wt/prd-4152odd"
mkwt_origin "$_owe" fix/4152 "$ODD_WR_ORIGIN"
mkbrief_keyed "$TMP/briefs/prd-4152odd.txt"
mkorder prd-4152odd "$_owe" fix/4152 "$TMP/briefs/prd-4152odd.txt" 2400 "2026-10-27 01:00:00"
_odd_digest="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$ODD_WR_ORIGIN")"
printf 'origin_hash=%s\n' "$_odd_digest" >> "$BG/prd-4152odd.started"
: > "$WR_GITLOG"; : > "$TMP/wr-py-args.log"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  WR_ORIGIN_MARKER="$ODD_WR_ORIGIN" WR_ORIGIN_LEAK="$TMP/wr-py-args.log" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5i.out" 2>&1; _r5i_rc=$?
if [ "$(spawns_for prd-4152odd)" = 1 ] && [ "$_r5i_rc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for prd-4152odd)")" = "$(phys_path "$_owe")" ] \
   && [ "$(record_field retired)" = 0 ] && [ ! -s "$TMP/wr-py-args.log" ] \
   && saved_ref_reads_ok "$WR_GITLOG" 1 "$_owe" "$ODD_WR_ORIGIN"; then
  ok "R5i an origin with spaces and non-ASCII characters hashes its exact address on stdin for retry and passes no raw address as an argument"
else
  bad "R5i exact retry origin hash mishandled (rc=$_r5i_rc spawns=$(spawns_for prd-4152odd) spawn_wt='$(spawn_worktree_for prd-4152odd)' retired=$(record_field retired) args=$([ -s "$TMP/wr-py-args.log" ] && echo leaked || echo none) dest=[$(wr_ls_remote_dest "$WR_GITLOG" | tr '\n' ' ')] out=$(head -3 "$TMP/r5i.out" | tr '\n' ' '))"
fi

# R5j (#4152): the retry's origin identity is isolated from a global $HOME/.gitconfig (a global
# `[remote "origin"] url` must neither override the local origin nor fabricate one), and an empty
# `url =` refuses as empty-origin (never hashed).
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_gwt="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-gcfg"
mkdir -p "$WR_ROOT/home"
printf '[remote "origin"]\n\turl = %s\n' "$WR_PEER" > "$WR_ROOT/home/.gitconfig"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  HOME="$WR_ROOT/home" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-gcfg.out" 2>&1; _r5jrc=$?
if [ "$(spawns_for "prd-4152j-gcfg")" = 1 ] && [ "$_r5jrc" = 0 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for "prd-4152j-gcfg")")" = "$(phys_path "$_gwt")" ]; then
  ok "R5j/gcfg a global \$HOME/.gitconfig origin does not override the retry's local origin (isolated origin identity)"
else
  bad "R5j/gcfg global origin leaked into the retry (rc=$_r5jrc spawns=$(spawns_for "prd-4152j-gcfg") spawn_wt='$(spawn_worktree_for "prd-4152j-gcfg")' expected='$(phys_path "$_gwt")' retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-gcfg.out" | tr '\n' ' '))"
fi
rm -f "$WR_ROOT/home/.gitconfig"

# (gcfg-none) a global $HOME/.gitconfig must NOT fabricate an origin for a no-origin (`none`) order.
reset; r5_reset_none_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_gnwt="$R5_NONE_WT"
use_real_order "$R5_NONE_ORD" "prd-4152j-gcfg-none"
mkdir -p "$WR_ROOT/home"
printf '[remote "origin"]\n\turl = %s\n' "$WR_PEER" > "$WR_ROOT/home/.gitconfig"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  HOME="$WR_ROOT/home" REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-gcfg-none.out" 2>&1; _r5jgnrc=$?
if [ "$(spawns_for "prd-4152j-gcfg-none")" = 1 ] && [ "$_r5jgnrc" = 0 ] \
   && [ "$(phys_path "$(spawn_worktree_for "prd-4152j-gcfg-none")")" = "$(phys_path "$_gnwt")" ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ]; then
  ok "R5j/gcfg-none a global \$HOME/.gitconfig does not fabricate an origin for a none order (re-offers the physical target)"
else
  bad "R5j/gcfg-none global origin fabricated for a none order (rc=$_r5jgnrc spawns=$(spawns_for "prd-4152j-gcfg-none") spawn_wt='$(spawn_worktree_for "prd-4152j-gcfg-none")' expected='$(phys_path "$_gnwt")' retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-gcfg-none.out" | tr '\n' ' '))"
fi
rm -f "$WR_ROOT/home/.gitconfig"

reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_ewt="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-empty"
git -C "$_ewt" config remote.origin.url ''
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-empty.out" 2>&1; _r5jerc=$?
if [ "$(spawns_for "prd-4152j-empty")" = 0 ] && [ "$_r5jerc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qi 'empty-origin' "$TMP/r5j-empty.out" 2>/dev/null; then
  ok "R5j/empty an empty remote.origin.url refuses the retry as unreadable (empty-origin), never hashed"
else
  bad "R5j/empty empty origin mishandled (rc=$_r5jerc spawns=$(spawns_for "prd-4152j-empty") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-empty.out" | tr '\n' ' '))"
fi

# (empty-reset) a trailing empty `url =` reset after the target refuses as empty-origin (never hashed).
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_erwt="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-empty-reset"
git -C "$_erwt" config --add remote.origin.url ''
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-empty-reset.out" 2>&1; _r5jerrrc=$?
if [ "$(spawns_for "prd-4152j-empty-reset")" = 0 ] && [ "$_r5jerrrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qi 'empty-origin' "$TMP/r5j-empty-reset.out" 2>/dev/null; then
  ok "R5j/empty-reset a trailing empty url = reset after the target refuses the retry as unreadable (empty-origin), never hashing the earlier URL"
else
  bad "R5j/empty-reset trailing empty url reset mishandled (rc=$_r5jerrrc spawns=$(spawns_for "prd-4152j-empty-reset") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-empty-reset.out" | tr '\n' ' '))"
fi

# (empty-ws) a whitespace-only `url = "   "` refuses as empty-origin (never hashed).
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_wswt="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-empty-ws"
git -C "$_wswt" config remote.origin.url '   '
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-empty-ws.out" 2>&1; _r5jewsrc=$?
if [ "$(spawns_for "prd-4152j-empty-ws")" = 0 ] && [ "$_r5jewsrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qi 'empty-origin' "$TMP/r5j-empty-ws.out" 2>/dev/null; then
  ok "R5j/empty-ws a whitespace-only remote.origin.url refuses the retry as unreadable (empty-origin), never hashed"
else
  bad "R5j/empty-ws whitespace-only origin mishandled (rc=$_r5jewsrc spawns=$(spawns_for "prd-4152j-empty-ws") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-empty-ws.out" | tr '\n' ' '))"
fi

# R5j/cfg-sources (#4152): a valid [include] and a valid config.worktree resolve the origin on retry,
# while a broken [include] and a broken config.worktree refuse as origin-read (never none).
# valid [include]
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
_ivw="$R5_TARGET_WT"
_ivo="$R5_TARGET_ORD"
git -C "$_ivw" remote remove origin
printf '[remote "origin"]\n\turl = %s\n' "$WR_TARGET" > "$TMP/r5j-valid-include.cfg"
git -C "$_ivw" config --add include.path "$TMP/r5j-valid-include.cfg"
use_real_order "$_ivo" "prd-4152j-inc-valid"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-inc-valid.out" 2>&1; _r5jivrc=$?
rm -f "$TMP/r5j-valid-include.cfg"
if [ "$(spawns_for "prd-4152j-inc-valid")" = 1 ] && [ "$_r5jivrc" = 0 ] \
   && grep -qE '^origin_hash=[0-9a-f]{64}$' "$_ivo" \
   && [ "$(phys_path "$(spawn_worktree_for "prd-4152j-inc-valid")")" = "$(phys_path "$_ivw")" ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ]; then
  ok "R5j/cfg-sources a valid [include] supplying the origin still resolves and re-offers"
else
  bad "R5j/cfg-sources valid include mishandled (rc=$_r5jivrc spawns=$(spawns_for "prd-4152j-inc-valid") spawn_wt='$(spawn_worktree_for "prd-4152j-inc-valid")' expected='$(phys_path "$_ivw")' retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-inc-valid.out" | tr '\n' ' '))"
fi

# valid config.worktree
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
_wcvw="$R5_TARGET_WT"
_wcvo="$R5_TARGET_ORD"
git -C "$_wcvw" remote remove origin
git -C "$_wcvw" config extensions.worktreeConfig true
git -C "$_wcvw" config --worktree remote.origin.url "$WR_TARGET"
use_real_order "$_wcvo" "prd-4152j-wtcfg-valid"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-wtcfg-valid.out" 2>&1; _r5jwvrc=$?
if [ "$(spawns_for "prd-4152j-wtcfg-valid")" = 1 ] && [ "$_r5jwvrc" = 0 ] \
   && grep -qE '^origin_hash=[0-9a-f]{64}$' "$_wcvo" \
   && [ "$(phys_path "$(spawn_worktree_for "prd-4152j-wtcfg-valid")")" = "$(phys_path "$_wcvw")" ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ]; then
  ok "R5j/cfg-sources a valid config.worktree supplying the origin still resolves and re-offers"
else
  bad "R5j/cfg-sources valid config.worktree mishandled (rc=$_r5jwvrc spawns=$(spawns_for "prd-4152j-wtcfg-valid") spawn_wt='$(spawn_worktree_for "prd-4152j-wtcfg-valid")' expected='$(phys_path "$_wcvw")' retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-wtcfg-valid.out" | tr '\n' ' '))"
fi

# broken [include]
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_ibw="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-inc-broken"
printf 'not valid [[[\n' > "$TMP/r5j-broken-include.cfg"
git -C "$_ibw" config --add include.path "$TMP/r5j-broken-include.cfg"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-inc-broken.out" 2>&1; _r5jibrc=$?
rm -f "$TMP/r5j-broken-include.cfg"
if [ "$(spawns_for "prd-4152j-inc-broken")" = 0 ] && [ "$_r5jibrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && ( diagnosed_unreadable_identity "$TMP/r5j-inc-broken.out" \
        || grep -qiE 'repository destination.*unreadable|origin-read' "$TMP/r5j-inc-broken.out" 2>/dev/null ); then
  ok "R5j/cfg-sources a broken [include] refuses the retry as unreadable (never none)"
else
  bad "R5j/cfg-sources broken include mishandled (rc=$_r5jibrc spawns=$(spawns_for "prd-4152j-inc-broken") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-inc-broken.out" | tr '\n' ' '))"
fi

# broken config.worktree
reset; r5_reset_target_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_bcw="$R5_TARGET_WT"
use_real_order "$R5_TARGET_ORD" "prd-4152j-wtcfg-broken"
git -C "$_bcw" config extensions.worktreeConfig true
_bcw_gd="$(git -C "$_bcw" rev-parse --absolute-git-dir 2>/dev/null)"
[ -n "$_bcw_gd" ] && [ -d "$_bcw_gd" ] && printf 'not valid [[[\n' > "$_bcw_gd/config.worktree"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-wtcfg-broken.out" 2>&1; _r5jbcrc=$?
if [ -n "$_bcw_gd" ] && [ -f "$_bcw_gd/config.worktree" ] \
   && [ "$(spawns_for "prd-4152j-wtcfg-broken")" = 0 ] && [ "$_r5jbcrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && ( diagnosed_unreadable_identity "$TMP/r5j-wtcfg-broken.out" \
        || grep -qiE 'repository destination.*unreadable|origin-read' "$TMP/r5j-wtcfg-broken.out" 2>/dev/null ); then
  ok "R5j/cfg-sources a broken config.worktree refuses the retry as unreadable (never none)"
else
  bad "R5j/cfg-sources broken config.worktree mishandled (rc=$_r5jbcrc spawns=$(spawns_for "prd-4152j-wtcfg-broken") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-wtcfg-broken.out" | tr '\n' ' '))"
fi

# R5j/legacy-remote: legacy $GIT_COMMON_DIR/remotes/origin, branches/origin, insteadOf=origin, and remote.origin.vcs must never pass as `none`
reset; r5_reset_none_wt
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
_lrwt="$R5_NONE_WT"
_lro="$R5_NONE_ORD"
_lr_gd="$(git -C "$_lrwt" rev-parse --git-common-dir 2>/dev/null)"
case "$_lr_gd" in /*) ;; *) _lr_gd="$_lrwt/$_lr_gd" ;; esac
mkdir -p "$_lr_gd/remotes" "$_lr_gd/branches"
: > "$_lr_gd/remotes/origin"
use_real_order "$_lro" "prd-4152j-legacy-remote"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-legacy-remotes.out" 2>&1; _r5jlrrc=$?
rm -f "$_lr_gd/remotes/origin"
if [ "$(spawns_for "prd-4152j-legacy-remote")" = 0 ] && [ "$_r5jlrrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qi 'origin-read' "$TMP/r5j-legacy-remotes.out" 2>/dev/null; then
  ln -s "$TMP/no-such-branch-remote" "$_lr_gd/branches/origin"
  use_real_order "$_lro" "prd-4152j-legacy-remote"
  : > "$WR_GITLOG"
  env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
    REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
    bash "$SUPPLY" refill >"$TMP/r5j-legacy-branches.out" 2>&1; _r5jlbrc=$?
  rm -f "$_lr_gd/branches/origin"
  if [ "$(spawns_for "prd-4152j-legacy-remote")" = 0 ] && [ "$_r5jlbrc" = 6 ] \
     && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
     && grep -qi 'origin-read' "$TMP/r5j-legacy-branches.out" 2>/dev/null; then
    git -C "$_lrwt" config "url.${WR_PEER}.insteadOf" origin
    use_real_order "$_lro" "prd-4152j-legacy-remote"
    : > "$WR_GITLOG"
    env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
      REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
      bash "$SUPPLY" refill >"$TMP/r5j-legacy-insteadof.out" 2>&1; _r5jlirc=$?
    git -C "$_lrwt" config --unset-all "url.${WR_PEER}.insteadOf" 2>/dev/null || true
    if [ "$(spawns_for "prd-4152j-legacy-remote")" = 0 ] && [ "$_r5jlirc" = 6 ] \
       && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
       && grep -qi 'origin-read' "$TMP/r5j-legacy-insteadof.out" 2>/dev/null; then
      git -C "$_lrwt" config remote.origin.vcs helper
      use_real_order "$_lro" "prd-4152j-legacy-remote"
      : > "$WR_GITLOG"
      env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
        REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
        bash "$SUPPLY" refill >"$TMP/r5j-legacy-vcs.out" 2>&1; _r5jlvrc=$?
      git -C "$_lrwt" config --unset-all remote.origin.vcs 2>/dev/null || true
      if [ "$(spawns_for "prd-4152j-legacy-remote")" = 0 ] && [ "$_r5jlvrc" = 6 ] \
         && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
         && grep -qi 'origin-read' "$TMP/r5j-legacy-vcs.out" 2>/dev/null; then
        ok "R5j/legacy-remote legacy remotes/origin, branches/origin, insteadOf=origin, and remote.origin.vcs refuse as origin-read, never none"
      else
        bad "R5j/legacy-remote remote.origin.vcs mishandled (rc=$_r5jlvrc spawns=$(spawns_for "prd-4152j-legacy-remote") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-legacy-vcs.out" | tr '\n' ' '))"
      fi
    else
      bad "R5j/legacy-remote insteadOf=origin mishandled (rc=$_r5jlirc spawns=$(spawns_for "prd-4152j-legacy-remote") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-legacy-insteadof.out" | tr '\n' ' '))"
    fi
  else
    bad "R5j/legacy-remote branches/origin mishandled (rc=$_r5jlbrc spawns=$(spawns_for "prd-4152j-legacy-remote") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-legacy-branches.out" | tr '\n' ' '))"
  fi
else
  bad "R5j/legacy-remote remotes/origin mishandled (rc=$_r5jlrrc spawns=$(spawns_for "prd-4152j-legacy-remote") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-legacy-remotes.out" | tr '\n' ' '))"
fi

# R5j/post-grade (#4152): a WORKER_SUPPLY_BRIEF_GATE wrapper mutates the worktree ONCE during
# brief_verdict, before delegating to the real brief-gate.sh, so the post-grade origin check refuses.
cat > "$TMP/brief-gate-mutate.sh" <<EOS
#!/usr/bin/env bash
# Driven by env (read, never written, by this wrapper): BG_MUTATE_MARKER gates the single mutation,
# BG_MUTATE_KIND picks break-git (rm the nested worktree's .git file) or swap-origin (remote set-url),
# BG_MUTATE_WT is the physical worktree to mutate, BG_MUTATE_TO the origin URL for swap-origin.
marker="\${BG_MUTATE_MARKER:-}"
if [ -n "\$marker" ] && [ ! -f "\$marker" ]; then
  case "\${BG_MUTATE_KIND:-}" in
    break-git)
      [ -e "\${BG_MUTATE_WT:-}/.git" ] && rm -f "\${BG_MUTATE_WT:-}/.git"
      ;;
    swap-origin)
      '$WR_REAL_GIT' -C "\${BG_MUTATE_WT:-}" remote set-url origin "\${BG_MUTATE_TO:-}" 2>/dev/null || true
      ;;
  esac
  : > "\$marker"
fi
exec bash '$HERE/brief-gate.sh' "\$@"
EOS
chmod +x "$TMP/brief-gate-mutate.sh"

# (post-grade break-git) deleting a nested linked worktree's .git during brief grading refuses as
# unreadable (origin-read), discarding the brief verdict.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
_pg_primary="$TMP/wt/prd-4152j-pg-primary"
git init -q "$_pg_primary"
git -C "$_pg_primary" checkout -q -b main 2>/dev/null || true
git -C "$_pg_primary" -c user.email=t@t -c user.name=t commit -q --allow-empty -m primary 2>/dev/null
git -C "$_pg_primary" remote add origin "$WR_TARGET"
mkdir -p "$_pg_primary/.worktrees"
_pg_wt="$_pg_primary/.worktrees/prd-4152j-pg-nested"
git -C "$_pg_primary" worktree add -q -b fix/4152 "$_pg_wt" main
mkbrief_keyed "$TMP/briefs/prd-4152j-pg-break.txt"
_pgo="$(mk_real_order "prd-4152j-pg-break" "$_pg_wt" "$TMP/briefs/prd-4152j-pg-break.txt")"
cp "$_pgo" "$BG/prd-4152j-pg-break.started"
rm -f "$TMP/bg-mutate.marker"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  WORKER_SUPPLY_BRIEF_GATE="$TMP/brief-gate-mutate.sh" \
  BG_MUTATE_MARKER="$TMP/bg-mutate.marker" BG_MUTATE_KIND=break-git \
  BG_MUTATE_WT="$(phys_path "$_pg_wt")" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-pg-break.out" 2>&1; _r5jpbrc=$?
if [ -f "$TMP/bg-mutate.marker" ] && [ "$(spawns_for "prd-4152j-pg-break")" = 0 ] && [ "$_r5jpbrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qi 'origin-read' "$TMP/r5j-pg-break.out" 2>/dev/null \
   && grep -qi 'unreadable' "$TMP/r5j-pg-break.out" 2>/dev/null \
   && ! grep -qiE 'changed|differs' "$TMP/r5j-pg-break.out" 2>/dev/null; then
  ok "R5j/post-grade deleting a nested linked worktree's .git during brief grading refuses as unreadable (origin-read), discarding the verdict"
else
  bad "R5j/post-grade broken nested .git mishandled (rc=$_r5jpbrc spawns=$(spawns_for "prd-4152j-pg-break") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-pg-break.out" | tr '\n' ' '))"
fi

# (post-grade swap-origin) swapping origin during brief grading on a legacy order (no origin_hash
# field) refuses as changed-during-brief-grading, discarding the verdict.
reset
wr_del_ref "$WR_TARGET" issue-4152-target; wr_del_ref "$WR_PEER" issue-4152-peer
wr_add_ref "$WR_PEER" issue-4152-peer
_pg_swwt="$TMP/wt/prd-4152j-pg-swap"; mkwt_origin "$_pg_swwt" fix/4152 "$WR_TARGET"
mkbrief_keyed "$TMP/briefs/prd-4152j-pg-swap.txt"
mkorder prd-4152j-pg-swap "$_pg_swwt" fix/4152 "$TMP/briefs/prd-4152j-pg-swap.txt"
rm -f "$TMP/bg-mutate.marker"
: > "$WR_GITLOG"
env -u REPO -u CLAIM_REPO O="$O" SPAWNS="$SPAWNS" PATH="$WR_GITBIN:$PATH" \
  WORKER_SUPPLY_BRIEF_GATE="$TMP/brief-gate-mutate.sh" \
  BG_MUTATE_MARKER="$TMP/bg-mutate.marker" BG_MUTATE_KIND=swap-origin \
  BG_MUTATE_WT="$(phys_path "$_pg_swwt")" BG_MUTATE_TO="$WR_PEER" \
  REPO="$WR_PEER_WT" CLAIM_REPO="$WR_PEER_WT" MAX_FIX=3 MAX_REVIEW=4 \
  bash "$SUPPLY" refill >"$TMP/r5j-pg-swap.out" 2>&1; _r5jpsrc=$?
if [ -f "$TMP/bg-mutate.marker" ] && [ "$(spawns_for "prd-4152j-pg-swap")" = 0 ] && [ "$_r5jpsrc" = 6 ] \
   && [ "$(record_field retired)" = 0 ] && [ "$(record_field stale_briefs)" = 0 ] \
   && grep -qiE 'changed|mismatch|differs' "$TMP/r5j-pg-swap.out" 2>/dev/null \
   && ! grep -qi 'unreadable' "$TMP/r5j-pg-swap.out" 2>/dev/null; then
  ok "R5j/post-grade swapping origin during brief grading on a legacy order refuses as changed during brief grading, discarding the verdict"
else
  bad "R5j/post-grade legacy origin swap mishandled (rc=$_r5jpsrc spawns=$(spawns_for "prd-4152j-pg-swap") retired=$(record_field retired) stale=$(record_field stale_briefs) out=$(head -3 "$TMP/r5j-pg-swap.out" | tr '\n' ' '))"
fi

# ── (m) THE HEARTBEAT: A STOPPED SUPERVISOR IS STALE, NOT QUIET (agent-infra#4007) ──────────────
# ⛔ THE MEASURED SHAPE: a supervisor alive 16 days whose log had stopped two days earlier. Every
# derived number read "quiet" and NOTHING reported the absence, so the silence was indistinguishable
# from health. `status` now grades the AGE of the last completed pass and exits 5 on STALE. Both
# directions are asserted (a bound that can never be exceeded is not a bound) and so is the knob.
echo "-- (m) status reports STALE when the last completed pass is older than the bound"
# one reader for the heartbeat line, so no assertion below has to nest quotes inside an interpolation
beat_line_of() { grep -m1 'beat:' "$1" 2>/dev/null || echo '<no beat line>'; }
reset
mkwt "$TMP/wt/prd-51" fix/51
mkbrief "$TMP/briefs/prd-51.txt"
mkorder prd-51 "$TMP/wt/prd-51" fix/51 "$TMP/briefs/prd-51.txt"
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m0.out" 2>&1; rcm0=$?
[ "$rcm0" = "5" ] && grep -q 'beat:  STALE' "$TMP/m0.out" \
  && ok "a box whose record was NEVER written reports STALE (rc=5), not silence — this is the 2-day-stale log" \
  || bad "an absent pass record reported rc=$rcm0 / '$(beat_line_of "$TMP/m0.out")', expected STALE + 5"
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m1.out" 2>&1; rcm1=$?
# ⛔ AND IT MUST SAY **COMPLETED** (review P3, round 3 on #4017, reproduced): a pass that starts and
# finishes inside the same wall-clock second leaves EQUAL mtimes, and the first version re-derived "which
# surface won" by comparing them — so a finished pass read "IN PROGRESS" and the completed-pass AGE (the
# number this verb exists to print) disappeared on a normal idle box.
[ "$rcm1" = "0" ] && grep -q 'last completed pass' "$TMP/m1.out" \
  && ok "…and a pass that just completed reads ok with its COMPLETED age (rc=0) — never 'IN PROGRESS' when start and end share a second" \
  || bad "a fresh record reported rc=$rcm1 / '$(beat_line_of "$TMP/m1.out")', expected 'last completed pass' + 0"
touch -t 202601010000 "$ST/worker-supply.state" "$ST/worker-supply.pass-start"
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m2.out" 2>&1; rcm2=$?
[ "$rcm2" = "5" ] && grep -q 'beat:  STALE' "$TMP/m2.out" \
  && ok "…and the SAME box with a record older than the bound reports STALE (rc=5): the process being up is not the question" \
  || bad "an aged record reported rc=$rcm2, expected STALE + 5"
O="$O" WORKER_SUPPLY_STALE_AFTER_S=999999999 MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m3.out" 2>&1; rcm3=$?
[ "$rcm3" = "0" ] && ok "the BOUND is what decides: the same record is inside a 999999999s bound (rc=0)" \
  || bad "the staleness knob is inert: rc=$rcm3 with a bound of 999999999s"
# ⛔ AND A LIVE, LONG PASS IS NOT A DEAD ONE (review P2, round 2 on #4017): the record only advances at
# pass END, so grading the record alone called a pass that is still walking 29–105 orders "DEAD or
# WEDGED". A real pass stamps its START, and the newest of the two decides — while a START that is
# itself older than the bound is a WEDGED pass and must still read STALE.
O="$O" SPAWNS="$SPAWNS" MAX_FIX=3 MAX_REVIEW=4 sup refill >/dev/null 2>&1   # fresh record + fresh start
touch -t 202601010000 "$ST/worker-supply.state"                            # the record is old …
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m4.out" 2>&1; rcm4=$?
[ "$rcm4" = "0" ] && grep -q 'IN PROGRESS' "$TMP/m4.out" \
  && ok "…a pass that is still RUNNING reads IN PROGRESS (rc=0), not STALE (its start marker is fresh)" \
  || bad "a live pass read rc=$rcm4 / '$(beat_line_of "$TMP/m4.out")', expected IN PROGRESS + 0"
touch -t 202601010000 "$ST/worker-supply.state" "$ST/worker-supply.pass-start"
O="$O" MAX_FIX=3 MAX_REVIEW=4 sup status >"$TMP/m5.out" 2>&1; rcm5=$?
[ "$rcm5" = "5" ] && grep -q 'WEDGED' "$TMP/m5.out" \
  && ok "…and a pass whose START is also past the bound reads STALE (WEDGED, rc=5) — the in-progress arm cannot be inert" \
  || bad "a wedged pass read rc=$rcm5 / '$(beat_line_of "$TMP/m5.out")', expected STALE/WEDGED + 5"

# ── (h) THE WALL-CLOCK BOUND ──────────────────────────────────────────────────────────────────────────
# ⛔ THIS IS A TEST, NOT A COMMENT. The first attempt at this fix died inside its own suite: 45 minutes
# and no result, so the fix never shipped. An unbounded test is a defect in the deliverable, so the
# duration is measured and asserted like any other property.
# ⛔ THE BOUND IS 180 s, RAISED FROM 60 s, AND THE REASON IS MEASURED RATHER THAN FELT (agent-infra#3958).
# Two facts, both read on this box 2026-11-11: (1) every re-offer now runs the SHIPPED brief gate, which
# is ~0.22 s per call — stubbing it (`WORKER_SUPPLY_BRIEF_GATE=/usr/bin/true`) measured 89 s against
# 98 s, i.e. the new work is ~9 s of the total; (2) the rest is the BOX, not the suite: `uptime` read
# **load 230 on 10 CPUs** in the same window, and this suite is mostly bounded `sleep`/poll loops, so it
# stretches with saturation. A bound tuned on a quiet box fails on a loaded one for a reason that says
# nothing about the deliverable. 180 s is still 15x under the 45-minute hang it exists to catch, and the
# LOAD is printed beside it so the next reader can tell saturation from a genuinely unbounded test
# instead of re-deriving which one this was.
echo "-- (h) the suite's own wall-clock"
SUITE_BOUND_S=180
SUITE_END=$(date +%s); ELAPSED=$(( SUITE_END - SUITE_START ))
LOAD_NOW="$(uptime 2>/dev/null | sed -n 's/.*load averages*: *//p' | cut -c1-40)"
echo "   suite wall-clock: ${ELAPSED}s (bound ${SUITE_BOUND_S}s, fake-worker slice ${WORKER_STUB_LIFETIME}s, load ${LOAD_NOW:-<unreadable>})"
[ "$ELAPSED" -le "$SUITE_BOUND_S" ] && ok "the suite finished in ${ELAPSED}s, inside its ${SUITE_BOUND_S}s bound (load ${LOAD_NOW:-?})" \
                                    || bad "the suite took ${ELAPSED}s (load ${LOAD_NOW:-?}) — an unbounded test is why the fix never shipped"

echo
echo "passed=$PASS failed=$FAIL (${ELAPSED}s)"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
